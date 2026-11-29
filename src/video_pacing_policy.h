/**
 * @file src/video_pacing_policy.h
 * @brief Shared packet pacing math for video transports.
 */
#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <optional>

namespace stream::pacing {
  /// Data plus parity packets for one FEC block, matching the video send path.
  inline std::size_t fec_expanded_packets(std::size_t data_packets, int fec_percentage, std::size_t min_parity_packets) {
    auto parity_packets = (data_packets * std::size_t(std::max(fec_percentage, 0)) + 99) / 100;
    if (fec_percentage > 0 && parity_packets < min_parity_packets) {
      parity_packets = min_parity_packets;
    }
    return data_packets + parity_packets;
  }

  /// Plan for splitting a non-PyroWave video frame across Moonlight's Reed-Solomon FEC blocks.
  /// Moonlight's wire header allows at most 4 FEC blocks (`MAX_FEC_BLOCKS`) and GF(2^8)
  /// Reed-Solomon allows at most 255 total shards (`data + parity`) per block.
  ///
  /// When a frame exceeds `max_fec_blocks` at `requested_fec_percentage` (e.g. >848 data
  /// shards at 20% FEC), gracefully clamp `effective_fec_percentage` to the highest positive
  /// integer percentage where every block still satisfies `data + parity <= max_total_shards_per_block`
  /// (including `min_parity_shards`), rather than dropping immediately to 0% parity.
  struct fec_frame_plan_t {
    std::size_t blocks = 1;
    std::size_t aligned_block_bytes = 0;
    int effective_fec_percentage = 0;
    std::size_t uncapped_blocks_needed = 1;
    bool fec_clamped = false;
    bool fec_skipped = false;
  };

  inline fec_frame_plan_t plan_fec_frame(
    std::size_t payload_bytes,
    std::size_t blocksize,
    int requested_fec_percentage,
    std::size_t min_parity_shards,
    std::size_t max_fec_blocks = 4,
    std::size_t max_total_shards_per_block = 255
  ) {
    fec_frame_plan_t plan {};
    const int fec = std::max(requested_fec_percentage, 0);
    if (blocksize == 0 || max_fec_blocks == 0 || max_total_shards_per_block == 0) {
      plan.blocks = 1;
      plan.aligned_block_bytes = payload_bytes;
      plan.effective_fec_percentage = 0;
      plan.uncapped_blocks_needed = 1;
      plan.fec_skipped = (fec > 0);
      return plan;
    }

    // The max number of data shards per block solves:
    //   D = max_total_shards_per_block - P, P = D * F / 100
    // => D = (max_total_shards_per_block * 100) / (100 + F)
    const auto max_data_shards_per_block = std::max<std::size_t>(
      1,
      (max_total_shards_per_block * 100) / (100 + std::size_t(fec))
    );
    const auto max_data_per_block = max_data_shards_per_block * blocksize;
    const auto uncapped_blocks = std::max<std::size_t>(
      1,
      (payload_bytes + (max_data_per_block - 1)) / max_data_per_block
    );
    plan.uncapped_blocks_needed = uncapped_blocks;
    plan.blocks = std::min(uncapped_blocks, max_fec_blocks);

    // Align individual FEC blocks to blocksize.
    const auto unaligned_size = payload_bytes / plan.blocks;
    plan.aligned_block_bytes = ((unaligned_size + (blocksize - 1)) / blocksize) * blocksize;

    const auto first_blocks_shards = plan.aligned_block_bytes / blocksize;
    const auto prefix_bytes = (plan.blocks - 1) * plan.aligned_block_bytes;
    const auto last_block_bytes = payload_bytes > prefix_bytes ? payload_bytes - prefix_bytes : 0;
    const auto last_block_shards = (last_block_bytes + (blocksize - 1)) / blocksize;
    const auto max_block_data_shards = std::max(first_blocks_shards, last_block_shards);

    if (fec == 0) {
      plan.effective_fec_percentage = 0;
      return plan;
    }

    if (uncapped_blocks <= max_fec_blocks &&
        fec_expanded_packets(max_block_data_shards, fec, min_parity_shards) <= max_total_shards_per_block) {
      plan.effective_fec_percentage = fec;
      return plan;
    }

    // Clamp FEC percentage to the highest positive integer where every block still fits in
    // GF(2^8) Reed-Solomon (`data + max(min_parity_shards, ceil(data * F / 100)) <= 255`).
    int clamped_fec = 0;
    if (max_block_data_shards > 0 && max_block_data_shards < max_total_shards_per_block) {
      const auto max_parity = max_total_shards_per_block - max_block_data_shards;
      if (max_parity >= std::max<std::size_t>(1, min_parity_shards)) {
        const auto max_fitting_fec = (max_parity * 100) / max_block_data_shards;
        clamped_fec = std::min<int>(fec, int(std::min<std::size_t>(max_fitting_fec, 255)));
        while (clamped_fec > 0 &&
               fec_expanded_packets(max_block_data_shards, clamped_fec, min_parity_shards) > max_total_shards_per_block) {
          --clamped_fec;
        }
      }
    }

    plan.effective_fec_percentage = clamped_fec;
    plan.fec_clamped = (clamped_fec > 0 && clamped_fec < fec);
    plan.fec_skipped = (clamped_fec == 0);
    return plan;
  }

  /// Proactive Adaptive FEC percentage for ordinary (non-PyroWave) UDP frames.
  /// Preserves full configured parity on IDR frames, during warmup (<2s), for 8s
  /// after any reported FEC recovery/loss hazard, and proactively on multi-batch
  /// burst frames (>40 data shards) so sudden scene changes never hit Wi-Fi
  /// queues with 5% parity. Static/small frames step down to save airtime.
  inline int adaptive_fec_percentage(
    int configured_fec,
    bool is_idr,
    std::size_t data_shards,
    std::int64_t elapsed_since_start_ns,
    std::optional<std::int64_t> clean_since_hazard_ns
  ) {
    if (configured_fec <= 5 || is_idr) {
      return configured_fec;
    }
    if (elapsed_since_start_ns < 2'000'000'000LL) {
      return configured_fec;
    }
    // Multi-batch motion/scene-change frames (>40 data shards, ~56 KiB) keep full
    // configured FEC proactively: on encoders without LTR/RFI (e.g. VideoToolbox
    // HEVC 4:4:4), a single unrecoverable motion frame forces a full IDR keyframe.
    if (data_shards > 40) {
      return configured_fec;
    }
    const auto clean_ns = clean_since_hazard_ns.value_or(elapsed_since_start_ns);
    if (clean_ns < 8'000'000'000LL) {
      return configured_fec;
    }
    // Moderate frames (21..40 data shards) never step below 10% parity so 3-4
    // packet Wi-Fi blips remain recoverable; small/static frames (<=20 shards,
    // which still enforce >=2 parity shards = >=10% effective parity) step to 5%.
    if (clean_ns >= 15'000'000'000LL && data_shards <= 20) {
      return std::min(configured_fec, 5);
    }
    return std::min(configured_fec, 10);
  }

  /// Sub-frame burst pacing quantum (packets/ms) for oversized or IDR frames when
  /// explicit pacing options are off. Returns nullopt for ordinary small/medium
  /// frames so steady-state latency stays at zero sleep.
  inline std::optional<std::size_t> burst_guard_packets_per_ms(
    bool is_idr,
    std::size_t frame_wire_packets,
    int bitrate_kbps,
    std::size_t payload_bytes,
    std::size_t wire_bytes
  ) {
    constexpr std::size_t idr_threshold_packets = 48;
    constexpr std::size_t large_frame_threshold_packets = 80;
    const bool needs_guard = (is_idr && frame_wire_packets >= idr_threshold_packets) ||
                             frame_wire_packets >= large_frame_threshold_packets;
    if (!needs_guard || payload_bytes == 0 || wire_bytes == 0) {
      return std::nullopt;
    }
    // At least ~230 Mbps wire pace (20 packets/ms at ~1450 wire bytes) so a 200-packet
    // IDR finishes in ~10 ms while sending ~28 KiB sub-batches instead of 800 Mbps 64 KiB
    // blasts; scale up to >=1.5x nominal wire demand (including ~20% FEC + headers) for
    // ultra-high-bitrate streams.
    constexpr std::size_t min_burst_packets_per_ms = 20;
    const auto demand_1_5x_kbps = std::uint64_t(std::max(bitrate_kbps, 0)) * 18 / 10;
    const auto demand_packets_per_ms = (demand_1_5x_kbps + 8 * payload_bytes - 1) / (8 * payload_bytes);
    return std::max<std::size_t>(min_burst_packets_per_ms, std::size_t(demand_packets_per_ms));
  }

  /// Packets in one millisecond of pacing time, based on stream and frame demand.
  /// `frame_packets` includes any transport parity packets for the frame.
  inline std::size_t packets_per_ms(
    std::uint64_t link_bps,
    int bitrate_kbps,
    std::size_t payload_bytes,
    std::size_t wire_bytes,
    std::size_t frame_packets,
    int framerate,
    std::uint64_t calibrated_pace_bps
  ) {
    if (payload_bytes == 0 || wire_bytes == 0) {
      return 1;
    }
    const auto frame_allowance = (frame_packets * std::uint64_t(std::max(framerate, 0)) + 999) / 1000;
    const auto bitrate_allowance = (std::uint64_t(std::max(bitrate_kbps, 0)) + 8 * payload_bytes - 1) / (8 * payload_bytes);
    const auto demand = std::max(frame_allowance, bitrate_allowance);
    const auto calibrated_packets = calibrated_pace_bps / 8 / 1000 / wire_bytes;
    if (link_bps == 0) {
      return std::max<std::size_t>(1, std::max(calibrated_packets, demand));
    }
    const auto link_packets = link_bps / 8 / 1000 / wire_bytes;
    const auto target_packets = calibrated_pace_bps ? calibrated_packets : link_bps * 80 / 100 / 8 / 1000 / wire_bytes;
    return std::max<std::size_t>(1, std::min(link_packets, std::max(target_packets, demand)));
  }

  /// Bound a send batch by both its configured maximum and one pacing quantum.
  inline std::size_t max_batch_bytes(std::size_t configured_max, std::size_t packets_per_quantum, std::size_t datagram_bytes) {
    const auto quantum_bytes = datagram_bytes && packets_per_quantum > std::numeric_limits<std::size_t>::max() / datagram_bytes ?
                                 std::numeric_limits<std::size_t>::max() :
                                 packets_per_quantum * datagram_bytes;
    return std::min(configured_max, quantum_bytes);
  }
}  // namespace stream::pacing
