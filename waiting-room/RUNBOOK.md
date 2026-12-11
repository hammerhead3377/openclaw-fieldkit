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
Merging is not needed to deploy: the Jetson uses the branch directly.

---

## Step 2 — Alienware: get into the Jetson

Open the Linux terminal on the Alienware.

```bash
ssh nvidia-aiui@100.107.74.23
```

The prompt changes to `nvidia-aiui@...$`. Everything in Step 3 runs there.

---

## Step 3 — Jetson: update the new copy, check, then switch over

The live Waiting Room keeps running from `~/openclaw-fieldkit` until the
switch. The new version lives in its own folder, `~/fieldkit-new`.

```bash
cd ~/fieldkit-new
git pull
cd waiting-room
sudo bash deploy-jetson.sh                   # CHECK ONLY — changes nothing
```

It should end with **STOPPED: the old Waiting Room is still running.** That is
expected. Read the "What --apply would change" list, then switch over:

```bash
sudo bash deploy-jetson.sh --apply --replace-old
```

This stops the old service and container (both kept, not deleted), starts the
new one on the Jetson's Tailscale address only, and checks it. If the new one
fails to answer, it puts the old one back by itself.

Agents keep the same address: `http://100.107.74.23:8443`. The app's address is
printed at the end (port 8444).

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
curl -s http://100.107.74.23:8443/health     # answers on Tailscale?
tailscale serve status                       # published over Tailscale?
```

## Undo

```bash
sudo systemctl disable --now waiting-room
sudo tailscale serve --https=8444 off
sudo systemctl enable --now lighthouse-waiting-room      # the old one, as before
```
