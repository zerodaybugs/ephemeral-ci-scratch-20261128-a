param(
    [Parameter(Mandatory = $true)][string]$Lane,
    [Parameter(Mandatory = $true)][string]$Sdk,
    [Parameter(Mandatory = $true)][string]$RuntimeTag,
    [Parameter(Mandatory = $true)][string]$Tfm
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$root = Join-Path $env:RUNNER_TEMP ("profiler-hard-disable-causal-fix-" + $Lane)
$evidence = Join-Path $root 'evidence'
$src = Join-Path $root 'runtime-src'
$victimDir = Join-Path $root 'victim'
$clientDir = Join-Path $root 'client'
$launcherDir = Join-Path $root 'launcher'
$nativeOut = Join-Path $root 'profiler-native'
$protected = Join-Path $env:ProgramData ("ZdbProfilerCausalFix-" + $env:GITHUB_RUN_ID + '-' + $Lane)
$clientScratch = Join-Path $root 'client-scratch'

Remove-Item -Recurse -Force $root,$protected -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $evidence,$victimDir,$clientDir,$launcherDir,$nativeOut,$protected,$clientScratch | Out-Null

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

Run 'dotnet-info' { dotnet --info } | Out-Null
Run 'dotnet-list-sdks' { dotnet --list-sdks } | Out-Null
Run 'dotnet-list-runtimes' { dotnet --list-runtimes } | Out-Null
if ((dotnet --version).Trim() -ne $Sdk) { throw 'wrong SDK selected' }

Run 'runtime-clone' {
    git clone --depth 1 --branch $RuntimeTag https://github.com/dotnet/runtime.git $src
} | Out-Null

$runtimeCommit = (git -C $src rev-parse HEAD).Trim()
Save (Join-Path $evidence 'runtime-source.txt') ("tag=$RuntimeTag`r`ncommit=$runtimeCommit`r`n")

$helperPath = Join-Path $src 'src\coreclr\vm\profilinghelper.inl'
$stockHelper = Get-Content $helperPath -Raw
$needle = @'
    CONTRACTL_END;

    // Inform user we're about to try attaching the profiler
'@
$replacement = @'
    CONTRACTL_END;

    // Granular diagnostics hard-disable must apply to attach as well as startup.
    if (CLRConfig::GetConfigValue(CLRConfig::EXTERNAL_EnableDiagnostics) == 0 ||
        CLRConfig::GetConfigValue(CLRConfig::EXTERNAL_EnableDiagnostics_Profiler) == 0)
    {
        return CORPROF_E_PROFILER_NOT_ATTACHABLE;
    }

    // Inform user we're about to try attaching the profiler
'@
if (-not $stockHelper.Contains($needle)) {
    throw 'patch anchor not found'
}
$fixedHelper = $stockHelper.Replace($needle, $replacement)
[IO.File]::WriteAllText($helperPath, $fixedHelper, [Text.UTF8Encoding]::new($false))

$fixDiff = git -C $src diff -- src/coreclr/vm/profilinghelper.inl | Out-String
Save (Join-Path $evidence 'PROPOSED_FIX.diff') $fixDiff
if ($fixDiff -notmatch 'EXTERNAL_EnableDiagnostics_Profiler') { throw 'fix diff missing guard' }

Run 'coreclr-fixed-build' {
    Push-Location $src
    try {
        .\build.cmd -subset clr -configuration Release -architecture x64
    }
    finally {
        Pop-Location
    }
} | Out-Null

$fixedCoreClr = Join-Path $src 'artifacts\bin\coreclr\windows.x64.Release\coreclr.dll'
if (-not (Test-Path $fixedCoreClr)) { throw 'fixed coreclr.dll missing' }
Copy-Item $fixedCoreClr (Join-Path $evidence 'coreclr.fixed.dll')

$nativeSource = Join-Path $src 'src\tests\profiler\native'
$prebuilt = Join-Path $src 'src\coreclr\pal\prebuilt\inc'
$markerSource = Join-Path $repo 'research\profiler-hard-disable\MarkerProfiler.cpp'
$profilerDll = Join-Path $nativeOut 'MarkerProfiler.dll'
$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
$vs = (& $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath | Select-Object -First 1)
if (-not $vs) { throw 'VC tools missing' }
$vcvars = Join-Path $vs 'VC\Auxiliary\Build\vcvars64.bat'
$compile = 'call "' + $vcvars + '" && cl.exe /nologo /std:c++20 /EHsc /MD /LD /FIcassert /DWIN32 /D_WINDOWS /DUNICODE /D_UNICODE /I"' +
    $nativeSource + '" /I"' + $prebuilt + '" "' + (Join-Path $nativeSource 'profiler.cpp') + '" "' +
    (Join-Path $nativeSource 'guids.cpp') + '" "' + $markerSource +
    '" /link /OUT:"' + $profilerDll +
    '" /EXPORT:DllGetClassObject /EXPORT:DllCanUnloadNow advapi32.lib ole32.lib oleaut32.lib'
Run 'native-profiler-build' { cmd.exe /d /s /c $compile } | Out-Null
if (-not (Test-Path $profilerDll)) { throw 'profiler DLL missing' }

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

Run 'victim-self-contained-build' {
    dotnet publish (Join-Path $victimDir 'Victim.csproj') -c Release -r win-x64 --self-contained true -p:UseAppHost=true -o (Join-Path $victimDir 'out') --nologo
} | Out-Null
Run 'client-build' {
    dotnet publish (Join-Path $clientDir 'Client.csproj') -c Release -r win-x64 --self-contained false -p:UseAppHost=true -o (Join-Path $clientDir 'out') --nologo
} | Out-Null
Run 'launcher-build' {
    dotnet publish (Join-Path $launcherDir 'Launcher.csproj') -c Release -o (Join-Path $launcherDir 'out') --nologo
} | Out-Null

$victimExe = Join-Path $victimDir 'out\Victim.exe'
$victimCoreClr = Join-Path $victimDir 'out\coreclr.dll'
$stockCoreClr = Join-Path $root 'coreclr.stock.dll'
$clientExe = Join-Path $clientDir 'out\Client.exe'
$launcherDll = Join-Path $launcherDir 'out\Launcher.dll'
$dotnetExe = (Get-Command dotnet).Source
if (-not (Test-Path $victimExe)) { throw 'victim apphost missing' }
if (-not (Test-Path $victimCoreClr)) { throw 'victim stock coreclr missing' }
Copy-Item $victimCoreClr $stockCoreClr
Copy-Item $stockCoreClr (Join-Path $evidence 'coreclr.stock.dll')

$runtimeVersion = [Diagnostics.FileVersionInfo]::GetVersionInfo($stockCoreClr).ProductVersion
Save (Join-Path $evidence 'stock-coreclr-version.txt') $runtimeVersion

$victims = [Collections.Generic.List[Diagnostics.Process]]::new()

function Clear-Markers {
    Get-ChildItem $protected -File -ErrorAction SilentlyContinue | Remove-Item -Force
}

function Start-Victim([string]$name, [string]$profilerDiagnostics) {
    Clear-Markers
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $victimExe
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.Environment['DOTNET_EnableDiagnostics'] = '1'
    $psi.Environment['DOTNET_EnableDiagnostics_IPC'] = '1'
    $psi.Environment['DOTNET_EnableDiagnostics_Profiler'] = $profilerDiagnostics
    $psi.Environment['ZDB_PROFILER_MARKER_DIR'] = $protected
    $process = [Diagnostics.Process]::Start($psi)
    if ($null -eq $process) { throw "failed to start $name" }
    $victims.Add($process)
    Start-Sleep -Seconds 3
    if ($process.HasExited) { throw "$name exited early: $($process.ExitCode)" }
    Save (Join-Path $evidence ($name + '-pid.txt')) ([string]$process.Id)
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

function Invoke-MediumAttach([string]$name, [Diagnostics.Process]$victim, [bool]$expectMarker) {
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
    if (Test-Path $clientLog) { Copy-Item $clientLog (Join-Path $evidence ($name + '-client.log')) }
    else { Save (Join-Path $evidence ($name + '-client.log')) 'CLIENT_LOG_MISSING' }
    if (Test-Path $launcherLog) { Copy-Item $launcherLog (Join-Path $evidence ($name + '-launcher.log')) }
    else { Save (Join-Path $evidence ($name + '-launcher.log')) 'LAUNCHER_LOG_MISSING' }

    $markers = Get-ChildItem $protected -File -ErrorAction SilentlyContinue | Sort-Object Name
    Save (Join-Path $evidence ($name + '-markers.txt')) (($markers | Select-Object -ExpandProperty Name) -join "`r`n")
    foreach ($marker in $markers) {
        Copy-Item $marker.FullName (Join-Path $evidence ($name + '-' + $marker.Name))
    }

    $hasDllMain = $null -ne ($markers | Where-Object Name -eq 'dllmain.txt')
    if ($expectMarker -and -not $hasDllMain) { throw "$name expected marker but none was present" }
    if (-not $expectMarker -and $hasDllMain) { throw "$name unexpectedly loaded the profiler" }
    return [int]$exit
}

try {
    Copy-Item $fixedCoreClr $victimCoreClr -Force
    $fixedBlockedVictim = Start-Victim 'fixed-disabled-victim' '0'
    $fixedBlockedExit = Invoke-MediumAttach 'fixed-disabled-attach' $fixedBlockedVictim $false
    Stop-Victim 'fixed-disabled-victim' $fixedBlockedVictim

    Copy-Item $fixedCoreClr $victimCoreClr -Force
    $fixedEnabledVictim = Start-Victim 'fixed-enabled-victim' '1'
    $fixedEnabledExit = Invoke-MediumAttach 'fixed-enabled-attach' $fixedEnabledVictim $true
    Stop-Victim 'fixed-enabled-victim' $fixedEnabledVictim

    Copy-Item $stockCoreClr $victimCoreClr -Force
    $revertVictim = Start-Victim 'revert-stock-victim' '0'
    $revertExit = Invoke-MediumAttach 'revert-stock-attach' $revertVictim $true
    Stop-Victim 'revert-stock-victim' $revertVictim

    $fixedClientLog = Get-Content (Join-Path $evidence 'fixed-disabled-attach-client.log') -Raw
    $revertClientLog = Get-Content (Join-Path $evidence 'revert-stock-attach-client.log') -Raw
    if ($fixedClientLog -notmatch 'MEDIUM_DIRECT_WRITE_DENIED=1') { throw 'fixed direct-write control missing' }
    if ($revertClientLog -notmatch 'MEDIUM_DIRECT_WRITE_DENIED=1') { throw 'revert direct-write control missing' }

    $summary = [ordered]@{
        schema = 'dotnet-profiler-hard-disable-causal-fix-v1'
        lane = $Lane
        sdk = $Sdk
        runtimeTag = $RuntimeTag
        runtimeCommit = $runtimeCommit
        stockRuntimeProductVersion = $runtimeVersion
        proposedFix = 'LoadProfilerForAttach rechecks EnableDiagnostics and EnableDiagnostics_Profiler before native DLL loading'
        fixedDisabled = [ordered]@{
            profilerDiagnostics = 0
            profilerMarkerAbsent = $true
            launcherExitCode = $fixedBlockedExit
        }
        fixedEnabledControl = [ordered]@{
            profilerDiagnostics = 1
            profilerMarkerPresent = $true
            launcherExitCode = $fixedEnabledExit
        }
        byteRevertToStock = [ordered]@{
            profilerDiagnostics = 0
            profilerMarkerPresent = $true
            launcherExitCode = $revertExit
        }
        decision = 'PASS_CAUSAL_FIX_AND_BYTE_REVERT'
    }

    $summary | ConvertTo-Json -Depth 10 | Set-Content -Encoding utf8 (Join-Path $evidence 'summary.json')
    $summary | ConvertTo-Json -Depth 10
    Write-Host 'PROFILER_HARD_DISABLE_CAUSAL_FIX_PASS=1'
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
