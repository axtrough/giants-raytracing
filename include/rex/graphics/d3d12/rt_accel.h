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

  // False when the device has no DXR tier 1.0.
  bool Initialize(ID3D12Device* device, D3D12_RAYTRACING_TIER tier);

  // Stream output for this frame's draws, in order: whether `vertex_count` more output vertices
  // fit, then the target for the draw that got its stream output pipeline.
  bool HasStreamOutSpace(uint32_t vertex_count) const;
  // see_through: cut-out or blended (leaves): built non-opaque, so shadow and occlusion rays skip
  // it (RAY_FLAG_CULL_NON_OPAQUE), and flagged in bit 31 of its geometry offset for camera rays.
  D3D12_STREAM_OUTPUT_BUFFER_VIEW AddStreamOutDraw(uint32_t vertex_count, bool see_through);
  uint32_t frame_draw_count() const { return uint32_t(draws_.size()); }

  // Records the builds from this frame's stream output into `commands` and starts the next
  // frame's. `clip_from_view`: row-vector 4x4, host clip = (view xyz, 1) * M; null only clears
  // the frame's stream output. False when nothing was built (tlas_address() is then 0).
  bool BuildFrame(const float clip_from_view[16], DeferredCommandList& commands,
                  uint64_t current_submission, uint64_t completed_submission);

  // After the passes that read this frame's structure and stream output: records clearing the
  // stream output for the next frame.
  void FinishFrame(DeferredCommandList& commands);

  // The latest top-level structure, valid until its submission completes.
  D3D12_GPU_VIRTUAL_ADDRESS tlas_address() const { return tlas_address_; }
  // For reading a hit's triangle (its normal), until FinishFrame: the stream output (12-byte
  // host clip positions, a triangle list per geometry) and the byte offset of each geometry's
  // vertices in it, one uint32 per geometry index.
  D3D12_GPU_VIRTUAL_ADDRESS stream_out_address() const {
    return stream_out_->GetGPUVirtualAddress();
  }
  D3D12_GPU_VIRTUAL_ADDRESS geometry_offsets_address() const { return geometry_offsets_address_; }
  uint64_t last_vertex_count() const { return last_vertex_count_; }

 private:
  struct Draw {
    uint64_t offset_bytes;
    uint32_t vertex_count;
    bool see_through;
  };
  struct Job {
    RtAccel* accel;
    uint64_t submission;
    std::vector<D3D12_RAYTRACING_GEOMETRY_DESC> geometries;
    uint64_t used_bytes;
    uint32_t draw_count;
    Microsoft::WRL::ComPtr<ID3D12Resource> blas, blas_scratch, instances, tlas, tlas_scratch,
        offsets;
    uint64_t blas_size = 0, blas_scratch_size = 0, instances_size = 0, tlas_size = 0,
             tlas_scratch_size = 0, offsets_size = 0;
  };

  static void RecordJob(ID3D12GraphicsCommandList* command_list, void* context);
  static void RecordClear(ID3D12GraphicsCommandList* command_list, void* context);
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
  Job* unfinished_job_ = nullptr;  // built, its clear not recorded yet
};

}  // namespace rex::graphics::d3d12
