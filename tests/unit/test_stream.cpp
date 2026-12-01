/**
 * @file tests/unit/test_stream.cpp
 * @brief Test src/stream.*
 */

#include "../tests_common.h"
#include "src/deferred_stream_start_policy.h"
#include "src/haptics_gain.h"
#include "src/send_result_observation.h"
#include "src/stream_protocol.h"
#include "src/video_adaptive_pacing.h"
#include "src/video_pacing_policy.h"
#include "src/video_send.h"

namespace {
  using haptics_packet_t = std::array<std::uint8_t, 960>;

  int haptics_sample(const haptics_packet_t &packet, std::size_t index) {
    const int raw = packet[index * 2] | (int(packet[index * 2 + 1]) << 8);
    return raw >= 0x8000 ? raw - 0x10000 : raw;
  }

  void set_haptics_sample(haptics_packet_t &packet, std::size_t index, int sample) {
    const auto encoded = static_cast<std::uint16_t>(sample);
    packet[index * 2] = static_cast<std::uint8_t>(encoded);
    packet[index * 2 + 1] = static_cast<std::uint8_t>(encoded >> 8);
  }

  haptics_packet_t haptics_packet(int left, int right) {
    haptics_packet_t packet {};
    for (std::size_t frame = 0; frame < packet.size() / 4; ++frame) {
      set_haptics_sample(packet, frame * 2, left);
      set_haptics_sample(packet, frame * 2 + 1, right);
    }
    return packet;
  }

  constexpr auto haptics_time = std::chrono::steady_clock::time_point {};
}  // namespace

TEST(HapticsGain, UnityPreservesEverySampleBit) {
  auto packet = haptics_packet(-32768, 32767);
  set_haptics_sample(packet, 2, -1);
  set_haptics_sample(packet, 3, 0);
  const auto original = packet;
  stream::haptics_gain_t processor;
  processor.apply(packet, 1.0, 0, haptics_time);
  EXPECT_EQ(packet, original);
}

TEST(HapticsGain, SharedLiftPreservesGapWithNearMaximumEffect) {
  for (const int sign : {1, -1}) {
    auto packet = haptics_packet(sign * 6553, sign * 29490);
    stream::haptics_gain_t processor;
    processor.apply(packet, 2.0, 0, haptics_time);
    const int left = std::abs(haptics_sample(packet, 0));
    const int right = std::abs(haptics_sample(packet, 1));
    // Approximately 20,90 -> 30,100; neither actuator crosses the other.
    EXPECT_EQ(right, sign > 0 ? 32767 : 32768);
    EXPECT_EQ(right - left, 29490 - 6553);
    EXPECT_GT(left, 6553);
  }
}

TEST(HapticsGain, ScalesWaveformShapeWithoutOffsetsOrFlatPeaks) {
  auto packet = haptics_packet(10000, 20000);
  set_haptics_sample(packet, 2, -10000);
  set_haptics_sample(packet, 3, -20000);
  set_haptics_sample(packet, 4, 5000);
  set_haptics_sample(packet, 5, 10000);
  set_haptics_sample(packet, 6, 0);
  set_haptics_sample(packet, 7, 0);
  stream::haptics_gain_t processor;
  processor.apply(packet, 1.5, 0, haptics_time);
  const std::array<int, 8> expected {15000, 25000, -15000, -25000, 7500, 12500, 0, 0};
  for (std::size_t index = 0; index < expected.size(); ++index) {
    EXPECT_EQ(haptics_sample(packet, index), expected[index]);
  }
}

TEST(HapticsGain, FullScaleLeavesBothEffectsUnchanged) {
  for (const int limit : {-32768, 32767}) {
    auto packet = haptics_packet(10000, limit);
    const auto original = packet;
    stream::haptics_gain_t processor;
    processor.apply(packet, 4.0, 0, haptics_time);
    EXPECT_EQ(packet, original);
  }
}

TEST(HapticsGain, SilenceDoesNotBlockOtherActuatorOrCreateVibration) {
  auto packet = haptics_packet(0, 10000);
  stream::haptics_gain_t processor;
  processor.apply(packet, 2.0, 0, haptics_time);
  EXPECT_EQ(haptics_sample(packet, 0), 0);
  EXPECT_EQ(haptics_sample(packet, 1), 20000);
  auto silence = haptics_packet(0, 0);
  processor.apply(silence, 4.0, 1, haptics_time + std::chrono::milliseconds {5});
  EXPECT_EQ(silence, haptics_packet(0, 0));
}

TEST(HapticsGain, TinySignalsNeverExceedRequestedAmplification) {
  auto packet = haptics_packet(1, 30000);
  stream::haptics_gain_t processor;
  processor.apply(packet, 4.0, 0, haptics_time);
  EXPECT_EQ(haptics_sample(packet, 0), 4);
  EXPECT_EQ(haptics_sample(packet, 1), 30003);
}

TEST(HapticsGain, AttenuationAndMuteStayLinear) {
  auto packet = haptics_packet(1000, -1000);
  stream::haptics_gain_t processor;
  processor.apply(packet, 0.5, 0, haptics_time);
  EXPECT_EQ(haptics_sample(packet, 0), 500);
  EXPECT_EQ(haptics_sample(packet, 1), -500);
  processor.apply(packet, 0.0, 1, haptics_time);
  EXPECT_EQ(packet, haptics_packet(0, 0));
}

TEST(HapticsGain, EasesRecoveryAndImmediatelyRespectsNewHeadroom) {
  stream::haptics_gain_t processor;
  auto full = haptics_packet(10000, 32767);
  processor.apply(full, 2.0, 0, haptics_time);
  auto recovery = haptics_packet(10000, 20000);
  processor.apply(recovery, 2.0, 1, haptics_time + std::chrono::milliseconds {5});
  const int first = haptics_sample(recovery, 0);
  EXPECT_EQ(first, 10000);
  EXPECT_LT(first, 20000);
  EXPECT_EQ(haptics_sample(recovery, 1) - first, 10000);
  for (std::uint32_t sequence = 2; sequence <= 60; ++sequence) {
    recovery = haptics_packet(10000, 20000);
    processor.apply(recovery, 2.0, sequence, haptics_time + std::chrono::milliseconds {5 * sequence});
  }
  EXPECT_GT(haptics_sample(recovery, 0), first);
  auto impact = haptics_packet(10000, 30000);
  processor.apply(impact, 2.0, 61, haptics_time + std::chrono::milliseconds {305});
  EXPECT_EQ(haptics_sample(impact, 0), 12767);
  EXPECT_EQ(haptics_sample(impact, 1), 32767);
}

TEST(HapticsGain, RecentImpactKeepsSameLiftForFollowingWeakEffect) {
  stream::haptics_gain_t processor;
  auto strong = haptics_packet(29490, 29490);
  processor.apply(strong, 2.0, 0, haptics_time);
  const int strong_output = haptics_sample(strong, 0);
  auto weak = haptics_packet(6553, 6553);
  processor.apply(weak, 2.0, 1, haptics_time + std::chrono::milliseconds {5});
  EXPECT_EQ(strong_output - haptics_sample(weak, 0), 29490 - 6553);
  EXPECT_EQ(haptics_sample(weak, 0), 9830);
}

TEST(HapticsGain, BriefSilenceRetainsContrastWithPreviousEffect) {
  stream::haptics_gain_t processor;
  auto strong = haptics_packet(29490, 29490);
  processor.apply(strong, 2.0, 0, haptics_time);
  auto silence = haptics_packet(0, 0);
  processor.apply(silence, 2.0, 1, haptics_time + std::chrono::milliseconds {5});
  EXPECT_EQ(silence, haptics_packet(0, 0));
  auto weak = haptics_packet(6553, 6553);
  processor.apply(weak, 2.0, 2, haptics_time + std::chrono::milliseconds {10});
  EXPECT_EQ(haptics_sample(weak, 0), 9830);
  EXPECT_EQ(haptics_sample(strong, 0) - haptics_sample(weak, 0), 29490 - 6553);
}

TEST(HapticsGain, PeakHoldReleasesGraduallyInsteadOfSuddenlyBoostingQuietEffect) {
  stream::haptics_gain_t processor;
  auto strong = haptics_packet(29490, 29490);
  processor.apply(strong, 2.0, 0, haptics_time);
  int last_output = 0;
  for (std::uint32_t sequence = 1; sequence <= 20; ++sequence) {
    auto weak = haptics_packet(6553, 6553);
    processor.apply(weak, 2.0, sequence, haptics_time + std::chrono::milliseconds {sequence * 5});
    EXPECT_EQ(haptics_sample(weak, 0), 9830);
    last_output = haptics_sample(weak, 0);
  }
  auto released = haptics_packet(6553, 6553);
  processor.apply(released, 2.0, 21, haptics_time + std::chrono::milliseconds {105});
  EXPECT_GT(haptics_sample(released, 0), last_output);
  EXPECT_LT(haptics_sample(released, 0), 13106);
}

TEST(HapticsGain, GapsSilenceAndSettingsChangesResetHistory) {
  for (const int reset_case : {0, 1, 2, 3, 4}) {
    stream::haptics_gain_t processor;
    auto full = haptics_packet(10000, 32767);
    processor.apply(full, 2.0, 0, haptics_time);
    if (reset_case == 2) {
      auto silence = haptics_packet(0, 0);
      for (std::uint32_t sequence = 1; sequence <= 21; ++sequence) {
        processor.apply(silence, 2.0, sequence, haptics_time + std::chrono::milliseconds {sequence * 5});
      }
    }
    auto packet = haptics_packet(10000, 20000);
    const auto sequence = reset_case == 0 ? 10u : reset_case == 2 ? 22u : 1u;
    const auto time = haptics_time + std::chrono::milliseconds {reset_case == 1 ? 60 : reset_case == 2 ? 110 : reset_case == 4 ? -5 : 10};
    const double strength = reset_case == 3 ? 1.5 : 2.0;
    processor.apply(packet, strength, sequence, time);
    EXPECT_EQ(haptics_sample(packet, 0), reset_case == 3 ? 15000 : 20000);
    EXPECT_EQ(haptics_sample(packet, 1), reset_case == 3 ? 25000 : 30000);
  }
}

TEST(HapticsGain, SequenceWrapKeepsSmoothingAndControllersHaveIndependentHistory) {
  stream::haptics_gain_t first;
  stream::haptics_gain_t second;
  auto full = haptics_packet(10000, 32767);
  first.apply(full, 2.0, UINT32_MAX, haptics_time);
  auto one = haptics_packet(10000, 20000);
  auto two = one;
  first.apply(one, 2.0, 0, haptics_time + std::chrono::milliseconds {5});
  second.apply(two, 2.0, 0, haptics_time + std::chrono::milliseconds {5});
  EXPECT_LT(haptics_sample(one, 0), haptics_sample(two, 0));
  EXPECT_EQ(haptics_sample(two, 0), 20000);
}

TEST(HapticsGain, FullSignedRangePreservesSignAndPeakStrengthGap) {
  for (const double strength : {1.1, 1.5, 2.0, 4.0}) {
    for (int left = -32768; left <= 32767; ++left) {
      // A fresh packet pair exercises every signed input against a loud effect.
      std::array<std::uint8_t, 4> bytes {};
      const auto encoded = static_cast<std::uint16_t>(left);
      bytes[0] = static_cast<std::uint8_t>(encoded);
      bytes[1] = static_cast<std::uint8_t>(encoded >> 8);
      bytes[2] = 0x30;
      bytes[3] = 0x75;  // 30000
      stream::haptics_gain_t processor;
      processor.apply(bytes, strength, 0, haptics_time);
      const int raw_left = bytes[0] | (int(bytes[1]) << 8);
      const int output_left = raw_left >= 0x8000 ? raw_left - 0x10000 : raw_left;
      const int output_right = bytes[2] | (int(bytes[3]) << 8);
      ASSERT_GE(output_right, 30000);
      ASSERT_LE(output_right, 32767);
      if (left == 0) {
        ASSERT_EQ(output_left, 0);
        continue;
      }
      ASSERT_EQ(output_left < 0, left < 0);
      ASSERT_GE(std::abs(output_left), std::abs(left));
      ASSERT_LE(std::abs(output_left), std::ceil(std::abs(left) * strength));
      const double limit = left < 0 ? 32768.0 : 32767.0;
      const double original_gap = 30000 / 32767.0 - std::abs(left) / limit;
      const double output_gap = output_right / 32767.0 - std::abs(output_left) / limit;
      ASSERT_NEAR(output_gap, original_gap, 1.0 / 32767.0);
    }
  }
}

TEST(HapticsGain, InvalidInputsLeaveSamplesUnchanged) {
  for (const double strength : {-1.0, 5.0, std::numeric_limits<double>::infinity(), std::numeric_limits<double>::quiet_NaN()}) {
    auto packet = haptics_packet(10000, -20000);
    const auto original = packet;
    stream::haptics_gain_t processor;
    processor.apply(packet, strength, 0, haptics_time);
    EXPECT_EQ(packet, original);
  }
  std::array<std::uint8_t, 3> malformed {1, 2, 3};
  const auto original = malformed;
  stream::haptics_gain_t processor;
  processor.apply(malformed, 2.0, 0, haptics_time);
  EXPECT_EQ(malformed, original);
}
namespace {
  class lifecycle_mutex_stub_t {
  public:
    explicit lifecycle_mutex_stub_t(const bool available):
        available_ {available} {
    }

    void lock() {
      ++blocking_lock_calls;
      locked = true;
    }

    bool try_lock() {
      ++try_lock_calls;
      if (!available_) {
        return false;
      }
      locked = true;
      return true;
    }

    void unlock() {
      ++unlock_calls;
      locked = false;
    }

    void set_available(const bool available) {
      available_ = available;
    }

    int blocking_lock_calls {0};
    int try_lock_calls {0};
    int unlock_calls {0};
    bool locked {false};

  private:
    bool available_;
  };
}  // namespace

TEST(DeferredStreamStartPolicy, ContendedLifecycleGatePreservesPendingWorkWithoutBlocking) {
  lifecycle_mutex_stub_t lifecycle_gate {false};
  bool pending = true;
  int apply_calls = 0;

  const auto apply_pending = [&] {
    ++apply_calls;
    pending = false;
    return true;
  };
  const bool initially_applied = stream::deferred_start::try_apply_with_lifecycle_gate(
    lifecycle_gate,
    apply_pending
  );

  EXPECT_FALSE(initially_applied);
  EXPECT_TRUE(pending);
  EXPECT_EQ(apply_calls, 0);
  EXPECT_EQ(lifecycle_gate.blocking_lock_calls, 0);
  EXPECT_EQ(lifecycle_gate.try_lock_calls, 1);
  EXPECT_EQ(lifecycle_gate.unlock_calls, 0);

  lifecycle_gate.set_available(true);
  const bool retried = stream::deferred_start::try_apply_with_lifecycle_gate(
    lifecycle_gate,
    apply_pending
  );

  EXPECT_TRUE(retried);
  EXPECT_FALSE(pending);
  EXPECT_EQ(apply_calls, 1);
  EXPECT_EQ(lifecycle_gate.blocking_lock_calls, 0);
  EXPECT_EQ(lifecycle_gate.try_lock_calls, 2);
  EXPECT_EQ(lifecycle_gate.unlock_calls, 1);
}

TEST(DeferredStreamStartPolicy, ReadyWorkRunsWhileHoldingTheLifecycleGate) {
  lifecycle_mutex_stub_t lifecycle_gate {true};
  bool pending = true;
  bool applied_while_locked = false;

  const bool applied = stream::deferred_start::try_apply_with_lifecycle_gate(
    lifecycle_gate,
    [&] {
      applied_while_locked = lifecycle_gate.locked;
      pending = false;
      return true;
    }
  );

  EXPECT_TRUE(applied);
  EXPECT_TRUE(applied_while_locked);
  EXPECT_FALSE(pending);
  EXPECT_EQ(lifecycle_gate.blocking_lock_calls, 0);
  EXPECT_EQ(lifecycle_gate.try_lock_calls, 1);
  EXPECT_EQ(lifecycle_gate.unlock_calls, 1);
  EXPECT_FALSE(lifecycle_gate.locked);
}

TEST(VideoSendBatchTests, OrdinaryBatchQuantumUsesFecExpandedFrameAndBitrateDemand) {
  constexpr std::size_t payload_bytes = 1376;
  constexpr std::size_t wire_bytes = 1474;
  constexpr std::size_t block_size = 1408;
  constexpr std::size_t prefix_size = 32;
  constexpr std::size_t datagram_bytes = block_size + prefix_size;
  constexpr std::size_t configured_max = 64 * 1024;

  const auto small_frame = stream::pacing::packets_per_ms(0, 200000, payload_bytes, wire_bytes, 5, 120, 0);
  const auto keyframe_packets = stream::pacing::fec_expanded_packets(161, 20, 2);
  EXPECT_EQ(keyframe_packets, 194u);
  EXPECT_EQ(stream::pacing::fec_expanded_packets(3, 20, 4), 7u);
  const auto keyframe_quantum = stream::pacing::packets_per_ms(0, 170000, payload_bytes, wire_bytes, keyframe_packets, 120, 0);
  EXPECT_EQ(small_frame, 19u);
  EXPECT_EQ(keyframe_quantum, 24u);
  EXPECT_GT(keyframe_quantum, small_frame);

  // Negative control: the old fixed 80%-of-1-Gbps quantum ignores stream demand.
  constexpr auto legacy_fixed_quantum = std::size_t(1000000000ULL * 80 / 100 / 1000 / block_size / 8);
  EXPECT_EQ(legacy_fixed_quantum, 71u);
  EXPECT_LT(keyframe_quantum, legacy_fixed_quantum);

  const auto batch_budget = stream::pacing::max_batch_bytes(configured_max, keyframe_quantum, datagram_bytes);
  EXPECT_EQ(batch_budget, keyframe_quantum * datagram_bytes);
  EXPECT_LT(batch_budget, configured_max);
  EXPECT_EQ(stream::video_send_batch_size(block_size, prefix_size, batch_budget), keyframe_quantum);

  // A smaller configured batch remains authoritative.
  const auto configured_budget = stream::pacing::max_batch_bytes(16 * 1024, keyframe_quantum, datagram_bytes);
  EXPECT_EQ(configured_budget, 16 * 1024);
  EXPECT_EQ(stream::video_send_batch_size(block_size, prefix_size, configured_budget), 11u);
  EXPECT_EQ(stream::pacing::packets_per_ms(0, 800000, payload_bytes, wire_bytes, 5, 120, 0), 73u);

  // Composing the new demand cap with the existing operator ceiling can only reduce a batch.
  const auto ceiling_bytes = stream::video_pacing_batch_packets(200000, datagram_bytes) * datagram_bytes;
  EXPECT_LE(std::min(batch_budget, ceiling_bytes), ceiling_bytes);
}

TEST(VideoSendBatchTests, EncryptedDefaultPacketsStayWithinWindowsBufferingLimit) {
  // packetSize=1392 plus the 16-byte RTP allowance, then a 32-byte GCM prefix.
  // The old calculation selected 46 packets: 66,240 bytes instead of <=65,536.
  EXPECT_EQ(stream::video_send_batch_size(1408, 0, 65536), 46u);
  const auto encrypted_count = stream::video_send_batch_size(1408, 32, 65536);
  EXPECT_EQ(encrypted_count, 45u);
  EXPECT_LE(encrypted_count * (1408 + 32), 65536u);
}

TEST(VideoSendBatchTests, HonorsConfiguredByteBudgetAndSegmentationLimit) {
  EXPECT_EQ(stream::video_send_batch_size(1408, 32, 16 * 1024), 11u);
  EXPECT_EQ(stream::video_send_batch_size(1408, 32, 128 * 1024), 45u);
  EXPECT_EQ(stream::video_send_batch_size(64, 32, 65536), 64u);
  EXPECT_EQ(stream::video_send_batch_size(1408, 32, 0), 1u);
  EXPECT_EQ(stream::video_send_batch_size(1408, 32, 1000), 1u);
}

TEST(VideoSendBatchTests, EncryptionPrefixNeverPushesABatchPastTheByteLimit) {
  for (std::size_t block_size = 64; block_size <= 9000; ++block_size) {
    for (const std::size_t prefix_size : {0u, 32u}) {
      for (const std::size_t budget : {16u * 1024, 64u * 1024}) {
        const auto count = stream::video_send_batch_size(block_size, prefix_size, budget);
        ASSERT_LE(count * (block_size + prefix_size), budget);
        ASSERT_GE(count, 1u);
        ASSERT_LE(count, 64u);
      }
    }
  }
}

TEST(VideoSendBatchTests, SuccessfulBatchDoesNotSendDuplicatePackets) {
  bool allow_fallback = true;
  unsigned individual_calls = 0;
  const auto result = stream::send_video_batch(46, allow_fallback,
    [] { return true; },
    [&](std::size_t) { ++individual_calls; return true; },
    [] { return false; });
  EXPECT_TRUE(result.sent);
  EXPECT_FALSE(result.used_fallback);
  EXPECT_EQ(result.packets_accepted, 46u);
  EXPECT_EQ(individual_calls, 0u);
}

TEST(VideoSendBatchTests, ExhaustedSocketPressureDoesNotFanOutIntoIndividualSends) {
  bool allow_fallback = true;
  unsigned individual_calls = 0;
  const auto result = stream::send_video_batch(46, allow_fallback,
    [&] { allow_fallback = false; return false; },
    [&](std::size_t) { ++individual_calls; return true; },
    [] { return false; });
  EXPECT_FALSE(result.sent);
  EXPECT_FALSE(result.cancelled);
  EXPECT_FALSE(result.used_fallback);
  EXPECT_EQ(result.packets_accepted, 0u);
  EXPECT_EQ(individual_calls, 0u);
}

TEST(VideoSendBatchTests, UnsupportedBatchingDeliversEveryPacketInOrder) {
  bool allow_fallback = true;
  std::vector<std::size_t> accepted;
  const auto result = stream::send_video_batch(46, allow_fallback,
    [] { return false; },
    [&](std::size_t i) { accepted.push_back(i); return true; },
    [] { return false; });
  EXPECT_TRUE(result.sent);
  EXPECT_TRUE(result.used_fallback);
  EXPECT_EQ(result.packets_accepted, 46u);
  ASSERT_EQ(accepted.size(), 46u);
  for (std::size_t i = 0; i < accepted.size(); ++i) {
    EXPECT_EQ(accepted[i], i);
  }
}

TEST(VideoSendBatchTests, FailedFallbackPacketStopsTheFrameInsteadOfLeavingTwelveHoles) {
  bool allow_fallback = true;
  std::vector<std::size_t> attempted;
  const auto result = stream::send_video_batch(46, allow_fallback,
    [] { return false; },
    [&](std::size_t i) { attempted.push_back(i); return i < 34; },
    [] { return false; });
  // The old loop attempted all 46, ignored 12 failures and counted a sent frame.
  EXPECT_FALSE(result.sent);
  EXPECT_FALSE(result.cancelled);
  EXPECT_TRUE(result.used_fallback);
  EXPECT_EQ(result.packets_accepted, 34u);
  ASSERT_EQ(attempted.size(), 35u);
  EXPECT_EQ(attempted.back(), 34u);
}

TEST(VideoSendBatchTests, ShutdownStopsFallbackWithoutStartingAnotherPacket) {
  bool allow_fallback = true;
  unsigned individual_calls = 0;
  bool cancelled = false;
  const auto result = stream::send_video_batch(46, allow_fallback,
    [] { return false; },
    [&](std::size_t) { cancelled = ++individual_calls == 3; return true; },
    [&] { return cancelled; });
  EXPECT_FALSE(result.sent);
  EXPECT_TRUE(result.cancelled);
  EXPECT_EQ(result.packets_accepted, 3u);
  EXPECT_EQ(individual_calls, 3u);
}

TEST(VideoSendBatchTests, ShutdownBeforeBatchSkipsSocketCalls) {
  bool allow_fallback = true;
  unsigned send_calls = 0;
  const auto result = stream::send_video_batch(46, allow_fallback,
    [&] { ++send_calls; return true; },
    [&](std::size_t) { ++send_calls; return true; },
    [] { return true; });
  EXPECT_FALSE(result.sent);
  EXPECT_TRUE(result.cancelled);
  EXPECT_EQ(send_calls, 0u);
}

TEST(VideoFormatNameTests, CanonicalCodecNameNormalizesKnownAliases) {
  EXPECT_EQ(stream::canonical_codec_name("h264"), "H.264");
  EXPECT_EQ(stream::canonical_codec_name("H.264"), "H.264");
  EXPECT_EQ(stream::canonical_codec_name("hevc"), "HEVC");
  EXPECT_EQ(stream::canonical_codec_name("H265"), "HEVC");
  EXPECT_EQ(stream::canonical_codec_name("av1"), "AV1");
}

TEST(VideoFormatNameTests, CanonicalCodecNamePreservesUnknownValues) {
  EXPECT_EQ(stream::canonical_codec_name("vp9"), "vp9");
  EXPECT_TRUE(stream::canonical_codec_name({}).empty());
}

TEST(ConcatAndInsertTests, ConcatNoInsertionTest) {
  char b1[] = {'a', 'b'};
  char b2[] = {'c', 'd', 'e'};
  auto res = stream::concat_and_insert(0, 2, std::string_view {b1, sizeof(b1)}, std::string_view {b2, sizeof(b2)});
  auto expected = std::vector<uint8_t> {'a', 'b', 'c', 'd', 'e'};
  ASSERT_EQ(res, expected);
}

TEST(ConcatAndInsertTests, ConcatLargeStrideTest) {
  char b1[] = {'a', 'b'};
  char b2[] = {'c', 'd', 'e'};
  auto res = stream::concat_and_insert(1, sizeof(b1) + sizeof(b2) + 1, std::string_view {b1, sizeof(b1)}, std::string_view {b2, sizeof(b2)});
  auto expected = std::vector<uint8_t> {0, 'a', 'b', 'c', 'd', 'e'};
  ASSERT_EQ(res, expected);
}

TEST(ConcatAndInsertTests, ConcatSmallStrideTest) {
  char b1[] = {'a', 'b'};
  char b2[] = {'c', 'd', 'e'};
  auto res = stream::concat_and_insert(1, 1, std::string_view {b1, sizeof(b1)}, std::string_view {b2, sizeof(b2)});
  auto expected = std::vector<uint8_t> {0, 'a', 0, 'b', 0, 'c', 0, 'd', 0, 'e'};
  ASSERT_EQ(res, expected);
}

TEST(ControlPacketParsing, RejectsRuntPacketsBeforeReadingType) {
  EXPECT_FALSE(stream::decode_control_packet({}));

  const char one_byte[] = {'\x34'};
  EXPECT_FALSE(stream::decode_control_packet(std::string_view {one_byte, sizeof(one_byte)}));
}

TEST(ControlPacketParsing, DecodesTypeAndPayloadSafely) {
  const char packet[] = {'\x34', '\x12', 'a', 'b'};

  const auto decoded = stream::decode_control_packet(std::string_view {packet, sizeof(packet)});

  ASSERT_TRUE(decoded);
  EXPECT_EQ(decoded->type, 0x1234);
  EXPECT_EQ(decoded->payload, "ab");
}

TEST(ControlPacketParsing, AllowsTypeOnlyPacketWithoutPayloadUnderflow) {
  const char packet[] = {'\x34', '\x12'};

  const auto decoded = stream::decode_control_packet(std::string_view {packet, sizeof(packet)});

  ASSERT_TRUE(decoded);
  EXPECT_EQ(decoded->type, 0x1234);
  EXPECT_TRUE(decoded->payload.empty());
}

TEST(SendResultObservation, ReportsSuccessfulSendReturnAfterSendCompletes) {
  std::vector<std::string> events;

  const auto result = stream::detail::send_and_observe_result(
    [&] {
      events.emplace_back("send");
      return 0;
    },
    [&](const int send_result) {
      EXPECT_EQ(events, std::vector<std::string> {"send"});
      events.emplace_back("result=" + std::to_string(send_result));
    }
  );

  EXPECT_EQ(result, 0);
  EXPECT_EQ(events, (std::vector<std::string> {"send", "result=0"}));
}

TEST(SendResultObservation, ReportsFailedSendReturnAfterSendCompletes) {
  std::vector<std::string> events;

  const auto result = stream::detail::send_and_observe_result(
    [&] {
      events.emplace_back("send");
      return -1;
    },
    [&](const int send_result) {
      EXPECT_EQ(events, std::vector<std::string> {"send"});
      events.emplace_back("result=" + std::to_string(send_result));
    }
  );

  EXPECT_EQ(result, -1);
  EXPECT_EQ(events, (std::vector<std::string> {"send", "result=-1"}));
}

TEST(SendResultObservation, FormatsClientRelativeControllerIndexField) {
  EXPECT_EQ(
    stream::detail::format_client_relative_controller_index_field(7),
    "client-relative controller index=7"
  );
}

TEST(SendResultObservation, LogsFirstSuccessAndFailureIndependently) {
  std::atomic_bool success_logged {false};
  std::atomic_bool failure_logged {false};

  EXPECT_TRUE(stream::detail::claim_first_send_result_log(0, success_logged, failure_logged));
  EXPECT_FALSE(stream::detail::claim_first_send_result_log(0, success_logged, failure_logged));
  EXPECT_TRUE(stream::detail::claim_first_send_result_log(-1, success_logged, failure_logged));
  EXPECT_FALSE(stream::detail::claim_first_send_result_log(-1, success_logged, failure_logged));
}

TEST(BurstGuardPolicy, LeavesOrdinaryFramesUnpacedAndSpacesOversizedOrIdrFrames) {
  // Ordinary P-frames (<80 wire packets) and tiny IDRs (<48 wire packets) stay unpaced.
  EXPECT_FALSE(stream::pacing::burst_guard_packets_per_ms(false, 12, 80000, 1392, 1482));
  EXPECT_FALSE(stream::pacing::burst_guard_packets_per_ms(false, 79, 80000, 1392, 1482));
  EXPECT_FALSE(stream::pacing::burst_guard_packets_per_ms(true, 47, 80000, 1392, 1482));

  // Heavy IDR (>=48 packets) and oversized scene-change frames (>=80 packets) engage the guard.
  const auto idr_pace = stream::pacing::burst_guard_packets_per_ms(true, 180, 78988, 1392, 1482);
  ASSERT_TRUE(idr_pace);
  EXPECT_EQ(*idr_pace, 20u);

  const auto large_p_pace = stream::pacing::burst_guard_packets_per_ms(false, 120, 78988, 1392, 1482);
  ASSERT_TRUE(large_p_pace);
  EXPECT_EQ(*large_p_pace, 20u);

  // Ultra-high-bitrate streams scale above the 20 packets/ms floor (>=1.5x nominal demand).
  const auto high_br_pace = stream::pacing::burst_guard_packets_per_ms(true, 250, 300000, 1392, 1482);
  ASSERT_TRUE(high_br_pace);
  EXPECT_GT(*high_br_pace, 40u);
}

TEST(DynamicBurstGuardController, LeavesSmallFramesUnpacedAndSpacesLargeFramesFasterInSubMsBatches) {
  using namespace std::chrono_literals;
  using ctrl_t = stream::pacing::burst_guard_controller_t;
  ctrl_t ctrl;
  const auto t0 = ctrl_t::time_point {};
  constexpr int bitrate_kbps = 78988;
  constexpr std::size_t payload_bytes = 1376;
  constexpr std::size_t wire_bytes = 1466;
  constexpr std::uint64_t link_ceiling_bps = 832'000'000ULL;

  // Ordinary small/medium frames stay completely unpaced (0 ms sleep).
  EXPECT_FALSE(ctrl.plan_frame(false, 12, bitrate_kbps, payload_bytes, wire_bytes, link_ceiling_bps, t0));
  EXPECT_FALSE(ctrl.plan_frame(false, 79, bitrate_kbps, payload_bytes, wire_bytes, link_ceiling_bps, t0 + 8ms));
  EXPECT_FALSE(ctrl.plan_frame(true, 47, bitrate_kbps, payload_bytes, wire_bytes, link_ceiling_bps, t0 + 16ms));

  // Initial guarded IDR starts at 350 Mbps with sub-ms batch quantum in [16, 24].
  const auto plan = ctrl.plan_frame(true, 480, bitrate_kbps, payload_bytes, wire_bytes, link_ceiling_bps, t0 + 24ms);
  ASSERT_TRUE(plan);
  EXPECT_EQ(plan->rate_bps, ctrl_t::default_start_bps);
  EXPECT_GE(plan->batch_packets, 16u);
  EXPECT_LE(plan->batch_packets, 24u);

  // Verify 480-packet IDR pacing duration is far below legacy 20 pkt/ms (24 ms).
  const auto dyn_pace = stream::pacing::packet_pace_t::at_rate(plan->rate_bps, wire_bytes);
  const auto legacy_pace = stream::pacing::packet_pace_t::fixed(20, wire_bytes);
  EXPECT_LT(dyn_pace.offset(480), legacy_pace.offset(480));
  EXPECT_LT(dyn_pace.offset(480), 17ms);
}

TEST(DynamicBurstGuardController, CleanRampReachesCeilingEvenWithSparseDesktopFrames) {
  using namespace std::chrono_literals;
  using ctrl_t = stream::pacing::burst_guard_controller_t;
  ctrl_t ctrl;
  auto now = ctrl_t::time_point {};
  constexpr int bitrate_kbps = 78988;
  constexpr std::size_t payload_bytes = 1376;
  constexpr std::size_t wire_bytes = 1466;
  constexpr std::uint64_t link_ceiling_bps = 832'000'000ULL;

  // Initialize and confirm no premature ramp before min_ramp_interval + 3 guarded frames.
  ASSERT_TRUE(ctrl.plan_frame(true, 200, bitrate_kbps, payload_bytes, wire_bytes, link_ceiling_bps, now));
  EXPECT_FALSE(ctrl.tick(now + 1000ms, 0, 10u, 3ms).changed);

  // Sparse desktop workload: only 3 guarded frames across each >=1500ms interval ramps +50 Mbps up to 550 Mbps.
  for (int step = 0; step < 4; ++step) {
    now += 1600ms;
    ASSERT_TRUE(ctrl.plan_frame(false, 100, bitrate_kbps, payload_bytes, wire_bytes, link_ceiling_bps, now));
    ASSERT_TRUE(ctrl.plan_frame(false, 100, bitrate_kbps, payload_bytes, wire_bytes, link_ceiling_bps, now + 8ms));
    ASSERT_TRUE(ctrl.plan_frame(false, 100, bitrate_kbps, payload_bytes, wire_bytes, link_ceiling_bps, now + 16ms));
    const auto ev = ctrl.tick(now + 20ms, 0, std::uint32_t(20 + step * 10), 3ms);
    EXPECT_TRUE(ev.changed);
    EXPECT_EQ(ev.new_bps, ctrl_t::default_start_bps + std::uint64_t(step + 1) * ctrl_t::ramp_step_bps);
  }
  EXPECT_EQ(ctrl.current_bps(), ctrl_t::default_ceiling_bps);

  // At ceiling: further clean frames do not emit spurious changes, and batch stays <= 24 pkts.
  now += 2000ms;
  const auto plan_at_cap = ctrl.plan_frame(true, 480, bitrate_kbps, payload_bytes, wire_bytes, link_ceiling_bps, now);
  ASSERT_TRUE(plan_at_cap);
  EXPECT_EQ(plan_at_cap->rate_bps, ctrl_t::default_ceiling_bps);
  EXPECT_GE(plan_at_cap->batch_packets, 16u);
  EXPECT_LE(plan_at_cap->batch_packets, 24u);
  EXPECT_FALSE(ctrl.tick(now + 10ms, 0, 100u, 3ms).changed);
}

TEST(DynamicBurstGuardController, EarlyWarningRecoveredLossCuts30PercentAndHolds5Seconds) {
  using namespace std::chrono_literals;
  using ctrl_t = stream::pacing::burst_guard_controller_t;
  ctrl_t ctrl;
  auto now = ctrl_t::time_point {};
  constexpr int bitrate_kbps = 78988;
  constexpr std::size_t payload_bytes = 1376;
  constexpr std::size_t wire_bytes = 1466;
  constexpr std::uint64_t link_ceiling_bps = 832'000'000ULL;

  // Ramp once to 400 Mbps so 30% cut (280 Mbps) stays cleanly above floor (~234.56 Mbps).
  ASSERT_TRUE(ctrl.plan_frame(true, 200, bitrate_kbps, payload_bytes, wire_bytes, link_ceiling_bps, now));
  ASSERT_TRUE(ctrl.plan_frame(false, 100, bitrate_kbps, payload_bytes, wire_bytes, link_ceiling_bps, now + 10ms));
  ASSERT_TRUE(ctrl.plan_frame(false, 100, bitrate_kbps, payload_bytes, wire_bytes, link_ceiling_bps, now + 20ms));
  now += 1600ms;
  ASSERT_TRUE(ctrl.tick(now, 0, 10u, 3ms).changed);
  ASSERT_EQ(ctrl.current_bps(), 400'000'000ULL);

  // Isolated 1-packet FEC recovery does NOT cut.
  const auto isolated = ctrl.on_fec_block(now + 10ms, 11u, 11u, stream::pacing::fec_block_t::recovered_block(1, 100));
  EXPECT_FALSE(isolated.changed);
  EXPECT_EQ(ctrl.current_bps(), 400'000'000ULL);

  // Second 1-packet recovery within 2s (or single block with lost >= 2) triggers 30% cut + 5s hold.
  const auto cut = ctrl.on_fec_block(now + 100ms, 12u, 12u, stream::pacing::fec_block_t::recovered_block(1, 100));
  EXPECT_TRUE(cut.changed);
  EXPECT_EQ(cut.new_bps, 280'000'000ULL);

  // Even with 3+ clean guarded frames during the 5s hold, no ramp before hold expires.
  for (int i = 0; i < 4; ++i) {
    ASSERT_TRUE(ctrl.plan_frame(false, 90, bitrate_kbps, payload_bytes, wire_bytes, link_ceiling_bps, now + 2000ms + i * 20ms));
  }
  EXPECT_FALSE(ctrl.tick(now + 4600ms, 0, 30u, 3ms).changed);

  // Once 5s hold expires (>= 500 ms after prior tick), clean ramp resumes.
  const auto resumed = ctrl.tick(now + 5200ms, 0, 35u, 3ms);
  EXPECT_TRUE(resumed.changed);
  EXPECT_EQ(resumed.new_bps, 330'000'000ULL);

  // Single block with lost >= 2 also cuts immediately after fence.
  const auto multi_lost = ctrl.on_fec_block(now + 5300ms, 36u, 36u, stream::pacing::fec_block_t::recovered_block(2, 100));
  EXPECT_TRUE(multi_lost.changed);
  EXPECT_EQ(multi_lost.new_bps, 234'560'000ULL);  // Clamped cleanly at floor (~234.56 Mbps).
}

TEST(DynamicBurstGuardController, SevereLossHalvesToFloorAndFencePreventsMultiBlockDoubleCut) {
  using namespace std::chrono_literals;
  using ctrl_t = stream::pacing::burst_guard_controller_t;
  ctrl_t ctrl;
  auto now = ctrl_t::time_point {};
  constexpr int bitrate_kbps = 78988;
  constexpr std::size_t payload_bytes = 1376;
  constexpr std::size_t wire_bytes = 1466;
  constexpr std::uint64_t link_ceiling_bps = 832'000'000ULL;

  // Reach 550 Mbps ceiling.
  ASSERT_TRUE(ctrl.plan_frame(true, 200, bitrate_kbps, payload_bytes, wire_bytes, link_ceiling_bps, now));
  for (int step = 0; step < 4; ++step) {
    now += 1600ms;
    ASSERT_TRUE(ctrl.plan_frame(false, 90, bitrate_kbps, payload_bytes, wire_bytes, link_ceiling_bps, now));
    ASSERT_TRUE(ctrl.plan_frame(false, 90, bitrate_kbps, payload_bytes, wire_bytes, link_ceiling_bps, now + 8ms));
    ASSERT_TRUE(ctrl.plan_frame(false, 90, bitrate_kbps, payload_bytes, wire_bytes, link_ceiling_bps, now + 16ms));
    ASSERT_TRUE(ctrl.tick(now + 20ms, 0, std::uint32_t(10 + step * 10), 3ms).changed);
  }
  ASSERT_EQ(ctrl.current_bps(), 550'000'000ULL);

  // Unrecoverable frame 100 when last_sent=101 halves once (550 -> 275 Mbps).
  const auto ev1 = ctrl.on_fec_block(now + 50ms, 100u, 101u, stream::pacing::fec_block_t::unrecoverable_block());
  EXPECT_TRUE(ev1.changed);
  EXPECT_EQ(ev1.new_bps, 275'000'000ULL);

  // Remaining blocks of frame 100 (and pre-fence frame 101) are ignored by after_frame_ fence.
  EXPECT_FALSE(ctrl.on_fec_block(now + 51ms, 100u, 101u, stream::pacing::fec_block_t::unrecoverable_block()).changed);
  EXPECT_FALSE(ctrl.on_fec_block(now + 55ms, 101u, 101u, stream::pacing::fec_block_t::unrecoverable_block()).changed);
  EXPECT_EQ(ctrl.current_bps(), 275'000'000ULL);

  // Socket send failure on post-fence frame cuts to floor.
  const auto fail_ev = ctrl.tick(now + 100ms, 1, 105u, 3ms);
  EXPECT_TRUE(fail_ev.changed);
  EXPECT_EQ(fail_ev.new_bps, ctrl.floor_bps());
  EXPECT_EQ(ctrl.floor_bps(), std::uint64_t(20) * wire_bytes * 8000ULL);
}

TEST(DynamicBurstGuardController, RttQueueingIgnoresInitial500msAndRequiresTwoConsecutiveSpikes) {
  using namespace std::chrono_literals;
  using ctrl_t = stream::pacing::burst_guard_controller_t;
  ctrl_t ctrl;
  auto now = ctrl_t::time_point {};
  constexpr int bitrate_kbps = 78988;
  constexpr std::size_t payload_bytes = 1376;
  constexpr std::size_t wire_bytes = 1466;
  constexpr std::uint64_t link_ceiling_bps = 832'000'000ULL;

  ASSERT_TRUE(ctrl.plan_frame(true, 200, bitrate_kbps, payload_bytes, wire_bytes, link_ceiling_bps, now));

  // Unmeasured ENet initial 500 ms RTT must NOT poison min_rtt or cut.
  EXPECT_FALSE(ctrl.tick(now + 500ms, 0, 5u, 500ms).changed);
  EXPECT_FALSE(ctrl.min_rtt().has_value());
  EXPECT_EQ(ctrl.current_bps(), 350'000'000ULL);

  // First real ping establishes min_rtt = 3 ms.
  EXPECT_FALSE(ctrl.tick(now + 1000ms, 0, 10u, 3ms).changed);
  ASSERT_TRUE(ctrl.min_rtt().has_value());
  EXPECT_EQ(*ctrl.min_rtt(), 3ms);

  // Single transient RTT spike (30 ms > 3 + 10 ms) does NOT cut yet.
  EXPECT_FALSE(ctrl.tick(now + 1500ms, 0, 15u, 30ms).changed);
  EXPECT_EQ(ctrl.current_bps(), 350'000'000ULL);

  // Returning to 4 ms resets consecutive spike counter.
  EXPECT_FALSE(ctrl.tick(now + 2000ms, 0, 20u, 4ms).changed);

  // Two consecutive queued RTT samples (> 13 ms) trigger 30% backoff (350 -> 245 Mbps).
  EXPECT_FALSE(ctrl.tick(now + 2500ms, 0, 25u, 20ms).changed);
  const auto rtt_cut = ctrl.tick(now + 3000ms, 0, 30u, 22ms);
  EXPECT_TRUE(rtt_cut.changed);
  EXPECT_EQ(rtt_cut.new_bps, 245'000'000ULL);
}

TEST(FecFramePlanPolicy, GracefullyClampsLargeFramesInsteadOfDroppingImmediatelyToZero) {
  constexpr std::size_t blocksize = 1408;

  // Ordinary frame (<=848 shards at 20% FEC) keeps full configured parity.
  const auto exact_boundary = stream::pacing::plan_fec_frame(848 * blocksize, blocksize, 20, 2);
  EXPECT_EQ(exact_boundary.blocks, 4u);
  EXPECT_EQ(exact_boundary.effective_fec_percentage, 20);
  EXPECT_FALSE(exact_boundary.fec_clamped);
  EXPECT_FALSE(exact_boundary.fec_skipped);

  // One byte past 848 shards (849 shards, would need 5 blocks at 20%):
  // last block gets 213 shards -> clamps smoothly to 19% (213 + 41 = 254 <= 255), NOT 0%.
  const auto just_over = stream::pacing::plan_fec_frame(848 * blocksize + 1, blocksize, 20, 2);
  EXPECT_EQ(just_over.blocks, 4u);
  EXPECT_EQ(just_over.uncapped_blocks_needed, 5u);
  EXPECT_EQ(just_over.effective_fec_percentage, 19);
  EXPECT_TRUE(just_over.fec_clamped);
  EXPECT_FALSE(just_over.fec_skipped);

  // Typical oversized Retina IDR (~920 shards = ~1.26 MB): keeps 10% parity across all 4 blocks.
  const auto retina_idr = stream::pacing::plan_fec_frame(920 * blocksize, blocksize, 20, 2);
  EXPECT_EQ(retina_idr.blocks, 4u);
  EXPECT_EQ(retina_idr.effective_fec_percentage, 10);
  EXPECT_TRUE(retina_idr.fec_clamped);
  EXPECT_FALSE(retina_idr.fec_skipped);

  // Uppermost RS(255) boundary: 1008 shards (252/block) still fits 1% (252 + 3 = 255).
  const auto max_positive = stream::pacing::plan_fec_frame(1008 * blocksize, blocksize, 20, 2);
  EXPECT_EQ(max_positive.blocks, 4u);
  EXPECT_EQ(max_positive.effective_fec_percentage, 1);
  EXPECT_TRUE(max_positive.fec_clamped);
  EXPECT_FALSE(max_positive.fec_skipped);

  // One byte past 1008 shards (last block has 253 shards -> 1% needs 3 parity -> 256 > 255):
  // only here should FEC fall back to 0%.
  const auto over_rs_limit = stream::pacing::plan_fec_frame(1008 * blocksize + 1, blocksize, 20, 2);
  EXPECT_EQ(over_rs_limit.blocks, 4u);
  EXPECT_EQ(over_rs_limit.effective_fec_percentage, 0);
  EXPECT_FALSE(over_rs_limit.fec_clamped);
  EXPECT_TRUE(over_rs_limit.fec_skipped);

  // Disabled FEC stays 0% and is never flagged as clamped or skipped.
  const auto disabled = stream::pacing::plan_fec_frame(950 * blocksize, blocksize, 0, 0);
  EXPECT_EQ(disabled.blocks, 4u);
  EXPECT_EQ(disabled.effective_fec_percentage, 0);
  EXPECT_FALSE(disabled.fec_clamped);
  EXPECT_FALSE(disabled.fec_skipped);

  // Respect high min_parity_shards so reed_solomon_new() can never exceed 255 shards.
  const auto high_min_parity = stream::pacing::plan_fec_frame(1000 * blocksize, blocksize, 20, 10);
  EXPECT_EQ(high_min_parity.effective_fec_percentage, 0);
  EXPECT_TRUE(high_min_parity.fec_skipped);
}

TEST(FecFramePlanPolicy, EveryPlannedBlockRespectsReedSolomon255ShardLimit) {
  constexpr std::size_t blocksize = 1408;
  for (const int req_fec : {5, 10, 20, 50}) {
    for (std::size_t shards = 1; shards <= 1040; ++shards) {
      for (const std::size_t tail_delta : {std::size_t {0}, std::size_t {1}, blocksize - 1}) {
        const std::size_t payload_bytes = shards == 1 && tail_delta > 0 ? tail_delta : (shards - 1) * blocksize + (tail_delta ? tail_delta : blocksize);
        const auto plan = stream::pacing::plan_fec_frame(payload_bytes, blocksize, req_fec, 2);
        ASSERT_GE(plan.blocks, 1u);
        ASSERT_LE(plan.blocks, 4u);
        ASSERT_GE(plan.effective_fec_percentage, 0);
        ASSERT_LE(plan.effective_fec_percentage, req_fec);

        std::size_t max_block_shards = 0;
        for (std::size_t b = 0; b < plan.blocks; ++b) {
          const std::size_t start = b * plan.aligned_block_bytes;
          const std::size_t bytes = (b + 1 == plan.blocks) ?
                                      (payload_bytes > start ? payload_bytes - start : 0) :
                                      plan.aligned_block_bytes;
          const std::size_t data_shards = (bytes + blocksize - 1) / blocksize;
          max_block_shards = std::max(max_block_shards, data_shards);
          if (plan.effective_fec_percentage > 0) {
            EXPECT_LE(
              stream::pacing::fec_expanded_packets(data_shards, plan.effective_fec_percentage, 2),
              255u
            ) << "req_fec=" << req_fec << " payload_bytes=" << payload_bytes << " block=" << b;
          }
        }
        // When clamped below req_fec, verify it selected the maximal fitting integer percentage.
        if (plan.fec_clamped) {
          EXPECT_GT(
            stream::pacing::fec_expanded_packets(max_block_shards, plan.effective_fec_percentage + 1, 2),
            255u
          ) << "req_fec=" << req_fec << " payload_bytes=" << payload_bytes;
        }
      }
    }
  }
}
