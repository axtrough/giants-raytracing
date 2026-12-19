// Darkens the game's scene where the ray traced mask is shadowed or occluded. Drawn with multiply
// blending (dest * output) into the scene's render target at the end of the scene pass, before the
// HUD.
RWByteAddressBuffer mask : register(u0);  // RtShadowPass: float2 (shadow, ambient visibility)

cbuffer Constants : register(b0) {
  float2 viewport_origin;  // the scene draws' viewport, render target pixels
  float2 viewport_size;
  uint mask_width;
  uint mask_height;
  float strength;     // how dark full shadow gets: 0 none, 1 black
  float ao_strength;  // how dark full occlusion gets
};

float2 Load(int2 p) {
  p = clamp(p, int2(0, 0), int2(mask_width - 1, mask_height - 1));
  return asfloat(mask.Load2((p.y * mask_width + p.x) * 8));
}

float4 main(float4 position : SV_Position) : SV_Target {
  float2 uv = (position.xy - viewport_origin) / viewport_size;
  int2 p = int2(uv * float2(mask_width, mask_height));
  // shortcut: plain box blurs (shadow 5x5, occlusion over 7x7, the few rays' noise) also blur
  // across object edges; upgrade to a depth-aware or temporal filter if halos show.
  float shadow = 0.0;
  [unroll] for (int y = -2; y <= 2; ++y) {
    [unroll] for (int x = -2; x <= 2; ++x) {
      float value = Load(p + int2(x, y)).x;
      shadow += value == 0.5 ? 0.0 : 1.0 - value;  // 0.5 exactly: no surface, not darkened
    }
  }
  // Occlusion: the brightest value of each 3x3 first, so one- or two-pixel dark lines (a buried
  // edge hit instead of the surface drawn) vanish while broad contact darkening stays.
  float ambient = 0.0;
  [unroll] for (int ty = -2; ty <= 2; ty += 2) {
    [unroll] for (int tx = -2; tx <= 2; tx += 2) {
      float brightest = 0.0;
      [unroll] for (int y = -1; y <= 1; ++y) {
        [unroll] for (int x = -1; x <= 1; ++x) {
          brightest = max(brightest, Load(p + int2(tx + x, ty + y)).y);
        }
      }
      ambient += brightest;
    }
  }
  float light = (1.0 - strength * shadow / 25.0) * (1.0 - ao_strength * (1.0 - ambient / 9.0));
  return float4(light.xxx, 1.0);
}
