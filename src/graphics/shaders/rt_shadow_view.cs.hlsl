// Draws the ray traced shadow mask over the game's final image (rt_shadow_view), for checking it.
// Built with: dxc -T cs_6_0 -E main -Fh bytecode/d3d12_6_5/rt_shadow_view_cs.h -Vn rt_shadow_view_cs

RWByteAddressBuffer mask : register(u0);  // RtShadowPass: float4, .x 1 lit, 0 shadow, 0.5 no surface
RWTexture2D<float4> output : register(u1);

cbuffer Constants : register(b0) {
  uint output_width;
  uint output_height;
  uint mask_width;
  uint mask_height;
  uint mode;  // 1: colour-coded mask, 2: darken the shadowed pixels, 3: bounce light (GI),
              // 4: ambient occlusion, 5: hit depth, 6: all four in quadrants
};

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
  uint mx = min(p.x * mask_width / size.x, mask_width - 1);
  uint my = min(p.y * mask_height / size.y, mask_height - 1);
  uint4 raw = mask.Load4((my * mask_width + mx) * 16);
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
  } else if (view == 5) {
    float d = asfloat(raw.z);  // near warm, far cool, nothing black
    color.rgb = d > 0.0 ? lerp(float3(1.0, 0.5, 0.1), float3(0.1, 0.3, 1.0), saturate(d / 60.0))
                        : float3(0.0, 0.0, 0.0);
  }
  output[id.xy] = color;
}
