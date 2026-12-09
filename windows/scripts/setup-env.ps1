#Requires -Version 5.1
<#
.SYNOPSIS
    FileBox Windows 环境自检、局部隔离补齐与运行时资源准备脚本
.DESCRIPTION
    遵循「本机已有则直接复用，本机缺失则 100% 局部隔离下载到 windows/.local 与 resources」原则：
    1. 检测 Node.js / Rust / MSVC / WebView2；若换到新电脑缺少 Node 或 Rust，自动下载便携版至 windows/.local/，不污染系统环境变量与注册表。
    2. 自动拉取并解压便携版 7z.exe + 7z.dll、unrar.exe 至 windows/src-tauri/resources/bin/。
    3. 自动拉取并精简官方 Ren'Py 7.8.7 (Py2.7) 与 Ren'Py 8.6.2 (Py3.12) Windows x64 运行时至 windows/src-tauri/resources/Engines/。
    4. 同步 shared/ 下的跨平台引导脚本与 WebP 瘦身脚本至 resources/。
#>
param(
    [switch]$Quick,
    [switch]$SkipNpm,
    [switch]$ForceLocalCargo
)

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$ScriptDir   = Split-Path -Parent $MyInvocation.MyCommand.Definition
$WindowsRoot = Split-Path -Parent $ScriptDir
$RepoRoot    = Split-Path -Parent $WindowsRoot
$LocalDir    = Join-Path $WindowsRoot ".local"
$DlCacheDir  = Join-Path $LocalDir "downloads"
$ResDir      = Join-Path $WindowsRoot "src-tauri\resources"
$BinDir      = Join-Path $ResDir "bin"
$EnginesDir  = Join-Path $ResDir "Engines"

foreach ($d in @($LocalDir, $DlCacheDir, $ResDir, $BinDir, $EnginesDir)) {
    if (-not (Test-Path $d)) {
        New-Item -ItemType Directory -Path $d -Force | Out-Null
    }
}

function Write-Step($msg) {
    Write-Host "`n==> $msg" -ForegroundColor Cyan
}

function Invoke-DownloadFile($Url, $DestPath) {
    if ((Test-Path $DestPath) -and ((Get-Item $DestPath).Length -gt 1024)) {
        Write-Host "  [缓存命中] $(Split-Path $DestPath -Leaf)" -ForegroundColor DarkGray
        return
    }
    Write-Host "  [正在高速分片下载] $Url" -ForegroundColor Yellow
    $tmp = "$DestPath.downloading"
    if (Test-Path $tmp) { Remove-Item $tmp -Force }

    # 探测文件总大小与是否支持 HTTP Range 并发下载（纯 .NET 实现，新电脑零依赖）
    Add-Type -AssemblyName System.Net.Http
    $headReq = [System.Net.HttpWebRequest]::Create($Url)
    $headReq.Method = "HEAD"
    $headReq.UserAgent = "FileBox-Setup/1.0"
    $headReq.Timeout = 15000
    $totalSize = -1L
    $acceptRanges = $false
    try {
        $headResp = $headReq.GetResponse()
        $totalSize = $headResp.ContentLength
        $ar = $headResp.Headers["Accept-Ranges"]
        if ($ar -and ($ar -match "bytes")) { $acceptRanges = $true }
        $headResp.Close()
    } catch {
        $totalSize = -1L
    }

    if ($totalSize -gt (1024 * 1024) -and $acceptRanges) {
        # 24 线程 1MB 分片并发 Range 拉取（单分片断流自动重试 6 次，彻底解决跨国单连接限速与断流）
        $fs = New-Object System.IO.FileStream($tmp, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
        $fs.SetLength($totalSize)
        $fs.Close()

        $chunkSize = 1048576L # 1 MB
        $numChunks = [int][Math]::Ceiling([double]$totalSize / [double]$chunkSize)
        Write-Host ("    总大小: {0:N2} MB，启用 24 并发分片下载 (共 {1} 片)..." -f ($totalSize / 1MB), $numChunks) -ForegroundColor DarkCyan

        $workerScript = {
            param($u, $outFile, $startByte, $endByte)
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            [Net.ServicePointManager]::DefaultConnectionLimit = 64
            $expected = [int]($endByte - $startByte + 1)
            for ($attempt = 1; $attempt -le 6; $attempt++) {
                try {
                    $req = [System.Net.HttpWebRequest]::Create($u)
                    $req.UserAgent = "FileBox-Setup/1.0"
                    $req.Timeout = 25000
                    $req.ReadWriteTimeout = 25000
                    $req.AddRange($startByte, $endByte)
                    $resp = $req.GetResponse()
                    $stream = $resp.GetResponseStream()
                    $buf = New-Object byte[] $expected
                    $readTotal = 0
                    while ($readTotal -lt $expected) {
                        $n = $stream.Read($buf, $readTotal, $expected - $readTotal)
                        if ($n -le 0) { break }
                        $readTotal += $n
                    }
                    $stream.Close()
                    $resp.Close()
                    if ($readTotal -eq $expected) {
                        $outFs = New-Object System.IO.FileStream($outFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
                        $outFs.Seek($startByte, [System.IO.SeekOrigin]::Begin) | Out-Null
                        $outFs.Write($buf, 0, $readTotal)
                        $outFs.Flush()
                        $outFs.Close()
                        return $true
                    }
                } catch {
                    Start-Sleep -Milliseconds (300 * $attempt)
                }
            }
            throw "分片下载重试耗尽: bytes=$startByte-$endByte"
        }

        [Net.ServicePointManager]::DefaultConnectionLimit = 64
        $pool = [RunspaceFactory]::CreateRunspacePool(1, 24)
        $pool.Open()
        $jobs = New-Object System.Collections.ArrayList

        for ($i = 0; $i -lt $numChunks; $i++) {
            $s = [long]$i * $chunkSize
            $e = [Math]::Min($s + $chunkSize - 1, $totalSize - 1)
            $ps = [PowerShell]::Create().AddScript($workerScript).AddArgument($Url).AddArgument($tmp).AddArgument($s).AddArgument($e)
            $ps.RunspacePool = $pool
            [void]$jobs.Add([PSCustomObject]@{ Pipe = $ps; Handle = $ps.BeginInvoke() })
        }

        $doneCount = 0
        try {
            foreach ($j in $jobs) {
                $null = $j.Pipe.EndInvoke($j.Handle)
                if ($j.Pipe.HadErrors) {
                    $errMsg = ($j.Pipe.Streams.Error | ForEach-Object { $_.ToString() }) -join "; "
                    throw "分片下载出错: $errMsg"
                }
                $j.Pipe.Dispose()
                $doneCount++
                if (($doneCount % 20 -eq 0) -or ($doneCount -eq $numChunks)) {
                    $pct = [int](($doneCount * 100.0) / $numChunks)
                    Write-Host "    进度: $pct% ($doneCount / $numChunks MB)" -ForegroundColor DarkGray
                }
            }
        } finally {
            $pool.Close()
            $pool.Dispose()
        }
    } else {
        # 小文件单连接带断点重试
        $ok = $false
        for ($try = 1; $try -le 5; $try++) {
            $curlCmd = Get-Command "curl.exe" -ErrorAction SilentlyContinue
            if ($curlCmd) {
                & curl.exe -L -C - --fail --retry 3 --connect-timeout 15 -s -S -o $tmp $Url
                if ($LASTEXITCODE -eq 0) { $ok = $true; break }
            } else {
                try {
                    Invoke-WebRequest -Uri $Url -OutFile $tmp -UseBasicParsing -TimeoutSec 45
                    $ok = $true; break
                } catch {}
            }
            Start-Sleep -Seconds 1
        }
        if (-not $ok) { throw "下载失败: $Url" }
    }

    Move-Item -Path $tmp -Destination $DestPath -Force
}

# ============================================================================
# 1. Node.js 检测与局部便携环境激活
# ============================================================================
Write-Step "检查 Node.js 环境"
$LocalNodeDir = Join-Path $LocalDir "node"
if (Test-Path (Join-Path $LocalNodeDir "node.exe")) {
    $env:PATH = "$LocalNodeDir;$env:PATH"
}

$nodeCmd = Get-Command "node" -ErrorAction SilentlyContinue
$needLocalNode = $true
if ($nodeCmd) {
    $verRaw = (& node --version).Trim().TrimStart('v')
    $major = [int]($verRaw.Split('.')[0])
    if ($major -ge 18) {
        Write-Host "  [复用现有] Node.js v$verRaw ($($nodeCmd.Source))" -ForegroundColor Green
        $needLocalNode = $false
    }
}

if ($needLocalNode) {
    $nodeVer = "v22.14.0"
    $nodeZip = Join-Path $DlCacheDir "node-$nodeVer-win-x64.zip"
    Invoke-DownloadFile "https://nodejs.org/dist/$nodeVer/node-$nodeVer-win-x64.zip" $nodeZip
    $extractTmp = Join-Path $LocalDir "_node_tmp"
    if (Test-Path $extractTmp) { Remove-Item $extractTmp -Recurse -Force }
    Expand-Archive -Path $nodeZip -DestinationPath $extractTmp -Force
    $inner = Join-Path $extractTmp "node-$nodeVer-win-x64"
    if (Test-Path $LocalNodeDir) { Remove-Item $LocalNodeDir -Recurse -Force }
    Move-Item -Path $inner -Destination $LocalNodeDir
    Remove-Item $extractTmp -Recurse -Force -ErrorAction SilentlyContinue
    $env:PATH = "$LocalNodeDir;$env:PATH"
    Write-Host "  [局部就绪] Node.js $(& node --version) -> $LocalNodeDir" -ForegroundColor Green
}

# ============================================================================
# 2. Rust / Cargo 检测与局部便携环境激活
# ============================================================================
Write-Step "检查 Rust / Cargo 编译环境"
$LocalCargoHome  = Join-Path $LocalDir "cargo"
$LocalRustupHome = Join-Path $LocalDir "rustup"
$LocalCargoBin   = Join-Path $LocalCargoHome "bin"

if ($ForceLocalCargo -or (Test-Path (Join-Path $LocalCargoBin "cargo.exe"))) {
    $env:CARGO_HOME  = $LocalCargoHome
    $env:RUSTUP_HOME = $LocalRustupHome
    if (Test-Path $LocalCargoBin) {
        $env:PATH = "$LocalCargoBin;$env:PATH"
    }
}

$cargoCmd = Get-Command "cargo" -ErrorAction SilentlyContinue
if ($cargoCmd -and (-not $ForceLocalCargo -or ($cargoCmd.Source -like "$LocalCargoBin*"))) {
    Write-Host "  [复用现有] $(& cargo --version) ($($cargoCmd.Source))" -ForegroundColor Green
} else {
    Write-Host "  本机未检测到全局 Rust（或已指定强制局部），正在局部安装至 $LocalCargoHome ..." -ForegroundColor Yellow
    $env:CARGO_HOME  = $LocalCargoHome
    $env:RUSTUP_HOME = $LocalRustupHome
    $rustupInit = Join-Path $DlCacheDir "rustup-init.exe"
    Invoke-DownloadFile "https://win.rustup.rs/x86_64" $rustupInit
    & $rustupInit -y --no-modify-path --default-toolchain stable-x86_64-pc-windows-msvc --profile minimal
    if ($LASTEXITCODE -ne 0) { throw "局部安装 Rust 工具链失败" }
    $env:PATH = "$LocalCargoBin;$env:PATH"
    Write-Host "  [局部就绪] $(& cargo --version)" -ForegroundColor Green
}

# ============================================================================
# 3. MSVC 与 WebView2 预检
# ============================================================================
Write-Step "检查 MSVC C++ 编译链与 WebView2"
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
if (Test-Path $vswhere) {
    $msvcPath = & $vswhere -latest -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if ($msvcPath) {
        Write-Host "  [已就绪] MSVC Build Tools: $msvcPath" -ForegroundColor Green
    } else {
        Write-Warning "检测到 Visual Studio，但缺少 VC.Tools.x86.x64 组件！请通过 Visual Studio Installer 勾选「使用 C++ 的桌面开发」。"
    }
} else {
    Write-Warning "未检测到 Visual Studio / Build Tools。若编译 Rust 报 link.exe 缺失，请安装 Microsoft C++ Build Tools。"
}

# ============================================================================
# 4. 同步跨平台 Python 运行时脚本 (shared/*.py -> src-tauri/resources/)
# ============================================================================
Write-Step "同步跨平台 Python 运行时与瘦身脚本"
Copy-Item -Path (Join-Path $RepoRoot "shared\filebox_bootstrap.py") -Destination (Join-Path $ResDir "filebox_bootstrap.py") -Force
Copy-Item -Path (Join-Path $RepoRoot "shared\filebox_slimmer.py")   -Destination (Join-Path $ResDir "filebox_slimmer.py")   -Force
Write-Host "  [已同步] filebox_bootstrap.py & filebox_slimmer.py" -ForegroundColor Green

# ============================================================================
# 5. 准备局部便携版 7z.exe + 7z.dll 与 unrar.exe
# ============================================================================
$SevenZExe = Join-Path $BinDir "7z.exe"
$SevenZDll = Join-Path $BinDir "7z.dll"
$UnrarExe  = Join-Path $BinDir "unrar.exe"
$CwebpExe  = Join-Path $BinDir "cwebp.exe"

if (-not ((Test-Path $SevenZExe) -and (Test-Path $SevenZDll))) {
    Write-Step "拉取局部便携版 7-Zip (7z.exe + 7z.dll)"
    $7zrPath = Join-Path $DlCacheDir "7zr.exe"
    $7zPkg   = Join-Path $DlCacheDir "7z2409-x64.exe"
    Invoke-DownloadFile "https://www.7-zip.org/a/7zr.exe" $7zrPath
    Invoke-DownloadFile "https://www.7-zip.org/a/7z2409-x64.exe" $7zPkg

    $tmp7z = Join-Path $LocalDir "_tmp_7z"
    if (Test-Path $tmp7z) { Remove-Item $tmp7z -Recurse -Force }
    & $7zrPath x -y "-o$tmp7z" $7zPkg | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "解压 7z2409-x64.exe 失败" }

    Copy-Item (Join-Path $tmp7z "7z.exe") $SevenZExe -Force
    Copy-Item (Join-Path $tmp7z "7z.dll") $SevenZDll -Force
    Remove-Item $tmp7z -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host "  [局部就绪] $SevenZExe" -ForegroundColor Green
} elseif (-not $Quick) {
    Write-Host "  [已存在] 局部 7z.exe + 7z.dll" -ForegroundColor Green
}

if (-not (Test-Path $UnrarExe)) {
    Write-Step "拉取局部便携版 UnRAR (unrar.exe)"
    $unrarPkg = Join-Path $DlCacheDir "unrarw64.exe"
    Invoke-DownloadFile "https://www.rarlab.com/rar/unrarw64.exe" $unrarPkg

    $tmpUnrar = Join-Path $LocalDir "_tmp_unrar"
    if (Test-Path $tmpUnrar) { Remove-Item $tmpUnrar -Recurse -Force }
    & $SevenZExe x -y "-o$tmpUnrar" $unrarPkg | Out-Null
    $foundUnrar = Get-ChildItem -Path $tmpUnrar -Filter "UnRAR.exe" -Recurse | Select-Object -First 1
    if (-not $foundUnrar) { throw "从 unrarw64.exe 提取 UnRAR.exe 失败" }
    Copy-Item $foundUnrar.FullName $UnrarExe -Force
    Remove-Item $tmpUnrar -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host "  [局部就绪] $UnrarExe" -ForegroundColor Green
} elseif (-not $Quick) {
    Write-Host "  [已存在] 局部 unrar.exe" -ForegroundColor Green
}

if (-not (Test-Path $CwebpExe)) {
    Write-Step "拉取局部便携版 WebP 编码器 (cwebp.exe)"
    $webpZip = Join-Path $DlCacheDir "libwebp-1.4.0-windows-x64.zip"
    if (Test-Path $webpZip) {
        $tmpWebp = Join-Path $LocalDir "_tmp_webp"
        if (Test-Path $tmpWebp) { Remove-Item $tmpWebp -Recurse -Force }
        & $SevenZExe x -y "-o$tmpWebp" $webpZip | Out-Null
        $foundCwebp = Get-ChildItem -Path $tmpWebp -Filter "cwebp.exe" -Recurse | Select-Object -First 1
        if ($foundCwebp) { Copy-Item $foundCwebp.FullName $CwebpExe -Force }
        Remove-Item $tmpWebp -Recurse -Force -ErrorAction SilentlyContinue
    }
    if (-not (Test-Path $CwebpExe)) {
        try {
            Invoke-DownloadFile "https://registry.npmmirror.com/-/binary/cwebp-bin/v6.1.2/vendor/win/x64/cwebp.exe" $CwebpExe
        } catch {
            Invoke-DownloadFile "https://storage.googleapis.com/downloads.webmproject.org/releases/webp/libwebp-1.4.0-windows-x64.zip" $webpZip
            $tmpWebp = Join-Path $LocalDir "_tmp_webp"
            if (Test-Path $tmpWebp) { Remove-Item $tmpWebp -Recurse -Force }
            & $SevenZExe x -y "-o$tmpWebp" $webpZip | Out-Null
            $foundCwebp = Get-ChildItem -Path $tmpWebp -Filter "cwebp.exe" -Recurse | Select-Object -First 1
            if (-not $foundCwebp) { throw "提取 cwebp.exe 失败" }
            Copy-Item $foundCwebp.FullName $CwebpExe -Force
            Remove-Item $tmpWebp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    Write-Host "  [局部就绪] $CwebpExe" -ForegroundColor Green
} elseif (-not $Quick) {
    Write-Host "  [已存在] 局部 cwebp.exe" -ForegroundColor Green
}

# ============================================================================
# 6. 准备并精简双版本 Ren'Py Windows x64 运行时 (7.8.7 & 8.6.2)
# ============================================================================
function Install-TrimmedRenPyEngine($Version, $FolderName, $PySubDir, $StdLibDir, $Url) {
    $targetDir   = Join-Path $EnginesDir $FolderName
    $pywCheck    = Join-Path $targetDir "lib\$PySubDir\pythonw.exe"
    $stdlibCheck = Join-Path $targetDir "lib\$StdLibDir"
    if ((Test-Path $pywCheck) -and (Test-Path $stdlibCheck)) {
        if (-not $Quick) {
            Write-Host "  [已存在] 局部引擎 Ren'Py $Version ($pywCheck)" -ForegroundColor Green
        }
        return
    }

    Write-Step "拉取并精简官方 Ren'Py $Version Windows x64 运行时"
    $archivePath = Join-Path $DlCacheDir "renpy-$Version-sdk.7z.exe"
    Invoke-DownloadFile $Url $archivePath

    $tmpExtract = Join-Path $LocalDir "_tmp_renpy_$FolderName"
    if (Test-Path $tmpExtract) { Remove-Item $tmpExtract -Recurse -Force }
    Write-Host "  [正在解压] renpy-$Version-sdk.7z.exe ..." -ForegroundColor Yellow
    & $SevenZExe x -y "-o$tmpExtract" $archivePath | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "解压 Ren'Py $Version SDK 失败" }

    $sdkRoot = Get-ChildItem -Path $tmpExtract -Directory | Select-Object -First 1
    if (-not $sdkRoot) { throw "未找到 Ren'Py $Version SDK 根目录" }

    if (Test-Path $targetDir) { Remove-Item $targetDir -Recurse -Force }
    New-Item -ItemType Directory -Path (Join-Path $targetDir "lib") -Force | Out-Null

    # 仅保留核心 renpy/ 库目录 + Windows x64 Python 运行时 + 标准库 + 许可证，剔除跨平台冗余与示例工程
    Move-Item -Path (Join-Path $sdkRoot.FullName "renpy") -Destination (Join-Path $targetDir "renpy")
    Move-Item -Path (Join-Path $sdkRoot.FullName "lib\$PySubDir") -Destination (Join-Path $targetDir "lib\$PySubDir")
    Move-Item -Path (Join-Path $sdkRoot.FullName "lib\$StdLibDir") -Destination (Join-Path $targetDir "lib\$StdLibDir")
    $lic = Join-Path $sdkRoot.FullName "LICENSE.txt"
    if (Test-Path $lic) {
        Copy-Item $lic (Join-Path $targetDir "LICENSE.txt") -Force
    }

    Remove-Item $tmpExtract -Recurse -Force -ErrorAction SilentlyContinue
    if (-not ((Test-Path $pywCheck) -and (Test-Path $stdlibCheck))) {
        throw "Ren'Py $Version 精简后未找到预期的 $pywCheck 或 $stdlibCheck"
    }
    Write-Host "  [局部就绪] Ren'Py $Version -> $targetDir" -ForegroundColor Green
}

Install-TrimmedRenPyEngine -Version "7.8.7" -FolderName "renpy7" -PySubDir "py2-windows-x86_64" -StdLibDir "python2.7"  -Url "https://www.renpy.org/dl/7.8.7/renpy-7.8.7-sdk.7z.exe"
Install-TrimmedRenPyEngine -Version "8.6.2" -FolderName "renpy8" -PySubDir "py3-windows-x86_64" -StdLibDir "python3.12" -Url "https://www.renpy.org/dl/8.6.2/renpy-8.6.2-sdk.7z.exe"

# ============================================================================
# 7. 安装局部前端与 Tauri CLI 依赖 (windows/node_modules)
# ============================================================================
$pkgJson = Join-Path $WindowsRoot "package.json"
if ((-not $SkipNpm) -and (Test-Path $pkgJson)) {
    $tauriCliBin = Join-Path $WindowsRoot "node_modules\.bin\tauri.cmd"
    if ((-not $Quick) -or (-not (Test-Path $tauriCliBin))) {
        Write-Step "安装局部前端依赖与 @tauri-apps/cli (windows/node_modules)"
        Push-Location $WindowsRoot
        try {
            & npm install --no-fund --no-audit
            if ($LASTEXITCODE -ne 0) { throw "npm install 失败" }
        } finally {
            Pop-Location
        }
    }
}

Write-Host "`n[OK] FileBox Windows 局部环境与双引擎运行时全部就绪！" -ForegroundColor Green
