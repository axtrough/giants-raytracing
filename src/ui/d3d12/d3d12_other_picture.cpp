/**
 * @file        ui/d3d12/d3d12_other_picture.cpp
 * @brief       A picture to show in place of the guest's, from another renderer in this process
 */
#include <rex/ui/d3d12/d3d12_other_picture.h>

#include <mutex>

namespace rex::ui::d3d12 {
namespace {
std::mutex mutex;
Microsoft::WRL::ComPtr<ID3D12Resource> current, current_between;
std::mutex tell_mutex;
std::function<void()> tell_set;
std::function<void(bool)> tell_shown;
}  // namespace

void SetOtherPicture(ID3D12Resource* picture, ID3D12Resource* between) {
  {
    std::lock_guard lock(mutex);
    current = picture;
    current_between = between;
  }
  std::lock_guard lock(tell_mutex);
  if (tell_set) tell_set();
}

void WhenOtherPictureSet(std::function<void()> tell) {
  std::lock_guard lock(tell_mutex);
  tell_set = std::move(tell);
}

void BeforeOtherPictureShown(std::function<void(bool between)> tell) {
  std::lock_guard lock(tell_mutex);
  tell_shown = std::move(tell);
}

void OtherPictureIsShown(bool between) {
  std::lock_guard lock(tell_mutex);
  if (tell_shown) tell_shown(between);
}

Microsoft::WRL::ComPtr<ID3D12Resource> TakeOtherPicture(ID3D12Device* device,
                                                        Microsoft::WRL::ComPtr<ID3D12Resource>* between) {
  std::lock_guard lock(mutex);
  if (!current) return nullptr;
  // Direct3D 12 has one device for an adapter in a process.
  Microsoft::WRL::ComPtr<ID3D12Device> own;
  if (FAILED(current->GetDevice(IID_PPV_ARGS(&own))) || own.Get() != device) return nullptr;
  if (between) {
    *between = nullptr;
    between->Swap(current_between);
  }
  return current;
}

}  // namespace rex::ui::d3d12
