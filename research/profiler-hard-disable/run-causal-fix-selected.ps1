param(
    [Parameter(Mandatory = $true)][string]$Lane,
    [Parameter(Mandatory = $true)][string]$Sdk,
    [Parameter(Mandatory = $true)][string]$RuntimeTag,
    [Parameter(Mandatory = $true)][string]$Tfm
)

$ErrorActionPreference = 'Stop'
$source = Join-Path $PSScriptRoot 'run-causal-fix.ps1'
$patched = Join-Path $PSScriptRoot '.run-causal-fix-selected.tmp.ps1'
$text = Get-Content $source -Raw

function Replace-Required([string]$label, [string]$needle, [string]$replacement) {
    if (-not $script:text.Contains($needle)) {
        throw "$label patch anchor missing"
    }
    $script:text = $script:text.Replace($needle, $replacement)
}

Replace-Required 'CoreCLR build flag' '.\build.cmd -subset clr -configuration Release -architecture x64' '.\build.cmd -subset clr -configuration Release -arch x64'
Replace-Required 'client source' 'ClientProgram.cs' 'ClientProgramV3.cs'
Replace-Required 'launcher source' 'LauncherProgram.cs' 'LauncherProgramV3.cs'
Replace-Required 'debugger hard-disable' @'
    $psi.Environment['DOTNET_EnableDiagnostics_Profiler'] = $profilerDiagnostics
'@ @'
    $psi.Environment['DOTNET_EnableDiagnostics_Profiler'] = $profilerDiagnostics
    $psi.Environment['DOTNET_EnableDiagnostics_Debugger'] = '0'
'@
Replace-Required 'strict client controls' @'
    if ($fixedClientLog -notmatch 'MEDIUM_DIRECT_WRITE_DENIED=1') { throw 'fixed direct-write control missing' }
    if ($revertClientLog -notmatch 'MEDIUM_DIRECT_WRITE_DENIED=1') { throw 'revert direct-write control missing' }
'@ @'
    if ($fixedClientLog -notmatch 'MEDIUM_DIRECT_WRITE_DENIED=1') { throw 'fixed direct-write control missing' }
    if ($revertClientLog -notmatch 'MEDIUM_DIRECT_WRITE_DENIED=1') { throw 'revert direct-write control missing' }
    if ($fixedClientLog -notmatch 'MEDIUM_LUA_TOKEN_CONFIRMED=1') { throw 'fixed LUA-token control missing' }
    if ($revertClientLog -notmatch 'MEDIUM_LUA_TOKEN_CONFIRMED=1') { throw 'revert LUA-token control missing' }
    if ($fixedClientLog -notmatch 'MEDIUM_DIRECT_PROCESS_INJECTION_OPEN_DENIED=1') { throw 'fixed direct process-injection denial missing' }
    if ($revertClientLog -notmatch 'MEDIUM_DIRECT_PROCESS_INJECTION_OPEN_DENIED=1') { throw 'revert direct process-injection denial missing' }
    if ($fixedClientLog -notmatch 'DIAGNOSTICS_IPC_PUBLISHED_PROCESS_VISIBLE=1') { throw 'fixed diagnostics IPC availability missing' }
    if ($revertClientLog -notmatch 'DIAGNOSTICS_IPC_PUBLISHED_PROCESS_VISIBLE=1') { throw 'revert diagnostics IPC availability missing' }
'@
Replace-Required 'summary schema' "schema = 'dotnet-profiler-hard-disable-causal-fix-v1'" "schema = 'dotnet-profiler-hard-disable-causal-fix-v2'"
Replace-Required 'fixed summary fields' @'
        fixedDisabled = [ordered]@{
            profilerDiagnostics = 0
            profilerMarkerAbsent = $true
'@ @'
        fixedDisabled = [ordered]@{
            profilerDiagnostics = 0
            debuggerDiagnostics = 0
            luaFilteredRestrictedClient = $true
            directProcessInjectionDenied = $true
            diagnosticsIpcStillAvailable = $true
            profilerMarkerAbsent = $true
'@
Replace-Required 'revert summary fields' @'
        byteRevertToStock = [ordered]@{
            profilerDiagnostics = 0
            profilerMarkerPresent = $true
'@ @'
        byteRevertToStock = [ordered]@{
            profilerDiagnostics = 0
            debuggerDiagnostics = 0
            luaFilteredRestrictedClient = $true
            directProcessInjectionDenied = $true
            diagnosticsIpcStillAvailable = $true
            profilerMarkerPresent = $true
'@
Replace-Required 'decision name' "PASS_CAUSAL_FIX_AND_BYTE_REVERT" "PASS_CAUSAL_FIX_AND_BYTE_REVERT_UNDER_LUA_FILTERED_TOKEN"

[IO.File]::WriteAllText($patched, $text, [Text.UTF8Encoding]::new($false))

$oldNuGetAudit = $env:NuGetAudit
$env:NuGetAudit = 'false'
try {
    & $patched -Lane $Lane -Sdk $Sdk -RuntimeTag $RuntimeTag -Tfm $Tfm
    exit $LASTEXITCODE
}
finally {
    if ($null -eq $oldNuGetAudit) {
        Remove-Item Env:\NuGetAudit -ErrorAction SilentlyContinue
    }
    else {
        $env:NuGetAudit = $oldNuGetAudit
    }
    Remove-Item $patched -Force -ErrorAction SilentlyContinue
}
