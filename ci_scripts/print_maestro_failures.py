#!/usr/bin/env python3
"""Print safe step context for failed Maestro flows in Xcode Cloud logs."""

import json
import re
import sys
import time
from pathlib import Path


def describe(command):
    if not command:
        return "unknown"
    name, details = next(iter(command.items()))
    selector = details.get("selector", {}) if isinstance(details, dict) else {}
    value = selector.get("idRegex") or selector.get("textRegex") or ""
    if re.search(r"https?://|token|secret|invite", value, re.IGNORECASE):
        value = "[redacted]"
    return f"{name} {value[:100]}".strip()


paths = sorted(Path(sys.argv[1]).rglob("commands*.json"))
if not paths:
    fallback = Path.home() / ".maestro" / "tests"
    paths = (sorted(path for path in fallback.rglob("commands*.json")
                    if path.stat().st_mtime >= time.time() - 7200)
             if fallback.exists() else [])
    print(f"Maestro command artifacts not found in {sys.argv[1]}; checked {fallback}")
    for directory in (Path(sys.argv[1]), fallback):
        if directory.exists():
            files = sorted(path for path in directory.rglob("*") if path.is_file())
            print(f"Maestro artifact inventory {directory}: {len(files)} files")
            for path in files[:20]:
                print(f"  {path.relative_to(directory)}")
print(f"Maestro command artifact files: {len(paths)}")

for path in paths:
    try:
        commands = json.loads(path.read_text())
    except (OSError, json.JSONDecodeError):
        continue
    if not isinstance(commands, list):
        print(f"Maestro command format at {path.name}: {type(commands).__name__}")
        continue
    commands.sort(key=lambda entry: entry.get("metadata", {}).get("timestamp", 0))
    failures = [index for index, entry in enumerate(commands)
                if entry.get("metadata", {}).get("status") == "FAILED"]
    for index in failures:
        print(f"Maestro failure context: {path.name}")
        for entry in commands[max(0, index - 4):index + 1]:
            status = entry.get("metadata", {}).get("status", "UNKNOWN")
            print(f"  {status}: {describe(entry.get('command', {}))}")
        hierarchy_files = sorted((path.parent / "screen-hierarchy").glob("*.json"))
        if hierarchy_files:
            print(f"  screen hierarchy: {hierarchy_files[-1].name}")
