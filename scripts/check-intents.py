#!/usr/bin/env python3
"""Run Vohyce's intent regressions against Apple Intelligence without launching apps."""

import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile


CASES = [
    ("open cmax and tell claude to fix the failing tests", ("claudeTask",), "fix the failing tests"),
    ("Can you open a new C Max window with Claude and ask it to tell me what's happening?", ("claudeTask",), ""),
    ("open claude", ("claudeTask",), ""),
    ("can you open chrome", ("openApp",), "Google Chrome"),
    ("open whatsapp", ("openApp",), "WhatsApp"),
    ("in sample tools add a version flag", ("claudeTask",), "sample-tools"),
    ("why is the worker queue stuck", ("claudeTask",), ""),
    ("open chrome and then ask claude to review my latest PR", ("openApp", "claudeTask"), "review my latest PR"),
    ("open chrome and find me flights to melbourne next friday", ("appTask",), "Google Chrome"),
    ("put coffee with Alex in my calendar tomorrow at 10am", ("calendarEvent",), "Coffee with Alex"),
    ("whatsapp Jamie saying running five minutes late", ("whatsappMessage",), "Jamie"),
    ("open spotify", ("openApp",), "blocked:"),
    ("open terminal", ("openApp",), "Open Terminal"),
    ("in terminal ask Claude to explain this repo", ("claudeTask",), "Claude via Terminal"),
    ("open ghosty and ask Claude to explain this repo", ("claudeTask",), "Claude via Ghostty"),
    ("ask Codex to explain this repo", ("claudeTask",), "Codex via"),
    ("ask Claude Code: explain this repo", ("claudeTask",), "Claude via"),
    ("in terminal ask Cursor Agent to explain this repo", ("claudeTask",), "Cursor via Terminal"),
    ("ask ChatGPT to explain this repo", ("appDictation",), "Type in ChatGPT"),
    ("ask My Assistant to explain this repo", ("claudeTask",), "My Assistant via"),
    ("type in Google Chrome: O'Brien & test", ("appDictation",), "O'Brien & test"),
    ("choose menu in WhatsApp: View > Actual Size", ("appMenu",), "View > Actual Size"),
]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cue", nargs="?", default=".build/debug/Vohyce")
    args = parser.parse_args()
    cue = Path(args.cue).resolve(strict=True)
    failures = 0
    with tempfile.TemporaryDirectory(prefix="cue-intents-") as directory:
        root = Path(directory)
        (root / "sample-tools").mkdir()
        config = root / "config.json"
        config.write_text(json.dumps({
            "defaultProject": directory,
            "projectRoots": [directory],
            "aiSurfaces": {"My Assistant": {"command": "my-assistant"}},
        }))
        environment = dict(os.environ, VOHYCE_CONFIG_PATH=str(config))
        for phrase, expected_kinds, expected_text in CASES:
            try:
                output = subprocess.check_output(
                    [cue, "--dry-run", phrase], env=environment, text=True, timeout=45
                )
            except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
                failures += 1
                print(f"FAIL {phrase}\n{error}", flush=True)
                continue
            kinds = tuple(line[2:].split(":", 1)[0] for line in output.splitlines() if line.startswith("- "))
            passed = kinds == expected_kinds and expected_text.casefold() in output.casefold() and "model error" not in output
            failures += not passed
            print(f"{'PASS' if passed else 'FAIL'} {phrase}", flush=True)
            if not passed:
                print(output.rstrip(), flush=True)
    print(f"{len(CASES) - failures}/{len(CASES)} passed")
    return bool(failures)


if __name__ == "__main__":
    raise SystemExit(main())
