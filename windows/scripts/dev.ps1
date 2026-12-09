#Requires -Version 5.1
<#
.SYNOPSIS
    FileBox Windows 一键开发调试启动脚本 (dev.ps1)
#>
$ErrorActionPreference = "Stop"
$ScriptDir   = Split-Path -Parent $MyInvocation.MyCommand.Definition
$WindowsRoot = Split-Path -Parent $ScriptDir
$LocalDir    = Join-Path $WindowsRoot ".local"

# 执行快速环境校验与 shared/*.py 同步（若存在局部 Node / Cargo 自动挂载到当前会话 PATH）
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
    & npx tauri dev
} finally {
    Pop-Location
}
