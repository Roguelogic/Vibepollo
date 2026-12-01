/**
 * @file src/video_packet_queue.h
 * @brief Pre-IDR stale P-frame purge and overflow IDR-recovery policy for mail::video_packets.
 */
#pragma once

#include "thread_safe.h"

#include <cstddef>
#include <utility>

namespace video::packet_queue {

  /**
   * @brief Purge queued non-IDR packets belonging to `channel_data` without
   *        disturbing other sessions or intra-coded (IDR/ProRes/PyroWave) frames.
   */
  template<class QueuePtr>
  std::size_t purge_non_idr(const QueuePtr &packets, const void *channel_data) {
    if (!packets) {
      return 0;
    }
    return packets->discard_if([channel_data](const auto &pending) {
      return pending && pending->channel_data == channel_data && !pending->is_idr();
    });
  }

  /**
   * @brief Enqueue an encoded video packet with pre-IDR stale P-frame purge and
   *        explicit overflow IDR recovery.
   *
   * - When an IDR packet enters `packets`, any queued non-IDR P-frames for the
   *   same session are atomically purged ahead of it so `videoBroadcastThread`
   *   transmits the IDR immediately instead of draining stale P-frames the
   *   client will discard.
   * - Intra-only streams (ProRes, PyroWave) mark every frame `is_idr() == true`,
   *   so normal queuing never purges sibling frames; other sessions sharing
   *   `mail::video_packets` are never evicted on purge or overflow.
   * - When the bounded queue is full (32 entries), stale entries belonging to
   *   `channel_data` are purged and an IDR is requested via `idr_events`
   *   whenever a P-frame overflows or the incoming packet cannot be enqueued.
   */
  template<class QueuePtr, class PacketPtr, class IdrEventPtr>
  auto enqueue(
    const QueuePtr &packets,
    PacketPtr &&packet,
    const void *channel_data,
    const IdrEventPtr &idr_events
  ) -> typename QueuePtr::element_type::purge_raise_result_t {
    using result_t = typename QueuePtr::element_type::purge_raise_result_t;
    if (!packets || !packet) {
      return result_t {};
    }

    const bool is_idr = packet->is_idr();
    const auto result = packets->raise_purging(
      std::forward<PacketPtr>(packet),
      [is_idr, channel_data](const auto &pending) {
        return is_idr && pending && pending->channel_data == channel_data && !pending->is_idr();
      },
      [channel_data](const auto &pending) {
        return pending && pending->channel_data == channel_data;
      },
      !is_idr
    );

    if (result.overflowed && (!result.enqueued || !is_idr) && idr_events) {
      idr_events->raise(true);
    }

    return result;
  }

}  // namespace video::packet_queue
