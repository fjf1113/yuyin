<div align="center">

<img src="docs/media/logo.png" width="96" alt="">

# Yuyin

**A self-hosted AI memory pendant. Your voice never leaves your home.**

<a href="LICENSE"><img alt="License: MIT" src="https://img.shields.io/badge/license-MIT-0f1012?style=flat-square"></a>
<a href="https://github.com/leemingynng-create/yuyin/actions/workflows/ci.yml"><img alt="CI" src="https://img.shields.io/github/actions/workflow/status/leemingynng-create/yuyin/ci.yml?branch=main&style=flat-square&label=CI"></a>
<img alt="iPhone, iOS 17+" src="https://img.shields.io/badge/iPhone-iOS%2017%2B-0f1012?style=flat-square&logo=apple">
<img alt="Server: macOS or Linux" src="https://img.shields.io/badge/server-macOS%20%7C%20Linux-0f1012?style=flat-square">
<a href="https://github.com/BasedHardware/omi"><img alt="Hardware: Omi DevKit 1" src="https://img.shields.io/badge/hardware-Omi%20DevKit%201-0f1012?style=flat-square"></a>

[Quick start](#quick-start) · [What you need](#what-you-need) · [Build log](https://mingyang.dev/personal-ai-agent-1-hardware/) · [FAQ](#faq) · [Discussions](https://github.com/leemingynng-create/yuyin/discussions) · [中文](README.zh-CN.md)

<br>

<img src="docs/media/demo-en.webp" width="240" alt="Yuyin on iPhone: the Device, Today, Summary and Settings tabs">
<img src="docs/media/en-today.jpg" width="240" alt="Today: a narrative timeline with a real quote, what went well and what could improve">
<img src="docs/media/en-summary.jpg" width="240" alt="Summary: up to three insights, and sparks that expire unless saved">

<sub>The app's built-in demo day. People and events are made up; nothing here is a real recording.</sub>

</div>

Yuyin (余音, "the sound that lingers") turns a small open-hardware pendant into an all-day recorder for your own life. It listens, your iPhone relays the audio to **a computer in your home**, and that computer transcribes it locally, works out who was speaking and, only if you want, asks an AI to turn the day into a short story: what you did, where the stress was, what went well, and the ideas you said out loud.

> [!NOTE]
> A one-person project in active development. My own pendant runs on it, and it still has rough edges. If you build one and get stuck, [open a build-help issue](https://github.com/leemingynng-create/yuyin/issues/new?template=build_help.yml). Every report makes this guide better.

## Features

- **Local first.** Speech-to-text, speaker recognition and sound tagging run on your own Mac or Linux box (Qwen3-ASR and SenseVoice through [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx)). No account, no cloud.
- **AI is optional, and yours to choose.** None, your Claude API key, the Claude Code you're already logged into, or any OpenAI-compatible endpoint, including a fully offline [Ollama](https://ollama.com).
- **An encrypted pendant.** The firmware adds Bluetooth LE Secure Connections and "one pendant, one phone", so a stranger nearby can't connect to it and listen in.
- **Honest about gaps.** Today shows where nothing was recorded instead of guessing, and X-Ray shows the coverage and quotes behind each summary.
- **Context, not just words.** Place, walking or driving, calendar titles and Apple Watch heart rate are lined up with what was said, to split the day into scenes.
- **English and 简体中文.** The app follows your iPhone, or pick one in Settings → Language. The server writes AI text in the language you choose.

## How it works

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/media/architecture-en-dark.svg">
    <img src="docs/media/architecture-en-light.svg" width="480" alt="Pendant, over encrypted Bluetooth, to the iPhone app; over HTTPS to the home server and speech service in your home; optionally, finished text only, to an AI of your choice">
  </picture>
</p>

The pendant streams Opus audio to your phone. The phone keeps every chunk on disk until your server confirms it, so nothing is lost while you're out of range. At home, the server splits speech into sentences, the speech service transcribes them and recognizes the voices you've taught it, and the day is assembled into scenes. Only finished text ever goes to an AI, and only if you set one up.

## What you need

<p align="center">
  <img src="docs/media/pendant-real.jpg" width="380" alt="The real pendant with the lid off: XIAO board on top, battery underneath, a slide switch on the side">
  <img src="docs/media/pendant-render.jpg" width="380" alt="Exploded view of the same parts: case, XIAO nRF52840 Sense, slide switch, 250 mAh LiPo battery">
</p>
<p align="center"><sub>Left: my pendant with the lid off. Right: a render of the same parts.</sub></p>

| | What | Notes |
|---|---|---|
| **Pendant** | An [Omi DevKit 1](https://github.com/BasedHardware/omi), or build one: Seeed Studio **XIAO nRF52840 Sense**, a 3.7 V LiPo (~250 mAh), a slide switch and a 3D-printed case | It must be the *Sense* board, which has the microphone. A little soldering on the battery leads. [Parts and assembly →](hardware/README.md) |
| **Home computer** | A Mac (Apple Silicon recommended) or a Linux box that stays on | About 1.3 GB of models, downloaded once; fully offline after that. |
| **iPhone** | iOS 17 or later, and a Mac with Xcode to install the app | A free Apple ID is enough to sign it. |
| Optional | An Apple Watch; an AI provider | Heart rate and sleep; the narrative, insights and sparks. |

## Quick start

**1. Home server.** One command, about 10 minutes.

```sh
git clone https://github.com/leemingynng-create/yuyin && cd yuyin
./setup.sh
```

It asks a few questions (language, where to keep data, whether to use AI), installs two background services and finishes by printing a **pairing QR code**. On a fresh Debian or Ubuntu, install the basics first: `sudo apt install -y git python3-venv libopus0 bzip2 curl`.

**2. iPhone app.** Builds with your own Apple ID.

```sh
cd app/ios && ./configure.sh     # finds your Apple team, writes a private config, opens Xcode
```

Pick your iPhone in Xcode and press ▶. Then scan the QR code from step 1 with the iPhone camera and tap "Open in Yuyin".

**3. Pendant.** Flash `firmware/prebuilt/yuyin-1.0.4-yy5.uf2` (double-tap the reset button, then drag the file onto the `XIAO-SENSE` drive). Open the app: it finds the pendant and iOS asks to pair once. Details in [firmware/](firmware/README.md).

**No pendant yet?** Long-press the title on **Today** for one second to load the demo day, or send a WAV file through your server with `.venv/bin/python tools/phone_sim.py --wav file.wav`.

## AI options

Chosen during `./setup.sh` and stored in `server/.env`, which is never committed.

| `YUYIN_LLM_PROVIDER` | What you need | Notes |
|---|---|---|
| `none` (default) | nothing | Transcripts, timeline, speakers and coverage. No narrative, sparks or insights. |
| `anthropic` | `ANTHROPIC_API_KEY` | Claude API, model `YUYIN_LLM_MODEL` (default `claude-opus-5-5`). |
| `claude-cli` | Claude Code, installed and logged in | Runs `claude -p` on your existing subscription. |
| `openai` | `YUYIN_LLM_URL`, `YUYIN_LLM_KEY`, `YUYIN_LLM_MODEL` | Any OpenAI-compatible API: OpenAI, DeepSeek, or a local Ollama for fully offline use. |

Only the transcribed **text** of finished segments goes to the provider you pick. Audio never leaves your machine.

<details>
<summary><b>Using it away from home</b></summary>

<br>

The phone keeps recording and uploads whenever it can reach the server. To upload from anywhere, put the server behind [Tailscale](https://tailscale.com) or a [Cloudflare Tunnel](https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/), then add that address:

```sh
.venv/bin/python server/yuyin_server.py pair https://your-address
```

The app keeps a list of addresses and uses whichever one answers.

</details>

## Privacy and security

- Audio, transcripts, location and heart rate live in your data folder (default `~/yuyin-data`, `chmod 700`). Raw audio is deleted after 30 days by default (Settings → Keep raw audio).
- Every API call needs a per-phone token, issued through a one-time pairing code and revocable. The dashboard password is stored as a salted scrypt hash.
- Secrets live only in git-ignored files: `server/.env`, `app/ios/Config.xcconfig` and your data folder.
- **Recording other people may require their consent where you live.** Yuyin is built for remembering your own day; please use it that way.

To report a vulnerability, see [SECURITY.md](SECURITY.md).

## FAQ

<details>
<summary><b>How is this different from Omi?</b></summary>

<br>

[Omi](https://github.com/BasedHardware/omi) is a complete platform: apps for phone and desktop, a backend, plugins. Yuyin reuses Omi's DevKit 1 hardware and firmware, and replaces the rest with a small stack you run at home: local speech-to-text, optional AI, and an app built around looking back at one day.

</details>

<details>
<summary><b>Can I still use the Omi app with my pendant?</b></summary>

<br>

Not while it runs Yuyin's firmware, which only talks over an encrypted connection to the one phone that paired first. You can flash Omi's firmware back at any time, the same way (double-tap reset, drag the file).

</details>

<details>
<summary><b>Does it work without AI?</b></summary>

<br>

Yes. With `YUYIN_LLM_PROVIDER=none` you get transcripts, the timeline, speakers and coverage. AI adds the narrative, insights and sparks.

</details>

<details>
<summary><b>Android?</b></summary>

<br>

Not yet. The server speaks plain HTTP and JSON (every endpoint is listed at the top of `server/yuyin_server.py`), so an Android client would be very welcome. See [CONTRIBUTING.md](CONTRIBUTING.md).

</details>

<details>
<summary><b>Which languages does it transcribe?</b></summary>

<br>

Mandarin, English, and sentences that mix the two are what I use every day. Qwen3-ASR and SenseVoice support more languages, such as Cantonese, Japanese and Korean, but I haven't tested those here.

</details>

<details>
<summary><b>How long does the battery last?</b></summary>

<br>

I haven't measured it properly yet. From the current draw, a 250 mAh cell should give one to two days of continuous listening. I'll update this once I have real numbers.

</details>

## Known limitations

- iPhone only, and you install the app yourself with Xcode. There is no App Store or TestFlight build.
- The web dashboard (`/admin`) is in Chinese only for now.
- While your phone is not connected to the pendant, anyone nearby can pair with it and listen. Switch it off when you leave it somewhere.
- Some free Apple IDs can't sign HealthKit. Use `./configure.sh --no-health` and the app runs without Apple Watch data.

## Repository layout

| Path | What |
|---|---|
| `setup.sh`, `scripts/` | One-command server install, model download, privacy check |
| `server/` | Home server (`yuyin_server.py`, Python and aiohttp) and the web dashboard (`admin/`) |
| `asr/` | Local speech service (sherpa-onnx: Qwen3-ASR, SenseVoice, speaker ID, audio tagging) |
| `app/ios/` | iPhone app (SwiftUI, iOS 17), generated with XcodeGen |
| `firmware/` | Pendant firmware: a patch on Omi Friend v1.0.4, plus prebuilt images |
| `hardware/` | Parts list and assembly notes |
| `tools/` | `phone_sim.py` (a fake phone for testing), `ble_dfu.py` (flash over Bluetooth) |

## Contributing

The most useful contribution is to build one and tell me where you got stuck. Translations, an Android client and setup notes for other Linux distributions are also very welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md); questions and photos of your build go to [Discussions](https://github.com/leemingynng-create/yuyin/discussions).

## Follow along

I write up each step, mistakes included: [mingyang.dev](https://mingyang.dev) · [X @Mingyang_Lee_](https://x.com/Mingyang_Lee_) · [YouTube](https://www.youtube.com/@mingyangli6057)

## Credits

Built on [Omi](https://github.com/BasedHardware/omi) DevKit hardware and firmware (MIT) and [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) (Apache-2.0), with the Qwen3-ASR, SenseVoice, Silero VAD, pyannote and 3D-Speaker models. See [NOTICE.md](NOTICE.md).

## License

[MIT](LICENSE) © 2026 Mingyang
