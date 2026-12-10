@./README.md

# Agent Instructions: Vohyce

Vohyce is a macOS menu-bar app: press a hotkey, speak, and it runs what you said. LLM requests go to a configurable CLI in cmux, Terminal or Ghostty. Everything runs on the Mac (Apple speech model + Apple's on-device Foundation Models). There are no servers and no API keys.

## Requirements

- macOS 26 or later, Apple Silicon, **Apple Intelligence turned on** (System Settings > Apple Intelligence & Siri). Without it, every request goes to Claude word for word.
- Xcode Command Line Tools (`xcode-select --install`). Full Xcode is not needed, and the build must keep working without it.
- cmux at `/Applications/cmux.app` for cmux sessions. Terminal is built into macOS. Ghostty is optional. LLM tasks need a configured CLI such as `claude` or `codex`.

## Commands

```sh
swift build                                   # debug build
./scripts/install.sh                          # release build -> ~/Applications/Vohyce.app, ad-hoc signed, relaunched
.build/debug/Vohyce --dry-run "open chrome and ask claude to review my PR"   # parse only, prints the plan
.build/debug/Vohyce --run "open my calendar"     # parse and execute, no mic
.build/debug/Vohyce --check-hotkey cmd+shift+p   # the Settings window's conflict checks
tail -f ~/Library/Logs/Vohyce.log                # runtime log
```

There is no test target: XCTest and Swift Testing need full Xcode. Check intent changes with `--dry-run` over a set of phrasings (see "Checking a change").

## Flow

```mermaid
flowchart LR
  K[Hotkey<br/>Carbon combo or solo modifier] --> L[Listener<br/>SpeechAnalyzer, on-device]
  L -->|transcript| P[parseIntent<br/>Foundation Models, DynamicGenerationSchema]
  P -->|"[Step]"| G[collapseRouting / mergeClaudeTasks<br/>wasSpoken / reclaimOpenApp]
  G --> A{checkAllowed<br/>allowedApps}
  A -->|claudeTask / appTask| C["LLM CLI via cmux, Terminal or Ghostty"]
  A -->|appDictation / appMenu| X[macOS Accessibility]
  A -->|openApp / openURL / webSearch| W[NSWorkspace / Chrome]
  A -->|whatsappMessage| WA[whatsapp:// draft, never sends]
  A -->|calendarEvent| E[EventKit write-only]
```

## Files

| File | Holds |
| --- | --- |
| `Sources/Vohyce/App.swift` | Entry point and CLI flags, `AppDelegate` (flow state, menu bar, login item), HUD panel and view |
| `Sources/Vohyce/Speech.swift` | `Listener`: mic -> `SpeechAnalyzer`/`SpeechTranscriber`, live and final transcript |
| `Sources/Vohyce/Intent.swift` | Model instructions with examples, schema, `parseIntent`, the post-processing that fixes small-model mistakes |
| `Sources/Vohyce/Actions.swift` | `Step`/`StepKind`, `Config`, project and app resolution, allow list, every action, `vohyceLog` |
| `Sources/Vohyce/Hotkey.swift` | `HotKeyCombo`, conflict checks, Carbon bridge, `ModifierKeyMonitor`, Settings window and shortcut recorder |
| `scripts/install.sh` | Builds the `.app` bundle and its Info.plist (usage strings live here) |

Config lives at `~/.config/cue/config.json`, outside the repo. Vohyce writes defaults on first run and adds new keys after an update.

## Adding an action

1. Add a case to `StepKind` and any fields to `Step` (`Actions.swift`).
2. Add the field to `planSchema()`, add a kind description and an example to `instructions`, and read the field in `parseIntent` (`Intent.swift`).
3. Handle the case in `describe`, `appsTouched` (for the allow list) and `run`.
4. If it needs a new privacy permission, add the usage string to the Info.plist in `scripts/install.sh`.
5. Run the dry-run phrase set below and add phrasings for the new kind.

## Checking a change

Run every one of these after changing `Intent.swift`. All must still give the plan in the comment:

```sh
B=.build/debug/Vohyce
$B --dry-run "open cmax and tell claude to fix the failing tests"        # 1 claudeTask, prompt has no routing words
$B --dry-run "Can you open a new C Max window with Claude and ask it to tell me what's happening?"  # 1 claudeTask
$B --dry-run "open claude"                                               # claudeTask, empty prompt
$B --dry-run "can you open chrome"                                       # openApp Google Chrome
$B --dry-run "open whatsapp"                                             # openApp WhatsApp, not claudeTask
$B --dry-run "in sample tools add a version flag"                       # claudeTask in sample-tools
$B --dry-run "why is the worker queue stuck"                             # claudeTask only, no webSearch
$B --dry-run "open chrome and then ask claude to review my latest PR"    # openApp + claudeTask
$B --dry-run "open chrome and find me flights to melbourne next friday"  # appTask Google Chrome
$B --dry-run "put coffee with Alex in my calendar tomorrow at 10am"     # calendarEvent "Coffee with Alex"
$B --dry-run "whatsapp Jamie saying running five minutes late"         # whatsappMessage to Jamie
$B --dry-run "open spotify"                                              # blocked by allowedApps (default list)
```

## Gotchas

- **No `@Generable` macro.** Its compiler plugin ships only with Xcode. Build schemas with `DynamicGenerationSchema` and read `GeneratedContent` by property name.
- **The on-device model is small (~3B).** It splits "open cmux and tell Claude X" into a routing-only step, invents project names, and drops details. The post-processing in `Intent.swift` exists for this; don't remove it without re-running the phrase set. Claude also gets the full transcript, labelled, so dropped details still reach it.
- **`cmux workspace create --command` types into an interactive shell.** Prompts must be one line and shell-quoted (`shellQuote`).
- **Solo modifier hotkeys (Right ⌃, fn) use NSEvent global + local `flagsChanged` monitors, which need no permission.** Carbon can't register a modifier on its own. A CGEvent tap without Input Monitoring is created fine, but macOS silently sends it no events. Adding `keyDown` to any monitor makes macOS demand Input Monitoring. So chords like ⌃C are detected with `CGEventSource.counterForEventType(.keyDown)`.
- **Synthetic key events can't test chord detection.** Posted events don't move the key-down counter. Only real typing can test it.
- **Other apps' global hotkeys can't be detected.** `RegisterEventHotKey` succeeds even when another app holds the combo. Settings asks the user for a test press instead.
- **Ad-hoc signing.** Each `install.sh` produces a new signature, so macOS may ask again for microphone, Contacts or Calendar access.
- **Unified logging redacts this app's `NSLog`.** Use `vohyceLog` and read `~/Library/Logs/Vohyce.log`.
- **Project discovery** defaults to `~/Developer` and `~/github`. Set `defaultProject` and `projectRoots` in the config file for your workspace.

## Testing on a Mac someone is using

- Don't send synthetic key presses (`osascript ... key code`, CGEvent posts) while the owner is working. They go to whatever app is in front: Esc interrupts a running Claude session and Ctrl-K deletes a shell line. Use F19 or a lone Right ⌃, which do nothing elsewhere.
- To stop a listening HUD without sending what it heard, restart the app (`pkill -x Vohyce; open ~/Applications/Vohyce.app`). Don't press the hotkey again.
- Changing the hotkey for a test? Put the user's shortcut back afterwards.

## Code style

- Order each file: imports, types, constants, then implementation, with `// ── Section ──` banners.
- Comments explain why (a platform limit, a model quirk), never what the next line does.
- Prefer enums to magic strings. Name functions for the domain (`startClaudeInCmux`, `checkAllowed`).
- Keep the five-file layout. Add a file only for a new concern, not to split one up.
- User-facing text (HUD, menu, Settings) is short and plain, with no em dashes.
