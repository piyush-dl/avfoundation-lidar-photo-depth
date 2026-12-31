import base64, json, subprocess
GH = r"C:\Users\pdutt\AppData\Local\Microsoft\WinGet\Packages\GitHub.cli_Microsoft.Winget.Source_8wekyb3d8bbwe\bin\gh.exe"
r = subprocess.run([GH, "api", "repos/piyush-dl/avfoundation-lidar-photo-depth/contents/session.json?ref=ci-results"], capture_output=True, text=True, encoding="utf-8")
try:
    s = json.loads(base64.b64decode(json.loads(r.stdout)["content"]))
    print({k: s.get(k) for k in ("state", "runs", "sha", "ok", "seconds", "runner", "updated")})
    for st in s.get("steps") or []: print(" ", st)
except Exception as e:
    print("no session.json", r.stdout[:200], r.stderr[:200])
