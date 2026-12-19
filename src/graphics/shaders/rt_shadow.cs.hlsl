// Ray traced shadow mask: one primary ray per pixel from the camera into the scene's top-level
// structure, then one ray from the hit toward the light. Mask: 1 = lit, 0 = in shadow, 0.5 = the
// primary ray hit nothing.
// Built with: dxc -T cs_6_5 -E main -Fh bytecode/d3d12_6_5/rt_shadow_cs.h -Vn rt_shadow_cs

RaytracingAccelerationStructure scene : register(t0);
RWByteAddressBuffer mask : register(u0);  // one float per pixel, row-major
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
};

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
  if (hit_query.CommittedStatus() == COMMITTED_TRIANGLE_HIT) {
    lit = 1.0;
    uint base = geometry_offsets.Load(hit_query.CommittedGeometryIndex() * 4) +
                hit_query.CommittedPrimitiveIndex() * 36;
    float3x4 to_view = hit_query.CommittedObjectToWorld3x4();
    float3 v0 = mul(to_view, float4(asfloat(positions.Load3(base)), 1.0));
    float3 v1 = mul(to_view, float4(asfloat(positions.Load3(base + 12)), 1.0));
    float3 v2 = mul(to_view, float4(asfloat(positions.Load3(base + 24)), 1.0));
    float3 normal = normalize(cross(v1 - v0, v2 - v0));
    if (dot(normal, direction) > 0.0) {
      normal = -normal;  // the side the camera sees
    }
    // Facing away from the light: the game's own lighting already darkens it, and its facets would
    // shadow each other here. Only surfaces facing the light are traced.
    if (dot(normal, light_direction) > 0.02) {
      float t = hit_query.CommittedRayT();
      RayDesc shadow;
      // Off the surface along its normal, more with distance (precision falls with it).
      shadow.Origin = origin + direction * t + normal * (bias + t * 0.002);
      shadow.Direction = light_direction;
      shadow.TMin = 0.0;
      shadow.TMax = max_distance;
      RayQuery<RAY_FLAG_FORCE_OPAQUE | RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH> shadow_query;
      shadow_query.TraceRayInline(scene, 0, 0xFF, shadow);
      while (shadow_query.Proceed()) {
      }
      if (shadow_query.CommittedStatus() == COMMITTED_TRIANGLE_HIT) {
        lit = 0.0;
      }
    }
  }
  mask.Store((id.y * width + id.x) * 4, asuint(lit));
}
