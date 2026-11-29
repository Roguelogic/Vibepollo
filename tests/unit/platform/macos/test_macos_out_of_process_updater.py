"""Compile and verify macOS Sparkle-style out-of-process updater handoff, kqueue exit wait, and atomic bundle swap."""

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
    update_cpp = (root / "src/update.cpp").read_text()
    misc_mm = (root / "src/platform/macos/misc.mm").read_text()
    main_cpp = (root / "src/main.cpp").read_text()

    assert "platf::finish_macos_update_exit();" in update_cpp, "update.cpp must use clean normal exit for out-of-process updater"
    assert "run_macos_finish_update_helper" in main_cpp, "main.cpp must dispatch --macos-finish-update"
    assert "attach_pid_exit_kqueue" in misc_mm and "wait_pid_exit_kqueue" in misc_mm, "misc.mm must wait for parent PID exit via kqueue"
    assert "emit_updater_armed_and_close_pipe" in misc_mm, "misc.mm must acknowledge readiness before parent exits"

    harness = r"""
#include <cassert>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <fcntl.h>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <spawn.h>
#include <string>
#include <string_view>
#include <thread>
#include <unistd.h>
#include <vector>

#include "src/platform/macos/update_handoff_policy.h"

extern char **environ;

namespace fs = std::filesystem;
namespace uh = platf::macos_update_handoff;

static std::string read_text(const fs::path &p) {
  std::ifstream in(p);
  std::string out;
  std::getline(in, out);
  return out;
}

static void write_text(const fs::path &p, const std::string &content) {
  fs::create_directories(p.parent_path());
  std::ofstream out(p, std::ios::binary | std::ios::trunc);
  out << content;
}

static void test_validation_and_argv() {
  assert(uh::is_safe_temp_cleanup_dir("/private/tmp/vibepollo-upd-runner-abc123", uh::runner_dir_prefix));
  assert(!uh::is_safe_temp_cleanup_dir("/", uh::runner_dir_prefix));
  assert(!uh::is_safe_temp_cleanup_dir("/Applications", uh::runner_dir_prefix));
  assert(!uh::is_safe_temp_cleanup_dir("/private/tmp", uh::runner_dir_prefix));
  assert(!uh::is_safe_temp_cleanup_dir("/private/tmp/vibepollo-upd-runner-", uh::runner_dir_prefix));
  assert(!uh::is_safe_temp_cleanup_dir("/private/tmp/vibepollo-upd-runner-abc/nested", uh::runner_dir_prefix));
  assert(!uh::is_safe_temp_cleanup_dir("/private/tmp/vibepollo-upd-runner-abc/..", uh::runner_dir_prefix));
  assert(!uh::is_safe_temp_cleanup_dir("relative/vibepollo-upd-runner-abc", uh::runner_dir_prefix));

  assert(uh::is_safe_temp_cleanup_dir("/private/tmp/vibepollo-upd-stage-xyz789", uh::stage_dir_prefix));
  assert(!uh::is_safe_temp_cleanup_dir("/private/tmp/vibepollo-upd-runner-xyz789", uh::stage_dir_prefix));

  assert(uh::is_valid_finish_update_request(
    4242,
    "/Applications/.Vibepollo-staging-4242.app",
    "/Applications/Vibepollo.app",
    "/private/tmp/vibepollo-upd-runner-abc123"
  ));
  assert(!uh::is_valid_finish_update_request(
    4242,
    "/Applications/.Vibepollo.app.staging-4242",
    "/Applications/Vibepollo.app",
    "/private/tmp/vibepollo-upd-runner-abc123"
  ));
  assert(!uh::is_valid_finish_update_request(
    1,
    "/Applications/.Vibepollo-staging-1.app",
    "/Applications/Vibepollo.app",
    "/private/tmp/vibepollo-upd-runner-abc123"
  ));
  assert(!uh::is_valid_finish_update_request(
    4242,
    "/Applications/Vibepollo.app",
    "/Applications/Vibepollo.app",
    "/private/tmp/vibepollo-upd-runner-abc123"
  ));
  assert(!uh::is_valid_finish_update_request(
    4242,
    "/Applications/Vibepollo.txt",
    "/Applications/Vibepollo.app",
    "/private/tmp/vibepollo-upd-runner-abc123"
  ));
  assert(!uh::is_valid_finish_update_request(
    4242,
    "/Applications/.Vibepollo-staging-4242.app",
    "/Applications/Vibepollo.app",
    "/Applications"
  ));

  const auto fg_user = uh::build_relaunch_open_argv("/Applications/Vibepollo.app", true);
  assert((fg_user == std::vector<std::string>{"/usr/bin/open", "-n", "/Applications/Vibepollo.app"}));

  const auto bg_user = uh::build_relaunch_open_argv("/Applications/Vibepollo.app", false);
  assert((bg_user == std::vector<std::string>{"/usr/bin/open", "-n", "-g", "/Applications/Vibepollo.app"}));

  const auto fg_root = uh::build_relaunch_open_argv("/Applications/Vibepollo.app", true, uid_t {501});
  assert((fg_root == std::vector<std::string>{"/bin/launchctl", "asuser", "501", "/usr/bin/open", "-n", "/Applications/Vibepollo.app"}));

  const auto bg_root = uh::build_relaunch_open_argv("/Applications/Vibepollo.app", false, uid_t {501});
  assert((bg_root == std::vector<std::string>{"/bin/launchctl", "asuser", "501", "/usr/bin/open", "-n", "-g", "/Applications/Vibepollo.app"}));
}

int main(int argc, char *argv[]) {
  if (argc >= 6 && std::string_view {argv[1]} == "--helper") {
    const pid_t parent_pid = static_cast<pid_t>(std::strtol(argv[2], nullptr, 10));
    const fs::path staging_app {argv[3]};
    const fs::path target_app {argv[4]};
    const fs::path done_marker {argv[5]};

    const int kq = uh::attach_pid_exit_kqueue(parent_pid);
    std::fwrite(uh::updater_armed_token.data(), 1, uh::updater_armed_token.size(), stdout);
    std::fputc('\n', stdout);
    std::fflush(stdout);
    const int devnull = ::open("/dev/null", O_WRONLY | O_CLOEXEC);
    if (devnull >= 0) {
      ::dup2(devnull, STDOUT_FILENO);
      ::close(devnull);
    } else {
      ::close(STDOUT_FILENO);
    }

    if (!uh::wait_pid_exit_kqueue(kq, parent_pid, std::chrono::seconds {10})) {
      write_text(done_marker, "TIMEOUT\n");
      return 1;
    }

    std::string detail;
    if (!uh::swap_staged_app_bundle_in_place(staging_app, target_app, detail)) {
      write_text(done_marker, "SWAP_FAILED:" + detail + "\n");
      return 1;
    }

    write_text(done_marker, "SWAP_OK\n");
    return 0;
  }

  if (argc >= 5 && std::string_view {argv[1]} == "--parent") {
    const fs::path staging_app {argv[2]};
    const fs::path target_app {argv[3]};
    const fs::path done_marker {argv[4]};

    int ready_pipe[2] = {-1, -1};
    assert(::pipe(ready_pipe) == 0);

    posix_spawnattr_t attr;
    assert(posix_spawnattr_init(&attr) == 0);
    assert(posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT) == 0);

    posix_spawn_file_actions_t actions;
    assert(posix_spawn_file_actions_init(&actions) == 0);
    assert(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0);
    assert(posix_spawn_file_actions_adddup2(&actions, ready_pipe[1], STDOUT_FILENO) == 0);
    assert(posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0);

    std::string exe_str {argv[0]};
    std::string mode_str {"--helper"};
    std::string pid_str = std::to_string(::getpid());
    std::string staging_str = staging_app.string();
    std::string target_str = target_app.string();
    std::string marker_str = done_marker.string();
    char *child_argv[] = {
      exe_str.data(),
      mode_str.data(),
      pid_str.data(),
      staging_str.data(),
      target_str.data(),
      marker_str.data(),
      nullptr
    };

    pid_t child_pid = -1;
    assert(posix_spawn(&child_pid, exe_str.c_str(), &actions, &attr, child_argv, environ) == 0);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attr);
    ::close(ready_pipe[1]);

    char buf[128] = {};
    const ssize_t n = ::read(ready_pipe[0], buf, sizeof(buf) - 1);
    ::close(ready_pipe[0]);
    assert(n > 0);
    const std::string_view ready_sv {buf, static_cast<std::size_t>(n)};
    assert(ready_sv.find(uh::updater_armed_token) != std::string_view::npos);

    // While parent is STILL alive, target_app must NOT be modified or swapped yet!
    std::this_thread::sleep_for(std::chrono::milliseconds(120));
    assert(read_text(target_app / "version.txt") == "1.3.1");
    assert(fs::exists(staging_app));
    assert(!fs::exists(done_marker));

    // Exit cleanly with code 0; the detached helper must now perform the atomic swap.
    return 0;
  }

  test_validation_and_argv();
  std::cout << "UNIT_OK\n";
  return 0;
}
"""

    with tempfile.TemporaryDirectory(prefix="macos-oop-updater-") as tmp:
        tmp_path = Path(tmp)
        src = tmp_path / "updater_test.cpp"
        bin_path = tmp_path / "updater_test"
        src.write_text(harness)

        subprocess.run(
            [args.compiler, "-std=c++23", "-Wall", "-Wextra", "-Werror", f"-I{root}", str(src), "-o", str(bin_path)],
            check=True,
        )

        # 1. Policy & argv unit assertions
        unit_out = subprocess.check_output([str(bin_path)], text=True)
        assert "UNIT_OK" in unit_out, f"Unexpected unit output: {unit_out!r}"

        # 2. Live multi-process kqueue exit wait + post-exit atomic swap
        target_app = tmp_path / "Vibepollo.app"
        staging_app = tmp_path / ".Vibepollo-staging-test.app"
        done_marker = tmp_path / "done.txt"
        target_app.mkdir()
        staging_app.mkdir()
        (target_app / "version.txt").write_text("1.3.1\n")
        (staging_app / "version.txt").write_text("1.3.2\n")

        subprocess.run(
            [str(bin_path), "--parent", str(staging_app), str(target_app), str(done_marker)],
            check=True,
            timeout=10,
        )

        deadline = time.monotonic() + 5.0
        while not done_marker.exists() and time.monotonic() < deadline:
            time.sleep(0.02)

        assert done_marker.exists(), "Out-of-process helper did not finish swap after parent exit"
        marker_text = done_marker.read_text().strip()
        assert marker_text == "SWAP_OK", f"Unexpected helper result: {marker_text!r}"
        assert (target_app / "version.txt").read_text().strip() == "1.3.2", "target.app was not atomically replaced"
        assert not staging_app.exists(), "Displaced old bundle was not cleaned up"
        print("PASS: macOS out-of-process updater waits for parent exit via kqueue and swaps bundle atomically")


if __name__ == "__main__":
    main()
