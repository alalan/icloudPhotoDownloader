#!/usr/bin/env python3
"""
iCloudPhotoSync 原生 Mac 应用后端工作进程 (JSON Lines over stdin/stdout)
支持：
- 直连 iCloud 云端 (icloud.com / icloud.com.cn) 与 2FA 验证
- 拉取云端相册列表供界面勾选
- 按相册、媒体类型（照片/视频/实况）、起止日期筛选
- 外接硬盘挂载安全校验
- 双重断点续传（SQLite 文件级 + HTTP Range 单文件字节级）
- 实时暂停 / 继续 / 停止与下载速度上报
"""

import json
import os
import re
import shutil
import sqlite3
import sys
import threading
import time
from datetime import date, datetime
from pathlib import Path
from typing import Any, Dict, List, Optional, Set, Tuple

stdout_lock = threading.Lock()


def emit(event_type: str, **payload: Any) -> None:
    msg = {"type": event_type, **payload}
    line = json.dumps(msg, ensure_ascii=False)
    with stdout_lock:
        sys.stdout.write(line + "\n")
        sys.stdout.flush()


def log(text: str, level: str = "info") -> None:
    ts = datetime.now().strftime("%H:%M:%S")
    emit("log", level=level, message=f"[{ts}] {text}")


def format_bytes(num_bytes: int) -> str:
    value = float(num_bytes)
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if value < 1024 or unit == "TB":
            return f"{value:.2f} {unit}"
        value /= 1024.0
    return f"{num_bytes} B"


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
    return folder / f"{candidate.stem}_{short_id(asset_id)}{candidate.suffix}"


def validate_external_target(target_dir: Path, allow_local: bool) -> Optional[str]:
    resolved = target_dir.expanduser()
    parts = resolved.parts
    if len(parts) >= 3 and parts[0] == "/" and parts[1] == "Volumes":
        volume_root = Path("/") / parts[1] / parts[2]
        if not volume_root.exists() or not os.path.ismount(volume_root):
            return f"外接硬盘未挂载：{volume_root}。已阻止写入，避免误写入 Mac 内置硬盘。"
        return None
    if not allow_local:
        return f"目标路径 {resolved} 不在 /Volumes/ 下（非外接硬盘）。如需写入本机目录，请勾选「允许写入 Mac 本地目录」。"
    return None


class SyncStateDB:
    def __init__(self, db_path: Path) -> None:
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


class SyncWorker:
    def __init__(self) -> None:
        self.api: Any = None
        self.sync_thread: Optional[threading.Thread] = None
        self.pause_event = threading.Event()
        self.stop_event = threading.Event()
        self.is_syncing = False

    def handle_login(self, cmd: Dict[str, Any]) -> None:
        username = (cmd.get("username") or "").strip()
        password = cmd.get("password") or ""
        china = bool(cmd.get("china", False))
        cookie_dir = Path(cmd.get("cookie_dir") or "~/.icloud_sync_cookies").expanduser()

        if not username or not password:
            emit("login_error", message="请输入 Apple ID 和密码。")
            return

        try:
            from pyicloud import PyiCloudService
        except ImportError:
            emit("login_error", message="未安装 pyicloud 依赖，请先在终端运行 ./setup.sh。")
            return

        cookie_dir.mkdir(parents=True, exist_ok=True)
        domain_label = "icloud.com.cn (国区)" if china else "icloud.com (国际区)"
        log(f"正在登录 {domain_label} ...")

        try:
            kwargs: Dict[str, Any] = {"cookie_directory": str(cookie_dir)}
            if china:
                kwargs["china_mainland"] = True
            try:
                self.api = PyiCloudService(username, password, **kwargs)
            except TypeError:
                kwargs.pop("china_mainland", None)
                self.api = PyiCloudService(username, password, **kwargs)
                if china:
                    log("警告：当前 pyicloud 版本不支持 china_mainland 参数，请升级依赖。", level="warn")

            if self.api.requires_2fa:
                log("需要双重认证 (2FA)，请在弹窗中输入受信任设备收到的 6 位验证码。")
                emit("need_2fa", message="请输入受信任 Apple 设备上显示的 6 位双重认证验证码。")
                return

            if self.api.requires_2sa:
                devices = self.api.trusted_devices
                if not devices:
                    emit("login_error", message="账号需要两步验证，但未找到受信任设备。")
                    return
                self.api.send_verification_code(devices[0])
                log("已向首选受信任设备发送两步验证码。")
                emit("need_2fa", message="请输入发送到受信任设备的验证码。", mode="2sa")
                return

            self._finish_login()
        except Exception as exc:
            self.api = None
            emit("login_error", message=f"登录失败：{exc}")

    def handle_submit_2fa(self, cmd: Dict[str, Any]) -> None:
        if self.api is None:
            emit("login_error", message="请先点击登录。")
            return

        code = (cmd.get("code") or "").strip()
        mode = cmd.get("mode") or "2fa"
        if not code:
            emit("login_error", message="验证码不能为空。")
            return

        try:
            if mode == "2sa":
                devices = self.api.trusted_devices
                ok = self.api.validate_verification_code(devices[0], code)
            else:
                ok = self.api.validate_2fa_code(code)

            if not ok:
                emit("login_error", message="验证码校验失败，请重试。")
                return

            if mode == "2fa" and not self.api.is_trusted_session:
                log("正在信任当前会话（约 1~2 个月内免重复验证）...")
                self.api.trust_session()

            self._finish_login()
        except Exception as exc:
            emit("login_error", message=f"验证失败：{exc}")

    def _finish_login(self) -> None:
        log("登录成功，正在拉取云端相册列表...")
        albums_out: List[Dict[str, Any]] = []
        try:
            albums = self.api.photos.albums
            if hasattr(albums, "keys"):
                names = [str(name) for name in albums.keys()]
            else:
                names = [
                    str(getattr(alb, "fullname", None) or getattr(alb, "name", alb))
                    for alb in albums
                ]
            seen: Set[str] = set()
            for name in names:
                if not name or name == "All Photos" or name in seen:
                    continue
                seen.add(name)
                albums_out.append({"name": name})
        except Exception as exc:
            log(f"获取相册列表时出现提示：{exc}（仍可同步全部照片）", level="warn")

        log(f"云端已连接，共发现 {len(albums_out)} 个自定义/系统相册。")
        emit("logged_in", albums=albums_out)

    def handle_start_sync(self, cmd: Dict[str, Any]) -> None:
        if self.api is None:
            emit("sync_error", message="请先登录 iCloud 账号。")
            return
        if self.is_syncing:
            emit("sync_error", message="同步任务正在运行中。")
            return

        target_str = (cmd.get("target_dir") or "").strip()
        if not target_str:
            emit("sync_error", message="请先选择外接硬盘导出目录。")
            return

        allow_local = bool(cmd.get("allow_local", False))
        target_dir = Path(target_str).expanduser()
        err = validate_external_target(target_dir, allow_local=allow_local)
        if err:
            emit("sync_error", message=err)
            return

        self.pause_event.clear()
        self.stop_event.clear()
        self.is_syncing = True

        self.sync_thread = threading.Thread(
            target=self._run_sync,
            args=(cmd, target_dir),
            daemon=True,
        )
        self.sync_thread.start()

    def handle_pause(self) -> None:
        if self.is_syncing:
            self.pause_event.set()
            log("已请求暂停（当前文件断点将保留在 .part 中）...")
            emit("sync_state", state="paused")

    def handle_resume(self) -> None:
        if self.is_syncing:
            self.pause_event.clear()
            log("恢复同步，继续从断点下载...")
            emit("sync_state", state="running")

    def handle_stop(self) -> None:
        if self.is_syncing:
            self.stop_event.set()
            self.pause_event.clear()
            log("正在停止同步（已下载进度与 .part 断点将安全保留）...")

    def _wait_if_paused(self) -> bool:
        """若处于暂停状态则等待，返回 True 表示收到停止信号。"""
        while self.pause_event.is_set():
            if self.stop_event.is_set():
                return True
            time.sleep(0.2)
        return self.stop_event.is_set()

    def _pick_variants(self, photo: Any, include_live_video: bool) -> List[Tuple[str, str, Optional[str], Optional[int]]]:
        versions = getattr(photo, "versions", None) or {}
        items: List[Tuple[str, str, Optional[str], Optional[int]]] = []

        orig_info = versions.get("original") or {}
        orig_name = orig_info.get("filename") or photo.filename
        orig_url = orig_info.get("url") or (photo.download_url("original") if hasattr(photo, "download_url") else None)
        items.append(("original", orig_name, orig_url, orig_info.get("size")))

        if include_live_video:
            for live_key in ("original_video", "live"):
                if live_key in versions:
                    live_info = versions[live_key] or {}
                    live_name = live_info.get("filename") or f"{Path(photo.filename).stem}.MOV"
                    live_url = live_info.get("url") or (photo.download_url(live_key) if hasattr(photo, "download_url") else None)
                    items.append((live_key, live_name, live_url, live_info.get("size")))
                    break
        return items

    def _download_resumable(
        self,
        photo: Any,
        variant_key: str,
        url: Optional[str],
        expected_size: Optional[int],
        dest_path: Path,
        asset_id: str,
        created_dt: Optional[datetime],
        stats: Dict[str, int],
    ) -> Optional[int]:
        """
        支持单文件 HTTP Range 字节级断点续传。
        返回最终字节数；若因用户停止中断则返回 None（保留 .part 文件供下次续传）。
        """
        part_path = dest_path.parent / f".{dest_path.name}.{short_id(asset_id)}.part"
        chunk_size = 256 * 1024

        while True:
            if self._wait_if_paused():
                return None

            existing_size = part_path.stat().st_size if part_path.exists() else 0
            if expected_size and existing_size > expected_size:
                part_path.unlink()
                existing_size = 0

            if expected_size and existing_size == expected_size and existing_size > 0:
                os.replace(part_path, dest_path)
                self._apply_timestamp(dest_path, created_dt)
                return existing_size

            # 优先使用签名 URL + HTTP Range 实现真正字节级断点续传
            if url and hasattr(self.api, "session"):
                headers = {}
                if existing_size > 0:
                    headers["Range"] = f"bytes={existing_size}-"
                    log(f"断点续传 {dest_path.name}：从 {format_bytes(existing_size)} 处继续...")

                resp = self.api.session.get(url, headers=headers, stream=True, timeout=(15, 60))
                try:
                    if resp.status_code == 416:
                        if part_path.exists():
                            part_path.unlink()
                        existing_size = 0
                        continue

                    resp.raise_for_status()

                    if resp.status_code == 206 and existing_size > 0:
                        mode = "ab"
                        written = existing_size
                        content_len = resp.headers.get("Content-Length")
                        total_size = existing_size + int(content_len) if content_len else (expected_size or 0)
                    else:
                        mode = "wb"
                        written = 0
                        content_len = resp.headers.get("Content-Length")
                        total_size = int(content_len) if content_len else (expected_size or 0)

                    paused_mid_file = False
                    last_report = time.monotonic()
                    window_bytes = 0

                    with open(part_path, mode) as f:
                        for chunk in resp.iter_content(chunk_size=chunk_size):
                            if self.stop_event.is_set():
                                return None
                            if self.pause_event.is_set():
                                paused_mid_file = True
                                break
                            if not chunk:
                                continue
                            f.write(chunk)
                            c_len = len(chunk)
                            written += c_len
                            window_bytes += c_len

                            now = time.monotonic()
                            elapsed = now - last_report
                            if elapsed >= 0.25:
                                speed_bps = int(window_bytes / elapsed)
                                emit(
                                    "progress",
                                    file_name=dest_path.name,
                                    file_done=written,
                                    file_total=total_size,
                                    speed_bps=speed_bps,
                                    downloaded_count=stats["downloaded"],
                                    skipped_count=stats["skipped"],
                                    failed_count=stats["failed"],
                                    total_bytes=stats["bytes"] + written,
                                )
                                last_report = now
                                window_bytes = 0

                    if paused_mid_file:
                        # 暂停时主动关闭连接，保留 .part，恢复后用 Range 无缝续传
                        continue

                    os.replace(part_path, dest_path)
                    self._apply_timestamp(dest_path, created_dt)
                    emit(
                        "progress",
                        file_name=dest_path.name,
                        file_done=written,
                        file_total=max(total_size, written),
                        speed_bps=0,
                        downloaded_count=stats["downloaded"] + 1,
                        skipped_count=stats["skipped"],
                        failed_count=stats["failed"],
                        total_bytes=stats["bytes"] + written,
                    )
                    return written
                finally:
                    resp.close()
            else:
                # 兜底：使用 pyicloud 原生 download()
                dl_obj = photo.download(variant_key)
                if dl_obj is None:
                    raise RuntimeError(f"云端未返回 {variant_key} 数据流")
                written = 0
                if isinstance(dl_obj, (bytes, bytearray)):
                    part_path.write_bytes(dl_obj)
                    written = len(dl_obj)
                elif hasattr(dl_obj, "iter_content"):
                    with open(part_path, "wb") as f:
                        for chunk in dl_obj.iter_content(chunk_size=chunk_size):
                            if self.stop_event.is_set():
                                return None
                            if chunk:
                                f.write(chunk)
                                written += len(chunk)
                else:
                    with open(part_path, "wb") as f:
                        while True:
                            if self.stop_event.is_set():
                                return None
                            chunk = dl_obj.raw.read(chunk_size)
                            if not chunk:
                                break
                            f.write(chunk)
                            written += len(chunk)

                os.replace(part_path, dest_path)
                self._apply_timestamp(dest_path, created_dt)
                return written

    @staticmethod
    def _apply_timestamp(dest_path: Path, created_dt: Optional[datetime]) -> None:
        if created_dt is None:
            return
        try:
            ts = created_dt.timestamp()
            os.utime(dest_path, (ts, ts))
        except OSError:
            pass

    def _run_sync(self, cmd: Dict[str, Any], target_dir: Path) -> None:
        emit("sync_state", state="running")
        db: Optional[SyncStateDB] = None
        stats = {"downloaded": 0, "skipped": 0, "failed": 0, "bytes": 0}

        try:
            target_dir.mkdir(parents=True, exist_ok=True)
            usage = shutil.disk_usage(target_dir)
            log(f"开始同步到：{target_dir}（剩余空间 {format_bytes(usage.free)}）")

            db = SyncStateDB(target_dir / ".icloud_sync_state.db")
            synced_map = db.load_all()
            log(f"已加载硬盘断点记录：{len(synced_map)} 个已完成文件。")

            sync_all = bool(cmd.get("sync_all", True))
            selected_albums: List[str] = cmd.get("albums") or []
            include_photos = bool(cmd.get("include_photos", True))
            include_videos = bool(cmd.get("include_videos", True))
            include_live_video = bool(cmd.get("include_live_video", True))
            date_from_str = cmd.get("date_from")
            date_to_str = cmd.get("date_to")

            date_from = date.fromisoformat(date_from_str) if date_from_str else None
            date_to = date.fromisoformat(date_to_str) if date_to_str else None

            sources: List[Tuple[str, Any]] = []
            if sync_all or not selected_albums:
                sources.append(("全部云端照片", self.api.photos.all))
            else:
                for alb_name in selected_albums:
                    if alb_name in self.api.photos.albums:
                        sources.append((alb_name, self.api.photos.albums[alb_name]))
                    else:
                        log(f"未找到相册「{alb_name}」，已跳过。", level="warn")

            seen_assets: Set[str] = set()

            for source_name, photo_iter in sources:
                if self.stop_event.is_set():
                    break
                log(f"正在扫描：{source_name} ...")

                for photo in photo_iter:
                    if self._wait_if_paused():
                        break

                    asset_id = str(getattr(photo, "id", photo.filename))
                    if asset_id in seen_assets:
                        continue
                    seen_assets.add(asset_id)

                    item_type = str(getattr(photo, "item_type", "image")).lower()
                    is_video = item_type in ("movie", "video")
                    if is_video and not include_videos:
                        continue
                    if (not is_video) and not include_photos:
                        continue

                    created_dt: Optional[datetime] = getattr(photo, "created", None) or getattr(photo, "asset_date", None)
                    if created_dt is not None:
                        d = created_dt.date()
                        if date_from and d < date_from:
                            continue
                        if date_to and d > date_to:
                            continue

                    sub_folder = created_dt.strftime("%Y/%m") if created_dt else "unknown_date"
                    month_dir = target_dir / sub_folder

                    variants = self._pick_variants(photo, include_live_video=include_live_video)
                    for variant_key, raw_name, url, expected_size in variants:
                        if self._wait_if_paused():
                            break

                        state_key = (asset_id, variant_key)
                        if state_key in synced_map:
                            stats["skipped"] += 1
                            emit(
                                "progress",
                                file_name=raw_name,
                                file_done=1,
                                file_total=1,
                                speed_bps=0,
                                downloaded_count=stats["downloaded"],
                                skipped_count=stats["skipped"],
                                failed_count=stats["failed"],
                                total_bytes=stats["bytes"],
                            )
                            continue

                        month_dir.mkdir(parents=True, exist_ok=True)
                        dest_path = resolve_unique_path(month_dir, raw_name, asset_id)

                        last_err: Optional[Exception] = None
                        result_bytes: Optional[int] = None
                        for attempt in range(1, 4):
                            try:
                                result_bytes = self._download_resumable(
                                    photo=photo,
                                    variant_key=variant_key,
                                    url=url,
                                    expected_size=expected_size,
                                    dest_path=dest_path,
                                    asset_id=asset_id,
                                    created_dt=created_dt,
                                    stats=stats,
                                )
                                last_err = None
                                break
                            except Exception as exc:
                                last_err = exc
                                if attempt < 3 and not self.stop_event.is_set():
                                    wait_s = 2 ** attempt
                                    log(f"下载 {raw_name} 失败 ({exc})，{wait_s}s 后重试...", level="warn")
                                    time.sleep(wait_s)

                        if self.stop_event.is_set():
                            break

                        if last_err is not None:
                            stats["failed"] += 1
                            log(f"失败：{raw_name} ({last_err})", level="error")
                        elif result_bytes is not None:
                            rel_path = str(dest_path.relative_to(target_dir))
                            db.record(
                                asset_id=asset_id,
                                variant=variant_key,
                                filename=dest_path.name,
                                rel_path=rel_path,
                                size_bytes=result_bytes,
                                created_ts=created_dt.timestamp() if created_dt else None,
                            )
                            synced_map[state_key] = rel_path
                            stats["downloaded"] += 1
                            stats["bytes"] += result_bytes
                            log(f"已完成：{rel_path} ({format_bytes(result_bytes)})")

            if self.stop_event.is_set():
                log(
                    f"同步已停止：本次新增 {stats['downloaded']} 个 ({format_bytes(stats['bytes'])})，"
                    f"跳过 {stats['skipped']} 个，失败 {stats['failed']} 个。未完文件已保留 .part 断点。"
                )
            else:
                log(
                    f"同步完成：本次新增 {stats['downloaded']} 个 ({format_bytes(stats['bytes'])})，"
                    f"跳过 {stats['skipped']} 个，失败 {stats['failed']} 个。"
                )
        except Exception as exc:
            log(f"同步异常中止：{exc}", level="error")
            emit("sync_error", message=str(exc))
        finally:
            if db is not None:
                db.close()
            self.is_syncing = False
            emit("sync_state", state="idle")


def main() -> None:
    worker = SyncWorker()
    emit("ready")

    for raw_line in sys.stdin:
        line = raw_line.strip()
        if not line:
            continue
        try:
            cmd = json.loads(line)
        except json.JSONDecodeError:
            continue

        action = cmd.get("action")
        if action == "login":
            threading.Thread(target=worker.handle_login, args=(cmd,), daemon=True).start()
        elif action == "submit_2fa":
            threading.Thread(target=worker.handle_submit_2fa, args=(cmd,), daemon=True).start()
        elif action == "start_sync":
            worker.handle_start_sync(cmd)
        elif action == "pause":
            worker.handle_pause()
        elif action == "resume":
            worker.handle_resume()
        elif action == "stop":
            worker.handle_stop()
        elif action == "logout":
            worker.handle_stop()
            worker.api = None
            cookie_dir = Path(cmd.get("cookie_dir") or "~/.icloud_sync_cookies").expanduser()
            if cookie_dir.exists():
                shutil.rmtree(cookie_dir, ignore_errors=True)
            log("已退出登录并清除本地会话缓存。")
            emit("logged_out")
        elif action == "quit":
            worker.handle_stop()
            break


if __name__ == "__main__":
    main()
