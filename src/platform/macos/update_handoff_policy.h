/**
 * @file src/platform/macos/update_handoff_policy.h
 * @brief Pure validation, kqueue parent-exit wait, atomic swap, and relaunch helpers for
 *        macOS Sparkle-style out-of-process application bundle updates.
 */
#pragma once

#include <cerrno>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <optional>
#include <signal.h>
#include <string>
#include <string_view>
#include <sys/event.h>
#include <sys/stat.h>
#include <thread>
#include <unistd.h>
#include <vector>

namespace platf::macos_update_handoff {

  inline constexpr std::string_view updater_armed_token = "VIBEPOLLO_UPDATER_ARMED";
  inline constexpr std::string_view runner_dir_prefix = "/private/tmp/vibepollo-upd-runner-";
  inline constexpr std::string_view stage_dir_prefix = "/private/tmp/vibepollo-upd-stage-";

  inline bool has_parent_traversal(const std::filesystem::path &path) noexcept {
    for (const auto &part : path) {
      if (part == "..") {
        return true;
      }
    }
    return false;
  }

  inline bool is_safe_temp_cleanup_dir(
    const std::filesystem::path &dir,
    const std::string_view required_prefix
  ) noexcept {
    if (!dir.is_absolute() || has_parent_traversal(dir)) {
      return false;
    }
    const std::string s = dir.string();
    if (s.size() <= required_prefix.size() || !s.starts_with(required_prefix)) {
      return false;
    }
    // Must be a direct single directory under /private/tmp with no extra path segments.
    const std::string_view suffix = std::string_view {s}.substr(required_prefix.size());
    if (suffix.empty() || suffix.find('/') != std::string_view::npos) {
      return false;
    }
    return true;
  }

  inline bool is_valid_app_bundle_path(const std::filesystem::path &path) noexcept {
    if (!path.is_absolute() || has_parent_traversal(path)) {
      return false;
    }
    if (path.extension() != ".app") {
      return false;
    }
    const auto parent = path.parent_path();
    return !parent.empty() && parent != path;
  }

  inline bool is_valid_finish_update_request(
    const pid_t parent_pid,
    const std::filesystem::path &staging_app,
    const std::filesystem::path &target_app,
    const std::filesystem::path &runner_dir
  ) noexcept {
    if (parent_pid <= 1) {
      return false;
    }
    if (!is_valid_app_bundle_path(staging_app) || !is_valid_app_bundle_path(target_app)) {
      return false;
    }
    if (staging_app.lexically_normal() == target_app.lexically_normal()) {
      return false;
    }
    return is_safe_temp_cleanup_dir(runner_dir, runner_dir_prefix);
  }

  inline std::vector<std::string> collect_relaunch_forwarded_args(char *const *argv) {
    std::vector<std::string> args;
    if (argv == nullptr || argv[0] == nullptr) {
      return args;
    }
    for (std::size_t i = 1; argv[i] != nullptr; ++i) {
      const std::string_view arg {argv[i]};
      if (arg.starts_with("-psn_")) {
        continue;
      }
      args.emplace_back(arg);
    }
    return args;
  }

  inline bool is_valid_relaunch_request(
    const pid_t parent_pid,
    const std::string_view target_mode,
    const std::filesystem::path &target_path
  ) noexcept {
    if (parent_pid <= 1) {
      return false;
    }
    if (target_mode == "bundle") {
      return is_valid_app_bundle_path(target_path);
    }
    if (target_mode == "exec") {
      return target_path.is_absolute() && !has_parent_traversal(target_path);
    }
    return false;
  }

  inline std::vector<std::string> build_relaunch_open_argv(
    const std::string &target_app,
    const bool reopen_ui,
    const std::optional<uid_t> as_uid = std::nullopt,
    const std::vector<std::string> &forwarded_args = {}
  ) {
    std::vector<std::string> argv;
    if (as_uid.has_value()) {
      argv.emplace_back("/bin/launchctl");
      argv.emplace_back("asuser");
      argv.emplace_back(std::to_string(*as_uid));
    }
    argv.emplace_back("/usr/bin/open");
    argv.emplace_back("-n");
    if (!reopen_ui) {
      argv.emplace_back("-g");
    }
    argv.push_back(target_app);
    if (!forwarded_args.empty()) {
      argv.emplace_back("--args");
      argv.insert(argv.end(), forwarded_args.begin(), forwarded_args.end());
    }
    return argv;
  }

  inline std::vector<std::string> build_relaunch_helper_argv(
    const std::string &helper_exe,
    const std::string_view relaunch_flag,
    const pid_t parent_pid,
    const std::string_view target_mode,
    const std::string &target_path,
    const std::vector<std::string> &forwarded_args = {}
  ) {
    std::vector<std::string> argv {
      helper_exe,
      std::string {relaunch_flag},
      std::to_string(parent_pid),
      std::string {target_mode},
      target_path,
    };
    if (!forwarded_args.empty()) {
      argv.emplace_back("--");
      argv.insert(argv.end(), forwarded_args.begin(), forwarded_args.end());
    }
    return argv;
  }

  /**
   * @brief Attaches a kqueue `EVFILT_PROC` `NOTE_EXIT` watch to `parent_pid` before
   *        acknowledging readiness to the parent, eliminating any exit race window.
   * @return kqueue fd >= 0 when watching, `-2` if `parent_pid` already exited (`ESRCH`),
   *         or `-1` if `kqueue()` itself failed (caller falls back to `kill(pid, 0)` polling).
   */
  inline int attach_pid_exit_kqueue(const pid_t parent_pid) noexcept {
    const int kq = ::kqueue();
    if (kq < 0) {
      return -1;
    }
    struct kevent ev {};
    EV_SET(&ev, static_cast<uintptr_t>(parent_pid), EVFILT_PROC, EV_ADD | EV_ENABLE | EV_ONESHOT, NOTE_EXIT, 0, nullptr);
    if (::kevent(kq, &ev, 1, nullptr, 0, nullptr) != 0) {
      const int err = errno;
      ::close(kq);
      return err == ESRCH ? -2 : -1;
    }
    return kq;
  }

  /**
   * @brief Waits until `parent_pid` has completely exited (closing `kq` if >= 0).
   * @return `true` once `parent_pid` is confirmed gone, `false` on timeout.
   */
  inline bool wait_pid_exit_kqueue(
    const int kq,
    const pid_t parent_pid,
    const std::chrono::milliseconds timeout
  ) {
    const auto deadline = std::chrono::steady_clock::now() + timeout;
    if (kq >= 0) {
      bool saw_exit = false;
      while (!saw_exit) {
        const auto now = std::chrono::steady_clock::now();
        if (now >= deadline) {
          break;
        }
        const auto rem_ms = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now).count();
        struct timespec ts {};
        ts.tv_sec = rem_ms / 1000;
        ts.tv_nsec = (rem_ms % 1000) * 1'000'000L;
        struct kevent triggered {};
        const int rc = ::kevent(kq, nullptr, 0, &triggered, 1, &ts);
        if (rc > 0) {
          saw_exit = true;
          break;
        }
        if (rc == 0) {
          break;
        }
        if (errno != EINTR) {
          break;
        }
      }
      ::close(kq);
    }

    // Confirm process table teardown has completed (or poll cleanly if kq == -1).
    for (;;) {
      if (::kill(parent_pid, 0) != 0 && errno == ESRCH) {
        return true;
      }
      if (std::chrono::steady_clock::now() >= deadline) {
        return false;
      }
      std::this_thread::sleep_for(std::chrono::milliseconds(25));
    }
  }

  /**
   * @brief Atomically replaces `target_app` with an already-staged & verified `staging_app`
   *        on the same filesystem using `renamex_np(RENAME_SWAP)` (with backup/rollback fallback),
   *        and removes the displaced previous bundle cleanly.
   */
  inline bool swap_staged_app_bundle_in_place(
    const std::filesystem::path &staging_app,
    const std::filesystem::path &target_app,
    std::string &out_detail
  ) {
    namespace fs = std::filesystem;
    std::error_code ec;
    if (!fs::is_directory(staging_app, ec) || ec) {
      out_detail = "Staged application bundle is missing.";
      return false;
    }

    if (fs::exists(target_app, ec) && ::renamex_np(staging_app.c_str(), target_app.c_str(), RENAME_SWAP) == 0) {
      // `staging_app` now holds the displaced previous bundle; remove it cleanly.
      std::error_code rm_ec;
      fs::remove_all(staging_app, rm_ec);
      return true;
    }

    const fs::path parent = target_app.parent_path();
    const fs::path backup = parent / (".Vibepollo.app.backup-" + std::to_string(::getpid()));
    fs::remove_all(backup, ec);
    if (fs::exists(target_app, ec)) {
      fs::rename(target_app, backup, ec);
      if (ec) {
        out_detail = "Unable to move previous application bundle aside: " + ec.message();
        return false;
      }
    }

    fs::rename(staging_app, target_app, ec);
    if (ec) {
      std::error_code restore_ec;
      if (fs::exists(backup, restore_ec)) {
        fs::rename(backup, target_app, restore_ec);
      }
      out_detail = "Unable to move staged application bundle into place: " + ec.message();
      return false;
    }

    std::error_code rm_ec;
    fs::remove_all(backup, rm_ec);
    return true;
  }

}  // namespace platf::macos_update_handoff
