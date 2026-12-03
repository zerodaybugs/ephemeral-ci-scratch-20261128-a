#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source_script="${script_dir}/run-linux-capability.sh"
patched_script="${script_dir}/.run-linux-capability-selected.tmp.sh"

python3 - "$source_script" "$patched_script" <<'PY'
from pathlib import Path
import sys

source = Path(sys.argv[1])
target = Path(sys.argv[2])
text = source.read_text()
needle = '''if [[ "$(dotnet --version)" != "$sdk" ]]; then
'''
replacement = '''cd "$root"

if [[ "$(dotnet --version)" != "$sdk" ]]; then
'''
if needle not in text:
    raise SystemExit("SDK-selection patch anchor missing")
target.write_text(text.replace(needle, replacement, 1))
PY

trap 'rm -f "$patched_script"' EXIT
exec bash "$patched_script" "$@"
