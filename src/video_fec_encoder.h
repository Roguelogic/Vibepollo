/**
 * @file src/video_fec_encoder.h
 * @brief Reusable FEC block workspace, LRU Reed-Solomon matrix cache, and
 *        overlapped async RS parity encoder for Wi-Fi UDP video transmission.
 */
#pragma once

#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <functional>
#include <list>
#include <memory>
#include <mutex>
#include <string_view>
#include <thread>
#include <unordered_map>
#include <utility>
#include <vector>

extern "C" {
#include "rswrapper.h"
}

namespace video_fec {

  struct rs_deleter_t {
    void operator()(reed_solomon *rs) const noexcept {
      if (rs) {
        reed_solomon_release(rs);
      }
    }
  };

  using rs_ptr_t = std::unique_ptr<reed_solomon, rs_deleter_t>;

  /**
   * @brief O(1) LRU cache of Reed-Solomon generator matrices keyed by (data_shards, parity_shards).
   *
   * Eliminates the periodic clear-all cliff of fixed-threshold `cache.clear()` under
   * variable-size 4:4:4 HDR frames while bounding memory tightly.
   */
  class rs_lru_cache_t {
  public:
    static constexpr std::size_t default_capacity = 512;

    explicit rs_lru_cache_t(std::size_t capacity = default_capacity):
        capacity_ {capacity > 0 ? capacity : 1} {
    }

    reed_solomon *get(int data_shards, int parity_shards) {
      if (data_shards <= 0 || parity_shards <= 0) {
        return nullptr;
      }
      const std::uint32_t key = make_key(data_shards, parity_shards);
      if (const auto it = index_.find(key); it != index_.end()) {
        lru_.splice(lru_.begin(), lru_, it->second);
        ++hits_;
        return it->second->second.get();
      }

      rs_ptr_t rs {reed_solomon_new(data_shards, parity_shards)};
      if (!rs) {
        return nullptr;
      }

      if (index_.size() >= capacity_) {
        const auto &victim = lru_.back();
        index_.erase(victim.first);
        lru_.pop_back();
        ++evictions_;
      }

      auto *raw = rs.get();
      lru_.emplace_front(key, std::move(rs));
      try {
        index_.emplace(key, lru_.begin());
      } catch (...) {
        lru_.pop_front();
        throw;
      }
      ++misses_;
      return raw;
    }

    [[nodiscard]] std::size_t size() const noexcept {
      return index_.size();
    }

    [[nodiscard]] std::size_t capacity() const noexcept {
      return capacity_;
    }

    [[nodiscard]] std::uint64_t hits() const noexcept {
      return hits_;
    }

    [[nodiscard]] std::uint64_t misses() const noexcept {
      return misses_;
    }

    [[nodiscard]] std::uint64_t evictions() const noexcept {
      return evictions_;
    }

    [[nodiscard]] bool contains(int data_shards, int parity_shards) const {
      return index_.find(make_key(data_shards, parity_shards)) != index_.end();
    }

  private:
    static constexpr std::uint32_t make_key(int data_shards, int parity_shards) noexcept {
      return (static_cast<std::uint32_t>(data_shards) << 16) |
             (static_cast<std::uint32_t>(parity_shards) & 0xFFFFu);
    }

    using entry_t = std::pair<std::uint32_t, rs_ptr_t>;
    std::size_t capacity_;
    std::list<entry_t> lru_;
    std::unordered_map<std::uint32_t, std::list<entry_t>::iterator> index_;
    std::uint64_t hits_ {};
    std::uint64_t misses_ {};
    std::uint64_t evictions_ {};
  };

  /**
   * @brief Describes the immutable byte slices covered by RS parity inside each video shard.
   *
   * Default offsets match Moonlight's 32-byte `video_packet_raw_t`:
   *   [0..15]  RTP_PACKET (12 B) + reserved (4 B): zero during RS, written after RS
   *   [16..27] NV_VIDEO_PACKET pre-fecInfo (12 B): written before RS, immutable during send
   *   [28..31] NV_VIDEO_PACKET::fecInfo (4 B):     zero during RS, written after RS
   *   [32..bs) video payload:                      immutable during send
   *
   * Because RS operates independently per byte column and the sender mutates only
   * [0..11] and [28..31] on plaintext data shards (encrypting into `encrypted_data_buf`
   * when `SS_ENC_VIDEO` is active), RS parity over [16..27] and [32..bs) runs completely
   * data-race-free in parallel with data-shard transmission while producing bit-exact
   * parity shards identical to synchronous full-block RS encoding.
   */
  struct shard_layout_t {
    std::size_t header_slice_offset = 16;
    std::size_t header_slice_len = 12;
    std::size_t payload_slice_offset = 32;
  };

  /**
   * @brief Per-broadcast-thread reusable FEC block buffers.
   *
   * Grown monotonically to the largest block observed so steady-state blocks
   * perform zero heap allocations.
   */
  struct block_workspace_t {
    std::size_t aligned_data_shards = 0;
    std::size_t data_shards = 0;
    std::size_t parity_shards = 0;
    std::size_t nr_shards = 0;
    std::size_t percentage = 0;
    std::size_t blocksize = 0;
    std::size_t prefixsize = 0;
    std::size_t parity_shard_offset = 0;
    bool pad = false;
    bool encrypt_data = false;
    bool min_parity_raised = false;
    const char *aligned_payload_base = nullptr;
    shard_layout_t layout {};

    std::vector<char> shards_buf;          // [optional padded final data shard] + [parity shards]
    std::vector<char> headers_buf;         // [nr_shards * prefixsize] (AES-GCM prefixes)
    std::vector<char> encrypted_data_buf;  // [data_shards * blocksize] (only when SS_ENC_VIDEO)
    std::vector<std::uint8_t *> shards_p;
    std::vector<std::uint8_t *> rs_header_ptrs;
    std::vector<std::uint8_t *> rs_payload_ptrs;

    bool prepare(
      std::string_view payload,
      std::size_t shard_blocksize,
      std::size_t fecpercentage,
      std::size_t minparityshards,
      std::size_t shard_prefixsize,
      bool separate_encrypted_data_buf,
      shard_layout_t shard_layout = {}
    ) {
      aligned_data_shards = 0;
      data_shards = 0;
      parity_shards = 0;
      nr_shards = 0;
      percentage = 0;
      blocksize = shard_blocksize;
      prefixsize = shard_prefixsize;
      parity_shard_offset = 0;
      pad = false;
      encrypt_data = separate_encrypted_data_buf;
      min_parity_raised = false;
      aligned_payload_base = payload.data();
      layout = shard_layout;

      if (shard_blocksize == 0 || payload.empty()) {
        return false;
      }

      const auto payload_size = payload.size();
      pad = (payload_size % shard_blocksize) != 0;
      aligned_data_shards = payload_size / shard_blocksize;
      data_shards = aligned_data_shards + (pad ? 1 : 0);
      parity_shards = fecpercentage != 0 ? ((data_shards * fecpercentage + 99) / 100) : 0;

      if (parity_shards < minparityshards && fecpercentage != 0) {
        parity_shards = minparityshards;
        fecpercentage = (100 * parity_shards) / data_shards;
        min_parity_raised = true;
      }

      nr_shards = data_shards + parity_shards;
      percentage = fecpercentage;
      parity_shard_offset = pad ? 1 : 0;

      const std::size_t needed_shards_bytes = (parity_shard_offset + parity_shards) * blocksize;
      if (shards_buf.size() < needed_shards_bytes) {
        shards_buf.resize(needed_shards_bytes);
      }

      const std::size_t needed_headers_bytes = nr_shards * prefixsize;
      if (headers_buf.size() < needed_headers_bytes) {
        headers_buf.resize(needed_headers_bytes);
      }

      if (encrypt_data) {
        const std::size_t needed_enc_bytes = data_shards * blocksize;
        if (encrypted_data_buf.size() < needed_enc_bytes) {
          encrypted_data_buf.resize(needed_enc_bytes);
        }
      }

      shards_p.resize(nr_shards);

      const char *next = payload.data();
      for (std::size_t x = 0; x < aligned_data_shards; ++x) {
        shards_p[x] = reinterpret_cast<std::uint8_t *>(const_cast<char *>(next));
        next += blocksize;
      }

      if (pad) {
        shards_p[aligned_data_shards] = reinterpret_cast<std::uint8_t *>(shards_buf.data());
        const auto remaining = static_cast<std::size_t>(payload.data() + payload_size - next);
        const auto copy_len = std::min<std::size_t>(blocksize, remaining);
        std::memcpy(shards_p[aligned_data_shards], next, copy_len);
        if (copy_len < blocksize) {
          std::memset(shards_p[aligned_data_shards] + copy_len, 0, blocksize - copy_len);
        }
      }

      if (parity_shards > 0) {
        for (std::size_t x = 0; x < parity_shards; ++x) {
          shards_p[data_shards + x] = reinterpret_cast<std::uint8_t *>(
            shards_buf.data() + (parity_shard_offset + x) * blocksize
          );
        }
        rs_header_ptrs.resize(nr_shards);
        rs_payload_ptrs.resize(nr_shards);
        for (std::size_t x = 0; x < nr_shards; ++x) {
          rs_header_ptrs[x] = shards_p[x] + layout.header_slice_offset;
          rs_payload_ptrs[x] = shards_p[x] + layout.payload_slice_offset;
        }
      }

      return true;
    }

    template<class BufferDesc>
    void fill_payload_buffers(std::vector<BufferDesc> &out) const {
      out.clear();
      if (encrypt_data) {
        out.emplace_back(
          data_shards ? encrypted_data_buf.data() : nullptr,
          data_shards * blocksize
        );
        out.emplace_back(
          parity_shards ? (shards_buf.data() + parity_shard_offset * blocksize) : nullptr,
          parity_shards * blocksize
        );
      } else {
        out.emplace_back(aligned_payload_base, aligned_data_shards * blocksize);
        const std::size_t tail_shards = parity_shard_offset + parity_shards;
        out.emplace_back(
          tail_shards ? shards_buf.data() : nullptr,
          tail_shards * blocksize
        );
      }
    }

    [[nodiscard]] char *plaintext_data(std::size_t el) noexcept {
      return reinterpret_cast<char *>(shards_p[el]);
    }

    [[nodiscard]] const char *wire_data(std::size_t el) const noexcept {
      if (encrypt_data && el < data_shards) {
        return encrypted_data_buf.data() + el * blocksize;
      }
      return reinterpret_cast<const char *>(shards_p[el]);
    }

    [[nodiscard]] char *wire_data_mut(std::size_t el) noexcept {
      if (encrypt_data && el < data_shards) {
        return encrypted_data_buf.data() + el * blocksize;
      }
      return reinterpret_cast<char *>(shards_p[el]);
    }

    [[nodiscard]] char *prefix(std::size_t el) noexcept {
      return prefixsize ? &headers_buf[el * prefixsize] : nullptr;
    }

    [[nodiscard]] const char *prefix_base() const noexcept {
      return prefixsize ? headers_buf.data() : nullptr;
    }

    [[nodiscard]] std::size_t size() const noexcept {
      return nr_shards;
    }

    [[nodiscard]] std::size_t work_units() const noexcept {
      return data_shards * parity_shards;
    }
  };

  inline bool compute_parity_for_block(rs_lru_cache_t &cache, block_workspace_t &block) {
    if (block.parity_shards == 0) {
      return true;
    }
    reed_solomon *rs = cache.get(
      static_cast<int>(block.data_shards),
      static_cast<int>(block.parity_shards)
    );
    if (!rs) {
      return false;
    }

    const auto &layout = block.layout;
    if (block.blocksize < layout.payload_slice_offset) {
      return reed_solomon_encode(
               rs,
               block.shards_p.data(),
               static_cast<int>(block.nr_shards),
               static_cast<int>(block.blocksize)
             ) == 0;
    }

    if (layout.header_slice_len > 0) {
      if (reed_solomon_encode(
            rs,
            block.rs_header_ptrs.data(),
            static_cast<int>(block.nr_shards),
            static_cast<int>(layout.header_slice_len)
          ) != 0) {
        return false;
      }
    }

    const std::size_t payload_len = block.blocksize - layout.payload_slice_offset;
    if (payload_len > 0) {
      if (reed_solomon_encode(
            rs,
            block.rs_payload_ptrs.data(),
            static_cast<int>(block.nr_shards),
            static_cast<int>(payload_len)
          ) != 0) {
        return false;
      }
    }

    // Zero the RTP/reserved and fecInfo slots on parity shards so reused buffers
    // match reference full-block RS over zeroed pre-send header fields bit-for-bit.
    const std::size_t mid_zero_offset = layout.header_slice_offset + layout.header_slice_len;
    const std::size_t mid_zero_len = layout.payload_slice_offset > mid_zero_offset ?
                                       (layout.payload_slice_offset - mid_zero_offset) :
                                       0;
    for (std::size_t x = block.data_shards; x < block.nr_shards; ++x) {
      if (layout.header_slice_offset > 0) {
        std::memset(block.shards_p[x], 0, layout.header_slice_offset);
      }
      if (mid_zero_len > 0) {
        std::memset(block.shards_p[x] + mid_zero_offset, 0, mid_zero_len);
      }
    }

    return true;
  }

  /**
   * @brief Overlapped RS parity encoder owned by `videoBroadcastThread`.
   *
   * For medium/large blocks (`work_units >= async_min_work_units`), dispatches RS
   * parity calculation onto a lazily started single helper thread while the caller
   * immediately transmits data shards 0..data_shards-1. For tiny blocks, data shards
   * are still transmitted first and parity is computed inline immediately before
   * sending the parity shards to avoid cross-core wake overhead.
   */
  class overlapped_encoder_t {
  public:
    static constexpr std::size_t default_async_min_work_units = 32;

    explicit overlapped_encoder_t(
      std::function<void()> on_worker_start = {},
      std::size_t cache_capacity = rs_lru_cache_t::default_capacity,
      std::size_t async_min_work_units = default_async_min_work_units
    ):
        on_worker_start_ {std::move(on_worker_start)},
        cache_ {cache_capacity},
        async_min_work_units_ {async_min_work_units} {
    }

    overlapped_encoder_t(const overlapped_encoder_t &) = delete;
    overlapped_encoder_t &operator=(const overlapped_encoder_t &) = delete;

    ~overlapped_encoder_t() noexcept {
      wait_if_busy();
      if (worker_.joinable()) {
        {
          std::lock_guard lk {mutex_};
          stop_ = true;
        }
        cv_work_.notify_one();
        worker_.join();
      }
    }

    /**
     * @brief Kick off async RS parity encoding if warranted by block size.
     * @return true if dispatched to the helper thread; false if parity will be
     *         completed inline in `finish_parity()` after data shards are sent.
     */
    bool begin_parity(block_workspace_t &block) {
      wait_if_busy();
      if (block.parity_shards == 0) {
        return false;
      }
      if (block.blocksize < block.layout.payload_slice_offset) {
        // Fallback full-block RS touches [0..15]/[28..31], so keep it synchronous.
        return false;
      }
      if (block.work_units() < async_min_work_units_) {
        return false;
      }

      ensure_worker_started();
      pending_async_ = true;
      done_flag_.store(false, std::memory_order_relaxed);
      {
        std::lock_guard lk {mutex_};
        active_block_ = &block;
        busy_ = true;
      }
      cv_work_.notify_one();
      return true;
    }

    /**
     * @brief Ensure RS parity shards in `block` are ready to transmit.
     */
    bool finish_parity(block_workspace_t &block) {
      if (block.parity_shards == 0) {
        return true;
      }
      if (pending_async_) {
        wait_if_busy();
        return last_async_ok_;
      }
      return compute_parity_for_block(cache_, block);
    }

    /**
     * @brief Wait for any in-flight async parity job before reusing or freeing `block`.
     */
    void wait_if_busy() noexcept {
      if (!pending_async_) {
        return;
      }
      if (!done_flag_.load(std::memory_order_acquire)) {
        std::unique_lock lk {mutex_};
        cv_done_.wait(lk, [this] { return !busy_; });
      }
      pending_async_ = false;
    }

    [[nodiscard]] const rs_lru_cache_t &cache() const noexcept {
      return cache_;
    }

  private:
    void ensure_worker_started() {
      if (!worker_.joinable()) {
        worker_ = std::thread(&overlapped_encoder_t::worker_main, this);
      }
    }

    void worker_main() {
      if (on_worker_start_) {
        on_worker_start_();
      }
      while (true) {
        block_workspace_t *job = nullptr;
        {
          std::unique_lock lk {mutex_};
          cv_work_.wait(lk, [this] { return busy_ || stop_; });
          if (stop_ && !busy_) {
            break;
          }
          job = active_block_;
        }

        bool ok = true;
        try {
          ok = job ? compute_parity_for_block(cache_, *job) : true;
        } catch (...) {
          ok = false;
        }

        {
          std::lock_guard lk {mutex_};
          last_async_ok_ = ok;
          active_block_ = nullptr;
          busy_ = false;
          done_flag_.store(true, std::memory_order_release);
        }
        cv_done_.notify_one();
      }
    }

    std::function<void()> on_worker_start_;
    rs_lru_cache_t cache_;
    std::size_t async_min_work_units_;

    std::thread worker_;
    std::mutex mutex_;
    std::condition_variable cv_work_;
    std::condition_variable cv_done_;
    block_workspace_t *active_block_ = nullptr;
    bool busy_ = false;
    bool stop_ = false;
    bool pending_async_ = false;
    bool last_async_ok_ = true;
    std::atomic<bool> done_flag_ {true};
  };

}  // namespace video_fec
