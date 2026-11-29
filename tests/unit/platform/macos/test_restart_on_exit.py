"""Compile and verify macOS platf::restart_on_exit() does not close guarded FDs (EXC_GUARD)."""

import argparse
from pathlib import Path
import subprocess
import tempfile


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--compiler", default="clang++")
    args = parser.parse_args()

    root = Path(__file__).resolve().parents[4]
    misc_source = (root / "src/platform/macos/misc.mm").read_text()

    start_marker = "  void restart_on_exit() {"
    end_marker = "  void restart() {"
    start_idx = misc_source.find(start_marker)
    end_idx = misc_source.find(end_marker, start_idx)
    assert start_idx != -1 and end_idx != -1, "Could not locate restart_on_exit() in misc.mm"

    extracted = misc_source[start_idx:end_idx]
    assert "POSIX_SPAWN_SETEXEC" in extracted, "restart_on_exit() must use POSIX_SPAWN_SETEXEC"
    assert "POSIX_SPAWN_CLOEXEC_DEFAULT" in extracted, "restart_on_exit() must use POSIX_SPAWN_CLOEXEC_DEFAULT"
    assert "close(fd)" not in extracted, "restart_on_exit() must not iterate close(fd) over guarded fds"

    harness = f"""
#include <cassert>
#include <cerrno>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <crt_externs.h>
#include <fcntl.h>
#include <initializer_list>
#include <iostream>
#include <mach-o/dyld.h>
#include <mutex>
#include <spawn.h>
#include <string>
#include <string_view>
#include <thread>
#include <unistd.h>

using namespace std::literals;

#define BOOST_LOG(lvl) std::cerr

extern "C" int guarded_open_np(const char *path, const uint64_t *guard, unsigned int guardflags, int flags, ...);
#ifndef GUARD_CLOSE
#define GUARD_CLOSE (1U << 0)
#endif
#ifndef GUARD_DUP
#define GUARD_DUP (1U << 1)
#endif

namespace {{
  std::mutex g_restart_override_mutex;
  std::string g_restart_executable_override;
  char **g_test_argv = nullptr;
}}  // namespace

namespace lifetime {{
  char **get_argv() {{
    return g_test_argv;
  }}
}}  // namespace lifetime

namespace test_restart {{
{extracted}
}}  // namespace test_restart

int main(int argc, char *argv[]) {{
  if (argc >= 5 && std::string_view {{argv[1]}} == "--reexec-child") {{
    const pid_t parent_pid = static_cast<pid_t>(std::atoi(argv[2]));
    const int leaked_fd = std::atoi(argv[3]);
    const int guarded_fd = std::atoi(argv[4]);
    assert(getpid() == parent_pid);
    assert(fcntl(leaked_fd, F_GETFD) == -1 && errno == EBADF);
    assert(fcntl(guarded_fd, F_GETFD) == -1 && errno == EBADF);
    assert(fcntl(STDOUT_FILENO, F_GETFD) != -1);
    assert(fcntl(STDERR_FILENO, F_GETFD) != -1);
    std::cout << "REEXEC_OK pid=" << getpid() << "\\n";
    return 0;
  }}

  const bool close_stdin = (argc >= 2 && std::string_view {{argv[1]}} == "--close-stdin");

  // Keep a detached background thread alive to mirror real exit() conditions.
  std::thread([] {{
    for (;;) {{
      pause();
    }}
  }}).detach();

  // Open an ordinary non-O_CLOEXEC fd (simulating ASIO sockets / instance lock).
  const int leaked_fd = ::open("/dev/null", O_RDONLY);
  assert(leaked_fd > STDERR_FILENO);

  // Open a kernel-guarded fd; calling close() on this triggers EXC_GUARD / GUARD_TYPE_FD.
  const uint64_t guard = 0x123456789abcdefULL;
  const int guarded_fd = guarded_open_np("/dev/null", &guard, GUARD_CLOSE | GUARD_DUP, O_RDONLY | O_CLOEXEC);
  assert(guarded_fd > STDERR_FILENO);

  if (close_stdin) {{
    ::close(STDIN_FILENO);
  }}

  static std::string pid_str = std::to_string(getpid());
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

  std::atexit(test_restart::restart_on_exit);
  return 0;
}}
"""

    with tempfile.TemporaryDirectory(prefix="macos-restart-on-exit-") as tmp:
        src = Path(tmp) / "restart_test.cpp"
        bin_path = Path(tmp) / "restart_test"
        src.write_text(harness)
        subprocess.run(
            [args.compiler, "-std=c++23", "-Wall", "-Wextra", "-Werror", str(src), "-o", str(bin_path)],
            check=True,
        )
        out = subprocess.check_output([str(bin_path)], text=True)
        assert "REEXEC_OK" in out, f"Unexpected output: {out!r}"
        out_closed_stdin = subprocess.check_output([str(bin_path), "--close-stdin"], text=True)
        assert "REEXEC_OK" in out_closed_stdin, f"Unexpected output with closed stdin: {out_closed_stdin!r}"
        print("PASS: restart_on_exit() re-execs in place with guarded FDs and closes non-CLOEXEC FDs")


if __name__ == "__main__":
    main()
