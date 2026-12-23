# Build and package the Windows Qt 6 desktop app + checksums into dist/.
param(
    [string]$Version = "0.0.1",
    [string]$QtPrefix = $env:Qt6_DIR,
    [string]$Zig = $(if ($env:ZIG) { $env:ZIG } else { "zig" })
)

$ErrorActionPreference = "Stop"
$Root = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
Set-Location $Root

$BuildDir = Join-Path ([System.IO.Path]::GetTempPath()) ("wavesearch-win-pkg-" + [System.Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $BuildDir | Out-Null

try {
    Write-Host "Building libwavesearch..."
    Push-Location (Join-Path $Root "core")
    & $Zig build lib -Doptimize=safe
    Pop-Location

    $CmakeArgs = @(
        "-S", "desktop",
        "-B", (Join-Path $BuildDir "cmake"),
        "-DCMAKE_BUILD_TYPE=Release",
        "-DWAVESEARCH_CORE_LIBRARY=" + (Join-Path $Root "core\zig-out\lib\wavesearch.lib")
    )
    if ($QtPrefix) {
        $CmakeArgs += "-DCMAKE_PREFIX_PATH=$QtPrefix"
    }

    cmake @CmakeArgs
    cmake --build (Join-Path $BuildDir "cmake") --config Release --parallel
    ctest --test-dir (Join-Path $BuildDir "cmake") -C Release --output-on-failure

    $Stage = Join-Path $BuildDir "WaveSearch-$Version-windows-x86_64"
    New-Item -ItemType Directory -Path $Stage | Out-Null

    $ExeCandidates = @(
        (Join-Path $BuildDir "cmake\Release\WaveSearch.exe"),
        (Join-Path $BuildDir "cmake\WaveSearch.exe")
    )
    $Exe = $ExeCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $Exe) { throw "WaveSearch.exe was not produced" }

    Copy-Item $Exe (Join-Path $Stage "WaveSearch.exe")
    Copy-Item LICENSE, THIRD_PARTY_NOTICES.md $Stage

    $WinDeployQt = Get-Command windeployqt -ErrorAction SilentlyContinue
    if ($WinDeployQt) {
        & $WinDeployQt.Source --release --no-translations (Join-Path $Stage "WaveSearch.exe")
    }

    $OutDir = Join-Path $Root "dist\WaveSearch-$Version-windows-x86_64"
    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
    $Archive = Join-Path $OutDir "WaveSearch-$Version-windows-x86_64.zip"
    if (Test-Path $Archive) { Remove-Item $Archive -Force }
    Compress-Archive -Path $Stage -DestinationPath $Archive

    $Hash = (Get-FileHash -Algorithm SHA256 $Archive).Hash.ToLower()
    "$Hash  $(Split-Path -Leaf $Archive)" | Set-Content -Encoding Ascii (Join-Path $OutDir "SHA256SUMS")
    Write-Host "Packaged $Archive"
} finally {
    Remove-Item -Recurse -Force $BuildDir -ErrorAction SilentlyContinue
}
