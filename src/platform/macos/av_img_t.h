/**
 * @file src/platform/macos/av_img_t.h
 * @brief Declarations for AV image types on macOS.
 */
#pragma once

// platform includes
#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>

// local includes
#include "src/platform/common.h"

namespace platf {
  struct av_sample_buf_t {
    CMSampleBufferRef buf;

    explicit av_sample_buf_t(CMSampleBufferRef buf):
        buf((CMSampleBufferRef) CFRetain(buf)) {
    }

    ~av_sample_buf_t() {
      if (buf != nullptr) {
        CFRelease(buf);
      }
    }
  };

  struct av_pixel_buf_t {
    CVPixelBufferRef buf;
    bool locked = false;

    // Constructor
    explicit av_pixel_buf_t(CMSampleBufferRef sb, bool lock_cpu = true):
        buf(CMSampleBufferGetImageBuffer(sb)),
        locked(buf != nullptr && lock_cpu) {
      if (locked) {
        CVPixelBufferLockBaseAddress(buf, kCVPixelBufferLock_ReadOnly);
      }
    }

    [[nodiscard]] uint8_t *data() const {
      return locked && buf != nullptr ? static_cast<uint8_t *>(CVPixelBufferGetBaseAddress(buf)) : nullptr;
    }

    // Destructor
    ~av_pixel_buf_t() {
      if (locked && buf != nullptr) {
        CVPixelBufferUnlockBaseAddress(buf, kCVPixelBufferLock_ReadOnly);
      }
    }
  };

  struct av_img_t: img_t {
    std::shared_ptr<av_sample_buf_t> sample_buffer;
    std::shared_ptr<av_pixel_buf_t> pixel_buffer;
  };

  struct temp_retain_av_img_t {
    std::shared_ptr<av_sample_buf_t> sample_buffer;
    std::shared_ptr<av_pixel_buf_t> pixel_buffer;
    uint8_t *data;

    temp_retain_av_img_t(
      std::shared_ptr<av_sample_buf_t> sb,
      std::shared_ptr<av_pixel_buf_t> pb,
      uint8_t *dt
    ):
        sample_buffer(std::move(sb)),
        pixel_buffer(std::move(pb)),
        data(dt) {
    }
  };

  namespace macos {
    bool configure_pyrowave_display(display_t &disp, int width, int height, OSType pixel_format, bool hdr, bool rec709_sdr = false);
  }
}  // namespace platf
