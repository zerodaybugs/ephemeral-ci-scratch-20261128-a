#!/usr/bin/env bash
set -euo pipefail

lane="$1"
sdk="$2"
runtime_tag="$3"
tfm="$4"

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
root="${RUNNER_TEMP}/profiler-hard-disable-linux-capability-${lane}"
evidence="${root}/evidence"
src="${root}/runtime-src"
build="${root}/build"
victim_dir="${build}/victim"
client_dir="${build}/client"
marker_root="${root}/markers"
profiler_so="${build}/libMarkerProfiler.so"
protected_dir="/root/zdb-profiler-${GITHUB_RUN_ID}-${lane}"
protected_target="${protected_dir}/protected.txt"
user_name="zdbprof"
user_uid="22001"

rm -rf "$root"
mkdir -p "$evidence" "$victim_dir" "$client_dir" "$marker_root"

cat > "${root}/global.json" <<JSON
{
  "sdk": {
    "version": "${sdk}",
    "rollForward": "disable",
    "allowPrerelease": false
  }
}
JSON

if [[ "$(dotnet --version)" != "$sdk" ]]; then
  echo "wrong SDK: $(dotnet --version)" >&2
  exit 2
fi

dotnet --info > "${evidence}/dotnet-info.txt"
dotnet --list-sdks > "${evidence}/dotnet-list-sdks.txt"
dotnet --list-runtimes > "${evidence}/dotnet-list-runtimes.txt"
uname -a > "${evidence}/uname.txt"
setpriv --version > "${evidence}/setpriv-version.txt"
getcap --version > "${evidence}/getcap-version.txt" 2>&1 || true

if ! id "$user_name" >/dev/null 2>&1; then
  sudo useradd --create-home --uid "$user_uid" --shell /bin/bash "$user_name"
fi
user_uid="$(id -u "$user_name")"
user_gid="$(id -g "$user_name")"
printf 'user=%s\nuid=%s\ngid=%s\n' "$user_name" "$user_uid" "$user_gid" > "${evidence}/actor-account.txt"

sudo rm -rf "$protected_dir"
sudo mkdir -p "$protected_dir"
sudo chown root:root "$protected_dir"
sudo chmod 0700 "$protected_dir"
printf 'BEFORE\n' | sudo tee "$protected_target" >/dev/null
sudo chown root:root "$protected_target"
sudo chmod 0600 "$protected_target"
sudo getfacl -p "$protected_dir" "$protected_target" > "${evidence}/protected-acl.txt"

cleanup() {
  set +e
  if [[ -n "${active_pid:-}" ]]; then sudo kill -KILL "$active_pid" >/dev/null 2>&1 || true; fi
  sudo rm -rf "$protected_dir"
}
trap cleanup EXIT

git clone --depth 1 --filter=blob:none --sparse --branch "$runtime_tag" https://github.com/dotnet/runtime.git "$src" > "${evidence}/runtime-clone.stdout.txt" 2> "${evidence}/runtime-clone.stderr.txt"
git -C "$src" sparse-checkout set \
  src/tests/profiler/native \
  src/coreclr/pal/prebuilt/inc \
  src/coreclr/pal/inc/rt \
  src/coreclr/pal/inc \
  src/coreclr/inc \
  src/coreclr/vm \
  src/coreclr/vm/eventing/eventpipe
runtime_commit="$(git -C "$src" rev-parse HEAD)"
printf 'tag=%s\ncommit=%s\n' "$runtime_tag" "$runtime_commit" > "${evidence}/runtime-source.txt"

grep -n -B 8 -A 14 'EXTERNAL_EnableDiagnostics_Profiler' "$src/src/coreclr/vm/profilinghelper.cpp" > "${evidence}/source-startup-disable-check.txt"
grep -n -B 10 -A 38 'LoadProfilerForAttach' "$src/src/coreclr/vm/profilinghelper.inl" > "${evidence}/source-attach-wrapper.txt"
grep -n -B 8 -A 38 'ds_rt_profiler_attach' "$src/src/coreclr/vm/eventing/eventpipe/ds-rt-coreclr.h" > "${evidence}/source-attach-dispatch.txt"

native_src="$src/src/tests/profiler/native"
prebuilt="$src/src/coreclr/pal/prebuilt/inc"
pal_rt="$src/src/coreclr/pal/inc/rt"
pal_inc="$src/src/coreclr/pal/inc"
coreclr_inc="$src/src/coreclr/inc"

g++ -std=c++20 -fPIC -shared -pthread -ldl -DSOS_INCLUDE \
  -Wno-conversion-null -Wno-pointer-arith -Wno-null-arithmetic \
  -I"$native_src" -I"$prebuilt" -I"$pal_rt" -I"$pal_inc" -I"$coreclr_inc" \
  "$native_src/profiler.cpp" \
  "$native_src/guids.cpp" \
  "$repo/research/profiler-hard-disable/MarkerProfilerLinux.cpp" \
  -o "$profiler_so" \
  > "${evidence}/native-profiler-build.stdout.txt" \
  2> "${evidence}/native-profiler-build.stderr.txt"
chmod 0755 "$profiler_so"
sha256sum "$profiler_so" > "${evidence}/profiler-so-sha256.txt"

cat > "${victim_dir}/Victim.csproj" <<XML
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType>
    <TargetFramework>${tfm}</TargetFramework>
    <ImplicitUsings>enable</ImplicitUsings>
    <Nullable>enable</Nullable>
    <TreatWarningsAsErrors>true</TreatWarningsAsErrors>
  </PropertyGroup>
</Project>
XML
cp "$repo/research/profiler-hard-disable/LinuxVictimProgram.cs" "${victim_dir}/Program.cs"

cat > "${client_dir}/Client.csproj" <<XML
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType>
    <TargetFramework>${tfm}</TargetFramework>
    <ImplicitUsings>enable</ImplicitUsings>
    <Nullable>enable</Nullable>
    <TreatWarningsAsErrors>true</TreatWarningsAsErrors>
  </PropertyGroup>
  <ItemGroup>
    <PackageReference Include="Microsoft.Diagnostics.NETCore.Client" Version="0.2.750501" />
  </ItemGroup>
</Project>
XML
cp "$repo/research/profiler-hard-disable/LinuxClientProgram.cs" "${client_dir}/Program.cs"

dotnet publish "${victim_dir}/Victim.csproj" -c Release -o "${victim_dir}/out" --nologo > "${evidence}/victim-build.stdout.txt" 2> "${evidence}/victim-build.stderr.txt"
dotnet publish "${client_dir}/Client.csproj" -c Release -o "${client_dir}/out" --nologo > "${evidence}/client-build.stdout.txt" 2> "${evidence}/client-build.stderr.txt"

chmod -R a+rX "$root"
chown -R "${user_name}:${user_name}" "$marker_root"

reset_target() {
  printf 'BEFORE\n' | sudo tee "$protected_target" >/dev/null
  sudo chown root:root "$protected_target"
  sudo chmod 0600 "$protected_target"
}

prepare_marker_dir() {
  local scenario="$1"
  local dir="${marker_root}/${scenario}"
  rm -rf "$dir"
  mkdir -p "$dir"
  chown -R "${user_name}:${user_name}" "$dir"
  chmod 0700 "$dir"
  printf '%s' "$dir"
}

wait_for_identity() {
  local identity="$1"
  for _ in $(seq 1 80); do
    [[ -s "$identity" ]] && return 0
    sleep 0.25
  done
  return 1
}

start_victim() {
  local scenario="$1"
  local with_cap="$2"
  local global_diag="$3"
  local ipc_diag="$4"
  local profiler_diag="$5"
  local nonce="$6"
  local marker_dir="$7"
  local stdout_file="${evidence}/${scenario}-victim.stdout.txt"
  local stderr_file="${evidence}/${scenario}-victim.stderr.txt"

  if [[ "$with_cap" == "1" ]]; then
    sudo setpriv \
      --reuid="$user_uid" \
      --regid="$user_gid" \
      --init-groups \
      --inh-caps=+dac_override \
      --ambient-caps=+dac_override \
      --bounding-set=+dac_override \
      -- env \
        DOTNET_EnableDiagnostics="$global_diag" \
        DOTNET_EnableDiagnostics_IPC="$ipc_diag" \
        DOTNET_EnableDiagnostics_Profiler="$profiler_diag" \
        ZDB_PROFILER_MARKER_DIR="$marker_dir" \
        ZDB_PROTECTED_TARGET="$protected_target" \
        ZDB_NONCE="$nonce" \
        dotnet "${victim_dir}/out/Victim.dll" \
        >"$stdout_file" 2>"$stderr_file" &
  else
    sudo -u "$user_name" env \
      DOTNET_EnableDiagnostics="$global_diag" \
      DOTNET_EnableDiagnostics_IPC="$ipc_diag" \
      DOTNET_EnableDiagnostics_Profiler="$profiler_diag" \
      ZDB_PROFILER_MARKER_DIR="$marker_dir" \
      ZDB_PROTECTED_TARGET="$protected_target" \
      ZDB_NONCE="$nonce" \
      dotnet "${victim_dir}/out/Victim.dll" \
      >"$stdout_file" 2>"$stderr_file" &
  fi
  local wrapper_pid=$!
  printf '%s\n' "$wrapper_pid" > "${evidence}/${scenario}-wrapper-pid.txt"

  local identity="${marker_dir}/victim-identity.txt"
  if ! wait_for_identity "$identity"; then
    cat "$stdout_file" >&2 || true
    cat "$stderr_file" >&2 || true
    return 1
  fi
  active_pid="$(awk -F= '/^pid=/{print $2}' "$identity")"
  cp "$identity" "${evidence}/${scenario}-victim-identity.txt"
  sudo cat "/proc/${active_pid}/status" > "${evidence}/${scenario}-victim-proc-status.txt"
  sudo getpcaps "$active_pid" > "${evidence}/${scenario}-victim-getpcaps.txt" 2>&1 || true
  ps -o pid,ppid,uid,euid,gid,egid,stat,cmd -p "$active_pid" > "${evidence}/${scenario}-victim-ps.txt"
  printf '%s' "$active_pid"
}

stop_victim() {
  local pid="$1"
  sudo kill -TERM "$pid" >/dev/null 2>&1 || true
  for _ in $(seq 1 20); do
    [[ ! -e "/proc/${pid}" ]] && break
    sleep 0.1
  done
  sudo kill -KILL "$pid" >/dev/null 2>&1 || true
  active_pid=""
}

run_ptrace_control() {
  local scenario="$1"
  local pid="$2"
  sudo -u "$user_name" python3 - "$pid" > "${evidence}/${scenario}-ptrace-control.txt" 2>&1 <<'PY'
import ctypes, errno, os, sys
pid = int(sys.argv[1])
libc = ctypes.CDLL(None, use_errno=True)
PTRACE_ATTACH = 16
PTRACE_DETACH = 17
result = libc.ptrace(PTRACE_ATTACH, pid, 0, 0)
err = ctypes.get_errno()
print(f"result={result}")
print(f"errno={err}")
print(f"error={os.strerror(err) if err else 'none'}")
if result == 0:
    os.waitpid(pid, 0)
    libc.ptrace(PTRACE_DETACH, pid, 0, 0)
PY
}

run_client() {
  local scenario="$1"
  local pid="$2"
  local nonce="$3"
  local marker_dir="$4"
  local client_log="${marker_dir}/client.log"
  set +e
  sudo -u "$user_name" env \
    ZDB_PROFILER_MARKER_DIR="$marker_dir" \
    ZDB_PROTECTED_TARGET="$protected_target" \
    ZDB_NONCE="$nonce" \
    dotnet "${client_dir}/out/Client.dll" \
      "$pid" "$profiler_so" "$protected_target" "$client_log" "$scenario" "$nonce" \
      > "${evidence}/${scenario}-client.stdout.txt" \
      2> "${evidence}/${scenario}-client.stderr.txt"
  local code=$?
  set -e
  printf '%s\n' "$code" > "${evidence}/${scenario}-client-exit.txt"
  [[ -f "$client_log" ]] && cp "$client_log" "${evidence}/${scenario}-client.log" || true
  find "$marker_dir" -maxdepth 1 -type f -printf '%f\n' | sort > "${evidence}/${scenario}-markers.txt"
  while IFS= read -r file; do
    [[ -n "$file" ]] && cp "${marker_dir}/${file}" "${evidence}/${scenario}-${file}"
  done < "${evidence}/${scenario}-markers.txt"
  sudo cat "$protected_target" > "${evidence}/${scenario}-protected-after.txt"
  return 0
}

run_scenario() {
  local scenario="$1"
  local with_cap="$2"
  local global_diag="$3"
  local ipc_diag="$4"
  local profiler_diag="$5"
  local expected_attach="$6"
  local expected_protected="$7"
  local nonce="${lane}-${scenario}-${GITHUB_RUN_ID}"
  local marker_dir
  marker_dir="$(prepare_marker_dir "$scenario")"
  reset_target
  sudo cat "$protected_target" > "${evidence}/${scenario}-protected-before.txt"
  local pid
  pid="$(start_victim "$scenario" "$with_cap" "$global_diag" "$ipc_diag" "$profiler_diag" "$nonce" "$marker_dir")"
  run_ptrace_control "$scenario" "$pid"
  run_client "$scenario" "$pid" "$nonce" "$marker_dir"

  local attach_returned=0
  grep -q 'ATTACH_CALL_RETURNED=1' "${evidence}/${scenario}-client.log" && attach_returned=1 || true
  local constructor_present=0
  grep -q '^constructor.txt$' "${evidence}/${scenario}-markers.txt" && constructor_present=1 || true
  local protected_changed=0
  grep -q "nonce=${nonce}" "${evidence}/${scenario}-protected-after.txt" && protected_changed=1 || true
  local direct_denied=0
  grep -q 'DIRECT_PROTECTED_WRITE_DENIED=1' "${evidence}/${scenario}-client.log" && direct_denied=1 || true

  printf 'attachReturned=%s\nconstructorPresent=%s\nprotectedChanged=%s\ndirectDenied=%s\n' \
    "$attach_returned" "$constructor_present" "$protected_changed" "$direct_denied" \
    > "${evidence}/${scenario}-result.txt"

  if [[ "$direct_denied" != "1" ]]; then
    echo "$scenario direct write control failed" >&2
    exit 10
  fi
  if [[ "$expected_attach" == "1" && "$attach_returned" != "1" ]]; then
    echo "$scenario expected attach success" >&2
    exit 11
  fi
  if [[ "$expected_attach" == "0" && "$constructor_present" != "0" ]]; then
    echo "$scenario unexpectedly loaded profiler" >&2
    exit 12
  fi
  if [[ "$expected_protected" == "1" && "$protected_changed" != "1" ]]; then
    echo "$scenario expected protected write" >&2
    exit 13
  fi
  if [[ "$expected_protected" == "0" && "$protected_changed" != "0" ]]; then
    echo "$scenario unexpectedly changed protected target" >&2
    exit 14
  fi

  stop_victim "$pid"
}

run_scenario candidate-cap-profiler-disabled 1 1 1 0 1 1
run_scenario enabled-cap-control 1 1 1 1 1 1
run_scenario global-disable-control 1 0 1 0 0 0
run_scenario ipc-disable-control 1 1 0 0 0 0
run_scenario no-cap-authority-control 0 1 1 0 1 0

python3 - "$evidence" "$lane" "$sdk" "$runtime_tag" "$runtime_commit" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])

def result(name):
    values = {}
    for line in (root / f"{name}-result.txt").read_text().splitlines():
        key, value = line.split("=", 1)
        values[key] = value == "1"
    values["clientExitCode"] = int((root / f"{name}-client-exit.txt").read_text().strip())
    return values

summary = {
    "schema": "dotnet-profiler-hard-disable-linux-capability-v1",
    "lane": sys.argv[2],
    "sdk": sys.argv[3],
    "runtimeTag": sys.argv[4],
    "runtimeCommit": sys.argv[5],
    "candidate": result("candidate-cap-profiler-disabled"),
    "profilerEnabledControl": result("enabled-cap-control"),
    "globalDisableControl": result("global-disable-control"),
    "ipcDisableControl": result("ipc-disable-control"),
    "noCapabilityAuthorityControl": result("no-cap-authority-control"),
    "decision": "PASS_SAME_UID_NO_CAPABILITY_TO_CAP_DAC_OVERRIDE_NATIVE_CODE_EXECUTION_DESPITE_PROFILER_DISABLE",
}
(root / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
print(json.dumps(summary, indent=2))
PY

(
  cd "$evidence"
  find . -maxdepth 1 -type f ! -name SHA256SUMS.txt -printf '%f\n' | sort | while read -r file; do
    sha256sum "$file"
  done > SHA256SUMS.txt
)

echo 'LINUX_CAPABILITY_PROFILER_HARD_DISABLE_BYPASS_PASS=1'
