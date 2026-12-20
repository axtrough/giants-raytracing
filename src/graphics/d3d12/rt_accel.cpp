#include <rex/graphics/d3d12/rt_accel.h>

#include <algorithm>
#include <cmath>
#include <cstring>

#include <rex/logging.h>

#include "../shaders/rt_layout.hlsli"

namespace rex::graphics::d3d12 {

static_assert(RtAccel::kVertexStride == RT_VERTEX_STRIDE);
static_assert(RtAccel::kGeometryEntryBytes == RT_GEOMETRY_ENTRY_BYTES);

namespace {

constexpr uint64_t kAccelAlignment = D3D12_RAYTRACING_ACCELERATION_STRUCTURE_BYTE_ALIGNMENT;
constexpr uint64_t kCountersBytes = uint64_t(RtAccel::kMaxDraws) * 8;

uint64_t Align(uint64_t value, uint64_t alignment) {
  return (value + alignment - 1) / alignment * alignment;
}

D3D12_RESOURCE_BARRIER Transition(ID3D12Resource* resource, D3D12_RESOURCE_STATES before,
                                  D3D12_RESOURCE_STATES after) {
  D3D12_RESOURCE_BARRIER barrier = {};
  barrier.Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
  barrier.Transition.pResource = resource;
  barrier.Transition.Subresource = D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES;
  barrier.Transition.StateBefore = before;
  barrier.Transition.StateAfter = after;
  return barrier;
}

D3D12_RESOURCE_BARRIER Uav(ID3D12Resource* resource) {
  D3D12_RESOURCE_BARRIER barrier = {};
  barrier.Type = D3D12_RESOURCE_BARRIER_TYPE_UAV;
  barrier.UAV.pResource = resource;
  return barrier;
}

// 3x3 inverse of a row-major matrix; false when singular.
bool Invert3x3(const float m[3][3], float out[3][3]) {
  const float c00 = m[1][1] * m[2][2] - m[1][2] * m[2][1];
  const float c01 = m[1][2] * m[2][0] - m[1][0] * m[2][2];
  const float c02 = m[1][0] * m[2][1] - m[1][1] * m[2][0];
  const float det = m[0][0] * c00 + m[0][1] * c01 + m[0][2] * c02;
  if (!std::isfinite(det) || std::fabs(det) < 1e-12f) return false;
  const float inv = 1.0f / det;
  out[0][0] = c00 * inv;
  out[0][1] = (m[0][2] * m[2][1] - m[0][1] * m[2][2]) * inv;
  out[0][2] = (m[0][1] * m[1][2] - m[0][2] * m[1][1]) * inv;
  out[1][0] = c01 * inv;
  out[1][1] = (m[0][0] * m[2][2] - m[0][2] * m[2][0]) * inv;
  out[1][2] = (m[0][2] * m[1][0] - m[0][0] * m[1][2]) * inv;
  out[2][0] = c02 * inv;
  out[2][1] = (m[0][1] * m[2][0] - m[0][0] * m[2][1]) * inv;
  out[2][2] = (m[0][0] * m[1][1] - m[0][1] * m[1][0]) * inv;
  return true;
}

}  // namespace

bool RtAccel::Initialize(ID3D12Device* device, D3D12_RAYTRACING_TIER tier) {
  if (tier < D3D12_RAYTRACING_TIER_1_0 || FAILED(device->QueryInterface(IID_PPV_ARGS(&device_)))) {
    return false;
  }
  // Committed default-heap buffers start zeroed: both begin as the empty state.
  stream_out_ = CreateBuffer(kStreamOutBytes + kCountersBytes, D3D12_HEAP_TYPE_DEFAULT,
                             D3D12_RESOURCE_STATE_COMMON, D3D12_RESOURCE_FLAG_NONE);
  zeros_ = CreateBuffer(kStreamOutBytes + kCountersBytes, D3D12_HEAP_TYPE_DEFAULT,
                        D3D12_RESOURCE_STATE_COMMON, D3D12_RESOURCE_FLAG_NONE);
  return stream_out_ && zeros_;
}

Microsoft::WRL::ComPtr<ID3D12Resource> RtAccel::CreateBuffer(uint64_t size, D3D12_HEAP_TYPE heap,
                                                             D3D12_RESOURCE_STATES state,
                                                             D3D12_RESOURCE_FLAGS flags) {
  D3D12_HEAP_PROPERTIES heap_properties = {};
  heap_properties.Type = heap;
  D3D12_RESOURCE_DESC desc = {};
  desc.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
  desc.Width = std::max<uint64_t>(size, 256);
  desc.Height = 1;
  desc.DepthOrArraySize = 1;
  desc.MipLevels = 1;
  desc.Format = DXGI_FORMAT_UNKNOWN;
  desc.SampleDesc.Count = 1;
  desc.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
  desc.Flags = flags;
  Microsoft::WRL::ComPtr<ID3D12Resource> resource;
  if (FAILED(device_->CreateCommittedResource(&heap_properties, D3D12_HEAP_FLAG_NONE, &desc, state,
                                              nullptr, IID_PPV_ARGS(&resource)))) {
    REXLOG_WARN("RtAccel: failed to create a {} byte buffer", size);
    return nullptr;
  }
  return resource;
}

bool RtAccel::Reserve(Microsoft::WRL::ComPtr<ID3D12Resource>& buffer, uint64_t& capacity,
                      uint64_t size, D3D12_HEAP_TYPE heap, D3D12_RESOURCE_STATES state,
                      D3D12_RESOURCE_FLAGS flags) {
  if (buffer && capacity >= size) return true;
  // A quarter more, so a scene that grows a little doesn't reallocate every frame.
  const uint64_t new_capacity = Align(size + size / 4, kAccelAlignment);
  buffer = CreateBuffer(new_capacity, heap, state, flags);
  capacity = buffer ? new_capacity : 0;
  return buffer != nullptr;
}

bool RtAccel::HasStreamOutSpace(uint32_t vertex_count) const {
  return vertex_count && draws_.size() < kMaxDraws &&
         used_bytes_ + Align(uint64_t(vertex_count) * kVertexStride, 16) <= kStreamOutBytes;
}

D3D12_STREAM_OUTPUT_BUFFER_VIEW RtAccel::AddStreamOutDraw(uint32_t vertex_count, bool see_through,
                                                          bool has_normal,
                                                          const float light[7], bool mirror) {
  const D3D12_GPU_VIRTUAL_ADDRESS base = stream_out_->GetGPUVirtualAddress();
  D3D12_STREAM_OUTPUT_BUFFER_VIEW view;
  view.BufferLocation = base + used_bytes_;
  view.SizeInBytes = uint64_t(vertex_count) * kVertexStride;
  view.BufferFilledSizeLocation = base + kStreamOutBytes + uint64_t(draws_.size()) * 8;
  Draw draw = {used_bytes_, vertex_count, see_through, has_normal, {},
               mirror,      RT_NO_TEXTURE, RT_NO_TEXTURE, RT_NO_TEXTURE, RT_NO_TEXTURE, 0, false};
  std::memcpy(draw.light, light, sizeof(draw.light));
  draws_.push_back(draw);
  used_bytes_ += Align(view.SizeInBytes, 16);
  return view;
}

void RtAccel::SetLastDrawTextures(uint32_t albedo, uint32_t specular_map, uint32_t normal_map,
                                  uint32_t lightmap, bool layered) {
  if (draws_.empty()) return;
  draws_.back().albedo = albedo;
  draws_.back().specular_map = specular_map;
  draws_.back().normal_map = normal_map;
  draws_.back().lightmap = lightmap;
  draws_.back().layered = layered;
}

std::unique_ptr<RtAccel::Job> RtAccel::TakeJob(uint64_t current_submission) {
  std::unique_ptr<Job> job;
  if (!free_jobs_.empty()) {
    job = std::move(free_jobs_.back());
    free_jobs_.pop_back();
  } else {
    job = std::make_unique<Job>();
  }
  job->accel = this;
  job->submission = current_submission;
  job->used_bytes = used_bytes_;
  job->draw_count = uint32_t(draws_.size());
  job->geometries.clear();
  job->has_normal.clear();
  return job;
}

bool RtAccel::BuildFrame(const float clip_from_view[16], DeferredCommandList& commands,
                         uint64_t current_submission, uint64_t completed_submission) {
  while (!jobs_.empty() && jobs_.front()->submission <= completed_submission) {
    free_jobs_.push_back(std::move(jobs_.front()));
    jobs_.pop_front();
  }
  tlas_address_ = 0;
  geometry_offsets_address_ = 0;
  last_vertex_count_ = 0;
  if (draws_.empty() || !clip_from_view) {
    return false;
  }

  // host = view * A + b (row vectors), so view = (host - b) * A^-1. The instance transform is
  // that, as DXR's 3x4 acting on column vectors.
  float a[3][3] = {}, a_inv[3][3] = {}, b[3] = {};
  for (int i = 0; i < 3; ++i) {
    for (int j = 0; j < 3; ++j) a[i][j] = clip_from_view[i * 4 + j];
    b[i] = clip_from_view[12 + i];
  }
  const bool invertible = Invert3x3(a, a_inv);

  std::unique_ptr<Job> job = TakeJob(current_submission);
  const D3D12_GPU_VIRTUAL_ADDRESS base = stream_out_->GetGPUVirtualAddress();
  for (const Draw& draw : draws_) {
    D3D12_RAYTRACING_GEOMETRY_DESC geometry = {};
    geometry.Type = D3D12_RAYTRACING_GEOMETRY_TYPE_TRIANGLES;
    geometry.Flags = draw.see_through ? D3D12_RAYTRACING_GEOMETRY_FLAG_NONE
                                      : D3D12_RAYTRACING_GEOMETRY_FLAG_OPAQUE;
    geometry.Triangles.IndexFormat = DXGI_FORMAT_UNKNOWN;
    geometry.Triangles.VertexFormat = DXGI_FORMAT_R32G32B32_FLOAT;
    geometry.Triangles.VertexCount = draw.vertex_count / 3 * 3;
    geometry.Triangles.VertexBuffer.StartAddress = base + draw.offset_bytes;
    geometry.Triangles.VertexBuffer.StrideInBytes = kVertexStride;
    job->geometries.push_back(geometry);
    job->has_normal.push_back(draw.has_normal);
    last_vertex_count_ += draw.vertex_count;
  }

  bool ok = invertible;
  D3D12_BUILD_RAYTRACING_ACCELERATION_STRUCTURE_INPUTS blas_inputs = {};
  blas_inputs.Type = D3D12_RAYTRACING_ACCELERATION_STRUCTURE_TYPE_BOTTOM_LEVEL;
  blas_inputs.Flags = D3D12_RAYTRACING_ACCELERATION_STRUCTURE_BUILD_FLAG_PREFER_FAST_BUILD;
  blas_inputs.NumDescs = uint32_t(job->geometries.size());
  blas_inputs.DescsLayout = D3D12_ELEMENTS_LAYOUT_ARRAY;
  blas_inputs.pGeometryDescs = job->geometries.data();
  D3D12_RAYTRACING_ACCELERATION_STRUCTURE_PREBUILD_INFO blas_info = {};
  device_->GetRaytracingAccelerationStructurePrebuildInfo(&blas_inputs, &blas_info);
  D3D12_BUILD_RAYTRACING_ACCELERATION_STRUCTURE_INPUTS tlas_inputs = {};
  tlas_inputs.Type = D3D12_RAYTRACING_ACCELERATION_STRUCTURE_TYPE_TOP_LEVEL;
  tlas_inputs.Flags = D3D12_RAYTRACING_ACCELERATION_STRUCTURE_BUILD_FLAG_PREFER_FAST_TRACE;
  tlas_inputs.NumDescs = 1;
  tlas_inputs.DescsLayout = D3D12_ELEMENTS_LAYOUT_ARRAY;
  D3D12_RAYTRACING_ACCELERATION_STRUCTURE_PREBUILD_INFO tlas_info = {};
  device_->GetRaytracingAccelerationStructurePrebuildInfo(&tlas_inputs, &tlas_info);
  const auto uav = D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS;
  ok = ok && blas_info.ResultDataMaxSizeInBytes && tlas_info.ResultDataMaxSizeInBytes &&
       Reserve(job->blas, job->blas_size, blas_info.ResultDataMaxSizeInBytes,
               D3D12_HEAP_TYPE_DEFAULT, D3D12_RESOURCE_STATE_RAYTRACING_ACCELERATION_STRUCTURE,
               uav) &&
       Reserve(job->blas_scratch, job->blas_scratch_size, blas_info.ScratchDataSizeInBytes,
               D3D12_HEAP_TYPE_DEFAULT, D3D12_RESOURCE_STATE_COMMON, uav) &&
       Reserve(job->tlas, job->tlas_size, tlas_info.ResultDataMaxSizeInBytes,
               D3D12_HEAP_TYPE_DEFAULT, D3D12_RESOURCE_STATE_RAYTRACING_ACCELERATION_STRUCTURE,
               uav) &&
       Reserve(job->tlas_scratch, job->tlas_scratch_size, tlas_info.ScratchDataSizeInBytes,
               D3D12_HEAP_TYPE_DEFAULT, D3D12_RESOURCE_STATE_COMMON, uav) &&
       Reserve(job->instances, job->instances_size, sizeof(D3D12_RAYTRACING_INSTANCE_DESC),
               D3D12_HEAP_TYPE_UPLOAD, D3D12_RESOURCE_STATE_GENERIC_READ,
               D3D12_RESOURCE_FLAG_NONE) &&
       Reserve(job->offsets, job->offsets_size,
               uint64_t(kMaxDraws) * kGeometryEntryBytes,
               D3D12_HEAP_TYPE_UPLOAD, D3D12_RESOURCE_STATE_GENERIC_READ,
               D3D12_RESOURCE_FLAG_NONE);
  uint32_t* offsets = nullptr;
  ok = ok && SUCCEEDED(job->offsets->Map(0, nullptr, reinterpret_cast<void**>(&offsets)));
  if (ok) {
    // One geometry per draw, in order.
    for (size_t i = 0; i < job->geometries.size(); ++i) {
      uint32_t* entry = offsets + i * (kGeometryEntryBytes / 4);
      entry[0] = uint32_t(job->geometries[i].Triangles.VertexBuffer.StartAddress - base) |
                 (job->geometries[i].Flags == D3D12_RAYTRACING_GEOMETRY_FLAG_NONE ? 1u << 31 : 0u) |
                 (job->has_normal[i] ? 1u << 30 : 0u) | (i >= fresh_from_ ? 1u << 29 : 0u) |
                 (draws_[i].layered ? 1u << 28 : 0u) | (draws_[i].mirror ? 1u << 27 : 0u);
      std::memcpy(entry + 1, draws_[i].light, sizeof(draws_[i].light));
      entry[RT_ENTRY_ALBEDO / 4] = draws_[i].albedo;
      entry[RT_ENTRY_SPECULAR_MAP / 4] = draws_[i].specular_map;
      entry[RT_ENTRY_SHADER_HASH / 4] = uint32_t(draws_[i].shader_hash);
      entry[RT_ENTRY_SHADER_HASH / 4 + 1] = uint32_t(draws_[i].shader_hash >> 32);
      entry[RT_ENTRY_NORMAL_MAP / 4] = draws_[i].normal_map;
      entry[RT_ENTRY_LIGHTMAP / 4] = draws_[i].lightmap;
      entry[14] = entry[15] = 0;
    }
    job->offsets->Unmap(0, nullptr);
  }
  D3D12_RAYTRACING_INSTANCE_DESC* instance = nullptr;
  ok = ok && SUCCEEDED(job->instances->Map(0, nullptr, reinterpret_cast<void**>(&instance)));
  if (ok) {
    *instance = {};
    for (int r = 0; r < 3; ++r) {
      for (int c = 0; c < 3; ++c) instance->Transform[r][c] = a_inv[c][r];
      instance->Transform[r][3] = -(b[0] * a_inv[0][r] + b[1] * a_inv[1][r] + b[2] * a_inv[2][r]);
    }
    instance->InstanceMask = 0xFF;
    instance->Flags = D3D12_RAYTRACING_INSTANCE_FLAG_TRIANGLE_CULL_DISABLE;
    instance->AccelerationStructure = job->blas->GetGPUVirtualAddress();
    job->instances->Unmap(0, nullptr);
  }
  if (!ok) {
    job->geometries.clear();
  }
  commands.D3DCallback(&RtAccel::RecordJob, job.get());
  resume_pending_ = true;
  if (ok) {
    tlas_address_ = job->tlas->GetGPUVirtualAddress();
    geometry_offsets_address_ = job->offsets->GetGPUVirtualAddress();
    fresh_from_ = draws_.size();
  }
  jobs_.push_back(std::move(job));
  if (!ok) {
    FinishFrame(commands);  // nothing will read it
  }
  return ok;
}

void RtAccel::FinishFrame(DeferredCommandList& commands) {
  if (resume_pending_) {
    commands.D3DCallback(&RtAccel::RecordResume, this);
    resume_pending_ = false;
  }
}

void RtAccel::EndFrame(DeferredCommandList& commands, uint64_t current_submission) {
  FinishFrame(commands);
  if (!draws_.empty()) {
    std::unique_ptr<Job> job = TakeJob(current_submission);
    commands.D3DCallback(&RtAccel::RecordClear, job.get());
    jobs_.push_back(std::move(job));
  }
  draws_.clear();
  used_bytes_ = 0;
  fresh_from_ = 0;
}

void RtAccel::RecordResume(ID3D12GraphicsCommandList* command_list, void* context) {
  RtAccel& accel = *static_cast<RtAccel*>(context);
  auto barrier = Transition(accel.stream_out_.Get(), D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE,
                            D3D12_RESOURCE_STATE_STREAM_OUT);
  command_list->ResourceBarrier(1, &barrier);
}

void RtAccel::RecordJob(ID3D12GraphicsCommandList* command_list, void* context) {
  const Job& job = *static_cast<const Job*>(context);
  RtAccel& accel = *job.accel;
  ID3D12Resource* stream_out = accel.stream_out_.Get();
  // shortcut: assumes the stream output buffer is still in STREAM_OUT, so the scene's draws and
  // this build are in one ExecuteCommandLists (buffers decay to COMMON between them otherwise);
  // upgrade by tracking the state if the debug layer reports otherwise.
  auto barrier = Transition(stream_out, D3D12_RESOURCE_STATE_STREAM_OUT,
                            D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE);
  command_list->ResourceBarrier(1, &barrier);
  if (!job.geometries.empty()) {
    Microsoft::WRL::ComPtr<ID3D12GraphicsCommandList4> list4;
    if (SUCCEEDED(command_list->QueryInterface(IID_PPV_ARGS(&list4)))) {
      D3D12_BUILD_RAYTRACING_ACCELERATION_STRUCTURE_DESC blas = {};
      blas.Inputs.Type = D3D12_RAYTRACING_ACCELERATION_STRUCTURE_TYPE_BOTTOM_LEVEL;
      blas.Inputs.Flags = D3D12_RAYTRACING_ACCELERATION_STRUCTURE_BUILD_FLAG_PREFER_FAST_BUILD;
      blas.Inputs.NumDescs = uint32_t(job.geometries.size());
      blas.Inputs.DescsLayout = D3D12_ELEMENTS_LAYOUT_ARRAY;
      blas.Inputs.pGeometryDescs = job.geometries.data();
      blas.DestAccelerationStructureData = job.blas->GetGPUVirtualAddress();
      blas.ScratchAccelerationStructureData = job.blas_scratch->GetGPUVirtualAddress();
      list4->BuildRaytracingAccelerationStructure(&blas, 0, nullptr);
      auto blas_done = Uav(job.blas.Get());
      list4->ResourceBarrier(1, &blas_done);
      D3D12_BUILD_RAYTRACING_ACCELERATION_STRUCTURE_DESC tlas = {};
      tlas.Inputs.Type = D3D12_RAYTRACING_ACCELERATION_STRUCTURE_TYPE_TOP_LEVEL;
      tlas.Inputs.Flags = D3D12_RAYTRACING_ACCELERATION_STRUCTURE_BUILD_FLAG_PREFER_FAST_TRACE;
      tlas.Inputs.NumDescs = 1;
      tlas.Inputs.DescsLayout = D3D12_ELEMENTS_LAYOUT_ARRAY;
      tlas.Inputs.InstanceDescs = job.instances->GetGPUVirtualAddress();
      tlas.DestAccelerationStructureData = job.tlas->GetGPUVirtualAddress();
      tlas.ScratchAccelerationStructureData = job.tlas_scratch->GetGPUVirtualAddress();
      list4->BuildRaytracingAccelerationStructure(&tlas, 0, nullptr);
      auto tlas_done = Uav(job.tlas.Get());
      list4->ResourceBarrier(1, &tlas_done);
    }
  }
}

void RtAccel::RecordClear(ID3D12GraphicsCommandList* command_list, void* context) {
  const Job& job = *static_cast<const Job*>(context);
  RtAccel& accel = *job.accel;
  ID3D12Resource* stream_out = accel.stream_out_.Get();
  // Ready for the next frame: the used vertices and counters back to zero, then STREAM_OUT.
  // (EndFrame gave it back to STREAM_OUT first.)
  auto barrier = Transition(stream_out, D3D12_RESOURCE_STATE_STREAM_OUT,
                            D3D12_RESOURCE_STATE_COPY_DEST);
  command_list->ResourceBarrier(1, &barrier);
  command_list->CopyBufferRegion(stream_out, 0, accel.zeros_.Get(), 0, job.used_bytes);
  command_list->CopyBufferRegion(stream_out, kStreamOutBytes, accel.zeros_.Get(), kStreamOutBytes,
                                 uint64_t(job.draw_count) * 8);
  barrier = Transition(stream_out, D3D12_RESOURCE_STATE_COPY_DEST,
                       D3D12_RESOURCE_STATE_STREAM_OUT);
  command_list->ResourceBarrier(1, &barrier);
}

}  // namespace rex::graphics::d3d12
