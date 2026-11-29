/**
 * @file src/platform/macos/microphone.mm
 * @brief Definitions for microphone capture on macOS.
 */
// standard includes
#include <chrono>
#include <string>

// local includes
#include "src/config.h"
#include "src/logging.h"
#include "src/platform/common.h"
#include "src/platform/macos/av_audio.h"
#include "src/platform/macos/av_audio_policy.h"
#include "src/platform/macos/misc.h"

namespace platf {
  using namespace std::literals;

  namespace {
    constexpr auto kCoreAudioSetupTimeout = std::chrono::milliseconds {3000};
    constexpr auto kCoreAudioTeardownTimeout = std::chrono::milliseconds {2000};
    constexpr std::int64_t kAudioSampleWaitSliceNs = 500LL * NSEC_PER_MSEC;
    constexpr auto kAudioTimeoutLogInterval = std::chrono::seconds {5};

    av_audio_policy::coreaudio_call_guard_t &coreaudio_guard() {
      return av_audio_policy::shared_coreaudio_guard();
    }
  }  // namespace

  struct av_mic_t: public mic_t {
    AVAudio *av_audio_capture {};
    std::chrono::steady_clock::time_point last_sample_time {std::chrono::steady_clock::now()};
    std::chrono::steady_clock::time_point last_timeout_log {std::chrono::steady_clock::now()};

    ~av_mic_t() override {
      AVAudio *capture = av_audio_capture;
      av_audio_capture = nullptr;
      if (!capture) {
        return;
      }

      // Bound CoreAudio teardown so an unresponsive coreaudiod cannot deadlock
      // session::audio join and trip the 10-second fatal teardown watchdog.
      const auto res = coreaudio_guard().run_bounded(
        kCoreAudioTeardownTimeout,
        /*skip_if_blocked=*/false,
        [capture]() -> bool {
          @autoreleasepool {
            [capture release];
          }
          return true;
        }
      );
      if (res.status == av_audio_policy::bounded_call_status_e::timed_out) {
        BOOST_LOG(warning)
          << "macOS audio teardown timed out after "sv << kCoreAudioTeardownTimeout.count()
          << "ms (coreaudiod unresponsive); detaching cleanup so session shutdown completes safely."sv;
      }
    }

    capture_e sample(std::vector<float> &sample_in) override {
      const uint32_t neededBytes = static_cast<uint32_t>(sample_in.size() * sizeof(float));
      uint8_t *dst = reinterpret_cast<uint8_t *>(sample_in.data());

      uint32_t remaining = neededBytes;

      while (remaining > 0) {
        uint32_t avail = 0;
        void *tail = TPCircularBufferTail(&av_audio_capture->audioSampleBuffer, &avail);

        if (avail == 0) {
          // Wait in short slices so session disconnect wakes up promptly instead of
          // burning up to 5s of the 10s teardown watchdog budget.
          dispatch_time_t timeout = dispatch_time(DISPATCH_TIME_NOW, kAudioSampleWaitSliceNs);
          if (dispatch_semaphore_wait(av_audio_capture->audioSemaphore, timeout) != 0) {
            const auto now = std::chrono::steady_clock::now();
            if (now - last_sample_time >= kAudioTimeoutLogInterval && now - last_timeout_log >= kAudioTimeoutLogInterval) {
              BOOST_LOG(warning) << "Audio sample timeout - no audio data received within 5 seconds"sv;
              last_timeout_log = now;
            }

            // Fill with silence and return to let audio::capture() check shutdown_event
            std::fill(sample_in.begin(), sample_in.end(), 0.0f);
            return capture_e::timeout;
          }
          continue;
        }

        const uint32_t toCopy = (avail < remaining) ? avail : remaining;
        std::memcpy(dst, tail, toCopy);

        TPCircularBufferConsume(&av_audio_capture->audioSampleBuffer, toCopy);

        dst += toCopy;
        remaining -= toCopy;
        last_sample_time = std::chrono::steady_clock::now();
      }

      return capture_e::ok;
    }
  };

  struct macos_audio_control_t: public audio_control_t {
  public:
    int set_sink(const std::string &sink) override {
      BOOST_LOG(warning) << "audio_control_t::set_sink() unimplemented: "sv << sink;
      return 0;
    }

    std::unique_ptr<mic_t> microphone(const std::uint8_t *mapping, int channels, std::uint32_t sample_rate, std::uint32_t frame_size, bool continuous_audio, bool host_audio_enabled) override {
      @autoreleasepool {
        if (is_loginwindow_session()) {
          BOOST_LOG(info) << "Skipping system audio tap in pre-login LoginWindow session."sv;
          return nullptr;
        }

        if (coreaudio_guard().has_blocked_calls()) {
          BOOST_LOG(warning)
            << "Skipping macOS audio setup while a previous CoreAudio call is still blocked ("sv
            << coreaudio_guard().blocked_count() << " in flight); continuing stream without audio."sv;
          return nullptr;
        }

        AVAudio *capture = [[AVAudio alloc] init];
        capture.hostAudioEnabled = host_audio_enabled ? YES : NO;
        BOOST_LOG(debug) << "Set hostAudioEnabled to: "sv << (host_audio_enabled ? "YES" : "NO");

        const std::string configured_sink = config::audio.sink;
        if (configured_sink.empty()) {
          BOOST_LOG(info) << "Using macOS system audio tap for capture."sv;
          BOOST_LOG(info) << "Sample rate: "sv << sample_rate << ", Frame size: "sv << frame_size << ", Channels: "sv << channels;
        } else {
          BOOST_LOG(info) << "Using configured audio sink "sv << configured_sink << " for capture."sv;
        }

        // Run CoreAudio/AVFoundation setup with a bounded timeout so an unresponsive
        // coreaudiod degrades gracefully to silent/no-audio streaming instead of wedging
        // session::audio and tripping the fatal teardown watchdog.
        const auto res = coreaudio_guard().run_bounded(
          kCoreAudioSetupTimeout,
          /*skip_if_blocked=*/true,
          [capture, configured_sink, sample_rate, frame_size, channels]() -> bool {
            @autoreleasepool {
              int rc = -1;
              if (configured_sink.empty()) {
                rc = [capture setupSystemTap:sample_rate frameSize:frame_size channels:static_cast<UInt8>(channels)];
                if (rc != 0) {
                  BOOST_LOG(error) << "Failed to setup system audio tap."sv;
                }
              } else {
                NSString *sinkName = [NSString stringWithUTF8String:configured_sink.c_str()];
                AVCaptureDevice *device = [AVAudio findMicrophone:sinkName];
                if (device == nullptr) {
                  BOOST_LOG(error) << "opening microphone '"sv << configured_sink << "' failed. Please set a valid input source in the Sunshine config."sv;
                  BOOST_LOG(error) << "Available inputs:"sv;
                  for (NSString *name in [AVAudio microphoneNames]) {
                    BOOST_LOG(error) << "\t"sv << [name UTF8String];
                  }
                } else {
                  rc = [capture setupMicrophone:device sampleRate:sample_rate frameSize:frame_size channels:static_cast<UInt8>(channels)];
                  if (rc != 0) {
                    BOOST_LOG(error) << "Failed to setup microphone."sv;
                  }
                }
              }
              if (rc != 0) {
                [capture release];
                return false;
              }
              return true;
            }
          },
          [capture](bool work_succeeded) {
            if (work_succeeded) {
              @autoreleasepool {
                BOOST_LOG(info) << "Late macOS audio setup finished after timeout; releasing orphaned audio capture."sv;
                [capture release];
              }
            }
          }
        );

        if (res.status == av_audio_policy::bounded_call_status_e::skipped_blocked) {
          [capture release];
          BOOST_LOG(warning) << "Skipping macOS audio setup while CoreAudio is blocked; continuing stream without audio."sv;
          return nullptr;
        }

        if (res.status == av_audio_policy::bounded_call_status_e::timed_out) {
          BOOST_LOG(warning)
            << "macOS audio setup timed out after "sv << kCoreAudioSetupTimeout.count()
            << "ms (coreaudiod unresponsive); continuing stream without audio."sv;
          return nullptr;
        }

        if (!res.ok) {
          return nullptr;
        }

        auto mic = std::make_unique<av_mic_t>();
        mic->av_audio_capture = capture;
        return mic;
      }
    }

    bool is_sink_available(const std::string &sink) override {
      BOOST_LOG(warning) << "audio_control_t::is_sink_available() unimplemented: "sv << sink;
      return true;
    }

    std::optional<sink_t> sink_info() override {
      sink_t sink;

      return sink;
    }
  };

  std::unique_ptr<audio_control_t> audio_control() {
    return std::make_unique<macos_audio_control_t>();
  }
}  // namespace platf
