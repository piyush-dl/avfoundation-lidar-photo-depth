"""Wait for the Mac session to finish a run of <sha> (or the latest run), then copy its results.

usage: session_results.py <sha-prefix|latest> <dest-dir> [timeout-minutes]
"""
import base64, json, os, shutil, subprocess, sys, time
GH = r"C:\Users\pdutt\AppData\Local\Microsoft\WinGet\Packages\GitHub.cli_Microsoft.Winget.Source_8wekyb3d8bbwe\bin\gh.exe"
REPO = "piyush-dl/avfoundation-lidar-photo-depth"
CLONE = r"C:/Users/pdutt/AppData/Local/Temp/ci-results-avf"
want, dest = sys.argv[1], sys.argv[2]
deadline = time.time() + float(sys.argv[3] if len(sys.argv) > 3 else 60) * 60

def session():
    r = subprocess.run([GH, "api", f"repos/{REPO}/contents/session.json?ref=ci-results"],
                       capture_output=True, text=True, encoding="utf-8")
    try: return json.loads(base64.b64decode(json.loads(r.stdout)["content"]))
    except Exception: return None

last = None
while True:
    s = session()
    if s:
        line = f"{s.get('state')} run {s.get('runs')} {str(s.get('sha'))[:7]} ok={s.get('ok')}"
        if line != last: print(time.strftime("%H:%M:%S"), line, flush=True); last = line
        matches = s.get("sha") and (want == "latest" or s["sha"].startswith(want))
        if matches and s.get("state") in ("idle", "ended") and s.get("ok") is not None:
            break
        if s.get("state") == "ended" and not matches:
            sys.exit(f"session ended ({s.get('reason')}) before running {want}")
    if time.time() > deadline:
        sys.exit("timed out waiting for the session")
    time.sleep(20)

url = f"https://github.com/{REPO}.git"
if os.path.isdir(os.path.join(CLONE, ".git")):
    subprocess.run(["git", "-C", CLONE, "fetch", "-q", "--depth", "1", "origin", "ci-results"], check=True)
    subprocess.run(["git", "-C", CLONE, "reset", "-q", "--hard", "FETCH_HEAD"], check=True)
else:
    subprocess.run(["git", "clone", "-q", "--depth", "1", "--branch", "ci-results", url, CLONE], check=True)
src = os.path.join(CLONE, s["dir"])
shutil.rmtree(dest, ignore_errors=True)
shutil.copytree(src, dest)
status = json.load(open(os.path.join(dest, "status.json")))
print(json.dumps({k: status[k] for k in ("sha", "subject", "ok", "seconds")}))
for st in status["steps"]:
    print(f"  {'ok  ' if st['exit'] == 0 else 'FAIL'} {st['seconds']:7.1f} s  {st['name']}  [{st['log']}]")
print("files:", sorted(os.listdir(dest)))
