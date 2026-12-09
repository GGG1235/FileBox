#Requires -Version 5.1
<#
.SYNOPSIS
    FileBox Windows 一键 Release 编译脚本 (build.ps1)
.DESCRIPTION
    仅编译前端资源与 Rust Release 主程序二进制 (FileBox.exe)，不执行耗时的安装包压缩，适合快速验证编译。
#>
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
    Write-Host "`n==> 正在构建前端 (TypeScript + Vite) 与 Rust Release 二进制..." -ForegroundColor Cyan
    & npx tauri build --no-bundle
    if ($LASTEXITCODE -ne 0) { throw "Tauri Release 编译失败" }
    $exePath = Join-Path $WindowsRoot "src-tauri\target\release\filebox.exe"
    Write-Host "`n[OK] 编译完成！二进制输出位置: $exePath" -ForegroundColor Green
} finally {
    Pop-Location
}
