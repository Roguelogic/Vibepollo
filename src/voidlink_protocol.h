/**
 * @file src/voidlink_protocol.h
 * @brief Wire definitions and consistency policies for VoidLink Apple Pencil and macOS input extensions.
 */
#pragma once

#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <string_view>

extern "C" {
#include <moonlight-common-c/src/Input.h>
#include <moonlight-common-c/src/Limelight.h>
}

namespace input::voidlink {
  // Extended pen packet adding stylus barrel roll (0..359 deg) after SS_PEN_PACKET.
  inline constexpr std::uint32_t pen_barrel_roll_magic = 0x5500000B;
  // Native macOS trackpad pinch-magnify, two-finger rotate, & explicit-phase scroll packets.
  inline constexpr std::uint32_t mac_magnify_magic = 0x5500000C;
  inline constexpr std::uint32_t mac_rotate_magic = 0x5500000E;
  inline constexpr std::uint32_t mac_scroll_magic = 0x5500000F;
  // Native Apple Pencil double-tap & Pencil Pro squeeze packet when custom shortcut is OFF.
  inline constexpr std::uint32_t apple_pencil_side_button_magic = 0x5500000D;

  inline constexpr std::uint16_t barrel_roll_unknown = 0xFFFF;

  inline constexpr std::uint8_t pencil_double_tap = 0;
  inline constexpr std::uint8_t pencil_squeeze_begin = 1;
  inline constexpr std::uint8_t pencil_squeeze_change = 2;
  inline constexpr std::uint8_t pencil_squeeze_end = 4;
  inline constexpr std::uint8_t pencil_squeeze_cancel = 8;

  inline constexpr std::uint8_t mac_gesture_begin = 1;
  inline constexpr std::uint8_t mac_gesture_change = 2;
  inline constexpr std::uint8_t mac_gesture_end = 4;
  inline constexpr std::uint8_t mac_gesture_cancel = 8;

#pragma pack(push, 1)
  struct pen_barrel_roll_packet_t {
    SS_PEN_PACKET pen;
    std::uint16_t barrelRoll;
    std::uint16_t reserved;
  };

  struct pencil_side_button_packet_t {
    NV_INPUT_HEADER header;
    std::uint8_t eventType;
    netfloat x;
    netfloat y;
  };

  struct mac_trackpad_gesture_packet_t {
    NV_INPUT_HEADER header;
    std::uint8_t phase;
    netfloat amount;
  };

  struct mac_trackpad_scroll_packet_t {
    NV_INPUT_HEADER header;
    std::uint8_t phase;
    netfloat deltaX;
    netfloat deltaY;
  };
#pragma pack(pop)

  static_assert(sizeof(SS_PEN_PACKET) == 36);
  static_assert(offsetof(pen_barrel_roll_packet_t, barrelRoll) == 36);
  static_assert(sizeof(pen_barrel_roll_packet_t) == 40);
  static_assert(sizeof(pencil_side_button_packet_t) == 17);
  static_assert(sizeof(mac_trackpad_gesture_packet_t) == 13);
  static_assert(sizeof(mac_trackpad_scroll_packet_t) == 17);

  constexpr std::uint16_t decode_roll(std::uint16_t raw_le) noexcept {
    if constexpr (std::endian::native == std::endian::big) {
      raw_le = std::byteswap(raw_le);
    }
    return raw_le == barrel_roll_unknown ? barrel_roll_unknown : static_cast<std::uint16_t>(raw_le % 360);
  }

  constexpr bool valid_side_button_event(const std::uint8_t event_type) noexcept {
    return event_type == pencil_double_tap ||
           event_type == pencil_squeeze_begin ||
           event_type == pencil_squeeze_change ||
           event_type == pencil_squeeze_end ||
           event_type == pencil_squeeze_cancel;
  }

  constexpr bool valid_gesture_phase(const std::uint8_t phase) noexcept {
    return phase == mac_gesture_begin ||
           phase == mac_gesture_change ||
           phase == mac_gesture_end ||
           phase == mac_gesture_cancel;
  }

  inline float read_netfloat(const netfloat &f) noexcept {
    const std::uint32_t bits = static_cast<std::uint32_t>(f[0]) |
                               (static_cast<std::uint32_t>(f[1]) << 8) |
                               (static_cast<std::uint32_t>(f[2]) << 16) |
                               (static_cast<std::uint32_t>(f[3]) << 24);
    return std::bit_cast<float>(bits);
  }

  inline void write_netfloat(netfloat &f, const float value) noexcept {
    const auto bits = std::bit_cast<std::uint32_t>(value);
    f[0] = static_cast<std::uint8_t>(bits & 0xFFu);
    f[1] = static_cast<std::uint8_t>((bits >> 8) & 0xFFu);
    f[2] = static_cast<std::uint8_t>((bits >> 16) & 0xFFu);
    f[3] = static_cast<std::uint8_t>((bits >> 24) & 0xFFu);
  }

  // Coalesce consecutive `mac_gesture_change` scroll deltas while strictly
  // preserving `begin`/`end`/`cancel` phase boundaries.
  inline bool coalesce_mac_scroll_change(
    mac_trackpad_scroll_packet_t &dest,
    const mac_trackpad_scroll_packet_t &src
  ) noexcept {
    if (dest.phase != mac_gesture_change || src.phase != mac_gesture_change) {
      return false;
    }
    const float dx_dest = read_netfloat(dest.deltaX);
    const float dy_dest = read_netfloat(dest.deltaY);
    const float dx_src = read_netfloat(src.deltaX);
    const float dy_src = read_netfloat(src.deltaY);
    if (!std::isfinite(dx_dest) || !std::isfinite(dy_dest) ||
        !std::isfinite(dx_src) || !std::isfinite(dy_src)) {
      return false;
    }
    const float dx_sum = dx_dest + dx_src;
    const float dy_sum = dy_dest + dy_src;
    if (!std::isfinite(dx_sum) || !std::isfinite(dy_sum)) {
      return false;
    }
    write_netfloat(dest.deltaX, dx_sum);
    write_netfloat(dest.deltaY, dy_sum);
    return true;
  }

  // Coalesce consecutive `mac_gesture_change` magnify deltas while strictly
  // preserving `begin`/`end`/`cancel` phase boundaries.
  inline bool coalesce_mac_magnify_change(
    mac_trackpad_gesture_packet_t &dest,
    const mac_trackpad_gesture_packet_t &src
  ) noexcept {
    if (dest.phase != mac_gesture_change || src.phase != mac_gesture_change) {
      return false;
    }
    const float amount_dest = read_netfloat(dest.amount);
    const float amount_src = read_netfloat(src.amount);
    if (!std::isfinite(amount_dest) || !std::isfinite(amount_src)) {
      return false;
    }
    const float amount_sum = amount_dest + amount_src;
    if (!std::isfinite(amount_sum)) {
      return false;
    }
    write_netfloat(dest.amount, amount_sum);
    return true;
  }

  // Preserves azimuth rotation on non-Pro Apple Pencils (which report constant 0 roll on iPadOS 17.5+)
  // until real barrel-roll variation is observed in the session.
  class roll_probe_t {
  public:
    constexpr void reset() noexcept {
      first_ = barrel_roll_unknown;
      varied_ = false;
    }

    constexpr std::uint16_t select(const std::uint16_t roll, const std::uint16_t azimuth) noexcept {
      if (roll == barrel_roll_unknown) {
        return azimuth;
      }
      if (first_ == barrel_roll_unknown) {
        first_ = roll;
      } else if (roll != first_) {
        varied_ = true;
      }
      return varied_ ? roll : azimuth;
    }

    constexpr bool has_varied() const noexcept {
      return varied_;
    }

  private:
    std::uint16_t first_ = barrel_roll_unknown;
    bool varied_ = false;
  };

  // Resolves whether incoming pen packets should use Wacom Drawing Tablet mode (`true`) or
  // iPad-style Scroll & Tap (`false`).
  // - "draw" / "auto" : Drawing Tablet for all incoming pen packets (standard Moonlight styluses and
  //                     VoidLink Stylus mode; VoidLink Touch/Mouse modes route to touch/mouse packets)
  // - "scroll"        : explicit host override routing pen packets to Scroll & Tap emulation
  constexpr bool resolve_pencil_draw_mode(
    const std::string_view configured_mode,
    [[maybe_unused]] const bool client_uses_voidlink_pen = true
  ) noexcept {
    return configured_mode != "scroll";
  }

  // VoidLink's `Stroke Type: HD` hook filter (`phase1`) converts initial `LI_TOUCH_EVENT_DOWN` samples
  // into `LI_TOUCH_EVENT_HOVER` and begins surface contact directly with `LI_TOUCH_EVENT_MOVE`.
  // Both `DOWN` and `MOVE` mean the stylus tip is touching the surface.
  constexpr bool should_press_pen_tip(const std::uint8_t event_type, const bool currently_down) noexcept {
    switch (event_type) {
      case LI_TOUCH_EVENT_DOWN:
      case LI_TOUCH_EVENT_MOVE:
        return true;
      case LI_TOUCH_EVENT_BUTTON_ONLY:
        return currently_down;
      default:
        return false;
    }
  }
}  // namespace input::voidlink
