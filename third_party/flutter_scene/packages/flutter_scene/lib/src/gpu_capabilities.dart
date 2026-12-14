import 'package:flutter_scene/src/gpu/gpu.dart' as gpu;

/// Capability probes for the active Flutter GPU backend (pet_engine fork).
///
/// These read the live context created by `Scene.initializeStaticResources`
/// (or the first `Scene`), so query them after initialization.
class GpuCapabilities {
  GpuCapabilities._();

  /// Whether the backend can attach a non-zero mip level of a texture as a
  /// render target.
  ///
  /// True on Metal and Vulkan; false on the standalone GLES backend. Used by
  /// pet_engine to tell Impeller Vulkan from Impeller OpenGL ES on Android.
  static bool get supportsRenderToMipLevels =>
      gpu.gpuContext.doesSupportFramebufferRenderMipmap;
}
