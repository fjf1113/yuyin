<div align="center">

<img src="docs/media/logo.png" width="96" alt="">

# 余音 Yuyin

**自己托管的 AI 记忆吊坠。你的声音不出家门。**

<a href="LICENSE"><img alt="License: MIT" src="https://img.shields.io/badge/license-MIT-0f1012?style=flat-square"></a>
<a href="https://github.com/leemingynng-create/yuyin/actions/workflows/ci.yml"><img alt="CI" src="https://img.shields.io/github/actions/workflow/status/leemingynng-create/yuyin/ci.yml?branch=main&style=flat-square&label=CI"></a>
<img alt="iPhone, iOS 17+" src="https://img.shields.io/badge/iPhone-iOS%2017%2B-0f1012?style=flat-square&logo=apple">
<img alt="服务端：macOS 或 Linux" src="https://img.shields.io/badge/server-macOS%20%7C%20Linux-0f1012?style=flat-square">
<a href="https://github.com/BasedHardware/omi"><img alt="硬件：Omi DevKit 1" src="https://img.shields.io/badge/hardware-Omi%20DevKit%201-0f1012?style=flat-square"></a>

[硬件](#一硬件) · [软件](#二软件) · [研究：续航 · 隐私 · 自定义 AI](#三研究) · [常见问题](#常见问题) · [制作记录](https://mingyang.dev/personal-ai-agent-1-hardware/) · [讨论区](https://github.com/leemingynng-create/yuyin/discussions) · [English](README.md)

<br>

<img src="docs/media/demo-zh.webp" width="240" alt="余音 iPhone App：设备、今日、总结、设置四栏">
<img src="docs/media/zh-today.jpg" width="240" alt="今日：按场景讲一天，有原话、做得好的和可以更好的">
<img src="docs/media/zh-summary.jpg" width="240" alt="总结：最多三条洞察，还有不收藏就会过期的灵感">

<sub>App 自带的演示数据，人和事都是编的，不是真实录音。</sub>

</div>

余音把一个开源的小吊坠，变成全天记录自己生活的录音机：吊坠在听，iPhone 把声音转给**你家里的电脑**，电脑在本地转写、分出是谁在说话；你愿意的话，再让 AI 把一天写成一小段故事：做了什么、压力在哪、哪里做得好、随口说出的想法。

> [!NOTE]
> 一个人做的项目，还在快速迭代。我自己的吊坠就跑在这套代码上，但还有不少毛糙的地方。照着做卡住了，请[提一个「制作求助」](https://github.com/leemingynng-create/yuyin/issues/new?template=build_help.yml)，每一条都会让这份教程更好。

## 先看这里

| | 要做什么 | 大概要多少 |
|---|---|---|
| **[一、硬件](#一硬件)** | 买 4 样零件，剪 1 根线、焊 2 个点，拖 1 个文件刷固件 | 零件约 ¥150，一个晚上 |
| **[二、软件](#二软件)** | 家里的电脑跑一条命令；iPhone 装 App、扫一个二维码 | 20 分钟 |
| **[三、研究](#三研究)** | 续航、隐私、自定义 AI：实测数据和结论 | 读 10 分钟 |

三项研究的结论：

- **续航：一次充满，白天戴、晚上关，4–5 天充一次。** 实测连续开着每小时掉约 2% 电，满电约能连续录 45–50 小时。
- **隐私：声音只到你家的电脑，AI 只收文字，也可以完全不用 AI。** 我读代码时发现原版 Omi 1.0.4 固件的声音通道不加密，旁人能连上听；余音固件改成了加密、一个吊坠只认一部手机。
- **自定义 AI：有五个插口。** 换模型、改提示词、用接口写你自己的 agent、复用本地转写、直接接吊坠的蓝牙。

## 怎么运作

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/media/architecture-zh-dark.svg">
    <img src="docs/media/architecture-zh-light.svg" width="480" alt="吊坠经加密蓝牙到 iPhone App，再经 HTTPS 到你家里的服务端和转写服务；可选地，只把整理好的文字发给你选的 AI">
  </picture>
</p>

吊坠把压缩好的声音（Opus）用蓝牙传给手机。手机把每 10 秒存成一个小文件，等家里的电脑确认收到才删，所以出门在外也不会丢。到了家里，电脑把说话切成句子，转成文字，认出你教过的声音，再把一天拼成一个个场景。只有整理好的文字才会发给 AI，而且只在你设置了的时候。

---

## 一、硬件

**一句话：XIAO nRF52840 Sense 主板 + 250 mAh 电池 + 拨动开关 + 3D 打印外壳。** 只剪一根黑线、焊两个点，刷固件只要拖一个文件。照的是开源的 [Omi DevKit 1](https://github.com/BasedHardware/omi)。如果你买到的是现成的 DevKit 1，直接跳到[第 3 步：烧录固件](#3-烧录固件)。

<p align="center">
  <img src="docs/media/pendant-real.jpg" width="380" alt="打开盖子的真实吊坠：上面是 XIAO 主板，下面是电池，侧边是拨动开关">
  <img src="docs/media/pendant-render.jpg" width="380" alt="同样零件的爆炸图：外壳、XIAO nRF52840 Sense、拨动开关、250 mAh 锂电池">
</p>
<p align="center"><sub>左：我自己的吊坠，盖子打开。右：同样零件的渲染图。</sub></p>

### 1. 采购清单

| 零件 | 买哪个 | 参考价 | 注意 |
|---|---|---|---|
| 主板 | Seeed Studio **XIAO nRF52840 Sense** | ¥100–130（海外约 $16） | 一定要带 **Sense** 的那版，不带的没有麦克风 |
| 电池 | **502030** 锂电池，3.7 V 250 mAh，**带保护板**和 PH2.0 插头 | ¥5–15 | 5 × 20 × 30 mm，正好放进外壳。淘宝搜「502030 锂电池 带保护板」 |
| 开关 | **SS12D00G3** 拨动开关 | 几毛钱，一般按包卖 | 插在电池的插头上，不用焊 |
| 外壳 | Omi DevKit 1 的[打印文件](https://github.com/BasedHardware/omi/tree/main/omi/hardware/triangle%20v1)（底壳 + 盖子） | 自己打约 8 克 PLA；找人代打 ¥10–30 | 约 44 mm 宽、16 mm 厚 |
| | **合计** | **约 ¥120–180** | 不含工具 |

<sub>2026 年 12 月的大致行情，以店铺为准。</sub>

第一次焊接还要准备这些工具：

| 工具 | 说明 |
|---|---|
| 可调温焊台 + 湿海绵 | 能调到 300–350 ℃ 就行，约 ¥60–200 |
| 焊锡丝 | 0.6–0.8 mm，带松香芯。含铅的更好焊（焊完洗手）；无铅的把温度调高到 350–380 ℃ |
| 剥线钳、斜口钳、镊子 | 剥 2 毫米线头、剪线、夹住线 |
| 万用表 | 量电压、查短路，约 ¥30–80 |
| 高温胶带 | 把主板粘在桌上，包住带电的线头 |
| USB-C **数据线** | 只能充电的线刷不了固件 |
| 3D 打印机 | 没有就找人代打 |

### 2. 焊接

> [!IMPORTANT]
> **唯一的铁律：红线和黑线的裸铜绝对不能碰在一起。只剪黑线，红线不动。** 烙铁只有两个位置：手里，或架子上。

<p align="center">
  <img src="docs/media/wiring-zh.svg" width="440" alt="接线图：剪断黑线，连着电池的一截 A 焊到 BAT−，连着插头的一截 B 焊到 BAT+；开关插进插头，不焊">
</p>

原理：电池本来带一个插头，把开关的两只脚插进插头，开关就成了插头两个孔之间的一座桥。剪断黑线后得到两个线头：

- **A**（连着电池的那截）→ 主板背面的 **BAT−**
- **B**（连着插头的那截）→ **BAT+**

B 虽然是黑线，走的却是正极：电从红线到插头，过开关，再从 B 进主板。**认焊盘上印的字，不认线的颜色。** 开关一关，主板就和电池彻底断开。

**步骤：**

1. **开焊台。** 温度调到 300–350 ℃，海绵浸湿后挤到不滴水。等 1–2 分钟，指示灯从常亮变成闪烁，就是到温了。
2. **烙铁头上锡。** 像握笔一样握住塑料手柄，焊锡丝抵住烙铁尖转一圈，尖端变成亮银色。在湿海绵上蹭一下。之后每焊一个点之前都蹭一下。
3. **先练手。** 剪一段废线：剥 2 毫米，把铜丝拧成一股，烙铁垫在下面，焊锡丝送到**铜丝**上（不是送到烙铁上），铜丝变银色就好了。做两次。
4. **量电池。** 万用表打到直流电压档，表笔碰插头的两个孔：3.6–4.2 V 是正常的。读数是负的说明表笔反了。
5. **剪黑线。** 开关先别插。在**离电池约 2 厘米**处只剪黑线，下手前看一眼：钳口里只有黑线。A 直接连着电池，剪完马上用胶带包住。
   让 B 留长一点：B 太短很容易被扯掉，我就掉过一次。
6. **两个线头上锡。** 先做 B，再做 A：剥 2 毫米、拧紧、上锡，和第 3 步一样。A 的线头不要碰任何金属。
7. **焊盘点锡。** 主板背面朝上，用胶带粘在桌上，**不插 USB**。在 BAT− 和 BAT+ 上各点一个小亮包，两个包不能连在一起。
8. **焊线。** 镊子夹着线，线头搭在锡包上，烙铁压住 2 秒；拿开烙铁后，镊子再稳住 3 秒。**A → BAT−，B → BAT+。** 焊完各轻轻拉一下，不掉才算数。
9. **检查。**
   - 万用表打到通断档（像声波的符号），两支表笔各碰一个焊点：**不响**才对。响了就是短路，先别插开关。
   - 用镊子把开关的中间脚和一侧的脚捏近一点，插进白色插头。
   - 直流电压档：BAT+ 和 BAT− 之间应该是 3.6–4.2 V（是 0 就把开关拨到另一边）；主板上印着 3V3 的孔和 GND 之间约 3.3 V。
   - 插上 USB-C，充电灯亮了，硬件就通了。
10. **收尾。** 开关拨到关。烙铁头上留一团锡再关焊台，凉 10 分钟。用含铅焊锡的话，用肥皂洗手。

<p align="center">
  <img src="docs/media/solder-pads.jpg" width="300" alt="主板背面：右边印着 BAT 的两个小焊盘，− 在上，+ 在下">
  <img src="docs/media/solder-done.jpg" width="400" alt="焊好的电池、主板和开关：开关插在白色插头上，没有焊">
</p>
<p align="center"><sub>左：主板背面，右边印着 BAT 的两个小焊盘就是目标。右：焊好的样子，开关插在白色插头上。</sub></p>

<details>
<summary><b>焊点好不好、出了问题怎么办</b></summary>

<br>

| 看到的 | 意思 | 怎么办 |
|---|---|---|
| 亮、像小山包 | 好 | 继续 |
| 发灰的球，一拉就掉 | 没焊上（冷焊） | 蘸一点松香，再加热 2 秒 |
| 两个焊盘被锡连在一起 | 连锡，等于短路 | **先拔掉开关**，把烙铁头蹭干净，再碰一下连着的地方，多余的锡会被带走 |
| 锡化不开 | 烙铁头氧化或没到温 | 蹭干净、重新上锡，等指示灯闪 |
| 线头老是跑 | 手不稳 | 用胶带把线粘在桌上，让线头自己搭在焊盘上 |

一个点不要连续烫超过 3 秒，等 10 秒再来。返工之前先把开关拔掉，电池和主板就断开了，安全得多。

</details>

<details>
<summary><b>安全（第一次拿烙铁先看）</b></summary>

<br>

- 只握塑料手柄。刚焊好的焊点等 10 秒再摸。烙铁掉了不要伸手接。
- 烙铁的线放在手臂外侧。不要甩烙铁，锡多了在海绵上蹭掉。离开桌子就关焊台。
- 冒的烟是松香，不是铅。小风扇从侧面吹，头在焊点侧面；戴眼镜比戴口罩更重要。
- 烫到了：流动的凉水冲 10–20 分钟。
- 电池发热、鼓包或有焦味：拔掉开关，把电池挪到远离易燃物的地方，停止操作。充电时别离开。

</details>

### 3. 烧录固件

要刷的是 `firmware/prebuilt/yuyin-1.0.4-yy5.uf2`：Omi 1.0.4 固件加上余音的补丁（蓝牙加密、同一时间只让一部手机连，详见[隐私](#隐私)）。**先刷再合盖**，第一次刷要按主板上的复位键。

| 吊坠现在是 | 用哪种方法 | 要按键吗 |
|---|---|---|
| 新主板，或者刷坏了起不来 | **A. 拖一个文件** | 要 |
| 已经是余音固件，想升级 | B. USB 线升级 | 不要 |
| 买来的 Omi 成品（原厂 1.0.4 固件） | C. 蓝牙升级 | 不要 |

**A. 拖一个文件（第一次都用这个）**

1. 用 USB-C 数据线把主板接到电脑。
2. **快速连按两下** USB-C 口旁边的小复位键。电脑上会多出一个叫 `XIAO-SENSE` 的盘。没出现就再按一次，节奏要快；还不行就换根线。
3. 把 `firmware/prebuilt/yuyin-1.0.4-yy5.uf2` 拖进这个盘。盘会自己消失，主板重启。macOS 可能提示「磁盘未正常推出」，不用管。

**B 和 C 要两个小工具**，装好服务端（[第二部分](#二软件)）之后在仓库目录里装：

```sh
.venv/bin/pip install adafruit-nrfutil bleak
```

```sh
# B. 已经是余音固件：USB 线升级，不用按键
ls /dev/cu.usbmodem*                          # 找到端口；Linux 上是 /dev/ttyACM0
stty -f /dev/cu.usbmodemXXXX 1200             # 让它进升级模式；Linux 用 stty -F
sleep 3
.venv/bin/adafruit-nrfutil dfu serial --package firmware/prebuilt/yuyin-1.0.4-yy5.zip \
  -p /dev/cu.usbmodemXXXX -b 115200 --singlebank

# C. 原厂 Omi 1.0.4：蓝牙升级，2–3 分钟
.venv/bin/python tools/ble_dfu.py firmware/prebuilt/yuyin-1.0.4-yy5.zip --name Friend
# 刷完它会自己启动。以后的升级可以直接在 App 里做：设备 → 固件 → 升级
```

**刷好了吗？** 主板的灯连上手机是蓝色，没连上是红色。App 里「添加吊坠」能看到 `Yuyin-XXXX`（后四位是它蓝牙地址的结尾），标着「可以添加 · 加密」。如果标的是「旧固件 · 没加密」，说明还是原厂固件。

<details>
<summary><b>想从源码编译固件</b></summary>

<br>

```sh
cd firmware && ./build.sh        # 第一次会下载 Zephyr SDK 和 nRF Connect SDK，约 3 GB
DEBUG=1 ./build.sh               # 带蓝牙配对的调试日志
```

产出在 `firmware/out/`。编译是可复现的：和 `prebuilt/` 里的文件一字节不差。改了什么、踩过哪些坑，见 [firmware/README.md](firmware/README.md)。

</details>

### 4. 打印外壳、装进去

**打印。** Omi 仓库里有现成的 Bambu Studio 工程，底壳和盖子已经摆好。打开后换成自己的机型，0.4 mm 喷嘴，核对四项：层高 0.16 mm、打开支撑、填充 100%、PLA。不要转动零件。我这边切片是 36 分钟、8 克。打完用镊子把支撑拔干净，尤其是 USB-C 口、开关缺口和挂绳孔这三处。

**装。** 盖子是卡扣，扣上以后很难再打开，所以先摆好、试过再扣：

1. 电池平放进底壳，主板叠在上面，USB-C 口对准壳壁上的开口。
2. 开关放进 USB-C 旁边的缺口，拨杆朝外。开关的身子要整个在壳壁内侧，只让拨杆伸出去。
3. 多出来的线轻轻盘起来，壳沿上不能压着线。
4. 不盖盖子，拨开开关：灯亮、拨杆拨得动、没有线被扯着，再沿边一圈把盖子按下去。扣不上就是里面有线或支撑挡着，打开看，别硬按。

**充电。** USB-C 从外壳开口露出来，不用拆。**充电时开关要拨到开**：关着的时候电池是断开的，充不进去，App 里的电量还会来回跳。

---

## 二、软件

家里的电脑跑两个后台服务：**余音服务**（端口 4450，收声音、存数据库、给 App 和网页后台提供接口）和**转写服务**（端口 4411，只在本机，负责转文字和认人）。iPhone App 负责接吊坠、缓存、上传。两边靠一个二维码配对。

### 1. 部署家里的服务

| | 最低 | 推荐 |
|---|---|---|
| 电脑 | 能一直开着的 Mac，或 Linux（Debian / Ubuntu，带 systemd） | Apple 芯片的 Mac。我用的是 M4 Mac mini，16 GB |
| 内存 | 8 GB（转写服务常驻约 3 GB） | 16 GB |
| 硬盘 | 模型 1.3 GB，加上每录 1 小时约 14 MB 原始声音 | 留 10 GB 以上 |
| 软件 | Python 3.10+；Mac 还要 [Homebrew](https://brew.sh) | |
| 网络 | 和手机在同一个局域网 | 出门也想传：加 [Tailscale](https://tailscale.com) |

**一条命令装好：**

```sh
git clone https://github.com/leemingynng-create/yuyin && cd yuyin
./setup.sh
```

它会依次：检查工具 → 装 Python 依赖（在 `.venv` 里）→ 下载语音模型（约 1.3 GB，只下一次，从 sherpa-onnx 官方发布页）→ 问你几个问题（语言、数据放哪、端口、要不要 AI），写进 `server/.env`（权限 600，不进仓库）→ 设网页后台的密码 → 装成后台服务、开机自动启动（Mac 用 launchd，Linux 用 systemd 用户服务）→ 最后打印一个**配对二维码**。

- 全新的 Debian / Ubuntu 先装基础包：`sudo apt install -y git python3-venv libopus0 bzip2 curl`。
- 想全部用默认值（不开 AI）：`./setup.sh --yes`。

**检查装好了没有：**

```sh
.venv/bin/python server/yuyin_server.py doctor     # 逐项检查模型、libopus、转写服务、AI、后台密码
```

<details>
<summary><b>日常维护：日志、睡眠、升级、备份、网页后台</b></summary>

<br>

| 要做的 | 怎么做 |
|---|---|
| 看日志 | Mac：`~/yuyin-data/logs/`；Linux：`journalctl --user -u yuyin-server -f` |
| 别让电脑睡着 | Mac：系统设置 → 能耗 → 打开「防止自动睡眠」 |
| Linux 退出登录后也要跑 | `loginctl enable-linger $USER` |
| 升级 | `git pull && ./setup.sh`（会保留你的设置） |
| 备份 | 整个数据文件夹（默认 `~/yuyin-data`）：数据库、原始声音、令牌都在里面 |
| 网页后台 | 浏览器打开 `http://<这台电脑的地址>:4450/admin`，用 setup 时设的密码登录。可以标注场景、核对转写（目前只有中文） |
| 重新出配对码 | `.venv/bin/python server/yuyin_server.py pair`（60 分钟内有效，只能配一台） |

</details>

<details>
<summary><b>出门在外也能传</b></summary>

<br>

手机会一直录，能连上家里的电脑时再传。想在任何地方都能传，推荐 [Tailscale](https://tailscale.com)：手机和电脑都装上、登录同一个账号，再把电脑的 Tailscale 地址加进去：

```sh
.venv/bin/python server/yuyin_server.py pair http://<电脑的 Tailscale 地址>:4450
```

App 会记住多个地址，哪个能连就用哪个。为什么推荐 Tailscale 而不是 Cloudflare Tunnel，见[隐私](#隐私)。

</details>

### 2. 安装 iPhone App

**方式 A：App Store（上架中）。** 上架后会在这里放链接。装好后和下面一样：扫码配对，添加吊坠。

**方式 B：现在就想用，自己编译。** 需要一台 Mac、[Xcode](https://apps.apple.com/app/xcode/id497799835)（免费）、一个 Apple ID（免费的也行）和一根数据线。

```sh
cd app/ios && ./configure.sh     # 装 XcodeGen，找到你的 Apple 团队，写一份私人配置，生成工程并打开 Xcode
```

在 Xcode 里选你的 iPhone，点 ▶。第一次装到手机上：

- iPhone 打开 设置 → 隐私与安全性 → **开发者模式**（会重启一次）。
- 免费 Apple ID 签的 App **7 天后过期**，到时候用 Xcode 再装一次；付费开发者账号是一年。
- 免费 Apple ID 签不了「健康」权限时，用 `./configure.sh --no-health`，App 就不读 Apple Watch 的数据。

**配对和添加吊坠（两种方式都一样）：**

1. **连上家里的电脑。** 用 iPhone 相机扫 `setup.sh` 最后打印的二维码，点「在余音中打开」。
2. **添加吊坠。** 打开吊坠的开关，放在手机旁边。App →「设备」→「添加吊坠」→ 点标着「可以添加 · 加密」的 `Yuyin-XXXX`。系统弹出「蓝牙配对请求」时点「配对」。只配这一次，以后靠近就自动连上。
3. **权限。** 蓝牙是必须的，通知建议打开。位置、运动、日历、健康都是可选的，在 设置 → 数据来源 里逐个开关。

**还没有吊坠？** 在「今日」长按标题 1 秒，就能看演示数据。或者用 `.venv/bin/python tools/phone_sim.py --wav 文件.wav`，把一段录音像手机一样传给服务端。

### 3. AI 选项

在 `./setup.sh` 里选，存在 `server/.env`。**转写永远在本机，这里选的只是「谁来写总结」。**

| `YUYIN_LLM_PROVIDER` | 需要什么 | 说明 |
|---|---|---|
| `none`（默认） | 什么都不用 | 转写、时间线、说话人、覆盖率。没有故事、灵感和洞察。 |
| `anthropic` | `ANTHROPIC_API_KEY` | Claude API，模型 `YUYIN_LLM_MODEL`（默认 `claude-opus-5-5`）。 |
| `claude-cli` | 装好并登录的 Claude Code | 用 `claude -p`，走你现有的订阅。 |
| `openai` | `YUYIN_LLM_URL`、`YUYIN_LLM_KEY`、`YUYIN_LLM_MODEL` | 任何 OpenAI 兼容接口：OpenAI、DeepSeek，或本机 [Ollama](https://ollama.com)（完全离线）。 |

### 4. 接下来：网页端和自定义客户端

- **网页端（计划中）。** 在浏览器里看一天的时间线、总结和灵感，不一定要用 iPhone。现在已有的 `/admin` 是数据后台，用来标注和核对转写。
- **自定义客户端（现在就能做）。** 服务端是普通的 HTTP + JSON，所有接口都列在 `server/yuyin_server.py` 开头。安卓、桌面、命令行、你自己的 agent 都可以接，做法见下面的[自定义 AI 开发](#自定义-ai-开发)。

---

## 三、研究

下面三项都基于我自己这枚吊坠的数据和这个仓库的代码。是推算出来的数字，会写明「推算」。

### 续航

**结论**

- **日常用法（白天戴 11–12 小时、晚上关开关）：4–5 天充一次。**
- 连续开着，电量每小时掉约 2 个百分点 → 满电约能连续录 **45–50 小时**（推算）。
- 关掉开关几乎不耗电；但只要开关开着，哪怕手机不在身边，吊坠也照样耗电。

**实测数据**（2026-12-01 到 12-14，我自己的吊坠，App 每次电量变化记一条，共 14,309 条读数）

| 情况 | 结果 |
|---|---|
| 连续开着、连着手机 | 平均每小时掉 **2.0%**（155 小时连着的数据）。最干净的一段：12-06 10:00 到 12-07 08:00，连续 22 小时，从 48% 掉到 1% |
| 一次充电用多久 | 12-03 到 12-07：从 90% 用到没电，约 **4 天**，期间录了 51 小时 |
| | 12-09 到 12-14：中途补过一次约 20% 的电，约 **5 天**，期间录了 68 小时 |
| 晚上关开关 | 关了 10–13 小时，读数基本不变 |
| 平均电流 | 约 **5 mA**（推算：250 mAh ÷ 约 49 小时） |
| 充满要多久 | 约 2.5–3 小时（推算：按 100 mA 充电电流） |
| 每天的数据量 | 每录 1 小时约 14 MB 原始声音，一天约 160 MB；默认留 30 天，约 5 GB |

App 里「约还能录几小时」按满电 39 小时估，比实测保守。

<details>
<summary><b>电都花在哪、为什么开关开着就耗电</b></summary>

<br>

固件一开机就打开麦克风和 Opus 编码，一直不停；连上手机就每秒发 100 个小包（约 32 kbps）。耗电的地方有四个（下面是推断，没有单独测过每一项）：

| 部分 | 什么时候在耗电 |
|---|---|
| 麦克风（PDM 采样，16 kHz） | 一直 |
| Opus 编码（主板的 CPU 在算） | 一直，没连手机时编完就扔掉 |
| 蓝牙发包 | 连着手机时 |
| 指示灯 | 一直亮：连上是蓝灯，没连上是红灯 |

所以**没连手机时并不省电**：麦克风、编码和红灯照样开着，只是声音被扔掉了。不戴的时候请关开关。

</details>

<details>
<summary><b>电量读数为什么会跳、App 怎么处理</b></summary>

<br>

- 吊坠没有电量计，固件每 15 秒量一次电池**电压**，查表换算成百分比。平时会上下差 1–3%。
- 刚充满后的第一个小时，读数会掉得比较快（电池表面电压在回落），不代表电池有问题。
- 充电时电压被充电器抬高，读数会虚高很多：我测过 12 分钟从 3% 读到 25%，其实只充进去约 8%。
- 开机第一次读数也常常不准（读到 100%，15 秒后变 0）。

App 的处理（`app/ios/Yuyin/BatteryGauge.swift`）：平时取最近几次的中位数，没在充电时只往下走；发现读数往上涨就当成在充电，改用「插上前的电量 + 按时间充进去的」来估；一分钟里在高低之间来回跳，就提示「充电时先打开开关」。

</details>

<details>
<summary><b>还能怎么更省电（都还没做）</b></summary>

<br>

| 做法 | 能省多少 | 代价 |
|---|---|---|
| 指示灯不常亮，改成隔几秒闪一下 | 改动最小的一项，没测具体多少 | 一眼看不到状态 |
| 没连手机时停掉麦克风和编码 | 离开手机时不再白白耗电 | 要改固件；离开手机的那段本来也录不下 |
| 吊坠上做静音检测，安静时不发包 | 省掉安静时段的蓝牙发包 | 可能吞掉句子开头；App 要能分清「安静」和「断了」 |
| 码率从 32 kbps 降到 16 kbps | 发的数据少一半 | 要重新测转写准确率 |
| 换更大的电池 | 和容量成正比 | 外壳要重画 |

想精确测电流，可以用 Nordic 的 Power Profiler Kit 串在电池线上。测出来的数欢迎发在[讨论区](https://github.com/leemingynng-create/yuyin/discussions)。

</details>

<details>
<summary><b>自己测：导出你的电量记录</b></summary>

<br>

App 会把吊坠每次的电量变化传给服务端（存在 `phone` 表）。在家里的电脑上：

```sh
sqlite3 ~/yuyin-data/yuyin.db "select datetime(t_ms/1000,'unixepoch','localtime'), json_extract(s,'$.bat')
  from phone where kind='pendant' and json_extract(s,'$.ev')='bat' order by t_ms;"
```

**手机这边：** App 靠蓝牙后台模式一直运行，每 10 秒存一个小文件、有网就传。它对 iPhone 电量的影响我还没有系统地测过。

</details>

### 隐私

**结论**

- **声音只到你家的电脑。** 不用注册，没有余音的云。转写、认人、声音分类都在本机跑。
- **吊坠和手机之间是加密的，一个吊坠只认一部手机。** 原版 Omi 1.0.4 固件做不到这一点，见下面。
- **AI 是可选的，只收文字，从来不收声音。** 选 `none` 或本机 Ollama，什么都不出门。

**我读代码时发现的问题：原版固件的声音通道不加密**

在 Omi「Friend」1.0.4 固件里，声音通道和固件升级通道的权限是普通的读写，不要求加密。吊坠一次只接一台设备，但只要你的手机没连着（刚开机、走远了、App 被关了），旁边任何人用一个通用的蓝牙调试 App 就能连上它、订阅声音，甚至往升级口写东西。余音的补丁把这些都改成了「必须加密」：

```diff
- BT_GATT_CHARACTERISTIC(&audio_characteristic_data_uuid.uuid, ..., BT_GATT_PERM_READ, ...)
+ BT_GATT_CHARACTERISTIC(&audio_characteristic_data_uuid.uuid, ..., BT_GATT_PERM_READ_ENCRYPT, ...)
```

再加上：同一时间只让一部手机连，连着的时候吊坠不再广播；没连着的时候别的手机可以配对（最多记 4 部）；没加密的连接 5 秒后断开（正在配对的给 60 秒）。完整改动见 [firmware/README.md](firmware/README.md)。我只看了 1.0.4，Omi 后来的固件可能已经改了。

**数据在哪、留多久、谁能看**

| 数据 | 在哪 | 留多久 | 谁能看 |
|---|---|---|---|
| 声音（吊坠 → 手机） | 加密的蓝牙链路；吊坠自己不存 | 不存 | 只有绑定的那部手机 |
| 声音缓存（手机上） | App 自己的文件夹，受 iOS 文件加密保护 | 家里的电脑确认收到就删 | 这部手机 |
| 原始声音（电脑上） | 数据文件夹的 `chunks/` | 默认 30 天（设置 → 原始声音留多久，可改成一直留） | 你电脑上的这个账号（文件夹权限 700） |
| 文字、场景、地点、心率 | 数据文件夹的 `yuyin.db`（SQLite） | 一直留，直到你删 | 同上 |
| 手机的令牌 | 手机存在钥匙串；电脑只存它的 SHA-256 | 可以随时作废 | |
| 发给 AI 的文字 | 你选的 AI 提供方 | 按提供方自己的数据政策 | 提供方 |

**发给 AI 的到底是什么：** 每个场景的转写原话（标着是我说的还是别人说的）、地点名、走路还是坐车、声音类型、心率信号；一天的回顾还会带上睡眠、锻炼和日历标题。在网页后台把一段时间标成「私密」后，这段不做总结、不做判断、不出卡片。用 `claude-cli` 时，`claude -p` 不开任何工具、不保存会话。

**防得住什么、防不住什么**

| 情况 | 防得住吗 | 说明 / 建议 |
|---|---|---|
| 旁人用蓝牙 App 连你的吊坠偷听 | 部分 | 手机连着吊坠时防得住（只让一部手机连，全程加密）。手机没连着时（走远了、关了蓝牙），附近的人可以配对连上。吊坠不在身边时把开关关掉 |
| 有人在你**第一次配对**的那一刻抢先配上 | 防不住 | 这是「Just Works」配对的极限（吊坠没有屏幕和按键，没法输配对码）。第一次配对在家里做 |
| 同一个 Wi-Fi 里的人看你家里的上传 | 防不住 | 家里局域网内走的是 HTTP。在意的话，家里也走 Tailscale（全程加密） |
| 出门时经 Cloudflare Tunnel 上传 | 部分 | 加密只到 Cloudflare，Cloudflare 那一端能看到内容。Tailscale 是端到端加密，更推荐 |
| 手机丢了 | 部分 | 在电脑上作废这台手机的令牌（见下面）；吊坠不用解绑，新手机直接配对就能用 |
| 别人拿到了你的电脑 | 靠系统 | 数据库没有另外加密：打开 FileVault（Mac）或全盘加密（Linux） |
| AI 提供方 | 看你选 | `none` 或本机 Ollama：什么都不出门 |

作废一台手机：

```sh
T=$(cat ~/yuyin-data/token)        # 主令牌，只在这台电脑上
curl -s -H "Authorization: Bearer $T" http://127.0.0.1:4450/v1/devices                 # 看有哪些手机
curl -s -X DELETE -H "Authorization: Bearer $T" http://127.0.0.1:4450/v1/devices/<id>    # 作废
```

其他细节：配对码 60 分钟内有效、只能用一次；同一个地址反复输错令牌会被限速；网页后台的密码用加盐的 scrypt 哈希保存，修改类请求要带自定义请求头（防跨站请求）。密钥只放在不进仓库的文件里：`server/.env`、`app/ios/Config.xcconfig` 和数据文件夹。

**对旁边的人**

吊坠会录下身边所有人说的话。**在你所在的地方，录下别人说话可能需要对方同意**：各地法律不一样，有的地方要求所有在场的人都同意。余音是用来记住你自己的一天的，请这样用它：

- 有别人在场时先说一声，或者在 App 里暂停聆听（设备 → 暂停聆听），或者直接关开关。
- 敏感的时段在网页后台标成「私密」。
- 原始声音只留需要的天数。

发现安全漏洞请看 [SECURITY.md](SECURITY.md)，不要发公开 issue。

### 自定义 AI 开发

**结论：有五个插口，从改一行配置到自己写客户端。**

| 插口 | 你能做什么 | 改哪里 |
|---|---|---|
| 1. 换模型 | 用任何 Claude 模型，或任何 OpenAI 兼容接口（包括本机 Ollama） | `server/.env` |
| 2. 改提示词 | 改总结的口吻、卡片的种类、洞察的规则 | `server/yuyin_server.py` 里的提示词 |
| 3. 用接口写自己的 agent | 拿一天的原话、问问题、接进你自己的工具 | HTTP 接口，不用改余音的代码 |
| 4. 复用本地转写 | 别的程序也用这套本地转写，接口和 OpenAI 一样 | `127.0.0.1:4411` |
| 5. 直接接吊坠 | 不用 iPhone，用电脑、树莓派或安卓接蓝牙 | 蓝牙协议 |

**插口 1：换模型。** 改 `server/.env` 里的 `YUYIN_LLM_PROVIDER` 和 `YUYIN_LLM_MODEL`（见上面的 [AI 选项](#3-ai-选项)），重启服务就生效。所有 AI 调用都经过同一个函数 `llm_json(http, system, user)`：传入提示词和材料，拿回 JSON；用哪家由配置决定，其余代码不用管。

**插口 2：改提示词。** 全部在 `server/yuyin_server.py` 里，都是普通的字符串常量：

| 常量 | 写什么 |
|---|---|
| `SUM_SYSTEM` | 每个场景的总结 |
| `JUDGE_SYSTEM` | 一段时间在干什么、压力多大 |
| `CARD_SYSTEM` | 卡片：表达、压力、待办、跟进、关心 |
| `DAY_SYSTEM` | 一天的回顾 |
| `INSIGHT_SYSTEM` | 近两周的洞察 |
| `SYNTH_SYSTEM` | 把收藏的灵感汇总成一段能直接用的文字 |
| `HABIT_SYSTEM`、`COUNT_SYSTEM` | 把一张卡片变成要练的说话习惯，再数犯了几次 |
| `ASK_SYSTEM` | 「问 AI」：带引用地回答你的问题 |

想加一种新的分析，就照着写一个提示词，调 `llm_json`。服务端设成 `YUYIN_LANG=en` 时，会在每个提示词后面加一句「用英文写」。

**插口 3：用接口写你自己的 agent。** 先给你的程序单独配对一个「设备」，拿到它自己的令牌（不要直接用主令牌）：

```sh
.venv/bin/python server/yuyin_server.py pair      # 打印 yuyin://pair?u=…&c=<配对码>，取 c= 后面那段
curl -s -X POST http://127.0.0.1:4450/v1/pair -H 'Content-Type: application/json' \
  -d '{"code":"<配对码>","name":"my-agent"}'     # 回 {"token": "...", ...}
```

然后就能取数据、问问题：

```sh
T=<上面拿到的 token>
curl -s -H "Authorization: Bearer $T" "http://127.0.0.1:4450/v1/day?date=$(date +%F)"      # 今天的全部
curl -s -X POST -H "Authorization: Bearer $T" -H 'Content-Type: application/json' \
  -d '{"q":"我这周答应过别人什么？"}' http://127.0.0.1:4450/v1/ask                          # 带引用的回答
```

| 想要 | 接口 |
|---|---|
| 某一天的全部：场景、句子、地点、心率 | `GET /v1/day?date=YYYY-MM-DD` |
| 哪些天有数据 | `GET /v1/days` |
| 一段时间的原文，分页 | `GET /v1/lines?from=<毫秒>&to=<毫秒>&limit=150` |
| 问一个问题，带原话引用 | `POST /v1/ask {"q": "…"}` |
| 轨迹、心率 | `GET /v1/track?date=…`、`GET /v1/hr?date=…` |
| 听某一句的原始声音 | `GET /v1/audio?id=<句子 id>` |

完整的接口列在 `server/yuyin_server.py` 开头。比如每天晚上把 `/v1/day` 的结果交给你自己的模型写日记，或者把待办推到你的笔记软件。用完了可以在电脑上作废这个令牌（见[隐私](#隐私)）。

**插口 4：复用本地转写。** 转写服务默认只听 `127.0.0.1:4411`，有一个和 OpenAI 一样的接口，本机上的任何程序都能用：

```sh
curl -s http://127.0.0.1:4411/v1/audio/transcriptions -F file=@会议.wav -F model=auto
```

还有教声音（`/v1/speakers/<名字>`）、认人（`/v1/speakers/identify`）、判断声音类型（`/v1/tag`），见 `asr/server.py` 开头。反过来，也可以把余音的转写换成你自己的服务：同样的 `/v1/transcribe` 接口，填在 `YUYIN_ASR`，或者填在 `YUYIN_VOICE` 当备用。

**插口 5：直接接吊坠。** 吊坠用的是 Omi 的蓝牙协议：

- 声音服务 `19B10000-E8F2-537E-4F6C-D104768A1214`，声音数据 `19B10001-…`（通知）。每条通知前 3 个字节是包序号，后面是 Opus 数据（16 kHz 单声道，每帧 10 毫秒，约 32 kbps）。
- 电量用标准的电池服务（`180F` / `2A19`），每 15 秒更新一次。
- 余音固件要求加密配对，而且同一时间只让一部手机连：要让电脑直接接，先在 App 里断开吊坠。

可以直接参考 `tools/phone_sim.py --ble`：它用 [bleak](https://github.com/hbldh/bleak) 在电脑上接吊坠，再按手机的格式传给服务端，不到 60 行。

> [!WARNING]
> 自己接 AI 时，发出去的是你和身边人的原话。用云端模型前想清楚给谁看；标了「私密」的时段，你自己的代码也应该跳过。

---

## 常见问题

<details>
<summary><b>和 Omi 有什么不同？</b></summary>

<br>

[Omi](https://github.com/BasedHardware/omi) 是一整套平台：手机和电脑 App、后端、插件。余音用的是 Omi DevKit 1 的硬件和固件，其余部分换成一套你在家里跑的小系统：本地转写、可选的 AI，和一个专门用来回看一天的 App。

</details>

<details>
<summary><b>吊坠还能用 Omi 的 App 吗？</b></summary>

<br>

刷了余音固件后不行：它只和第一部配对的手机走加密连接。想换回去，随时可以用同样的方法刷回 Omi 的固件（连按两下复位键，拖文件）。

</details>

<details>
<summary><b>不用 AI 能用吗？</b></summary>

<br>

能。`YUYIN_LLM_PROVIDER=none` 时有转写、时间线、说话人和覆盖率；AI 负责一天的故事、洞察和灵感。

</details>

<details>
<summary><b>有安卓版吗？</b></summary>

<br>

还没有。服务端就是普通的 HTTP 和 JSON，蓝牙协议也写在上面，非常欢迎有人做安卓端，见 [CONTRIBUTING.md](CONTRIBUTING.md)。

</details>

<details>
<summary><b>能转写哪些语言？</b></summary>

<br>

我每天用的是普通话、英语和中英混说。Qwen3-ASR 和 SenseVoice 还支持粤语、日语、韩语等，但我在这里没测过。

</details>

<details>
<summary><b>电池能用多久？</b></summary>

<br>

白天戴、晚上关开关，4–5 天充一次；连续开着约 45–50 小时。实测数据见[续航](#续航)。

</details>

## 已知不足

- App Store 版还在上架中，现在要自己用 Xcode 装。
- 「问 AI」检索原话时，还没有跳过标了「私密」的时段（总结、判断和卡片已经跳过了）。
- 还没有一键删除某一天数据的功能。
- 家里局域网内上传走的是 HTTP；要全程加密请用 Tailscale。
- 网页后台（`/admin`）目前只有中文。
- 拥有吊坠的那部手机丢了，要用 USB 重刷才能解绑。
- 有的免费 Apple ID 签不了「健康」权限：用 `./configure.sh --no-health`。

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

最有用的贡献，是照着做一个，然后告诉我你卡在了哪。也非常欢迎翻译、安卓端、网页端、其他 Linux 发行版的安装说明。先看 [CONTRIBUTING.md](CONTRIBUTING.md)；提问和晒你做的吊坠，去[讨论区](https://github.com/leemingynng-create/yuyin/discussions)。issue 和 PR 用中文写完全没问题。

## 关注后续

每一步我都会写下来，包括踩的坑：[mingyang.dev](https://mingyang.dev) · [X @Mingyang_Lee_](https://x.com/Mingyang_Lee_) · [YouTube](https://www.youtube.com/@mingyangli6057)

## 致谢

基于 [Omi](https://github.com/BasedHardware/omi) DevKit 的硬件和固件（MIT）、[sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx)（Apache-2.0），以及 Qwen3-ASR、SenseVoice、Silero VAD、pyannote、3D-Speaker 模型。详见 [NOTICE.md](NOTICE.md)。

## 许可证

[MIT](LICENSE) © 2026 Mingyang
