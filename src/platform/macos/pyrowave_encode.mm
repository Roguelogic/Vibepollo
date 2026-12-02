/**
 * @file src/platform/macos/pyrowave_encode.mm
 * @brief PyroWave Metal host encoder on macOS (Apple7+ / Apple Silicon).
 */
#include "src/pyrowave_host.h"

#if defined(__APPLE__) && defined(SUNSHINE_ENABLE_PYROWAVE)

  #include "src/logging.h"
  #include "src/platform/common.h"
  #include "src/platform/macos/av_img_t.h"
  #include "src/platform/macos/vt_encoder.h"
  #include "src/prores_protocol.h"
  #include "src/pyrowave_policy.h"
  #include "src/pyrowave_protocol.h"

  #import <CoreVideo/CoreVideo.h>
  #import <IOSurface/IOSurface.h>
  #import <Metal/Metal.h>

  #include <pyrowave_metal.h>

  #include <algorithm>
  #include <cstddef>
  #include <cstdint>
  #include <limits>
  #include <memory>
  #include <mutex>
  #include <string>
  #include <type_traits>
  #include <vector>

namespace pyrowave::host {
  namespace {
    using device_ptr_t = std::shared_ptr<std::remove_pointer_t<pyrowave_device>>;

    std::mutex g_device_mutex;
    device_ptr_t g_shared_device;

    void log_callback(void *, const char *msg) {
      if (msg) {
        BOOST_LOG(debug) << "PyroWave Metal: " << msg;
      }
    }

    device_ptr_t acquire_device(std::string *detail = nullptr) {
      std::lock_guard lg {g_device_mutex};
      if (g_shared_device) {
        return g_shared_device;
      }

      @autoreleasepool {
        id<MTLDevice> mtl = MTLCreateSystemDefaultDevice();
        if (!mtl) {
          if (detail) {
            *detail = "no Metal GPU device available";
          }
          return {};
        }
        if (!pyrowave_device_is_supported((__bridge pyrowave_mtl_device) mtl)) {
          if (detail) {
            *detail = "Metal GPU lacks Apple7+ / 32-wide SIMD support";
          }
          return {};
        }

        pyrowave_device_create_info info {};
        info.mtl_device = (__bridge pyrowave_mtl_device) mtl;
        info.message_callback = &log_callback;

        pyrowave_device raw = nullptr;
        const pyrowave_result rc = pyrowave_device_create(&info, &raw);
        if (rc != PYROWAVE_SUCCESS || !raw) {
          if (detail) {
            *detail = std::string("pyrowave_device_create failed: ") + pyrowave_result_to_string(rc);
          }
          return {};
        }

        g_shared_device = device_ptr_t(raw, [](pyrowave_device dev) {
          pyrowave_device_destroy(dev);
        });
        return g_shared_device;
      }
    }

    class metal_encoder_t final: public encoder_t {
    public:
      metal_encoder_t(
        device_ptr_t device,
        pyrowave_encoder encoder,
        const session_params_t &params,
        std::size_t max_bytes,
        bool stable_frame_size,
        std::optional<policy::wire_budget_t> transport
      ):
          device {std::move(device)},
          encoder {encoder},
          params {params},
          shard_payload {params.direct_usb || params.framing != policy::framing_e::records ? 0 : policy::shard_payload_bytes(params.packetsize)},
          frame_limit {params.direct_usb ? prores::protocol::MAX_RAW_FRAME_BYTES : policy::max_frame_bytes(params.packetsize, params.critical_fec)},
          current_bitrate_kbps {params.bitrate_kbps},
          budget {params.framerate, params.bitrate_kbps, max_bytes, stable_frame_size, transport} {
        static_assert(sizeof(pyrowave_packet) == sizeof(policy::packet_t), "packet_t size mismatch");
        static_assert(offsetof(pyrowave_packet, offset) == offsetof(policy::packet_t, offset), "packet_t offset mismatch");
        static_assert(offsetof(pyrowave_packet, size) == offsetof(policy::packet_t, size), "packet_t size field mismatch");
        if (!params.direct_usb && params.critical_fec && shard_payload > 0) {
          observed_critical_shards_cap = std::max<std::size_t>(
            16,
            policy::coarse_block_count(std::uint32_t(params.width), std::uint32_t(params.height)) / 2
          );
          budget.set_critical_shards_cap(observed_critical_shards_cap);
        }
      }

      ~metal_encoder_t() override {
        if (encoder) {
          pyrowave_encoder_destroy(encoder);
          encoder = nullptr;
        }
      }

      void set_bitrate(int bitrate_kbps) override {
        current_bitrate_kbps = bitrate_kbps;
        budget.set_bitrate(bitrate_kbps);
      }

      void on_frame(std::chrono::steady_clock::time_point when) override {
        budget.on_frame(when);
      }

      int encode(platf::img_t &img, std::vector<std::uint8_t> &out, std::size_t &critical_bytes) override {
        out.clear();
        critical_bytes = 0;

        std::size_t target_bytes = 0;
        const int submit_rc = submit_gpu_encode(img, target_bytes);
        if (submit_rc != 0) {
          return submit_rc;
        }

        const bool records = params.framing == policy::framing_e::records || params.direct_usb;
        const std::size_t boundary = records ? std::numeric_limits<std::size_t>::max() : protocol::LENGTH_PREFIXED_PACKET_BOUNDARY;
        const bool direct_record = records && shard_payload == 0;

        if (direct_record && params.direct_usb) {
          uint8_t seq_header[protocol::SEQUENCE_HEADER_BYTES] {};
          const void *payload = nullptr;
          std::size_t payload_bytes = 0;
          const pyrowave_result view_rc = pyrowave_encoder_get_unordered_record_frame_view(
            encoder, seq_header, &payload, &payload_bytes
          );
          if (view_rc != PYROWAVE_SUCCESS) {
            BOOST_LOG(error) << "PyroWave Metal unordered record view failed: " << pyrowave_result_to_string(view_rc);
            return -1;
          }

          const std::size_t total_size = protocol::SEQUENCE_HEADER_BYTES + payload_bytes;
          if ((seq_header[3] & 0x80u) == 0 || (frame_limit && total_size > frame_limit)) {
            out.clear();
            return 1;
          }

          out.clear();
          out.reserve(total_size);
          out.insert(out.end(), seq_header, seq_header + protocol::SEQUENCE_HEADER_BYTES);
          if (payload_bytes != 0) {
            const auto *payload_u8 = static_cast<const uint8_t *>(payload);
            out.insert(out.end(), payload_u8, payload_u8 + payload_bytes);
          }
          critical_bytes = 0;
          return 0;
        }

        if (direct_record) {
          const void *mapped_bs = nullptr;
          const void *mapped_meta = nullptr;
          std::size_t mapped_bs_size = 0;
          std::size_t mapped_meta_size = 0;
          const pyrowave_result map_rc = pyrowave_encoder_get_mapped_raw_bitstream(
            encoder, &mapped_bs, &mapped_bs_size, &mapped_meta, &mapped_meta_size
          );
          if (map_rc != PYROWAVE_SUCCESS) {
            BOOST_LOG(error) << "PyroWave Metal bitstream map failed: " << pyrowave_result_to_string(map_rc);
            return -1;
          }

          const std::size_t full_cap = std::max<std::size_t>(
            mapped_bs_size + protocol::SEQUENCE_HEADER_BYTES,
            target_bytes + protocol::SEQUENCE_HEADER_BYTES
          );
          const std::size_t tight_cap = std::min(full_cap, target_bytes + mapped_meta_size + protocol::SEQUENCE_HEADER_BYTES);
          out.resize(tight_cap);

          pyrowave_packet pkt {};
          std::size_t written_packets = 0;
          pyrowave_result pkt_rc = pyrowave_encoder_packetize(
            encoder, &pkt, boundary, &written_packets, out.data(), out.size()
          );
          if (pkt_rc == PYROWAVE_SUCCESS && written_packets == 0 && tight_cap < full_cap) {
            out.resize(full_cap);
            pkt_rc = pyrowave_encoder_packetize(
              encoder, &pkt, boundary, &written_packets, out.data(), out.size()
            );
          }
          if (pkt_rc != PYROWAVE_SUCCESS || written_packets == 0) {
            out.clear();
            BOOST_LOG(error) << "PyroWave Metal packetize failed: " << pyrowave_result_to_string(pkt_rc);
            return -1;
          }
          if (pkt.offset != 0 || pkt.size < protocol::SEQUENCE_HEADER_BYTES ||
              (out[3] & 0x80u) == 0 || (frame_limit && pkt.size > frame_limit)) {
            out.clear();
            return 1;
          }
          out.resize(pkt.size);
          critical_bytes = 0;
          return 0;
        }

        if (records) {
          const void *mapped_bs = nullptr;
          const void *mapped_meta = nullptr;
          std::size_t mapped_bs_size = 0;
          std::size_t mapped_meta_size = 0;
          const pyrowave_result map_rc = pyrowave_encoder_get_mapped_raw_bitstream(
            encoder, &mapped_bs, &mapped_bs_size, &mapped_meta, &mapped_meta_size
          );
          if (map_rc != PYROWAVE_SUCCESS) {
            BOOST_LOG(error) << "PyroWave Metal bitstream map failed: " << pyrowave_result_to_string(map_rc);
            return -1;
          }

          const auto stats = policy::write_record_frame_from_mapped(
            std::span<const std::uint8_t>(static_cast<const std::uint8_t *>(mapped_bs), mapped_bs_size),
            std::span<const std::uint8_t>(static_cast<const std::uint8_t *>(mapped_meta), mapped_meta_size),
            std::uint32_t(params.width),
            std::uint32_t(params.height),
            params.yuv444,
            shard_payload,
            out,
            frame_limit
          );
          if (!stats) {
            out.clear();
            return 1;
          }
          critical_bytes = params.direct_usb ? 0 : stats->critical_bytes;
          if (!params.direct_usb && params.critical_fec && shard_payload > 0 && stats->critical_bytes > 0) {
            const std::size_t actual_crit = (protocol::FRAME_HEADER_BYTES + stats->critical_bytes + shard_payload - 1) / shard_payload;
            const std::size_t target_cap = std::max<std::size_t>(actual_crit + 4, 8);
            if (target_cap > observed_critical_shards_cap) {
              observed_critical_shards_cap = target_cap;
              critical_decay_counter = 0;
              budget.set_critical_shards_cap(observed_critical_shards_cap);
            } else if (observed_critical_shards_cap > target_cap) {
              if (++critical_decay_counter >= 60) {
                --observed_critical_shards_cap;
                critical_decay_counter = 0;
                budget.set_critical_shards_cap(observed_critical_shards_cap);
              }
            } else {
              critical_decay_counter = 0;
            }
          }
          return 0;
        }

        std::size_t packet_count = 0;
        const pyrowave_result count_rc = pyrowave_encoder_compute_num_packets(encoder, boundary, &packet_count);
        if (count_rc != PYROWAVE_SUCCESS || packet_count == 0) {
          BOOST_LOG(error) << "PyroWave Metal compute_num_packets failed: " << pyrowave_result_to_string(count_rc);
          return -1;
        }

        const void *mapped_bs = nullptr;
        const void *mapped_meta = nullptr;
        std::size_t mapped_bs_size = 0;
        std::size_t mapped_meta_size = 0;
        const pyrowave_result map_rc = pyrowave_encoder_get_mapped_raw_bitstream(
          encoder, &mapped_bs, &mapped_bs_size, &mapped_meta, &mapped_meta_size
        );
        if (map_rc != PYROWAVE_SUCCESS) {
          BOOST_LOG(error) << "PyroWave Metal bitstream map failed: " << pyrowave_result_to_string(map_rc);
          return -1;
        }

        const std::size_t capacity = std::max<std::size_t>(mapped_bs_size + protocol::SEQUENCE_HEADER_BYTES, target_bytes + protocol::SEQUENCE_HEADER_BYTES);
        if (bitstream_buf.size() < capacity) {
          bitstream_buf.resize(capacity);
        }
        packets_buf.resize(packet_count);

        std::size_t written_packets = 0;
        const pyrowave_result pkt_rc = pyrowave_encoder_packetize(
          encoder, packets_buf.data(), boundary, &written_packets, bitstream_buf.data(), bitstream_buf.size()
        );
        if (pkt_rc != PYROWAVE_SUCCESS || written_packets == 0) {
          BOOST_LOG(error) << "PyroWave Metal packetize failed: " << pyrowave_result_to_string(pkt_rc);
          return -1;
        }

        policy::write_length_prefixed_frame(
          std::span<const policy::packet_t>(reinterpret_cast<const policy::packet_t *>(packets_buf.data()), written_packets),
          bitstream_buf.data(),
          out
        );
        if (frame_limit && out.size() > frame_limit) {
          out.clear();
          return 1;
        }

        return 0;
      }

      int encode_zero_copy(
        platf::img_t &img,
        std::vector<std::uint8_t> &scratch,
        encoded_frame_t &out,
        std::size_t &critical_bytes
      ) override {
        out = {};
        scratch.clear();
        critical_bytes = 0;

        if (!(params.direct_usb && shard_payload == 0)) {
          return encode(img, scratch, critical_bytes);
        }

        std::size_t target_bytes = 0;
        const int submit_rc = submit_gpu_encode(img, target_bytes);
        if (submit_rc != 0) {
          return submit_rc;
        }

        const void *frame_data = nullptr;
        std::size_t frame_size = 0;
        void *raw_owner = nullptr;
        pyrowave_buffer_release_cb release_cb = nullptr;
        const pyrowave_result acq_rc = pyrowave_encoder_acquire_unordered_record_frame(
          encoder, &frame_data, &frame_size, &raw_owner, &release_cb
        );
        std::shared_ptr<const void> owner;
        if (raw_owner && release_cb) {
          owner = std::shared_ptr<const void>(raw_owner, [release_cb](const void *p) {
            release_cb(const_cast<void *>(p));
          });
        }
        if (acq_rc != PYROWAVE_SUCCESS || !owner) {
          BOOST_LOG(error) << "PyroWave Metal zero-copy acquire failed: " << pyrowave_result_to_string(acq_rc);
          return -1;
        }

        const auto *bytes = static_cast<const std::uint8_t *>(frame_data);
        if (!bytes || frame_size < protocol::SEQUENCE_HEADER_BYTES ||
            (bytes[3] & 0x80u) == 0 || (frame_limit && frame_size > frame_limit)) {
          return 1;
        }

        out.owner = std::move(owner);
        out.data = bytes;
        out.size = frame_size;
        critical_bytes = 0;
        return 0;
      }

    private:
      int submit_gpu_encode(platf::img_t &img, std::size_t &target_bytes_out) {
        auto &av_img = static_cast<platf::av_img_t &>(img);
        const bool has_host_ts = av_img.host_processing_timestamp.has_value();
        const bool is_new_capture = !has_host_ts || !last_host_processing_ts ||
                                    *av_img.host_processing_timestamp != *last_host_processing_ts;

        std::size_t target_bytes = budget.bytes_per_frame();
        if (!params.direct_usb && is_new_capture) {
          // Guard RTP target_bytes when a real capture arrives shortly after a keepalive timeout
          // or when capture cadence remained nominal despite encode completion jitter.
          const bool after_repeat = last_encode_was_repeat;
          const bool nominal_capture_cadence =
            last_real_frame_timestamp &&
            av_img.frame_timestamp &&
            params.framerate > 0 &&
            std::chrono::duration<double>(*av_img.frame_timestamp - *last_real_frame_timestamp).count() >=
              (1.0 / double(params.framerate)) * 0.85;
          if (after_repeat || nominal_capture_cadence) {
            target_bytes = std::max(target_bytes, budget.nominal_bytes_per_frame());
          }
        }
        if (target_bytes == 0) {
          return 1;
        }
        if (params.direct_usb && current_bitrate_kbps > 0 && params.framerate > 0) {
          const std::size_t max_aligned = frame_limit & ~std::size_t(3);
          const std::size_t nominal = std::min(
            std::size_t(double(current_bitrate_kbps) * 125.0 / double(params.framerate)) & ~std::size_t(3),
            max_aligned
          );
          const std::size_t ceiling = std::min(nominal * 2, max_aligned);
          if (nominal >= protocol::SEQUENCE_HEADER_BYTES + protocol::BLOCK_HEADER_BYTES) {
            target_bytes = std::clamp(target_bytes, nominal, std::max(nominal, ceiling));
          }
        }

        if (!av_img.pixel_buffer || !av_img.pixel_buffer->buf) {
          return 1;
        }

        IOSurfaceRef surface = CVPixelBufferGetIOSurface(av_img.pixel_buffer->buf);
        if (!surface) {
          return 1;
        }

        // Skip transitional or non-biplanar frames until capture reconfiguration settles.
        const int expected_chroma_w = params.yuv444 ? params.width : (params.width / 2);
        const int expected_chroma_h = params.yuv444 ? params.height : (params.height / 2);
        if (IOSurfaceGetPlaneCount(surface) != 2 ||
            static_cast<int>(IOSurfaceGetWidthOfPlane(surface, 0)) != params.width ||
            static_cast<int>(IOSurfaceGetHeightOfPlane(surface, 0)) != params.height ||
            static_cast<int>(IOSurfaceGetWidthOfPlane(surface, 1)) != expected_chroma_w ||
            static_cast<int>(IOSurfaceGetHeightOfPlane(surface, 1)) != expected_chroma_h) {
          return 1;
        }

        pyrowave_gpu_input input {};
        input.planes[0] = surface;
        const pyrowave_rate_control rc {target_bytes};
        const pyrowave_result enc_rc = pyrowave_encoder_encode_gpu(encoder, &input, &rc);
        if (enc_rc != PYROWAVE_SUCCESS) {
          BOOST_LOG(error) << "PyroWave Metal encode failed: " << pyrowave_result_to_string(enc_rc);
          return -1;
        }
        if (has_host_ts) {
          last_encode_was_repeat = !is_new_capture;
          if (is_new_capture) {
            last_host_processing_ts = av_img.host_processing_timestamp;
            if (av_img.frame_timestamp) {
              last_real_frame_timestamp = av_img.frame_timestamp;
            }
          }
        }
        target_bytes_out = target_bytes;
        return 0;
      }

      device_ptr_t device;
      pyrowave_encoder encoder = nullptr;
      session_params_t params;
      std::size_t shard_payload = 0;
      std::size_t frame_limit = 0;
      std::size_t observed_critical_shards_cap = 0;
      int critical_decay_counter = 0;
      int current_bitrate_kbps = 0;
      bool last_encode_was_repeat = false;
      std::optional<std::chrono::steady_clock::time_point> last_host_processing_ts;
      std::optional<std::chrono::steady_clock::time_point> last_real_frame_timestamp;
      policy::budget_t budget;
      std::vector<std::uint8_t> bitstream_buf;
      std::vector<pyrowave_packet> packets_buf;
    };
  }  // namespace

  std::unique_ptr<encoder_t> make_encoder(const session_params_t &params, std::shared_ptr<platf::display_t> display) {
    if (!display) {
      return nullptr;
    }
    if (params.width <= 0 || params.height <= 0 ||
        (!params.yuv444 && ((params.width & 1) || (params.height & 1))) ||
        params.width > 16384 || params.height > 16384) {
      BOOST_LOG(error) << "PyroWave Metal: invalid dimensions " << params.width << 'x' << params.height;
      return nullptr;
    }

    const bool ten_bit = params.colorspace.bit_depth == 10;
    const OSType capture_fmt = platf::vt::capture_pixel_format(params.yuv444, ten_bit, params.colorspace.full_range);
    const bool hdr = video::colorspace_is_hdr(params.colorspace);
    const bool rec709_sdr = !hdr && params.colorspace.colorspace == video::colorspace_e::rec709;
    if (!platf::macos::configure_pyrowave_display(*display, params.width, params.height, capture_fmt, hdr, rec709_sdr)) {
      BOOST_LOG(error) << "PyroWave Metal: failed to configure macOS display capture";
      return nullptr;
    }

    std::string detail;
    auto device = acquire_device(&detail);
    if (!device) {
      BOOST_LOG(error) << "PyroWave Metal unavailable: " << detail;
      return nullptr;
    }

    pyrowave_encoder_create_info enc_info {};
    enc_info.device = device.get();
    enc_info.width = params.width;
    enc_info.height = params.height;
    enc_info.chroma = params.yuv444 ? PYROWAVE_CHROMA_SUBSAMPLING_444 : PYROWAVE_CHROMA_SUBSAMPLING_420;

    pyrowave_encoder raw_enc = nullptr;
    const pyrowave_result rc = pyrowave_encoder_create(&enc_info, &raw_enc);
    if (rc != PYROWAVE_SUCCESS || !raw_enc) {
      BOOST_LOG(error) << "pyrowave_encoder_create failed: " << pyrowave_result_to_string(rc);
      return nullptr;
    }

    const std::size_t max_bytes = params.direct_usb ? prores::protocol::MAX_RAW_FRAME_BYTES : bitstream_capacity(params);
    const bool stable_frame_size = !params.direct_usb && params.critical_fec && params.framing == policy::framing_e::records;
    const auto transport = params.direct_usb ? std::nullopt : wire_budget(params);
    if (max_bytes == 0) {
      pyrowave_encoder_destroy(raw_enc);
      return nullptr;
    }

    BOOST_LOG(info) << "PyroWave Metal: " << params.width << 'x' << params.height
                    << '@' << params.framerate << "Hz, bitrate=" << params.bitrate_kbps
                    << "kbps, direct_usb=" << (params.direct_usb ? "true" : "false")
                    << ", yuv444=" << (params.yuv444 ? "true" : "false")
                    << ", ten_bit=" << (ten_bit ? "true" : "false");

    return std::make_unique<metal_encoder_t>(
      std::move(device), raw_enc, params, max_bytes, stable_frame_size, transport
    );
  }

  bool probe(const std::optional<platf::adapter_id_t> &, std::string &detail) {
    return static_cast<bool>(acquire_device(&detail));
  }

  void shutdown() {
    std::lock_guard lg {g_device_mutex};
    g_shared_device.reset();
  }
}  // namespace pyrowave::host

#endif
