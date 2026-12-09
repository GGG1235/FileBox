#Requires -Version 5.1
<#
.SYNOPSIS
    FileBox Windows 一键完整打包脚本 (package.ps1)
.DESCRIPTION
    生成：
    1. 绿色免安装便携目录与压缩包：windows/dist-release/FileBox-Windows-x64-Portable(.zip)
       （内置 FileBox.exe + 7z/unrar + Ren'Py 7.8.7 & 8.6.2 双引擎 + 预置 Data 目录，拷到任意电脑解压即用）
    2. Windows NSIS 安装包（若加 -WithInstaller 参数）：FileBox_x64-setup.exe
#>
param(
    [switch]$WithInstaller,
    [switch]$SkipZip
)

$ErrorActionPreference = "Stop"
$ScriptDir   = Split-Path -Parent $MyInvocation.MyCommand.Definition
$WindowsRoot = Split-Path -Parent $ScriptDir
$LocalDir    = Join-Path $WindowsRoot ".local"

& (Join-Path $ScriptDir "setup-env.ps1") -Quick

if (Test-Path (Join-Path $LocalDir "node\node.exe")) {
    $env:PATH = "$(Join-Path $LocalDir 'node');$env:PATH"
}
if (Test-Path (Join-Path $LocalDir "cargo\bin\cargo.exe")) {
    $env:CARGO_HOME  = Join-Path $LocalDir "cargo"
    $env:RUSTUP_HOME = Join-Path $LocalDir "rustup"
    $env:PATH        = "$(Join-Path $LocalDir 'cargo\bin');$env:PATH"
}

Push-Location $WindowsRoot
try {
    if ($WithInstaller) {
        Write-Host "`n==> 正在构建 Release 主程序与 NSIS 安装包..." -ForegroundColor Cyan
        & npx tauri build --bundles nsis
    } else {
        Write-Host "`n==> 正在构建 Release 主程序..." -ForegroundColor Cyan
        & npx tauri build --no-bundle
    }
    if ($LASTEXITCODE -ne 0) { throw "Tauri 打包构建失败" }

    $DistRoot    = Join-Path $WindowsRoot "dist-release"
    $PortableDir = Join-Path $DistRoot "FileBox-Windows-x64-Portable"
    if (Test-Path $PortableDir) { Remove-Item $PortableDir -Recurse -Force }
    New-Item -ItemType Directory -Path $PortableDir -Force | Out-Null

    $BuiltExe = Join-Path $WindowsRoot "src-tauri\target\release\filebox.exe"
    if (-not (Test-Path $BuiltExe)) { throw "未找到编译产物: $BuiltExe" }

    Copy-Item -Path $BuiltExe -Destination (Join-Path $PortableDir "FileBox.exe") -Force

    Write-Host "==> 正在组装局部双引擎运行时与解压组件..." -ForegroundColor Cyan
    $SrcRes = Join-Path $WindowsRoot "src-tauri\resources"
    $DstRes = Join-Path $PortableDir "resources"
    Copy-Item -Path $SrcRes -Destination $DstRes -Recurse -Force

    foreach ($sub in @("Imports", "Games", "Saves", "Config")) {
        New-Item -ItemType Directory -Path (Join-Path $PortableDir "Data\$sub") -Force | Out-Null
    }

    if ($WithInstaller) {
        $nsisDir = Join-Path $WindowsRoot "src-tauri\target\release\bundle\nsis"
        if (Test-Path $nsisDir) {
            Get-ChildItem -Path $nsisDir -Filter "*.exe" | ForEach-Object {
                Copy-Item $_.FullName (Join-Path $DistRoot $_.Name) -Force
                Write-Host "  [安装包已导出] $(Join-Path $DistRoot $_.Name)" -ForegroundColor Green
            }
        }
    }

    if (-not $SkipZip) {
        $ZipOut   = Join-Path $DistRoot "FileBox-Windows-x64-Portable.zip"
        $SevenZip = Join-Path $SrcRes "bin\7z.exe"
        if (Test-Path $ZipOut) { Remove-Item $ZipOut -Force }
        Write-Host "==> 正在打包绿色免安装压缩包: $ZipOut ..." -ForegroundColor Cyan
        if (Test-Path $SevenZip) {
            & $SevenZip a -tzip -mx=5 -y $ZipOut $PortableDir | Out-Null
        } else {
            Compress-Archive -Path $PortableDir -DestinationPath $ZipOut -Force
        }
        Write-Host "  [绿色压缩包就绪] $ZipOut" -ForegroundColor Green
    }

    Write-Host "`n[OK] 打包全部完成！产物目录: $PortableDir" -ForegroundColor Green
} finally {
    Pop-Location
}
