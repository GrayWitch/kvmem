# Run from an x64 Visual Studio Developer PowerShell with a Windows ROCm SDK.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$RocmRoot,
    [ValidateRange(1,16)][int]$Jobs = 4,
    [switch]$WorkerOnly,
    [switch]$WithVision
)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\..')).Path
$lab = Join-Path $root 'build\polystrata-q4-gfx1100'
$source = Join-Path $lab 'source'
$build = Join-Path $lab 'hip-windows'
$rocm = (Resolve-Path -LiteralPath $RocmRoot).Path
foreach ($required in @('cl.exe', 'cmake.exe', 'ctest.exe', 'ninja.exe', 'python.exe', 'git.exe')) {
    if (-not (Get-Command $required -ErrorAction SilentlyContinue)) {
        throw "Missing $required. Open the Visual Studio C++ x64 Developer PowerShell and make CMake, Ninja, Python and Git available."
    }
}
$clang = Join-Path $rocm 'lib\llvm\bin\clang.exe'
$clangxx = Join-Path $rocm 'lib\llvm\bin\clang++.exe'
$bitcode = Join-Path $rocm 'lib\llvm\amdgcn\bitcode'
foreach ($required in @($clang, $clangxx, (Join-Path $bitcode 'hip.bc'), (Join-Path $rocm 'bin\amdhip64_7.dll'))) {
    if (-not (Test-Path -LiteralPath $required -PathType Leaf)) { throw "Incomplete Windows ROCm SDK: missing $required" }
}
& python (Join-Path $root 'scripts\prepare-polystrata-lab.py') --checkout $source
if ($LASTEXITCODE -ne 0) { throw 'Source verification failed' }

$env:HIP_PLATFORM = 'amd'
$env:HIP_PATH = $rocm
$env:ROCM_PATH = $rocm
$env:PATH = (Join-Path $rocm 'bin') + [IO.Path]::PathSeparator + (Split-Path -Parent $clang) + [IO.Path]::PathSeparator + $env:PATH
$unixRocm = $rocm.Replace('\','/')
$unixBitcode = $bitcode.Replace('\','/')
$unixClang = $clang.Replace('\','/')
$unixClangxx = $clangxx.Replace('\','/')
$unixKvmem = (Join-Path $root 'kvmem').Replace('\','/')
$testSetting = if ($WorkerOnly) { 'OFF' } else { 'ON' }
$rocmFlags = '--rocm-path="' + $unixRocm + '" --rocm-device-lib-path="' + $unixBitcode + '"'
$hipToolchain = @("-DCMAKE_C_COMPILER:FILEPATH=$unixClang","-DCMAKE_CXX_COMPILER:FILEPATH=$unixClangxx",
    "-DCMAKE_HIP_COMPILER:FILEPATH=$unixClangxx","-DCMAKE_HIP_COMPILER_ROCM_ROOT:PATH=$unixRocm",
    "-DCMAKE_PREFIX_PATH:PATH=$unixRocm","-DCMAKE_HIP_FLAGS=$rocmFlags")
$cmake = @('-S',(Join-Path $source 'engine'),'-B',$build,'-G','Ninja',
    '-DCMAKE_BUILD_TYPE=Release','-DSTRATA_ENABLE_HIP=ON','-DSTRATA_ENABLE_CUDA=OFF',
    "-DSTRATA_BUILD_TESTS=$testSetting",'-DSTRATA_PORTABLE=ON','-DGGML_CCACHE=OFF',
    '-DSTRATA_BUILD_SPLIT=OFF','-DSTRATA_NATIVE_EXPERTS=ON',
    '-DCMAKE_HIP_ARCHITECTURES=gfx1100',"-DSTRATA_KVMEM_SOURCE_DIR:PATH=$unixKvmem") + $hipToolchain
& cmake @cmake
if ($LASTEXITCODE -ne 0) { throw 'Windows HIP configuration failed' }
$targets = @('strata-poly')
if (!$WorkerOnly) { $targets += @('poly_qwen4_test','poly_kvmem_history_test','poly_kvmem_sessions_test') }
& cmake --build $build --parallel $Jobs --target @targets
if ($LASTEXITCODE -ne 0) { throw 'Windows HIP build failed' }
Write-Host "Worker: $(Join-Path $build 'strata-poly.exe')"
if ($WithVision) {
    $visionRoot = Join-Path $source 'terminal/tools/vision'
    $visionCmake = @('-S',$visionRoot,'-G','Ninja','-DCMAKE_BUILD_TYPE=Release',
        '-DSTRATA_PORTABLE=ON','-DSTRATA_VISION_CUDA=OFF')
    foreach ($backend in @('cpu','hip')) {
        $visionBuild = Join-Path $lab "vision-$backend-windows"
        $variant = if ($backend -eq 'hip') {
            @('-DSTRATA_VISION_HIP=ON','-DSTRATA_VISION_HIP_ARCHS=gfx1100',"-DCMAKE_CXX_FLAGS=$rocmFlags") + $hipToolchain
        } else {
            @('-DSTRATA_VISION_HIP=OFF','-DCMAKE_C_COMPILER=cl','-DCMAKE_CXX_COMPILER=cl')
        }
        & cmake @visionCmake -B $visionBuild @variant
        if ($LASTEXITCODE -ne 0) { throw "Windows $backend vision configuration failed" }
        & cmake --build $visionBuild --parallel $Jobs --target strata-vision
        if ($LASTEXITCODE -ne 0) { throw "Windows $backend vision build failed" }
    }
}
if (!$WorkerOnly) {
    Write-Host "Run when the GPU is available: ctest --test-dir `"$build`" --output-on-failure -R `"^(poly_qwen4_test|poly_kvmem_history_test|poly_kvmem_sessions_test)$`""
}
