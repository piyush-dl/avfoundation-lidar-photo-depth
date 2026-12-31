"""Get a Mac for the session workflow: dispatch it on several runner types, keep the first that
gets a machine, cancel the rest (and any queued one-off builds). Exits once a session is running."""
import json, subprocess, sys, time
GH = r"C:\Users\pdutt\AppData\Local\Microsoft\WinGet\Packages\GitHub.cli_Microsoft.Winget.Source_8wekyb3d8bbwe\bin\gh.exe"
REPO = "piyush-dl/avfoundation-lidar-photo-depth"
LANES = sys.argv[1:] or ["macos-26", "macos-15", "macos-15-intel"]
DEADLINE = time.time() + 6 * 3600

def api(p):
    r = subprocess.run([GH, "api", p], capture_output=True, text=True, encoding="utf-8")
    try: return json.loads(r.stdout)
    except Exception: return None
def log(*a): print(time.strftime("%H:%M:%S"), *a, flush=True)
def cancel(rid): subprocess.run([GH, "run", "cancel", str(rid), "-R", REPO], capture_output=True)
def dispatch(lane):
    r = subprocess.run([GH, "workflow", "run", "session.yml", "-R", REPO, "--ref", "main", "-f", f"runner={lane}"],
                       capture_output=True, text=True)
    log(f"dispatched session on {lane}: exit {r.returncode} {r.stderr.strip()[:200]}")

# One-off builds still waiting would take a second Mac; the session runs the same steps.
for run in (api(f"repos/{REPO}/actions/workflows/build-ipa.yml/runs?per_page=20") or {}).get("workflow_runs", []):
    if run["status"] != "completed":
        cancel(run["id"]); log("cancelled queued build", run["id"])

for lane in LANES:
    dispatch(lane)
time.sleep(10)
while time.time() < DEADLINE:
    runs = (api(f"repos/{REPO}/actions/workflows/session.yml/runs?per_page=30") or {}).get("workflow_runs", [])
    active = [r for r in runs if r["status"] != "completed"]
    for run in active:
        for j in (api(f"repos/{REPO}/actions/runs/{run['id']}/jobs") or {}).get("jobs", []):
            if j["status"] == "in_progress" or j.get("runner_name"):
                log(f"session run {run['id']} has a Mac: {j.get('runner_name')} {j['labels']}")
                for other in active:
                    if other["id"] != run["id"]:
                        cancel(other["id"]); log("cancelled extra session", other["id"])
                print(json.dumps({"run_id": run["id"], "labels": j["labels"], "runner": j.get("runner_name")}))
                sys.exit(0)
    # Re-queue lanes whose request GitHub dropped ("job not acquired"); run-name carries the lane.
    queued_lanes = {r.get("display_title", "").rsplit(" ", 1)[-1] for r in active}
    for lane in LANES:
        if lane not in queued_lanes:
            dispatch(lane)
    time.sleep(30)
log("no Mac within the deadline"); sys.exit(2)
