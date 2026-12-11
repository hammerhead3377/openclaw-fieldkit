# S9 · Waiting Room (Auth Gate) [Atlas Coordinate]

**Tier:** All
**Prerequisite:** S8

## ACTION (Builder)
Step-by-step terminal guide for every box, with the ssh line: [waiting-room/RUNBOOK.md](../waiting-room/RUNBOOK.md)

On the Jetson, from the repository's `waiting-room` folder:
```bash
sudo bash deploy-jetson.sh            # check only: shows what is running and what would change
sudo bash deploy-jetson.sh --apply    # backup, install, lock to 127.0.0.1, publish over Tailscale
```
Then open `apps/PatriciaChat` in Xcode on the Mac to chat with Patricia from
the Mac or iPhone.

## WHY (Operator)
Agents never hold the real keys. They show one shared password at the gate and
get a pass that expires in 15 minutes. The gate listens only on the Jetson
itself; `tailscale serve` is the single door in, with HTTPS, for devices on
your tailnet. Nothing on the marina network can reach it.

The server refuses to start while its secrets are missing, short or still
placeholders. Run the tests any time with `uv run pytest -q`.
