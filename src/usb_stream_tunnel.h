/**
 * @file src/usb_stream_tunnel.h
 * @brief Native macOS usbmuxd USB wired streaming tunnel for VoidLink clients.
 */
#pragma once

#include <array>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>
#include <vector>

#include "jthread.h"

namespace usb_stream_tunnel {

  // The iPad connects only to these services: HTTP, HTTPS, RTSP, video,
  // control, audio, and microphone, in that order.
  using ports_t = std::array<std::uint16_t, 7>;

  inline constexpr std::string_view default_mux_socket_path = "/var/run/usbmuxd";
  inline constexpr std::string_view video_launch_header = "X-SS-USB-Direct-Video";

  class video_channel {
  public:
    struct frame_batch_t {
      static constexpr std::size_t max_header_size = 32;
      std::array<char, max_header_size> header {};
      std::size_t header_size = 0;
      std::vector<char> char_payload;
      std::vector<std::uint8_t> byte_payload;
      std::shared_ptr<const void> external_owner;
      const char *external_data = nullptr;
      std::size_t external_size = 0;

      [[nodiscard]] std::size_t payload_size() const {
        if (external_size > 0) {
          return external_size;
        }
        return !byte_payload.empty() ? byte_payload.size() : char_payload.size();
      }

      [[nodiscard]] const char *payload_data() const {
        if (external_size > 0) {
          return external_data;
        }
        return !byte_payload.empty() ? reinterpret_cast<const char *>(byte_payload.data()) : char_payload.data();
      }

      [[nodiscard]] std::size_t total_size() const {
        return header_size + payload_size();
      }
    };

    bool enqueue(std::vector<char> batch);
    bool enqueue_latest(std::vector<char> batch);
    bool enqueue_latest(const void *header, std::size_t header_size, std::vector<std::uint8_t> payload);
    bool enqueue_latest(
      const void *header,
      std::size_t header_size,
      std::shared_ptr<const void> owner,
      const void *payload,
      std::size_t payload_size
    );
    bool next_batch(frame_batch_t &batch);
    bool next_batch(std::vector<char> &batch);
    bool active() const;
    bool wait_for_reader(std::chrono::milliseconds timeout);
    void reader_started();
    std::uint64_t take_dropped_frames();
    void close();

    std::atomic_bool claimed {false};

  private:
    bool enqueue_latest_batch(frame_batch_t &&entry);

    mutable std::mutex mutex_;
    std::condition_variable ready_;
    std::deque<frame_batch_t> queue_;
    std::size_t queued_bytes_ = 0;
    std::atomic<std::uint64_t> dropped_frames_ {0};
    bool closed_ = false;
    bool reader_started_ = false;
  };

  // The USB writer publishes one token. HTTPS launch/resume consumes it once.
  std::shared_ptr<video_channel> claim_video(std::string_view token);

  bool append_video_datagram(std::vector<char> &batch, std::string_view prefix, std::string_view payload);

  void wake_shutdown();

  void run(
    util::stop_token stop,
    std::string host_id,
    std::string host_name,
    std::string local_address,
    ports_t ports,
    std::function<std::string()> make_session,
    std::string mux_socket_path = std::string(default_mux_socket_path)
  );

}  // namespace usb_stream_tunnel
