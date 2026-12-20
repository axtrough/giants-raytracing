// Buffer layouts shared by the ray tracing shaders and their C++ side (RtAccel, RtShadowPass, which
// static_assert their own constants against these). Plain #defines: both languages read them.
#ifndef RT_LAYOUT_HLSLI
#define RT_LAYOUT_HLSLI

// Stream output, a triangle list per geometry: host clip xyz, view-space normal xyz (relit draws,
// else a gap), the draw's albedo texture coordinate (interpolator 0 xy, else a gap), its
// lightmap's (interpolator 1 xy, else a gap).
#define RT_VERTEX_STRIDE 40
#define RT_VERTEX_NORMAL 12
#define RT_VERTEX_UV 24
#define RT_VERTEX_UV2 32
#define RT_TRIANGLE_STRIDE (3 * RT_VERTEX_STRIDE)

// Geometry entries, one per draw: uint byte offset in the stream output | flags (bit 31
// see-through, 30 relit, 29 fresh, 28 layered: a terrain or water blend of several textures, never
// glowing, 27 mirror), float3 sun colour, float3 ambient colour, float
// specular (1: its shader had a sun highlight), uint bindless SRV index of its albedo (fetch
// constant 0) and of its specular map (fetch constant 6), 0xFFFFFFFF none, its pixel shader's
// hash (two words, low first: rt_probe reports it), the bindless SRV index of its normal map
// (fetch constant 4, two-channel: x in alpha, y in green), of its baked lightmap (fetch constant
// 2, sampled at interpolator 1), two spare words.
#define RT_GEOMETRY_ENTRY_BYTES 64
#define RT_ENTRY_SUN 4
#define RT_ENTRY_AMBIENT 16
#define RT_ENTRY_SPECULAR 28
#define RT_ENTRY_ALBEDO 32
#define RT_ENTRY_SPECULAR_MAP 36
#define RT_ENTRY_SHADER_HASH 40
#define RT_ENTRY_NORMAL_MAP 48
#define RT_ENTRY_LIGHTMAP 52
#define RT_NO_TEXTURE 0xFFFFFFFF
#define RT_OFFSET_MASK 0x07FFFFFF

// The mask, per pixel: float shadow, ambient, depth, packed bounce light; six half floats of the
// draw's light colours; flags (bit 0: an earlier composite lit it; bit 1: the draw has a baked
// lightmap, its packed colour in bits 8-31); packed reflection (already
// weighted) with its weight in the top byte; packed albedo; packed glow (halved, so up to 2);
// pixel flags (1 glowing, 2 mirror); then the G-buffer of the draw's own material: packed
// texture albedo, packed view-space normal (normal-mapped, n * 0.5 + 0.5), packed specular colour
// with glow in the top byte, a spare word.
#define RT_MASK_STRIDE 64
#define RT_MASK_GBUFFER 48
// After the pixels: debug rays for every RT_RAY_GRID-th pixel in x and y, RT_RAY_SLOTS of
// RT_RAY_SLOT_BYTES each; then the rt_probe results, 16 bytes for each of RT_PROBE_SLOTS passes.
#define RT_RAY_GRID 128
#define RT_RAY_SLOTS 4
#define RT_RAY_SLOT_BYTES 32
#define RT_PROBE_SLOTS 4

#endif  // RT_LAYOUT_HLSLI
