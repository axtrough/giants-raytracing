// Draws the ray traced shadow mask over the game's final image (rt_shadow_view), for checking it.
// Built with: dxc -T cs_6_0 -E main -Fh bytecode/d3d12_6_5/rt_shadow_view_cs.h -Vn rt_shadow_view_cs

RWByteAddressBuffer mask : register(u0);  // RtShadowPass: float4, .x 1 lit, 0 shadow, 0.5 no surface
RWTexture2D<float4> output : register(u1);

cbuffer Constants : register(b0) {
  uint output_width;
  uint output_height;
  uint mask_width;
  uint mask_height;
  uint mode;  // 1: colour-coded mask, 2: darken the shadowed pixels
};

[numthreads(8, 8, 1)]
void main(uint3 id : SV_DispatchThreadID) {
  if (id.x >= output_width || id.y >= output_height) {
    return;
  }
  uint mx = min(id.x * mask_width / output_width, mask_width - 1);
  uint my = min(id.y * mask_height / output_height, mask_height - 1);
  float value = asfloat(mask.Load((my * mask_width + mx) * 16));  // float4, shadow first
  float4 color = output[id.xy];
  if (mode == 1) {
    // Lit: yellow, shadow: blue, no surface: magenta; half over the picture.
    float3 tint = value > 0.75 ? float3(1.0, 0.9, 0.2)
                : value < 0.25 ? float3(0.1, 0.2, 1.0) : float3(1.0, 0.0, 1.0);
    color.rgb = lerp(color.rgb, tint, 0.5);
  } else if (value < 0.25) {
    color.rgb *= 0.45;
  }
  output[id.xy] = color;
}
