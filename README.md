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
  - **Button → Shortcut Mode**: Optionally bind the recorder's physical button to synthesize `fn`, `⌥ Space`, or `⌃ Space` on macOS (plus optional reverse sync when pressing keyboard `fn`).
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

## Known Limitations

- The D3200 only streams live audio while recording; when stopped, `BlackHole 2ch` outputs silence.
- Physical button press-to-stream has ~0.5–1 s hardware startup latency (why Always-On Mic Mode is recommended when working at your desk).
- Avoid updating official recorder firmware prematurely — newer firmware may alter BLE handshake/auth frames.

## Acknowledgements

- Built on top of **OpenBeanKit** from [imraywang/openbean](https://github.com/imraywang/openbean) (Apache-2.0).
- BLE protocol reverse-engineering community notes from [tacshi/Soundcore](https://github.com/tacshi/Soundcore).

## License

[Apache License 2.0](LICENSE) — see [NOTICE](NOTICE) for third-party attributions and disclaimers.
