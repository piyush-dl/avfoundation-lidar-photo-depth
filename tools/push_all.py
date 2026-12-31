"""Push every file of this folder (except local-only ones) to main as one commit, via push_many.py."""
import os, subprocess, sys
BASE = r"C:/Users/pdutt/OneDrive - medline.com/Projects/avfoundation-lidar-photo-depth/"
SKIP_DIRS = {".git", "__pycache__", "ipa", "build"}
SKIP_FILES = {"HANDOFF.md"}
paths = []
for root, dirs, files in os.walk(BASE):
    dirs[:] = [d for d in dirs if d not in SKIP_DIRS]
    for f in files:
        rel = os.path.relpath(os.path.join(root, f), BASE).replace(os.sep, "/")
        if rel not in SKIP_FILES:
            paths.append(rel)
print(len(paths), "files", file=sys.stderr)
sys.exit(subprocess.run([sys.executable, os.path.join(BASE, "tools/push_many.py"), sys.argv[1]] + sorted(paths)).returncode)
