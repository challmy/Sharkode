<a id="top"></a>
<a id="english"></a>

<details>
<summary><strong>English</strong>　·　Expand the full README</summary>

# Sharkode Community

**Your laptop is at home. Codex needs an answer.**

Sharkode lets you pick up a running Codex or Cursor session on your phone or tablet. Your code and tools stay on your Mac or Windows PC.

[Website](https://sharkode.cn/) · [Quick start](#en-start) · [Architecture](#en-architecture) · [Build](#en-build) · [Self-host](#en-configure) · [Source map](#en-source) · [Credits](#en-credits)

## From a notification to a running test

“Do we still need the old API?” Tap the notification to open the exact window where Codex asked. Scroll up to check the context, then hold to speak.

> Keep the old API. Run the tests and show me which ones fail.

![A voice draft beside the virtual keyboard and trackpad](docs/images/input-en.png)

Review the draft before sending. Use the trackpad and virtual keyboard to fix a filename, or attach a screenshot from your phone.

![Window and display picker beside the file transfer panel](docs/images/workspace-en.png)

Switch between one window, the desktop and individual displays. Once the tests start, put your phone away. Follow the window to get questions, approval requests and completion alerts.

![A task running in the Dynamic Island and a completed task on the Lock Screen](docs/images/activity-en.png)

Task detection varies by desktop app and version. Notifications, voice input and Live Activities require the relevant services and system permissions.

**Personal, non-commercial use only.** See the [license](LICENSE.md) for restrictions on business use and redistribution. Remote access requires [your own services and signing setup](#en-configure).

<a id="en-architecture"></a>

## How the devices connect

![Direct WebRTC between a phone and computer, with cloud signaling and an optional video relay](docs/images/architecture-en.png)

**How do the devices find each other?** [Cloud](Cloud/) verifies the account and device pairing, then exchanges connection details. [Peer](Peer/) uses WebRTC and ICE to test possible routes. [STUN](Peer/cmd/stun/) discovers public address mappings without carrying screen video.

**Where does the video go?** The [Mac](Mac/) or [Windows](Windows/) host captures a window or display. Video travels directly between devices when possible. On restricted networks, a [video relay](Cloud/preview.go) can take over if policy permits. Input and video can follow different routes.

<a id="en-first-frame"></a>

## From connection to first frame

![If permitted, relayed video can appear while direct paths are probed. The first usable direct frame triggers the switch.](docs/images/handoff-en.png)

A route can be ready while the screen is still blank. If you are investigating a slow start, trace these three steps.

1. **Find a path.** [Route detection](Peer/connection_progress.go) distinguishes LAN, public IPv6, IPv4 NAT traversal and virtual networks. Available interfaces determine which routes can be tested.
2. **Show the first frame.** The [Apple viewer](Shared/PeerPreview.swift) and [Android viewer](Android/src/cn/sharkode/mobile/DirectPreview.java) handle direct connections, waiting and recovery. If allowed, relayed video can appear while the direct path is starting up.
3. **Switch to direct video.** The viewer waits for a usable direct frame before switching. If input already feels responsive but the picture lags, check [frame assembly](Peer/video.go) and [Android decoding](Android/src/cn/sharkode/mobile/VideoDecoder.java).

<a id="en-start"></a>

## Quick start

To use the app, visit the [Sharkode website](https://sharkode.cn/). To explore the code, install **Go 1.26.2** and Git. Run these two tests in a macOS or Linux shell without a phone or an account.

```sh
git clone https://github.com/challmy/Sharkode.git
cd Sharkode
(cd Peer && go test -count=1 -v -run '^TestConnection(Progress|Kinds)$' .)
```

`PASS` verifies connection progress and route classification. Real-world connectivity needs a separate test. You can also clone from [Gitee](https://gitee.com/tyro-ch/sharkode-community) and enter that checkout.

From the repository root, start a local gateway with a temporary data directory.

```sh
cd Cloud
PULSE_STATE="$(mktemp -d)" go run .
```

Check the gateway in a second terminal.

```sh
curl -i http://127.0.0.1:48700/health
```

**HTTP 204** means the gateway is responding. The admin service listens on `127.0.0.1:48701`. This check does not pair a device. Each run creates a fresh temporary directory.

<details>
<summary><strong>Run the Cloud, Peer and Windows test suites</strong></summary>

Run these commands from the repository root.

```sh
(cd Cloud && go test ./...)
(cd Peer && go test ./...)
(cd Windows && go test ./...)
```

</details>

<a id="en-build"></a>

## Build the clients

<details>
<summary><strong>iPhone, iPad and Mac</strong></summary>

Start at the repository root on a Mac with Xcode, XcodeGen, Python 3 and Go.

```sh
bash Tools/build-peer.sh
python3 Tools/apple-project.py
open PulseLink.xcodeproj
```

Choose `PulseLink` for iPhone or iPad and `PulseLink Host` for Mac. The [project generator](Tools/apple-project.py) resolves Sparkle 2.10.1 through SwiftPM by default. Alternatively, place a verified copy of that version in `ThirdParty/Sparkle.framework` before generating the project.

For physical devices, configure your own development team, identifiers and capabilities. Grant Screen Recording and Accessibility permissions on the Mac.

</details>


<details>
<summary><strong>Android client</strong></summary>

Prepare JDK 21, Android SDK 35, Build Tools 35.0.0, NDK r27c and a local debug keystore. Set `ANDROID_HOME` and `ANDROID_NDK_HOME`. Install the tool versions pinned by the [Peer module](Peer/go.mod).

```sh
mobile=$(cd Peer && go list -m -f '{{.Version}}' golang.org/x/mobile)
go install "golang.org/x/mobile/cmd/gomobile@$mobile"
go install "golang.org/x/mobile/cmd/gobind@$mobile"
export PATH="$(go env GOPATH)/bin:$PATH"
bash Android/build-preview.sh
```

Find the arm64 debug APK in `build/android-preview/`. This repository includes the preview build process only.

**Experimental branch only; disabled by default.** On Android, **Settings → Built-in Tailscale** runs an embedded [Tailscale](https://github.com/tailscale/tailscale) `tsnet` node inside the app. Sign in with an auth key or a browser login link to join your tailnet for the Tailscale direct path; it does not install the Tailscale app or occupy the system VPN slot. While connected, you can pick an Exit Node (optionally keeping its LAN reachable), accept subnet routes, inspect learned routes and the tailnet device list, and resolve MagicDNS names. These settings only affect the app's embedded socket, not system networking. Login state and routing preferences stay in app-private storage, and the node state is cleared when you sign out.

</details>


<details>
<summary><strong>Windows client</strong></summary>

```sh
mkdir -p build
(cd Windows && GOOS=windows GOARCH=amd64 go build -o ../build/host.exe .)
```

This produces the x64 host executable. Supply WebView2 and the video helper separately. See [Windows capture](Windows/window_windows.go).

</details>

<a id="en-configure"></a>

## Sharkode Pilot

[Set up and test Pilot](Experiments/Pilot/README.md) on a Mac host. Connect a paired phone directly to the main display. Voice commands use your own speech and model configuration. Pilot and Skydive share the mobile access policy.

## Connect to your own services

Locate placeholders for service addresses, download checks and update keys.

```sh
git grep -n -E 'example[.]invalid|gateway.*example.*invalid|192[.]0[.]2[.]45|REPLACE_WITH_OWN'
```

- **Network.** Set up a gateway domain, TLS, direct discovery and STUN. Update client addresses and download validation rules together.
- **Identity and updates.** Supply your own app identifiers and update signing keys. Keep pairing, permission and signature checks enabled. The included Apple root certificate verifies signatures.
- **Optional services.** Configure login, mail, push notifications, voice and payments as needed. Product IDs and operational data are examples. Keep private keys and credentials outside the repository.

This snapshot excludes official accounts, user data, production credentials and release pipelines. Self-hosted pairing, push and payments still need end-to-end verification.

<a id="en-source"></a>

## Source map

| Area | Entry points |
| --- | --- |
| Apple client | [Main view](Phone/PhoneApp.swift) · [State](Phone/PhoneModel.swift) · [Widgets](Widgets/) · [Live Activities](LiveActivity/) |
| Android client | [Main view](Android/src/cn/sharkode/mobile/Main.java) · [Connection card](Android/src/cn/sharkode/mobile/ConnectionCard.java) · [Frame timing](Android/src/cn/sharkode/mobile/VideoDeliveryClock.java) |
| Desktop hosts | [Mac Host](Mac/Host.swift) · [Mac desktop](Mac/Desktop.swift) · [Windows](Windows/) · [Pilot](Experiments/Pilot/) |
| Transport | [Peer](Peer/peer.go) · [ICE](Peer/pionice/) · [Apple protocol](Shared/Protocol.swift) |
| Cloud and admin | [Gateway](Cloud/main.go) · [Task alerts](Cloud/task_watch.go) · [Admin API](Cloud/admin.go) · [Console assets](Web/console-kit/) |

<a id="en-credits"></a>

## Open source credits

The sharks on the cover come from the app’s ASCII scene. Here are the projects behind the animation, networking and interface.

| Project | How Sharkode uses it |
| --- | --- |
| [ASCII Sharks](https://github.com/stackedlol/ascii-sharks) · drewdi | Shark motion and character rendering. We adapted the species, grid density and pause behavior. [Scene](ThirdParty/SharkScene/scene.ts) · [Source and pinned revision](ThirdParty/SharkScene/SOURCE.md) · [MIT](ThirdParty/SharkScene/LICENSE) |
| [DistortionWavesKit](https://github.com/Jakubantalik/Libraries.dev) · Jakub Antalik | Wave transitions and refraction on Apple devices. [SwiftUI and Metal source](ThirdParty/DistortionWavesKit/Sources/DistortionWavesKit/) · [MIT](ThirdParty/DistortionWavesKit/LICENSE) |
| [Liquid Glass UI](https://liquidglass.onemorethink.dev/) | Visual and interaction inspiration, especially [Sweep](https://liquidglass.onemorethink.dev/docs/sweep) and [Action Button](https://liquidglass.onemorethink.dev/docs/action-button) |
| [Pion WebRTC](https://github.com/pion/webrtc) · [Pion ICE](https://github.com/pion/ice) | Cross-platform real-time connections and route discovery. [Notices](ThirdParty/Peer-NOTICES.txt) · [ICE license](Peer/pionice/LICENSE) |
| [Sparkle](https://github.com/sparkle-project/Sparkle) | macOS updates. [License](ThirdParty/Sparkle-LICENSE) |
| [Tailscale](https://github.com/tailscale/tailscale) · tsnet | Embedded Android tailnet node that does not occupy the system VPN slot. [Notices](ThirdParty/Peer-NOTICES.txt) · [BSD-3-Clause](https://github.com/tailscale/tailscale/blob/main/LICENSE) |
| [Apache ECharts](https://github.com/apache/echarts) · [Tom Select](https://github.com/orchidjs/tom-select) | Charts and filters for the admin console. [Assets and licenses](Web/console-kit/vendor/) |

## Community contributors

| Contributor | Contribution |
| --- | --- |
| [BlanCat (@BlanCatOra)](https://github.com/BlanCatOra) | [#2](https://github.com/challmy/Sharkode/pull/2) · Embedded Tailscale for Android and connection tests. Available on the [experimental branch](https://github.com/challmy/Sharkode/tree/experimental/tailscale) only. |
| [Kerwin (@JinHaocong)](https://github.com/JinHaocong) | [#62](https://github.com/challmy/Sharkode/pull/62) · Manual IPv4, IPv6 and DDNS endpoints for iOS, shared ICE support and connection tests.  [#66](https://github.com/challmy/Sharkode/pull/66) · System VPN routing and loopback delivery |
| [@otaku-8bit](https://github.com/otaku-8bit) | [#63](https://github.com/challmy/Sharkode/pull/63) · [#64](https://github.com/challmy/Sharkode/pull/64) · Android magnifier and landscape pointer controls · [#65](https://github.com/challmy/Sharkode/pull/65) · [#72](https://github.com/challmy/Sharkode/pull/72) · [#73](https://github.com/challmy/Sharkode/pull/73) · Fullscreen controls, task notifications and forwarding |
| [@snuffpic](https://github.com/snuffpic) | [#60](https://github.com/challmy/Sharkode/pull/60) · Agent Hub session filtering design · [#76](https://github.com/challmy/Sharkode/pull/76) · [#77](https://github.com/challmy/Sharkode/pull/77) · [#78](https://github.com/challmy/Sharkode/pull/78) · [#79](https://github.com/challmy/Sharkode/pull/79) · Process, gateway, capture and account fixes |
| [@Ab1Nxx](https://github.com/Ab1Nxx) | [#69](https://github.com/challmy/Sharkode/pull/69) · Settings edge swipe |
| [@Ysev7n](https://github.com/Ysev7n) | [#70](https://github.com/challmy/Sharkode/pull/70) · Read-only Canvas sessions on Windows · [#75](https://github.com/challmy/Sharkode/pull/75) · Submission and approval checks |
| [@tanlei888](https://github.com/tanlei888) | [#80](https://github.com/challmy/Sharkode/pull/80) · Read-only local Codex history on Windows |
| [山川 (@shanchuan1)](https://github.com/shanchuan1) | [#57](https://github.com/challmy/Sharkode/pull/57) · Bilingual pull request template and issue chooser. |
| [@FuzzyLogic112](https://github.com/FuzzyLogic112) | [#58](https://github.com/challmy/Sharkode/pull/58) · Aligned the Chinese and English contribution guides. |

## Contact and contributing

[Email TYRO](mailto:chtyro@icloud.com) · [Report an issue](https://github.com/challmy/Sharkode/issues/new/choose) · [Contributing](CONTRIBUTING.md) · [Changelog](CHANGELOG.md)

For connection issues, include both app versions, the network type and steps to reproduce. Redact accounts, pairing codes, tokens and private windows from screenshots.

</details>

<a id="zh"></a>

![Sharkode Community · Control desktop AI coding sessions from your phone](docs/images/cover.png)

# Sharkode Community

**人离开了电脑，Codex 还在等你回一句话。**

用手机或平板接着操作 Mac 和 Windows 上的 Codex、Cursor。代码、工具和对话都留在原来的电脑上。

[访问官网](https://sharkode.cn/) · [快速开始](#start) · [系统架构](#architecture) · [客户端构建](#build) · [自建服务](#configure) · [源码地图](#source) · [致谢](#credits)

## 从一条通知，到下一轮测试

「旧接口还要保留吗？」轻点通知，回到 Codex 提问的那个窗口。往上翻两条消息，确认上下文，按住说话。

> 保留旧接口。先跑一遍测试，把失败的用例列给我。

![语音草稿与虚拟键盘、触摸板](docs/images/input.png)

松手后先看草稿。文件名听错了，就用触摸板定位，切到虚拟键盘改好再发。要复现一个问题，也可以直接从手机传张截图。

![切换窗口和显示器，以及向电脑传送附件](docs/images/workspace.png)

从单个窗口切到整块桌面，或换一台显示器对照浏览器和编辑器。测试跑起来，就可以收起手机了。关注窗口后，需要补充信息、审批或任务完成时，手机会再提醒你。

![同一个任务在灵动岛显示运行中，完成后在锁屏显示结果](docs/images/activity.png)

任务识别能力随电脑端应用及其版本变化。通知、语音和实时活动需要相应的服务与系统权限。

**仅限个人非商业使用。** 商用、企业内部使用及对外分发请参阅[许可条款](LICENSE.md)。完整远控需要[配置自己的服务和签名](#configure)。

<a id="architecture"></a>

## 系统架构

![手机和平板与电脑通过 WebRTC 直连，Cloud 负责账号、配对和信令，并在允许时中转画面](docs/images/architecture.png)

**谁负责建立连接？** [Cloud](Cloud/) 验证账号与设备关系，帮助两端交换连接信息。[Peer](Peer/) 使用 WebRTC 和 ICE 探测可用路径，借助 [STUN](Peer/cmd/stun/) 发现公网映射。STUN 不转发桌面画面。

**谁负责传输画面？** [Mac](Mac/) 或 [Windows](Windows/) 采集窗口与显示器。直连可用时，两端直接传输画面。网络受限且策略允许时，[画面中转服务](Cloud/preview.go) 可以接手。画面和操作指令可走不同路径。

<a id="first-frame"></a>

## 从连接到首帧

![自动模式优先尝试直连，允许中转时可先显示中转画面，收到有效直连帧后再切换](docs/images/handoff.png)

在连接卡里看到某一条线路可用，和在屏幕上看到第一帧，是两个时间点。排查等待时间时，可以沿着下面三步读代码。

1. **找路** · [线路探测](Peer/connection_progress.go) 区分局域网、IPv6、IPv4 NAT 穿透和虚拟网络。实际参与探测的线路由网络环境决定。
2. **出画** · [Apple 画面调度](Shared/PeerPreview.swift) 和 [Android 直连预览](Android/src/cn/sharkode/mobile/DirectPreview.java) 处理直连、等待和恢复。中转受限时会遵守服务端策略。
3. **接手** · 直连恢复后，以有效画面作为切换依据。若连接已经建立但画面仍慢，可以继续看 [视频组帧](Peer/video.go) 和 [Android 解码](Android/src/cn/sharkode/mobile/VideoDecoder.java)。

<a id="start"></a>

## 快速开始

想直接使用，请到 [Sharkode 官网](https://sharkode.cn/)。想先看代码，准备 **Go 1.26.2** 和 Git，在 macOS 或 Linux 终端运行下面两项测试，无需手机或账号。

```sh
git clone https://github.com/challmy/Sharkode.git
cd Sharkode
(cd Peer && go test -count=1 -v -run '^TestConnection(Progress|Kinds)$' .)
```

看到 `PASS` 表示连接进度与线路分类测试通过，实际网络的直连表现仍需单独测试。也可以从 [Gitee](https://gitee.com/tyro-ch/sharkode-community) 克隆，进入对应仓库目录即可。

接下来，在仓库根目录启动使用临时数据目录的本地网关。

```sh
cd Cloud
PULSE_STATE="$(mktemp -d)" go run .
```

在另一个终端检查服务。

```sh
curl -i http://127.0.0.1:48700/health
```

收到 **HTTP 204** 表示网关正常响应。管理服务监听本机 `127.0.0.1:48701`。这一步不需要手机，也不会完成设备配对。每次执行上面的启动命令都会新建临时目录。

<details>
<summary><strong>运行 Cloud、Peer 和 Windows 模块测试</strong></summary>

以下命令从仓库根目录运行。

```sh
(cd Cloud && go test ./...)
(cd Peer && go test ./...)
(cd Windows && go test ./...)
```

</details>

<a id="build"></a>

## 客户端构建

<details>
<summary><strong>iPhone、iPad 与 Mac</strong></summary>

回到仓库根目录。在装有 Xcode、XcodeGen、Python 3 和 Go 的 Mac 上运行。

```sh
bash Tools/build-peer.sh
python3 Tools/apple-project.py
open PulseLink.xcodeproj
```

选用 `PulseLink` 构建移动端，或用 `PulseLink Host` 构建 Mac 被控端。[工程生成脚本](Tools/apple-project.py) 默认通过 SwiftPM 解析 Sparkle 2.10.1，也可在生成前将自行校验的同版本框架放入 `ThirdParty/Sparkle.framework`。

真机运行需配置自己的开发团队、应用标识和能力。Mac 端还需获得屏幕录制、辅助功能等系统授权。

</details>


<details>
<summary><strong>Android 客户端</strong></summary>

准备 JDK 21、Android SDK 35、Build Tools 35.0.0、NDK r27c 和本地调试 keystore。设置 `ANDROID_HOME` 与 `ANDROID_NDK_HOME` 后，按 [Peer 模块](Peer/go.mod) 锁定的版本安装工具。

```sh
mobile=$(cd Peer && go list -m -f '{{.Version}}' golang.org/x/mobile)
go install "golang.org/x/mobile/cmd/gomobile@$mobile"
go install "golang.org/x/mobile/cmd/gobind@$mobile"
export PATH="$(go env GOPATH)/bin:$PATH"
bash Android/build-preview.sh
```

**仅限实验分支，默认关闭。** Android 客户端内置 [Tailscale](https://github.com/tailscale/tailscale) `tsnet` 节点：在“设置 → 内置 Tailscale”中通过 Auth Key 或浏览器登录加入自己的 tailnet，应用内即可建立“Tailscale 虚拟网络直连”，不需要安装系统 Tailscale，也不会占用系统 VPN 槽位。连接后可选择 Exit Node（含是否允许访问其局域网）、接受子网路由、查看已学习网段与 tailnet 设备列表，并按 MagicDNS 名称解析地址；这些能力仅作用于应用内嵌 socket，不改变系统网络。登录状态与路由偏好保存在应用私有数据目录，退出登录时会清除节点状态。

在 `build/android-preview/` 查看 arm64 调试包。仓库只附带预览构建流程。

</details>


<details>
<summary><strong>Windows 客户端</strong></summary>

```sh
mkdir -p build
(cd Windows && GOOS=windows GOARCH=amd64 go build -o ../build/host.exe .)
```

这条命令生成 x64 主程序。运行所需的 WebView2 和视频助手需要另行准备，详见 [Windows 窗口采集](Windows/window_windows.go)。

</details>

<a id="configure"></a>

## Sharkode Pilot

在 Mac 上配置模型及权限，手机直连主屏幕后选择 Pilot。移动端与 Skydive 共用权益开关。参见 [Pilot 配置和测试](Experiments/Pilot/README.md)。

## 接入自建服务

先找到服务地址、下载校验规则与更新公钥占位符。

```sh
git grep -n -E 'example[.]invalid|gateway.*example.*invalid|192[.]0[.]2[.]45|REPLACE_WITH_OWN'
```

- **网络** · 配置自己的网关域名、TLS、直连发现和 STUN 服务，同步客户端地址与下载校验规则。
- **身份与更新** · 使用自己的应用标识和更新签名密钥。保留绑定、权限和签名校验。仓库中的 Apple 根证书用于验证签名。
- **可选服务** · 按需配置登录、邮件、推送、语音和支付。商品编号与运营数据均为示例，私钥与服务凭据请放在仓库外。

此快照不附带官方账号、用户数据、生产密钥和发布流水线。自建环境中的远程配对、推送和支付尚未完成端到端验收。

<a id="source"></a>

## 源码地图

| 从哪里开始 | 关键入口 |
| --- | --- |
| Apple 移动端 | [主界面](Phone/PhoneApp.swift) · [状态管理](Phone/PhoneModel.swift) · [小组件](Widgets/) · [实时活动](LiveActivity/) |
| Android 移动端 | [主界面](Android/src/cn/sharkode/mobile/Main.java) · [连接卡](Android/src/cn/sharkode/mobile/ConnectionCard.java) · [画面计时](Android/src/cn/sharkode/mobile/VideoDeliveryClock.java) |
| 电脑被控端 | [Mac Host](Mac/Host.swift) · [Mac 桌面](Mac/Desktop.swift) · [Windows](Windows/) · [Pilot](Experiments/Pilot/) |
| 连接与协议 | [Peer](Peer/peer.go) · [ICE](Peer/pionice/) · [Apple 共享协议](Shared/Protocol.swift) |
| 云端与管理 | [网关](Cloud/main.go) · [任务提醒](Cloud/task_watch.go) · [管理接口](Cloud/admin.go) · [后台界面资源](Web/console-kit/) |

<a id="credits"></a>

## 致谢

封面右侧的鲨鱼来自应用实际运行的 ASCII 场景。沿着这几条链接，可以从画面找到背后的人和代码。

| 项目 | 在 Sharkode 中的用途 |
| --- | --- |
| [ASCII Sharks](https://github.com/stackedlol/ascii-sharks) · drewdi | 鲨鱼游动模拟与字符渲染。我们调整了鱼种、网格密度和暂停行为。[场景源码](ThirdParty/SharkScene/scene.ts) · [来源与固定版本](ThirdParty/SharkScene/SOURCE.md) · [MIT](ThirdParty/SharkScene/LICENSE) |
| [DistortionWavesKit](https://github.com/Jakubantalik/Libraries.dev) · Jakub Antalik | Apple 端的光波转场与折射。[SwiftUI 与 Metal 源码](ThirdParty/DistortionWavesKit/Sources/DistortionWavesKit/) · [MIT](ThirdParty/DistortionWavesKit/LICENSE) |
| [Liquid Glass UI](https://liquidglass.onemorethink.dev/) | 玻璃质感和交互设计参考，尤其是 [Sweep](https://liquidglass.onemorethink.dev/docs/sweep) 与 [Action Button](https://liquidglass.onemorethink.dev/docs/action-button)。 |
| [Pion WebRTC](https://github.com/pion/webrtc) · [Pion ICE](https://github.com/pion/ice) | 支持跨平台实时连接与路径探测。[依赖声明](ThirdParty/Peer-NOTICES.txt) · [ICE 许可](Peer/pionice/LICENSE) |
| [Sparkle](https://github.com/sparkle-project/Sparkle) | macOS 应用更新。[许可文件](ThirdParty/Sparkle-LICENSE) |
| [Tailscale](https://github.com/tailscale/tailscale) · tsnet | Android 应用内嵌 tailnet 节点，不占用系统 VPN 槽位。[依赖声明](ThirdParty/Peer-NOTICES.txt) · [BSD-3-Clause](https://github.com/tailscale/tailscale/blob/main/LICENSE) |
| [Apache ECharts](https://github.com/apache/echarts) · [Tom Select](https://github.com/orchidjs/tom-select) | 管理后台的趋势图和筛选控件。[第三方资源与许可](Web/console-kit/vendor/) |

## 社区贡献者

| 贡献者 | 贡献内容 |
| --- | --- |
| [BlanCat (@BlanCatOra)](https://github.com/BlanCatOra) | [#2](https://github.com/challmy/Sharkode/pull/2) · Android 内置 Tailscale 与连接测试，目前仅在[实验分支](https://github.com/challmy/Sharkode/tree/experimental/tailscale)提供。 |
| [Kerwin (@JinHaocong)](https://github.com/JinHaocong) | [#62](https://github.com/challmy/Sharkode/pull/62) · iOS 手动直连地址、共享 ICE 连接能力和连通性测试，支持 IPv4、IPv6 与动态域名。  [#66](https://github.com/challmy/Sharkode/pull/66) · 系统 VPN 选路和 Mac 回环接收 |
| [@otaku-8bit](https://github.com/otaku-8bit) | [#63](https://github.com/challmy/Sharkode/pull/63) · [#64](https://github.com/challmy/Sharkode/pull/64) · Android 局部放大镜与横屏触摸板 · [#65](https://github.com/challmy/Sharkode/pull/65) · [#72](https://github.com/challmy/Sharkode/pull/72) · [#73](https://github.com/challmy/Sharkode/pull/73) · 全屏工具、多任务通知、选文转发 |
| [@snuffpic](https://github.com/snuffpic) | [#60](https://github.com/challmy/Sharkode/pull/60) · Agent Hub 会话过滤设计参考 · [#76](https://github.com/challmy/Sharkode/pull/76) · [#77](https://github.com/challmy/Sharkode/pull/77) · [#78](https://github.com/challmy/Sharkode/pull/78) · [#79](https://github.com/challmy/Sharkode/pull/79) · 进程执行、网关、编码及连接池优化 |
| [@Ab1Nxx](https://github.com/Ab1Nxx) | [#69](https://github.com/challmy/Sharkode/pull/69) · 设置页边缘滑动返回 |
| [@Ysev7n](https://github.com/Ysev7n) | [#70](https://github.com/challmy/Sharkode/pull/70) · Windows Canvas 本地会话只读支持 · [#75](https://github.com/challmy/Sharkode/pull/75) · 消息回执与审批校验 |
| [@tanlei888](https://github.com/tanlei888) | [#80](https://github.com/challmy/Sharkode/pull/80) · Windows 本地 Codex 历史会话只读访问 |
| [山川 (@shanchuan1)](https://github.com/shanchuan1) | [#57](https://github.com/challmy/Sharkode/pull/57) · 双语 PR 模板与 Issue 分类入口。 |
| [@FuzzyLogic112](https://github.com/FuzzyLogic112) | [#58](https://github.com/challmy/Sharkode/pull/58) · 补齐并对齐中英文贡献指南。 |

## 联系作者

[![给 TYRO 写信 · chtyro@icloud.com](docs/images/contact.png)](mailto:chtyro@icloud.com)

[反馈问题](https://github.com/challmy/Sharkode/issues/new/choose) · [参与指南](CONTRIBUTING.md) · [变更记录](CHANGELOG.md)

反馈连接问题时，请附上两端版本、网络类型和复现步骤。截图请先遮挡账号、配对码、令牌及私人窗口内容。

---

[GitHub](https://github.com/challmy/Sharkode)　·　[Gitee](https://gitee.com/tyro-ch/sharkode-community)　·　[chtyro@icloud.com](mailto:chtyro@icloud.com)　　[![GitHub Stars](https://img.shields.io/github/stars/challmy/Sharkode?style=flat-square&color=c53816&label=GitHub%20Stars)](https://github.com/challmy/Sharkode/stargazers)
