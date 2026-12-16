<p align="center">
  <img src="assets/banner.svg" alt="SimLease — stop your AI agents from fighting over iOS simulators" width="100%">
</p>

<p align="center">
  <a href="https://github.com/alexissan/simlease/actions/workflows/ci.yml"><img src="https://github.com/alexissan/simlease/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <img src="https://img.shields.io/badge/Swift-5.9+-F05138?logo=swift&logoColor=white" alt="Swift 5.9+">
  <img src="https://img.shields.io/badge/macOS-14+-000000?logo=apple&logoColor=white" alt="macOS 14+">
  <img src="https://img.shields.io/badge/license-MIT-2dd4bf" alt="MIT license">
</p>

When you run several AI coding agents in parallel — Claude Code sessions, Codex, multiple worktrees — they collide: one agent reinstalls over the simulator another is testing, and you end up staring at five identical iPhone windows with no idea which task each belongs to.

SimLease fixes both:

- 🔒 **Leases** — an agent claims a simulator and owns it until it releases it (or the lease expires). Other agents automatically get a different device.
- 🏷️ **Names** — the claimed simulator is renamed, so the window title literally reads `🔒 checkout-redesign · iPhone 17 Pro`. You always know which window is which task.
- 📱 **Physical devices** — `simlease claim --physical` locks your iPhone or iPad to one task at a time, so two worktrees never install over each other and you know whose build is on the phone.
- 📋 **A menubar board** — SimLease.app shows every lease (task, device, agent, time left) plus the free simulators still up for grabs. Click a row to bring that simulator's window to the front.

<p align="center">
  <img src="assets/hero.png" alt="Two simulator windows named after their tasks" width="85%">
</p>

## Install

```bash
git clone https://github.com/alexissan/simlease.git
cd simlease
make install          # installs the simlease CLI (PREFIX=/usr/local by default)
make app              # builds dist/SimLease.app (the menubar board)
open dist/SimLease.app
```

Requires macOS 14+ and Xcode (for `simctl`).

## 60-second quickstart

```bash
$ simlease claim --label "checkout-redesign"
🔒 Assigned iPhone 17 Pro (199D590E) for "checkout-redesign"
199D590E-8268-4E3E-A7E3-E13DACF9C0C7

$ simlease status
leased (1)
  checkout-redesign  —  iPhone 17 Pro [Booted]  claude-code  1h 59m left
      199D590E-8268-4E3E-A7E3-E13DACF9C0C7  /Users/you/dev/my-app

available (2)
  iPhone 17 Pro [Shutdown]  iOS 26.0  ← next claim
      3F1C0B77-1C4E-4A61-9F7C-8B6E2A0D5E11
  iPad Pro 11-inch (M5) [Shutdown]  iOS 26.0
      B31A30A2-498E-4926-839F-1F9D113520C1

$ simlease release
🧹 Released iPhone 17 Pro ("checkout-redesign")
```

`claim` prints the UDID on stdout (everything human goes to stderr), so it drops straight into build scripts:

```bash
SIMULATOR_ID=$(simlease claim --label "$(git branch --show-current)")
xcodebuild -destination "id=$SIMULATOR_ID" ...
```

## Physical devices

Two worktrees building to the same phone interleave their installs, and you end up not knowing which branch you're looking at. A physical lease makes the phone exclusive to one directory at a time:

```bash
$ simlease claim --physical --label checkout-redesign
📱 Assigned Jayson's iPhone (iPhone 17 Pro) for "checkout-redesign"
00008150-000874D10A20401C

# meanwhile, in another worktree
$ simlease claim --physical --label search-v2
Error: simlease: device busy — Jayson's iPhone is leased to "checkout-redesign" (claude-code, /Users/you/dev/my-app, 118m left)

$ simlease claim --physical --label search-v2 --wait 15m     # queue for it instead
⏳ Jayson's iPhone is leased to "checkout-redesign" (…) — waiting up to 15m
```

The UDID printed is the hardware UDID, which works with both `xcodebuild -destination "id=…"` and `xcrun devicectl device install app --device …`.

- Devices come from `devicectl` (Xcode 15+). An open claim takes a free device that is reachable right now (connected, cabled, or seen on the local network), iPhones first. `--device "<name or UDID>"` picks one, even an unreachable one.
- A device can't be cloned, so a busy device fails the claim (exit 1) and names the holder. `--wait` polls until it frees up.
- Devices aren't renamed. `simlease status` and the menubar show which task holds each one.
- Leases end by `release`, TTL, or the worktree being deleted. Unplugging the phone doesn't end one.
- A directory can hold a simulator and a device at the same time. `simlease release` frees both; `--physical` / `--simulator` frees one.

### Across two Macs

A simulator lives on one Mac, but a physical iPhone can be paired to several at once over the network — so two Macs can lease and install on the same phone, and `--physical` alone (which only sees its own Mac's registry) can't stop them.

Point every Mac at one **authority** — the Mac that owns the phone's leases (pick the always-on one):

```bash
simlease config --authority jayson-mini     # run on each Mac, naming the same host
```

Now `claim`/`release`/`renew --physical` on any other Mac are forwarded to the authority over ssh, so a single registry and lock serialize every Mac's installs. Each Mac still discovers and installs on the phone itself; only the lease is arbitrated centrally, and `simlease status` shows which Mac holds it:

```bash
# on jayson-m1
$ simlease claim --physical --label search-v2
📱 Assigned Jayson's iPhone (iPhone 17 Pro) for "search-v2" via jayson-mini

$ simlease status
devices leased (1)
  search-v2  —  📱 Jayson's iPhone [connected]  claude-code  1h 58m left  @jayson-m1
      00008150-000874D10A20401C  /Users/you/dev/search
```

- The authority (`authority_host` unset, or naming this Mac) behaves exactly as before; this is opt-in and single-Mac setups are unchanged.
- **Fail closed:** if the authority can't be reached, a physical claim is refused rather than quietly leased locally (which would defeat the point). Wait and retry, claim on the authority itself, or use `--force-local` to lease on this Mac alone.
- A remote Mac's lease ends by `release` or TTL. The authority can't see another Mac's disk, so a deleted worktree there doesn't free the lease the way it does locally — rely on the TTL, or release explicitly.
- ssh must reach the authority non-interactively (key auth; Tailscale MagicDNS names work). If simlease isn't on its `PATH` there, set `--remote-command /path/to/simlease` in `config`.

## Using it with AI agents

**Claude Code:** this repo ships a ready-made skill. Copy it and every session picks it up automatically:

```bash
cp -r skills/simlease ~/.claude/skills/          # all projects
# or per-project:
cp -r skills/simlease your-project/.claude/skills/
```

**Any other agent** (Codex, Cursor, custom): add this to its instructions:

```markdown
## Simulators
- Before building/running on a simulator, claim one: `SIMULATOR_ID=$(simlease claim)`
- The claim is sticky per directory — re-running `simlease claim` returns the same device.
- Renew during long sessions: `simlease renew`
- When the task is done: `simlease release`
- Never use a simulator whose name starts with 🔒 that you didn't claim.
```

Each agent (or worktree, or session) claims from its own working directory, and the lease is keyed to that directory — parallel agents can't take each other's devices.

### Muted by default

Simulator audio makes a Mac's speakers pop and crackle, so a claim routes the simulator's audio to [BlackHole 2ch](https://github.com/ExistentialAudio/BlackHole), a silent virtual device (`brew install blackhole-2ch`). Each claim sets it again right after the boot, since a new or erased simulator starts on the Mac's speakers.

- `simlease claim --audible` or `simlease audio on` plays a leased simulator through the Mac's default output; `simlease audio off` mutes it again. The setting sticks to the lease, so re-claims keep it, and the next lease on that simulator starts muted. `simlease status` marks audible leases 🔊.
- Without BlackHole installed, claims warn and leave the audio alone. `SIMLEASE_MUTE_OUTPUT=<device UID>` mutes to another device (`xcrun simctl io <udid> enumerate` lists the UIDs); set it empty to turn muting off.

## The menubar board

SimLease.app is a tiny menubar-only app that watches the lease registry:

<p align="center">
  <img src="assets/menubar.svg" alt="SimLease menubar board" width="80%">
</p>

- 🟢 booted / ⚪️ shut down, task label, device, agent, expired flag
- Click a leased row → **Focus window**, **Release lease**, or **Copy UDID**
- An **Available** section lists the free simulators left in the pool (marking the one the next claim takes) → **Boot**, **Focus window**, **Shut down**, or **Copy UDID**. Past five free devices it collapses into a submenu.
- A **Devices** section shows which task holds each physical device (📱 reachable, 💤 not) → **Release lease** or **Copy UDID**, and the paired devices nobody holds
- Reaps expired leases automatically every minute while running — device names are restored without anyone touching the CLI
- **Run GC** to clean up immediately instead of waiting for the next sweep

## CLI reference

| Command | Behavior |
|---|---|
| `simlease claim` | Claim/reuse a simulator for this directory. `--label` (default: git branch), `--agent`, `--device "iPhone 17 Pro"` (also takes a hand-made clone such as "iPhone 17 Pro (2)"; naming a busy clone creates another of its type), `--ttl 2h`, `--no-rename`, `--no-boot`, `--audible` (play audio on the Mac instead of muting it), `--json`. Prints the UDID on stdout. |
| `simlease claim --physical` | Claim/reuse a physical iPhone or iPad for this directory. `--device "<name or UDID>"`, `--wait 15m` to queue for a busy device, `--force-local` to skip the authority, plus `--label`, `--agent`, `--ttl`, `--json`. Prints the hardware UDID on stdout. |
| `simlease release` | Free this directory's sim and device (or `--udid` / `--label`; `--physical` or `--simulator` for one). Restores the original simulator name; deletes sims SimLease created. |
| `simlease renew` | Extend this directory's leases (default `--ttl 2h`). Call it from build scripts as a heartbeat. |
| `simlease status` | Show the leases (task, device, state, agent, time left), the free simulators in the order a claim would take them, and the leased and free physical devices (with the Mac holding each one). `--leased` / `--available` to show one section, `--json` for machines. |
| `simlease config` | Show cross-machine settings, or set them: `--authority <host>` (the Mac that arbitrates physical leases; `""` clears it), `--remote-command <path>`. |
| `simlease gc` | Reap expired leases and leases whose working directory is gone. |
| `simlease audio [on\|off\|status] [label\|udid]` | Play a leased simulator's audio on the Mac (`on`), mute it to BlackHole (`off`), or show its setting and current route (default). Omit the target for this directory's sim. |
| `simlease focus <label\|udid>` | Bring that simulator's window to the front (omit the argument for this directory's sim). |

## How it works

- The registry is a single JSON file at `~/.simlease/registry.json` — the CLI and the app share it, and you can read it yourself. Set `SIMLEASE_HOME` to point the CLI at a scratch registry directory.
- Claims are serialized through an atomic `mkdir` lock (`~/.simlease/lock`) with stale-lock stealing, so simultaneous claims from parallel agents always get distinct devices.
- Allocation is sticky: the same directory re-claims the same warm device (your app stays installed). Otherwise it takes a free device, preferring the newest iPhone Pros; if everything is taken it creates a fresh simulator on the newest iOS runtime that supports its device type (a device with a runtime of its own, like the iPhone Duo, gets that runtime).
- Every lease has a TTL (default 2h). A crashed agent's lease expires and the device returns to the pool — GC restores its name automatically.
- With an `authority_host` configured (`~/.simlease/config.json`), physical claims are forwarded to that Mac over ssh and arbitrated against its registry and lock, so the single serialization point spans Macs. Each lease records its owning Mac (`host`); simulator leases are always local. No authority means every Mac is on its own, as before.

## FAQ

**Does it mess with my simulators?**
It renames a device while leased and restores the exact original name on release (or GC). It never deletes a simulator it didn't create itself.

**What if an agent crashes without releasing?**
The lease expires after its TTL. If SimLease.app is running it reaps the lease within a minute; otherwise the next `claim` or `gc` restores the device name and frees it.

**Does the other agent have to use SimLease too?**
The lock is cooperative — agents that claim through SimLease never collide. Agents that ignore it can still grab any device, but the 🔒 in the device name makes "this one is taken" visible to both humans and models.

## Roadmap

- Homebrew tap
- Notarized app releases
- Per-task colors

## License

MIT — see [LICENSE](LICENSE).
