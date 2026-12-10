# Changelog

Notable changes, newest first. Each part keeps its own version: the iPhone app, the home server, the speech service (`asr/`) and the pendant firmware.

## 2026.12.10

- **App 0.17.4.** Settings → Language: follow the iPhone, 简体中文 or English. The demo day now exists in English too, and its Today tab tells a full day.
- **Setup.** `setup.sh` checks every Linux prerequisite at once and prints a single `apt install` line. Requests to the local server never go through an HTTP proxy (a set `http_proxy` used to break the health check).
- **Server.** `doctor` prints the server version first.
- **Project.** New README with a demo, architecture diagram, FAQ and known limitations; contributing guide, code of conduct, issue forms; CI builds the app and checks Python, shell scripts and JSON on every push.

## 2026.12.09: first public release

- App 0.17.1 · server 0.18 · speech service 0.5 · firmware 1.0.4-yy3.
- One-command server install with a pairing QR code; AI providers `none`, `anthropic`, `claude-cli` and `openai`; app in English and 简体中文; encrypted "one pendant, one phone" firmware with a reproducible build.
