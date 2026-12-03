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
$needle = '.\build.cmd -subset clr -configuration Release -architecture x64'
$replacement = '.\build.cmd -subset clr -configuration Release -arch x64'
if (-not $text.Contains($needle)) {
    throw 'CoreCLR build-flag patch anchor missing'
}
[IO.File]::WriteAllText($patched, $text.Replace($needle, $replacement), [Text.UTF8Encoding]::new($false))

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
