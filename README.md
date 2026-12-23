# BeanMic

**Use your Anker soundcore Work (D3200 / Feishu AI Recording Bean) as a real-time macOS external microphone — works even in MacBook clamshell mode.**

[中文说明](README.zh-CN.md)

## Why BeanMic?

Apple Silicon and T2 MacBooks physically disconnect the built-in microphone when the lid is closed. Meanwhile, the **soundcore Work (D3200)** wearable clip-on recorder (including the domestic Feishu edition) isn't exposed as a standard macOS audio input device.

**BeanMic** is a lightweight native macOS menu bar app that bridges the recorder's encrypted BLE live audio stream (**48 kHz full-band Opus**) directly into **[BlackHole 2ch](https://existential.audio/blackhole/)**, so any macOS voice input method (Chatterfly, Typeless, Wispr Flow, Superwhisper, Apple Dictation, etc.) or app can use it as a regular external microphone.

## Features

- **[Auto Follow for two Macs](#auto-follow-for-two-macs)** routes each dictation to one Mac, including when you share a keyboard through Universal Control.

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

### Auto Follow for two Macs

Click a text field on either Mac and press the recorder button. Finish the sentence with **Space**, click a field on the other Mac and tap **Left Option + Left Command**. Each sentence stays on the Mac chosen at its start. **Space leaves the hardware recording running. Press the recorder button again to stop it.**

1. Install the same build and BlackHole 2ch on both Macs. Coordinated dictation requires macOS 14.2 or later. Under **Auto Follow**, set up a **Host** near the recorder, then enter its pairing code on the **Receiver**. For one Mac, choose **Local Only**.
2. Allow Local Network and Accessibility on both Macs, Bluetooth where the recorder connects directly, and microphone access for each input method. Set their input to BlackHole 2ch.
3. Under **Shortcuts**, choose a different row on each Mac. Configure the input methods you use with the matching keys. Reserve Left Option + Left Command for BeanMic. Disable hold-to-talk in WeType and global voice activation in Doubao.

| Mac | WeType toggle | Doubao hands-free |
| --- | --- | --- |
| Host | Left Control + Left Shift + 9 | Left Control + Left Shift + 7 |
| Receiver | Left Control + Left Shift + 8 | Left Control + Left Shift + 6 |

The host uses recent clicks, editable focus and activity timing to choose a Mac. This is a best estimate under Universal Control. Check **Dictation Status** if a rapid switch picks the wrong Mac. The chosen Mac uses its current keyboard input source. Unsupported sources such as ABC skip activation.

The host connects to the recorder over Bluetooth. Bonjour discovers the paired Mac. The TLS connection carries control and activity data, the verified recorder serial when sync is enabled, and live Opus audio when the receiver is selected. Keep the pairing code private. Input methods handle speech recognition separately.

**Smart Standalone** lets an unlocked receiver try Bluetooth directly after about six seconds without the host. The recorder must be available. The receiver hands it back when the connection is stable and recording, dictation and cleanup have finished. A receiver with its lid open can also use its built-in microphone when the recorder is off. Configure these options and serial sync under **Auto Follow**. See the [Chinese setup and test guide](docs/auto-follow.zh-CN.md).

### WeType (single-Mac compatibility mode)

1. In WeType's voice input settings, set **Start Voice Input** (启动语音输入) to **Left Option + Left Command** and select `BlackHole 2ch`. Enable global shortcuts if you want to start dictation while another input method is selected.
2. In BeanMic's **Button Binding** menu, choose **Left ⌥ + Left ⌘ (Dictation)** and grant BeanMic Accessibility permission.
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

- The D3200 streams live audio only while recording. A receiver can use its built-in microphone for coordinated dictation while the D3200 is stopped.
- Physical button press-to-stream has ~0.5–1 s hardware startup latency (why Always-On Mic Mode is recommended when working at your desk).
- Avoid updating official recorder firmware prematurely — newer firmware may alter BLE handshake/auth frames.

## Acknowledgements

- Built on top of **OpenBeanKit** from [imraywang/openbean](https://github.com/imraywang/openbean) (Apache-2.0), with `0B/8B` binding-key authentication adapted from [@verkyyi](https://github.com/verkyyi)'s contribution in [imraywang/openbean#3](https://github.com/imraywang/openbean/pull/3).
- BLE protocol reverse-engineering community notes from [tacshi/Soundcore](https://github.com/tacshi/Soundcore).

## License

[Apache License 2.0](LICENSE) — see [NOTICE](NOTICE) for third-party attributions and disclaimers.
