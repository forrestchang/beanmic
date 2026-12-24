<img align="right" src="docs/app-icon.png" width="88" alt="BeanMic" />

# BeanMic

**Use your Anker soundcore Work (D3200 / Feishu AI Recording Bean) as a real-time macOS external microphone — works even in MacBook clamshell mode.**

[中文说明](README.zh-CN.md)

## Why BeanMic?

Apple Silicon and T2 MacBooks physically disconnect the built-in microphone when the lid is closed. Meanwhile, the **soundcore Work (D3200)** wearable clip-on recorder (including the domestic Feishu edition) isn't exposed as a standard macOS audio input device.

**BeanMic** is a lightweight native macOS menu bar app that bridges the recorder's encrypted BLE live audio stream (**48 kHz full-band Opus**) directly into **[BlackHole 2ch](https://existential.audio/blackhole/)**, so any macOS voice input method (Chatterfly, Typeless, Wispr Flow, Superwhisper, Apple Dictation, etc.) or app can use it as a regular external microphone.

## Features

- **48 kHz live virtual microphone**: Decrypts and decodes the D3200 BLE live audio stream via Apple AudioToolbox and routes it directly to `BlackHole 2ch`.
- **Two usage modes**:
  - **Always-On Mic Mode (Recommended)**: Keep the recorder running continuously and trigger your voice input method with your regular keyboard shortcut (e.g., `fn`). Zero cold-start latency.
  - **Button → Shortcut Mode**: Optionally bind the recorder's physical button to synthesize `fn`, `⌥ Space`, or `⌃ Space` on macOS (plus optional reverse sync when pressing keyboard `fn`). WeType users can also select Left `⌥` + Left `⌘`.
- **Built for all-day use**:
  - Constant O(1) memory streaming (no unbounded frame accumulation).
  - Auto-recovers when macOS audio routes change (`AVAudioEngineConfigurationChange`) or when Bluetooth reconnects mid-recording.
  - Protects `BlackHole 2ch` against input-method audio ducking/muting.
  - Auto-cleans temporary recordings from the device when a session stops.
  - Native **Launch at Login** support.
- **Zero cloud, zero external dependencies**: Pure Swift using Apple frameworks (`CoreBluetooth`, `CryptoKit`, `AudioToolbox`, `AVFoundation`, `CoreAudio`). Tested on macOS Apple Silicon with firmware `04.92`.

## Prerequisites

- macOS 14+ (Apple Silicon recommended)
- Xcode / Swift toolchain (`swift build`)
- [BlackHole 2ch](https://existential.audio/blackhole/) virtual audio driver:

```bash
brew install blackhole-2ch && sudo killall coreaudiod
```

## Build & Install

```bash
git clone https://github.com/forrestchang/beanmic.git
cd beanmic
chmod +x scripts/build-app.sh
./scripts/build-app.sh
open ~/Applications/BeanMic.app
```

## Setup

1. Grant **Bluetooth** permission when macOS prompts on first launch.
2. In **System Settings → Sound → Input** (or inside your voice input app), select **`BlackHole 2ch`**.
3. Press the button on your soundcore Work (or click **Start Recording** in the BeanMic menu bar).
   - **Recommended**: Keep button binding set to **Mic Only** and use your normal keyboard hotkey (`fn`, etc.) in your voice input app for instant zero-latency dictation.
   - **Optional**: If you want the recorder's button to trigger a macOS shortcut (`fn`, `⌥ Space`, `⌃ Space`), select it in the menu bar and grant **Accessibility** permission.

### Menu bar icons

![Ready, recording, interrupted, disconnected, and low battery while ready or recording](docs/menu-bar.png)

From left to right, the first four icons show **ready**, **recording**, **audio interrupted**, and **disconnected**. The last two show how the battery badge appears when the recorder or case is below 20% and isn’t charging. Hover over the icon to see which one needs charging and its remaining charge.

### WeType (微信输入法)

1. In WeType's voice input settings, set **Start Voice Input** (启动语音输入) to **Left Option + Left Command** and select `BlackHole 2ch`. Enable global shortcuts if you want to start dictation while another input method is selected.
2. In BeanMic's **Button Binding** menu, choose **左 ⌥ + 左 ⌘（微信输入法）** and grant BeanMic Accessibility permission.
3. With the recorder connected and idle, focus a text field. Press the button once to start dictation and again to finish. WeType inserts the text. BeanMic never presses Return. The menu bar's start and stop controls work the same way.

This mode disables keyboard `fn` sync. Reconnecting to an ongoing recording does not start a new dictation. On macOS 14.2 and later, BeanMic checks WeType's microphone activity to avoid toggling dictation twice. If the status is unavailable, use the recorder for both presses.

## Firmware Requiring Binding-Key Auth (e.g. Feishu Edition `05.00`)

Newer auth-gated firmware (such as Feishu edition `05.00`) returns `0xFF` to `1A/07` (live stream) and `1B/0E` (file list) unless the host authenticates with `0B/8B` on each connection.

- **Unchanged legacy path**: If no credentials file is present, BeanMic sends no auth frames and behaves exactly as before on `04.82` / `04.92`.
- **External credentials only**: BeanMic intentionally does **not** perform bind/unbind (`0B/87`). You must obtain `d3200-auth.json` externally (for example, using the CLI in [imraywang/openbean#3](https://github.com/imraywang/openbean/pull/3)) and store it with `chmod 600`.
- **Search order** (first existing file wins):
  1. `$BEANMIC_AUTH_FILE` (if set)
  2. `~/.local/share/beanmic/d3200-auth.json`
  3. `~/Library/Application Support/openbean/d3200-auth.json`
- **Format**:
  ```json
  {"accountId": "<account-id>", "bindingKeyHex": "<64-hex-chars>"}
  ```
  (An optional `"email"` field triggers `0B/03` before `0B/8B` when present.)
- **Unbinding risks**: Only an unbound recorder accepts a new bind. Unbinding in the official soundcore / Feishu app can **erase existing recordings on the device**, and binding the recorder back to the official app later invalidates the Mac-side key.

## Known Limitations

- The D3200 only streams live audio while recording; when stopped, `BlackHole 2ch` outputs silence.
- Physical button press-to-stream has ~0.5–1 s hardware startup latency (why Always-On Mic Mode is recommended when working at your desk).
- Avoid updating official recorder firmware prematurely — newer firmware may alter BLE handshake/auth frames.

## Acknowledgements

- Built on top of **OpenBeanKit** from [imraywang/openbean](https://github.com/imraywang/openbean) (Apache-2.0), with `0B/8B` binding-key authentication adapted from [@verkyyi](https://github.com/verkyyi)'s contribution in [imraywang/openbean#3](https://github.com/imraywang/openbean/pull/3).
- BLE protocol reverse-engineering community notes from [tacshi/Soundcore](https://github.com/tacshi/Soundcore).

## License

[Apache License 2.0](LICENSE) — see [NOTICE](NOTICE) for third-party attributions and disclaimers.
