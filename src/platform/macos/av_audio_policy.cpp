/**
 * @file src/platform/macos/av_audio_policy.cpp
 * @brief CoreAudio-independent buffer and converter policy.
 */
#include "av_audio_policy.h"

#include <algorithm>
#include <condition_variable>
#include <dispatch/dispatch.h>
#include <mutex>
#include <utility>

namespace platf::av_audio_policy {
  coreaudio_call_guard_t::coreaudio_call_guard_t():
      _blocked_calls(std::make_shared<std::atomic<std::size_t>>(0)) {}

  bool coreaudio_call_guard_t::has_blocked_calls() const {
    return blocked_count() > 0;
  }

  std::size_t coreaudio_call_guard_t::blocked_count() const {
    return _blocked_calls ? _blocked_calls->load(std::memory_order_acquire) : 0;
  }

  bounded_call_result_t coreaudio_call_guard_t::run_bounded(
    std::chrono::milliseconds timeout,
    bool skip_if_blocked,
    std::function<bool()> work,
    std::function<void(bool)> on_abandoned_complete
  ) {
    if (!work) {
      return {bounded_call_status_e::completed, false};
    }

    if (skip_if_blocked && has_blocked_calls()) {
      return {bounded_call_status_e::skipped_blocked, false};
    }

    struct call_state_t {
      std::mutex mutex;
      std::condition_variable cv;
      bool finished = false;
      bool abandoned = false;
      bool work_ok = false;
      std::shared_ptr<std::atomic<std::size_t>> blocked_calls;
    };

    struct job_ctx_t {
      std::shared_ptr<call_state_t> state;
      std::function<bool()> work;
      std::function<void(bool)> on_abandoned_complete;
    };

    auto state = std::make_shared<call_state_t>();
    state->blocked_calls = _blocked_calls;

    auto *job = new job_ctx_t {state, std::move(work), std::move(on_abandoned_complete)};
    dispatch_async_f(
      dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0),
      job,
      [](void *raw) {
        std::unique_ptr<job_ctx_t> ctx {static_cast<job_ctx_t *>(raw)};
        bool ok = false;
        try {
          ok = ctx->work();
        } catch (...) {
          ok = false;
        }

        bool was_abandoned = false;
        {
          std::lock_guard lock {ctx->state->mutex};
          ctx->state->work_ok = ok;
          ctx->state->finished = true;
          was_abandoned = ctx->state->abandoned;
          ctx->state->cv.notify_one();
        }

        if (was_abandoned) {
          if (ctx->on_abandoned_complete) {
            try {
              ctx->on_abandoned_complete(ok);
            } catch (...) {}
          }
          if (ctx->state->blocked_calls) {
            ctx->state->blocked_calls->fetch_sub(1, std::memory_order_acq_rel);
          }
        }
      }
    );

    std::unique_lock lock {state->mutex};
    const auto clamped_timeout = timeout.count() > 0 ? timeout : std::chrono::milliseconds {0};
    if (state->cv.wait_for(lock, clamped_timeout, [&] { return state->finished; })) {
      return {bounded_call_status_e::completed, state->work_ok};
    }

    state->abandoned = true;
    if (state->blocked_calls) {
      state->blocked_calls->fetch_add(1, std::memory_order_acq_rel);
    }
    return {bounded_call_status_e::timed_out, false};
  }

  coreaudio_call_guard_t &shared_coreaudio_guard() {
    static coreaudio_call_guard_t guard;
    return guard;
  }

  std::size_t ring_buffer_bytes(std::uint32_t channels) {
    return static_cast<std::size_t>(6) * 240 * channels * sizeof(float);
  }

  std::size_t converter_chunk_t::bytes() const {
    return static_cast<std::size_t>(frames) * channels * sizeof(float);
  }

  converter_chunk_t next_converter_chunk(converter_input_t &input, std::uint32_t requested_frames) {
    if (!input.data || input.channels == 0 || input.provided_frames >= input.total_frames) {
      return {};
    }
    const auto frames = std::min(requested_frames, input.total_frames - input.provided_frames);
    auto *data = input.data + static_cast<std::size_t>(input.provided_frames) * input.channels;
    input.provided_frames += frames;
    return {data, frames, input.channels};
  }

  void buffer_t::initialize(std::uint32_t channels) {
    cleanup();
    _capacity_bytes = ring_buffer_bytes(channels);
    _samples.reserve(_capacity_bytes / sizeof(float));
    _initialized = true;
  }

  void buffer_t::cleanup() {
    _samples.clear();
    _samples.shrink_to_fit();
    _capacity_bytes = 0;
    _initialized = false;
  }

  bool buffer_t::initialized() const {
    return _initialized;
  }

  std::size_t buffer_t::capacity() const {
    return _capacity_bytes;
  }

  std::size_t buffer_t::available() const {
    return _samples.size() * sizeof(float);
  }

  void buffer_t::append(std::span<const float> samples) {
    if (!_initialized) {
      return;
    }
    const auto remaining = (_capacity_bytes / sizeof(float)) - _samples.size();
    const auto count = std::min(remaining, samples.size());
    _samples.insert(_samples.end(), samples.begin(), samples.begin() + static_cast<std::ptrdiff_t>(count));
  }

  const std::vector<float> &buffer_t::samples() const {
    return _samples;
  }
}  // namespace platf::av_audio_policy
