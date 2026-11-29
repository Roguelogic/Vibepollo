/**
 * @file src/apps_store.cpp
 * @brief Thread-safe persistence and cache refresh helpers for apps.json.
 */
#include "apps_store.h"

#include <algorithm>
#include <stdexcept>
#include <string>

#include "config.h"
#include "file_handler.h"
#include "logging.h"
#include "process.h"
#include "remote_monitor_profile_policy.h"
#include "remote_session.h"

namespace apps_store {
  namespace {
    void sort_apps_by_name(nlohmann::json &file_tree) {
      try {
        if (!file_tree.contains("apps") || !file_tree["apps"].is_array()) {
          return;
        }
        auto &apps_node = file_tree["apps"];
        std::sort(apps_node.begin(), apps_node.end(), [](const nlohmann::json &a, const nlohmann::json &b) {
          try {
            return a.at("name").get<std::string>() < b.at("name").get<std::string>();
          } catch (...) {
            return false;
          }
        });
      } catch (...) {}
    }
  }  // namespace

  std::recursive_mutex &apps_file_mutex() {
    static std::recursive_mutex mutex;
    return mutex;
  }

  bool refresh_client_apps_cache(nlohmann::json &file_tree, bool sort_by_name) {
    std::lock_guard lock {apps_file_mutex()};
    // Validate the exact normalized output against the original file order.
    // Provider sync must not newly invalidate a retained Monitor profile.
    if (file_tree.contains("apps") && file_tree["apps"].is_array() &&
        std::any_of(file_tree["apps"].begin(), file_tree["apps"].end(), remote_session::marked_monitor_profile)) {
      auto published = file_tree;
      if (sort_by_name) {
        sort_apps_by_name(published);
      }
      const auto previous_file = file_handler::read_file(config::stream.file_apps.c_str());
      const auto previous = nlohmann::json::parse(previous_file);
      if (const auto error = proc::monitor_profile_changes_error(previous, published, previous_file); !error.empty()) {
        BOOST_LOG(warning) << "refresh_client_apps_cache: " << error;
        throw std::invalid_argument(std::string {error});
      }
    }
    try {
      if (sort_by_name) {
        sort_apps_by_name(file_tree);
      }
      file_handler::write_file(config::stream.file_apps.c_str(), file_tree.dump(4));
      proc::refresh(config::stream.file_apps, false);
      return true;
    } catch (const std::exception &e) {
      BOOST_LOG(warning) << "refresh_client_apps_cache: failed: " << e.what();
    } catch (...) {
      BOOST_LOG(warning) << "refresh_client_apps_cache: failed (unknown)";
    }
    return false;
  }
}  // namespace apps_store
