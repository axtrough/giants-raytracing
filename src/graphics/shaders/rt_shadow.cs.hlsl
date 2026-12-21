// Ray traced shadow and ambient occlusion mask: one primary ray per pixel from the camera into the
// scene's top-level structure, then one ray from the hit toward the light and ao_rays short ones
// over the hemisphere around its normal. Mask, two floats a pixel: shadow (1 = lit, 0 = in shadow,
// between = fading on faces edge-on to the light,
// 0.5 = the primary ray hit nothing), ambient visibility (1 = open, 0 = fully occluded), view
// depth of the hit (0 = none, for the composite's depth-aware blur) and the bounce light colour
// (8 bits per channel, packed).
// Built with: dxc -T cs_6_5 -E main -Fh bytecode/d3d12_6_5/rt_shadow_cs.h -Vn rt_shadow_cs

#include "rt_layout.hlsli"

RaytracingAccelerationStructure scene : register(t0);
RWByteAddressBuffer mask : register(u0);  // float4 per pixel, row-major
// RtAccel's stream output and geometry entries (rt_layout.hlsli has both layouts): the hit
// triangle, its normal, texture coordinate, light colours and textures.
ByteAddressBuffer positions : register(t1);
ByteAddressBuffer geometry_offsets : register(t2);
// The draws' textures, by the absolute bindless indices in their geometry entries.
Texture2DArray<float4> textures[] : register(t0, space1);
SamplerState linear_sampler : register(s0);

cbuffer Constants : register(b0) {
  row_major float4x4 clip_to_view;  // host clip (the scene viewport's NDC) to view space, row vectors
  float3 light_direction;  // unit vector pointing at the light
  float bias;  // how far the shadow ray starts back toward the camera, hides self-shadowing
  float max_distance;
  uint width;
  uint height;
  float ao_radius;  // how far occluders count, view space units
  uint ao_rays;     // 0: no ambient occlusion
  float sun_radius;  // tangent of the sun disc's angular radius: soft shadow edges, 0 hard
  float reflection_strength;  // water and glass reflection; 0: no reflection rays
  float emissive_strength;    // light from glowing (unlit) things; 0: none
  row_major float4x4 clip_from_view;  // the inverse of clip_to_view
  uint gi_rays;       // bounce light rays (0: none) | 1 << 16 in PBR mode (rt_pbr)
  float gi_distance;
  int2 color_offset;  // the scene viewport's origin in scene_color
  uint probe;         // rt_probe pixel, x | y << 13 | pass << 26; 0xFFFFFFFF none
  float specular_strength;
  // rt_pbr's sun and sky colours, six half floats: sun r | g << 16, sun b | sky r << 16, sky g | b.
  uint pbr_light_0, pbr_light_1, pbr_light_2;
  float parallax;  // relief depth in texels (rt_parallax, only with rt_pbr); 0 none
};

// The game's own lit frame so far: bounce light takes its colour where a bounce ray lands on
// screen (green off grass, warm off sunlit rock).
Texture2DMS<float4> scene_color : register(t3);

uint PackColor(float3 c) {
  uint3 u = uint3(saturate(c) * 255.0 + 0.5);
  return u.r | (u.g << 8) | (u.b << 16);
}

// Stable per-pixel noise (interleaved gradient noise): the composite's blur averages it out.
float Noise(float2 p) {
  return frac(52.9829189 * frac(dot(p, float2(0.06711056, 0.00583715))));
}

float3 Unproject(float2 ndc, float z) {
  float4 p = mul(float4(ndc, z, 1.0), clip_to_view);
  return p.xyz / p.w;
}

// Debug rays (rt_shadow_view 7): every kRayGrid-th pixel in x and y keeps its bounce light rays,
// after the mask's pixels: kRaySlots of 32 bytes each, float2 start and end in mask pixels, uint
// kind (0 none, 1 hit on screen, 2 hit off screen, 3 missed). The same layout is in
// rt_shadow_view.cs.hlsl and RtShadowPass (the size).
static const uint kRayGrid = RT_RAY_GRID;
static const uint kRaySlots = RT_RAY_SLOTS;  // bounce light rays, the last for the reflection ray
// The mask, 48 bytes a pixel (rt_shadow_composite.ps.hlsl reads it): float shadow, ambient, depth,
// packed bounce light; six half floats of the draw's light colours; a flag (an earlier composite
// lit it); packed reflection (already weighted) with its weight in the top byte; packed albedo;
// packed glow (halved, so up to 2); pixel flags (1 glowing, 2 mirror).
static const uint kMaskStride = RT_MASK_STRIDE;

float2 ToMaskPixel(float3 p) {
  float4 clip = mul(float4(p, 1.0), clip_from_view);
  float2 ndc = clip.xy / max(clip.w, 1e-4);
  return float2(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5) * float2(width, height);
}

void StoreRay(uint slot_base, uint i, float2 start, float2 end, uint kind) {
  mask.Store4(slot_base + i * 32, uint4(asuint(start), asuint(end)));
  mask.Store(slot_base + i * 32 + 16, kind);
}

// The light leaving point p, seen along ray_direction (a bounce or reflection ray's hit), from the
// game's frame so far: what is drawn there if it is on screen. Surfaces the game lit itself (and
// glowing ones, which no light formula holds) give their colour as is, so emissive parts light
// their surroundings. Relit surfaces of this composite were drawn with their lights removed (their
// albedo): lit here like the pixels themselves, the sun through the face normal with a shadow ray,
// plus the draw's ambient.
// shortcut: takes whatever is drawn at that pixel, even if something nearer covers it, and nothing
// off screen; upgrade with a radiance cache.
// A draw's material where a ray hit it: albedo (fetch constant 0) and specular map (6), sampled
// at the interpolated texture coordinate, with the mip for `footprint` (the world size the ray
// covers there).
struct Material {
  float3 albedo;
  float alpha;  // the albedo's alpha: cut-out cards are see-through below 0.5
  float3 specular;
  bool has_albedo;
  bool has_specular;
  // Normal map: the tangent-space normal, and the triangle's tangent frame (view space, from
  // its positions and texture coordinates: not yet orthogonal to the shading normal).
  bool has_normal_map;
  float3 tangent_normal;
  float3 tangent;
  float3 bitangent;
  // The baked lightmap's colour here (the game's static light: sky, bounce, artists' tint).
  bool has_lightmap;
  float3 lightmap;
};

// The shading normal with the normal map's detail on it (n: the surface's smooth or flat normal).
float3 MappedNormal(Material m, float3 n) {
  if (!m.has_normal_map) return n;
  float3 t = m.tangent - n * dot(n, m.tangent);
  float3 b = m.bitangent - n * dot(n, m.bitangent);
  if (dot(t, t) < 1e-12 || dot(b, b) < 1e-12) return n;
  float3 mapped = normalize(t) * m.tangent_normal.x + normalize(b) * m.tangent_normal.y +
                  n * m.tangent_normal.z;
  return dot(mapped, mapped) > 1e-8 ? normalize(mapped) : n;
}

// Brightness as height for parallax: 0.5 at the texture's average (its last mip), contrast
// doubled, so dark gaps sink and bright stones stand out.
// shortcut: Giants ships no height maps, so painted detail (dark stripes, shading) sinks too;
// upgrade with authored height maps if a texture pack adds them.
float ReliefHeight(Texture2DArray<float4> map, float2 uv, float lod, float mean) {
  float l = dot(map.SampleLevel(linear_sampler, float3(uv, 0.0), lod).rgb,
                float3(0.299, 0.587, 0.114));
  return saturate(0.5 + (l - mean) * 2.0);
}

// view: the ray's direction (unit); relief: parallax depth in texels, 0 none.
Material HitMaterial(uint geometry_index, uint base, float2 barycentrics, float3 v0, float3 v1,
                     float3 v2, float footprint, float3 view, float relief) {
  Material m;
  m.albedo = 0.0;
  m.alpha = 1.0;
  m.specular = 0.0;
  m.has_albedo = false;
  m.has_specular = false;
  m.has_normal_map = false;
  m.tangent_normal = float3(0.0, 0.0, 1.0);
  m.tangent = 0.0;
  m.bitangent = 0.0;
  m.has_lightmap = false;
  m.lightmap = 0.0;
  uint entry = geometry_index * RT_GEOMETRY_ENTRY_BYTES;
  uint2 maps = geometry_offsets.Load2(entry + RT_ENTRY_ALBEDO);
  uint normal_map = geometry_offsets.Load(entry + RT_ENTRY_NORMAL_MAP);
  uint lightmap = geometry_offsets.Load(entry + RT_ENTRY_LIGHTMAP);
  if (lightmap != RT_NO_TEXTURE) {
    // Lightmaps are small and smooth: their top level, bilinear.
    float2 lm = asfloat(positions.Load2(base + RT_VERTEX_UV2)) *
                    (1.0 - barycentrics.x - barycentrics.y) +
                asfloat(positions.Load2(base + RT_VERTEX_STRIDE + RT_VERTEX_UV2)) * barycentrics.x +
                asfloat(positions.Load2(base + 2 * RT_VERTEX_STRIDE + RT_VERTEX_UV2)) *
                    barycentrics.y;
    m.lightmap = textures[NonUniformResourceIndex(lightmap)]
                     .SampleLevel(linear_sampler, float3(lm, 0.0), 0.0)
                     .rgb;
    m.has_lightmap = true;
  }
  if (maps.x == RT_NO_TEXTURE && maps.y == RT_NO_TEXTURE && normal_map == RT_NO_TEXTURE) return m;
  float2 uv0 = asfloat(positions.Load2(base + RT_VERTEX_UV));
  float2 uv1 = asfloat(positions.Load2(base + RT_VERTEX_STRIDE + RT_VERTEX_UV));
  float2 uv2 = asfloat(positions.Load2(base + 2 * RT_VERTEX_STRIDE + RT_VERTEX_UV));
  float3 w = float3(1.0 - barycentrics.x - barycentrics.y, barycentrics.x, barycentrics.y);
  float2 uv = uv0 * w.x + uv1 * w.y + uv2 * w.z;
  // Texels per world unit from the triangle's areas in both spaces, times the footprint.
  float2 duv1 = uv1 - uv0, duv2 = uv2 - uv0;
  float uv_area = abs(duv1.x * duv2.y - duv1.y * duv2.x);
  float world_area = max(length(cross(v1 - v0, v2 - v0)), 1e-12);
  float uv_per_world = sqrt(uv_area / world_area);
  float det = duv1.x * duv2.y - duv1.y * duv2.x;
  float3 e1 = v1 - v0, e2 = v2 - v0;
  // The surface's directions of increasing u and v (world units per texture repeat).
  float3 dp_du = 0.0, dp_dv = 0.0;
  if (abs(det) > 1e-12) {
    float inv = 1.0 / det;
    dp_du = (e1 * duv2.y - e2 * duv1.y) * inv;
    dp_dv = (e2 * duv1.x - e1 * duv2.x) * inv;
  }
  // Parallax occlusion: march the ray down into the albedo's brightness relief, then read every
  // map where it lands.
  // Only lightmapped draws: the static world, whose textures tile. Characters and props use
  // texture atlases, where the march would slide into the neighbouring island.
  if (relief > 0.0 && lightmap != RT_NO_TEXTURE && maps.x != RT_NO_TEXTURE && abs(det) > 1e-12) {
    Texture2DArray<float4> map = textures[NonUniformResourceIndex(maps.x)];
    uint tw, th, layers, levels;
    map.GetDimensions(0, tw, th, layers, levels);
    float lod = max(log2(max(uv_per_world * footprint * float(max(tw, th)), 1e-6)), 0.0);
    // Fades out by mip 4: further away the relief is under a pixel, and would only shimmer.
    float fade = saturate(1.0 - lod * 0.25);
    float3 n = normalize(cross(e1, e2));
    float cos_view = dot(view, n);
    if (cos_view > 0.0) {
      n = -n;
      cos_view = -cos_view;
    }
    if (fade > 0.0) {
      // Along the surface per unit of depth, clamped at grazing angles; into texture units through
      // the dual basis of dp_du and dp_dv (both triple products are the same, non-zero).
      float3 slide = (view - n * cos_view) / max(-cos_view, 0.25);
      float3 c1 = cross(dp_dv, n);
      float3 c2 = cross(n, dp_du);
      float2 slide_uv = float2(dot(slide, c1) / dot(dp_du, c1), dot(slide, c2) / dot(dp_dv, c2));
      // relief is in texels: features are painted at a similar texel size in every texture,
      // whatever area it covers.
      float2 total = slide_uv * (relief * fade / (uv_per_world * float(max(tw, th))));
      float mean = dot(map.SampleLevel(linear_sampler, float3(uv, 0.0), float(levels - 1)).rgb,
                       float3(0.299, 0.587, 0.114));
      uint steps = uint(lerp(12.0, 32.0, saturate(1.0 + cos_view)));
      float layer = 1.0 / float(steps);
      float depth = 0.0;
      float2 at = uv;
      float gap = 1.0 - ReliefHeight(map, at, lod, mean);  // > 0: the ray is above the relief
      float2 previous = at;
      float previous_gap = gap;
      [loop] for (uint i = 0; i < steps && gap > 0.0; ++i) {
        previous = at;
        previous_gap = gap;
        depth += layer;
        at += total * layer;
        gap = (1.0 - ReliefHeight(map, at, lod, mean)) - depth;
      }
      // Where the ray crossed the relief, between the last two steps.
      if (gap <= 0.0 && previous_gap > 0.0) {
        at = lerp(previous, at, previous_gap / (previous_gap - gap));
      }
      uv = at;
    }
  }
  if (maps.x != RT_NO_TEXTURE) {
    Texture2DArray<float4> map = textures[NonUniformResourceIndex(maps.x)];
    uint tw, th, layers, levels;
    map.GetDimensions(0, tw, th, layers, levels);
    float lod = log2(max(uv_per_world * footprint * float(max(tw, th)), 1e-6));
    float4 texel = map.SampleLevel(linear_sampler, float3(uv, 0.0), max(lod, 0.0));
    m.albedo = texel.rgb;
    m.alpha = texel.a;
    m.has_albedo = true;
  }
  if (maps.y != RT_NO_TEXTURE) {
    Texture2DArray<float4> map = textures[NonUniformResourceIndex(maps.y)];
    uint tw, th, layers, levels;
    map.GetDimensions(0, tw, th, layers, levels);
    float lod = log2(max(uv_per_world * footprint * float(max(tw, th)), 1e-6));
    m.specular = map.SampleLevel(linear_sampler, float3(uv, 0.0), max(lod, 0.0)).rgb;
    m.has_specular = true;
  }
  if (normal_map != RT_NO_TEXTURE && abs(det) > 1e-12) {
    Texture2DArray<float4> map = textures[NonUniformResourceIndex(normal_map)];
    uint tw, th, layers, levels;
    map.GetDimensions(0, tw, th, layers, levels);
    float lod = log2(max(uv_per_world * footprint * float(max(tw, th)), 1e-6));
    // Two channels, as the game reads it (.yw): x in alpha, y in green, z rebuilt.
    float4 texel = map.SampleLevel(linear_sampler, float3(uv, 0.0), max(lod, 0.0));
    float2 xy = float2(texel.a, texel.g) * 2.0 - 1.0;
    m.tangent_normal = float3(xy, sqrt(saturate(1.0 - dot(xy, xy))));
    m.tangent = dp_du;
    m.bitangent = dp_dv;
    m.has_normal_map = true;
  }
  return m;
}

// How much an albedo colour glows: Giants paints its glowing parts (eyes, gems, glowing tips,
// fire) bright and saturated, with no separate glow map. 0 for ordinary colours.
// shortcut: by colour alone, so a bright saturated painted part glows too; upgrade with a
// per-material list if one looks wrong.
float Glow(float3 albedo) {
  float high = max(albedo.r, max(albedo.g, albedo.b));
  float low = min(albedo.r, min(albedo.g, albedo.b));
  float saturation = (high - low) / max(high, 1e-4);
  // Hue in degrees: pure red is cloth (bandanas, gloves) far more often than light; orange fire
  // (from about 20 degrees), green, blue glow.
  float hue = 0.0;
  float range = max(high - low, 1e-4);
  if (high == albedo.r) {
    hue = 60.0 * ((albedo.g - albedo.b) / range);
  } else if (high == albedo.g) {
    hue = 60.0 * ((albedo.b - albedo.r) / range + 2.0);
  } else {
    hue = 60.0 * ((albedo.r - albedo.g) / range + 4.0);
  }
  if (hue < 0.0) hue += 360.0;
  float red_distance = min(hue, 360.0 - hue);  // degrees from pure red
  return saturate((high - 0.8) / 0.15) * saturate((saturation - 0.75) / 0.15) *
         saturate((red_distance - 15.0) / 10.0);
}

// The world size one pixel covers at distance t (from the projection's vertical scale).
float PixelFootprint(float t) {
  return 2.0 * t / (max(abs(clip_from_view[1][1]), 1e-4) * float(height));
}

// What the game's frame so far shows where p projects; false off screen.
bool ScreenColor(float3 p, out float3 color) {
  color = 0.0;
  float4 clip = mul(float4(p, 1.0), clip_from_view);
  if (clip.w <= 0.0) return false;
  float2 p_ndc = clip.xy / clip.w;
  int2 pixel = int2(float2(p_ndc.x * 0.5 + 0.5, 0.5 - p_ndc.y * 0.5) * float2(width, height));
  if (any(pixel < 0) || any(pixel >= int2(width, height))) return false;
  color = scene_color.Load(pixel + color_offset, 0).rgb;
  return true;
}

// known: false when nothing is known of the light there (off screen and untextured).
float3 HitRadiance(float3 p, float3 ray_direction, uint geometry_index, uint primitive,
                   float2 barycentrics, float3x4 to_view, float footprint, out bool on_screen,
                   out bool known) {
  float3 screen;
  on_screen = ScreenColor(p, screen);
  known = on_screen;
  uint entry = geometry_index * RT_GEOMETRY_ENTRY_BYTES;
  uint flags = geometry_offsets.Load(entry);
  bool relit = ((flags >> 30) & 1) != 0;
  uint base = (flags & RT_OFFSET_MASK) + primitive * RT_TRIANGLE_STRIDE;
  float3 v0 = mul(to_view, float4(asfloat(positions.Load3(base)), 1.0));
  float3 v1 = mul(to_view, float4(asfloat(positions.Load3(base + RT_VERTEX_STRIDE)), 1.0));
  float3 v2 = mul(to_view, float4(asfloat(positions.Load3(base + 2 * RT_VERTEX_STRIDE)), 1.0));
  Material material =
      HitMaterial(geometry_index, base, barycentrics, v0, v1, v2, footprint, ray_direction, 0.0);
  // Glowing parts give light of their own, whatever lights them (not see-through cards).
  float glow = material.has_albedo && (flags >> 31) == 0 && ((flags >> 28) & 1) == 0
                   ? Glow(material.albedo) * emissive_strength * 2.0
                   : 0.0;
  // Lit by the game itself, or by an earlier composite this frame: its colour on screen as is.
  if (on_screen && (!relit || ((flags >> 29) & 1) == 0)) return screen * (1.0 + glow);
  // Relit pixels on screen show their albedo (drawn with their lights removed); else the texture.
  if (!on_screen && !material.has_albedo) return 0.0;
  known = true;
  float3 albedo = on_screen ? screen : material.albedo;
  // shortcut: an off-screen surface the game lights itself gives its albedo, as if lit evenly;
  // upgrade with its own light colours if those draws get them.
  if (!relit) return albedo * (1.0 + glow);
  float3 n = normalize(cross(v1 - v0, v2 - v0));
  if (dot(n, ray_direction) > 0.0) n = -n;
  float n_dot_l = saturate(dot(n, light_direction));
  float visible = 0.0;
  if (n_dot_l > 0.0) {
    RayDesc to_light;
    to_light.Origin = p + n * (bias + length(p) * 0.002);
    to_light.Direction = light_direction;
    to_light.TMin = 0.0;
    to_light.TMax = max_distance;
    RayQuery<RAY_FLAG_CULL_NON_OPAQUE | RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH> query;
    query.TraceRayInline(scene, 0, 0xFF, to_light);
    while (query.Proceed()) {
    }
    visible = query.CommittedStatus() == COMMITTED_TRIANGLE_HIT ? 0.0 : 1.0;
  }
  float3 sun_color = asfloat(geometry_offsets.Load3(entry + RT_ENTRY_SUN));
  float3 ambient_color = asfloat(geometry_offsets.Load3(entry + RT_ENTRY_AMBIENT));
  return albedo * (2.0 * (sun_color * n_dot_l * visible + ambient_color) + glow);
}

[numthreads(8, 8, 1)]
void main(uint3 id : SV_DispatchThreadID) {
  if (id.x >= width || id.y >= height) {
    return;
  }
  uint gi_ray_count = gi_rays & 0xFFFFu;
  bool pbr = (gi_rays >> 16) != 0;
  float2 ndc = (float2(id.xy) + 0.5) / float2(width, height) * float2(2.0, -2.0) + float2(-1.0, 1.0);
  // The pixel's ray from the near to the far plane: exact for any projection.
  float3 origin = Unproject(ndc, 0.0);
  float3 direction = normalize(Unproject(ndc, 1.0) - origin);

  RayDesc primary;
  primary.Origin = origin;
  primary.Direction = direction;
  primary.TMin = 0.0;
  primary.TMax = max_distance;
  RayQuery<RAY_FLAG_FORCE_OPAQUE> hit_query;
  hit_query.TraceRayInline(scene, 0, 0xFF, primary);
  while (hit_query.Proceed()) {
  }
  float lit = 0.5;
  float ambient = 1.0;
  float depth = 0.0;
  float3 bounce = 0.0;
  float3 reflection = 0.0;  // relit: the reflected light, already weighted
  float reflect_weight = 0.0;
  bool ray_pixel = id.x % kRayGrid == kRayGrid / 2 && id.y % kRayGrid == kRayGrid / 2;
  uint ray_slots = width * height * kMaskStride +
                   ((id.y / kRayGrid) * ((width + kRayGrid - 1) / kRayGrid) + id.x / kRayGrid) *
                       kRaySlots * RT_RAY_SLOT_BYTES;
  if (ray_pixel && hit_query.CommittedStatus() != COMMITTED_TRIANGLE_HIT) {
    for (uint k = 0; k < kRaySlots; ++k) StoreRay(ray_slots, k, 0.0, 0.0, 0);  // sky: none
  }
  // Only surfaces drawn since the last composite (fresh, bit 29) are lit here: the rest were lit
  // by an earlier composite this frame, and count as no surface (left as they are).
  uint geometry = hit_query.CommittedStatus() == COMMITTED_TRIANGLE_HIT
                      ? geometry_offsets.Load(hit_query.CommittedGeometryIndex() *
                                              RT_GEOMETRY_ENTRY_BYTES)
                      : 0u;
  // Only a draw fresh in this pass: an earlier pass of the frame hasn't drawn the character yet,
  // and the value stays (the mask persists) until a later pass draws there.
  if (probe != 0xFFFFFFFFu && id.x == (probe & 0x1FFFu) && id.y == ((probe >> 13) & 0x1FFFu) &&
      ((geometry >> 29) & 1)) {
    // After the pixels and the ray lines (RtShadowPass reads it back).
    uint cells = ((width + kRayGrid - 1) / kRayGrid) * ((height + kRayGrid - 1) / kRayGrid);
    // Geometry index + 1 (0: nothing hit), then its draw's pixel shader hash.
    bool probe_hit = hit_query.CommittedStatus() == COMMITTED_TRIANGLE_HIT;
    uint probe_entry = probe_hit ? hit_query.CommittedGeometryIndex() * RT_GEOMETRY_ENTRY_BYTES
                                 : 0u;
    uint2 probe_hash = probe_hit ? geometry_offsets.Load2(probe_entry + RT_ENTRY_SHADER_HASH)
                                 : uint2(0, 0);
    uint2 probe_maps = probe_hit ? geometry_offsets.Load2(probe_entry + RT_ENTRY_ALBEDO)
                                 : uint2(RT_NO_TEXTURE, RT_NO_TEXTURE);
    uint probe_textures = uint(probe_maps.x != RT_NO_TEXTURE) |
                          (uint(probe_maps.y != RT_NO_TEXTURE) << 1);
    uint probe_slot = min(probe >> 26, RT_PROBE_SLOTS - 1);
    mask.Store4(width * height * kMaskStride + cells * kRaySlots * RT_RAY_SLOT_BYTES +
                    probe_slot * 16,
                uint4(probe_hit ? hit_query.CommittedGeometryIndex() + 1 : 0u, probe_hash,
                      (geometry >> 27) | (probe_textures << 8)));
  }
  uint3 light_colors = 0;  // relit: the draw's sun and ambient colours as half floats
  float3 emitted = 0.0;    // the pixel's own glow (a multiple of its albedo)
  uint4 gbuffer = 0;       // the draw's own material here (RT_MASK_GBUFFER)
  uint lightmap_flags = 0; // bit 1 and the packed lightmap colour << 8 (the flag word at +28)
  uint pixel_flags = ((geometry >> 27) & 1) << 1;
  if ((geometry >> 29) & 1) {
    lit = 1.0;
    uint base = (geometry & RT_OFFSET_MASK) +
                hit_query.CommittedPrimitiveIndex() * RT_TRIANGLE_STRIDE;
    // Leaves: neither shadowed nor occluded here. Relit ones (alpha-tested characters) are, since
    // they get all of their light from here.
    bool see_through = (geometry >> 31) != 0 && ((geometry >> 30) & 1) == 0;
    bool relit = ((geometry >> 30) & 1) != 0;  // lit only by ray tracing: smooth normals given
    float3x4 to_view = hit_query.CommittedObjectToWorld3x4();
    float3 v0 = mul(to_view, float4(asfloat(positions.Load3(base)), 1.0));
    float3 v1 = mul(to_view, float4(asfloat(positions.Load3(base + RT_VERTEX_STRIDE)), 1.0));
    float3 v2 = mul(to_view, float4(asfloat(positions.Load3(base + 2 * RT_VERTEX_STRIDE)), 1.0));
    float3 normal = normalize(cross(v1 - v0, v2 - v0));
    if (dot(normal, direction) > 0.0) {
      normal = -normal;  // the side the camera sees
    }
    float t_hit = hit_query.CommittedRayT();
    depth = t_hit;
    float3 hit_point = origin + direction * t_hit;
    float2 hit_barycentrics = hit_query.CommittedTriangleBarycentrics();
    // The draw's albedo and specular map here.
    // Relief only on opaque world surfaces: not on cut-out cards (their edges), relit characters
    // nor terrain and water blends (bit 28).
    float relief = !see_through && !relit && ((geometry >> 28) & 1) == 0 ? parallax : 0.0;
    Material material = HitMaterial(hit_query.CommittedGeometryIndex(), base, hit_barycentrics,
                                    v0, v1, v2, PixelFootprint(t_hit), direction, relief);
    // Glowing parts stay bright in shadow, and light their surroundings through bounce light.
    // Not on terrain and water blends (bit 28: bright blue water, sunlit moss) nor see-through
    // cards (leaves).
    if (!see_through && ((geometry >> 28) & 1) == 0 && material.has_albedo &&
        emissive_strength > 0.0) {
      float glow = Glow(material.albedo) * emissive_strength;
      emitted = glow.xxx;
      if (glow > 0.0) pixel_flags |= 1u;
    }
    float3 surface = hit_point + normal * (bias + t_hit * 0.002);
    // Relit surfaces: the vertex normals (view space) interpolated, facing the camera's side.
    float3 smooth_normal = normal;
    if (relit) {
      float2 b = hit_barycentrics;
      float3 weights = float3(1.0 - b.x - b.y, b.x, b.y);
      float3 vn[3] = {asfloat(positions.Load3(base + RT_VERTEX_NORMAL)),
                      asfloat(positions.Load3(base + RT_VERTEX_STRIDE + RT_VERTEX_NORMAL)),
                      asfloat(positions.Load3(base + 2 * RT_VERTEX_STRIDE + RT_VERTEX_NORMAL))};
      float3 vp[3] = {v0, v1, v2};
      float3 n = vn[0] * weights.x + vn[1] * weights.y + vn[2] * weights.z;
      if (dot(n, n) > 1e-8) {
        smooth_normal = normalize(n);
        if (dot(smooth_normal, normal) < 0.0) smooth_normal = -smooth_normal;
        // Rays start on the smooth surface the shading describes, not the flat triangle under
        // it (Hanika 2021, "Hacking the shadow terminator"): else at low sun the flat facets of
        // smooth-shaded low-poly ground shadow each other in triangles.
        float3 lifted = 0.0;
        [unroll] for (uint k = 0; k < 3; ++k) {
          float3 nk = dot(vn[k], vn[k]) > 1e-8 ? normalize(vn[k]) : normal;
          if (dot(nk, normal) < 0.0) nk = -nk;
          float3 offset = hit_point - vp[k];
          offset -= min(dot(offset, nk), 0.0) * nk;
          lifted += weights[k] * (vp[k] + offset);
        }
        surface = lifted + normal * (bias + t_hit * 0.002);
      }
    }
    // The G-buffer: texture albedo, the normal-mapped shading normal, specular colour and glow.
    float3 shading_normal = MappedNormal(material, smooth_normal);
    // Alpha in the albedo's top byte: 0 without a texture or on terrain and water blends (bit 28:
    // the first layer alone is the wrong colour), where the PBR composite lights the game's colour.
    bool own_albedo = material.has_albedo && ((geometry >> 28) & 1) == 0;
    lightmap_flags = material.has_lightmap ? (PackColor(material.lightmap) << 8) | 2u : 0u;
    gbuffer = uint4(PackColor(material.albedo) |
                        (uint(own_albedo ? saturate(material.alpha) * 255.0 + 0.5 : 0.0) << 24),
                    PackColor(shading_normal * 0.5 + 0.5),
                    PackColor(material.specular) | (uint(saturate(emitted.x) * 255.0 + 0.5) << 24),
                    0u);
    // Ambient occlusion: cosine-weighted directions over the hemisphere, rotated per pixel.
    if (ao_rays && !see_through) {
      float3 tangent = normalize(abs(normal.y) < 0.99 ? cross(normal, float3(0.0, 1.0, 0.0))
                                                       : cross(normal, float3(1.0, 0.0, 0.0)));
      float3 bitangent = cross(normal, tangent);
      float rotation = Noise(float2(id.xy)) * 6.2831853;
      float jitter = Noise(float2(id.yx) + 17.0);
      uint occluded = 0;
      for (uint i = 0; i < ao_rays; ++i) {
        float u = (float(i) + jitter) / float(ao_rays);
        float phi = rotation + float(i) * 2.3999632;  // golden angle
        float r = sqrt(u);
        float3 ao_direction = normalize(tangent * (r * cos(phi)) + bitangent * (r * sin(phi)) +
                                        normal * sqrt(1.0 - u));
        RayDesc ao_ray;
        ao_ray.Origin = surface;
        ao_ray.Direction = ao_direction;
        ao_ray.TMin = 0.0;
        ao_ray.TMax = ao_radius;
        RayQuery<RAY_FLAG_CULL_NON_OPAQUE | RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH> ao_query;
        ao_query.TraceRayInline(scene, 0, 0xFF, ao_ray);
        while (ao_query.Proceed()) {
        }
        if (ao_query.CommittedStatus() == COMMITTED_TRIANGLE_HIT) {
          ++occluded;
        }
      }
      ambient = 1.0 - float(occluded) / float(ao_rays);
    }
    // Facing away from the light: the game's own lighting already darkens it, and its facets would
    // shadow each other here. Only surfaces facing the light are traced.
    // Bounce light: cosine-weighted rays; a hit that projects onto the screen brings back the
    // colour the game drew there.
    // shortcut: an on-screen hit takes whatever is drawn at that pixel, even if something nearer
    // covers it, and off-screen hits bring nothing; upgrade with a radiance cache.
    if (gi_ray_count && !see_through) {
      float3 tangent = normalize(abs(normal.y) < 0.99 ? cross(normal, float3(0.0, 1.0, 0.0))
                                                       : cross(normal, float3(1.0, 0.0, 0.0)));
      float3 bitangent = cross(normal, tangent);
      float rotation = Noise(float2(id.xy) + 71.0) * 6.2831853;
      float jitter = Noise(float2(id.yx) + 89.0);
      if (ray_pixel) {
        for (uint k = 0; k < kRaySlots; ++k) StoreRay(ray_slots, k, 0.0, 0.0, 0);
      }
      for (uint i = 0; i < gi_ray_count; ++i) {
        float u = (float(i) + jitter) / float(gi_ray_count);
        float phi = rotation + float(i) * 2.3999632;
        float r = sqrt(u);
        RayDesc gi_ray;
        gi_ray.Origin = surface;
        gi_ray.Direction = normalize(tangent * (r * cos(phi)) + bitangent * (r * sin(phi)) +
                                     normal * sqrt(1.0 - u));
        gi_ray.TMin = 0.0;
        gi_ray.TMax = gi_distance;
        RayQuery<RAY_FLAG_CULL_NON_OPAQUE> gi_query;
        gi_query.TraceRayInline(scene, 0, 0xFF, gi_ray);
        while (gi_query.Proceed()) {
        }
        uint ray_kind = 3;
        float3 ray_end = gi_ray.Origin + gi_ray.Direction * min(gi_distance, 3.0);
        if (gi_query.CommittedStatus() == COMMITTED_TRIANGLE_HIT) {
          float3 p = gi_ray.Origin + gi_ray.Direction * gi_query.CommittedRayT();
          ray_kind = 2;
          ray_end = p;
          bool on_screen, known;
          // Bounce light is blurry: textures at a coarse mip (the ray's spread at that distance).
          float spread = PixelFootprint(t_hit) + gi_query.CommittedRayT() * 0.25;
          bounce += HitRadiance(p, gi_ray.Direction, gi_query.CommittedGeometryIndex(),
                                gi_query.CommittedPrimitiveIndex(),
                                gi_query.CommittedTriangleBarycentrics(),
                                gi_query.CommittedObjectToWorld3x4(), spread, on_screen, known);
          if (on_screen) ray_kind = 1;
        }
        if (ray_pixel && i < kRaySlots && mul(float4(ray_end, 1.0), clip_from_view).w > 0.0) {
          StoreRay(ray_slots, i, ToMaskPixel(gi_ray.Origin), ToMaskPixel(ray_end), ray_kind);
        }
      }
      bounce /= float(gi_ray_count);
    }
    // Reflection, one mirror ray through the normal: water and glass (mirror draws, bit 27: they
    // sample the scene's copy), Fresnel (Schlick) from 20 % facing the camera (real glass is 4 %,
    // too faint to read in a cartoon scene) to all of it at grazing angles; and shiny parts by their specular map (metal bands, rings): its colour
    // is F0, and only bright (polished) texels reflect, so painted wood and cloth stay matte.
    // Times reflection_strength.
    float shine = material.has_specular
                      ? saturate((max(material.specular.r,
                                      max(material.specular.g, material.specular.b)) - 0.7) / 0.25)
                      : 0.0;
    bool mirror_draw = ((geometry >> 27) & 1) != 0;
    if (mirror_draw || shine > 0.0) {
      float3 reflect_normal = relit ? smooth_normal : normal;
      if (reflection_strength > 0.0) {
        float cos_view = saturate(dot(-direction, reflect_normal));
        float schlick = pow(1.0 - cos_view, 5.0);
        float3 weight = mirror_draw
                            ? lerp(0.2, 1.0, schlick).xxx
                            // Half: Giants' specular maps are bright for its weak Phong term,
                            // and as full mirrors wood and cloth looked lacquered.
                            : (material.specular + (1.0 - material.specular) * schlick) * shine *
                                  0.5;
        weight = saturate(weight * reflection_strength);
        float3 mirror = reflect(direction, reflect_normal);
        if (dot(mirror, normal) <= 0.0) mirror = reflect(direction, normal);
        RayDesc reflect_ray;
        reflect_ray.Origin = surface;
        reflect_ray.Direction = mirror;
        reflect_ray.TMin = 0.0;
        reflect_ray.TMax = max_distance;
        RayQuery<RAY_FLAG_CULL_NON_OPAQUE> reflect_query;
        reflect_query.TraceRayInline(scene, 0, 0xFF, reflect_ray);
        while (reflect_query.Proceed()) {
        }
        float3 reflect_end = surface + mirror * 3.0;
        uint reflect_kind = 3;
        bool on_screen = false, known = false;
        float3 reflected = 0.0;
        if (reflect_query.CommittedStatus() == COMMITTED_TRIANGLE_HIT) {
          reflect_end = surface + mirror * reflect_query.CommittedRayT();
          reflected = HitRadiance(reflect_end, mirror, reflect_query.CommittedGeometryIndex(),
                                  reflect_query.CommittedPrimitiveIndex(),
                                  reflect_query.CommittedTriangleBarycentrics(),
                                  reflect_query.CommittedObjectToWorld3x4(),
                                  PixelFootprint(t_hit + reflect_query.CommittedRayT()),
                                  on_screen, known);
          reflect_kind = on_screen ? 4 : 2;
        } else if (pbr && mirror_draw) {
          // PBR mode: water and glass reflect the sky where the ray misses, as bright as its light
          // (doubled like the game's colours). Not shiny parts (spec map): wood went chrome.
          reflected = 2.0 * float3(f16tof32(pbr_light_1 >> 16), f16tof32(pbr_light_2),
                                   f16tof32(pbr_light_2 >> 16));
          known = true;
        }
        // shortcut: else a miss (the sky, drawn after the scene) or a hit with nothing known of its
        // light (off screen, untextured) reflects nothing: the surface keeps its own light there.
        float3 fresnel = known ? weight : 0.0;
        reflect_weight = max(fresnel.r, max(fresnel.g, fresnel.b));
        reflection = reflected * fresnel;
        if (ray_pixel && mul(float4(reflect_end, 1.0), clip_from_view).w > 0.0) {
          StoreRay(ray_slots, kRaySlots - 1, ToMaskPixel(surface), ToMaskPixel(reflect_end),
                   reflect_kind);
        }
      }
    }
    // Faces turning edge-on to the light fade out of shadow, so low-poly facets near the
    // terminator don't shadow each other in jagged triangles.
    float facing = saturate(dot(normal, light_direction) * 4.0);
    // Relit: lit = sun light reaching it (smooth N.L times visibility); faces turned away from
    // the light geometrically are left unshadowed, their smooth N.L does the terminator.
    float sun = relit ? saturate(dot(smooth_normal, light_direction)) : 1.0;
    if (relit) {
      lit = sun;
      facing = sun > 0.0 ? facing : 0.0;
    }
    if (!see_through && facing > 0.0) {
      RayDesc shadow;
      // Off the surface along its normal, more with distance (precision falls with it).
      shadow.Origin = surface;
      // A random point on the sun's disc per pixel: penumbras widen with distance from the caster.
      float3 sun_tangent = normalize(abs(light_direction.y) < 0.99
                                         ? cross(light_direction, float3(0.0, 1.0, 0.0))
                                         : cross(light_direction, float3(1.0, 0.0, 0.0)));
      float3 sun_bitangent = cross(light_direction, sun_tangent);
      float sun_angle = Noise(float2(id.xy) + 31.0) * 6.2831853;
      float sun_r = sqrt(Noise(float2(id.yx) + 53.0)) * sun_radius;
      shadow.Direction = normalize(light_direction + (sun_tangent * cos(sun_angle) +
                                                      sun_bitangent * sin(sun_angle)) * sun_r);
      shadow.TMin = 0.0;
      shadow.TMax = max_distance;
      RayQuery<RAY_FLAG_CULL_NON_OPAQUE | RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH> shadow_query;
      shadow_query.TraceRayInline(scene, 0, 0xFF, shadow);
      while (shadow_query.Proceed()) {
      }
      if (shadow_query.CommittedStatus() == COMMITTED_TRIANGLE_HIT) {
        lit = (relit ? sun : 1.0) * (1.0 - facing);  // edge-on faces fade out of shadow
      }
    }
    // The sun's visibility: 1 lit, less in shadow (relit draws keep N.L times it in lit).
    float sun_seen = relit ? (sun > 0.0 ? lit / sun : 0.0) : lit;
    uint entry = hit_query.CommittedGeometryIndex() * RT_GEOMETRY_ENTRY_BYTES;
    // PBR mode: one sun for every surface (game-lit draws have no light colours of their own).
    float3 sun_color = pbr ? float3(f16tof32(pbr_light_0), f16tof32(pbr_light_0 >> 16),
                                    f16tof32(pbr_light_1))
                           : asfloat(geometry_offsets.Load3(entry + RT_ENTRY_SUN));
    float3 ambient_color = asfloat(geometry_offsets.Load3(entry + RT_ENTRY_AMBIENT));
    // PBR mode lights every surface here, through its normal-mapped normal; else relit ones
    // through their smooth normal.
    float3 light_normal = pbr ? shading_normal : smooth_normal;
    float n_l = saturate(dot(light_normal, light_direction));
    gbuffer.w = asuint(n_l * sun_seen);  // direct sun for the PBR composite
    if (relit) {
      depth = -depth;  // marks it for the composite
    }
    if (relit || pbr) {
      // The sun's highlight, GGX with Smith visibility and Schlick Fresnel, times what the traced
      // sun ray sees. It adds light rather than multiplying the surface's colour: it goes with
      // the reflection (the composite divides that by the albedo).
      // shortcut: one roughness for every surface (Giants' specular maps hold colour, no gloss);
      // upgrade with a roughness from a texture pack.
      float spec_flag = asfloat(geometry_offsets.Load(entry + RT_ENTRY_SPECULAR));
      if ((spec_flag > 0.0 || material.has_specular) && specular_strength > 0.0 && n_l > 0.0) {
        // 0.7: broad and dim; 0.5 made every textured surface look varnished.
        const float roughness = 0.7;
        float a2 = roughness * roughness * roughness * roughness;
        float3 v = -direction;
        float3 h = normalize(light_direction + v);
        float n_h = saturate(dot(light_normal, h));
        float n_v = max(dot(light_normal, v), 1e-3);
        float d_term = n_h * n_h * (a2 - 1.0) + 1.0;
        float distribution = a2 / (3.14159265 * d_term * d_term);
        float k = (roughness + 1.0) * (roughness + 1.0) / 8.0;
        float visibility_term = 1.0 / ((n_l * (1.0 - k) + k) * (n_v * (1.0 - k) + k) * 4.0);
        // F0 from the specular map where there is one (metal bands tinted, wood dim), else 4 %.
        float3 f0 = material.has_specular ? material.specular : 0.04.xxx;
        float3 fresnel = f0 + (1.0 - f0) * pow(1.0 - saturate(dot(v, h)), 5.0);
        // Times 2 like the game's own lighting (its colours are half of the light).
        reflection += 2.0 * sun_color * (distribution * visibility_term * fresnel * n_l * sun_seen *
                                         specular_strength);
      }
      light_colors = uint3(f32tof16(sun_color.r) | (f32tof16(sun_color.g) << 16),
                           f32tof16(sun_color.b) | (f32tof16(ambient_color.r) << 16),
                           f32tof16(ambient_color.g) | (f32tof16(ambient_color.b) << 16));
    }
  }
  uint address = (id.y * width + id.x) * kMaskStride;
  if (geometry != 0u && !((geometry >> 29) & 1)) {
    // An earlier composite this frame lit it: its values stay (for the debug views), flagged
    // (the last word) so this composite leaves the pixel alone.
    mask.Store(address + 28, mask.Load(address + 28) | 1u);  // keeps the lightmap bits
    return;
  }
  mask.Store4(address, uint4(asuint(lit), asuint(ambient), asuint(depth), PackColor(bounce)));
  mask.Store4(address + 16, uint4(light_colors, lightmap_flags));
  // The pixel's own albedo (relit: drawn with its lights removed), for the composite to turn the
  // reflection into a multiplier of it.
  float3 albedo = scene_color.Load(int2(id.xy) + color_offset, 0).rgb;
  mask.Store4(address + 32,
              uint4(PackColor(reflection) | (uint(saturate(reflect_weight) * 255.0 + 0.5) << 24),
                    PackColor(albedo), PackColor(emitted * 0.5), pixel_flags));
  mask.Store4(address + RT_MASK_GBUFFER, gbuffer);
}
