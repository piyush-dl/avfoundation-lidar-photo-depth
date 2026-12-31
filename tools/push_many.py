"""Push several files from the local clone to the fork's main branch as one commit (git data API).

usage: push_many.py "<message>" <path> [<path> ...]
"""
import base64, json, subprocess, sys
GH = r"C:\Users\pdutt\AppData\Local\Microsoft\WinGet\Packages\GitHub.cli_Microsoft.Winget.Source_8wekyb3d8bbwe\bin\gh.exe"
BASE = r"C:/Users/pdutt/OneDrive - medline.com/Projects/avfoundation-lidar-photo-depth/"
REPO = "piyush-dl/avfoundation-lidar-photo-depth"
TRAILER = "\n\nCo-authored-by: factory-droid[bot] <138933559+factory-droid[bot]@users.noreply.github.com>"

def api(method, path, body=None):
    r = subprocess.run([GH, "api", "-X", method, f"repos/{REPO}/{path}"] + (["--input", "-"] if body is not None else []),
                       input=json.dumps(body) if body is not None else None, capture_output=True, text=True, encoding="utf-8")
    if r.returncode:
        sys.exit(f"{method} {path} failed: {r.stderr.strip()[-500:]}")
    return json.loads(r.stdout)

message, paths = sys.argv[1], sys.argv[2:]
head = api("GET", "git/ref/heads/main")["object"]["sha"]
base_tree = api("GET", f"git/commits/{head}")["tree"]["sha"]
entries = []
for p in paths:
    data = open(BASE + p, "rb").read().replace(b"\r\n", b"\n")
    blob = api("POST", "git/blobs", {"content": base64.b64encode(data).decode(), "encoding": "base64"})["sha"]
    entries.append({"path": p, "mode": "100644", "type": "blob", "sha": blob})
tree = api("POST", "git/trees", {"base_tree": base_tree, "tree": entries})["sha"]
commit = api("POST", "git/commits", {"message": message + TRAILER, "tree": tree, "parents": [head]})["sha"]
api("PATCH", "git/refs/heads/main", {"sha": commit})
print(commit)
