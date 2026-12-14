[CmdletBinding()]
param([switch]$AntigravityOnly)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$compilerCandidates = @(
    (Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'),
    (Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe')
)
$compiler = $compilerCandidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if ($null -eq $compiler) { throw 'The .NET Framework C# compiler was not found.' }

$agOutput = Join-Path $PSScriptRoot 'indexer\Antigravity.Usage.dll'
& $compiler /nologo /target:library /optimize+ /reference:System.Runtime.Serialization.dll /out:$agOutput (Join-Path $PSScriptRoot 'indexer\Antigravity.Usage.cs') (Join-Path $PSScriptRoot 'indexer\Antigravity.Project.cs')
if ($LASTEXITCODE -ne 0) { throw "Antigravity build failed with exit code $LASTEXITCODE" }
Write-Output "Built $agOutput"
if ($AntigravityOnly) { return }

# Build the JSONL indexer library (used by TokenRader.Core.psm1)
$indexerSource = Join-Path $PSScriptRoot 'indexer\TokenRader.Indexer.cs'
$repairSource = Join-Path $PSScriptRoot 'indexer\TokenRader.SingleSourceRepair.cs'
$indexerOutput = Join-Path $PSScriptRoot 'indexer\TokenRader.Indexer.dll'
$sqliteRef = Join-Path $PSScriptRoot 'indexer\System.Data.SQLite.dll'
& $compiler /nologo /target:library /reference:System.Runtime.Serialization.dll /reference:$sqliteRef /optimize+ /out:$indexerOutput $indexerSource $repairSource
if ($LASTEXITCODE -ne 0) { throw "Indexer build failed with exit code $LASTEXITCODE" }
Write-Output "Built $indexerOutput"
