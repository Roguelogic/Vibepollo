/**
 * @file src/apps_store.h
 * @brief Thread-safe persistence and cache refresh helpers for apps.json.
 */
#pragma once

#include <mutex>
#include <nlohmann/json.hpp>

namespace apps_store {

  /**
   * @brief Shared recursive mutex serializing read-modify-write transactions on apps.json.
   */
  std::recursive_mutex &apps_file_mutex();

  /**
   * @brief Write the updated apps catalog to disk and refresh the client-visible app cache.
   */
  bool refresh_client_apps_cache(nlohmann::json &file_tree, bool sort_by_name = true);

}  // namespace apps_store
