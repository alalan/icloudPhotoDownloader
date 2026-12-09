#!/usr/bin/env python3
"""
iCloud 云端照片增量同步工具 (直连 iCloud 云端 -> 外接硬盘)
不依赖 macOS 本地「照片」App，直接从 iCloud.com / iCloud.com.cn 拉取原件写入目标硬盘。
"""

import argparse
import getpass
import os
import re
import shutil
import sqlite3
import sys
import time
from datetime import datetime
from pathlib import Path
from typing import Dict, Iterable, List, Optional, Tuple


def format_bytes(num_bytes: int) -> str:
    value = float(num_bytes)
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if value < 1024 or unit == "TB":
            return f"{value:.2f} {unit}"
        value /= 1024.0
    return f"{num_bytes} B"


def list_mounted_volumes() -> List[Path]:
    volumes_dir = Path("/Volumes")
    try:
        if not volumes_dir.exists():
            return []
        result: List[Path] = []
        for entry in sorted(volumes_dir.iterdir()):
            if entry.is_dir() and os.path.ismount(entry):
                result.append(entry)
        return result
    except PermissionError:
        return []


def validate_external_target(target_dir: Path, allow_local: bool = False) -> None:
    resolved = target_dir.expanduser()
    parts = resolved.parts

    if len(parts) >= 3 and parts[0] == "/" and parts[1] == "Volumes":
        volume_root = Path("/") / parts[1] / parts[2]
        if not volume_root.exists() or not os.path.ismount(volume_root):
            mounted = [str(v) for v in list_mounted_volumes()]
            print(f"错误: 外接硬盘未挂载 -> {volume_root}", file=sys.stderr)
            print("已阻止写入，避免误将照片下载到 Mac 内置硬盘。", file=sys.stderr)
            if mounted:
                print("当前已挂载的卷:", ", ".join(mounted), file=sys.stderr)
            sys.exit(1)
    elif not allow_local:
        print(f"提示: 目标路径 {resolved} 不在 /Volumes/ 下（不是外接硬盘）。", file=sys.stderr)
        print("如确认要写入 Mac 本地目录，请加上 --allow-local 参数。", file=sys.stderr)
        mounted = [str(v) for v in list_mounted_volumes()]
        if mounted:
            print("当前已挂载的卷:", ", ".join(mounted), file=sys.stderr)
        sys.exit(1)


class SyncStateDB:
    """保存在目标硬盘上的 SQLite 状态库，记录已同步的云端资产 ID。"""

    def __init__(self, db_path: Path) -> None:
        self.db_path = db_path
        self.conn = sqlite3.connect(str(db_path))
        self.conn.execute(
            """
            CREATE TABLE IF NOT EXISTS synced_assets (
                asset_id TEXT NOT NULL,
                variant TEXT NOT NULL,
                filename TEXT NOT NULL,
                rel_path TEXT NOT NULL,
                size_bytes INTEGER NOT NULL,
                created_ts REAL,
                synced_at TEXT NOT NULL,
                PRIMARY KEY (asset_id, variant)
            )
            """
        )
        self.conn.commit()

    def load_all(self) -> Dict[Tuple[str, str], str]:
        cur = self.conn.execute("SELECT asset_id, variant, rel_path FROM synced_assets")
        return {(row[0], row[1]): row[2] for row in cur.fetchall()}

    def record(
        self,
        asset_id: str,
        variant: str,
        filename: str,
        rel_path: str,
        size_bytes: int,
        created_ts: Optional[float],
    ) -> None:
        self.conn.execute(
            """
            INSERT OR REPLACE INTO synced_assets
            (asset_id, variant, filename, rel_path, size_bytes, created_ts, synced_at)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """,
            (
                asset_id,
                variant,
                filename,
                rel_path,
                size_bytes,
                created_ts,
                datetime.now().isoformat(timespec="seconds"),
            ),
        )
        self.conn.commit()

    def close(self) -> None:
        self.conn.close()


def sanitize_filename(name: str) -> str:
    cleaned = re.sub(r'[<>:"/\\|?*\x00-\x1f]', "_", name).strip()
    return cleaned or "unnamed_asset"


def short_id(asset_id: str) -> str:
    alnum = re.sub(r"[^A-Za-z0-9]", "", asset_id)
    return alnum[:6] or "dup"


def resolve_unique_path(folder: Path, filename: str, asset_id: str) -> Path:
    safe_name = sanitize_filename(filename)
    candidate = folder / safe_name
    if not candidate.exists():
        return candidate
    stem = candidate.stem
    suffix = candidate.suffix
    return folder / f"{stem}_{short_id(asset_id)}{suffix}"


def stream_download_to_file(download_obj, temp_path: Path, chunk_size: int = 1024 * 1024) -> int:
    total = 0
    if isinstance(download_obj, (bytes, bytearray)):
        temp_path.write_bytes(download_obj)
        return len(download_obj)

    if hasattr(download_obj, "iter_content"):
        with open(temp_path, "wb") as f:
            for chunk in download_obj.iter_content(chunk_size=chunk_size):
                if chunk:
                    f.write(chunk)
                    total += len(chunk)
        return total

    if hasattr(download_obj, "raw"):
        with open(temp_path, "wb") as f:
            while True:
                chunk = download_obj.raw.read(chunk_size)
                if not chunk:
                    break
                f.write(chunk)
                total += len(chunk)
        return total

    raise TypeError(f"不支持的下载返回类型: {type(download_obj)}")


def download_with_retry(
    photo,
    version_key: str,
    dest_path: Path,
    created_dt: Optional[datetime],
    retries: int = 3,
) -> int:
    temp_path = dest_path.parent / f".{dest_path.name}.{os.getpid()}.part"
    last_err: Optional[Exception] = None

    for attempt in range(1, retries + 1):
        try:
            if temp_path.exists():
                temp_path.unlink()
            resp = photo.download(version_key)
            if resp is None:
                raise RuntimeError(f"云端未返回版本 {version_key} 的数据流")
            size_bytes = stream_download_to_file(resp, temp_path)
            os.replace(temp_path, dest_path)

            if created_dt is not None:
                ts = created_dt.timestamp()
                try:
                    os.utime(dest_path, (ts, ts))
                except OSError:
                    pass
            return size_bytes
        except Exception as exc:
            last_err = exc
            if temp_path.exists():
                try:
                    temp_path.unlink()
                except OSError:
                    pass
            if attempt < retries:
                wait_sec = 2 ** attempt
                print(f"    第 {attempt} 次下载失败 ({exc})，{wait_sec}s 后重试...", file=sys.stderr)
                time.sleep(wait_sec)

    raise RuntimeError(f"重试 {retries} 次仍失败: {last_err}")


def authenticate_icloud(username: str, password: str, cookie_dir: Path, china_mainland: bool):
    try:
        from pyicloud import PyiCloudService
    except ImportError:
        print("错误: 未安装 pyicloud。请先运行 ./setup.sh 安装依赖。", file=sys.stderr)
        sys.exit(1)

    cookie_dir.mkdir(parents=True, exist_ok=True)
    kwargs = {"cookie_directory": str(cookie_dir)}
    if china_mainland:
        kwargs["china_mainland"] = True

    try:
        api = PyiCloudService(username, password, **kwargs)
    except TypeError:
        # 兼容不支持 china_mainland 参数的旧版 pyicloud
        kwargs.pop("china_mainland", None)
        api = PyiCloudService(username, password, **kwargs)
        if china_mainland:
            print("警告: 当前 pyicloud 版本不支持 china_mainland 参数，请升级 pyicloud。", file=sys.stderr)

    if api.requires_2fa:
        print("需要双重认证 (2FA)，请查看你的受信任 Apple 设备上的 6 位验证码。")
        code = input("请输入 6 位验证码: ").strip()
        if not api.validate_2fa_code(code):
            print("错误: 验证码校验失败。", file=sys.stderr)
            sys.exit(1)
        if not api.is_trusted_session:
            print("正在信任当前会话（可保持约 1~2 个月免重复验证）...")
            if not api.trust_session():
                print("警告: 信任会话失败，下次可能仍需重新输入验证码。", file=sys.stderr)
    elif api.requires_2sa:
        print("需要两步验证 (2SA)。受信任设备列表:")
        devices = api.trusted_devices
        for idx, device in enumerate(devices):
            name = device.get("deviceName") or f"SMS {device.get('phoneNumber', '')}"
            print(f"  [{idx}] {name}")
        choice = int(input("请选择接收验证码的设备序号 [0]: ").strip() or "0")
        device = devices[choice]
        if not api.send_verification_code(device):
            print("错误: 发送验证码失败。", file=sys.stderr)
            sys.exit(1)
        code = input("请输入收到的验证码: ").strip()
        if not api.validate_verification_code(device, code):
            print("错误: 验证码校验失败。", file=sys.stderr)
            sys.exit(1)

    return api


def pick_variants(photo, include_live_video: bool) -> List[Tuple[str, str]]:
    """返回需要下载的 (version_key, filename) 列表。"""
    versions = getattr(photo, "versions", None) or {}
    items: List[Tuple[str, str]] = []

    if "original" in versions:
        orig_name = versions["original"].get("filename") or photo.filename
        items.append(("original", orig_name))
    else:
        items.append(("original", photo.filename))

    if include_live_video:
        for live_key in ("original_video", "live"):
            if live_key in versions:
                live_info = versions[live_key]
                live_name = live_info.get("filename")
                if not live_name:
                    stem = Path(photo.filename).stem
                    live_name = f"{stem}.MOV"
                items.append((live_key, live_name))
                break

    return items


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="直连 iCloud 云端，将照片和视频原件增量同步到 Mac 外接硬盘。"
    )
    parser.add_argument(
        "-d", "--directory",
        help="目标保存目录（例如 /Volumes/MyDisk/iCloudPhotos）",
    )
    parser.add_argument(
        "-u", "--username",
        help="Apple ID 邮箱/账号（也可通过环境变量 ICLOUD_USERNAME 指定）",
    )
    parser.add_argument(
        "--china",
        action="store_true",
        help="中国大陆 Apple ID（云上贵州 icloud.com.cn）请加上此参数",
    )
    parser.add_argument(
        "--album",
        default=None,
        help="仅同步指定相册名称（默认同步云端全部照片）",
    )
    parser.add_argument(
        "--no-live-video",
        action="store_true",
        help="不下载 Live Photo 配对的 .MOV 视频",
    )
    parser.add_argument(
        "--limit",
        type=int,
        default=None,
        help="本次最多下载 N 个新文件（适合首次小批量测试）",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="仅预览待同步文件，不实际下载",
    )
    parser.add_argument(
        "--verify-files",
        action="store_true",
        help="检查已记录的文件在硬盘上是否仍存在，若缺失则重新下载",
    )
    parser.add_argument(
        "--allow-local",
        action="store_true",
        help="允许写入非 /Volumes/ 下的 Mac 本地目录",
    )
    parser.add_argument(
        "--cookie-dir",
        default="~/.icloud_sync_cookies",
        help="保存登录 Cookie/会话的目录（默认 ~/.icloud_sync_cookies）",
    )
    parser.add_argument(
        "--list-volumes",
        action="store_true",
        help="列出当前 Mac 已挂载的外接硬盘卷并退出",
    )
    return parser


def main() -> None:
    parser = build_parser()
    args = parser.parse_args()

    if args.list_volumes:
        volumes = list_mounted_volumes()
        if not volumes:
            print("未检测到已挂载的卷。")
        else:
            print("当前已挂载的卷:")
            for v in volumes:
                usage = shutil.disk_usage(v)
                print(f"  {v}  (可用 {format_bytes(usage.free)} / 共 {format_bytes(usage.total)})")
        return

    if not args.directory:
        parser.error("请通过 -d/--directory 指定外接硬盘保存目录（可用 --list-volumes 查看已挂载硬盘）。")

    target_dir = Path(args.directory).expanduser()
    validate_external_target(target_dir, allow_local=args.allow_local)

    username = args.username or os.environ.get("ICLOUD_USERNAME")
    if not username:
        username = input("Apple ID: ").strip()
    if not username:
        print("错误: Apple ID 不能为空。", file=sys.stderr)
        sys.exit(1)

    password = os.environ.get("ICLOUD_PASSWORD")
    if not password:
        password = getpass.getpass("Apple ID 密码（输入时不可见）: ")

    if not args.dry_run:
        target_dir.mkdir(parents=True, exist_ok=True)
        usage = shutil.disk_usage(target_dir)
        print(f"目标路径: {target_dir} (剩余空间: {format_bytes(usage.free)})")
    else:
        print(f"目标路径: {target_dir} [预览模式 --dry-run]")

    print(f"正在连接 iCloud 云端 ({'icloud.com.cn' if args.china else 'icloud.com'})...")
    api = authenticate_icloud(
        username=username,
        password=password,
        cookie_dir=Path(args.cookie_dir).expanduser(),
        china_mainland=args.china,
    )

    if args.album:
        if args.album not in api.photos.albums:
            albums_obj = api.photos.albums
            avail = list(albums_obj.keys()) if hasattr(albums_obj, "keys") else [
                str(getattr(a, "fullname", None) or getattr(a, "name", a)) for a in albums_obj
            ]
            print(f"错误: 未找到相册「{args.album}」。可用相册:", avail, file=sys.stderr)
            sys.exit(1)
        photo_iter: Iterable = api.photos.albums[args.album]
        print(f"已连接云端相册: {args.album}")
    else:
        photo_iter = api.photos.all
        print("已连接云端全部照片库，开始遍历增量同步...")

    db = SyncStateDB(target_dir / ".icloud_sync_state.db") if not args.dry_run else None
    synced_map = db.load_all() if db else {}
    if args.dry_run and (target_dir / ".icloud_sync_state.db").exists():
        ro_db = SyncStateDB(target_dir / ".icloud_sync_state.db")
        synced_map = ro_db.load_all()
        ro_db.close()

    print(f"硬盘已有同步记录: {len(synced_map)} 个文件")

    downloaded_files = 0
    downloaded_bytes = 0
    skipped_files = 0
    failed_files = 0

    try:
        for idx, photo in enumerate(photo_iter, start=1):
            if args.limit is not None and downloaded_files >= args.limit:
                print(f"已达到本次下载上限 (--limit {args.limit})，停止同步。")
                break

            asset_id = str(getattr(photo, "id", photo.filename))
            created_dt: Optional[datetime] = getattr(photo, "created", None) or getattr(photo, "asset_date", None)
            sub_folder = created_dt.strftime("%Y/%m") if created_dt else "unknown_date"
            month_dir = target_dir / sub_folder

            variants = pick_variants(photo, include_live_video=not args.no_live_video)

            for variant_key, raw_filename in variants:
                if args.limit is not None and downloaded_files >= args.limit:
                    break

                state_key = (asset_id, variant_key)
                if state_key in synced_map:
                    existing_rel = synced_map[state_key]
                    if not args.verify_files or (target_dir / existing_rel).exists():
                        skipped_files += 1
                        continue

                if args.dry_run:
                    print(f"[{idx}] [预览] {sub_folder}/{sanitize_filename(raw_filename)} ({variant_key})")
                    downloaded_files += 1
                    continue

                month_dir.mkdir(parents=True, exist_ok=True)
                dest_path = resolve_unique_path(month_dir, raw_filename, asset_id)

                try:
                    size_bytes = download_with_retry(photo, variant_key, dest_path, created_dt)
                    rel_path = str(dest_path.relative_to(target_dir))
                    if db:
                        db.record(
                            asset_id=asset_id,
                            variant=variant_key,
                            filename=dest_path.name,
                            rel_path=rel_path,
                            size_bytes=size_bytes,
                            created_ts=created_dt.timestamp() if created_dt else None,
                        )
                    synced_map[state_key] = rel_path
                    downloaded_files += 1
                    downloaded_bytes += size_bytes
                    print(f"[{idx}] 已下载: {rel_path} ({format_bytes(size_bytes)})")
                except Exception as exc:
                    failed_files += 1
                    print(f"[{idx}] 失败 {raw_filename} ({variant_key}): {exc}", file=sys.stderr)
    except KeyboardInterrupt:
        print("\n收到中断信号，已安全保存当前进度。下次运行将自动从断点继续。")
    finally:
        if db:
            db.close()

    if args.dry_run:
        print(f"预览结束：待下载 {downloaded_files} 个文件，已跳过 {skipped_files} 个。")
    else:
        print(
            f"同步结束：新增 {downloaded_files} 个文件 ({format_bytes(downloaded_bytes)})，"
            f"跳过 {skipped_files} 个，失败 {failed_files} 个。"
        )


if __name__ == "__main__":
    main()
