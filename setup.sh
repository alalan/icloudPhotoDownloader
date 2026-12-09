#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# 如果在 Apple Silicon Mac 上误开了 Rosetta (x86_64)，自动切回原生 arm64 运行
if [ "$(uname -m)" = "x86_64" ] && [ "$(sysctl -in hw.optional.arm64 2>/dev/null || echo 0)" = "1" ]; then
  echo "检测到当前终端运行在 Rosetta (x86_64) 模式，自动切换为原生 arm64 执行..."
  exec arch -arm64 "$0" "$@"
fi

# 若存在旧的 .venv 但架构不匹配，重新创建
if [ -d ".venv" ]; then
  VENV_ARCH="$(.venv/bin/python -c 'import platform; print(platform.machine())' 2>/dev/null || echo 'unknown')"
  CUR_ARCH="$(uname -m)"
  if [ "$VENV_ARCH" != "$CUR_ARCH" ]; then
    echo "检测到 .venv 架构 ($VENV_ARCH) 与当前系统 ($CUR_ARCH) 不一致，正在重建 .venv..."
    rm -rf .venv
  fi
fi

if [ ! -d ".venv" ]; then
  echo "正在创建虚拟环境 .venv..."
  python3 -m venv .venv
fi

echo "当前 Python: $(.venv/bin/python -c 'import platform; print(platform.python_version(), platform.machine())')"
echo "正在安装依赖（强制使用预编译二进制包，跳过 Rust 源码编译）..."
.venv/bin/pip install --upgrade pip
.venv/bin/pip install --prefer-binary --only-binary=cryptography -r requirements.txt

echo "正在编译原生 Mac 界面应用..."
chmod +x build_app.sh run.sh icloud_sync.py icloud_sync_worker.py
./build_app.sh

echo "全部准备完成！双击 iCloudPhotoSync.app 或运行 open iCloudPhotoSync.app 即可启动。"
