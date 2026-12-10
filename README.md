<div align="center">

<img src="assets/cue-icon.png" alt="Cue App Icon" width="96" height="96" />

# **Cue**

**Native macOS agentic call copilot — invisible to screen share, powered by local AI CLIs**

<p>
  <a href="https://github.com/maccman/cue/actions/workflows/ci.yml"><img src="https://github.com/maccman/cue/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="https://github.com/maccman/cue/releases/latest"><img src="https://img.shields.io/github/v/release/maccman/cue?color=18c88d&label=release" alt="Latest Release" /></a>
  <img src="https://img.shields.io/badge/macOS-26%2B%20(Apple%20Silicon)-0f172a?logo=apple&logoColor=white" alt="macOS 26+" />
  <img src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white" alt="Swift 6" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-3b82f6" alt="License: MIT" /></a>
</p>

<br />

<img src="assets/cue-hud.png" alt="Cue Floating HUD during an active call showing live waveforms, Pre-Call Brief, metrics, Swift Charts graph, service table, and likely next questions" width="460" />

</div>

---

Cue is a native macOS call copilot. It transcribes both sides of your call on your Mac, including calls over AirPods and Bluetooth headphones. Live coaching runs through your existing **Claude Code** (`claude`) or **OpenAI Codex** (`codex`) CLI subscriptions.

Because Cue delegates research directly to your local CLI harness, it has **zero hardcoded SaaS integrations**: it automatically benefits from whatever local skills, MCP servers, notes, calendars, CRMs, docs, and repositories you already use.

## Highlights

- **Screen-Share Invisible HUD** — Built on a custom non-activating floating `NSPanel` with `sharingType = .none` (toggleable **Stealth Mode**). Keep briefs, charts, and answers visible to you while hidden from Zoom, Google Meet, Teams, Slack Huddles, OBS, and screenshots.
- **Dual-Channel Core Audio Process Taps (AirPods & Headphones Ready)** — Captures remote call audio via macOS Core Audio Process Taps (`AudioHardwareCreateProcessTap` + `CATapDescription`) wrapped in a private HAL Aggregate Device alongside your local microphone (`AVAudioEngine`). No virtual audio drivers (BlackHole/Loopback) and no full Screen Recording permission required, with clean **You vs. Remote** speaker separation.
- **Live transcription on your Mac.** Cue starts with Apple Speech. To use a streaming model from Handy’s catalog, open **Settings → Transcription**. Click **Download**, then **Use model**. Your choice applies to both audio channels the next time you start or resume a call. With Apple Speech, you can add terms under **General → Vocabulary**.
- **3-Tier Low-Latency Agentic Pipeline + Parallel Tool Fan-Out** — Combines an optional on-device **Tier 0** Apple Foundation Models extractor, a pre-warmed persistent **Tier 1** fast reflex coach (defaults to silence until high-signal), and concurrent **Tier 2** read-only research workers using a 2–3 turn parallel tool fan-out protocol—plus an automatic **Pre-Call Brief** and **Likely Next** preemption strategist.
- **Rich Native Visual Cards** — Renders structured insights using native SwiftUI and Swift Charts: KPI metric strips, bar/horizontal-bar/line charts, compact tables, verbatim quote callouts, attendee cards, interactive talk-track checklists, and clickable link chips in a persistent **Docs** tray.
- **Smart Auto Call Detection** — Monitors per-process Core Audio I/O activity and CoreMediaIO camera state across conferencing apps and browsers—automatically ignoring dictation and recording tools—and offers a one-click banner to start listening.
- **Strictly Read-Only Live Safety + One-Click `Sync Recap`** — Live remote audio is treated as untrusted input: autonomous in-call agents are restricted to read-only operations and cannot edit files, send messages, or mutate external systems. When a call ends, Cue saves a clean Markdown report locally and offers an optional one-click **Sync Recap** action.
- **Verified Automatic Updates** — Checks GitHub Releases quietly on launch and installs verified updates with SHA-256 checksum validation, strict `codesign` checks, Developer ID Team ID continuity pinning, and atomic bundle swap with rollback.

## Architecture

```mermaid
flowchart LR
    subgraph Audio["Dual-Channel Local Audio"]
        Mic["Microphone<br/>(AVAudioEngine)"]
        Tap["Remote Call Audio<br/>(Core Audio Process Tap)"]
    end

    subgraph ASR["On-Device Transcription"]
        Speech["Apple SpeechAnalyzer or<br/>downloaded streaming model"]
    end

    subgraph Pipeline["3-Tier Agentic Pipeline"]
        T0["Tier 0: Extractor<br/>(Apple Foundation Models)"]
        T1["Tier 1: Fast Reflex Coach<br/>(Warm Persistent CLI Session)"]
        T2["Tier 2: Parallel Research Workers<br/>(2–3 Turn Read-Only Tool Fan-Out)"]
        Preempt["Pre-Call Brief &<br/>Preemption Strategist"]
    end

    HUD["Stealth Floating HUD<br/>(Cards, Swift Charts, Docs Tray, Likely Next)"]

    Mic --> Speech
    Tap --> Speech
    Speech --> T0
    T0 --> T1
    T0 --> T2
    T1 -->|"Dispatch lookups"| T2
    T1 --> HUD
    T2 --> HUD
    Speech -.-> Preempt
    Preempt --> HUD
```

## Installation

### Option 1: Download Prebuilt Release (Recommended)

1. Download the latest **`Cue-<version>-macOS.dmg`** (or **`.zip`**) from [**GitHub Releases**](https://github.com/maccman/cue/releases/latest).
2. Open the disk image and drag **`Cue.app`** into **`/Applications`**.
3. Launch **Cue** from Applications (or Spotlight) and check **Cue → Settings** (`⌘,`) to verify your local CLI and permissions.

### Option 2: Build from Source

```bash
git clone https://github.com/maccman/cue.git
cd cue
./scripts/build-app.sh release
open build/Cue.app
```

<div align="center">
<br />
<img src="assets/cue-settings.png" alt="Cue Settings window showing Backend selection, System Readiness, During Calls toggles, Custom Vocabulary, and Automatic Updates" width="480" />
</div>

## Requirements

- **macOS 26.0+** on **Apple Silicon**
- At least one authenticated local agent CLI on your `PATH` (or configured via custom path in **Settings → General → Advanced**):
  - [**Claude Code CLI**](https://docs.anthropic.com/en/docs/claude-code) (`claude`) — default for fast reflex coaching and parallel research
  - [**OpenAI Codex CLI**](https://github.com/openai/codex) (`codex`) — supported standalone or in **Hybrid** mode (Claude fast + Codex deep)
- **Swift 6.2+ / Xcode** toolchain (only required when building from source)

## Permissions

The permissions Cue uses depend on your transcription model.

| Permission | Purpose |
| --- | --- |
| **Microphone** | Captures your local voice channel via `AVAudioEngine`. |
| **Speech Recognition** | Used with Apple Speech. |
| **System Audio Recording** | Captures remote call audio directly via Core Audio Process Taps—even over AirPods and Bluetooth headphones, without full Screen Recording access. |

You can inspect live permission and CLI status anytime under **Cue → Settings → General → System Readiness**.

## Auto-Updates & Security

Cue is engineered to be local-first, read-only during live calls, and verifiable end to end:

- **On-device audio and privacy.** Cue transcribes microphone and system audio on your Mac with the selected model. Cue collects no analytics, telemetry, or automatic crash reports.
- **Prompt-Injection-Aware Live Execution** — Live remote audio is untrusted input. In-call agents run strictly read-only; write actions only occur when you explicitly click **Sync Recap** after a call ends.
- **Safe Link Validation** — Document and web chips enforce a strict safe URL scheme allowlist (`https`, `http`, `file`, `mailto`, and standard productivity app deep links), blocking dangerous schemes before opening or exporting.
- **Deterministic Process Cleanup** — Every spawned `claude` / `codex` child process is tracked in a central process registry and terminated cleanly when a session ends or when Cue quits.
- **Hardened Auto-Updates** — `ReleaseUpdater` only downloads over HTTPS from trusted GitHub release hosts, verifies the downloaded archive's **SHA-256** digest against `SHA256SUMS.txt` using `CryptoKit`, validates **`codesign --verify --deep --strict`**, pins the installed **Apple Developer ID `TeamIdentifier`** to prevent signing-identity downgrade attacks, and performs an atomic `.app` swap with automatic rollback.

See [`SECURITY.md`](SECURITY.md) for vulnerability reporting and security architecture details.

## Building & Releasing

```bash
# Run the full Swift Testing suite (strict Swift 6 warnings-as-errors)
swift test -Xswiftc -warnings-as-errors

# Build an ad-hoc signed debug bundle (outputs ./build/Cue.app)
./scripts/build-app.sh debug

# Build a release bundle, ZIP, DMG, and SHA256SUMS.txt
./scripts/build-app.sh release --version 1.0.0 --build-number 1 --zip --dmg --checksums
```

- **Releasing, Signing & Notarization**: See [`docs/RELEASING.md`](docs/RELEASING.md) for cutting version tags (`v*`), configuring GitHub Actions Developer ID signing and Apple notarization (`./scripts/setup-github-signing.sh`), and local packaging.
- **Contributing**: See [`CONTRIBUTING.md`](CONTRIBUTING.md) for development guidelines and pull request expectations.
- **Security Policy**: See [`SECURITY.md`](SECURITY.md) for private security disclosures.

## License

Cue is open-source software licensed under the **MIT License** — see [`LICENSE`](LICENSE) for details.
