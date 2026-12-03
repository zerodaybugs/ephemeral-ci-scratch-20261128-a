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
Replace-Required 'self-contained client' '--self-contained false -p:UseAppHost=true' '--self-contained true -p:UseAppHost=true'
Replace-Required 'public client scratch' @'
$clientScratch = Join-Path $root 'client-scratch'
'@ @'
$clientScratch = Join-Path $env:PUBLIC ("ZdbProfilerHardDisableV3Scratch-" + $env:GITHUB_RUN_ID + '-' + $Lane)
'@
Replace-Required 'scratch cleanup' @'
Remove-Item -Recurse -Force $root,$protected -ErrorAction SilentlyContinue
'@ @'
Remove-Item -Recurse -Force $root,$protected,$clientScratch -ErrorAction SilentlyContinue
'@
Replace-Required 'scratch ACL' @'
New-Item -ItemType Directory -Force -Path $evidence,$nativeOut,$victimDir,$clientDir,$launcherDir,$protected,$clientScratch | Out-Null
'@ @'
New-Item -ItemType Directory -Force -Path $evidence,$nativeOut,$victimDir,$clientDir,$launcherDir,$protected,$clientScratch | Out-Null
& icacls.exe $clientScratch /inheritance:r | Out-File -Encoding utf8 (Join-Path $evidence 'client-scratch-acl.txt')
& icacls.exe $clientScratch /grant:r 'SYSTEM:(OI)(CI)F' 'BUILTIN\Administrators:(OI)(CI)F' 'BUILTIN\Users:(OI)(CI)M' |
    Out-File -Append -Encoding utf8 (Join-Path $evidence 'client-scratch-acl.txt')
'@
Replace-Required 'public executable staging' @'
$clientExe = Join-Path $clientDir 'out\Client.exe'
$launcherDll = Join-Path $launcherDir 'out\Launcher.dll'
$victims = [Collections.Generic.List[Diagnostics.Process]]::new()
'@ @'
$clientStaging = Join-Path $env:PUBLIC ("ZdbProfilerHardDisableV3Client-" + $env:GITHUB_RUN_ID + '-' + $Lane)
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
$victims = [Collections.Generic.List[Diagnostics.Process]]::new()
'@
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
Replace-Required 'public staging cleanup' @'
    Pop-Location
}
'@ @'
    Remove-Item -Recurse -Force $clientScratch,$clientStaging -ErrorAction SilentlyContinue
    Pop-Location
}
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
