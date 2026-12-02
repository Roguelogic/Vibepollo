/**
 * @file src/pyrowave_policy.cpp
 * @brief Pure PyroWave host policy: frame framing and the per-frame byte budget.
 */
#include "pyrowave_policy.h"
#include "video_pacing_policy.h"
#include "pyrowave_bandwidth.h"

#include "pyrowave_protocol.h"

#include <algorithm>
#if defined(__aarch64__) && defined(__ARM_FEATURE_CRC32)
  #include <arm_acle.h>
#endif
#include <cstring>
#include <limits>
#include <stdexcept>

namespace pyrowave::policy {
  namespace {
    using namespace pyrowave::protocol;

    std::uint32_t read_u32(const std::uint8_t *p) {
      return std::uint32_t(p[0]) | (std::uint32_t(p[1]) << 8) | (std::uint32_t(p[2]) << 16) | (std::uint32_t(p[3]) << 24);
    }

    void append_u32(std::vector<std::uint8_t> &out, std::uint32_t value) {
      out.push_back(std::uint8_t(value & 0xff));
      out.push_back(std::uint8_t((value >> 8) & 0xff));
      out.push_back(std::uint8_t((value >> 16) & 0xff));
      out.push_back(std::uint8_t((value >> 24) & 0xff));
    }

    void append_padding(std::vector<std::uint8_t> &out, std::size_t bytes) {
      // bytes >= PADDING_RECORD_MIN_BYTES and a multiple of four.
      append_u32(out, PADDING_MAGIC);
      append_u32(out, std::uint32_t(bytes / 4 - 2));
      out.resize(out.size() + (bytes - PADDING_RECORD_MIN_BYTES), 0);
    }

    struct record_t {
      std::size_t offset;
      std::size_t size;
      std::uint32_t block_index;
    };

    /// Records too large to share a shard with a padding record. A record of a shard
    /// less 4 bytes would always strand a 4-byte remainder, so it counts too.
    bool oversized(std::size_t record_bytes, std::size_t shard_payload) {
      return record_bytes + PADDING_RECORD_MIN_BYTES > shard_payload;
    }

    /// Bytes left in the current shard at frame byte `position` (never 0).
    std::size_t shard_remaining(std::size_t position, std::size_t shard_payload) {
      return shard_payload - (position + FRAME_HEADER_BYTES) % shard_payload;
    }

    /**
     * Finds the earliest remaining record no larger than a limit, in O(log) time.
     *
     * Records are bucketed by size in words (payload_words is 12 bits), each bucket
     * holding its record indices in frame order. A min segment tree over the buckets
     * keeps each bucket's earliest remaining index, so "earliest record of at most N
     * words" is a prefix-minimum query. Records are only ever removed from the front of
     * their bucket: both the query and the frame-order cursor pick a bucket's earliest.
     */
    class fit_index_t {
    public:
      static constexpr std::size_t NONE = std::numeric_limits<std::size_t>::max();

      fit_index_t():
          heads(LEAVES + 1, 0),
          ends(LEAVES, 0),
          tree(2 * LEAVES, NONE),
          fill(LEAVES, 0) {}

      explicit fit_index_t(const std::vector<std::uint32_t> &words):
          fit_index_t() {
        reset(words);
      }

      void reset(const std::vector<std::uint32_t> &words) {
        if (words.empty()) {
          active_leaves = 16;
          std::fill_n(tree.begin(), 2 * active_leaves, NONE);
          return;
        }
        std::uint32_t max_word = 0;
        for (const auto w : words) {
          max_word = std::max(max_word, w);
        }
        active_leaves = 16;
        while (active_leaves <= std::size_t(max_word) && active_leaves < LEAVES) {
          active_leaves <<= 1;
        }
        std::fill_n(heads.begin(), active_leaves + 1, 0);
        // Counting sort of the record indices by size, stable in frame order.
        for (const auto w : words) {
          ++heads[w + 1];
        }
        for (std::size_t b = 0; b < active_leaves; b++) {
          heads[b + 1] += heads[b];
          ends[b] = heads[b + 1];
        }
        order.resize(words.size());
        std::copy_n(heads.begin(), active_leaves, fill.begin());
        for (std::size_t i = 0; i < words.size(); i++) {
          order[fill[words[i]]++] = i;
        }
        for (std::size_t b = 0; b < active_leaves; b++) {
          tree[active_leaves + b] = heads[b] < ends[b] ? order[heads[b]] : NONE;
        }
        for (std::size_t n = active_leaves - 1; n > 0; n--) {
          tree[n] = std::min(tree[2 * n], tree[2 * n + 1]);
        }
      }

      /// Earliest remaining record of at most `max_words` words, or NONE.
      [[nodiscard]] std::size_t earliest_fitting(std::size_t max_words) const {
        if (max_words == 0) {
          return NONE;
        }
        std::size_t best = NONE;
        std::size_t lo = active_leaves;
        std::size_t hi = active_leaves + std::min(max_words, active_leaves - 1) + 1;
        while (lo < hi) {
          if (lo & 1) {
            best = std::min(best, tree[lo++]);
          }
          if (hi & 1) {
            best = std::min(best, tree[--hi]);
          }
          lo >>= 1;
          hi >>= 1;
        }
        return best;
      }

      /// Earliest remaining record of exactly `words` words, or NONE.
      [[nodiscard]] std::size_t earliest_exact(std::uint32_t words) const {
        return words < active_leaves ? tree[active_leaves + words] : NONE;
      }

      /// Remove the earliest remaining record of `words` words.
      void remove(std::uint32_t words) {
        const auto head = ++heads[words];
        std::size_t n = active_leaves + words;
        tree[n] = head < ends[words] ? order[head] : NONE;
        for (n >>= 1; n > 0; n >>= 1) {
          tree[n] = std::min(tree[2 * n], tree[2 * n + 1]);
        }
      }

    private:
      static constexpr std::size_t LEAVES = 4096;

      std::size_t active_leaves = LEAVES;
      std::vector<std::size_t> heads;  ///< Per size: position of the earliest remaining record in `order`.
      std::vector<std::size_t> ends;  ///< Per size: end of its run in `order`.
      std::vector<std::size_t> order;  ///< Record indices grouped by size, in frame order.
      std::vector<std::size_t> tree;
      std::vector<std::size_t> fill;
    };

    struct record_pack_scratch_t {
      std::vector<record_t> records;
      std::vector<std::size_t> coarse;
      std::vector<std::size_t> fine;
      std::vector<std::size_t> ordinary;
      std::vector<std::uint32_t> words;
      std::vector<std::uint8_t> placed;
      fit_index_t fit;
    };

    record_frame_stats_t pack_record_frame_groups(
      const std::uint8_t *source_base,
      std::uint32_t seq_word0,
      std::uint32_t seq_word1,
      std::size_t unpadded_size,
      std::size_t shard_payload,
      std::vector<std::uint8_t> &out,
      std::size_t frame_limit,
      record_pack_scratch_t &scratch
    ) {
      auto &records = scratch.records;
      record_frame_stats_t stats;
      stats.block_records = records.size();
      const std::size_t frame_start = out.size();
      const std::size_t reserve_extra = shard_payload ? std::min<std::size_t>(unpadded_size / 8 + shard_payload * 2, 65536) : 0;
      out.reserve(frame_start + unpadded_size + reserve_extra);
      append_u32(out, seq_word0);
      append_u32(out, seq_word1);

      const auto place = [&](const record_t &record) {
        const auto *src = source_base + record.offset;
        out.insert(out.end(), src, src + record.size);
      };

      if (!shard_payload) {
        for (const auto &record : records) {
          place(record);
        }
        return stats;
      }

      const std::uint32_t coarse_blocks = coarse_block_count((seq_word0 & 0x3fff) + 1, ((seq_word0 >> 14) & 0x3fff) + 1);

      const auto remaining = [&]() {
        return shard_remaining(out.size() - frame_start, shard_payload);
      };
      const auto pad = [&](std::size_t bytes) {
        append_padding(out, bytes);
        ++stats.padding_records;
        stats.padding_bytes += bytes;
      };

      auto &coarse = scratch.coarse;
      auto &fine = scratch.fine;
      coarse.clear();
      fine.clear();
      for (std::size_t i = 0; i < records.size(); i++) {
        (records[i].block_index < coarse_blocks ? coarse : fine).push_back(i);
      }

      auto &ordinary = scratch.ordinary;
      auto &words = scratch.words;
      auto &placed = scratch.placed;
      auto &fit = scratch.fit;
      for (const auto *group : {&coarse, &fine}) {
        ordinary.clear();
        for (const auto i : *group) {
          if (oversized(records[i].size, shard_payload)) {
            if (records[i].size % shard_payload == remaining() - 4) {
              pad(PADDING_RECORD_MIN_BYTES);
            }
            place(records[i]);
            ++stats.oversized_records;
          } else {
            ordinary.push_back(i);
          }
        }

        words.clear();
        words.reserve(ordinary.size());
        for (const auto i : ordinary) {
          words.push_back(std::uint32_t(records[i].size / 4));
        }

        fit.reset(words);
        placed.assign(ordinary.size(), 0);
        std::size_t earliest = 0;
        for (std::size_t left = ordinary.size(); left != 0;) {
          while (placed[earliest]) {
            ++earliest;
          }
          const std::size_t room = remaining();

          std::size_t chosen = fit.earliest_fitting(room / 4);
          if (chosen != fit_index_t::NONE && room - std::size_t(words[chosen]) * 4 == 4) {
            // That would strand 4 bytes, too few for a padding record. Take a record
            // that fills the shard exactly or leaves room for a padding record.
            const std::size_t exact = fit.earliest_exact(std::uint32_t(room / 4));
            const std::size_t roomy = room >= 16 ? fit.earliest_fitting((room - 8) / 4) : fit_index_t::NONE;
            chosen = std::min(exact, roomy);
          }
          if (chosen == fit_index_t::NONE) {
            // Never 4: shards start with at least 64 bytes and no placement leaves 4.
            pad(room);
            continue;
          }

          if (chosen != earliest) {
            ++stats.reordered_records;
          }
          placed[chosen] = true;
          fit.remove(words[chosen]);
          --left;
          place(records[ordinary[chosen]]);
        }

        if (group == &coarse) {
          stats.critical_bytes = out.size() - frame_start;
        }
      }

      if (frame_limit && out.size() - frame_start > frame_limit) {
        out.resize(frame_start);
        append_u32(out, seq_word0);
        append_u32(out, seq_word1);
        stats = {};
        stats.block_records = records.size();
        for (const auto *group : {&coarse, &fine}) {
          for (const auto i : *group) {
            place(records[i]);
          }
          if (group == &coarse) {
            stats.critical_bytes = out.size() - frame_start;
          }
        }
      }
      return stats;
    }

    template<typename FlagVec>
    bool fill_record_start_shards(std::span<const std::uint8_t> frame, std::size_t shard_payload, FlagVec &starts) {
      if (!shard_payload || frame.empty()) {
        starts.clear();
        return false;
      }
      starts.assign((frame.size() + FRAME_HEADER_BYTES + shard_payload - 1) / shard_payload, 0);
      for (std::size_t position = 0; position < frame.size();) {
        if (frame.size() - position < 8) {
          starts.clear();
          return false;
        }
        if ((position + FRAME_HEADER_BYTES) % shard_payload == 0 || position == 0) {
          starts[(position + FRAME_HEADER_BYTES) / shard_payload] = 1;
        }
        const std::uint32_t word0 = read_u32(frame.data() + position);
        std::size_t bytes;
        if (word0 == PADDING_MAGIC) {
          bytes = PADDING_RECORD_MIN_BYTES + std::size_t(read_u32(frame.data() + position + 4)) * 4;
        } else if ((word0 >> 31) != 0) {
          bytes = 8;
        } else {
          bytes = std::size_t((word0 >> 16) & 0xfff) * 4;
          if (bytes < 8) {
            starts.clear();
            return false;
          }
        }
        if (bytes > frame.size() - position) {
          starts.clear();
          return false;
        }
        position += bytes;
      }
      return true;
    }

    std::size_t hash_bucket_index(std::uint32_t key, std::size_t mask) noexcept {
      return (std::size_t(key * 0x9e3779b1u) ^ (std::size_t(key) >> 12)) & mask;
    }

    std::uint64_t hash_block_record(const std::uint8_t *record, std::size_t bytes, std::uint32_t header, std::uint32_t index_word) noexcept {
      // Hash complete records in 64-bit words, masking only the three sequence bits in header byte 3.
      const std::uint64_t first_word = std::uint64_t(header & 0x8fffffffu) | (std::uint64_t(index_word) << 32);
#if defined(__aarch64__) && defined(__ARM_FEATURE_CRC32)
      std::uint32_t c0 = __crc32cd(std::uint32_t(bytes), first_word);
      std::uint32_t c1 = __crc32cd(0x9e3779b9u, first_word ^ 0x517cc1b727220a95ull);
      std::size_t i = 8;
      for (; i + 16 <= bytes; i += 16) {
        std::uint64_t w0;
        std::uint64_t w1;
        std::memcpy(&w0, record + i, sizeof(w0));
        std::memcpy(&w1, record + i + 8, sizeof(w1));
        c0 = __crc32cd(c0, w0);
        c1 = __crc32cd(c1, w1);
      }
      if (i + 8 <= bytes) {
        std::uint64_t w;
        std::memcpy(&w, record + i, sizeof(w));
        c0 = __crc32cd(c0, w);
        i += 8;
      }
      if (i + 4 <= bytes) {
        c1 = __crc32cw(c1, read_u32(record + i));
      }
      std::uint64_t hash = (std::uint64_t(c0) << 32) | std::uint64_t(c1);
#else
      std::uint64_t h0 = 0x9e3779b97f4a7c15ull ^ std::uint64_t(bytes);
      std::uint64_t h1 = 0xbf58476d1ce4e5b9ull ^ first_word;
      h0 = (h0 ^ first_word) * 0x94d049bb133111ebull;
      std::size_t i = 8;
      for (; i + 16 <= bytes; i += 16) {
        std::uint64_t w0;
        std::uint64_t w1;
        std::memcpy(&w0, record + i, sizeof(w0));
        std::memcpy(&w1, record + i + 8, sizeof(w1));
        h0 = (h0 ^ w0) * 0xbf58476d1ce4e5b9ull;
        h1 = (h1 ^ w1) * 0x94d049bb133111ebull;
      }
      if (i + 8 <= bytes) {
        std::uint64_t w;
        std::memcpy(&w, record + i, sizeof(w));
        h0 = (h0 ^ w) * 0xbf58476d1ce4e5b9ull;
        i += 8;
      }
      if (i + 4 <= bytes) {
        h1 = (h1 ^ std::uint64_t(read_u32(record + i))) * 0x94d049bb133111ebull;
      }
      std::uint64_t hash = h0 ^ (h1 >> 29) ^ (h1 << 35);
#endif
      hash ^= hash >> 30;
      hash *= 0xbf58476d1ce4e5b9ull;
      hash ^= hash >> 27;
      return hash;
    }
  }  // namespace

  std::uint32_t coarse_block_count(std::uint32_t width, std::uint32_t height) {
    // PyroWave pads each dimension to 32 pixels (at least 128), then five wavelet
    // levels halve it; the coarsest level holds four bands of three components.
    const auto blocks = [](std::uint32_t extent) {
      const std::uint32_t aligned = std::max<std::uint32_t>((extent + 31) / 32 * 32, 128);
      return ((aligned >> 5) + 31) / 32;
    };
    return blocks(width) * blocks(height) * 4 * 3;
  }

  framing_e select_framing(bool client_sent_adaptive_fec, std::optional<std::uint32_t> client_features) {
    if (client_sent_adaptive_fec) {
      return framing_e::records;
    }
    if (client_features && (*client_features & FEATURE_RECORD_FRAMING)) {
      return framing_e::records;
    }
    return framing_e::length_prefixed;
  }

  std::size_t shard_payload_bytes(int packetsize) {
    if (packetsize <= SHARD_OVERHEAD_BYTES) {
      return 0;
    }
    const auto shard = std::size_t(packetsize - SHARD_OVERHEAD_BYTES);
    if (shard < FRAME_HEADER_BYTES + SEQUENCE_HEADER_BYTES + PADDING_RECORD_MIN_BYTES || shard % 4 != 0) {
      return 0;
    }
    return shard;
  }

  std::optional<record_frame_stats_t> write_record_frame(
    std::span<const std::uint8_t> bitstream,
    std::size_t shard_payload,
    std::vector<std::uint8_t> &out,
    std::size_t frame_limit
  ) {
    // Split the frame into its sequence header and block records.
    if (bitstream.size() < 8 || (read_u32(bitstream.data()) >> 31) == 0 ||
        (frame_limit && bitstream.size() > frame_limit)) {
      return std::nullopt;
    }
    thread_local record_pack_scratch_t scratch;
    auto &records = scratch.records;
    records.clear();
    for (std::size_t position = 8; position < bitstream.size();) {
      if (bitstream.size() - position < 8) {
        return std::nullopt;
      }
      const std::uint32_t word0 = read_u32(bitstream.data() + position);
      const std::uint32_t payload_words = (word0 >> 16) & 0xfff;
      if ((word0 >> 31) != 0 || payload_words < 2 || std::size_t(payload_words) * 4 > bitstream.size() - position) {
        return std::nullopt;
      }
      records.push_back({position, std::size_t(payload_words) * 4, read_u32(bitstream.data() + position + 4) >> 8});
      position += records.back().size;
    }

    const std::uint32_t seq_word0 = read_u32(bitstream.data());
    const std::uint32_t seq_word1 = read_u32(bitstream.data() + 4);
    return pack_record_frame_groups(
      bitstream.data(), seq_word0, seq_word1, bitstream.size(), shard_payload, out, frame_limit, scratch
    );
  }

  std::optional<record_frame_stats_t> write_record_frame_from_mapped(
    std::span<const std::uint8_t> mapped_bitstream,
    std::span<const std::uint8_t> mapped_metadata,
    std::uint32_t width,
    std::uint32_t height,
    bool chroma444,
    std::size_t shard_payload,
    std::vector<std::uint8_t> &out,
    std::size_t frame_limit
  ) {
    if (width == 0 || height == 0 || width > 16384 || height > 16384 ||
        mapped_metadata.empty() || (mapped_metadata.size() % 8) != 0) {
      return std::nullopt;
    }

    thread_local record_pack_scratch_t scratch;
    auto &records = scratch.records;
    records.clear();

    const std::size_t meta_count = mapped_metadata.size() / 8;
    std::size_t total_record_bytes = 0;
    std::optional<std::uint32_t> sequence_bits;
    for (std::size_t i = 0; i < meta_count; ++i) {
      const std::uint32_t offset_words = read_u32(mapped_metadata.data() + i * 8);
      const std::uint32_t num_words = read_u32(mapped_metadata.data() + i * 8 + 4);
      if (num_words == 0) {
        continue;
      }
      const std::size_t offset_bytes = std::size_t(offset_words) * 4;
      const std::size_t record_bytes = std::size_t(num_words) * 4;
      if (num_words < 2 || offset_bytes > mapped_bitstream.size() || record_bytes > mapped_bitstream.size() - offset_bytes) {
        return std::nullopt;
      }
      const std::uint32_t word0 = read_u32(mapped_bitstream.data() + offset_bytes);
      const std::uint32_t word1 = read_u32(mapped_bitstream.data() + offset_bytes + 4);
      if ((word0 >> 31) != 0 || ((word0 >> 16) & 0xfffu) != num_words) {
        return std::nullopt;
      }
      if (!sequence_bits) {
        sequence_bits = (word0 >> 28) & 0x7u;
      }
      records.push_back({offset_bytes, record_bytes, word1 >> 8});
      total_record_bytes += record_bytes;
    }

    if (records.size() > 0xffffffu) {
      return std::nullopt;
    }
    const std::size_t unpadded_size = SEQUENCE_HEADER_BYTES + total_record_bytes;
    if (frame_limit && unpadded_size > frame_limit) {
      return std::nullopt;
    }

    const std::uint32_t seq_word0 =
      (width - 1u) | ((height - 1u) << 14) | (sequence_bits.value_or(0u) << 28) | (1u << 31);
    const std::uint32_t seq_word1 =
      std::uint32_t(records.size()) | (chroma444 ? (1u << 26) : 0u);
    return pack_record_frame_groups(
      mapped_bitstream.data(), seq_word0, seq_word1, unpadded_size, shard_payload, out, frame_limit, scratch
    );
  }

  void write_length_prefixed_frame(
    std::span<const packet_t> packets,
    const std::uint8_t *bitstream,
    std::vector<std::uint8_t> &out
  ) {
    std::size_t total = 4;
    for (const auto &packet : packets) {
      total += 4 + packet.size;
    }
    out.reserve(out.size() + total);

    append_u32(out, std::uint32_t(packets.size()));
    for (const auto &packet : packets) {
      append_u32(out, std::uint32_t(packet.size));
      out.insert(out.end(), bitstream + packet.offset, bitstream + packet.offset + packet.size);
    }
  }

  record_frame_info_t inspect_record_frame(std::span<const std::uint8_t> frame, std::size_t shard_payload) {
    record_frame_info_t info;
    std::size_t position = 0;
    std::uint32_t last_block_index = 0;

    auto fail = [&](std::string error) {
      info.valid = false;
      info.error = std::move(error);
      return info;
    };

    std::uint32_t coarse_blocks = 0;
    bool seen_ordinary_coarse = false;
    bool seen_ordinary_fine = false;
    bool seen_fine = false;

    // Returns whether the record is oversized; ordinary records and padding must
    // stay inside one shard so that every shard after the oversized records
    // starts with a record.
    auto note_alignment = [&](std::size_t start, std::size_t size) {
      if (!shard_payload) {
        return false;
      }
      const std::size_t wire_start = start + FRAME_HEADER_BYTES;
      const std::size_t first_shard = wire_start / shard_payload;
      const std::size_t last_shard = (wire_start + size - 1) / shard_payload;
      if (oversized(size, shard_payload)) {
        ++info.oversized_records;
        return true;
      }
      if (first_shard != last_shard) {
        ++info.misaligned_records;
      }
      return false;
    };

    info.stripped.reserve(frame.size());
    while (position < frame.size()) {
      if (frame.size() - position < 8) {
        return fail("truncated record header at byte " + std::to_string(position));
      }
      const auto *record = frame.data() + position;
      const std::uint32_t word0 = read_u32(record);
      const std::uint32_t word1 = read_u32(record + 4);

      if (word0 == PADDING_MAGIC) {
        const std::size_t bytes = PADDING_RECORD_MIN_BYTES + std::size_t(word1) * 4;
        if (bytes > frame.size() - position) {
          return fail("padding record runs past the end of the frame at byte " + std::to_string(position));
        }
        ++info.padding_records;
        info.padding_bytes += bytes;
        note_alignment(position, bytes);
        position += bytes;
        continue;
      }

      const bool extended = (word0 >> 31) != 0;
      if (extended) {
        if (info.has_sequence_header) {
          return fail("second sequence header at byte " + std::to_string(position));
        }
        if (info.block_records != 0) {
          return fail("sequence header after block records");
        }
        info.has_sequence_header = true;
        info.width = (word0 & 0x3fff) + 1;
        info.height = ((word0 >> 14) & 0x3fff) + 1;
        info.total_blocks = word1 & 0xffffff;
        const std::uint32_t code = (word1 >> 24) & 0x3;
        if (code != 0) {
          return fail("sequence header code " + std::to_string(code) + " is not START_OF_FRAME");
        }
        info.chroma444 = ((word1 >> 26) & 0x1) != 0;
        coarse_blocks = coarse_block_count(info.width, info.height);
        info.critical_bytes = position + 8;
        note_alignment(position, 8);
        info.stripped.insert(info.stripped.end(), record, record + 8);
        position += 8;
        continue;
      }

      if (!info.has_sequence_header) {
        return fail("block record before the sequence header");
      }
      const std::uint32_t payload_words = (word0 >> 16) & 0xfff;
      if (payload_words < 2) {
        return fail("block record with payload_words " + std::to_string(payload_words) + " at byte " + std::to_string(position));
      }
      const std::size_t bytes = std::size_t(payload_words) * 4;
      if (bytes > frame.size() - position) {
        return fail("block record runs past the end of the frame at byte " + std::to_string(position));
      }
      const std::uint32_t block_index = word1 >> 8;
      if (info.block_records != 0 && block_index < last_block_index) {
        ++info.out_of_order_records;
      }
      last_block_index = block_index;
      ++info.block_records;
      if (shard_payload) {
        const bool coarse = block_index < coarse_blocks;
        if (coarse && seen_fine) {
          ++info.late_coarse_records;
        }
        if (note_alignment(position, bytes)) {
          // Each level's oversized records precede its ordinary ones
          if (coarse ? seen_ordinary_coarse : seen_ordinary_fine) {
            ++info.late_oversized_records;
          }
        } else if (coarse) {
          seen_ordinary_coarse = true;
        } else {
          seen_ordinary_fine = true;
        }
        if (!coarse) {
          seen_fine = true;
        } else {
          info.critical_bytes = position + bytes;
        }
      }
      info.stripped.insert(info.stripped.end(), record, record + bytes);
      position += bytes;
    }

    if (!info.has_sequence_header) {
      return fail("frame has no sequence header");
    }
    info.valid = true;
    return info;
  }

  std::vector<bool> record_start_shards(std::span<const std::uint8_t> frame, std::size_t shard_payload) {
    std::vector<bool> starts;
    fill_record_start_shards(frame, shard_payload, starts);
    return starts;
  }

  void record_start_shards(std::span<const std::uint8_t> frame, std::size_t shard_payload, std::vector<std::uint8_t> &out) {
    fill_record_start_shards(frame, shard_payload, out);
  }

  std::size_t parity_shards(std::size_t data_shards, int fec_percentage, std::size_t min_parity_shards) {
    if (fec_percentage <= 0) {
      return 0;
    }
    return std::max((data_shards * std::size_t(fec_percentage) + 99) / 100, min_parity_shards);
  }

  std::vector<fec_block_t> plan_fec_blocks(std::size_t total_shards, std::size_t critical_shards, int critical_fec_percentage, std::size_t min_parity_shards, int detail_fec_percentage, std::size_t extra_parity_budget) {
    std::vector<fec_block_t> blocks;
    if (total_shards == 0) {
      return blocks;
    }

    // Blocks without FEC are kept to Reed-Solomon size too, as for the other codecs,
    // so a block that stops arriving is delivered without waiting for a huge one.
    const auto split = [&](std::size_t shards, std::size_t max_blocks) {
      const std::size_t count = std::clamp<std::size_t>((shards + MAX_REED_SOLOMON_SHARDS - 1) / MAX_REED_SOLOMON_SHARDS, 1, max_blocks);
      const std::size_t per_block = (shards + count - 1) / count;
      for (std::size_t i = 0; i < count; i++) {
        blocks.push_back({i + 1 < count ? per_block : shards - per_block * (count - 1), 0});
      }
    };

    const std::size_t critical = std::min(critical_shards, total_shards);
    const bool protect = critical != 0 && critical_fec_percentage > 0 &&
                         critical + parity_shards(critical, critical_fec_percentage, min_parity_shards) <= MAX_REED_SOLOMON_SHARDS;
    if (!protect) {
      split(total_shards, MAX_FEC_BLOCKS);
      return blocks;
    }

    blocks.push_back({critical, critical_fec_percentage});
    detail_fec_percentage = std::clamp(detail_fec_percentage, 0, MAX_DETAIL_FEC_PERCENTAGE);
    if (detail_fec_percentage > 0 && extra_parity_budget > 0 && total_shards > critical) {
      const auto fine = total_shards - critical;
      // Bound the total extra overhead even when only part of a large frame can
      // be protected. Never spend credit accumulated across an idle period.
      auto budget = std::min(extra_parity_budget, parity_shards(fine, detail_fec_percentage, 0));
      const auto capacity = [&](int percentage) {
        std::size_t data = MAX_REED_SOLOMON_SHARDS;
        while (data && data + parity_shards(data, percentage, min_parity_shards) > MAX_REED_SOLOMON_SHARDS) {
          --data;
        }
        return data;
      };

      // Prefer covering all detail, reducing the rate if needed. Even splitting
      // avoids leaving the last block with a disproportionately high minimum FEC.
      for (int percentage = detail_fec_percentage; percentage > 0; --percentage) {
        const auto cap = capacity(percentage);
        if (!cap) {
          continue;
        }
        const auto count = (fine + cap - 1) / cap;
        if (count > MAX_FEC_BLOCKS - 1) {
          continue;
        }
        std::vector<fec_block_t> candidate = blocks;
        std::size_t parity = 0;
        for (std::size_t i = 0; i < count; ++i) {
          const auto data = fine / count + (i < fine % count ? 1 : 0);
          candidate.push_back({data, percentage});
          parity += parity_shards(data, percentage, min_parity_shards);
        }
        if (parity <= budget) {
          return candidate;
        }
      }

      // Large frames cannot fit entirely in Reed-Solomon blocks. Extend the
      // critical block first, then protect additional prefixes only when enough
      // block slots remain to carry every unprotected shard.
      const auto base_parity = parity_shards(critical, critical_fec_percentage, min_parity_shards);
      auto leading = critical;
      const auto leading_cap = std::min(total_shards, capacity(critical_fec_percentage));
      while (leading < leading_cap && parity_shards(leading + 1, critical_fec_percentage, min_parity_shards) - base_parity <= budget) {
        ++leading;
      }
      blocks.front().data_shards = leading;
      budget -= parity_shards(leading, critical_fec_percentage, min_parity_shards) - base_parity;
      auto remaining = total_shards - leading;
      const auto cap = capacity(detail_fec_percentage);
      while (remaining && blocks.size() < MAX_FEC_BLOCKS && cap) {
        auto data = std::min(remaining, cap);
        while (data && parity_shards(data, detail_fec_percentage, min_parity_shards) > budget) {
          --data;
        }
        const auto slots_after = MAX_FEC_BLOCKS - blocks.size() - 1;
        if (!data || remaining - data > slots_after * MAX_FEC_BLOCK_SHARDS) {
          break;
        }
        blocks.push_back({data, detail_fec_percentage});
        budget -= parity_shards(data, detail_fec_percentage, min_parity_shards);
        remaining -= data;
      }
      if (remaining) {
        split(remaining, MAX_FEC_BLOCKS - blocks.size());
      }
      return blocks;
    }
    if (total_shards > critical) {
      split(total_shards - critical, MAX_FEC_BLOCKS - 1);
    }
    return blocks;
  }

  void detail_fec_controller_t::flat_block_hash_map_t::clear() {
    count = 0;
    if (slots.empty()) {
      return;
    }
    if (++current_generation == 0) {
      for (auto &slot : slots) {
        slot.generation = 0;
      }
      current_generation = 1;
    }
  }

  void detail_fec_controller_t::flat_block_hash_map_t::prepare(std::size_t expected_count) {
    const std::size_t target = std::max<std::size_t>(expected_count * 2, 64);
    std::size_t cap = 64;
    while (cap < target) {
      cap <<= 1;
    }
    if (slots.size() < cap) {
      slots.assign(cap, entry_t {});
      current_generation = 1;
      count = 0;
    } else {
      clear();
    }
  }

  bool detail_fec_controller_t::flat_block_hash_map_t::insert_unique(std::uint32_t key, std::uint64_t hash) {
    const std::size_t mask = slots.size() - 1;
    const std::uint32_t gen = current_generation;
    std::size_t idx = hash_bucket_index(key, mask);
    for (;;) {
      auto &slot = slots[idx];
      if (slot.generation != gen) {
        slot = {key, gen, hash};
        ++count;
        return true;
      }
      if (slot.key == key) {
        return false;
      }
      idx = (idx + 1) & mask;
    }
  }

  bool detail_fec_controller_t::flat_block_hash_map_t::find(std::uint32_t key, std::uint64_t &out_hash) const {
    if (count == 0 || slots.empty()) {
      return false;
    }
    const std::size_t mask = slots.size() - 1;
    const std::uint32_t gen = current_generation;
    std::size_t idx = hash_bucket_index(key, mask);
    for (;;) {
      const auto &slot = slots[idx];
      if (slot.generation != gen) {
        return false;
      }
      if (slot.key == key) {
        out_hash = slot.hash;
        return true;
      }
      idx = (idx + 1) & mask;
    }
  }

  void detail_fec_controller_t::flat_block_hash_map_t::swap(flat_block_hash_map_t &other) noexcept {
    slots.swap(other.slots);
    std::swap(current_generation, other.current_generation);
    std::swap(count, other.count);
  }

  detail_fec_controller_t::detail_fec_controller_t(int framerate):
      nominal_interval {framerate > 0 ? 1.0 / framerate : 0.0} {
    if (framerate <= 0) {
      throw std::invalid_argument("PyroWave requires a negotiated frame rate");
    }
  }

  detail_fec_t detail_fec_controller_t::observe(std::span<const std::uint8_t> frame, std::chrono::steady_clock::time_point when, int bitrate_kbps) {
    const auto reset = [&]() -> detail_fec_t {
      previous_blocks.clear();
      previous_record_bytes = 0;
      previous_time.reset();
      interval = stable_seconds = 0.0;
      consecutive_slow_frames = 0;
      return {};
    };
    if (!previous_time) {
      previous_time = when;
      interval = stable_seconds = 0.0;
      consecutive_slow_frames = 0;
      return {};
    }
    const auto elapsed = std::chrono::duration<double>(when - *previous_time).count();
    if (elapsed <= 0.0) {
      return reset();
    }
    if (elapsed <= nominal_interval * 1.05) {
      // At negotiated cadence, allow 5% VSync/GPU jitter without an activity scan.
      // Start a fresh similarity history if cadence subsequently falls.
      previous_blocks.clear();
      previous_record_bytes = 0;
      previous_time = when;
      interval = elapsed;
      stable_seconds = 0.0;
      consecutive_slow_frames = 0;
      return {};
    }
    if (elapsed > 0.25) {
      previous_blocks.clear();
      previous_record_bytes = 0;
      previous_time = when;
      interval = stable_seconds = 0.0;
      consecutive_slow_frames = 0;
      return {};
    }
    ++consecutive_slow_frames;
    interval = interval > 0.0 ? interval + (elapsed / (0.25 + elapsed)) * (elapsed - interval) : elapsed;
    if (consecutive_slow_frames < 2) {
      // Require >= 2 consecutive slow frames before scanning so single-frame VSync/GPU jitter is free.
      previous_time = when;
      stable_seconds = 0.0;
      return {};
    }
    if (frame.size() < SEQUENCE_HEADER_BYTES) {
      return reset();
    }
    const auto word0 = read_u32(frame.data());
    const auto word1 = read_u32(frame.data() + 4);
    const auto count = word1 & 0xffffff;
    if (!(word0 & 0x80000000u) || word0 == PADDING_MAGIC || ((word1 >> 24) & 3) != 0 || !count || count > (frame.size() - 8) / 8) {
      return reset();
    }
    // Sequence and nonzero block count can change without changing the format.
    // Zero coefficient blocks are omitted, so block IDs need not be contiguous.
    const auto format = (std::uint64_t(word0 & 0x8fffffffu) << 32) | (word1 & 0xff000000u);
    current_blocks.prepare(count);
    const bool compare_previous = (format == previous_format) && !previous_blocks.empty();
    std::size_t unchanged_bytes = 0;
    std::size_t record_bytes = 0;
    std::size_t records = 0;
    for (std::size_t position = 8; position < frame.size();) {
      if (frame.size() - position < 8) {
        return reset();
      }
      const auto *record = frame.data() + position;
      const auto header = read_u32(record);
      const auto index_word = read_u32(record + 4);
      const bool padding = header == PADDING_MAGIC;
      const auto bytes = padding ? 8 + std::size_t(index_word) * 4 : std::size_t((header >> 16) & 0xfff) * 4;
      if (bytes < 8 || bytes > frame.size() - position || (!padding && (header >> 31))) {
        return reset();
      }
      if (!padding) {
        if (records >= count) {
          return reset();
        }
        const auto index = index_word >> 8;
        const std::uint64_t hash = hash_block_record(record, bytes, header, index_word);
        if (!current_blocks.insert_unique(index, hash)) {
          return reset();
        }
        if (compare_previous) {
          std::uint64_t prev_hash = 0;
          if (previous_blocks.find(index, prev_hash) && prev_hash == hash) {
            unchanged_bytes += bytes;
          }
        }
        record_bytes += bytes;
        ++records;
      }
      position += bytes;
    }
    if (records != count) {
      return reset();
    }
    const bool similar = double(unchanged_bytes) >= 0.75 * double(std::max(record_bytes, previous_record_bytes));
    previous_blocks.swap(current_blocks);
    previous_record_bytes = record_bytes;
    previous_format = format;
    previous_time = when;
    // Require both current and smoothed cadence to be slow. A single hitch must
    // not enable parity; a return to negotiated FPS turns it off immediately.
    const auto cadence = std::min(interval, elapsed);
    stable_seconds = similar && cadence > nominal_interval * 1.05 ? stable_seconds + std::min(elapsed, 0.05) : 0.0;
    if (stable_seconds < 0.25) {
      return {};
    }
    detail_fec_t result;
    // Stable encoded frame size frees this fraction of a frame's payload budget
    // as cadence falls. The sender deducts wire overhead before spending it.
    result.percentage = int(std::clamp(100.0 * (cadence / nominal_interval - 1.0), 0.0, double(MAX_DETAIL_FEC_PERCENTAGE)));
    // Full wire cost (including base FEC) is deducted by the sender. This is a
    // per-frame allowance, not a token bucket; stalls cannot fund a large burst.
    result.frame_wire_budget = std::size_t(double(std::max(bitrate_kbps, 0)) * 125.0 * std::min(cadence, 0.05));
    return result;
  }

  std::size_t max_frame_bytes(int packetsize, bool critical_fec) {
    if (packetsize <= SHARD_OVERHEAD_BYTES) {
      return 0;
    }
    const auto max_shards = critical_fec ? 3000u : 4000u;
    return std::min<std::size_t>(max_shards, protocol::MAX_FEC_BLOCKS * protocol::MAX_DATA_SHARDS_PER_BLOCK) *
             std::size_t(packetsize - SHARD_OVERHEAD_BYTES) - FRAME_HEADER_BYTES;
  }

  std::size_t max_bitstream_bytes(int packetsize, bool length_prefixed, bool critical_fec) {
    auto capacity = max_frame_bytes(packetsize, critical_fec);
    if (length_prefixed) {
      // At worst each block and the sequence header occupy their own packet.
      // Each packet needs a length word, plus the frame's packet-count word.
      if (capacity < sizeof(std::uint32_t)) {
        return 0;
      }
      capacity = (capacity - sizeof(std::uint32_t)) /
                 (BLOCK_HEADER_BYTES + sizeof(std::uint32_t)) * BLOCK_HEADER_BYTES;
    }
    return capacity & ~std::size_t(3);
  }

  std::size_t pacing_packets_per_ms(
    std::uint64_t link_bps, int bitrate_kbps,
    std::size_t payload_bytes, std::size_t wire_bytes,
    std::size_t frame_bytes, int framerate,
    std::uint64_t calibrated_pace_bps
  ) {
    const auto frame_packets = payload_bytes ? (frame_bytes + payload_bytes - 1) / payload_bytes : 0;
    return stream::pacing::packets_per_ms(
      link_bps,
      bitrate_kbps,
      payload_bytes,
      wire_bytes,
      frame_packets,
      framerate,
      calibrated_pace_bps
    );
  }

  std::size_t frame_payload_budget(std::size_t wire_bytes, const wire_budget_t &transport) {
    if (transport.wire_overhead_bytes == 0 && transport.critical_shards_cap == 0) {
      return bandwidth::image_bytes(wire_bytes, {transport.packetsize, transport.critical_fec_percentage,
                                                 transport.min_parity_shards, transport.envelope_bytes});
    }
    if (transport.packetsize <= 16) {
      return 0;
    }
    const std::size_t overhead = transport.wire_overhead_bytes ? transport.wire_overhead_bytes : bandwidth::wire_overhead;
    const std::size_t packets = wire_bytes / (std::size_t(transport.packetsize) + overhead);
    const std::size_t worst_parity = bandwidth::max_critical_parity(
      {transport.packetsize, transport.critical_fec_percentage, transport.min_parity_shards, transport.envelope_bytes},
      packets
    );
    std::size_t parity = worst_parity;
    if (transport.critical_shards_cap > 0) {
      const std::size_t crit = std::min(packets, transport.critical_shards_cap);
      if (crit > 0 && transport.critical_fec_percentage > 0) {
        const std::size_t observed_parity = parity_shards(crit, transport.critical_fec_percentage, transport.min_parity_shards);
        if (crit + observed_parity <= MAX_REED_SOLOMON_SHARDS) {
          parity = std::min(observed_parity, worst_parity);
        }
      } else {
        parity = 0;
      }
    }
    if (packets <= parity) {
      return 0;
    }
    const std::size_t data = (packets - parity) * std::size_t(transport.packetsize - 16);
    const std::size_t headers = bandwidth::frame_header + transport.envelope_bytes;
    return data > headers ? (data - headers) & ~std::size_t(3) : 0;
  }

  budget_t::budget_t(int framerate, int bitrate_kbps, std::size_t max_frame_bytes, bool stable_frame_size, std::optional<wire_budget_t> transport):
      transport {transport},
      bitrate_kbps {bitrate_kbps},
      max_frame_bytes {max_frame_bytes},
      nominal_interval {framerate > 0 ? 1.0 / framerate : 0.0},
      stable_frame_size {stable_frame_size},
      frame_interval {nominal_interval} {
    if (framerate <= 0) {
      throw std::invalid_argument("PyroWave requires a negotiated frame rate");
    }
    update();
  }

  void budget_t::set_bitrate(int kbps) {
    bitrate_kbps = kbps;
    update();
  }

  void budget_t::set_critical_shards_cap(std::size_t cap) {
    if (transport && transport->critical_shards_cap != cap) {
      transport->critical_shards_cap = cap;
      update();
    }
  }

  void budget_t::on_frame(std::chrono::steady_clock::time_point when) {
    if (last_frame) {
      if (when <= *last_frame) {
        budget = 0;
        return;
      }
      frame_interval = std::chrono::duration<double>(when - *last_frame).count();
    }
    last_frame = when;
    update();
  }

  std::size_t budget_t::nominal_bytes_per_frame() const {
    return compute_budget(nominal_interval);
  }

  std::size_t budget_t::compute_budget(double interval_seconds) const {
    const auto budget_interval = stable_frame_size ? std::min(interval_seconds, nominal_interval) : interval_seconds;
    double bytes = std::max(0.0, double(bitrate_kbps) * 1000.0 * budget_interval / 8.0);
    if (transport) {
      bytes = double(frame_payload_budget(std::size_t(std::min(bytes, double(std::numeric_limits<std::uint32_t>::max()))), *transport));
    }
    if (max_frame_bytes) {
      bytes = std::min(bytes, double(max_frame_bytes));
    }
    bytes = std::min(bytes, double(std::numeric_limits<std::uint32_t>::max() & ~3u));
    auto aligned = std::size_t(bytes) & ~std::size_t(3);
    if (aligned < SEQUENCE_HEADER_BYTES + BLOCK_HEADER_BYTES) {
      aligned = 0;
    }
    return aligned;
  }

  void budget_t::update() {
    budget = compute_budget(frame_interval);
  }
}  // namespace pyrowave::policy
