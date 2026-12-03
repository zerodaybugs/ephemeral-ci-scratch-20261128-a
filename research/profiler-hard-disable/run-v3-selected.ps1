param(
    [Parameter(Mandatory = $true)][string]$Lane,
    [Parameter(Mandatory = $true)][string]$Sdk,
    [Parameter(Mandatory = $true)][string]$RuntimeTag,
    [Parameter(Mandatory = $true)][string]$Tfm
)

$ErrorActionPreference = 'Stop'
$source = Join-Path $PSScriptRoot 'run.ps1'
$patched = Join-Path $PSScriptRoot '.run-v3-selected.tmp.ps1'
$text = Get-Content $source -Raw

function Replace-Required([string]$label, [string]$needle, [string]$replacement) {
    if (-not $script:text.Contains($needle)) {
        throw "$label patch anchor missing"
    }
    $script:text = $script:text.Replace($needle, $replacement)
}

Replace-Required 'root schema' 'profiler-hard-disable-v2-' 'profiler-hard-disable-v3-'
Replace-Required 'protected marker root' 'ZdbProfilerHardDisableV2-' 'ZdbProfilerHardDisableV3-'
Replace-Required 'client source' 'ClientProgram.cs' 'ClientProgramV3.cs'
Replace-Required 'launcher source' 'LauncherProgram.cs' 'LauncherProgramV3.cs'
Replace-Required 'debugger hard-disable' @'
    $psi.Environment['DOTNET_EnableDiagnostics_Profiler'] = $profilerDiagnostics
'@ @'
    $psi.Environment['DOTNET_EnableDiagnostics_Profiler'] = $profilerDiagnostics
    $psi.Environment['DOTNET_EnableDiagnostics_Debugger'] = '0'
'@
Replace-Required 'candidate client gates' @'
    if ($clientLog -notmatch 'MEDIUM_DIRECT_WRITE_DENIED=1') {
        throw 'candidate client direct-write denial was not proven'
    }
'@ @'
    if ($clientLog -notmatch 'MEDIUM_DIRECT_WRITE_DENIED=1') {
        throw 'candidate client direct-write denial was not proven'
    }
    if ($clientLog -notmatch 'MEDIUM_LUA_TOKEN_CONFIRMED=1') {
        throw 'candidate client was not a true LUA-filtered restricted token'
    }
    if ($clientLog -notmatch 'MEDIUM_DIRECT_PROCESS_INJECTION_OPEN_DENIED=1') {
        throw 'candidate direct process-injection denial was not proven'
    }
    if ($clientLog -notmatch 'DIAGNOSTICS_IPC_PUBLISHED_PROCESS_VISIBLE=1') {
        throw 'candidate diagnostics IPC availability was not proven'
    }
'@
Replace-Required 'candidate summary fields' @'
            profilerDiagnostics = 0
            startupProfilerBlocked = $true
            mediumIntegrityClient = $true
            mediumDirectProtectedWriteDenied = $true
'@ @'
            profilerDiagnostics = 0
            debuggerDiagnostics = 0
            startupProfilerBlocked = $true
            mediumIntegrityClient = $true
            luaFilteredRestrictedClient = $true
            mediumDirectProtectedWriteDenied = $true
            mediumDirectProcessInjectionDenied = $true
            diagnosticsIpcStillAvailable = $true
'@
Replace-Required 'summary schema' "schema = 'dotnet-profiler-hard-disable-attach-v2'" "schema = 'dotnet-profiler-hard-disable-attach-v3'"
Replace-Required 'decision name' "PASS_MEDIUM_TO_HIGH_NATIVE_CODE_EXECUTION_DESPITE_DOTNET_EnableDiagnostics_Profiler_0" "PASS_LUA_FILTERED_MEDIUM_TO_HIGH_NATIVE_CODE_EXECUTION_DESPITE_PROFILER_AND_DEBUGGER_HARD_DISABLE"

[IO.File]::WriteAllText($patched, $text, [Text.UTF8Encoding]::new($false))
try {
    & $patched -Lane $Lane -Sdk $Sdk -RuntimeTag $RuntimeTag -Tfm $Tfm
    exit $LASTEXITCODE
}
finally {
    Remove-Item $patched -Force -ErrorAction SilentlyContinue
}
