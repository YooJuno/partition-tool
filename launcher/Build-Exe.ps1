#Requires -Version 5.1
[CmdletBinding()]
param([string]$OutputPath = (Join-Path (Get-Location).Path 'PartitionTool.exe'))

$ErrorActionPreference = 'Stop'
$windows = [Environment]::GetFolderPath([Environment+SpecialFolder]::Windows)
$compilers = @(
    (Join-Path $windows 'Microsoft.NET\Framework64\v4.0.30319\csc.exe')
    (Join-Path $windows 'Microsoft.NET\Framework\v4.0.30319\csc.exe')
)
$compiler = $compilers | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
if (-not $compiler) { throw '.NET Framework C# compiler (csc.exe) could not be found.' }

$repo = Split-Path -Parent $PSScriptRoot
$app = Join-Path $repo 'PartitionTool.ps1'
$launcher = Join-Path $PSScriptRoot 'PartitionToolLauncher.cs'
$manifest = Join-Path $PSScriptRoot 'PartitionTool.manifest'
$exe = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
& $compiler /nologo /target:winexe /platform:anycpu /optimize+ /codepage:65001 /reference:System.Windows.Forms.dll "/win32manifest:$manifest" "/resource:$app,PartitionTool.ps1" "/out:$exe" $launcher
if ($LASTEXITCODE -ne 0) { throw "Compilation failed with exit code $LASTEXITCODE." }

Get-Item -LiteralPath $exe
