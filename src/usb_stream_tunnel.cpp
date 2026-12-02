/**
 * @file src/usb_stream_tunnel.cpp
 * @brief Native macOS usbmuxd USB wired streaming tunnel for VoidLink clients.
 */
#include "usb_stream_tunnel.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <charconv>
#include <chrono>
#include <cstring>
#include <fcntl.h>
#include <memory>
#include <poll.h>
#include <sstream>
#include <stdexcept>
#include <string>
#include <string_view>
#include <sys/socket.h>
#include <thread>
#include <unistd.h>
#include <unordered_map>
#include <utility>

#include <boost/asio.hpp>
#include <boost/property_tree/ptree.hpp>
#include <boost/property_tree/xml_parser.hpp>
#include <nlohmann/json.hpp>
#include <pthread.h>
#ifdef __APPLE__
  #include <pthread/qos.h>
#endif

#ifndef SUNSHINE_TESTS
  #include "logging.h"
#endif

namespace usb_stream_tunnel {
  namespace {
    void set_usb_thread_name(const char *name) {
#ifdef __APPLE__
      (void) ::pthread_setname_np(name);
#else
      (void) name;
#endif
    }

    void set_usb_thread_priority() {
#ifdef __APPLE__
      (void) ::pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
#endif
    }
    namespace asio = boost::asio;
    namespace pt = boost::property_tree;
    using asio::ip::tcp;
    using asio::ip::udp;
    using mux_protocol = asio::local::stream_protocol;
    using mux_socket = mux_protocol::socket;
    using boost::system::error_code;
    using namespace std::chrono_literals;
    using namespace std::literals;

    constexpr unsigned app_port = 41849;
    constexpr std::size_t max_datagram = 65507;
    constexpr std::size_t max_channels = 32;
    constexpr unsigned direct_video_service = 7;
    constexpr std::size_t max_video_queue = 2 * 1024 * 1024;
    constexpr std::size_t max_raw_video_queue = 16 * 1024 * 1024 + 64 * 1024;

    std::mutex video_offers_mutex;
    std::unordered_map<std::string, std::weak_ptr<video_channel>> video_offers;

    std::mutex wake_pipe_mutex;
    int wake_pipe_write_fd = -1;

    struct wake_pipe_guard_t {
      int fds[2] {-1, -1};

      wake_pipe_guard_t() {
        if (::pipe(fds) == 0) {
          for (int fd : fds) {
            const int fl = ::fcntl(fd, F_GETFL, 0);
            if (fl >= 0) {
              (void) ::fcntl(fd, F_SETFL, fl | O_NONBLOCK);
            }
            (void) ::fcntl(fd, F_SETFD, FD_CLOEXEC);
          }
          std::lock_guard lock {wake_pipe_mutex};
          wake_pipe_write_fd = fds[1];
        }
      }

      ~wake_pipe_guard_t() {
        {
          std::lock_guard lock {wake_pipe_mutex};
          if (wake_pipe_write_fd == fds[1]) {
            wake_pipe_write_fd = -1;
          }
        }
        if (fds[0] >= 0) ::close(fds[0]);
        if (fds[1] >= 0) ::close(fds[1]);
      }

      void drain() const {
        if (fds[0] < 0) return;
        char buf[64];
        while (::read(fds[0], buf, sizeof(buf)) > 0) {}
      }
    };

    bool poll_readable(int fd, int wake_fd, int timeout_ms) {
      struct pollfd pfds[2] {};
      nfds_t nfds = 0;
      if (fd >= 0) {
        pfds[nfds++] = {fd, POLLIN, 0};
      }
      if (wake_fd >= 0) {
        pfds[nfds++] = {wake_fd, POLLIN, 0};
      }
      if (nfds == 0) {
        return false;
      }
      const int rc = ::poll(pfds, nfds, timeout_ms);
      return rc > 0 && fd >= 0 && (pfds[0].revents & (POLLIN | POLLHUP | POLLERR)) != 0;
    }

    template<typename Socket>
    void disable_sigpipe(Socket &socket) {
#ifdef SO_NOSIGPIPE
      const int one = 1;
      (void) ::setsockopt(socket.native_handle(), SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#else
      (void) socket;
#endif
    }

    bool would_block(const error_code &error) {
      return error == asio::error::would_block || error == asio::error::try_again;
    }

    // Short management and bulk USB writes run off the main network threads with a bounded deadline.
    void transfer(
      mux_socket &socket,
      char *bytes,
      std::size_t size,
      bool writing,
      const util::stop_token &stop,
      const video_channel *video = nullptr
    ) {
      const auto deadline = std::chrono::steady_clock::now() + 3s;
      while (size > 0) {
        if (stop.stop_requested() || (video && !video->active()) || std::chrono::steady_clock::now() >= deadline) {
          throw std::runtime_error("USB transfer timed out");
        }
        error_code error;
        const auto count = writing ? socket.write_some(asio::buffer(bytes, size), error) :
                                     socket.read_some(asio::buffer(bytes, size), error);
        if (would_block(error)) {
          struct pollfd pfd {socket.native_handle(), static_cast<short>(writing ? POLLOUT : POLLIN), 0};
          (void) ::poll(&pfd, 1, 2);
          continue;
        }
        if (error || count == 0) {
          throw std::runtime_error("USB connection closed");
        }
        bytes += count;
        size -= count;
      }
    }

    // Scatter-gather USB write for a small inline frame header plus a zero-copy moved payload.
    void transfer_iov(
      mux_socket &socket,
      const char *part1,
      std::size_t size1,
      const char *part2,
      std::size_t size2,
      const util::stop_token &stop,
      const video_channel *video = nullptr
    ) {
      const auto deadline = std::chrono::steady_clock::now() + 3s;
      while (size1 + size2 > 0) {
        if (stop.stop_requested() || (video && !video->active()) || std::chrono::steady_clock::now() >= deadline) {
          throw std::runtime_error("USB transfer timed out");
        }
        error_code error;
        std::size_t count = 0;
        if (size1 > 0 && size2 > 0) {
          const std::array<asio::const_buffer, 2> bufs {
            asio::buffer(part1, size1),
            asio::buffer(part2, size2),
          };
          count = socket.write_some(bufs, error);
        } else if (size1 > 0) {
          count = socket.write_some(asio::buffer(part1, size1), error);
        } else {
          count = socket.write_some(asio::buffer(part2, size2), error);
        }
        if (would_block(error)) {
          struct pollfd pfd {socket.native_handle(), POLLOUT, 0};
          (void) ::poll(&pfd, 1, 2);
          continue;
        }
        if (error || count == 0) {
          throw std::runtime_error("USB connection closed");
        }
        const std::size_t from1 = std::min(count, size1);
        if (from1 > 0) {
          part1 += from1;
          size1 -= from1;
        }
        const std::size_t from2 = count - from1;
        if (from2 > 0) {
          part2 += from2;
          size2 -= from2;
        }
      }
    }

    std::uint32_t get_u32(const char *bytes) {
      std::uint32_t value = 0;
      for (unsigned i = 0; i < 4; ++i) {
        value |= std::uint32_t(static_cast<unsigned char>(bytes[i])) << (8 * i);
      }
      return value;
    }

    pt::ptree read_mux_plist_frame(mux_socket &socket, const util::stop_token &stop) {
      std::array<char, 16> header {};
      transfer(socket, header.data(), header.size(), false, stop);
      const auto size = get_u32(header.data());
      if (size < header.size() || size > 256 * 1024) {
        throw std::runtime_error("Invalid usbmux frame size");
      }
      std::string body(size - header.size(), '\0');
      if (!body.empty()) {
        transfer(socket, body.data(), body.size(), false, stop);
      }
      pt::ptree parsed;
      std::istringstream stream {body};
      pt::read_xml(stream, parsed, pt::xml_parser::trim_whitespace);
      return parsed.get_child("plist.dict");
    }

    const pt::ptree *plist_value(const pt::ptree &dict, std::string_view name) {
      for (auto it = dict.begin(); it != dict.end(); ++it) {
        if (it->first == "key" && it->second.data() == name) {
          ++it;
          return it == dict.end() ? nullptr : &it->second;
        }
      }
      return nullptr;
    }

    mux_socket open_mux(asio::io_context &io, const std::string &mux_socket_path) {
      mux_socket socket {io};
      socket.connect(mux_protocol::endpoint {mux_socket_path});
      disable_sigpipe(socket);
      socket.non_blocking(true);
      return socket;
    }

    pt::ptree mux_request(
      mux_socket &socket,
      std::string_view command,
      const std::string &extra,
      const util::stop_token &stop
    ) {
      std::string body =
        "<plist version=\"1.0\"><dict><key>MessageType</key><string>" + std::string(command) +
        "</string><key>ProgName</key><string>Vibepollo</string>"
        "<key>kLibUSBMuxVersion</key><integer>3</integer>" +
        extra + "</dict></plist>";
      std::array<char, 16> header {};
      auto put = [&](unsigned offset, std::uint32_t value) {
        for (unsigned i = 0; i < 4; ++i) {
          header[offset + i] = static_cast<char>(value >> (8 * i));
        }
      };
      put(0, static_cast<std::uint32_t>(header.size() + body.size()));
      put(4, 1);
      put(8, 8);
      put(12, 1);
      transfer(socket, header.data(), header.size(), true, stop);
      transfer(socket, body.data(), body.size(), true, stop);
      transfer(socket, header.data(), header.size(), false, stop);
      const auto size = get_u32(header.data());
      const auto type = get_u32(header.data() + 8);
      if (size < header.size() || size > 256 * 1024 || get_u32(header.data() + 12) != 1) {
        throw std::runtime_error("Invalid usbmux response");
      }
      body.resize(size - header.size());
      transfer(socket, body.data(), body.size(), false, stop);
      if (type == 1 && command == "Connect" && body.size() == 4 && get_u32(body.data()) == 0) {
        pt::ptree response;
        response.push_back({"key", pt::ptree("Number")});
        response.push_back({"integer", pt::ptree("0")});
        return response;
      }
      if (type != 8) {
        throw std::runtime_error("Unexpected usbmux response type");
      }
      std::istringstream input {body};
      pt::ptree response;
      pt::read_xml(input, response, pt::xml_parser::trim_whitespace);
      return std::move(response.get_child("plist.dict"));
    }

    mux_socket connect_device(
      asio::io_context &io,
      const std::string &mux_socket_path,
      unsigned device,
      const util::stop_token &stop
    ) {
      auto socket = open_mux(io, mux_socket_path);
      constexpr auto port = ((app_port & 255U) << 8) | (app_port >> 8);
      const auto reply = mux_request(
        socket,
        "Connect",
        "<key>DeviceID</key><integer>" + std::to_string(device) +
          "</integer><key>PortNumber</key><integer>" + std::to_string(port) + "</integer>",
        stop
      );
      const auto *result = plist_value(reply, "Number");
      if (!result || result->get_value<int>(-1) != 0) {
        throw std::runtime_error("iPad USB tunnel listener unavailable");
      }
      return socket;
    }

    void send_header(mux_socket &socket, const nlohmann::json &header, const util::stop_token &stop) {
      const auto text = header.dump(-1, ' ', false, nlohmann::json::error_handler_t::replace);
      if (text.empty() || text.size() > 8192) {
        throw std::runtime_error("USB tunnel header too large");
      }
      std::array<char, 2> length {
        static_cast<char>(text.size() >> 8),
        static_cast<char>(text.size()),
      };
      std::string payload;
      payload.reserve(2 + text.size());
      payload.append(length.data(), length.size());
      payload.append(text);
      transfer(socket, payload.data(), payload.size(), true, stop);
    }

    template<typename LocalSocket>
    class relay_lifetime {
    public:
      relay_lifetime(asio::io_context &io, mux_socket &usb, LocalSocket &local, util::stop_token stop):
          timer_ {io},
          usb_ {usb},
          local_ {local},
          stop_ {std::move(stop)} {
        check_stop();
      }

      void close() {
        if (closed_) {
          return;
        }
        closed_ = true;
        error_code ignored;
        timer_.cancel();
        usb_.close(ignored);
        local_.close(ignored);
      }

    private:
      void check_stop() {
        timer_.expires_after(100ms);
        timer_.async_wait([this](error_code error) {
          if (error) {
            return;
          }
          if (stop_.stop_requested()) {
            close();
          } else {
            check_stop();
          }
        });
      }

      asio::steady_timer timer_;
      mux_socket &usb_;
      LocalSocket &local_;
      util::stop_token stop_;
      bool closed_ = false;
    };

    void relay_tcp(asio::io_context &io, mux_socket &usb, tcp::socket &local, util::stop_token stop) {
      std::array<char, 64 * 1024> to_local {};
      std::array<char, 64 * 1024> to_usb {};
      relay_lifetime lifetime {io, usb, local, std::move(stop)};
      unsigned ended = 0;

      std::function<void()> pump_usb_to_local;
      std::function<void()> pump_local_to_usb;

      pump_usb_to_local = [&]() {
        usb.async_read_some(asio::buffer(to_local), [&](error_code error, std::size_t size) {
          if (error == asio::error::eof) {
            error_code ignored;
            local.shutdown(tcp::socket::shutdown_send, ignored);
            if (++ended == 2) {
              lifetime.close();
            }
            return;
          }
          if (error || size == 0) {
            lifetime.close();
            return;
          }
          asio::async_write(local, asio::buffer(to_local.data(), size), [&](error_code write_error, std::size_t) {
            if (write_error) {
              lifetime.close();
            } else {
              pump_usb_to_local();
            }
          });
        });
      };

      pump_local_to_usb = [&]() {
        local.async_read_some(asio::buffer(to_usb), [&](error_code error, std::size_t size) {
          if (error == asio::error::eof) {
            error_code ignored;
            usb.shutdown(mux_socket::shutdown_send, ignored);
            if (++ended == 2) {
              lifetime.close();
            }
            return;
          }
          if (error || size == 0) {
            lifetime.close();
            return;
          }
          asio::async_write(usb, asio::buffer(to_usb.data(), size), [&](error_code write_error, std::size_t) {
            if (write_error) {
              lifetime.close();
            } else {
              pump_local_to_usb();
            }
          });
        });
      };

      pump_usb_to_local();
      pump_local_to_usb();
      io.run();
    }

    void relay_udp(asio::io_context &io, mux_socket &usb, udp::socket &local, util::stop_token stop) {
      set_usb_thread_priority();
      std::array<unsigned char, 2> header {};
      std::array<char, max_datagram> to_local {};
      std::array<char, max_datagram + 2> to_usb {};
      relay_lifetime lifetime {io, usb, local, std::move(stop)};

      std::function<void()> receive_usb;
      std::function<void()> receive_local;

      receive_usb = [&]() {
        asio::async_read(usb, asio::buffer(header), [&](error_code error, std::size_t) {
          if (error) {
            lifetime.close();
            return;
          }
          const auto size = (std::size_t(header[0]) << 8) | header[1];
          if (size > to_local.size()) {
            lifetime.close();
            return;
          }
          asio::async_read(usb, asio::buffer(to_local.data(), size), [&, size](error_code read_error, std::size_t) {
            if (read_error) {
              lifetime.close();
              return;
            }
            local.async_send(asio::buffer(to_local.data(), size), [&](error_code send_error, std::size_t) {
              if (send_error) {
                lifetime.close();
              } else {
                receive_usb();
              }
            });
          });
        });
      };

      receive_local = [&]() {
        local.async_receive(asio::buffer(to_usb.data() + 2, max_datagram), [&](error_code error, std::size_t size) {
          if (error) {
            lifetime.close();
            return;
          }
          to_usb[0] = static_cast<char>(size >> 8);
          to_usb[1] = static_cast<char>(size);
          asio::async_write(usb, asio::buffer(to_usb.data(), size + 2), [&](error_code write_error, std::size_t) {
            if (write_error) {
              lifetime.close();
            } else {
              receive_local();
            }
          });
        });
      };

      receive_usb();
      receive_local();
      io.run();
    }

    void run_video(
      util::stop_token stop,
      const std::string &mux_socket_path,
      unsigned device,
      const std::string &session,
      std::uint32_t id,
      const std::string &token
    ) {
      set_usb_thread_name("usb::video");
      set_usb_thread_priority();
      asio::io_context io;
      auto usb = connect_device(io, mux_socket_path, device, stop);
      const int sndbuf = 2 * 1024 * 1024;
      (void) ::setsockopt(usb.native_handle(), SOL_SOCKET, SO_SNDBUF, &sndbuf, sizeof(sndbuf));

      auto channel = std::make_shared<video_channel>();
      {
        std::lock_guard lock {video_offers_mutex};
        if (!video_offers.emplace(token, channel).second) {
          return;
        }
      }
      try {
        send_header(usb, {{"type", "video"}, {"session", session}, {"id", id}, {"token", token}}, stop);
        const auto expires = std::chrono::steady_clock::now() + 120s;
        // VoidLink sends a single 'V' byte once moonlight-common-c's video receive thread starts.
        while (!stop.stop_requested() && channel->active() && std::chrono::steady_clock::now() < expires) {
          char start = 0;
          error_code error;
          const auto count = usb.read_some(asio::buffer(&start, 1), error);
          if (would_block(error)) {
            std::this_thread::sleep_for(5ms);
            continue;
          }
          if (error || count != 1 || start != 'V' || !channel->claimed.load()) {
            break;
          }
          channel->reader_started();
          video_channel::frame_batch_t batch;
          while (!stop.stop_requested() && channel->active()) {
            if (channel->next_batch(batch)) {
              transfer_iov(usb, batch.header.data(), batch.header_size, batch.payload_data(), batch.payload_size(), stop, channel.get());
            } else {
              char byte = 0;
              const auto peeked = usb.receive(asio::buffer(&byte, 1), asio::socket_base::message_peek, error);
              if (!would_block(error) && (error || peeked == 0)) {
                break;
              }
            }
          }
          break;
        }
      } catch (const std::exception &) {
        // Writer closed or timed out locally for this USB video stream.
      }
      channel->close();
      std::lock_guard lock {video_offers_mutex};
      video_offers.erase(token);
    }

    void run_channel(
      util::stop_token stop,
      const std::string &mux_socket_path,
      unsigned device,
      const std::string &session,
      std::uint32_t channel,
      unsigned service,
      const asio::ip::address &local,
      const ports_t &ports
    ) {
      set_usb_thread_name("usb::channel");
      asio::io_context io;
      const nlohmann::json header {{"type", "channel"}, {"session", session}, {"id", channel}};
      if (service < 3) {
        tcp::socket endpoint {io};
        endpoint.connect({local, ports[service]});
        disable_sigpipe(endpoint);
        endpoint.set_option(tcp::no_delay(true));
        auto usb = connect_device(io, mux_socket_path, device, stop);
        send_header(usb, header, stop);
        relay_tcp(io, usb, endpoint, std::move(stop));
      } else {
        udp::socket endpoint {io};
        endpoint.connect({local, ports[service]});
        auto usb = connect_device(io, mux_socket_path, device, stop);
        send_header(usb, header, stop);
        relay_udp(io, usb, endpoint, std::move(stop));
      }
    }

    struct worker_t {
      std::shared_ptr<std::atomic_bool> done;
      util::jthread thread;

      template<class Work>
      explicit worker_t(Work work):
          done {std::make_shared<std::atomic_bool>(false)},
          thread {[completion = done, work = std::move(work)](util::stop_token stop) mutable {
            try {
              work(stop);
            } catch (const std::exception &) {
              // USB or local endpoint closed.
            }
            completion->store(true, std::memory_order_release);
          }} {}
    };

    void run_device(
      util::stop_token stop,
      std::string mux_socket_path,
      unsigned device,
      std::string session,
      std::string host_id,
      std::string host_name,
      asio::ip::address local,
      ports_t ports,
      std::function<std::string()> make_session
    ) {
      set_usb_thread_name("usb::device");
      asio::io_context io;
      auto control = connect_device(io, mux_socket_path, device, stop);
      send_header(
        control,
        {
          {"type", "offer"},
          {"session", session},
          {"hostId", host_id},
          {"hostName", host_name},
          {"ports", ports},
          {"directVideo", true},
        },
        stop
      );
#ifndef SUNSHINE_TESTS
      BOOST_LOG(info) << "Offered USB wired stream tunnel to VoidLink on USB device "sv << device;
#endif

      std::unordered_map<std::uint32_t, worker_t> channels;
      std::string commands;
      std::array<char, 1024> buffer {};
      error_code read_error;
      std::size_t count = 0;
      bool completed = false;
      auto read_command = [&]() {
        completed = false;
        control.async_read_some(asio::buffer(buffer), [&](error_code error, std::size_t size) {
          read_error = error;
          count = size;
          completed = true;
        });
      };
      read_command();
      while (!stop.stop_requested()) {
        io.run_for(100ms);
        io.restart();
        std::erase_if(channels, [](const auto &entry) {
          return entry.second.done->load(std::memory_order_acquire);
        });
        if (!completed) {
          continue;
        }
        if (read_error || count == 0) {
          break;
        }
        commands.append(buffer.data(), count);
        for (std::size_t newline; (newline = commands.find('\n')) != std::string::npos;) {
          auto line = commands.substr(0, newline);
          if (!line.empty() && line.back() == '\r') {
            line.pop_back();
          }
          commands.erase(0, newline + 1);
          if (!line.starts_with("OPEN ") || line.size() > 32) {
            return;
          }
          std::uint32_t id = 0;
          unsigned service = 0;
          const auto *end = line.data() + line.size();
          const auto id_result = std::from_chars(line.data() + 5, end, id);
          if (id_result.ec != std::errc {} || id == 0 || id_result.ptr == end || *id_result.ptr != ' ') {
            return;
          }
          const auto service_result = std::from_chars(id_result.ptr + 1, end, service);
          if (service_result.ec != std::errc {} || service_result.ptr != end || service > direct_video_service) {
            return;
          }
          if (channels.size() >= max_channels || channels.contains(id)) {
            continue;
          }
          if (service == direct_video_service) {
            auto token = make_session();
            channels.try_emplace(id, [mux_socket_path, device, session, id, token = std::move(token)](util::stop_token channel_stop) {
              run_video(channel_stop, mux_socket_path, device, session, id, token);
            });
          } else {
            channels.try_emplace(id, [mux_socket_path, device, session, id, service, local, ports](util::stop_token channel_stop) {
              run_channel(channel_stop, mux_socket_path, device, session, id, service, local, ports);
            });
          }
        }
        if (commands.size() > 32) {
          break;
        }
        read_command();
      }
#ifndef SUNSHINE_TESTS
      BOOST_LOG(info) << "Closed USB wired stream tunnel for USB device "sv << device;
#endif
    }
  }  // namespace

  bool video_channel::enqueue(std::vector<char> batch) {
    std::lock_guard lock {mutex_};
    if (closed_ || batch.empty()) {
      return false;
    }
    if (batch.size() > max_video_queue - queued_bytes_) {
      closed_ = true;
      queue_.clear();
      queued_bytes_ = 0;
      ready_.notify_all();
      return false;
    }
    frame_batch_t entry;
    entry.char_payload = std::move(batch);
    queued_bytes_ += entry.total_size();
    queue_.push_back(std::move(entry));
    ready_.notify_one();
    return true;
  }

  bool video_channel::enqueue_latest_batch(frame_batch_t &&entry) {
    const std::size_t total_size = entry.total_size();
    std::lock_guard lock {mutex_};
    if (closed_ || total_size == 0 || total_size > max_raw_video_queue) {
      return false;
    }
    // Intra-only raw frames (ProRes / PyroWave) are self-contained: keep at most 1 latest waiting
    // frame behind the frame actively being written so USB backpressure never adds queue latency.
    std::uint64_t dropped = 0;
    while (!queue_.empty() && (queue_.size() >= 1 || total_size > max_raw_video_queue - queued_bytes_)) {
      queued_bytes_ -= queue_.front().total_size();
      queue_.pop_front();
      ++dropped;
    }
    if (dropped > 0) {
      dropped_frames_.fetch_add(dropped, std::memory_order_relaxed);
    }
    queued_bytes_ += total_size;
    queue_.push_back(std::move(entry));
    ready_.notify_one();
    return true;
  }

  bool video_channel::enqueue_latest(std::vector<char> batch) {
    frame_batch_t entry;
    entry.char_payload = std::move(batch);
    return enqueue_latest_batch(std::move(entry));
  }

  bool video_channel::enqueue_latest(const void *header, std::size_t header_size, std::vector<std::uint8_t> payload) {
    if (header_size > frame_batch_t::max_header_size || (header_size > 0 && !header)) {
      return false;
    }
    frame_batch_t entry;
    if (header_size > 0) {
      std::memcpy(entry.header.data(), header, header_size);
      entry.header_size = header_size;
    }
    entry.byte_payload = std::move(payload);
    return enqueue_latest_batch(std::move(entry));
  }

  bool video_channel::enqueue_latest(
    const void *header,
    std::size_t header_size,
    std::shared_ptr<const void> owner,
    const void *payload,
    std::size_t payload_size
  ) {
    if (header_size > frame_batch_t::max_header_size || (header_size > 0 && !header) || !owner || !payload || payload_size == 0) {
      return false;
    }
    frame_batch_t entry;
    if (header_size > 0) {
      std::memcpy(entry.header.data(), header, header_size);
      entry.header_size = header_size;
    }
    entry.external_owner = std::move(owner);
    entry.external_data = static_cast<const char *>(payload);
    entry.external_size = payload_size;
    return enqueue_latest_batch(std::move(entry));
  }

  bool video_channel::next_batch(frame_batch_t &batch) {
    std::unique_lock lock {mutex_};
    ready_.wait_for(lock, 100ms, [&] {
      return closed_ || !queue_.empty();
    });
    if (closed_ || queue_.empty()) {
      return false;
    }
    batch = std::move(queue_.front());
    queued_bytes_ -= batch.total_size();
    queue_.pop_front();
    return true;
  }

  bool video_channel::next_batch(std::vector<char> &batch) {
    frame_batch_t entry;
    if (!next_batch(entry)) {
      return false;
    }
    if (entry.header_size == 0 && entry.byte_payload.empty() && entry.external_size == 0) {
      batch = std::move(entry.char_payload);
      return true;
    }
    batch.resize(entry.total_size());
    if (entry.header_size > 0) {
      std::memcpy(batch.data(), entry.header.data(), entry.header_size);
    }
    const std::size_t psize = entry.payload_size();
    if (psize > 0) {
      std::memcpy(batch.data() + entry.header_size, entry.payload_data(), psize);
    }
    return true;
  }

  bool video_channel::active() const {
    std::lock_guard lock {mutex_};
    return !closed_;
  }

  bool video_channel::wait_for_reader(std::chrono::milliseconds timeout) {
    std::unique_lock lock {mutex_};
    ready_.wait_for(lock, timeout, [&] {
      return closed_ || reader_started_;
    });
    return reader_started_ && !closed_;
  }

  void video_channel::reader_started() {
    std::lock_guard lock {mutex_};
    reader_started_ = true;
    ready_.notify_all();
  }

  std::uint64_t video_channel::take_dropped_frames() {
    return dropped_frames_.exchange(0, std::memory_order_relaxed);
  }

  void video_channel::close() {
    std::lock_guard lock {mutex_};
    closed_ = true;
    queue_.clear();
    queued_bytes_ = 0;
    ready_.notify_all();
  }

  std::shared_ptr<video_channel> claim_video(std::string_view token) {
    if (token.size() != 36) {
      return {};
    }
    std::lock_guard lock {video_offers_mutex};
    const auto entry = video_offers.find(std::string(token));
    if (entry == video_offers.end()) {
      return {};
    }
    auto channel = entry->second.lock();
    video_offers.erase(entry);
    if (!channel || !channel->active()) {
      return {};
    }
    channel->claimed.store(true);
    return channel;
  }

  bool append_video_datagram(std::vector<char> &batch, std::string_view prefix, std::string_view payload) {
    if (payload.empty() || payload.size() > max_datagram || prefix.size() > max_datagram - payload.size()) {
      return false;
    }
    const auto size = prefix.size() + payload.size();
    batch.push_back(static_cast<char>(size >> 8));
    batch.push_back(static_cast<char>(size));
    if (!prefix.empty()) {
      batch.insert(batch.end(), prefix.begin(), prefix.end());
    }
    batch.insert(batch.end(), payload.begin(), payload.end());
    return true;
  }

  void wake_shutdown() {
    std::lock_guard lock {wake_pipe_mutex};
    if (wake_pipe_write_fd >= 0) {
      const char byte = 1;
      (void) ::write(wake_pipe_write_fd, &byte, 1);
    }
  }

  void run(
    util::stop_token stop,
    std::string host_id,
    std::string host_name,
    std::string local_address,
    ports_t ports,
    std::function<std::string()> make_session,
    std::string mux_socket_path
  ) {
    set_usb_thread_name("usb::discover");
    error_code error;
    const auto local = asio::ip::make_address(local_address, error);
    if (error || local.is_unspecified() || local.is_multicast() || mux_socket_path.empty()) {
      return;
    }

    wake_pipe_guard_t wake_pipe;
    std::unordered_map<unsigned, worker_t> devices;
    std::unordered_map<unsigned, std::chrono::steady_clock::time_point> retry_after;
    asio::io_context reusable_io;

    const auto spawn_device_if_ready = [&](unsigned id, std::chrono::steady_clock::time_point now) {
      if (!id || devices.size() >= 8 || devices.contains(id)) {
        return;
      }
      if (const auto it = retry_after.find(id); it != retry_after.end() && now < it->second) {
        return;
      }
      auto session = make_session();
      devices.try_emplace(
        id,
        [mux_socket_path, id, session = std::move(session), host_id, host_name, local, ports, make_session](util::stop_token device_stop) {
          run_device(device_stop, mux_socket_path, id, session, host_id, host_name, local, ports, make_session);
        }
      );
    };

    const auto reap_finished_workers = [&](std::chrono::steady_clock::time_point now) {
      for (auto it = devices.begin(); it != devices.end();) {
        if (it->second.done->load(std::memory_order_acquire)) {
          // Back off retries for attached devices without an active VoidLink listener
          // so charging an iPhone/iPad doesn't churn OS threads every second.
          retry_after[it->first] = now + 4s;
          it = devices.erase(it);
        } else {
          ++it;
        }
      }
    };

    bool use_listen_mode = true;
    while (!stop.stop_requested()) {
      reap_finished_workers(std::chrono::steady_clock::now());

      if (use_listen_mode) {
        try {
          auto listen_sock = open_mux(reusable_io, mux_socket_path);
          const auto listen_reply = mux_request(listen_sock, "Listen", {}, stop);
          const auto *num = plist_value(listen_reply, "Number");
          if (!num || num->get_value<int>(-1) != 0) {
            use_listen_mode = false;
            continue;
          }

          std::unordered_map<unsigned, bool> attached_usb_ids;
          while (!stop.stop_requested()) {
            const auto now = std::chrono::steady_clock::now();
            reap_finished_workers(now);
            for (const auto &[id, _] : attached_usb_ids) {
              spawn_device_if_ready(id, now);
            }

            // When no USB iOS device is attached, block indefinitely on the usbmuxd Listen socket
            // and shutdown wake-pipe (0 idle CPU wakeups/sec). When a device is attached, wake
            // every 2s to reap exited workers or retry connecting once VoidLink opens.
            const int wait_ms = attached_usb_ids.empty() ? -1 : 2000;
            const bool readable = poll_readable(listen_sock.native_handle(), wake_pipe.fds[0], wait_ms);
            wake_pipe.drain();
            if (stop.stop_requested()) {
              break;
            }
            if (!readable) {
              continue;
            }

            const auto event = read_mux_plist_frame(listen_sock, stop);
            const auto *msg_type = plist_value(event, "MessageType");
            if (!msg_type) {
              continue;
            }
            if (msg_type->data() == "Attached") {
              const auto *props = plist_value(event, "Properties");
              const auto *connection = props ? plist_value(*props, "ConnectionType") : nullptr;
              const auto *id_field = plist_value(event, "DeviceID");
              if (!id_field && props) {
                id_field = plist_value(*props, "DeviceID");
              }
              const auto id = id_field ? id_field->get_value<unsigned>(0) : 0;
              if (id && connection && connection->data() == "USB") {
                attached_usb_ids[id] = true;
                retry_after.erase(id);
                spawn_device_if_ready(id, std::chrono::steady_clock::now());
              }
            } else if (msg_type->data() == "Detached") {
              const auto *id_field = plist_value(event, "DeviceID");
              const auto id = id_field ? id_field->get_value<unsigned>(0) : 0;
              if (id) {
                attached_usb_ids.erase(id);
                retry_after.erase(id);
                devices.erase(id);
              }
            }
          }
          continue;
        } catch (const std::exception &) {
          // Mock servers (e.g. unit tests) that only implement ListDevices close on Listen;
          // if usbmuxd is temporarily restarting, reconnect after a brief wait.
          if (mux_socket_path != default_mux_socket_path) {
            use_listen_mode = false;
            continue;
          }
        }
        poll_readable(-1, wake_pipe.fds[0], 3000);
        wake_pipe.drain();
        continue;
      }

      // Fallback ListDevices polling path (used only by non-Listen mock servers).
      try {
        auto socket = open_mux(reusable_io, mux_socket_path);
        const auto response = mux_request(socket, "ListDevices", {}, stop);
        const auto *list = plist_value(response, "DeviceList");
        if (list) {
          const auto now = std::chrono::steady_clock::now();
          for (const auto &[type, device] : *list) {
            if (stop.stop_requested() || devices.size() >= 8) {
              break;
            }
            if (type != "dict") {
              continue;
            }
            const auto *props = plist_value(device, "Properties");
            const auto *connection = props ? plist_value(*props, "ConnectionType") : nullptr;
            const auto *id_field = plist_value(device, "DeviceID");
            if (!id_field && props) {
              id_field = plist_value(*props, "DeviceID");
            }
            const auto id = id_field ? id_field->get_value<unsigned>(0) : 0;
            if (!id || !connection || connection->data() != "USB") {
              continue;
            }
            spawn_device_if_ready(id, now);
          }
        }
      } catch (const std::exception &) {
        // usbmuxd may be temporarily restarting or no iPad listener is active yet.
      }
      poll_readable(-1, wake_pipe.fds[0], 1500);
      wake_pipe.drain();
    }
  }

}  // namespace usb_stream_tunnel
