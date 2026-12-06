# FileBox

> 面向 **macOS (Apple Silicon)** 与 **iOS / iPadOS** 的双引擎（Ren'Py 7.8.7 & 8.6.2）本地隐私游戏容器。  
> 支持内置智能解压、实时快照秒回、局域网零下载流式直玩、局域网双端快传、WebP 画质无损感瘦身与全局中文缺字回退。

[![Platform](https://img.shields.io/badge/Platform-macOS%20%7C%20iOS%20%7C%20iPadOS-blue.svg)](#安装指南)
[![Engines](https://img.shields.io/badge/Ren'Py-7.8.7%20%2B%208.6.2-green.svg)](#核心特性)
[![License](https://img.shields.io/badge/License-MIT-orange.svg)](LICENSE)

---

## 核心特性

- **双引擎原生隔离运行**：内置完整的 **Ren'Py 7.8.7（Python 2.7）** 与 **Ren'Py 8.6.2（Python 3.12）** 双运行时，自动识别游戏脚本字节码与版本，无需依赖游戏原包自带的桌面外壳。
- **隐私伪装与无痕体验**：
  - **macOS**：游戏子窗口自动隐藏 Dock 图标（Accessory 模式），关闭或切出自动保存实时快照，支持启动默认静音与外置硬盘/移动固态挂载。
  - **iOS / iPadOS**：支持 Face ID / Touch ID 应用锁、后台切换隐私高斯模糊、**应用内 0 秒挂起回书架**（不退出 App 即可切回书架并秒回原画面）。
- **全格式智能解压**：原生集成 `7zz` 与 `unrar`，支持 `ZIP / RAR / 7z / TAR`、分卷压缩包自动识别、**常用密码本自动解锁**、嵌套加密包二次解锁以及**自动剥壳瘦身**（剔除冗余的 Windows/Linux/macOS 运行外壳）。
- **局域网零下载流式直玩 & 一键快传**：
  - 通过 Bonjour（mDNS）自动发现同一局域网（含手机个人热点）下的 Mac/iOS 主机；
  - **流式直玩**：iPhone / iPad 无需下载整包，按需通过 HTTP Range 切片拉取 `.rpa` 归档与散装资源，收起时自动双向同步进度与实时快照；
  - **一键快传**：支持将局域网主机上的完整游戏连同最新存档高速拉取到本机离线游玩。
- **全平台画质瘦身与缺字修复**：
  - 内置高画质 WebP 并行重编码，大幅压缩大体积 PNG/JPG 游戏包体积；
  - 自动检测缺字的纯英文字体并无缝回退到内置中文字体，彻底告别「□□」方块字；
  - 内置 **Ren'Py 7.8.7 官方显存泄漏修复补丁**（补全 Python 2.7 下丢失的 `GLTexture.__del__` / `TextureCore.__del__`）及 iOS 统一内存防杀护栏，长时间播放 `.webm` 动态视频与高分辨率 CG 不再闪退。

---

## 下载安装

前往本仓库的 [**Releases 页面**](https://github.com/GGG1235/FileBox/releases) 下载最新版本的预编译安装包：

| 平台 | 文件名 | 系统要求 |
| :--- | :--- | :--- |
| **macOS** | `FileBox-macOS.dmg` | macOS 13.0+（Apple Silicon M 系列） |
| **iOS / iPadOS** | `FileBox-iOS.ipa` | iOS / iPadOS 16.0+（支持 Sideloadly / AltStore / TrollStore 自签安装） |

---

## 使用教程

### 一、macOS 版安装与使用

#### 1. 安装应用
1. 从 [Releases](https://github.com/GGG1235/FileBox/releases) 下载 `FileBox-macOS.dmg` 并双击打开。
2. 将 `FileBox.app` 拖入 `Applications`（应用程序）文件夹。
3. **首次打开若提示「已损坏」或「无法验证开发者」**（开源免费项目未购买 Apple 付费公证证书）：
   打开「终端（Terminal）」，执行以下命令移除下载隔离标记后即可正常打开：
   ```bash
   xattr -cr /Applications/FileBox.app
   ```

#### 2. 导入游戏（三种方式）
- **方式 A（推荐，直接导入压缩包）**：将 `.zip` / `.rar` / `.7z` 或多卷分卷压缩包直接拖入 FileBox 窗口，或点击右上角「导入」选择压缩包。
  - 若压缩包带密码，输入一次后会自动记入**密码本**，后续同密码资源自动解锁；
  - 开启「解压时自动剥壳」可自动删除游戏包里冗余的 `lib/`、`renpy/`、`*.exe` 外壳，立省数百 MB 空间。
- **方式 B（导入已解压目录）**：直接选择包含 `game/` 子目录的游戏文件夹导入，支持绑定外置 USB / 雷电固态硬盘作为游戏库。
- **方式 C（网页局域网传包）**：在「传包与设置」页开启局域网服务，用同局域网的任意设备浏览器打开提示地址即可上传压缩包。

#### 3. 游玩、悬浮球与实时快照
- 点击书架卡片即可直接启动；游戏运行时界面边缘会显示半透明**悬浮辅助球**，展开可一键执行：
  - **回退 / 快进 / 隐藏 UI / 菜单 / 静音 / 收起**；
- 点击「**收起**」会自动截存当前画面封面并保存**实时快照**，下次点击游戏直接跳过主菜单秒回上次对话现场；
- 若某款老游戏自动识别引擎版本有偏差，右键卡片或点卡片菜单可手动切换 **自动 / Ren'Py 7.8.7 / Ren'Py 8.6.2**。

#### 4. 一键画质瘦身 & 归档释放空间
- **WebP 瘦身**：在「管理列表」中点击瘦身，可将游戏内未压缩的 PNG/JPG 大图转为高画质 WebP，画质几乎无损且体积通常缩小 50%~70%；
- **归档保留快照**：删除游戏时可选择「归档释放空间」，清空游戏本体但完整保留封面、存档与实时快照，日后重新导包或连局域网可无缝续玩。

---

### 二、iOS / iPadOS 版安装与使用

#### 1. 自签安装（以 Sideloadly 为例）
1. 在电脑下载并安装 [Sideloadly](https://sideloadly.io/)（亦可使用 AltStore / SideStore / TrollStore）。
2. 从 [Releases](https://github.com/GGG1235/FileBox/releases) 下载 `FileBox-iOS.ipa`。
3. 用数据线将 iPhone / iPad 连接到电脑，把 `FileBox-iOS.ipa` 拖入 Sideloadly，填入 Apple ID 点击 **Start** 完成安装。
4. 首次安装后，前往设备 **设置 → 通用 → VPN 与设备管理**，信任你的开发者证书即可打开。
   > **提示**：后续更新版本时使用同一 Apple ID 直接覆盖安装即可，设备中已导入的游戏与所有存档都会完整保留。

#### 2. 导入游戏的四种方式
- **局域网一键快传（最推荐）**：在 Mac 版 FileBox 开启「局域网服务」，在 iOS 端进入「**局域网直玩**」自动发现电脑后，点击游戏右侧「**快传到本机**」，即可通过 Wi-Fi / 热点将完整游戏及最新存档直接拉取到手机离线游玩。
- **局域网零下载流式直玩**：在「**局域网直玩**」直接点击「**流式直玩**」，无需占用手机存储空间，边玩边按需加载，点击悬浮球「收起」自动双向同步最新进度回电脑。
- **系统「文件」App 导入**：打开 iOS 自带「文件」App，将压缩包拷贝到 `我的 iPhone → FileBox` 目录（或 `FileBox/Imports`），回到 App 即可在顶部看到待解压列表并一键解压。
- **App 内选择 / 网页传包**：点击书架右上角「导入」直接选取文件/文件夹，或在「传包与设置」页开启内置 Wi-Fi 网页传包。

#### 3. iOS 悬浮球与 0 秒挂起回书架
- 游玩时拖动边缘半透明悬浮球可随时调整位置，点击展开菜单支持 **回退 / 快进 / 隐藏 UI / 菜单 / 静音 / 收起**；
- 点击「**收起**」会自动保存实时快照与封面，并将游戏**挂起在内存后台、瞬间切回书架**；在书架顶部点击绿色横幅或该游戏卡片即可 **0 秒瞬回原画面**；
- 同引擎（如都是 Ren'Py 8）游戏支持应用内直接热切换；若从 Ren'Py 7 切换到 Ren'Py 8（跨大版本引擎），App 会弹出提示并在自动保存快照后安全重启切入目标游戏。

---

### 三、局域网直连（含手机个人热点）注意事项

1. **支持个人热点直连**：即使没有路由器 Wi-Fi，也可以用 **iPhone 开启个人热点、Mac 连接手机热点**，FileBox 会自动识别热点网段（`172.20.10.x`）并排除无效网卡地址。
2. **关闭或绕过 TUN 代理**：如果手机或电脑开启了全局代理 / TUN 模式（如 Clash、Hiddify、Shadowrocket 等），请在代理软件中开启「**绕过局域网（Bypass LAN）**」，或暂时关闭代理后再连接。
3. **局域网权限**：首次连接时若 iOS 弹出「FileBox 想要查找并连接到本地网络上的设备」，请务必选择「**允许**」。

---

## 仓库目录结构

```text
FileBox/
├── shared/
│   └── filebox_bootstrap.py        # 双引擎通用运行时引导（快照/流式 VFS/字体回退/Ren'Py 7 显存泄漏修复/iOS 内存护栏）
├── macos/
│   ├── FileBoxApp.swift            # macOS SwiftUI 主界面（书架/局域网/管理/设置）
│   ├── FileBoxViewModel.swift      # macOS 状态管理、快传与快照调度
│   ├── ArchiveEngine.swift         # 7zz / unrar 压缩包探测、解密与自动剥壳
│   ├── RenPyScannerAndRunner.swift # 游戏目录扫描、引擎版本识别与子进程启动
│   ├── FloatingBallPanel.swift     # macOS 悬浮辅助球（NSPanel）
│   ├── WiFiTransferServer.swift    # 局域网 HTTP/Range 流式服务与 Bonjour 广播
│   ├── Models.swift                # 数据模型与路径配置
│   └── filebox_slimmer.py          # WebP 批量并行瘦身脚本
└── ios/
    ├── IOSFileBoxApp.swift         # iOS / iPadOS SwiftUI 主界面
    ├── IOSFileBoxViewModel.swift   # iOS 状态管理、应用内挂起与热切换调度
    ├── IOSArchiveAndScanner.swift  # iOS 进程内解压、扫描与 WebP 瘦身
    ├── IOSFloatingBallOverlay.swift# 纯 UIKit 穿透式悬浮球窗口
    ├── IOSWiFiAndBonjour.swift     # iOS Bonjour 多网卡探测与网页传包服务
    ├── IOSModels.swift             # iOS 数据模型与路径配置
    ├── FileBoxIOSBridge.h / .mm    # ObjC++ 桥接（7zz/unrar/WebP/SDL 窗口切换与挂起循环）
    ├── EngineEntry.m               # Ren'Py 7.8.7 (Python 2.7) Framework 入口
    └── EngineEntry8.m              # Ren'Py 8.6.2 (Python 3.12) Framework 入口
```

---

## 免责声明与开源协议

- 本项目仅作为本地 Ren'Py 游戏运行与管理工具，不包含任何游戏本体或版权资源，请用户自行使用合法获取的资源。
- 本项目基于 [MIT License](LICENSE) 开源。
