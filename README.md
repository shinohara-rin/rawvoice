# rawvoice

Talk directly to audio-capable coding agents (**Codex** & **Antigravity**) with **raw audio** instead of lossy speech-to-text dictation.

Traditional dictation apps (Typeless, Spokenly, Wispr Flow) transcribe speech into text first—constantly mangling technical terms, code-switching, tone, and background speakers. `rawvoice` skips transcription for the model: it records a compact `.m4a` clip while you hold a key and pastes `🎙️ /path/to/clip.m4a` straight into whatever terminal or editor currently has focus.

- **Single ~300 KB Swift binary**: No `.app` bundle, no menu bar icon, no Python/Node/ffmpeg dependencies.
- **Inherits your terminal's permissions**: Run `rawvoice start` from iTerm2 / Ghostty / WezTerm / VS Code / Terminal / Herdr—macOS attaches TCC permissions to your already-notarized terminal so updates never reset permissions.
- **Works in every terminal**: Zero window detection, TTY parsing, or session guessing—wherever your cursor is gets the clip.
- **Mic stays 100% off when idle**: Only opens the microphone while you hold/toggle your PTT key.
- **Optional local live subtitles**: Zero ASR required out of the box. Optionally install local SenseVoice int8 for ultra-fast CTC live preview captions in the floating HUD while still delivering untouched raw audio to the model.

## Install

### Option 1: Let your agent set it up

Paste this into Codex or Antigravity:

> Install https://github.com/shinohara-rin/rawvoice: clone it, run `./build.sh && rawvoice setup`, and tell me how to start it.

### Option 2: Manual (3 commands)

Requires macOS 14+ (Apple Silicon) and Xcode Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/shinohara-rin/rawvoice.git
cd rawvoice
./build.sh
rawvoice setup
rawvoice start
```

Grant **Microphone** and **Accessibility** / **Input Monitoring** to your terminal when macOS prompts once. Then open a new Codex or Antigravity session and hold **Right ⌥** to talk.

## Controls

| Action | Behavior |
|---|---|
| Hold **Right ⌥** (`≥ 0.32s`) | Record while held; release to paste & submit |
| Tap **Right ⌥** (`< 0.32s`) | Hands-free toggle; tap again to stop & submit |
| Press **Esc** | Cancel current recording without pasting |

## How Agents Hear Your Raw Audio

`rawvoice setup` configures both agents in one step (idempotent, removable via `rawvoice uninstall`):

- **Codex (`codex`)**:
  1. Registers the built-in stdio MCP server: `codex mcp add rawvoice -- ~/.local/bin/rawvoice --mcp` (exposes read-only `listen_audio(path)` returning standard MCP `audio/mp4`, auto-approved in default `on-request` + `read-only` sandbox).
  2. Adds a 2-line fenced instruction to `~/.codex/AGENTS.md` telling Codex to call `listen_audio` immediately whenever a message contains a `rawvoice/clips/` audio path.
- **Antigravity (`agy`)**:
  - Installs a plugin at `~/.gemini/config/plugins/rawvoice/` telling Antigravity to call its built-in `read_file` immediately on `rawvoice/clips/` audio paths.

## Optional Live Subtitle Preview (SenseVoice)

`rawvoice` works with zero ASR models. If you want fast local live subtitles in the floating HUD while speaking (purely visual feedback—raw `.m4a` is still what gets sent to the agent):

```bash
./scripts/install-asr.sh
```

## CLI Reference

```bash
rawvoice start [options]                  # Start background PTT daemon
rawvoice stop                             # Stop background PTT daemon
rawvoice run [options]                    # Run PTT in foreground
rawvoice setup [--codex] [--antigravity]  # Configure Codex MCP + Antigravity plugin
rawvoice uninstall                        # Remove Codex & Antigravity integrations
rawvoice status                           # Print JSON status (daemon, permissions, ASR, integrations)
rawvoice --mcp                            # Stdio MCP server (`listen_audio`)
```

Options for `start` / `run`:

- `--hotkey <key>`: `right_option` (default), `right_command`, `right_shift`, `right_control`
- `--no-submit`: paste clip path without pressing Enter
- `--no-hud`: disable floating recording HUD (pure headless)
- `--no-preview`: disable SenseVoice live subtitle preview
- `--no-emoji`: paste bare file path without `🎙️ ` prefix

## License

MIT
