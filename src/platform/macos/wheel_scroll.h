// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <algorithm>
#include <array>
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

  struct axis_velocity_sample_t {
    std::chrono::steady_clock::time_point time {};
    double delta {};
  };

  struct axis_velocity_tracker_t {
    static constexpr std::size_t max_samples = 8;
    static constexpr auto coalesce_window = std::chrono::milliseconds {2};
    static constexpr auto velocity_window = std::chrono::milliseconds {50};
    static constexpr auto gap_reset = std::chrono::milliseconds {85};

    std::array<axis_velocity_sample_t, max_samples> samples {};
    std::size_t count {};

    void reset() noexcept {
      count = 0;
    }

    double push(
      const std::chrono::steady_clock::time_point now,
      const double delta_px,
      const bool first_in_gesture
    ) noexcept {
      if (delta_px == 0.0) {
        return 0.0;
      }

      if (first_in_gesture || count == 0) {
        samples[0] = {now, delta_px};
        count = 1;
        return 0.0;
      }

      const auto &latest = samples[count - 1];
      if (now < latest.time ||
          (now - latest.time) > gap_reset ||
          (latest.delta * delta_px < 0.0)) {
        samples[0] = {now, delta_px};
        count = 1;
        return 0.0;
      }

      if ((now - latest.time) <= coalesce_window) {
        samples[count - 1].delta += delta_px;
      } else {
        if (count == max_samples) {
          for (std::size_t i = 1; i < count; ++i) {
            samples[i - 1] = samples[i];
          }
          --count;
        }
        samples[count++] = {now, delta_px};
      }

      std::size_t start = 0;
      while ((count - start) > 2 && (now - samples[start].time) > velocity_window) {
        ++start;
      }
      if (start > 0) {
        const std::size_t kept = count - start;
        for (std::size_t i = 0; i < kept; ++i) {
          samples[i] = samples[start + i];
        }
        count = kept;
      }

      if (count < 2) {
        return 0.0;
      }

      double sum_delta = 0.0;
      for (std::size_t i = 1; i < count; ++i) {
        sum_delta += samples[i].delta;
      }
      const double span_seconds = std::chrono::duration<double>(samples[count - 1].time - samples[0].time).count();
      const double clamped_span = std::max(span_seconds, 0.0075);
      return std::clamp(sum_delta / clamped_span, -8000.0, 8000.0);
    }
  };
}  // namespace platf::wheel_scroll_policy
