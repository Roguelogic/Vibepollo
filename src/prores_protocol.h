/**
 * @file src/prores_protocol.h
 * @brief Wire constants for Apple ProRes 422 over Direct USB wired streaming.
 */
#pragma once

#include <cstddef>
#include <cstdint>
#include <string_view>

namespace prores::protocol {
  // ServerCodecModeSupport bits advertised in /serverinfo (above PyroWave's 0x07800000 range).
  constexpr std::uint32_t SCM_PRORES_422_PROXY = 0x08000000;
  constexpr std::uint32_t SCM_PRORES_422_LT = 0x10000000;
  constexpr std::uint32_t SCM_PRORES_422 = 0x20000000;
  constexpr std::uint32_t SCM_PRORES_4444 = 0x40000000;
  constexpr std::uint32_t SCM_MASK_PRORES = SCM_PRORES_422_PROXY | SCM_PRORES_422_LT | SCM_PRORES_422 | SCM_PRORES_4444;

  /// `x-nv-vqos[0].bitStreamFormat` value selecting Apple ProRes (0=H.264, 1=HEVC, 2=AV1, 3=PyroWave).
  constexpr int BITSTREAM_FORMAT = 4;

  /// ProRes profile selector (`x-ss-video[0].proresProfile`).
  constexpr int PROFILE_422_PROXY = 0;
  constexpr int PROFILE_422_LT = 1;
  constexpr int PROFILE_422 = 2;
  constexpr int PROFILE_4444 = 3;

  /// RTSP DESCRIBE capability marker for hardware Apple ProRes support.
  constexpr std::string_view DESCRIBE_RTPMAP = "a=rtpmap:100 PRORES/90000";

  /// RTSP ANNOUNCE attribute selecting the ProRes profile (0=Proxy, 1=LT, 2=422, 3=4444).
  constexpr std::string_view ANNOUNCE_PROFILE = "x-ss-video[0].proresProfile";

  /// Direct USB raw frame stream version (bypasses 1392-byte RTP/FEC packetization).
  constexpr std::string_view USB_RAW_STREAM_VERSION = "2";

  /// Raw frame framing on Direct USB v2 ('PRFR' little-endian).
  constexpr std::uint32_t RAW_FRAME_MAGIC = 0x52465250u;
  constexpr std::uint16_t RAW_FRAME_FLAG_IDR = 0x0001u;
  constexpr std::uint16_t RAW_FRAME_FLAG_HDR = 0x0002u;
  constexpr std::uint32_t MAX_RAW_FRAME_BYTES = 16u * 1024u * 1024u;

#pragma pack(push, 1)
  struct raw_frame_header_t {
    std::uint32_t magic;
    std::uint32_t payload_length;
    std::uint32_t frame_index;
    std::uint32_t rtp_timestamp;
    std::uint64_t presentation_time_us;
    std::uint16_t host_latency_us10;
    std::uint16_t flags;
  };
#pragma pack(pop)

  static_assert(sizeof(raw_frame_header_t) == 28, "raw_frame_header_t must be 28 packed bytes");

  constexpr std::string_view profile_name(int profile) {
    switch (profile) {
      case PROFILE_422_PROXY:
        return "ProRes 422 Proxy";
      case PROFILE_422:
        return "ProRes 422";
      case PROFILE_4444:
        return "ProRes 4444";
      case PROFILE_422_LT:
      default:
        return "ProRes 422 LT";
    }
  }
}  // namespace prores::protocol
