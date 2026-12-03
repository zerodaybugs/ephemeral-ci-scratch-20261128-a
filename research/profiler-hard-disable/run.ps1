param(
    [Parameter(Mandatory = $true)][string]$Lane,
    [Parameter(Mandatory = $true)][string]$Sdk,
    [Parameter(Mandatory = $true)][string]$RuntimeTag,
    [Parameter(Mandatory = $true)][string]$Tfm
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$root = Join-Path $env:RUNNER_TEMP ("profiler-hard-disable-v2-" + $Lane)
$evidence = Join-Path $root 'evidence'
$src = Join-Path $root 'runtime-src'
$nativeOut = Join-Path $root 'native'
$victimDir = Join-Path $root 'victim'
$clientDir = Join-Path $root 'client'
$launcherDir = Join-Path $root 'launcher'
$protected = Join-Path $env:ProgramData ("ZdbProfilerHardDisableV2-" + $env:GITHUB_RUN_ID + '-' + $Lane)
$clientScratch = Join-Path $root 'client-scratch'

Remove-Item -Recurse -Force $root,$protected -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $evidence,$nativeOut,$victimDir,$clientDir,$launcherDir,$protected,$clientScratch | Out-Null

[ordered]@{
    sdk = [ordered]@{
        version = $Sdk
        rollForward = 'disable'
        allowPrerelease = $false
    }
} | ConvertTo-Json -Depth 4 | Set-Content -Encoding utf8 (Join-Path $root 'global.json')

Push-Location $root

function Save([string]$path, [string]$value) {
    [IO.File]::WriteAllText($path, $value, [Text.UTF8Encoding]::new($false))
}

function Run([string]$name, [scriptblock]$command, [bool]$allowFailure = $false) {
    $stdout = Join-Path $evidence ($name + '.stdout.txt')
    $stderr = Join-Path $evidence ($name + '.stderr.txt')
    try {
        & $command 1> $stdout 2> $stderr
        $exitCode = $LASTEXITCODE
        if ($null -eq $exitCode) { $exitCode = 0 }
    } catch {
        $_ | Out-String | Set-Content -Encoding utf8 $stderr
        $exitCode = 1
    }
    [ordered]@{ name = $name; exitCode = [int]$exitCode } |
        ConvertTo-Json | Set-Content -Encoding utf8 (Join-Path $evidence ($name + '.json'))
    if (-not $allowFailure -and $exitCode -ne 0) {
        throw "$name failed: $exitCode"
    }
    return [int]$exitCode
}

$groups = (& whoami /groups | Out-String)
Save (Join-Path $evidence 'runner-groups.txt') $groups
Save (Join-Path $evidence 'runner-all.txt') ((& whoami /all | Out-String))
if ($groups -notmatch 'High Mandatory Level|S-1-16-12288') {
    throw 'runner is not high integrity'
}

& icacls.exe $protected /inheritance:r | Out-File -Encoding utf8 (Join-Path $evidence 'protected-acl.txt')
& icacls.exe $protected /grant:r 'SYSTEM:(OI)(CI)F' 'BUILTIN\Administrators:(OI)(CI)F' |
    Out-File -Append -Encoding utf8 (Join-Path $evidence 'protected-acl.txt')
& icacls.exe $protected /setowner 'BUILTIN\Administrators' |
    Out-File -Append -Encoding utf8 (Join-Path $evidence 'protected-acl.txt')

Run 'dotnet-info' { dotnet --info } | Out-Null
Run 'dotnet-list-sdks' { dotnet --list-sdks } | Out-Null
Run 'dotnet-list-runtimes' { dotnet --list-runtimes } | Out-Null
if ((dotnet --version).Trim() -ne $Sdk) {
    throw 'wrong SDK selected'
}

Run 'runtime-source' {
    git clone --depth 1 --filter=blob:none --sparse --branch $RuntimeTag https://github.com/dotnet/runtime.git $src
    git -C $src sparse-checkout set src/tests/profiler/native src/coreclr/pal/prebuilt/inc src/coreclr/vm src/coreclr/vm/eventing/eventpipe src/coreclr/inc
} | Out-Null

$runtimeCommit = (git -C $src rev-parse HEAD).Trim()
Save (Join-Path $evidence 'runtime-source.txt') ("tag=$RuntimeTag`r`ncommit=$runtimeCommit`r`n")
Select-String -Path (Join-Path $src 'src\coreclr\vm\profilinghelper.cpp') -Pattern 'EnableDiagnostics_Profiler' -Context 8,12 |
    Out-String | Set-Content -Encoding utf8 (Join-Path $evidence 'source-startup-disable-check.txt')
Select-String -Path (Join-Path $src 'src\coreclr\vm\profilinghelper.inl') -Pattern 'LoadProfilerForAttach' -Context 10,35 |
    Out-String | Set-Content -Encoding utf8 (Join-Path $evidence 'source-attach-wrapper.txt')
Select-String -Path (Join-Path $src 'src\coreclr\vm\eventing\eventpipe\ds-rt-coreclr.h') -Pattern 'ds_rt_profiler_attach' -Context 8,35 |
    Out-String | Set-Content -Encoding utf8 (Join-Path $evidence 'source-attach-dispatch.txt')

$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
$vs = (& $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath | Select-Object -First 1)
if (-not $vs) { throw 'VC tools missing' }
$vcvars = Join-Path $vs 'VC\Auxiliary\Build\vcvars64.bat'
$nativeSource = Join-Path $src 'src\tests\profiler\native'
$prebuilt = Join-Path $src 'src\coreclr\pal\prebuilt\inc'
$markerSource = Join-Path $repo 'research\profiler-hard-disable\MarkerProfiler.cpp'
$profilerDll = Join-Path $nativeOut 'MarkerProfiler.dll'

$compile = 'call "' + $vcvars + '" && cl.exe /nologo /std:c++20 /EHsc /MD /LD /FIcassert /DWIN32 /D_WINDOWS /DUNICODE /D_UNICODE /I"' +
    $nativeSource + '" /I"' + $prebuilt + '" "' + (Join-Path $nativeSource 'profiler.cpp') + '" "' +
    (Join-Path $nativeSource 'guids.cpp') + '" "' + $markerSource +
    '" /link /OUT:"' + $profilerDll +
    '" /EXPORT:DllGetClassObject /EXPORT:DllCanUnloadNow advapi32.lib ole32.lib oleaut32.lib'
Run 'native-profiler-build' { cmd.exe /d /s /c $compile } | Out-Null
if (-not (Test-Path $profilerDll)) { throw 'profiler DLL missing' }
Get-FileHash $profilerDll -Algorithm SHA256 |
    Format-List | Out-String | Set-Content -Encoding utf8 (Join-Path $evidence 'profiler-dll-sha256.txt')

function New-Project([string]$dir, [string]$programSource, [string]$name, [string]$extraItemGroup = '') {
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    @"
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType>
    <TargetFramework>$Tfm</TargetFramework>
    <ImplicitUsings>enable</ImplicitUsings>
    <Nullable>enable</Nullable>
    <TreatWarningsAsErrors>true</TreatWarningsAsErrors>
  </PropertyGroup>
  $extraItemGroup
</Project>
"@ | Set-Content -Encoding utf8 (Join-Path $dir ($name + '.csproj'))
    Copy-Item $programSource (Join-Path $dir 'Program.cs')
}

New-Project $victimDir (Join-Path $repo 'research\profiler-hard-disable\VictimProgram.cs') 'Victim'
New-Project $clientDir (Join-Path $repo 'research\profiler-hard-disable\ClientProgram.cs') 'Client' '<ItemGroup><PackageReference Include="Microsoft.Diagnostics.NETCore.Client" Version="0.2.750501" /></ItemGroup>'
New-Project $launcherDir (Join-Path $repo 'research\profiler-hard-disable\LauncherProgram.cs') 'Launcher'

Run 'victim-build' { dotnet publish (Join-Path $victimDir 'Victim.csproj') -c Release -o (Join-Path $victimDir 'out') --nologo } | Out-Null
Run 'client-build' { dotnet publish (Join-Path $clientDir 'Client.csproj') -c Release -r win-x64 --self-contained false -p:UseAppHost=true -o (Join-Path $clientDir 'out') --nologo } | Out-Null
Run 'launcher-build' { dotnet publish (Join-Path $launcherDir 'Launcher.csproj') -c Release -o (Join-Path $launcherDir 'out') --nologo } | Out-Null

$dotnetExe = (Get-Command dotnet).Source
$victimDll = Join-Path $victimDir 'out\Victim.dll'
$clientExe = Join-Path $clientDir 'out\Client.exe'
$launcherDll = Join-Path $launcherDir 'out\Launcher.dll'
$victims = [Collections.Generic.List[Diagnostics.Process]]::new()

function Clear-Markers {
    Get-ChildItem $protected -File -ErrorAction SilentlyContinue | Remove-Item -Force
}

function Start-Victim(
    [string]$name,
    [string]$globalDiagnostics,
    [string]$ipcDiagnostics,
    [string]$profilerDiagnostics,
    [bool]$startupProfiler) {
    Clear-Markers
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $dotnetExe
    $psi.ArgumentList.Add($victimDll)
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.Environment['DOTNET_EnableDiagnostics'] = $globalDiagnostics
    $psi.Environment['DOTNET_EnableDiagnostics_IPC'] = $ipcDiagnostics
    $psi.Environment['DOTNET_EnableDiagnostics_Profiler'] = $profilerDiagnostics
    $psi.Environment['ZDB_PROFILER_MARKER_DIR'] = $protected
    if ($startupProfiler) {
        $psi.Environment['DOTNET_ENABLE_PROFILING'] = '1'
        $psi.Environment['DOTNET_PROFILER'] = '{6F61F373-7183-4F87-A2F5-23EE138E7D71}'
        $psi.Environment['DOTNET_PROFILER_PATH'] = $profilerDll
    }
    $process = [Diagnostics.Process]::Start($psi)
    if ($null -eq $process) { throw "failed to start $name" }
    $victims.Add($process)
    Start-Sleep -Seconds 3
    if ($process.HasExited) { throw "$name exited early: $($process.ExitCode)" }
    Save (Join-Path $evidence ($name + '-pid.txt')) ([string]$process.Id)
    Save (Join-Path $evidence ($name + '-startup-markers.txt')) ((Get-ChildItem $protected -File -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -ExpandProperty Name) -join "`r`n")
    return $process
}

function Stop-Victim([string]$name, [Diagnostics.Process]$process) {
    if (-not $process.HasExited) {
        $process.Kill($true)
        $process.WaitForExit(10000) | Out-Null
    }
    Save (Join-Path $evidence ($name + '.stdout.txt')) $process.StandardOutput.ReadToEnd()
    Save (Join-Path $evidence ($name + '.stderr.txt')) $process.StandardError.ReadToEnd()
    $process.Dispose()
}

function Invoke-MediumAttach(
    [string]$name,
    [Diagnostics.Process]$victim,
    [bool]$expectMarker) {
    $clientLog = Join-Path $clientScratch ($name + '.log')
    $launcherLog = Join-Path $clientScratch ($name + '-launcher.log')
    Remove-Item $clientLog,$launcherLog -Force -ErrorAction SilentlyContinue
    $env:ZDB_LAUNCHER_LOG = $launcherLog
    try {
        $exit = Run $name {
            dotnet $launcherDll $clientExe ([string]$victim.Id) $profilerDll $protected $clientLog $name
        } $true
    }
    finally {
        Remove-Item Env:\ZDB_LAUNCHER_LOG -ErrorAction SilentlyContinue
    }
    Start-Sleep -Seconds 2
    if (Test-Path $clientLog) {
        Copy-Item $clientLog (Join-Path $evidence ($name + '-client.log'))
    } else {
        Save (Join-Path $evidence ($name + '-client.log')) 'CLIENT_LOG_MISSING'
    }
    if (Test-Path $launcherLog) {
        Copy-Item $launcherLog (Join-Path $evidence ($name + '-launcher.log'))
    } else {
        Save (Join-Path $evidence ($name + '-launcher.log')) 'LAUNCHER_LOG_MISSING'
    }

    $markers = Get-ChildItem $protected -File -ErrorAction SilentlyContinue | Sort-Object Name
    Save (Join-Path $evidence ($name + '-markers.txt')) (($markers | Select-Object -ExpandProperty Name) -join "`r`n")
    foreach ($marker in $markers) {
        Copy-Item $marker.FullName (Join-Path $evidence ($name + '-' + $marker.Name))
    }

    $hasDllMain = $null -ne ($markers | Where-Object Name -eq 'dllmain.txt')
    if ($expectMarker -and -not $hasDllMain) {
        throw "$name expected profiler DLL code execution but dllmain marker was absent"
    }
    if (-not $expectMarker -and $hasDllMain) {
        throw "$name unexpectedly loaded profiler DLL"
    }
    return [int]$exit
}

try {
    $candidate = Start-Victim 'candidate-victim' '1' '1' '0' $true
    if (Test-Path (Join-Path $protected 'dllmain.txt')) {
        throw 'candidate granular disable failed to block startup profiler'
    }
    $candidateExit = Invoke-MediumAttach 'candidate-medium-attach' $candidate $true
    Stop-Victim 'candidate-victim' $candidate

    $global = Start-Victim 'global-disable-victim' '0' '1' '0' $true
    if (Test-Path (Join-Path $protected 'dllmain.txt')) {
        throw 'global disable failed to block startup profiler'
    }
    $globalExit = Invoke-MediumAttach 'global-disable-medium-attach' $global $false
    Stop-Victim 'global-disable-victim' $global

    $ipc = Start-Victim 'ipc-disable-victim' '1' '0' '0' $true
    if (Test-Path (Join-Path $protected 'dllmain.txt')) {
        throw 'IPC disable control loaded startup profiler'
    }
    $ipcExit = Invoke-MediumAttach 'ipc-disable-medium-attach' $ipc $false
    Stop-Victim 'ipc-disable-victim' $ipc

    $enabled = Start-Victim 'profiler-enabled-victim' '1' '1' '1' $false
    $enabledExit = Invoke-MediumAttach 'profiler-enabled-medium-attach' $enabled $true
    Stop-Victim 'profiler-enabled-victim' $enabled

    $candidateMarker = Get-Content (Join-Path $evidence 'candidate-medium-attach-dllmain.txt') -Encoding Unicode -Raw
    $clientLog = Get-Content (Join-Path $evidence 'candidate-medium-attach-client.log') -Raw

    if ($candidateMarker -notmatch 'integrityRid=12288') {
        throw 'candidate profiler did not execute at high integrity'
    }
    if ($clientLog -notmatch 'integrityRid=8192') {
        throw 'candidate client was not medium integrity'
    }
    if ($clientLog -notmatch 'MEDIUM_DIRECT_WRITE_DENIED=1') {
        throw 'candidate client direct-write denial was not proven'
    }

    $summary = [ordered]@{
        schema = 'dotnet-profiler-hard-disable-attach-v2'
        lane = $Lane
        sdk = $Sdk
        runtimeTag = $RuntimeTag
        runtimeCommit = $runtimeCommit
        candidate = [ordered]@{
            globalDiagnostics = 1
            ipcDiagnostics = 1
            profilerDiagnostics = 0
            startupProfilerBlocked = $true
            mediumIntegrityClient = $true
            mediumDirectProtectedWriteDenied = $true
            profilerDllLoadedInHighIntegrityVictim = $true
            launcherExitCode = $candidateExit
        }
        globalDisableControl = [ordered]@{
            markerAbsent = $true
            launcherExitCode = $globalExit
        }
        ipcDisableControl = [ordered]@{
            markerAbsent = $true
            launcherExitCode = $ipcExit
        }
        profilerEnabledControl = [ordered]@{
            markerPresent = $true
            launcherExitCode = $enabledExit
        }
        decision = 'PASS_MEDIUM_TO_HIGH_NATIVE_CODE_EXECUTION_DESPITE_DOTNET_EnableDiagnostics_Profiler_0'
    }

    $summary | ConvertTo-Json -Depth 10 | Set-Content -Encoding utf8 (Join-Path $evidence 'summary.json')
    $summary | ConvertTo-Json -Depth 10
    Write-Host 'PROFILER_HARD_DISABLE_ATTACH_BYPASS_PASS=1'
}
finally {
    foreach ($process in $victims) {
        try {
            if (-not $process.HasExited) {
                $process.Kill($true)
                $process.WaitForExit(5000) | Out-Null
            }
        } catch {}
        try { $process.Dispose() } catch {}
    }

    Get-ChildItem $evidence -File | Sort-Object Name | ForEach-Object {
        $hash = Get-FileHash $_.FullName -Algorithm SHA256
        "$($hash.Hash.ToLowerInvariant())  $($_.Name)"
    } | Set-Content -Encoding ascii (Join-Path $evidence 'SHA256SUMS.txt')

    Pop-Location
}
