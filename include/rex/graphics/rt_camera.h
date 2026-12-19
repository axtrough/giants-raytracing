#pragma once

// The scene camera for ray traced effects, handed from the game side (a hook) to the renderer.
// Header only, so a game build needs no renderer headers. Units and axes are those of the
// acceleration structures' space.

#include <mutex>

namespace rex::graphics {

struct RtCamera {
  float position[3];
  float right[3];    // unit
  float up[3];       // unit
  float forward[3];  // unit, where the camera looks
  float fov_y_radians;
};

namespace detail {
struct RtCameraSlot {
  std::mutex mutex;
  RtCamera camera;
  bool valid = false;
};
inline RtCameraSlot& CameraSlot() {
  static RtCameraSlot slot;
  return slot;
}
}  // namespace detail

// shortcut: the camera stays the last one set when the game stops setting it (menus, movies).
inline void SetRtCamera(const RtCamera& camera) {
  auto& slot = detail::CameraSlot();
  std::lock_guard lock(slot.mutex);
  slot.camera = camera;
  slot.valid = true;
}

inline bool GetRtCamera(RtCamera& out) {
  auto& slot = detail::CameraSlot();
  std::lock_guard lock(slot.mutex);
  if (slot.valid) out = slot.camera;
  return slot.valid;
}

}  // namespace rex::graphics
