# Build a standalone Windows x64 package with CPU and HIP vision. No GPU, model, or local service required.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$RocmRoot,
    [Parameter(Mandatory)][string]$RocmVersion,
    [Parameter(Mandatory)][string]$ChatUiDir,
    [Parameter(Mandatory)][ValidatePattern('^[0-9][A-Za-z0-9.+_-]{0,63}$')][string]$Version
)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\..')).Path
$rocm = (Resolve-Path -LiteralPath $RocmRoot).Path
$chat = (Resolve-Path -LiteralPath $ChatUiDir).Path
$lab = Join-Path $root 'build\polystrata-q4-gfx1100'
$src = Join-Path $lab 'source'
$build = Join-Path $lab 'hip-windows'
$dist = Join-Path $lab 'dist'
$stage = Join-Path $lab "kvmem-windows-gfx1100-$Version"
$zipFile = Join-Path $dist "kvmem-windows-gfx1100-$Version.zip"
foreach ($path in @($stage, $zipFile, "$zipFile.sha256")) {
    if (Test-Path -LiteralPath $path) { throw "Output already exists: $path" }
}

# Use the runner's native MSVC linker and Windows SDK with ROCm Clang.
if (!(Get-Command cl.exe -ErrorAction SilentlyContinue) -or !$env:VSCMD_ARG_TGT_ARCH -or $env:VSCMD_ARG_TGT_ARCH -ne 'x64') {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    $vs = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if ($LASTEXITCODE -or !$vs) { throw 'Visual Studio x64 C++ tools were not found' }
    Import-Module (Join-Path $vs 'Common7\Tools\Microsoft.VisualStudio.DevShell.dll')
    Enter-VsDevShell -VsInstallPath $vs -SkipAutomaticLocation -DevCmdArguments '-arch=x64 -host_arch=x64'
}
& (Join-Path $PSScriptRoot 'build-polystrata-gfx1100-lab.ps1') -RocmRoot $rocm -Jobs 2 -WorkerOnly -WithVision

# Build a relocatable Python runtime; copying a venv would retain runner paths.
$runtime = Join-Path $lab 'portable-python'
$embedArchive = Join-Path $lab 'python-embed.zip'
if (Test-Path -LiteralPath $runtime) { throw "Python staging directory already exists: $runtime" }
$pythonVersion = & python -c "import platform; print(platform.python_version())"
if ($LASTEXITCODE -or $pythonVersion -notmatch '^3\.\d+\.\d+$') { throw 'Expected a stable Python version' }
Invoke-WebRequest -Uri "https://www.python.org/ftp/python/$pythonVersion/python-$pythonVersion-embed-amd64.zip" -OutFile $embedArchive
Expand-Archive -LiteralPath $embedArchive -DestinationPath $runtime
$runtimePaths = @(Get-ChildItem -LiteralPath $runtime -Filter 'python*._pth' -File)
if ($runtimePaths.Count -ne 1) { throw 'Unexpected Python runtime layout' }
Add-Content -LiteralPath $runtimePaths[0].FullName -Value 'Lib\site-packages' -Encoding ascii
& python -m pip install --disable-pip-version-check --no-cache-dir --only-binary=:all: `
    --target (Join-Path $runtime 'Lib\site-packages') -r (Join-Path $src 'terminal\requirements.txt')
if ($LASTEXITCODE) { throw 'Portable Python dependencies failed to install' }

$validation = Join-Path $lab 'cloud-validation.json'
$worker = Join-Path $build 'strata-poly.exe'
$visionWorker = Join-Path $lab 'vision-cpu-windows/bin/strata-vision.exe'
$visionHipWorker = Join-Path $lab 'vision-hip-windows/bin/strata-vision-hip.exe'
@{
    scope = 'cloud build and no-model package validation only'
    target = 'windows-x64-hip-gfx1100'
    rocm_version = $RocmVersion
    commit = $env:GITHUB_SHA
    gpu_inference = 'not run'
    model_quality = 'not run'
    worker_sha256 = (Get-FileHash -LiteralPath $worker -Algorithm SHA256).Hash.ToLowerInvariant()
} | ConvertTo-Json | Set-Content -LiteralPath $validation -Encoding utf8

& (Join-Path $PSScriptRoot 'package-polystrata.ps1') -Worker $worker -VisionWorker $visionWorker -VisionHipWorker $visionHipWorker -PolystrataSource $src `
    -Backend hip -HipArchs gfx1100 -RocmRoot $rocm -RocmVersion $RocmVersion -Target 'amd-rx7000-gfx1100-experimental' `
    -OutputDir $stage -ChatUiDir $chat -PythonRuntime $runtime -ValidationReport $validation -Version $Version

# Check the same launch entry used by the package, then import the controller.
$packagedPython = Join-Path $stage 'runtime/python/python.exe'
& $packagedPython -I (Join-Path $stage 'scripts/local-console.py') --help
if ($LASTEXITCODE) { throw 'Packaged console import failed' }
$psHost = (Get-Process -Id $PID).Path
& $psHost -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $stage 'scripts/windows/start-ui.ps1') -Check
if ($LASTEXITCODE) { throw 'Packaged launch entry failed its check' }
$exe = Join-Path $stage 'workers/polystrata/strata-poly.exe'
$oldPath = $env:PATH
try {
    $env:PATH = (Join-Path $stage 'workers/polystrata/rocm/bin') + ';' + (Join-Path $env:SystemRoot 'System32')
    $helpText = & $exe --help 2>&1 | Out-String
    if (($LASTEXITCODE -notin @(0,2)) -or $helpText -notmatch '(?m)^\s*--qwen4-kv-v4\s') {
        throw 'Packaged backend does not advertise the mixed KV flag'
    }
} finally { $env:PATH = $oldPath }

# Exercise the bundled Python launcher and vision auto-selection, not just --help.
$launchFixture = Join-Path $lab "launch-check-$Version"
New-Item -ItemType Directory -Path $launchFixture | Out-Null
$fixtureModel = Join-Path $launchFixture 'test.gguf'
$fixtureMmproj = Join-Path $launchFixture 'test-mmproj.gguf'
[IO.File]::WriteAllBytes($fixtureModel, [byte[]]@())
[IO.File]::WriteAllBytes($fixtureMmproj, [byte[]]@())
$launcher = Join-Path $stage 'scripts/windows/start-backend.ps1'
foreach ($residency in @('cpu','resident')) {
    $plan = & $launcher -Backend polystrata -Model $fixtureModel -Mmproj $fixtureMmproj `
        -Gpu 0 -Budget 98304 -KvType q8_0 -Vision -VisionResidency $residency -DryRun | ConvertFrom-Json
    $flag = [array]::IndexOf($plan.argv, '--vision-worker')
    $expected = if ($residency -eq 'cpu') { 'strata-vision.exe' } else { 'strata-vision-hip.exe' }
    $expectedPath = Join-Path (Split-Path -Parent $exe) $expected
    if ($flag -lt 0 -or $plan.argv[$flag + 1] -ne $expectedPath) {
        throw "Packaged launch plan for $residency did not choose $expected"
    }
}

# Keep the whole staged package under one top-level directory in the ZIP.
New-Item -ItemType Directory -Path $dist -Force | Out-Null
& python -X utf8 -m zipfile -c $zipFile $stage
if ($LASTEXITCODE) { throw 'ZIP creation failed' }
$checkZip = @'
import sys
from zipfile import ZipFile

with ZipFile(sys.argv[1]) as archive:
    bad = archive.testzip()
    if bad is not None:
        raise SystemExit(f"ZIP CRC mismatch: {bad}")
    files = {name.partition("/")[2] for name in archive.namelist()}
    required = {"START-HERE-CN.bat", "BUILD-INFO.json", "SHA256SUMS", "ui/dist/index.html",
                "runtime/python/python.exe", "workers/polystrata/strata-poly.exe",
                "workers/polystrata/strata-vision.exe", "workers/polystrata/strata-vision-hip.exe"}
    if required - files:
        raise SystemExit(f"ZIP is missing: {', '.join(sorted(required - files))}")
'@
$checkZip | python -X utf8 - $zipFile
if ($LASTEXITCODE) { throw 'ZIP integrity check failed' }
$hash = (Get-FileHash -LiteralPath $zipFile -Algorithm SHA256).Hash.ToLowerInvariant()
"$hash  $([IO.Path]::GetFileName($zipFile))" | Set-Content -LiteralPath "$zipFile.sha256" -Encoding ascii -NoNewline
Write-Output "Ready: $zipFile"
