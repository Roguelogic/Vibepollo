// Copyright (c) 2026 Hans-Kristian Arntzen
// SPDX-License-Identifier: MIT

// Metal backend for the PyroWave encoder. Mirrors the compute pipeline of
// pyrowave_encoder.cpp: dwt -> quant -> analyze_rdo -> resolve_rdo ->
// block_packing on the GPU, then packetize on the CPU.
//
// Two things differ structurally from the Vulkan encoder. It owns its command queue
// rather than taking a caller command buffer, because the packet queries have to block
// on completion. And the result buffers are shared storage read directly by the CPU;
// the Vulkan side stages them through device local memory because host visible writes
// are slow on discrete GPUs, which does not apply to unified memory.

#include "pyrowave_common.hpp"

#include "shaders/pyrowave_msl.h"

#import <IOSurface/IOSurfaceRef.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <memory>
#include <stdlib.h>
#include <string.h>

using namespace PyroWave;

namespace
{
// Push constant layouts, matching the Registers structs SPIRV-Cross emitted into
// shaders/metal/*.metal. MSL aligns int2 and float2 to 8 bytes, so several need
// explicit tail padding.
struct DwtPush
{
	int32_t resolution[2];
	float inv_resolution[2];
	int32_t aligned_resolution[2];
};
static_assert(sizeof(DwtPush) == 24, "DwtPush layout mismatch.");

struct QuantAnalyzePush
{
	int32_t resolution[2];
	int32_t resolution_8x8_blocks[2];
	float inv_resolution[2];
	float input_layer;
	float quant_resolution;
	int32_t block_offset_8x8;
	int32_t block_stride_8x8;
	float rdo_distortion_scale;
	int32_t block_offset_32x32;
	int32_t block_stride_32x32;
	uint32_t num_blocks_aligned;
	uint32_t block_index_shamt;
	uint32_t frame_gen;
};
static_assert(sizeof(QuantAnalyzePush) == 64, "QuantAnalyzePush layout mismatch.");

struct CompactBlockStats
{
	uint16_t num_planes;
	uint16_t payload_cost[15];
};
static_assert(sizeof(CompactBlockStats) == 32, "CompactBlockStats layout mismatch.");

struct ClearScratchPush
{
	uint32_t bucket_header_words;
	uint32_t quant_words;
};
static_assert(sizeof(ClearScratchPush) == 8, "ClearScratchPush layout mismatch.");

struct ResolvePush
{
	uint32_t target_payload_size;
	uint32_t num_blocks_per_subdivision;
	uint32_t frame_gen;
};
static_assert(sizeof(ResolvePush) == 12, "ResolvePush layout mismatch.");

struct BandPackingDesc
{
	uint32_t tg_start;
	uint32_t tg_end;
	uint32_t wg_x;
	uint32_t quant_resolution_code;
	int32_t resolution_32x32_blocks[2];
	int32_t resolution_8x8_blocks[2];
	int32_t block_offset_32x32;
	int32_t block_stride_32x32;
	int32_t block_offset_8x8;
	int32_t block_stride_8x8;
};
static_assert(sizeof(BandPackingDesc) == 48, "BandPackingDesc layout mismatch.");

struct BitstreamSummary
{
	uint32_t total_words;
	uint32_t num_non_zero_blocks;
};
static_assert(sizeof(BitstreamSummary) == 8, "BitstreamSummary layout mismatch.");

struct BlockPackingPush
{
	uint32_t sequence_code;
	uint32_t num_bands;
};
static_assert(sizeof(BlockPackingPush) == 8, "BlockPackingPush layout mismatch.");

struct QuantPackQ0Push
{
	int32_t resolution_8x8_blocks[2];
	float inv_resolution[2];
	uint32_t band_desc_offset;
	uint32_t sequence_code;
	uint32_t max_bitstream_words;
	uint32_t _pad;
};
static_assert(sizeof(QuantPackQ0Push) == 32, "QuantPackQ0Push layout mismatch.");

struct LevelBandPackDesc
{
	uint32_t input_layer;
	float quant_resolution;
	uint32_t quant_resolution_code;
	int32_t block_offset_32x32;
	int32_t block_stride_32x32;
};
static_assert(sizeof(LevelBandPackDesc) == 20, "LevelBandPackDesc layout mismatch.");

enum class Q0FastPathMode
{
	Auto,
	Disabled,
	Always,
};

Q0FastPathMode requested_q0_mode()
{
	const char *env = getenv("PYROWAVE_Q0_FAST_PATH");
	if (!env || env[0] == '\0')
		return Q0FastPathMode::Auto;
	if (env[0] == '0')
		return Q0FastPathMode::Disabled;
	return Q0FastPathMode::Always;
}

//////
// Initial quantization resolution. Pure float math lifted from
// pyrowave_encoder.cpp; the only change is that the precision and chroma mode are
// passed in rather than read off Configuration and WaveletBuffers.

float get_noise_power_normalized_quant_resolution(int level, int component, int band, int precision)
{
	// The initial quantization resolution aims for a flat spectrum with noise power
	// normalization. The low-pass gain for CDF 9/7 is 6 dB (1 bit). Every
	// decomposition level subtracts 6 dB.
	int bits = precision >= 1 ? 8 : 6;

	if (band == 0)
		bits += 2;
	else if (band < 3)
		bits += 1;

	bits += level;

	// Chroma starts at level 1, subtract one bit.
	if (component != 0)
		bits--;

	return float(1 << bits);
}

float get_quant_resolution(int level, int component, int band, int precision)
{
	// FP16 range is limited, and this is more than a good enough initial estimate.
	return std::min<float>(precision >= 1 ? 4096.0f : 512.0f,
	                       get_noise_power_normalized_quant_resolution(level, component, band, precision));
}

float get_quant_rdo_distortion_scale(int level, int component, int band, int precision,
                                     ChromaSubsampling chroma)
{
	// From my Linelet master thesis. Copy paste 11 years later, ah yes :D
	float horiz_midpoint = (band & 1) ? 0.75f : 0.25f;
	float vert_midpoint = (band & 2) ? 0.75f : 0.25f;

	// Normal PC monitors.
	constexpr float dpi = 96.0f;
	// Compromise between couch gaming and desktop.
	constexpr float viewing_distance = 1.0f;
	constexpr float cpd_nyquist = 0.34f * viewing_distance * dpi;

	float cpd = std::sqrt(horiz_midpoint * horiz_midpoint + vert_midpoint * vert_midpoint) *
	            cpd_nyquist * std::exp2(-float(level));

	// Don't allow a situation where we're quantizing LL band hard.
	cpd = std::max(cpd, 8.0f);

	float csf = 2.6f * (0.0192f + 0.114f * cpd) * std::exp(-std::pow(0.114f * cpd, 1.1f));

	// Heavily discount chroma quality.
	if (component != 0 && level != DecompositionLevels - 1)
	{
		// Consider chroma a little more important if we're not subsampling.
		if (chroma == ChromaSubsampling::Chroma420)
			csf *= 0.6f;
	}

	// Due to filtering, distortion in lower bands will result in more noise power.
	// By scaling the distortion by this factor, we ensure uniform results.
	float resolution = get_noise_power_normalized_quant_resolution(level, component, band, precision);
	float weighted_resolution = csf * resolution;

	// The distortion is scaled in terms of power, not amplitude.
	return weighted_resolution * weighted_resolution;
}

#ifdef PYROWAVE_METAL_BENCH_HOOKS
// Lets tools/metal/bench_encode.mm measure the concurrent encoder against a serial one.
// Re-read per call rather than cached, so the tool can interleave both modes within one
// run -- background GPU load drifts enough between runs to fake a result otherwise.
bool bench_serial_dispatch()
{
	const char *env = getenv("PYROWAVE_BENCH_SERIAL");
	return env && env[0] == '1';
}
#else
constexpr bool bench_serial_dispatch()
{
	return false;
}
#endif

// The explicit barriers are only needed, and only legal, on a concurrent encoder.
// Outside a benchmark build this folds away and the barrier is unconditional.
void stage_barrier(id<MTLComputeCommandEncoder> enc, MTLBarrierScope scope)
{
	if (!bench_serial_dispatch())
		[enc memoryBarrierWithScope:scope];
}

uint32_t floor_log2(uint32_t v)
{
	uint32_t result = 0;
	while (v > 1)
	{
		v >>= 1;
		result++;
	}
	return result;
}

// The three single channel textures the DWT samples at level 0. For NV12 input two are
// swizzled views of one chroma texture, so the backing objects are tracked separately.
struct InputTextures
{
	id<MTLTexture> sampled[NumComponents] = {};
	id<MTLTexture> interleaved_chroma;
	// Worst case is NV12: the luma plane, the interleaved chroma plane and its two
	// swizzled views. The three plane paths only ever use three.
	static constexpr int MaxOwned = 4;
	id<MTLTexture> owned[MaxOwned] = {};
	int num_owned = 0;

	id<MTLTexture> adopt(id<MTLTexture> texture)
	{
		if (texture)
		{
			assert(num_owned < MaxOwned);
			owned[num_owned++] = texture;
		}
		return texture;
	}

	void release_all()
	{
		// sampled[] aliases owned[] for NV12, but each is an independent strong
		// reference under ARC, so both arrays have to be cleared.
		for (int i = 0; i < num_owned; i++)
			owned[i] = nil;
		num_owned = 0;
		for (int i = 0; i < NumComponents; i++)
			sampled[i] = nil;
		interleaved_chroma = nil;
	}

	~InputTextures() { release_all(); }
	InputTextures() = default;
	InputTextures(const InputTextures &) = delete;
	void operator=(const InputTextures &) = delete;
};

// Caches Metal texture wrappers (and interleaved chroma views) keyed by IOSurfaceID.
// ScreenCaptureKit reuses a ring of IOSurfaces and repeats the same surface while idle;
// keeping the MTLTexture wrappers alive does not increment IOSurfaceGetUseCount (so
// SCStream still recycles surfaces normally), while keeping the IOGPU mapping hot and
// preventing the kernel from reassigning a cached IOSurfaceID.
constexpr size_t SurfaceCacheSize = 32;

constexpr size_t BitstreamRingSize = 4;
// Reserve 256 bytes before the GPU payload so an 8-byte BitstreamSequenceHeader can be
// written immediately before the payload at byte 248 while keeping GPU payload aligned to 256.
constexpr size_t BitstreamPayloadByteOffset = 256;
constexpr size_t BitstreamSeqHeaderByteOffset = BitstreamPayloadByteOffset - sizeof(BitstreamSequenceHeader);
static_assert(BitstreamSeqHeaderByteOffset == 248, "Expected 248-byte sequence header offset.");

struct BitstreamRingSlot
{
	id<MTLBuffer> buffer;
	std::atomic<uint32_t> lease_count{0};
};

struct BitstreamLease
{
	std::shared_ptr<BitstreamRingSlot> slot;
};

void release_bitstream_lease(void *owner)
{
	if (!owner)
		return;
	auto *lease = static_cast<BitstreamLease *>(owner);
	if (lease->slot)
		lease->slot->lease_count.fetch_sub(1, std::memory_order_release);
	delete lease;
}

size_t bitstream_payload_capacity(id<MTLBuffer> buffer)
{
	if (!buffer || buffer.length <= BitstreamPayloadByteOffset)
		return 0;
	return buffer.length - BitstreamPayloadByteOffset;
}

struct CachedSurface
{
	uint32_t ids[NumComponents] = {};
	bool biplanar = false;
	bool is_16bit = false;
	uint64_t last_used = 0;
	InputTextures textures;
};
}

struct pyrowave_encoder_opaque
{
	pyrowave_device device = nullptr;

	BlockLayout layout;
	WaveletPyramid wavelet;

	id<MTLCommandQueue> queue;

	// Device local scratch, sized once from the block layout.
	id<MTLBuffer> bucket_buffer;
	id<MTLBuffer> meta_buffer;
	id<MTLBuffer> block_stat_buffer;
	id<MTLBuffer> payload_data;
	id<MTLBuffer> quant_buffer;

	// Prebuilt band table for 1-dispatch block packing + O(1) GPU summary + shared results.
	id<MTLBuffer> band_packing_buffer;
	id<MTLBuffer> q0_band_desc_buffer;
	id<MTLBuffer> summary_buffer;
	id<MTLBuffer> bitstream_meta;
	id<MTLBuffer> bitstream;
	uint32_t num_packing_bands = 0;
	uint32_t total_packing_tgs = 0;
	uint32_t q0_level_band_offset[DecompositionLevels] = {};
	uint32_t q0_level_band_count[DecompositionLevels] = {};

	std::shared_ptr<BitstreamRingSlot> bitstream_ring[BitstreamRingSize];
	size_t bitstream_ring_cursor = 0;
	std::shared_ptr<BitstreamRingSlot> current_bitstream_slot;

	// Input textures for the CPU entry point and cached IOSurface wrappers for the GPU entry point.
	InputTextures cpu_input;
	pyrowave_cpu_buffer_format cpu_input_format = PYROWAVE_CPU_BUFFER_FORMAT_INT_MAX;
	CachedSurface surface_cache[SurfaceCacheSize];
	uint64_t surface_cache_tick = 0;

	// Retained until the next encode replaces it, so the packet queries have
	// something to block on.
	id<MTLCommandBuffer> pending;
	bool have_result = false;
	bool pending_used_q0_fast_path = false;
	size_t pending_target_size = 0;
	uint32_t pending_target_payload_words = 0;

	size_t q0_last_target_size = 0;
	uint32_t q0_overflow_streak = 0;
	uint32_t q0_skip_remaining = 0;

#ifdef PYROWAVE_METAL_BENCH_HOOKS
	double bench_last_gpu_ms = 0.0;
#endif

	uint32_t sequence_count = 0;
	uint32_t rdo_frame_gen = 0;
	bool rdo_buckets_need_full_clear = true;

	// No destructor: ARC releases every buffer, the queue and any pending command
	// buffer, and Metal keeps whatever an in-flight encode still references alive.
};

namespace
{
size_t bucket_buffer_size(const BlockLayout &layout)
{
	size_t size = RDOBucketOffset;
	size += size_t(NumRDOBuckets) * BlockSpaceSubdivision * sizeof(uint32_t);
	size += size_t(NumRDOBuckets) * compute_block_count_per_subdivision(layout.block_count_32x32) *
	        BlockSpaceSubdivision * sizeof(RDOperation);
	return size;
}

bool ensure_encode_pipelines(pyrowave_device device)
{
	std::lock_guard<std::mutex> holder{device->encode_pipeline_lock};
	if (device->encode_pipelines_ready)
		return true;

	// Each shader is its own MTLLibrary. They cannot be concatenated: SPIRV-Cross emits
	// its own spv* helpers and a differently shaped Registers into every source.
	const char *dwt_source;
	switch (device->precision)
	{
	case 0: dwt_source = dwt_fp16_msl_source; break;
	case 1: dwt_source = dwt_fp16_storage_msl_source; break;
	default: dwt_source = dwt_msl_source; break;
	}

	char dwt_label[32];
	snprintf(dwt_label, sizeof(dwt_label), "dwt (precision %d)", device->precision);

	if (auto *library = compile_library(device, dwt_source, dwt_label))
	{
		// Indexed by DCShift, which converts the unorm input planes into the signed
		// range the wavelet transform works in.
		if (device->precision == 1)
		{
			device->dwt_pipeline[0] = nil;
			device->dwt_pipeline[1] = create_pipeline_bool_constant(
					device, library, "pyrowave_dwt", DwtThreadgroupSize, 0, true);
			device->dwt_batched_pipeline = create_pipeline(
					device, library, "pyrowave_dwt_batched", DwtThreadgroupSize);
		}
		else
		{
			device->dwt_batched_pipeline = nil;
			for (int i = 0; i < 2; i++)
			{
				device->dwt_pipeline[i] = create_pipeline_bool_constant(
						device, library, "pyrowave_dwt", DwtThreadgroupSize, 0, i != 0);
			}
		}
	}

	if (device->precision == 1)
	{
		if (auto *cbcr_lib = compile_library(device, dwt_cbcr_fp16_storage_msl_source, "dwt cbcr (precision 1)"))
		{
			device->dwt_cbcr_pipeline = create_pipeline(
					device, cbcr_lib, "pyrowave_dwt_cbcr", DwtCbCrThreadgroupSize);
		}
		if (!device->dwt_cbcr_pipeline)
			return false;
	}
	else
	{
		device->dwt_cbcr_pipeline = nil;
	}

	// SkipQuantScale is function constant 1 and wants its default of false, but Metal
	// will not build a pipeline from an unspecialized function that declares any
	// constants, so it has to be set explicitly.
	if (auto *library = compile_library(device, wavelet_quant_msl_source, "wavelet_quant_analyze"))
	{
		device->quant_analyze_pipeline = create_pipeline_bool_constant(
				device, library, "pyrowave_wavelet_quant_analyze", QuantThreadgroupSize, 1, false);
	}

	struct
	{
		__strong id<MTLComputePipelineState> *pipeline;
		const char *source;
		const char *entry_point;
		uint32_t threads;
	} const simple[] = {
		{ &device->clear_scratch_pipeline, clear_scratch_msl_source,
		  "pyrowave_clear_scratch", ClearScratchThreadgroupSize },
		{ &device->quant_pack_q0_pipeline, quant_pack_q0_msl_source,
		  "pyrowave_quant_pack_q0", QuantPackQ0ThreadgroupSize },
		{ &device->analyze_finalize_pipeline, analyze_rate_control_finalize_msl_source,
		  "pyrowave_analyze_rate_control_finalize", AnalyzeFinalizeThreadgroupSize },
		{ &device->block_packing_pipeline, block_packing_msl_source,
		  "pyrowave_block_packing", BlockPackingThreadgroupSize },
	};

	for (auto &shader : simple)
	{
		if (auto *library = compile_library(device, shader.source, shader.entry_point))
		{
			*shader.pipeline = create_pipeline(device, library, shader.entry_point, shader.threads);
		}
	}

	// resolve_rate_control declares its workgroup size as a specialization
	// constant and requires it to equal the SIMD width, so the whole threadgroup
	// is one SIMD group and its subgroup scan needs no cross-group communication.
	if (auto *library = compile_library(device, resolve_rate_control_msl_source, "resolve_rate_control"))
	{
		uint32_t threadgroup_size = ResolveThreadgroupSize;
		auto constants = [MTLFunctionConstantValues new];
		[constants setConstantValue:&threadgroup_size type:MTLDataTypeUInt atIndex:0];
		device->resolve_pipeline = create_pipeline(device, library, "pyrowave_resolve_rate_control",
		                                           ResolveThreadgroupSize, constants);
	}

	id<MTLComputePipelineState> const required[] = {
		device->clear_scratch_pipeline,
		device->precision == 1 ? device->dwt_batched_pipeline : device->dwt_pipeline[0],
		device->dwt_pipeline[1],
		device->quant_analyze_pipeline,
		device->quant_pack_q0_pipeline,
		device->analyze_finalize_pipeline,
		device->resolve_pipeline,
		device->block_packing_pipeline,
	};

	for (auto *pipeline : required)
		if (!pipeline)
			return false;

	if (device->quant_analyze_pipeline.threadExecutionWidth != 32)
	{
		device->log("wavelet_quant_analyze needs a SIMD width of 32, but the device reports %u.",
		            unsigned(device->quant_analyze_pipeline.threadExecutionWidth));
		return false;
	}

	if (device->quant_pack_q0_pipeline.threadExecutionWidth != 32)
	{
		device->log("quant_pack_q0 needs a SIMD width of 32, but the device reports %u.",
		            unsigned(device->quant_pack_q0_pipeline.threadExecutionWidth));
		return false;
	}

	if (device->resolve_pipeline.threadExecutionWidth != ResolveThreadgroupSize)
	{
		device->log("resolve_rate_control needs a SIMD width of %u, but the device reports %u.",
		            ResolveThreadgroupSize,
		            unsigned(device->resolve_pipeline.threadExecutionWidth));
		return false;
	}

	// The quantizer samples with a border so coefficients past the edge of a band
	// read as zero, rather than the DWT's mirror repeat.
	auto sampler_desc = [MTLSamplerDescriptor new];
	sampler_desc.minFilter = MTLSamplerMinMagFilterNearest;
	sampler_desc.magFilter = MTLSamplerMinMagFilterNearest;
	sampler_desc.mipFilter = MTLSamplerMipFilterNearest;
	sampler_desc.sAddressMode = MTLSamplerAddressModeClampToBorderColor;
	sampler_desc.tAddressMode = MTLSamplerAddressModeClampToBorderColor;
	sampler_desc.rAddressMode = MTLSamplerAddressModeClampToBorderColor;
	sampler_desc.borderColor = MTLSamplerBorderColorTransparentBlack;
	device->border_sampler = [device->mtl newSamplerStateWithDescriptor:sampler_desc];

	if (!device->border_sampler)
		return false;

	device->encode_pipelines_ready = true;
	return true;
}

id<MTLBuffer> create_scratch_buffer(pyrowave_device device, size_t size, MTLResourceOptions options,
                                   const char *label)
{
	auto buffer = [device->mtl newBufferWithLength:size options:options];
	if (!buffer)
	{
		device->log("Failed to allocate a %zu byte %s buffer.", size, label);
		return nullptr;
	}
	buffer.label = @(label);
	return buffer;
}

// The remaining stages all walk the same (level, component, band) space as the
// decoder's dequant pass.
template <typename Op>
void for_each_band(const BlockLayout &layout, Op op)
{
	for (int level = 0; level < DecompositionLevels; level++)
	{
		for (int component = 0; component < NumComponents; component++)
		{
			// Ignore top-level CbCr when doing 420 subsampling.
			if (level == 0 && component != 0 && layout.chroma == ChromaSubsampling::Chroma420)
				continue;

			for (int band = (level == DecompositionLevels - 1 ? 0 : 1); band < 4; band++)
				op(level, component, band);
		}
	}
}

bool create_encode_buffers(pyrowave_encoder encoder)
{
	auto *device = encoder->device;
	const auto &layout = encoder->layout;

	struct
	{
		__strong id<MTLBuffer> *buffer;
		size_t size;
		const char *label;
	} const scratch[] = {
		{ &encoder->block_stat_buffer,
		  size_t(layout.block_count_8x8) * sizeof(CompactBlockStats), "pyrowave-block-stats" },
		{ &encoder->meta_buffer,
		  size_t(layout.block_count_8x8) * sizeof(BlockMeta), "pyrowave-block-meta" },
		// Worst case estimate, same as the Vulkan encoder's. The first two words are
		// allocation counters and the coefficient payload starts at byte 8.
		// 4:4:4 carries 3 samples per pixel vs 1.5 for 4:2:0, so double the scratch headroom.
		{ &encoder->payload_data,
		  size_t(layout.aligned_width) * size_t(layout.aligned_height) *
		    (layout.chroma == ChromaSubsampling::Chroma444 ? 4 : 2), "pyrowave-payload" },
		{ &encoder->quant_buffer,
		  size_t(layout.block_count_32x32) * sizeof(uint32_t), "pyrowave-quant" },
		{ &encoder->bucket_buffer, bucket_buffer_size(layout), "pyrowave-buckets" },
	};

	for (auto &entry : scratch)
	{
		*entry.buffer = create_scratch_buffer(device, entry.size,
		                                      MTLResourceStorageModePrivate, entry.label);
		if (!*entry.buffer)
			return false;
	}

	encoder->bitstream_meta = create_scratch_buffer(
			device, size_t(layout.block_count_32x32) * sizeof(BitstreamPacket),
			MTLResourceStorageModeShared, "pyrowave-bitstream-meta");
	if (!encoder->bitstream_meta)
		return false;

	encoder->summary_buffer = create_scratch_buffer(
			device, sizeof(BitstreamSummary),
			MTLResourceStorageModeShared, "pyrowave-summary");
	if (!encoder->summary_buffer)
		return false;

	BandPackingDesc descs[48] = {};
	LevelBandPackDesc q0_descs[48] = {};
	uint32_t num_bands = 0;
	uint32_t tg_cursor = 0;
	for_each_band(layout, [&](int level, int component, int band) {
		assert(num_bands < 48);
		const uint32_t band_idx = num_bands++;
		BandPackingDesc &desc = descs[band_idx];
		const int res_x = layout.level_width(level);
		const int res_y = layout.level_height(level);
		desc.resolution_32x32_blocks[0] = (res_x + 31) / 32;
		desc.resolution_32x32_blocks[1] = (res_y + 31) / 32;
		desc.resolution_8x8_blocks[0] = (res_x + 7) / 8;
		desc.resolution_8x8_blocks[1] = (res_y + 7) / 8;

		const float quant_res = get_quant_resolution(level, component, band, device->precision);
		desc.quant_resolution_code = encode_quant(1.0f / quant_res);

		const auto &meta = layout.block_meta[component][level][band];
		desc.block_offset_32x32 = meta.block_offset_32x32;
		desc.block_stride_32x32 = meta.block_stride_32x32;
		desc.block_offset_8x8 = meta.block_offset_8x8;
		desc.block_stride_8x8 = meta.block_stride_8x8;

		const uint32_t wg_x = uint32_t((desc.resolution_32x32_blocks[0] + 1) / 2);
		const uint32_t wg_y = uint32_t((desc.resolution_32x32_blocks[1] + 1) / 2);
		desc.wg_x = wg_x;
		desc.tg_start = tg_cursor;
		tg_cursor += wg_x * wg_y;
		desc.tg_end = tg_cursor;

		LevelBandPackDesc &q0 = q0_descs[band_idx];
		q0.input_layer = uint32_t(component * NumFrequencyBandsPerLevel + band);
		q0.quant_resolution_code = desc.quant_resolution_code;
		q0.quant_resolution = 1.0f / decode_quant(uint8_t(desc.quant_resolution_code));
		q0.block_offset_32x32 = meta.block_offset_32x32;
		q0.block_stride_32x32 = meta.block_stride_32x32;

		if (encoder->q0_level_band_count[level] == 0)
			encoder->q0_level_band_offset[level] = band_idx;
		encoder->q0_level_band_count[level]++;
	});

	encoder->num_packing_bands = num_bands;
	encoder->total_packing_tgs = tg_cursor;
	encoder->band_packing_buffer = create_scratch_buffer(
			device, size_t(num_bands) * sizeof(BandPackingDesc),
			MTLResourceStorageModeShared, "pyrowave-band-packing");
	if (!encoder->band_packing_buffer)
		return false;

	memcpy(encoder->band_packing_buffer.contents, descs, size_t(num_bands) * sizeof(BandPackingDesc));

	encoder->q0_band_desc_buffer = create_scratch_buffer(
			device, size_t(num_bands) * sizeof(LevelBandPackDesc),
			MTLResourceStorageModeShared, "pyrowave-q0-band-packing");
	if (!encoder->q0_band_desc_buffer)
		return false;

	memcpy(encoder->q0_band_desc_buffer.contents, q0_descs, size_t(num_bands) * sizeof(LevelBandPackDesc));
	return true;
}

// Acquires an unleased MTLBuffer ring slot sized for `required_payload_bytes` plus the
// leading 256-byte header headroom. Allocate with 2x headroom to eliminate mid-stream
// reallocations when rate control grows; falls back to an unpooled slot if all 4 slots are held.
bool acquire_bitstream_slot(pyrowave_encoder encoder, size_t required_payload_bytes)
{
	if (required_payload_bytes > SIZE_MAX - BitstreamPayloadByteOffset)
		return false;

	const size_t min_bytes = BitstreamPayloadByteOffset + required_payload_bytes;
	std::shared_ptr<BitstreamRingSlot> chosen;

	for (size_t i = 0; i < BitstreamRingSize; i++)
	{
		const size_t idx = (encoder->bitstream_ring_cursor + i) % BitstreamRingSize;
		auto &slot = encoder->bitstream_ring[idx];
		if (!slot)
		{
			slot = std::make_shared<BitstreamRingSlot>();
			chosen = slot;
			encoder->bitstream_ring_cursor = (idx + 1) % BitstreamRingSize;
			break;
		}
		if (slot->lease_count.load(std::memory_order_acquire) == 0 &&
		    (!encoder->pending || slot != encoder->current_bitstream_slot))
		{
			chosen = slot;
			encoder->bitstream_ring_cursor = (idx + 1) % BitstreamRingSize;
			break;
		}
	}

	if (!chosen)
		chosen = std::make_shared<BitstreamRingSlot>();

	if (!chosen->buffer || chosen->buffer.length < min_bytes)
	{
		size_t allocate = min_bytes <= (SIZE_MAX / 2) ? (min_bytes * 2) : min_bytes;
		if (allocate < 64 * 1024 + BitstreamPayloadByteOffset)
			allocate = 64 * 1024 + BitstreamPayloadByteOffset;

		chosen->buffer = create_scratch_buffer(encoder->device, allocate,
		                                       MTLResourceStorageModeShared, "pyrowave-bitstream");
		if (!chosen->buffer)
			return false;
	}

	encoder->current_bitstream_slot = chosen;
	encoder->bitstream = chosen->buffer;
	return true;
}

id<MTLTexture> create_input_texture(pyrowave_device device, MTLPixelFormat format,
                                   int width, int height, bool needs_view)
{
	auto desc = [MTLTextureDescriptor new];
	desc.textureType = MTLTextureType2D;
	desc.pixelFormat = format;
	desc.width = width;
	desc.height = height;
	desc.usage = MTLTextureUsageShaderRead |
	               (needs_view ? MTLTextureUsagePixelFormatView : 0);
	// Written by the CPU, and IOSurface backed textures cannot be private anyway.
	desc.storageMode = MTLStorageModeShared;
	desc.mipmapLevelCount = 1;

	auto texture = [device->mtl newTextureWithDescriptor:desc];

	if (!texture)
		device->log("Failed to allocate a %dx%d input texture.", width, height);

	return texture;
}

id<MTLTexture> wrap_surface_plane(pyrowave_device device, IOSurfaceRef surface, int plane,
                                 MTLPixelFormat format, int width, int height, bool needs_view)
{
	auto desc = [MTLTextureDescriptor new];
	desc.textureType = MTLTextureType2D;
	desc.pixelFormat = format;
	desc.width = width;
	desc.height = height;
	desc.usage = MTLTextureUsageShaderRead |
	               (needs_view ? MTLTextureUsagePixelFormatView : 0);
	desc.storageMode = MTLStorageModeShared;
	desc.mipmapLevelCount = 1;

	id<MTLTexture> texture = [device->mtl newTextureWithDescriptor:desc iosurface:surface plane:plane];

	if (!texture)
		device->log("Failed to wrap plane %d of the input IOSurface.", plane);

	return texture;
}

// dwt gathers the red channel of whatever it is handed, so an interleaved chroma plane
// is bound twice with the wanted component broadcast into red -- what the Vulkan API
// documents for NV12 too ("pass in the same plane for Cb and Cr, but use swizzle"). An
// R8 format view of an RG8 texture is impossible, 8 versus 16 bpp, so only the swizzle
// changes. The same goes for RG16 chroma from P010 surfaces.
bool make_interleaved_chroma_views(pyrowave_device device, InputTextures &input, id<MTLTexture> chroma)
{
	input.interleaved_chroma = chroma;
	static const MTLTextureSwizzle components[2] = { MTLTextureSwizzleRed, MTLTextureSwizzleGreen };

	for (int i = 0; i < 2; i++)
	{
		const auto c = components[i];
		input.sampled[i + 1] = input.adopt(
				[chroma newTextureViewWithPixelFormat:chroma.pixelFormat
				                         textureType:MTLTextureType2D
				                              levels:NSMakeRange(0, 1)
				                              slices:NSMakeRange(0, 1)
				                             swizzle:MTLTextureSwizzleChannelsMake(c, c, c, c)]);

		if (!input.sampled[i + 1])
		{
			device->log("Failed to create a swizzled view of the interleaved chroma plane.");
			return false;
		}
	}

	return true;
}

bool ensure_cpu_input(pyrowave_encoder encoder, pyrowave_cpu_buffer_format format)
{
	if (encoder->cpu_input_format == format && encoder->cpu_input.sampled[0])
		return true;

	encoder->cpu_input.release_all();
	encoder->cpu_input_format = PYROWAVE_CPU_BUFFER_FORMAT_INT_MAX;

	auto *device = encoder->device;
	auto &input = encoder->cpu_input;
	const auto &layout = encoder->layout;
	const bool chroma_420 = layout.chroma == ChromaSubsampling::Chroma420;
	const int chroma_width = chroma_420 ? layout.width / 2 : layout.width;
	const int chroma_height = chroma_420 ? layout.height / 2 : layout.height;

	input.sampled[0] = input.adopt(create_input_texture(device, MTLPixelFormatR8Unorm,
	                                                    layout.width, layout.height, false));
	if (!input.sampled[0])
		return false;

	if (format == PYROWAVE_CPU_BUFFER_FORMAT_NV12)
	{
		auto *chroma = input.adopt(create_input_texture(device, MTLPixelFormatRG8Unorm,
		                                                chroma_width, chroma_height, true));
		if (!chroma || !make_interleaved_chroma_views(device, input, chroma))
			return false;
	}
	else
	{
		for (int i = 1; i < NumComponents; i++)
		{
			input.sampled[i] = input.adopt(create_input_texture(device, MTLPixelFormatR8Unorm,
			                                                    chroma_width, chroma_height, false));
			if (!input.sampled[i])
				return false;
		}
	}

	encoder->cpu_input_format = format;
	return true;
}

//////
// GPU dispatch, one function per stage of pyrowave_encoder.cpp's pipeline.

void dispatch_clear_scratch(pyrowave_encoder encoder, id<MTLComputeCommandEncoder> enc)
{
	const uint32_t bucket_header_words =
			uint32_t(RDOBucketOffset / sizeof(uint32_t) + NumRDOBuckets * BlockSpaceSubdivision);
	const uint32_t quant_words = uint32_t(encoder->layout.block_count_32x32);
	const ClearScratchPush push{ bucket_header_words, quant_words };
	const uint32_t max_words = std::max(bucket_header_words, quant_words);
	const uint32_t groups = (max_words + ClearScratchThreadgroupSize - 1u) / ClearScratchThreadgroupSize;

	[enc setComputePipelineState:encoder->device->clear_scratch_pipeline];
	[enc setBuffer:encoder->payload_data offset:0 atIndex:0];
	[enc setBuffer:encoder->bucket_buffer offset:0 atIndex:1];
	[enc setBuffer:encoder->quant_buffer offset:0 atIndex:2];
	[enc setBuffer:encoder->summary_buffer offset:0 atIndex:3];
	[enc setBuffer:encoder->bitstream offset:BitstreamPayloadByteOffset atIndex:4];
	[enc setBytes:&push length:sizeof(push) atIndex:5];
	[enc dispatchThreadgroups:MTLSizeMake(groups, 1, 1)
	      threadsPerThreadgroup:MTLSizeMake(ClearScratchThreadgroupSize, 1, 1)];
}

void dispatch_clear_summary(pyrowave_encoder encoder, id<MTLComputeCommandEncoder> enc)
{
	const ClearScratchPush push{ 0u, 0u };

	[enc setComputePipelineState:encoder->device->clear_scratch_pipeline];
	[enc setBuffer:encoder->payload_data offset:0 atIndex:0];
	[enc setBuffer:encoder->bucket_buffer offset:0 atIndex:1];
	[enc setBuffer:encoder->quant_buffer offset:0 atIndex:2];
	[enc setBuffer:encoder->summary_buffer offset:0 atIndex:3];
	[enc setBuffer:encoder->bitstream offset:BitstreamPayloadByteOffset atIndex:4];
	[enc setBytes:&push length:sizeof(push) atIndex:5];
	[enc dispatchThreadgroups:MTLSizeMake(1, 1, 1)
	      threadsPerThreadgroup:MTLSizeMake(ClearScratchThreadgroupSize, 1, 1)];
}

void dispatch_dwt(pyrowave_encoder encoder, id<MTLComputeCommandEncoder> enc,
                const InputTextures &textures)
{
	const auto &layout = encoder->layout;
	auto &wavelet = encoder->wavelet;
	const bool chroma_420 = layout.chroma == ChromaSubsampling::Chroma420;
	const bool has_batched_dwt = encoder->device->dwt_batched_pipeline != nil;

	[enc setSamplerState:encoder->device->mirror_repeat_sampler atIndex:0];

	for (int output_level = 0; output_level < DecompositionLevels; output_level++)
	{
		// Each level transforms the LL band the previous one produced, so the levels
		// are a dependent chain. The components within a level are independent.
		if (output_level != 0)
			stage_barrier(enc, MTLBarrierScopeTextures);

		DwtPush level_push = {};
		if (output_level == 0)
		{
			// The input planes are only `width` wide, but the transform covers the
			// aligned extent and mirrors the source to fill it.
			level_push.resolution[0] = layout.width;
			level_push.resolution[1] = layout.height;
			level_push.aligned_resolution[0] = layout.aligned_width;
			level_push.aligned_resolution[1] = layout.aligned_height;
		}
		else
		{
			level_push.resolution[0] = layout.level_width(output_level - 1);
			level_push.resolution[1] = layout.level_height(output_level - 1);
			level_push.aligned_resolution[0] = level_push.resolution[0];
			level_push.aligned_resolution[1] = level_push.resolution[1];
		}

		const bool fuse_cbcr = encoder->device->dwt_cbcr_pipeline != nil &&
		                       textures.interleaved_chroma != nil &&
		                       ((output_level == 0 && !chroma_420) || (output_level == 1 && chroma_420));

		// Coalesce L1-L4 (L2-L4 for 4:2:0, L1-L4 for 4:4:4) across all 3 components into
		// one grid.z = 3 dispatch when batched DWT is available (precision 1).
		if (has_batched_dwt && (output_level >= 2 || (output_level == 1 && !chroma_420)))
		{
			DwtPush push = level_push;
			push.inv_resolution[0] = 1.0f / float(push.resolution[0]);
			push.inv_resolution[1] = 1.0f / float(push.resolution[1]);

			[enc setComputePipelineState:encoder->device->dwt_batched_pipeline];
			[enc setBytes:&push length:sizeof(push) atIndex:0];
			[enc setTexture:wavelet.level_layer_views[output_level - 1] atIndex:0];
			[enc setTexture:wavelet.level_layer_views[output_level] atIndex:1];
			[enc dispatchThreadgroups:MTLSizeMake((push.aligned_resolution[0] + 31) / 32,
			                                     (push.aligned_resolution[1] + 31) / 32,
			                                     NumComponents)
			      threadsPerThreadgroup:MTLSizeMake(DwtThreadgroupSize, 1, 1)];
			continue;
		}

		// Under 420, chroma is half resolution and so enters the pyramid at level 1
		// rather than level 0.
		const int components = (output_level == 0 && chroma_420) ? 1 : NumComponents;

		for (int component = 0; component < components; component++)
		{
			if (fuse_cbcr && component == 2)
				continue;

			DwtPush push = level_push;
			bool reads_input_plane = output_level == 0;

			if (fuse_cbcr && component == 1)
			{
				if (chroma_420 && output_level == 1)
				{
					push.resolution[0] = layout.width / 2;
					push.resolution[1] = layout.height / 2;
					push.aligned_resolution[0] = layout.aligned_width >> output_level;
					push.aligned_resolution[1] = layout.aligned_height >> output_level;
				}
				push.inv_resolution[0] = 1.0f / float(push.resolution[0]);
				push.inv_resolution[1] = 1.0f / float(push.resolution[1]);

				[enc setComputePipelineState:encoder->device->dwt_cbcr_pipeline];
				[enc setBytes:&push length:sizeof(push) atIndex:0];
				[enc setTexture:textures.interleaved_chroma atIndex:0];
				[enc setTexture:wavelet.level_layer_views[output_level] atIndex:1];
				[enc dispatchThreadgroups:MTLSizeMake((push.aligned_resolution[0] + 31) / 32,
				                                     (push.aligned_resolution[1] + 31) / 32, 1)
				      threadsPerThreadgroup:MTLSizeMake(DwtCbCrThreadgroupSize, 1, 1)];
				continue;
			}

			if (output_level == 1 && chroma_420 && component == 0 && has_batched_dwt)
			{
				push.inv_resolution[0] = 1.0f / float(push.resolution[0]);
				push.inv_resolution[1] = 1.0f / float(push.resolution[1]);

				[enc setComputePipelineState:encoder->device->dwt_batched_pipeline];
				[enc setBytes:&push length:sizeof(push) atIndex:0];
				[enc setTexture:wavelet.level_layer_views[0] atIndex:0];
				[enc setTexture:wavelet.level_layer_views[1] atIndex:1];
				[enc dispatchThreadgroups:MTLSizeMake((push.aligned_resolution[0] + 31) / 32,
				                                     (push.aligned_resolution[1] + 31) / 32, 1)
				      threadsPerThreadgroup:MTLSizeMake(DwtThreadgroupSize, 1, 1)];
				continue;
			}

			id<MTLTexture> input;
			if (output_level == 0)
			{
				input = textures.sampled[component];
			}
			else if (chroma_420 && component != 0 && output_level == 1)
			{
				input = textures.sampled[component];
				reads_input_plane = true;
				push.resolution[0] = layout.width / 2;
				push.resolution[1] = layout.height / 2;
				push.aligned_resolution[0] = layout.aligned_width >> output_level;
				push.aligned_resolution[1] = layout.aligned_height >> output_level;
			}
			else
			{
				input = wavelet.component_ll_views[component][output_level - 1];
			}

			push.inv_resolution[0] = 1.0f / float(push.resolution[0]);
			push.inv_resolution[1] = 1.0f / float(push.resolution[1]);

			[enc setComputePipelineState:encoder->device->dwt_pipeline[reads_input_plane ? 1 : 0]];
			[enc setBytes:&push length:sizeof(push) atIndex:0];
			[enc setTexture:input atIndex:0];
			[enc setTexture:wavelet.component_layer_views[component][output_level] atIndex:1];

			// Each threadgroup consumes a 32x32 source tile.
			[enc dispatchThreadgroups:MTLSizeMake((push.aligned_resolution[0] + 31) / 32,
					          (push.aligned_resolution[1] + 31) / 32, 1) threadsPerThreadgroup:MTLSizeMake(DwtThreadgroupSize, 1, 1)];
		}
	}
}

void dispatch_quant_analyze(pyrowave_encoder encoder, id<MTLComputeCommandEncoder> enc)
{
	const auto &layout = encoder->layout;
	const int precision = encoder->device->precision;
	const int per_subdivision = compute_block_count_per_subdivision(layout.block_count_32x32);
	const uint32_t num_blocks_aligned = uint32_t(per_subdivision * BlockSpaceSubdivision);
	const uint32_t block_index_shamt = floor_log2(uint32_t(per_subdivision));

	[enc setComputePipelineState:encoder->device->quant_analyze_pipeline];
	[enc setBuffer:encoder->meta_buffer offset:0 atIndex:1];
	[enc setBuffer:encoder->block_stat_buffer offset:0 atIndex:2];
	[enc setBuffer:encoder->payload_data offset:0 atIndex:3];
	[enc setBuffer:encoder->bucket_buffer offset:0 atIndex:4];
	[enc setSamplerState:encoder->device->border_sampler atIndex:0];

	for_each_band(layout, [&](int level, int component, int band) {
		QuantAnalyzePush push = {};
		push.resolution[0] = layout.level_width(level);
		push.resolution[1] = layout.level_height(level);
		push.resolution_8x8_blocks[0] = (push.resolution[0] + 7) / 8;
		push.resolution_8x8_blocks[1] = (push.resolution[1] + 7) / 8;
		push.inv_resolution[0] = 1.0f / float(push.resolution[0]);
		push.inv_resolution[1] = 1.0f / float(push.resolution[1]);
		push.input_layer = float(band);

		// The round trip through the 8 bit quant code is deliberate: the decoder
		// only ever sees the code, so quantize against the value it will dequantize
		// with rather than the ideal one.
		const float quant_res = get_quant_resolution(level, component, band, precision);
		push.quant_resolution = 1.0f / decode_quant(encode_quant(1.0f / quant_res));
		push.rdo_distortion_scale =
				get_quant_rdo_distortion_scale(level, component, band, precision, layout.chroma) *
				(1.0f / 256.0f);

		const auto &meta = layout.block_meta[component][level][band];
		push.block_offset_8x8 = meta.block_offset_8x8;
		push.block_stride_8x8 = meta.block_stride_8x8;
		push.block_offset_32x32 = meta.block_offset_32x32;
		push.block_stride_32x32 = meta.block_stride_32x32;
		push.num_blocks_aligned = num_blocks_aligned;
		push.block_index_shamt = block_index_shamt;
		push.frame_gen = encoder->rdo_frame_gen;

		[enc setTexture:encoder->wavelet.component_layer_views[component][level] atIndex:0];
		[enc setBytes:&push length:sizeof(push) atIndex:0];
		[enc dispatchThreadgroups:MTLSizeMake((push.resolution[0] + 31) / 32,
		                                     (push.resolution[1] + 31) / 32, 1)
		      threadsPerThreadgroup:MTLSizeMake(QuantThreadgroupSize, 1, 1)];
	});
}

void dispatch_analyze_finalize(pyrowave_encoder encoder, id<MTLComputeCommandEncoder> enc)
{
	[enc setComputePipelineState:encoder->device->analyze_finalize_pipeline];
	[enc setBuffer:encoder->bucket_buffer offset:0 atIndex:0];
	[enc dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(AnalyzeFinalizeThreadgroupSize, 1, 1)];
}

void dispatch_resolve_rdo(pyrowave_encoder encoder, id<MTLComputeCommandEncoder> enc, size_t target_size)
{
	const auto &layout = encoder->layout;

	// The sequence header is part of the frame's budget, so the payload target is
	// what is left after it. Guard the subtraction for absurdly small targets.
	if (target_size >= sizeof(BitstreamSequenceHeader))
		target_size -= sizeof(BitstreamSequenceHeader);

	ResolvePush push = {};
	push.target_payload_size = uint32_t(target_size / sizeof(uint32_t));
	push.num_blocks_per_subdivision = uint32_t(compute_block_count_per_subdivision(layout.block_count_32x32));
	push.frame_gen = encoder->rdo_frame_gen;

	[enc setComputePipelineState:encoder->device->resolve_pipeline];
	[enc setBuffer:encoder->bucket_buffer offset:0 atIndex:0];
	[enc setBytes:&push length:sizeof(push) atIndex:1];
	[enc setBuffer:encoder->quant_buffer offset:0 atIndex:2];
	[enc dispatchThreadgroups:MTLSizeMake(NumRDOBuckets * BlockSpaceSubdivision, 1, 1)
	      threadsPerThreadgroup:MTLSizeMake(ResolveThreadgroupSize, 1, 1)];
}

void dispatch_block_packing(pyrowave_encoder encoder, id<MTLComputeCommandEncoder> enc)
{
	const BlockPackingPush push{ encoder->sequence_count, encoder->num_packing_bands };

	[enc setComputePipelineState:encoder->device->block_packing_pipeline];
	[enc setBuffer:encoder->payload_data offset:0 atIndex:0];
	[enc setBuffer:encoder->bitstream offset:BitstreamPayloadByteOffset atIndex:1];
	[enc setBytes:&push length:sizeof(push) atIndex:2];
	[enc setBuffer:encoder->quant_buffer offset:0 atIndex:3];
	[enc setBuffer:encoder->meta_buffer offset:0 atIndex:4];
	[enc setBuffer:encoder->block_stat_buffer offset:0 atIndex:5];
	[enc setBuffer:encoder->bitstream_meta offset:0 atIndex:6];
	[enc setBuffer:encoder->band_packing_buffer offset:0 atIndex:7];
	[enc setBuffer:encoder->summary_buffer offset:0 atIndex:8];
	[enc dispatchThreadgroups:MTLSizeMake(encoder->total_packing_tgs, 1, 1)
	      threadsPerThreadgroup:MTLSizeMake(BlockPackingThreadgroupSize, 1, 1)];
}

void dispatch_quant_pack_q0(pyrowave_encoder encoder, id<MTLComputeCommandEncoder> enc,
                            uint32_t max_bitstream_words)
{
	const auto &layout = encoder->layout;

	[enc setComputePipelineState:encoder->device->quant_pack_q0_pipeline];
	[enc setBuffer:encoder->bitstream offset:BitstreamPayloadByteOffset atIndex:1];
	[enc setBuffer:encoder->bitstream_meta offset:0 atIndex:2];
	[enc setBuffer:encoder->q0_band_desc_buffer offset:0 atIndex:3];
	[enc setBuffer:encoder->summary_buffer offset:0 atIndex:4];
	[enc setSamplerState:encoder->device->border_sampler atIndex:0];

	for (int level = 0; level < DecompositionLevels; level++)
	{
		const uint32_t band_count = encoder->q0_level_band_count[level];
		if (band_count == 0)
			continue;

		const int w = layout.level_width(level);
		const int h = layout.level_height(level);
		QuantPackQ0Push push = {};
		push.resolution_8x8_blocks[0] = (w + 7) / 8;
		push.resolution_8x8_blocks[1] = (h + 7) / 8;
		push.inv_resolution[0] = 1.0f / float(w);
		push.inv_resolution[1] = 1.0f / float(h);
		push.band_desc_offset = encoder->q0_level_band_offset[level];
		push.sequence_code = encoder->sequence_count;
		push.max_bitstream_words = max_bitstream_words;

		[enc setTexture:encoder->wavelet.level_layer_views[level] atIndex:0];
		[enc setBytes:&push length:sizeof(push) atIndex:0];
		[enc dispatchThreadgroups:MTLSizeMake(uint32_t((w + 31) / 32),
		                                     uint32_t((h + 31) / 32),
		                                     band_count)
		      threadsPerThreadgroup:MTLSizeMake(QuantPackQ0ThreadgroupSize, 1, 1)];
	}
}

void dispatch_rdo_tail(pyrowave_encoder encoder, id<MTLComputeCommandEncoder> enc, size_t target_size)
{
	// Quant+analyze samples the DWT pyramid, reads payload_data counter, and fills buckets.
	stage_barrier(enc, MTLBarrierScopeTextures | MTLBarrierScopeBuffers);
	dispatch_quant_analyze(encoder, enc);
	// Finalize prefix-sums the buckets filled by quant_analyze.
	stage_barrier(enc, MTLBarrierScopeBuffers);
	dispatch_analyze_finalize(encoder, enc);
	stage_barrier(enc, MTLBarrierScopeBuffers);
	dispatch_resolve_rdo(encoder, enc, target_size);
	// Packing needs the quant decisions resolve just made.
	stage_barrier(enc, MTLBarrierScopeBuffers);
	dispatch_block_packing(encoder, enc);
}

bool prepare_rdo_pass(pyrowave_encoder encoder, id<MTLCommandBuffer> cmd,
                      PyroWave::TimestampBatch *batch)
{
	encoder->rdo_frame_gen = (encoder->rdo_frame_gen + 1u) & 0x0FFFFFFFu;
	if (encoder->rdo_frame_gen == 0u)
	{
		encoder->rdo_frame_gen = 1u;
		encoder->rdo_buckets_need_full_clear = true;
	}

	if (encoder->rdo_buckets_need_full_clear)
	{
		auto blit = begin_blit_pass(cmd, batch, "encode clear");
		if (!blit)
			return false;
		[blit fillBuffer:encoder->bucket_buffer range:NSMakeRange(0, encoder->bucket_buffer.length) value:0];
		[blit endEncoding];
		encoder->rdo_buckets_need_full_clear = false;
	}

	return true;
}

bool should_try_q0_fast_path(pyrowave_encoder encoder, size_t target_size, uint32_t target_payload_words)
{
	if (target_payload_words == 0)
		return false;

	switch (requested_q0_mode())
	{
	case Q0FastPathMode::Disabled:
		return false;
	case Q0FastPathMode::Always:
		return true;
	case Q0FastPathMode::Auto:
		break;
	}

	const auto &layout = encoder->layout;
	const bool chroma_444 = layout.chroma == ChromaSubsampling::Chroma444;
	const size_t luma_pixels = size_t(layout.width) * size_t(layout.height);
	const size_t nominal_samples = chroma_444 ? (luma_pixels * 3u) : ((luma_pixels * 3u) / 2u);

	if (encoder->q0_last_target_size > 0 &&
	    target_size > encoder->q0_last_target_size + (encoder->q0_last_target_size / 7u))
	{
		encoder->q0_skip_remaining = 0;
		encoder->q0_overflow_streak = 0;
	}
	encoder->q0_last_target_size = target_size;

	if (target_size < nominal_samples / 16u)
		return false;

	if (encoder->q0_skip_remaining > 0)
	{
		encoder->q0_skip_remaining--;
		return false;
	}

	return true;
}

pyrowave_result encode_frame(pyrowave_encoder encoder, const InputTextures &textures,
                             const pyrowave_rate_control *rate_control)
{
	// Block packing writes u32 words, so round the budget down like the Vulkan
	// encoder does.
	const size_t target_size = rate_control->maximum_bitstream_size & ~size_t(3);
	if (target_size == 0 || target_size > UINT32_MAX)
		return PYROWAVE_ERROR_INVALID_ARGUMENT;

	// Same slack the Vulkan encoder leaves for the packer to overshoot into.
	const size_t meta_size = size_t(encoder->layout.block_count_32x32) * sizeof(BitstreamPacket);
	if (!acquire_bitstream_slot(encoder, target_size + meta_size))
		return PYROWAVE_ERROR_OUT_OF_DEVICE_MEMORY;

	encoder->sequence_count = (encoder->sequence_count + 1) & SequenceCountMask;

	const size_t target_payload_bytes = (target_size >= sizeof(BitstreamSequenceHeader))
			? ((target_size - sizeof(BitstreamSequenceHeader)) & ~size_t(3))
			: 0;
	const uint32_t target_payload_words = uint32_t(target_payload_bytes / sizeof(uint32_t));
	const bool try_q0 = should_try_q0_fast_path(encoder, target_size, target_payload_words);

	id<MTLCommandBuffer> cmd = [encoder->queue commandBuffer];
	if (!cmd)
		return PYROWAVE_ERROR_GENERIC;
	cmd.label = try_q0 ? @("pyrowave encode q0") : @("pyrowave encode");

	// Per pass timestamps, null unless collection is on.
	auto batch = encoder->device->timestamps->begin_batch();

	if (!try_q0 && !prepare_rdo_pass(encoder, cmd, batch.get()))
		return PYROWAVE_ERROR_GENERIC;

	// One concurrent encoder for the whole pipeline, with explicit barriers where data
	// dependencies require them.
	id<MTLComputeCommandEncoder> enc = begin_compute_pass(
			cmd, bench_serial_dispatch() ? MTLDispatchTypeSerial : MTLDispatchTypeConcurrent,
			batch.get(), "encode compute");
	if (!enc)
		return PYROWAVE_ERROR_GENERIC;
	enc.label = try_q0 ? @("pyrowave encode q0") : @("pyrowave encode");

	if (try_q0)
	{
		const size_t cap_words = bitstream_payload_capacity(encoder->bitstream) / sizeof(uint32_t);
		const uint32_t max_q0_words = uint32_t(std::min<size_t>(cap_words, target_payload_words));
		dispatch_clear_summary(encoder, enc);
		dispatch_dwt(encoder, enc, textures);
		stage_barrier(enc, MTLBarrierScopeTextures | MTLBarrierScopeBuffers);
		dispatch_quant_pack_q0(encoder, enc, max_q0_words);
	}
	else
	{
		dispatch_clear_scratch(encoder, enc);
		dispatch_dwt(encoder, enc, textures);
		dispatch_rdo_tail(encoder, enc, target_size);
	}

	[enc endEncoding];

	if (batch)
		batch->submit(cmd);

	// Whole command buffer timing. Unlike the pass breakdown it needs no counter
	// support, and this buffer is ours alone, so nothing foreign is counted.
	if (encoder->device->timestamps->collecting())
	{
		auto timestamps = encoder->device->timestamps;
		[cmd addCompletedHandler:^(id<MTLCommandBuffer> completed) {
			// Both are zero if the command buffer never ran.
			const double seconds = completed.GPUEndTime - completed.GPUStartTime;
			if (seconds > 0.0)
				timestamps->accumulate("encode command buffer", seconds);
		}];
	}

	[cmd commit];

	encoder->pending = cmd;
	encoder->have_result = true;
	encoder->pending_used_q0_fast_path = try_q0;
	encoder->pending_target_size = target_size;
	encoder->pending_target_payload_words = target_payload_words;

	return PYROWAVE_SUCCESS;
}

// Blocks until the last encode has landed, and transparently runs RDO fallback
// (reusing the already-computed wavelet pyramid) if q=0 fast path overflowed budget.
pyrowave_result wait_for_result(pyrowave_encoder encoder)
{
	if (!encoder->have_result)
	{
		encoder->device->log("No frame has been encoded yet.");
		return PYROWAVE_ERROR_GENERIC;
	}

	if (!encoder->pending)
		return PYROWAVE_SUCCESS;

	id<MTLCommandBuffer> pending = encoder->pending;
	const bool check_q0 = encoder->pending_used_q0_fast_path;
	encoder->pending_used_q0_fast_path = false;

	[pending waitUntilCompleted];

#ifdef PYROWAVE_METAL_BENCH_HOOKS
	encoder->bench_last_gpu_ms =
			(pending.GPUEndTime - pending.GPUStartTime) * 1000.0;
#endif

	if (pending.status == MTLCommandBufferStatusError)
	{
		auto *error = pending.error;
		encoder->device->log("Encode command buffer failed: %s",
		                     error && error.localizedDescription ?
		                     error.localizedDescription.UTF8String : "unknown error");
		encoder->pending = nullptr;
		encoder->have_result = false;
		return PYROWAVE_ERROR_GENERIC;
	}

	encoder->pending = nullptr;

	if (!check_q0)
		return PYROWAVE_SUCCESS;

	const auto *summary = static_cast<const BitstreamSummary *>(encoder->summary_buffer.contents);
	const size_t total_words = summary->total_words;
	const size_t num_nz = summary->num_non_zero_blocks;
	const size_t cap_words = bitstream_payload_capacity(encoder->bitstream) / sizeof(uint32_t);
	if (total_words <= encoder->pending_target_payload_words &&
	    num_nz <= size_t(encoder->layout.block_count_32x32) &&
	    total_words <= cap_words)
	{
		encoder->q0_overflow_streak = 0;
		encoder->q0_skip_remaining = 0;
		return PYROWAVE_SUCCESS;
	}

	encoder->q0_overflow_streak = std::min(encoder->q0_overflow_streak + 1u, 8u);
	encoder->q0_skip_remaining = std::min(30u, 4u << std::min(encoder->q0_overflow_streak - 1u, 3u));

	id<MTLCommandBuffer> rdo_cmd = [encoder->queue commandBuffer];
	if (!rdo_cmd)
	{
		encoder->have_result = false;
		return PYROWAVE_ERROR_GENERIC;
	}
	rdo_cmd.label = @("pyrowave encode rdo fallback");

	auto batch = encoder->device->timestamps->begin_batch();
	if (!prepare_rdo_pass(encoder, rdo_cmd, batch.get()))
	{
		encoder->have_result = false;
		return PYROWAVE_ERROR_GENERIC;
	}

	id<MTLComputeCommandEncoder> enc = begin_compute_pass(
			rdo_cmd, bench_serial_dispatch() ? MTLDispatchTypeSerial : MTLDispatchTypeConcurrent,
			batch.get(), "encode rdo fallback");
	if (!enc)
	{
		encoder->have_result = false;
		return PYROWAVE_ERROR_GENERIC;
	}
	enc.label = @("pyrowave encode rdo fallback");

	dispatch_clear_scratch(encoder, enc);
	dispatch_rdo_tail(encoder, enc, encoder->pending_target_size);
	[enc endEncoding];

	if (batch)
		batch->submit(rdo_cmd);
	if (encoder->device->timestamps->collecting())
	{
		auto timestamps = encoder->device->timestamps;
		[rdo_cmd addCompletedHandler:^(id<MTLCommandBuffer> completed) {
			const double seconds = completed.GPUEndTime - completed.GPUStartTime;
			if (seconds > 0.0)
				timestamps->accumulate("encode fallback command buffer", seconds);
		}];
	}

	[rdo_cmd commit];
	[rdo_cmd waitUntilCompleted];

#ifdef PYROWAVE_METAL_BENCH_HOOKS
	encoder->bench_last_gpu_ms += (rdo_cmd.GPUEndTime - rdo_cmd.GPUStartTime) * 1000.0;
#endif

	if (rdo_cmd.status == MTLCommandBufferStatusError)
	{
		auto *error = rdo_cmd.error;
		encoder->device->log("Encode RDO fallback command buffer failed: %s",
		                     error && error.localizedDescription ?
		                     error.localizedDescription.UTF8String : "unknown error");
		encoder->have_result = false;
		return PYROWAVE_ERROR_GENERIC;
	}

	return PYROWAVE_SUCCESS;
}

BitstreamSequenceHeader make_sequence_header(pyrowave_encoder encoder, size_t num_non_zero_blocks)
{
	BitstreamSequenceHeader header = {};
	header.width_minus_1 = uint32_t(encoder->layout.width - 1);
	header.height_minus_1 = uint32_t(encoder->layout.height - 1);
	header.sequence = encoder->sequence_count & SequenceCountMask;
	header.extended = 1;
	header.total_blocks = uint32_t(num_non_zero_blocks);
	header.code = BITSTREAM_EXTENDED_CODE_START_OF_FRAME;
	header.chroma_resolution = encoder->layout.chroma == ChromaSubsampling::Chroma444 ?
	                           CHROMA_RESOLUTION_444 : CHROMA_RESOLUTION_420;
	return header;
}

// Validates the caller's CPU buffer and copies it into the input textures.
pyrowave_result upload_cpu_input(pyrowave_encoder encoder, const pyrowave_cpu_buffer *input)
{
	auto *device = encoder->device;
	const auto &layout = encoder->layout;
	const bool chroma_420 = layout.chroma == ChromaSubsampling::Chroma420;
	const int num_planes = input->format == PYROWAVE_CPU_BUFFER_FORMAT_NV12 ? 2 : 3;

	if (input->width != layout.width || input->height != layout.height)
	{
		device->log("Input is %dx%d, but the encoder was created for %dx%d.",
		            input->width, input->height, layout.width, layout.height);
		return PYROWAVE_ERROR_INVALID_ARGUMENT;
	}

	if (chroma_420 == (input->format == PYROWAVE_CPU_BUFFER_FORMAT_YUV444P))
	{
		device->log("Input format %d does not match the encoder's chroma subsampling.",
		            int(input->format));
		return PYROWAVE_ERROR_INVALID_ARGUMENT;
	}

	for (int plane = 0; plane < num_planes; plane++)
	{
		const int plane_width = plane != 0 && chroma_420 ? layout.width / 2 : layout.width;
		const int plane_height = plane != 0 && chroma_420 ? layout.height / 2 : layout.height;
		// NV12 packs Cb and Cr into one 16bpp plane.
		const size_t bytes_per_pixel = num_planes == 2 && plane == 1 ? 2 : 1;

		if (!input->data[plane] ||
		    input->row_stride_in_bytes[plane] < size_t(plane_width) * bytes_per_pixel ||
		    input->row_stride_in_bytes[plane] * size_t(plane_height) > input->plane_size_in_bytes[plane])
		{
			device->log("Input plane %d is NULL or has an inconsistent stride and size.", plane);
			return PYROWAVE_ERROR_INVALID_ARGUMENT;
		}
	}

	if (!ensure_cpu_input(encoder, input->format))
		return PYROWAVE_ERROR_OUT_OF_DEVICE_MEMORY;

	// The textures are reused across frames, so the previous encode has to be done
	// reading them. In practice this is free: the packet queries have already
	// waited by the time a caller asks for another frame.
	if (encoder->pending)
		[encoder->pending waitUntilCompleted];

	// Both NV12 chroma views alias owned[1], so upload through the backing objects
	// rather than the sampled views.
	for (int plane = 0; plane < num_planes; plane++)
	{
		auto *texture = encoder->cpu_input.owned[plane];
		[texture replaceRegion:MTLRegionMake2D(0, 0, texture.width, texture.height)
		           mipmapLevel:0
		             withBytes:input->data[plane]
		           bytesPerRow:input->row_stride_in_bytes[plane]];
	}

	return PYROWAVE_SUCCESS;
}

pyrowave_result wrap_gpu_surfaces(pyrowave_encoder encoder, const pyrowave_gpu_input *input,
                                  bool biplanar, bool is_16bit, InputTextures &wrapped)
{
	auto *device = encoder->device;
	const auto &layout = encoder->layout;
	const bool chroma_420 = layout.chroma == ChromaSubsampling::Chroma420;
	const int chroma_width = chroma_420 ? layout.width / 2 : layout.width;
	const int chroma_height = chroma_420 ? layout.height / 2 : layout.height;
	auto surface = [&](int i) { return static_cast<IOSurfaceRef>(input->planes[i]); };

	if (biplanar)
	{
		wrapped.sampled[0] = wrapped.adopt(wrap_surface_plane(
				device, surface(0), 0, is_16bit ? MTLPixelFormatR16Unorm : MTLPixelFormatR8Unorm,
				layout.width, layout.height, false));

		auto *chroma = wrapped.adopt(wrap_surface_plane(
				device, surface(0), 1, is_16bit ? MTLPixelFormatRG16Unorm : MTLPixelFormatRG8Unorm,
				chroma_width, chroma_height, true));

		if (!wrapped.sampled[0] || !chroma)
			return PYROWAVE_ERROR_OUT_OF_DEVICE_MEMORY;

		if (!make_interleaved_chroma_views(device, wrapped, chroma))
			return PYROWAVE_ERROR_OUT_OF_DEVICE_MEMORY;
	}
	else
	{
		for (int i = 0; i < NumComponents; i++)
		{
			const int width = i == 0 ? layout.width : chroma_width;
			const int height = i == 0 ? layout.height : chroma_height;

			wrapped.sampled[i] = wrapped.adopt(wrap_surface_plane(
					device, surface(i), 0, MTLPixelFormatR8Unorm, width, height, false));

			if (!wrapped.sampled[i])
				return PYROWAVE_ERROR_OUT_OF_DEVICE_MEMORY;
		}
	}

	return PYROWAVE_SUCCESS;
}

// Acquires Metal textures for the caller's IOSurfaces from the per-encoder LRU cache,
// or wraps and caches them on miss: either one biplanar 4:2:0/4:4:4 surface (NV12/P010/'xf44'),
// or three single plane R8 surfaces.
pyrowave_result acquire_gpu_input(pyrowave_encoder encoder, const pyrowave_gpu_input *input,
                                  InputTextures &fallback, const InputTextures **out_textures)
{
	auto *device = encoder->device;
	const auto &layout = encoder->layout;
	const bool chroma_420 = layout.chroma == ChromaSubsampling::Chroma420;
	const int chroma_width = chroma_420 ? layout.width / 2 : layout.width;
	const int chroma_height = chroma_420 ? layout.height / 2 : layout.height;

	auto surface = [&](int i) { return static_cast<IOSurfaceRef>(input->planes[i]); };

	if (!surface(0))
	{
		device->log("Input planes[0] is NULL.");
		return PYROWAVE_ERROR_INVALID_ARGUMENT;
	}

	const bool biplanar = !surface(1) && !surface(2);
	if (!biplanar && (!surface(1) || !surface(2)))
	{
		device->log("Expected either one biplanar surface or three single plane surfaces.");
		return PYROWAVE_ERROR_INVALID_ARGUMENT;
	}

	// Checks a surface plane against the geometry the shaders will read.
	auto plane_matches = [&](IOSurfaceRef surf, int plane, int width, int height) {
		if (int(IOSurfaceGetPlaneCount(surf)) <= plane && !(plane == 0 && IOSurfaceGetPlaneCount(surf) == 0))
		{
			device->log("Input surface has %zu planes, needs at least %d.",
			            size_t(IOSurfaceGetPlaneCount(surf)), plane + 1);
			return false;
		}

		// A non-planar surface reports 0 planes but still answers plane 0 queries.
		const int surface_width = int(IOSurfaceGetWidthOfPlane(surf, plane));
		const int surface_height = int(IOSurfaceGetHeightOfPlane(surf, plane));

		if (surface_width != width || surface_height != height)
		{
			device->log("Input surface plane %d is %dx%d, expected %dx%d.",
			            plane, surface_width, surface_height, width, height);
			return false;
		}

		return true;
	};

	bool is_16bit = false;
	if (biplanar)
	{
		if (IOSurfaceGetPlaneCount(surface(0)) != 2)
		{
			device->log("Expected a biplanar surface in planes[0], but it has %zu planes.",
			            size_t(IOSurfaceGetPlaneCount(surface(0))));
			return PYROWAVE_ERROR_INVALID_ARGUMENT;
		}

		if (!plane_matches(surface(0), 0, layout.width, layout.height) ||
		    !plane_matches(surface(0), 1, chroma_width, chroma_height))
			return PYROWAVE_ERROR_INVALID_ARGUMENT;

		// 10-bit biplanar surfaces (e.g. 'x420', 'xf20', 'xf44') store each sample in 16 bits
		const size_t luma_bytes = IOSurfaceGetBytesPerElementOfPlane(surface(0), 0);
		if (luma_bytes != 1 && luma_bytes != 2)
		{
			device->log("Biplanar input has %zu bytes per luma sample, expected 1 or 2.", luma_bytes);
			return PYROWAVE_ERROR_INVALID_ARGUMENT;
		}
		is_16bit = luma_bytes == 2;
	}
	else
	{
		for (int i = 0; i < NumComponents; i++)
		{
			const int width = i == 0 ? layout.width : chroma_width;
			const int height = i == 0 ? layout.height : chroma_height;

			if (!plane_matches(surface(i), 0, width, height))
				return PYROWAVE_ERROR_INVALID_ARGUMENT;
		}
	}

	uint32_t ids[NumComponents] = {};
	bool cacheable = false;
	if (biplanar)
	{
		ids[0] = uint32_t(IOSurfaceGetID(surface(0)));
		cacheable = ids[0] != 0;
	}
	else
	{
		cacheable = true;
		for (int i = 0; i < NumComponents; i++)
		{
			ids[i] = uint32_t(IOSurfaceGetID(surface(i)));
			if (ids[i] == 0)
				cacheable = false;
		}
	}

	if (cacheable)
	{
		CachedSurface *victim = &encoder->surface_cache[0];
		for (size_t i = 0; i < SurfaceCacheSize; i++)
		{
			CachedSurface &slot = encoder->surface_cache[i];
			if (slot.last_used != 0 &&
			    slot.biplanar == biplanar &&
			    slot.is_16bit == is_16bit &&
			    slot.ids[0] == ids[0] &&
			    slot.ids[1] == ids[1] &&
			    slot.ids[2] == ids[2])
			{
				slot.last_used = ++encoder->surface_cache_tick;
				*out_textures = &slot.textures;
				return PYROWAVE_SUCCESS;
			}
			if (slot.last_used < victim->last_used)
				victim = &slot;
		}

		victim->textures.release_all();
		victim->last_used = 0;

		const auto result = wrap_gpu_surfaces(encoder, input, biplanar, is_16bit, victim->textures);
		if (result != PYROWAVE_SUCCESS)
		{
			victim->textures.release_all();
			return result;
		}

		for (int i = 0; i < NumComponents; i++)
			victim->ids[i] = ids[i];
		victim->biplanar = biplanar;
		victim->is_16bit = is_16bit;
		victim->last_used = ++encoder->surface_cache_tick;
		*out_textures = &victim->textures;
		return PYROWAVE_SUCCESS;
	}

	const auto result = wrap_gpu_surfaces(encoder, input, biplanar, is_16bit, fallback);
	if (result != PYROWAVE_SUCCESS)
		return result;

	*out_textures = &fallback;
	return PYROWAVE_SUCCESS;
}

}

//////
// Public API

pyrowave_result pyrowave_encoder_create(const pyrowave_encoder_create_info *info,
                                        pyrowave_encoder *encoder)
{
	if (!info || !encoder || !info->device)
		return PYROWAVE_ERROR_INVALID_ARGUMENT;

	if (info->chroma != PYROWAVE_CHROMA_SUBSAMPLING_420 &&
	    info->chroma != PYROWAVE_CHROMA_SUBSAMPLING_444)
		return PYROWAVE_ERROR_INVALID_ARGUMENT;

	const bool chroma_420 = info->chroma == PYROWAVE_CHROMA_SUBSAMPLING_420;
	if (chroma_420 && ((info->width & 1) != 0 || (info->height & 1) != 0))
	{
		info->device->log("420 subsampling requires even dimensions, got %dx%d.",
		                  info->width, info->height);
		return PYROWAVE_ERROR_INVALID_ARGUMENT;
	}


	// Deferred rather than done in pyrowave_device_create(), so that decode-only
	// users do not pay for six extra shader compiles.
	if (!ensure_encode_pipelines(info->device))
		return PYROWAVE_ERROR_SHADER_COMPILATION;

	auto created = std::unique_ptr<pyrowave_encoder_opaque>(new (std::nothrow) pyrowave_encoder_opaque);
	if (!created)
		return PYROWAVE_ERROR_OUT_OF_HOST_MEMORY;

	created->device = info->device;

	if (!created->layout.init(info->width, info->height,
	                          chroma_420 ? ChromaSubsampling::Chroma420 : ChromaSubsampling::Chroma444))
		return PYROWAVE_ERROR_INVALID_ARGUMENT;

	created->queue = [created->device->mtl newCommandQueue];
	if (!created->queue)
		return PYROWAVE_ERROR_OUT_OF_DEVICE_MEMORY;

	if (!created->wavelet.init(created->device, created->layout) ||
	    !create_encode_buffers(created.get()))
		return PYROWAVE_ERROR_OUT_OF_DEVICE_MEMORY;

	*encoder = created.release();
	return PYROWAVE_SUCCESS;
}

void pyrowave_encoder_destroy(pyrowave_encoder encoder)
{
	delete encoder;
}

pyrowave_result pyrowave_encoder_encode_gpu(pyrowave_encoder encoder,
                                            const pyrowave_gpu_input *input,
                                            const pyrowave_rate_control *rate_control)
{
	if (!encoder || !input || !rate_control)
		return PYROWAVE_ERROR_INVALID_ARGUMENT;


	InputTextures fallback;
	const InputTextures *textures = nullptr;
	auto result = acquire_gpu_input(encoder, input, fallback, &textures);
	if (result != PYROWAVE_SUCCESS)
		return result;

	// The command buffer retains the textures it reads, so cache eviction after
	// submission still leaves any in-flight encode valid.
	return encode_frame(encoder, *textures, rate_control);
}

pyrowave_result pyrowave_encoder_encode_cpu(pyrowave_encoder encoder,
                                            const pyrowave_cpu_buffer *input,
                                            const pyrowave_rate_control *rate_control)
{
	if (!encoder || !input || !rate_control)
		return PYROWAVE_ERROR_INVALID_ARGUMENT;

	if (input->format != PYROWAVE_CPU_BUFFER_FORMAT_NV12 &&
	    input->format != PYROWAVE_CPU_BUFFER_FORMAT_YUV420P &&
	    input->format != PYROWAVE_CPU_BUFFER_FORMAT_YUV444P)
		return PYROWAVE_ERROR_INVALID_ARGUMENT;


	auto result = upload_cpu_input(encoder, input);
	if (result != PYROWAVE_SUCCESS)
		return result;

	return encode_frame(encoder, encoder->cpu_input, rate_control);
}

pyrowave_result pyrowave_encoder_compute_num_packets_with_padding(pyrowave_encoder encoder,
                                                                  size_t packet_boundary,
                                                                  size_t padding_size,
                                                                  size_t *num_packets)
{
	if (!encoder || !num_packets)
		return PYROWAVE_ERROR_INVALID_ARGUMENT;

	auto result = wait_for_result(encoder);
	if (result != PYROWAVE_SUCCESS)
		return result;

	*num_packets = compute_num_packets(encoder->layout, encoder->bitstream_meta.contents,
	                                   packet_boundary, padding_size);
	return PYROWAVE_SUCCESS;
}

pyrowave_result pyrowave_encoder_compute_num_packets(pyrowave_encoder encoder, size_t packet_boundary,
                                                     size_t *num_packets)
{
	return pyrowave_encoder_compute_num_packets_with_padding(encoder, packet_boundary, 0, num_packets);
}

pyrowave_result pyrowave_encoder_compute_num_critical_packets(pyrowave_encoder encoder, int bands,
                                                              size_t packet_boundary, size_t padding_size,
                                                              size_t *num_packets)
{
	// Internal assertion.
	if (!encoder || !num_packets || bands < 0 || bands > 4)
		return PYROWAVE_ERROR_INVALID_ARGUMENT;

	auto result = wait_for_result(encoder);
	if (result != PYROWAVE_SUCCESS)
		return result;

	*num_packets = compute_num_critical_packets(encoder->layout, bands, encoder->bitstream_meta.contents,
	                                            packet_boundary, padding_size);
	return PYROWAVE_SUCCESS;
}

pyrowave_result pyrowave_encoder_packetize_with_padding(pyrowave_encoder encoder, pyrowave_packet *packets,
                                                        size_t packet_boundary, size_t padding_size,
                                                        size_t *out_packets,
                                                        void *bitstream, size_t size)
{
	if (!encoder || !packets || !out_packets || !bitstream)
		return PYROWAVE_ERROR_INVALID_ARGUMENT;

	auto result = wait_for_result(encoder);
	if (result != PYROWAVE_SUCCESS)
		return result;

	static_assert(sizeof(pyrowave_packet) == sizeof(Packet), "pyrowave_packet layout mismatch.");
	const uint8_t *bs_payload = static_cast<const uint8_t *>(encoder->bitstream.contents) + BitstreamPayloadByteOffset;
	*out_packets = packetize(encoder->layout, reinterpret_cast<Packet *>(packets), packet_boundary,
	                         bitstream, size,
	                         encoder->bitstream_meta.contents, bs_payload,
	                         padding_size);
	if (*out_packets > 0)
	{
		auto *seq_hdr = static_cast<BitstreamSequenceHeader *>(bitstream);
		if (seq_hdr->total_blocks == 0)
			seq_hdr->sequence = encoder->sequence_count & SequenceCountMask;
	}
	return PYROWAVE_SUCCESS;
}

pyrowave_result pyrowave_encoder_packetize(pyrowave_encoder encoder, pyrowave_packet *packets,
                                           size_t packet_boundary, size_t *out_packets,
                                           void *bitstream, size_t size)
{
	return pyrowave_encoder_packetize_with_padding(encoder, packets, packet_boundary, 0,
	                                               out_packets, bitstream, size);
}

pyrowave_result pyrowave_encoder_get_mapped_raw_bitstream(pyrowave_encoder encoder,
                                                          const void **mapped_bitstream,
                                                          size_t *mapped_bitstream_size,
                                                          const void **mapped_metadata,
                                                          size_t *mapped_metadata_size)
{
	if (!encoder || !mapped_bitstream || !mapped_bitstream_size ||
	    !mapped_metadata || !mapped_metadata_size)
		return PYROWAVE_ERROR_INVALID_ARGUMENT;

	auto result = wait_for_result(encoder);
	if (result != PYROWAVE_SUCCESS)
		return result;

	// Both are MTLStorageModeShared, so this is just the existing CPU pointer.
	*mapped_bitstream = static_cast<const uint8_t *>(encoder->bitstream.contents) + BitstreamPayloadByteOffset;
	*mapped_bitstream_size = bitstream_payload_capacity(encoder->bitstream);
	*mapped_metadata = encoder->bitstream_meta.contents;
	*mapped_metadata_size = encoder->bitstream_meta.length;
	return PYROWAVE_SUCCESS;
}

pyrowave_result pyrowave_encoder_get_unordered_record_frame_view(pyrowave_encoder encoder,
                                                                 uint8_t sequence_header_out[8],
                                                                 const void **payload_out,
                                                                 size_t *payload_size_out)
{
	if (!encoder || !sequence_header_out || !payload_out || !payload_size_out)
		return PYROWAVE_ERROR_INVALID_ARGUMENT;

	auto result = wait_for_result(encoder);
	if (result != PYROWAVE_SUCCESS)
		return result;

	const auto *summary = static_cast<const BitstreamSummary *>(encoder->summary_buffer.contents);
	const size_t total_words = summary->total_words;
	const size_t num_non_zero_blocks = summary->num_non_zero_blocks;
	const size_t payload_bytes = total_words * sizeof(uint32_t);
	if (num_non_zero_blocks > size_t(encoder->layout.block_count_32x32) ||
	    payload_bytes > bitstream_payload_capacity(encoder->bitstream))
		return PYROWAVE_ERROR_GENERIC;

	const BitstreamSequenceHeader header = make_sequence_header(encoder, num_non_zero_blocks);
	memcpy(sequence_header_out, &header, sizeof(header));
	*payload_out = static_cast<const uint8_t *>(encoder->bitstream.contents) + BitstreamPayloadByteOffset;
	*payload_size_out = payload_bytes;
	return PYROWAVE_SUCCESS;
}

pyrowave_result pyrowave_encoder_acquire_unordered_record_frame(pyrowave_encoder encoder,
                                                                const void **frame_data_out,
                                                                size_t *frame_size_out,
                                                                void **owner_out,
                                                                pyrowave_buffer_release_cb *release_cb_out)
{
	if (!encoder || !frame_data_out || !frame_size_out || !owner_out || !release_cb_out)
		return PYROWAVE_ERROR_INVALID_ARGUMENT;

	*frame_data_out = nullptr;
	*frame_size_out = 0;
	*owner_out = nullptr;
	*release_cb_out = nullptr;

	auto result = wait_for_result(encoder);
	if (result != PYROWAVE_SUCCESS)
		return result;

	const auto *summary = static_cast<const BitstreamSummary *>(encoder->summary_buffer.contents);
	const size_t total_words = summary->total_words;
	const size_t num_non_zero_blocks = summary->num_non_zero_blocks;
	const size_t payload_bytes = total_words * sizeof(uint32_t);
	if (num_non_zero_blocks > size_t(encoder->layout.block_count_32x32) ||
	    payload_bytes > bitstream_payload_capacity(encoder->bitstream) ||
	    !encoder->current_bitstream_slot ||
	    encoder->current_bitstream_slot->buffer != encoder->bitstream)
		return PYROWAVE_ERROR_GENERIC;

	const BitstreamSequenceHeader header = make_sequence_header(encoder, num_non_zero_blocks);
	uint8_t *base = static_cast<uint8_t *>(encoder->current_bitstream_slot->buffer.contents);
	memcpy(base + BitstreamSeqHeaderByteOffset, &header, sizeof(header));

	encoder->current_bitstream_slot->lease_count.fetch_add(1, std::memory_order_relaxed);
	auto *lease = new (std::nothrow) BitstreamLease{ encoder->current_bitstream_slot };
	if (!lease)
	{
		encoder->current_bitstream_slot->lease_count.fetch_sub(1, std::memory_order_relaxed);
		return PYROWAVE_ERROR_OUT_OF_HOST_MEMORY;
	}

	*frame_data_out = base + BitstreamSeqHeaderByteOffset;
	*frame_size_out = sizeof(BitstreamSequenceHeader) + payload_bytes;
	*owner_out = lease;
	*release_cb_out = &release_bitstream_lease;
	return PYROWAVE_SUCCESS;
}

pyrowave_result pyrowave_encoder_get_num_active_blocks(pyrowave_encoder encoder, int bands,
                                                       size_t *num_active_blocks)
{
	if (!encoder || !num_active_blocks || bands < 0 || bands > 4)
		return PYROWAVE_ERROR_INVALID_ARGUMENT;

	*num_active_blocks = get_num_active_blocks(encoder->layout, bands);
	return PYROWAVE_SUCCESS;
}

pyrowave_result pyrowave_encoder_compute_block_active_words(pyrowave_encoder encoder, int bands,
                                                            uint32_t *words, size_t word_count)
{
	// Internal assertion.
	if (!encoder || !words || bands < 0 || bands > 4)
		return PYROWAVE_ERROR_INVALID_ARGUMENT;

	// An undersized word_count is only caught by an assert in compute_block_active_words(),
	// matching the Vulkan C API. The loop there runs to get_num_active_blocks(bands)
	// regardless, so with NDEBUG this writes past the end of `words`. The caller is
	// responsible for the size, as documented in pyrowave_metal.h.
	auto result = wait_for_result(encoder);
	if (result != PYROWAVE_SUCCESS)
		return result;

	compute_block_active_words(encoder->layout, bands, words, word_count,
	                           encoder->bitstream_meta.contents);
	return PYROWAVE_SUCCESS;
}

#ifdef PYROWAVE_METAL_BENCH_HOOKS
// Not in pyrowave_metal.h: the encoder owns its command buffer and deliberately does not
// hand it out, so a caller cannot time the GPU work itself. tools/metal/bench_encode.mm
// declares this extern directly.
extern "C" double pyrowave_bench_last_gpu_ms(pyrowave_encoder encoder)
{
	return encoder ? encoder->bench_last_gpu_ms : -1.0;
}
#endif
