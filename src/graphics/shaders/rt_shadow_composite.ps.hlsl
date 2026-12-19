// Darkens the game's scene where the ray traced mask is shadowed. Drawn with multiply blending
// (dest * output) into the scene's render target at the end of the scene pass, before the HUD.
RWByteAddressBuffer mask : register(u0);  // RtShadowPass: 1 lit, 0 shadow, 0.5 no surface

cbuffer Constants : register(b0) {
  float2 viewport_origin;  // the scene draws' viewport, render target pixels
  float2 viewport_size;
  uint mask_width;
  uint mask_height;
  float strength;  // how dark full shadow gets: 0 none, 1 black
};

float Shadow(int2 p) {
  p = clamp(p, int2(0, 0), int2(mask_width - 1, mask_height - 1));
  float value = asfloat(mask.Load((p.y * mask_width + p.x) * 4));
  return value < 0.25 ? 1.0 : 0.0;  // lit and no-surface pixels aren't darkened
}

float4 main(float4 position : SV_Position) : SV_Target {
  float2 uv = (position.xy - viewport_origin) / viewport_size;
  int2 p = int2(uv * float2(mask_width, mask_height));
  // 3x3 average: softens the mask's lower resolution.
  float shadow = 0.0;
  [unroll] for (int y = -1; y <= 1; ++y) {
    [unroll] for (int x = -1; x <= 1; ++x) {
      shadow += Shadow(p + int2(x, y));
    }
  }
  return float4((1.0 - strength * shadow / 9.0).xxx, 1.0);
}
