# iCloudPhotoSync

一款专为 **macOS** 打造的 **iCloud 云端照片增量备份工具**（提供原生 AppKit 桌面界面与命令行双模式）。

它**不依赖 macOS 本地「照片」App**，直接连接 iCloud 云端（支持国际区 `icloud.com` 与中国大陆云上贵州 `icloud.com.cn`），将照片、视频和实况照片（Live Photo）原件流式落盘到外接硬盘，适合长期将 iCloud 云端图库安全备份到移动硬盘以释放云端或本机空间。

## 界面预览

![iCloudPhotoSync 界面预览](./ScreenShot_2026-12-10_060844_317.png)

## 核心特性

- **macOS 原生桌面界面（`iCloudPhotoSync.app`）**
  - 使用原生 Objective-C + AppKit 构建，原生支持深色模式、Finder 选盘弹窗与 2FA 双重认证弹窗。
  - 实时显示当前下载文件名、字节进度条、下载速度（MB/s）及任务日志。
- **自动保持登录状态（macOS 钥匙串加密）**
  - 密码安全存入系统 Keychain（钥匙串），绝不明文落盘；结合本地受信任会话 Cookie，打开软件即自动恢复登录并加载相册，约 1～2 个月内免重复 2FA 验证。
- **灵活的同步筛选**
  - 支持同步**全部云端照片**或**多选指定云端相册**。
  - 支持勾选 **照片 / 视频 / 实况视频（Live Photo `.MOV`）**。
  - 支持按**拍摄日期范围**筛选。
- **外接硬盘防误写保护 & 单向只增不删**
  - 默认校验目标路径是否真实挂载在 `/Volumes/<硬盘名>` 下，硬盘未插上时拒绝写入，避免误撑爆 Mac 内置 SSD。
  - **严格单向备份（只增不删）**：同步后在 iCloud 中删除照片，移动硬盘上已备份的原件会完整保留，不会被同步删除。
- **双重断点续传**
  - **任务级断点**：在目标硬盘目录保存 `.icloud_sync_state.db`（SQLite），随时暂停、停止或拔盘后重开，自动跳过已完成文件。
  - **单文件字节级断点**：大视频流式写入 `.part` 临时文件，暂停或中断后保留断点，续传时通过 HTTP `Range` 从已下载字节继续拉取，完成后原子重命名并还原原始拍摄时间。

## 项目结构

```text
.
├── app_src/main.m          # macOS 原生 AppKit 图形界面与 Keychain 凭据管理
├── icloud_sync_worker.py   # 原生界面后端引擎（云端连接、筛选、双重断点续传）
├── icloud_sync.py          # 独立命令行同步脚本（CLI 模式）
├── build_app.sh            # 编译打包 iCloudPhotoSync.app
├── setup.sh                # 一键初始化 Python 虚拟环境、安装依赖并编译应用
├── run.sh                  # 命令行模式快捷启动脚本
└── requirements.txt        # Python 依赖（pyicloud）
```

## 快速开始

### 1. 初始化环境与编译应用

```bash
git clone https://github.com/alalan/icloudPhotoDownloader.git
cd icloudPhotoDownloader
chmod +x setup.sh
./setup.sh
```

> `setup.sh` 会自动处理 Apple Silicon 原生 `arm64` 架构检测、强制使用 `cryptography` 预编译包（避免本地 Rust 编译报错），并编译生成 `iCloudPhotoSync.app`。

### 2. 启动原生桌面应用

在访达（Finder）中直接双击 `iCloudPhotoSync.app`，或在终端执行：

```bash
open iCloudPhotoSync.app
```

首次登录输入 Apple ID、密码（国区勾选 `中国大陆账号 (icloud.com.cn)`）并完成一次 2FA 验证码即可；勾选「保持登录状态」后，下次打开会自动登录。

### 3. 命令行模式（可选）

```bash
# 查看已挂载的外接硬盘与剩余空间
./run.sh --list-volumes

# 预览待下载项目（国区加 --china，国际区去掉）
./run.sh -d /Volumes/你的硬盘名/iCloudPhotos -u your@appleid.com --china --dry-run

# 增量同步到外接硬盘
./run.sh -d /Volumes/你的硬盘名/iCloudPhotos -u your@appleid.com --china
```

## 注意事项

- 本工具通过 `pyicloud` 访问 iCloud 网页端接口，苹果的受信任会话通常有效期为 1～2 个月，过期后重新输入一次 6 位 2FA 验证码即可继续。
- 同步后的目录按拍摄时间自动归档为 `YYYY/MM/`，同名不同照片会自动附加短 ID 后缀防止覆盖。
