// Darkens the game's scene where the ray traced mask is shadowed or occluded and adds bounce
// light. Drawn with blending dest * output.rgb + dest * output.a (bounce light tinted by the
// surface, plus shadow and occlusion) into the scene's render target at the end of the scene
// pass, before the HUD.
RWByteAddressBuffer mask : register(u0);  // RtShadowPass: float4 (shadow, ambient, depth, packed bounce colour)

cbuffer Constants : register(b0) {
  float2 viewport_origin;  // the scene draws' viewport, render target pixels
  float2 viewport_size;
  uint mask_width;
  uint mask_height;
  float strength;     // how dark full shadow gets: 0 none, 1 black
  float ao_strength;  // how dark full occlusion gets
  float gi_strength;  // how much bounce light adds
};

float3 UnpackColor(uint c) {
  return float3(c & 0xFF, (c >> 8) & 0xFF, (c >> 16) & 0xFF) / 255.0;
}

float3 Load(int2 p) {
  p = clamp(p, int2(0, 0), int2(mask_width - 1, mask_height - 1));
  return asfloat(mask.Load3((p.y * mask_width + p.x) * 16));
}

float3 LoadBounce(int2 p) {
  p = clamp(p, int2(0, 0), int2(mask_width - 1, mask_height - 1));
  return UnpackColor(mask.Load((p.y * mask_width + p.x) * 16 + 12));
}

// Neighbours count only at a depth close to this pixel's, so the blur stops at object edges
// instead of haloing them. Pixels with no surface (depth 0) match only each other.
float DepthWeight(float depth, float center) {
  return abs(depth - center) <= max(center, 1.0) * 0.05 ? 1.0 : 0.0;
}

float4 main(float4 position : SV_Position) : SV_Target {
  float2 uv = (position.xy - viewport_origin) / viewport_size;
  int2 p = int2(uv * float2(mask_width, mask_height));
  float center = Load(p).z;
  float shadow = 0.0, shadow_weight = 0.0;
  float3 bounce = 0.0;
  [unroll] for (int y = -2; y <= 2; ++y) {
    [unroll] for (int x = -2; x <= 2; ++x) {
      float3 value = Load(p + int2(x, y));
      float w = DepthWeight(value.z, center);
      shadow += w * (value.x == 0.5 ? 0.0 : 1.0 - value.x);  // 0.5 exactly: no surface
      shadow_weight += w;
      bounce += w * LoadBounce(p + int2(x, y));
    }
  }
  shadow /= max(shadow_weight, 1.0);
  bounce /= max(shadow_weight, 1.0);
  // Occlusion: the brightest value of each 3x3 first, so one- or two-pixel dark lines (a buried
  // edge hit instead of the surface drawn) vanish while broad contact darkening stays.
  float ambient = 0.0, ambient_weight = 0.0;
  [unroll] for (int ty = -2; ty <= 2; ty += 2) {
    [unroll] for (int tx = -2; tx <= 2; tx += 2) {
      float brightest = 0.0, w = 0.0;
      [unroll] for (int y = -1; y <= 1; ++y) {
        [unroll] for (int x = -1; x <= 1; ++x) {
          float3 value = Load(p + int2(tx + x, ty + y));
          if (DepthWeight(value.z, center) > 0.0) {
            brightest = max(brightest, value.y);
            w = 1.0;
          }
        }
      }
      ambient += brightest * w;
      ambient_weight += w;
    }
  }
  ambient = ambient_weight > 0.0 ? ambient / ambient_weight : 1.0;
  float light = (1.0 - strength * shadow) * (1.0 - ao_strength * (1.0 - ambient));
  // Bounce light fills only where direct light is missing (shadow, occlusion): the game's own
  // ambient term already lights open surfaces, and adding it there too washes the scene out.
  // shortcut: the surface's lit colour (dest) stands in for its albedo, since the game gives none.
  float fill = max(shadow, 1.0 - ambient);
  return float4(gi_strength * fill * bounce, light);
}
