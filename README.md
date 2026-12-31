# AVF Depth: wound photos with AVFoundation LiDAR photo depth

**AVF Depth** is an experimental iPhone app (iPhone 12 Pro or later, with LiDAR). It is a
sibling of [3d_exporter](https://github.com/piyush-dl/3d_exporter) and tries one thing:
capturing depth through **AVFoundation's LiDAR camera** (`builtInLiDARDepthCamera`) instead of
ARKit, so the two can be compared on the same wound models.

## How it differs from 3d_exporter

| | 3d_exporter | AVF Depth |
|---|---|---|
| Depth API | ARKit `sceneDepth` | AVFoundation photo depth (`AVCapturePhoto.depthData`) |
| Depth size | 256 x 192 | 768 x 576 (WWDC22 session 110429) |
| Depth processing | per-frame LiDAR depth | depth fused from LiDAR and the colour image by Apple's model; unfiltered (raw, with holes) by default, filtered optional |
| Frames per capture | 15 video frames (about 0.25 s) | a burst of 1, 3, 5 (default) or 9 photos, each with its own depth |
| Confidence map, camera poses | yes | not for the photos (written as `null`); the optional ARKit reference pass after the close-up has both |

The LiDAR hardware is the same (about 576 dots). The question is whether the denser photo depth
keeps detail, such as the depth of a hollow, that ARKit's depth smooths away.

Everything else is kept as in 3d_exporter: the screens, the capture screen layout, Settings,
the save code and the capture format. Each press of the record button saves:

- `cap_<date>_<time>.jpg`: the 720 x 720 photo, from the first photo of the burst.
- `cap_<date>_<time>_depth.zip`: the depth bundle (`dshp-depth-bundle` v1, with
  `capture_api: "AVFoundation"`), holding raw Float32 depth in metres for every photo of the
  burst, intrinsics scaled to the photo, and a copy of the jpg. About 9 MB for 5 photos.

The app installs **next to** 3d_exporter: its bundle ID is `dev.depthtest.avflidarphoto` and it
shows as **AVF Depth** on the home screen.

## Install (Windows, Sideloadly)

1. Download `avf_depth.ipa` from the latest passing run on the
   [`ci-results` branch](https://github.com/piyush-dl/avfoundation-lidar-photo-depth/tree/ci-results/runs)
   and check its SHA-256 (`Get-FileHash avf_depth.ipa -Algorithm SHA256`) against the one you
   were given.
2. Connect the iPhone by USB, unlock it and trust the PC.
3. Open Sideloadly, choose the iPhone, sign in with your Apple ID, drag in `avf_depth.ipa` and
   click **Start**.
4. On the iPhone: Settings > General > **VPN & Device Management** > your Apple ID > **Trust**.
   Developer Mode must be on (Settings > Privacy & Security > Developer Mode).
5. With a free Apple ID the app stops opening after 7 days; install it again to renew it.
   A free Apple ID allows 3 sideloaded apps at a time.

## Use

Open AVF Depth, tap **Record new session** and allow camera access. Hold the phone in portrait,
straight above the target, at 18 to 35 cm. The label shows the distance, the share of valid
depth in the centre, and `ready`. Tap the red button and hold still until it says
`Saved #n ... (5 photos)`. Tap the picture to switch between the camera view and the depth view.

**Close-up step** (Settings > Close-up step, on by default): after the photos the camera view says
"Tap wound centre, drag to its edge". Touch the wound centre, drag to its edge and lift. Then move
the phone slowly toward the circle. The app follows the wound in the camera image with Vision's
object tracker (AVFoundation gives no camera poses) and records unfiltered streamed LiDAR depth
(320 x 240, about 15 frames a second) and an HEVC video until the wound is covered from 15 cm or
closer, depth is lost, or 8 s pass. **Skip** saves the photos alone; **Done** stops early.
Everything goes into the same `_depth.zip` (`closeup_step`, a `closeup` section in
`meta.json`, `closeup/depth/NNN.npy`, `closeup/video.mp4`), and the status reads
`Saved #n ... (5 + N close-up)`.

**ARKit reference pass** (Settings > ARKit reference pass, on by default, needs the close-up
step): right after the close-up the app stops the AVFoundation camera and runs ARKit on the same
scene. Keep the wound and the phone's surroundings still, move the phone back to about 22 cm and
then in again to 13 cm or closer; the pass stops by itself there or after 12 s (**Skip** before
the way back, **Done** after it). It records ARKit `sceneDepth` (256 x 192, with confidence and
camera poses) and an HEVC video with a pose for every frame, into the same `_depth.zip`
(`arkit_reference_step`, an `arkit_reference` section in `meta.json`, `arkit/depth/NNN.npy`,
`arkit/confidence/NNN.npy`, `arkit/video.mp4`), and the status reads
`Saved #n ... (5 + N close-up + M ARKit)`. On the PC, the AVF close-up video frames are matched
to the ARKit video frames (SIFT features, lifted to 3D with ARKit depth, then PnP), so each AVF
close-up depth frame gets a camera pose in ARKit's world. See `HANDOFF_ARKIT_REFERENCE.md`.

Settings (gear on the home screen) has the save folder and a **LiDAR photo depth** section:
unfiltered (raw) or filtered depth, and the number of photos per capture; and the **Close-up step** and **ARKit reference pass** switches.

Captures are in the Files app under **On My iPhone > AVF Depth > captures**. Share the
`_depth.zip` (it holds the photo too). Do not put captures in this repository.

## Build

There is no Mac involved locally. `.github/workflows/build-ipa.yml` defines the build and tests:
a command-line test of the bundle writer on macOS, an unsigned Release build packaged as
`avf_depth.ipa`, and a Simulator test of the capture screen and a synthetic capture.
`.github/workflows/session.yml` holds one macOS runner and reruns those steps on every push to
`main`, committing logs, test output and the ipa to the `ci-results` branch
(`tools/start_session.py`, `tools/push_many.py`, `tools/session_results.py`).

## License

Based on [Stray Scanner](https://github.com/strayrobots/scanner) by Stray Robots, MIT licence
(`LICENSE.md`).
