# AVF Depth (avfoundation-lidar-photo-depth): working notes for Droid

This folder is the new app **AVF Depth**: 3d_exporter's code with ARKit capture replaced by the
AVFoundation LiDAR camera (photo depth 768 x 576). Its repo is
https://github.com/piyush-dl/avfoundation-lidar-photo-depth (public, `main`), created by the
session that takes over this work.

**Read `HANDOFF.md` in this folder first.** It has the goal, the user's decisions, the design, the
tests, the Mac session runbook and the boundaries.

Key rules:
- Never edit or push `Projects\strayscanner_precise` or the `piyush-dl/3d_exporter` repo
  (another session works there). The only exception is `tools/comms.py`, which deliberately sends
  messages on that fork's `comms` branch (the PC agent's shared channel).
- Before any push, check that `tools/push_many.py` targets `piyush-dl/avfoundation-lidar-photo-depth`.
- The Swift core between `// BEGIN depth-bundle-core` and `// END depth-bundle-core` in
  `StrayScanner/Controllers/RecordSessionViewController.swift` must only use Foundation, simd,
  CoreVideo, ImageIO and CoreGraphics: the workflow compiles it alone on the Mac for CLI tests.
- Use the Mac session workflow (`tools/start_session.py`, `push_many.py`, `session_results.py`),
  not one-off builds.
