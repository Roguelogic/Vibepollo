/**
 * @file src/video_pacing_policy.h
 * @brief Shared packet pacing math for video transports.
 */
#pragma once

#include "video_fec_status.h"

#include <algorithm>
#include <chrono>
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

  struct burst_guard_plan_t {
    std::uint64_t rate_bps {};
    std::size_t batch_packets {};
  };

  struct burst_guard_event_t {
    bool changed {false};
    std::uint64_t old_bps {};
    std::uint64_t new_bps {};
    std::size_t batch_packets {};
    const char *reason {""};
  };

  /// Dynamic loss- and RTT-responsive burst guard for large or IDR frames.
  /// Leaves ordinary small/medium frames unpaced (`std::nullopt`) while spacing
  /// heavy bursts in ~0.5 ms sub-ms quanta (16–24 packets) and adapting rate
  /// between the legacy floor and a higher Wi-Fi ceiling.
  class burst_guard_controller_t {
  public:
    using clock = std::chrono::steady_clock;
    using time_point = clock::time_point;
    using duration = std::chrono::nanoseconds;

    static constexpr std::uint64_t default_start_bps = 350'000'000ULL;
    static constexpr std::uint64_t default_ceiling_bps = 550'000'000ULL;
    static constexpr std::uint64_t ramp_step_bps = 50'000'000ULL;
    static constexpr std::chrono::milliseconds min_ramp_interval {1500};
    static constexpr std::size_t min_guarded_frames_per_ramp = 3;
    static constexpr std::chrono::seconds recovered_hold {5};
    static constexpr std::chrono::seconds severe_hold_initial {8};
    static constexpr std::chrono::seconds severe_hold_max {30};
    static constexpr std::chrono::milliseconds rtt_queue_min_delta {10};
    static constexpr std::chrono::milliseconds tick_min_interval {500};
    static constexpr std::chrono::seconds recovered_window {2};

    static std::uint64_t compute_floor_bps(int bitrate_kbps, std::size_t payload_bytes, std::size_t wire_bytes) {
      if (payload_bytes == 0 || wire_bytes == 0) {
        return 0;
      }
      constexpr std::size_t min_burst_packets_per_ms = 20;
      const auto demand_1_5x_kbps = std::uint64_t(std::max(bitrate_kbps, 0)) * 18 / 10;
      const auto demand_packets_per_ms = (demand_1_5x_kbps + 8 * payload_bytes - 1) / (8 * payload_bytes);
      const auto floor_pkts_per_ms = std::max<std::size_t>(min_burst_packets_per_ms, std::size_t(demand_packets_per_ms));
      return std::uint64_t(floor_pkts_per_ms) * std::uint64_t(wire_bytes) * 8000ULL;
    }

    static std::uint64_t compute_ceiling_bps(std::uint64_t link_ceiling_bps, std::uint64_t floor_bps, int bitrate_kbps) {
      const auto double_floor = floor_bps > std::numeric_limits<std::uint64_t>::max() / 2 ?
                                  std::numeric_limits<std::uint64_t>::max() :
                                  floor_bps * 2;
      const auto target_ceiling = std::max<std::uint64_t>(
        default_ceiling_bps,
        std::max(double_floor, std::uint64_t(std::max(bitrate_kbps, 0)) * 3500ULL)
      );
      const auto bounded = link_ceiling_bps > 0 ? std::min(target_ceiling, link_ceiling_bps) : target_ceiling;
      return std::max(bounded, floor_bps);
    }

    static std::size_t compute_batch_packets(std::uint64_t rate_bps, std::size_t wire_bytes) {
      const auto denom_wire = std::max<std::size_t>(wire_bytes, 1);
      const auto pkts_per_ms = std::max<std::size_t>(1, std::size_t(rate_bps / 8 / 1000 / denom_wire));
      return std::clamp<std::size_t>((pkts_per_ms + 1) / 2, std::min<std::size_t>(pkts_per_ms, 16), 24);
    }

    std::optional<burst_guard_plan_t> plan_frame(
      bool is_idr,
      std::size_t frame_wire_packets,
      int bitrate_kbps,
      std::size_t payload_bytes,
      std::size_t wire_bytes,
      std::uint64_t link_ceiling_bps,
      time_point now
    ) {
      if (payload_bytes == 0 || wire_bytes == 0) {
        return std::nullopt;
      }
      wire_bytes_ = wire_bytes;
      floor_bps_ = compute_floor_bps(bitrate_kbps, payload_bytes, wire_bytes);
      ceiling_bps_ = compute_ceiling_bps(link_ceiling_bps, floor_bps_, bitrate_kbps);
      if (!initialized_) {
        initialized_ = true;
        current_bps_ = std::clamp(default_start_bps, floor_bps_, ceiling_bps_);
        last_change_at_ = now;
      } else {
        current_bps_ = std::clamp(current_bps_, floor_bps_, ceiling_bps_);
      }

      constexpr std::size_t idr_threshold_packets = 48;
      constexpr std::size_t large_frame_threshold_packets = 80;
      const bool needs_guard = (is_idr && frame_wire_packets >= idr_threshold_packets) ||
                               frame_wire_packets >= large_frame_threshold_packets;
      if (!needs_guard) {
        return std::nullopt;
      }

      ++clean_guarded_frames_;
      last_guarded_frame_at_ = now;
      return burst_guard_plan_t {
        current_bps_,
        compute_batch_packets(current_bps_, wire_bytes),
      };
    }

    burst_guard_plan_t plan_pyrowave_frame(
      std::size_t frame_wire_packets,
      int bitrate_kbps,
      int framerate,
      std::size_t payload_bytes,
      std::size_t wire_bytes,
      std::uint64_t link_ceiling_bps,
      time_point now
    ) {
      (void) frame_wire_packets;
      (void) framerate;
      const auto denom_payload = std::max<std::size_t>(payload_bytes, 1);
      const auto denom_wire = std::max<std::size_t>(wire_bytes, 1);
      wire_bytes_ = denom_wire;
      const auto stream_demand_bps = std::uint64_t(std::max(bitrate_kbps, 0)) * 1100ULL * denom_wire / denom_payload;
      floor_bps_ = std::max<std::uint64_t>(250'000'000ULL, stream_demand_bps);
      if (link_ceiling_bps > 0) {
        floor_bps_ = std::min(floor_bps_, link_ceiling_bps);
      }
      ceiling_bps_ = link_ceiling_bps > 0 ?
                       std::max(link_ceiling_bps, floor_bps_) :
                       std::max<std::uint64_t>(800'000'000ULL, floor_bps_ * 2);
      if (!initialized_) {
        initialized_ = true;
        current_bps_ = link_ceiling_bps >= 800'000'000ULL ?
                         ceiling_bps_ :
                         std::clamp<std::uint64_t>(450'000'000ULL, floor_bps_, ceiling_bps_);
        last_change_at_ = now;
      } else {
        current_bps_ = std::clamp(current_bps_, floor_bps_, ceiling_bps_);
      }
      ++clean_guarded_frames_;
      last_guarded_frame_at_ = now;
      return burst_guard_plan_t {
        current_bps_,
        compute_batch_packets(current_bps_, denom_wire),
      };
    }

    burst_guard_event_t on_fec_block(
      time_point now,
      std::uint32_t frame,
      std::uint32_t last_sent,
      const fec_block_t &block,
      bool gentle_unprotected_detail = false,
      std::uint16_t lost_data = 0
    ) {
      if (!initialized_ || std::uint32_t(last_sent - frame) >= 512) {
        return {};
      }
      if (after_frame_ && static_cast<std::int32_t>(frame - *after_frame_) <= 0) {
        return {};
      }
      if (block.kind == fec_block_t::kind_e::clean ||
          (block.kind == fec_block_t::kind_e::recovered && block.lost == 0)) {
        return {};
      }

      if (block.kind == fec_block_t::kind_e::unrecoverable) {
        const auto old_bps = current_bps_;
        (void) lost_data;
        const bool gentle = gentle_unprotected_detail;
        const auto next_bps = std::max(floor_bps_, gentle ? (current_bps_ * 3 / 4) : (current_bps_ / 2));
        if (gentle) {
          extend_hold(now + recovered_hold);
        } else {
          if (last_severe_at_ && (now - *last_severe_at_) <= std::chrono::seconds {30}) {
            severe_hold_ = std::min(severe_hold_ * 2, severe_hold_max);
          } else {
            severe_hold_ = severe_hold_initial;
          }
          last_severe_at_ = now;
          extend_hold(now + severe_hold_);
        }
        after_frame_ = last_sent;
        reset_clean_counters(now);
        current_bps_ = next_bps;
        return {
          next_bps != old_bps,
          old_bps,
          next_bps,
          compute_batch_packets(next_bps, wire_bytes_),
          gentle ? "unprotected detail backoff" : "unrecoverable FEC loss",
        };
      }

      if (!recent_recovered_window_start_ || (now - *recent_recovered_window_start_) > recovered_window) {
        recent_recovered_window_start_ = now;
        recent_recovered_count_ = 1;
      } else {
        ++recent_recovered_count_;
      }
      if (block.lost < 2 && recent_recovered_count_ < 2) {
        return {};
      }

      const auto old_bps = current_bps_;
      const auto next_bps = std::max(floor_bps_, current_bps_ * 7 / 10);
      after_frame_ = last_sent;
      extend_hold(now + recovered_hold);
      reset_clean_counters(now);
      current_bps_ = next_bps;
      return {
        next_bps != old_bps,
        old_bps,
        next_bps,
        compute_batch_packets(next_bps, wire_bytes_),
        "FEC recovered early backoff",
      };
    }

    burst_guard_event_t tick(
      time_point now,
      std::uint64_t send_failures,
      std::optional<std::uint32_t> last_sent,
      std::chrono::milliseconds rtt
    ) {
      if (!initialized_) {
        last_send_failures_ = send_failures;
        return {};
      }
      if (send_failures > last_send_failures_) {
        last_send_failures_ = send_failures;
        const auto old_bps = current_bps_;
        const auto next_bps = std::max(floor_bps_, current_bps_ / 2);
        if (last_severe_at_ && (now - *last_severe_at_) <= std::chrono::seconds {30}) {
          severe_hold_ = std::min(severe_hold_ * 2, severe_hold_max);
        } else {
          severe_hold_ = severe_hold_initial;
        }
        last_severe_at_ = now;
        extend_hold(now + severe_hold_);
        after_frame_ = last_sent;
        reset_clean_counters(now);
        last_tick_at_ = now;
        current_bps_ = next_bps;
        return {
          next_bps != old_bps,
          old_bps,
          next_bps,
          compute_batch_packets(next_bps, wire_bytes_),
          "socket send failure",
        };
      }

      if (last_tick_at_ && (now - *last_tick_at_) < tick_min_interval) {
        return {};
      }
      last_tick_at_ = now;

      if (rtt > std::chrono::milliseconds::zero() && rtt < std::chrono::milliseconds {250}) {
        min_rtt_ = min_rtt_ ? std::min(*min_rtt_, rtt) : rtt;
      }
      const bool queued = min_rtt_.has_value() && rtt > *min_rtt_ + std::max(*min_rtt_, rtt_queue_min_delta);
      if (queued) {
        ++consecutive_queued_ticks_;
        clean_guarded_frames_ = 0;
        if (consecutive_queued_ticks_ >= 2) {
          consecutive_queued_ticks_ = 0;
          const auto old_bps = current_bps_;
          const auto next_bps = std::max(floor_bps_, current_bps_ * 7 / 10);
          after_frame_ = last_sent;
          extend_hold(now + recovered_hold);
          last_change_at_ = now;
          current_bps_ = next_bps;
          return {
            next_bps != old_bps,
            old_bps,
            next_bps,
            compute_batch_packets(next_bps, wire_bytes_),
            "RTT queueing backoff",
          };
        }
        return {};
      }
      consecutive_queued_ticks_ = 0;

      const bool hold_elapsed = !hold_until_ || now >= *hold_until_;
      if (current_bps_ < ceiling_bps_ &&
          hold_elapsed &&
          (now - last_change_at_) >= min_ramp_interval &&
          clean_guarded_frames_ >= min_guarded_frames_per_ramp) {
        const auto old_bps = current_bps_;
        const auto next_bps = std::min(ceiling_bps_, current_bps_ + ramp_step_bps);
        clean_guarded_frames_ = 0;
        last_change_at_ = now;
        current_bps_ = next_bps;
        if (severe_hold_ > severe_hold_initial) {
          severe_hold_ = std::max(severe_hold_initial, severe_hold_ / 2);
        }
        return {
          next_bps != old_bps,
          old_bps,
          next_bps,
          compute_batch_packets(next_bps, wire_bytes_),
          "clean ramp",
        };
      }
      return {};
    }

    std::uint64_t current_bps() const {
      return current_bps_;
    }

    std::uint64_t floor_bps() const {
      return floor_bps_;
    }

    std::uint64_t ceiling_bps() const {
      return ceiling_bps_;
    }

    std::optional<std::chrono::milliseconds> min_rtt() const {
      return min_rtt_;
    }

  private:
    void extend_hold(time_point until) {
      hold_until_ = hold_until_ ? std::max(*hold_until_, until) : until;
    }

    void reset_clean_counters(time_point now) {
      clean_guarded_frames_ = 0;
      recent_recovered_count_ = 0;
      recent_recovered_window_start_.reset();
      consecutive_queued_ticks_ = 0;
      last_change_at_ = now;
    }

    bool initialized_ {false};
    std::uint64_t current_bps_ {default_start_bps};
    std::uint64_t floor_bps_ {0};
    std::uint64_t ceiling_bps_ {default_ceiling_bps};
    std::size_t wire_bytes_ {1466};

    std::size_t clean_guarded_frames_ {0};
    time_point last_change_at_ {};
    time_point last_guarded_frame_at_ {};
    std::optional<time_point> hold_until_;
    std::chrono::seconds severe_hold_ {severe_hold_initial};
    std::optional<time_point> last_severe_at_;

    std::optional<time_point> recent_recovered_window_start_;
    std::size_t recent_recovered_count_ {0};
    std::optional<std::uint32_t> after_frame_;

    std::uint64_t last_send_failures_ {0};
    std::optional<time_point> last_tick_at_;
    std::optional<std::chrono::milliseconds> min_rtt_;
    std::size_t consecutive_queued_ticks_ {0};
  };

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
