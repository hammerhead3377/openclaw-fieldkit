# Waiting Room runbook — terminal steps, box by box

Type only the text after the prompt symbol. Mac Terminal shows `%` at the end
of the prompt, the Alienware and Jetson show `$`. A line starting `#` in a box
below is a note, not a command.

Machines (all over Tailscale):

| Box | Tailscale address | Sign-in name |
|---|---|---|
| Mac Mini (Star M4) | 100.122.254.92 | thomashparker |
| Alienware (pop-os) | 100.124.172.9 | thomas |
| Jetson (nvidiaaiui-desktop) | 100.107.74.23 | nvidia-aiui |

---

## Step 1 — Mac Mini: send the branch to GitHub

Open Terminal (Applications → Utilities → Terminal).

```bash
cd ~/Projects/openclaw-fieldkit
git status                                   # should say: On branch waiting-room-refinements
git push -u origin waiting-room-refinements
```

GitHub no longer accepts your account password here. If it asks for one, use a
personal access token from github.com → Settings → Developer settings, or sign
in once with the GitHub command-line tool (`gh auth login`) if it is installed.

Then open the pull request on github.com and merge it when you are happy.

---

## Step 2 — Alienware: get into the Jetson

Open the Linux terminal on the Alienware.

```bash
ssh nvidia-aiui@100.107.74.23
```

The prompt changes to `nvidia-aiui@...$`. Everything in Step 3 runs there.

---

## Step 3 — Jetson: fetch the code and check

```bash
cd ~
[ -d openclaw-fieldkit ] || git clone https://github.com/hammerhead3377/openclaw-fieldkit.git
cd openclaw-fieldkit
git fetch origin
git checkout waiting-room-refinements        # after merging, use: git checkout main && git pull
cd waiting-room
sudo bash deploy-jetson.sh                   # CHECK ONLY — changes nothing
```

Read what it prints. If it ends with **STOPPED**, copy the whole output to
Claude before going further. The first run will likely stop, because the old
Waiting Room is still holding port 8443.

When the check is clean:

```bash
sudo bash deploy-jetson.sh --apply
```

At the end it prints the server address for the app.

Shared password for the app (shows it on your screen only):

```bash
sudo grep '^SPRING_TOKEN=' /opt/waiting-room/.env | cut -d= -f2-
```

Optional — run the tests:

```bash
uv run pytest -q
```

Leave the Jetson:

```bash
exit
```

---

## Step 4 — Mac Mini: open the app

```bash
open ~/Projects/openclaw-fieldkit/apps/PatriciaChat/PatriciaChat.xcodeproj
```

In Xcode: target **PatriciaChat** → **Signing & Capabilities** → **Team** →
your Apple ID, choose **My Mac**, press **Run** (⌘R). In the app's Settings,
paste the server address and password, then **Save and test connection**.
iPhone steps are in `apps/PatriciaChat/README.md`.

---

## Everyday checks (on the Jetson, after Step 2)

```bash
systemctl status waiting-room --no-pager     # running?
journalctl -u waiting-room -n 50 --no-pager  # last 50 log lines
curl -s http://127.0.0.1:8443/health         # answers locally?
tailscale serve status                       # published over Tailscale?
```

## Undo

```bash
sudo systemctl stop waiting-room
sudo tailscale serve --https=443 off
# the backup folder name is printed by --apply: /opt/waiting-room.bak-<date-time>
```
