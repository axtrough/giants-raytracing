// Darkens the game's scene where the ray traced mask is shadowed or occluded and adds bounce
// light. Drawn with blending dest * output.rgb + dest * output.a (bounce light tinted by the
// surface, plus shadow and occlusion) into the scene's render target at the end of the scene
// pass, before the HUD.
// RtShadowPass, RT_MASK_STRIDE bytes a pixel (rt_layout.hlsli has the layout): float4 (shadow, ambient, depth, packed bounce colour), then for
// relit pixels their draw's sun and ambient colours as six half floats, then a flag: 1 when an
// earlier composite this frame lit the pixel (left alone here).

#include "rt_layout.hlsli"
RWByteAddressBuffer mask : register(u0);

cbuffer Constants : register(b0) {
  float2 viewport_origin;  // the scene draws' viewport, render target pixels
  float2 viewport_size;
  uint mask_width;
  uint mask_height;
  float strength;     // how dark full shadow gets: 0 none, 1 black
  float ao_strength;  // how dark full occlusion gets
  float gi_strength;  // how much bounce light adds
  uint pbr;           // rt_pbr: drawn without blending, the whole lit colour from the G-buffer
  float pbr_sun_r, pbr_sun_g, pbr_sun_b;  // scalars: packed as the C++ struct (no float3 padding)
  float pbr_sky_r, pbr_sky_g, pbr_sky_b;
  float lightmap_scale;  // rt_pbr_lightmap: how much the baked lightmap's light scales the sky
};

float3 UnpackColor(uint c) {
  return float3(c & 0xFF, (c >> 8) & 0xFF, (c >> 16) & 0xFF) / 255.0;
}

float3 Load(int2 p) {
  p = clamp(p, int2(0, 0), int2(mask_width - 1, mask_height - 1));
  return asfloat(mask.Load3((p.y * mask_width + p.x) * RT_MASK_STRIDE));
}

bool Earlier(int2 p) {
  p = clamp(p, int2(0, 0), int2(mask_width - 1, mask_height - 1));
  return (mask.Load((p.y * mask_width + p.x) * RT_MASK_STRIDE + 28) & 1) != 0;
}

float3 LoadBounce(int2 p) {
  p = clamp(p, int2(0, 0), int2(mask_width - 1, mask_height - 1));
  return UnpackColor(mask.Load((p.y * mask_width + p.x) * RT_MASK_STRIDE + 12));
}

// Neighbours count only at a depth close to this pixel's, so the blur stops at object edges
// instead of haloing them. Pixels with no surface (depth 0) match only each other.
float DepthWeight(float depth, float center) {
  return abs(depth - center) <= max(abs(center), 1.0) * 0.05 ? 1.0 : 0.0;  // relit: negative
}

// The blended composites' multiplier of the drawn colour: dest * (rgb + a).
float4 Composite(int2 p, float center, float shadow, float ambient, float3 bounce) {
  if (center < 0.0) {
    // Relit (the game wrote the surface's own colour): all of its light from here, in the game's
    // formula, 2 * (sun * N.L + ambient), with the sun shadowed, the ambient occluded and bounce
    // light (what the bounce rays saw, lit by the game's lights) added. dest * (rgb + a) can
    // reach 2: the scalar part goes in alpha.
    float sun = 1.0 - shadow;  // the blurred sun light reaching it
    // This pixel's own draw's lights (each draw has its own: one frame's can differ tenfold).
    int2 q = clamp(p, int2(0, 0), int2(mask_width - 1, mask_height - 1));
    uint3 packed = mask.Load3((q.y * mask_width + q.x) * RT_MASK_STRIDE + 16);
    float3 sun_color = float3(f16tof32(packed.x), f16tof32(packed.x >> 16), f16tof32(packed.y));
    float3 ambient_color =
        float3(f16tof32(packed.y >> 16), f16tof32(packed.z), f16tof32(packed.z >> 16));
    // Bounce light is the light the bounce rays found (lit surfaces' colour), so it adds as is.
    float3 total = 2.0 * (sun_color * sun + ambient_color * (1.0 - ao_strength * (1.0 - ambient))) +
                   gi_strength * bounce;
    // Reflection: replaces that much of the surface's own light; the multiplier of its albedo
    // (what the game drew) that gives the reflected light.
    uint3 extra = mask.Load3((q.y * mask_width + q.x) * RT_MASK_STRIDE + 32);
    total += UnpackColor(extra.z) * 2.0;  // light from glowing things
    float reflect_weight = float(extra.x >> 24) / 255.0;
    float3 albedo = max(UnpackColor(extra.y), 1.0 / 255.0);
    total = total * (1.0 - reflect_weight) + UnpackColor(extra.x) / albedo;
    float a = saturate(min(total.r, min(total.g, total.b)));
    return float4(saturate(total - a), a);
  }
  float light = (1.0 - strength * shadow) * (1.0 - ao_strength * (1.0 - ambient));
  // Bounce light fills only where direct light is missing (shadow, occlusion): the game's own
  // ambient term already lights open surfaces, and adding it there too washes the scene out.
  // shortcut: the surface's lit colour (dest) stands in for its albedo, since the game gives none.
  float fill = max(shadow, 1.0 - ambient);
  // Light from glowing things adds; water and glass reflect (the drawn colour, dest, stands in for
  // the albedo the reflection is a multiple of).
  int2 q = clamp(p, int2(0, 0), int2(mask_width - 1, mask_height - 1));
  uint3 extra = mask.Load3((q.y * mask_width + q.x) * RT_MASK_STRIDE + 32);
  float3 total = gi_strength * fill * bounce + light + UnpackColor(extra.z) * 2.0;
  float reflect_weight = float(extra.x >> 24) / 255.0;
  float3 drawn = max(UnpackColor(extra.y), 1.0 / 255.0);
  total = total * (1.0 - reflect_weight) + UnpackColor(extra.x) / drawn;
  float a = saturate(min(total.r, min(total.g, total.b)));
  return float4(saturate(total - a), a);
}

float4 main(float4 position : SV_Position) : SV_Target {
  float2 uv = (position.xy - viewport_origin) / viewport_size;
  int2 p = int2(uv * float2(mask_width, mask_height));
  if (Earlier(p)) {
    if (pbr) discard;  // no blending there: leaving the pixel takes a discard
    return float4(0.0, 0.0, 0.0, 1.0);  // dest * (0 + 1): unchanged
  }
  float center = Load(p).z;
  float shadow = 0.0, shadow_weight = 0.0;
  float3 bounce = 0.0;
  [unroll] for (int y = -2; y <= 2; ++y) {
    [unroll] for (int x = -2; x <= 2; ++x) {
      float3 value = Load(p + int2(x, y));
      float w = Earlier(p + int2(x, y)) ? 0.0 : DepthWeight(value.z, center);
      // 0.5 exactly: no surface (relit pixels, depth < 0, store sun light there instead).
      shadow += w * (center >= 0.0 && value.x == 0.5 ? 0.0 : 1.0 - value.x);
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
          if (!Earlier(p + int2(tx + x, ty + y)) && DepthWeight(value.z, center) > 0.0) {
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
  if (pbr) {
    // Every textured surface lit from its own material: albedo * (sun + sky + bounce + glow),
    // then reflections and highlights. Pixels with no texture or a cut-out texel (alpha below
    // half) keep what the game drew.
    int2 q = clamp(p, int2(0, 0), int2(mask_width - 1, mask_height - 1));
    uint base = (q.y * mask_width + q.x) * RT_MASK_STRIDE;
    uint4 g = mask.Load4(base + RT_MASK_GBUFFER);
    if (center == 0.0) discard;
    if ((g.x >> 24) < 128u) {
      // No usable texture colour: the game's colour, lit like the blended composites.
      float4 m = Composite(p, center, shadow, ambient, bounce);
      return float4(UnpackColor(mask.Load(base + 36)) * (m.rgb + m.a), 1.0);
    }
    // The sun seen, blurred like the shadow (one jittered sun ray a pixel).
    float direct = 0.0, direct_weight = 0.0;
    [unroll] for (int y = -2; y <= 2; ++y) {
      [unroll] for (int x = -2; x <= 2; ++x) {
        int2 n = clamp(p + int2(x, y), int2(0, 0), int2(mask_width - 1, mask_height - 1));
        uint nb = (n.y * mask_width + n.x) * RT_MASK_STRIDE;
        float w = Earlier(n) ? 0.0 : DepthWeight(asfloat(mask.Load(nb + 8)), center);
        direct += w * asfloat(mask.Load(nb + RT_MASK_GBUFFER + 12));
        direct_weight += w;
      }
    }
    direct /= max(direct_weight, 1.0);
    uint3 extra = mask.Load3(base + 32);
    float3 albedo = UnpackColor(g.x);
    float3 pbr_sun = float3(pbr_sun_r, pbr_sun_g, pbr_sun_b);
    float3 pbr_sky = float3(pbr_sky_r, pbr_sky_g, pbr_sky_b);
    // Lightmapped surfaces: the baked lightmap (near white, darker in corners, tinted) shades and
    // tints their sky light, as the artists baked it.
    uint flags = mask.Load(base + 28);
    float3 sky = (flags & 2u) ? pbr_sky * UnpackColor(flags >> 8) * lightmap_scale : pbr_sky;
    float3 light = 2.0 * (pbr_sun * direct + sky * (1.0 - ao_strength * (1.0 - ambient))) +
                   gi_strength * bounce + UnpackColor(extra.z) * 2.0;
    float reflect_weight = float(extra.x >> 24) / 255.0;
    return float4(albedo * light * (1.0 - reflect_weight) + UnpackColor(extra.x), 1.0);
  }
  return Composite(p, center, shadow, ambient, bounce);
}
