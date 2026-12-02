#include "../tests_common.h"

#include "src/pyrowave_policy.h"
#include "src/pyrowave_protocol.h"

#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#import <Metal/Metal.h>

#include <pyrowave_metal.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <memory>
#include <span>
#include <string>
#include <vector>

namespace {
  struct cv_pixel_buffer_guard_t {
    CVPixelBufferRef ref = nullptr;
    ~cv_pixel_buffer_guard_t() {
      if (ref) {
        CVPixelBufferRelease(ref);
      }
    }
  };

  struct pyrowave_device_guard_t {
    pyrowave_device ref = nullptr;
    ~pyrowave_device_guard_t() {
      if (ref) {
        pyrowave_device_destroy(ref);
      }
    }
  };

  struct pyrowave_encoder_guard_t {
    pyrowave_encoder ref = nullptr;
    ~pyrowave_encoder_guard_t() {
      if (ref) {
        pyrowave_encoder_destroy(ref);
      }
    }
  };

  struct pyrowave_decoder_guard_t {
    pyrowave_decoder ref = nullptr;
    ~pyrowave_decoder_guard_t() {
      if (ref) {
        pyrowave_decoder_destroy(ref);
      }
    }
  };

  std::uint32_t read_u32(const std::uint8_t *p) {
    std::uint32_t v = 0;
    std::memcpy(&v, p, sizeof(v));
    return v;
  }

  CVPixelBufferRef create_iosurface_pixel_buffer(int width, int height, OSType fmt) {
    NSDictionary *attrs = @{
      (__bridge NSString *) kCVPixelBufferIOSurfacePropertiesKey: @ {},
    };
    CVPixelBufferRef pb = nullptr;
    const CVReturn rc = CVPixelBufferCreate(
      kCFAllocatorDefault,
      static_cast<size_t>(width),
      static_cast<size_t>(height),
      fmt,
      (__bridge CFDictionaryRef) attrs,
      &pb
    );
    return rc == kCVReturnSuccess ? pb : nullptr;
  }

  id<MTLTexture> make_shared_output_texture(id<MTLDevice> dev, MTLPixelFormat fmt, int width, int height) {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                    width:static_cast<NSUInteger>(width)
                                                                                   height:static_cast<NSUInteger>(height)
                                                                                mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    desc.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
    return [dev newTextureWithDescriptor:desc];
  }

  double compute_psnr_u8(const std::vector<std::uint8_t> &ref, const std::vector<std::uint8_t> &got) {
    if (ref.size() != got.size() || ref.empty()) {
      return 0.0;
    }
    double mse = 0.0;
    for (std::size_t i = 0; i < ref.size(); i++) {
      const double diff = static_cast<double>(ref[i]) - static_cast<double>(got[i]);
      mse += diff * diff;
    }
    mse /= static_cast<double>(ref.size());
    if (mse <= 1e-9) {
      return 99.0;
    }
    return 10.0 * std::log10((255.0 * 255.0) / mse);
  }

  double compute_psnr_10bit(const std::vector<std::uint16_t> &ref10, const std::vector<std::uint16_t> &got_p010) {
    if (ref10.size() != got_p010.size() || ref10.empty()) {
      return 0.0;
    }
    double mse = 0.0;
    for (std::size_t i = 0; i < ref10.size(); i++) {
      const double got10 = std::clamp(static_cast<double>(got_p010[i]) / 64.0, 0.0, 1023.0);
      const double diff = static_cast<double>(ref10[i]) - got10;
      mse += diff * diff;
    }
    mse /= static_cast<double>(ref10.size());
    if (mse <= 1e-9) {
      return 99.0;
    }
    return 10.0 * std::log10((1023.0 * 1023.0) / mse);
  }

  bool push_record_frame_to_decoder(pyrowave_decoder dec, std::span<const std::uint8_t> framed) {
    pyrowave_decoder_clear(dec);
    std::size_t pos = 0;
    while (pos < framed.size()) {
      if (framed.size() - pos < 8) {
        return false;
      }
      const std::uint32_t w0 = read_u32(framed.data() + pos);
      const std::uint32_t w1 = read_u32(framed.data() + pos + 4);
      if (w0 == pyrowave::protocol::PADDING_MAGIC) {
        const std::size_t pad_bytes = pyrowave::protocol::PADDING_RECORD_MIN_BYTES + static_cast<std::size_t>(w1) * 4;
        if (pad_bytes > framed.size() - pos) {
          return false;
        }
        pos += pad_bytes;
        continue;
      }
      const std::size_t rec_bytes = ((w0 >> 31) != 0)
        ? 8
        : static_cast<std::size_t>((w0 >> 16) & 0xfff) * 4;
      if (rec_bytes < 8 || rec_bytes > framed.size() - pos) {
        return false;
      }
      if (pyrowave_decoder_push_packet(dec, framed.data() + pos, rec_bytes) != PYROWAVE_SUCCESS) {
        return false;
      }
      pos += rec_bytes;
    }
    return pyrowave_decoder_decode_is_ready(dec, false);
  }

  std::vector<std::uint8_t> encode_bitstream(pyrowave_encoder enc, CVPixelBufferRef pb, std::size_t target_bytes) {
    IOSurfaceRef surf = CVPixelBufferGetIOSurface(pb);
    EXPECT_NE(surf, nullptr);
    pyrowave_gpu_input input {};
    input.planes[0] = surf;
    const pyrowave_rate_control rc {target_bytes};
    EXPECT_EQ(pyrowave_encoder_encode_gpu(enc, &input, &rc), PYROWAVE_SUCCESS);

    std::size_t num_packets = 0;
    EXPECT_EQ(pyrowave_encoder_compute_num_packets(enc, std::numeric_limits<std::size_t>::max(), &num_packets), PYROWAVE_SUCCESS);
    EXPECT_EQ(num_packets, 1u);

    const void *mapped_bs = nullptr;
    const void *mapped_meta = nullptr;
    std::size_t mapped_bs_size = 0;
    std::size_t mapped_meta_size = 0;
    EXPECT_EQ(pyrowave_encoder_get_mapped_raw_bitstream(enc, &mapped_bs, &mapped_bs_size, &mapped_meta, &mapped_meta_size), PYROWAVE_SUCCESS);

    std::vector<std::uint8_t> bs_buf(std::max<std::size_t>(mapped_bs_size + 64, target_bytes + 64));
    std::vector<pyrowave_packet> packets(num_packets);
    std::size_t out_packets = 0;
    EXPECT_EQ(
      pyrowave_encoder_packetize(enc, packets.data(), std::numeric_limits<std::size_t>::max(), &out_packets, bs_buf.data(), bs_buf.size()),
      PYROWAVE_SUCCESS
    );
    EXPECT_EQ(out_packets, 1u);
    bs_buf.assign(bs_buf.begin() + packets[0].offset, bs_buf.begin() + packets[0].offset + packets[0].size);
    return bs_buf;
  }
}  // namespace

TEST(PyroWaveMacosMetal, EncodeDecodeRoundtrip8BitNV12) {
  @autoreleasepool {
    id<MTLDevice> mtl = MTLCreateSystemDefaultDevice();
    if (!mtl || !pyrowave_device_is_supported((__bridge pyrowave_mtl_device) mtl)) {
      GTEST_SKIP() << "Apple7+ Metal device not available";
    }

    constexpr int width = 256;
    constexpr int height = 128;

    pyrowave_device_guard_t dev;
    pyrowave_device_create_info dev_info {};
    dev_info.mtl_device = (__bridge pyrowave_mtl_device) mtl;
    ASSERT_EQ(pyrowave_device_create(&dev_info, &dev.ref), PYROWAVE_SUCCESS);

    pyrowave_encoder_guard_t enc;
    pyrowave_encoder_create_info enc_info {dev.ref, width, height, PYROWAVE_CHROMA_SUBSAMPLING_420};
    ASSERT_EQ(pyrowave_encoder_create(&enc_info, &enc.ref), PYROWAVE_SUCCESS);

    pyrowave_decoder_guard_t dec;
    pyrowave_decoder_create_info dec_info {dev.ref, width, height, PYROWAVE_CHROMA_SUBSAMPLING_420};
    ASSERT_EQ(pyrowave_decoder_create(&dec_info, &dec.ref), PYROWAVE_SUCCESS);

    cv_pixel_buffer_guard_t pb {create_iosurface_pixel_buffer(width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)};
    ASSERT_NE(pb.ref, nullptr);

    std::vector<std::uint8_t> ref_y(width * height);
    std::vector<std::uint8_t> ref_u((width / 2) * (height / 2));
    std::vector<std::uint8_t> ref_v((width / 2) * (height / 2));

    ASSERT_EQ(CVPixelBufferLockBaseAddress(pb.ref, 0), kCVReturnSuccess);
    auto *y_dst = static_cast<std::uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pb.ref, 0));
    const size_t y_stride = CVPixelBufferGetBytesPerRowOfPlane(pb.ref, 0);
    for (int y = 0; y < height; y++) {
      for (int x = 0; x < width; x++) {
        const std::uint8_t val = static_cast<std::uint8_t>(16 + ((x * 3 + y * 5) % 180) + (((x / 32 + y / 32) & 1) ? 35 : 0));
        y_dst[y * y_stride + x] = val;
        ref_y[y * width + x] = val;
      }
    }
    auto *uv_dst = static_cast<std::uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pb.ref, 1));
    const size_t uv_stride = CVPixelBufferGetBytesPerRowOfPlane(pb.ref, 1);
    for (int y = 0; y < height / 2; y++) {
      for (int x = 0; x < width / 2; x++) {
        const std::uint8_t u = static_cast<std::uint8_t>(48 + ((x * 2 + y * 3) % 140));
        const std::uint8_t v = static_cast<std::uint8_t>(200 - ((x * 3 + y * 2) % 140));
        uv_dst[y * uv_stride + x * 2 + 0] = u;
        uv_dst[y * uv_stride + x * 2 + 1] = v;
        ref_u[y * (width / 2) + x] = u;
        ref_v[y * (width / 2) + x] = v;
      }
    }
    ASSERT_EQ(CVPixelBufferUnlockBaseAddress(pb.ref, 0), kCVReturnSuccess);

    const std::vector<std::uint8_t> bs = encode_bitstream(enc.ref, pb.ref, 24000);
    ASSERT_FALSE(bs.empty());

    id<MTLCommandQueue> queue = [mtl newCommandQueue];
    ASSERT_NE(queue, nil);

    for (const std::size_t shard_payload : {std::size_t {0}, pyrowave::policy::shard_payload_bytes(1392)}) {
      std::vector<std::uint8_t> framed;
      const auto stats = pyrowave::policy::write_record_frame(bs, shard_payload, framed);
      ASSERT_TRUE(stats.has_value());

      const auto info = pyrowave::policy::inspect_record_frame(framed, shard_payload);
      ASSERT_TRUE(info.valid) << info.error;

      ASSERT_TRUE(push_record_frame_to_decoder(dec.ref, framed));

      id<MTLTexture> tex_y = make_shared_output_texture(mtl, MTLPixelFormatR8Unorm, width, height);
      id<MTLTexture> tex_u = make_shared_output_texture(mtl, MTLPixelFormatR8Unorm, width / 2, height / 2);
      id<MTLTexture> tex_v = make_shared_output_texture(mtl, MTLPixelFormatR8Unorm, width / 2, height / 2);
      ASSERT_NE(tex_y, nil);
      ASSERT_NE(tex_u, nil);
      ASSERT_NE(tex_v, nil);

      id<MTLCommandBuffer> cmd = [queue commandBuffer];
      pyrowave_gpu_buffers bufs {
        {(__bridge pyrowave_mtl_texture) tex_y, (__bridge pyrowave_mtl_texture) tex_u, (__bridge pyrowave_mtl_texture) tex_v}
      };
      ASSERT_EQ(pyrowave_decoder_decode_gpu_buffer(dec.ref, (__bridge pyrowave_mtl_command_buffer) cmd, &bufs), PYROWAVE_SUCCESS);
      [cmd commit];
      [cmd waitUntilCompleted];
      ASSERT_NE(cmd.status, MTLCommandBufferStatusError);

      std::vector<std::uint8_t> got_y(width * height);
      std::vector<std::uint8_t> got_u((width / 2) * (height / 2));
      std::vector<std::uint8_t> got_v((width / 2) * (height / 2));
      [tex_y getBytes:got_y.data() bytesPerRow:width fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
      [tex_u getBytes:got_u.data() bytesPerRow:width / 2 fromRegion:MTLRegionMake2D(0, 0, width / 2, height / 2) mipmapLevel:0];
      [tex_v getBytes:got_v.data() bytesPerRow:width / 2 fromRegion:MTLRegionMake2D(0, 0, width / 2, height / 2) mipmapLevel:0];

      EXPECT_GT(compute_psnr_u8(ref_y, got_y), 30.0);
      EXPECT_GT(compute_psnr_u8(ref_u, got_u), 30.0);
      EXPECT_GT(compute_psnr_u8(ref_v, got_v), 30.0);
    }
  }
}

TEST(PyroWaveMacosMetal, EncodeDecodeRoundtrip10BitP010) {
  @autoreleasepool {
    id<MTLDevice> mtl = MTLCreateSystemDefaultDevice();
    if (!mtl || !pyrowave_device_is_supported((__bridge pyrowave_mtl_device) mtl)) {
      GTEST_SKIP() << "Apple7+ Metal device not available";
    }

    constexpr int width = 256;
    constexpr int height = 128;

    pyrowave_device_guard_t dev;
    pyrowave_device_create_info dev_info {};
    dev_info.mtl_device = (__bridge pyrowave_mtl_device) mtl;
    ASSERT_EQ(pyrowave_device_create(&dev_info, &dev.ref), PYROWAVE_SUCCESS);

    pyrowave_encoder_guard_t enc;
    pyrowave_encoder_create_info enc_info {dev.ref, width, height, PYROWAVE_CHROMA_SUBSAMPLING_420};
    ASSERT_EQ(pyrowave_encoder_create(&enc_info, &enc.ref), PYROWAVE_SUCCESS);

    pyrowave_decoder_guard_t dec;
    pyrowave_decoder_create_info dec_info {dev.ref, width, height, PYROWAVE_CHROMA_SUBSAMPLING_420};
    ASSERT_EQ(pyrowave_decoder_create(&dec_info, &dec.ref), PYROWAVE_SUCCESS);

    cv_pixel_buffer_guard_t pb {create_iosurface_pixel_buffer(width, height, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)};
    ASSERT_NE(pb.ref, nullptr);

    std::vector<std::uint16_t> ref_y(width * height);
    std::vector<std::uint16_t> ref_u((width / 2) * (height / 2));
    std::vector<std::uint16_t> ref_v((width / 2) * (height / 2));

    ASSERT_EQ(CVPixelBufferLockBaseAddress(pb.ref, 0), kCVReturnSuccess);
    auto *y_dst = static_cast<std::uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pb.ref, 0));
    const size_t y_stride = CVPixelBufferGetBytesPerRowOfPlane(pb.ref, 0);
    for (int y = 0; y < height; y++) {
      auto *row = reinterpret_cast<std::uint16_t *>(y_dst + y * y_stride);
      for (int x = 0; x < width; x++) {
        const std::uint16_t val10 = static_cast<std::uint16_t>(64 + ((x * 7 + y * 11) % 720) + (((x / 32 + y / 32) & 1) ? 140 : 0));
        row[x] = static_cast<std::uint16_t>(val10 << 6);
        ref_y[y * width + x] = val10;
      }
    }
    auto *uv_dst = static_cast<std::uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pb.ref, 1));
    const size_t uv_stride = CVPixelBufferGetBytesPerRowOfPlane(pb.ref, 1);
    for (int y = 0; y < height / 2; y++) {
      auto *row = reinterpret_cast<std::uint16_t *>(uv_dst + y * uv_stride);
      for (int x = 0; x < width / 2; x++) {
        const std::uint16_t u10 = static_cast<std::uint16_t>(160 + ((x * 5 + y * 7) % 640));
        const std::uint16_t v10 = static_cast<std::uint16_t>(800 - ((x * 7 + y * 5) % 640));
        row[x * 2 + 0] = static_cast<std::uint16_t>(u10 << 6);
        row[x * 2 + 1] = static_cast<std::uint16_t>(v10 << 6);
        ref_u[y * (width / 2) + x] = u10;
        ref_v[y * (width / 2) + x] = v10;
      }
    }
    ASSERT_EQ(CVPixelBufferUnlockBaseAddress(pb.ref, 0), kCVReturnSuccess);

    const std::vector<std::uint8_t> bs = encode_bitstream(enc.ref, pb.ref, 32000);
    ASSERT_FALSE(bs.empty());

    std::vector<std::uint8_t> framed;
    ASSERT_TRUE(pyrowave::policy::write_record_frame(bs, 0, framed).has_value());
    const auto info = pyrowave::policy::inspect_record_frame(framed, 0);
    ASSERT_TRUE(info.valid) << info.error;

    ASSERT_TRUE(push_record_frame_to_decoder(dec.ref, framed));

    id<MTLCommandQueue> queue = [mtl newCommandQueue];
    id<MTLTexture> tex_y = make_shared_output_texture(mtl, MTLPixelFormatR16Unorm, width, height);
    id<MTLTexture> tex_u = make_shared_output_texture(mtl, MTLPixelFormatR16Unorm, width / 2, height / 2);
    id<MTLTexture> tex_v = make_shared_output_texture(mtl, MTLPixelFormatR16Unorm, width / 2, height / 2);
    ASSERT_NE(tex_y, nil);
    ASSERT_NE(tex_u, nil);
    ASSERT_NE(tex_v, nil);

    id<MTLCommandBuffer> cmd = [queue commandBuffer];
    pyrowave_gpu_buffers bufs {
      {(__bridge pyrowave_mtl_texture) tex_y, (__bridge pyrowave_mtl_texture) tex_u, (__bridge pyrowave_mtl_texture) tex_v}
    };
    ASSERT_EQ(pyrowave_decoder_decode_gpu_buffer(dec.ref, (__bridge pyrowave_mtl_command_buffer) cmd, &bufs), PYROWAVE_SUCCESS);
    [cmd commit];
    [cmd waitUntilCompleted];
    ASSERT_NE(cmd.status, MTLCommandBufferStatusError);

    std::vector<std::uint16_t> got_y(width * height);
    std::vector<std::uint16_t> got_u((width / 2) * (height / 2));
    std::vector<std::uint16_t> got_v((width / 2) * (height / 2));
    [tex_y getBytes:got_y.data() bytesPerRow:width * sizeof(std::uint16_t) fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
    [tex_u getBytes:got_u.data() bytesPerRow:(width / 2) * sizeof(std::uint16_t) fromRegion:MTLRegionMake2D(0, 0, width / 2, height / 2) mipmapLevel:0];
    [tex_v getBytes:got_v.data() bytesPerRow:(width / 2) * sizeof(std::uint16_t) fromRegion:MTLRegionMake2D(0, 0, width / 2, height / 2) mipmapLevel:0];

    EXPECT_GT(compute_psnr_10bit(ref_y, got_y), 30.0);
    EXPECT_GT(compute_psnr_10bit(ref_u, got_u), 30.0);
    EXPECT_GT(compute_psnr_10bit(ref_v, got_v), 30.0);
  }
}

TEST(PyroWaveMacosMetal, EncodeDecodeRoundtrip10Bit444XF44) {
  @autoreleasepool {
    id<MTLDevice> mtl = MTLCreateSystemDefaultDevice();
    if (!mtl || !pyrowave_device_is_supported((__bridge pyrowave_mtl_device) mtl)) {
      GTEST_SKIP() << "Apple7+ Metal device not available";
    }

    constexpr int width = 256;
    constexpr int height = 128;

    pyrowave_device_guard_t dev;
    pyrowave_device_create_info dev_info {};
    dev_info.mtl_device = (__bridge pyrowave_mtl_device) mtl;
    ASSERT_EQ(pyrowave_device_create(&dev_info, &dev.ref), PYROWAVE_SUCCESS);

    pyrowave_encoder_guard_t enc;
    pyrowave_encoder_create_info enc_info {dev.ref, width, height, PYROWAVE_CHROMA_SUBSAMPLING_444};
    ASSERT_EQ(pyrowave_encoder_create(&enc_info, &enc.ref), PYROWAVE_SUCCESS);

    pyrowave_decoder_guard_t dec;
    pyrowave_decoder_create_info dec_info {dev.ref, width, height, PYROWAVE_CHROMA_SUBSAMPLING_444};
    ASSERT_EQ(pyrowave_decoder_create(&dec_info, &dec.ref), PYROWAVE_SUCCESS);

    cv_pixel_buffer_guard_t pb {create_iosurface_pixel_buffer(width, height, kCVPixelFormatType_444YpCbCr10BiPlanarFullRange)};
    ASSERT_NE(pb.ref, nullptr);

    std::vector<std::uint16_t> ref_y(width * height);
    std::vector<std::uint16_t> ref_u(width * height);
    std::vector<std::uint16_t> ref_v(width * height);
    std::vector<std::uint8_t> ref_y8(width * height);
    std::vector<std::uint8_t> ref_u8(width * height);
    std::vector<std::uint8_t> ref_v8(width * height);

    auto to_u8 = [](std::uint16_t v10) -> std::uint8_t {
      return static_cast<std::uint8_t>(std::lround(static_cast<double>(v10) * 255.0 / 1023.0));
    };

    ASSERT_EQ(CVPixelBufferLockBaseAddress(pb.ref, 0), kCVReturnSuccess);
    auto *y_dst = static_cast<std::uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pb.ref, 0));
    const size_t y_stride = CVPixelBufferGetBytesPerRowOfPlane(pb.ref, 0);
    for (int y = 0; y < height; y++) {
      auto *row = reinterpret_cast<std::uint16_t *>(y_dst + y * y_stride);
      for (int x = 0; x < width; x++) {
        const std::uint16_t val10 = static_cast<std::uint16_t>(64 + ((x * 7 + y * 11) % 720) + (((x / 16 + y / 16) & 1) ? 140 : 0));
        row[x] = static_cast<std::uint16_t>(val10 << 6);
        ref_y[y * width + x] = val10;
        ref_y8[y * width + x] = to_u8(val10);
      }
    }
    auto *uv_dst = static_cast<std::uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pb.ref, 1));
    const size_t uv_stride = CVPixelBufferGetBytesPerRowOfPlane(pb.ref, 1);
    for (int y = 0; y < height; y++) {
      auto *row = reinterpret_cast<std::uint16_t *>(uv_dst + y * uv_stride);
      for (int x = 0; x < width; x++) {
        const std::uint16_t u10 = static_cast<std::uint16_t>(160 + ((x * 5 + y * 7) % 640));
        const std::uint16_t v10 = static_cast<std::uint16_t>(800 - ((x * 7 + y * 5) % 640));
        row[x * 2 + 0] = static_cast<std::uint16_t>(u10 << 6);
        row[x * 2 + 1] = static_cast<std::uint16_t>(v10 << 6);
        ref_u[y * width + x] = u10;
        ref_v[y * width + x] = v10;
        ref_u8[y * width + x] = to_u8(u10);
        ref_v8[y * width + x] = to_u8(v10);
      }
    }
    ASSERT_EQ(CVPixelBufferUnlockBaseAddress(pb.ref, 0), kCVReturnSuccess);

    const std::vector<std::uint8_t> bs = encode_bitstream(enc.ref, pb.ref, 64000);
    ASSERT_FALSE(bs.empty());

    std::vector<std::uint8_t> framed;
    ASSERT_TRUE(pyrowave::policy::write_record_frame(bs, 0, framed).has_value());
    const auto info = pyrowave::policy::inspect_record_frame(framed, 0);
    ASSERT_TRUE(info.valid) << info.error;
    EXPECT_TRUE(info.chroma444);

    id<MTLCommandQueue> queue = [mtl newCommandQueue];
    ASSERT_NE(queue, nil);

    // 1. 10-bit 4:4:4 HDR decode path (R16Unorm)
    ASSERT_TRUE(push_record_frame_to_decoder(dec.ref, framed));
    id<MTLTexture> tex16_y = make_shared_output_texture(mtl, MTLPixelFormatR16Unorm, width, height);
    id<MTLTexture> tex16_u = make_shared_output_texture(mtl, MTLPixelFormatR16Unorm, width, height);
    id<MTLTexture> tex16_v = make_shared_output_texture(mtl, MTLPixelFormatR16Unorm, width, height);
    ASSERT_NE(tex16_y, nil);
    ASSERT_NE(tex16_u, nil);
    ASSERT_NE(tex16_v, nil);

    id<MTLCommandBuffer> cmd16 = [queue commandBuffer];
    pyrowave_gpu_buffers bufs16 {
      {(__bridge pyrowave_mtl_texture) tex16_y, (__bridge pyrowave_mtl_texture) tex16_u, (__bridge pyrowave_mtl_texture) tex16_v}
    };
    ASSERT_EQ(pyrowave_decoder_decode_gpu_buffer(dec.ref, (__bridge pyrowave_mtl_command_buffer) cmd16, &bufs16), PYROWAVE_SUCCESS);
    [cmd16 commit];
    [cmd16 waitUntilCompleted];
    ASSERT_NE(cmd16.status, MTLCommandBufferStatusError);

    std::vector<std::uint16_t> got_y16(width * height);
    std::vector<std::uint16_t> got_u16(width * height);
    std::vector<std::uint16_t> got_v16(width * height);
    [tex16_y getBytes:got_y16.data() bytesPerRow:width * sizeof(std::uint16_t) fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
    [tex16_u getBytes:got_u16.data() bytesPerRow:width * sizeof(std::uint16_t) fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
    [tex16_v getBytes:got_v16.data() bytesPerRow:width * sizeof(std::uint16_t) fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];

    EXPECT_GT(compute_psnr_10bit(ref_y, got_y16), 30.0);
    EXPECT_GT(compute_psnr_10bit(ref_u, got_u16), 30.0);
    EXPECT_GT(compute_psnr_10bit(ref_v, got_v16), 30.0);

    // 2. 8-bit 4:4:4 SDR decode path (R8Unorm)
    ASSERT_TRUE(push_record_frame_to_decoder(dec.ref, framed));
    id<MTLTexture> tex8_y = make_shared_output_texture(mtl, MTLPixelFormatR8Unorm, width, height);
    id<MTLTexture> tex8_u = make_shared_output_texture(mtl, MTLPixelFormatR8Unorm, width, height);
    id<MTLTexture> tex8_v = make_shared_output_texture(mtl, MTLPixelFormatR8Unorm, width, height);
    ASSERT_NE(tex8_y, nil);
    ASSERT_NE(tex8_u, nil);
    ASSERT_NE(tex8_v, nil);

    id<MTLCommandBuffer> cmd8 = [queue commandBuffer];
    pyrowave_gpu_buffers bufs8 {
      {(__bridge pyrowave_mtl_texture) tex8_y, (__bridge pyrowave_mtl_texture) tex8_u, (__bridge pyrowave_mtl_texture) tex8_v}
    };
    ASSERT_EQ(pyrowave_decoder_decode_gpu_buffer(dec.ref, (__bridge pyrowave_mtl_command_buffer) cmd8, &bufs8), PYROWAVE_SUCCESS);
    [cmd8 commit];
    [cmd8 waitUntilCompleted];
    ASSERT_NE(cmd8.status, MTLCommandBufferStatusError);

    std::vector<std::uint8_t> got_y8(width * height);
    std::vector<std::uint8_t> got_u8(width * height);
    std::vector<std::uint8_t> got_v8(width * height);
    [tex8_y getBytes:got_y8.data() bytesPerRow:width fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
    [tex8_u getBytes:got_u8.data() bytesPerRow:width fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
    [tex8_v getBytes:got_v8.data() bytesPerRow:width fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];

    EXPECT_GT(compute_psnr_u8(ref_y8, got_y8), 30.0);
    EXPECT_GT(compute_psnr_u8(ref_u8, got_u8), 30.0);
    EXPECT_GT(compute_psnr_u8(ref_v8, got_v8), 30.0);
  }
}

TEST(PyroWaveMacosMetal, CachedIOSurfaceReflectsInPlaceUpdatesAndEvictsLRU) {
  @autoreleasepool {
    id<MTLDevice> mtl = MTLCreateSystemDefaultDevice();
    if (!mtl || !pyrowave_device_is_supported((__bridge pyrowave_mtl_device) mtl)) {
      GTEST_SKIP() << "Apple7+ Metal device not available";
    }

    constexpr int width = 256;
    constexpr int height = 128;

    pyrowave_device_guard_t dev;
    pyrowave_device_create_info dev_info {};
    dev_info.mtl_device = (__bridge pyrowave_mtl_device) mtl;
    ASSERT_EQ(pyrowave_device_create(&dev_info, &dev.ref), PYROWAVE_SUCCESS);

    pyrowave_encoder_guard_t enc;
    pyrowave_encoder_create_info enc_info {dev.ref, width, height, PYROWAVE_CHROMA_SUBSAMPLING_444};
    ASSERT_EQ(pyrowave_encoder_create(&enc_info, &enc.ref), PYROWAVE_SUCCESS);

    pyrowave_decoder_guard_t dec;
    pyrowave_decoder_create_info dec_info {dev.ref, width, height, PYROWAVE_CHROMA_SUBSAMPLING_444};
    ASSERT_EQ(pyrowave_decoder_create(&dec_info, &dec.ref), PYROWAVE_SUCCESS);

    id<MTLCommandQueue> queue = [mtl newCommandQueue];
    ASSERT_NE(queue, nil);

    id<MTLTexture> tex_y = make_shared_output_texture(mtl, MTLPixelFormatR16Unorm, width, height);
    id<MTLTexture> tex_u = make_shared_output_texture(mtl, MTLPixelFormatR16Unorm, width, height);
    id<MTLTexture> tex_v = make_shared_output_texture(mtl, MTLPixelFormatR16Unorm, width, height);
    ASSERT_NE(tex_y, nil);
    ASSERT_NE(tex_u, nil);
    ASSERT_NE(tex_v, nil);

    auto fill_pattern = [&](CVPixelBufferRef pb, bool bright, std::vector<std::uint16_t> &ref_y,
                            std::vector<std::uint16_t> &ref_u, std::vector<std::uint16_t> &ref_v) {
      ref_y.resize(width * height);
      ref_u.resize(width * height);
      ref_v.resize(width * height);
      ASSERT_EQ(CVPixelBufferLockBaseAddress(pb, 0), kCVReturnSuccess);
      auto *y_dst = static_cast<std::uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pb, 0));
      const size_t y_stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
      auto *uv_dst = static_cast<std::uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pb, 1));
      const size_t uv_stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
      for (int y = 0; y < height; y++) {
        auto *y_row = reinterpret_cast<std::uint16_t *>(y_dst + y * y_stride);
        auto *uv_row = reinterpret_cast<std::uint16_t *>(uv_dst + y * uv_stride);
        for (int x = 0; x < width; x++) {
          const std::uint16_t y10 = static_cast<std::uint16_t>(
            (bright ? 700 : 120) + ((x * 3 + y * 5) % 201)
          );
          const std::uint16_t u10 = static_cast<std::uint16_t>(
            (bright ? 600 : 150) + ((x * 5 + y * 3) % 251)
          );
          const std::uint16_t v10 = static_cast<std::uint16_t>(
            (bright ? 850 : 400) - ((x * 7 + y * 5) % 251)
          );
          y_row[x] = static_cast<std::uint16_t>(y10 << 6);
          uv_row[x * 2 + 0] = static_cast<std::uint16_t>(u10 << 6);
          uv_row[x * 2 + 1] = static_cast<std::uint16_t>(v10 << 6);
          ref_y[y * width + x] = y10;
          ref_u[y * width + x] = u10;
          ref_v[y * width + x] = v10;
        }
      }
      ASSERT_EQ(CVPixelBufferUnlockBaseAddress(pb, 0), kCVReturnSuccess);
    };

    auto decode_pb = [&](CVPixelBufferRef pb, std::vector<std::uint16_t> &got_y,
                         std::vector<std::uint16_t> &got_u, std::vector<std::uint16_t> &got_v) {
      const std::vector<std::uint8_t> bs = encode_bitstream(enc.ref, pb, 64000);
      ASSERT_FALSE(bs.empty());
      std::vector<std::uint8_t> framed;
      ASSERT_TRUE(pyrowave::policy::write_record_frame(bs, 0, framed).has_value());
      ASSERT_TRUE(push_record_frame_to_decoder(dec.ref, framed));

      id<MTLCommandBuffer> cmd = [queue commandBuffer];
      pyrowave_gpu_buffers bufs {
        {(__bridge pyrowave_mtl_texture) tex_y, (__bridge pyrowave_mtl_texture) tex_u, (__bridge pyrowave_mtl_texture) tex_v}
      };
      ASSERT_EQ(pyrowave_decoder_decode_gpu_buffer(dec.ref, (__bridge pyrowave_mtl_command_buffer) cmd, &bufs), PYROWAVE_SUCCESS);
      [cmd commit];
      [cmd waitUntilCompleted];
      ASSERT_NE(cmd.status, MTLCommandBufferStatusError);

      got_y.resize(width * height);
      got_u.resize(width * height);
      got_v.resize(width * height);
      [tex_y getBytes:got_y.data() bytesPerRow:width * sizeof(std::uint16_t) fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
      [tex_u getBytes:got_u.data() bytesPerRow:width * sizeof(std::uint16_t) fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
      [tex_v getBytes:got_v.data() bytesPerRow:width * sizeof(std::uint16_t) fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
    };

    cv_pixel_buffer_guard_t pb {create_iosurface_pixel_buffer(width, height, kCVPixelFormatType_444YpCbCr10BiPlanarFullRange)};
    ASSERT_NE(pb.ref, nullptr);

    // 1. Encode Pattern A (populates cache entry).
    std::vector<std::uint16_t> ref_a_y, ref_a_u, ref_a_v;
    std::vector<std::uint16_t> got_y, got_u, got_v;
    fill_pattern(pb.ref, true, ref_a_y, ref_a_u, ref_a_v);
    decode_pb(pb.ref, got_y, got_u, got_v);
    EXPECT_GT(compute_psnr_10bit(ref_a_y, got_y), 30.0);
    EXPECT_GT(compute_psnr_10bit(ref_a_u, got_u), 30.0);
    EXPECT_GT(compute_psnr_10bit(ref_a_v, got_v), 30.0);

    // 2. Overwrite exact same IOSurface in-place with Pattern B (cache hit must see new pixels).
    std::vector<std::uint16_t> ref_b_y, ref_b_u, ref_b_v;
    fill_pattern(pb.ref, false, ref_b_y, ref_b_u, ref_b_v);
    decode_pb(pb.ref, got_y, got_u, got_v);
    EXPECT_GT(compute_psnr_10bit(ref_b_y, got_y), 30.0);
    EXPECT_GT(compute_psnr_10bit(ref_b_u, got_u), 30.0);
    EXPECT_GT(compute_psnr_10bit(ref_b_v, got_v), 30.0);
    EXPECT_LT(compute_psnr_10bit(ref_a_y, got_y), 15.0);

    // 3. Evict LRU cache entry by cycling 36 distinct IOSurfaces (> 32-slot cache), then re-encode pb.
    for (int i = 0; i < 36; i++) {
      cv_pixel_buffer_guard_t extra {create_iosurface_pixel_buffer(width, height, kCVPixelFormatType_444YpCbCr10BiPlanarFullRange)};
      ASSERT_NE(extra.ref, nullptr);
      ASSERT_EQ(CVPixelBufferLockBaseAddress(extra.ref, 0), kCVReturnSuccess);
      ASSERT_EQ(CVPixelBufferUnlockBaseAddress(extra.ref, 0), kCVReturnSuccess);
      IOSurfaceRef surf = CVPixelBufferGetIOSurface(extra.ref);
      ASSERT_NE(surf, nullptr);
      pyrowave_gpu_input input {};
      input.planes[0] = surf;
      const pyrowave_rate_control rc {16000};
      ASSERT_EQ(pyrowave_encoder_encode_gpu(enc.ref, &input, &rc), PYROWAVE_SUCCESS);
    }

    decode_pb(pb.ref, got_y, got_u, got_v);
    EXPECT_GT(compute_psnr_10bit(ref_b_y, got_y), 30.0);
    EXPECT_GT(compute_psnr_10bit(ref_b_u, got_u), 30.0);
    EXPECT_GT(compute_psnr_10bit(ref_b_v, got_v), 30.0);
  }
}

TEST(PyroWaveMacosMetal, RdoGenerationTaggingAndBlankFrameRoundtrip) {
  @autoreleasepool {
    id<MTLDevice> mtl = MTLCreateSystemDefaultDevice();
    if (!mtl || !pyrowave_device_is_supported((__bridge pyrowave_mtl_device) mtl)) {
      GTEST_SKIP() << "Apple7+ Metal device not available";
    }

    constexpr int width = 256;
    constexpr int height = 128;

    pyrowave_device_guard_t dev;
    pyrowave_device_create_info dev_info {};
    dev_info.mtl_device = (__bridge pyrowave_mtl_device) mtl;
    ASSERT_EQ(pyrowave_device_create(&dev_info, &dev.ref), PYROWAVE_SUCCESS);

    pyrowave_encoder_guard_t enc;
    pyrowave_encoder_create_info enc_info {dev.ref, width, height, PYROWAVE_CHROMA_SUBSAMPLING_444};
    ASSERT_EQ(pyrowave_encoder_create(&enc_info, &enc.ref), PYROWAVE_SUCCESS);

    pyrowave_decoder_guard_t dec;
    pyrowave_decoder_create_info dec_info {dev.ref, width, height, PYROWAVE_CHROMA_SUBSAMPLING_444};
    ASSERT_EQ(pyrowave_decoder_create(&dec_info, &dec.ref), PYROWAVE_SUCCESS);

    id<MTLCommandQueue> queue = [mtl newCommandQueue];
    ASSERT_NE(queue, nil);

    id<MTLTexture> tex_y = make_shared_output_texture(mtl, MTLPixelFormatR16Unorm, width, height);
    id<MTLTexture> tex_u = make_shared_output_texture(mtl, MTLPixelFormatR16Unorm, width, height);
    id<MTLTexture> tex_v = make_shared_output_texture(mtl, MTLPixelFormatR16Unorm, width, height);
    ASSERT_NE(tex_y, nil);
    ASSERT_NE(tex_u, nil);
    ASSERT_NE(tex_v, nil);

    cv_pixel_buffer_guard_t pb {create_iosurface_pixel_buffer(width, height, kCVPixelFormatType_444YpCbCr10BiPlanarFullRange)};
    ASSERT_NE(pb.ref, nullptr);

    enum class FrameKind { Dense, Blank, ContrastGradient };
    auto fill_frame = [&](FrameKind kind, std::vector<std::uint16_t> &ref_y,
                          std::vector<std::uint16_t> &ref_u, std::vector<std::uint16_t> &ref_v) {
      ref_y.resize(width * height);
      ref_u.resize(width * height);
      ref_v.resize(width * height);
      ASSERT_EQ(CVPixelBufferLockBaseAddress(pb.ref, 0), kCVReturnSuccess);
      auto *y_dst = static_cast<std::uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pb.ref, 0));
      const size_t y_stride = CVPixelBufferGetBytesPerRowOfPlane(pb.ref, 0);
      auto *uv_dst = static_cast<std::uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pb.ref, 1));
      const size_t uv_stride = CVPixelBufferGetBytesPerRowOfPlane(pb.ref, 1);

      std::uint32_t rng = 0x2468ACE1u;
      for (int y = 0; y < height; y++) {
        auto *y_row = reinterpret_cast<std::uint16_t *>(y_dst + y * y_stride);
        auto *uv_row = reinterpret_cast<std::uint16_t *>(uv_dst + y * uv_stride);
        for (int x = 0; x < width; x++) {
          std::uint16_t y10 = 512;
          std::uint16_t u10 = 512;
          std::uint16_t v10 = 512;
          if (kind == FrameKind::Dense) {
            rng ^= rng << 13;
            rng ^= rng >> 17;
            rng ^= rng << 5;
            y10 = static_cast<std::uint16_t>(128 + (rng & 0x2FFu));
            u10 = static_cast<std::uint16_t>(192 + ((rng >> 10) & 0x27Fu));
            v10 = static_cast<std::uint16_t>(832 - ((rng >> 20) & 0x27Fu));
          } else if (kind == FrameKind::ContrastGradient) {
            y10 = static_cast<std::uint16_t>(700 - ((x * 5 + y * 3) % 300));
            u10 = static_cast<std::uint16_t>(220 + ((x * 3 + y * 7) % 350));
            v10 = static_cast<std::uint16_t>(880 - ((x * 7 + y * 5) % 350));
          }
          y_row[x] = static_cast<std::uint16_t>(y10 << 6);
          uv_row[x * 2 + 0] = static_cast<std::uint16_t>(u10 << 6);
          uv_row[x * 2 + 1] = static_cast<std::uint16_t>(v10 << 6);
          ref_y[y * width + x] = y10;
          ref_u[y * width + x] = u10;
          ref_v[y * width + x] = v10;
        }
      }
      ASSERT_EQ(CVPixelBufferUnlockBaseAddress(pb.ref, 0), kCVReturnSuccess);
    };

    const struct {
      FrameKind kind;
      std::size_t budget;
      double min_psnr;
    } sequence[] = {
      {FrameKind::Dense, 8000, 12.0},
      {FrameKind::Blank, 64000, 45.0},
      {FrameKind::ContrastGradient, 12000, 30.0},
      {FrameKind::Dense, 8000, 12.0},
      {FrameKind::Blank, 64000, 45.0},
    };

    std::vector<std::uint16_t> first_dense_y, first_dense_u, first_dense_v;
    for (const auto &step : sequence) {
      std::vector<std::uint16_t> ref_y, ref_u, ref_v;
      fill_frame(step.kind, ref_y, ref_u, ref_v);

      const std::vector<std::uint8_t> bs = encode_bitstream(enc.ref, pb.ref, step.budget);
      ASSERT_FALSE(bs.empty());
      if (step.kind == FrameKind::Blank) {
        EXPECT_LE(bs.size(), 64u);
      }

      std::vector<std::uint8_t> framed;
      ASSERT_TRUE(pyrowave::policy::write_record_frame(bs, 0, framed).has_value());
      ASSERT_TRUE(push_record_frame_to_decoder(dec.ref, framed));

      id<MTLCommandBuffer> cmd = [queue commandBuffer];
      pyrowave_gpu_buffers bufs {
        {(__bridge pyrowave_mtl_texture) tex_y, (__bridge pyrowave_mtl_texture) tex_u, (__bridge pyrowave_mtl_texture) tex_v}
      };
      ASSERT_EQ(pyrowave_decoder_decode_gpu_buffer(dec.ref, (__bridge pyrowave_mtl_command_buffer) cmd, &bufs), PYROWAVE_SUCCESS);
      [cmd commit];
      [cmd waitUntilCompleted];
      ASSERT_NE(cmd.status, MTLCommandBufferStatusError);

      std::vector<std::uint16_t> got_y(width * height), got_u(width * height), got_v(width * height);
      [tex_y getBytes:got_y.data() bytesPerRow:width * sizeof(std::uint16_t) fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
      [tex_u getBytes:got_u.data() bytesPerRow:width * sizeof(std::uint16_t) fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
      [tex_v getBytes:got_v.data() bytesPerRow:width * sizeof(std::uint16_t) fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];

      EXPECT_GT(compute_psnr_10bit(ref_y, got_y), step.min_psnr);
      EXPECT_GT(compute_psnr_10bit(ref_u, got_u), step.min_psnr);
      EXPECT_GT(compute_psnr_10bit(ref_v, got_v), step.min_psnr);

      if (step.kind == FrameKind::Dense) {
        if (first_dense_y.empty()) {
          first_dense_y = got_y;
          first_dense_u = got_u;
          first_dense_v = got_v;
        } else {
          EXPECT_EQ(got_y, first_dense_y);
          EXPECT_EQ(got_u, first_dense_u);
          EXPECT_EQ(got_v, first_dense_v);
        }
      }
    }
  }
}

TEST(PyroWaveMacosMetal, FusedCbCrAndNonAlignedBorderDwtRoundtrip) {
  @autoreleasepool {
    id<MTLDevice> mtl = MTLCreateSystemDefaultDevice();
    if (!mtl || !pyrowave_device_is_supported((__bridge pyrowave_mtl_device) mtl)) {
      GTEST_SKIP() << "Apple7+ Metal device not available";
    }

    // 300x180 aligns to 320x192, exercising both interior fast-path tiles and border mirror tiles.
    constexpr int width = 300;
    constexpr int height = 180;

    pyrowave_device_guard_t dev;
    pyrowave_device_create_info dev_info {};
    dev_info.mtl_device = (__bridge pyrowave_mtl_device) mtl;
    ASSERT_EQ(pyrowave_device_create(&dev_info, &dev.ref), PYROWAVE_SUCCESS);

    id<MTLCommandQueue> queue = [mtl newCommandQueue];
    ASSERT_NE(queue, nil);

    // 1. 4:4:4 10-bit biplanar ('xf44') -> exercises Level-0 fused dwt_cbcr + non-aligned borders.
    {
      pyrowave_encoder_guard_t enc;
      pyrowave_encoder_create_info enc_info {dev.ref, width, height, PYROWAVE_CHROMA_SUBSAMPLING_444};
      ASSERT_EQ(pyrowave_encoder_create(&enc_info, &enc.ref), PYROWAVE_SUCCESS);

      pyrowave_decoder_guard_t dec;
      pyrowave_decoder_create_info dec_info {dev.ref, width, height, PYROWAVE_CHROMA_SUBSAMPLING_444};
      ASSERT_EQ(pyrowave_decoder_create(&dec_info, &dec.ref), PYROWAVE_SUCCESS);

      cv_pixel_buffer_guard_t pb {create_iosurface_pixel_buffer(width, height, kCVPixelFormatType_444YpCbCr10BiPlanarFullRange)};
      ASSERT_NE(pb.ref, nullptr);

      std::vector<std::uint16_t> ref_y(width * height), ref_u(width * height), ref_v(width * height);
      ASSERT_EQ(CVPixelBufferLockBaseAddress(pb.ref, 0), kCVReturnSuccess);
      auto *y_dst = static_cast<std::uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pb.ref, 0));
      const size_t y_stride = CVPixelBufferGetBytesPerRowOfPlane(pb.ref, 0);
      auto *uv_dst = static_cast<std::uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pb.ref, 1));
      const size_t uv_stride = CVPixelBufferGetBytesPerRowOfPlane(pb.ref, 1);
      for (int y = 0; y < height; y++) {
        auto *y_row = reinterpret_cast<std::uint16_t *>(y_dst + y * y_stride);
        auto *uv_row = reinterpret_cast<std::uint16_t *>(uv_dst + y * uv_stride);
        for (int x = 0; x < width; x++) {
          const std::uint16_t y10 = static_cast<std::uint16_t>(96 + ((x * 3 + y * 5) % 800));
          const std::uint16_t u10 = static_cast<std::uint16_t>(160 + ((x * 5 + y * 2) % 700));
          const std::uint16_t v10 = static_cast<std::uint16_t>(860 - ((x * 2 + y * 7) % 700));
          y_row[x] = static_cast<std::uint16_t>(y10 << 6);
          uv_row[x * 2 + 0] = static_cast<std::uint16_t>(u10 << 6);
          uv_row[x * 2 + 1] = static_cast<std::uint16_t>(v10 << 6);
          ref_y[y * width + x] = y10;
          ref_u[y * width + x] = u10;
          ref_v[y * width + x] = v10;
        }
      }
      ASSERT_EQ(CVPixelBufferUnlockBaseAddress(pb.ref, 0), kCVReturnSuccess);

      const std::vector<std::uint8_t> bs = encode_bitstream(enc.ref, pb.ref, 96000);
      std::vector<std::uint8_t> framed;
      ASSERT_TRUE(pyrowave::policy::write_record_frame(bs, 0, framed).has_value());
      ASSERT_TRUE(push_record_frame_to_decoder(dec.ref, framed));

      id<MTLTexture> tex_y = make_shared_output_texture(mtl, MTLPixelFormatR16Unorm, width, height);
      id<MTLTexture> tex_u = make_shared_output_texture(mtl, MTLPixelFormatR16Unorm, width, height);
      id<MTLTexture> tex_v = make_shared_output_texture(mtl, MTLPixelFormatR16Unorm, width, height);
      ASSERT_NE(tex_y, nil);
      ASSERT_NE(tex_u, nil);
      ASSERT_NE(tex_v, nil);

      id<MTLCommandBuffer> cmd = [queue commandBuffer];
      pyrowave_gpu_buffers bufs {{(__bridge pyrowave_mtl_texture) tex_y, (__bridge pyrowave_mtl_texture) tex_u, (__bridge pyrowave_mtl_texture) tex_v}};
      ASSERT_EQ(pyrowave_decoder_decode_gpu_buffer(dec.ref, (__bridge pyrowave_mtl_command_buffer) cmd, &bufs), PYROWAVE_SUCCESS);
      [cmd commit];
      [cmd waitUntilCompleted];
      ASSERT_NE(cmd.status, MTLCommandBufferStatusError);

      std::vector<std::uint16_t> got_y(width * height), got_u(width * height), got_v(width * height);
      [tex_y getBytes:got_y.data() bytesPerRow:width * sizeof(std::uint16_t) fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
      [tex_u getBytes:got_u.data() bytesPerRow:width * sizeof(std::uint16_t) fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
      [tex_v getBytes:got_v.data() bytesPerRow:width * sizeof(std::uint16_t) fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
      EXPECT_GT(compute_psnr_10bit(ref_y, got_y), 30.0);
      EXPECT_GT(compute_psnr_10bit(ref_u, got_u), 30.0);
      EXPECT_GT(compute_psnr_10bit(ref_v, got_v), 30.0);

      // Same 4:4:4 encoder, CPU 3-plane YUV444P fallback (interleaved_chroma == nil).
      std::vector<std::uint8_t> cpu_y(width * height), cpu_u(width * height), cpu_v(width * height);
      for (int i = 0; i < width * height; i++) {
        cpu_y[i] = static_cast<std::uint8_t>(ref_y[i] >> 2);
        cpu_u[i] = static_cast<std::uint8_t>(ref_u[i] >> 2);
        cpu_v[i] = static_cast<std::uint8_t>(ref_v[i] >> 2);
      }
      pyrowave_cpu_buffer cpu_in {};
      cpu_in.data[0] = cpu_y.data();
      cpu_in.data[1] = cpu_u.data();
      cpu_in.data[2] = cpu_v.data();
      cpu_in.row_stride_in_bytes[0] = static_cast<size_t>(width);
      cpu_in.row_stride_in_bytes[1] = static_cast<size_t>(width);
      cpu_in.row_stride_in_bytes[2] = static_cast<size_t>(width);
      cpu_in.plane_size_in_bytes[0] = cpu_y.size();
      cpu_in.plane_size_in_bytes[1] = cpu_u.size();
      cpu_in.plane_size_in_bytes[2] = cpu_v.size();
      cpu_in.width = width;
      cpu_in.height = height;
      cpu_in.format = PYROWAVE_CPU_BUFFER_FORMAT_YUV444P;
      const pyrowave_rate_control rc {64000};
      ASSERT_EQ(pyrowave_encoder_encode_cpu(enc.ref, &cpu_in, &rc), PYROWAVE_SUCCESS);

      std::size_t np = 0, wp = 0;
      ASSERT_EQ(pyrowave_encoder_compute_num_packets(enc.ref, std::numeric_limits<std::size_t>::max(), &np), PYROWAVE_SUCCESS);
      ASSERT_EQ(np, 1u);
      std::vector<std::uint8_t> bs_cpu(64000 + 8192);
      pyrowave_packet pkt {};
      ASSERT_EQ(pyrowave_encoder_packetize(enc.ref, &pkt, std::numeric_limits<std::size_t>::max(), &wp, bs_cpu.data(), bs_cpu.size()), PYROWAVE_SUCCESS);
      ASSERT_EQ(wp, 1u);

      std::vector<std::uint8_t> framed_cpu;
      ASSERT_TRUE(pyrowave::policy::write_record_frame(std::span<const std::uint8_t>(bs_cpu.data() + pkt.offset, pkt.size), 0, framed_cpu).has_value());
      ASSERT_TRUE(push_record_frame_to_decoder(dec.ref, framed_cpu));

      id<MTLTexture> t8_y = make_shared_output_texture(mtl, MTLPixelFormatR8Unorm, width, height);
      id<MTLTexture> t8_u = make_shared_output_texture(mtl, MTLPixelFormatR8Unorm, width, height);
      id<MTLTexture> t8_v = make_shared_output_texture(mtl, MTLPixelFormatR8Unorm, width, height);
      id<MTLCommandBuffer> cmd_cpu = [queue commandBuffer];
      pyrowave_gpu_buffers bufs_cpu {{(__bridge pyrowave_mtl_texture) t8_y, (__bridge pyrowave_mtl_texture) t8_u, (__bridge pyrowave_mtl_texture) t8_v}};
      ASSERT_EQ(pyrowave_decoder_decode_gpu_buffer(dec.ref, (__bridge pyrowave_mtl_command_buffer) cmd_cpu, &bufs_cpu), PYROWAVE_SUCCESS);
      [cmd_cpu commit];
      [cmd_cpu waitUntilCompleted];
      ASSERT_NE(cmd_cpu.status, MTLCommandBufferStatusError);

      std::vector<std::uint8_t> got8_y(width * height), got8_u(width * height), got8_v(width * height);
      [t8_y getBytes:got8_y.data() bytesPerRow:width fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
      [t8_u getBytes:got8_u.data() bytesPerRow:width fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
      [t8_v getBytes:got8_v.data() bytesPerRow:width fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
      EXPECT_GT(compute_psnr_u8(cpu_y, got8_y), 30.0);
      EXPECT_GT(compute_psnr_u8(cpu_u, got8_u), 30.0);
      EXPECT_GT(compute_psnr_u8(cpu_v, got8_v), 30.0);
    }

    // 2. 4:2:0 8-bit NV12 ('420f') -> exercises Level-1 half-res fused dwt_cbcr + non-aligned borders.
    {
      constexpr int cw = width / 2;
      constexpr int ch = height / 2;

      pyrowave_encoder_guard_t enc;
      pyrowave_encoder_create_info enc_info {dev.ref, width, height, PYROWAVE_CHROMA_SUBSAMPLING_420};
      ASSERT_EQ(pyrowave_encoder_create(&enc_info, &enc.ref), PYROWAVE_SUCCESS);

      pyrowave_decoder_guard_t dec;
      pyrowave_decoder_create_info dec_info {dev.ref, width, height, PYROWAVE_CHROMA_SUBSAMPLING_420};
      ASSERT_EQ(pyrowave_decoder_create(&dec_info, &dec.ref), PYROWAVE_SUCCESS);

      cv_pixel_buffer_guard_t pb {create_iosurface_pixel_buffer(width, height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)};
      ASSERT_NE(pb.ref, nullptr);

      std::vector<std::uint8_t> ref_y(width * height), ref_u(cw * ch), ref_v(cw * ch);
      ASSERT_EQ(CVPixelBufferLockBaseAddress(pb.ref, 0), kCVReturnSuccess);
      auto *y_dst = static_cast<std::uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pb.ref, 0));
      const size_t y_stride = CVPixelBufferGetBytesPerRowOfPlane(pb.ref, 0);
      for (int y = 0; y < height; y++) {
        for (int x = 0; x < width; x++) {
          const std::uint8_t val = static_cast<std::uint8_t>(24 + ((x * 5 + y * 3) % 200));
          y_dst[y * y_stride + x] = val;
          ref_y[y * width + x] = val;
        }
      }
      auto *uv_dst = static_cast<std::uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pb.ref, 1));
      const size_t uv_stride = CVPixelBufferGetBytesPerRowOfPlane(pb.ref, 1);
      for (int y = 0; y < ch; y++) {
        for (int x = 0; x < cw; x++) {
          const std::uint8_t u = static_cast<std::uint8_t>(40 + ((x * 3 + y * 5) % 160));
          const std::uint8_t v = static_cast<std::uint8_t>(210 - ((x * 5 + y * 3) % 160));
          uv_dst[y * uv_stride + x * 2 + 0] = u;
          uv_dst[y * uv_stride + x * 2 + 1] = v;
          ref_u[y * cw + x] = u;
          ref_v[y * cw + x] = v;
        }
      }
      ASSERT_EQ(CVPixelBufferUnlockBaseAddress(pb.ref, 0), kCVReturnSuccess);

      const std::vector<std::uint8_t> bs = encode_bitstream(enc.ref, pb.ref, 48000);
      std::vector<std::uint8_t> framed;
      ASSERT_TRUE(pyrowave::policy::write_record_frame(bs, 0, framed).has_value());
      ASSERT_TRUE(push_record_frame_to_decoder(dec.ref, framed));

      id<MTLTexture> tex_y = make_shared_output_texture(mtl, MTLPixelFormatR8Unorm, width, height);
      id<MTLTexture> tex_u = make_shared_output_texture(mtl, MTLPixelFormatR8Unorm, cw, ch);
      id<MTLTexture> tex_v = make_shared_output_texture(mtl, MTLPixelFormatR8Unorm, cw, ch);
      id<MTLCommandBuffer> cmd = [queue commandBuffer];
      pyrowave_gpu_buffers bufs {{(__bridge pyrowave_mtl_texture) tex_y, (__bridge pyrowave_mtl_texture) tex_u, (__bridge pyrowave_mtl_texture) tex_v}};
      ASSERT_EQ(pyrowave_decoder_decode_gpu_buffer(dec.ref, (__bridge pyrowave_mtl_command_buffer) cmd, &bufs), PYROWAVE_SUCCESS);
      [cmd commit];
      [cmd waitUntilCompleted];
      ASSERT_NE(cmd.status, MTLCommandBufferStatusError);

      std::vector<std::uint8_t> got_y(width * height), got_u(cw * ch), got_v(cw * ch);
      [tex_y getBytes:got_y.data() bytesPerRow:width fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
      [tex_u getBytes:got_u.data() bytesPerRow:cw fromRegion:MTLRegionMake2D(0, 0, cw, ch) mipmapLevel:0];
      [tex_v getBytes:got_v.data() bytesPerRow:cw fromRegion:MTLRegionMake2D(0, 0, cw, ch) mipmapLevel:0];
      EXPECT_GT(compute_psnr_u8(ref_y, got_y), 30.0);
      EXPECT_GT(compute_psnr_u8(ref_u, got_u), 30.0);
      EXPECT_GT(compute_psnr_u8(ref_v, got_v), 30.0);
    }
  }
}

TEST(PyroWaveMacosMetal, UnorderedDirectRecordAndOnePassDecodeRoundtrip) {
  @autoreleasepool {
    id<MTLDevice> mtl = MTLCreateSystemDefaultDevice();
    if (!mtl || !pyrowave_device_is_supported((__bridge pyrowave_mtl_device) mtl)) {
      GTEST_SKIP() << "Apple7+ Metal device not available";
    }

    constexpr int width = 320;
    constexpr int height = 192;

    pyrowave_device_guard_t dev;
    pyrowave_device_create_info dev_info {};
    dev_info.mtl_device = (__bridge pyrowave_mtl_device) mtl;
    ASSERT_EQ(pyrowave_device_create(&dev_info, &dev.ref), PYROWAVE_SUCCESS);

    id<MTLCommandQueue> queue = [mtl newCommandQueue];
    ASSERT_NE(queue, nil);

    pyrowave_encoder_guard_t enc;
    pyrowave_encoder_create_info enc_info {dev.ref, width, height, PYROWAVE_CHROMA_SUBSAMPLING_444};
    ASSERT_EQ(pyrowave_encoder_create(&enc_info, &enc.ref), PYROWAVE_SUCCESS);

    pyrowave_decoder_guard_t dec;
    pyrowave_decoder_create_info dec_info {dev.ref, width, height, PYROWAVE_CHROMA_SUBSAMPLING_444};
    ASSERT_EQ(pyrowave_decoder_create(&dec_info, &dec.ref), PYROWAVE_SUCCESS);

    cv_pixel_buffer_guard_t pb {create_iosurface_pixel_buffer(width, height, kCVPixelFormatType_444YpCbCr10BiPlanarFullRange)};
    ASSERT_NE(pb.ref, nullptr);

    ASSERT_EQ(CVPixelBufferLockBaseAddress(pb.ref, 0), kCVReturnSuccess);
    auto *y_dst = static_cast<std::uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pb.ref, 0));
    const size_t y_stride = CVPixelBufferGetBytesPerRowOfPlane(pb.ref, 0);
    auto *uv_dst = static_cast<std::uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pb.ref, 1));
    const size_t uv_stride = CVPixelBufferGetBytesPerRowOfPlane(pb.ref, 1);
    for (int y = 0; y < height; y++) {
      auto *y_row = reinterpret_cast<std::uint16_t *>(y_dst + y * y_stride);
      auto *uv_row = reinterpret_cast<std::uint16_t *>(uv_dst + y * uv_stride);
      for (int x = 0; x < width; x++) {
        const std::uint16_t y10 = static_cast<std::uint16_t>(110 + ((x * 7 + y * 11) % 780));
        const std::uint16_t u10 = static_cast<std::uint16_t>(140 + ((x * 3 + y * 9) % 720));
        const std::uint16_t v10 = static_cast<std::uint16_t>(880 - ((x * 5 + y * 4) % 720));
        y_row[x] = static_cast<std::uint16_t>(y10 << 6);
        uv_row[x * 2 + 0] = static_cast<std::uint16_t>(u10 << 6);
        uv_row[x * 2 + 1] = static_cast<std::uint16_t>(v10 << 6);
      }
    }
    ASSERT_EQ(CVPixelBufferUnlockBaseAddress(pb.ref, 0), kCVReturnSuccess);

    pyrowave_gpu_input input {};
    input.planes[0] = CVPixelBufferGetIOSurface(pb.ref);
    ASSERT_NE(input.planes[0], nullptr);
    const pyrowave_rate_control rc {64000};
    ASSERT_EQ(pyrowave_encoder_encode_gpu(enc.ref, &input, &rc), PYROWAVE_SUCCESS);

    // 1. Ordered reference via packetize(SIZE_MAX) + push_packet + decode_gpu_buffer.
    const void *mapped_bs = nullptr;
    const void *mapped_meta = nullptr;
    size_t mapped_bs_size = 0;
    size_t mapped_meta_size = 0;
    ASSERT_EQ(pyrowave_encoder_get_mapped_raw_bitstream(enc.ref, &mapped_bs, &mapped_bs_size, &mapped_meta, &mapped_meta_size), PYROWAVE_SUCCESS);

    std::vector<std::uint8_t> ordered_buf(std::max<size_t>(mapped_bs_size + 8, rc.maximum_bitstream_size + 8));
    pyrowave_packet pkt {};
    size_t written_pkts = 0;
    ASSERT_EQ(pyrowave_encoder_packetize(enc.ref, &pkt, std::numeric_limits<size_t>::max(), &written_pkts, ordered_buf.data(), ordered_buf.size()), PYROWAVE_SUCCESS);
    ASSERT_EQ(written_pkts, 1u);
    ordered_buf.resize(pkt.size);

    auto read_planes = [&](id<MTLTexture> ty, id<MTLTexture> tu, id<MTLTexture> tv,
                           std::vector<std::uint16_t> &oy, std::vector<std::uint16_t> &ou, std::vector<std::uint16_t> &ov) {
      oy.resize(width * height);
      ou.resize(width * height);
      ov.resize(width * height);
      [ty getBytes:oy.data() bytesPerRow:width * sizeof(std::uint16_t) fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
      [tu getBytes:ou.data() bytesPerRow:width * sizeof(std::uint16_t) fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
      [tv getBytes:ov.data() bytesPerRow:width * sizeof(std::uint16_t) fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
    };

    id<MTLTexture> ord_ty = make_shared_output_texture(mtl, MTLPixelFormatR16Unorm, width, height);
    id<MTLTexture> ord_tu = make_shared_output_texture(mtl, MTLPixelFormatR16Unorm, width, height);
    id<MTLTexture> ord_tv = make_shared_output_texture(mtl, MTLPixelFormatR16Unorm, width, height);
    pyrowave_gpu_buffers ord_bufs {{(__bridge pyrowave_mtl_texture) ord_ty, (__bridge pyrowave_mtl_texture) ord_tu, (__bridge pyrowave_mtl_texture) ord_tv}};

    pyrowave_decoder_clear(dec.ref);
    ASSERT_TRUE(push_record_frame_to_decoder(dec.ref, ordered_buf));
    id<MTLCommandBuffer> cmd_ord = [queue commandBuffer];
    ASSERT_EQ(pyrowave_decoder_decode_gpu_buffer(dec.ref, (__bridge pyrowave_mtl_command_buffer) cmd_ord, &ord_bufs), PYROWAVE_SUCCESS);
    [cmd_ord commit];
    [cmd_ord waitUntilCompleted];
    ASSERT_NE(cmd_ord.status, MTLCommandBufferStatusError);

    std::vector<std::uint16_t> ord_y, ord_u, ord_v;
    read_planes(ord_ty, ord_tu, ord_tv, ord_y, ord_u, ord_v);

    // 2. Unordered contiguous view + 1-pass GPU record decode must match pixel-for-pixel.
    std::uint8_t seq_hdr[8] {};
    const void *view_payload = nullptr;
    size_t view_payload_bytes = 0;
    ASSERT_EQ(pyrowave_encoder_get_unordered_record_frame_view(enc.ref, seq_hdr, &view_payload, &view_payload_bytes), PYROWAVE_SUCCESS);
    ASSERT_NE(view_payload, nullptr);
    ASSERT_GT(view_payload_bytes, 0u);
    ASSERT_NE(seq_hdr[3] & 0x80u, 0u);

    std::vector<std::uint8_t> unordered_frame;
    unordered_frame.reserve(8 + view_payload_bytes);
    unordered_frame.insert(unordered_frame.end(), seq_hdr, seq_hdr + 8);
    const auto *payload_u8 = static_cast<const std::uint8_t *>(view_payload);
    unordered_frame.insert(unordered_frame.end(), payload_u8, payload_u8 + view_payload_bytes);

    id<MTLTexture> uo_ty = make_shared_output_texture(mtl, MTLPixelFormatR16Unorm, width, height);
    id<MTLTexture> uo_tu = make_shared_output_texture(mtl, MTLPixelFormatR16Unorm, width, height);
    id<MTLTexture> uo_tv = make_shared_output_texture(mtl, MTLPixelFormatR16Unorm, width, height);
    pyrowave_gpu_buffers uo_bufs {{(__bridge pyrowave_mtl_texture) uo_ty, (__bridge pyrowave_mtl_texture) uo_tu, (__bridge pyrowave_mtl_texture) uo_tv}};

    id<MTLCommandBuffer> cmd_uo = [queue commandBuffer];
    ASSERT_EQ(pyrowave_decoder_decode_record_frame_gpu(dec.ref, (__bridge pyrowave_mtl_command_buffer) cmd_uo, &uo_bufs, unordered_frame.data(), unordered_frame.size()), PYROWAVE_SUCCESS);
    [cmd_uo commit];
    [cmd_uo waitUntilCompleted];
    ASSERT_NE(cmd_uo.status, MTLCommandBufferStatusError);

    std::vector<std::uint16_t> uo_y, uo_u, uo_v;
    read_planes(uo_ty, uo_tu, uo_tv, uo_y, uo_u, uo_v);
    EXPECT_EQ(uo_y, ord_y);
    EXPECT_EQ(uo_u, ord_u);
    EXPECT_EQ(uo_v, ord_v);

    // 3. Shard-padded record frame containing a 0xFFFFFFFF padding record.
    std::vector<std::uint8_t> padded_frame;
    const std::uint8_t pad_record[20] {
      0xFF, 0xFF, 0xFF, 0xFF, 0x03, 0x00, 0x00, 0x00,
      0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
    };
    padded_frame.reserve(unordered_frame.size() + sizeof(pad_record));
    padded_frame.insert(padded_frame.end(), seq_hdr, seq_hdr + 8);
    padded_frame.insert(padded_frame.end(), pad_record, pad_record + sizeof(pad_record));
    padded_frame.insert(padded_frame.end(), payload_u8, payload_u8 + view_payload_bytes);

    id<MTLCommandBuffer> cmd_pad = [queue commandBuffer];
    ASSERT_EQ(pyrowave_decoder_decode_record_frame_gpu(dec.ref, (__bridge pyrowave_mtl_command_buffer) cmd_pad, &uo_bufs, padded_frame.data(), padded_frame.size()), PYROWAVE_SUCCESS);
    [cmd_pad commit];
    [cmd_pad waitUntilCompleted];
    ASSERT_NE(cmd_pad.status, MTLCommandBufferStatusError);

    std::vector<std::uint16_t> pad_y, pad_u, pad_v;
    read_planes(uo_ty, uo_tu, uo_tv, pad_y, pad_u, pad_v);
    EXPECT_EQ(pad_y, ord_y);
    EXPECT_EQ(pad_u, ord_u);
    EXPECT_EQ(pad_v, ord_v);

    // 4. 0-block blank frame succeeds cleanly, and truncated frame returns CORRUPT_BITSTREAM.
    std::uint8_t blank_hdr[8];
    std::memcpy(blank_hdr, seq_hdr, sizeof(blank_hdr));
    blank_hdr[4] = 0;
    blank_hdr[5] = 0;
    blank_hdr[6] = 0;
    id<MTLCommandBuffer> cmd_blank = [queue commandBuffer];
    ASSERT_EQ(pyrowave_decoder_decode_record_frame_gpu(dec.ref, (__bridge pyrowave_mtl_command_buffer) cmd_blank, &uo_bufs, blank_hdr, sizeof(blank_hdr)), PYROWAVE_SUCCESS);
    [cmd_blank commit];
    [cmd_blank waitUntilCompleted];
    ASSERT_NE(cmd_blank.status, MTLCommandBufferStatusError);

    id<MTLCommandBuffer> cmd_bad = [queue commandBuffer];
    EXPECT_EQ(pyrowave_decoder_decode_record_frame_gpu(dec.ref, (__bridge pyrowave_mtl_command_buffer) cmd_bad, &uo_bufs, unordered_frame.data(), unordered_frame.size() - 4), PYROWAVE_ERROR_CORRUPT_BITSTREAM);
  }
}

namespace {
  struct sc_env_guard_t {
    const char *name;
    bool had_prev = false;
    std::string prev;
    sc_env_guard_t(const char *env_name, const char *val):
        name {env_name} {
      if (const char *old = std::getenv(env_name)) {
        had_prev = true;
        prev = old;
      }
      setenv(env_name, val, 1);
    }
    ~sc_env_guard_t() {
      if (had_prev) {
        setenv(name, prev.c_str(), 1);
      } else {
        unsetenv(name);
      }
    }
  };
}  // namespace

TEST(PyroWaveMacosMetal, Q0DirectPackMatchesRdoPixelExactAndHandlesOverflowFallback) {
  @autoreleasepool {
    id<MTLDevice> mtl = MTLCreateSystemDefaultDevice();
    if (!mtl || !pyrowave_device_is_supported((__bridge pyrowave_mtl_device) mtl)) {
      GTEST_SKIP() << "Apple7+ Metal device not available";
    }

    pyrowave_device_guard_t dev;
    pyrowave_device_create_info dev_info {};
    dev_info.mtl_device = (__bridge pyrowave_mtl_device) mtl;
    ASSERT_EQ(pyrowave_device_create(&dev_info, &dev.ref), PYROWAVE_SUCCESS);

    id<MTLCommandQueue> queue = [mtl newCommandQueue];
    ASSERT_NE(queue, nil);

    // 1. Non-aligned 300x180 10-bit 4:4:4 XF44: compare RDO vs q=0 direct-pack at generous budget
    //    and force overflow fallback on high-entropy noise at tight budget.
    {
      constexpr int width = 300;
      constexpr int height = 180;

      pyrowave_encoder_guard_t enc_rdo, enc_q0;
      pyrowave_encoder_create_info enc_info {dev.ref, width, height, PYROWAVE_CHROMA_SUBSAMPLING_444};
      ASSERT_EQ(pyrowave_encoder_create(&enc_info, &enc_rdo.ref), PYROWAVE_SUCCESS);
      ASSERT_EQ(pyrowave_encoder_create(&enc_info, &enc_q0.ref), PYROWAVE_SUCCESS);

      pyrowave_decoder_guard_t dec;
      pyrowave_decoder_create_info dec_info {dev.ref, width, height, PYROWAVE_CHROMA_SUBSAMPLING_444};
      ASSERT_EQ(pyrowave_decoder_create(&dec_info, &dec.ref), PYROWAVE_SUCCESS);

      cv_pixel_buffer_guard_t pb_smooth {create_iosurface_pixel_buffer(width, height, kCVPixelFormatType_444YpCbCr10BiPlanarFullRange)};
      cv_pixel_buffer_guard_t pb_noise {create_iosurface_pixel_buffer(width, height, kCVPixelFormatType_444YpCbCr10BiPlanarFullRange)};
      ASSERT_NE(pb_smooth.ref, nullptr);
      ASSERT_NE(pb_noise.ref, nullptr);

      auto fill_smooth = [&](CVPixelBufferRef pb) {
        ASSERT_EQ(CVPixelBufferLockBaseAddress(pb, 0), kCVReturnSuccess);
        auto *y_dst = static_cast<std::uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pb, 0));
        const size_t y_stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
        auto *uv_dst = static_cast<std::uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pb, 1));
        const size_t uv_stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
        for (int y = 0; y < height; y++) {
          auto *y_row = reinterpret_cast<std::uint16_t *>(y_dst + y * y_stride);
          auto *uv_row = reinterpret_cast<std::uint16_t *>(uv_dst + y * uv_stride);
          for (int x = 0; x < width; x++) {
            const std::uint16_t y10 = static_cast<std::uint16_t>(128 + ((x * 3 + y * 5) % 600));
            const std::uint16_t u10 = static_cast<std::uint16_t>(200 + ((x * 2 + y * 3) % 500));
            const std::uint16_t v10 = static_cast<std::uint16_t>(780 - ((x * 3 + y * 2) % 500));
            y_row[x] = static_cast<std::uint16_t>(y10 << 6);
            uv_row[x * 2 + 0] = static_cast<std::uint16_t>(u10 << 6);
            uv_row[x * 2 + 1] = static_cast<std::uint16_t>(v10 << 6);
          }
        }
        ASSERT_EQ(CVPixelBufferUnlockBaseAddress(pb, 0), kCVReturnSuccess);
      };

      auto fill_noise = [&](CVPixelBufferRef pb, std::vector<std::uint16_t> &ref_y) {
        ref_y.resize(width * height);
        ASSERT_EQ(CVPixelBufferLockBaseAddress(pb, 0), kCVReturnSuccess);
        auto *y_dst = static_cast<std::uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pb, 0));
        const size_t y_stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
        auto *uv_dst = static_cast<std::uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pb, 1));
        const size_t uv_stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
        std::uint32_t rng = 0x13579BDFu;
        for (int y = 0; y < height; y++) {
          auto *y_row = reinterpret_cast<std::uint16_t *>(y_dst + y * y_stride);
          auto *uv_row = reinterpret_cast<std::uint16_t *>(uv_dst + y * uv_stride);
          for (int x = 0; x < width; x++) {
            rng ^= rng << 13;
            rng ^= rng >> 17;
            rng ^= rng << 5;
            const std::uint16_t y10 = static_cast<std::uint16_t>(64 + (rng & 0x37Fu));
            const std::uint16_t u10 = static_cast<std::uint16_t>(64 + ((rng >> 10) & 0x37Fu));
            const std::uint16_t v10 = static_cast<std::uint16_t>(960 - ((rng >> 20) & 0x37Fu));
            y_row[x] = static_cast<std::uint16_t>(y10 << 6);
            uv_row[x * 2 + 0] = static_cast<std::uint16_t>(u10 << 6);
            uv_row[x * 2 + 1] = static_cast<std::uint16_t>(v10 << 6);
            ref_y[y * width + x] = y10;
          }
        }
        ASSERT_EQ(CVPixelBufferUnlockBaseAddress(pb, 0), kCVReturnSuccess);
      };

      fill_smooth(pb_smooth.ref);
      std::vector<std::uint16_t> noise_ref_y;
      fill_noise(pb_noise.ref, noise_ref_y);

      auto encode_record = [&](pyrowave_encoder enc, CVPixelBufferRef pb, std::size_t budget) {
        pyrowave_gpu_input input {};
        input.planes[0] = CVPixelBufferGetIOSurface(pb);
        const pyrowave_rate_control rc {budget};
        EXPECT_EQ(pyrowave_encoder_encode_gpu(enc, &input, &rc), PYROWAVE_SUCCESS);

        std::uint8_t seq_hdr[8] {};
        const void *payload = nullptr;
        std::size_t payload_bytes = 0;
        EXPECT_EQ(pyrowave_encoder_get_unordered_record_frame_view(enc, seq_hdr, &payload, &payload_bytes), PYROWAVE_SUCCESS);
        std::vector<std::uint8_t> framed;
        framed.reserve(8 + payload_bytes);
        framed.insert(framed.end(), seq_hdr, seq_hdr + 8);
        const auto *u8 = static_cast<const std::uint8_t *>(payload);
        framed.insert(framed.end(), u8, u8 + payload_bytes);
        return framed;
      };

      auto decode_record = [&](const std::vector<std::uint8_t> &framed,
                               std::vector<std::uint16_t> &oy,
                               std::vector<std::uint16_t> &ou,
                               std::vector<std::uint16_t> &ov) {
        id<MTLTexture> ty = make_shared_output_texture(mtl, MTLPixelFormatR16Unorm, width, height);
        id<MTLTexture> tu = make_shared_output_texture(mtl, MTLPixelFormatR16Unorm, width, height);
        id<MTLTexture> tv = make_shared_output_texture(mtl, MTLPixelFormatR16Unorm, width, height);
        pyrowave_gpu_buffers bufs {{(__bridge pyrowave_mtl_texture) ty, (__bridge pyrowave_mtl_texture) tu, (__bridge pyrowave_mtl_texture) tv}};
        id<MTLCommandBuffer> cmd = [queue commandBuffer];
        ASSERT_EQ(pyrowave_decoder_decode_record_frame_gpu(dec.ref, (__bridge pyrowave_mtl_command_buffer) cmd, &bufs, framed.data(), framed.size()), PYROWAVE_SUCCESS);
        [cmd commit];
        [cmd waitUntilCompleted];
        ASSERT_NE(cmd.status, MTLCommandBufferStatusError);
        oy.resize(width * height);
        ou.resize(width * height);
        ov.resize(width * height);
        [ty getBytes:oy.data() bytesPerRow:width * sizeof(std::uint16_t) fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
        [tu getBytes:ou.data() bytesPerRow:width * sizeof(std::uint16_t) fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
        [tv getBytes:ov.data() bytesPerRow:width * sizeof(std::uint16_t) fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
      };

      std::vector<std::uint8_t> rdo_framed, q0_framed, rdo_pkt_framed, q0_pkt_framed;
      {
        sc_env_guard_t guard("PYROWAVE_Q0_FAST_PATH", "0");
        rdo_framed = encode_record(enc_rdo.ref, pb_smooth.ref, 256000);
        rdo_pkt_framed = encode_bitstream(enc_rdo.ref, pb_smooth.ref, 256000);
      }
      {
        sc_env_guard_t guard("PYROWAVE_Q0_FAST_PATH", "1");
        q0_framed = encode_record(enc_q0.ref, pb_smooth.ref, 256000);
        q0_pkt_framed = encode_bitstream(enc_q0.ref, pb_smooth.ref, 256000);
      }

      EXPECT_EQ(q0_framed.size(), rdo_framed.size());
      EXPECT_EQ(q0_pkt_framed.size(), rdo_pkt_framed.size());

      std::vector<std::uint16_t> rdo_y, rdo_u, rdo_v, q0_y, q0_u, q0_v;
      decode_record(rdo_framed, rdo_y, rdo_u, rdo_v);
      decode_record(q0_framed, q0_y, q0_u, q0_v);
      EXPECT_EQ(q0_y, rdo_y);
      EXPECT_EQ(q0_u, rdo_u);
      EXPECT_EQ(q0_v, rdo_v);

      std::vector<std::uint16_t> pkt_rdo_y, pkt_rdo_u, pkt_rdo_v, pkt_q0_y, pkt_q0_u, pkt_q0_v;
      decode_record(rdo_pkt_framed, pkt_rdo_y, pkt_rdo_u, pkt_rdo_v);
      decode_record(q0_pkt_framed, pkt_q0_y, pkt_q0_u, pkt_q0_v);
      EXPECT_EQ(pkt_q0_y, pkt_rdo_y);
      EXPECT_EQ(pkt_q0_u, pkt_rdo_u);
      EXPECT_EQ(pkt_q0_v, pkt_rdo_v);

      // Force q=0 overflow at tight 6000-byte budget on noisy frame -> seamless RDO fallback.
      std::vector<std::uint8_t> rdo_noise_framed, fb_noise_framed;
      {
        sc_env_guard_t guard("PYROWAVE_Q0_FAST_PATH", "0");
        rdo_noise_framed = encode_record(enc_rdo.ref, pb_noise.ref, 6000);
      }
      {
        sc_env_guard_t guard("PYROWAVE_Q0_FAST_PATH", "1");
        fb_noise_framed = encode_record(enc_q0.ref, pb_noise.ref, 6000);
      }
      EXPECT_LE(fb_noise_framed.size(), 6200u);
      EXPECT_EQ(fb_noise_framed.size(), rdo_noise_framed.size());
      decode_record(rdo_noise_framed, rdo_y, rdo_u, rdo_v);
      decode_record(fb_noise_framed, q0_y, q0_u, q0_v);
      EXPECT_EQ(q0_y, rdo_y);
      EXPECT_EQ(q0_u, rdo_u);
      EXPECT_EQ(q0_v, rdo_v);
    }

    // 2. Non-aligned 300x180 8-bit 4:2:0 NV12: cover 4:2:0 L0 + L1..L4 q=0 direct-pack equivalence.
    {
      constexpr int width = 300;
      constexpr int height = 180;
      constexpr int cw = width / 2;
      constexpr int ch = height / 2;

      pyrowave_encoder_guard_t enc_rdo, enc_q0;
      pyrowave_encoder_create_info enc_info {dev.ref, width, height, PYROWAVE_CHROMA_SUBSAMPLING_420};
      ASSERT_EQ(pyrowave_encoder_create(&enc_info, &enc_rdo.ref), PYROWAVE_SUCCESS);
      ASSERT_EQ(pyrowave_encoder_create(&enc_info, &enc_q0.ref), PYROWAVE_SUCCESS);

      pyrowave_decoder_guard_t dec;
      pyrowave_decoder_create_info dec_info {dev.ref, width, height, PYROWAVE_CHROMA_SUBSAMPLING_420};
      ASSERT_EQ(pyrowave_decoder_create(&dec_info, &dec.ref), PYROWAVE_SUCCESS);

      cv_pixel_buffer_guard_t pb {create_iosurface_pixel_buffer(width, height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)};
      ASSERT_NE(pb.ref, nullptr);

      ASSERT_EQ(CVPixelBufferLockBaseAddress(pb.ref, 0), kCVReturnSuccess);
      auto *y_dst = static_cast<std::uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pb.ref, 0));
      const size_t y_stride = CVPixelBufferGetBytesPerRowOfPlane(pb.ref, 0);
      for (int y = 0; y < height; y++) {
        for (int x = 0; x < width; x++) {
          y_dst[y * y_stride + x] = static_cast<std::uint8_t>(20 + ((x * 5 + y * 3) % 200));
        }
      }
      auto *uv_dst = static_cast<std::uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pb.ref, 1));
      const size_t uv_stride = CVPixelBufferGetBytesPerRowOfPlane(pb.ref, 1);
      for (int y = 0; y < ch; y++) {
        for (int x = 0; x < cw; x++) {
          uv_dst[y * uv_stride + x * 2 + 0] = static_cast<std::uint8_t>(48 + ((x * 3 + y * 5) % 150));
          uv_dst[y * uv_stride + x * 2 + 1] = static_cast<std::uint8_t>(204 - ((x * 5 + y * 3) % 150));
        }
      }
      ASSERT_EQ(CVPixelBufferUnlockBaseAddress(pb.ref, 0), kCVReturnSuccess);

      auto encode_record = [&](pyrowave_encoder enc) {
        pyrowave_gpu_input input {};
        input.planes[0] = CVPixelBufferGetIOSurface(pb.ref);
        const pyrowave_rate_control rc {192000};
        EXPECT_EQ(pyrowave_encoder_encode_gpu(enc, &input, &rc), PYROWAVE_SUCCESS);
        std::uint8_t seq_hdr[8] {};
        const void *payload = nullptr;
        std::size_t payload_bytes = 0;
        EXPECT_EQ(pyrowave_encoder_get_unordered_record_frame_view(enc, seq_hdr, &payload, &payload_bytes), PYROWAVE_SUCCESS);
        std::vector<std::uint8_t> framed;
        framed.reserve(8 + payload_bytes);
        framed.insert(framed.end(), seq_hdr, seq_hdr + 8);
        const auto *u8 = static_cast<const std::uint8_t *>(payload);
        framed.insert(framed.end(), u8, u8 + payload_bytes);
        return framed;
      };

      std::vector<std::uint8_t> rdo_framed, q0_framed;
      {
        sc_env_guard_t guard("PYROWAVE_Q0_FAST_PATH", "0");
        rdo_framed = encode_record(enc_rdo.ref);
      }
      {
        sc_env_guard_t guard("PYROWAVE_Q0_FAST_PATH", "1");
        q0_framed = encode_record(enc_q0.ref);
      }
      EXPECT_EQ(q0_framed.size(), rdo_framed.size());

      auto decode_nv12 = [&](const std::vector<std::uint8_t> &framed,
                             std::vector<std::uint8_t> &oy,
                             std::vector<std::uint8_t> &ou,
                             std::vector<std::uint8_t> &ov) {
        id<MTLTexture> ty = make_shared_output_texture(mtl, MTLPixelFormatR8Unorm, width, height);
        id<MTLTexture> tu = make_shared_output_texture(mtl, MTLPixelFormatR8Unorm, cw, ch);
        id<MTLTexture> tv = make_shared_output_texture(mtl, MTLPixelFormatR8Unorm, cw, ch);
        pyrowave_gpu_buffers bufs {{(__bridge pyrowave_mtl_texture) ty, (__bridge pyrowave_mtl_texture) tu, (__bridge pyrowave_mtl_texture) tv}};
        id<MTLCommandBuffer> cmd = [queue commandBuffer];
        ASSERT_EQ(pyrowave_decoder_decode_record_frame_gpu(dec.ref, (__bridge pyrowave_mtl_command_buffer) cmd, &bufs, framed.data(), framed.size()), PYROWAVE_SUCCESS);
        [cmd commit];
        [cmd waitUntilCompleted];
        ASSERT_NE(cmd.status, MTLCommandBufferStatusError);
        oy.resize(width * height);
        ou.resize(cw * ch);
        ov.resize(cw * ch);
        [ty getBytes:oy.data() bytesPerRow:width fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
        [tu getBytes:ou.data() bytesPerRow:cw fromRegion:MTLRegionMake2D(0, 0, cw, ch) mipmapLevel:0];
        [tv getBytes:ov.data() bytesPerRow:cw fromRegion:MTLRegionMake2D(0, 0, cw, ch) mipmapLevel:0];
      };

      std::vector<std::uint8_t> rdo_y, rdo_u, rdo_v, q0_y, q0_u, q0_v;
      decode_nv12(rdo_framed, rdo_y, rdo_u, rdo_v);
      decode_nv12(q0_framed, q0_y, q0_u, q0_v);
      EXPECT_EQ(q0_y, rdo_y);
      EXPECT_EQ(q0_u, rdo_u);
      EXPECT_EQ(q0_v, rdo_v);
    }
  }
}

TEST(PyroWaveMacosMetal, ZeroCopyRingRetainsLeasedBuffersAcrossSubsequentEncodesAndDestroy) {
  @autoreleasepool {
    id<MTLDevice> mtl = MTLCreateSystemDefaultDevice();
    if (!mtl || !pyrowave_device_is_supported((__bridge pyrowave_mtl_device) mtl)) {
      GTEST_SKIP() << "Apple7+ Metal device not available";
    }

    constexpr int width = 256;
    constexpr int height = 128;

    pyrowave_device_guard_t dev;
    pyrowave_device_create_info dev_info {};
    dev_info.mtl_device = (__bridge pyrowave_mtl_device) mtl;
    ASSERT_EQ(pyrowave_device_create(&dev_info, &dev.ref), PYROWAVE_SUCCESS);

    pyrowave_encoder enc_raw = nullptr;
    pyrowave_encoder_create_info enc_info {dev.ref, width, height, PYROWAVE_CHROMA_SUBSAMPLING_444};
    ASSERT_EQ(pyrowave_encoder_create(&enc_info, &enc_raw), PYROWAVE_SUCCESS);

    pyrowave_decoder_guard_t dec;
    pyrowave_decoder_create_info dec_info {dev.ref, width, height, PYROWAVE_CHROMA_SUBSAMPLING_444};
    ASSERT_EQ(pyrowave_decoder_create(&dec_info, &dec.ref), PYROWAVE_SUCCESS);

    cv_pixel_buffer_guard_t pb {create_iosurface_pixel_buffer(width, height, kCVPixelFormatType_444YpCbCr10BiPlanarFullRange)};
    ASSERT_NE(pb.ref, nullptr);

    struct leased_frame_t {
      std::shared_ptr<const void> owner;
      const std::uint8_t *data = nullptr;
      std::size_t size = 0;
      std::vector<std::uint8_t> snapshot;
      std::vector<std::uint16_t> ref_y;
    };
    std::vector<leased_frame_t> leases;

    for (int f = 0; f < 6; f++) {
      std::vector<std::uint16_t> ref_y(width * height);
      ASSERT_EQ(CVPixelBufferLockBaseAddress(pb.ref, 0), kCVReturnSuccess);
      auto *y_dst = static_cast<std::uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pb.ref, 0));
      const size_t y_stride = CVPixelBufferGetBytesPerRowOfPlane(pb.ref, 0);
      auto *uv_dst = static_cast<std::uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pb.ref, 1));
      const size_t uv_stride = CVPixelBufferGetBytesPerRowOfPlane(pb.ref, 1);
      for (int y = 0; y < height; y++) {
        auto *y_row = reinterpret_cast<std::uint16_t *>(y_dst + y * y_stride);
        auto *uv_row = reinterpret_cast<std::uint16_t *>(uv_dst + y * uv_stride);
        for (int x = 0; x < width; x++) {
          const std::uint16_t y10 = static_cast<std::uint16_t>(100 + ((x * (3 + f) + y * 5 + f * 71) % 700));
          const std::uint16_t u10 = static_cast<std::uint16_t>(200 + ((x * 2 + y * 3 + f * 41) % 600));
          const std::uint16_t v10 = static_cast<std::uint16_t>(820 - ((x * 3 + y * 2 + f * 53) % 600));
          y_row[x] = static_cast<std::uint16_t>(y10 << 6);
          uv_row[x * 2 + 0] = static_cast<std::uint16_t>(u10 << 6);
          uv_row[x * 2 + 1] = static_cast<std::uint16_t>(v10 << 6);
          ref_y[y * width + x] = y10;
        }
      }
      ASSERT_EQ(CVPixelBufferUnlockBaseAddress(pb.ref, 0), kCVReturnSuccess);

      pyrowave_gpu_input input {};
      input.planes[0] = CVPixelBufferGetIOSurface(pb.ref);
      const pyrowave_rate_control rc {96000};
      ASSERT_EQ(pyrowave_encoder_encode_gpu(enc_raw, &input, &rc), PYROWAVE_SUCCESS);

      const void *fdata = nullptr;
      std::size_t fsize = 0;
      void *raw_owner = nullptr;
      pyrowave_buffer_release_cb rel_cb = nullptr;
      ASSERT_EQ(pyrowave_encoder_acquire_unordered_record_frame(enc_raw, &fdata, &fsize, &raw_owner, &rel_cb), PYROWAVE_SUCCESS);
      ASSERT_NE(fdata, nullptr);
      ASSERT_GE(fsize, 8u);
      ASSERT_NE(raw_owner, nullptr);
      ASSERT_NE(rel_cb, nullptr);

      leased_frame_t entry;
      entry.owner = std::shared_ptr<const void>(raw_owner, [rel_cb](const void *p) {
        rel_cb(const_cast<void *>(p));
      });
      entry.data = static_cast<const std::uint8_t *>(fdata);
      entry.size = fsize;
      entry.snapshot.assign(entry.data, entry.data + entry.size);
      entry.ref_y = std::move(ref_y);
      leases.push_back(std::move(entry));
    }

    // Destroy the encoder BEFORE reading and decoding all 6 concurrently held leases.
    pyrowave_encoder_destroy(enc_raw);
    enc_raw = nullptr;

    id<MTLCommandQueue> queue = [mtl newCommandQueue];
    ASSERT_NE(queue, nil);
    id<MTLTexture> ty = make_shared_output_texture(mtl, MTLPixelFormatR16Unorm, width, height);
    id<MTLTexture> tu = make_shared_output_texture(mtl, MTLPixelFormatR16Unorm, width, height);
    id<MTLTexture> tv = make_shared_output_texture(mtl, MTLPixelFormatR16Unorm, width, height);
    pyrowave_gpu_buffers bufs {{(__bridge pyrowave_mtl_texture) ty, (__bridge pyrowave_mtl_texture) tu, (__bridge pyrowave_mtl_texture) tv}};

    for (const auto &lease : leases) {
      ASSERT_EQ(std::memcmp(lease.data, lease.snapshot.data(), lease.size), 0);
      id<MTLCommandBuffer> cmd = [queue commandBuffer];
      ASSERT_EQ(pyrowave_decoder_decode_record_frame_gpu(dec.ref, (__bridge pyrowave_mtl_command_buffer) cmd, &bufs, lease.data, lease.size), PYROWAVE_SUCCESS);
      [cmd commit];
      [cmd waitUntilCompleted];
      ASSERT_NE(cmd.status, MTLCommandBufferStatusError);

      std::vector<std::uint16_t> got_y(width * height);
      [ty getBytes:got_y.data() bytesPerRow:width * sizeof(std::uint16_t) fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
      EXPECT_GT(compute_psnr_10bit(lease.ref_y, got_y), 35.0);
    }

    leases.clear();
  }
}
