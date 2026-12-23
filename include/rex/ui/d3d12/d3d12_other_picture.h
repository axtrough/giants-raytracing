/**
 * @file        rex/ui/d3d12/d3d12_other_picture.h
 * @brief       A picture to show in place of the guest's, from another renderer in this process
 */
#pragma once

#include <functional>

#include <rex/ui/d3d12/d3d12_api.h>

namespace rex::ui::d3d12 {

// The picture from now on, or null for the guest's own. It must be complete: nothing waits for the
// GPU. In the presenter's format (D3D12Presenter::kGuestOutputFormat; D3D12HdrOutput::kFormat if Hdr()
// from d3d12_hdr.h), with simultaneous access, on the same adapter. It is shown in its own size, not the guest's,
// and at once: at the guest's next swap, pictures made evenly came to the screen 3 to 17 ms apart.
// between: one to show first, for half the time until the next one; the picture itself follows then.
void SetOtherPicture(ID3D12Resource* picture, ID3D12Resource* between = nullptr);

// For the command processor: the picture, if there is one of this device. between is given once.
Microsoft::WRL::ComPtr<ID3D12Resource> TakeOtherPicture(ID3D12Device* device,
                                                        Microsoft::WRL::ComPtr<ID3D12Resource>* between = nullptr);

// Called after each SetOtherPicture, on its thread. None once this has returned for another, or for nullptr.
void WhenOtherPictureSet(std::function<void()> tell);

// Called right before each such picture is shown, on the thread that does; between: one of those. Set it once.
void BeforeOtherPictureShown(std::function<void(bool between)> tell);
void OtherPictureIsShown(bool between);  // for the command processor

}  // namespace rex::ui::d3d12
