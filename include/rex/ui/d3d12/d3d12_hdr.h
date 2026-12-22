/**
 * @file        rex/ui/d3d12/d3d12_hdr.h
 * @brief       Brighter than white: the way to an HDR screen
 */
#pragma once

#include <dxgi1_6.h>

#include <rex/ui/d3d12/d3d12_api.h>

namespace rex::ui::d3d12 {

class D3D12Provider;

// With HDR everything is painted into a float picture, colours as they are shown, where values above 1 are brighter
// than white, and that goes to the screen in the end. The setting may change at any time: Hdr() is what the window is
// made for now. The presenter follows with SwitchHdr() while nothing paints.
bool Hdr();
bool HdrWanted();
void SwitchHdr();

// For a calibration. In nits; brightest is 0 while HDR is off in Windows.
struct HdrScreen {
  float brightest, windows_white;
};
HdrScreen GetHdrScreen();
void ShowHdrPeakTest(bool on);  // a square in the upper middle, see hdr_output.hlsl

class D3D12HdrOutput {
 public:
  static constexpr DXGI_FORMAT kFormat = DXGI_FORMAT_R16G16B16A16_FLOAT;

  // For a new swap chain, of kFormat, or a new size. The GPU must be done with the one before.
  bool Connect(const D3D12Provider& provider, IDXGISwapChain3* swap_chain, UINT width, UINT height);
  ID3D12Resource* picture() const { return picture_.Get(); }  // in the common state between frames
  D3D12_CPU_DESCRIPTOR_HANDLE target() const { return targets_->GetCPUDescriptorHandleForHeapStart(); }
  // From the picture, a render target now and common after it, into the swap chain's present buffer, a render
  // target after it.
  void Show(ID3D12GraphicsCommandList* list, ID3D12Resource* buffer, D3D12_CPU_DESCRIPTOR_HANDLE buffer_target);

 private:
  void FindScreen();

  Microsoft::WRL::ComPtr<ID3D12RootSignature> root_signature_;
  Microsoft::WRL::ComPtr<ID3D12PipelineState> pipeline_;
  Microsoft::WRL::ComPtr<ID3D12DescriptorHeap> targets_, views_;
  Microsoft::WRL::ComPtr<ID3D12Resource> picture_;
  UINT width_ = 0, height_ = 0;
  HWND window_ = nullptr;
  HMONITOR monitor_ = nullptr;
  Microsoft::WRL::ComPtr<IDXGIFactory1> factory_;  // tells when the screens have changed
};

}  // namespace rex::ui::d3d12
