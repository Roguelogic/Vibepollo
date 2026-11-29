/**
 * @file src/platform/macos/publish.cpp
 * @brief Definitions for publishing services on macOS.
 */
// standard includes
#include <atomic>
#include <cstdint>
#include <string>
#include <thread>

// platform includes
#include <arpa/inet.h>
#include <dns_sd.h>
#include <ifaddrs.h>
#include <net/if.h>

// local includes
#include "src/config.h"
#include "src/logging.h"
#include "src/network.h"
#include "src/nvhttp.h"
#include "src/platform/common.h"

using namespace std::literals;

namespace platf::publish {
  namespace {
    /** @brief Custom deleter intended to be used for `std::unique_ptr<DNSServiceRef>`. */
    struct ServiceRefDeleter {
      typedef DNSServiceRef pointer;  ///< Type of object to be deleted.

      void operator()(pointer serviceRef) {
        DNSServiceRefDeallocate(serviceRef);
        BOOST_LOG(info) << "Deregistered DNS service."sv;
      }
    };

    /** @brief This class encapsulates the registration callback handling and deinitialization
     *         of our connection with the mDNS service. Implements the `::platf::deinit_t` interface.
     */
    class deinit_t: public ::platf::deinit_t, std::unique_ptr<DNSServiceRef, ServiceRefDeleter> {
    public:
      deinit_t(DNSServiceRef serviceRef):
          unique_ptr(serviceRef) {
        _thread = std::thread {[serviceRef, &_stopRequested = std::as_const(_stopRequested)]() {
          platf::set_thread_name("publish::mdns");
          const auto socket = DNSServiceRefSockFD(serviceRef);
          if (socket < 0) {
            return;
          }
          while (!_stopRequested.load(std::memory_order_acquire)) {
            auto fdset = fd_set {};
            FD_ZERO(&fdset);
            FD_SET(socket, &fdset);
            auto timeout = timeval {.tv_sec = 1, .tv_usec = 0};
            const auto ready = select(socket + 1, &fdset, nullptr, nullptr, &timeout);
            if (ready == -1) {
              BOOST_LOG(error) << "Failed to obtain response from DNS service."sv;
              break;
            } else if (ready != 0) {
              DNSServiceProcessResult(serviceRef);
              break;
            }
          }
        }};
      }

      ~deinit_t() override {
        _stopRequested.store(true, std::memory_order_release);
        if (_thread.joinable()) {
          _thread.join();
        }
      }

      deinit_t(const deinit_t &) = delete;
      deinit_t &operator=(const deinit_t &) = delete;

    private:
      std::thread _thread;
      std::atomic_bool _stopRequested {false};
    };

    /** @brief Callback that will be invoked when the mDNS service finishes registering our service.
     *  @param errorCode Describes whether the registration was successful.
     */
    void registrationCallback(DNSServiceRef /*serviceRef*/, DNSServiceFlags /*flags*/, DNSServiceErrorType errorCode, const char * /*name*/, const char * /*regtype*/, const char * /*domain*/, void * /*context*/) {
      if (errorCode != kDNSServiceErr_NoError) {
        BOOST_LOG(error) << "Failed to register DNS service: Error "sv << errorCode;
        return;
      }
      BOOST_LOG(info) << "Successfully registered DNS service."sv;
    }

    uint32_t resolve_publish_interface_index() {
      const auto &bind_addr = config::sunshine.bind_address;
      if (bind_addr.empty()) {
        return kDNSServiceInterfaceIndexAny;
      }

      ifaddrs *ifaddr = nullptr;
      if (getifaddrs(&ifaddr) != 0 || !ifaddr) {
        return kDNSServiceInterfaceIndexAny;
      }

      uint32_t bound_idx = kDNSServiceInterfaceIndexAny;
      char addr_buf[INET6_ADDRSTRLEN] {};
      for (auto *ifa = ifaddr; ifa != nullptr; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || !ifa->ifa_name || !(ifa->ifa_flags & IFF_UP)) {
          continue;
        }
        const void *src = nullptr;
        if (ifa->ifa_addr->sa_family == AF_INET) {
          src = &reinterpret_cast<const sockaddr_in *>(ifa->ifa_addr)->sin_addr;
        } else if (ifa->ifa_addr->sa_family == AF_INET6) {
          src = &reinterpret_cast<const sockaddr_in6 *>(ifa->ifa_addr)->sin6_addr;
        }
        if (src && inet_ntop(ifa->ifa_addr->sa_family, src, addr_buf, sizeof(addr_buf)) && bind_addr == addr_buf) {
          bound_idx = if_nametoindex(ifa->ifa_name);
          break;
        }
      }
      freeifaddrs(ifaddr);
      return bound_idx;
    }
  }  // anonymous namespace

  [[nodiscard]] std::unique_ptr<::platf::deinit_t> start() {
    DNSServiceRef serviceRef {};
    const auto iface_idx = resolve_publish_interface_index();
    const auto status = DNSServiceRegister(
      &serviceRef,
      0,
      iface_idx,
      nullptr,
      platf::SERVICE_TYPE.data(),
      nullptr,
      nullptr,
      htons(net::map_port(nvhttp::PORT_HTTP)),
      0,
      nullptr,
      registrationCallback,
      nullptr
    );
    if (status != kDNSServiceErr_NoError) {
      BOOST_LOG(error) << "Failed immediately to register DNS service: Error "sv << status;
      return nullptr;
    }
    return std::make_unique<deinit_t>(serviceRef);
  }
}  // namespace platf::publish
