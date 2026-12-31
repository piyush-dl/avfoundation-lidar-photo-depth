import base64, json, subprocess, sys, time
GH = r"C:\Users\pdutt\AppData\Local\Microsoft\WinGet\Packages\GitHub.cli_Microsoft.Winget.Source_8wekyb3d8bbwe\bin\gh.exe"
BASE = r"C:/Users/pdutt/OneDrive - medline.com/Projects/avfoundation-lidar-photo-depth/"
REPO = "piyush-dl/avfoundation-lidar-photo-depth"
TRAILER = "\n\nCo-authored-by: factory-droid[bot] <138933559+factory-droid[bot]@users.noreply.github.com>"
path, msg = sys.argv[1], sys.argv[2]
data = open(BASE + path, "rb").read().replace(b"\r\n", b"\n")
r = subprocess.run([GH, "api", f"repos/{REPO}/contents/{path}", "--jq", ".sha"], capture_output=True, text=True)
sha = r.stdout.strip() if r.returncode == 0 else None
body = {"message": msg + TRAILER, "content": base64.b64encode(data).decode(), "branch": "main"}
if sha: body["sha"] = sha
r = subprocess.run([GH, "api", "-X", "PUT", f"repos/{REPO}/contents/{path}", "--input", "-", "--jq", ".commit.sha"],
                   input=json.dumps(body), capture_output=True, text=True)
print(path, "->", r.returncode, r.stdout.strip(), r.stderr.strip()[-400:])
sys.exit(r.returncode)
