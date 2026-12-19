# Glider

**Native Swift 6.2 voice, live, text, and MCP computer use for macOS.**

![Glider Demo](docs/demo.gif)

[Watch HD demo video (1280x720, 30 fps MP4)](docs/demo.mp4) · [Interactive sandbox demo](#demo) · [Quick setup](#quick-setup) · [Execution modes](#four-execution-modes) · [MCP tools](#mcp-server-13-tools) · [Design doc](docs/DESIGN.md)

Glider is a native menu bar macOS application written in Swift 6.2. It observes the screen through ScreenCaptureKit, Accessibility (`AXUIElement`), and Apple Vision OCR, runs on-device Parakeet TDT v3 and Silero VAD speech recognition through `FluidAudio` CoreML (plus macOS 26 `DictationTranscriber` and custom vocabulary correction), executes batched desktop actions or read-only on-screen guides, streams multi-provider and real-time Live voice sessions, and protects the desktop with Privacy Shield, OS SafetyGate, Speaker Echo Shield, and a hardware human takeover tap.

**Press `Option+Esc` or press `Esc` twice at any time to stop Glider immediately.**

macOS 14+ · Swift 6.2 · On-Device CoreML Parakeet TDT v3 (`FluidAudio`) · MCP `2024-11-05` · MIT License

---

## Highlights

- **Four Execution Modes**: Switch live between `Dry-run` (plan and highlight with zero input), `Background` (Accessibility-first inside the target app without moving your pointer), `Drive` (real mouse and keyboard with hardware takeover), and `Guide` (read-only visual annotations and explanations).
- **Ten Model Providers + Offline Demo**: Run offline with the built-in scripted `Demo` model, use your local `Claude Code` or `ChatGPT Plan` (`codex`) CLI with zero API keys, connect local `Ollama`, or bring your own key for `Anthropic`, `OpenAI`, `Gemini`, `OpenRouter`, `DeepSeek`, or any `Custom OpenAI-Compatible` endpoint.
- **Native Real-Time Live Mode**: Talk and see continuously over native `URLSessionWebSocketTask` (`Gemini Live`, `Gemini Live Duplex` with voice barge-in, `OpenAI Realtime`, or offline `Demo Live`). Every tool call still passes through SafetyGate, Privacy Shield, and the active execution mode.
- **Hardened Voice Input and Echo Shield**: Hold Push-to-Talk (`Ctrl+Space`, or `Ctrl+Shift+Space` automatically when multiple keyboard input sources are active) or toggle continuous Voice Mode. Runs native on-device Parakeet TDT v3 CoreML with Silero VAD (`FluidAudio`), macOS 26 `DictationTranscriber` (`SpeechAnalyzer`), `CustomWords` vocabulary correction, strict loopback Local Whisper (`127.0.0.1` / `::1` only), and optional hosted STT (`gpt-4o-transcribe`, Gemini Audio) or spoken TTS replies. CoreAudio `CATapDescription` (excluding Glider's own process) and `vDSP` correlation suppress speaker bleed during video calls and media playback, with fuzzy `"Glider"` wake-word recovery when wake-word mode is enabled.
- **Privacy Shield and Private Single-App Mode**: Excludes password vaults at ScreenCaptureKit capture time, masks API keys, JWTs, PEM blocks, credit cards (Luhn), and secure password fields before JPEG encoding, and supports Private Single-App Mode (captures and targets one chosen app only, with zero fallback to the full display). Explicit egress disclosure shows what leaves the Mac before any external call runs.
- **OS SafetyGate and Hardware Takeover**: Hard-blocks protected system dialogs, vaults, secure input fields, Lock Screen (`Ctrl+Cmd+Q`), Log Out (`Shift+Cmd+Q`), Force Quit (`Opt+Cmd+Esc`), obfuscated shell commands, and invalid `mailto:` links. Always asks before `Cmd+Q` or `Cmd+W`. A listen-only `CGEventTap` detects mouse or keyboard takeover (with Standard and Assistive tremor-tolerant thresholds) and releases all held keys and buttons on stop.
- **Native Glass HUD, Ghost Cursor, and Screen-Pen**: A single non-activating glass bottom pill combines live voice transcripts, unified typing, type-over from finished states, `Cmd+V` image paste, and an anchored grow-upward activity and reply card with redacted vision thumbnails, collapsible step timelines, and blocker recovery cards. An action-aware swooping ghost cursor shows concise safe labels (never typed text), curved ink annotations draw in smoothly, synthesized harmonic PCM chimes play without triggering the microphone, and Screen-Pen mode lets you circle any screen region onto a Privacy Shield-redacted frame before sending it to the active model or Live session.
- **Thirteen MCP Tools + Loopback HTTP MCP**: Connect Claude Code or any MCP client over stdio (`Glider --mcp`) or authenticated loopback HTTP (`Glider --mcp-http 127.0.0.1:8766` with `GLIDER_MCP_TOKEN`).

---

## Four Execution Modes

| Mode | Behavior | Pointer and Keyboard |
|---|---|---|
| **Dry-run** | Plans actions and draws target previews on screen | Posts zero OS input |
| **Background** | Acts inside the target app through Accessibility (`AXPress`, `AXSetValue`) | Leaves your cursor alone; verifies field selection before `Cmd+A` Delete |
| **Drive** | Drives the real cursor and keyboard (`allowDriveMode` required) | Your mouse movement or typing immediately takes control |
| **Guide** | Explains and draws spotlights, arrows, highlights, ellipses, pins, and freehand ink | Strictly read-only; refuses all mutating commands |

---

## Demo

Try Glider on the included local practice page (`demo/sandbox.html`). No API key, account, or network service is required.

1. Verify the MCP handshake, all 13 tool schemas, and permission state without touching your desktop:

```bash
./demo/run-demo.sh --protocol-check
```

2. Run the full live desktop walkthrough on the local sandbox page:

```bash
./demo/run-demo.sh --live
```

3. Try an offline CLI dry-run with zero API keys:

```bash
/Applications/Glider.app/Contents/MacOS/Glider --brain demo --text "how do I try glider" --dry-run
```

To regenerate `docs/demo.mp4` and `docs/demo.gif` from `demo/video/storyboard.html` (requires Node 22+, Google Chrome, and `ffmpeg`):

```bash
node demo/video/render.mjs
```

---

## Quick Setup

### Requirements

- macOS 14 or later (Apple Silicon native; on-device Parakeet TDT v3 CoreML + Silero VAD works on macOS 14+, and macOS 26 adds `DictationTranscriber` via `SpeechAnalyzer`)
- Swift 6.2 toolchain (Xcode or Command Line Tools)
- Python 3 (stdlib only, for the sandbox demo scripts)

### 1. Clone, test, build, and install

```bash
git clone git@github.com:RO-29/glider.git
cd glider
swift test
./scripts/build-app.sh
./scripts/install-app.sh
open /Applications/Glider.app
```

To preserve macOS Accessibility and Screen Recording permissions across local rebuilds, create a stable self-signed identity once:

```bash
./scripts/local-identity.sh
SIGN_IDENTITY="Glider Local Dev" ./scripts/build-app.sh
./scripts/install-app.sh
```

To install into `$HOME/Applications` instead of `/Applications`, run:

```bash
./scripts/install-app.sh --user
open "$HOME/Applications/Glider.app"
```

### 2. Grant macOS permissions

Open **System Settings > Privacy & Security** and grant the permissions you need:

| Permission | Required for |
|---|---|
| **Accessibility** | Reading UI trees, clicking, typing, and hardware takeover detection |
| **Screen Recording** | Capturing display frames for Vision OCR, Set-of-Marks, and Private Single-App Mode |
| **Automation** | Focusing browser tabs and window menus via Apple Events |
| **Microphone** | Push-to-Talk, Voice Mode, and Live Mode (optional) |
| **Speech Recognition** | On-device Apple Speech transcription (optional) |
| **System Audio Recording** | Speaker echo suppression during video calls and media playback (optional) |

Onboarding includes a **See it work first** preview that runs offline in Guide mode with zero macOS permissions.

### 3. Connect Claude Code (optional)

Register the `glider` MCP server and install the Claude Code skill in one command:

```bash
./scripts/setup-claude.sh
```

---

## Keyboard Shortcuts

| Shortcut | Action |
|---|---|
| `Ctrl+Space` (or `Ctrl+Shift+Space` with multiple input sources) | Tap (< 0.35 s) to type in the unified bottom pill; hold (>= 0.35 s) for Push-to-Talk (customizable in Settings) |
| `Ctrl+Option+T` | Toggle unified bottom pill text input |
| `Ctrl+Option+V` | Toggle continuous Voice Mode |
| `Cmd+V` (inside text pill) | Paste a clipboard image into the current prompt |
| `Esc` once (when idle) | Clear on-screen annotations or cancel Screen-Pen mode |
| `Esc` twice (within 1.0 s) | Emergency Stop |
| `Option+Esc` | Emergency Stop |

---

## Supported Providers and Backends

| Layer | Options |
|---|---|
| **Primary Planner (`BrainMode`)** | `demo` (offline), `claudeCode` (local CLI), `chatgptPlan` (local Codex CLI), `anthropic`, `openai`, `gemini`, `openrouter`, `deepseek`, `ollama` (local), `customOpenAI` |
| **Decision Helper (`DecisionBackend`)** | `local` (offline heuristics), `ollama`, `openai`, `gemini`, `anthropic`, `openrouter` |
| **Voice STT (`SpeechBackend`)** | `parakeet-local` (on-device CoreML Parakeet TDT v3 + Silero VAD), `appleOnDevice` (macOS 26 `DictationTranscriber` / `SFSpeechRecognizer`), `whisperLocal` (`127.0.0.1`/`::1` only), `openaiSTT` (`gpt-4o-transcribe`), `geminiSTT` |
| **Live Mode (`LiveProvider`)** | `demo`, `geminiLive`, `geminiLiveDuplex` (barge-in), `openaiRealtime` |
| **Spoken Replies (TTS)** | Off by default; optional Apple `AVSpeechSynthesizer` or OpenAI TTS |

API keys are stored in the macOS Keychain (`dev.rohit.Glider.keys`) or read from standard environment variables (`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `GEMINI_API_KEY`, `OPENROUTER_API_KEY`, `DEEPSEEK_API_KEY`, `GLIDER_CUSTOM_API_KEY`, `GLIDER_VLA_API_KEY`, `GLIDER_MCP_TOKEN`). Keys are scrubbed from logs, error messages, readiness files, and diagnostic reports.

---

## Instant Local Commands (Zero Latency, Zero LLM Calls)

Common actions execute directly on-device:

- Apps, URLs, and folders: `open Safari`, `open github.com`, `open downloads`, `open desktop`, `open documents`
- Window tiling: `tile left`, `tile right`, `maximize`, `center window`
- Scrolling with 15 s memory: `scroll down`, `scroll down 12`, `scroll up a bit`, `again`, `a little more`
- Pointer and hotkeys: `click`, `double click`, `right click`, `press cmd+l`
- English and Spanish browser controls: `new tab` / `nueva pestaña`, `next tab`, `back` / `atrás`, `forward` / `adelante`, `reload` / `recargar`, `find` / `buscar`, `undo` / `deshacer`
- Controls: `stop`, `clear overlays`

---

## MCP Server (13 Tools)

Glider exposes 13 tools over stdio (`Glider --mcp`) or authenticated loopback HTTP (`GLIDER_MCP_TOKEN=<secret> Glider --mcp-http 127.0.0.1:8766`):

| Tool | Purpose |
|---|---|
| `glider_observe` | Capture display state, `#1..#N` AX + OCR catalog, redacted Set-of-Marks screenshot, and magnified crops |
| `glider_act` | Execute JSON `actions` or line-by-line `commands` with optional `mode` override (`dry-run`, `background`, `drive`, `guide`) |
| `glider_annotate` | Draw `circle`, `ellipse`, `box`, `highlight`, `spotlight`, `arrow`, `freehand`, `numbered_step`, `point`, `callout`, `toast`, or `guide_steps` |
| `glider_point` | Place a labelled visual pin at `(x, y)` without clicking |
| `glider_status` | Return permissions, active execution mode, Live status, egress badge, IPC health, and batch queue state |
| `glider_set_mode` | Switch execution mode (`dry-run`, `background`, `drive`, `guide`) |
| `glider_run_task` | Create and run a persistent task record and return its monotonic ID and summary |
| `glider_task_status` | Read one persistent task record by `task_id` |
| `glider_tasks` | List recent persistent task records |
| `glider_decide` | Run the structured decision helper across named options |
| `glider_undo` | Reverse supported actions from the last mutating batch |
| `glider_stop` | Emergency stop, release all held keys and buttons, and clear queued actions |
| `glider_close` | Stop work, clear session approvals, clear temporary overlays, and release control |

---

## CLI Reference

```bash
Glider --version                           # Print version
Glider --status                            # Check live GUI Unix socket IPC
Glider --readiness                         # Write and print readiness.json (no keys, no prompt text)
Glider --doctor [--ping | --ping-spec P]   # Print scrubbed diagnostic report and optional provider ping
Glider --models                            # List models for the active provider
Glider --replay [N]                        # Print Six-Clock latency replay table (p50/p95)
Glider --bench                             # Benchmark grammar parsing and Accessibility capture
Glider --notes [list|add|remove|clear]     # Manage per-app guidance notes (max 10 apps x 5 notes)
Glider --text "<prompt>" [--mode M] [--brain B] [--dry-run]
Glider --mcp                               # Run stdio JSON-RPC MCP server
Glider --mcp-http 127.0.0.1:8766           # Run Bearer-authenticated loopback HTTP MCP server
Glider --mcp-config                        # Print MCP JSON config snippet
```

---

## Security and Privacy Architecture

- **Privacy Shield**: ScreenCaptureKit excludes password vault apps before pixels reach memory. Vision OCR and text scanners detect and mask secrets (API tokens, JWTs, PEM private keys, Luhn credit cards, SSNs) and AX secure password fields before encoding frames.
- **Private Single-App Mode**: Uses `SCContentFilter(display:including:[app], exceptingWindows:[])` and refuses to fall back to whole-display capture when the chosen app is hidden or closed. SafetyGate blocks actions targeting any other bundle ID.
- **Egress Disclosure**: Every provider change updates a signed disclosure state showing what data leaves the Mac and to which vendor. External calls block until the user accepts the disclosure.
- **SafetyGate**: Hard-blocks protected system dialogs, vaults, secure fields, Lock/Logout/Force-Quit hotkeys, obfuscated shell commands (`curl | python`, `base64 -d`, `eval $()`), and unsafe `mailto:` parameters. `Cmd+Q` and `Cmd+W` always require interactive confirmation with a 250 ms anti-clickjacking debounce.
- **Hardened IPC and Loopback HTTP**: Unix socket IPC uses `0600` directory and socket permissions plus `LOCAL_PEERTOKEN` / `LOCAL_PEERUID` checks. HTTP MCP refuses non-loopback bind addresses and enforces constant-time Bearer token verification. Loopback Whisper rejects redirects, disables proxies, and accepts literal `127.0.0.1` or `::1` only.

See [docs/DESIGN.md](docs/DESIGN.md) for the full technical design.

---

## License

MIT License. See [LICENSE](LICENSE).
