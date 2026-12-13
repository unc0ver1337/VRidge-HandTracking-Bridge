# Validation

The Windows suite covers palm pose recovery, finger articulation and timestamp
expiry, protocol compatibility, centering, input and driver lifecycle. The macOS
workflow compiles the iOS library and compares the native Core ML tracker with
the pinned reference on original, mirrored and two-hand images. Those benchmarks
use macOS CPU inference.

To validate an iPhone build, install the updated IPA and launch the Windows
bridge. Verify camera opt-in, one- and two-hand tracking, Back+Start centering,
palm rotation, finger curls and recovery after brief occlusion. Record tracking
FPS, capture-to-output latency and packet loss with SteamVR active. Device
performance for the current build remains unverified.
