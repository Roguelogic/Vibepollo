#include "../tests_common.h"
#include "src/stream_protocol.h"
#include "src/video_pacing_policy.h"

#include <climits>
#include <limits>

namespace {
  stream::video_pacing_demand_t demand(int fec = 20, int fps = 120, std::size_t payload = 1376, std::size_t prefix = 0) {
    return {150000, fps, payload, payload + 32 + prefix, 8, fec, 2};
  }
}

TEST(VideoPacingTests, ExplicitCeilingNeverBecomesAnEncoderFloor) {
  EXPECT_EQ(stream::video_pacing_batch_packets(1, 1408), 1u);
  EXPECT_EQ(stream::video_pacing_batch_packets(200000, 1408), 17u);
  EXPECT_EQ(stream::video_pacing_batch_packets(2000000, 1408), 177u);
  EXPECT_FALSE(stream::video_pacing_reservation(1, demand()).admissible);
  EXPECT_FALSE(stream::video_pacing_reservation(165000, demand(10)).admissible);
  EXPECT_FALSE(stream::video_pacing_reservation(165000, demand(20)).admissible);
  EXPECT_TRUE(stream::video_pacing_reservation(200000, demand()).admissible);
}

TEST(VideoPacingTests, ZeroDisablesAdmissionWithoutValidatingUnusedDemand) {
  const auto plan = stream::video_pacing_reservation(0, {});
  EXPECT_TRUE(plan.admissible);
  EXPECT_EQ(plan.packets_per_second, 0u);
  EXPECT_EQ(plan.send_ns_per_second, 0u);
  std::uint64_t used = 0;
  EXPECT_TRUE(stream::reserve_video_pacing_capacity(used, plan));
  EXPECT_EQ(used, 0u);
}

TEST(VideoPacingTests, CountsHeadersEncryptionAndCumulativeBitTime) {
  const auto plain = demand();
  const auto encrypted = demand(20, 120, 1376, 32);
  const auto plan = stream::video_pacing_reservation(200000, plain);
  const int exact_ceiling = int((plan.packets_per_second * plain.datagram_bytes * 8 + 999) / 1000);
  EXPECT_TRUE(stream::video_pacing_reservation(exact_ceiling, plain).admissible);
  EXPECT_FALSE(stream::video_pacing_reservation(exact_ceiling - 1, plain).admissible);
  EXPECT_FALSE(stream::video_pacing_reservation(exact_ceiling, encrypted).admissible);
  auto without_frame_header = plain;
  without_frame_header.frame_header_bytes = 0;
  EXPECT_GT(plan.packets_per_second, stream::video_pacing_reservation(200000, without_frame_header).packets_per_second);
}

TEST(VideoPacingTests, FractionalPacketRatesAdmitDemandThatFits) {
  for (const auto bytes : {1404u, 1408u, 1436u, 1440u}) {
    stream::video_pacing_demand_t low {1000, 60, 1376, bytes, 8, 20, 2};
    const auto plan = stream::video_pacing_reservation(8000, low);
    ASSERT_TRUE(plan.admissible) << bytes;
    EXPECT_EQ(plan.packets_per_second, 301u);
    EXPECT_EQ(stream::video_pacing_batch_packets(8000, bytes), 1u);
    EXPECT_GT(stream::video_pacing_delay_ns(1, bytes, 8000), 1'000'000u);
    EXPECT_EQ(plan.send_ns_per_second, stream::video_pacing_delay_ns(301, bytes, 8000));
    const int required_kbps = int((301 * bytes * 8 + 999) / 1000);
    EXPECT_TRUE(stream::video_pacing_reservation(required_kbps, low).admissible);
    EXPECT_FALSE(stream::video_pacing_reservation(required_kbps - 1, low).admissible);
    low.encoder_kbps = 20000;
    EXPECT_FALSE(stream::video_pacing_reservation(8000, low).admissible);
  }
}

TEST(VideoPacingTests, ExactPacketPerMillisecondBoundariesDoNotChangeAdmission) {
  for (const auto bytes : {1404u, 1408u, 1436u, 1440u}) {
    for (const int delta : {-1, 0, 1}) {
      const int cap = int(bytes * 8) + delta;
      EXPECT_TRUE(stream::video_pacing_reservation(cap, {1000, 60, 1376, bytes, 8, 20, 2}).admissible);
    }
  }
}

TEST(VideoPacingTests, CumulativeNanosecondRoundingNeverExceedsTheBitCeiling) {
  for (const auto bytes : {1404u, 1408u, 1436u, 1440u}) {
    for (const int cap : {1, 8000, 8001, 11231, 11232, 11233, 11487, 11488, 100000, INT_MAX}) {
      for (const std::uint64_t packets : {1u, 2u, 71u, 301u, 1000u}) {
        const auto delay = stream::video_pacing_delay_ns(packets, bytes, cap);
        const auto numerator = packets * bytes * 8 * 1'000'000;
        EXPECT_GE(delay * cap, numerator);
        EXPECT_LT((delay - 1) * cap, numerator);
        EXPECT_LE(delay, packets * stream::video_pacing_delay_ns(1, bytes, cap));
      }
    }
  }
  EXPECT_EQ(stream::video_pacing_delay_ns(0, 1408, 8000), 0u);
  EXPECT_EQ(stream::video_pacing_delay_ns(301, 1408, 0), 0u);
  EXPECT_EQ(stream::video_pacing_delay_ns(UINT64_MAX, 65583, INT_MAX), std::uint64_t(INT64_MAX));
}

TEST(VideoPacingTests, FractionalRatesShareCapacityWithoutRoundingEachPacketUp) {
  const auto plan = stream::video_pacing_reservation(8000, {1000, 60, 1376, 1408, 8, 20, 2});
  ASSERT_TRUE(plan.admissible);
  std::uint64_t used = 0;
  EXPECT_TRUE(stream::reserve_video_pacing_capacity(used, plan));
  EXPECT_TRUE(stream::reserve_video_pacing_capacity(used, plan));
  const auto before = used;
  EXPECT_FALSE(stream::reserve_video_pacing_capacity(used, plan));
  EXPECT_EQ(used, before);
}

TEST(VideoPacingTests, LongPositivePacingWaitIsCancellableWithoutWaitingForThePacketInterval) {
  using namespace std::chrono;
  auto current = steady_clock::time_point {};
  const auto origin = current;
  const auto due = current + nanoseconds(stream::video_pacing_delay_ns(1, 1408, 40));
  bool cancelled = false;
  unsigned sleeps = 0;
  EXPECT_FALSE(stream::wait_for_video_pacing(due, [&] { return current; }, [&](auto duration) {
    EXPECT_LE(duration, milliseconds(1)); current += duration; ++sleeps; cancelled = true;
  }, [&] { return cancelled; }));
  EXPECT_EQ(sleeps, 1u);
  EXPECT_EQ(current - origin, milliseconds(1));
  cancelled = false;
  EXPECT_TRUE(stream::wait_for_video_pacing(due, [&] { return current; }, [&](auto duration) {
    EXPECT_LE(duration, milliseconds(1)); current += duration;
  }, [&] { return cancelled; }));
  EXPECT_EQ(current, due);
}

TEST(VideoPacingTests, ReservationsCoverTheProductionDerivedFecCounterexamples) {
  // Production-extracted fixtures at 156250 image bytes/frame * 120 fps:
  // FEC 10: 114 + 12 shards; FEC 20: 114 + 23 shards.
  EXPECT_GE(stream::video_pacing_reservation(200000, demand(10)).packets_per_second, 15120u);
  EXPECT_GE(stream::video_pacing_reservation(200000, demand(20)).packets_per_second, 16440u);
}

TEST(VideoPacingTests, FecAndClientMinimaIncreaseReservedDemand) {
  std::uint64_t previous = 0;
  for (const int fec : {0, 1, 5, 10, 20, 80, 100, 255}) {
    const auto plan = stream::video_pacing_reservation(10000000, demand(fec));
    ASSERT_TRUE(plan.admissible);
    EXPECT_GE(plan.packets_per_second, previous);
    previous = plan.packets_per_second;
  }
  auto minimum = demand(1);
  minimum.min_parity_shards = 20;
  EXPECT_GT(stream::video_pacing_reservation(10000000, minimum).packets_per_second,
            stream::video_pacing_reservation(10000000, demand(1)).packets_per_second);
  minimum.fec_percentage = 0;
  EXPECT_EQ(stream::video_pacing_reservation(10000000, minimum).packets_per_second,
            stream::video_pacing_reservation(10000000, demand(0)).packets_per_second);
}

TEST(VideoPacingTests, CadenceAndSmallPacketsReserveTheirExtraOverhead) {
  std::uint64_t previous = 0;
  for (const int fps : {1, 10, 24, 60, 120, 144, 4000}) {
    const auto plan = stream::video_pacing_reservation(10000000, demand(20, fps));
    ASSERT_TRUE(plan.admissible);
    EXPECT_GE(plan.packets_per_second, previous);
    previous = plan.packets_per_second;
  }
  EXPECT_GT(stream::video_pacing_reservation(10000000, demand(20, 120, 184)).send_ns_per_second,
            stream::video_pacing_reservation(10000000, demand()).send_ns_per_second);
}

TEST(VideoPacingTests, SharedCapacityAdmissionIsAtomicAtTheBoundary) {
  const auto plan = stream::video_pacing_reservation(400000, demand());
  ASSERT_TRUE(plan.admissible);
  std::uint64_t used = 0;
  EXPECT_TRUE(stream::reserve_video_pacing_capacity(used, plan));
  const auto one = used;
  EXPECT_TRUE(stream::reserve_video_pacing_capacity(used, plan));
  const auto two = used;
  EXPECT_FALSE(stream::reserve_video_pacing_capacity(used, plan));
  EXPECT_EQ(used, two);
  EXPECT_EQ(two, one * 2);
  used = 1'000'000'000 - plan.send_ns_per_second;
  EXPECT_TRUE(stream::reserve_video_pacing_capacity(used, plan));
  EXPECT_EQ(used, 1'000'000'000u);
  EXPECT_FALSE(stream::reserve_video_pacing_capacity(used, {true, 1, 1}));
  EXPECT_EQ(used, 1'000'000'000u);
}

TEST(VideoPacingTests, IndependentCriticalDetailBlocksAreConservativelyReserved) {
  auto pyro = demand(50);
  pyro.independent_fec_blocks = true;
  const auto plan = stream::video_pacing_reservation(10000000, pyro);
  EXPECT_GE(plan.packets_per_second, stream::video_pacing_reservation(10000000, demand(50)).packets_per_second);
}

TEST(VideoPacingTests, InvalidAndExtremeInputsDoNotOverflowOrConsumeCapacity) {
  for (const int fps : {0, -1, 4001, INT_MAX}) {
    EXPECT_FALSE(stream::video_pacing_reservation(200000, demand(20, fps)).admissible);
  }
  auto invalid = demand();
  invalid.payload_bytes = 0;
  EXPECT_FALSE(stream::video_pacing_reservation(200000, invalid).admissible);
  invalid = demand();
  invalid.datagram_bytes = std::numeric_limits<std::size_t>::max();
  EXPECT_FALSE(stream::video_pacing_reservation(200000, invalid).admissible);
  invalid = demand();
  invalid.fec_percentage = 256;
  EXPECT_FALSE(stream::video_pacing_reservation(200000, invalid).admissible);
  invalid = demand();
  invalid.encoder_kbps = INT_MAX;
  invalid.frames_per_second = 4000;
  invalid.payload_bytes = 1;
  invalid.datagram_bytes = 65583;
  invalid.fec_percentage = 255;
  invalid.min_parity_shards = 255;
  const auto huge = stream::video_pacing_reservation(1, invalid);
  EXPECT_FALSE(huge.admissible);
  std::uint64_t used = 17;
  EXPECT_FALSE(stream::reserve_video_pacing_capacity(used, huge));
  EXPECT_EQ(used, 17u);
}

TEST(VideoPacingTests, PyroWaveBurstGuardPlansSubMsBatchesAndGentlyBacksOffUnprotectedDetail) {
  using namespace std::chrono_literals;
  stream::pacing::burst_guard_controller_t guard;
  auto now = std::chrono::steady_clock::time_point {} + 1s;

  // Initial PyroWave frame at 180 Mbps @ 120 Hz on Wi-Fi / unknown link starts
  // at 450 Mbps with sub-ms batching (16-24 packets per batch).
  const auto plan = guard.plan_pyrowave_frame(160, 180000, 120, 1376, 1490, 0ULL, now);
  EXPECT_EQ(plan.rate_bps, 450'000'000ULL);
  EXPECT_GE(plan.batch_packets, 16u);
  EXPECT_LE(plan.batch_packets, 24u);

  // Single-packet loss on an unprotected detail block uses gentle 0.75x backoff (> floor).
  const auto gentle = guard.on_fec_block(
    now + 10ms, 10, 11, stream::pacing::fec_block_t::unrecoverable_block(), true, 1);
  EXPECT_TRUE(gentle.changed);
  EXPECT_GT(gentle.new_bps, guard.floor_bps());
  EXPECT_EQ(gentle.new_bps, 450'000'000ULL * 3 / 4);

  // Multi-packet (>=3) loss on an unprotected detail block also uses gentle 0.75x backoff
  // and short recovered_hold (5s) rather than 0.5x + 8-30s severe hold.
  const auto gentle_multi = guard.on_fec_block(
    now + 20ms, 12, 13, stream::pacing::fec_block_t::unrecoverable_block(), true, 4);
  EXPECT_EQ(gentle_multi.new_bps, std::max(guard.floor_bps(), gentle.new_bps * 3 / 4));

  // Verify short recovered_hold (5s): still held at +4s, resumes ramping after +6s.
  for (int i = 0; i < 4; ++i) {
    guard.plan_pyrowave_frame(160, 180000, 120, 1376, 1490, 0ULL, now + 4s);
  }
  EXPECT_FALSE(guard.tick(now + 4s, 0, 14, 2ms).changed);
  for (int i = 0; i < 4; ++i) {
    guard.plan_pyrowave_frame(160, 180000, 120, 1376, 1490, 0ULL, now + 6s);
  }
  const auto ramped = guard.tick(now + 6s, 0, 15, 2ms);
  EXPECT_TRUE(ramped.changed);
  EXPECT_GT(ramped.new_bps, gentle_multi.new_bps);

  // Loss on a protected critical block triggers full 0.5x backoff clamped at floor.
  const auto severe = guard.on_fec_block(
    now + 7s, 16, 17, stream::pacing::fec_block_t::unrecoverable_block(), false, 4);
  EXPECT_LE(severe.new_bps, ramped.new_bps);
  EXPECT_EQ(severe.new_bps, guard.floor_bps());
}

TEST(VideoPacingTests, PyroWaveBurstGuardStartsAtCeilingOnWiredGigabitPlus) {
  using namespace std::chrono_literals;
  const auto now = std::chrono::steady_clock::time_point {} + 1s;

  // Wired 1GbE (80% ceiling = 800 Mbps): starts immediately at ceiling (no 450 Mbps clamp).
  stream::pacing::burst_guard_controller_t gbe1;
  const auto plan1 = gbe1.plan_pyrowave_frame(160, 180000, 120, 1376, 1490, 800'000'000ULL, now);
  EXPECT_EQ(plan1.rate_bps, 800'000'000ULL);
  EXPECT_EQ(gbe1.current_bps(), 800'000'000ULL);

  // Wired 2.5GbE (80% ceiling = 2 Gbps): starts immediately at 2 Gbps.
  stream::pacing::burst_guard_controller_t gbe25;
  const auto plan25 = gbe25.plan_pyrowave_frame(300, 400000, 120, 1376, 1490, 2'000'000'000ULL, now);
  EXPECT_EQ(plan25.rate_bps, 2'000'000'000ULL);
  EXPECT_EQ(gbe25.current_bps(), 2'000'000'000ULL);

  // Thunderbolt / 10GbE (80% ceiling = 8 Gbps): starts immediately at 8 Gbps.
  stream::pacing::burst_guard_controller_t tb;
  const auto plan_tb = tb.plan_pyrowave_frame(400, 500000, 120, 1376, 1490, 8'000'000'000ULL, now);
  EXPECT_EQ(plan_tb.rate_bps, 8'000'000'000ULL);
}

TEST(VideoPacingTests, PyroWaveBurstGuardPreservesBackoffAcrossOversizedFrames) {
  using namespace std::chrono_literals;
  constexpr std::uint64_t gbe1_ceiling_bps = 800'000'000ULL;
  stream::pacing::burst_guard_controller_t guard;
  const auto now = std::chrono::steady_clock::time_point {} + 1s;

  // 500 Mbps @ 120 Hz on wired 1GbE (80% ceiling = 800 Mbps): starts at 800 Mbps.
  const auto initial = guard.plan_pyrowave_frame(380, 500000, 120, 1376, 1490, gbe1_ceiling_bps, now);
  EXPECT_EQ(initial.rate_bps, 800'000'000ULL);
  EXPECT_EQ(guard.current_bps(), 800'000'000ULL);
  EXPECT_LT(guard.floor_bps(), 600'000'000ULL);

  // Unprotected detail loss backs off 800 -> 600 Mbps and enters 5s recovered_hold.
  const auto backoff = guard.on_fec_block(
    now + 10ms, 10, 11, stream::pacing::fec_block_t::unrecoverable_block(), true, 1);
  EXPECT_TRUE(backoff.changed);
  EXPECT_EQ(backoff.old_bps, 800'000'000ULL);
  EXPECT_EQ(backoff.new_bps, 600'000'000ULL);
  EXPECT_EQ(guard.current_bps(), 600'000'000ULL);

  // Subsequent oversized frames (500 wire packets, whose single-frame demand exceeds 800 Mbps)
  // must NOT raise floor_bps_ or clamp current_bps_ back up to 800 Mbps during recovered_hold.
  for (int sec = 1; sec <= 4; ++sec) {
    const auto ts = now + std::chrono::seconds {sec};
    const auto held = guard.plan_pyrowave_frame(500, 500000, 120, 1376, 1490, gbe1_ceiling_bps, ts);
    EXPECT_EQ(held.rate_bps, 600'000'000ULL);
    EXPECT_EQ(guard.current_bps(), 600'000'000ULL);
    EXPECT_LT(guard.floor_bps(), 600'000'000ULL);
    EXPECT_FALSE(guard.tick(ts, 0, std::uint32_t(11 + sec), 2ms).changed);
  }

  // Once recovered_hold elapses, clean frames resume controlled +50 Mbps ramping (600 -> 650 Mbps).
  const auto after_hold = guard.plan_pyrowave_frame(500, 500000, 120, 1376, 1490, gbe1_ceiling_bps, now + 6s);
  EXPECT_EQ(after_hold.rate_bps, 600'000'000ULL);
  const auto ramped = guard.tick(now + 6s, 0, 20, 2ms);
  EXPECT_TRUE(ramped.changed);
  EXPECT_EQ(ramped.old_bps, 600'000'000ULL);
  EXPECT_EQ(ramped.new_bps, 650'000'000ULL);
}
