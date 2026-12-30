# YouTube Auto Download

A macOS command-line automation project that checks configured YouTube channels, downloads new videos or routes selected creators to audio-only M4A processing, and optionally imports those M4A files into Apple Music for cloud-status monitoring.

本项目面向 macOS，适合希望定期检查指定 YouTube 频道、下载新视频，并将指定作者的视频转换为带章节、封面和歌词元数据的 M4A、导入 Apple Music 的用户。

> **公开仓库不包含任何个人频道订阅清单。** 请在本机创建被 Git 忽略的 `config.py`，添加自己要检查的频道和音频分流作者。不要把个人频道列表、Cookie、账号凭据或本地状态提交到仓库。

## Features

- Scan the configured YouTube channels and process newly discovered videos from oldest to newest within the recent scan window.
- On first initialization, enumerate the channel's existing video IDs into a local archive; do not download that historical backlog.
- Download ordinary channel videos using yt-dlp's best available video format.
- Route videos whose creator matches `AUDIO_AUTHOR_MATCHES` to audio-only processing and M4A output.
- Split audio by YouTube chapter markers; split oversized chapter files again when needed to keep each M4A segment below the configured size threshold.
- Embed title, artist, album, album artist, track number, YouTube URL comment, genre, cover art, and original-language subtitle text where available.
- Import completed M4A files into macOS Music.app using AppleScript, save persistent IDs in local state, and poll Apple Music cloud status.
- Delete a managed local audio task folder only after every track reports `Uploaded` or `Matched` and a final cloud-status check succeeds.
- Support manual YouTube URL input when run from an interactive terminal. Non-interactive runs skip the prompt.
- Use a local archive, JSON state file, rotating logs, and a single-instance lock to recover and avoid processing the same items repeatedly.

## Important behavior and data safety

This project has two download routes:

| Route | Output | Default location |
|---|---|---|
| Video route | Best available video + audio | `~/Downloads/<creator>/` |
| Audio route | Chapter-aware M4A files, then Apple Music import | `~/Music/YouTube download/<creator>/<video-id>/` |

For the audio route, the program waits for Apple Music to report all registered tracks as `Uploaded` or `Matched`. It checks the status again immediately before deleting the task folder. The cleanup only targets the task folder registered by the script; it does not delete the copy Music.app may have placed in its own media library.

**This is not a download-only script.** The audio route imports media into Music.app and can delete the source task folder after cloud confirmation. Back up important downloads independently. Files are retained when cloud status is failed, unknown, ambiguous, or cannot be verified.

The script does not remove videos from YouTube and does not change a YouTube account's subscriptions or playlists.

## How channel routing works

The private channel list and author matching rules are intentionally kept outside the tracked script:

- `CHANNELS`: tuples of a local label and a channel's `/videos` URL.
- `AUDIO_AUTHOR_MATCHES`: creator names and aliases that should use the audio route.
- Every configured channel not matched by `AUDIO_AUTHOR_MATCHES` uses the video route.

A public `config.example.py` is provided as a blank template. Put actual channel labels, URLs and author aliases in local `config.py`; it is excluded by `.gitignore`.

## Requirements

- macOS with Music.app installed.
- Python 3 (Python 3.12 is the documented development/test version).
- Homebrew is recommended for command-line dependencies.
- `yt-dlp`, `ffmpeg`, and `ffprobe` available on `PATH`.
- For the audio route: a signed-in Apple Music/Music.app library with Sync Library enabled, and macOS permission for the terminal or Shortcut to control Music.app through Apple Events.
- Network access to YouTube and the Apple Music cloud service.

Install the system tools:

```bash
brew install python@3.12 yt-dlp ffmpeg
```

Confirm the commands are available:

```bash
python3 --version
yt-dlp --version
ffmpeg -version
ffprobe -version
```

## Install

Clone the public repository into a directory of your choice. The example below uses `~/bin/youtube-auto-download`:

```bash
mkdir -p "$HOME/bin"
cd "$HOME/bin"
git clone https://github.com/trustps0912-ux/youtube-auto-download-.git "$HOME/bin/youtube-auto-download"
cd "$HOME/bin/youtube-auto-download"

cp config.example.py config.py
chmod 600 config.py
```

Edit the local configuration:

```bash
nano config.py
```

Add channels using this structure:

```python
CHANNELS = [
    ("My Channel", "https://www.youtube.com/@CHANNEL_HANDLE/videos"),
]

AUDIO_AUTHOR_MATCHES = {
    "Creator Display Name",
    "Optional Alias",
}
```

Replace the example handle and creator labels with channels you are entitled to access. The program intentionally stops at startup when `CHANNELS` is empty, so an unconfigured clone cannot silently run as if it had checked a channel.

## Run

Run the script from the cloned directory:

```bash
/bin/bash "$HOME/bin/youtube-auto-download/youtube_auto_download.sh"
```

The same command can be used as the action in macOS Shortcuts. If an existing Shortcut still points to an older clone location, update its Run Shell Script action to the new `youtube_auto_download.sh` path in this clone. For a scheduled run, create a **Time of Day** automation in Shortcuts and set its time there. The script itself does not install a LaunchAgent or schedule jobs.

The existing working setup used a daily 03:00 Shortcuts automation. This time is an external scheduling choice, not a hard-coded timer inside the script.

When run in a real terminal, the script can prompt for additional manual YouTube links after the automatic channel scan. When invoked non-interactively (for example, through a scheduled Shortcut), it does not ask questions.

## Configuration reference

The main processing thresholds remain in the script near the top. Adjust them locally, or keep local changes in a fork if you need to maintain them across upstream updates.

| Setting | Current default | Meaning |
|---|---:|---|
| `AUDIO_CAPACITY_LIMIT_GB` | 10 GB | Approximate total capacity limit for the audio task area; decimal GB |
| `AUDIO_SPLIT_THRESHOLD_GIB` | 2.0 GiB | Split a chapter audio file if it exceeds this size |
| `AUDIO_SPLIT_TARGET_GIB` | 1.8 GiB | Target size used when splitting oversized audio |
| `AUDIO_ESTIMATED_BITRATE_KBPS` | 320 kbps | Estimate audio size before downloading |
| `AUDIO_ESTIMATE_SAFETY_FACTOR` | 1.20 | Extra margin applied to the pre-download size estimate |
| `AUDIO_GENRE` | `啊电台` | Genre tag written to M4A metadata |
| `RECENT_SCAN_COUNT` | 100 | Maximum recent channel entries checked on routine runs |
| `YTDLP_RETRIES` | 10 | yt-dlp retry count |
| `FRAGMENT_RETRIES` | 10 | yt-dlp fragment retry count |
| `UPLOAD_POLL_SECONDS` | 120 | Apple Music cloud-status polling interval |

The pre-download audio capacity check is based on duration and an estimated bitrate. Actual output sizes can differ. Video downloads do not use the audio task area's 10 GB capacity limit.

## First-run archive behavior

The first run for each configured channel enumerates its existing video list and writes IDs to local archive files. It does **not** download that historical backlog. Later runs inspect up to the most recent 100 entries by default and process IDs that are not in the archive or state.

If a channel publishes more items between runs than the scan window covers, older new items may be missed by routine scanning. Increase `RECENT_SCAN_COUNT` when needed. The archive and state are local runtime data and must not be committed.

## Apple Music upload behavior

- Audio chapters are written as separate M4A tracks.
- The script uses Music.app and AppleScript to import files and record each returned persistent ID.
- Cloud status is checked every 120 seconds by default.
- `Uploaded` and `Matched` are treated as successful terminal states.
- Pending/uploading states are polled without a fixed maximum wait. The process may therefore wait indefinitely until the status changes or the user stops it.
- Failure states, duplicate/ambiguous records, missing persistent IDs, or failed final verification prevent local cleanup.
- The script does not call Music.app's “Remove Download” action. After successful verification, it deletes only the exact managed audio task folder after validating the file inventory, size, modification time, and directory structure.

The Apple Music route requires an interactive macOS user session and appropriate Apple Events permissions. It is not supported in a headless Linux/Windows environment.

## Local state, archives and logs

These files are created beneath the current macOS user's home directory:

| Purpose | Default location |
|---|---|
| State JSON, channel archives, initialization markers, lock and temporary AppleScript files | `~/Library/Application Support/YouTubeAutoDownload/` |
| Rotating application logs | `~/Library/Logs/YouTubeAutoDownload/automation.log` |
| Video downloads | `~/Downloads/<creator>/` |
| Audio task folders | `~/Music/YouTube download/<creator>/<video-id>/` |

Do not commit or manually delete state/archive files while a task is running. They are used to prevent repeat downloads and recover unfinished Apple Music imports. A malformed state file causes the program to stop rather than overwrite it.

## Limitations and caveats

1. **macOS only.** The script uses `fcntl`, `/usr/bin/osascript`, Music.app and Apple Events. Linux and Windows are not supported execution platforms.
2. **YouTube availability.** yt-dlp behavior depends on YouTube's site changes and the installed yt-dlp version. Age-restricted, private, members-only, region-restricted, removed or sign-in-gated videos may fail. This public version does not configure browser cookies or publish account credentials.
3. **No AC-power check.** The current script does not inspect battery or charger status. The scheduler decides when it runs; configure Shortcuts/energy settings separately if you need power conditions.
4. **No built-in scheduler.** Daily timing is managed by macOS Shortcuts (or another external scheduler), not by a LaunchAgent created by this repository.
5. **Recent scan window.** Routine scanning checks the configured recent-entry limit, not the entire channel history. The first-run archive pass may take a long time for large channels.
6. **Audio size estimate.** Capacity checks estimate from duration and bitrate. Actual file size can vary; a missing duration can prevent accurate preflight estimation.
7. **Cloud wait can be unbounded.** Apple Music uploads can remain pending for a long time. The script preserves local source files while status is pending and does not impose a fixed upload timeout.
8. **Music.app dependencies.** Cloud matching, Apple Events permission prompts, signed-in account state, macOS session status and Apple's service availability affect the audio route.
9. **Manual links need an interactive terminal.** Scheduled/non-interactive runs intentionally skip the manual URL prompt.
10. **External tools are not pinned to a single version.** Updating yt-dlp or FFmpeg can change extraction/encoding behavior; keep a known-good Homebrew environment when reliability matters.

## Work and test environment

The documented working machine for this project is:

| Component | Environment |
|---|---|
| Operating system | macOS, Darwin 27.0 |
| CPU architecture | Apple Silicon / arm64 |
| Python | Homebrew Python 3.12.16 available |
| Package manager | Homebrew |
| Shell entry point | Bash script; commonly invoked from zsh/Shortcuts |
| Downloader | yt-dlp |
| Media processing | FFmpeg / ffprobe |
| Music integration | macOS Music.app, AppleScript / Apple Events |
| Scheduling | macOS Shortcuts Time of Day automation |

This records the known development/work machine, not a claim that every macOS release or hardware model has been tested. No exact version pin for yt-dlp or FFmpeg was captured in the source repository.

The repository's automated checks run on GitHub Actions with Ubuntu and Python 3.12. Those checks validate Bash syntax and the embedded Python program syntax. They do **not** test YouTube downloads, real macOS Apple Events, Music.app cloud uploads, or local deletion on a Mac.

## Privacy and security

- Keep actual channel names/URLs and creator routing aliases in local `config.py`.
- Never commit browser cookies, credentials, access tokens, state JSON, channel archives, logs, downloaded videos, audio, covers, or personal paths.
- `.gitignore` excludes local config, runtime state and macOS metadata.
- If a credential is accidentally published, revoke or rotate it immediately. Deleting it in a later commit does not remove it from Git history.
- The repository does not include a software license. Public visibility alone does not grant a license to redistribute or use the code commercially.

## Repository layout

```text
.
├── youtube_auto_download.sh
├── config.example.py
├── README.md
├── SECURITY.md
├── .gitignore
└── .github/
    └── workflows/
        └── validate.yml
```

## Update

For a local clone with no uncommitted changes:

```bash
git -C "$HOME/bin/youtube-auto-download" pull --ff-only origin main
bash -n "$HOME/bin/youtube-auto-download/youtube_auto_download.sh"
```

## Related tools

- [yt-dlp](https://github.com/yt-dlp/yt-dlp)
- [FFmpeg](https://ffmpeg.org/)
