/**
 * @file        ui/d3d12/d3d12_other_picture.cpp
 * @brief       A picture to show in place of the guest's, from another renderer in this process
 */
#include <rex/ui/d3d12/d3d12_other_picture.h>

#include <mutex>

namespace rex::ui::d3d12 {
namespace {
std::mutex mutex;
Microsoft::WRL::ComPtr<ID3D12Resource> current;
}  // namespace

void SetOtherPicture(ID3D12Resource* picture) {
  std::lock_guard lock(mutex);
  current = picture;
}

Microsoft::WRL::ComPtr<ID3D12Resource> TakeOtherPicture(ID3D12Device* device) {
  std::lock_guard lock(mutex);
  if (!current) return nullptr;
  // Direct3D 12 has one device for an adapter in a process.
  Microsoft::WRL::ComPtr<ID3D12Device> own;
  if (FAILED(current->GetDevice(IID_PPV_ARGS(&own))) || own.Get() != device) return nullptr;
  return current;
}

}  // namespace rex::ui::d3d12
