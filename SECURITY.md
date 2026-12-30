# Security Policy

## Keep private data out of Git

Do not commit:

- Your personal YouTube channel subscription list or author-routing aliases
- Browser cookies, authentication data, passwords, API tokens or session files
- Runtime JSON state, channel archive files, initialization markers or logs
- Downloaded videos, audio, subtitles, covers or personal media
- Local machine usernames, private absolute paths or other identifying machine details

Store personal channel configuration in the local `config.py` file. It is intentionally excluded by `.gitignore`.

This project does not ship with browser-cookie configuration or embedded YouTube credentials. Do not add credentials to command-line arguments or logs.

## If a secret is exposed

Revoke or rotate exposed credentials immediately. Removing a secret in a later commit does not erase it from Git history. Review repository history and rotate any affected sessions/tokens before continuing to use the project.
