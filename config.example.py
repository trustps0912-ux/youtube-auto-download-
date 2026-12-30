# -*- coding: utf-8 -*-
"""Local YouTube channel configuration.

Copy this file to config.py and edit it on your Mac.
The repository ignores config.py so your subscriptions stay private.
"""
# Add the YouTube channels you want to monitor.
# Use the channel's /videos URL, not a playlist URL.
CHANNELS = [
    # ("Channel display name", "https://www.youtube.com/@YOUR_CHANNEL/videos"),
]

# Creator display names and aliases routed to audio-only M4A processing.
# Every configured channel not matched here follows the video-download route.
AUDIO_AUTHOR_MATCHES = set()  # Add creator names/aliases here in your local config.py.

# Example only:
# AUDIO_AUTHOR_MATCHES = {
    # "Creator Display Name",
    # "Optional Alias",
# }
