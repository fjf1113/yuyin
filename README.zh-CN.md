<div align="center">

<img src="docs/media/logo.png" width="96" alt="">

# 余音 Yuyin

**自己托管的 AI 记忆吊坠。你的声音不出家门。**

<a href="LICENSE"><img alt="License: MIT" src="https://img.shields.io/badge/license-MIT-0f1012?style=flat-square"></a>
<a href="https://github.com/leemingynng-create/yuyin/actions/workflows/ci.yml"><img alt="CI" src="https://img.shields.io/github/actions/workflow/status/leemingynng-create/yuyin/ci.yml?branch=main&style=flat-square&label=CI"></a>
<img alt="iPhone, iOS 17+" src="https://img.shields.io/badge/iPhone-iOS%2017%2B-0f1012?style=flat-square&logo=apple">
<img alt="服务端：macOS 或 Linux" src="https://img.shields.io/badge/server-macOS%20%7C%20Linux-0f1012?style=flat-square">
<a href="https://github.com/BasedHardware/omi"><img alt="硬件：Omi DevKit 1" src="https://img.shields.io/badge/hardware-Omi%20DevKit%201-0f1012?style=flat-square"></a>

[快速开始](#快速开始) · [要准备什么](#要准备什么) · [制作记录](https://mingyang.dev/personal-ai-agent-1-hardware/) · [常见问题](#常见问题) · [讨论区](https://github.com/leemingynng-create/yuyin/discussions) · [English](README.md)

<br>

<img src="docs/media/demo-zh.gif" width="240" alt="余音 iPhone App：设备、今日、总结、设置四栏">
<img src="docs/media/zh-today.jpg" width="240" alt="今日：按场景讲一天，有原话、做得好的和可以更好的">
<img src="docs/media/zh-summary.jpg" width="240" alt="总结：最多三条洞察，还有不收藏就会过期的灵感">

<sub>App 自带的演示数据，人和事都是编的，不是真实录音。</sub>

</div>

余音把一个小小的开源硬件吊坠，变成全天记录自己生活的录音机：吊坠在听，iPhone 把声音转给**你家里的电脑**，电脑在本地转写、分出是谁在说话；你愿意的话，再让 AI 把一天写成一小段故事：做了什么、压力在哪、哪里做得好、随口说出的想法。

> [!NOTE]
> 一个人做的项目，还在快速迭代。我自己的吊坠就跑在这套代码上，但还有不少毛糙的地方。照着做卡住了，请[提一个「制作求助」](https://github.com/leemingynng-create/yuyin/issues/new?template=build_help.yml)，每一条都会让这份教程更好。

## 功能

- **本地优先。** 转写、认人、声音分类都在你自己的 Mac 或 Linux 上跑（Qwen3-ASR 和 SenseVoice，经 [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx)）。不用注册，不上云。
- **AI 可选，用哪家你定。** 不用、自己的 Claude API key、已登录的 Claude Code，或任何 OpenAI 兼容接口，包括完全离线的 [Ollama](https://ollama.com)。
- **加密的吊坠。** 固件加了蓝牙 LE Secure Connections 和「一个吊坠只认一部手机」，旁边的陌生人连不上、偷听不了。
- **缺了就说缺了。** 「今日」里没录到的时段直接标出来，不瞎猜；打开「透视」能看到每段总结背后的覆盖率和原话。
- **不只是文字。** 地点、走路还是坐车、日历标题、Apple Watch 心率，和说的话对上，把一天分成一个个场景。
- **中文和 English。** App 跟随手机语言，也可以在 设置 → 语言 里选；服务端用你选的语言写 AI 内容。

## 怎么运作

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/media/architecture-zh-dark.svg">
    <img src="docs/media/architecture-zh-light.svg" width="480" alt="吊坠经加密蓝牙到 iPhone App，再经 HTTPS 到你家里的服务端和转写服务；可选地，只把整理好的文字发给你选的 AI">
  </picture>
</p>

吊坠把 Opus 音频传给手机。手机把每一小段存在本地，等家里的服务端确认收到才删，所以出门在外也不会丢。到了家里，服务端把说话切成句子，转写服务把它们变成文字、认出你教过的声音，再把一天拼成一个个场景。只有整理好的文字才会发给 AI，而且只在你设置了的时候。

## 要准备什么

<p align="center">
  <img src="docs/media/pendant-real.jpg" width="380" alt="打开盖子的真实吊坠：上面是 XIAO 主板，下面是电池，侧边是拨动开关">
  <img src="docs/media/pendant-render.jpg" width="380" alt="同样零件的爆炸图：外壳、XIAO nRF52840 Sense、拨动开关、250 mAh 锂电池">
</p>
<p align="center"><sub>左：我自己的吊坠，盖子打开。右：同样零件的渲染图。</sub></p>

| | 是什么 | 说明 |
|---|---|---|
| **吊坠** | [Omi DevKit 1](https://github.com/BasedHardware/omi)，或者自己做：Seeed Studio **XIAO nRF52840 Sense** + 3.7 V 锂电池（约 250 mAh）+ 拨动开关 + 3D 打印外壳 | 一定要 *Sense* 版，它才有麦克风。电池线要焊一下。[零件和组装 →](hardware/README.md) |
| **家里的电脑** | 一台一直开着的 Mac（推荐 Apple 芯片）或 Linux | 模型约 1.3 GB，只下一次；之后完全离线。 |
| **iPhone** | iOS 17 或更新，外加一台装了 Xcode 的 Mac 来装 App | 免费的 Apple ID 就能签名。 |
| 可选 | Apple Watch；一个 AI 提供方 | 心率和睡眠；一天的故事、洞察和灵感。 |

## 快速开始

**1. 家里的服务端。** 一条命令，大约 10 分钟。

```sh
git clone https://github.com/leemingynng-create/yuyin && cd yuyin
./setup.sh
```

它会问几个问题（语言、数据放哪、要不要 AI），装好两个后台服务，最后打印一个**配对二维码**。全新的 Debian 或 Ubuntu 先装基础包：`sudo apt install -y git python3-venv libopus0 bzip2 curl`。

**2. iPhone App。** 用你自己的 Apple ID 编译。

```sh
cd app/ios && ./configure.sh     # 找到你的 Apple 团队，写一份私人配置，打开 Xcode
```

在 Xcode 里选你的 iPhone，点 ▶。然后用 iPhone 相机扫第 1 步的二维码，点「在余音中打开」。

**3. 吊坠。** 刷入 `firmware/prebuilt/yuyin-1.0.4-yy3.uf2`（连按两下复位键，把文件拖到出现的 `XIAO-SENSE` 盘里）。打开 App，它会找到吊坠，iOS 会请你配对一次。细节见 [firmware/](firmware/README.md)。

**还没有吊坠？** 在「今日」长按标题 1 秒就能看演示数据；或者用 `.venv/bin/python tools/phone_sim.py --wav 文件.wav` 把一段录音像手机一样传给服务端。

## AI 选项

在 `./setup.sh` 里选，存在 `server/.env`（不会提交进仓库）。

| `YUYIN_LLM_PROVIDER` | 需要什么 | 说明 |
|---|---|---|
| `none`（默认） | 什么都不用 | 转写、时间线、说话人、覆盖率。没有故事、灵感和洞察。 |
| `anthropic` | `ANTHROPIC_API_KEY` | Claude API，模型 `YUYIN_LLM_MODEL`（默认 `claude-opus-5-5`）。 |
| `claude-cli` | 装好并登录的 Claude Code | 用 `claude -p`，走你现有的订阅。 |
| `openai` | `YUYIN_LLM_URL`、`YUYIN_LLM_KEY`、`YUYIN_LLM_MODEL` | 任何 OpenAI 兼容接口：OpenAI、DeepSeek，或本机 Ollama（完全离线）。 |

发给 AI 的只有整理好的那几段**文字**，声音永远不离开你的电脑。

<details>
<summary><b>出门在外也能传</b></summary>

<br>

手机会一直录，能连上服务端时再传。想在任何地方都能传，把服务端放到 [Tailscale](https://tailscale.com) 或 [Cloudflare Tunnel](https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/) 后面，再把这个地址加进去：

```sh
.venv/bin/python server/yuyin_server.py pair https://你的地址
```

App 会记住多个地址，哪个能连就用哪个。

</details>

## 隐私和安全

- 声音、转写、位置、心率都放在你的数据文件夹（默认 `~/yuyin-data`，权限 700）。原始声音默认 30 天后删除（设置 → 原始声音留多久）。
- 每个接口都要这部手机自己的令牌，靠一次性配对码发放，可以吊销。后台密码用加盐的 scrypt 哈希保存。
- 密钥只放在不进仓库的文件里：`server/.env`、`app/ios/Config.xcconfig` 和你的数据文件夹。
- **在你所在的地方，录下别人说话可能需要对方同意。** 余音是用来记住你自己的一天的，请这样用它。

发现安全漏洞请看 [SECURITY.md](SECURITY.md)。

## 常见问题

<details>
<summary><b>和 Omi 有什么不同？</b></summary>

<br>

[Omi](https://github.com/BasedHardware/omi) 是一整套平台：手机和电脑 App、后端、插件。余音用的是 Omi DevKit 1 的硬件和固件，其余部分换成一套你在家里跑的小系统：本地转写、可选的 AI，和一个专门用来回看一天的 App。

</details>

<details>
<summary><b>吊坠还能用 Omi 的 App 吗？</b></summary>

<br>

刷了余音固件后不行：它只和第一部配对的手机走加密连接。想换回去，随时可以用同样的方法刷回 Omi 的固件（连按两下复位，拖文件）。

</details>

<details>
<summary><b>不用 AI 能用吗？</b></summary>

<br>

能。`YUYIN_LLM_PROVIDER=none` 时有转写、时间线、说话人和覆盖率；AI 负责一天的故事、洞察和灵感。

</details>

<details>
<summary><b>有安卓版吗？</b></summary>

<br>

还没有。服务端就是普通的 HTTP 和 JSON（所有接口都列在 `server/yuyin_server.py` 开头），非常欢迎有人做安卓端，见 [CONTRIBUTING.md](CONTRIBUTING.md)。

</details>

<details>
<summary><b>能转写哪些语言？</b></summary>

<br>

我每天用的是普通话、英语和中英混说。Qwen3-ASR 和 SenseVoice 还支持粤语、日语、韩语等，但我在这里没测过。

</details>

<details>
<summary><b>电池能用多久？</b></summary>

<br>

还没正经测过。按电流估算，250 mAh 的电池能连续听一到两天。测出真实数字后会更新这里。

</details>

## 已知不足

- 只有 iPhone，而且要自己用 Xcode 装，没有 App Store 或 TestFlight 版本。
- 网页后台（`/admin`）目前只有中文。
- 拥有吊坠的那部手机丢了，要用 USB 重刷才能解绑。
- 有的免费 Apple ID 签不了 HealthKit：用 `./configure.sh --no-health`，App 就不读 Apple Watch 的数据。

## 仓库结构

| 路径 | 内容 |
|---|---|
| `setup.sh`、`scripts/` | 一条命令装服务端、下载模型、隐私检查 |
| `server/` | 家里的服务端（`yuyin_server.py`，Python + aiohttp）和网页后台（`admin/`） |
| `asr/` | 本地转写服务（sherpa-onnx：Qwen3-ASR、SenseVoice、认人、声音分类） |
| `app/ios/` | iPhone App（SwiftUI，iOS 17），用 XcodeGen 生成工程 |
| `firmware/` | 吊坠固件：在 Omi Friend v1.0.4 上打的补丁，附编好的固件 |
| `hardware/` | 零件清单和组装说明 |
| `tools/` | `phone_sim.py`（假装是手机，用来测试）、`ble_dfu.py`（蓝牙刷固件） |

## 参与

最有用的贡献，是照着做一个，然后告诉我你卡在了哪。也非常欢迎翻译、安卓端、其他 Linux 发行版的安装说明。先看 [CONTRIBUTING.md](CONTRIBUTING.md)；提问和晒你做的吊坠，去[讨论区](https://github.com/leemingynng-create/yuyin/discussions)。issue 和 PR 用中文写完全没问题。

## 关注后续

每一步我都会写下来，包括踩的坑：[mingyang.dev](https://mingyang.dev) · [X @Mingyang_Lee_](https://x.com/Mingyang_Lee_) · [YouTube](https://www.youtube.com/@mingyangli6057)

## 致谢

基于 [Omi](https://github.com/BasedHardware/omi) DevKit 的硬件和固件（MIT）、[sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx)（Apache-2.0），以及 Qwen3-ASR、SenseVoice、Silero VAD、pyannote、3D-Speaker 模型。详见 [NOTICE.md](NOTICE.md)。

## 许可证

[MIT](LICENSE) © 2026 Mingyang
