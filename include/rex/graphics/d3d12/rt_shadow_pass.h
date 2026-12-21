#pragma once

// Ray traced shadow mask (src/graphics/shaders/rt_shadow.cs.hlsl): inline RayQuery against the
// frame's top-level structure from RtAccel. The mask is a buffer of four floats per pixel: shadow
// (1 = lit, 0 = shadow, 0.5 = no surface), ambient visibility (1 open, 0 occluded), hit depth.
//
// Primary rays replace a depth buffer: one per mask pixel, through the frame's own projection
// (`clip_to_view`, so the mask covers the scene's viewport exactly). The command processor
// multiplies the mask into the scene at the end of the scene pass (rt_shadow_composite.ps.hlsl).

#include <cstdint>
#include <deque>
#include <memory>
#include <vector>

#include <rex/graphics/d3d12/deferred_command_list.h>
#include <rex/ui/d3d12/d3d12_api.h>
#include <rex/ui/d3d12/d3d12_provider.h>

namespace rex::graphics::d3d12 {

class RtShadowPass {
 public:

  // False without DXR tier 1.1 (inline ray queries) or when the pipeline can't be made.
  bool Initialize(const ui::d3d12::D3D12Provider& provider);

  // Records the pass after the builds in `commands`. Does nothing without a camera or a TLAS.
  // `light_toward`: unit vector toward the light in the structures' space, or null for
  // rt_shadow_light.
  // `clip_to_view`: row-vector 4x4 from host clip space (the scene viewport's NDC) to the
  // structures' view space.
  void Dispatch(DeferredCommandList& commands, D3D12_GPU_VIRTUAL_ADDRESS tlas,
                uint64_t current_submission, uint64_t completed_submission,
                const float* light_toward, const float clip_to_view[16],
                uint32_t scene_width, uint32_t scene_height,
                // RtAccel's stream_out_address() and geometry_offsets_address().
                D3D12_GPU_VIRTUAL_ADDRESS positions, D3D12_GPU_VIRTUAL_ADDRESS geometry_offsets,
                // For bounce light: `clip_from_view`, the inverse of clip_to_view; a
                // shader-visible table with a Texture2DMS SRV of the scene's colour (null SRV and
                // gi off if none) and where the scene viewport starts in it.
                const float clip_from_view[16], D3D12_GPU_DESCRIPTOR_HANDLE scene_color,
                bool scene_color_valid, int32_t color_offset_x, int32_t color_offset_y,
                // The start of the bindless view heap (the draws' textures by RtAccel's indices),
                // or a null handle when bindless isn't used (no draw has a texture index then).
                D3D12_GPU_DESCRIPTOR_HANDLE bindless_views);

  // The latest mask, valid from the frame it was recorded in; null before the first dispatch.
  ID3D12Resource* mask() const { return mask_.Get(); }
  uint32_t mask_width() const { return mask_width_; }
  uint32_t mask_height() const { return mask_height_; }

  // The overlay that draws the mask over the final image (rt_shadow_view): root constants
  // (output width, height, mask width, height, mode), root UAV u0 = the mask, table u1 = output.
  ID3D12RootSignature* overlay_root_signature() const { return overlay_root_signature_.Get(); }
  ID3D12PipelineState* overlay_pipeline() const { return overlay_pipeline_.Get(); }

  // The composite into the scene: root constants b0 (viewport origin, size, mask width, height,
  // strength), root UAV u0 = the mask. The pipeline must match the bound render targets, so one is
  // made per format and sample count; null if it can't be.
  ID3D12RootSignature* composite_root_signature() const {
    return composite_root_signature_.Get();
  }
  // replace: no blending, the composite writes the pixel's whole colour (rt_pbr).
  ID3D12PipelineState* GetCompositePipeline(DXGI_FORMAT color_format, DXGI_FORMAT depth_format,
                                            uint32_t sample_count, uint32_t sample_mask,
                                            bool replace);

 private:
  struct Constants {
    float clip_to_view[16];
    float light_direction[3];
    float bias;
    float max_distance;
    uint32_t width, height;
    float ao_radius;
    uint32_t ao_rays;
    float sun_radius;
    float reflection_strength;
    float emissive_strength;  // and fills the register before the matrix
    float clip_from_view[16];
    uint32_t gi_rays;
    float gi_distance;
    int32_t color_offset[2];  // the scene viewport's origin in the colour render target
    // rt_probe: x | y << 13 | the pass of the frame << 26, the pixel whose draw the trace writes
    // down; 0xFFFFFFFF none.
    uint32_t probe;
    float specular_strength;
    // rt_pbr: the sun's colour for every surface and the sky's (half of their light, as the
    // game's), six half floats: sun r | g << 16, sun b | sky r << 16, sky g | b << 16.
    uint32_t pbr_light[3];
    float parallax;    // rt_parallax: relief depth in texels; 0 none
  };
  // D3D12 allows 64 root signature DWORDs: these constants, 4 root views (2 each), 2 tables.
  static_assert(sizeof(Constants) / 4 + 4 * 2 + 2 <= 64, "rt_shadow root signature too big");
  struct Job {
    RtShadowPass* pass;
    uint64_t submission;
    Constants constants;
    D3D12_GPU_DESCRIPTOR_HANDLE scene_color;
    D3D12_GPU_DESCRIPTOR_HANDLE bindless_views;
    D3D12_GPU_VIRTUAL_ADDRESS positions, geometry_offsets;
    D3D12_GPU_VIRTUAL_ADDRESS tlas;
    Microsoft::WRL::ComPtr<ID3D12Resource> mask;
    Microsoft::WRL::ComPtr<ID3D12Resource> readback;  // rt_shadow_debug: a copy of the mask to count
  };

  static void Record(ID3D12GraphicsCommandList* command_list, void* context);

  Microsoft::WRL::ComPtr<ID3D12Device> device_;
  Microsoft::WRL::ComPtr<ID3D12RootSignature> root_signature_;
  Microsoft::WRL::ComPtr<ID3D12PipelineState> pipeline_;
  Microsoft::WRL::ComPtr<ID3D12RootSignature> overlay_root_signature_;
  Microsoft::WRL::ComPtr<ID3D12PipelineState> overlay_pipeline_;
  Microsoft::WRL::ComPtr<ID3D12RootSignature> composite_root_signature_;
  struct CompositePipeline {
    DXGI_FORMAT color_format;
    DXGI_FORMAT depth_format;
    uint32_t sample_count;
    uint32_t sample_mask;
    bool replace;
    Microsoft::WRL::ComPtr<ID3D12PipelineState> pipeline;  // null: creation failed
  };
  std::vector<CompositePipeline> composite_pipelines_;
  Microsoft::WRL::ComPtr<ID3D12Resource> mask_;
  uint32_t mask_width_ = 0, mask_height_ = 0;
  std::deque<std::unique_ptr<Job>> jobs_;
  uint32_t debug_counter_ = 0;
  uint32_t pass_in_frame_ = 0;  // dispatches since NextFrame

 public:
  // At the end of each frame: the next dispatch is the next frame's first pass.
  void NextFrame() { pass_in_frame_ = 0; }
};

}  // namespace rex::graphics::d3d12
