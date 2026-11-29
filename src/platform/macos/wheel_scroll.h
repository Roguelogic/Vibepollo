// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <cmath>
#include <cstdint>

namespace platf::wheel_scroll_policy {
  inline constexpr int wheel_delta = 120;
  inline constexpr double drag_gain = 1.0;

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
}  // namespace platf::wheel_scroll_policy
