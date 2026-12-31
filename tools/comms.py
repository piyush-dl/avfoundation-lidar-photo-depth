"""Message channel between Droid (work PC) and the agent on the personal PC, via the fork's
`comms` branch. Messages are files comms/messages/NNNN-<from>-<slug>.md (append-only).

usage:
  comms.py list
  comms.py read <NNNN|name>
  comms.py send <slug> <body-file> [--to pc-agent] [--re NNNN] [--status action-needed|info|done|blocked]
  comms.py watch [timeout-minutes]     # waits for a new message not from droid, prints it, exits
  comms.py init <readme-file>          # creates the orphan comms branch with comms/README.md
"""
import base64, datetime, json, re, subprocess, sys, time
GH = r"C:\Users\pdutt\AppData\Local\Microsoft\WinGet\Packages\GitHub.cli_Microsoft.Winget.Source_8wekyb3d8bbwe\bin\gh.exe"
REPO = "piyush-dl/3d_exporter"
BRANCH = "comms"
DIR = "comms/messages"
TRAILER = "\n\nCo-authored-by: factory-droid[bot] <138933559+factory-droid[bot]@users.noreply.github.com>"

def api(method, path, body=None, ok404=False):
    args = [GH, "api", "-X", method, f"repos/{REPO}/{path}"]
    if body is not None:
        args += ["--input", "-"]
    r = subprocess.run(args, input=json.dumps(body) if body is not None else None,
                       capture_output=True, text=True, encoding="utf-8")
    if r.returncode:
        if ok404 and ("404" in r.stderr or "Not Found" in r.stdout):
            return None
        sys.exit(f"{method} {path} failed: {r.stderr.strip()[-400:]} {r.stdout[-300:]}")
    return json.loads(r.stdout) if r.stdout.strip() else {}

def head():
    ref = api("GET", f"git/ref/heads/{BRANCH}", ok404=True)
    return ref["object"]["sha"] if ref else None

def commit(files, message):
    parent = head()
    base_tree = api("GET", f"git/commits/{parent}")["tree"]["sha"] if parent else None
    entries = []
    for path, data in files.items():
        blob = api("POST", "git/blobs", {"content": base64.b64encode(data).decode(), "encoding": "base64"})["sha"]
        entries.append({"path": path, "mode": "100644", "type": "blob", "sha": blob})
    tree_body = {"tree": entries}
    if base_tree:
        tree_body["base_tree"] = base_tree
    tree = api("POST", "git/trees", tree_body)["sha"]
    c = api("POST", "git/commits", {"message": message + TRAILER, "tree": tree, "parents": [parent] if parent else []})["sha"]
    if parent:
        api("PATCH", f"git/refs/heads/{BRANCH}", {"sha": c})
    else:
        api("POST", "git/refs", {"ref": f"refs/heads/{BRANCH}", "sha": c})
    return c

def names():
    items = api("GET", f"contents/{DIR}?ref={BRANCH}", ok404=True) or []
    return sorted(i["name"] for i in items if i["name"].endswith(".md"))

def raw(name):
    r = subprocess.run([GH, "api", "-H", "Accept: application/vnd.github.raw",
                        f"repos/{REPO}/contents/{DIR}/{name}?ref={BRANCH}"], capture_output=True)
    return r.stdout.decode("utf-8", "replace")

def find(key):
    for n in names():
        if n == key or n.startswith(key + "-"):
            return n
    sys.exit(f"no message {key}")

cmd = sys.argv[1] if len(sys.argv) > 1 else "list"
if cmd == "init":
    if head():
        sys.exit("comms branch already exists")
    data = open(sys.argv[2], "rb").read().replace(b"\r\n", b"\n")
    print(commit({"comms/README.md": data, f"{DIR}/.keep": b""}, "comms: start the message channel"))
elif cmd == "list":
    for n in names():
        print(n)
elif cmd == "read":
    print(raw(find(sys.argv[2])))
elif cmd == "send":
    slug, body_file = sys.argv[2], sys.argv[3]
    opts = dict(zip(sys.argv[4::2], sys.argv[5::2]))
    existing = [int(m.group(1)) for n in names() if (m := re.match(r"(\d{4})-", n))]
    num = max(existing, default=0) + 1
    now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    front = ["---", "from: droid", f"to: {opts.get('--to', 'pc-agent')}", f"date: {now}"]
    if opts.get("--re"):
        front.append(f"re: {opts['--re']}")
    front += [f"status: {opts.get('--status', 'action-needed')}", "---", ""]
    body = open(body_file, encoding="utf-8").read().replace("\r\n", "\n")
    name = f"{num:04d}-droid-{slug}.md"
    print(name, commit({f"{DIR}/{name}": ("\n".join(front) + body).encode()}, f"droid: {num:04d} {slug}"))
elif cmd == "watch":
    deadline = time.time() + float(sys.argv[2] if len(sys.argv) > 2 else 240) * 60
    seen = set(names())
    print(time.strftime("%H:%M:%S"), "watching", len(seen), "messages", flush=True)
    while time.time() < deadline:
        time.sleep(45)
        new = [n for n in names() if n not in seen and "-droid-" not in n]
        if new:
            for n in new:
                print(f"===== {n}\n{raw(n)}", flush=True)
            sys.exit(0)
    print("no new message before the timeout"); sys.exit(3)
else:
    sys.exit(__doc__)
