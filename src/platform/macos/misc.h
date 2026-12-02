/**
 * @file src/platform/macos/misc.h
 * @brief Miscellaneous declarations for macOS platform.
 */
#pragma once

// standard includes
#include <chrono>
#include <functional>
#include <memory>
#include <string_view>
#include <vector>

// platform includes
#include <CoreGraphics/CoreGraphics.h>

#include <cstdint>
#include <string>

namespace boost::asio::ip {
  class address;
}

namespace video {
  struct config_t;
}

namespace platf {
  class display_t;

  struct routed_link_info_t {
    std::uint32_t if_index = 0;
    std::string alias;
    std::uint64_t transmit_bps = 0;
    bool is_wireless = false;
  };

  /**
   * @brief Returns the outbound physical wired link speed (bps) toward `remote`, or 0 for wireless/virtual/unknown.
   */
  std::uint64_t routed_link_bps(
    const boost::asio::ip::address &local,
    const boost::asio::ip::address &remote,
    routed_link_info_t *info = nullptr
  );

  bool is_screen_capture_allowed();

  /**
   * @brief A display that captures nothing and produces black frames, for Remote Input streams.
   */
  std::shared_ptr<display_t> black_display(const video::config_t &config);

  /**
   * @brief Set up this process's AppKit session once. Call on the main thread.
   * @details Display configuration and display-mode queries only work in an AppKit session.
   */
  void ensure_appkit_session();

  /**
   * @brief Run the AppKit event loop on the main thread until `should_exit` returns true.
   * @details Delivers menu bar events and display reconfiguration notifications. Blocks until
   *          an AppKit event arrives or `wake_main_event_loop()` is called.
   */
  void run_main_event_loop(const std::function<bool()> &should_exit);

  /**
   * @brief Wake a main thread blocked inside `run_main_event_loop()`. Safe from any thread.
   */
  void wake_main_event_loop();

  /**
   * @brief Whether Open at Login is on.
   * @details launchd then runs Vibepollo from login, and restarts it if it crashes. It's listed
   *          under Allow in the Background in System Settings > General > Login Items.
   */
  bool opens_at_login();

  /**
   * @brief Whether launchd started this process for Open at Login.
   */
  bool is_login_agent();

  /**
   * @brief Turn Open at Login on or off.
   * @details Turning it on starts the login agent, which then takes over from this process.
   *          Turning it off stops the login agent, so if this is it, a new copy of Vibepollo
   *          carries on. If the user turned Vibepollo off in System Settings, only they can turn
   *          it back on, so this opens Login Items for them.
   * @return `true` if Open at Login is now `enabled`.
   */
  bool set_opens_at_login(bool enabled);

  /**
   * @brief If Open at Login is on and this isn't the login agent, start the agent instead.
   * @details Keeps Vibepollo under launchd's care however it's opened.
   * @return `true` if this process should exit and leave it to the agent.
   */
  bool defer_to_login_agent();

  /**
   * @brief Make sure no other copy of Vibepollo runs alongside this one.
   * @details Waits for another copy to quit, as it does when handing over to or from the login
   *          agent. The login agent asks the other copy to quit first.
   * @param timeout How long to wait for another copy to quit.
   * @return `false` if another copy is still running.
   */
  bool acquire_instance_lock(std::chrono::milliseconds timeout);

  /**
   * @brief Turn the displays on if they're asleep, as a keypress would, and wait for one to come on.
   * @details A client can connect while the Mac sleeps. Its network traffic only brings the Mac into
   *          a "dark wake" with every display off, where captures get no frames. Returns right
   *          away on a Mac with no display connected.
   * @param timeout How long to wait for a display to come on.
   * @return `true` if a display is on.
   */
  bool wake_displays(std::chrono::milliseconds timeout = std::chrono::seconds {5});

  /**
   * @brief Run `handler` whenever the Mac is about to sleep, before letting it sleep.
   * @details For ending streams properly: otherwise a client just sees its stream freeze. The
   *          handler runs on a background queue. Only the first call registers a handler.
   */
  void on_system_will_sleep(std::function<void()> handler);

  /**
   * @brief Run `closed` whenever a MacBook's lid goes from open to closed, and `opened` when it opens again.
   * @details The handlers run on a background queue. Only the first call registers them.
   */
  void watch_lid(std::function<void()> closed, std::function<void()> opened);

  /**
   * @brief Whether a MacBook's lid is closed right now. Always false on a Mac without one.
   */
  bool lid_closed();

  inline constexpr std::string_view install_loginscreen_agent_arg = "--macos-install-loginscreen-agent";
  inline constexpr std::string_view remove_loginscreen_agent_arg = "--macos-remove-loginscreen-agent";
  inline constexpr std::string_view install_update_arg = "--macos-install-update";
  inline constexpr std::string_view finish_update_arg = "--macos-finish-update";
  inline constexpr std::string_view relaunch_arg = "--macos-relaunch";

  /**
   * @brief Whether this process is running inside the pre-login macOS LoginWindow session.
   */
  bool is_loginwindow_session();

  /**
   * @brief Whether the current macOS console session screen is locked right now.
   */
  bool is_screen_locked() noexcept;

  /**
   * @brief Lock the current macOS user session immediately via login.framework's SACLockScreenImmediate.
   * @return `true` if the lock request was dispatched.
   */
  bool lock_screen() noexcept;

  /**
   * @brief Whether a non-root LaunchAgent launch occurred for a non-owner macOS account or while
   *        macOS has no active interactive Aqua session for this user.
   */
  bool should_exit_for_inactive_gui_session();

  /**
   * @brief Prepare an isolated root-owned runtime directory seeded from the owner's paired config
   *        when running in the pre-login macOS LoginWindow session.
   */
  void prepare_loginwindow_runtime();

  /**
   * @brief Wait briefly during the LoginWindow -> Aqua transition for the exiting pre-login agent
   *        to finish releasing its lock and listening ports before binding in the user session.
   */
  void wait_for_loginwindow_handoff(std::uint16_t base_port, std::chrono::milliseconds timeout = std::chrono::seconds {5});

  /**
   * @brief Whether the system-wide `/Library/LaunchAgents` agent (`Aqua` + `LoginWindow`) is installed.
   */
  bool loginscreen_agent_enabled();

  /**
   * @brief Install or remove the system-wide `/Library/LaunchAgents` agent (`Aqua` + `LoginWindow`)
   *        via standard macOS administrator authorization.
   */
  bool set_loginscreen_agent_enabled(bool enabled);

  /**
   * @brief Privileged helper entrypoint invoked with administrator rights to install or remove the
   *        `/Library/LaunchAgents` plist cleanly.
   */
  int run_loginscreen_agent_helper(int argc, char *argv[]);

  /**
   * @brief Privileged helper entrypoint invoked with administrator rights to atomically replace a
   *        root-owned `/Applications/Vibepollo.app` bundle (either immediately or after parent exit).
   */
  int run_macos_update_helper(int argc, char *argv[]);

  /**
   * @brief Detached out-of-process updater entrypoint (Sparkle-style) that waits for the exiting
   *        parent Vibepollo PID via kqueue, atomically swaps the staged `.app` bundle on disk,
   *        refreshes LaunchServices, and launches the updated app via `/usr/bin/open`.
   */
  int run_macos_finish_update_helper(int argc, char *argv[]);

  /**
   * @brief Detached out-of-process relaunch entrypoint that waits for the exiting parent
   *        Vibepollo PID via kqueue, then launches a fresh instance with a new PID so macOS
   *        WindowServer / ControlCenter clean up the prior `NSStatusItem` cleanly.
   */
  int run_macos_relaunch_helper(int argc, char *argv[]);

  /**
   * @brief Check whether this running process resides inside a writable/updatable `.app` bundle.
   */
  bool can_self_update_macos_bundle(std::string *out_bundle_path = nullptr, std::string *out_reason = nullptr);

  using update_progress_cb_t = std::function<void(int progress_permille, std::string_view stage)>;

  /**
   * @brief Mount a verified `.dmg`, validate code signatures and bundle/team identity, stage the
   *        updated `.app` bundle without touching the running bundle on disk, and arm a detached
   *        out-of-process updater helper that completes the atomic swap and LaunchServices relaunch
   *        once the current process exits cleanly.
   */
  bool install_macos_update_dmg(
    const std::string &dmg_path,
    std::string &out_error_code,
    std::string &out_error_detail,
    const update_progress_cb_t &progress_cb = {},
    bool reopen_settings_ui = false
  );

  /**
   * @brief Request a clean normal exit (`exit code 0`, no in-place `POSIX_SPAWN_SETEXEC`) after
   *        `install_macos_update_dmg()` has armed the out-of-process updater helper.
   */
  void finish_macos_update_exit();

  /**
   * @brief Record a one-shot native Settings route to reopen immediately after `platf::restart()`.
   */
  void set_pending_reopen_ui_route(std::string_view route);

  /**
   * @brief Atomically read and remove any pending post-restart native Settings route.
   */
  std::string consume_pending_reopen_ui_route();

  /**
   * @brief Whether the native macOS Settings window is currently open and visible.
   */
  bool is_native_settings_window_visible();

  using local_pointer_activity_cb_t = std::function<void(std::uint64_t token, double cg_x, double cg_y)>;

  /**
   * @brief Arm a one-shot AppKit global+local pointer monitor that fires when the host Mac's
   *        physical mouse or trackpad produces input while the stream cursor is suppressed for
   *        remote touch/pen input. Ignores Vibepollo's own synthesized CGEvents.
   */
  void arm_local_pointer_monitor(std::uint64_t token, local_pointer_activity_cb_t on_local_pointer);

  /**
   * @brief Disarm the one-shot local pointer monitor if its active token matches `token`
   *        (or unconditionally when `token == 0`).
   */
  void disarm_local_pointer_monitor(std::uint64_t token);
}

namespace dyn {
  typedef void (*apiproc)();

  int load(void *handle, const std::vector<std::tuple<apiproc *, const char *>> &funcs, bool strict = true);
  void *handle(const std::vector<const char *> &libs);

}  // namespace dyn
