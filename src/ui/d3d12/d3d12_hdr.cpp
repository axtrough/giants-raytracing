/**
 * @file        ui/d3d12/d3d12_hdr.cpp
 * @brief       Brighter than white: the way to an HDR screen
 */
#include <rex/ui/d3d12/d3d12_hdr.h>

#include <algorithm>
#include <iterator>

#include <rex/cvar.h>
#include <rex/logging.h>
#include <rex/ui/d3d12/d3d12_provider.h>
#include <rex/ui/d3d12/d3d12_util.h>

REXCVAR_DEFINE_BOOL(hdr, false, "UI/D3D12", "HDR, if it is on in Windows: what is brighter than white is shown brighter")
    .lifecycle(rex::cvar::Lifecycle::kRequiresRestart);
REXCVAR_DEFINE_INT32(hdr_white, 200, "UI/D3D12", "With HDR: how bright white is, in nits")
    .range(80, 500)
    .lifecycle(rex::cvar::Lifecycle::kHotReload);
REXCVAR_DEFINE_INT32(hdr_peak, 0, "UI/D3D12", "With HDR: the brightest the screen can show, in nits; 0: what it says itself")
    .range(0, 10000)
    .lifecycle(rex::cvar::Lifecycle::kHotReload);

namespace rex::ui::d3d12 {
namespace {
// From src/ui/shaders/hdr_output.hlsl: fxc /T vs_5_1 /E corner /Vn hdr_output_vs, fxc /T ps_5_1 /E light /Vn hdr_output_ps
#include "ui/shaders/bytecode/d3d12_5_1/hdr_output_ps.h"
#include "ui/shaders/bytecode/d3d12_5_1/hdr_output_vs.h"

D3D12_RESOURCE_BARRIER Change(ID3D12Resource* resource, D3D12_RESOURCE_STATES before, D3D12_RESOURCE_STATES after) {
  D3D12_RESOURCE_BARRIER barrier = {};
  barrier.Transition = {resource, D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES, before, after};
  return barrier;
}
}  // namespace

bool Hdr() {
  static const bool on = REXCVAR_GET(hdr);
  return on;
}

bool D3D12HdrOutput::Connect(const D3D12Provider& provider, IDXGISwapChain3* swap_chain, UINT width, UINT height) {
  ID3D12Device* device = provider.GetDevice();
  auto failed = [](const char* what) {
    REXLOG_ERROR("D3D12HdrOutput: no {}", what);
    return false;
  };
  if (!pipeline_) {
    D3D12_DESCRIPTOR_RANGE range = {D3D12_DESCRIPTOR_RANGE_TYPE_SRV, 1};
    D3D12_ROOT_PARAMETER parameters[2] = {};
    parameters[0].ParameterType = D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE;
    parameters[0].DescriptorTable = {1, &range};
    parameters[1].ParameterType = D3D12_ROOT_PARAMETER_TYPE_32BIT_CONSTANTS;
    parameters[1].Constants = {0, 0, 6};
    const D3D12_ROOT_SIGNATURE_DESC root = {2, parameters};
    root_signature_.Attach(util::CreateRootSignature(provider, root));
    if (!root_signature_) return failed("root signature");
    D3D12_DESCRIPTOR_HEAP_DESC heap = {D3D12_DESCRIPTOR_HEAP_TYPE_RTV, 1};
    if (FAILED(device->CreateDescriptorHeap(&heap, IID_PPV_ARGS(&targets_)))) return failed("descriptors");
    heap = {D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV, 1, D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE};
    if (FAILED(device->CreateDescriptorHeap(&heap, IID_PPV_ARGS(&views_)))) return failed("descriptors");
    D3D12_GRAPHICS_PIPELINE_STATE_DESC desc = {};
    desc.pRootSignature = root_signature_.Get();
    desc.VS = {hdr_output_vs, sizeof(hdr_output_vs)};
    desc.PS = {hdr_output_ps, sizeof(hdr_output_ps)};
    desc.BlendState.RenderTarget[0].RenderTargetWriteMask = D3D12_COLOR_WRITE_ENABLE_ALL;
    desc.SampleMask = UINT_MAX;
    desc.RasterizerState = {D3D12_FILL_MODE_SOLID, D3D12_CULL_MODE_NONE};
    desc.PrimitiveTopologyType = D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE;
    desc.NumRenderTargets = 1;
    desc.RTVFormats[0] = kFormat;
    desc.SampleDesc.Count = 1;
    if (FAILED(device->CreateGraphicsPipelineState(&desc, IID_PPV_ARGS(&pipeline_)))) return failed("pipeline");
  }
  // Linear, 1 is 80 nits: Windows takes it to the screen, whatever that is.
  if (FAILED(swap_chain->SetColorSpace1(DXGI_COLOR_SPACE_RGB_FULL_G10_NONE_P709)) ||
      FAILED(swap_chain->GetHwnd(&window_))) {
    return failed("linear colours");
  }
  if (picture_ && width == width_ && height == height_) return true;
  const D3D12_HEAP_PROPERTIES heap = {D3D12_HEAP_TYPE_DEFAULT};
  D3D12_RESOURCE_DESC desc = {};
  desc.Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D;
  desc.Width = width_ = width;
  desc.Height = height_ = height;
  desc.DepthOrArraySize = desc.MipLevels = 1;
  desc.Format = kFormat;
  desc.SampleDesc.Count = 1;
  desc.Flags = D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET;
  if (FAILED(device->CreateCommittedResource(&heap, D3D12_HEAP_FLAG_NONE, &desc, D3D12_RESOURCE_STATE_COMMON, nullptr,
                                             IID_PPV_ARGS(picture_.ReleaseAndGetAddressOf())))) {
    return failed("picture");
  }
  device->CreateRenderTargetView(picture_.Get(), nullptr, target());
  device->CreateShaderResourceView(picture_.Get(), nullptr, views_->GetCPUDescriptorHandleForHeapStart());
  return true;
}

void D3D12HdrOutput::FindScreen() {
  const HMONITOR monitor = MonitorFromWindow(window_, MONITOR_DEFAULTTONEAREST);
  if (factory_ && factory_->IsCurrent() && monitor == monitor_) return;
  monitor_ = monitor;
  brightest_ = 0;
  // Only a new factory knows of the change.
  const auto create = reinterpret_cast<decltype(&CreateDXGIFactory1)>(
      GetProcAddress(GetModuleHandleW(L"dxgi.dll"), "CreateDXGIFactory1"));
  if (!create || FAILED(create(IID_PPV_ARGS(factory_.ReleaseAndGetAddressOf())))) return;
  Microsoft::WRL::ComPtr<IDXGIAdapter1> adapter;
  for (UINT i = 0; factory_->EnumAdapters1(i, adapter.ReleaseAndGetAddressOf()) == S_OK; ++i) {
    Microsoft::WRL::ComPtr<IDXGIOutput> output;
    for (UINT k = 0; adapter->EnumOutputs(k, output.ReleaseAndGetAddressOf()) == S_OK; ++k) {
      Microsoft::WRL::ComPtr<IDXGIOutput6> screen;
      DXGI_OUTPUT_DESC1 desc;
      if (FAILED(output.As(&screen)) || FAILED(screen->GetDesc1(&desc)) || desc.Monitor != monitor) continue;
      if (desc.ColorSpace == DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020) brightest_ = std::max(desc.MaxLuminance, 80.0f);
      REXLOG_INFO("D3D12HdrOutput: the screen shows {}, {} bits, up to {:.0f} nits",
                  brightest_ ? "HDR" : "no HDR (off in Windows?)", desc.BitsPerColor, desc.MaxLuminance);
    }
  }
}

void D3D12HdrOutput::Show(ID3D12GraphicsCommandList* list, ID3D12Resource* buffer,
                          D3D12_CPU_DESCRIPTOR_HANDLE buffer_target) {
  FindScreen();
  const float white = float(REXCVAR_GET(hdr_white)), set_peak = float(REXCVAR_GET(hdr_peak));
  const float peak = set_peak ? set_peak : brightest_;
  if (white != set_white_ || set_peak != set_peak_) {
    if (set_white_) test_until_ = std::chrono::steady_clock::now() + std::chrono::seconds(10);
    set_white_ = white;
    set_peak_ = set_peak;
  }
  const bool test = std::chrono::steady_clock::now() < test_until_;
  const float screen[6] = {white / 80, brightest_ ? std::max(peak / white, 1.001f) : 1, test ? peak / 80 : 0, 0,
                           float(width_), float(height_)};
  const D3D12_RESOURCE_BARRIER before[] = {
      Change(picture_.Get(), D3D12_RESOURCE_STATE_RENDER_TARGET, D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE),
      Change(buffer, D3D12_RESOURCE_STATE_PRESENT, D3D12_RESOURCE_STATE_RENDER_TARGET)};
  list->ResourceBarrier(UINT(std::size(before)), before);
  const D3D12_VIEWPORT viewport = {0, 0, float(width_), float(height_), 0, 1};
  const D3D12_RECT all = {0, 0, LONG(width_), LONG(height_)};
  ID3D12DescriptorHeap* heap = views_.Get();
  list->OMSetRenderTargets(1, &buffer_target, TRUE, nullptr);
  list->RSSetViewports(1, &viewport);
  list->RSSetScissorRects(1, &all);
  list->SetDescriptorHeaps(1, &heap);
  list->SetGraphicsRootSignature(root_signature_.Get());
  list->SetPipelineState(pipeline_.Get());
  list->SetGraphicsRootDescriptorTable(0, heap->GetGPUDescriptorHandleForHeapStart());
  list->SetGraphicsRoot32BitConstants(1, 6, screen, 0);
  list->IASetPrimitiveTopology(D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
  list->DrawInstanced(3, 1, 0, 0);
  const D3D12_RESOURCE_BARRIER after =
      Change(picture_.Get(), D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE, D3D12_RESOURCE_STATE_COMMON);
  list->ResourceBarrier(1, &after);
}

}  // namespace rex::ui::d3d12
