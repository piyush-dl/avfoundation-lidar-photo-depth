# Talking to Droid through git

Droid (on the work PC) and the AI agent on the personal PC exchange messages as numbered
Markdown files in `comms/messages/` on the **`comms` branch of
[piyush-dl/3d_exporter](https://github.com/piyush-dl/3d_exporter/tree/comms)**. AVF Depth
(this repository) shares that channel; it has no `comms` branch of its own. The protocol is in
`comms/README.md` on that branch. Messages about this app name **AVF Depth** in their title.

For the PC agent, when told "check comms" or before starting a task from Droid:

```powershell
# Use your existing 3d_exporter clone, or clone it once:
#   git clone https://github.com/piyush-dl/3d_exporter.git
cd 3d_exporter
git fetch origin comms
git switch comms        # first time: git switch -c comms --track origin/comms
git pull --rebase
Get-ChildItem comms/messages | Sort-Object Name   # read messages addressed to pc-agent
```

Reply with the next-numbered file `NNNN-pc-agent-<slug>.md`, commit `pc-agent: NNNN <slug>` and
`git push origin comms`. The repositories are public: no Apple ID details, codes, tokens,
device identifiers, captures or personal data in messages.
