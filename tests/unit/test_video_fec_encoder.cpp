/**
 * @file tests/unit/test_video_fec_encoder.cpp
 * @brief Unit tests for overlapped RS FEC parity encoding, buffer reuse, SS_ENC_VIDEO
 *        plaintext safety, and O(1) LRU RS matrix cache eviction.
 */

#include "src/video_fec_encoder.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <cstdint>
#include <cstring>
#include <gtest/gtest.h>
#include <string_view>
#include <vector>

extern "C" {
#include <moonlight-common-c/src/Video.h>
}

namespace {

  struct test_video_packet_raw_t {
    RTP_PACKET rtp;
    char reserved[4];
    NV_VIDEO_PACKET packet;
  };

  static_assert(offsetof(test_video_packet_raw_t, rtp) == 0);
  static_assert(offsetof(test_video_packet_raw_t, packet) == 16);
  static_assert(offsetof(NV_VIDEO_PACKET, fecInfo) == 12);
  static_assert(sizeof(NV_VIDEO_PACKET::fecInfo) == 4);
  static_assert(sizeof(test_video_packet_raw_t) == 32);

  struct test_buffer_desc_t {
    const char *buffer;
    std::size_t size;

    test_buffer_desc_t(const char *b, std::size_t s):
        buffer {b},
        size {s} {
    }
  };

  const char *resolve_payload_offset(const std::vector<test_buffer_desc_t> &descs, std::size_t offset) {
    for (const auto &desc : descs) {
      if (offset < desc.size) {
        return desc.buffer + offset;
      }
      offset -= desc.size;
    }
    return nullptr;
  }

  // Build deterministic payload matching concat_and_insert_into + pre-RS NV_VIDEO_PACKET setup.
  std::vector<char> make_block_payload(
    std::size_t payload_bytes,
    std::size_t blocksize,
    std::uint32_t frame_index,
    std::uint16_t lowseq,
    std::uint8_t block_index,
    std::uint8_t blocks_total,
    std::uint32_t seed
  ) {
    std::vector<char> buf(payload_bytes, 0);
    const std::size_t num_packets = (payload_bytes + blocksize - 1) / blocksize;
    std::uint32_t rng = seed ? seed : 0x12345678u;
    auto next_byte = [&]() -> char {
      rng = rng * 1664525u + 1013904223u;
      return static_cast<char>((rng >> 24) & 0xFFu);
    };

    for (std::size_t p = 0; p < num_packets; ++p) {
      const std::size_t base = p * blocksize;
      const std::size_t slice_end = std::min(base + blocksize, payload_bytes);
      // Bytes 0..31 stay zeroed initially just like concat_and_insert_into().
      for (std::size_t off = sizeof(test_video_packet_raw_t); base + off < slice_end; ++off) {
        buf[base + off] = next_byte();
      }
      auto *hdr = reinterpret_cast<test_video_packet_raw_t *>(buf.data() + base);
      hdr->packet.frameIndex = frame_index;
      hdr->packet.streamPacketIndex = static_cast<std::uint32_t>(lowseq + p) << 8;
      hdr->packet.multiFecFlags = 0x10;
      hdr->packet.multiFecBlocks = static_cast<std::uint8_t>((block_index << 4) | ((blocks_total - 1) << 6));
      hdr->packet.flags = FLAG_CONTAINS_PIC_DATA;
      if (p == 0) {
        hdr->packet.flags |= FLAG_SOF;
      }
      if (p + 1 == num_packets) {
        hdr->packet.flags |= FLAG_EOF;
      }
      if ((p % 7) == 3) {
        hdr->packet.extraFlags = 0x01;
      }
      // rtp [0..11], reserved [12..15], and packet.fecInfo [28..31] remain zero pre-RS.
    }
    return buf;
  }

  // Reference full-block synchronous Reed-Solomon encode matching the original stream.cpp fec::encode().
  struct reference_fec_result_t {
    std::size_t data_shards = 0;
    std::size_t parity_shards = 0;
    std::size_t nr_shards = 0;
    std::size_t percentage = 0;
    std::vector<std::vector<std::uint8_t>> shards;
  };

  reference_fec_result_t reference_fec_encode(
    std::string_view payload,
    std::size_t blocksize,
    std::size_t fecpercentage,
    std::size_t minparityshards
  ) {
    reference_fec_result_t out;
    const bool pad = (payload.size() % blocksize) != 0;
    const std::size_t aligned = payload.size() / blocksize;
    out.data_shards = aligned + (pad ? 1 : 0);
    out.parity_shards = fecpercentage != 0 ? ((out.data_shards * fecpercentage + 99) / 100) : 0;
    if (out.parity_shards < minparityshards && fecpercentage != 0) {
      out.parity_shards = minparityshards;
      fecpercentage = (100 * out.parity_shards) / out.data_shards;
    }
    out.nr_shards = out.data_shards + out.parity_shards;
    out.percentage = fecpercentage;

    out.shards.resize(out.nr_shards, std::vector<std::uint8_t>(blocksize, 0));
    for (std::size_t x = 0; x < aligned; ++x) {
      std::memcpy(out.shards[x].data(), payload.data() + x * blocksize, blocksize);
    }
    if (pad) {
      const std::size_t rem = payload.size() - aligned * blocksize;
      std::memcpy(out.shards[aligned].data(), payload.data() + aligned * blocksize, rem);
    }

    if (out.parity_shards > 0) {
      video_fec::rs_ptr_t rs {reed_solomon_new(static_cast<int>(out.data_shards), static_cast<int>(out.parity_shards))};
      EXPECT_NE(rs.get(), nullptr);
      std::vector<std::uint8_t *> ptrs(out.nr_shards);
      for (std::size_t x = 0; x < out.nr_shards; ++x) {
        ptrs[x] = out.shards[x].data();
      }
      EXPECT_EQ(reed_solomon_encode(rs.get(), ptrs.data(), static_cast<int>(out.nr_shards), static_cast<int>(blocksize)), 0);
    }
    return out;
  }

}  // namespace

TEST(VideoFecEncoderTests, OverlappedAndSyncParityAreBitExactAgainstReferenceEncode) {
  reed_solomon_init();

  struct case_t {
    std::size_t blocksize;
    std::size_t payload_bytes;
    std::size_t fec_pct;
    std::size_t min_parity;
    bool force_async;
  };

  constexpr std::size_t bs = 1408;  // Standard Moonlight 1392 + 16 RTP header
  const std::vector<case_t> cases {
    {bs, bs * 1, 20, 2, true},            // 1 aligned shard, min-parity bump (1 -> 2), async
    {bs, bs * 1 - 123, 20, 2, false},     // 1 padded shard, sync inline
    {bs, bs * 2 + 517, 20, 2, true},      // 3 shards padded, async
    {bs, bs * 10, 20, 2, false},          // 10 aligned shards, sync inline
    {bs, bs * 48 + 77, 20, 2, true},      // 49 shards padded, async
    {bs, bs * 110 + 999, 20, 2, true},    // ~150 KB 4:4:4 P-frame, async
    {bs, bs * 212, 20, 2, true},          // Max 4:4:4 IDR block (212 data + 43 parity = 255), async
    {bs, bs * 16 + 40, 0, 2, true},       // 0% FEC (PyroWave detail block)
  };

  std::atomic<int> worker_starts {0};
  video_fec::overlapped_encoder_t async_encoder(
    [&]() { worker_starts.fetch_add(1, std::memory_order_relaxed); },
    video_fec::rs_lru_cache_t::default_capacity,
    0  // Force async worker on all non-zero parity cases
  );
  video_fec::overlapped_encoder_t inline_encoder(
    {},
    video_fec::rs_lru_cache_t::default_capacity,
    1'000'000  // Force sync post-send inline path
  );
  video_fec::block_workspace_t ws;

  std::uint32_t seed = 100;
  for (const auto &c : cases) {
    ++seed;
    auto payload = make_block_payload(c.payload_bytes, c.blocksize, seed, 5000, 1, 3, seed * 31u);
    const auto ref = reference_fec_encode({payload.data(), payload.size()}, c.blocksize, c.fec_pct, c.min_parity);

    auto &enc = c.force_async ? async_encoder : inline_encoder;
    ASSERT_TRUE(ws.prepare({payload.data(), payload.size()}, c.blocksize, c.fec_pct, c.min_parity, 0, false));
    ASSERT_EQ(ws.data_shards, ref.data_shards);
    ASSERT_EQ(ws.parity_shards, ref.parity_shards);
    ASSERT_EQ(ws.nr_shards, ref.nr_shards);
    ASSERT_EQ(ws.percentage, ref.percentage);

    const bool dispatched_async = enc.begin_parity(ws);
    if (c.fec_pct == 0) {
      EXPECT_FALSE(dispatched_async);
    } else {
      EXPECT_EQ(dispatched_async, c.force_async);
    }
    ASSERT_TRUE(enc.finish_parity(ws));

    for (std::size_t s = 0; s < ws.nr_shards; ++s) {
      ASSERT_EQ(std::memcmp(ws.wire_data(s), ref.shards[s].data(), c.blocksize), 0)
        << "Mismatch on shard " << s << " (data_shards=" << ws.data_shards
        << ", parity_shards=" << ws.parity_shards << ", payload=" << c.payload_bytes << ")";
    }
  }

  EXPECT_EQ(worker_starts.load(std::memory_order_relaxed), 1);
}

TEST(VideoFecEncoderTests, ConcurrentDataHeaderWritesAndEncryptedOutputPreserveBitExactParityAndDecode) {
  reed_solomon_init();

  constexpr std::size_t blocksize = 1408;
  constexpr std::size_t data_payload_bytes = blocksize * 40 + 613;  // 41 data shards (padded)
  constexpr std::size_t fec_pct = 20;
  constexpr std::size_t min_parity = 2;
  constexpr std::size_t prefix_size = 32;  // sizeof(video_packet_enc_prefix_t)

  auto payload = make_block_payload(data_payload_bytes, blocksize, 4242, 12000, 0, 2, 0xCAFEBABEu);
  // Compute reference parity on pristine pre-send payload BEFORE any header/encryption mutation.
  const auto ref = reference_fec_encode({payload.data(), payload.size()}, blocksize, fec_pct, min_parity);

  video_fec::overlapped_encoder_t encoder({}, video_fec::rs_lru_cache_t::default_capacity, 0);
  video_fec::block_workspace_t ws;
  std::vector<test_buffer_desc_t> payload_buffers;

  ASSERT_TRUE(ws.prepare(
    {payload.data(), payload.size()},
    blocksize,
    fec_pct,
    min_parity,
    prefix_size,
    /* separate_encrypted_data_buf = */ true
  ));
  ws.fill_payload_buffers(payload_buffers);

  // Start async RS parity on worker thread BEFORE mutating RTP/fecInfo & encrypting data shards.
  ASSERT_TRUE(encoder.begin_parity(ws));

  // Simulate Phase 1 on videoBroadcastThread running concurrently with RS parity worker:
  // mutate ONLY RTP [0..11] and fecInfo [28..31] on plaintext data shards, then "encrypt"
  // (invert bits) into wire_data_mut(x) (encrypted_data_buf) without mutating plaintext!
  for (std::size_t x = 0; x < ws.data_shards; ++x) {
    auto *inspect = reinterpret_cast<test_video_packet_raw_t *>(ws.plaintext_data(x));
    inspect->packet.fecInfo = static_cast<std::uint32_t>((x << 12) | (ws.data_shards << 22) | (ws.percentage << 4));
    inspect->rtp.header = 0x80 | FLAG_EXTENSION;
    inspect->rtp.sequenceNumber = static_cast<std::uint16_t>(12000 + x);
    inspect->rtp.timestamp = 90000u;

    const auto *plain = reinterpret_cast<const std::uint8_t *>(inspect);
    auto *cipher = reinterpret_cast<std::uint8_t *>(ws.wire_data_mut(x));
    ASSERT_NE(plain, cipher);
    for (std::size_t b = 0; b < blocksize; ++b) {
      cipher[b] = static_cast<std::uint8_t>(plain[b] ^ 0xA5u);
    }

    // Verify payload_buffers descriptor matches wire_data(x) for every data shard.
    EXPECT_EQ(resolve_payload_offset(payload_buffers, x * blocksize), ws.wire_data(x));
  }

  // Wait for overlapped RS parity to finish.
  ASSERT_TRUE(encoder.finish_parity(ws));

  // Every parity shard must be 100% bit-exact against reference RS (proving concurrent
  // RTP/fecInfo writes and encryption never raced or corrupted RS inputs!).
  for (std::size_t x = ws.data_shards; x < ws.nr_shards; ++x) {
    ASSERT_EQ(std::memcmp(ws.plaintext_data(x), ref.shards[x].data(), blocksize), 0)
      << "Parity shard " << (x - ws.data_shards) << " diverged under concurrent encrypted data send";
    EXPECT_EQ(resolve_payload_offset(payload_buffers, x * blocksize), ws.wire_data(x));
  }

  // Simulate Phase 2 decryption + client RS decode when `parity_shards` data shards are lost.
  std::vector<std::vector<std::uint8_t>> rx_shards(ws.nr_shards, std::vector<std::uint8_t>(blocksize, 0));
  std::vector<std::uint8_t> marks(ws.nr_shards, 0);
  std::vector<std::uint8_t *> rx_ptrs(ws.nr_shards);
  for (std::size_t x = 0; x < ws.nr_shards; ++x) {
    rx_ptrs[x] = rx_shards[x].data();
    if (x < ws.parity_shards) {
      // Drop the first `parity_shards` data shards (maximum recoverable erasure count).
      marks[x] = 1;
    } else if (x < ws.data_shards) {
      // Decrypt received data shard from wire_data(x).
      const auto *wire = reinterpret_cast<const std::uint8_t *>(ws.wire_data(x));
      for (std::size_t b = 0; b < blocksize; ++b) {
        rx_shards[x][b] = static_cast<std::uint8_t>(wire[b] ^ 0xA5u);
      }
      // Restore pre-RS zeroed fields on client side as Moonlight only checks NV_VIDEO_PACKET[0..11] + payload.
    } else {
      std::memcpy(rx_shards[x].data(), ws.plaintext_data(x), blocksize);
    }
  }

  video_fec::rs_ptr_t rs_dec {reed_solomon_new(static_cast<int>(ws.data_shards), static_cast<int>(ws.parity_shards))};
  ASSERT_NE(rs_dec.get(), nullptr);
  ASSERT_EQ(reed_solomon_decode(rs_dec.get(), rx_ptrs.data(), marks.data(), static_cast<int>(ws.nr_shards), static_cast<int>(blocksize)), 0);

  for (std::size_t x = 0; x < ws.parity_shards; ++x) {
    // Check NV_VIDEO_PACKET pre-fecInfo header [16..27] and full video payload [32..blocksize) match original!
    EXPECT_EQ(std::memcmp(rx_shards[x].data() + 16, ref.shards[x].data() + 16, 12), 0)
      << "Recovered header mismatch on dropped shard " << x;
    EXPECT_EQ(std::memcmp(rx_shards[x].data() + 32, ref.shards[x].data() + 32, blocksize - 32), 0)
      << "Recovered payload mismatch on dropped shard " << x;
  }
}

TEST(VideoFecEncoderTests, ReusesBlockBuffersWithoutReallocatingAfterWarmup) {
  reed_solomon_init();

  constexpr std::size_t blocksize = 1408;
  video_fec::block_workspace_t ws;
  video_fec::overlapped_encoder_t encoder({}, video_fec::rs_lru_cache_t::default_capacity, 0);

  // Warm up with a large encrypted IDR block (120 shards).
  auto large = make_block_payload(blocksize * 120 + 200, blocksize, 1, 100, 0, 1, 11);
  ASSERT_TRUE(ws.prepare({large.data(), large.size()}, blocksize, 20, 2, 32, true));
  ASSERT_NE(ws.prefix_base(), nullptr);
  encoder.begin_parity(ws);
  ASSERT_TRUE(encoder.finish_parity(ws));

  const char *warm_shards_ptr = ws.shards_buf.data();
  const std::size_t warm_shards_cap = ws.shards_buf.capacity();
  const char *warm_headers_ptr = ws.headers_buf.data();
  const std::size_t warm_headers_cap = ws.headers_buf.capacity();
  const char *warm_enc_ptr = ws.encrypted_data_buf.data();
  const std::size_t warm_enc_cap = ws.encrypted_data_buf.capacity();

  // Subsequent smaller unencrypted and encrypted blocks must reuse the same allocations.
  for (int iter = 0; iter < 5; ++iter) {
    const bool enc = (iter % 2) == 1;
    const std::size_t bytes = blocksize * (10 + iter * 15) + 123;
    auto blk = make_block_payload(bytes, blocksize, 2 + iter, 500 + iter * 100, 0, 1, 20 + iter);
    ASSERT_TRUE(ws.prepare({blk.data(), blk.size()}, blocksize, 20, 2, enc ? 32 : 0, enc));
    if (!enc) {
      // Even though headers_buf retains capacity from earlier encrypted blocks,
      // prefix_base() MUST return nullptr when prefixsize == 0 (for sendmsg_x iovec count!).
      EXPECT_EQ(ws.prefix_base(), nullptr);
      EXPECT_EQ(ws.prefix(0), nullptr);
    } else {
      EXPECT_EQ(ws.prefix_base(), warm_headers_ptr);
    }
    encoder.begin_parity(ws);
    ASSERT_TRUE(encoder.finish_parity(ws));

    EXPECT_EQ(ws.shards_buf.data(), warm_shards_ptr);
    EXPECT_EQ(ws.shards_buf.capacity(), warm_shards_cap);
    EXPECT_EQ(ws.headers_buf.data(), warm_headers_ptr);
    EXPECT_EQ(ws.headers_buf.capacity(), warm_headers_cap);
    EXPECT_EQ(ws.encrypted_data_buf.data(), warm_enc_ptr);
    EXPECT_EQ(ws.encrypted_data_buf.capacity(), warm_enc_cap);
  }
}

TEST(VideoFecEncoderTests, RsLruCacheEvictsSingleOldestEntryWithoutClearAllCliff) {
  reed_solomon_init();

  // Default capacity must exceed the old 128-entry clear-all cliff.
  video_fec::rs_lru_cache_t default_cache;
  EXPECT_GE(default_cache.capacity(), 512u);

  // Small-capacity LRU test verifying single-entry eviction and recency refresh.
  video_fec::rs_lru_cache_t cache(4);
  auto *m1 = cache.get(10, 2);
  auto *m2 = cache.get(20, 4);
  auto *m3 = cache.get(30, 6);
  auto *m4 = cache.get(40, 8);
  ASSERT_NE(m1, nullptr);
  ASSERT_NE(m2, nullptr);
  ASSERT_NE(m3, nullptr);
  ASSERT_NE(m4, nullptr);
  EXPECT_EQ(cache.size(), 4u);
  EXPECT_EQ(cache.misses(), 4u);
  EXPECT_EQ(cache.hits(), 0u);
  EXPECT_EQ(cache.evictions(), 0u);

  // Touch (10, 2) to make it MRU; (20, 4) becomes the LRU victim.
  EXPECT_EQ(cache.get(10, 2), m1);
  EXPECT_EQ(cache.hits(), 1u);

  // Inserting (50, 10) must evict ONLY (20, 4), keeping size == 4 (never clear-all!).
  auto *m5 = cache.get(50, 10);
  ASSERT_NE(m5, nullptr);
  EXPECT_EQ(cache.size(), 4u);
  EXPECT_EQ(cache.evictions(), 1u);
  EXPECT_FALSE(cache.contains(20, 4));
  EXPECT_TRUE(cache.contains(10, 2));
  EXPECT_TRUE(cache.contains(30, 6));
  EXPECT_TRUE(cache.contains(40, 8));
  EXPECT_TRUE(cache.contains(50, 10));

  // Existing warm entries remain cache hits with identical pointers.
  EXPECT_EQ(cache.get(30, 6), m3);
  EXPECT_EQ(cache.get(40, 8), m4);
  EXPECT_EQ(cache.get(10, 2), m1);
  EXPECT_EQ(cache.hits(), 4u);
  EXPECT_EQ(cache.evictions(), 1u);
}

TEST(VideoFecEncoderTests, DefensiveAsyncFallbackAndFailurePropagation) {
  reed_solomon_init();

  video_fec::overlapped_encoder_t encoder({}, video_fec::rs_lru_cache_t::default_capacity, 0);
  video_fec::block_workspace_t ws;

  // Empty payload must cleanly return false from prepare().
  EXPECT_FALSE(ws.prepare({}, 1408, 20, 2, 0, false));

  // Synthetic tiny blocksize < payload_slice_offset must fall back to sync in begin_parity()
  // rather than dispatching full-block RS asynchronously.
  std::vector<char> tiny_payload(24, 0x5A);
  ASSERT_TRUE(ws.prepare({tiny_payload.data(), tiny_payload.size()}, 12, 20, 2, 0, false));
  EXPECT_FALSE(encoder.begin_parity(ws));
  EXPECT_TRUE(encoder.finish_parity(ws));

  // Oversized shard count (> 255 -> reed_solomon_new returns nullptr) must propagate false
  // cleanly through async worker without crashing or hanging, and allow subsequent valid blocks.
  constexpr std::size_t bs = 1408;
  auto invalid_payload = make_block_payload(bs * 250, bs, 1, 1, 0, 1, 99);
  ASSERT_TRUE(ws.prepare({invalid_payload.data(), invalid_payload.size()}, bs, 20, 2, 0, false));
  ASSERT_GT(ws.nr_shards, 255u);
  EXPECT_TRUE(encoder.begin_parity(ws));
  EXPECT_FALSE(encoder.finish_parity(ws));

  // Subsequent valid block after a failed block still succeeds bit-exact.
  auto valid_payload = make_block_payload(bs * 16 + 77, bs, 2, 300, 0, 1, 101);
  const auto ref = reference_fec_encode({valid_payload.data(), valid_payload.size()}, bs, 20, 2);
  ASSERT_TRUE(ws.prepare({valid_payload.data(), valid_payload.size()}, bs, 20, 2, 0, false));
  EXPECT_TRUE(encoder.begin_parity(ws));
  ASSERT_TRUE(encoder.finish_parity(ws));
  for (std::size_t s = 0; s < ws.nr_shards; ++s) {
    ASSERT_EQ(std::memcmp(ws.wire_data(s), ref.shards[s].data(), bs), 0);
  }
}
