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

## The menubar board

SimLease.app is a tiny menubar-only app that watches the lease registry:

<p align="center">
  <img src="assets/menubar.svg" alt="SimLease menubar board" width="80%">
</p>

- 🟢 booted / ⚪️ shut down, task label, device, agent, expired flag
- Click a leased row → **Focus window**, **Release lease**, or **Copy UDID**
- An **Available** section lists the free simulators left in the pool (marking the one the next claim takes) → **Boot**, **Focus window**, **Shut down**, or **Copy UDID**. Past five free devices it collapses into a submenu.
- Reaps expired leases automatically every minute while running — device names are restored without anyone touching the CLI
- **Run GC** to clean up immediately instead of waiting for the next sweep

## CLI reference

| Command | Behavior |
|---|---|
| `simlease claim` | Claim/reuse a simulator for this directory. `--label` (default: git branch), `--agent`, `--device "iPhone 17 Pro"`, `--ttl 2h`, `--no-rename`, `--no-boot`, `--json`. Prints the UDID on stdout. |
| `simlease release` | Free this directory's sim (or `--udid` / `--label`). Restores the original device name; deletes sims SimLease created. |
| `simlease renew` | Extend the lease (default `--ttl 2h`). Call it from build scripts as a heartbeat. |
| `simlease status` | Show the leases (task, device, state, agent, time left) and the free simulators left in the pool, in the order a claim would take them. `--leased` / `--available` to show one section, `--json` for machines. |
| `simlease gc` | Reap expired leases and leases whose working directory is gone. |
| `simlease focus <label\|udid>` | Bring that simulator's window to the front (omit the argument for this directory's sim). |

## How it works

- The registry is a single JSON file at `~/.simlease/registry.json` — the CLI and the app share it, and you can read it yourself.
- Claims are serialized through an atomic `mkdir` lock (`~/.simlease/lock`) with stale-lock stealing, so simultaneous claims from parallel agents always get distinct devices.
- Allocation is sticky: the same directory re-claims the same warm device (your app stays installed). Otherwise it takes a free device, preferring the newest iPhone Pros; if everything is taken it creates a fresh simulator on the latest iOS runtime.
- Every lease has a TTL (default 2h). A crashed agent's lease expires and the device returns to the pool — GC restores its name automatically.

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
