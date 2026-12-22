// The finished picture, as colours are shown, to the light of an HDR screen. Built by hand, see d3d12_hdr.cpp.
Texture2D<float4> picture : register(t0);
cbuffer Screen : register(b0) {
  float white;  // in units of 80 nits
  float room;   // how much brighter than white the screen gets; 1: it is no HDR screen
  float test;   // not 0: how bright the mark in the test picture is, in units of 80 nits
  float unused;
  float2 size;  // of the picture
};
float4 corner(uint i : SV_VertexID) : SV_Position { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }
float4 light(float4 at : SV_Position) : SV_Target {
  const float3 shown = max(picture.Load(int3(at.xy, 0)).rgb, 0);
  if (room <= 1) {  // Windows encodes it again
    const float3 c = min(shown, 1);
    return float4(c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4), 1);
  }
  if (test > 0) {
    // Over the empty part of the settings menu: a square brighter than any screen can show, with a mark of the
    // brightness that is set. If the screen can't show more than that, the mark is gone. Beside it, plain white.
    const float2 here = (at.xy / size - float2(0.68, 0.69)) * float2(size.x / size.y, 1), there = here - float2(0.28, 0);
    if (all(abs(here) < 0.11)) return float4((abs(here.x) + abs(here.y) < 0.06 ? test : 125).xxx, 1);
    if (all(abs(there) < 0.11)) return float4(white.xxx, 1);
  }
  float3 sum = pow(shown, 2.2);
  const float most = max(sum.r, max(sum.g, sum.b));
  if (most > 1) sum *= (1 + (room - 1) * (1 - exp((1 - most) / (room - 1)))) / most;  // keeps the hue
  return float4(sum * white, 1);
}
