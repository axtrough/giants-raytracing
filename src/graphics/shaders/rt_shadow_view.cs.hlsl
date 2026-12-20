// Draws the ray traced shadow mask over the game's final image (rt_shadow_view), for checking it.
// Built with: dxc -T cs_6_0 -E main -Fh bytecode/d3d12_6_5/rt_shadow_view_cs.h -Vn rt_shadow_view_cs

#include "rt_layout.hlsli"

RWByteAddressBuffer mask : register(u0);  // RtShadowPass: float4, .x 1 lit, 0 shadow, 0.5 no surface
RWTexture2D<float4> output : register(u1);

cbuffer Constants : register(b0) {
  uint output_width;
  uint output_height;
  uint mask_width;
  uint mask_height;
  uint mode;  // 1: colour-coded mask, 2: darken the shadowed pixels, 3: bounce light (GI),
              // 4: ambient occlusion, 5: hit depth, 6: all four in quadrants,
              // 7: bounce light and reflection rays of a pixel grid as lines, 8: reflections,
              // 9: glowing parts (magenta) and mirrors (cyan), 10: glow,
              // 11: material albedo, 12: shading normal (normal-mapped), 13: specular colour,
              // 14: baked lightmap
};

// rt_shadow.cs.hlsl's debug rays, after the mask's pixels.
static const uint kRayGrid = RT_RAY_GRID;
static const uint kRaySlots = RT_RAY_SLOTS;

float SegmentDistance(float2 q, float2 a, float2 b) {
  float2 ab = b - a;
  float t = saturate(dot(q - a, ab) / max(dot(ab, ab), 1e-6));
  return length(q - (a + ab * t));
}

float3 UnpackColor(uint c) {
  return float3(c & 0xFF, (c >> 8) & 0xFF, (c >> 16) & 0xFF) / 255.0;
}

float3 ShadowTint(float value) {
  // Lit: yellow, shadow: blue (partly shadowed in between), no surface: magenta.
  return value == 0.5 ? float3(1.0, 0.0, 1.0) : lerp(float3(0.1, 0.2, 1.0), float3(1.0, 0.9, 0.2), value);
}

[numthreads(8, 8, 1)]
void main(uint3 id : SV_DispatchThreadID) {
  if (id.x >= output_width || id.y >= output_height) {
    return;
  }
  uint view = mode;
  uint2 p = id.xy;
  uint2 size = uint2(output_width, output_height);
  if (mode == 6) {
    // Quadrants: shadow, bounce light / ambient occlusion, depth.
    uint2 quadrant = uint2(p.x * 2 >= output_width, p.y * 2 >= output_height);
    view = quadrant.x == 0 ? (quadrant.y == 0 ? 1 : 4) : (quadrant.y == 0 ? 3 : 5);
    size /= 2;
    p -= quadrant * size;
  }
  if (mode == 7) {
    // Rays: green hit on screen (its colour is the bounce light), yellow hit off screen (brings
    // nothing), red missed (a short stub), cyan a reflection ray that found something; white dots
    // where they start.
    float2 q = (float2(p) + 0.5) * float2(mask_width, mask_height) / float2(size);
    float scale = float(mask_width) / float(size.x);  // mask pixels per output pixel
    float4 color = output[id.xy];
    color.rgb *= 0.5;
    uint grid_w = (mask_width + kRayGrid - 1) / kRayGrid;
    uint grid_h = (mask_height + kRayGrid - 1) / kRayGrid;
    uint base = mask_width * mask_height * RT_MASK_STRIDE;
    for (uint g = 0; g < grid_w * grid_h; ++g) {
      for (uint i = 0; i < kRaySlots; ++i) {
        uint address = base + (g * kRaySlots + i) * RT_RAY_SLOT_BYTES;
        uint kind = mask.Load(address + 16);
        if (kind == 0) continue;
        float4 ends = asfloat(mask.Load4(address));
        if (SegmentDistance(q, ends.xy, ends.zw) < 1.5 * scale) {
          color.rgb = kind == 1   ? float3(0.1, 1.0, 0.2)
                      : kind == 2 ? float3(1.0, 0.85, 0.1)
                      : kind == 4 ? float3(0.1, 0.9, 1.0)
                                  : float3(1.0, 0.15, 0.1);
        }
        if (length(q - ends.xy) < 4.0 * scale) color.rgb = 1.0;
      }
    }
    output[id.xy] = color;
    return;
  }
  uint mx = min(p.x * mask_width / size.x, mask_width - 1);
  uint my = min(p.y * mask_height / size.y, mask_height - 1);
  uint address = (my * mask_width + mx) * RT_MASK_STRIDE;
  uint4 raw = mask.Load4(address);
  float value = asfloat(raw.x);
  float4 color = output[id.xy];
  if (view == 1) {
    color.rgb = mode == 6 ? ShadowTint(value) : lerp(color.rgb, ShadowTint(value), 0.5);
  } else if (view == 2) {
    if (value != 0.5) color.rgb *= lerp(0.45, 1.0, value);
  } else if (view == 3) {
    color.rgb = UnpackColor(raw.w);  // what the bounce rays brought back, before strength
  } else if (view == 4) {
    color.rgb = asfloat(raw.y).xxx;  // white open, black occluded
  } else if (view == 9) {
    uint flags = mask.Load(address + 44);
    if (flags & 1) color.rgb = lerp(color.rgb, float3(1.0, 0.0, 1.0), 0.7);
    if (flags & 2) color.rgb = lerp(color.rgb, float3(0.0, 1.0, 1.0), 0.7);
  } else if (view == 10) {
    color.rgb = UnpackColor(mask.Load(address + 40)) * 2.0;
  } else if (view == 14) {
    color.rgb = UnpackColor(mask.Load(address + 28) >> 8);
  } else if (view >= 11 && view <= 13) {
    color.rgb = UnpackColor(mask.Load(address + RT_MASK_GBUFFER + (view - 11) * 4));
  } else if (view == 8) {
    // Reflections: what each pixel reflects, already weighted (black: none).
    uint packed = mask.Load(address + 32);
    color.rgb = UnpackColor(packed) * 2.0;
  } else if (view == 5) {
    float d = abs(asfloat(raw.z));  // near warm, far cool, nothing black (relit: negative)
    color.rgb = d > 0.0 ? lerp(float3(1.0, 0.5, 0.1), float3(0.1, 0.3, 1.0), saturate(d / 60.0))
                        : float3(0.0, 0.0, 0.0);
  }
  output[id.xy] = color;
}
