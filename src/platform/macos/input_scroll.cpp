/**
 * @file src/platform/macos/input_scroll.cpp
 * @brief Continuous trackpad/touch scroll, 120Hz inertia engine, discrete wheel scroll, and pinch/rotate gestures.
 */
#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <ctime>
#include <mutex>
#include <vector>

#include <ApplicationServices/ApplicationServices.h>
#include <CoreFoundation/CoreFoundation.h>

#include "src/config.h"
#include "src/platform/common.h"
#include "src/platform/macos/cf_guard.h"
#include "src/platform/macos/input_internal.h"
#include "src/platform/macos/misc.h"
#include "src/platform/macos/wheel_scroll.h"
#include "src/voidlink_protocol.h"

namespace platf {
  using namespace std::literals;

  namespace {
    struct scroll_emit_t {
      int dy {};
      int dx {};
      uint32_t scroll_phase {};
      uint32_t momentum_phase {};
      bool has_target_loc {};
      CGPoint target_loc {};
    };

    struct scroll_emit_batch_t {
      std::array<scroll_emit_t, 4> items {};
      std::size_t count {};

      void push(const scroll_emit_t &item) noexcept {
        if (count < items.size()) {
          items[count++] = item;
        }
      }
    };

    double scroll_pixels_exact(const macos_input_t *macos_input, const double high_res_distance) {
      const auto source_pixels_per_line = CGEventSourceGetPixelsPerLine(macos_input->source);
      const auto pixels_per_line = source_pixels_per_line > 0 ? static_cast<double>(source_pixels_per_line) : 10.0;
      return high_res_distance * std::max(1.0, pixels_per_line) * std::max(1, macos_input->scroll_lines_per_detent) / static_cast<double>(WHEEL_DELTA);
    }

    void post_scroll_event_raw(macos_input_t *macos_input, const scroll_emit_t &item) {
      const bool is_terminal_phase =
        (item.scroll_phase == kCGScrollPhaseEnded ||
         item.scroll_phase == kCGScrollPhaseCancelled ||
         item.momentum_phase == kCGMomentumScrollPhaseEnd);
      if (item.dy == 0 && item.dx == 0 && !is_terminal_phase) {
        return;
      }

      const cf_ref_t<CGEventRef> event(CGEventCreateScrollWheelEvent(
        macos_input->source,
        kCGScrollEventUnitPixel,
        2,
        item.dy,
        item.dx
      ));
      if (!event) {
        return;
      }

      if (item.has_target_loc) {
        CGEventSetLocation(event.get(), item.target_loc);
      }
      CGEventSetIntegerValueField(event.get(), kCGScrollWheelEventIsContinuous, 1);
      CGEventSetIntegerValueField(event.get(), kCGScrollWheelEventScrollPhase, item.scroll_phase);
      CGEventSetIntegerValueField(event.get(), kCGScrollWheelEventMomentumPhase, item.momentum_phase);
      CGEventSetFlags(event.get(), item.momentum_phase != 0 ? 0 : macos_input->kb_flags.load(std::memory_order_relaxed));
      CGEventSetTimestamp(event.get(), clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
      CGEventPost(kCGHIDEventTap, event.get());
    }

    void post_scroll_batch(macos_input_t *macos_input, const scroll_emit_batch_t &batch) {
      for (std::size_t i = 0; i < batch.count; ++i) {
        post_scroll_event_raw(macos_input, batch.items[i]);
      }
    }

    void queue_gesture_event(scroll_emit_batch_t &batch, const scroll_engine_state_t &s, int dy, int dx, uint32_t phase, uint32_t momentum) noexcept {
      batch.push({dy, dx, phase, momentum, s.has_target_loc, s.target_loc});
    }

    CGPoint snapshot_momentum_anchor(macos_input_t *macos_input) {
      std::lock_guard lock(macos_input->cursor_mutex);
      const auto &c = macos_input->cursor;
      return (c.touch_suppressed && c.has_saved_trackpad_cursor) ?
               c.saved_trackpad_cursor :
               CGPointMake(c.last_cursor_loc.x, c.last_cursor_loc.y);
    }

    void mark_trackpad_scroll_needs_warp_if_suppressed(macos_input_t *macos_input) {
      if (!macos_input->cursor_restore_bridge ||
          !macos_input->cursor_restore_bridge->cursor_suppressed.load(std::memory_order_acquire)) {
        return;
      }
      std::lock_guard lock(macos_input->cursor_mutex);
      if (macos_input->cursor.touch_suppressed) {
        macos_input->cursor.trackpad_scroll_needs_warp = true;
      }
    }

    bool start_scroll_momentum_locked(
      scroll_engine_state_t &s,
      const CGPoint &anchor,
      const std::chrono::steady_clock::time_point now,
      const bool immediate_first_tick = false
    ) {
      const auto mode = config::get_macos_scroll_inertia();
      if (mode == config::macos_scroll_inertia_e::disabled) {
        s.clear_velocity();
        return false;
      }

      const double total_abs = std::hypot(s.gesture_abs_x, s.gesture_abs_y);
      if (!wheel_scroll_policy::allows_momentum_start(s.sample_count, total_abs, s.explicit_phase)) {
        s.clear_velocity();
        return false;
      }

      // Snap straight flings to the dominant axis during inertia so vertical swipes don't drift sideways.
      if (s.gesture_abs_x > 14.0 && s.gesture_abs_x > 2.5 * s.gesture_abs_y) {
        s.vy = 0.0;
      } else if (s.gesture_abs_y > 14.0 && s.gesture_abs_y > 2.5 * s.gesture_abs_x) {
        s.vx = 0.0;
      }

      const bool ipados_style = (mode == config::macos_scroll_inertia_e::ipados);
      const double speed = std::hypot(s.vx, s.vy);
      if (speed < 80.0) {
        s.clear_velocity();
        return false;
      }

      s.in_momentum = true;
      s.momentum_first_tick = true;
      s.momentum_anchor = anchor;
      s.has_momentum_anchor = true;
      s.mom_ipados_style = ipados_style;
      s.mom_v0_x = s.vx;
      s.mom_v0_y = s.vy;
      s.mom_v0_speed = speed;
      s.mom_emitted_x = 0.0;
      s.mom_emitted_y = 0.0;
      s.mom_start_time = immediate_first_tick ? (now - 8333us) : now;
      s.next_mom_tick = immediate_first_tick ? now : (now + 8333us);

      if (!ipados_style) {
        const double duration = 0.063 * std::cbrt(speed);
        s.mom_duration = duration;
        s.mom_total_x = s.vx * duration * 0.25;
        s.mom_total_y = s.vy * duration * 0.25;
      }
      return true;
    }

    void update_axis_velocity(
      double &vel,
      std::chrono::steady_clock::time_point &last_axis_time,
      const std::chrono::steady_clock::time_point now,
      const double delta_px,
      const bool first_in_gesture,
      const int sample_count
    ) {
      if (delta_px == 0.0) {
        return;
      }
      if (first_in_gesture || last_axis_time.time_since_epoch().count() == 0) {
        vel = 0.0;
        last_axis_time = now;
        return;
      }
      const double dt = std::chrono::duration<double>(now - last_axis_time).count();
      last_axis_time = now;
      if (dt > 0.085) {
        vel = 0.0;
        return;
      }
      const double inst_v = std::clamp(delta_px / std::max(dt, 0.0075), -8000.0, 8000.0);
      if (sample_count <= 2 || vel == 0.0 || vel * inst_v < 0.0) {
        vel = inst_v;
      } else {
        vel = 0.55 * inst_v + 0.45 * vel;
      }
    }

    void flush_pending_drag_locked(scroll_engine_state_t &s, scroll_emit_batch_t &batch) noexcept {
      const int dx = wheel_scroll_policy::drag_step(s.target_x, s.emitted_x);
      const int dy = wheel_scroll_policy::drag_step(s.target_y, s.emitted_y);
      if (!dx && !dy) {
        return;
      }
      const auto phase = !s.began_posted ? kCGScrollPhaseBegan : kCGScrollPhaseChanged;
      queue_gesture_event(batch, s, dy, dx, phase, 0);
      s.began_posted = true;
      s.emitted_x += dx;
      s.emitted_y += dy;
    }

    std::chrono::milliseconds effective_scroll_idle_timeout(const scroll_engine_state_t &s) noexcept {
      // Touch/Pencil gestures call finish_continuous_scroll_gesture() explicitly on UP,
      // and explicit-phase trackpad streams call mac_trackpad_scroll(END) on finger lift;
      // legacy wire trackpad streams have no explicit UP packet, so wait 85ms to avoid splitting on Wi-Fi jitter.
      return wheel_scroll_policy::scroll_idle_timeout(s.has_target_loc || s.explicit_phase);
    }

    bool finish_drag_locked(
      scroll_engine_state_t &s,
      const CGPoint &anchor,
      const std::chrono::steady_clock::time_point now,
      const bool immediate_momentum,
      scroll_emit_batch_t &batch
    ) {
      s.in_gesture = false;
      flush_pending_drag_locked(s, batch);
      if (s.began_posted) {
        queue_gesture_event(batch, s, 0, 0, kCGScrollPhaseEnded, 0);
      }
      if (s.last_y_event.time_since_epoch().count() == 0 ||
          (s.last_event - s.last_y_event) > 55ms ||
          (now - s.last_y_event) > 105ms) {
        s.vy = 0.0;
      }
      if (s.last_x_event.time_since_epoch().count() == 0 ||
          (s.last_event - s.last_x_event) > 55ms ||
          (now - s.last_x_event) > 105ms) {
        s.vx = 0.0;
      }
      const bool started_momentum = s.began_posted && start_scroll_momentum_locked(s, anchor, now, immediate_momentum);
      s.explicit_phase = false;
      if (!started_momentum) {
        s.clear_velocity();
        return s.has_target_loc;
      }
      return false;
    }

    void apply_continuous_scroll_locked(
      scroll_engine_state_t &s,
      const std::chrono::steady_clock::time_point now,
      const double delta_y_px,
      const double delta_x_px,
      const CGPoint *target_loc,
      const bool explicit_phase,
      const bool force_restart,
      scroll_emit_batch_t &batch
    ) noexcept {
      const bool was_in_momentum = s.in_momentum;
      const double mom_age = was_in_momentum ?
                               std::chrono::duration<double>(now - s.mom_start_time).count() :
                               999.0;
      const bool same_dir_continuation =
        was_in_momentum && mom_age <= 0.070 &&
        ((delta_x_px * s.mom_v0_x > 0.0 && std::abs(delta_x_px) >= 1.0) ||
         (delta_y_px * s.mom_v0_y > 0.0 && std::abs(delta_y_px) >= 1.0));

      if (was_in_momentum) {
        const bool had_emitted = !s.momentum_first_tick;
        s.reset_momentum();
        if (had_emitted) {
          queue_gesture_event(batch, s, 0, 0, 0, kCGMomentumScrollPhaseEnd);
        }
      }

      if (s.in_gesture &&
          (force_restart || s.explicit_phase != explicit_phase || s.has_target_loc != (target_loc != nullptr))) {
        flush_pending_drag_locked(s, batch);
        if (s.began_posted) {
          queue_gesture_event(batch, s, 0, 0, kCGScrollPhaseEnded, 0);
        }
        s.in_gesture = false;
        s.explicit_phase = false;
      }

      const bool starting = !s.in_gesture;
      if (starting) {
        s.begin_gesture(same_dir_continuation);
      }
      s.explicit_phase = explicit_phase;
      s.has_target_loc = (target_loc != nullptr);
      if (target_loc) {
        s.target_loc = *target_loc;
      }
      s.last_event = now;

      if (delta_x_px != 0.0 || delta_y_px != 0.0) {
        ++s.sample_count;
        s.gesture_abs_y += std::abs(delta_y_px);
        s.gesture_abs_x += std::abs(delta_x_px);
        update_axis_velocity(s.vy, s.last_y_event, now, delta_y_px, starting, s.sample_count);
        update_axis_velocity(s.vx, s.last_x_event, now, delta_x_px, starting, s.sample_count);
        s.target_y += delta_y_px;
        s.target_x += delta_x_px;
        flush_pending_drag_locked(s, batch);
      }
    }

    void post_discrete_wheel_scroll(macos_input_t *macos_input, const int linesY, const int linesX) {
      if (linesY == 0 && linesX == 0) {
        return;
      }
      ensure_event_sources(macos_input);
      const cf_ref_t<CGEventRef> event(CGEventCreateScrollWheelEvent(
        macos_input->source,
        kCGScrollEventUnitLine,
        2,
        linesY,
        linesX
      ));
      if (!event) {
        return;
      }
      CGEventSetIntegerValueField(event.get(), kCGScrollWheelEventIsContinuous, 0);
      CGEventSetFlags(event.get(), macos_input->kb_flags.load(std::memory_order_relaxed));
      CGEventSetTimestamp(event.get(), clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
      CGEventPost(kCGHIDEventTap, event.get());
    }

    bool is_discrete_wheel(macos_input_t *macos_input, const int high_res_distance) {
      bool active_continuous = false;
      {
        std::lock_guard lock(macos_input->scroll_mutex);
        active_continuous = macos_input->scroll.in_gesture && !macos_input->scroll.has_target_loc;
      }
      return wheel_scroll_policy::is_discrete_wheel_delta(high_res_distance, active_continuous);
    }

    void wheel_scroll(input_t &input, int high_res_distance, bool horizontal) {
      if (high_res_distance == 0) {
        return;
      }
      auto *macos_input = static_cast<macos_input_t *>(input.get());
      ensure_event_sources(macos_input);
      flush_pending_cursor_restore_for_trackpad(macos_input);
      if (is_discrete_wheel(macos_input, high_res_distance)) {
        abort_continuous_scroll_gesture_without_momentum(macos_input);
        cancel_scroll_momentum(macos_input);
        const int detents = high_res_distance / WHEEL_DELTA;
        const int lines = detents * std::max(1, macos_input->scroll_lines_per_detent) * (horizontal ? -1 : 1);
        post_discrete_wheel_scroll(macos_input, horizontal ? 0 : lines, horizontal ? lines : 0);
      } else {
        const double sign = horizontal ? -1.0 : 1.0;
        const double base_pixels = scroll_pixels_exact(macos_input, high_res_distance) * sign;
        continuous_scroll_delta(macos_input, horizontal ? 0.0 : base_pixels, horizontal ? base_pixels : 0.0);
      }
    }
  }  // namespace

  int get_scroll_lines_per_detent(double &scrollwheel_scaling) {
    double scale = DEFAULT_SCROLLWHEEL_SCALING;
    if (const cf_ref_t<CFPropertyListRef> value {CFPreferencesCopyValue(
          CFSTR("com.apple.scrollwheel.scaling"),
          kCFPreferencesAnyApplication,
          kCFPreferencesCurrentUser,
          kCFPreferencesAnyHost
        )}) {
      if (CFGetTypeID(value.get()) == CFNumberGetTypeID()) {
        CFNumberGetValue(static_cast<CFNumberRef>(value.get()), kCFNumberDoubleType, &scale);
      } else if (CFGetTypeID(value.get()) == CFStringGetTypeID()) {
        scale = CFStringGetDoubleValue(static_cast<CFStringRef>(value.get()));
      }
    }

    if (!std::isfinite(scale)) {
      scale = DEFAULT_SCROLLWHEEL_SCALING;
    }

    scrollwheel_scaling = scale;
    const auto scroll_scale = std::clamp(scale, 0.0, 1.0);
    constexpr double lines_per_scroll_scale = (DEFAULT_SCROLL_LINES_PER_DETENT - 1.0) / DEFAULT_SCROLLWHEEL_SCALING;
    return std::max(1, static_cast<int>(std::ceil(1.0 + scroll_scale * lines_per_scroll_scale)));
  }

  void cancel_scroll_momentum(macos_input_t *macos_input) {
    scroll_emit_batch_t batch;
    bool need_warp_mark = false;
    {
      std::lock_guard lock(macos_input->scroll_mutex);
      auto &s = macos_input->scroll;
      if (s.in_momentum) {
        const bool had_emitted = !s.momentum_first_tick;
        s.reset_momentum();
        if (had_emitted) {
          queue_gesture_event(batch, s, 0, 0, 0, kCGMomentumScrollPhaseEnd);
        }
        need_warp_mark = s.has_target_loc;
      }
    }
    post_scroll_batch(macos_input, batch);
    if (need_warp_mark) {
      mark_trackpad_scroll_needs_warp_if_suppressed(macos_input);
    }
  }

  double current_scroll_momentum_speed(macos_input_t *macos_input) {
    std::lock_guard lock(macos_input->scroll_mutex);
    const auto &s = macos_input->scroll;
    if (!s.in_momentum) {
      return 0.0;
    }
    const auto now = std::chrono::steady_clock::now();
    const double elapsed = std::max(0.0, std::chrono::duration<double>(now - s.mom_start_time).count());
    if (s.mom_ipados_style) {
      return s.mom_v0_speed * std::exp(-2.0 * elapsed);
    }
    const double duration = std::max(0.001, s.mom_duration);
    const double u = std::clamp(1.0 - elapsed / duration, 0.0, 1.0);
    return s.mom_v0_speed * (u * u * u);
  }

  void continuous_scroll_delta(
    macos_input_t *macos_input,
    const double delta_y_px,
    const double delta_x_px,
    const CGPoint *target_loc
  ) {
    if (delta_y_px == 0.0 && delta_x_px == 0.0) {
      return;
    }

    const auto now = std::chrono::steady_clock::now();
    if (target_loc &&
        macos_input->cursor_restore_bridge &&
        macos_input->cursor_restore_bridge->cursor_suppressed.load(std::memory_order_acquire)) {
      bool warp_target = false;
      {
        std::lock_guard lock(macos_input->scroll_mutex);
        warp_target = !macos_input->scroll.in_gesture || !macos_input->scroll.has_target_loc;
      }
      if (warp_target) {
        CGWarpMouseCursorPosition(*target_loc);
      }
    }

    scroll_emit_batch_t batch;
    {
      std::lock_guard lock(macos_input->scroll_mutex);
      apply_continuous_scroll_locked(
        macos_input->scroll,
        now,
        delta_y_px,
        delta_x_px,
        target_loc,
        false,
        false,
        batch
      );
      macos_input->scroll_cv.notify_one();
    }
    post_scroll_batch(macos_input, batch);
  }

  void finish_continuous_scroll_gesture(macos_input_t *input) {
    const CGPoint anchor = snapshot_momentum_anchor(input);
    scroll_emit_batch_t batch;
    bool need_warp_mark = false;
    {
      std::lock_guard lock(input->scroll_mutex);
      if (input->scroll.in_gesture) {
        need_warp_mark = finish_drag_locked(input->scroll, anchor, std::chrono::steady_clock::now(), false, batch);
        input->scroll_cv.notify_one();
      }
    }
    post_scroll_batch(input, batch);
    if (need_warp_mark) {
      mark_trackpad_scroll_needs_warp_if_suppressed(input);
    }
  }

  void abort_continuous_scroll_gesture_without_momentum(macos_input_t *input) {
    scroll_emit_batch_t batch;
    bool need_warp_mark = false;
    {
      std::lock_guard lock(input->scroll_mutex);
      auto &s = input->scroll;
      if (s.in_gesture) {
        s.in_gesture = false;
        s.explicit_phase = false;
        flush_pending_drag_locked(s, batch);
        if (s.began_posted) {
          queue_gesture_event(batch, s, 0, 0, kCGScrollPhaseCancelled, 0);
        }
        s.clear_velocity();
        need_warp_mark = s.has_target_loc;
        input->scroll_cv.notify_one();
      }
    }
    post_scroll_batch(input, batch);
    if (need_warp_mark) {
      mark_trackpad_scroll_needs_warp_if_suppressed(input);
    }
  }

  void run_scroll_momentum_worker(macos_input_t *macos_input) {
    platf::set_thread_name("input::scrollMomentum");
    platf::adjust_thread_priority(platf::thread_priority_e::high);

    constexpr auto momentum_tick_interval = 8333us;  // 120Hz

    for (;;) {
      scroll_emit_batch_t batch;
      bool need_warp_mark = false;
      bool gesture_timed_out = false;

      {
        std::unique_lock lock(macos_input->scroll_mutex);
        auto &s = macos_input->scroll;
        macos_input->scroll_cv.wait(lock, [&]() {
          return s.stopping || s.in_gesture || s.in_momentum;
        });
        if (s.stopping) {
          return;
        }

        if (s.in_gesture) {
          const auto idle_deadline = s.last_event + effective_scroll_idle_timeout(s);
          macos_input->scroll_cv.wait_until(lock, idle_deadline);
          if (s.stopping) {
            return;
          }
          const auto now = std::chrono::steady_clock::now();
          if (s.in_gesture && now >= s.last_event + effective_scroll_idle_timeout(s)) {
            gesture_timed_out = true;
          }
        } else if (s.in_momentum) {
          macos_input->scroll_cv.wait_until(lock, s.next_mom_tick);
          if (s.stopping) {
            return;
          }
          const auto now = std::chrono::steady_clock::now();
          if (s.in_momentum && now >= s.next_mom_tick) {
            s.next_mom_tick += momentum_tick_interval;
            if (s.next_mom_tick <= now) {
              s.next_mom_tick = now + momentum_tick_interval;
            }
            const double elapsed = std::max(0.0, std::chrono::duration<double>(now - s.mom_start_time).count());

            double target_x = 0.0;
            double target_y = 0.0;
            bool finished = false;
            if (s.mom_ipados_style) {
              constexpr double k = 2.0;
              const double exp_kt = std::exp(-k * elapsed);
              const double factor = (1.0 - exp_kt) / k;
              target_x = s.mom_v0_x * factor;
              target_y = s.mom_v0_y * factor;
              finished = (s.mom_v0_speed * exp_kt < 42.0);
            } else {
              const double duration = std::max(0.001, s.mom_duration);
              const double t_norm = std::clamp(elapsed / duration, 0.0, 1.0);
              const double u = 1.0 - t_norm;
              const double progress = 1.0 - (u * u * u * u);
              target_x = s.mom_total_x * progress;
              target_y = s.mom_total_y * progress;
              finished = (t_norm >= 1.0);
            }

            const int step_x = static_cast<int>(std::lround(target_x - s.mom_emitted_x));
            const int step_y = static_cast<int>(std::lround(target_y - s.mom_emitted_y));
            s.mom_emitted_x += step_x;
            s.mom_emitted_y += step_y;

            if (step_x != 0 || step_y != 0) {
              const uint32_t mom_phase = s.momentum_first_tick ? kCGMomentumScrollPhaseBegin : kCGMomentumScrollPhaseContinue;
              s.momentum_first_tick = false;
              queue_gesture_event(batch, s, step_y, step_x, 0, mom_phase);
            }
            if (finished) {
              const bool do_mom_end = !s.momentum_first_tick;
              need_warp_mark = s.has_target_loc;
              s.reset_momentum();
              if (do_mom_end) {
                queue_gesture_event(batch, s, 0, 0, 0, kCGMomentumScrollPhaseEnd);
              }
            }
          }
        }
      }

      if (gesture_timed_out) {
        const CGPoint anchor = snapshot_momentum_anchor(macos_input);
        std::lock_guard lock(macos_input->scroll_mutex);
        auto &s = macos_input->scroll;
        const auto now = std::chrono::steady_clock::now();
        if (s.in_gesture && now >= s.last_event + effective_scroll_idle_timeout(s)) {
          need_warp_mark = finish_drag_locked(s, anchor, now, true, batch);
        }
      }

      post_scroll_batch(macos_input, batch);
      if (need_warp_mark) {
        mark_trackpad_scroll_needs_warp_if_suppressed(macos_input);
      }
    }
  }

  void scroll(input_t &input, const int high_res_distance) {
    wheel_scroll(input, high_res_distance, false);
  }

  void hscroll(input_t &input, int high_res_distance) {
    wheel_scroll(input, high_res_distance, true);
  }

  void post_trackpad_gesture_packets(
    macos_input_t *macos_input,
    const CGPoint &loc,
    const std::vector<macos_input_policy::trackpad_gesture_packet_t> &packets
  ) noexcept {
    if (!macos_input || packets.empty()) {
      return;
    }
    ensure_event_sources(macos_input);
    constexpr auto kEventTypeGesture = static_cast<CGEventType>(29);
    constexpr auto kSubtypeField = static_cast<CGEventField>(110);
    constexpr auto kMagnifyField = static_cast<CGEventField>(113);
    constexpr auto kRotateField = static_cast<CGEventField>(114);
    constexpr auto kPhaseField = static_cast<CGEventField>(132);

    if (!macos_input->reusable_gesture_event) {
      macos_input->reusable_gesture_event.reset(CGEventCreate(macos_input->source));
    }
    const CGEventRef ev = macos_input->reusable_gesture_event.get();
    if (!ev) {
      return;
    }

    bool primed_target = false;
    for (const auto &pkt : packets) {
      if (!macos_input_policy::trackpad_gesture_emitter_t::is_allowed_packet(pkt)) {
        continue;
      }
      if (!primed_target &&
          pkt.phase == macos_input_policy::trackpad_gesture_emitter_t::phase_began &&
          !is_pen_tip_guard_active(macos_input)) {
        primed_target = true;
        CGWarpMouseCursorPosition(loc);
        CGAssociateMouseAndMouseCursorPosition(true);
        if (const cf_ref_t<CGEventRef> mv {
              CGEventCreateMouseEvent(macos_input->source, kCGEventMouseMoved, loc, kCGMouseButtonLeft)
            }) {
          CGEventSetIntegerValueField(mv.get(), kCGMouseEventClickState, 0);
          CGEventSetFlags(mv.get(), macos_input->kb_flags.load(std::memory_order_relaxed));
          CGEventSetTimestamp(mv.get(), clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
          CGEventPost(kCGHIDEventTap, mv.get());
        }
      }
      CGEventSetType(ev, kEventTypeGesture);
      CGEventSetLocation(ev, loc);
      CGEventSetFlags(ev, macos_input->kb_flags.load(std::memory_order_relaxed));
      CGEventSetIntegerValueField(ev, kSubtypeField, pkt.subtype);
      CGEventSetIntegerValueField(ev, kPhaseField, pkt.phase);
      const auto field_write = macos_input_policy::trackpad_gesture_emitter_t::resolve_value_field_write(pkt);
      CGEventSetDoubleValueField(
        ev,
        field_write.slot == macos_input_policy::cg_gesture_value_slot_e::rotate_114 ? kRotateField : kMagnifyField,
        field_write.value
      );
      CGEventSetTimestamp(ev, clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
      CGEventPost(kCGHIDEventTap, ev);
    }
  }

  void mac_trackpad_gesture(input_t &input, const mac_trackpad_gesture_t &gesture) {
    auto *macos_input = static_cast<macos_input_t *>(input.get());
    if (!macos_input || !config::input.mouse) {
      return;
    }
    if (is_pen_tip_guard_active(macos_input) &&
        gesture.phase != input::voidlink::mac_gesture_end &&
        gesture.phase != input::voidlink::mac_gesture_cancel) {
      return;
    }
    using emitter_t = macos_input_policy::trackpad_gesture_emitter_t;
    const std::int64_t subtype = gesture.is_rotate ? emitter_t::subtype_rotate : emitter_t::subtype_magnify;

    ensure_event_sources(macos_input);
    flush_pending_cursor_restore_for_trackpad(macos_input);
    const auto pt = consume_trackpad_cursor_loc(input);
    const CGPoint loc = CGPointMake(pt.x, pt.y);

    if (gesture.phase == input::voidlink::mac_gesture_begin) {
      abort_continuous_scroll_gesture_without_momentum(macos_input);
      cancel_scroll_momentum(macos_input);
      restore_cursor_from_touch(macos_input);
    }

    std::vector<macos_input_policy::trackpad_gesture_packet_t> pkts;
    if (gesture.phase == input::voidlink::mac_gesture_begin) {
      pkts = macos_input->trackpad_gesture_emitter.begin(subtype);
    } else if (gesture.phase == input::voidlink::mac_gesture_change) {
      pkts = macos_input->trackpad_gesture_emitter.change(subtype, gesture.amount);
    } else if (gesture.phase == input::voidlink::mac_gesture_end) {
      pkts = macos_input->trackpad_gesture_emitter.end(subtype, false);
    } else if (gesture.phase == input::voidlink::mac_gesture_cancel) {
      pkts = macos_input->trackpad_gesture_emitter.end(subtype, true);
    }
    if (!pkts.empty()) {
      post_trackpad_gesture_packets(macos_input, loc, pkts);
    }
  }

  void mac_trackpad_scroll(input_t &input, const mac_trackpad_scroll_t &scroll) {
    auto *macos_input = static_cast<macos_input_t *>(input.get());
    if (!macos_input || !config::input.mouse) {
      return;
    }
    ensure_event_sources(macos_input);
    flush_pending_cursor_restore_for_trackpad(macos_input);

    if (scroll.phase == input::voidlink::mac_gesture_cancel) {
      abort_continuous_scroll_gesture_without_momentum(macos_input);
      cancel_scroll_momentum(macos_input);
      return;
    }

    if (scroll.phase == input::voidlink::mac_gesture_end) {
      const CGPoint anchor = snapshot_momentum_anchor(macos_input);
      const double client_vx = std::clamp(
        scroll_pixels_exact(macos_input, static_cast<double>(scroll.delta_x)),
        -8000.0,
        8000.0
      );
      const double client_vy = std::clamp(
        scroll_pixels_exact(macos_input, static_cast<double>(scroll.delta_y)),
        -8000.0,
        8000.0
      );
      scroll_emit_batch_t batch;
      bool need_warp_mark = false;
      {
        std::lock_guard lock(macos_input->scroll_mutex);
        auto &s = macos_input->scroll;
        if (s.in_gesture) {
          const auto now = std::chrono::steady_clock::now();
          s.vx = client_vx;
          s.vy = client_vy;
          s.last_x_event = now;
          s.last_y_event = now;
          s.last_event = now;
          need_warp_mark = finish_drag_locked(s, anchor, now, false, batch);
          macos_input->scroll_cv.notify_one();
        }
      }
      post_scroll_batch(macos_input, batch);
      if (need_warp_mark) {
        mark_trackpad_scroll_needs_warp_if_suppressed(macos_input);
      }
      return;
    }

    if (scroll.phase != input::voidlink::mac_gesture_begin &&
        scroll.phase != input::voidlink::mac_gesture_change) {
      return;
    }

    const auto now = std::chrono::steady_clock::now();
    const double dx_px = scroll_pixels_exact(macos_input, static_cast<double>(scroll.delta_x));
    const double dy_px = scroll_pixels_exact(macos_input, static_cast<double>(scroll.delta_y));
    scroll_emit_batch_t batch;
    {
      std::lock_guard lock(macos_input->scroll_mutex);
      apply_continuous_scroll_locked(
        macos_input->scroll,
        now,
        dy_px,
        dx_px,
        nullptr,
        true,
        scroll.phase == input::voidlink::mac_gesture_begin,
        batch
      );
      macos_input->scroll_cv.notify_one();
    }
    post_scroll_batch(macos_input, batch);
  }
}  // namespace platf
