/**
 * @file tests/unit/platform/macos/test_av_audio.mm
 * @brief Platform-audio-independent AV buffer policy tests.
 */
#ifdef __APPLE__

  #include "../../../tests_common.h"

  #include <src/platform/macos/av_audio_policy.h>

  #include <array>
  #include <atomic>
  #include <chrono>
  #include <condition_variable>
  #include <mutex>
  #include <numeric>
  #include <thread>

using namespace platf::av_audio_policy;

class AVAudioBufferTest: public testing::TestWithParam<std::uint32_t> {};

INSTANTIATE_TEST_SUITE_P(
  ChannelLayouts,
  AVAudioBufferTest,
  testing::Values(1u, 2u, 8u, 32u)
);

TEST_P(AVAudioBufferTest, InitializeSizesBufferForChannelCount) {
  buffer_t buffer;
  buffer.initialize(GetParam());

  EXPECT_TRUE(buffer.initialized());
  EXPECT_EQ(buffer.capacity(), ring_buffer_bytes(GetParam()));
  EXPECT_EQ(buffer.available(), 0u);
}

TEST(AVAudioBufferPolicy, LifecycleSupportsReinitializeAndRepeatedCleanup) {
  buffer_t buffer;
  EXPECT_FALSE(buffer.initialized());

  buffer.initialize(1);
  const auto mono_capacity = buffer.capacity();
  buffer.initialize(2);
  EXPECT_TRUE(buffer.initialized());
  EXPECT_EQ(buffer.capacity(), mono_capacity * 2);

  buffer.cleanup();
  EXPECT_FALSE(buffer.initialized());
  EXPECT_EQ(buffer.capacity(), 0u);
  EXPECT_EQ(buffer.available(), 0u);
  buffer.cleanup();
  EXPECT_FALSE(buffer.initialized());
}

TEST(AVAudioBufferPolicy, AppendsDeterministicSamplesAndCapsAtCapacity) {
  buffer_t buffer;
  buffer.initialize(1);
  std::vector<float> samples(buffer.capacity() / sizeof(float) + 16);
  std::iota(samples.begin(), samples.end(), 0.0f);

  buffer.append(samples);

  EXPECT_EQ(buffer.available(), buffer.capacity());
  ASSERT_FALSE(buffer.samples().empty());
  EXPECT_FLOAT_EQ(buffer.samples().front(), 0.0f);
  EXPECT_FLOAT_EQ(buffer.samples().back(), static_cast<float>(buffer.samples().size() - 1));
}

TEST(AVAudioBufferPolicy, AppendBeforeInitializationIsIgnored) {
  buffer_t buffer;
  const std::array<float, 2> samples {1.0f, 2.0f};
  buffer.append(samples);
  EXPECT_EQ(buffer.available(), 0u);
}

TEST(AVAudioConverterPolicy, ReturnsRequestedFramesAndAdvancesInput) {
  std::vector<float> samples(256 * 2);
  std::iota(samples.begin(), samples.end(), 0.0f);
  converter_input_t input {samples.data(), 256, 0, 2};

  const auto first = next_converter_chunk(input, 128);
  EXPECT_EQ(first.data, samples.data());
  EXPECT_EQ(first.frames, 128u);
  EXPECT_EQ(first.channels, 2u);
  EXPECT_EQ(first.bytes(), 128u * 2u * sizeof(float));
  EXPECT_EQ(input.provided_frames, 128u);

  const auto second = next_converter_chunk(input, 256);
  EXPECT_EQ(second.data, samples.data() + 256);
  EXPECT_EQ(second.frames, 128u);
  EXPECT_EQ(input.provided_frames, 256u);
}

TEST(AVAudioConverterPolicy, EmptyInvalidAndExhaustedInputReturnNoFrames) {
  converter_input_t empty {};
  EXPECT_EQ(next_converter_chunk(empty, 128).frames, 0u);

  std::array<float, 4> samples {};
  converter_input_t no_channels {samples.data(), 2, 0, 0};
  EXPECT_EQ(next_converter_chunk(no_channels, 2).frames, 0u);

  converter_input_t exhausted {samples.data(), 2, 2, 2};
  EXPECT_EQ(next_converter_chunk(exhausted, 2).frames, 0u);
}

TEST(CoreAudioCallGuard, CompletesFastCallsWithoutBlockingSubsequentCalls) {
  coreaudio_call_guard_t guard;
  EXPECT_FALSE(guard.has_blocked_calls());

  const auto ok_res = guard.run_bounded(
    std::chrono::milliseconds {200},
    true,
    []() { return true; }
  );
  EXPECT_EQ(ok_res.status, bounded_call_status_e::completed);
  EXPECT_TRUE(ok_res.ok);
  EXPECT_FALSE(guard.has_blocked_calls());

  const auto fail_res = guard.run_bounded(
    std::chrono::milliseconds {200},
    true,
    []() { return false; }
  );
  EXPECT_EQ(fail_res.status, bounded_call_status_e::completed);
  EXPECT_FALSE(fail_res.ok);
  EXPECT_FALSE(guard.has_blocked_calls());
}

TEST(CoreAudioCallGuard, TimesOutHungCallShortCircuitsNewSetupAndCleansUpOnLateReturn) {
  coreaudio_call_guard_t guard;

  struct gate_t {
    std::mutex mutex;
    std::condition_variable cv;
    bool release_worker = false;
    bool cleanup_ran = false;
    bool cleanup_saw_ok = false;
  };

  auto gate = std::make_shared<gate_t>();

  const auto timed_out = guard.run_bounded(
    std::chrono::milliseconds {30},
    true,
    [gate]() {
      std::unique_lock lock {gate->mutex};
      gate->cv.wait(lock, [&] { return gate->release_worker; });
      return true;
    },
    [gate](bool ok) {
      std::lock_guard lock {gate->mutex};
      gate->cleanup_ran = true;
      gate->cleanup_saw_ok = ok;
      gate->cv.notify_all();
    }
  );

  EXPECT_EQ(timed_out.status, bounded_call_status_e::timed_out);
  EXPECT_FALSE(timed_out.ok);
  EXPECT_TRUE(guard.has_blocked_calls());
  EXPECT_EQ(guard.blocked_count(), 1u);

  // Subsequent setup with skip_if_blocked=true short-circuits immediately without running work.
  std::atomic_bool skipped_work_ran {false};
  const auto skipped = guard.run_bounded(
    std::chrono::milliseconds {200},
    true,
    [&]() {
      skipped_work_ran.store(true);
      return true;
    }
  );
  EXPECT_EQ(skipped.status, bounded_call_status_e::skipped_blocked);
  EXPECT_FALSE(skipped_work_ran.load());

  // Teardown calls with skip_if_blocked=false still execute even while another call is stuck.
  const auto teardown = guard.run_bounded(
    std::chrono::milliseconds {200},
    false,
    []() { return true; }
  );
  EXPECT_EQ(teardown.status, bounded_call_status_e::completed);
  EXPECT_TRUE(teardown.ok);

  // Unblock the hung call and verify late cleanup runs and unblocks future setups.
  {
    std::lock_guard lock {gate->mutex};
    gate->release_worker = true;
  }
  gate->cv.notify_all();

  {
    std::unique_lock lock {gate->mutex};
    ASSERT_TRUE(gate->cv.wait_for(lock, std::chrono::seconds {2}, [&] { return gate->cleanup_ran; }));
    EXPECT_TRUE(gate->cleanup_saw_ok);
  }

  // Wait briefly for the post-cleanup blocked_count decrement to become visible.
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds {1};
  while (guard.has_blocked_calls() && std::chrono::steady_clock::now() < deadline) {
    std::this_thread::sleep_for(std::chrono::milliseconds {5});
  }
  EXPECT_FALSE(guard.has_blocked_calls());

  const auto recovered = guard.run_bounded(
    std::chrono::milliseconds {200},
    true,
    []() { return true; }
  );
  EXPECT_EQ(recovered.status, bounded_call_status_e::completed);
  EXPECT_TRUE(recovered.ok);
}

TEST(CoreAudioCallGuardCBridge, SharesBlockedStateAcrossCallersAndRecoversAfterLateReturn) {
  EXPECT_FALSE(platf_coreaudio_has_blocked_calls());
  EXPECT_FALSE(shared_coreaudio_guard().has_blocked_calls());

  const auto fast_ok = platf_coreaudio_run_bounded(
    200,
    true,
    [](void *) -> bool { return true; },
    nullptr,
    nullptr
  );
  EXPECT_EQ(fast_ok, PLATF_COREAUDIO_CALL_OK);

  const auto fast_fail = platf_coreaudio_run_bounded(
    200,
    true,
    [](void *) -> bool { return false; },
    nullptr,
    nullptr
  );
  EXPECT_EQ(fast_fail, PLATF_COREAUDIO_CALL_FAILED);

  struct c_gate_t {
    std::mutex mutex;
    std::condition_variable cv;
    bool release_worker = false;
    bool abandoned_ran = false;
    bool abandoned_ok = false;
  };
  auto *gate = new c_gate_t {};

  const auto timed_out = platf_coreaudio_run_bounded(
    30,
    true,
    [](void *raw) -> bool {
      auto *g = static_cast<c_gate_t *>(raw);
      std::unique_lock lock {g->mutex};
      g->cv.wait(lock, [&] { return g->release_worker; });
      return true;
    },
    [](void *raw, bool ok) {
      auto *g = static_cast<c_gate_t *>(raw);
      std::lock_guard lock {g->mutex};
      g->abandoned_ran = true;
      g->abandoned_ok = ok;
      g->cv.notify_all();
    },
    gate
  );
  EXPECT_EQ(timed_out, PLATF_COREAUDIO_CALL_TIMED_OUT);
  EXPECT_TRUE(platf_coreaudio_has_blocked_calls());
  EXPECT_TRUE(shared_coreaudio_guard().has_blocked_calls());

  std::atomic_bool skipped_ran {false};
  const auto skipped = platf_coreaudio_run_bounded(
    200,
    true,
    [](void *raw) -> bool {
      static_cast<std::atomic_bool *>(raw)->store(true);
      return true;
    },
    nullptr,
    &skipped_ran
  );
  EXPECT_EQ(skipped, PLATF_COREAUDIO_CALL_SKIPPED_BLOCKED);
  EXPECT_FALSE(skipped_ran.load());

  {
    std::lock_guard lock {gate->mutex};
    gate->release_worker = true;
  }
  gate->cv.notify_all();

  {
    std::unique_lock lock {gate->mutex};
    ASSERT_TRUE(gate->cv.wait_for(lock, std::chrono::seconds {2}, [&] { return gate->abandoned_ran; }));
    EXPECT_TRUE(gate->abandoned_ok);
  }

  const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds {1};
  while (platf_coreaudio_has_blocked_calls() && std::chrono::steady_clock::now() < deadline) {
    std::this_thread::sleep_for(std::chrono::milliseconds {5});
  }
  EXPECT_FALSE(platf_coreaudio_has_blocked_calls());
  EXPECT_FALSE(shared_coreaudio_guard().has_blocked_calls());
  delete gate;
}

#endif  // __APPLE__
