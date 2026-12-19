# Glider Design Document

Glider separates desktop perception, on-device CoreML voice recognition, batched action execution, real-time live sessions, and human safety controls inside one native Swift 6.2 macOS application. It uses `FluidAudio` (with minimal `traits: []`) for offline Parakeet TDT v3 CoreML transcription and Silero VAD utterance segmentation, alongside Apple's macOS 26 `DictationTranscriber` (`SpeechAnalyzer`) and `CustomWords` vocabulary post-processing.

A user or MCP client requests an observation, a visual annotation, a decision, or an ordered batch of desktop actions. Glider resolves targets locally, checks Egress Disclosure, Privacy Shield, Execution Mode, and SafetyGate rules, executes the step, records local Six-Clock timing telemetry, and returns structured state. The user keeps hardware-level override control through a listen-only `CGEventTap`.

---

## 1. System Architecture

```mermaid
flowchart LR
    subgraph Entry["Entry Surfaces"]
        POP["Menu Bar Popover & Onboarding"]
        CB["CommandBar (Ctrl+Option+T)"]
        VE["VoiceEngine (PTT & Continuous)"]
        MCP["MCPServer (--mcp) & MCPHTTPServer (--mcp-http)"]
    end

    subgraph Control["Control, Planning, and Live Sessions"]
        AC["AppController"]
        LCR["LocalCommandRouter"]
        CCR["ClaudeCodeRunner & CodexPlanRunner"]
        DMC["DirectModelClient (10 Providers + Streaming)"]
        LSM["LiveSessionManager (WebSocket Live)"]
        DEC["DecisionEngine"]
        IPC["IPCServer (AF_UNIX 0600 + LOCAL_PEERTOKEN)"]
    end

    subgraph Core["Perception and Execution"]
        SS["ScreenStream (ScreenCaptureKit + Private Mode)"]
        AX["AccessibilityTree (AXUIElement)"]
        OCR["OCREngine (Apple Vision)"]
        ER["ElementResolver"]
        CG["CommandGrammar & CoordinateGrid"]
        BE["BatchExecutor (4 Modes)"]
        ID["InputDriver & SystemActions"]
        AJ["ActionJournal"]
        TC["TelemetryClock (Six Clocks)"]
    end

    subgraph Safety["Safety, Audio, Stores, and HUD"]
        ED["EgressDisclosure & ReadinessReporter"]
        PS["PrivacyShield"]
        SG["SafetyGate"]
        HG["HardwareGuard (CGEventTap)"]
        SEG["SpeakerEchoGuard (CATapDescription + vDSP)"]
        TTS["SpeechSynthesizer"]
        ST["AppNotesStore & TaskAndHistoryStore"]
        HUD["OverlayCanvas & StatusPill"]
    end

    POP --> AC
    CB --> AC
    VE --> SEG --> VE --> AC
    MCP --> IPC --> AC
    AC --> LCR
    AC --> ED
    AC --> CCR
    AC --> DMC
    AC --> LSM
    DMC --> CG --> BE
    LSM --> BE
    MCP --> DEC
    LCR --> BE
    SS --> PS
    AX --> PS
    OCR --> PS
    PS --> ER --> BE
    BE --> SG --> HUD
    SG --> ID --> AJ
    HG --> BE
    BE --> TC
    AC --> ST
    AC --> TTS
```

### Component Map

| Subsystem | Source file | Responsibility |
|---|---|---|
| Entry point | `Sources/GliderApp/main.swift` | GUI app, `--mcp`, `--mcp-http`, `--doctor`, `--models`, `--replay`, `--bench`, `--notes`, `--readiness`, `--text` |
| App controller | `Sources/GliderCore/UI/AppController.swift` | Menu bar popover and context menu, Push-to-Talk, onboarding, command routing, IPC startup |
| Runtime state | `Sources/GliderCore/Core/RuntimeState.swift` | Observable UI state, validated annotations, reply card TTL, speech stop on takeover |
| Shared models | `Sources/GliderCore/Core/Types.swift` | 4 ExecutionModes, 10 BrainModes, LiveProvider, SpeechBackend, PointerTolerance, PrivacyCaptureScope, Actions |
| Command grammar | `Sources/GliderCore/Brain/CommandGrammar.swift` | Line-by-line directive parser, `0..1000` / pixel / logical `CoordinateGrid`, `StreamLineBuffer` truncation guard |
| Multi-provider client | `Sources/GliderCore/Brain/DirectModelClient.swift` | Streaming SSE across 10 providers, offline Demo planner, single transient retry, key-scrubbed errors |
| Local CLI runners | `Sources/GliderCore/Brain/{ClaudeCodeRunner,CodexPlanRunner}.swift` | Sandboxed local `claude` and `codex exec` runners with process-group termination |
| Live sessions | `Sources/GliderCore/Brain/LiveSessionManager.swift` | Native `URLSessionWebSocketTask` for Gemini Live, Gemini Duplex barge-in, OpenAI Realtime, Demo Live |
| Decision engine | `Sources/GliderCore/Brain/DecisionEngine.swift` | Offline heuristic floor plus fail-closed structured JSON remote deciders |
| Local router | `Sources/GliderCore/Brain/LocalCommandRouter.swift` | Zero-latency app/URL/folder launch, tiling, 15 s scroll memory, bilingual English/Spanish browser hotkeys |
| MCP stdio & HTTP | `Sources/GliderCore/Bridge/{MCPServer,MCPHTTPServer}.swift` | 13 JSON-RPC `2024-11-05` tools and strict `127.0.0.1` constant-time Bearer HTTP bridge |
| Unix IPC | `Sources/GliderCore/Core/IPCBridge.swift` | Same-user `AF_UNIX` transport with `LOCAL_PEERTOKEN` and `LOCAL_PEERUID` peer checks |
| Stores & telemetry | `Sources/GliderCore/Core/{AppNotesStore,TaskAndHistoryStore,TelemetryClock}.swift` | 0600 per-app notes, monotonic task IDs, searchable history, Six-Clock JSONL replay |
| Egress & readiness | `Sources/GliderCore/Security/EgressDisclosure.swift` | Consent signature, live egress badge, `readiness.json`, rotating `glider.log`, scrubbed diagnostic report |
| Screen capture | `Sources/GliderCore/Vision/ScreenStream.swift` | `ScreenCaptureKit` stream, vault exclusions, and Private Single-App Mode filter |
| Vision & diff | `Sources/GliderCore/Vision/{OCREngine,FrameRenderer,FrameDiff}.swift` | Apple Vision OCR, opaque secret masks, Set-of-Marks badges, regional dHash change detection |
| Accessibility | `Sources/GliderCore/Motor/AccessibilityTree.swift` | `AXUIElement` snapshots, private-app capture, element focus, `Cmd+A` whole-field selection verify |
| Grounding & motor | `Sources/GliderCore/Motor/{ElementResolver,BatchExecutor,InputDriver,SystemActions,ActionJournal}.swift` | 3-tier grounding, 4 execution modes, tracked held keys/buttons, localized app launch, undo journal |
| Hardware guard | `Sources/GliderCore/Motor/HardwareGuard.swift` | Listen-only `CGEventTap`, Push-to-Talk hold, single-`Esc` clear, `Esc x2` / `Opt+Esc` stop, Assistive tolerance |
| Privacy & SafetyGate | `Sources/GliderCore/Security/{PrivacyShield,SafetyGate,KeychainStore}.swift` | Secret redaction and scrubbing, hard-blocks, always-ask `Cmd+Q`/`W`, `mailto:` checks, Keychain slots |
| Voice & audio | `Sources/GliderCore/Audio/{VoiceEngine,ParakeetEngine,CustomWords,LocalWhisperClient,SpeakerEchoGuard,SpeechSynthesizer,SoundFeedback}.swift` | On-device Parakeet TDT v3 + Silero VAD (`FluidAudio`), macOS 26 `DictationTranscriber`, `CustomWords`, PTT finalization, strict loopback Whisper, own-PID-excluded `CATapDescription` echo gate, synthesized harmonic PCM cues with mic suppression, optional TTS |
| HUD & UI | `Sources/GliderCore/UI/{GliderGlassSurface,OverlayGeometry,OverlayCanvas,ScreenPenOverlay,StatusPill,PopoverView,OnboardingView,SettingsView,ShortcutRecorderView,CommandBar}.swift` | Adaptive Liquid Glass / vibrancy surfaces, unified non-activating text/voice bottom pill with type-over and `Cmd+V` image paste, anchored grow-upward step/reply and blocker cards, swooping action-aware ghost cursor, animated curved ink overlays, interactive Screen-Pen capture over redacted frames, inline model test, and 3-step onboarding with live zero-permission preview |

---

## 2. Four Execution Modes

Every action batch enters `BatchExecutor` with a resolved `ExecutionMode`:

1. **Guide (`guide`)**: Strictly read-only. Every mutating or input operation (`click`, `type`, `key`, `scroll`, `drag`, `openApp`, `openURL`, `axSetValue`, `menu`, `tileWindow`) is rejected before any OS call. Only visual annotations (`annotate`, `point`, `clearAnnotations`, `inspect`, `say`, `done`) execute. Clicking alongside Glider in Guide mode does not trigger human takeover.
2. **Dry-run (`dry-run`)**: Evaluates SafetyGate and renders target preview highlights on `OverlayCanvas`, recording `.dryRunPlanned` outcomes while posting zero synthetic pointer or keyboard events.
3. **Background (`background`)**: Prefers Accessibility operations (`AXPress`, `AXSetValue`, `focusElement`) inside the target app so the user pointer stays undisturbed. Human activity in other applications does not trip takeover. Before any `Cmd+A` Delete sequence, `AccessibilityTree.verifySelectionCoversWholeField` checks that the selection matches the active text field.
4. **Drive (`drive`)**: Requires explicit `allowDriveMode` opt-in. Posts synthetic `CGEvent` input tagged with `0x474C_4452_5359_4E43` so `HardwareGuard` distinguishes agent input from physical human input.

---

## 3. Three-Tier Grounding and Coordinate Grids

Glider resolves targets in deterministic priority order:

1. **Numbered snapshot element (`#N` + `snapshot_id`)**: Verifies the exact AX element generation before acting; stale snapshots hold cleanly instead of clicking the wrong control.
2. **Accessibility tree (`AXUIElement`)**: Matches label, role, and optional `near` landmark.
3. **Apple Vision OCR**: Matches on-screen text bounding boxes while skipping secure password field rects.
4. **Coordinate grid conversion (`CoordinateGrid`)**:
   - Logical screen points (`(x, y)`)
   - Screenshot pixel coordinates scaled to logical display bounds
   - `0..1000` normalized coordinates (auto-selected for `qwen3-vl`, `qwen3.5`, `holo3`, and `gemini` vision models)

During SSE streaming, `StreamLineBuffer` emits complete lines immediately and drops any incomplete trailing line when the provider stops due to `max_tokens` or `length` truncation.

---

## 4. Security and Privacy Boundaries

### Privacy Shield and Private Single-App Mode

- Password vault apps (1Password, Bitwarden, Keychain Access, KeePassXC, Dashlane, LastPass, Proton Pass, plus user-configured exclusions) are excluded from `ScreenCaptureKit` capture at the OS compositor boundary.
- `PrivacyShield` detects API keys, bearer tokens, JWTs, PEM private keys, SSNs, and Luhn-valid payment cards across single-line and multi-line wrapped OCR text, drawing opaque masks before JPEG encoding.
- `OverlayAnnotation.validated(within:secureRects:)` drops any annotation that overlaps a secure password field and clamps geometry to the active display bounds.
- In Private Single-App Mode, `ScreenStream` builds `SCContentFilter(display:including:[targetApp], exceptingWindows:[])`. If the selected app has no visible window, capture throws `privateAppNotVisible` and never falls back to full-display capture. `SafetyGate` hard-blocks any action targeting a different bundle ID.

### OS SafetyGate

- **Hard-blocked (never approvable)**: Protected system authorization dialogs, vault apps, secure input fields, Lock Screen (`Ctrl+Cmd+Q`), Log Out (`Shift+Cmd+Q`), Force Quit (`Opt+Cmd+Esc`), catastrophic or obfuscated shell commands (`rm -rf /`, `curl | sh`, `curl | python`, `base64 -d | sh`, `eval $()`, ANSI-C hex escapes), `mailto:` links with unsupported parameters or while in Private Mode, and cross-app actions in Private Single-App Mode.
- **Always ask (ignores `confirmDestructive == false` and session remember)**: `Cmd+Q` (Quit App) and `Cmd+W` (Close Window/Tab).
- **Interactive confirmation**: Destructive UI buttons (`Delete`, `Remove`, `Reset`, `Format`, `Erase`), `OK`/`Confirm` buttons inside destructive dialogs, outbound messaging/email sends, and validated `mailto:` URLs. Interactive approval buttons enforce a 250 ms pre-click debounce to prevent synthetic or accidental click-through.

### Hardware Guard and Held-Input Cleanup

- `HardwareGuard` installs a listen-only `CGEventTap`. Physical mouse motion or key presses during active agent execution trigger human takeover and latch a pause state that only explicit user resume clears.
- `PointerTolerance.assistive` raises motion thresholds (54 pt / 110 ms, 72 pt drift limit) over `.standard` so mild hand tremor does not cancel batches while deliberate movement still takes over.
- `InputDriver` tracks every active `holdKey` and `holdMouse` call and releases all held keys and buttons on stop, takeover, or app termination.

### Egress Disclosure and Local Network Isolation

- `EgressDisclosure` computes every external destination (Planner, Decision Backend, Voice STT, Live Mode, Pointer Lane) and produces a `consentSignature`. External requests fail closed until the user accepts the current signature.
- `DirectModelClient` refuses cleartext `http://` or `ws://` for non-loopback endpoints.
- `LocalWhisperClient` accepts literal `127.0.0.1` or `::1` URLs only, disables system proxies, rejects HTTP redirects, and sends zero `Authorization` headers.
- `MCPHTTPServer` binds strictly to `127.0.0.1` (refusing `0.0.0.0` or LAN hosts) and requires `GLIDER_MCP_TOKEN` verified in constant time.

---

## 5. Six-Clock Local Telemetry

`TelemetryClock` writes local JSONL records (`0600` permissions) under `~/Library/Application Support/Glider/runs/` measuring six intervals per step:

1. `observationMs`: Screen capture, AX snapshot, OCR, and Privacy Shield redaction
2. `transportMs`: Request serialization and network round-trip overhead
3. `inferenceMs`: Model planning or decision latency
4. `dispatchMs`: SafetyGate check and input dispatch
5. `appResponseMs`: Target app settle / visual change latency
6. `feedbackMs`: HUD overlay and status feedback update

Run `Glider --replay` to inspect per-step timings with `p50` and `p95` summaries. No telemetry leaves the Mac.

---

## 6. Adaptive Glass HUD, Ghost Cursor, and Screen-Pen

- **Zero idle windows**: All floating panels (`StatusPill`, `ReplyPanelController`, `OverlayCanvas`, `AgentCursorOverlayController`, and `ScreenPenOverlayController`) close and order out when idle. Active pill, reply, blocker, and confirmation bounds stay registered with `HardwareGuard.setProtectedOverlayFrame` so clicking Glider controls never triggers false human takeover.
- **Unified non-activating bottom pill**: `StatusPill` uses a non-activating keyable `NSPanel` (`becomesKeyOnlyIfNeeded = true`) that accepts typing, type-over from finished states, and `Cmd+V` image paste without calling `NSApp.activate`. A tap (< 0.35 s) on the primary shortcut focuses typing; holding (>= 0.35 s) runs Push-to-Talk.
- **Anchored step, reply, and blocker cards**: `ReplyPanelController` anchors directly above the bottom pill, shows a `PrivacyShield`-redacted thumbnail when vision ran, displays a collapsible live step checklist from `BatchExecutor`, and renders one-click recovery actions when a blocker occurs. During active Voice Mode with silent speakers, `SafetyGate.evaluateGuardedVoiceDecision` accepts exact short spoken confirmation (`"yes"` / `"approve"` or `"no"` / `"deny"` / `"cancel"`) only after a 0.60 s debounce while keeping `Deny` (`Esc`) as the default.
- **Action-aware swooping ghost cursor and curved ink**: `AgentCursorOverlayController` animates smooth cubic-eased curved swoops (disabled under Reduce Motion), displays edge-flipping sanitized action chips (`"Typing"` only for text input, never typed characters), draws a 55% opacity dashed ghost cursor in `Background` mode, and highlights target rects before clicks. `OverlayCanvas` draws curved Bezier arrows and midpoint-smoothed freehand ink with dual contrast shadows.
- **Synthesized harmonic audio cues**: `SoundFeedback` synthesizes harmonic PCM chimes in memory through `AVAudioEngine` and calls `VoiceEngine.suppressMicForCue` before playback so cues never trigger VAD or false transcripts.
- **Screen-Pen mode**: Selecting the `Pen` button opens an interactive crosshair overlay on demand. Confirming hides the pen window, captures through `ScreenStream` and `PrivacyShield` redaction (preserving vault exclusions, Private Single-App Mode, and OCR secret masking), composites the drawn strokes onto the redacted JPEG, and attaches the result to the pill or active `LiveSessionManager`.
