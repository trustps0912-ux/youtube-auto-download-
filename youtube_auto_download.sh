#!/bin/bash
# YouTube Auto Download：Shell 启动器 + 内嵌 Python 引擎。
# 新版本机调用方式：/bin/bash ~/bin/youtube_auto_download/youtube_auto_download.sh
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

if [[ -x "/opt/homebrew/bin/python3" ]]; then
    PYTHON_BIN="/opt/homebrew/bin/python3"
elif [[ -x "/usr/local/bin/python3" ]]; then
    PYTHON_BIN="/usr/local/bin/python3"
else
    PYTHON_BIN="$(command -v python3 || true)"
fi

if [[ -z "$PYTHON_BIN" ]]; then
    echo "ERROR: python3 not found" >&2
    exit 127
fi

exec "$PYTHON_BIN" - "$@" <<'PYTHON_SCRIPT'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""指定 YouTube 频道自动下载、音频分流、Apple Music 云端同步、安全清理及终端手动链接入口。"""
from __future__ import annotations

import fcntl
import html
import json
import logging
import os
import re
import shutil
import subprocess
import sys
import time
from logging.handlers import TimedRotatingFileHandler
from pathlib import Path
from typing import Any
from urllib.parse import urlparse

# ============================================================================
# 1. 下载频道配置（最常修改）
#    格式：("本地识别名", "YouTube 频道 /videos 地址")
#    本地识别名用于初始化标记、下载记录和作者名缺失时的回退值。
#    URL 可以直接使用中文，也可以使用 %E9... 这样的 URL 百分号编码。
# ============================================================================
# Example invocation: /bin/bash ~/bin/youtube-auto-download/youtube_auto_download.sh
# Personal channel subscriptions are loaded from a local, gitignored config.py.
import runpy

PROJECT_DIR = Path(__file__).resolve().parent
LOCAL_CONFIG = PROJECT_DIR / "config.py"
EXAMPLE_CONFIG = PROJECT_DIR / "config.example.py"
CONFIG_FILE = LOCAL_CONFIG if LOCAL_CONFIG.is_file() else EXAMPLE_CONFIG
if not CONFIG_FILE.is_file():
    raise SystemExit("Missing config.example.py. Restore the public template before running.")

_PRIVATE_CONFIG = runpy.run_path(str(CONFIG_FILE))
CHANNELS = list(_PRIVATE_CONFIG.get("CHANNELS", []))
AUDIO_AUTHOR_MATCHES = {
    str(name).strip()
    for name in _PRIVATE_CONFIG.get("AUDIO_AUTHOR_MATCHES", set())
    if str(name).strip()
}

# ============================================================================
# 3. 下载保存位置（最常修改）
#    视频：~/Downloads / 作者名 / 视频文件
#    音频：AUDIO_DOWNLOAD_ROOT / 作者名 / YouTube视频ID / M4A文件
#    频道扫描 / 检查更新不会在 Downloads 中创建目录；只有实际进入视频下载时才创建作者目录。
# ============================================================================
VIDEO_DOWNLOAD_ROOT = Path.home() / "Downloads"
AUDIO_DOWNLOAD_ROOT = Path.home() / "Music" / "YouTube download"

# ============================================================================
# 4. 音频容量 / 分割规则
#    AUDIO_CAPACITY_LIMIT_GB：音频暂存目录总容量阈值，十进制 GB；达到后暂停新增音频下载。
#    章节始终按 YouTube 章节拆分；章节音频超过 AUDIO_SPLIT_THRESHOLD_GIB 才继续按容量二次分割。
#    AUDIO_SPLIT_THRESHOLD_GIB：单个曲目/片段的容量上限；2.0 GiB = 2,147,483,648 bytes。
#    AUDIO_SPLIT_TARGET_GIB：容量二次分割的目标大小，建议小于 2 GiB，留出封装余量。
# ============================================================================
AUDIO_CAPACITY_LIMIT_GB = 10
AUDIO_SPLIT_THRESHOLD_GIB = 2.0
AUDIO_SPLIT_TARGET_GIB = 1.8
AUDIO_ESTIMATED_BITRATE_KBPS = 320  # 容量预估用保守码率，避免单条任务明显冲破 10 GB 阈值
AUDIO_ESTIMATE_SAFETY_FACTOR = 1.20

# ============================================================================
# 5. M4A 元数据 / Apple Music 导入规则
#    作者 Artist / 专辑艺人 Album Artist = YouTube 原作者名；专辑 Album = 视频标题。
#    每个章节作为一首曲目；章节名写入 Title；封面和原声字幕歌词写入 M4A 本体。
#    注释 Comment = 当前视频 URL；流派 Genre = AUDIO_GENRE。
#    Apple Music 云端状态只有 uploaded / matched 才允许删除音频视频文件夹。
# ============================================================================
AUDIO_GENRE = "啊电台"
UPLOAD_SUCCESS_STATUSES = {"uploaded", "matched"}
UPLOAD_FAILURE_STATUSES = {"error", "ineligible", "duplicate", "removed", "no longer available", "track-not-found", "ambiguous-track"}
UPLOAD_POLL_SECONDS = 120
# 上传等待不设硬性超时：Apple Music 可能长时间处于 Uploading / Waiting 状态。

# ============================================================================
# 6. 自动运行 / 扫描规则
#    自动触发时间由 macOS「快捷指令」中的“一天中的时间”自动化控制（建议每天 03:00）。
#    不检查电源状态；终端手动运行会在任务结束后询问是否还有额外链接。
#    首次初始化会枚举频道全部现有视频并写入 archive，不下载历史视频。
#    后续每次只扫描最近 RECENT_SCAN_COUNT 条，日常定时检查足够使用。
# ============================================================================
RECENT_SCAN_COUNT = 100
YTDLP_RETRIES = 10
FRAGMENT_RETRIES = 10

# ============================================================================
# 7. 高级路径与工具（一般不需要修改）
# ============================================================================
STATE_DIR = Path.home() / "Library" / "Application Support" / "YouTubeAutoDownload"
STATE_FILE = STATE_DIR / "state.json"
LOG_DIR = Path.home() / "Library" / "Logs" / "YouTubeAutoDownload"
LOG_FILE = LOG_DIR / "automation.log"
LOCK_FILE = STATE_DIR / "run.lock"

# ------------------------------- 基础工具 -----------------------------------

def find_tool(name: str) -> str:
    path = shutil.which(name)
    if not path:
        raise RuntimeError(f"找不到 {name}。请先执行：brew install yt-dlp ffmpeg")
    return path


def setup_logging() -> None:
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    LOG_DIR.mkdir(parents=True, exist_ok=True)
    logger = logging.getLogger()
    logger.setLevel(logging.INFO)
    formatter = logging.Formatter("%(asctime)s [%(levelname)s] %(message)s")
    stream = logging.StreamHandler(sys.stdout)
    stream.setFormatter(formatter)
    file_handler = TimedRotatingFileHandler(LOG_FILE, when="midnight", backupCount=14, encoding="utf-8")
    file_handler.setFormatter(formatter)
    logger.handlers.clear()
    logger.addHandler(stream)
    logger.addHandler(file_handler)



def safe_name(value: str, fallback: str = "Unknown") -> str:
    value = (value or "").strip()
    value = re.sub(r'[\\/:*?"<>|\x00-\x1f]', "_", value)
    value = re.sub(r"\s+", " ", value).strip(" .")
    return (value or fallback)[:180]


def clean_tag(value: str) -> str:
    return re.sub(r"[\r\n\t]+", " ", str(value or "")).strip()


def normalize_name(value: str) -> str:
    return re.sub(r"\s+", "", clean_tag(value)).casefold()


def run_checked(command: list[str], label: str, timeout: int | None = None) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(command, text=True, capture_output=True, timeout=timeout)
    if result.returncode != 0:
        detail = (result.stdout + "\n" + result.stderr)[-5000:]
        raise RuntimeError(f"{label}失败（退出码 {result.returncode}）：\n{detail}")
    return result


def atomic_save_json(path: Path, data: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_suffix(path.suffix + ".tmp")
    temp.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
    os.replace(temp, path)
    try:
        path.chmod(0o600)
    except OSError:
        pass


def load_state() -> dict[str, Any]:
    if not STATE_FILE.exists():
        return {"version": 2, "jobs": {}}
    try:
        data = json.loads(STATE_FILE.read_text(encoding="utf-8"))
    except Exception as exc:
        raise RuntimeError(f"状态文件损坏，拒绝覆盖：{STATE_FILE}；错误：{exc}") from exc
    if not isinstance(data, dict) or not isinstance(data.get("jobs", {}), dict):
        raise RuntimeError("YouTube 状态文件结构异常，拒绝继续以避免重复导入。")
    data.setdefault("version", 2)
    data.setdefault("jobs", {})
    return data


def acquire_lock():
    LOCK_FILE.parent.mkdir(parents=True, exist_ok=True)
    handle = LOCK_FILE.open("a+")
    try:
        fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        handle.close()
        logging.info("已有一个 YouTube 自动任务正在运行，本次退出。")
        return None
    return handle


def channel_archive_paths(channel_name: str) -> tuple[Path, Path]:
    safe = safe_name(channel_name)
    return STATE_DIR / f"{safe}.archive", STATE_DIR / f"{safe}.initialized"


def read_archive(path: Path) -> set[str]:
    ids: set[str] = set()
    if path.exists():
        for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
            parts = line.strip().split()
            if len(parts) >= 2:
                ids.add(parts[-1])
    return ids


def append_archive(path: Path, video_id: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    existing = read_archive(path)
    if video_id in existing:
        return
    with path.open("a", encoding="utf-8") as handle:
        handle.write(f"youtube {video_id}\n")
        handle.flush()
        os.fsync(handle.fileno())


def fetch_channel_entries(ytdlp: str, url: str, limit: int | None) -> list[dict[str, Any]]:
    command = [ytdlp, "--flat-playlist", "--dump-single-json", "--no-warnings", "--extractor-retries", "3"]
    if limit is not None:
        command.extend(["--playlist-end", str(limit)])
    command.append(url)
    result = run_checked(command, f"扫描频道 {url}", timeout=1800)
    try:
        payload = json.loads(result.stdout)
    except json.JSONDecodeError as exc:
        raise RuntimeError(f"频道扫描结果不是有效 JSON：{url}；{exc}") from exc
    entries = payload.get("entries")
    if entries is None:
        raise RuntimeError(f"yt-dlp 没有返回频道视频列表：{url}")
    return [x for x in entries if isinstance(x, dict) and x.get("id")]


def initialize_channel(ytdlp: str, channel_name: str, url: str, archive: Path, marker: Path) -> bool:
    if marker.exists() and archive.exists() and archive.stat().st_size > 0:
        return False
    logging.info("首次初始化频道：%s（只登记历史视频，不下载）", channel_name)
    entries = fetch_channel_entries(ytdlp, url, None)
    ids = read_archive(archive)
    ids.update(str(entry["id"]) for entry in entries)
    temp = archive.with_suffix(archive.suffix + ".tmp")
    temp.write_text("".join(f"youtube {video_id}\n" for video_id in sorted(ids)), encoding="utf-8")
    os.replace(temp, archive)
    marker.write_text(f"initialized {int(time.time())}\n", encoding="utf-8")
    logging.info("频道 %s 初始化完成：登记 %s 条历史视频；本次不下载历史内容。", channel_name, len(ids))
    return True


def channel_author(entry: dict[str, Any], fallback: str) -> str:
    return clean_tag(str(entry.get("channel") or entry.get("uploader") or entry.get("creator") or fallback)) or fallback


def is_audio_route(author: str, configured_name: str) -> bool:
    wanted = {normalize_name(x) for x in AUDIO_AUTHOR_MATCHES}
    candidates = {normalize_name(author), normalize_name(configured_name)}
    return bool(wanted.intersection(candidates))


def audio_root_size() -> int:
    if not AUDIO_DOWNLOAD_ROOT.exists():
        return 0
    total = 0
    for path in AUDIO_DOWNLOAD_ROOT.rglob("*"):
        try:
            if path.is_file() and not path.is_symlink():
                total += path.stat().st_size
        except OSError:
            continue
    return total


def estimate_audio_size(entry: dict[str, Any]) -> int | None:
    """用时长和保守码率估算音频大小；没有时长时返回 None。"""
    try:
        duration = float(entry.get("duration"))
    except (TypeError, ValueError):
        return None
    if duration <= 0:
        return None
    estimate = duration * (AUDIO_ESTIMATED_BITRATE_KBPS * 1000 / 8)
    return int(estimate * AUDIO_ESTIMATE_SAFETY_FACTOR)


def ensure_video_root() -> bool:
    """仅在 download_video() 真正执行时确保 Downloads 根目录存在。

    频道扫描、首次初始化和无更新分支都不会调用此函数，
    因此不会在 ~/Downloads 中创建作者目录或其他任务目录。
    """
    try:
        VIDEO_DOWNLOAD_ROOT.mkdir(parents=True, exist_ok=True)
    except OSError as exc:
        logging.error("无法创建 / 访问视频下载目录 %s：%s", VIDEO_DOWNLOAD_ROOT, exc)
        return False
    return True

# ------------------------------- 音频处理 -----------------------------------

def probe_duration(ffprobe: str, path: Path) -> float:
    result = run_checked([
        ffprobe, "-v", "error", "-show_entries", "format=duration",
        "-of", "default=noprint_wrappers=1:nokey=1", str(path)
    ], f"读取音频时长 {path.name}", timeout=120)
    try:
        value = float(result.stdout.strip())
    except ValueError as exc:
        raise RuntimeError(f"无法读取音频时长：{path}") from exc
    if value <= 0:
        raise RuntimeError(f"音频时长无效：{path}")
    return value


def write_m4a_tags(
    ffmpeg: str,
    source: Path,
    title: str,
    author: str,
    album: str,
    url: str,
    cover_path: Path | None = None,
    lyrics: str | None = None,
    track_number: int | None = None,
    total_tracks: int | None = None,
) -> None:
    """将音频标签、封面和歌词写入 M4A 本体；音频流始终无损复制。"""
    temp = source.with_name(f".{source.stem}.tagged.tmp.m4a")
    command = [
        ffmpeg, "-hide_banner", "-loglevel", "error", "-y",
        "-i", str(source),
    ]
    valid_cover = cover_path is not None and cover_path.is_file() and cover_path.stat().st_size > 0
    if valid_cover:
        command.extend(["-i", str(cover_path)])

    command.extend(["-map", "0:a:0"])
    if valid_cover:
        # MP4/M4A 使用 attached_pic 将图片写入 iTunes covr 封面元数据。
        command.extend([
            "-map", "1:v:0", "-c:v:0", "copy",
            "-disposition:v:0", "attached_pic",
            "-metadata:s:v:0", "title=Album cover",
            "-metadata:s:v:0", "comment=Cover (front)",
        ])
    else:
        command.append("-vn")

    command.extend([
        "-c:a", "copy", "-map_metadata", "-1",
        "-metadata", f"title={clean_tag(title)}",
        "-metadata", f"artist={clean_tag(author)}",
        "-metadata", f"album_artist={clean_tag(author)}",
        "-metadata", f"album={clean_tag(album)}",
        "-metadata", f"comment={clean_tag(url)}",
        "-metadata", f"genre={AUDIO_GENRE}",
    ])
    if track_number is not None and total_tracks is not None and total_tracks > 0:
        command.extend(["-metadata", f"track={track_number}/{total_tracks}"])
    if lyrics and lyrics.strip():
        # Apple 的 M4A 歌词字段为 ©lyr；保留原文字幕的自然换行，不写入时间码。
        safe_lyrics = lyrics.replace("\x00", "").strip()
        command.extend(["-metadata", f"lyrics={safe_lyrics}"])
    command.extend(["-movflags", "+faststart", str(temp)])

    try:
        run_checked(command, f"写入 M4A 元数据/封面/歌词 {source.name}", timeout=3600)
        if not temp.exists() or temp.stat().st_size <= 0:
            raise RuntimeError(f"元数据写入后没有生成有效文件：{temp}")
        os.replace(temp, source)
    finally:
        temp.unlink(missing_ok=True)


def get_original_audio_language(metadata: dict[str, Any]) -> str | None:
    """尽可能从 yt-dlp 信息中读取视频原声语言代码。"""
    for key in ("original_language", "language", "audio_language", "audioLanguage"):
        value = metadata.get(key)
        if isinstance(value, str) and value.strip():
            normalized = value.strip().replace("_", "-").casefold()
            if normalized not in {"und", "unknown", "none", "null"}:
                return normalized

    audio_tracks = metadata.get("audio_tracks")
    if isinstance(audio_tracks, list):
        for track in audio_tracks:
            if not isinstance(track, dict):
                continue
            for key in ("language_code", "languageCode", "language"):
                value = track.get(key)
                if isinstance(value, str) and value.strip():
                    return value.strip().replace("_", "-").casefold()
    return None


def language_matches(candidate: str, original: str) -> bool:
    candidate = candidate.replace("_", "-").casefold()
    original = original.replace("_", "-").casefold()
    candidate = re.sub(r"-orig$", "", candidate)
    return candidate == original or candidate.split("-", 1)[0] == original.split("-", 1)[0]


def choose_original_subtitle(metadata: dict[str, Any]) -> tuple[str, str] | None:
    """优先选与原声语言一致的人工字幕，再选 YouTube 标记的 Original 自动字幕。

    返回 (字幕语言代码, "manual" | "automatic")。无法可靠判断时返回 None，避免误用翻译字幕。
    """
    original_language = get_original_audio_language(metadata)
    manual = metadata.get("subtitles") if isinstance(metadata.get("subtitles"), dict) else {}
    automatic = metadata.get("automatic_captions") if isinstance(metadata.get("automatic_captions"), dict) else {}

    if original_language:
        manual_matches = [code for code in manual if language_matches(str(code), original_language)]
        exact_manual = [code for code in manual_matches
                        if re.sub(r"-orig$", "", str(code).replace("_", "-").casefold()) == original_language]
        if len(exact_manual) == 1:
            return str(exact_manual[0]), "manual"
        if len(manual_matches) == 1:
            return str(manual_matches[0]), "manual"

        automatic_matches = [code for code in automatic
                             if str(code).casefold().endswith("-orig")
                             and language_matches(str(code), original_language)]
        exact_auto = [code for code in automatic_matches
                      if re.sub(r"-orig$", "", str(code).replace("_", "-").casefold()) == original_language]
        if len(exact_auto) == 1:
            return str(exact_auto[0]), "automatic"
        if len(automatic_matches) == 1:
            return str(automatic_matches[0]), "automatic"

    # YouTube/yt-dlp 通常用 -orig 标识视频原声自动字幕；若只有一个候选则可安全采用。
    original_auto = [code for code in automatic if str(code).casefold().endswith("-orig")]
    if not original_language and len(original_auto) == 1:
        return str(original_auto[0]), "automatic"
    return None


def fetch_video_metadata(ytdlp: str, video_url: str) -> dict[str, Any]:
    command = [
        ytdlp, "--dump-single-json", "--skip-download", "--no-warnings", "--no-playlist",
        "--extractor-retries", "3", video_url,
    ]
    result = run_checked(command, f"读取视频章节/字幕/元数据 {video_url}", timeout=1800)
    try:
        payload = json.loads(result.stdout)
    except json.JSONDecodeError as exc:
        raise RuntimeError(f"yt-dlp 视频元数据不是有效 JSON：{video_url}；{exc}") from exc
    if not isinstance(payload, dict):
        raise RuntimeError(f"yt-dlp 没有返回有效视频元数据：{video_url}")
    return payload


def download_video_thumbnail(ytdlp: str, video_url: str, video_id: str, staging_dir: Path) -> Path | None:
    """下载 YouTube 当前首选缩略图并转换为 JPG；失败时不阻断音频流程。"""
    thumbnail_dir = staging_dir / "thumbnail"
    thumbnail_dir.mkdir(parents=True, exist_ok=True)
    output_template = str(thumbnail_dir / f"{safe_name(video_id)}.%(ext)s")
    command = [
        ytdlp, "--no-warnings", "--no-playlist", "--skip-download",
        "--write-thumbnail", "--convert-thumbnails", "jpg",
        "--output", output_template, video_url,
    ]
    result = subprocess.run(command, text=True, capture_output=True, timeout=900)
    if result.returncode != 0:
        detail = (result.stdout + "\n" + result.stderr)[-1800:]
        logging.warning("YouTube 封面下载失败，继续处理音频：%s", detail)
        return None
    candidates = sorted(
        p for p in thumbnail_dir.iterdir()
        if p.is_file() and p.suffix.casefold() in {".jpg", ".jpeg"} and p.stat().st_size > 0
    )
    if not candidates:
        logging.warning("YouTube 没有提供可用 JPG 封面：%s", video_id)
        return None
    return candidates[0]


def download_original_subtitle(
    ytdlp: str,
    video_url: str,
    video_id: str,
    metadata: dict[str, Any],
    staging_dir: Path,
) -> Path | None:
    """只尝试下载原声语言字幕；不存在或失败时返回 None，不抛出任务级错误。"""
    selection = choose_original_subtitle(metadata)
    if selection is None:
        logging.info("未找到可确认属于原声语言的字幕，跳过歌词：%s", video_id)
        return None

    language_code, subtitle_kind = selection
    subtitle_dir = staging_dir / "subtitle"
    subtitle_dir.mkdir(parents=True, exist_ok=True)
    output_template = str(subtitle_dir / f"{safe_name(video_id)}.%(ext)s")
    write_option = "--write-subs" if subtitle_kind == "manual" else "--write-auto-subs"
    command = [
        ytdlp, "--no-warnings", "--no-playlist", "--skip-download",
        write_option, "--sub-langs", language_code, "--sub-format", "vtt/best",
        "--output", output_template, video_url,
    ]
    result = subprocess.run(command, text=True, capture_output=True, timeout=1800)
    if result.returncode != 0:
        detail = (result.stdout + "\n" + result.stderr)[-1800:]
        logging.warning("原声字幕下载失败，跳过歌词并继续：语言=%s；%s", language_code, detail)
        return None

    candidates = sorted(
        p for p in subtitle_dir.iterdir()
        if p.is_file() and p.suffix.casefold() in {".vtt", ".srt", ".ass", ".ssa", ".ttml", ".xml"}
        and p.stat().st_size > 0
    )
    if not candidates:
        logging.info("原声字幕没有实际下载到文件，跳过歌词：%s / %s", video_id, language_code)
        return None
    logging.info("已下载原声字幕：%s（%s，%s）", video_id, language_code, subtitle_kind)
    return candidates[0]


def parse_subtitle_timestamp(value: str) -> float | None:
    value = value.strip().replace(",", ".")
    parts = value.split(":")
    try:
        if len(parts) == 3:
            return int(parts[0]) * 3600 + int(parts[1]) * 60 + float(parts[2])
        if len(parts) == 2:
            return int(parts[0]) * 60 + float(parts[1])
    except (TypeError, ValueError):
        return None
    return None


def clean_subtitle_text(value: str) -> str:
    value = re.sub(r"\{\\[^}]*\}", "", value)       # ASS 样式标记
    value = re.sub(r"<\d{2}:\d{2}:\d{2}[.,]\d{3}>", "", value)  # karaoke 时间标记
    value = re.sub(r"<[^>]+>", "", value)             # VTT/HTML 样式与说话人标签
    value = html.unescape(value)
    value = re.sub(r"[\t\r ]+", " ", value).strip()
    return value


def parse_subtitle_cues(path: Path) -> list[tuple[float | None, float | None, str]]:
    """把 VTT/SRT/ASS 等字幕转成纯文本 cue，去除时间码和格式标签。"""
    raw = path.read_text(encoding="utf-8-sig", errors="replace")
    raw = raw.replace("\r\n", "\n").replace("\r", "\n")
    cues: list[tuple[float | None, float | None, str]] = []

    timestamp_re = re.compile(
        r"(?P<start>(?:\d{1,}:)?\d{2}:\d{2}[.,]\d{3})\s*-->\s*"
        r"(?P<end>(?:\d{1,}:)?\d{2}:\d{2}[.,]\d{3})"
    )
    matches = list(timestamp_re.finditer(raw))
    if matches:
        for index, match in enumerate(matches):
            body_end = matches[index + 1].start() if index + 1 < len(matches) else len(raw)
            body = raw[match.end():body_end]
            lines = []
            for line in body.splitlines():
                text = clean_subtitle_text(line)
                if text and text not in {"WEBVTT", "Kind: captions", "Language: en"}:
                    lines.append(text)
            cue_text = " ".join(lines).strip()
            start_time = parse_subtitle_timestamp(match.group("start"))
            end_time = parse_subtitle_timestamp(match.group("end"))
            if cue_text:
                cues.append((start_time, end_time, cue_text))
        return cues

    # ASS/SSA 回退解析：Dialogue 行的第 2、3、10 个逗号分隔字段分别是起止时间和正文。
    for line in raw.splitlines():
        if not line.lstrip().casefold().startswith("dialogue:"):
            continue
        fields = line.split(",", 9)
        if len(fields) < 10:
            continue
        start_time = parse_subtitle_timestamp(fields[1].strip())
        end_time = parse_subtitle_timestamp(fields[2].strip())
        text = clean_subtitle_text(fields[9].replace(r"\N", " ").replace(r"\n", " "))
        if text:
            cues.append((start_time, end_time, text))

    if cues:
        return cues

    # 纯文本回退：没有可识别时间码时仍保留字幕正文。
    plain_lines = []
    for line in raw.splitlines():
        text = clean_subtitle_text(line)
        if text and not text.casefold().startswith(("webvtt", "note", "kind:", "language:")):
            plain_lines.append(text)
    if plain_lines:
        cues.append((None, None, "\n".join(plain_lines)))
    return cues


def lyrics_for_range(
    cues: list[tuple[float | None, float | None, str]],
    start: float,
    end: float,
) -> str | None:
    lines: list[str] = []
    previous_line: str | None = None
    for cue_start, cue_end, text in cues:
        if cue_start is not None and cue_end is not None:
            if cue_end <= start or cue_start >= end:
                continue
        normalized = re.sub(r"\s+", " ", text).strip()
        if not normalized or normalized == previous_line:
            continue
        previous_line = normalized
        lines.append(text)
    result = "\n".join(lines).strip()
    return result or None


def build_chapter_ranges(metadata: dict[str, Any], duration: float, video_title: str) -> list[tuple[float, float, str]]:
    """整理章节边界，并将章节之间的空白区间也纳入音频，确保完整覆盖。"""
    raw_chapters = metadata.get("chapters")
    if not isinstance(raw_chapters, list) or not raw_chapters:
        return [(0.0, duration, video_title)]

    usable: list[tuple[float, float | None, str]] = []
    for chapter in raw_chapters:
        if not isinstance(chapter, dict):
            continue
        try:
            start = float(chapter.get("start_time"))
        except (TypeError, ValueError):
            continue
        try:
            end = float(chapter.get("end_time"))
        except (TypeError, ValueError):
            end = None
        chapter_title = clean_tag(str(chapter.get("title") or "未命名章节")) or "未命名章节"
        usable.append((max(0.0, min(duration, start)), end, chapter_title))

    if not usable:
        return [(0.0, duration, video_title)]
    usable.sort(key=lambda item: item[0])

    ranges: list[tuple[float, float, str]] = []
    cursor = 0.0
    for index, (raw_start, raw_end, chapter_title) in enumerate(usable):
        next_start = usable[index + 1][0] if index + 1 < len(usable) else duration
        start = max(cursor, raw_start)
        end = raw_end if raw_end is not None and raw_end > start else next_start
        end = max(start, min(duration, end))
        if start > cursor + 0.25:
            ranges.append((cursor, start, "未标记片段"))
        if end > start + 0.10:
            ranges.append((start, end, chapter_title))
            cursor = end

    if duration > cursor + 0.25:
        ranges.append((cursor, duration, "未标记片段"))

    if not ranges:
        return [(0.0, duration, video_title)]

    # 纠正边界微小重叠，确保每段起止合法且按时间递增。
    normalized: list[tuple[float, float, str]] = []
    last_end = 0.0
    for start, end, chapter_title in ranges:
        start = max(start, last_end)
        end = min(duration, end)
        if end - start > 0.10:
            normalized.append((start, end, chapter_title))
            last_end = end
    return normalized or [(0.0, duration, video_title)]


def split_raw_file_by_size(
    ffmpeg: str,
    ffprobe: str,
    source: Path,
    staging_dir: Path,
    label: str,
) -> list[Path]:
    """仅按容量拆分音频，不写标签；成功输出前始终保留输入源文件。"""
    threshold = int(AUDIO_SPLIT_THRESHOLD_GIB * 1024**3)
    target = int(AUDIO_SPLIT_TARGET_GIB * 1024**3)
    if source.stat().st_size <= threshold:
        return [source]

    duration = probe_duration(ffprobe, source)
    segment_seconds = max(5.0, duration * target / source.stat().st_size * 0.92)
    temp_dir = staging_dir / f"size_split_{safe_name(label)}"

    for attempt in range(1, 6):
        if temp_dir.exists():
            shutil.rmtree(temp_dir)
        temp_dir.mkdir(parents=True)
        pattern = temp_dir / "part_%03d.m4a"
        command = [
            ffmpeg, "-hide_banner", "-loglevel", "error", "-y", "-i", str(source),
            "-map", "0:a:0", "-vn", "-c:a", "copy",
            "-f", "segment", "-segment_format", "mp4",
            "-segment_time", f"{segment_seconds:.3f}", "-break_non_keyframes", "1",
            "-reset_timestamps", "1", "-segment_start_number", "1", str(pattern),
        ]
        run_checked(command, f"按容量拆分音频（第 {attempt}/5 次） {source.name}", timeout=7200)
        parts = sorted(temp_dir.glob("part_*.m4a"))
        if len(parts) < 2:
            shutil.rmtree(temp_dir, ignore_errors=True)
            raise RuntimeError(f"大于 2 GiB 的音频未能拆分成多个片段：{source}")

        oversized = [part for part in parts if part.stat().st_size > threshold]
        if not oversized:
            # 暂不删除 source：调用方必须等所有片段写入标签并提交到最终目录后，
            # 才能清理原始音频。这样任何后续步骤失败时都仍有完整源文件可恢复。
            return parts

        logging.warning("容量拆分后仍有片段超过 2 GiB；降低下一轮分段时长重试。")
        shutil.rmtree(temp_dir, ignore_errors=True)
        segment_seconds *= 0.78

    raise RuntimeError(f"连续 5 次未能把章节片段控制在 2 GiB 内；保留原文件：{source}")


def has_youtube_chapters(metadata: dict[str, Any]) -> bool:
    """只有 yt-dlp 提供至少一个可识别的章节起点时，才进入章节处理流程。"""
    raw_chapters = metadata.get("chapters")
    if not isinstance(raw_chapters, list):
        return False
    for chapter in raw_chapters:
        if not isinstance(chapter, dict):
            continue
        try:
            start = float(chapter.get("start_time"))
        except (TypeError, ValueError):
            continue
        if start >= 0:
            return True
    return False


def parse_available_lyrics(
    subtitle_path: Path | None,
) -> list[tuple[float | None, float | None, str]]:
    """解析可选字幕；失败只跳过歌词，不影响音频生成。"""
    if subtitle_path is None:
        return []
    try:
        cues = parse_subtitle_cues(subtitle_path)
        if not cues:
            logging.info("原声字幕文件没有可用正文，跳过歌词：%s", subtitle_path.name)
        return cues
    except Exception as exc:
        logging.warning("原声字幕解析失败，跳过歌词并继续：%s", exc)
        return []


def commit_audio_outputs_overwriting(
    source_parent: Path,
    staging_dir: Path,
    staged_outputs: list[tuple[Path, str, str]],
) -> list[tuple[Path, str]]:
    """提交已完整处理的 M4A；同名目标直接覆盖，失败时恢复被覆盖的旧文件。"""
    destinations: list[Path] = []
    seen: set[Path] = set()
    for staged_path, filename, _track_title in staged_outputs:
        if not staged_path.is_file() or staged_path.is_symlink():
            raise RuntimeError(f"待提交的 M4A 不存在或不是普通文件：{staged_path}")
        destination = source_parent / filename
        normalized = destination.resolve(strict=False)
        if normalized in seen:
            raise RuntimeError(f"多个音频片段映射到同一个输出文件，拒绝提交：{destination}")
        seen.add(normalized)
        destinations.append(destination)

    backup_dir = staging_dir / "overwritten_files"
    backup_dir.mkdir(parents=True, exist_ok=True)
    backups: list[tuple[Path, Path]] = []
    moved_paths: list[Path] = []
    final_outputs: list[tuple[Path, str]] = []

    try:
        # 先备份同名旧文件，确保新文件全部落盘前仍可完整回滚。
        for index, destination in enumerate(destinations, 1):
            if destination.is_symlink():
                raise RuntimeError(f"输出目标是符号链接，拒绝覆盖：{destination}")
            if destination.exists():
                if not destination.is_file():
                    raise RuntimeError(f"输出目标不是普通文件，拒绝覆盖：{destination}")
                backup = backup_dir / f"{index:03d}-{safe_name(destination.name)}"
                os.replace(destination, backup)
                backups.append((backup, destination))

        for (staged_path, _filename, track_title), destination in zip(staged_outputs, destinations):
            os.replace(staged_path, destination)
            moved_paths.append(destination)
            final_outputs.append((destination, track_title))

    except Exception:
        for path in moved_paths:
            path.unlink(missing_ok=True)
        for backup, destination in reversed(backups):
            if backup.exists():
                os.replace(backup, destination)
        raise
    else:
        shutil.rmtree(backup_dir, ignore_errors=True)

    return final_outputs


def create_chapter_audio_files(
    ffmpeg: str,
    ffprobe: str,
    source: Path,
    title: str,
    author: str,
    url: str,
    metadata: dict[str, Any],
    cover_path: Path | None,
    subtitle_path: Path | None,
    staging_dir: Path,
) -> list[tuple[Path, str]]:
    """无章节时直接处理单曲；有章节时拆分曲目；最终输出同名文件允许安全覆盖。"""
    duration = probe_duration(ffprobe, source)
    subtitle_cues = parse_available_lyrics(subtitle_path)
    whole_video_lyrics = lyrics_for_range(subtitle_cues, 0.0, duration) if subtitle_cues else None
    video_id = safe_name(str(metadata.get("id") or source.stem))

    # 无章节视频不进入章节切分 / 临时复制 / 回移流程。
    # 单个且未超容量阈值时，直接对源 M4A 原子写入标签，避免“源文件覆盖自身”的冲突。
    if not has_youtube_chapters(metadata):
        pieces = split_raw_file_by_size(ffmpeg, ffprobe, source, staging_dir, "no_chapters")
        if len(pieces) == 1:
            write_m4a_tags(
                ffmpeg, source, title, author, title, url,
                cover_path=cover_path, lyrics=whole_video_lyrics,
                track_number=1, total_tracks=1,
            )
            logging.info(
                "音频没有 YouTube 章节，已按单曲模式写入标签；封面=%s；歌词=%s。",
                "已嵌入" if cover_path else "无", "已写入" if whole_video_lyrics else "跳过",
            )
            return [(source, title)]

        # 无章节但超过 2 GiB：只按容量拆分，曲目仍归属于同一视频专辑。
        staged_outputs: list[tuple[Path, str, str]] = []
        total_parts = len(pieces)
        for index, part in enumerate(pieces, 1):
            part_title = f"{title}（{index:02d}/{total_parts:02d}）"
            write_m4a_tags(
                ffmpeg, part, part_title, author, title, url,
                cover_path=cover_path, lyrics=whole_video_lyrics,
                track_number=index, total_tracks=total_parts,
            )
            filename = f"{safe_name(title)} [{video_id}] - Part {index:02d}.m4a"
            staged_outputs.append((part, filename, part_title))

        final_outputs = commit_audio_outputs_overwriting(source.parent, staging_dir, staged_outputs)
        source.unlink(missing_ok=True)
        logging.info(
            "音频没有 YouTube 章节，按容量拆分为 %s 个 M4A 曲目；封面=%s；歌词=%s。",
            len(final_outputs), "已嵌入" if cover_path else "无",
            "已写入" if whole_video_lyrics else "跳过",
        )
        return final_outputs

    # 有 YouTube 章节时，继续使用章节时间范围生成多首曲目。
    chapters = build_chapter_ranges(metadata, duration, title)
    chapter_dir = staging_dir / "chapter_audio"
    chapter_dir.mkdir(parents=True, exist_ok=True)
    chapter_pattern = chapter_dir / "chapter_%03d.m4a"
    chapter_times = [start for start, _end, _name in chapters[1:]]

    if len(chapters) == 1:
        raw_chapter = chapter_dir / "chapter_001.m4a"
        shutil.copy2(source, raw_chapter)
        raw_chapters = [raw_chapter]
    else:
        command = [
            ffmpeg, "-hide_banner", "-loglevel", "error", "-y", "-i", str(source),
            "-map", "0:a:0", "-vn", "-c:a", "copy",
            "-f", "segment", "-segment_format", "mp4",
            "-segment_times", ",".join(f"{value:.3f}" for value in chapter_times),
            "-break_non_keyframes", "1", "-reset_timestamps", "1",
            "-segment_start_number", "1", str(chapter_pattern),
        ]
        run_checked(command, f"按 YouTube 章节切分音频 {title}", timeout=7200)
        raw_chapters = sorted(chapter_dir.glob("chapter_*.m4a"))
        if len(raw_chapters) != len(chapters):
            raise RuntimeError(
                f"章节切分数量不匹配：视频章节 {len(chapters)} 段，FFmpeg 输出 {len(raw_chapters)} 段；"
                f"保留原始 M4A：{source}"
            )

    staged_outputs: list[tuple[Path, str, str]] = []
    total_tracks = 0
    split_plan: list[tuple[float, float, str, str | None, list[Path]]] = []
    for index, ((start, end, chapter_title), raw_path) in enumerate(zip(chapters, raw_chapters), 1):
        pieces = split_raw_file_by_size(ffmpeg, ffprobe, raw_path, staging_dir, f"{index:03d}")
        chapter_lyrics = lyrics_for_range(subtitle_cues, start, end) if subtitle_cues else None
        split_plan.append((start, end, chapter_title, chapter_lyrics, pieces))
        total_tracks += len(pieces)

    track_number = 0
    for chapter_index, (_start, _end, chapter_title, chapter_lyrics, pieces) in enumerate(split_plan, 1):
        for part_index, part in enumerate(pieces, 1):
            track_number += 1
            final_title = chapter_title
            if len(pieces) > 1:
                final_title = f"{chapter_title}（{part_index:02d}/{len(pieces):02d}）"

            write_m4a_tags(
                ffmpeg, part, final_title, author, title, url,
                cover_path=cover_path, lyrics=chapter_lyrics,
                track_number=track_number, total_tracks=total_tracks,
            )
            if len(chapters) == 1 and chapter_title == title and len(pieces) == 1:
                filename = f"{safe_name(title)} [{video_id}].m4a"
            else:
                filename = f"{chapter_index:03d} - {safe_name(chapter_title)}"
                if len(pieces) > 1:
                    filename += f" - Part {part_index:02d}"
                filename += ".m4a"
            staged_outputs.append((part, filename, final_title))

    final_outputs = commit_audio_outputs_overwriting(source.parent, staging_dir, staged_outputs)
    # 若单章节输出文件名恰好与源文件相同，提交后的目标就是最终文件，不能再删除它。
    final_paths = {path.resolve(strict=False) for path, _track_title in final_outputs}
    if source.resolve(strict=False) not in final_paths:
        source.unlink(missing_ok=True)

    logging.info(
        "音频已按 %s 个章节范围处理为 %s 个 M4A 曲目；封面=%s；歌词=%s。",
        len(chapters), len(final_outputs), "已嵌入" if cover_path else "无",
        "已写入" if subtitle_cues else "跳过",
    )
    return final_outputs


def download_audio_job(ytdlp: str, ffmpeg: str, ffprobe: str, entry: dict[str, Any],
                       configured_name: str, author: str, video_id: str,
                       video_url: str, state: dict[str, Any],
                       state_key: str | None = None,
                       work_dir_override: Path | None = None) -> None:
    safe_author = safe_name(author, configured_name)
    work_dir = Path(work_dir_override) if work_dir_override is not None else (AUDIO_DOWNLOAD_ROOT / safe_author / video_id)
    # 手动强制任务使用独立目录和独立状态键，绝不覆盖自动任务留下的文件或回执。
    expected_parent = (AUDIO_DOWNLOAD_ROOT / safe_author).resolve()
    work_dir.parent.mkdir(parents=True, exist_ok=True)
    if work_dir.parent.resolve() != expected_parent:
        raise RuntimeError(f"音频任务目录不在预期的作者目录内，拒绝写入：{work_dir}")
    work_dir.mkdir(parents=True, exist_ok=True)
    title = clean_tag(str(entry.get("title") or video_id)) or video_id
    staging_dir = work_dir / ".processing"
    if staging_dir.exists():
        shutil.rmtree(staging_dir)
    staging_dir.mkdir(parents=True)

    # 章节、原声语言和缩略图信息来自视频详情，而频道列表的 flat entry 通常不含这些字段。
    try:
        metadata = fetch_video_metadata(ytdlp, video_url)
        title = clean_tag(str(metadata.get("title") or title)) or title
    except Exception as exc:
        logging.warning("读取视频详细元数据失败，将退回整条音频模式：%s", exc)
        metadata = {"id": video_id, "title": title}

    output_template = str(work_dir / "%(title)s [%(id)s].%(ext)s")
    command = [
        ytdlp, "--no-warnings", "--no-playlist", "--newline",
        "--retries", str(YTDLP_RETRIES), "--fragment-retries", str(FRAGMENT_RETRIES),
        "--format", "bestaudio/best", "--extract-audio", "--audio-format", "m4a",
        "--audio-quality", "0", "--output", output_template, video_url,
    ]
    logging.info("音频模式：%s / %s", author, title)
    result = subprocess.run(command, text=True)
    if result.returncode != 0:
        raise RuntimeError(f"yt-dlp 音频下载失败：{title}（退出码 {result.returncode}）")

    downloaded = sorted(
        p for p in work_dir.glob("*.m4a")
        if p.is_file() and not p.name.startswith(".") and " - Part " not in p.name
    )
    if len(downloaded) != 1:
        raise RuntimeError(f"预期每个 YouTube 视频生成一个源 M4A，实际找到 {len(downloaded)} 个：{work_dir}")
    source = downloaded[0]

    cover_path = download_video_thumbnail(ytdlp, video_url, video_id, staging_dir)
    subtitle_path = download_original_subtitle(ytdlp, video_url, video_id, metadata, staging_dir)

    final_tracks = create_chapter_audio_files(
        ffmpeg, ffprobe, source, title, author, video_url, metadata,        cover_path, subtitle_path, staging_dir,
    )
    # 中间的封面、字幕和临时文件不留在任务目录，以维持安全清理的文件清单校验。
    shutil.rmtree(staging_dir, ignore_errors=True)

    file_records: dict[str, Any] = {}
    for path, file_title in final_tracks:
        stat = path.stat()
        if "\n" in str(path) or "\t" in str(path):
            raise RuntimeError(f"文件路径包含换行符或制表符，无法安全传递给 Apple Music：{path}")
        file_records[str(path.resolve())] = {
            "title": file_title,
            "album": title,
            "size": stat.st_size,
            "mtime_ns": stat.st_mtime_ns,
            "persistent_id": None,
            "cloud_status": "unknown",
        }

    job = {
        "video_id": video_id,
        "channel_alias": configured_name,
        "author": author,
        "title": title,
        "album": title,
        "url": video_url,
        "work_dir": str(work_dir.resolve()),
        "work_dir_name": work_dir.name,
        "state_key": state_key or video_id,
        "manual_override": bool(state_key and state_key != video_id),
        "files": file_records,
        "status": "downloaded",
        "created_at": int(time.time()),
        "local_removed": False,
    }
    state.setdefault("jobs", {})[state_key or video_id] = job
    atomic_save_json(STATE_FILE, state)
    logging.info("M4A 已准备完成：%s；共 %s 个音频曲目；暂存占用 %.2f GB。",
                 title, len(file_records), audio_root_size() / 1_000_000_000)


# --------------------------- Apple Music 集成 -------------------------------

IMPORT_APPLESCRIPT = r'''
on run argv
    set inputFile to POSIX file (item 1 of argv)
    set rawText to read inputFile as «class utf8»
    set oldDelimiters to AppleScript's text item delimiters
    set AppleScript's text item delimiters to linefeed
    set rows to text items of rawText
    set AppleScript's text item delimiters to oldDelimiters
    set outputRows to {}

    tell application "Music"
        activate
        repeat with rowRef in rows
            set rowText to contents of rowRef
            if rowText is not "" then
                set AppleScript's text item delimiters to tab
                set fields to text items of rowText
                set AppleScript's text item delimiters to oldDelimiters
                if (count of fields) is not 6 then error "Invalid YouTube Music import row"

                set onePath to item 1 of fields
                set titleValue to item 2 of fields
                set artistValue to item 3 of fields
                set albumValue to item 4 of fields
                set commentValue to item 5 of fields
                set genreValue to item 6 of fields
                set thisAlias to (POSIX file onePath) as alias

                set existingTracks to (every file track of library playlist 1 whose location is thisAlias)
                if (count of existingTracks) > 1 then error "Multiple Music tracks reference: " & onePath
                set newlyAdded to false

                if (count of existingTracks) is 1 then
                    set thisTrack to item 1 of existingTracks
                else
                    set addedTracks to add thisAlias to library playlist 1
                    set newlyAdded to true
                    if (count of addedTracks) is not 1 then error "Music did not add exactly one track at: " & onePath
                    set addedTrack to item 1 of addedTracks
                    set dbid to database ID of addedTrack
                    set trackReady to false
                    repeat with attempt from 1 to 12
                        delay 0.5
                        set readyTracks to (every file track of library playlist 1 whose database ID is dbid)
                        if (count of readyTracks) is 1 then
                            set thisTrack to item 1 of readyTracks
                            set trackReady to true
                            exit repeat
                        end if
                    end repeat
                    if trackReady is false then error "Music track did not become ready after import: " & onePath
                end if

                -- Apple Music may expose a newly-added long M4A before it has finished
                -- indexing it. Its transient -50 parameter error is commonly avoided by
                -- waiting and retrying the individual property write.
                if newlyAdded then delay 3
                try
                    refresh thisTrack
                end try
                delay 0.5

                set metadataErrors to {}

                set nameDone to false
                repeat with attempt from 1 to 15
                    try
                        if (name of thisTrack as text) is not titleValue then set name of thisTrack to titleValue
                        if (name of thisTrack as text) is titleValue then
                            set nameDone to true
                            exit repeat
                        end if
                        delay 0.5
                    on error errMsg number errNum
                        if errNum is -50 then
                            delay 1
                        else
                            set end of metadataErrors to "name (-" & (errNum as text) & "): " & errMsg
                            exit repeat
                        end if
                    end try
                end repeat
                if nameDone is false then set end of metadataErrors to "name: after 15 retries, value was not confirmed"
                set artistDone to false
                repeat with attempt from 1 to 15
                    try
                        if (artist of thisTrack as text) is not artistValue then set artist of thisTrack to artistValue
                        if (artist of thisTrack as text) is artistValue then
                            set artistDone to true
                            exit repeat
                        end if
                        delay 0.5
                    on error errMsg number errNum
                        if errNum is -50 then
                            delay 1
                        else
                            set end of metadataErrors to "artist (-" & (errNum as text) & "): " & errMsg
                            exit repeat
                        end if
                    end try
                end repeat
                if artistDone is false then set end of metadataErrors to "artist: after 15 retries, value was not confirmed"
                set albumartistDone to false
                repeat with attempt from 1 to 15
                    try
                        if (album artist of thisTrack as text) is not artistValue then set album artist of thisTrack to artistValue
                        if (album artist of thisTrack as text) is artistValue then
                            set albumartistDone to true
                            exit repeat
                        end if
                        delay 0.5
                    on error errMsg number errNum
                        if errNum is -50 then
                            delay 1
                        else
                            set end of metadataErrors to "album artist (-" & (errNum as text) & "): " & errMsg
                            exit repeat
                        end if
                    end try
                end repeat
                if albumartistDone is false then set end of metadataErrors to "album artist: after 15 retries, value was not confirmed"
                set albumDone to false
                repeat with attempt from 1 to 15
                    try
                        if (album of thisTrack as text) is not albumValue then set album of thisTrack to albumValue
                        if (album of thisTrack as text) is albumValue then
                            set albumDone to true
                            exit repeat
                        end if
                        delay 0.5
                    on error errMsg number errNum
                        if errNum is -50 then
                            delay 1
                        else
                            set end of metadataErrors to "album (-" & (errNum as text) & "): " & errMsg
                            exit repeat
                        end if
                    end try
                end repeat
                if albumDone is false then set end of metadataErrors to "album: after 15 retries, value was not confirmed"
                set commentDone to false
                repeat with attempt from 1 to 15
                    try
                        if (comment of thisTrack as text) is not commentValue then set comment of thisTrack to commentValue
                        if (comment of thisTrack as text) is commentValue then
                            set commentDone to true
                            exit repeat
                        end if
                        delay 0.5
                    on error errMsg number errNum
                        if errNum is -50 then
                            delay 1
                        else
                            set end of metadataErrors to "comment (-" & (errNum as text) & "): " & errMsg
                            exit repeat
                        end if
                    end try
                end repeat
                if commentDone is false then set end of metadataErrors to "comment: after 15 retries, value was not confirmed"
                set genreDone to false
                repeat with attempt from 1 to 15
                    try
                        if (genre of thisTrack as text) is not genreValue then set genre of thisTrack to genreValue
                        if (genre of thisTrack as text) is genreValue then
                            set genreDone to true
                            exit repeat
                        end if
                        delay 0.5
                    on error errMsg number errNum
                        if errNum is -50 then
                            delay 1
                        else
                            set end of metadataErrors to "genre (-" & (errNum as text) & "): " & errMsg
                            exit repeat
                        end if
                    end try
                end repeat
                if genreDone is false then set end of metadataErrors to "genre: after 15 retries, value was not confirmed"

                set metadataResult to "ok"
                if (count of metadataErrors) > 0 then
                    set AppleScript's text item delimiters to "; "
                    set metadataResult to "metadata-error[" & (metadataErrors as text) & "]"
                    set AppleScript's text item delimiters to oldDelimiters
                end if

                set pidValue to persistent ID of thisTrack as text
                set statusValue to "unknown"
                try
                    set statusValue to cloud status of thisTrack as text
                end try
                set actualLocation to "unverified"
                try
                    set actualLocation to POSIX path of (location of thisTrack)
                end try
                set end of outputRows to onePath & (ASCII character 9) & pidValue & (ASCII character 9) & statusValue & (ASCII character 9) & actualLocation & (ASCII character 9) & metadataResult
            end if
        end repeat
    end tell

    set AppleScript's text item delimiters to linefeed
    set outputText to outputRows as text
    set AppleScript's text item delimiters to oldDelimiters
    return outputText
end run'''


STATUS_APPLESCRIPT = r'''on run argv
    set inputFile to POSIX file (item 1 of argv)
    set rawText to read inputFile as «class utf8»
    set oldDelimiters to AppleScript's text item delimiters
    set AppleScript's text item delimiters to linefeed
    set idRows to text items of rawText
    set AppleScript's text item delimiters to oldDelimiters
    set outputRows to {}
    tell application "Music"
        repeat with idRef in idRows
            set pidValue to contents of idRef
            if pidValue is not "" then
                -- Search all track subclasses, not only file tracks.
                -- Cloud-only/shared tracks may no longer be represented as file tracks.
                set matches to (every track of library playlist 1 whose persistent ID is pidValue)
                set matchCount to count of matches
                set statusValue to "unknown"
                set actualLocation to "unverified"

                if matchCount is 0 then
                    -- Return a per-ID result instead of aborting the entire batch.
                    set statusValue to "track-not-found"
                else if matchCount is not 1 then
                    set statusValue to "ambiguous-track"
                else
                    set thisTrack to item 1 of matches
                    try
                        set statusValue to cloud status of thisTrack as text
                    on error errMsg
                        set statusValue to "read-error:" & errMsg
                    end try
                    -- Cloud/shared tracks may not expose a local file location.
                    try
                        set actualLocation to POSIX path of (location of thisTrack)
                    on error
                        set actualLocation to "unverified"
                    end try
                end if

                set end of outputRows to pidValue & (ASCII character 9) & statusValue & (ASCII character 9) & actualLocation
            end if
        end repeat
    end tell
    set AppleScript's text item delimiters to linefeed
    set outputText to outputRows as text
    set AppleScript's text item delimiters to oldDelimiters
    return outputText
end run'''


def run_osascript(script: str, rows: list[str], label: str, timeout: int = 1800) -> str:
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    stamp = f"{os.getpid()}-{time.time_ns()}"
    script_path = STATE_DIR / f".music-{stamp}.applescript"
    input_path = STATE_DIR / f".music-{stamp}.txt"
    script_path.write_text(script, encoding="utf-8")
    input_path.write_text("\n".join(rows) + ("\n" if rows else ""), encoding="utf-8")
    script_path.chmod(0o600)
    input_path.chmod(0o600)
    try:
        result = subprocess.run(
            ["/usr/bin/osascript", str(script_path), str(input_path)],
            text=True, capture_output=True, timeout=timeout,
        )
        if result.returncode != 0:
            raise RuntimeError(f"{label}失败（退出码 {result.returncode}）：{(result.stdout + chr(10) + result.stderr)[-5000:]}")
        return result.stdout.strip()
    finally:
        script_path.unlink(missing_ok=True)
        input_path.unlink(missing_ok=True)


def import_pending_files(state: dict[str, Any], pending: list[tuple[str, dict[str, Any], str, dict[str, Any]]]) -> None:
    """导入 Music 并保存每首曲目的 persistent ID；回执警告不能中断云端上传监控。

    Music 可能按偏好设置把源 M4A 复制到自己的 Media 文件夹，因此
    Music 返回的 location 不一定等于脚本暂存目录中的源文件路径。
    只要本次导入返回了唯一 persistent ID，就继续按该 ID 查询云端状态。
    """
    rows: list[str] = []
    lookup: dict[str, tuple[str, str, dict[str, Any]]] = {}
    for job_key, job, path_text, record in pending:
        path = Path(path_text)
        if not path.is_file() or path.is_symlink():
            raise RuntimeError(f"待导入音频缺失或为符号链接，保留任务状态：{path}")
        album_value = record.get("album") or job.get("album") or job["author"]
        values = [path_text, clean_tag(record["title"]), clean_tag(job["author"]),
                  clean_tag(album_value), clean_tag(job["url"]), clean_tag(AUDIO_GENRE)]
        if any("\n" in x or "\r" in x or "\t" in x for x in values):
            raise RuntimeError(f"Apple Music 导入字段含换行符或制表符：{path}")
        rows.append("\t".join(values))
        lookup[path_text] = (job_key, path_text, record)

    if not rows:
        return
    logging.info("准备导入 Apple Music：%s 个 M4A 文件。", len(rows))
    output = run_osascript(IMPORT_APPLESCRIPT, rows, "Apple Music 导入", timeout=3600)
    parsed: dict[str, tuple[str, str, str, str]] = {}
    for line in output.replace("\r", "\n").splitlines():
        if not line.strip():
            continue
        parts = line.split("\t")
        if len(parts) != 5:
            raise RuntimeError(f"Apple Music 导入回执格式异常：{line!r}")
        parsed[parts[0]] = (parts[1], parts[2].strip().casefold(), parts[3], parts[4])
    if set(parsed) != set(lookup):
        raise RuntimeError("Apple Music 未为本批每个 M4A 返回唯一 persistent ID；保留所有源文件。")

    warnings: list[str] = []
    for path_text, (job_key, _key, record) in lookup.items():
        pid, status, actual_location, metadata_result = parsed[path_text]
        if not pid.strip():
            raise RuntimeError(f"Apple Music 没有返回有效 persistent ID：{Path(path_text).name}；保留源文件。")

        actual_location = actual_location.strip() or "unverified"
        record["persistent_id"] = pid
        record["cloud_status"] = status
        record["music_location"] = actual_location
        record["location_verified"] = (actual_location == path_text)
        record["music_copied_to_library"] = (
            actual_location not in {path_text, "unverified"}
        )
        record["metadata_result"] = metadata_result

        if metadata_result != "ok":
            record["metadata_warning"] = metadata_result
            warnings.append(f"{Path(path_text).name}: {metadata_result}")
        if actual_location == "unverified":
            logging.info("Apple Music 暂未返回曲目本地位置；将继续按 persistent ID 监控云端状态：%s", Path(path_text).name)
        elif actual_location != path_text:
            logging.info(
                "Apple Music 将音频存入媒体资料库的其他位置；源文件仍由脚本保留，等待云端确认后再清理：%s -> %s",
                Path(path_text).name, actual_location,
            )
        state["jobs"][job_key]["status"] = "imported"

    atomic_save_json(STATE_FILE, state)
    if warnings:
        logging.warning(
            "Apple Music 返回了 %s 项元数据写入警告；不阻断云端上传监控。"
            "M4A 本身已在导入前写入标签，详情：%s",
            len(warnings), warnings[:20],
        )


def query_cloud_statuses(pids: list[str]) -> dict[str, tuple[str, str]]:
    results: dict[str, tuple[str, str]] = {}
    for offset in range(0, len(pids), 200):
        chunk = pids[offset:offset + 200]
        output = run_osascript(STATUS_APPLESCRIPT, chunk, "读取 Apple Music 云端状态", timeout=1800)
        for line in output.replace("\r", "\n").splitlines():
            if not line.strip():
                continue
            parts = line.split("\t", 2)
            if len(parts) != 3:
                raise RuntimeError(f"Apple Music 云端状态回执格式异常：{line!r}")
            results[parts[0]] = (parts[1].strip().casefold(), parts[2])
    if set(results) != set(pids):
        raise RuntimeError("Apple Music 云端状态查询不完整；本次不会删除任何音频文件夹。")
    return results


def safe_delete_audio_folder(job: dict[str, Any]) -> None:
    root = AUDIO_DOWNLOAD_ROOT.resolve(strict=True)
    candidate = Path(job["work_dir"])
    if candidate.is_symlink():
        raise RuntimeError(f"音频作品目录是符号链接，拒绝删除：{candidate}")
    if not candidate.exists():
        if all(not Path(p).exists() for p in job.get("files", {})):
            logging.info("音频作品目录此前已删除，按幂等恢复处理：%s", candidate)
            return
        raise RuntimeError(f"音频作品目录不存在，但登记文件仍存在：{candidate}")
    folder = candidate.resolve(strict=True)
    try:
        relative = folder.relative_to(root)
    except ValueError as exc:
        raise RuntimeError(f"待删除路径不在音频根目录内，拒绝删除：{folder}") from exc
    expected_folder_name = str(job.get("work_dir_name") or job["video_id"])
    expected_author_dir = (root / safe_name(str(job.get("author") or "Unknown"))).resolve()
    if len(relative.parts) != 2 or relative.parts[-1] != expected_folder_name:
        raise RuntimeError(f"音频作品目录层级或登记目录名不符合预期：{folder}")
    if folder.parent != expected_author_dir:
        raise RuntimeError(f"音频作品目录不在登记的作者目录内：{folder}")
    if not folder.is_dir() or folder.parent == root:
        raise RuntimeError(f"目标不是预期的作者/视频二级目录：{folder}")

    for item in folder.rglob("*"):
        if item.is_symlink():
            raise RuntimeError(f"音频作品目录包含符号链接，拒绝递归删除：{item}")

    expected = {Path(p).resolve(strict=True) for p in job.get("files", {}) if Path(p).exists()}
    actual = {p.resolve(strict=True) for p in folder.rglob("*") if p.is_file()}
    if actual != expected:
        extra = sorted(str(x) for x in actual - expected)
        missing = sorted(str(x) for x in expected - actual)
        raise RuntimeError(f"文件夹内容与 Apple Music 导入清单不一致，拒绝删除。额外={extra[:10]}；缺失={missing[:10]}")

    for path_text, record in job.get("files", {}).items():
        path = Path(path_text)
        if not path.exists():
            continue
        stat = path.stat()
        if stat.st_size != int(record["size"]) or stat.st_mtime_ns != int(record["mtime_ns"]):
            raise RuntimeError(f"音频文件在导入后发生变化，拒绝删除：{path}")
        if path.suffix.casefold() != ".m4a":
            raise RuntimeError(f"待删除文件不是 M4A，拒绝删除：{path}")

    shutil.rmtree(folder)
    if folder.exists():
        raise RuntimeError(f"音频作品文件夹删除后仍然存在：{folder}")
    logging.info("已直接删除音频作品文件夹（未调用 Apple Music 的‘移除下载’）：%s", folder)


def process_pending_audio_jobs(state: dict[str, Any], only_keys: set[str] | None = None) -> None:
    """导入 Apple Music 后持续轮询云端状态；全部 Uploaded/Matched 后才清理源目录。

    对手动任务和自动任务使用相同的安全规则。Music 可以把导入文件复制到
    自己的 Media 文件夹，所以不再要求 Music 的 location 必须等于源 M4A 路径。
    云端状态通过本次导入返回的 persistent ID 唯一对应；只有明确 Uploaded/Matched
    且最终复核再次成功，才允许删除脚本管理的作品目录。
    """
    jobs = state.get("jobs", {})
    active = [
        (job_key, job)
        for job_key, job in jobs.items()
        if isinstance(job, dict)
        and job.get("status") not in {"cleaned", "superseded_manual"}
        and job.get("files")
        and (only_keys is None or job_key in only_keys)
    ]
    if not active:
        return

    missing_imports: list[tuple[str, dict[str, Any], str, dict[str, Any]]] = []

    # 第一步：没有 PID 的本地 M4A 才需要首次导入；已有 PID 必须沿用，不制造重复曲目。
    for job_key, job in active:
        for path_text, record in job["files"].items():
            path = Path(path_text)
            if path.is_symlink():
                raise RuntimeError(f"任务清单中的音频是符号链接，拒绝处理：{path}")
            if path.exists() and not path.is_file():
                raise RuntimeError(f"任务清单中的音频路径不是普通文件：{path}")

            pid = clean_tag(str(record.get("persistent_id") or ""))
            if pid:
                continue
            if path.is_file():
                missing_imports.append((job_key, job, path_text, record))
            else:
                raise RuntimeError(
                    "本地 M4A 已不存在，而且状态文件没有可查询的 Apple Music persistent ID；"
                    f"无法证明云端是否上传成功，因此不会自动标记完成：{path}"
                )

    if missing_imports:
        import_pending_files(state, missing_imports)

    all_pids: list[str] = []
    missing_pid_records: list[str] = []
    for _job_key, job in active:
        for path_text, record in job["files"].items():
            pid = clean_tag(str(record.get("persistent_id") or ""))
            if pid:
                all_pids.append(pid)
            else:
                missing_pid_records.append(path_text)
    if missing_pid_records:
        raise RuntimeError(
            "以下曲目没有 Apple Music persistent ID，无法进行云端状态核实；保留本地文件："
            + repr(missing_pid_records[:20])
        )
    if not all_pids:
        raise RuntimeError("存在待处理音频，但没有可查询的 Apple Music persistent ID。")

    successful = {str(x).casefold() for x in UPLOAD_SUCCESS_STATUSES}
    failures_set = {str(x).casefold() for x in UPLOAD_FAILURE_STATUSES}
    total_tracks = len(set(all_pids))
    job_label = "手动任务" if only_keys is not None and any("__manual__" in x for x in only_keys) else "音频任务"
    logging.info(
        "%s已导入 Apple Music；开始持续监控云端上传状态：%s 首曲目，检查间隔 %s 秒；"
        "不会因等待时间过长而提前结束，只有全部 Uploaded/Matched 并通过最终复核后才删除本地文件。",
        job_label, total_tracks, UPLOAD_POLL_SECONDS,
    )

    # 第二步：循环查询。Music 暂时不可读取时按成功案例继续重试；
    # 未达到 Uploaded/Matched 的曲目始终保留本地源文件并继续等待。
    while True:
        try:
            statuses = query_cloud_statuses(sorted(set(all_pids)))
        except Exception as exc:
            atomic_save_json(STATE_FILE, state)
            logging.warning(
                "Apple Music 云端状态暂时不可读取；本地文件全部保留，%s 秒后继续查询：%s",
                UPLOAD_POLL_SECONDS, exc,
            )
            time.sleep(UPLOAD_POLL_SECONDS)
            continue
        pending: list[tuple[str, str]] = []
        failures: list[tuple[str, str]] = []
        completed = 0

        for job_key, job in active:
            for path_text, record in job["files"].items():
                path = Path(path_text)
                pid = str(record["persistent_id"])
                status, actual_location = statuses[pid]
                status = status.strip().casefold()
                actual_location = actual_location.strip() or "unverified"
                local_exists = path.is_file()

                record["cloud_status"] = status
                record["last_cloud_check_at"] = int(time.time())
                record["music_location"] = actual_location
                record["location_verified"] = (actual_location == path_text)
                record["music_copied_to_library"] = (
                    actual_location not in {path_text, "unverified"}
                )

                if status in successful:
                    completed += 1
                    record["cloud_confirmed_at"] = int(time.time())
                    continue

                if status in {"track-not-found", "ambiguous-track"}:
                    failures.append((
                        path.name,
                        f"Music 图书馆无法唯一定位 persistent ID {pid}（{status}）；请确认曲目仍在当前图书馆中",
                    ))
                    continue
                if status in failures_set or status.startswith("read-error:"):
                    failures.append((path.name, status))
                    continue

                if not local_exists:
                    failures.append((
                        path.name,
                        f"云端状态尚未达到 Uploaded/Matched（当前 {status}），但本地源文件已不存在",
                    ))
                else:
                    pending.append((path.name, status))

        atomic_save_json(STATE_FILE, state)

        if failures:
            raise RuntimeError(
                "Apple Music 云端状态核实发现失败或无法安全恢复的曲目；未删除任何待处理作品文件夹："
                + repr(failures[:20])
            )

        if pending:
            logging.info(
                "%s云端上传进度：%s/%s 首已 Uploaded/Matched；仍有 %s 首等待云端完成，"
                "%s 秒后继续检查：%s",
                job_label, completed, total_tracks, len(pending),
                UPLOAD_POLL_SECONDS, pending[:10],
            )
            time.sleep(UPLOAD_POLL_SECONDS)
            continue

        break

    # 第三步：删除前再次查询每个任务的全部曲目，必须全部仍为 Uploaded/Matched。
    for job_key, job in active:
        pids = [str(record["persistent_id"]) for record in job["files"].values()]
        while True:
            try:
                final_statuses = query_cloud_statuses(pids)
                break
            except Exception as exc:
                atomic_save_json(STATE_FILE, state)
                logging.warning(
                    "%s 删除前的 Apple Music 最终复核暂时不可用；不会删除本地文件，%s 秒后重试：%s",
                    job_label, UPLOAD_POLL_SECONDS, exc,
                )
                time.sleep(UPLOAD_POLL_SECONDS)
        unsafe: dict[str, tuple[str, str]] = {}

        for path_text, record in job["files"].items():
            path = Path(path_text)
            pid = str(record["persistent_id"])
            status, actual_location = final_statuses[pid]
            status = status.strip().casefold()
            actual_location = actual_location.strip() or "unverified"

            if status not in successful:
                unsafe[path.name] = (status, actual_location)
                continue
            if path.is_symlink():
                unsafe[path.name] = (status, "source-is-symlink")
            elif path.exists() and not path.is_file():
                unsafe[path.name] = (status, "source-path-is-not-a-file")

        if unsafe:
            raise RuntimeError(
                f"{job_key} 删除前云端复核未通过，保留整个文件夹：{unsafe}"
            )

        # safe_delete_audio_folder 会核对作者目录层级、文件清单、大小和修改时间。
        # Music 自己的 Media 文件夹不在此目录内，不会被本步骤删除。
        safe_delete_audio_folder(job)
        job["local_removed"] = True
        job["status"] = "cleaned"
        job["cleaned_at"] = int(time.time())
        job["cloud_confirmed"] = True
        for record in job["files"].values():
            record["local_removed"] = True
            record["cloud_confirmed"] = True
        atomic_save_json(STATE_FILE, state)
        logging.info(
            "%s：全部 %s 首曲目均已通过 Uploaded/Matched 最终复核；已安全删除本地暂存文件夹：%s",
            job_label, len(job["files"]), job.get("work_dir"),
        )

# ------------------------------- 视频下载 -----------------------------------

def download_video(ytdlp: str, author: str, video_id: str, video_url: str,
                   output_dir: Path | None = None) -> bool:
    if not ensure_video_root():
        return False
    author_dir = Path(output_dir) if output_dir is not None else (VIDEO_DOWNLOAD_ROOT / safe_name(author))
    author_dir.mkdir(parents=True, exist_ok=True)
    output_template = str(author_dir / "%(upload_date>%Y-%m-%d)s %(title)s [%(id)s].%(ext)s")
    command = [
        ytdlp, "--no-warnings", "--no-playlist", "--newline",
        "--retries", str(YTDLP_RETRIES), "--fragment-retries", str(FRAGMENT_RETRIES),
        "--format", "bv*+ba/b", "--no-overwrites", "--no-mtime",
        "--output", output_template, video_url,
    ]
    logging.info("视频模式：%s / %s", author, video_id)
    result = subprocess.run(command, text=True)
    if result.returncode != 0:
        raise RuntimeError(f"yt-dlp 视频下载失败：{video_id}（退出码 {result.returncode}）")
    return True

# ---------------------------- 终端手动链接入口 -------------------------------

def interactive_mode() -> bool:
    """显式参数优先；否则检查是否有可用的控制终端 /dev/tty。

    本脚本的 Python 源码通过 heredoc 从 stdin 传入，因此 sys.stdin 不是键盘输入。
    交互输入必须使用 /dev/tty。
    """
    arguments = set(sys.argv[1:])
    if "--non-interactive" in arguments:
        return False
    if "--interactive" in arguments:
        return True
    if not sys.stdout.isatty():
        return False
    try:
        fd = os.open("/dev/tty", os.O_RDWR | getattr(os, "O_NOCTTY", 0))
        os.close(fd)
        return True
    except OSError:
        return False


def is_youtube_url(value: str) -> bool:
    try:
        parsed = urlparse(value.strip())
        host = (parsed.hostname or "").casefold()
    except Exception:
        return False
    return (
        host in {"youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com", "youtu.be", "www.youtu.be"}
        or host.endswith(".youtube.com")
    ) and parsed.scheme in {"http", "https"}


def resolve_manual_video(ytdlp: str, url: str) -> tuple[str, str, dict[str, Any]]:
    if not is_youtube_url(url):
        raise RuntimeError("只接受 youtube.com 或 youtu.be 的链接。")
    id_result = run_checked(
        [ytdlp, "--no-warnings", "--no-playlist", "--get-id", url],
        f"解析手动 YouTube 链接 {url}", timeout=900,
    )
    ids = [line.strip() for line in id_result.stdout.splitlines() if line.strip()]
    if len(ids) != 1:
        raise RuntimeError(f"链接没有解析成唯一视频 ID：{url}")
    video_id = ids[0]
    canonical_url = f"https://www.youtube.com/watch?v={video_id}"
    metadata = fetch_video_metadata(ytdlp, canonical_url)
    return video_id, canonical_url, metadata


def process_manual_video_link(
    ytdlp: str,
    ffmpeg: str,
    ffprobe: str,
    url: str,
    state: dict[str, Any],
) -> None:
    """手动链接是明确的强制指令：不按 archive / state 去重，始终创建独立任务。"""
    video_id, video_url, metadata = resolve_manual_video(ytdlp, url)

    author = channel_author(metadata, str(metadata.get("uploader") or "YouTube"))
    matched_channel = next(
        ((name, channel_url) for name, channel_url in CHANNELS
         if normalize_name(name) == normalize_name(author)),
        None,
    )
    configured_name = matched_channel[0] if matched_channel else author
    title = clean_tag(str(metadata.get("title") or video_id)) or video_id
    manual_stamp = f"{int(time.time())}-{time.time_ns() % 1_000_000_000:09d}"
    manual_state_key = f"{video_id}__manual__{manual_stamp}"
    logging.info(
        "手动强制处理：%s / %s；本次将忽略该视频的 archive、历史任务状态及去重记录。",
        author, title,
    )

    if is_audio_route(author, configured_name):
        current_bytes = audio_root_size()
        capacity = int(AUDIO_CAPACITY_LIMIT_GB * 1_000_000_000)
        estimated_bytes = estimate_audio_size(metadata)
        if current_bytes >= capacity or (
            estimated_bytes is not None and current_bytes + estimated_bytes > capacity
        ):
            raise RuntimeError(
                f"音频暂存容量不足，当前 {current_bytes / 1_000_000_000:.2f}/{AUDIO_CAPACITY_LIMIT_GB:.2f} GB；"
                f"未下载：{title}。手动模式忽略任务去重，但仍遵守磁盘容量保护。"
            )

        safe_author = safe_name(author, configured_name)
        manual_folder_name = f"{video_id}__manual__{manual_stamp}"
        manual_work_dir = AUDIO_DOWNLOAD_ROOT / safe_author / manual_folder_name
        if manual_work_dir.exists():
            raise RuntimeError(f"手动任务独立目录意外已存在，拒绝覆盖：{manual_work_dir}")

        entry = {"id": video_id, "title": title, "duration": metadata.get("duration")}
        download_audio_job(
            ytdlp, ffmpeg, ffprobe, entry, configured_name, author,
            video_id, video_url, state,
            state_key=manual_state_key,
            work_dir_override=manual_work_dir,
        )
        # 文件和新任务记录已成功生成，立即登记 archive，避免云端等待期间自动扫描重复下载。
        if matched_channel:
            archive, _marker = channel_archive_paths(matched_channel[0])
            append_archive(archive, video_id)

        # 新下载成功后才将旧同视频任务归档为 superseded_manual，避免容量不足或下载失败时
        # 误改变原任务状态。旧记录和旧文件都保留，不会被本次强制任务覆盖。
        superseded_count = 0
        for old_key, old_job in state.setdefault("jobs", {}).items():
            if old_key == manual_state_key or not isinstance(old_job, dict):
                continue
            if str(old_job.get("video_id") or old_key) != video_id:
                continue
            if old_job.get("status") in {"cleaned", "superseded_manual"}:
                continue
            old_job["status"] = "superseded_manual"
            old_job["superseded_at"] = int(time.time())
            old_job["superseded_reason"] = "用户手动提交同一 YouTube 链接，按要求强制重新处理"
            superseded_count += 1
        if superseded_count:
            logging.warning(
                "已将该视频的 %s 条旧任务记录标记为 superseded_manual；旧记录保留，不再参与自动云端处理。",
                superseded_count,
            )
            atomic_save_json(STATE_FILE, state)

        # 仅处理刚刚创建的手动任务，不让其他视频的旧状态干扰用户明确提交的链接。
        # 这里会导入 Music、持续轮询 Uploaded/Matched，并在最终复核后清理该手动任务目录。
        manual_job = state.get("jobs", {}).get(manual_state_key)
        if not isinstance(manual_job, dict) or not manual_job.get("files"):
            raise RuntimeError(f"手动音频任务没有生成可监控的 M4A 清单：{manual_state_key}")
        logging.info(
            "手动音频处理完成：%s 首 M4A；现在开始 Apple Music 导入、云端上传监控及确认后清理。",
            len(manual_job["files"]),
        )
        process_pending_audio_jobs(state, only_keys={manual_state_key})
        logging.info("手动音频任务全部达到 Uploaded/Matched，且本地暂存文件夹已完成安全清理：%s", title)
    else:
        # 视频模式同样用独立目录，避免 yt-dlp 因已有文件而跳过下载。
        manual_video_dir = VIDEO_DOWNLOAD_ROOT / safe_name(author) / f"{video_id}__manual__{manual_stamp}"
        if manual_video_dir.exists():
            raise RuntimeError(f"手动视频独立目录意外已存在，拒绝覆盖：{manual_video_dir}")
        if download_video(ytdlp, author, video_id, video_url, output_dir=manual_video_dir):
            if matched_channel:
                archive, _marker = channel_archive_paths(matched_channel[0])
                append_archive(archive, video_id)


def prompt_for_manual_links(
    ytdlp: str,
    ffmpeg: str,
    ffprobe: str,
    state: dict[str, Any],
) -> None:
    if not interactive_mode():
        logging.info("非交互式运行：跳过手动链接询问。")
        return

    try:
        # stdin 已被 Python heredoc 占用；/dev/tty 必须分开以只读和只写方式打开。
        # Python 的 r+ 文本流会在不可 seek 的终端设备上触发 UnsupportedOperation。
        with open("/dev/tty", "r", encoding="utf-8", buffering=1) as terminal_in, \
             open("/dev/tty", "w", encoding="utf-8", buffering=1) as terminal_out:
            terminal_out.write("\n自动频道任务已结束。\n")
            terminal_out.write("还有需要手动下载的 YouTube 链接吗？[y/N]：")
            terminal_out.flush()
            answer = terminal_in.readline().strip().casefold()
            if not answer:
                terminal_out.write("未收到输入，跳过手动下载。\n")
                terminal_out.flush()
                return
            if answer not in {"y", "yes", "是", "有"}:
                terminal_out.write("跳过手动下载。\n")
                terminal_out.flush()
                return

            terminal_out.write("请逐行粘贴 YouTube 视频链接；全部输入完成后，单独按一次回车结束。\n")
            terminal_out.flush()
            urls: list[str] = []
            while True:
                line = terminal_in.readline()
                if line == "":
                    break
                line = line.strip()
                if not line:
                    break
                # 支持逐行粘贴，也支持一行内包含多个链接。
                for token in line.split():
                    cleaned = token.strip("()[]{}<>\"'，,。；;")
                    if cleaned.startswith(("https://", "http://")):
                        urls.append(cleaned)

            if not urls:
                terminal_out.write("没有输入有效链接，结束。\n")
                terminal_out.flush()
                return

            terminal_out.write(f"已收到 {len(urls)} 个链接，开始处理。\n")
            terminal_out.flush()

        for index, url in enumerate(urls, 1):
            try:
                process_manual_video_link(ytdlp, ffmpeg, ffprobe, url, state)
            except Exception as exc:
                logging.exception(
                    "手动链接处理失败（%s/%s）：%s；错误：%s",
                    index, len(urls), url, exc,
                )
                print(f"处理失败，已保留已有文件：{url}（{exc}）")

        try:
            with open("/dev/tty", "w", encoding="utf-8", buffering=1) as terminal:
                terminal.write("手动链接处理结束。\n")
        except OSError:
            pass
    except OSError as exc:
        logging.error("无法打开当前终端 /dev/tty，跳过手动链接询问：%s", exc)


# -------------------------------- 主流程 ------------------------------------

def main() -> int:
    setup_logging()
    lock_handle = acquire_lock()
    if lock_handle is None:
        return 0

    exit_code = 0
    ytdlp: str | None = None
    ffmpeg: str | None = None
    ffprobe: str | None = None
    state: dict[str, Any] | None = None
    logging.info("========== YouTube 自动下载开始 ==========")

    try:
        if not CHANNELS:
            raise RuntimeError(
                "尚未配置 YouTube 频道。请复制 config.example.py 为 config.py，"
                "并填写自己的频道 URL；公开版本不会内置个人订阅清单。"
            )
        for channel in CHANNELS:
            if (
                not isinstance(channel, (tuple, list))
                or len(channel) != 2
                or not str(channel[0]).strip()
                or not str(channel[1]).startswith(("https://www.youtube.com/", "https://youtube.com/"))
            ):
                raise RuntimeError(f"CHANNELS 配置项格式无效：{channel!r}")
        ytdlp = find_tool("yt-dlp")
        ffmpeg = find_tool("ffmpeg")
        ffprobe = find_tool("ffprobe")
        AUDIO_DOWNLOAD_ROOT.mkdir(parents=True, exist_ok=True)
        state = load_state()

        # 先尝试恢复上次未完成的 Apple Music 音频任务。
        # 某条历史音频若在 Music 中无法定位，不应阻止独立的视频频道扫描 / 本地视频下载；
        # 处理失败时保留音频文件和状态记录，继续执行其他频道任务。
        try:
            process_pending_audio_jobs(state)
        except Exception as exc:
            logging.warning(
                "存在尚未完成云端核实的 Apple Music 音频任务；相关本地文件全部保留，"
                "本次继续频道扫描和视频下载。原因：%s", exc,
            )

        for configured_name, channel_url in CHANNELS:
            archive, marker = channel_archive_paths(configured_name)
            if initialize_channel(ytdlp, configured_name, channel_url, archive, marker):
                continue

            entries = fetch_channel_entries(ytdlp, channel_url, RECENT_SCAN_COUNT)
            archived = read_archive(archive)
            jobs = state.get("jobs", {})
            fresh = [entry for entry in entries
                     if str(entry.get("id")) not in archived
                     and str(entry.get("id")) not in jobs]
            if not fresh:
                logging.info("频道没有新视频：%s", configured_name)
                continue

            # 频道列表一般按新到旧排列；反转后按发布时间从旧到新处理。
            for entry in reversed(fresh):
                video_id = str(entry["id"])
                author = channel_author(entry, configured_name)
                video_url = f"https://www.youtube.com/watch?v={video_id}"

                if is_audio_route(author, configured_name):
                    current_bytes = audio_root_size()
                    capacity = int(AUDIO_CAPACITY_LIMIT_GB * 1_000_000_000)
                    estimated_bytes = estimate_audio_size(entry)
                    if current_bytes >= capacity or (estimated_bytes is not None and current_bytes + estimated_bytes > capacity):
                        estimated_text = (
                            f"；本视频音频估算 {estimated_bytes / 1_000_000_000:.2f} GB"
                            if estimated_bytes is not None else "；本视频时长不可用，无法估算大小"
                        )
                        logging.warning(
                            "音频暂存容量不足：当前 %.2f/%.2f GB%s；暂停新增音频下载，等待释放空间。",
                            current_bytes / 1_000_000_000, AUDIO_CAPACITY_LIMIT_GB, estimated_text,
                        )
                        break
                    download_audio_job(ytdlp, ffmpeg, ffprobe, entry, configured_name,
                                       author, video_id, video_url, state)
                    append_archive(archive, video_id)
                    # 只处理刚下载的这一条音频，避免旧的 Music 异常任务阻塞新任务和视频下载。
                    try:
                        process_pending_audio_jobs(state, only_keys={video_id})
                    except Exception as exc:
                        logging.warning(
                            "音频任务 %s 暂未完成 Apple Music 云端核实；保留本地文件并继续后续频道任务：%s",
                            video_id, exc,
                        )
                else:
                    if download_video(ytdlp, author, video_id, video_url):
                        append_archive(archive, video_id)

        logging.info("========== YouTube 自动下载结束 ==========")
    except Exception as exc:
        exit_code = 1
        logging.exception("YouTube 自动下载任务失败；未通过云端确认的音频文件夹不会被删除：%s", exc)

    # This runs after success or failure, but only a terminal session asks questions.
    if interactive_mode():
        if ytdlp and ffmpeg and ffprobe and state is not None:
            try:
                prompt_for_manual_links(ytdlp, ffmpeg, ffprobe, state)
            except Exception as exc:
                exit_code = 1
                logging.exception("手动链接交互入口失败：%s", exc)
        else:
            print("自动任务未能初始化下载工具，无法处理手动链接。请查看上方错误日志。")
    else:
        logging.info("非交互式运行：不询问手动下载链接。")

    logging.info("========== YouTube Auto Download 任务结束 ==========")
    try:
        lock_handle.close()
    except Exception:
        pass
    return exit_code

if __name__ == "__main__":
    raise SystemExit(main())
PYTHON_SCRIPT