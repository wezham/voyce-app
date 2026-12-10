# Contributing to Vohyce

Open an issue for bugs or feature ideas. For larger changes, discuss the approach in an issue before opening a pull request.

## Build and test

You’ll need an Apple Silicon Mac running macOS 26 or later and Xcode Command Line Tools. Install the tools with `xcode-select --install`.

```sh
swift build
.build/debug/Vohyce --dry-run "ask Codex to explain this repo"
python3 scripts/check-intents.py
```

The full intent suite uses Apple Intelligence and expects the apps identified in its fixtures to be installed. Use `./scripts/install.sh` for a local app bundle. For changes to microphone, shortcuts, or Accessibility, include the steps and outcome of a manual check in your pull request.

## Open a pull request

1. Fork the repository and create a branch from `main`.
2. Keep the changes focused. Update the README when user-facing behavior changes.
3. Include what changed, why, and how you tested it. Remove personal transcripts, Contacts data, credentials, and local settings from logs or screenshots.
4. Open a PR against `main`. The maintainer, @wezham, reviews and merges changes.

Contributions to this project are distributed under the [MIT License](LICENSE).
