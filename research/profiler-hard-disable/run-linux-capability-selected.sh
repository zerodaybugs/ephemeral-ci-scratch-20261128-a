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

replacements = [
    (
        '''if [[ "$(dotnet --version)" != "$sdk" ]]; then
''',
        '''cd "$root"

if [[ "$(dotnet --version)" != "$sdk" ]]; then
''',
        1,
        "SDK-selection",
    ),
    (
        '''  src/coreclr/vm \\
  src/coreclr/vm/eventing/eventpipe
''',
        '''  src/coreclr/vm \\
  src/coreclr/vm/eventing/eventpipe \\
  src/native/minipal
''',
        1,
        "minipal sparse checkout",
    ),
    (
        '''coreclr_inc="$src/src/coreclr/inc"
''',
        '''coreclr_inc="$src/src/coreclr/inc"
native_root="$src/src/native"
''',
        1,
        "native include root",
    ),
    (
        '''g++ -std=c++20 -fPIC -shared -pthread -ldl -DSOS_INCLUDE \\
''',
        '''g++ -std=c++20 -fPIC -shared -pthread -ldl -DSOS_INCLUDE \\
  -DHOST_AMD64 -DHOST_64BIT -DTARGET_AMD64 -DTARGET_64BIT \\
  -DHOST_UNIX -DTARGET_UNIX -DPLATFORM_UNIX -DFEATURE_PAL -DPAL_STDCPP_COMPAT \\
''',
        1,
        "Linux x64 CoreCLR compile definitions",
    ),
    (
        '''  -I"$native_src" -I"$prebuilt" -I"$pal_rt" -I"$pal_inc" -I"$coreclr_inc" \\
''',
        '''  -I"$native_src" -I"$prebuilt" -I"$pal_rt" -I"$pal_inc" -I"$coreclr_inc" -I"$native_root" \\
''',
        1,
        "native include flag",
    ),
]

for needle, replacement, count, label in replacements:
    if needle not in text:
        raise SystemExit(f"{label} patch anchor missing")
    text = text.replace(needle, replacement, count)

profiler_line = '''      DOTNET_EnableDiagnostics_Profiler="$profiler_diag" \\
'''
debugger_lines = '''      DOTNET_EnableDiagnostics_Profiler="$profiler_diag" \\
      DOTNET_EnableDiagnostics_Debugger="0" \\
'''
if text.count(profiler_line) != 2:
    raise SystemExit(f"expected 2 profiler environment anchors, found {text.count(profiler_line)}")
text = text.replace(profiler_line, debugger_lines)

target.write_text(text)
PY

trap 'rm -f "$patched_script"' EXIT
exec bash "$patched_script" "$@"
