/**
 * @file src/platform/macos/av_audio_policy.h
 * @brief CoreAudio-independent buffer, converter, and bounded-call policy.
 */
#pragma once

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
   * If CoreAudio (coreaudiod) hangs, timed-out work is detached cleanly so audio setup
   * and teardown never deadlock or trigger the fatal session join watchdog. While any
   * earlier audio call remains blocked in CoreAudio, optional short-circuiting prevents
   * spawning unbounded stuck jobs on subsequent reconnects.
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

  /// Shared CoreAudio guard for macOS audio capture setup and teardown.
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
