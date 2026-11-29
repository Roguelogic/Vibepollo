/**
 * @file src/platform/macos/misc.mm
 * @brief Miscellaneous definitions for macOS platform.
 */

// Required for IPV6_PKTINFO with Darwin headers
#ifndef __APPLE_USE_RFC_3542  // NOLINT(bugprone-reserved-identifier)
  #define __APPLE_USE_RFC_3542 1
#endif

// standard includes
#include <array>
#include <atomic>
#include <chrono>
#include <csignal>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <fstream>
#include <ifaddrs.h>
#include <mutex>
#include <string>
#include <string_view>
#include <sys/stat.h>
#include <thread>
#include <vector>

// platform includes
#include <AppKit/AppKit.h>
#include <arpa/inet.h>
#import <Carbon/Carbon.h>
#include <crt_externs.h>
#include <dlfcn.h>
#include <Foundation/Foundation.h>
#include <IOKit/IOKitKeys.h>
#include <IOKit/IOMessage.h>
#include <IOKit/pwr_mgt/IOPM.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach-o/dyld.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <poll.h>
#include <pwd.h>
#include <ScreenCaptureKit/ScreenCaptureKit.h>
#include <Security/Security.h>
#include <ServiceManagement/ServiceManagement.h>
#include <spawn.h>
#include <sys/event.h>
#include <sys/file.h>
#include <sys/qos.h>
#include <sys/statvfs.h>
#include <sys/wait.h>

// lib includes
#include <boost/asio/ip/address.hpp>
#include <boost/asio/ip/host_name.hpp>
#include <boost/asio/system_executor.hpp>
#include <boost/program_options/parsers.hpp>
#include <boost/property_tree/json_parser.hpp>
#include <boost/property_tree/ptree.hpp>
#include <nlohmann/json.hpp>

// local includes
#include "misc.h"
#include "src/platform/common_services.h"
#include "src/boost_process_shim.h"
#include "src/entry_handler.h"
#include "src/logging.h"
#include "src/platform/common.h"
#include "src/platform/macos/palm_rejection.h"
#include "src/platform/macos/update_handoff_policy.h"

using namespace std::literals;
namespace fs = std::filesystem;
namespace bp = boost_process_shim;
namespace v2 = boost::process::v2;

// Required by macOS SkyLight's `app_permitted_to_connect_or_launch()` (`getsectdata("__CGPreLoginApp", "__cgpreloginapp", ...)`)
// so the LaunchAgent is permitted to connect to WindowServer, create CGEventSources, and capture displays before login.
__attribute__((used, section("__CGPreLoginApp,__cgpreloginapp")))
static unsigned char s_macos_cg_prelogin_app = 0;

namespace platf {

// Even though the following two functions are available starting in macOS 10.15, they weren't
// actually in the Mac SDK until Xcode 12.2, the first to include the SDK for macOS 11
#if __MAC_OS_X_VERSION_MAX_ALLOWED < 110000  // __MAC_11_0
  // If they're not in the SDK then we can use our own function definitions.
  // Need to use weak import so that this will link in macOS 10.14 and earlier
  extern "C" bool CGPreflightScreenCaptureAccess(void) __attribute__((weak_import));
  extern "C" bool CGRequestScreenCaptureAccess(void) __attribute__((weak_import));
#endif

  namespace {
    auto screen_capture_allowed = std::atomic<bool> {false};
  }  // namespace

  // Return whether screen capture is allowed for this process.
  bool is_screen_capture_allowed() {
    return screen_capture_allowed;
  }

  void ensure_appkit_session() {
    static std::once_flag once;
    std::call_once(once, []() {
      if (is_loginwindow_session()) {
        // Wait up to 10s on early cold boot for WindowServer's LoginWindow session to accept connections.
        const auto deadline = std::chrono::steady_clock::now() + 10s;
        while (std::chrono::steady_clock::now() < deadline) {
          if (CFDictionaryRef session = CGSessionCopyCurrentDictionary()) {
            CFRelease(session);
            break;
          }
          std::this_thread::sleep_for(100ms);
        }
      }
      [NSApplication sharedApplication];
      // Never steal keyboard focus from SecurityAgent's password box on the LoginWindow screen
      // or show a Dock icon when running as a background/tray host.
      [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
      [NSApp finishLaunching];
    });
  }

  void wake_main_event_loop() {
    @autoreleasepool {
      if (NSApp != nil) {
        NSEvent *wake = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                           location:NSZeroPoint
                                      modifierFlags:0
                                          timestamp:0
                                       windowNumber:0
                                            context:nil
                                            subtype:0
                                              data1:0
                                              data2:0];
        [NSApp postEvent:wake atStart:YES];
      }
    }
  }

  void run_main_event_loop(const std::function<bool()> &should_exit) {
    ensure_appkit_session();
    while (!should_exit()) {
      @autoreleasepool {
        NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:NSDate.distantFuture inMode:NSDefaultRunLoopMode dequeue:YES];
        if (event != nil) {
          [NSApp sendEvent:event];
          [NSApp updateWindows];
        }
      }
    }
  }

  namespace {
    SMAppService *login_agent() API_AVAILABLE(macos(13.0)) {
      // Contents/Library/LaunchAgents/<this>, whose Label is also PROJECT_FQDN.
      return [SMAppService agentServiceWithPlistName:@PROJECT_FQDN ".plist"];
    }

    // launchd stops the login agent when it's unregistered, so carry on in a copy of our own.
    void launch_replacement() {
      @autoreleasepool {
        NSWorkspaceOpenConfiguration *configuration = [NSWorkspaceOpenConfiguration configuration];
        configuration.createsNewApplicationInstance = YES;
        configuration.activates = NO;
        [NSWorkspace.sharedWorkspace openApplicationAtURL:NSBundle.mainBundle.bundleURL
                                            configuration:configuration
                                        completionHandler:^(NSRunningApplication *, NSError *launch_error) {
                                          if (launch_error != nil) {
                                            BOOST_LOG(error) << "Couldn't start Vibepollo again without Open at Login: "sv << launch_error.localizedDescription.UTF8String;
                                          }
                                        }];
      }
    }

    int run(const std::vector<std::string> &args) {
      std::vector<char *> argv;
      for (const auto &arg : args) {
        argv.push_back(const_cast<char *>(arg.c_str()));
      }
      argv.push_back(nullptr);

      pid_t pid;
      if (posix_spawn(&pid, argv[0], nullptr, nullptr, argv.data(), *_NSGetEnviron()) != 0) {
        return -1;
      }
      int status = 0;
      while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
      return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
    }
  }  // namespace

  namespace {
    constexpr std::string_view loginscreen_label = PROJECT_FQDN ".loginscreen";
    constexpr std::string_view loginscreen_plist_path = "/Library/LaunchAgents/" PROJECT_FQDN ".loginscreen.plist";
    constexpr std::string_view loginwindow_runtime_root = "/Library/Application Support/Vibepollo/loginwindow-runtime";
    constexpr std::string_view loginwindow_handoff_lock_path = "/Library/Application Support/Vibepollo/loginwindow.lock";

    bool is_loginscreen_launch_agent() {
      const char *service = std::getenv("XPC_SERVICE_NAME");
      return service != nullptr && std::string_view {service} == loginscreen_label;
    }

    bool is_smappservice_launch_agent() {
      const char *service = std::getenv("XPC_SERVICE_NAME");
      return service != nullptr && std::string_view {service} == PROJECT_FQDN;
    }

    bool is_non_owner_loginscreen_user() {
      if (!is_loginscreen_launch_agent() || geteuid() == 0) {
        return false;
      }
      const char *owner_cfg_env = std::getenv("VIBEPOLLO_OWNER_CONFIG_DIR");
      if (owner_cfg_env == nullptr || owner_cfg_env[0] == '\0') {
        return false;
      }
      const uid_t self_uid = geteuid();
      fs::path probe {owner_cfg_env};
      while (!probe.empty() && probe != probe.root_path()) {
        struct stat st {};
        if (::stat(probe.c_str(), &st) == 0) {
          if (st.st_uid == 0) {
            // Reached /Users or / without finding a user-owned directory.
            return false;
          }
          return st.st_uid != self_uid;
        }
        if (errno == EACCES) {
          // Another user's 0750 home directory rejected traversal; the owner always has access.
          return true;
        }
        probe = probe.parent_path();
      }
      return false;
    }

    bool tcp_loopback_listener_active(std::uint16_t port) {
      if (port == 0) {
        return false;
      }
      const int sock = ::socket(AF_INET, SOCK_STREAM, 0);
      if (sock < 0) {
        return false;
      }
      (void) ::fcntl(sock, F_SETFD, FD_CLOEXEC);
      const int flags = ::fcntl(sock, F_GETFL, 0);
      if (flags >= 0) {
        (void) ::fcntl(sock, F_SETFL, flags | O_NONBLOCK);
      }

      sockaddr_in addr {};
      addr.sin_family = AF_INET;
      addr.sin_port = htons(port);
      addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

      bool active = false;
      const int rc = ::connect(sock, reinterpret_cast<const sockaddr *>(&addr), sizeof(addr));
      if (rc == 0) {
        active = true;
      } else if (errno == EINPROGRESS) {
        pollfd pfd {};
        pfd.fd = sock;
        pfd.events = POLLOUT;
        if (::poll(&pfd, 1, 25) > 0) {
          int so_error = 0;
          socklen_t len = sizeof(so_error);
          if (::getsockopt(sock, SOL_SOCKET, SO_ERROR, &so_error, &len) == 0 && so_error == 0) {
            active = true;
          }
        }
      }
      ::close(sock);
      return active;
    }

    bool detect_loginwindow_session() {
      if (const char *forced = std::getenv("VIBEPOLLO_FORCE_LOGINWINDOW");
          forced != nullptr && forced[0] == '1' && forced[1] == '\0') {
        return true;
      }
      if (geteuid() != 0) {
        return false;
      }
      if (const char *lw_env = std::getenv("VIBEPOLLO_LOGINWINDOW");
          lw_env != nullptr && lw_env[0] == '1') {
        return true;
      }
      return false;
    }

    bool copy_file_mode_0600(const fs::path &src, const fs::path &dst) {
      std::error_code ec;
      if (!fs::is_regular_file(src, ec) || ec) {
        return false;
      }
      std::ifstream in(src, std::ios::binary);
      if (!in) {
        return false;
      }
      std::string bytes((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
      fs::create_directories(dst.parent_path(), ec);
      ::unlink(dst.c_str());
      const int fd = ::open(dst.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0600);
      if (fd < 0) {
        return false;
      }
      std::size_t off = 0;
      bool ok = true;
      while (off < bytes.size()) {
        const ssize_t n = ::write(fd, bytes.data() + off, bytes.size() - off);
        if (n < 0) {
          if (errno == EINTR) {
            continue;
          }
          ok = false;
          break;
        }
        off += static_cast<std::size_t>(n);
      }
      ::fchmod(fd, 0600);
      ::close(fd);
      return ok;
    }

    std::string xml_escape(std::string_view s) {
      std::string out;
      out.reserve(s.size());
      for (const char c : s) {
        switch (c) {
          case '&':
            out += "&amp;";
            break;
          case '<':
            out += "&lt;";
            break;
          case '>':
            out += "&gt;";
            break;
          case '"':
            out += "&quot;";
            break;
          case '\'':
            out += "&apos;";
            break;
          default:
            out.push_back(c);
            break;
        }
      }
      return out;
    }

    std::string build_loginscreen_agent_plist_xml(std::string_view owner_cfg_dir, std::string_view executable_path) {
      return
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
        "<plist version=\"1.0\">\n"
        "<dict>\n"
        "  <key>Label</key>\n"
        "  <string>" + xml_escape(loginscreen_label) + "</string>\n"
        "  <key>AssociatedBundleIdentifiers</key>\n"
        "  <string>" + xml_escape(PROJECT_FQDN) + "</string>\n"
        "  <key>ProgramArguments</key>\n"
        "  <array>\n"
        "    <string>" + xml_escape(executable_path) + "</string>\n"
        "  </array>\n"
        "  <key>EnvironmentVariables</key>\n"
        "  <dict>\n"
        "    <key>VIBEPOLLO_LOGINWINDOW</key>\n"
        "    <string>1</string>\n"
        "    <key>VIBEPOLLO_OWNER_CONFIG_DIR</key>\n"
        "    <string>" + xml_escape(owner_cfg_dir) + "</string>\n"
        "  </dict>\n"
        "  <key>LimitLoadToSessionType</key>\n"
        "  <array>\n"
        "    <string>LoginWindow</string>\n"
        "    <string>Aqua</string>\n"
        "  </array>\n"
        "  <key>RunAtLoad</key>\n"
        "  <true/>\n"
        "  <key>KeepAlive</key>\n"
        "  <dict>\n"
        "    <key>SuccessfulExit</key>\n"
        "    <false/>\n"
        "  </dict>\n"
        "  <key>ProcessType</key>\n"
        "  <string>Interactive</string>\n"
        "  <key>ThrottleInterval</key>\n"
        "  <integer>2</integer>\n"
        "</dict>\n"
        "</plist>\n";
    }

    bool write_root_plist_atomic(const fs::path &dst, std::string_view plist_xml) {
      const fs::path tmp = dst.string() + ".tmp";
      ::unlink(tmp.c_str());
      const int fd = ::open(tmp.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0644);
      if (fd < 0) {
        return false;
      }
      const ssize_t n = ::write(fd, plist_xml.data(), plist_xml.size());
      ::fchmod(fd, 0644);
      ::fchown(fd, 0, 0);
      ::fsync(fd);
      ::close(fd);
      if (n != static_cast<ssize_t>(plist_xml.size())) {
        ::unlink(tmp.c_str());
        return false;
      }
      std::error_code ec;
      fs::rename(tmp, dst, ec);
      if (ec) {
        ::unlink(tmp.c_str());
        return false;
      }
      return true;
    }
  }  // namespace

  bool is_loginwindow_session() {
    static const bool cached = detect_loginwindow_session();
    return cached;
  }

  bool should_exit_for_inactive_gui_session() {
    if (is_loginwindow_session() || geteuid() == 0) {
      return false;
    }
    // Ensure child apps spawned in Aqua never inherit the LaunchAgent marker env var.
    ::unsetenv("VIBEPOLLO_LOGINWINDOW");

    if (is_non_owner_loginscreen_user()) {
      return true;
    }
    if (!is_login_agent()) {
      return false;
    }
    const auto deadline = std::chrono::steady_clock::now() + 8000ms;
    while (true) {
      if (CFDictionaryRef session = CGSessionCopyCurrentDictionary()) {
        const auto login_done = static_cast<CFBooleanRef>(CFDictionaryGetValue(session, kCGSessionLoginDoneKey));
        const auto username = static_cast<CFStringRef>(CFDictionaryGetValue(session, kCGSessionUserNameKey));
        const bool active_user_gui = (login_done == kCFBooleanTrue && username != nullptr);
        CFRelease(session);
        if (active_user_gui) {
          return false;
        }
      }
      if (std::chrono::steady_clock::now() >= deadline) {
        return true;
      }
      std::this_thread::sleep_for(100ms);
    }
  }

  void prepare_loginwindow_runtime() {
    if (!is_loginwindow_session()) {
      return;
    }

    const fs::path runtime_home {loginwindow_runtime_root};
    const fs::path runtime_cfg = runtime_home / ".config" / "vibepollo";
    std::error_code ec;
    fs::create_directories(runtime_cfg / "credentials", ec);
    ::chmod(runtime_home.parent_path().c_str(), 0755);
    ::chmod(runtime_home.c_str(), 0700);
    ::chmod((runtime_home / ".config").c_str(), 0700);
    ::chmod(runtime_cfg.c_str(), 0700);
    ::chmod((runtime_cfg / "credentials").c_str(), 0700);

    std::string preserved_desktop_name = "Desktop";
    std::string preserved_desktop_image = "desktop.png";
    std::string preserved_desktop_uuid;
    const char *owner_cfg_env = std::getenv("VIBEPOLLO_OWNER_CONFIG_DIR");
    if (owner_cfg_env != nullptr && owner_cfg_env[0] != '\0') {
      const fs::path src_cfg {owner_cfg_env};
      for (const char *fname : {
             "sunshine.conf",
             "sunshine_state.json",
             "sunshine_state.json.bak",
             "vibeshine_state.json",
             "vibeshine_state.json.bak"
           }) {
        copy_file_mode_0600(src_cfg / fname, runtime_cfg / fname);
      }
      const fs::path src_creds = src_cfg / "credentials";
      if (fs::is_directory(src_creds, ec) && !ec) {
        for (const auto &entry : fs::directory_iterator(src_creds, ec)) {
          if (!ec && entry.is_regular_file()) {
            copy_file_mode_0600(entry.path(), runtime_cfg / "credentials" / entry.path().filename());
          }
        }
      }

      // Preserve the owner's Desktop app metadata + UUID so clients caching the Desktop tile on
      // LoginWindow keep the exact same versioned appid and appuuid after logging in.
      const fs::path src_apps = src_cfg / "apps.json";
      if (fs::is_regular_file(src_apps, ec) && !ec) {
        try {
          std::ifstream in(src_apps, std::ios::binary);
          const auto parsed = nlohmann::json::parse(in, nullptr, true, true);
          if (parsed.is_object() && parsed.contains("apps") && parsed["apps"].is_array()) {
            const nlohmann::json *best = nullptr;
            for (const auto &node : parsed["apps"]) {
              if (!node.is_object()) {
                continue;
              }
              const std::string name = node.value("name", "");
              if (name == "Desktop") {
                best = &node;
                break;
              }
              if (!best) {
                const std::string cmd = node.value("cmd", "");
                const bool has_detached = node.contains("detached") && node["detached"].is_array() && !node["detached"].empty();
                const std::string uuid = node.value("uuid", "");
                if (cmd.empty() && !has_detached &&
                    uuid != "9a1c5a25-58fe-40e0-b9aa-7d3f00000005" &&
                    uuid != "9a1c5a25-58fe-40e0-b9aa-7d3f00000006") {
                  best = &node;
                }
              }
            }
            if (best) {
              const std::string name = best->value("name", "");
              const std::string image = best->value("image-path", "");
              const std::string candidate = best->value("uuid", "");
              const bool safe_uuid = !candidate.empty() && candidate.size() <= 64 &&
                                     std::all_of(candidate.begin(), candidate.end(), [](unsigned char ch) {
                                       return std::isxdigit(ch) != 0 || ch == '-';
                                     });
              if (!name.empty()) {
                preserved_desktop_name = name;
              }
              if (!image.empty()) {
                preserved_desktop_image = image;
              }
              if (safe_uuid) {
                preserved_desktop_uuid = candidate;
              }
            }
          }
        } catch (...) {
        }
      }
    }

    // Lock pre-login apps.json strictly to Desktop only (at schema version 2 so migrate() never
    // rewrites or re-UUIDs it) so no shell commands can be launched as root before authenticating.
    {
      const fs::path apps_path = runtime_cfg / "apps.json";
      nlohmann::json desktop_entry {
        {"name", preserved_desktop_name},
        {"image-path", preserved_desktop_image},
        {"allow-client-commands", false}
      };
      if (!preserved_desktop_uuid.empty()) {
        desktop_entry["uuid"] = preserved_desktop_uuid;
      }
      const nlohmann::json desktop_only_apps {
        {"version", 2},
        {"env", nlohmann::json::object()},
        {"apps", nlohmann::json::array({std::move(desktop_entry)})}
      };
      const std::string serialized = desktop_only_apps.dump(2) + "\n";
      ::unlink(apps_path.c_str());
      const int fd = ::open(apps_path.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0600);
      if (fd >= 0) {
        (void) ::write(fd, serialized.data(), serialized.size());
        ::fchmod(fd, 0600);
        ::close(fd);
      }
    }

    ::setenv("HOME", runtime_home.c_str(), 1);
    ::unsetenv("XDG_CONFIG_HOME");

    // Hold a world-readable exclusive lock across the LoginWindow process lifetime so the incoming
    // Aqua user agent can detect the exact moment `std::_Exit(0)` releases resources.
    static int s_loginwindow_lock_fd = -1;
    if (s_loginwindow_lock_fd < 0) {
      s_loginwindow_lock_fd = ::open(std::string {loginwindow_handoff_lock_path}.c_str(), O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0644);
      if (s_loginwindow_lock_fd >= 0) {
        ::fchmod(s_loginwindow_lock_fd, 0644);
        (void) ::flock(s_loginwindow_lock_fd, LOCK_EX | LOCK_NB);
      }
    }

    // Self-upgrade legacy LoginWindow-only plists on boot so `launchd` immediately starts the
    // unified Aqua agent on the very first login without requiring manual re-registration.
    if (geteuid() == 0 && owner_cfg_env != nullptr && owner_cfg_env[0] != '\0') {
      const fs::path plist_file {loginscreen_plist_path};
      if (fs::is_regular_file(plist_file, ec) && !ec) {
        std::ifstream plist_in(plist_file, std::ios::binary);
        const std::string existing((std::istreambuf_iterator<char>(plist_in)), std::istreambuf_iterator<char>());
        if (existing.find("<string>Aqua</string>") == std::string::npos ||
            existing.find("<key>AssociatedBundleIdentifiers</key>") == std::string::npos) {
          char executable[2048];
          uint32_t exec_size = sizeof(executable);
          if (_NSGetExecutablePath(executable, &exec_size) == 0) {
            const fs::path canon_exec = fs::weakly_canonical(fs::path {executable}, ec);
            const std::string exe = (!ec && !canon_exec.empty()) ? canon_exec.string() : std::string {executable};
            (void) write_root_plist_atomic(plist_file, build_loginscreen_agent_plist_xml(owner_cfg_env, exe));
          }
        }
      }
    }
  }

  void wait_for_loginwindow_handoff(std::uint16_t base_port, std::chrono::milliseconds timeout) {
    if (is_loginwindow_session()) {
      return;
    }
    const std::array<std::uint16_t, 4> ports {
      static_cast<std::uint16_t>(base_port >= 5 ? base_port - 5 : 0),
      base_port,
      static_cast<std::uint16_t>(base_port + 1),
      static_cast<std::uint16_t>(base_port + 21)
    };

    const auto prelogin_still_holding = [&]() {
      const int fd = ::open(std::string {loginwindow_handoff_lock_path}.c_str(), O_RDONLY | O_CLOEXEC);
      if (fd >= 0) {
        const bool locked = (::flock(fd, LOCK_SH | LOCK_NB) != 0);
        if (!locked) {
          (void) ::flock(fd, LOCK_UN);
        }
        ::close(fd);
        if (locked) {
          return true;
        }
      }
      for (const std::uint16_t port : ports) {
        if (tcp_loopback_listener_active(port)) {
          return true;
        }
      }
      return false;
    };

    if (!prelogin_still_holding()) {
      return;
    }

    BOOST_LOG(info) << "Waiting for pre-login LoginWindow session to finish releasing ports..."sv;
    const auto deadline = std::chrono::steady_clock::now() + timeout;
    while (std::chrono::steady_clock::now() < deadline) {
      std::this_thread::sleep_for(50ms);
      if (!prelogin_still_holding()) {
        break;
      }
    }
  }

  void abort_open_loginwindow_tcp_clients() {
    if (!is_loginwindow_session()) {
      return;
    }
    const long open_max = std::min<long>(::sysconf(_SC_OPEN_MAX), 1024);
    for (int fd = 3; fd < open_max; ++fd) {
      int sock_type = 0;
      socklen_t type_len = sizeof(sock_type);
      if (::getsockopt(fd, SOL_SOCKET, SO_TYPE, &sock_type, &type_len) != 0 || sock_type != SOCK_STREAM) {
        continue;
      }
      sockaddr_storage peer {};
      socklen_t peer_len = sizeof(peer);
      if (::getpeername(fd, reinterpret_cast<sockaddr *>(&peer), &peer_len) != 0) {
        continue;
      }
      linger lg {1, 0};
      (void) ::setsockopt(fd, SOL_SOCKET, SO_LINGER, &lg, sizeof(lg));
      (void) ::close(fd);
    }
  }

  void spawn_loginwindow_aqua_handoff() {
    if (!is_loginwindow_session() || geteuid() != 0) {
      return;
    }
    const char *owner_cfg_env = std::getenv("VIBEPOLLO_OWNER_CONFIG_DIR");
    if (owner_cfg_env == nullptr || owner_cfg_env[0] == '\0') {
      return;
    }
    const fs::path owner_cfg {owner_cfg_env};
    struct stat st {};
    if (::stat(owner_cfg.c_str(), &st) != 0 &&
        (owner_cfg.parent_path().empty() || ::stat(owner_cfg.parent_path().c_str(), &st) != 0)) {
      return;
    }
    if (st.st_uid == 0) {
      return;
    }

    char executable[2048];
    uint32_t exec_size = sizeof(executable);
    if (_NSGetExecutablePath(executable, &exec_size) != 0) {
      return;
    }
    std::error_code ec;
    const fs::path canon_exec = fs::weakly_canonical(fs::path {executable}, ec);
    const std::string exe = (!ec && !canon_exec.empty()) ? canon_exec.string() : std::string {executable};

    constexpr std::string_view handoff_label = PROJECT_FQDN ".aqua-handoff";
    const fs::path handoff_plist = fs::path {loginwindow_runtime_root} / "aqua-handoff.plist";
    const std::string uid_str = std::to_string(st.st_uid);
    const std::string pid_str = std::to_string(::getpid());

    const std::string plist_xml =
      "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
      "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
      "<plist version=\"1.0\">\n"
      "<dict>\n"
      "  <key>Label</key>\n"
      "  <string>" + xml_escape(handoff_label) + "</string>\n"
      "  <key>ProgramArguments</key>\n"
      "  <array>\n"
      "    <string>" + xml_escape(exe) + "</string>\n"
      "    <string>" + xml_escape(aqua_handoff_arg) + "</string>\n"
      "    <string>" + xml_escape(uid_str) + "</string>\n"
      "    <string>" + xml_escape(owner_cfg.string()) + "</string>\n"
      "    <string>" + xml_escape(pid_str) + "</string>\n"
      "  </array>\n"
      "  <key>RunAtLoad</key>\n"
      "  <true/>\n"
      "  <key>LaunchOnlyOnce</key>\n"
      "  <true/>\n"
      "</dict>\n"
      "</plist>\n";

    fs::create_directories(handoff_plist.parent_path(), ec);
    if (!write_root_plist_atomic(handoff_plist, plist_xml)) {
      return;
    }
    ::chmod(handoff_plist.c_str(), 0600);
    (void) run({"/bin/launchctl", "bootout", "system/" + std::string {handoff_label}});
    (void) run({"/bin/launchctl", "bootstrap", "system", handoff_plist.string()});
  }

  int run_aqua_handoff_helper(int argc, char *argv[]) {
    if (argc < 5 || std::string_view {argv[1]} != aqua_handoff_arg || geteuid() != 0) {
      return 2;
    }
    std::signal(SIGTERM, [](int) { _exit(0); });
    std::signal(SIGINT, [](int) { _exit(0); });

    const fs::path handoff_plist = fs::path {loginwindow_runtime_root} / "aqua-handoff.plist";
    std::error_code ec;
    fs::remove(handoff_plist, ec);

    const long parsed_uid = std::strtol(argv[2], nullptr, 10);
    const std::string owner_cfg_dir = argv[3];
    const long parsed_pid = std::strtol(argv[4], nullptr, 10);
    if (parsed_uid <= 0) {
      return 2;
    }
    const uid_t owner_uid = static_cast<uid_t>(parsed_uid);
    const pid_t prev_pid = static_cast<pid_t>(parsed_pid);

    auto lock_held_at = [](const fs::path &lock_file) {
      const int fd = ::open(lock_file.c_str(), O_RDONLY | O_CLOEXEC);
      if (fd < 0) {
        return false;
      }
      const bool held = (::flock(fd, LOCK_EX | LOCK_NB) != 0);
      ::close(fd);
      return held;
    };

    auto spawn_quiet = [](const std::vector<std::string> &args) -> pid_t {
      std::vector<char *> c_argv;
      c_argv.reserve(args.size() + 1);
      for (const auto &a : args) {
        c_argv.push_back(const_cast<char *>(a.c_str()));
      }
      c_argv.push_back(nullptr);

      posix_spawn_file_actions_t actions;
      posix_spawn_file_actions_init(&actions);
      posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
      posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
      posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

      pid_t pid = -1;
      const int rc = ::posix_spawn(&pid, c_argv[0], &actions, nullptr, c_argv.data(), *_NSGetEnviron());
      posix_spawn_file_actions_destroy(&actions);
      return (rc == 0) ? pid : -1;
    };

    auto run_quiet = [&spawn_quiet](const std::vector<std::string> &args) {
      const pid_t pid = spawn_quiet(args);
      if (pid < 0) {
        return -1;
      }
      int status = 0;
      while (::waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
      return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
    };

    // 1. Wait briefly for the LoginWindow Vibepollo process to exit.
    if (prev_pid > 1) {
      const auto pid_deadline = std::chrono::steady_clock::now() + 3s;
      while (std::chrono::steady_clock::now() < pid_deadline) {
        if (::kill(prev_pid, 0) != 0 && errno == ESRCH) {
          break;
        }
        std::this_thread::sleep_for(15ms);
      }
    }

    const std::string uid_str = std::to_string(owner_uid);
    const std::string gui_domain = "gui/" + uid_str;
    const std::string loginscreen_service = gui_domain + "/" + std::string {loginscreen_label};
    const fs::path owner_lock = fs::path {owner_cfg_dir} / "vibepollo.lock";

    // 2. Wait for the owner's Aqua LaunchAgent (or GUI domain) to appear (no-op on shutdown/reboot).
    bool gui_ready = false;
    bool service_ready = false;
    std::chrono::steady_clock::time_point gui_first_seen {};
    const auto gui_deadline = std::chrono::steady_clock::now() + 15s;
    while (std::chrono::steady_clock::now() < gui_deadline) {
      if (lock_held_at(owner_lock)) {
        return 0;
      }
      if (run_quiet({"/bin/launchctl", "print", loginscreen_service}) == 0) {
        gui_ready = true;
        service_ready = true;
        break;
      }
      if (!gui_ready && run_quiet({"/bin/launchctl", "print", gui_domain}) == 0) {
        gui_ready = true;
        gui_first_seen = std::chrono::steady_clock::now();
      } else if (gui_ready && (std::chrono::steady_clock::now() - gui_first_seen) >= 400ms) {
        break;
      }
      std::this_thread::sleep_for(25ms);
    }
    if (!gui_ready) {
      return 0;
    }

    // Resolve `.app` bundle path for LaunchServices fallback (`open -gj`).
    std::string bundle_path;
    char executable[2048];
    uint32_t exec_size = sizeof(executable);
    if (_NSGetExecutablePath(executable, &exec_size) == 0) {
      const fs::path canon_exec = fs::weakly_canonical(fs::path {executable}, ec);
      const fs::path exe = (!ec && !canon_exec.empty()) ? canon_exec : fs::path {executable};
      const fs::path bundle_dir = exe.parent_path().parent_path().parent_path();
      if (bundle_dir.extension() == ".app" && fs::is_directory(bundle_dir, ec)) {
        bundle_path = bundle_dir.string();
      }
    }

    // 3. Fire `open -g -j` immediately (asynchronously) so LaunchServices spawns Vibepollo via
    //    `launch job demand` even while `gui/<uid>` is in `on-demand-only mode` (which defers
    //    `launchctl kickstart` until TAL finishes), and keep `kickstart` as a backup retry.
    pid_t open_pid = -1;
    auto reap_open = [&open_pid]() {
      if (open_pid > 0) {
        int status = 0;
        if (::waitpid(open_pid, &status, WNOHANG) == open_pid) {
          open_pid = -1;
        }
      }
    };

    const auto wake_start = std::chrono::steady_clock::now();
    const auto wake_deadline = wake_start + 10s;
    auto next_kickstart = wake_start + 1500ms;
    bool open_launched = false;

    while (std::chrono::steady_clock::now() < wake_deadline) {
      reap_open();
      if (lock_held_at(owner_lock)) {
        break;
      }
      const auto now = std::chrono::steady_clock::now();
      if (!open_launched && !bundle_path.empty()) {
        open_pid = spawn_quiet({"/bin/launchctl", "asuser", uid_str, "/usr/bin/open", "-g", "-j", bundle_path});
        open_launched = true;
      }
      if (service_ready && now >= next_kickstart) {
        (void) run_quiet({"/bin/launchctl", "kickstart", loginscreen_service});
        next_kickstart = now + 1000ms;
      }
      std::this_thread::sleep_for(25ms);
    }

    // Avoid leaving an unawaited `open` child if we finished early (launchd reaps orphans on exit,
    // and we don't want launchd to signal `open` mid-IPC while `open_pid` is still active unless
    // Vibepollo is already running and holding `owner_lock`).
    if (open_pid > 0 && !lock_held_at(owner_lock)) {
      const auto drain_deadline = std::chrono::steady_clock::now() + 2s;
      while (open_pid > 0 && std::chrono::steady_clock::now() < drain_deadline) {
        reap_open();
        if (lock_held_at(owner_lock)) {
          break;
        }
        std::this_thread::sleep_for(50ms);
      }
    }
    return 0;
  }

  bool is_login_agent() {
    // launchd names the job it started in XPC_SERVICE_NAME. Restarting from the menu bar
    // re-executes in place, so it survives that too.
    return is_smappservice_launch_agent() || is_loginscreen_launch_agent();
  }

  bool loginscreen_agent_enabled() {
    std::error_code ec;
    return fs::is_regular_file(fs::path {loginscreen_plist_path}, ec) && !ec;
  }

  bool opens_at_login() {
    @autoreleasepool {
      if (@available(macOS 13.0, *)) {
        return [SMAppService mainAppService].status == SMAppServiceStatusEnabled ||
               login_agent().status == SMAppServiceStatusEnabled;
      }
      return false;
    }
  }

  int run_loginscreen_agent_helper(int argc, char *argv[]) {
    if (argc >= 2 && std::string_view {argv[1]} == remove_loginscreen_agent_arg) {
      if (geteuid() != 0) {
        std::fprintf(stderr, "Vibepollo: removing the login-screen agent requires root.\n");
        return 1;
      }
      ::unlink(std::string {loginscreen_plist_path}.c_str());
      ::unlink(std::string {loginwindow_handoff_lock_path}.c_str());
      std::error_code ec;
      fs::remove_all(fs::path {loginwindow_runtime_root}, ec);
      return 0;
    }

    if (argc < 4 || std::string_view {argv[1]} != install_loginscreen_agent_arg) {
      return 2;
    }
    if (geteuid() != 0) {
      std::fprintf(stderr, "Vibepollo: installing the login-screen agent requires root.\n");
      return 1;
    }

    const std::string owner_cfg_dir = argv[2];
    const std::string executable_path = argv[3];
    if (owner_cfg_dir.empty() || executable_path.empty() || executable_path.front() != '/') {
      return 2;
    }

    const std::string plist_xml = build_loginscreen_agent_plist_xml(owner_cfg_dir, executable_path);
    return write_root_plist_atomic(fs::path {loginscreen_plist_path}, plist_xml) ? 0 : 1;
  }

  bool set_loginscreen_agent_enabled(bool enabled) {
    char executable[2048];
    uint32_t exec_size = sizeof(executable);
    if (_NSGetExecutablePath(executable, &exec_size) != 0) {
      return loginscreen_agent_enabled();
    }
    std::error_code ec;
    const std::string canon_exec = fs::weakly_canonical(fs::path {executable}, ec).string();
    const std::string &exe = (!ec && !canon_exec.empty()) ? canon_exec : std::string {executable};
    const std::string cfg_dir = appdata().string();

    using AuthRef = struct AuthorizationOpaqueRef *;
    struct AuthItem {
      const char *name;
      std::size_t valueLength;
      void *value;
      std::uint32_t flags;
    };
    struct AuthRights {
      std::uint32_t count;
      AuthItem *items;
    };
    using CreateFn = OSStatus (*)(const AuthRights *, const AuthRights *, std::uint32_t, AuthRef *);
    using FreeFn = OSStatus (*)(AuthRef, std::uint32_t);
    using ExecFn = OSStatus (*)(AuthRef, const char *, std::uint32_t, char *const *, FILE **);

    void *sec = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY | RTLD_LOCAL);
    if (!sec) {
      BOOST_LOG(warning) << "Unable to load Security.framework for administrator prompt"sv;
      return loginscreen_agent_enabled();
    }
    const auto auth_create = reinterpret_cast<CreateFn>(dlsym(sec, "AuthorizationCreate"));
    const auto auth_free = reinterpret_cast<FreeFn>(dlsym(sec, "AuthorizationFree"));
    const auto auth_exec = reinterpret_cast<ExecFn>(dlsym(sec, "AuthorizationExecuteWithPrivileges"));
    if (!auth_create || !auth_free || !auth_exec) {
      dlclose(sec);
      return loginscreen_agent_enabled();
    }

    AuthItem right {"system.privilege.admin", 0, nullptr, 0};
    AuthRights rights {1, &right};
    constexpr std::uint32_t kAuthFlags = (1u << 0) | (1u << 1) | (1u << 4);  // InteractionAllowed | ExtendRights | PreAuthorize
    AuthRef auth = nullptr;
    if (auth_create(&rights, nullptr, kAuthFlags, &auth) != errSecSuccess || !auth) {
      dlclose(sec);
      return loginscreen_agent_enabled();
    }

    std::string arg_install {install_loginscreen_agent_arg};
    std::string arg_remove {remove_loginscreen_agent_arg};
    std::vector<char *> helper_args;
    if (enabled) {
      helper_args = {
        const_cast<char *>(arg_install.c_str()),
        const_cast<char *>(cfg_dir.c_str()),
        const_cast<char *>(exe.c_str()),
        nullptr
      };
    } else {
      helper_args = {
        const_cast<char *>(arg_remove.c_str()),
        nullptr
      };
    }

    FILE *pipe_fp = nullptr;
    const OSStatus exec_status = auth_exec(auth, exe.c_str(), 0, helper_args.data(), &pipe_fp);
    if (pipe_fp) {
      char buf[128];
      while (std::fgets(buf, sizeof(buf), pipe_fp) != nullptr) {}
      std::fclose(pipe_fp);
    }
    if (exec_status == errSecSuccess) {
      for (int i = 0; i < 40 && loginscreen_agent_enabled() != enabled; ++i) {
        std::this_thread::sleep_for(25ms);
      }
    }
    auth_free(auth, 0);
    dlclose(sec);

    return loginscreen_agent_enabled();
  }

  namespace {
    std::atomic<bool> g_native_settings_window_visible {false};
    std::mutex g_restart_override_mutex;
    std::string g_restart_executable_override;

    fs::path reopen_route_marker_path() {
      return appdata() / ".reopen_ui_route";
    }

    int run_with_stdin(const std::vector<std::string> &args, std::string_view stdin_payload, const std::vector<std::string> &extra_env = {}) {
      int in_pipe[2] = {-1, -1};
      if (::pipe(in_pipe) != 0) {
        return -1;
      }
      posix_spawn_file_actions_t actions;
      posix_spawn_file_actions_init(&actions);
      posix_spawn_file_actions_adddup2(&actions, in_pipe[0], STDIN_FILENO);
      posix_spawn_file_actions_addclose(&actions, in_pipe[0]);
      posix_spawn_file_actions_addclose(&actions, in_pipe[1]);

      std::vector<char *> argv;
      argv.reserve(args.size() + 1);
      for (const auto &arg : args) {
        argv.push_back(const_cast<char *>(arg.c_str()));
      }
      argv.push_back(nullptr);

      std::vector<std::string> merged_env;
      for (char **ep = *_NSGetEnviron(); ep != nullptr && *ep != nullptr; ++ep) {
        merged_env.emplace_back(*ep);
      }
      for (const auto &kv : extra_env) {
        merged_env.push_back(kv);
      }
      std::vector<char *> envp;
      envp.reserve(merged_env.size() + 1);
      for (auto &e : merged_env) {
        envp.push_back(e.data());
      }
      envp.push_back(nullptr);

      pid_t pid = -1;
      const int spawn_rc = posix_spawn(&pid, argv[0], &actions, nullptr, argv.data(), envp.data());
      posix_spawn_file_actions_destroy(&actions);
      ::close(in_pipe[0]);

      if (spawn_rc != 0) {
        ::close(in_pipe[1]);
        return -1;
      }

      if (!stdin_payload.empty()) {
        (void) ::write(in_pipe[1], stdin_payload.data(), stdin_payload.size());
      }
      ::close(in_pipe[1]);

      int status = 0;
      while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
      return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
    }

    bool resolve_running_app_bundle(fs::path &out_bundle, std::string &out_reason) {
      char executable[2048];
      uint32_t exec_size = sizeof(executable);
      if (_NSGetExecutablePath(executable, &exec_size) != 0) {
        out_reason = "not_app_bundle";
        return false;
      }
      std::error_code ec;
      const fs::path canon_exec = fs::weakly_canonical(fs::path {executable}, ec);
      const fs::path exe = (!ec && !canon_exec.empty()) ? canon_exec : fs::path {executable};
      const fs::path macos_dir = exe.parent_path();
      const fs::path contents_dir = macos_dir.parent_path();
      const fs::path bundle_dir = contents_dir.parent_path();
      if (macos_dir.filename() != "MacOS" ||
          contents_dir.filename() != "Contents" ||
          bundle_dir.extension() != ".app" ||
          !fs::is_directory(bundle_dir, ec)) {
        out_reason = "not_app_bundle";
        return false;
      }

      const std::string bundle_str = bundle_dir.string();
      if (bundle_str.starts_with("/Volumes/")) {
        out_reason = "read_only_bundle";
        out_bundle = bundle_dir;
        return false;
      }

      struct statvfs vfs {};
      if (::statvfs(bundle_str.c_str(), &vfs) == 0 && (vfs.f_flag & ST_RDONLY) != 0) {
        out_reason = "read_only_bundle";
        out_bundle = bundle_dir;
        return false;
      }

      out_bundle = bundle_dir;
      out_reason.clear();
      return true;
    }

    bool extract_bundle_signing_identity(const fs::path &bundle_path, std::string &out_bundle_id, std::string &out_team_id) {
      @autoreleasepool {
        out_bundle_id.clear();
        out_team_id.clear();

        NSURL *bundle_url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:bundle_path.c_str()]];
        if (bundle_url == nil) {
          return false;
        }

        SecStaticCodeRef static_code = nullptr;
        if (SecStaticCodeCreateWithPath((__bridge CFURLRef) bundle_url, kSecCSDefaultFlags, &static_code) != errSecSuccess || !static_code) {
          return false;
        }

        CFDictionaryRef signing_info = nullptr;
        const OSStatus copy_status = SecCodeCopySigningInformation(static_code, kSecCSSigningInformation, &signing_info);
        CFRelease(static_code);
        if (copy_status != errSecSuccess || !signing_info) {
          return false;
        }

        if (const auto id_ref = static_cast<CFStringRef>(CFDictionaryGetValue(signing_info, kSecCodeInfoIdentifier));
            id_ref && CFGetTypeID(id_ref) == CFStringGetTypeID()) {
          const NSString *ns_id = (__bridge NSString *) id_ref;
          if (ns_id.UTF8String) {
            out_bundle_id = ns_id.UTF8String;
          }
        }
        if (const auto team_ref = static_cast<CFStringRef>(CFDictionaryGetValue(signing_info, kSecCodeInfoTeamIdentifier));
            team_ref && CFGetTypeID(team_ref) == CFStringGetTypeID()) {
          const NSString *ns_team = (__bridge NSString *) team_ref;
          if (ns_team.UTF8String) {
            out_team_id = ns_team.UTF8String;
          }
        }
        CFRelease(signing_info);
        return !out_bundle_id.empty();
      }
    }

    bool verify_candidate_bundle(const fs::path &candidate_app, const std::string &expected_team_id, std::string &out_detail) {
      std::error_code ec;
      const fs::path candidate_exe = candidate_app / "Contents" / "MacOS" / PROJECT_NAME;
      if (!fs::is_directory(candidate_app, ec) || !fs::is_regular_file(candidate_exe, ec)) {
        out_detail = "Missing executable inside mounted app bundle.";
        return false;
      }

      if (run({"/usr/bin/codesign", "--verify", "--deep", "--strict", candidate_app.string()}) != 0) {
        out_detail = "Code signature verification failed for update bundle.";
        return false;
      }

      std::string candidate_id;
      std::string candidate_team;
      if (!extract_bundle_signing_identity(candidate_app, candidate_id, candidate_team)) {
        out_detail = "Unable to inspect code signing identity of update bundle.";
        return false;
      }

      if (candidate_id != PROJECT_FQDN) {
        out_detail = "Bundle identifier mismatch (" + candidate_id + ").";
        return false;
      }

      if (!expected_team_id.empty() && candidate_team != expected_team_id) {
        out_detail = "Developer Team ID mismatch (" + (candidate_team.empty() ? std::string("unsigned/ad-hoc") : candidate_team) + ").";
        return false;
      }

      return true;
    }

    bool atomic_replace_app_bundle(
      const fs::path &source_app,
      const fs::path &target_app,
      std::string &out_detail,
      const update_progress_cb_t &progress_cb = {}
    ) {
      std::error_code ec;
      const fs::path parent = target_app.parent_path();
      if (parent.empty() || !fs::is_directory(parent, ec)) {
        out_detail = "Target parent directory does not exist.";
        return false;
      }

      struct stat orig_st {};
      const bool had_orig_stat = (::stat(target_app.c_str(), &orig_st) == 0);

      const fs::path staging = parent / (".Vibepollo-staging-" + std::to_string(::getpid()) + ".app");
      fs::remove_all(staging, ec);
      auto cleanup_staging = util::fail_guard([&]() {
        std::error_code rm_ec;
        fs::remove_all(staging, rm_ec);
      });

      if (progress_cb) {
        progress_cb(820, "copying"sv);
      }
      if (run({"/usr/bin/ditto", source_app.string(), staging.string()}) != 0) {
        out_detail = "Failed to stage updated application bundle via ditto.";
        return false;
      }

      (void) run({"/usr/bin/xattr", "-rd", "com.apple.quarantine", staging.string()});

      if (::geteuid() == 0 && had_orig_stat) {
        const std::string owner_spec = std::to_string(orig_st.st_uid) + ":" + std::to_string(orig_st.st_gid);
        (void) run({"/usr/sbin/chown", "-R", owner_spec, staging.string()});
      }

      if (progress_cb) {
        progress_cb(880, "verifying_signature"sv);
      }
      if (run({"/usr/bin/codesign", "--verify", "--deep", "--strict", staging.string()}) != 0) {
        out_detail = "Staged application bundle failed strict code signature verification.";
        return false;
      }

      if (progress_cb) {
        progress_cb(920, "replacing"sv);
      }
      if (!macos_update_handoff::swap_staged_app_bundle_in_place(staging, target_app, out_detail)) {
        return false;
      }
      cleanup_staging.disable();
      return true;
    }

    void emit_updater_armed_and_close_pipe() {
      std::fwrite(
        macos_update_handoff::updater_armed_token.data(),
        1,
        macos_update_handoff::updater_armed_token.size(),
        stdout
      );
      std::fputc('\n', stdout);
      std::fflush(stdout);
      const int devnull = ::open("/dev/null", O_WRONLY | O_CLOEXEC);
      if (devnull >= 0) {
        (void) ::dup2(devnull, STDOUT_FILENO);
        ::close(devnull);
      } else {
        ::close(STDOUT_FILENO);
      }
    }

    void wait_for_instance_lock_release(const std::chrono::milliseconds timeout) {
      const fs::path lock_path = appdata() / "vibepollo.lock";
      const auto deadline = std::chrono::steady_clock::now() + timeout;
      while (std::chrono::steady_clock::now() < deadline) {
        const int fd = ::open(lock_path.c_str(), O_RDONLY | O_CLOEXEC);
        if (fd < 0) {
          return;
        }
        const bool unlocked = (::flock(fd, LOCK_EX | LOCK_NB) == 0);
        ::close(fd);
        if (unlocked) {
          return;
        }
        std::this_thread::sleep_for(50ms);
      }
    }

    bool spawn_detached_executable(const fs::path &exe_path) {
      posix_spawnattr_t attr;
      if (posix_spawnattr_init(&attr) != 0) {
        return false;
      }
      posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT);

      posix_spawn_file_actions_t actions;
      if (posix_spawn_file_actions_init(&actions) != 0) {
        posix_spawnattr_destroy(&attr);
        return false;
      }
      posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
      posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
      posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

      std::string exe_str = exe_path.string();
      char *argv[] = {exe_str.data(), nullptr};
      pid_t child_pid = -1;
      const int rc = posix_spawn(&child_pid, exe_str.c_str(), &actions, &attr, argv, *_NSGetEnviron());
      posix_spawn_file_actions_destroy(&actions);
      posix_spawnattr_destroy(&attr);
      return rc == 0 && child_pid > 0;
    }

    void launch_updated_app_bundle(
      const fs::path &target_app,
      const bool reopen_ui,
      const std::optional<uid_t> as_uid = std::nullopt
    ) {
      (void) run({
        "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister",
        "-f",
        target_app.string()
      });

      const auto open_argv = macos_update_handoff::build_relaunch_open_argv(target_app.string(), reopen_ui, as_uid);
      if (run(open_argv) == 0) {
        return;
      }

      if (!as_uid.has_value()) {
        (void) spawn_detached_executable(target_app / "Contents" / "MacOS" / PROJECT_NAME);
      }
    }

    bool clone_bundle_for_runner(
      const fs::path &src_app,
      fs::path &out_runner_dir,
      fs::path &out_runner_app,
      std::string &out_detail
    ) {
      char runner_template[] = "/private/tmp/vibepollo-upd-runner-XXXXXX";
      char *runner_raw = ::mkdtemp(runner_template);
      if (!runner_raw) {
        out_detail = "Unable to allocate temporary updater runner directory.";
        return false;
      }
      out_runner_dir = fs::path {runner_raw};
      out_runner_app = out_runner_dir / (std::string(PROJECT_NAME) + ".app");

      // Prefer instant zero-copy APFS clone; fall back to ditto if /Applications is on another volume.
      if (run({"/bin/cp", "-cR", src_app.string(), out_runner_app.string()}) != 0) {
        std::error_code rm_ec;
        fs::remove_all(out_runner_app, rm_ec);
        if (run({"/usr/bin/ditto", src_app.string(), out_runner_app.string()}) != 0) {
          fs::remove_all(out_runner_dir, rm_ec);
          out_runner_dir.clear();
          out_runner_app.clear();
          out_detail = "Failed to stage out-of-process updater runner.";
          return false;
        }
      }
      return true;
    }

    bool spawn_detached_updater_and_wait_armed(
      const std::vector<std::string> &args,
      std::string &out_detail
    ) {
      if (args.empty()) {
        out_detail = "Empty updater command.";
        return false;
      }

      int ready_pipe[2] = {-1, -1};
      if (::pipe(ready_pipe) != 0) {
        out_detail = "Unable to allocate updater readiness pipe.";
        return false;
      }
      (void) ::fcntl(ready_pipe[0], F_SETFD, FD_CLOEXEC);

      posix_spawnattr_t attr;
      if (posix_spawnattr_init(&attr) != 0) {
        ::close(ready_pipe[0]);
        ::close(ready_pipe[1]);
        out_detail = "Unable to initialize updater spawn attributes.";
        return false;
      }
      posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT);

      posix_spawn_file_actions_t actions;
      if (posix_spawn_file_actions_init(&actions) != 0) {
        posix_spawnattr_destroy(&attr);
        ::close(ready_pipe[0]);
        ::close(ready_pipe[1]);
        out_detail = "Unable to initialize updater file actions.";
        return false;
      }
      posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
      posix_spawn_file_actions_adddup2(&actions, ready_pipe[1], STDOUT_FILENO);
      posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

      std::vector<char *> argv;
      argv.reserve(args.size() + 1);
      for (const auto &arg : args) {
        argv.push_back(const_cast<char *>(arg.c_str()));
      }
      argv.push_back(nullptr);

      pid_t child_pid = -1;
      const int spawn_rc = posix_spawn(&child_pid, argv[0], &actions, &attr, argv.data(), *_NSGetEnviron());
      posix_spawn_file_actions_destroy(&actions);
      posix_spawnattr_destroy(&attr);
      ::close(ready_pipe[1]);

      if (spawn_rc != 0 || child_pid <= 0) {
        ::close(ready_pipe[0]);
        out_detail = "Failed to spawn out-of-process updater helper.";
        return false;
      }

      std::string output;
      bool armed = false;
      const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds {5};
      while (std::chrono::steady_clock::now() < deadline) {
        const auto rem_ms = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - std::chrono::steady_clock::now()).count();
        struct pollfd pfd {};
        pfd.fd = ready_pipe[0];
        pfd.events = POLLIN | POLLHUP;
        const int prc = ::poll(&pfd, 1, static_cast<int>(std::max<long long>(1, rem_ms)));
        if (prc < 0) {
          if (errno == EINTR) {
            continue;
          }
          break;
        }
        if (prc == 0) {
          break;
        }
        char buf[256];
        const ssize_t n = ::read(ready_pipe[0], buf, sizeof(buf));
        if (n <= 0) {
          break;
        }
        output.append(buf, static_cast<std::size_t>(n));
        if (output.find(macos_update_handoff::updater_armed_token) != std::string::npos) {
          armed = true;
          break;
        }
      }
      ::close(ready_pipe[0]);

      if (!armed) {
        int status = 0;
        (void) ::waitpid(child_pid, &status, WNOHANG);
        out_detail = "Out-of-process updater helper did not arm in time.";
        return false;
      }
      return true;
    }
  }  // namespace

  extern "C" void vibepollo_set_macos_native_ui_visible(bool visible) {
    g_native_settings_window_visible.store(visible, std::memory_order_relaxed);
  }

  bool is_native_settings_window_visible() {
    return g_native_settings_window_visible.load(std::memory_order_relaxed);
  }

  void set_pending_reopen_ui_route(std::string_view route) {
    if (is_loginwindow_session()) {
      return;
    }
    std::error_code ec;
    fs::create_directories(appdata(), ec);
    const fs::path marker = reopen_route_marker_path();
    ::unlink(marker.c_str());
    if (route.empty()) {
      return;
    }
    const int fd = ::open(marker.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd >= 0) {
      (void) ::write(fd, route.data(), route.size());
      ::fchmod(fd, 0600);
      ::close(fd);
    }
  }

  std::string consume_pending_reopen_ui_route() {
    const fs::path marker = reopen_route_marker_path();
    std::error_code ec;
    if (!fs::is_regular_file(marker, ec) || ec) {
      return {};
    }
    std::ifstream in(marker, std::ios::binary);
    std::string route;
    if (in) {
      std::getline(in, route);
    }
    ::unlink(marker.c_str());
    while (!route.empty() && (route.back() == '\r' || route.back() == '\n' || route.back() == ' ')) {
      route.pop_back();
    }
    return route;
  }

  bool can_self_update_macos_bundle(std::string *out_bundle_path, std::string *out_reason) {
    fs::path bundle;
    std::string reason;
    const bool ok = resolve_running_app_bundle(bundle, reason);
    if (out_bundle_path) {
      *out_bundle_path = bundle.string();
    }
    if (out_reason) {
      *out_reason = reason;
    }
    return ok;
  }

  int run_macos_update_helper(int argc, char *argv[]) {
    if (argc < 4 || std::string_view {argv[1]} != install_update_arg) {
      return 2;
    }
    if (::geteuid() != 0) {
      std::fprintf(stderr, "Vibepollo: installing an application update requires administrator privileges.\n");
      return 1;
    }

    const fs::path src_app {argv[2]};
    const fs::path dst_app {argv[3]};
    std::error_code ec;
    if (!macos_update_handoff::is_valid_app_bundle_path(src_app) ||
        !macos_update_handoff::is_valid_app_bundle_path(dst_app) ||
        !fs::is_directory(src_app, ec) || !fs::is_directory(dst_app, ec)) {
      std::fprintf(stderr, "Vibepollo: invalid update helper bundle paths.\n");
      return 2;
    }

    std::string current_id;
    std::string current_team;
    (void) extract_bundle_signing_identity(dst_app, current_id, current_team);

    std::string detail;
    if (!verify_candidate_bundle(src_app, current_team, detail)) {
      std::fprintf(stderr, "Vibepollo: update verification failed: %s\n", detail.c_str());
      return 1;
    }

    // Legacy 4-argument immediate replacement mode (kept for backward compatibility).
    if (argc < 9) {
      if (!atomic_replace_app_bundle(src_app, dst_app, detail)) {
        std::fprintf(stderr, "Vibepollo: update replacement failed: %s\n", detail.c_str());
        return 1;
      }

      std::fputs("VIBEPOLLO_UPDATE_OK\n", stdout);
      std::fflush(stdout);
      return 0;
    }

    // Sparkle-style deferred out-of-process privileged mode:
    //   --macos-install-update <staging_app> <target_app> <parent_pid> <stage_dir> <runner_dir> <launch_uid> <reopen_flag>
    ::signal(SIGPIPE, SIG_IGN);
    ::signal(SIGHUP, SIG_IGN);

    const pid_t parent_pid = static_cast<pid_t>(std::strtol(argv[4], nullptr, 10));
    const fs::path stage_dir {argv[5]};
    const fs::path runner_dir {argv[6]};
    const uid_t launch_uid = static_cast<uid_t>(std::strtoul(argv[7], nullptr, 10));
    const bool reopen_ui = (std::string_view {argv[8]} == "1");

    if (!macos_update_handoff::is_valid_finish_update_request(parent_pid, src_app, dst_app, runner_dir) ||
        !macos_update_handoff::is_safe_temp_cleanup_dir(stage_dir, macos_update_handoff::stage_dir_prefix)) {
      std::fprintf(stderr, "Vibepollo: invalid deferred privileged update parameters.\n");
      return 2;
    }

    const int kq = macos_update_handoff::attach_pid_exit_kqueue(parent_pid);
    emit_updater_armed_and_close_pipe();

    auto cleanup_temps = util::fail_guard([&]() {
      std::error_code rm_ec;
      fs::remove_all(stage_dir, rm_ec);
      fs::remove_all(runner_dir, rm_ec);
    });

    if (!macos_update_handoff::wait_pid_exit_kqueue(kq, parent_pid, std::chrono::seconds {20})) {
      return 1;
    }

    // Allow any exiting standby LaunchAgent to finish closing vibepollo.lock.
    std::this_thread::sleep_for(150ms);

    (void) atomic_replace_app_bundle(src_app, dst_app, detail);
    launch_updated_app_bundle(dst_app, reopen_ui, launch_uid);
    return 0;
  }

  int run_macos_finish_update_helper(int argc, char *argv[]) {
    // --macos-finish-update <parent_pid> <staging_app> <target_app> <runner_dir> <reopen_flag>
    if (argc < 7 || std::string_view {argv[1]} != finish_update_arg) {
      return 2;
    }

    ::signal(SIGPIPE, SIG_IGN);
    ::signal(SIGHUP, SIG_IGN);

    const pid_t parent_pid = static_cast<pid_t>(std::strtol(argv[2], nullptr, 10));
    const fs::path staging_app {argv[3]};
    const fs::path target_app {argv[4]};
    const fs::path runner_dir {argv[5]};
    const bool reopen_ui = (std::string_view {argv[6]} == "1");

    std::error_code ec;
    if (!macos_update_handoff::is_valid_finish_update_request(parent_pid, staging_app, target_app, runner_dir) ||
        !fs::is_directory(staging_app, ec) || !fs::is_directory(target_app, ec)) {
      return 2;
    }

    const int kq = macos_update_handoff::attach_pid_exit_kqueue(parent_pid);
    emit_updater_armed_and_close_pipe();

    auto cleanup_runner = util::fail_guard([&]() {
      std::error_code rm_ec;
      fs::remove_all(runner_dir, rm_ec);
    });

    if (!macos_update_handoff::wait_pid_exit_kqueue(kq, parent_pid, std::chrono::seconds {20})) {
      std::error_code rm_ec;
      fs::remove_all(staging_app, rm_ec);
      return 1;
    }

    wait_for_instance_lock_release(std::chrono::seconds {2});

    std::string detail;
    if (!macos_update_handoff::swap_staged_app_bundle_in_place(staging_app, target_app, detail)) {
      std::error_code rm_ec;
      fs::remove_all(staging_app, rm_ec);
    }

    launch_updated_app_bundle(target_app, reopen_ui);
    return 0;
  }

  bool install_macos_update_dmg(
    const std::string &dmg_path,
    std::string &out_error_code,
    std::string &out_error_detail,
    const update_progress_cb_t &progress_cb,
    const bool reopen_settings_ui
  ) {
    out_error_code.clear();
    out_error_detail.clear();

    auto report_progress = [&](int permille, std::string_view stage) {
      if (progress_cb) {
        progress_cb(permille, stage);
      }
    };

    if (is_loginwindow_session()) {
      out_error_code = "install_failed";
      out_error_detail = "Updates cannot be installed from the pre-login session.";
      return false;
    }

    fs::path target_app;
    std::string bundle_reason;
    if (!resolve_running_app_bundle(target_app, bundle_reason)) {
      out_error_code = bundle_reason.empty() ? "not_app_bundle" : bundle_reason;
      out_error_detail = "Vibepollo must be running from a writable .app bundle (such as /Applications/Vibepollo.app).";
      return false;
    }

    std::error_code ec;
    if (!fs::is_regular_file(dmg_path, ec) || ec) {
      out_error_code = "download_failed";
      out_error_detail = "Downloaded disk image is missing.";
      return false;
    }

    std::string running_bundle_id;
    std::string running_team_id;
    (void) extract_bundle_signing_identity(target_app, running_bundle_id, running_team_id);

    char mnt_template[] = "/private/tmp/vibepollo-upd-mnt-XXXXXX";
    char *mnt_raw = ::mkdtemp(mnt_template);
    if (!mnt_raw) {
      out_error_code = "install_failed";
      out_error_detail = "Unable to allocate temporary mount directory.";
      return false;
    }
    const fs::path mnt_dir {mnt_raw};
    bool mounted = false;
    auto detach_dmg = [&]() {
      if (mounted) {
        (void) run({"/usr/bin/hdiutil", "detach", mnt_dir.string(), "-force", "-quiet"});
        mounted = false;
      }
      std::error_code rm_ec;
      fs::remove(mnt_dir, rm_ec);
    };
    auto unmount_guard = util::fail_guard(detach_dmg);

    report_progress(680, "mounting"sv);
    const int attach_rc = run_with_stdin(
      {"/usr/bin/hdiutil", "attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mnt_dir.string(), dmg_path},
      "y\n",
      {"PAGER=cat"}
    );
    if (attach_rc != 0) {
      out_error_code = "install_failed";
      out_error_detail = "Failed to mount update disk image.";
      return false;
    }
    mounted = true;

    fs::path mounted_app = mnt_dir / (std::string(PROJECT_NAME) + ".app");
    if (!fs::is_directory(mounted_app, ec)) {
      for (const auto &entry : fs::directory_iterator(mnt_dir, ec)) {
        if (!ec && entry.is_directory() && entry.path().extension() == ".app") {
          mounted_app = entry.path();
          break;
        }
      }
    }

    report_progress(750, "verifying_signature"sv);
    if (!verify_candidate_bundle(mounted_app, running_team_id, out_error_detail)) {
      out_error_code = "signature_invalid";
      return false;
    }

    const bool writable_direct =
      (::access(target_app.parent_path().c_str(), W_OK) == 0 && ::access(target_app.c_str(), W_OK) == 0);

    // Stage the verified bundle on disk WITHOUT modifying the running target_app bundle.
    fs::path stage_dir;
    fs::path staging_app;
    if (writable_direct) {
      staging_app = target_app.parent_path() / (".Vibepollo-staging-" + std::to_string(::getpid()) + ".app");
      fs::remove_all(staging_app, ec);
    } else {
      char stage_template[] = "/private/tmp/vibepollo-upd-stage-XXXXXX";
      char *stage_raw = ::mkdtemp(stage_template);
      if (!stage_raw) {
        out_error_code = "install_failed";
        out_error_detail = "Unable to allocate temporary staging directory.";
        return false;
      }
      stage_dir = fs::path {stage_raw};
      staging_app = stage_dir / (std::string(PROJECT_NAME) + ".app");
    }

    auto cleanup_staging = util::fail_guard([&]() {
      std::error_code rm_ec;
      if (!stage_dir.empty()) {
        fs::remove_all(stage_dir, rm_ec);
      } else if (!staging_app.empty()) {
        fs::remove_all(staging_app, rm_ec);
      }
    });

    report_progress(820, "copying"sv);
    if (run({"/usr/bin/ditto", mounted_app.string(), staging_app.string()}) != 0) {
      out_error_code = "install_failed";
      out_error_detail = "Failed to stage updated application bundle via ditto.";
      return false;
    }

    (void) run({"/usr/bin/xattr", "-rd", "com.apple.quarantine", staging_app.string()});

    // Unmount DMG promptly now that the bundle is staged locally.
    detach_dmg();
    unmount_guard.disable();

    report_progress(880, "verifying_signature"sv);
    if (!verify_candidate_bundle(staging_app, running_team_id, out_error_detail)) {
      out_error_code = "signature_invalid";
      return false;
    }

    // Clone the verified new bundle into an isolated runner directory so the out-of-process
    // updater executes from an untouched signed Mach-O while staging_app swaps with target_app.
    fs::path runner_dir;
    fs::path runner_app;
    if (!clone_bundle_for_runner(staging_app, runner_dir, runner_app, out_error_detail)) {
      out_error_code = "install_failed";
      return false;
    }
    auto cleanup_runner = util::fail_guard([&]() {
      std::error_code rm_ec;
      if (!runner_dir.empty()) {
        fs::remove_all(runner_dir, rm_ec);
      }
    });

    const fs::path runner_exe = runner_app / "Contents" / "MacOS" / PROJECT_NAME;
    const pid_t self_pid = ::getpid();

    report_progress(920, "replacing"sv);
    if (writable_direct) {
      const std::vector<std::string> helper_args {
        runner_exe.string(),
        std::string {finish_update_arg},
        std::to_string(self_pid),
        staging_app.string(),
        target_app.string(),
        runner_dir.string(),
        reopen_settings_ui ? "1" : "0"
      };
      if (!spawn_detached_updater_and_wait_armed(helper_args, out_error_detail)) {
        out_error_code = "install_failed";
        return false;
      }
    } else {
      using AuthRef = struct AuthorizationOpaqueRef *;
      struct AuthItem {
        const char *name;
        std::size_t valueLength;
        void *value;
        std::uint32_t flags;
      };
      struct AuthRights {
        std::uint32_t count;
        AuthItem *items;
      };
      using CreateFn = OSStatus (*)(const AuthRights *, const AuthRights *, std::uint32_t, AuthRef *);
      using FreeFn = OSStatus (*)(AuthRef, std::uint32_t);
      using ExecFn = OSStatus (*)(AuthRef, const char *, std::uint32_t, char *const *, FILE **);

      void *sec = ::dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY | RTLD_LOCAL);
      if (!sec) {
        out_error_code = "install_failed";
        out_error_detail = "Unable to load Security.framework for administrator authorization.";
        return false;
      }
      const auto auth_create = reinterpret_cast<CreateFn>(::dlsym(sec, "AuthorizationCreate"));
      const auto auth_free = reinterpret_cast<FreeFn>(::dlsym(sec, "AuthorizationFree"));
      const auto auth_exec = reinterpret_cast<ExecFn>(::dlsym(sec, "AuthorizationExecuteWithPrivileges"));
      if (!auth_create || !auth_free || !auth_exec) {
        ::dlclose(sec);
        out_error_code = "install_failed";
        out_error_detail = "Administrator authorization APIs unavailable.";
        return false;
      }

      AuthItem right {"system.privilege.admin", 0, nullptr, 0};
      AuthRights rights {1, &right};
      constexpr std::uint32_t kAuthFlags = (1u << 0) | (1u << 1) | (1u << 4);
      AuthRef auth = nullptr;
      const OSStatus auth_rc = auth_create(&rights, nullptr, kAuthFlags, &auth);
      if (auth_rc != errSecSuccess || !auth) {
        ::dlclose(sec);
        if (auth_rc == errAuthorizationCanceled) {
          out_error_code = "auth_cancelled";
          return false;
        }
        out_error_code = "install_failed";
        out_error_detail = "Administrator authorization was denied.";
        return false;
      }

      std::string arg_install {install_update_arg};
      std::string src_str = staging_app.string();
      std::string dst_str = target_app.string();
      std::string pid_str = std::to_string(self_pid);
      std::string stage_dir_str = stage_dir.string();
      std::string runner_dir_str = runner_dir.string();
      std::string uid_str = std::to_string(::getuid());
      std::string reopen_str = reopen_settings_ui ? "1" : "0";
      std::vector<char *> helper_args {
        const_cast<char *>(arg_install.c_str()),
        const_cast<char *>(src_str.c_str()),
        const_cast<char *>(dst_str.c_str()),
        const_cast<char *>(pid_str.c_str()),
        const_cast<char *>(stage_dir_str.c_str()),
        const_cast<char *>(runner_dir_str.c_str()),
        const_cast<char *>(uid_str.c_str()),
        const_cast<char *>(reopen_str.c_str()),
        nullptr
      };

      FILE *pipe_fp = nullptr;
      const OSStatus exec_status = auth_exec(auth, runner_exe.c_str(), 0, helper_args.data(), &pipe_fp);
      bool helper_armed = false;
      if (pipe_fp) {
        char buf[256];
        while (std::fgets(buf, sizeof(buf), pipe_fp) != nullptr) {
          if (std::string_view {buf}.find(macos_update_handoff::updater_armed_token) != std::string_view::npos) {
            helper_armed = true;
            break;
          }
        }
        std::fclose(pipe_fp);
      }
      auth_free(auth, 0);
      ::dlclose(sec);

      if (exec_status == errAuthorizationCanceled) {
        out_error_code = "auth_cancelled";
        return false;
      }
      if (exec_status != errSecSuccess || !helper_armed) {
        out_error_code = "install_failed";
        out_error_detail = "Privileged out-of-process updater failed to arm.";
        return false;
      }
    }

    // Ownership of staging_app/stage_dir and runner_dir has cleanly transferred to the
    // armed out-of-process updater helper.
    cleanup_staging.disable();
    cleanup_runner.disable();

    report_progress(950, "finalizing"sv);
    return true;
  }

  bool set_opens_at_login(bool enabled) {
    @autoreleasepool {
    if (@available(macOS 13.0, *)) {
      SMAppService *main_app = [SMAppService mainAppService];
      SMAppService *legacy_agent = login_agent();
      NSError *error = nil;
      if (enabled) {
        // Register the main application as a Login Item (`SMAppService.mainAppService`) so
        // `loginwindow` / LaunchServices launches Vibepollo immediately (~0.5-3s) after sign-in,
        // avoiding `launchd`'s 60-second `on-demand-only` delay applied to LaunchAgents.
        if (main_app.status != SMAppServiceStatusEnabled && ![main_app registerAndReturnError:&error]) {
          BOOST_LOG(warning) << "Couldn't turn on Open at Login: "sv << error.localizedDescription.UTF8String;
        }

        // If the user turned Vibepollo off in System Settings, only they can turn it back on.
        if (main_app.status == SMAppServiceStatusRequiresApproval) {
          BOOST_LOG(info) << "Opening Login Items so the user can allow Vibepollo at login"sv;
          [SMAppService openSystemSettingsLoginItems];
        }

        // Remove the legacy LaunchAgent once `mainAppService` is active so launchd doesn't spawn
        // a redundant second background job 60s after login.
        if (main_app.status == SMAppServiceStatusEnabled &&
            legacy_agent.status == SMAppServiceStatusEnabled &&
            !is_smappservice_launch_agent()) {
          [legacy_agent unregisterAndReturnError:nil];
        }
        return opens_at_login();
      }

      if (main_app.status == SMAppServiceStatusEnabled && ![main_app unregisterAndReturnError:&error]) {
        BOOST_LOG(warning) << "Couldn't turn off Open at Login: "sv << error.localizedDescription.UTF8String;
        return false;
      }

      const bool replace = is_smappservice_launch_agent();
      if (legacy_agent.status == SMAppServiceStatusEnabled && ![legacy_agent unregisterAndReturnError:&error]) {
        BOOST_LOG(warning) << "Couldn't unregister legacy login agent: "sv << error.localizedDescription.UTF8String;
        return false;
      }
      if (replace) {
        launch_replacement();
      }
      return !opens_at_login();
    }

    BOOST_LOG(warning) << "Open at Login requires macOS 13 or later"sv;
    return false;
    }
  }

  namespace {
    std::atomic<int> g_instance_lock_fd {-1};
    std::atomic<bool> g_restart_requested {false};

    fs::path instance_lock_path() {
      return appdata() / "vibepollo.lock";
    }

    struct lock_record_t {
      pid_t pid = 0;
      std::string role;
    };

    lock_record_t parse_lock_record(std::string_view text) {
      lock_record_t out {};
      const auto first_non_ws = text.find_first_not_of(" \t\r\n");
      if (first_non_ws == std::string_view::npos) {
        return out;
      }
      text.remove_prefix(first_non_ws);
      char *end_ptr = nullptr;
      const long parsed = std::strtol(std::string {text}.c_str(), &end_ptr, 10);
      if (parsed > 0) {
        out.pid = static_cast<pid_t>(parsed);
      }
      const auto space = text.find_first_of(" \t");
      if (space != std::string_view::npos) {
        auto rest = text.substr(space);
        const auto role_start = rest.find_first_not_of(" \t");
        if (role_start != std::string_view::npos) {
          rest.remove_prefix(role_start);
          const auto role_end = rest.find_first_of(" \t\r\n");
          out.role = std::string {role_end == std::string_view::npos ? rest : rest.substr(0, role_end)};
        }
      }
      return out;
    }

    lock_record_t read_lock_record_fd(int fd) {
      char buf[64] = {};
      const ssize_t n = pread(fd, buf, sizeof(buf) - 1, 0);
      if (n <= 0) {
        return {};
      }
      return parse_lock_record(std::string_view {buf, static_cast<std::size_t>(n)});
    }

    void write_lock_record_fd(int fd, std::string_view role) {
      const auto record = std::to_string(getpid()) + " " + std::string {role} + "\n";
      if (ftruncate(fd, 0) != 0 || pwrite(fd, record.data(), record.size(), 0) < 0) {
        BOOST_LOG(warning) << "Couldn't record this process in "sv << instance_lock_path();
      }
    }

    // Whether another process holds the instance lock.
    bool instance_lock_held_elsewhere(bool *out_held_by_agent = nullptr) {
      if (out_held_by_agent != nullptr) {
        *out_held_by_agent = false;
      }
      int fd = open(instance_lock_path().c_str(), O_RDONLY | O_CLOEXEC);
      if (fd < 0) {
        return false;
      }
      const bool held = flock(fd, LOCK_EX | LOCK_NB) != 0;
      if (held && out_held_by_agent != nullptr) {
        const auto rec = read_lock_record_fd(fd);
        *out_held_by_agent = rec.role == "agent";
      }
      close(fd);
      return held;
    }

    void kickstart_loginscreen_agent_async() {
      const std::string service = "gui/" + std::to_string(geteuid()) + "/" + std::string {loginscreen_label};
      std::thread([service]() {
        posix_spawn_file_actions_t actions;
        posix_spawn_file_actions_init(&actions);
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
        posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

        char arg0[] = "/bin/launchctl";
        char arg1[] = "kickstart";
        std::vector<char> arg2(service.begin(), service.end());
        arg2.push_back('\0');
        char *argv[] = {arg0, arg1, arg2.data(), nullptr};

        pid_t pid = -1;
        const int rc = posix_spawn(&pid, "/bin/launchctl", &actions, nullptr, argv, *_NSGetEnviron());
        posix_spawn_file_actions_destroy(&actions);
        if (rc == 0 && pid > 0) {
          int status = 0;
          while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
        }
      }).detach();
    }

    /**
     * @brief Keeps a launchd-managed Aqua agent alive in low-overhead standby while an
     *        unmanaged `.app` copy holds `vibepollo.lock`.
     * @return `true` if this agent should exit cleanly (user quit or termination signal);
     *         `false` if the active copy exited unexpectedly and this agent took over the lock.
     */
    bool supervise_active_instance_until_exit() {
      std::error_code ec;
      fs::create_directories(appdata(), ec);
      const auto path = instance_lock_path();

      const int kq = kqueue();
      if (kq < 0) {
        BOOST_LOG(warning) << "Couldn't create kqueue for launchd standby supervision: "sv << strerror(errno);
        return true;
      }

      sigset_t block_mask;
      sigset_t old_mask;
      sigemptyset(&block_mask);
      sigaddset(&block_mask, SIGTERM);
      sigaddset(&block_mask, SIGINT);
      pthread_sigmask(SIG_BLOCK, &block_mask, &old_mask);

      struct kevent sig_events[2] {};
      EV_SET(&sig_events[0], SIGTERM, EVFILT_SIGNAL, EV_ADD | EV_ENABLE, 0, 0, nullptr);
      EV_SET(&sig_events[1], SIGINT, EVFILT_SIGNAL, EV_ADD | EV_ENABLE, 0, 0, nullptr);
      kevent(kq, sig_events, 2, nullptr, 0, nullptr);

      auto cleanup = [&]() {
        close(kq);
        pthread_sigmask(SIG_SETMASK, &old_mask, nullptr);
      };

      BOOST_LOG(info) << "Another Vibepollo instance is already running; entering launchd standby supervision for automatic crash recovery"sv;

      while (true) {
        int fd = open(path.c_str(), O_RDWR | O_CREAT | O_CLOEXEC, 0600);
        if (fd < 0) {
          BOOST_LOG(warning) << "Standby supervisor couldn't open "sv << path << ": "sv << strerror(errno);
          cleanup();
          return true;
        }

        if (flock(fd, LOCK_EX | LOCK_NB) == 0) {
          const auto prev = read_lock_record_fd(fd);
          if (prev.role == "quit") {
            BOOST_LOG(info) << "Supervised Vibepollo instance (pid="sv << prev.pid << ") exited cleanly; standby supervisor exiting"sv;
            close(fd);
            cleanup();
            return true;
          }
          if (prev.role == "restart") {
            // In-place `execv` briefly drops O_CLOEXEC flock before re-acquiring it.
            close(fd);
            bool reacquired = false;
            for (int attempt = 0; attempt < 20; ++attempt) {
              std::this_thread::sleep_for(100ms);
              if (instance_lock_held_elsewhere()) {
                reacquired = true;
                break;
              }
            }
            if (reacquired) {
              continue;
            }
            // Restart failed to come back; fall through to re-acquire and take over.
            fd = open(path.c_str(), O_RDWR | O_CREAT | O_CLOEXEC, 0600);
            if (fd < 0 || flock(fd, LOCK_EX | LOCK_NB) != 0) {
              if (fd >= 0) {
                close(fd);
              }
              continue;
            }
          }

          BOOST_LOG(warning)
            << "Supervised Vibepollo instance (pid="sv << prev.pid << ", role="sv
            << (prev.role.empty() ? "unknown"sv : std::string_view {prev.role})
            << ") exited unexpectedly; taking over under launchd supervision"sv;
          write_lock_record_fd(fd, "agent");
          g_instance_lock_fd.store(fd, std::memory_order_release);
          cleanup();
          return false;
        }

        const auto holder = read_lock_record_fd(fd);
        close(fd);

        bool watching_pid = false;
        if (holder.pid > 1 && holder.pid != getpid()) {
          struct kevent proc_ev {};
          EV_SET(&proc_ev, static_cast<uintptr_t>(holder.pid), EVFILT_PROC, EV_ADD | EV_ENABLE | EV_ONESHOT, NOTE_EXIT, 0, nullptr);
          if (kevent(kq, &proc_ev, 1, nullptr, 0, nullptr) == 0) {
            watching_pid = true;
          } else if (errno == ESRCH) {
            // Holder already exited between lock probe and EVFILT_PROC registration.
            continue;
          }
        }

        // Wait with zero busy-polling while EVFILT_PROC watches the active PID;
        // use a short fallback timeout only if PID watch couldn't be attached.
        struct timespec wait_ts {};
        wait_ts.tv_sec = watching_pid ? 30 : 1;
        wait_ts.tv_nsec = 0;

        struct kevent triggered[4] {};
        const int n = kevent(kq, nullptr, 0, triggered, 4, &wait_ts);
        for (int i = 0; i < n; ++i) {
          if (triggered[i].filter == EVFILT_SIGNAL) {
            BOOST_LOG(info) << "Standby supervisor received signal "sv << triggered[i].ident << "; exiting cleanly"sv;
            cleanup();
            return true;
          }
        }
      }
    }

    // Migrate existing installs from the legacy SMAppService LaunchAgent (which macOS delays by
    // 60s in `on-demand-only mode` after login) to `SMAppService.mainAppService` so `loginwindow`
    // launches Vibepollo immediately after sign-in just like Parsec.
    void migrate_legacy_login_agent_if_needed() {
      if (is_loginwindow_session()) {
        return;
      }
      if (@available(macOS 13.0, *)) {
        SMAppService *legacy_agent = login_agent();
        SMAppService *main_app = [SMAppService mainAppService];
        if (legacy_agent.status == SMAppServiceStatusEnabled) {
          if (main_app.status != SMAppServiceStatusEnabled) {
            NSError *reg_err = nil;
            if ([main_app registerAndReturnError:&reg_err]) {
              BOOST_LOG(info) << "Migrated Open at Login to SMAppService.mainAppService for immediate post-login startup"sv;
            } else if (reg_err != nil) {
              BOOST_LOG(warning) << "Could not migrate Open at Login to mainAppService: "sv << reg_err.localizedDescription.UTF8String;
            }
          }
          if (main_app.status == SMAppServiceStatusEnabled && !is_smappservice_launch_agent()) {
            [legacy_agent unregisterAndReturnError:nil];
          }
        }
      }
    }
  }  // namespace

  bool defer_to_login_agent() {
    if (is_loginwindow_session()) {
      return false;
    }

    migrate_legacy_login_agent_if_needed();

    if (is_smappservice_launch_agent() && loginscreen_agent_enabled()) {
      BOOST_LOG(info) << "System LaunchAgent manages Aqua and LoginWindow; legacy SMAppService agent exiting cleanly"sv;
      return true;
    }

    const bool lock_held = instance_lock_held_elsewhere();
    if (lock_held) {
      if (is_login_agent()) {
        // Stay alive in low-overhead standby so if the running `.app` copy crashes,
        // launchd supervision immediately takes over instead of leaving remote access dead.
        return supervise_active_instance_until_exit();
      }
      BOOST_LOG(info) << "Another Vibepollo instance is already running; exiting cleanly"sv;
      return true;
    }

    return false;
  }

  bool acquire_instance_lock(std::chrono::milliseconds timeout) {
    if (const int existing_fd = g_instance_lock_fd.load(std::memory_order_acquire); existing_fd >= 0) {
      write_lock_record_fd(existing_fd, is_login_agent() ? "agent" : "app");
      return true;
    }

    std::error_code ec;
    fs::create_directories(appdata(), ec);
    auto path = instance_lock_path();

    // Held until the process exits. O_CLOEXEC keeps launched apps from holding it after that, and
    // restarting from the menu bar closes it before re-executing.
    int fd = open(path.c_str(), O_RDWR | O_CREAT | O_CLOEXEC, 0600);
    if (fd < 0) {
      BOOST_LOG(warning) << "Couldn't open "sv << path << ", so not checking for other copies of Vibepollo: "sv << strerror(errno);
      return true;
    }

    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
      BOOST_LOG(info) << "Waiting for another copy of Vibepollo to quit"sv;
      auto deadline = std::chrono::steady_clock::now() + timeout;
      while (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        if (std::chrono::steady_clock::now() >= deadline) {
          close(fd);
          return false;
        }
        std::this_thread::sleep_for(100ms);
      }
    }

    g_instance_lock_fd.store(fd, std::memory_order_release);
    write_lock_record_fd(fd, is_login_agent() ? "agent" : "app");

    // If an unmanaged `.app` instance acquired the lock while the system LaunchAgent is installed,
    // wake the LaunchAgent so it stands by as a crash-recovery supervisor.
    if (!is_login_agent() && !is_loginwindow_session() && loginscreen_agent_enabled()) {
      kickstart_loginscreen_agent_async();
    }
    return true;
  }

  void mark_clean_shutdown() {
    const int fd = g_instance_lock_fd.load(std::memory_order_acquire);
    if (fd < 0) {
      return;
    }
    const bool restarting = g_restart_requested.load(std::memory_order_acquire);
    write_lock_record_fd(fd, restarting ? "restart" : "quit");
  }

  namespace {
    // A sleeping display drops out of the active list, and during a dark wake every display does.
    bool displays_awake() {
      uint32_t count = 0;
      return CGGetActiveDisplayList(0, nullptr, &count) == kCGErrorSuccess && count > 0 && !CGDisplayIsAsleep(CGMainDisplayID());
    }
  }  // namespace

  bool wake_displays(const std::chrono::milliseconds timeout) {
    if (displays_awake()) {
      return true;
    }

    // Declaring user activity finishes a dark wake and turns the displays on. Reuse the
    // tracked assertion ID per IOPMLib.h so repeated wakes update one assertion instead of
    // accumulating distinct assertion entries in powerd.
    static std::mutex wake_assertion_mutex;
    static IOPMAssertionID wake_assertion_id = kIOPMNullAssertionID;
    {
      std::lock_guard lock {wake_assertion_mutex};
      if (IOPMAssertionDeclareUserActivity(CFSTR("Vibepollo is waking the displays for a stream"), kIOPMUserActiveLocal, &wake_assertion_id) != kIOReturnSuccess) {
        BOOST_LOG(warning) << "Couldn't wake the displays for capture"sv;
        return false;
      }
    }

    // A Mac without a screen of its own (a headless Mac mini, a closed MacBook) has none to wait for.
    uint32_t online = 0;
    if (CGGetOnlineDisplayList(0, nullptr, &online) != kCGErrorSuccess || online == 0) {
      return false;
    }

    const auto start = std::chrono::steady_clock::now();
    while (!displays_awake()) {
      if (std::chrono::steady_clock::now() - start >= timeout) {
        BOOST_LOG(warning) << "Displays are still asleep after "sv << timeout.count() << " ms; capture may fail"sv;
        return false;
      }
      std::this_thread::sleep_for(50ms);
    }
    BOOST_LOG(info) << "Woke the displays for capture in "sv << std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - start).count() << " ms"sv;
    return true;
  }

  namespace {
    struct sleep_watch_t {
      io_connect_t root_port = MACH_PORT_NULL;
      IONotificationPortRef port = nullptr;
      io_object_t notifier = IO_OBJECT_NULL;
      std::function<void()> handler;
    } sleep_watch;

    void system_power_changed(void *, io_service_t, natural_t message, void *argument) {
      switch (message) {
        case kIOMessageCanSystemSleep:
          // Idle sleep: streaming holds its own assertions against it, so just answer.
          IOAllowPowerChange(sleep_watch.root_port, reinterpret_cast<intptr_t>(argument));
          break;
        case kIOMessageSystemWillSleep:
          sleep_watch.handler();
          IOAllowPowerChange(sleep_watch.root_port, reinterpret_cast<intptr_t>(argument));
          break;
        default:
          break;
      }
    }
  }  // namespace

  void on_system_will_sleep(std::function<void()> handler) {
    static std::once_flag once;
    std::call_once(once, [&handler]() {
      sleep_watch.handler = std::move(handler);
      sleep_watch.root_port = IORegisterForSystemPower(nullptr, &sleep_watch.port, system_power_changed, &sleep_watch.notifier);
      if (sleep_watch.root_port == MACH_PORT_NULL) {
        BOOST_LOG(warning) << "Couldn't watch for sleep; streams will just stop when the Mac sleeps"sv;
        return;
      }
      dispatch_queue_t sleep_queue = dispatch_queue_create("dev.vibepollo.sleep", DISPATCH_QUEUE_SERIAL);
      IONotificationPortSetDispatchQueue(sleep_watch.port, sleep_queue);
      dispatch_release(sleep_queue);
    });
  }

  namespace {
    struct lid_watch_t {
      IONotificationPortRef port = nullptr;
      io_object_t notifier = IO_OBJECT_NULL;
      bool closed = false;
      std::function<void()> closed_handler;
      std::function<void()> opened_handler;
    } lid_watch;

    void root_domain_message(void *, io_service_t, natural_t message, void *argument) {
      if (message != kIOPMMessageClamshellStateChange) {
        return;
      }
      // Also sent while the lid stays closed, when power or displays change: act on closing only.
      const bool closed = (reinterpret_cast<uintptr_t>(argument) & kClamshellStateBit) != 0;
      const bool just_closed = closed && !lid_watch.closed;
      const bool just_opened = !closed && lid_watch.closed;
      lid_watch.closed = closed;
      if (just_closed) {
        lid_watch.closed_handler();
      } else if (just_opened) {
        BOOST_LOG(info) << "The lid was opened"sv;
        lid_watch.opened_handler();
      }
    }
  }  // namespace

  bool lid_closed() {
    const io_service_t root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"));
    if (root == IO_OBJECT_NULL) {
      return false;
    }
    const CFTypeRef state = IORegistryEntryCreateCFProperty(root, CFSTR("AppleClamshellState"), kCFAllocatorDefault, 0);
    IOObjectRelease(root);
    const bool closed = state == kCFBooleanTrue;
    if (state != nullptr) {
      CFRelease(state);
    }
    return closed;
  }

  void watch_lid(std::function<void()> closed, std::function<void()> opened) {
    static std::once_flag once;
    std::call_once(once, [&closed, &opened]() {
      const io_service_t root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"));
      if (root == IO_OBJECT_NULL) {
        return;
      }
      lid_watch.closed = lid_closed();
      lid_watch.closed_handler = std::move(closed);
      lid_watch.opened_handler = std::move(opened);
      lid_watch.port = IONotificationPortCreate(kIOMainPortDefault);
      dispatch_queue_t lid_queue = dispatch_queue_create("dev.vibepollo.lid", DISPATCH_QUEUE_SERIAL);
      IONotificationPortSetDispatchQueue(lid_watch.port, lid_queue);
      dispatch_release(lid_queue);
      if (IOServiceAddInterestNotification(lid_watch.port, root, kIOGeneralInterest, root_domain_message, nullptr, &lid_watch.notifier) != KERN_SUCCESS) {
        BOOST_LOG(warning) << "Couldn't watch the lid; closing it won't end streams"sv;
        IONotificationPortDestroy(lid_watch.port);
        lid_watch.port = nullptr;
      }
      IOObjectRelease(root);
    });
  }

  std::unique_ptr<deinit_t> init() {
    if (is_loginwindow_session()) {
      ensure_appkit_session();
      dispatch_async(dispatch_get_main_queue(), ^{
        if (TISInputSourceRef ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()) {
          TISSelectInputSource(ascii);
          CFRelease(ascii);
        }
      });
      // Pre-login LoginWindow sessions have no interactive TCC approval dialogs; rely on the
      // system-level TCC entries already granted to the signed app bundle.
      screen_capture_allowed = true;
      return std::make_unique<deinit_t>();
    }

    // Remote mouse and keyboard input is posted as synthetic events, which macOS only delivers
    // for apps allowed under Privacy & Security > Accessibility. Streaming works without it.
    const bool can_post_events = CGPreflightPostEventAccess();
    if (!can_post_events) {
      BOOST_LOG(warning) << "No accessibility permission; remote mouse and keyboard input will be ignored"sv;
      BOOST_LOG(warning) << "Please allow it in 'System Settings' -> 'Privacy & Security'"sv;
    }

    // This will generate a warning about CGPreflightScreenCaptureAccess and
    // CGRequestScreenCaptureAccess being unavailable before macOS 10.15, but
    // we have a guard to prevent it from being called on those earlier systems.
    // Unfortunately the supported way to silence this warning, using @available,
    // produces linker errors for __isPlatformVersionAtLeast, so we have to use
    // a different method.
    // We also ignore "tautological-pointer-compare" because when compiling with
    // Xcode 12.2 and later, these functions are not weakly linked and will never
    // be null, and therefore generate this warning. Since we are weakly linking
    // when compiling with earlier Xcode versions, the check for null is
    // necessary, and so we ignore the warning.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunguarded-availability-new"
#pragma clang diagnostic ignored "-Wtautological-pointer-compare"
    if ([[NSProcessInfo processInfo] isOperatingSystemAtLeastVersion:((NSOperatingSystemVersion) {10, 15, 0})] &&
        // Double check that these weakly-linked symbols have been loaded:
        CGPreflightScreenCaptureAccess != nullptr && CGRequestScreenCaptureAccess != nullptr &&
        !CGPreflightScreenCaptureAccess()) {
      BOOST_LOG(error) << "No screen capture permission!"sv;
      BOOST_LOG(error) << "Please allow it in 'System Settings' -> 'Privacy & Security', then restart Vibepollo"sv;
      // Asking ScreenCaptureKit shows the system prompt and lists the app under Privacy & Security.
      // CGRequestScreenCaptureAccess() no longer does either on current macOS.
      // macOS shows one privacy prompt at a time, so Accessibility waits for the next launch,
      // which allowing screen recording needs anyway (macOS offers to quit and reopen).
      [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *, NSError *) {
      }];
      return nullptr;
    }
#pragma clang diagnostic pop
    if (!can_post_events) {
      CGRequestPostEventAccess();
    }
    // Record that we determined that we have the screen capture permission.
    screen_capture_allowed = true;
    return std::make_unique<deinit_t>();
  }

  fs::path appdata() {
    if (is_loginwindow_session()) {
      const fs::path runtime_home {loginwindow_runtime_root};
      return services::home_config_root(std::optional<fs::path> {runtime_home}, runtime_home);
    }
    const char *homedir = getenv("HOME");
    if (homedir == nullptr || homedir[0] == '\0') {
      if (const auto *pw = getpwuid(geteuid()); pw != nullptr && pw->pw_dir != nullptr) {
        homedir = pw->pw_dir;
      } else {
        homedir = "/tmp";
      }
    }

    return services::home_config_root(std::optional<fs::path> {fs::path {homedir}}, fs::path {homedir});
  }

  using ifaddr_t = util::safe_ptr<ifaddrs, freeifaddrs>;

  ifaddr_t get_ifaddrs() {
    ifaddrs *p {nullptr};

    getifaddrs(&p);

    return ifaddr_t {p};
  }

  std::string from_sockaddr(const sockaddr *const ip_addr) {
    char data[INET6_ADDRSTRLEN] = {};

    auto family = ip_addr->sa_family;
    if (family == AF_INET6) {
      inet_ntop(AF_INET6, &((sockaddr_in6 *) ip_addr)->sin6_addr, data, INET6_ADDRSTRLEN);
    } else if (family == AF_INET) {
      inet_ntop(AF_INET, &((sockaddr_in *) ip_addr)->sin_addr, data, INET_ADDRSTRLEN);
    }

    return std::string {data};
  }

  std::pair<std::uint16_t, std::string> from_sockaddr_ex(const sockaddr *const ip_addr) {
    char data[INET6_ADDRSTRLEN] = {};

    auto family = ip_addr->sa_family;
    std::uint16_t port = 0;
    if (family == AF_INET6) {
      inet_ntop(AF_INET6, &((sockaddr_in6 *) ip_addr)->sin6_addr, data, INET6_ADDRSTRLEN);
      port = ((sockaddr_in6 *) ip_addr)->sin6_port;
    } else if (family == AF_INET) {
      inet_ntop(AF_INET, &((sockaddr_in *) ip_addr)->sin_addr, data, INET_ADDRSTRLEN);
      port = ((sockaddr_in *) ip_addr)->sin_port;
    }

    return {port, std::string {data}};
  }

  std::string get_mac_address(const std::string_view &address) {
    auto ifaddrs = get_ifaddrs();

    for (auto pos = ifaddrs.get(); pos != nullptr; pos = pos->ifa_next) {
      if (pos->ifa_addr && address == from_sockaddr(pos->ifa_addr)) {
        BOOST_LOG(verbose) << "Looking for MAC of "sv << pos->ifa_name;

        struct ifaddrs *ifap, *ifaptr;
        unsigned char *ptr;
        std::string mac_address;

        if (getifaddrs(&ifap) == 0) {
          for (ifaptr = ifap; ifaptr != nullptr; ifaptr = (ifaptr)->ifa_next) {
            if (!strcmp((ifaptr)->ifa_name, pos->ifa_name) && (((ifaptr)->ifa_addr)->sa_family == AF_LINK)) {
              ptr = (unsigned char *) LLADDR((struct sockaddr_dl *) (ifaptr)->ifa_addr);
              char buff[100];

              snprintf(buff, sizeof(buff), "%02x:%02x:%02x:%02x:%02x:%02x", *ptr, *(ptr + 1), *(ptr + 2), *(ptr + 3), *(ptr + 4), *(ptr + 5));
              mac_address = buff;
              break;
            }
          }

          freeifaddrs(ifap);

          if (ifaptr != nullptr) {
            BOOST_LOG(verbose) << "Found MAC of "sv << pos->ifa_name << ": "sv << mac_address;
            return mac_address;
          }
        }
      }
    }

    BOOST_LOG(warning) << "Unable to find MAC address for "sv << address;
    return "00:00:00:00:00:00"s;
  }

  // TODO: return actual IP
  std::string get_local_ip_for_gateway() {
    return "";
  }

  bp::child run_command(bool elevated, bool interactive, const std::string &cmd, boost::filesystem::path &working_dir, const bp::environment &env, FILE *file, std::error_code &ec, bp::group *group) {
    (void) elevated;
    (void) interactive;
    ec.clear();

    std::vector<std::string> parts;
    try {
      parts = boost::program_options::split_unix(cmd);
    } catch (...) {
    }

    if (parts.empty()) {
      ec = std::make_error_code(std::errc::invalid_argument);
      return bp::child();
    }

    auto exe_path = v2::filesystem::path(parts.front());
    // Only PATH-search when there's no directory component (e.g., "foo" not "./foo" or "../foo")
    if (!exe_path.is_absolute() && exe_path.parent_path().empty()) {
      exe_path = v2::environment::find_executable(exe_path);
    }

    if (exe_path.empty()) {
      ec = std::make_error_code(std::errc::no_such_file_or_directory);
      return bp::child();
    }

    std::vector<std::string> args;
    if (parts.size() > 1) {
      args.assign(parts.begin() + 1, parts.end());
    }

    v2::process_stdio stdio {};
    stdio.in = nullptr;
    if (file) {
      stdio.out = file;
      stdio.err = file;
    } else {
      stdio.out = nullptr;
      stdio.err = nullptr;
    }

    auto env_init = env.to_process_environment();
    boost::asio::system_executor exec;

    try {
      if (group) {
        if (!working_dir.empty()) {
          auto start = v2::process_start_dir(v2::filesystem::path(working_dir.string()));
          auto proc = v2::process(exec, exe_path, args, start, stdio, env_init, bp::detail::posix_group_initer {group});
          return bp::child(std::move(proc));
        }
        auto proc = v2::process(exec, exe_path, args, stdio, env_init, bp::detail::posix_group_initer {group});
        return bp::child(std::move(proc));
      }

      if (!working_dir.empty()) {
        auto start = v2::process_start_dir(v2::filesystem::path(working_dir.string()));
        auto proc = v2::process(exec, exe_path, args, start, stdio, env_init);
        return bp::child(std::move(proc));
      }
      auto proc = v2::process(exec, exe_path, args, stdio, env_init);
      return bp::child(std::move(proc));
    } catch (const std::system_error &e) {
      ec = e.code();
      return bp::child();
    } catch (...) {
      ec = std::make_error_code(std::errc::invalid_argument);
      return bp::child();
    }
  }

  /**
   * @brief Open a url in the default web browser.
   * @param url The url to open.
   */
  void open_url(const std::string &url) {
    @autoreleasepool {
      NSString *ns_url_str = [NSString stringWithUTF8String:url.c_str()];
      NSURL *ns_url = ns_url_str ? [NSURL URLWithString:ns_url_str] : nil;
      if (ns_url != nil && [[NSWorkspace sharedWorkspace] openURL:ns_url]) {
        BOOST_LOG(info) << "Opened url ["sv << url << "]"sv;
      } else {
        BOOST_LOG(warning) << "Couldn't open url ["sv << url << "]"sv;
      }
    }
  }

  void adjust_thread_priority(thread_priority_e priority) {
    qos_class_t mac_priority;

    switch (priority) {
      case thread_priority_e::low:
        mac_priority = QOS_CLASS_UTILITY;
        break;
      case thread_priority_e::normal:
        mac_priority = QOS_CLASS_DEFAULT;
        break;
      case thread_priority_e::high:
        mac_priority = QOS_CLASS_USER_INITIATED;
        break;
      case thread_priority_e::critical:
        mac_priority = QOS_CLASS_USER_INTERACTIVE;
        break;
      default:
        BOOST_LOG(error) << "Unknown thread priority: "sv << (int) priority;
        return;
    }

    // https://github.com/apple/darwin-libpthread/blob/main/include/sys/qos.h
    pthread_set_qos_class_self_np(mac_priority, 0);

    if (priority == thread_priority_e::critical) {
      mach_timebase_info_data_t tb {};
      if (mach_timebase_info(&tb) == KERN_SUCCESS && tb.numer > 0) {
        const auto ns_to_abs = [&](std::uint64_t ns) -> std::uint32_t {
          return static_cast<std::uint32_t>((ns * tb.denom) / tb.numer);
        };
        thread_time_constraint_policy_data_t policy {};
        policy.period = ns_to_abs(8'333'333);       // 120 Hz cadence (8.33 ms)
        policy.computation = ns_to_abs(5'000'000);  // 5.0 ms RT compute budget (prevents mid-frame demotion)
        policy.constraint = ns_to_abs(8'000'000);   // 8.0 ms deadline within one 120 Hz VSync
        policy.preemptible = TRUE;
        thread_policy_set(
          pthread_mach_thread_np(pthread_self()),
          THREAD_TIME_CONSTRAINT_POLICY,
          reinterpret_cast<thread_policy_t>(&policy),
          THREAD_TIME_CONSTRAINT_POLICY_COUNT
        );
      }
    }
  }

  void set_thread_name(std::string_view name) {
    std::string thread_name {name};
    pthread_setname_np(thread_name.c_str());
  }

  void enable_mouse_keys() {
    // Unimplemented
  }

  void streaming_will_start() {
    // Nothing to do
  }

  void streaming_will_stop() {
    // Nothing to do
  }

  void restart_on_exit() {
    std::string override_exe;
    {
      std::lock_guard lock {g_restart_override_mutex};
      override_exe = g_restart_executable_override;
    }

    char executable[2048];
    if (!override_exe.empty() && override_exe.size() < sizeof(executable)) {
      std::memcpy(executable, override_exe.c_str(), override_exe.size() + 1);
    } else {
      uint32_t size = sizeof(executable);
      if (_NSGetExecutablePath(executable, &size) < 0) {
        BOOST_LOG(fatal) << "NSGetExecutablePath() failed (required buffer size: "sv << size << ')';
        return;
      }
    }

    // Use POSIX_SPAWN_SETEXEC | POSIX_SPAWN_CLOEXEC_DEFAULT instead of closing every fd in
    // user space before execv(). System frameworks (SQLite, CoreAudio, libdispatch, XPC) keep
    // guarded fds open at atexit() time, and calling close() on them crashes with EXC_GUARD /
    // GUARD_TYPE_FD. Letting the kernel close non-inherited fds during exec avoids touching
    // guarded fds while still closing ASIO sockets and other non-O_CLOEXEC descriptors.
    posix_spawnattr_t attr;
    if (const int rc = posix_spawnattr_init(&attr); rc != 0) {
      BOOST_LOG(fatal) << "posix_spawnattr_init() failed: "sv << rc << " ("sv << strerror(rc) << ')';
      return;
    }
    if (const int rc = posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETEXEC | POSIX_SPAWN_CLOEXEC_DEFAULT); rc != 0) {
      BOOST_LOG(fatal) << "posix_spawnattr_setflags() failed: "sv << rc << " ("sv << strerror(rc) << ')';
      posix_spawnattr_destroy(&attr);
      return;
    }

    posix_spawn_file_actions_t actions;
    if (const int rc = posix_spawn_file_actions_init(&actions); rc != 0) {
      BOOST_LOG(fatal) << "posix_spawn_file_actions_init() failed: "sv << rc << " ("sv << strerror(rc) << ')';
      posix_spawnattr_destroy(&attr);
      return;
    }

    for (const int fd : {STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO}) {
      if (fcntl(fd, F_GETFD) != -1) {
        if (const int rc = posix_spawn_file_actions_addinherit_np(&actions, fd); rc != 0) {
          BOOST_LOG(warning) << "posix_spawn_file_actions_addinherit_np("sv << fd << ") failed: "sv << rc;
        }
      }
    }

    // Re-exec ourselves in place with the same arguments and environment
    pid_t pid = 0;
    const int rc = posix_spawn(&pid, executable, &actions, &attr, lifetime::get_argv(), *_NSGetEnviron());
    BOOST_LOG(fatal) << "posix_spawn(POSIX_SPAWN_SETEXEC) failed: "sv << rc << " ("sv << strerror(rc) << ')';
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attr);
  }

  void restart() {
    // Gracefully clean up and restart ourselves instead of exiting
    if (!g_restart_requested.exchange(true, std::memory_order_acq_rel)) {
      atexit(restart_on_exit);
    }
    lifetime::exit_sunshine(0, true);
  }

  void finish_macos_update_exit() {
    // Exit normally with status 0 without registering atexit(restart_on_exit) or marking
    // "restart" in vibepollo.lock. The armed out-of-process updater waits via kqueue for
    // this PID to exit completely, performs the atomic bundle swap, and relaunches via open(1).
    lifetime::exit_sunshine(0, true);
  }

  int set_env(const std::string &name, const std::string &value) {
    return services::process_environment().set(name, value);
  }

  int unset_env(const std::string &name) {
    return services::process_environment().unset(name);
  }

  bool request_process_group_exit(std::uintptr_t native_handle) {
    if (killpg((pid_t) native_handle, SIGTERM) == 0 || errno == ESRCH) {
      BOOST_LOG(debug) << "Successfully sent SIGTERM to process group: "sv << native_handle;
      return true;
    } else {
      BOOST_LOG(warning) << "Unable to send SIGTERM to process group ["sv << native_handle << "]: "sv << errno;
      return false;
    }
  }

  bool process_group_running(std::uintptr_t native_handle) {
    return waitpid(-((pid_t) native_handle), nullptr, WNOHANG) >= 0;
  }

  struct sockaddr_in to_sockaddr(boost::asio::ip::address_v4 address, uint16_t port) {
    struct sockaddr_in saddr_v4 = {};

    saddr_v4.sin_family = AF_INET;
    saddr_v4.sin_port = htons(port);

    auto addr_bytes = address.to_bytes();
    memcpy(&saddr_v4.sin_addr, addr_bytes.data(), sizeof(saddr_v4.sin_addr));

    return saddr_v4;
  }

  struct sockaddr_in6 to_sockaddr(boost::asio::ip::address_v6 address, uint16_t port) {
    struct sockaddr_in6 saddr_v6 = {};

    saddr_v6.sin6_family = AF_INET6;
    saddr_v6.sin6_port = htons(port);
    saddr_v6.sin6_scope_id = address.scope_id();

    auto addr_bytes = address.to_bytes();
    memcpy(&saddr_v6.sin6_addr, addr_bytes.data(), sizeof(saddr_v6.sin6_addr));

    return saddr_v6;
  }

  extern "C" {
    struct msghdr_x {
      void *msg_name;
      socklen_t msg_namelen;
      struct iovec *msg_iov;
      int msg_iovlen;
      void *msg_control;
      socklen_t msg_controllen;
      int msg_flags;
      size_t msg_datalen;
    };

    ssize_t sendmsg_x(int s, const struct msghdr_x *msgp, u_int cnt, int flags);
  }

  // On multi-homed Macs where wired `en0` (e.g. 192.168.1.209) and Wi-Fi `en1` (e.g. 192.168.1.214)
  // share the same IPv4 subnet on a wildcard `0.0.0.0` UDP socket, passing `ipi_ifindex = 0` in
  // `IP_PKTINFO` lets XNU's unscoped route lookup pick `en1` (when `en1` has a lower link index
  // than `en0`), transmitting 100% of 120fps RTP packets out of the Mac's Wi-Fi radio instead of
  // wired Ethernet! Resolve and pin the exact outbound `ifindex` matching `src_addr` (preferring `en0`).
  unsigned int resolve_ipv4_outbound_ifindex(in_addr_t src_addr) {
    if (src_addr == 0) {
      return 0;
    }
    struct cache_entry_t {
      in_addr_t addr {};
      unsigned int ifindex {};
    };
    static std::mutex cache_mutex;
    static std::chrono::steady_clock::time_point last_refresh {};
    static std::vector<cache_entry_t> entries;

    const auto now = std::chrono::steady_clock::now();
    std::lock_guard lock {cache_mutex};
    if (entries.empty() || (now - last_refresh) >= std::chrono::seconds(5)) {
      entries.clear();
      last_refresh = now;
      ifaddrs *ifaddr = nullptr;
      if (getifaddrs(&ifaddr) == 0 && ifaddr) {
        // Insert `en0` first if multiple interfaces ever alias.
        for (int pass = 0; pass < 2; ++pass) {
          for (auto *ifa = ifaddr; ifa != nullptr; ifa = ifa->ifa_next) {
            if (!ifa->ifa_addr || !ifa->ifa_name || !(ifa->ifa_flags & IFF_UP) || ifa->ifa_addr->sa_family != AF_INET) {
              continue;
            }
            const bool is_en0 = (std::strcmp(ifa->ifa_name, "en0") == 0);
            if ((pass == 0) != is_en0) {
              continue;
            }
            const in_addr_t a = reinterpret_cast<const sockaddr_in *>(ifa->ifa_addr)->sin_addr.s_addr;
            const unsigned int idx = if_nametoindex(ifa->ifa_name);
            if (a != 0 && idx != 0) {
              entries.push_back({a, idx});
            }
          }
        }
        freeifaddrs(ifaddr);
      }
    }
    for (const auto &e : entries) {
      if (e.addr == src_addr) {
        return e.ifindex;
      }
    }
    return 0;
  }

  socklen_t populate_pktinfo_cmsg(
    void *cmbuf,
    const socklen_t cmbuf_capacity,
    const boost::asio::ip::address &source_address,
    const boost::asio::ip::address &target_address
  ) {
    if (source_address.is_unspecified()) {
      return 0;
    }
    struct msghdr cmsg_template = {};
    cmsg_template.msg_control = cmbuf;
    cmsg_template.msg_controllen = cmbuf_capacity;
    auto *pktinfo_cm = CMSG_FIRSTHDR(&cmsg_template);
    if (!pktinfo_cm) {
      return 0;
    }

    if (target_address.is_v6()) {
      if (source_address.is_v6()) {
        const auto src_v6 = source_address.to_v6();
        if (!src_v6.is_v4_mapped()) {
          struct in6_pktinfo pktInfo {};
          const struct sockaddr_in6 saddr_v6 = to_sockaddr(src_v6, 0);
          pktInfo.ipi6_addr = saddr_v6.sin6_addr;
          pktInfo.ipi6_ifindex = saddr_v6.sin6_scope_id;

          pktinfo_cm->cmsg_level = IPPROTO_IPV6;
          pktinfo_cm->cmsg_type = IPV6_PKTINFO;
          pktinfo_cm->cmsg_len = CMSG_LEN(sizeof(pktInfo));
          std::memcpy(CMSG_DATA(pktinfo_cm), &pktInfo, sizeof(pktInfo));
          return CMSG_SPACE(sizeof(pktInfo));
        }
      }
      return 0;
    }

    boost::asio::ip::address_v4 src_v4;
    if (source_address.is_v4()) {
      src_v4 = source_address.to_v4();
    } else if (source_address.is_v6() && source_address.to_v6().is_v4_mapped()) {
      src_v4 = boost::asio::ip::make_address_v4(boost::asio::ip::v4_mapped, source_address.to_v6());
    } else {
      return 0;
    }
    if (src_v4.is_unspecified()) {
      return 0;
    }

    struct in_pktinfo pktInfo {};
    const struct sockaddr_in saddr_v4 = to_sockaddr(src_v4, 0);
    pktInfo.ipi_spec_dst = saddr_v4.sin_addr;
    pktInfo.ipi_ifindex = resolve_ipv4_outbound_ifindex(saddr_v4.sin_addr.s_addr);

    pktinfo_cm->cmsg_level = IPPROTO_IP;
    pktinfo_cm->cmsg_type = IP_PKTINFO;
    pktinfo_cm->cmsg_len = CMSG_LEN(sizeof(pktInfo));
    std::memcpy(CMSG_DATA(pktinfo_cm), &pktInfo, sizeof(pktInfo));
    return CMSG_SPACE(sizeof(pktInfo));
  }

  bool wait_for_send_buffer_space(
    int sockfd,
    const std::function<bool()> &send_cancelled,
    std::optional<std::chrono::steady_clock::time_point> &retry_deadline
  ) {
    constexpr auto max_wait = std::chrono::milliseconds(25);
    const auto start = std::chrono::steady_clock::now();
    if (!retry_deadline) {
      retry_deadline = start + max_wait;
    }
    const auto deadline = *retry_deadline;
    if (start >= deadline) {
      return false;
    }
    while (true) {
      if (send_cancelled && send_cancelled()) {
        return false;
      }
      const auto now = std::chrono::steady_clock::now();
      if (now >= deadline) {
        return false;
      }
      const int timeout_ms = std::max(
        1,
        static_cast<int>(std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now).count())
      );
      struct pollfd pfd {};
      pfd.fd = sockfd;
      pfd.events = POLLOUT;
      const int pr = poll(&pfd, 1, std::min(timeout_ms, 5));
      if (pr > 0) {
        if (std::chrono::steady_clock::now() - now < std::chrono::microseconds(100)) {
          std::this_thread::sleep_for(std::chrono::microseconds(200));
        }
        return true;
      }
      if (pr < 0 && errno != EINTR) {
        BOOST_LOG(warning) << "poll() failed: "sv << errno;
        return false;
      }
    }
  }

  bool send_batch(batched_send_info_t &send_info) {
    if (send_info.block_count == 0) {
      return true;
    }

    auto sockfd = (int) send_info.native_socket;

    struct sockaddr_in taddr_v4 = {};
    struct sockaddr_in6 taddr_v6 = {};
    void *msg_name = nullptr;
    socklen_t msg_namelen = 0;
    if (send_info.target_address.is_v6()) {
      taddr_v6 = to_sockaddr(send_info.target_address.to_v6(), send_info.target_port);
      msg_name = &taddr_v6;
      msg_namelen = sizeof(taddr_v6);
    } else {
      taddr_v4 = to_sockaddr(send_info.target_address.to_v4(), send_info.target_port);
      msg_name = &taddr_v4;
      msg_namelen = sizeof(taddr_v4);
    }

    union {
      char buf[std::max(CMSG_SPACE(sizeof(struct in_pktinfo)), CMSG_SPACE(sizeof(struct in6_pktinfo)))];
      struct cmsghdr alignment;
    } cmbuf {};

    const socklen_t cmbuflen = populate_pktinfo_cmsg(
      cmbuf.buf,
      sizeof(cmbuf.buf),
      send_info.source_address,
      send_info.target_address
    );

    constexpr size_t MAX_CHUNK = 64;
    std::array<struct msghdr_x, MAX_CHUNK> msgs {};
    std::array<struct iovec, MAX_CHUNK * 2> iovs {};

    size_t blocks_sent = 0;
    std::optional<std::chrono::steady_clock::time_point> retry_deadline;
    while (blocks_sent < send_info.block_count) {
      if (send_info.send_cancelled && send_info.send_cancelled()) {
        send_info.allow_fallback = (blocks_sent == 0);
        return false;
      }

      const size_t chunk = std::min(send_info.block_count - blocks_sent, MAX_CHUNK);
      size_t iov_idx = 0;
      for (size_t i = 0; i < chunk; ++i) {
        const size_t block_idx = send_info.block_offset + blocks_sent + i;
        auto &m = msgs[i];
        m = {};
        m.msg_name = msg_name;
        m.msg_namelen = msg_namelen;
        m.msg_iov = &iovs[iov_idx];
        m.msg_iovlen = send_info.headers ? 2 : 1;
        m.msg_control = cmbuflen > 0 ? cmbuf.buf : nullptr;
        m.msg_controllen = cmbuflen;

        if (send_info.headers) {
          iovs[iov_idx].iov_base = (void *) &send_info.headers[block_idx * send_info.header_size];
          iovs[iov_idx].iov_len = send_info.header_size;
          ++iov_idx;
        }
        auto payload_desc = send_info.buffer_for_payload_offset(static_cast<ptrdiff_t>(block_idx * send_info.payload_size));
        iovs[iov_idx].iov_base = (void *) payload_desc.buffer;
        iovs[iov_idx].iov_len = send_info.payload_size;
        ++iov_idx;
      }

      const ssize_t sent = sendmsg_x(sockfd, msgs.data(), static_cast<u_int>(chunk), 0);
      if (sent < 0) {
        if (errno == EINTR) {
          continue;
        }
        if (errno == EAGAIN || errno == EWOULDBLOCK || errno == ENOBUFS) {
          if (!wait_for_send_buffer_space(sockfd, send_info.send_cancelled, retry_deadline)) {
            send_info.allow_fallback = false;
            return false;
          }
          continue;
        }
        if (blocks_sent == 0 && (errno == ENOSYS || errno == EINVAL || errno == EOPNOTSUPP)) {
          send_info.allow_fallback = true;
          return false;
        }
        BOOST_LOG(warning) << "sendmsg_x() failed: "sv << errno;
        send_info.allow_fallback = false;
        return false;
      }
      if (sent == 0) {
        send_info.allow_fallback = (blocks_sent == 0);
        return false;
      }

      blocks_sent += static_cast<size_t>(sent);
      retry_deadline.reset();
    }

    return true;
  }

  bool send(send_info_t &send_info) {
    auto sockfd = (int) send_info.native_socket;
    struct msghdr msg = {};

    // Convert the target address into a sockaddr
    struct sockaddr_in taddr_v4 = {};
    struct sockaddr_in6 taddr_v6 = {};
    if (send_info.target_address.is_v6()) {
      taddr_v6 = to_sockaddr(send_info.target_address.to_v6(), send_info.target_port);

      msg.msg_name = (struct sockaddr *) &taddr_v6;
      msg.msg_namelen = sizeof(taddr_v6);
    } else {
      taddr_v4 = to_sockaddr(send_info.target_address.to_v4(), send_info.target_port);

      msg.msg_name = (struct sockaddr *) &taddr_v4;
      msg.msg_namelen = sizeof(taddr_v4);
    }

    union {
      char buf[std::max(CMSG_SPACE(sizeof(struct in_pktinfo)), CMSG_SPACE(sizeof(struct in6_pktinfo)))];
      struct cmsghdr alignment;
    } cmbuf {};

    const socklen_t cmbuflen = populate_pktinfo_cmsg(
      cmbuf.buf,
      sizeof(cmbuf.buf),
      send_info.source_address,
      send_info.target_address
    );

    struct iovec iovs[2] = {};
    int iovlen = 0;
    if (send_info.header) {
      iovs[iovlen].iov_base = (void *) send_info.header;
      iovs[iovlen].iov_len = send_info.header_size;
      iovlen++;
    }
    iovs[iovlen].iov_base = (void *) send_info.payload;
    iovs[iovlen].iov_len = send_info.payload_size;
    iovlen++;

    msg.msg_iov = iovs;
    msg.msg_iovlen = iovlen;
    msg.msg_control = cmbuflen > 0 ? cmbuf.buf : nullptr;
    msg.msg_controllen = cmbuflen;

    std::optional<std::chrono::steady_clock::time_point> retry_deadline;
    for (;;) {
      if (send_info.send_cancelled && send_info.send_cancelled()) {
        return false;
      }
      const ssize_t bytes_sent = sendmsg(sockfd, &msg, 0);
      if (bytes_sent >= 0) {
        return true;
      }
      if (errno == EINTR) {
        continue;
      }
      if (errno == EAGAIN || errno == EWOULDBLOCK || errno == ENOBUFS) {
        if (!wait_for_send_buffer_space(sockfd, send_info.send_cancelled, retry_deadline)) {
          return false;
        }
        continue;
      }
      BOOST_LOG(warning) << "sendmsg() failed: "sv << errno;
      return false;
    }
  }

  namespace {
    std::mutex g_qos_ref_mutex;
    std::unordered_map<int, int> g_qos_socket_ref_counts;
  }  // namespace

  class qos_t: public deinit_t {
  public:
    qos_t(int sockfd, std::vector<std::tuple<int, int, int>> options):
        sockfd(sockfd),
        options(std::move(options)) {
      std::lock_guard lock {g_qos_ref_mutex};
      ++g_qos_socket_ref_counts[sockfd];
    }

    virtual ~qos_t() {
      bool should_reset = false;
      {
        std::lock_guard lock {g_qos_ref_mutex};
        auto it = g_qos_socket_ref_counts.find(sockfd);
        if (it != g_qos_socket_ref_counts.end() && --it->second <= 0) {
          g_qos_socket_ref_counts.erase(it);
          should_reset = true;
        }
      }
      if (should_reset) {
        for (const auto &tuple : options) {
          auto reset_val = std::get<2>(tuple);
          if (setsockopt(sockfd, std::get<0>(tuple), std::get<1>(tuple), &reset_val, sizeof(reset_val)) < 0 &&
              errno != EBADF && errno != ENOTSOCK) {
            BOOST_LOG(warning) << "Failed to reset option: "sv << errno;
          }
        }
      }
    }

  private:
    int sockfd;
    std::vector<std::tuple<int, int, int>> options;
  };

  /**
   * @brief Enables QoS on the given socket for traffic to the specified destination.
   * @param native_socket The native socket handle.
   * @param address The destination address for traffic sent on this socket.
   * @param port The destination port for traffic sent on this socket.
   * @param data_type The type of traffic sent on this socket.
   * @param dscp_tagging Specifies whether to enable DSCP tagging on outgoing traffic.
   */
  std::unique_ptr<deinit_t> enable_socket_qos(uintptr_t native_socket, boost::asio::ip::address &address, uint16_t port, qos_data_type_e data_type, bool dscp_tagging) {
    int sockfd = (int) native_socket;
    std::vector<std::tuple<int, int, int>> reset_options;

    // We can use SO_NET_SERVICE_TYPE to set link-layer prioritization without DSCP tagging
    int service_type = 0;
    switch (data_type) {
      case qos_data_type_e::video:
        service_type = NET_SERVICE_TYPE_VI;
        break;
      case qos_data_type_e::audio:
        service_type = NET_SERVICE_TYPE_VO;
        break;
      default:
        BOOST_LOG(error) << "Unknown traffic type: "sv << (int) data_type;
        break;
    }

    if (service_type) {
      if (setsockopt(sockfd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &service_type, sizeof(service_type)) == 0) {
        // Reset SO_NET_SERVICE_TYPE to best-effort when QoS is disabled
        reset_options.emplace_back(std::make_tuple(SOL_SOCKET, SO_NET_SERVICE_TYPE, NET_SERVICE_TYPE_BE));
      } else {
        BOOST_LOG(error) << "Failed to set SO_NET_SERVICE_TYPE: "sv << errno;
      }
    }

    // Set DSCP (when requested) and L4S ECN `ECT(1)` (0x01, RFC 9331) on outgoing video UDP
    // packets so Apple/L4S-capable Wi-Fi APs and clients apply low-latency AQM without drops.
    const int ecn_bits = (data_type == qos_data_type_e::video) ? 0x01 : 0x00;
    int dscp = 0;
    if (dscp_tagging) {
      // The specific DSCP values here are chosen to be consistent with Windows,
      // except that we use CS6 instead of CS7 for audio traffic.
      switch (data_type) {
        case qos_data_type_e::video:
          dscp = 40;
          break;
        case qos_data_type_e::audio:
          dscp = 48;
          break;
        default:
          BOOST_LOG(error) << "Unknown traffic type: "sv << (int) data_type;
          break;
      }
    }

    const int tos = (dscp << 2) | ecn_bits;
    if (tos != 0) {
      const int level = address.is_v6() ? IPPROTO_IPV6 : IPPROTO_IP;
      const int option = address.is_v6() ? IPV6_TCLASS : IP_TOS;
      if (setsockopt(sockfd, level, option, &tos, sizeof(tos)) == 0) {
        reset_options.emplace_back(std::make_tuple(level, option, 0));
      } else {
        BOOST_LOG(error) << "Failed to set TOS/TCLASS: "sv << errno;
      }
    }

    return std::make_unique<qos_t>(sockfd, reset_options);
  }

  std::string get_host_name() {
    services::function_host_name_provider_t provider {[]() -> std::optional<std::string> {
      try {
        return boost::asio::ip::host_name();
      } catch (boost::system::system_error &err) {
        BOOST_LOG(error) << "Failed to get hostname: "sv << err.what();
        return std::nullopt;
      }
    }};
    return services::host_name_or(provider);
  }

  class macos_high_precision_timer: public high_precision_timer {
  public:
    macos_high_precision_timer() {
      mach_timebase_info(&tb_);
    }

    void sleep_for(const std::chrono::nanoseconds &duration) override {
      if (duration <= 0ns) {
        return;
      }
      if (tb_.numer == 0) {
        std::this_thread::sleep_for(duration);
        return;
      }
      const auto due = std::chrono::steady_clock::now() + duration;
      constexpr auto spin_margin = 25us;
      if (duration > spin_margin) {
        const auto sleep_ns = static_cast<std::uint64_t>((duration - spin_margin).count());
        const std::uint64_t deadline = mach_absolute_time() + (sleep_ns * tb_.denom) / tb_.numer;
        mach_wait_until(deadline);
      }
      while (std::chrono::steady_clock::now() < due) {
#if defined(__aarch64__) || defined(__arm64__)
        asm volatile("yield");
#else
        std::this_thread::yield();
#endif
      }
    }

    operator bool() override {
      return true;
    }

  private:
    mach_timebase_info_data_t tb_ {};
  };

  std::unique_ptr<high_precision_timer> create_high_precision_timer() {
    return std::make_unique<macos_high_precision_timer>();
  }

  std::string
    get_clipboard() {
    if (is_loginwindow_session()) {
      return {};
    }
    @autoreleasepool {
      NSPasteboard *pb = [NSPasteboard generalPasteboard];
      if (!pb) {
        return {};
      }
      NSString *str = [pb stringForType:NSPasteboardTypeString];
      if (!str) {
        return {};
      }
      const char *utf8 = [str UTF8String];
      return utf8 ? std::string {utf8} : std::string {};
    }
  }

  bool
    set_clipboard(const std::string &content) {
    if (is_loginwindow_session()) {
      return false;
    }
    @autoreleasepool {
      NSPasteboard *pb = [NSPasteboard generalPasteboard];
      if (!pb) {
        return false;
      }
      NSString *str = [[NSString alloc] initWithBytes:content.data()
                                               length:content.size()
                                             encoding:NSUTF8StringEncoding];
      if (!str) {
        return false;
      }
      [pb clearContents];
      const BOOL ok = [pb setString:str forType:NSPasteboardTypeString];
      [str release];
      return ok == YES;
    }
  }

  std::string resolve_render_device() {
    return {};
  }
}  // namespace platf

@interface VibepolloPenHoverView: NSView
@property (nonatomic, assign) int distanceStep;
@property (nonatomic, assign) BOOL eraserMode;
@end

@implementation VibepolloPenHoverView
- (BOOL)isOpaque {
  return NO;
}

- (void)drawRect:(NSRect)dirtyRect {
  (void) dirtyRect;
  CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
  if (!ctx) {
    return;
  }
  CGContextClearRect(ctx, self.bounds);
  const CGFloat cx = NSMidX(self.bounds);
  const CGFloat cy = NSMidY(self.bounds);

  if (self.eraserMode) {
    // Windows-style hollow circular eraser tip with high-contrast dual ring.
    const CGFloat r = 5.8;
    CGContextSetRGBStrokeColor(ctx, 0.08, 0.08, 0.10, 0.88);
    CGContextSetLineWidth(ctx, 2.6);
    CGContextStrokeEllipseInRect(ctx, CGRectMake(cx - r, cy - r, r * 2.0, r * 2.0));

    CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.96);
    CGContextSetLineWidth(ctx, 1.4);
    CGContextStrokeEllipseInRect(ctx, CGRectMake(cx - r, cy - r, r * 2.0, r * 2.0));
    return;
  }

  // Subtle distance-reactive outer hover ring (tightens toward the tip as Pencil approaches glass).
  const CGFloat norm = std::clamp<CGFloat>(self.distanceStep / 8.0, 0.0, 1.0);
  if (self.distanceStep > 0) {
    const CGFloat haloR = 4.6 + norm * 3.6;
    const CGFloat haloAlpha = 0.58 - norm * 0.22;
    CGContextSetRGBStrokeColor(ctx, 0.06, 0.06, 0.08, haloAlpha * 0.55);
    CGContextSetLineWidth(ctx, 1.8);
    CGContextStrokeEllipseInRect(ctx, CGRectMake(cx - haloR, cy - haloR, haloR * 2.0, haloR * 2.0));

    CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, haloAlpha);
    CGContextSetLineWidth(ctx, 1.0);
    CGContextStrokeEllipseInRect(ctx, CGRectMake(cx - haloR, cy - haloR, haloR * 2.0, haloR * 2.0));
  }

  // Windows 11-style crisp precision stylus dot: high-contrast dark border + bright white core,
  // clearly distinct from the macOS mouse arrow and readable on both dark and light surfaces.
  const CGFloat outerR = 3.1;
  CGContextSetRGBFillColor(ctx, 0.07, 0.07, 0.09, 0.94);
  CGContextFillEllipseInRect(ctx, CGRectMake(cx - outerR, cy - outerR, outerR * 2.0, outerR * 2.0));

  const CGFloat innerR = 1.95;
  CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 0.99);
  CGContextFillEllipseInRect(ctx, CGRectMake(cx - innerR, cy - innerR, innerR * 2.0, innerR * 2.0));
}
@end

namespace {
  struct pen_hover_overlay_state_t {
    std::mutex mutex;
    bool visible = false;
    double cg_x = 0.0;
    double cg_y = 0.0;
    int distance_step = 0;
    bool eraser = false;
    bool dispatch_pending = false;
  };

  pen_hover_overlay_state_t &pen_hover_state() {
    static pen_hover_overlay_state_t s;
    return s;
  }

  void apply_pen_hover_on_main() {
    static NSWindow *sWindow = nil;
    static VibepolloPenHoverView *sView = nil;
    constexpr CGFloat kWinSize = 28.0;

    bool visible = false;
    double cg_x = 0.0;
    double cg_y = 0.0;
    int distance_step = 0;
    bool eraser = false;
    {
      auto &st = pen_hover_state();
      std::lock_guard lock(st.mutex);
      st.dispatch_pending = false;
      visible = st.visible;
      cg_x = st.cg_x;
      cg_y = st.cg_y;
      distance_step = st.distance_step;
      eraser = st.eraser;
    }

    if (!visible) {
      if (sWindow != nil) {
        if (sWindow.alphaValue > 0.0) {
          [sWindow setAlphaValue:0.0];
        }
        if (sWindow.visible) {
          [sWindow orderOut:nil];
        }
      }
      return;
    }

    platf::ensure_appkit_session();
    if (sWindow == nil) {
      NSRect rect = NSMakeRect(0, 0, kWinSize, kWinSize);
      sWindow = [[NSWindow alloc] initWithContentRect:rect
                                            styleMask:NSWindowStyleMaskBorderless
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
      [sWindow setReleasedWhenClosed:NO];
      [sWindow setOpaque:NO];
      [sWindow setBackgroundColor:NSColor.clearColor];
      [sWindow setHasShadow:NO];
      [sWindow setIgnoresMouseEvents:YES];
      [sWindow setHidesOnDeactivate:NO];
      [sWindow setCanHide:NO];
      [sWindow setExcludedFromWindowsMenu:YES];
      [sWindow setRestorable:NO];
      [sWindow setTabbingMode:NSWindowTabbingModeDisallowed];
      [sWindow setSharingType:NSWindowSharingReadOnly];
      [sWindow setAnimationBehavior:NSWindowAnimationBehaviorNone];
      [sWindow setLevel:NSScreenSaverWindowLevel];
      [sWindow setCanBecomeVisibleWithoutLogin:YES];
      [sWindow setCollectionBehavior:(NSWindowCollectionBehaviorCanJoinAllSpaces |
                                      NSWindowCollectionBehaviorFullScreenAuxiliary |
                                      NSWindowCollectionBehaviorStationary |
                                      NSWindowCollectionBehaviorIgnoresCycle)];
      sView = [[VibepolloPenHoverView alloc] initWithFrame:rect];
      sView.distanceStep = -1;
      [sWindow setContentView:sView];
      [sView release];
      [sWindow setAlphaValue:1.0];
      [sWindow orderFrontRegardless];
    }

    const CGFloat primaryH = CGDisplayBounds(CGMainDisplayID()).size.height;
    const NSPoint origin = NSMakePoint(cg_x - kWinSize * 0.5, (primaryH - cg_y) - kWinSize * 0.5);
    if (!NSEqualPoints(sWindow.frame.origin, origin)) {
      [sWindow setFrameOrigin:origin];
    }

    const BOOL wantEraser = eraser ? YES : NO;
    if (sView.distanceStep != distance_step || sView.eraserMode != wantEraser) {
      sView.distanceStep = distance_step;
      sView.eraserMode = wantEraser;
      [sView setNeedsDisplay:YES];
    }
    if (sWindow.alphaValue < 1.0) {
      [sWindow setAlphaValue:1.0];
    }
    if (!sWindow.visible) {
      [sWindow orderFrontRegardless];
    }
  }

  void schedule_pen_hover_apply() {
    if (NSThread.isMainThread) {
      apply_pen_hover_on_main();
      return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      @autoreleasepool {
        apply_pen_hover_on_main();
      }
    });
    CFRunLoopWakeUp(CFRunLoopGetMain());
  }
}  // namespace

extern "C" void macos_pen_hover_cursor_show(double cg_x, double cg_y, float distance_norm, bool eraser) {
  const int step = distance_norm <= 0.0005f ? 0 : std::clamp<int>(static_cast<int>(std::lround(distance_norm * 8.0f)), 1, 8);
  bool need_schedule = false;
  {
    auto &st = pen_hover_state();
    std::lock_guard lock(st.mutex);
    st.visible = true;
    st.cg_x = cg_x;
    st.cg_y = cg_y;
    st.distance_step = step;
    st.eraser = eraser;
    if (!st.dispatch_pending) {
      st.dispatch_pending = true;
      need_schedule = true;
    }
  }
  if (need_schedule) {
    schedule_pen_hover_apply();
  }
}

extern "C" void macos_pen_hover_cursor_hide(void) {
  bool need_schedule = false;
  {
    auto &st = pen_hover_state();
    std::lock_guard lock(st.mutex);
    if (!st.visible && !st.dispatch_pending) {
      return;
    }
    st.visible = false;
    if (!st.dispatch_pending) {
      st.dispatch_pending = true;
      need_schedule = true;
    }
  }
  if (need_schedule) {
    schedule_pen_hover_apply();
  }
}

namespace {
  struct local_pointer_monitor_state_t {
    std::mutex mutex;
    bool armed {false};
    std::uint64_t active_token {0};
    platf::local_pointer_activity_cb_t callback {};
    bool apply_pending {false};
    id global_monitor {nil};  // main-thread only
    id local_monitor {nil};   // main-thread only
  };

  local_pointer_monitor_state_t &local_pointer_monitor_state() {
    static auto *state = new local_pointer_monitor_state_t();
    return *state;
  }

  void apply_local_pointer_monitor_on_main();

  void schedule_local_pointer_monitor_apply() {
    dispatch_async(dispatch_get_main_queue(), ^{
      @autoreleasepool {
        apply_local_pointer_monitor_on_main();
      }
    });
    CFRunLoopWakeUp(CFRunLoopGetMain());
  }

  void remove_local_pointer_monitors_on_main(local_pointer_monitor_state_t &st) {
    if (st.global_monitor != nil) {
      [NSEvent removeMonitor:st.global_monitor];
      st.global_monitor = nil;
    }
    if (st.local_monitor != nil) {
      [NSEvent removeMonitor:st.local_monitor];
      st.local_monitor = nil;
    }
  }

  platf::macos_input_policy::local_pointer_event_kind_e classify_ns_pointer_event(const NSEventType type) noexcept {
    switch (type) {
      case NSEventTypeMouseMoved:
        return platf::macos_input_policy::local_pointer_event_kind_e::mouse_moved;
      case NSEventTypeLeftMouseDragged:
      case NSEventTypeRightMouseDragged:
      case NSEventTypeOtherMouseDragged:
        return platf::macos_input_policy::local_pointer_event_kind_e::mouse_dragged;
      case NSEventTypeLeftMouseDown:
      case NSEventTypeRightMouseDown:
      case NSEventTypeOtherMouseDown:
        return platf::macos_input_policy::local_pointer_event_kind_e::mouse_button_down;
      case NSEventTypeScrollWheel:
        return platf::macos_input_policy::local_pointer_event_kind_e::scroll_wheel;
      default:
        return platf::macos_input_policy::local_pointer_event_kind_e::other;
    }
  }

  void handle_monitored_ns_pointer_event_on_main(NSEvent *event) {
    if (event == nil) {
      return;
    }

    const auto kind = classify_ns_pointer_event([event type]);
    if (kind == platf::macos_input_policy::local_pointer_event_kind_e::other) {
      return;
    }

    CGEventRef cg = [event CGEvent];
    platf::macos_input_policy::local_pointer_event_info_t info {};
    info.kind = kind;
    info.self_pid = static_cast<std::int64_t>(getpid());
    if (cg != NULL) {
      info.source_user_data = CGEventGetIntegerValueField(cg, kCGEventSourceUserData);
      info.source_pid = CGEventGetIntegerValueField(cg, kCGEventSourceUnixProcessID);
    }
    if (kind == platf::macos_input_policy::local_pointer_event_kind_e::mouse_moved ||
        kind == platf::macos_input_policy::local_pointer_event_kind_e::mouse_dragged) {
      info.delta_x = static_cast<double>([event deltaX]);
      info.delta_y = static_cast<double>([event deltaY]);
    } else if (kind == platf::macos_input_policy::local_pointer_event_kind_e::scroll_wheel) {
      info.scroll_delta_x = static_cast<double>([event scrollingDeltaX]);
      info.scroll_delta_y = static_cast<double>([event scrollingDeltaY]);
    }

    if (!platf::macos_input_policy::should_restore_cursor_for_local_event(info)) {
      return;
    }

    CGPoint loc {};
    if (cg != NULL) {
      loc = CGEventGetLocation(cg);
    } else {
      const NSPoint nsLoc = [NSEvent mouseLocation];
      const CGFloat primaryH = CGDisplayBounds(CGMainDisplayID()).size.height;
      loc = CGPointMake(nsLoc.x, primaryH - nsLoc.y);
    }

    auto &st = local_pointer_monitor_state();
    std::uint64_t fired_token = 0;
    platf::local_pointer_activity_cb_t cb;
    bool need_schedule_remove = false;
    {
      std::lock_guard lock(st.mutex);
      if (!st.armed) {
        if (!st.apply_pending) {
          st.apply_pending = true;
          need_schedule_remove = true;
        }
      } else {
        st.armed = false;
        fired_token = st.active_token;
        cb = std::move(st.callback);
        st.callback = {};
        if (!st.apply_pending) {
          st.apply_pending = true;
          need_schedule_remove = true;
        }
      }
    }
    // Defer monitor removal to the next main-queue turn so AppKit never tears down
    // the monitor object synchronously while dispatching its own callback block.
    if (need_schedule_remove) {
      schedule_local_pointer_monitor_apply();
    }
    if (cb) {
      cb(fired_token, static_cast<double>(loc.x), static_cast<double>(loc.y));
    }
  }

  void apply_local_pointer_monitor_on_main() {
    auto &st = local_pointer_monitor_state();
    bool want_armed = false;
    {
      std::lock_guard lock(st.mutex);
      st.apply_pending = false;
      want_armed = st.armed;
    }

    if (!want_armed) {
      remove_local_pointer_monitors_on_main(st);
      return;
    }

    if (NSApp == nil) {
      return;
    }

    constexpr NSEventMask kPointerMask =
      NSEventMaskMouseMoved |
      NSEventMaskLeftMouseDragged |
      NSEventMaskRightMouseDragged |
      NSEventMaskOtherMouseDragged |
      NSEventMaskLeftMouseDown |
      NSEventMaskRightMouseDown |
      NSEventMaskOtherMouseDown |
      NSEventMaskScrollWheel;

    if (st.global_monitor == nil) {
      st.global_monitor = [NSEvent addGlobalMonitorForEventsMatchingMask:kPointerMask
                                                                 handler:^(NSEvent *event) {
                                                                   handle_monitored_ns_pointer_event_on_main(event);
                                                                 }];
    }
    if (st.local_monitor == nil) {
      st.local_monitor = [NSEvent addLocalMonitorForEventsMatchingMask:kPointerMask
                                                               handler:^NSEvent *(NSEvent *event) {
                                                                 handle_monitored_ns_pointer_event_on_main(event);
                                                                 return event;
                                                               }];
    }
  }
}  // namespace

namespace platf {
  void arm_local_pointer_monitor(const std::uint64_t token, local_pointer_activity_cb_t on_local_pointer) {
    if (token == 0 || !on_local_pointer) {
      return;
    }
    bool need_schedule = false;
    {
      auto &st = local_pointer_monitor_state();
      std::lock_guard lock(st.mutex);
      st.armed = true;
      st.active_token = token;
      st.callback = std::move(on_local_pointer);
      if (!st.apply_pending) {
        st.apply_pending = true;
        need_schedule = true;
      }
    }
    if (need_schedule) {
      schedule_local_pointer_monitor_apply();
    }
  }

  void disarm_local_pointer_monitor(const std::uint64_t token) {
    bool need_schedule = false;
    {
      auto &st = local_pointer_monitor_state();
      std::lock_guard lock(st.mutex);
      if (token != 0 && st.active_token != token) {
        return;
      }
      if (!st.armed && !st.callback && !st.apply_pending) {
        return;
      }
      st.armed = false;
      st.callback = {};
      if (!st.apply_pending) {
        st.apply_pending = true;
        need_schedule = true;
      }
    }
    if (need_schedule) {
      schedule_local_pointer_monitor_apply();
    }
  }
}  // namespace platf

namespace dyn {
  void *handle(const std::vector<const char *> &libs) {
    void *handle;

    for (auto lib : libs) {
      handle = dlopen(lib, RTLD_LAZY | RTLD_LOCAL);
      if (handle) {
        return handle;
      }
    }

    std::stringstream ss;
    ss << "Couldn't find any of the following libraries: ["sv << libs.front();
    std::for_each(std::begin(libs) + 1, std::end(libs), [&](auto lib) {
      ss << ", "sv << lib;
    });

    ss << ']';

    BOOST_LOG(error) << ss.str();

    return nullptr;
  }

  int load(void *handle, const std::vector<std::tuple<apiproc *, const char *>> &funcs, bool strict) {
    int err = 0;
    for (auto &func : funcs) {
      TUPLE_2D_REF(fn, name, func);

      *fn = (void (*)()) dlsym(handle, name);

      if (!*fn && strict) {
        BOOST_LOG(error) << "Couldn't find function: "sv << name;

        err = -1;
      }
    }

    return err;
  }
}  // namespace dyn
