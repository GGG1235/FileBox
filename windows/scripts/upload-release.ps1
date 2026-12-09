#Requires -Version 5.1
<#
.SYNOPSIS
    将打包好的 FileBox-Windows-x64-Portable.zip 自动上传至 GitHub Releases 并同步更新 Release 说明
.DESCRIPTION
    自动从环境变量 GITHUB_TOKEN 或 ~/.env 文件读取令牌（全程不回显令牌），上传附件并更新 v1.0.0 Release Markdown。
#>
param(
    [string]$Tag = "v1.0.0",
    [string]$Repo = "GGG1235/FileBox"
)

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$ScriptDir   = Split-Path -Parent $MyInvocation.MyCommand.Definition
$WindowsRoot = Split-Path -Parent $ScriptDir
$ZipPath     = Join-Path $WindowsRoot "dist-release\FileBox-Windows-x64-Portable.zip"

if (-not (Test-Path $ZipPath)) {
    throw "未找到待上传的发布包: $ZipPath ，请先运行 package.bat"
}

$Token = $env:GITHUB_TOKEN
if (-not $Token) { $Token = $env:GH_TOKEN }
if (-not $Token) {
    $dotEnv = Join-Path $env:USERPROFILE ".env"
    if (Test-Path $dotEnv) {
        foreach ($line in (Get-Content $dotEnv)) {
            if ($line -match "^(GITHUB_TOKEN|GH_TOKEN)=(.+)$") {
                $Token = $Matches[2].Trim().Trim('"').Trim("'")
                break
            }
        }
    }
}

if (-not $Token) {
    throw "未检测到 GITHUB_TOKEN，请先在 ~/.env 中配置具有 repo 权限的 GitHub Personal Access Token。"
}

$Headers = @{
    "Authorization"        = "Bearer $Token"
    "Accept"               = "application/vnd.github+json"
    "X-GitHub-Api-Version" = "2022-11-28"
    "User-Agent"           = "FileBox-Release-Uploader"
}

Write-Host "==> 正在查询 Release ($Repo @ $Tag)..." -ForegroundColor Cyan
$rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/tags/$Tag" -Headers $Headers -Method Get

$AssetName = "FileBox-Windows-x64-Portable.zip"
$existingAsset = $rel.assets | Where-Object { $_.name -eq $AssetName } | Select-Object -First 1
if ($existingAsset) {
    Write-Host "  检测到同名旧附件 ($AssetName)，正在移除旧版本..." -ForegroundColor Yellow
    Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/assets/$($existingAsset.id)" -Headers $Headers -Method Delete | Out-Null
}

$UploadUrl = "https://uploads.github.com/repos/$Repo/releases/$($rel.id)/assets?name=$AssetName"
$FileSizeMB = [Math]::Round((Get-Item $ZipPath).Length / 1MB, 2)
Write-Host "==> 正在上传 $AssetName ($FileSizeMB MB) 至 GitHub Release..." -ForegroundColor Cyan

$curlCmd = Get-Command "curl.exe" -ErrorAction SilentlyContinue
if ($curlCmd) {
    & curl.exe -L --fail --retry 3 `
        -X POST `
        -H "Authorization: Bearer $Token" `
        -H "Accept: application/vnd.github+json" `
        -H "Content-Type: application/zip" `
        --data-binary "@$ZipPath" `
        $UploadUrl -o NUL
    if ($LASTEXITCODE -ne 0) { throw "curl 上传 Release 附件失败" }
} else {
    $upHeaders = $Headers.Clone()
    $upHeaders["Content-Type"] = "application/zip"
    Invoke-RestMethod -Uri $UploadUrl -Headers $upHeaders -Method Post -InFile $ZipPath | Out-Null
}

Write-Host "==> 正在同步更新 Release Markdown 说明..." -ForegroundColor Cyan
$NewBody = @"
## FileBox v1.0.0 跨平台正式版发布

支持 **Windows 10/11 (x64)**、**macOS (Apple Silicon)** 与 **iOS / iPadOS** 的双引擎 Ren'Py（7.8.7 & 8.6.2）本地隐私游戏容器。

### 附件说明
- **`FileBox-Windows-x64-Portable.zip`**：Windows 10 / 11 (x64) 纯绿色免安装便携版，解压到任意目录双击 `FileBox.exe` 即用（内置双引擎与解压组件，数据全局部隔离于 `Data\` 目录）。
- **`FileBox-macOS.dmg`**：macOS 13.0+（Apple Silicon）安装包，双击后拖入 `Applications` 即可；首次打开若提示未公证，终端执行 `xattr -cr /Applications/FileBox.app` 后打开。
- **`FileBox-iOS.ipa`**：iOS / iPadOS 16.0+ 通用安装包，支持 Sideloadly / AltStore / TrollStore 安装。

### 核心亮点
- 内置 Ren'Py 7.8.7 (Python 2.7) + Ren'Py 8.6.2 (Python 3.12) 双隔离引擎
- 支持 ZIP / RAR / 7z 分卷与伪装后缀解压、密码本自动解锁、3 层嵌套接力与自动剥壳
- 无焦点悬浮辅助球、自动实时快照秒回、Windows **全局老板键 (`Alt+Q`)** 与 iOS 应用内 0 秒挂起回书架
- Windows / macOS / iOS 三端局域网零下载流式直玩（支持手机个人热点）与一键快传
- 全局中文缺字自动回退与 WebP 并行画质瘦身
- 内置 Ren'Py 7.8.7 显存纹理泄漏修复与 iOS 统一内存护栏

详细安装、使用与跨电脑源码构建教程请参阅仓库主页 [README.md](https://github.com/GGG1235/FileBox#readme)。
"@

$patchPayload = @{ body = $NewBody } | ConvertTo-Json -Depth 4
$patchBytes = [System.Text.Encoding]::UTF8.GetBytes($patchPayload)
Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/$($rel.id)" -Headers $Headers -Method Patch -Body $patchBytes -ContentType "application/json; charset=utf-8" | Out-Null

Write-Host "`n[OK] Release 上传与说明更新全部完成！查看地址: $($rel.html_url)" -ForegroundColor Green
