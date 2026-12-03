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
Replace-Required 'self-contained client' '--self-contained false -p:UseAppHost=true' '--self-contained true -p:UseAppHost=true'
Replace-Required 'public client scratch' @'
$clientScratch = Join-Path $root 'client-scratch'
'@ @'
$clientScratch = Join-Path $env:PUBLIC ("ZdbProfilerCausalV3Scratch-" + $env:GITHUB_RUN_ID + '-' + $Lane)
'@
Replace-Required 'scratch cleanup' @'
Remove-Item -Recurse -Force $root,$protected -ErrorAction SilentlyContinue
'@ @'
Remove-Item -Recurse -Force $root,$protected,$clientScratch -ErrorAction SilentlyContinue
'@
Replace-Required 'scratch ACL' @'
New-Item -ItemType Directory -Force -Path $evidence,$victimDir,$clientDir,$launcherDir,$nativeOut,$protected,$clientScratch | Out-Null
'@ @'
New-Item -ItemType Directory -Force -Path $evidence,$victimDir,$clientDir,$launcherDir,$nativeOut,$protected,$clientScratch | Out-Null
& icacls.exe $clientScratch /inheritance:r | Out-File -Encoding utf8 (Join-Path $evidence 'client-scratch-acl.txt')
& icacls.exe $clientScratch /grant:r 'SYSTEM:(OI)(CI)F' 'BUILTIN\Administrators:(OI)(CI)F' 'BUILTIN\Users:(OI)(CI)M' |
    Out-File -Append -Encoding utf8 (Join-Path $evidence 'client-scratch-acl.txt')
'@
Replace-Required 'public executable staging' @'
$clientExe = Join-Path $clientDir 'out\Client.exe'
$launcherDll = Join-Path $launcherDir 'out\Launcher.dll'
$dotnetExe = (Get-Command dotnet).Source
'@ @'
$clientStaging = Join-Path $env:PUBLIC ("ZdbProfilerCausalV3Client-" + $env:GITHUB_RUN_ID + '-' + $Lane)
Remove-Item -Recurse -Force $clientStaging -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $clientStaging | Out-Null
Copy-Item (Join-Path $clientDir 'out\*') $clientStaging -Recurse -Force
Copy-Item $profilerDll (Join-Path $clientStaging 'MarkerProfiler.dll') -Force
& icacls.exe $clientStaging /inheritance:r | Out-File -Encoding utf8 (Join-Path $evidence 'client-staging-acl.txt')
& icacls.exe $clientStaging /grant:r 'SYSTEM:(OI)(CI)F' 'BUILTIN\Administrators:(OI)(CI)F' 'BUILTIN\Users:(OI)(CI)RX' |
    Out-File -Append -Encoding utf8 (Join-Path $evidence 'client-staging-acl.txt')
$clientExe = Join-Path $clientStaging 'Client.exe'
$profilerDll = Join-Path $clientStaging 'MarkerProfiler.dll'
$launcherDll = Join-Path $launcherDir 'out\Launcher.dll'
$dotnetExe = (Get-Command dotnet).Source
'@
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
Replace-Required 'public staging cleanup' @'
    Pop-Location
}
'@ @'
    Remove-Item -Recurse -Force $clientScratch,$clientStaging -ErrorAction SilentlyContinue
    Pop-Location
}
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
