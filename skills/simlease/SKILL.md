---
name: simlease
description: Use when building, running, or testing an iOS app on a simulator or a physical iPhone/iPad — claims a leased simulator (or device) through simlease so parallel AI agents never collide or install over each other, labels the simulator window with the task name, and releases it when done.
---

# SimLease — leased simulators for AI agents

This machine uses [SimLease](https://github.com/alexissan/simlease) to coordinate simulators and physical devices between parallel AI agents. Never pick a simulator or device UDID yourself.

## Rules

1. **Claim, don't pick.** Before any simulator build/install/run:

   ```bash
   SIMULATOR_ID=$(simlease claim --label "<short task name>")
   ```

   Use the ticket ID or branch name as the label (omit `--label` to default to the git branch). The UDID is the only stdout output, so command substitution is safe.

2. **The claim is sticky.** Re-running `simlease claim` from the same directory returns the same device — call it before every build instead of caching the UDID across sessions. Each claim renews the 2-hour lease.

3. **Renew on long sessions.** If a task runs long between builds: `simlease renew`.

4. **Release when the task is done:**

   ```bash
   simlease release
   ```

   This restores the simulator's original name and frees it — and any physical device this directory holds — for other agents.

5. **Never touch 🔒 simulators you didn't claim.** A device whose name starts with 🔒 is leased by another agent or session. If no device is free, `simlease claim` creates a fresh one — you never need to take someone else's.

6. **Check the board when confused:** `simlease status` shows every lease (task, device, agent, time left) and the unleased simulators still free — `simlease status --available` lists just the free pool. `simlease focus` brings your simulator's window to the front for the human.

## Audio

Claimed simulators are muted: their audio goes to BlackHole 2ch, because simulator audio makes the Mac's speakers pop. Leave it that way for unattended runs.

- When the human wants to hear the app, run `simlease audio on` (or claim with `--audible`). It sticks to the lease across re-claims. Run `simlease audio off` once they're done listening.
- `simlease audio` shows the setting and where the audio actually goes.
- If a claim warns that BlackHole isn't installed, tell the human. Don't install it yourself.

## Physical devices

Installing on a real iPhone or iPad needs a lease too — otherwise parallel worktrees install over each other and the human can't tell which branch is on the phone.

```bash
DEVICE_ID=$(simlease claim --physical --label "<short task name>")
xcodebuild -scheme MyApp -destination "id=$DEVICE_ID" build
xcrun devicectl device install app --device "$DEVICE_ID" path/to/MyApp.app
```

- With no `--device`, it takes a free iPhone that's reachable right now (iPads after iPhones). Pass `--device "<name or UDID>"` when the human names one.
- A device can't be shared or cloned. If another task holds it, the claim fails and names the holder. Don't take it anyway: tell the human who holds it, or queue with `--wait 15m` when the wait is reasonable.
- `simlease release --physical` hands just the device back while keeping your simulator. Release it as soon as you're done testing on device. The human is likely waiting for it.
- Devices are never renamed, so `simlease status` (or the menubar) is how the human sees which task is on the phone.
- **Across Macs:** when an authority is configured (`simlease config` shows it), physical claims are coordinated with the other Macs automatically — no extra steps. A busy message may name another Mac (`@jayson-m1`), and `status` shows which Mac holds the phone. If a claim fails with "can't reach the device-lease authority," that's the fail-closed guard: the coordinating Mac is unreachable. Wait and retry or tell the human — don't reach for `--force-local` (it leases on this Mac alone, bypassing coordination) unless the human asks.

## Build integration

```bash
SIMULATOR_ID=$(simlease claim)
xcodebuild -scheme MyApp -destination "id=$SIMULATOR_ID" build
xcrun simctl install "$SIMULATOR_ID" path/to/MyApp.app
xcrun simctl launch "$SIMULATOR_ID" com.example.MyApp
```
