# Pods pipeline menu (Mac)

Menu-bar companion that shows local processing status.

This is **not** a desktop Pods client. It does not play audio. Mac playback is the Rust helper on `/api/speaker`. See [Play on Mac](../docs/mac-speaker.md).

## What it shows

The waveform extra lists processing, queued, and stuck jobs from the local Rust backend at `/api/internal/pipeline`. Each stuck episode shows its release date (`publishedAt` in the snapshot, also in Copy details and the Troubleshoot prompt), so an old failure is easy to skip. Failed links appear before an episode exists, with Retry and Copy details. Dismiss hides a notice; Show all unresolved issues restores the complete list.

The **Pause** switch in the header stops local inference work: Whisper transcription, ad classification, and show-note generation. Downloads and sync keep running. A pause ends after four hours, or when the switch is turned off. The switch writes `~/.local/share/pods/pipeline-pause.json`, which the Rust backend reads.

## Troubleshoot (AI)

**Troubleshoot (AI)** on a stuck item opens Ghostty and runs Codex CLI (`/opt/homebrew/bin/codex`) with DeepSeek V4 Flash (`deepseek-v4-flash`). The model is served locally by DwarfStar `ds4-server` on `127.0.0.1:8040`. The agent diagnoses the item, then applies the smallest safe fix. That is usually the supported retry endpoint. Any code change is left uncommitted. Direct SQLite writes, commits, installs and deploys are off limits.

- The window starts `~/dwarfstar/bin/ds4-flash-server` when nothing serves port 8040. When the last Troubleshoot window that uses that server closes, the server is stopped (about 94 GB is planned for it). A server started some other way, such as with the Raycast toggle, keeps running.
- The server is detached into its own session. A watchdog stops it if the window is killed without running its exit traps.
- Codex runs with its own `CODEX_HOME` at `~/.local/share/pods/troubleshoot/codex`, so personal MCP servers and approval settings are not loaded. Its `config.toml` is rewritten at each launch. The sandbox is workspace-write with network access, and approvals are on request. Session transcripts are saved in `sessions/`.

## Setup

1. Open `mac/PodsSpeaker.xcodeproj` in Xcode.
2. Select your Team under Signing (Personal Team is fine).
3. Run **PodsSpeaker** (destination: My Mac).
4. Confirm a **waveform** icon appears in the menu bar.
