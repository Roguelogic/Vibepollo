// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <chrono>
#include <cmath>
#include <cstdint>

namespace platf::wheel_scroll_policy {
  inline constexpr int wheel_delta = 120;
  inline constexpr double drag_gain = 1.0;
  inline constexpr std::chrono::milliseconds implicit_scroll_idle_timeout {85};
  inline constexpr std::chrono::milliseconds explicit_scroll_idle_timeout {600};

  inline int drag_step(double target, std::int64_t emitted, double share = drag_gain) {
    // Round the cumulative position so a half-pixel remainder settles on one pixel.
    const auto pending = std::llround(target) - emitted;
    const int step = static_cast<int>(std::lround(static_cast<double>(pending) * share));
    if (pending != 0 && step == 0) {
      return pending > 0 ? 1 : -1;
    }
    return step;
  }

  /// Exact multiples of WHEEL_DELTA (including batched 240/360 clicks) are discrete mouse
  /// wheel detents unless they arrive mid-gesture inside an already-active continuous scroll.
  constexpr bool is_discrete_wheel_delta(int high_res_distance, bool active_continuous_gesture) noexcept {
    if (high_res_distance == 0 || (high_res_distance % wheel_delta) != 0) {
      return false;
    }
    return !active_continuous_gesture;
  }

  constexpr std::chrono::milliseconds scroll_idle_timeout(bool explicit_phase) noexcept {
    return explicit_phase ? explicit_scroll_idle_timeout : implicit_scroll_idle_timeout;
  }

  constexpr bool allows_momentum_start(int sample_count, double total_abs, bool explicit_phase) noexcept {
    return explicit_phase ? (sample_count >= 1 && total_abs >= 6.0)
                          : (sample_count >= 2 && total_abs >= 10.0);
  }
}  // namespace platf::wheel_scroll_policy
