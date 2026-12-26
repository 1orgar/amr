<div align="center">

<img src="docs/images/amr-social-preview.png" alt="AMR — Audio & Music Remote 3.1 — Bit-Perfect & 64-Bit Studio DSP for Apple Music" width="100%">

<br>

# AMR — Audio & Music Remote

**Your Mac’s music and audio, controlled from anywhere.**  
<sub>Audiophile Bit-Perfect CoreAudio Server, 64-Bit Studio DSP & Native iOS / iPadOS + Pure OLED Remote for Apple Music on macOS</sub>

[![CI](https://github.com/1orgar/amr/actions/workflows/ci.yml/badge.svg)](https://github.com/1orgar/amr/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/1orgar/amr?color=10b981&label=release)](https://github.com/1orgar/amr/releases/latest)
[![App Store](https://img.shields.io/badge/App_Store-iOS_%26_iPadOS-0D96F6?logo=appstore&logoColor=white)](https://apps.apple.com/us/app/amr-client/id6841681458)
[![iOS Client Source](https://img.shields.io/badge/iOS_Source-amr--client--ios-18181b?logo=swift&logoColor=F05138)](https://github.com/1orgar/amr-client-ios)
[![Homebrew](https://img.shields.io/badge/Homebrew-1orgar%2Ftap%2Famr-FBB040?logo=homebrew&logoColor=white)](https://github.com/1orgar/homebrew-tap)
[![Notarized](https://img.shields.io/badge/Apple-Notarized%20%26%20Signed-success?logo=apple)](https://github.com/1orgar/amr/releases/latest)
[![Platform](https://img.shields.io/badge/macOS-14.0%2B%20Sonoma%20%2F%20Sequoia-000000?logo=apple)](https://www.apple.com/macos/)
[![Architecture](https://img.shields.io/badge/Universal%202-arm64%20%7C%20x86__64-2563eb)](https://developer.apple.com/documentation/apple-silicon)
[![License: MIT](https://img.shields.io/badge/License-MIT-f59e0b.svg)](LICENSE)

[**🌐 Website & Live Signal Lab**](https://amraudio.app) · [**⬇ Download Mac DMG**](https://github.com/1orgar/amr/releases/latest) · [**📱 Download on the App Store**](https://apps.apple.com/us/app/amr-client/id6841681458) · [**📲 iOS Source (`amr-client-ios`)**](https://github.com/1orgar/amr-client-ios) · [**🎛 64-Bit DSP Engine Guide**](docs/DSP_AUDIO_ENGINE.md) · [**🗺 Roadmap**](ROADMAP.md) · [**🔌 WebSocket & HTTP API**](#-api--protocols)

</div>

---

## 🖼 Visual Overview

<table>
  <tr>
    <td width="50%" valign="top">
      <a href="docs/images/screen-desktop-player.png">
        <img src="docs/images/screen-desktop-player.png" alt="Pure OLED Desktop Split-View Remote" width="100%">
      </a>
      <p align="center"><sub><b>Pure OLED Split-View Remote</b> — Live DR16 &amp; DAC rate telemetry, personalized stations, and zero-latency 60 fps controls.</sub></p>
    </td>
    <td width="50%" valign="top">
      <a href="docs/images/screen-signal-path.png">
        <img src="docs/images/screen-signal-path.png" alt="Roon-Style Signal Path, Room Auto-PEQ & FFT Verifier" width="100%">
      </a>
      <p align="center"><sub><b>Audiophile Signal Path Inspector</b> — Per-DAC hardware chain, 64-bit Studio DSP presets, iPhone Room Auto-PEQ, and vDSP FFT True Hi-Res verification.</sub></p>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <a href="docs/images/screen-standby-tv.png">
        <img src="docs/images/screen-standby-tv.png" alt="Fullscreen StandBy TV Mode with 32-Band RTA" width="100%">
      </a>
      <p align="center"><sub><b>Fullscreen StandBy / TV Mode</b> — Motion artwork, distance-readable typography, live 60 fps RTA spectrum, and 16-zone WLED Ambilight.</sub></p>
    </td>
    <td width="50%" valign="top">
      <a href="docs/images/screen-ai-sonic-bridge.png">
        <img src="docs/images/screen-ai-sonic-bridge.png" alt="Apple Neural Engine AI Curator & Sonic Bridge" width="100%">
      </a>
      <p align="center"><sub><b>On-Device AI Curator &amp; Sonic Bridge</b> — 512-D SLERP geodesic musical trajectories and Infinite AI Wave powered by Apple Neural Engine.</sub></p>
    </td>
  </tr>
</table>

---

## ⚡ Why AMR?

macOS resamples all system audio to a single fixed sample rate inside `coreaudiod`, and Apple offers no lossless headless remote protocol for controlling `Music.app` on a dedicated Mac mini connected to an external Hi-Fi DAC or network streamer.

**AMR — Audio & Music Remote** solves both problems in a single native Swift menu bar server (~0% idle CPU, zero Electron, zero third-party dependencies):

* **100% Bit-Perfect Direct Mode & `Stereo Master Enforcement`** — Automatically switches your hardware DAC clock (`44.1 – 192 kHz`) bit-for-bit to match each Apple Music track, prevents hidden `48 kHz` Dolby Atmos downmixes, enforces `100% Volume Lock`, and verifies ultrasonic content in real time via `vDSP` FFT so upsampled "fake Hi-Res" masters never go unnoticed.
* **Optional 64-Bit Studio DSP (`USB Exclusive Hog Mode`, `SDM-Link v1` Direct ALSA DMA & `UPnP Native DSD512`)** — Engage local `DSD64–DSD256 DoP` or network **`Native DSD64–DSD512` (`Dynamic 7EC` + Radix-4 Viterbi Trellis)** over **`SDM-Link v1` (`:49153` `1360 B` MTU `UDP-ISO` / `TCP`, with a macOS System Settings toggle to fall back to `UPnP / DLNA` `.dff` / `.dsf` / `.wav` file streams on dual-stack DMRs)**, synchronous `2x–16x` **`HQ NOS PCM` up to `768 kHz`** (`UPOLS Sinc-M 262k` / `AMX 64k`, `20-bit` & `24-bit` `Gerzon–Craven LNS15` / `NS9` shapers, `ZOH sinc⁻¹`, and 4× Catmull–Rom `FP64` True-Peak ISP protection), 64-bit **Room Auto-PEQ** measured straight from your iPhone mic, **Pre-DSP De-Clipper & Weiss De-Esser**, or **Late-Night DRC** — with an instant 1-click return to `100% Bit-Perfect Bypass`.
* **Native iOS & iPadOS App + Pure `#000000` OLED Web Remote (PWA)** — Install the free, open-source [**AMR Client on the App Store**](https://apps.apple.com/us/app/amr-client/id6841681458) ([`1orgar/amr-client-ios`](https://github.com/1orgar/amr-client-ios)) featuring **iOS 26 Liquid Glass**, **Live Activities & Dynamic Island**, Bonjour discovery, and Lock Screen volume control — or open the zero-install OLED Web PWA from any Android phone, desktop browser, or living-room 4K TV over LAN.
* **Signed, Notarized, Headless OTA Self-Update & Zero-Keychain Vault** — Distributed as an Apple Developer ID signed & notarized Universal 2 `.dmg` (`arm64` + `x86_64`) with a local `AES-256-GCM` `CryptoKit` secret store and built-in **Remote Headless OTA Software Update** (`SHA-256` + `codesign` + `spctl` Gatekeeper pre-flight + `LSFileQuarantineEnabled = false`) — **zero Gatekeeper/"downloaded from the Internet" warnings and zero macOS Keychain password prompts**.

---

## ✨ Key Capabilities (v3.1 "Schumann")

### 🎧 Bit-Perfect CoreAudio HAL, `Dynamic 7EC` DSD512 & Discrete R2R `HQ NOS`
* **Automatic Hardware Sample Rate Sync & `AMRHiResBridge.driver` (`44.1–384 kHz`)**: Instant CoreAudio clock switching across `44.1 – 192 kHz` with live RMS-confirmed HLS ABR upgrades, `DAC Muting Guard` (`Pre-Mute → PLL Lock → Unmute`), `Stereo Master Enforcement`, and an optional signed 1:1 virtual HAL transport (`AMRHiResBridge.driver`) isolating `Music.app` during `705.6 / 768 kHz` USB `Hog Mode`.
* **Exclusive `Hog Mode` + Non-Mixable Integer (`0x4c`)**: Lock-free `SPSCAtomicRingBuffer` + `RealtimeMachWorker` (`THREAD_TIME_CONSTRAINT`) captures `Music.app` via `AudioProcessTapService` and drives your external USB DAC directly, isolating it from macOS system alerts and the 32-bit OS mixer.
* **`DSD64–DSD256 DoP` & Network `Native DSD64–DSD512` (`SDM-Link v1` & `UPnP NAA`)**: 7th-order Sigma-Delta modulator (`7EC-Transient`, `7EC-Balanced`, `7EC-Super`, and covariant **`DSD512 Dynamic 7EC`** with Markov `H₂` entropy control), `-O3` **`ARM64 NEON` & `x86_64 AVX2/SSE4.2` Radix-4 Viterbi Trellis (`4–32` branches, `L=20`)**, `256`-tap `FP64` SACD ASRC, isochronous **`SDM-Link v1` (`sdm-ctl v0.8.1+`, `:49153` `8 MiB` lock-free SPSC `AudioRing` + `~1 ms` Mach RT `mach_wait_until` micro-batch pacer + `DSCP EF 0xB8` `UDP-ISO` + `600‰` `PI-PLL` `0.000 ppm` carry + `20 Hz` `SACK` + `1024`-slot Selective `NACK` + `"SDMV"` E2E ALSA DMA `CRC32` proof + In-Band `"SDMR"` + `"SDMH"` Clock-Hold + `3.0 s` RFC 8085 circuit breaker)**, and direct HTTP **`.dff` / `.dsf` Native DSD512** streaming to Linux `UPnP / DLNA` (`mpd` / `upmpdcli`) NAA endpoints (selectable in macOS System Settings on dual-stack DMRs).
* **`HQ NOS PCM Ultra` up to `705.6 / 768 kHz` for Discrete `20/24-Bit` R2R DACs**: Uniform Partitioned Overlap-Save `FP64` **`Sinc-M` (262,144 taps, `-203 dB`)** and **`AMX` (65,536 taps, `-194.4 dB`, `0%` pre-ring)** filters paired with **`Gerzon–Craven LNS15` (`-48 dB`) / `NS9` / `TPDF`**, strict **`20-bit R2R` (`<< 12`)** & **`24-bit`** MSB ladder quantization, 5-tap **`ZOH sinc⁻¹`** HF compensation, and a **4× Catmull–Rom `FP64` True-Peak ISP Limiter (`-0.01 dBFS`)**.
* **3-Stage Hardware USB DAC Verifier**: Automatically inspects bus transport, integer bit depth (`≥ 24-bit`), and supported rate grids — blocking `DSD DoP` / `NOS` on built-in Mac speakers, AirPlay, Bluetooth, HDMI, or 16-bit headsets.
* **Full Technical Reference**: Read [**`docs/DSP_AUDIO_ENGINE.md`**](docs/DSP_AUDIO_ENGINE.md) for filter math, preset architecture, and acoustic tuning.

### 🔬 Per-DAC Signal Path Inspector, FFT Spectral Verifier & Mastering Telemetry
* **Per-Output-Device Signal Path Topology (`SignalPathTopologyStore`)**: Configure and save custom intermediate hardware chains (`USB → DDC → Clock → DAC → Preamp → Power Amp → Speakers`) per DAC or UPnP streamer in macOS Settings (including offline saved DACs). When TCP Amplifier Control is enabled, the controlled amplifier appears as a **locked, non-deletable configurable stage** (`Preamplifier`, `Integrated Amp`, `AV Processor`, `Headphone Amp`, or `Power Amp`, with custom model name & input interface) allowing downstream `Power Amp` / `Speakers` stages after it, with automatic live chain switching and upconversion color indicators in the Web PWA.
* **Real-Time `vDSP` FFT Hi-Res Verifier (`SpectralIntegrityAnalyzer`)**: 4096-point Hann-windowed FFT + LSB bit-depth scanner classifies streams into `TRUE HI-RES`, `FAKE HI-RES • 22K CUT`, `UPSAMPLED 48K`, `16-BIT PADDED`, or `CD LOSSLESS` with two-tier persistent disk caching.
* **Live Mastering Telemetry**: Real-time **TT Dynamic Range (`DR4–DR16+`)**, **EBU R128 Integrated & Short-Term `LUFS`**, **4× Oversampled `True Peak (dBTP)` & ISP Clipping Guard**, and **Stereo Phase Correlation (`-1..+1`)**.
* **64-Bit Room Acoustic Correction (`RoomAcousticService` + Continuity iOS `Auto-PEQ`)**: Plays calibrated `-14 dBFS` Paul Kellet pink noise from your Mac while your **Continuity iPhone Microphone** (selected by default over LAN HTTP — zero HTTPS certificate setup required) or USB calibration mic records a steady-state `6.0 s` window at the listening spot straight from the Web PWA, synthesizing up to 8 minimum-phase `Float64` RBJ biquad bands toward the **Harman In-Room Target** with automatic `Preamp Headroom` and instant `PEQ A / B / Flat Bypass` comparison.
* **Pre-DSP Mastering Restoration & `Late-Night DRC`**:
  * **Loudness-War `MasteringDeClipper`**: 256-sample look-ahead Cubic Hermite `C1` peak reconstruction (up to `+4.2 dB`) with `Smart Guard` auto-bypass on dynamic `DR11+` masters.
  * **Weiss-Style Dynamic De-Esser**: Level-independent sibilance-to-body ratio detector (`6.5–7.0 kHz` vs `> 180 Hz`) with zero-phase symmetric RBJ subtraction.
  * **Audiophile `Late-Night DRC`**: Dual-envelope `ITU-R BS.1770` processor with a `-63 dBFS` tape-hiss gate and 64-sample `-1.0 dBTP` look-ahead limiter.

### 🔊 `10`-Brand External Amplifier TCP Bridge & Hardware `iTunNORM` Normalization
* **Direct Hardware Attenuator & Power Lifecycle (`ExternalAmpTCPController`)**: Control volume (`±1%` precision), mute, **`Auto-Wake on Play`**, and **`Auto-Standby on Idle`** over native TCP sockets across **10 protocols** — **Rotel (`:9590`)**, **Denon / Marantz (`:23`)**, **Hegel (`:50001`)**, **NAD (`:30000`)**, **Lyngdorf (`:84`)**, **Yamaha (`YNCA :50000`)**, **Onkyo / Integra / Pioneer (`eISCP :60128`)**, **Anthem (`:14999`)**, **McIntosh (`:5002`)**, and **Cambridge Audio (`:23`)** — while keeping macOS output locked at `100% Bit-Perfect (0.0 dBFS)` with `Zero-Jump`, `Max Volume Cap`, and exponential-backoff reconnect guards.
* **Hardware Bit-Perfect SoundCheck (`AppleSoundCheckService`)**: Extracts Apple `iTunNORM` tags from local files and `.m4a` cloud byte-range headers (or live `ITU-R BS.1770` loudness) and adjusts your amplifier's analog/hardware volume over TCP — enhanced with **Psychoacoustic Crest Compensation** for hyper-compressed masters and automatic **`[Music.app SC Guard]`** double-attenuation protection.

### 📺 StandBy / TV Mode, 📖 Interactive Booklets, ⬆️ Live Queue & 🌈 WLED Ambilight
* **Linn Kazoo-Style Live Queue, Sleep Timer & iOS-Parity Web PWA UX**: Optimistic `Play Next`, Drag-and-Drop reordering (`moveTrackInQueue`), always-visible queue history, `Stop After Current`, **Audiophile Sleep Timer** (`15–120 min`, *End of Track / Album*, `30 s` fade-out & TCP Amp Standby), **3-Tab Signal Path Inspector with Blind DSP A/B Comparator**, 2-column Showcase Album/Playlist/Artist headers, OLED context menus, and global hardware keyboard shortcuts (`⌘ + S`, `⌘ + K`, `Shift + ⌘ + T`, `⌘ + L`, `⌘ + D`).
* **Fullscreen Living Room TV Mode & Tandem OLED Burn-In Shield**: Apple Music **Motion Covers** (HLS video artwork), 60 fps **32-band logarithmic RTA** (`20 Hz – 96 kHz`) or **Minimal OLED** backdrop, `±4 px` elliptical pixel-shift orbit + `6 s` idle chrome hide + `5 min` auto-dim, customizable fullscreen **TV Library** grid, inline swipe volume loupe, and iOS/iPadOS wake-lock keepalive.
* **16-Zone WLED Ambilight over Native UDP DRGB (`UDP :21324`)**: `< 2 ms` latency at 60 FPS with `γ = 2.0` gamma correction, **Neural `Vision` Saliency** cover palette extraction, Idle Auto-Off, and 9 audio-reactive modes + 1 static cover palette mode.
* **Multi-Page Digital Booklets (`DigitalBookletService` + `PDFKit`)**: Editorial essays, automatic `EN / RU` Wikipedia fallback, track-by-track liner notes, interactive Roon-style clickable studio credits, and high-DPI rendering of local `.pdf` booklets.

### 🪄 On-Device AI Suite (Apple Neural Engine) & ⚡ Direct Cloud Engine
* **Prompt Curator & Infinite AI Wave (`FoundationModels` + 512-D `NLEmbedding`)**: Natural-language session curation, pinned `★ Favorite Vibes`, `✨ AI Mix from Track`, semantic cosine-flow queue ordering, and seamless auto-appending waves (runs 100% on-device on Apple Silicon; automatically hidden on Intel).
* **🌉 Sonic Bridge (`SLERP` Geodesic Router)**: Computes a smooth `10 / 12 / 16`-step spherical interpolation trajectory in 512-D embedding space from **Point A** (origin track/artist) to **Point B** (destination).
* **Sub-Second Cloud Playback with Zero Library Pollution**: Starts Apple Music catalog tracks in **`0.5–0.9 s`** in native **ALAC Lossless / Hi-Res up to `192 kHz / 24-bit`** using a single reusable staging buffer (`play once=true`) with automatic orphan cleanup.
* **Remote Headless OTA Updates, iCloud Drive Sync, Log Rotation & Granular Device Permissions**: Check and trigger cryptographically verified server updates (`SHA-256` + `Developer ID` + `spctl`) from macOS Settings or remotely from the Web PWA without macOS quarantine dialogs; syncs DSP presets, Room `Auto-PEQ` profiles, and `DR / LUFS / SoundCheck` caches across Macs; includes size-bounded diagnostic log rotation, QR invite pairing (`?invite=<token>`), per-device permissions (`DAC`, `DSP`, `Room EQ`, `Late-Night DRC`, `Library`), and per-device Lock Screen `MediaSession` toggles.
* **Network Streaming (`SDM-Link v1`, `UPnP Native DSD512`, `BluOS` & `DLNA`)**: Streams Native `DSD64–DSD512` (`DSD_U32_BE` / `DSD_U32_LE`) & `768 kHz` `S32_LE` `HQ NOS PCM` over isochronous **`SDM-Link v1` (`:49153` `1360 B` MTU `UDP-ISO` / `TCP`)** or HTTP **`.dff` / `.dsf` / `.wav`** files to Linux `UPnP / MPD` NAA endpoints (with a macOS System Settings toggle to disable `SDM-Link` on dual-stack DMRs, manual IP probe, and multicast rescan), uncompressed `24-bit / 192 kHz` LPCM/WAV to **Bluesound NODE / POWERNODE** (`< 50 ms` bidirectional sync), plus a toggleable **UPnP A/V MediaRenderer** with TTS audio ducking for **Home Assistant**.

---

## 🏛 Architecture

```text
                       ┌────────────────────────────────────────────────────────┐
                       │         AMR — Audio & Music Remote v3.1 (macOS)        │
                       │                                                        │
 📱 iPhone / iPad / TV │  ┌──────────────────────────────────────────────────┐  │   🎧 External USB DAC / DDC
 💻 Pure OLED Web PWA ─┼─►│  CoreAudio HAL + Hybrid 64-Bit Studio DSP        ├──┼──► • Bit-Perfect 44.1–192 kHz
 (WebSocket + gzip)    │  │  • Hog Mode + AMRHiResBridge (44.1–384 kHz)      │  │    • DSD64–256 DoP (7EC + M16)
                       │  │  • UPOLS 262k • 20/24-bit R2R NOS • Room PEQ     │  │    • 768k 20/24-bit R2R NOS
 🏠 Home Assistant     │  └────────────────────────▲─────────────────────────┘  │
 📻 UPnP / DLNA DMR ───┼─►                         │ AudioProcessTap            ├──► 🔊 10-Brand TCP Preamp / Amps
                       │  ┌────────────────────────┴─────────────────────────┐  │    • Auto-Wake & iTunNORM
 ☁️ iCloud Drive Sync ◄┼─►│  Music.app IPC + MusicKit REST + Apple Neural AI ├──┼──► 🌐 SDM-Link v1 / UPnP NAA / BluOS
 (Presets/PEQ/DR Cache)│  └──────────────────────────────────────────────────┘  │    • :49153 UDP-ISO & .dff/.dsf DSD512
                       └────────────────────────────────────────────────────────┘    • 768k NOS PCM / 192k LPCM
```

---

## 🚀 Installation

### Option 1 — Homebrew Cask (Recommended)
```bash
brew tap 1orgar/tap
brew trust 1orgar/tap 2>/dev/null || true
brew install --cask 1orgar/tap/amr
```

### Option 2 — Direct Universal 2 DMG
1. Download **`AMR-Universal.dmg`** from the [**Latest Release**](https://github.com/1orgar/amr/releases/latest) (`arm64` Apple Silicon & `x86_64` Intel, macOS 14.0 Sonoma or newer).
2. Open the disk image and drag **`Audio & Music Remote.app`** to **`/Applications`**.
   * *The binary is signed with an Apple Developer ID certificate and notarized by Apple — macOS Gatekeeper opens it cleanly with zero terminal workarounds and zero Keychain prompts.*
3. Launch **Audio & Music Remote** — a waveform icon appears in the macOS menu bar.
4. On first launch, approve the one-time macOS prompts (**`Music.app` Automation**, **Media & Apple Music Library**, **System Audio Capture**, and **Local Network**) so your Mac mini can operate 100% headless thereafter, then click **Open Web Remote** or scan the **QR Code** from the menu bar / settings window on your phone or tablet.

### Companion iOS & iPadOS Client (App Store & Open Source)
* **App Store (Free, Zero Ads, Zero Subscriptions):** [**Download AMR Client for iPhone & iPad**](https://apps.apple.com/us/app/amr-client/id6841681458) (`iOS 26+` / `iPadOS 26+` — Liquid Glass UI, Live Activities, Dynamic Island, Home Screen Widgets, Bonjour auto-discovery, and QR pairing).
* **Source Code (MIT):** [**`github.com/1orgar/amr-client-ios`**](https://github.com/1orgar/amr-client-ios)
* **Any Browser / Android / Smart TV:** Open `http://<your-mac-ip>:8080` directly in Safari or Chrome — zero client installation required.

> **Language Selection:** Both the native macOS app (Menu Bar + Settings), the iOS/iPadOS client, and the Web PWA automatically display **English** on all non-Russian systems (and Russian on `ru` locales, overridable anytime via `?lang=en` / `?lang=ru`).

---

## 🛠 Building & Testing from Source

### Requirements
* **macOS 14.0 (Sonoma)** or newer
* **Xcode 15.2+** (`Swift 5.9+`)

### Clone & Run the Test Suite
```bash
git clone https://github.com/1orgar/amr.git
cd amr

# Run all 640+ Swift unit & DSP verification tests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --package-path AMRMac --parallel
```

### Build Application Bundle or Universal 2 DMG
```bash
# Build native .app for current architecture -> AMRMac/build/Audio & Music Remote.app
./AMRMac/build_app.sh

# Build Universal 2 (arm64 + x86_64) disk image -> AMR-Universal.dmg
./build_universal_dmg.sh
```

> If modifying modular Web PWA sources under `AMRMac/Web/src/{html,css,js}/`, run `python3 AMRMac/Tools/sync_web_ui.py` to assemble hashed assets and synchronize embedded Swift fallbacks.

---

## 🔌 API & Protocols

AMR serves its Web UI, REST endpoints, and WebSocket control bus on port **`8080`** (configurable) and optional UPnP MediaRenderer on port **`8090`**.

### WebSocket JSON Protocol (`ws://<mac-ip>:8080`)
```json
{
  "action": "play_pause",
  "params": {},
  "id": "req-1"
}
```

| Action | Parameters | Description |
| :--- | :--- | :--- |
| `play` / `pause` / `play_pause` | — | Transport playback control |
| `next` / `previous` | — | Skip forward or smart previous |
| `seek` | `{"position": 125.5}` | Seek to position in seconds |
| `set_volume` | `{"volume": 75}` | Software, streamer, or TCP hardware amp volume (`0–100%`) |
| `set_shuffle` / `set_repeat` | `{"shuffle": true}` / `{"repeat": "off"\|"one"\|"all"}` | Queue shuffle & repeat modes |
| `queue_move` / `stop_after_current` | `{"from_index": 2, "to_index": 0}` / `{"enabled": true}` | Live queue Drag-and-Drop reordering & Stop After Current |
| `select_dsp_preset` | `{"id": "..."}` | Switch Bit-Perfect Passthrough or 64-bit DSP preset |
| `set_room_correction_enabled` / `select_room_profile` | `{"enabled": true}` / `{"id": "..."}` | Toggle or switch 64-bit Room Auto-PEQ profile |
| `set_late_night_drc` | `{"mode": "off"\|"gentle"\|"concert"}` | Switch Audiophile Late-Night DRC mode |
| `ai_curate` / `build_sonic_bridge` | `{"prompt": "..."}` / `{"from": "...", "to": "..."}` | Run Apple Neural Engine AI Curator or Sonic Bridge |
| `check_for_updates` / `install_software_update` | — | Check GitHub Releases or trigger verified headless OTA server update |
| `search_and_play` | `{"query": "Massive Attack Teardrop"}` | Instant catalog search & Hi-Res playback |

### HTTP Endpoints
*(Authenticated `/api/*` endpoints require paired `X-AMR-Device-ID` + `X-AMR-Device-Secret` headers/cookies or local `Authorization: Bearer <api-token>`.)*
* `GET /api/status` — Real-time `PlayerStatus`, active DAC, DSP state, and mastering telemetry (`DR`, `LUFS`, `True Peak`).
* `POST /api/media` — Execute transport/queue commands over HTTP JSON.
* `POST /api/duck` & `POST /api/unduck` — Smooth volume attenuation and restoration for Home Assistant TTS announcements.
* `GET /stream/live.wav` — Lossless LPCM/WAV audio relay (`16/24-bit`, `44.1–192 kHz`) for BluOS and DLNA renderers.
* `GET /stream/live.dff`, `GET /stream/live.dsf` & `GET /stream/live-dsp.wav` — Live Network Native `DSD64–DSD512` (`DSDIFF` / `Sony DSF`) and `HQ NOS WAV` (`24-bit` up to `768 kHz`) streams for UPnP / DLNA Linux NAA endpoints.

---

## 📚 Documentation

* [**Hybrid 64-Bit Studio DSP & Acoustic Engine Guide**](docs/DSP_AUDIO_ENGINE.md) — Deep dive into `Dynamic 7EC` DSD512 & DoP, `HQ NOS PCM Ultra` (`20/24-bit LNS15`, `ZOH sinc⁻¹`, `FP64` True-Peak ISP Limiter), `AMRHiResBridge.driver`, Room `Auto-PEQ`, `10`-Brand TCP `iTunNORM` Loudness, `Late-Night DRC`, and Pre-DSP restoration.
* [**Project Roadmap (`v2.1` → `v4.1`)**](ROADMAP.md) — Architectural milestones and upcoming release plans.

---

## 📄 License

Licensed under the [MIT License](LICENSE).
