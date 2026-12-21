#include <rex/graphics/d3d12/rt_shadow_pass.h>

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>

#include <rex/cvar.h>
#include <rex/logging.h>
#include <rex/math.h>
#include <rex/ui/d3d12/d3d12_util.h>

#include "../shaders/rt_layout.hlsli"
#include "../shaders/bytecode/d3d12_6_5/rt_shadow_cs.h"
#include "../shaders/bytecode/d3d12_6_5/rt_shadow_view_cs.h"
#include "../shaders/bytecode/d3d12_6_5/rt_shadow_composite_ps.h"
#include "../shaders/bytecode/d3d12_6_5/rt_shadow_composite_vs.h"

REXCVAR_DEFINE_STRING(rt_shadow_light, "0.3 1 0.2", "GPU/D3D12",
                      "Direction toward the light, in the space of the acceleration structures")
    .lifecycle(rex::cvar::Lifecycle::kHotReload);
REXCVAR_DEFINE_STRING(rt_shadow_size, "", "GPU/D3D12",
                      "Size of the shadow mask, WIDTHxHEIGHT; empty: the scene's own size (one ray "
                      "per scene pixel, so it follows resolution_scale)")
    .lifecycle(rex::cvar::Lifecycle::kHotReload);
REXCVAR_DEFINE_BOOL(rt_shadow_debug, false, "GPU/D3D12",
                    "Every 300 frames read the shadow mask back and log how much of it is lit, "
                    "shadowed or empty")
    .lifecycle(rex::cvar::Lifecycle::kHotReload);
REXCVAR_DEFINE_INT32(rt_ao_rays, 4, "GPU/D3D12",
                     "Ray traced ambient occlusion rays per scene pixel; 0 turns it off")
    .lifecycle(rex::cvar::Lifecycle::kHotReload);
REXCVAR_DEFINE_DOUBLE(rt_ao_radius, 2.0, "GPU/D3D12",
                      "How far an occluder darkens a surface, in the game's view space units")
    .lifecycle(rex::cvar::Lifecycle::kHotReload);
REXCVAR_DEFINE_DOUBLE(rt_shadow_softness, 2.0, "GPU/D3D12",
                      "Sun disc angular radius in degrees: how soft ray traced shadow edges get; "
                      "0 hard")
    .lifecycle(rex::cvar::Lifecycle::kHotReload);
REXCVAR_DEFINE_INT32(rt_gi_rays, 2, "GPU/D3D12",
                     "Ray traced bounce light (GI) rays per scene pixel; 0 turns it off")
    .lifecycle(rex::cvar::Lifecycle::kHotReload);
REXCVAR_DEFINE_DOUBLE(rt_gi_distance, 20.0, "GPU/D3D12",
                      "How far bounce light rays reach, in the game's view space units")
    .lifecycle(rex::cvar::Lifecycle::kHotReload);
REXCVAR_DEFINE_DOUBLE(rt_emissive_strength, 1.0, "GPU/D3D12",
                      "Glow of bright saturated texture parts (eyes, gems, glowing tips, fire) on "
                      "characters and props: they stay bright in shadow and light their "
                      "surroundings through bounce light; 0 none")
    .lifecycle(rex::cvar::Lifecycle::kHotReload);
REXCVAR_DEFINE_DOUBLE(rt_reflection_strength, 1.0, "GPU/D3D12",
                      "Reflections on water and glass (draws that sample the scene's copy) and on "
                      "polished parts by their specular map (metal), times Fresnel; 0 off")
    .lifecycle(rex::cvar::Lifecycle::kHotReload);
REXCVAR_DEFINE_STRING(rt_probe, "", "GPU/D3D12",
                      "\"X Y\": with rt_shadow_debug, log which streamed draw (geometry index) is "
                      "seen at that mask pixel; with it set, rt_log the frame's draws by index")
    .lifecycle(rex::cvar::Lifecycle::kHotReload);
REXCVAR_DEFINE_BOOL(rt_pbr, false, "GPU/D3D12",
                    "Light every textured surface from its own material only (albedo, normal map, "
                    "specular map): ray traced sun, sky, bounce light, glow and reflections replace "
                    "the game's lighting")
    .lifecycle(rex::cvar::Lifecycle::kHotReload);
REXCVAR_DEFINE_STRING(rt_pbr_sun, "0.5 0.46 0.4", "GPU/D3D12",
                      "\"R G B\": rt_pbr's sun colour (half of its light, as the game's colours)")
    .lifecycle(rex::cvar::Lifecycle::kHotReload);
REXCVAR_DEFINE_STRING(rt_pbr_sky, "0.24 0.26 0.32", "GPU/D3D12",
                      "\"R G B\": rt_pbr's sky (ambient) colour, occluded by the traced ambient "
                      "occlusion")
    .lifecycle(rex::cvar::Lifecycle::kHotReload);
REXCVAR_DEFINE_DOUBLE(rt_pbr_lightmap, 1.0, "GPU/D3D12",
                      "rt_pbr: the baked lightmaps (fences, stairs, ground) shade and tint the sky "
                      "light, times this; 0 leaves those surfaces lit by the sun only")
    .lifecycle(rex::cvar::Lifecycle::kHotReload);
REXCVAR_DEFINE_DOUBLE(rt_parallax, 6.0, "GPU/D3D12",
                      "rt_pbr: relief (parallax occlusion) on the lightmapped world (ground, stairs, "
                      "fences), the texture's brightness as height; depth in texels, 0 none")
    .lifecycle(rex::cvar::Lifecycle::kHotReload);
REXCVAR_DEFINE_DOUBLE(rt_specular_strength, 1.0, "GPU/D3D12",
                      "Sun highlights (GGX, Fresnel) on surfaces the game gave a specular term, "
                      "shadowed by the traced sun ray; 0 none")
    .lifecycle(rex::cvar::Lifecycle::kHotReload);
REXCVAR_DEFINE_DOUBLE(rt_shadow_bias, 0.02, "GPU/D3D12",
                      "How far the shadow ray starts back along the primary ray")
    .lifecycle(rex::cvar::Lifecycle::kHotReload);
REXCVAR_DEFINE_DOUBLE(rt_shadow_max_distance, 1000.0, "GPU/D3D12", "Longest ray of the shadow pass")
    .lifecycle(rex::cvar::Lifecycle::kHotReload);

namespace rex::graphics::d3d12 {

namespace {

void Normalize(float v[3]) {
  const float length = std::sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
  if (length > 0.0f) {
    for (int i = 0; i < 3; ++i) v[i] /= length;
  }
}


}  // namespace

bool RtShadowPass::Initialize(const ui::d3d12::D3D12Provider& provider) {
  if (provider.GetRaytracingTier() < D3D12_RAYTRACING_TIER_1_1) {
    return false;
  }
  ID3D12Device* device = provider.GetDevice();
  device_ = device;

  D3D12_ROOT_PARAMETER parameters[7] = {};
  parameters[0].ParameterType = D3D12_ROOT_PARAMETER_TYPE_32BIT_CONSTANTS;
  parameters[0].Constants.ShaderRegister = 0;
  parameters[0].Constants.Num32BitValues = sizeof(Constants) / 4;
  parameters[1].ParameterType = D3D12_ROOT_PARAMETER_TYPE_SRV;  // the acceleration structure
  parameters[1].Descriptor.ShaderRegister = 0;
  parameters[2].ParameterType = D3D12_ROOT_PARAMETER_TYPE_UAV;
  parameters[2].Descriptor.ShaderRegister = 0;
  parameters[3].ParameterType = D3D12_ROOT_PARAMETER_TYPE_SRV;  // stream output positions
  parameters[3].Descriptor.ShaderRegister = 1;
  parameters[4].ParameterType = D3D12_ROOT_PARAMETER_TYPE_SRV;  // geometry offsets
  parameters[4].Descriptor.ShaderRegister = 2;
  D3D12_DESCRIPTOR_RANGE color_range = {};  // the scene's colour, for bounce light
  color_range.RangeType = D3D12_DESCRIPTOR_RANGE_TYPE_SRV;
  color_range.NumDescriptors = 1;
  color_range.BaseShaderRegister = 3;
  parameters[5].ParameterType = D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE;
  parameters[5].DescriptorTable.NumDescriptorRanges = 1;
  parameters[5].DescriptorTable.pDescriptorRanges = &color_range;
  // The draws' textures: the whole bindless view heap (Texture2DArray views, as Xenia makes them),
  // indexed by RtAccel's absolute descriptor indices.
  D3D12_DESCRIPTOR_RANGE texture_range = {};
  texture_range.RangeType = D3D12_DESCRIPTOR_RANGE_TYPE_SRV;
  texture_range.NumDescriptors = UINT_MAX;
  texture_range.BaseShaderRegister = 0;
  texture_range.RegisterSpace = 1;
  parameters[6].ParameterType = D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE;
  parameters[6].DescriptorTable.NumDescriptorRanges = 1;
  parameters[6].DescriptorTable.pDescriptorRanges = &texture_range;
  D3D12_STATIC_SAMPLER_DESC sampler = {};
  sampler.Filter = D3D12_FILTER_MIN_MAG_MIP_LINEAR;
  sampler.AddressU = D3D12_TEXTURE_ADDRESS_MODE_WRAP;
  sampler.AddressV = D3D12_TEXTURE_ADDRESS_MODE_WRAP;
  sampler.AddressW = D3D12_TEXTURE_ADDRESS_MODE_CLAMP;
  sampler.MaxLOD = D3D12_FLOAT32_MAX;
  sampler.ShaderRegister = 0;
  sampler.ShaderVisibility = D3D12_SHADER_VISIBILITY_ALL;
  D3D12_ROOT_SIGNATURE_DESC root_desc = {};
  root_desc.NumParameters = 7;
  root_desc.pParameters = parameters;
  root_desc.NumStaticSamplers = 1;
  root_desc.pStaticSamplers = &sampler;
  root_signature_.Attach(ui::d3d12::util::CreateRootSignature(provider, root_desc));
  if (!root_signature_) {
    return false;
  }
  D3D12_COMPUTE_PIPELINE_STATE_DESC pipeline_desc = {};
  pipeline_desc.pRootSignature = root_signature_.Get();
  pipeline_desc.CS = {rt_shadow_cs, sizeof(rt_shadow_cs)};
  if (FAILED(device->CreateComputePipelineState(&pipeline_desc, IID_PPV_ARGS(&pipeline_)))) {
    REXLOG_WARN("RtShadowPass: failed to create the pipeline (shader model 6.5 needed)");
    return false;
  }

  // The overlay is only for looking at the mask: without it the pass still works.
  D3D12_DESCRIPTOR_RANGE output_range = {};
  output_range.RangeType = D3D12_DESCRIPTOR_RANGE_TYPE_UAV;
  output_range.NumDescriptors = 1;
  output_range.BaseShaderRegister = 1;
  D3D12_ROOT_PARAMETER overlay_parameters[3] = {};
  overlay_parameters[0].ParameterType = D3D12_ROOT_PARAMETER_TYPE_32BIT_CONSTANTS;
  overlay_parameters[0].Constants.Num32BitValues = 5;
  overlay_parameters[1].ParameterType = D3D12_ROOT_PARAMETER_TYPE_UAV;
  overlay_parameters[2].ParameterType = D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE;
  overlay_parameters[2].DescriptorTable.NumDescriptorRanges = 1;
  overlay_parameters[2].DescriptorTable.pDescriptorRanges = &output_range;
  D3D12_ROOT_SIGNATURE_DESC overlay_desc = {};
  overlay_desc.NumParameters = 3;
  overlay_desc.pParameters = overlay_parameters;
  overlay_root_signature_.Attach(ui::d3d12::util::CreateRootSignature(provider, overlay_desc));
  if (overlay_root_signature_) {
    D3D12_COMPUTE_PIPELINE_STATE_DESC overlay_pipeline_desc = {};
    overlay_pipeline_desc.pRootSignature = overlay_root_signature_.Get();
    overlay_pipeline_desc.CS = {rt_shadow_view_cs, sizeof(rt_shadow_view_cs)};
    if (FAILED(device->CreateComputePipelineState(&overlay_pipeline_desc,
                                                  IID_PPV_ARGS(&overlay_pipeline_)))) {
      overlay_pipeline_.Reset();
    }
  }

  D3D12_ROOT_PARAMETER composite_parameters[2] = {};
  composite_parameters[0].ParameterType = D3D12_ROOT_PARAMETER_TYPE_32BIT_CONSTANTS;
  composite_parameters[0].Constants.Num32BitValues = 17;
  composite_parameters[0].ShaderVisibility = D3D12_SHADER_VISIBILITY_PIXEL;
  composite_parameters[1].ParameterType = D3D12_ROOT_PARAMETER_TYPE_UAV;
  composite_parameters[1].ShaderVisibility = D3D12_SHADER_VISIBILITY_PIXEL;
  D3D12_ROOT_SIGNATURE_DESC composite_desc = {};
  composite_desc.NumParameters = 2;
  composite_desc.pParameters = composite_parameters;
  composite_root_signature_.Attach(ui::d3d12::util::CreateRootSignature(provider, composite_desc));
  return true;
}

ID3D12PipelineState* RtShadowPass::GetCompositePipeline(DXGI_FORMAT color_format,
                                                       DXGI_FORMAT depth_format,
                                                       uint32_t sample_count,
                                                       uint32_t sample_mask, bool replace) {
  if (!composite_root_signature_) return nullptr;
  for (const CompositePipeline& entry : composite_pipelines_) {
    if (entry.color_format == color_format && entry.depth_format == depth_format &&
        entry.sample_count == sample_count && entry.sample_mask == sample_mask &&
        entry.replace == replace) {
      return entry.pipeline.Get();
    }
  }
  D3D12_GRAPHICS_PIPELINE_STATE_DESC desc = {};
  desc.pRootSignature = composite_root_signature_.Get();
  desc.VS = {rt_shadow_composite_vs, sizeof(rt_shadow_composite_vs)};
  desc.PS = {rt_shadow_composite_ps, sizeof(rt_shadow_composite_ps)};
  // dest = dest * shader colour, alpha kept.
  D3D12_RENDER_TARGET_BLEND_DESC& blend = desc.BlendState.RenderTarget[0];
  blend.BlendEnable = replace ? FALSE : TRUE;
  // dest * src.rgb (bounce light) + dest * src.a (shadow and occlusion).
  blend.SrcBlend = D3D12_BLEND_DEST_COLOR;
  blend.DestBlend = D3D12_BLEND_SRC_ALPHA;
  blend.BlendOp = D3D12_BLEND_OP_ADD;
  blend.SrcBlendAlpha = D3D12_BLEND_ZERO;
  blend.DestBlendAlpha = D3D12_BLEND_ONE;
  blend.BlendOpAlpha = D3D12_BLEND_OP_ADD;
  blend.RenderTargetWriteMask = D3D12_COLOR_WRITE_ENABLE_RED | D3D12_COLOR_WRITE_ENABLE_GREEN |
                                D3D12_COLOR_WRITE_ENABLE_BLUE;
  desc.SampleMask = sample_mask;
  desc.RasterizerState.FillMode = D3D12_FILL_MODE_SOLID;
  desc.RasterizerState.CullMode = D3D12_CULL_MODE_NONE;
  desc.RasterizerState.DepthClipEnable = TRUE;
  // Depth off, but the format must match the bound depth buffer.
  desc.DSVFormat = depth_format;
  desc.PrimitiveTopologyType = D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE;
  desc.NumRenderTargets = 1;
  desc.RTVFormats[0] = color_format;
  desc.SampleDesc.Count = sample_count;
  CompositePipeline entry = {color_format, depth_format, sample_count, sample_mask, replace};
  if (FAILED(device_->CreateGraphicsPipelineState(&desc, IID_PPV_ARGS(&entry.pipeline)))) {
    REXLOG_WARN("RtShadowPass: no composite pipeline for format {} with {} samples",
                uint32_t(color_format), sample_count);
    entry.pipeline.Reset();
  }
  composite_pipelines_.push_back(entry);
  return composite_pipelines_.back().pipeline.Get();
}

void RtShadowPass::Dispatch(DeferredCommandList& commands, D3D12_GPU_VIRTUAL_ADDRESS tlas,
                            uint64_t current_submission, uint64_t completed_submission,
                            const float* light_toward, const float clip_to_view[16],
                            uint32_t scene_width, uint32_t scene_height,
                            D3D12_GPU_VIRTUAL_ADDRESS positions,
                            D3D12_GPU_VIRTUAL_ADDRESS geometry_offsets,
                            const float clip_from_view[16],
                            D3D12_GPU_DESCRIPTOR_HANDLE scene_color, bool scene_color_valid,
                            int32_t color_offset_x, int32_t color_offset_y,
                            D3D12_GPU_DESCRIPTOR_HANDLE bindless_views) {
  while (!jobs_.empty() && jobs_.front()->submission <= completed_submission) {
    if (jobs_.front()->readback) {
      const Job& done = *jobs_.front();
      const size_t count = size_t(done.constants.width) * done.constants.height;
      const uint32_t cells = ((done.constants.width + RT_RAY_GRID - 1) / RT_RAY_GRID) *
                             ((done.constants.height + RT_RAY_GRID - 1) / RT_RAY_GRID);
      void* mapped;
      if (SUCCEEDED(done.readback->Map(0, nullptr, &mapped))) {
        const float* values = static_cast<const float*>(mapped);
        size_t lit = 0, shadow = 0, empty = 0;
        for (size_t i = 0; i < count; ++i) {
          const float shadow_value = values[i * (RT_MASK_STRIDE / 4)];
          (shadow_value > 0.75f ? lit : shadow_value < 0.25f ? shadow : empty)++;
        }
        if (done.constants.probe != 0xFFFFFFFFu) {
          // After the pixels and the ray lines: geometry index + 1 (0: nothing hit).
          // One slot per pass of the frame (the last pass's for the rest).
          for (uint32_t slot = 0; slot < RT_PROBE_SLOTS; ++slot) {
            uint32_t probed[4];
            std::memcpy(probed,
                        static_cast<const uint8_t*>(mapped) + count * RT_MASK_STRIDE +
                            cells * RT_RAY_SLOTS * RT_RAY_SLOT_BYTES + slot * 16,
                        sizeof(probed));
            if (!probed[0]) continue;
            // Flags: bits 0-4 the entry's bits 27-31 (mirror, -, fresh, relit, see-through),
            // bit 8 has an albedo texture, bit 9 a specular map.
            REXLOG_INFO("RtProbe: pixel {} {} pass {} sees geometry {}, ps {:016X}, relit {} "
                        "albedo {} specular {}",
                        done.constants.probe & 0x1FFF, (done.constants.probe >> 13) & 0x1FFF,
                        slot, probed[0] - 1, uint64_t(probed[1]) | (uint64_t(probed[2]) << 32),
                        (probed[3] >> 3) & 1, (probed[3] >> 8) & 1, (probed[3] >> 9) & 1);
          }
        }
        done.readback->Unmap(0, nullptr);
        REXLOG_INFO("RtShadowPass: mask {}x{}: {:.1f}% lit, {:.1f}% shadowed, {:.1f}% no surface, "
                    "light toward {:.3f} {:.3f} {:.3f}",
                    done.constants.width, done.constants.height, 100.0 * lit / count,
                    100.0 * shadow / count, 100.0 * empty / count, done.constants.light_direction[0],
                    done.constants.light_direction[1], done.constants.light_direction[2]);
      }
    }
    jobs_.pop_front();
  }
  if (!tlas || !pipeline_) {
    return;
  }

  unsigned width = 0, height = 0;
  if (REXCVAR_GET(rt_shadow_size).empty()) {
    width = scene_width;
    height = scene_height;
  } else if (std::sscanf(REXCVAR_GET(rt_shadow_size).c_str(), "%ux%u", &width, &height) != 2) {
    return;
  }
  if (!width ||
      !height || width > 8192 || height > 8192) {
    return;
  }
  auto job = std::make_unique<Job>();
  job->pass = this;
  job->submission = current_submission;
  job->tlas = tlas;
  job->positions = positions;
  job->geometry_offsets = geometry_offsets;
  job->scene_color = scene_color;
  // Without bindless no draw has a texture index: any valid table will do.
  job->bindless_views = bindless_views.ptr ? bindless_views : scene_color;

  // Grown only: Giants draws its scene in two tiles of different sizes, each traced in turn.
  // 48 bytes a pixel, then the debug rays: 4 slots of 32 bytes for every 128th pixel in x and y
  // (rt_shadow.cs.hlsl).
  const uint64_t mask_bytes =
      uint64_t(width) * height * RT_MASK_STRIDE +
      uint64_t((width + RT_RAY_GRID - 1) / RT_RAY_GRID) * ((height + RT_RAY_GRID - 1) / RT_RAY_GRID) *
          RT_RAY_SLOTS * RT_RAY_SLOT_BYTES +
      RT_PROBE_SLOTS * 16;  // the rt_probe results
  if (!mask_ || mask_bytes > mask_->GetDesc().Width) {
    D3D12_HEAP_PROPERTIES heap = {};
    heap.Type = D3D12_HEAP_TYPE_DEFAULT;
    D3D12_RESOURCE_DESC desc = {};
    desc.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
    desc.Width = mask_bytes;
    desc.Height = 1;
    desc.DepthOrArraySize = 1;
    desc.MipLevels = 1;
    desc.SampleDesc.Count = 1;
    desc.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
    desc.Flags = D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS;
    Microsoft::WRL::ComPtr<ID3D12Resource> mask;
    if (FAILED(device_->CreateCommittedResource(&heap, D3D12_HEAP_FLAG_NONE, &desc,
                                                D3D12_RESOURCE_STATE_UNORDERED_ACCESS, nullptr,
                                                IID_PPV_ARGS(&mask)))) {
      return;
    }
    mask_ = mask;
  }
  mask_width_ = width;
  mask_height_ = height;
  job->mask = mask_;  // keeps the buffer alive while the commands run, if it is replaced meanwhile

  float light[3] = {0.3f, 1.0f, 0.2f};
  if (light_toward) {
    std::copy(light_toward, light_toward + 3, light);
  } else {
    std::sscanf(REXCVAR_GET(rt_shadow_light).c_str(), "%f %f %f", &light[0], &light[1], &light[2]);
  }
  Normalize(light);

  Constants& c = job->constants;
  std::copy(clip_to_view, clip_to_view + 16, c.clip_to_view);
  std::copy(clip_from_view, clip_from_view + 16, c.clip_from_view);
  c.gi_rays = (scene_color_valid ? uint32_t(std::clamp(REXCVAR_GET(rt_gi_rays), 0, 64)) : 0) |
              (REXCVAR_GET(rt_pbr) ? 1u << 16 : 0u);
  float pbr[6] = {0.5f, 0.5f, 0.5f, 0.3f, 0.3f, 0.3f};
  std::sscanf(REXCVAR_GET(rt_pbr_sun).c_str(), "%f %f %f", &pbr[0], &pbr[1], &pbr[2]);
  std::sscanf(REXCVAR_GET(rt_pbr_sky).c_str(), "%f %f %f", &pbr[3], &pbr[4], &pbr[5]);
  uint16_t pbr_half[6];
  for (int i = 0; i < 6; ++i) {
    pbr_half[i] = rex::float_to_xenos_half(std::clamp(pbr[i], 0.0f, 16.0f), false, true);
  }
  for (int i = 0; i < 3; ++i) {
    c.pbr_light[i] = uint32_t(pbr_half[2 * i]) | (uint32_t(pbr_half[2 * i + 1]) << 16);
  }
  c.gi_distance = float(REXCVAR_GET(rt_gi_distance));
  c.color_offset[0] = color_offset_x;
  c.color_offset[1] = color_offset_y;
  std::copy(light, light + 3, c.light_direction);
  c.bias = float(REXCVAR_GET(rt_shadow_bias));
  c.max_distance = float(REXCVAR_GET(rt_shadow_max_distance));
  c.ao_radius = float(REXCVAR_GET(rt_ao_radius));
  c.ao_rays = uint32_t(std::clamp(REXCVAR_GET(rt_ao_rays), 0, 64));
  c.reflection_strength = float(std::clamp(REXCVAR_GET(rt_reflection_strength), 0.0, 10.0));
  c.emissive_strength = float(std::clamp(REXCVAR_GET(rt_emissive_strength), 0.0, 100.0));
  c.specular_strength = float(std::clamp(REXCVAR_GET(rt_specular_strength), 0.0, 10.0));
  c.parallax = REXCVAR_GET(rt_pbr) ? float(std::clamp(REXCVAR_GET(rt_parallax), 0.0, 32.0)) : 0.0f;
  c.sun_radius = std::tan(float(std::clamp(REXCVAR_GET(rt_shadow_softness), 0.0, 20.0)) *
                          3.14159265f / 180.0f);
  c.width = width;
  c.height = height;
  unsigned probe_x, probe_y;
  c.probe = std::sscanf(REXCVAR_GET(rt_probe).c_str(), "%u %u", &probe_x, &probe_y) == 2 &&
                    probe_x < width && probe_y < height
                ? probe_x | (probe_y << 13) | (std::min(pass_in_frame_, 15u) << 26)
                : 0xFFFFFFFFu;

  if (REXCVAR_GET(rt_shadow_debug) && (++debug_counter_ % 300) == 1) {
    D3D12_HEAP_PROPERTIES heap = {};
    heap.Type = D3D12_HEAP_TYPE_READBACK;
    D3D12_RESOURCE_DESC desc = mask_->GetDesc();
    desc.Flags = D3D12_RESOURCE_FLAG_NONE;
    if (FAILED(device_->CreateCommittedResource(&heap, D3D12_HEAP_FLAG_NONE, &desc,
                                                D3D12_RESOURCE_STATE_COPY_DEST, nullptr,
                                                IID_PPV_ARGS(&job->readback)))) {
      job->readback.Reset();
    }
  }
  ++pass_in_frame_;
  commands.D3DCallback(&RtShadowPass::Record, job.get());
  jobs_.push_back(std::move(job));
}

void RtShadowPass::Record(ID3D12GraphicsCommandList* command_list, void* context) {
  const Job& job = *static_cast<const Job*>(context);
  // The last composite (a previous tile's) read the mask: done before it's written again.
  D3D12_RESOURCE_BARRIER before = {};
  before.Type = D3D12_RESOURCE_BARRIER_TYPE_UAV;
  before.UAV.pResource = job.mask.Get();
  command_list->ResourceBarrier(1, &before);
  command_list->SetComputeRootSignature(job.pass->root_signature_.Get());
  command_list->SetPipelineState(job.pass->pipeline_.Get());
  command_list->SetComputeRoot32BitConstants(0, sizeof(Constants) / 4, &job.constants, 0);
  command_list->SetComputeRootShaderResourceView(1, job.tlas);
  command_list->SetComputeRootUnorderedAccessView(2, job.mask->GetGPUVirtualAddress());
  command_list->SetComputeRootShaderResourceView(3, job.positions);
  command_list->SetComputeRootShaderResourceView(4, job.geometry_offsets);
  command_list->SetComputeRootDescriptorTable(5, job.scene_color);
  command_list->SetComputeRootDescriptorTable(6, job.bindless_views);
  command_list->Dispatch((job.constants.width + 7) / 8, (job.constants.height + 7) / 8, 1);
  D3D12_RESOURCE_BARRIER barrier = {};
  barrier.Type = D3D12_RESOURCE_BARRIER_TYPE_UAV;
  barrier.UAV.pResource = job.mask.Get();
  command_list->ResourceBarrier(1, &barrier);
  if (job.readback) {
    D3D12_RESOURCE_BARRIER to_copy = {};
    to_copy.Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
    to_copy.Transition.pResource = job.mask.Get();
    to_copy.Transition.Subresource = D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES;
    to_copy.Transition.StateBefore = D3D12_RESOURCE_STATE_UNORDERED_ACCESS;
    to_copy.Transition.StateAfter = D3D12_RESOURCE_STATE_COPY_SOURCE;
    command_list->ResourceBarrier(1, &to_copy);
    command_list->CopyResource(job.readback.Get(), job.mask.Get());
    std::swap(to_copy.Transition.StateBefore, to_copy.Transition.StateAfter);
    command_list->ResourceBarrier(1, &to_copy);
  }
}

}  // namespace rex::graphics::d3d12
