# Security

Please report vulnerabilities privately through GitHub's **"Report a vulnerability"** (Security → Advisories) on this repository instead of opening a public issue. You'll get a reply within a week.

## Model

- **Pendant ↔ phone:** BLE LE Secure Connections ("Just Works"): the link is encrypted, every Omi characteristic (audio, DFU) requires encryption, and only one phone can be connected at a time. Known limits: while no phone is connected, anyone nearby can pair (Just Works, no passkey); the bootloader's Bluetooth update mode accepts unsigned firmware.
- **Phone ↔ server:** each phone gets its own random token through a one-time pairing code (60 min, single use); tokens are stored as SHA-256 hashes and can be revoked (`/v1/devices`). Repeated bad tokens/codes from one IP are rate-limited. Use HTTPS (Tailscale / a tunnel) whenever the server is reachable from outside your home network.
- **Dashboard:** password stored as a salted scrypt hash; HttpOnly session cookie; write requests need a custom header (CSRF).
- **Secrets on disk:** `server/.env` (chmod 600), `<data>/token` (master token, chmod 600), `app/ios/Config.xcconfig`. All are git-ignored. Never paste them into issues.
- **AI providers:** only finished segments' text is sent, and only to the provider you configure. With `YUYIN_LLM_PROVIDER=none` or a local model nothing leaves your machine.

## Supported versions

Only the latest `main` gets security fixes. Update with `git pull && ./setup.sh` (it keeps your settings), then rebuild the app from Xcode.
