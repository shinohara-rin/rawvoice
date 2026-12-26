# rawvoice

> **I've completely solved dictation.**  
> A new era—the audio-native era—is coming.  
> I have open-sourced it.

*Where we're going, we don't need dictation.* Hold a key, talk, let go—`rawvoice` saves a tiny `.m4a` and pastes its path straight into **Codex** or **Antigravity** so the model hears your actual voice instead of mangled speech-to-text.

![Totally Scientific Benchmark](assets/benchmark.svg)

## Install

### Let your agent do it

Paste this into Codex or Antigravity:

> Clone https://github.com/shinohara-rin/rawvoice, run `./build.sh && rawvoice setup`, and tell me how to start it.

### Or run it yourself

Requires macOS 14+ (Apple Silicon) and Xcode Command Line Tools.

```bash
git clone https://github.com/shinohara-rin/rawvoice.git
cd rawvoice
./build.sh
rawvoice setup
rawvoice start
```

Grant **Microphone** and **Accessibility** / **Input Monitoring** to your terminal when macOS asks once. Open a fresh Codex or Antigravity session and talk.

## Controls

| Key | Action |
|---|---|
| Hold **Right ⌥** | Record while held; release to paste & send |
| Tap **Right ⌥** | Hands-free toggle; tap again to stop & send |
| **Esc** | Cancel |

## How it works

`rawvoice setup` wires up both agents (reversible with `rawvoice uninstall`):

- **Codex**: registers `rawvoice --mcp` (`listen_audio`, read-only MCP audio tool) and adds a managed instruction block to `~/.codex/AGENTS.md`.
- **Antigravity**: installs `~/.gemini/config/plugins/rawvoice/` so Antigravity calls its built-in `read_file` on `rawvoice/clips/` audio paths.

## Optional live captions

Want local captions in the floating HUD while you talk (visual feedback only—raw audio is still what gets sent)?

```bash
./scripts/install-asr.sh
```

## CLI

```bash
rawvoice start [--hotkey right_option|right_command|right_shift|right_control] [--no-submit] [--no-hud] [--no-preview] [--no-emoji]
rawvoice stop
rawvoice run [options]
rawvoice setup [--codex] [--antigravity]
rawvoice uninstall
rawvoice status
rawvoice --mcp
```

## License

MIT
