#pragma once

// Builds the frame's DXR acceleration structures on the GPU from stream output.
//
// Each scene draw (depth-tested and depth-writing, before the scene's resolve) gets a pipeline
// with stream output (PipelineDescription::rt_stream_out): its vertex shader's host clip-space
// positions, xyz, go to a region of one buffer as a triangle list. Skinned characters come out
// posed. Host clip xyz is an affine image of the game's view space (the guest projection, then
// Xenia's NDC scale and offset), so one bottom-level structure with a geometry per draw, under one
// instance carrying the inverse of that map, puts everything in view space. It is rebuilt every
// frame; nothing is read back on the CPU.

#include <cstdint>
#include <deque>
#include <memory>
#include <vector>

#include <rex/graphics/d3d12/deferred_command_list.h>
#include <rex/ui/d3d12/d3d12_api.h>

namespace rex::graphics::d3d12 {

class RtAccel {
 public:
  static constexpr uint64_t kStreamOutBytes = uint64_t(64) << 20;
  static constexpr uint32_t kMaxDraws = 4096;
  // Geometry offsets keep their flags in bits 27-31 (kGeometryEntryBytes).
  static_assert(kStreamOutBytes <= (uint64_t(1) << 27));
  // A stream output vertex: host clip xyz, the view-space normal xyz, the albedo's texture
  // coordinate xy (each a gap without one): RT_VERTEX_STRIDE in rt_layout.hlsli.
  static constexpr uint32_t kVertexStride = 40;

  // False when the device has no DXR tier 1.0.
  bool Initialize(ID3D12Device* device, D3D12_RAYTRACING_TIER tier);

  // Stream output for this frame's draws, in order: whether `vertex_count` more output vertices
  // fit, then the target for the draw that got its stream output pipeline.
  bool HasStreamOutSpace(uint32_t vertex_count) const;
  // see_through: cut-out or blended (leaves): built non-opaque, so shadow and occlusion rays skip
  // it (RAY_FLAG_CULL_NON_OPAQUE), and flagged in bit 31 of its geometry offset for camera rays.
  // has_normal: its vertices carry a normal, and its pixels are relit (bit 30) with `light`, the
  // draw's own sun colour (rgb) and summed ambient (rgb), light[6] 1 if it had a specular term.
  // mirror: it samples a copy of the scene (Giants' water and crystals): it reflects (bit 27).
  D3D12_STREAM_OUTPUT_BUFFER_VIEW AddStreamOutDraw(uint32_t vertex_count, bool see_through,
                                                   bool has_normal, const float light[7],
                                                   bool mirror);
  // The last added draw's textures, once known (after its texture request): bindless SRV
  // indices of its albedo, specular map and normal map, RT_NO_TEXTURE for none; layered: its
  // shader blends terrain or water layers (bit 28).
  void SetLastDrawTextures(uint32_t albedo, uint32_t specular_map, uint32_t normal_map,
                           uint32_t lightmap,
                           bool layered);
  // The last added draw's pixel shader hash, for rt_probe.
  void SetLastDrawShader(uint64_t hash) {
    if (!draws_.empty()) draws_.back().shader_hash = hash;
  }
  uint32_t frame_draw_count() const { return uint32_t(draws_.size()); }
  // Draws streamed since the last build (BuildFrame): what the next composite has to light.
  bool has_fresh_draws() const { return fresh_from_ < draws_.size(); }

  // Records a build of all of this frame's stream output so far into `commands`; the draws added
  // since the previous build are fresh (bit 29 of their geometry offset). A frame can be built
  // several times (Giants resolves its scene more than once): each composite lights the pixels of
  // its fresh draws, with all of the frame's geometry casting shadows. `clip_from_view`:
  // row-vector 4x4, host clip = (view xyz, 1) * M. False when nothing was built (tlas_address()
  // is then 0).
  // shortcut: one projection for the whole frame (the latest build's); a game that changes it
  // between resolves would get its earlier geometry misplaced.
  bool BuildFrame(const float clip_from_view[16], DeferredCommandList& commands,
                  uint64_t current_submission, uint64_t completed_submission);

  // After the passes that read a build: records giving the stream output back to the draws.
  void FinishFrame(DeferredCommandList& commands);

  // At the end of the frame: records clearing its stream output for the next one.
  void EndFrame(DeferredCommandList& commands, uint64_t current_submission);

  // The latest top-level structure, valid until its submission completes.
  D3D12_GPU_VIRTUAL_ADDRESS tlas_address() const { return tlas_address_; }
  // For reading a hit's triangle (its normal), until FinishFrame: the stream output
  // (kVertexStride-byte vertices, a triangle list per geometry) and the byte offset of each geometry's
  // vertices in it, one uint32 per geometry index.
  D3D12_GPU_VIRTUAL_ADDRESS stream_out_address() const {
    return stream_out_->GetGPUVirtualAddress();
  }
  // Per geometry: RT_GEOMETRY_ENTRY_BYTES (rt_layout.hlsli has the fields).
  static constexpr uint32_t kGeometryEntryBytes = 64;
  D3D12_GPU_VIRTUAL_ADDRESS geometry_offsets_address() const { return geometry_offsets_address_; }
  uint64_t last_vertex_count() const { return last_vertex_count_; }

 private:
  struct Draw {
    uint64_t offset_bytes;
    uint32_t vertex_count;
    bool see_through;
    bool has_normal;
    float light[7];  // relit: the draw's own sun colour, summed ambient and specular flag
    bool mirror;
    uint32_t albedo;        // bindless SRV index, RT_NO_TEXTURE none
    uint32_t specular_map;
    uint32_t normal_map;
    uint32_t lightmap;
    uint64_t shader_hash;
    bool layered;
  };
  struct Job {
    RtAccel* accel;
    uint64_t submission;
    std::vector<D3D12_RAYTRACING_GEOMETRY_DESC> geometries;
    std::vector<bool> has_normal;
    uint64_t used_bytes;
    uint32_t draw_count;
    Microsoft::WRL::ComPtr<ID3D12Resource> blas, blas_scratch, instances, tlas, tlas_scratch,
        offsets;
    uint64_t blas_size = 0, blas_scratch_size = 0, instances_size = 0, tlas_size = 0,
             tlas_scratch_size = 0, offsets_size = 0;
  };

  static void RecordJob(ID3D12GraphicsCommandList* command_list, void* context);
  static void RecordClear(ID3D12GraphicsCommandList* command_list, void* context);
  static void RecordResume(ID3D12GraphicsCommandList* command_list, void* context);
  std::unique_ptr<Job> TakeJob(uint64_t current_submission);
  Microsoft::WRL::ComPtr<ID3D12Resource> CreateBuffer(uint64_t size, D3D12_HEAP_TYPE heap,
                                                      D3D12_RESOURCE_STATES state,
                                                      D3D12_RESOURCE_FLAGS flags);
  // Grows `buffer` to at least `size` bytes.
  bool Reserve(Microsoft::WRL::ComPtr<ID3D12Resource>& buffer, uint64_t& capacity, uint64_t size,
               D3D12_HEAP_TYPE heap, D3D12_RESOURCE_STATES state, D3D12_RESOURCE_FLAGS flags);

  Microsoft::WRL::ComPtr<ID3D12Device5> device_;
  // Vertices, then kMaxDraws 8-byte filled-size counters. In STREAM_OUT between builds.
  Microsoft::WRL::ComPtr<ID3D12Resource> stream_out_;
  // Copied over the used part after each build: draws that output fewer vertices than counted
  // (strip restarts) leave zeros, degenerate triangles, and the counters start at 0 again.
  Microsoft::WRL::ComPtr<ID3D12Resource> zeros_;
  std::vector<Draw> draws_;
  uint64_t used_bytes_ = 0;

  std::deque<std::unique_ptr<Job>> jobs_;
  std::vector<std::unique_ptr<Job>> free_jobs_;
  D3D12_GPU_VIRTUAL_ADDRESS tlas_address_ = 0;
  D3D12_GPU_VIRTUAL_ADDRESS geometry_offsets_address_ = 0;
  uint64_t last_vertex_count_ = 0;
  size_t fresh_from_ = 0;           // draws_ from here on haven't been built yet
  bool resume_pending_ = false;     // built, the stream output not given back to the draws yet
};

}  // namespace rex::graphics::d3d12
