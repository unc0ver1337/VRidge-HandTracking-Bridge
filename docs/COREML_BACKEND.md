# MediaPipe Core ML hand tracking

The iOS client uses the stock fp16 MediaPipe palm detector and hand landmark
model from the pinned fasthands port. The landmark model returns handedness,
image coordinates and world landmarks. Valid tracking regions carry forward to
the next frame. Detection fills free slots for up to two hands. Capture uses
unmirrored sensor orientation, and inference drops incoming frames while busy.

The iOS client sends image landmarks and world joints from the same source
frame. The landmark model supplies hand presence for the whole crop. Accepted
hands use a validity value of 1 in the wire confidence field. Windows also
accepts earlier MPBR/v3 clients with per-joint confidence and separate finger
timestamps.

Windows estimates the controller pose with OpenCV IPPE and a planar template
for the wrist and four MCP joints. The configured MCP breadth sets the scale.
Valid solutions require positive depth and at most 12 px reprojection error by
default. Temporal continuity resolves near ties. The bridge may hold a recent
orientation for edge-on observations. Camera intrinsics are adjusted to match
the center crop, with an FOV-based estimate when the attachment is unavailable.

The finger solver uses world landmarks in their own palm basis. GlassVR uses
the resulting curls and splays to animate the SteamVR skeleton. The bridge
samples the HMD at capture time and applies the saved grip correction when
mapping the pose to SteamVR space.

Core ML is configured for CPU and Neural Engine on iOS. Actual throughput and
hardware placement depend on the device and runtime. See [validation](VALIDATION.md)
and [the packet format](PROTOCOL.md).
