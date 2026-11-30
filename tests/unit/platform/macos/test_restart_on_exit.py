"""Compile and verify macOS out-of-process relaunch (Issue #5) and reexec_in_place guarded-FD fallback (Issue #1)."""

import argparse
from pathlib import Path
import subprocess
import tempfile
import time


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--compiler", default="clang++")
    args = parser.parse_args()

    root = Path(__file__).resolve().parents[4]
    main_source = (root / "src/main.cpp").read_text()
    misc_source = (root / "src/platform/macos/misc.mm").read_text()

    assert "platf::relaunch_arg" in main_source and "platf::run_macos_relaunch_helper" in main_source, (
        "main.cpp must dispatch platf::relaunch_arg to platf::run_macos_relaunch_helper"
    )

    reexec_start = misc_source.find("    void reexec_in_place(const char *executable) {")
    reexec_end = misc_source.find("  }  // namespace\n\n  void restart_on_exit() {", reexec_start)
    assert reexec_start != -1 and reexec_end != -1, "Could not locate reexec_in_place() in misc.mm"
    extracted_reexec = misc_source[reexec_start:reexec_end]

    assert "POSIX_SPAWN_SETEXEC" in extracted_reexec, "reexec_in_place() must use POSIX_SPAWN_SETEXEC"
    assert "POSIX_SPAWN_CLOEXEC_DEFAULT" in extracted_reexec, "reexec_in_place() must use POSIX_SPAWN_CLOEXEC_DEFAULT"
    assert "close(fd)" not in extracted_reexec, "reexec_in_place() must not iterate close(fd) over guarded fds"

    restart_start = misc_source.find("  void restart_on_exit() {")
    restart_end = misc_source.find("  void restart() {", restart_start)
    assert restart_start != -1 and restart_end != -1, "Could not locate restart_on_exit() in misc.mm"
    extracted_restart = misc_source[restart_start:restart_end]

    assert "spawn_detached_updater_and_wait_armed" in extracted_restart, (
        "restart_on_exit() must invoke spawn_detached_updater_and_wait_armed()"
    )
    assert "relaunch_arg" in extracted_restart, "restart_on_exit() must pass relaunch_arg to the helper"
    assert "reexec_in_place" in extracted_restart, "restart_on_exit() must fall back to reexec_in_place()"

    harness = f"""
#include <cassert>
#include <cerrno>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <crt_externs.h>
#include <fcntl.h>
#include <filesystem>
#include <fstream>
#include <initializer_list>
#include <iostream>
#include <mach-o/dyld.h>
#include <mutex>
#include <optional>
#include <signal.h>
#include <spawn.h>
#include <string>
#include <string_view>
#include <sys/file.h>
#include <thread>
#include <unistd.h>
#include <vector>

#include "src/platform/macos/update_handoff_policy.h"

using namespace std::literals;
namespace fs = std::filesystem;
namespace uh = platf::macos_update_handoff;

#define BOOST_LOG(lvl) std::cerr

extern "C" int guarded_open_np(const char *path, const uint64_t *guard, unsigned int guardflags, int flags, ...);
#ifndef GUARD_CLOSE
#define GUARD_CLOSE (1U << 0)
#endif
#ifndef GUARD_DUP
#define GUARD_DUP (1U << 1)
#endif

namespace {{
  char **g_test_argv = nullptr;
  std::string g_exe_path;
  std::vector<std::string> g_helper_args;
}}  // namespace

namespace lifetime {{
  char **get_argv() {{
    return g_test_argv;
  }}
}}  // namespace lifetime

namespace test_restart {{
{extracted_reexec}
}}  // namespace test_restart

static void test_policy_unit_assertions() {{
  char arg0[] = "/Applications/Vibepollo.app/Contents/MacOS/Vibepollo";
  char psn[] = "-psn_0_98765";
  char cfg[] = "--config=/tmp/vibepollo.conf";
  char flag[] = "--p2p";
  char *sample_argv[] = {{arg0, psn, cfg, flag, nullptr}};
  const auto forwarded = uh::collect_relaunch_forwarded_args(sample_argv);
  assert((forwarded == std::vector<std::string> {{"--config=/tmp/vibepollo.conf", "--p2p"}}));
  assert(uh::collect_relaunch_forwarded_args(nullptr).empty());

  assert(uh::is_valid_relaunch_request(4242, "bundle", "/Applications/Vibepollo.app"));
  assert(!uh::is_valid_relaunch_request(1, "bundle", "/Applications/Vibepollo.app"));
  assert(!uh::is_valid_relaunch_request(4242, "bundle", "/Applications/Vibepollo.txt"));
  assert(!uh::is_valid_relaunch_request(4242, "bundle", "/Applications/../Vibepollo.app"));

  assert(uh::is_valid_relaunch_request(4242, "exec", "/usr/local/bin/sunshine"));
  assert(!uh::is_valid_relaunch_request(4242, "exec", "relative/sunshine"));
  assert(!uh::is_valid_relaunch_request(4242, "exec", "/usr/local/../bin/sunshine"));
  assert(!uh::is_valid_relaunch_request(4242, "other", "/Applications/Vibepollo.app"));

  const auto open_plain = uh::build_relaunch_open_argv("/Applications/Vibepollo.app", false);
  assert((open_plain == std::vector<std::string> {{"/usr/bin/open", "-n", "-g", "/Applications/Vibepollo.app"}}));

  const auto open_args = uh::build_relaunch_open_argv(
    "/Applications/Vibepollo.app",
    false,
    std::nullopt,
    {{"--config=/tmp/vibepollo.conf", "--p2p"}}
  );
  assert((open_args == std::vector<std::string> {{
    "/usr/bin/open",
    "-n",
    "-g",
    "/Applications/Vibepollo.app",
    "--args",
    "--config=/tmp/vibepollo.conf",
    "--p2p"
  }}));

  const auto helper_plain = uh::build_relaunch_helper_argv(
    "/usr/local/bin/vibepollo",
    "--macos-relaunch",
    4242,
    "exec",
    "/usr/local/bin/vibepollo",
    {{}}
  );
  assert((helper_plain == std::vector<std::string> {{
    "/usr/local/bin/vibepollo",
    "--macos-relaunch",
    "4242",
    "exec",
    "/usr/local/bin/vibepollo"
  }}));

  const auto helper_args = uh::build_relaunch_helper_argv(
    "/Applications/Vibepollo.app/Contents/MacOS/Vibepollo",
    "--macos-relaunch",
    4242,
    "bundle",
    "/Applications/Vibepollo.app",
    forwarded
  );
  assert((helper_args == std::vector<std::string> {{
    "/Applications/Vibepollo.app/Contents/MacOS/Vibepollo",
    "--macos-relaunch",
    "4242",
    "bundle",
    "/Applications/Vibepollo.app",
    "--",
    "--config=/tmp/vibepollo.conf",
    "--p2p"
  }}));
}}

static void spawn_relaunch_helper_on_exit() {{
  int ready_pipe[2] = {{-1, -1}};
  assert(::pipe(ready_pipe) == 0);
  (void) ::fcntl(ready_pipe[0], F_SETFD, FD_CLOEXEC);
  if (ready_pipe[1] <= STDERR_FILENO) {{
    const int relocated = ::fcntl(ready_pipe[1], F_DUPFD_CLOEXEC, STDERR_FILENO + 1);
    ::close(ready_pipe[1]);
    assert(relocated > STDERR_FILENO);
    ready_pipe[1] = relocated;
  }} else {{
    (void) ::fcntl(ready_pipe[1], F_SETFD, FD_CLOEXEC);
  }}

  posix_spawnattr_t attr;
  assert(posix_spawnattr_init(&attr) == 0);
  assert(posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT) == 0);

  posix_spawn_file_actions_t actions;
  assert(posix_spawn_file_actions_init(&actions) == 0);
  assert(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0);
  assert(posix_spawn_file_actions_adddup2(&actions, ready_pipe[1], STDOUT_FILENO) == 0);
  assert(posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0);

  std::vector<char *> argv;
  argv.reserve(g_helper_args.size() + 1);
  for (auto &arg : g_helper_args) {{
    argv.push_back(arg.data());
  }}
  argv.push_back(nullptr);

  pid_t helper_pid = -1;
  assert(posix_spawn(&helper_pid, g_exe_path.c_str(), &actions, &attr, argv.data(), *_NSGetEnviron()) == 0);
  posix_spawn_file_actions_destroy(&actions);
  posix_spawnattr_destroy(&attr);
  ::close(ready_pipe[1]);

  std::string output;
  char buf[128] = {{}};
  for (;;) {{
    const ssize_t n = ::read(ready_pipe[0], buf, sizeof(buf));
    if (n <= 0) {{
      break;
    }}
    output.append(buf, static_cast<std::size_t>(n));
    if (output.find(uh::updater_armed_token) != std::string::npos) {{
      break;
    }}
  }}
  ::close(ready_pipe[0]);
  assert(output.find(uh::updater_armed_token) != std::string::npos);
}}

static void exec_reexec_fallback_on_exit() {{
  test_restart::reexec_in_place(g_exe_path.c_str());
}}

int main(int argc, char *argv[]) {{
  g_exe_path = argv[0];

  if (argc >= 6 && std::string_view {{argv[1]}} == "--macos-relaunch") {{
    const pid_t parent_pid = static_cast<pid_t>(std::strtol(argv[2], nullptr, 10));
    const std::string_view target_mode {{argv[3]}};
    const fs::path target_path {{argv[4]}};
    assert(uh::is_valid_relaunch_request(parent_pid, target_mode, target_path));
    assert(target_mode == "exec");
    assert(std::string_view {{argv[5]}} == "--");

    std::vector<std::string> child_args;
    for (int i = 6; i < argc; ++i) {{
      child_args.emplace_back(argv[i]);
    }}

    const int kq = uh::attach_pid_exit_kqueue(parent_pid);
    std::fwrite(uh::updater_armed_token.data(), 1, uh::updater_armed_token.size(), stdout);
    std::fputc('\\n', stdout);
    std::fflush(stdout);
    const int devnull = ::open("/dev/null", O_WRONLY | O_CLOEXEC);
    if (devnull >= 0) {{
      ::dup2(devnull, STDOUT_FILENO);
      ::close(devnull);
    }} else {{
      ::close(STDOUT_FILENO);
    }}

    assert(uh::wait_pid_exit_kqueue(kq, parent_pid, std::chrono::seconds {{10}}));

    posix_spawnattr_t attr;
    assert(posix_spawnattr_init(&attr) == 0);
    assert(posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT) == 0);

    posix_spawn_file_actions_t actions;
    assert(posix_spawn_file_actions_init(&actions) == 0);
    assert(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0);
    assert(posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) == 0);
    assert(posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0);

    std::string target_str = target_path.string();
    std::vector<char *> spawn_argv;
    spawn_argv.reserve(child_args.size() + 2);
    spawn_argv.push_back(target_str.data());
    for (auto &arg : child_args) {{
      spawn_argv.push_back(arg.data());
    }}
    spawn_argv.push_back(nullptr);

    pid_t child_pid = -1;
    assert(posix_spawn(&child_pid, target_str.c_str(), &actions, &attr, spawn_argv.data(), *_NSGetEnviron()) == 0);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attr);
    return 0;
  }}

  if (argc >= 7 && std::string_view {{argv[1]}} == "--relaunch-child") {{
    const pid_t parent_pid = static_cast<pid_t>(std::strtol(argv[2], nullptr, 10));
    const int leaked_fd = std::atoi(argv[3]);
    const int guarded_fd = std::atoi(argv[4]);
    const fs::path marker_path {{argv[5]}};
    const fs::path lock_path {{argv[6]}};

    assert(::getpid() != parent_pid);
    assert(::kill(parent_pid, 0) == -1 && errno == ESRCH);
    assert(::fcntl(leaked_fd, F_GETFD) == -1 && errno == EBADF);
    assert(::fcntl(guarded_fd, F_GETFD) == -1 && errno == EBADF);

    const int lock_fd = ::open(lock_path.c_str(), O_RDWR | O_CLOEXEC);
    assert(lock_fd >= 0);
    assert(::flock(lock_fd, LOCK_EX | LOCK_NB) == 0);
    ::close(lock_fd);

    std::vector<std::string> extra;
    for (int i = 7; i < argc; ++i) {{
      extra.emplace_back(argv[i]);
    }}
    assert((extra == std::vector<std::string> {{"--config=/tmp/test.conf", "--verbose"}}));

    std::ofstream out(marker_path, std::ios::binary | std::ios::trunc);
    out << "RELAUNCH_OK pid=" << ::getpid() << "\\n";
    return 0;
  }}

  if (argc >= 4 && std::string_view {{argv[1]}} == "--relaunch-parent") {{
    const fs::path marker_path {{argv[2]}};
    const fs::path lock_path {{argv[3]}};
    const bool close_stdin = (argc >= 5 && std::string_view {{argv[4]}} == "--close-stdin");

    const int lock_fd = ::open(lock_path.c_str(), O_RDWR | O_CREAT | O_CLOEXEC, 0600);
    assert(lock_fd >= 0);
    assert(::flock(lock_fd, LOCK_EX | LOCK_NB) == 0);

    std::thread([] {{
      for (;;) {{
        pause();
      }}
    }}).detach();

    const int leaked_fd = ::open("/dev/null", O_RDONLY);
    assert(leaked_fd > STDERR_FILENO);

    const uint64_t guard = 0x123456789abcdefULL;
    const int guarded_fd = guarded_open_np("/dev/null", &guard, GUARD_CLOSE | GUARD_DUP, O_RDONLY | O_CLOEXEC);
    assert(guarded_fd > STDERR_FILENO);

    if (close_stdin) {{
      ::close(STDIN_FILENO);
    }}

    char sim0[] = "/tmp/Vibepollo";
    char sim_psn[] = "-psn_0_12345";
    char sim_cfg[] = "--config=/tmp/test.conf";
    char sim_verb[] = "--verbose";
    char *sim_argv[] = {{sim0, sim_psn, sim_cfg, sim_verb, nullptr}};
    auto forwarded = uh::collect_relaunch_forwarded_args(sim_argv);

    std::vector<std::string> child_args {{
      "--relaunch-child",
      std::to_string(::getpid()),
      std::to_string(leaked_fd),
      std::to_string(guarded_fd),
      marker_path.string(),
      lock_path.string(),
    }};
    child_args.insert(child_args.end(), forwarded.begin(), forwarded.end());

    g_helper_args = uh::build_relaunch_helper_argv(
      g_exe_path,
      "--macos-relaunch",
      ::getpid(),
      "exec",
      g_exe_path,
      child_args
    );
    std::atexit(spawn_relaunch_helper_on_exit);
    return 0;
  }}

  if (argc >= 5 && std::string_view {{argv[1]}} == "--reexec-child") {{
    const pid_t parent_pid = static_cast<pid_t>(std::atoi(argv[2]));
    const int leaked_fd = std::atoi(argv[3]);
    const int guarded_fd = std::atoi(argv[4]);
    assert(::getpid() == parent_pid);
    assert(::fcntl(leaked_fd, F_GETFD) == -1 && errno == EBADF);
    assert(::fcntl(guarded_fd, F_GETFD) == -1 && errno == EBADF);
    assert(::fcntl(STDOUT_FILENO, F_GETFD) != -1);
    assert(::fcntl(STDERR_FILENO, F_GETFD) != -1);
    std::cout << "REEXEC_OK pid=" << ::getpid() << "\\n";
    return 0;
  }}

  if (argc >= 2 && std::string_view {{argv[1]}} == "--reexec-parent") {{
    const bool close_stdin = (argc >= 3 && std::string_view {{argv[2]}} == "--close-stdin");

    std::thread([] {{
      for (;;) {{
        pause();
      }}
    }}).detach();

    const int leaked_fd = ::open("/dev/null", O_RDONLY);
    assert(leaked_fd > STDERR_FILENO);

    const uint64_t guard = 0x123456789abcdefULL;
    const int guarded_fd = guarded_open_np("/dev/null", &guard, GUARD_CLOSE | GUARD_DUP, O_RDONLY | O_CLOEXEC);
    assert(guarded_fd > STDERR_FILENO);

    if (close_stdin) {{
      ::close(STDIN_FILENO);
    }}

    static std::string pid_str = std::to_string(::getpid());
    static std::string leaked_str = std::to_string(leaked_fd);
    static std::string guarded_str = std::to_string(guarded_fd);
    static char mode_arg[] = "--reexec-child";
    static char *child_argv[] = {{
      argv[0],
      mode_arg,
      pid_str.data(),
      leaked_str.data(),
      guarded_str.data(),
      nullptr,
    }};
    g_test_argv = child_argv;

    std::atexit(exec_reexec_fallback_on_exit);
    return 0;
  }}

  test_policy_unit_assertions();
  std::cout << "UNIT_OK\\n";
  return 0;
}}
"""

    with tempfile.TemporaryDirectory(prefix="macos-restart-on-exit-") as tmp:
        tmp_path = Path(tmp)
        src = tmp_path / "restart_test.cpp"
        bin_path = tmp_path / "restart_test"
        src.write_text(harness)
        subprocess.run(
            [args.compiler, "-std=c++23", "-Wall", "-Wextra", "-Werror", f"-I{root}", str(src), "-o", str(bin_path)],
            check=True,
        )

        # 1. Pure policy assertions
        unit_out = subprocess.check_output([str(bin_path)], text=True)
        assert "UNIT_OK" in unit_out, f"Unexpected unit output: {unit_out!r}"

        # 2. Out-of-process relaunch (Issue #5): new PID after parent exits, guarded FDs closed, flock released, args forwarded
        for idx, extra_flags in enumerate(([], ["--close-stdin"])):
            marker_file = tmp_path / f"relaunch_{idx}.txt"
            lock_file = tmp_path / f"vibepollo_{idx}.lock"
            subprocess.run(
                [str(bin_path), "--relaunch-parent", str(marker_file), str(lock_file), *extra_flags],
                check=True,
                timeout=10,
            )
            deadline = time.monotonic() + 5.0
            while not marker_file.exists() and time.monotonic() < deadline:
                time.sleep(0.02)
            assert marker_file.exists(), f"Relaunch helper did not launch child ({extra_flags})"
            marker_text = marker_file.read_text().strip()
            assert marker_text.startswith("RELAUNCH_OK pid="), f"Unexpected relaunch marker: {marker_text!r}"

        # 3. Same-PID reexec_in_place fallback (Issue #1): guarded FDs closed cleanly under POSIX_SPAWN_SETEXEC
        out = subprocess.check_output([str(bin_path), "--reexec-parent"], text=True)
        assert "REEXEC_OK" in out, f"Unexpected output: {out!r}"
        out_closed_stdin = subprocess.check_output([str(bin_path), "--reexec-parent", "--close-stdin"], text=True)
        assert "REEXEC_OK" in out_closed_stdin, f"Unexpected output with closed stdin: {out_closed_stdin!r}"
        print("PASS: out-of-process relaunch spawns fresh PID and reexec_in_place fallback preserves guarded-FD safety")


if __name__ == "__main__":
    main()
