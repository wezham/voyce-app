# Vohyce

<img src="Assets/AppIcon.png" width="96" height="96" alt="Vohyce app icon">

Vohyce is a macOS menu-bar app for opening apps, dictating text, and asking AI assistants by voice. Speech recognition and intent parsing run on your Mac. The assistant you choose handles its own sign-in and processing.

## Install

1. Download the Apple Silicon disk image from [GitHub Releases](https://github.com/wezham/voyce-app/releases).
2. Open the disk image, drag **Vohyce** to **Applications**, then launch the copied app. Look for the waveform in your menu bar.
3. The first release is ad-hoc signed. If macOS blocks the downloaded app, attempt to open it once, then go to **System Settings → Privacy & Security** and choose **Open Anyway** for Vohyce. Check the release checksum before approving.
4. Allow microphone access when prompted. Hold **Control–Option–Space**, say “open my calendar,” and release.

Requires Apple Silicon and macOS 26 or later. Apple Intelligence enables natural-language intent parsing. Explicit commands such as “ask Codex to explain this repo” can still route when the model is unavailable. Install and sign in to the AI CLI you want to use. Terminal is built in, with optional cmux and Ghostty support.

To verify your download, run `shasum -a 256 ~/Downloads/Vohyce-0.2.0-arm64.dmg` and compare the result with the release's `.sha256` file.

## Use

- **Tap `⌃⌥Space`**, speak, tap again to send. Or **hold** it and release to send.
- Type in the box while it listens to fix the transcript, then press ⏎. Esc cancels.
- Menu bar (waveform icon) > **Type a command…** for keyboard only.

| Say | Vohyce does |
| --- | --- |
| "open cmax and tell claude to fix the flaky login test" | new cmux workspace in the default project, runs `claude 'fix the flaky login test'` |
| "in sample tools add a version flag" | starts the configured LLM in the matching project |
| "open claude" | starts the configured LLM CLI in the default terminal host |
| "in Terminal ask Claude to explain this repo" | starts the CLI in macOS Terminal and passes the task |
| "open Ghostty and ask Claude to explain this repo" | starts the CLI in Ghostty and passes the task |
| "type in Google Chrome: test query" | inserts the text in the focused editable field without submitting |
| "choose menu in Google Chrome: View > Actual Size" | invokes the named macOS menu item |
| "open chrome" | opens Google Chrome |
| "open github dot com slash wezham" | opens the URL in Chrome |
| "search for swift speech analyzer docs" | Google search in Chrome |
| "open chrome and find flights to melbourne next friday" | opens Chrome and hands the task to Claude Code with its Chrome integration |
| "in whatsapp mute the family group" | opens WhatsApp and hands the task to the LLM CLI and its configured app interaction tools |
| "whatsapp Jamie saying running five minutes late" | opens a WhatsApp draft to Jamie (number from Contacts). You press send |
| "put coffee with Alex in my calendar tomorrow at 10" | adds the event to your default calendar, then opens Calendar |
| "open my calendar" / "open whatsapp" | opens the app |
| anything else | goes to the configured default assistant |

## Allowed apps

The on-device model uses `allowedApps` to interpret abbreviations and sound-alikes. With `["*"]`, it uses discovered apps. For recurring transcription errors, add an `appAliases` entry. “C marks” already maps to cmux.

Vohyce only opens or acts in apps listed in `allowedApps` (default: cmux, Terminal, Ghostty, Google Chrome, Calendar, WhatsApp). Anything else is refused in the HUD, e.g. "Spotify isn't in allowedApps". The terminal host and any app named in an LLM task must both be allowed. Use `["*"]` to allow every app.

When Claude acts in an app, its prompt says to touch only that app and to ask before sending, posting, buying or deleting anything. Claude Code's own permission settings still apply.

Vohyce opens a closed app before handing off the task. For direct typing and menu commands, enable Vohyce in System Settings > Privacy & Security > Accessibility (called Device Control and Data Access on some macOS 27 versions). Typing requires a focused field that supports editing through Accessibility. Menu commands require the app to expose the named item through its macOS menu bar.

For broader app tasks, install and configure the tools your LLM CLI needs. Claude in Chrome requires its Chrome extension and connection. WhatsApp drafts use the native WhatsApp link and Contacts permission for recipient lookup. Other WhatsApp tasks need an app interaction tool.

If the on-device model is off, explicit Terminal and Ghostty routes and the colon forms for typing and menus still work. Other requests go to the configured LLM CLI verbatim.

## Changing the shortcut

Menu bar > **Settings…**, click the shortcut field, press the keys you want. Any key works, with or without modifiers (F19 alone is fine). A single modifier works too: press and release Right ⌃ (or Right ⌥, Right ⌘, fn...) on its own. No permission needed. Vohyce ignores the key when you use it in a shortcut like ⌃C. Decisions are logged to `~/Library/Logs/Vohyce.log`. It saves straight away, then checks:

- **macOS shortcuts** (Spotlight, screenshots, input sources...): warns and asks before using one.
- **Menu shortcuts in running apps** (e.g. ⇧⌘P is cmux's Command Palette): listed as a heads-up. Needs Accessibility permission (the Allow… link).
- **Bare typing keys** (a letter on its own): warns that it fires whenever you type it.
- **Other apps' global hotkeys** (Raycast, Alfred...): macOS gives no way to see these, so the field asks you to press the new shortcut once and turns green if Vohyce received it.

`Vohyce --check-hotkey cmd+shift+p` runs the same checks from the terminal.

## Config

`~/.config/cue/config.json` retains settings from earlier releases (written with defaults on first run; menu > Reload config after editing):

- `hotkey`: e.g. `ctrl+option+space`, `cmd+shift+;`, `f19` (easier to set in Settings)
- `defaultProject`: where the AI CLI starts when you don't name a project
- `projectRoots`: every folder under these is a project you can name out loud
- `projectAliases`: extra spoken names, e.g. `{"mono": "~/github/monorepo"}`
- `allowedApps`: see above
- `appAliases`: what speech hears vs the app name, e.g. `"cmax": "cmux"` (added to the built-in ones)
- `vocabulary`: words the speech model should expect
- `terminalHost` chooses `auto`, `cmux`, `Terminal`, or `Ghostty`. In `auto`, Vohyce prefers cmux and can fall back to Terminal if cmux is unavailable before submitting the task. For an explicit cmux request, enable Automation mode in cmux Settings > Automation and restart cmux.
- Vohyce reuses what is already open. In cmux it adds a tab to the workspace already open in the project. In Terminal it runs the task in an idle tab, preferring one already in the project. In Ghostty 1.3 or later it opens a tab in the window already in the project, or the front window. Say “new window” or “new workspace” to start fresh. Terminal and Ghostty need Automation permission for this. Without it, Vohyce opens a new window.
- `claudeCommand` is the shell command for your LLM CLI, such as `claude` or the absolute path to `codex`. Vohyce passes the prompt as one final argument.
- `appTaskArguments` maps app names to extra CLI arguments, with `"*"` as an optional fallback. For example, `{"Google Chrome": ["--chrome"]}` enables the Chrome integration for Claude Code. Vohyce uses that flag by default when the command is `claude`.
- `cmuxBinary`, `browser`, `locale`, `dismissDelay`

## Build

Needs macOS 26+ with Apple Intelligence on. Command Line Tools are enough (no Xcode):

```sh
./scripts/install.sh      # builds ~/Applications/Vohyce.app, signs it ad hoc, launches it
.build/debug/Vohyce --dry-run "open chrome and ask claude to review my PR"   # check intent parsing with no mic
```

Use **Open at login** from the menu bar to opt in. Ad-hoc signing means macOS may ask for microphone access again after a rebuild.

Run `python3 scripts/check-intents.py` after `swift build` to check voice intent routing with an isolated config. The checks use Apple Intelligence and only print action plans.

## Choose an AI by voice

Say “ask Codex to explain this repo,” “in Terminal ask Claude to review this change,” or “in Ghostty ask Cursor Agent to explain this function.” Vohyce uses the named CLI with your selected terminal host. The built-in commands are `codex`, `claude`, and Cursor's `agent chat`. Each CLI needs its own installation and sign-in.

“Ask ChatGPT to explain this” opens the ChatGPT app and drafts the prompt in its focused editor. Desktop AI apps need permission in Vohyce's `allowedApps` and macOS Accessibility, plus a focused text field that supports Accessibility editing. You submit the draft.

Add or override named surfaces in `aiSurfaces` in Vohyce's config. Reload config from the menu after editing. A `command` receives the prompt as its final argument. An `app` receives the prompt as a draft.

```json
{
  "aiSurfaces": {
    "Local Assistant": {"command": "my-local-assistant"},
    "Work Assistant": {"app": "Work Assistant"}
  }
}
```

## License

Vohyce is available under the [MIT License](LICENSE).

## Contributing

See the [contribution guide](CONTRIBUTING.md) for build instructions, tests, and the PR process. Report security vulnerabilities using the [security policy](SECURITY.md).

## Spoken replies

Vohyce uses wording to choose whether to speak. Check the plan with `--dry-run`.

- “Ask Codex why the tests failed” speaks the final answer.
- “Ask Codex to fix the tests” starts the usual interactive task silently.
- “Open Chrome and tell me when done” adds a spoken confirmation.
- “Ask Codex why the tests failed, text only” keeps the reply in the terminal.

Spoken questions use one-shot CLI output from `codex exec`, `claude -p` or
`agent -p`. The terminal shows the full answer. Vohyce uses Apple Intelligence to speak a
one-sentence recap of up to 20 words. If it cannot produce a suitable recap,
you hear a short status instead. Custom commands
without a supported output mode require text-only requests.

Speech uses enhanced voices for the configured locale, preferring Australian
Voice 2 for en_AU. If the app cannot see an enhanced voice, it tries the
Swift interpreter from the Xcode Command Line Tools. If neither can access
one, playback reports an error.

### Hear a cmux agent recap

With cmux running and the agent's terminal active in its workspace, say
“Go to cmux and tell me what the agent working on Paper Kite did as a summary.”

Vohyce matches a unique workspace title or current folder name such as
`paper-kite`. It reads up to 120 recent terminal lines and summarizes the last
4,500 characters locally with Apple Intelligence. Earlier work may be missing.
The command sends no input to the agent.

```sh
.build/debug/Vohyce --run "cmux summarize what the agent on Paper Kite did"
```

## Local questions and notification monitoring

Ask “What apps are running?”, “What tabs are open in Chrome?”, “Is Terminal
busy?”, “What files are selected in Finder?” or “When is my next meeting?”
These commands use local app data. Add Finder to `allowedApps` before using it.
macOS may ask for Automation, Accessibility or full Calendar access. Selected
text and notification content can be spoken aloud.

Choose **Connect cmux notifications…** in the installed app's menu to add a
hook to `~/.config/cmux/cmux.json` and enable announcements, including for
agents started outside Vohyce. If you already have custom notification
settings, append this object to `notifications.hooks` yourself, substituting
the absolute path to your installed executable, then say “Monitor cmux
notifications”.

```json
{
  "id": "vohyce",
  "command": "'/Users/yourname/Applications/Vohyce.app/Contents/MacOS/Vohyce' --cmux-hook"
}
```

- “Monitor Chrome notifications” enables best-effort reading of visible
  banners via Accessibility. Hidden previews and unsupported layouts may be
  missed. Apps with their own hooks can pipe text to the installed executable
  with `--notify "Google Chrome"`, replacing the app name as appropriate.
- “Let me know when the agent working on Paper Kite finishes” creates a
  one-time watch. Without a connected hook, watches poll cmux notifications
  and require cmux Automation access. A matching notification must arrive.
- “What are you monitoring?” lists active watches. “Stop monitoring” cancels
  watches and clears persistent notification subscriptions. To disconnect
  the hook entirely, remove its entry from the cmux file.

The menu bar app groups incoming notifications in five-second windows and
skips identical events within a window. Subscriptions persist in
`spokenNotifications`. One-time watches end on quit.

Spoken Codex requests outside Git worktrees use
`exec --skip-git-repo-check --sandbox read-only`. Reusing a terminal tab
doesn't resume a previous Codex conversation.

Run `swift build` followed by `bash scripts/check-context.sh` for controlled
checks. Add `--speech` to exercise playback with simulated notifications.

### How Vohyce decides what to announce

Apple Intelligence reviews each five-second notification batch locally and
can stay silent for routine activity. Vohyce prioritizes approvals, failures
and explicitly requested alerts. If the model is unavailable or declines to
answer, only priority alerts get a short fallback. The model sees at most
12 notices per batch, with priority items first.

For a vague cmux completion such as “Done”, Vohyce can include recent output
from the workspace and surface IDs supplied by the hook (up to 24 lines,
750 characters each, two surfaces per batch). This requires cmux read access.
If unavailable, it uses the notification alone. Speech may disclose private
information to people nearby. No notification is sent to an external assistant.

Run `bash scripts/check-context.sh --model` with Apple Intelligence enabled
to check local triage using synthetic notifications and terminal output.

### Monitor Codex across local apps

Say “Monitor Codex notifications” to follow new completed turns in
`~/.codex/sessions` across local Codex clients. This is a separate opt-in
from cmux and covers all projects. Say “Stop monitoring Codex notifications”
to turn it off. Sessions that do not write local completion records are
unavailable to this monitor.

For single Codex turns the on-device model uses up to 3,600 characters from
the beginning and end of the final answer. It retries once if the recap
fails length or copying checks. A batch of simultaneous turns can include
multiple short sentences. The cmux listener also follows Codex Stop events
when available and combines matching reports within the five-second batch.
