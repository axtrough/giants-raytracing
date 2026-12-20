// Ray traced shadow and ambient occlusion mask: one primary ray per pixel from the camera into the
// scene's top-level structure, then one ray from the hit toward the light and ao_rays short ones
// over the hemisphere around its normal. Mask, two floats a pixel: shadow (1 = lit, 0 = in shadow,
// between = fading on faces edge-on to the light,
// 0.5 = the primary ray hit nothing), ambient visibility (1 = open, 0 = fully occluded), view
// depth of the hit (0 = none, for the composite's depth-aware blur) and the bounce light colour
// (8 bits per channel, packed).
// Built with: dxc -T cs_6_5 -E main -Fh bytecode/d3d12_6_5/rt_shadow_cs.h -Vn rt_shadow_cs

RaytracingAccelerationStructure scene : register(t0);
RWByteAddressBuffer mask : register(u0);  // float4 per pixel, row-major
// RtAccel's stream output (host clip xyz, 12 bytes a vertex, a triangle list per geometry) and the
// byte offset of each geometry in it: the hit triangle, for its normal.
ByteAddressBuffer positions : register(t1);
ByteAddressBuffer geometry_offsets : register(t2);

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
  float2 padding;
  row_major float4x4 clip_from_view;  // the inverse of clip_to_view
  uint gi_rays;       // 0: no bounce light
  float gi_distance;
  int2 color_offset;  // the scene viewport's origin in scene_color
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

[numthreads(8, 8, 1)]
void main(uint3 id : SV_DispatchThreadID) {
  if (id.x >= width || id.y >= height) {
    return;
  }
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
  if (hit_query.CommittedStatus() == COMMITTED_TRIANGLE_HIT) {
    lit = 1.0;
    uint geometry = geometry_offsets.Load(hit_query.CommittedGeometryIndex() * 4);
    uint base = (geometry & 0x7FFFFFFFu) + hit_query.CommittedPrimitiveIndex() * 36;
    bool see_through = (geometry >> 31) != 0;  // leaves: neither shadowed nor occluded here
    float3x4 to_view = hit_query.CommittedObjectToWorld3x4();
    float3 v0 = mul(to_view, float4(asfloat(positions.Load3(base)), 1.0));
    float3 v1 = mul(to_view, float4(asfloat(positions.Load3(base + 12)), 1.0));
    float3 v2 = mul(to_view, float4(asfloat(positions.Load3(base + 24)), 1.0));
    float3 normal = normalize(cross(v1 - v0, v2 - v0));
    if (dot(normal, direction) > 0.0) {
      normal = -normal;  // the side the camera sees
    }
    float t_hit = hit_query.CommittedRayT();
    depth = t_hit;
    float3 surface = origin + direction * t_hit + normal * (bias + t_hit * 0.002);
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
    if (gi_rays && !see_through) {
      float3 tangent = normalize(abs(normal.y) < 0.99 ? cross(normal, float3(0.0, 1.0, 0.0))
                                                       : cross(normal, float3(1.0, 0.0, 0.0)));
      float3 bitangent = cross(normal, tangent);
      float rotation = Noise(float2(id.xy) + 71.0) * 6.2831853;
      float jitter = Noise(float2(id.yx) + 89.0);
      for (uint i = 0; i < gi_rays; ++i) {
        float u = (float(i) + jitter) / float(gi_rays);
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
        if (gi_query.CommittedStatus() == COMMITTED_TRIANGLE_HIT) {
          float3 p = gi_ray.Origin + gi_ray.Direction * gi_query.CommittedRayT();
          float4 clip = mul(float4(p, 1.0), clip_from_view);
          if (clip.w > 0.0) {
            float2 ndc = clip.xy / clip.w;
            int2 pixel = int2(float2(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5) *
                              float2(width, height));
            if (all(pixel >= 0) && all(pixel < int2(width, height))) {
              bounce += scene_color.Load(pixel + color_offset, 0).rgb;
            }
          }
        }
      }
      bounce /= float(gi_rays);
    }
    // Faces turning edge-on to the light fade out of shadow, so low-poly facets near the
    // terminator don't shadow each other in jagged triangles.
    float facing = saturate(dot(normal, light_direction) * 4.0);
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
        lit = 1.0 - facing;
      }
    }
  }
  mask.Store4((id.y * width + id.x) * 16,
              uint4(asuint(lit), asuint(ambient), asuint(depth), PackColor(bounce)));
}
