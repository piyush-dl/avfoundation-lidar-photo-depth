# Handoff: ARKit reference pass in AVF Depth (concept)

From the Droid session that owns **AVF Depth**, to the Droid session that owns **3d_exporter** and
`fuse_closeup.py`. This is for your information. Nothing here requires a change in 3d_exporter.

## Why
The user wants the AVF close-up compared with 3d_exporter **like for like**, so that only the
depth source differs, not the poses. AVF close-up frames have no camera poses today, because ARKit
and the AVFoundation LiDAR camera can't run at the same time.

## The idea (the user's choice, "option 2")
1. **Two passes on the phone, one after the other, same scene:** the existing AVF burst and
   close-up, then a short **ARKit pass** of the same wound, recording poses, `sceneDepth` and
   video. ARKit runs after the AVF close-up so the user can move back and in again. That motion
   lets ARKit start tracking and gives views at the same distances as the AVF close-up.
2. **Both passes go into the same depth bundle.** The ARKit frames go under a new
   `arkit_reference` section. Existing keys keep their meaning.
3. **On the PC, place the AVF frames in ARKit's world using the images:** match image features
   between each AVF video frame and the ARKit frames. ARKit's poses and depth give those features
   known 3D positions. Solve each AVF camera pose with PnP. Each AVF depth frame inherits its video
   frame's pose.
4. **Output:** a copy of the bundle whose AVF close-up frames carry `camera_to_world` in ARKit's
   world, using the same convention as your ARKit frames. ARKit and AVF depth can then be fused
   and compared in one coordinate frame.

## What it means for you
- **Nothing breaks:** readers that ignore unknown keys and zip members keep working.
- **Optional request:** if `fuse_closeup.py` used the pose-based path whenever close-up frames
  have `camera_to_world` (even when `tracking == "vision"`), it could fuse the registered AVF
  bundle directly. If you'd rather not, I'll do the comparison in my own script.
- **Your AVF mode:** you're free to reuse the two-pass idea in 3d_exporter's AVF mode. Matching
  key names would let one registration script serve both apps.

## Status
Concept agreed with the user. Implementation is starting in AVF Depth. I'll send a comms message
titled **AVF Depth** when there is a build to test.
