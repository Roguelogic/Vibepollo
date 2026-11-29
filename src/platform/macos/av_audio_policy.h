/**
 * @file src/platform/macos/av_audio_policy.h
 * @brief CoreAudio-independent buffer and converter policy.
 */
#pragma once

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum {
  PLATF_COREAUDIO_CALL_OK = 0,
  PLATF_COREAUDIO_CALL_FAILED = 1,
  PLATF_COREAUDIO_CALL_TIMED_OUT = 2,
  PLATF_COREAUDIO_CALL_SKIPPED_BLOCKED = 3,
};

typedef bool (*platf_coreaudio_work_fn)(void *ctx);
typedef void (*platf_coreaudio_abandoned_fn)(void *ctx, bool ok);

bool platf_coreaudio_has_blocked_calls(void);
int platf_coreaudio_run_bounded(
  uint32_t timeout_ms,
  bool skip_if_blocked,
  platf_coreaudio_work_fn work,
  platf_coreaudio_abandoned_fn on_abandoned,
  void *ctx
);

#ifdef __cplusplus
}

  #include <atomic>
  #include <chrono>
  #include <cstddef>
  #include <cstdint>
  #include <functional>
  #include <memory>
  #include <span>
  #include <vector>

namespace platf::av_audio_policy {
  enum class bounded_call_status_e {
    completed,
    timed_out,
    skipped_blocked,
  };

  struct bounded_call_result_t {
    bounded_call_status_e status = bounded_call_status_e::skipped_blocked;
    bool ok = false;
  };

  /**
   * @brief Runs potentially blocking CoreAudio setup/teardown work with a bounded wait.
   *
   * If CoreAudio (coreaudiod) hangs, timed-out work is detached cleanly so stream startup
   * and teardown never deadlock or trigger the fatal session join watchdog. While any
   * earlier call remains blocked in CoreAudio, optional short-circuiting prevents spawning
   * unbounded stuck worker threads on subsequent reconnects.
   */
  class coreaudio_call_guard_t {
  public:
    coreaudio_call_guard_t();

    bool has_blocked_calls() const;
    std::size_t blocked_count() const;

    bounded_call_result_t run_bounded(
      std::chrono::milliseconds timeout,
      bool skip_if_blocked,
      std::function<bool()> work,
      std::function<void(bool)> on_abandoned_complete = {}
    );

  private:
    std::shared_ptr<std::atomic<std::size_t>> _blocked_calls;
  };

  /// Process-wide CoreAudio guard shared between audio capture and ScreenCaptureKit init.
  coreaudio_call_guard_t &shared_coreaudio_guard();

  std::size_t ring_buffer_bytes(std::uint32_t channels);

  struct converter_input_t {
    float *data = nullptr;
    std::uint32_t total_frames = 0;
    std::uint32_t provided_frames = 0;
    std::uint32_t channels = 0;
  };

  struct converter_chunk_t {
    float *data = nullptr;
    std::uint32_t frames = 0;
    std::uint32_t channels = 0;
    std::size_t bytes() const;
  };

  converter_chunk_t next_converter_chunk(converter_input_t &input, std::uint32_t requested_frames);

  class buffer_t {
  public:
    void initialize(std::uint32_t channels);
    void cleanup();
    bool initialized() const;
    std::size_t capacity() const;
    std::size_t available() const;
    void append(std::span<const float> samples);
    const std::vector<float> &samples() const;

  private:
    bool _initialized = false;
    std::size_t _capacity_bytes = 0;
    std::vector<float> _samples;
  };
}  // namespace platf::av_audio_policy
#endif  // __cplusplus
