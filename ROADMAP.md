# AMR — Audio & Music Remote — Project Roadmap

> *Your Mac’s music and audio, controlled from anywhere.*

Strategic engineering roadmap for **AMR — Audio & Music Remote** — the native audiophile CoreAudio server, 64-bit Studio DSP engine, and pure OLED remote control for Apple Music on macOS.

---

## 🧭 Architectural Philosophy

1. **Uncompromising Bit-Perfect Audio & Isolated 64-Bit Studio DSP**:
   - Direct CoreAudio HAL control without intermediate OS software mixers or resamplers by default (`100% Bit-Perfect Passthrough`).
   - Strict hardware sample-rate synchronization (`44.1 – 192 kHz` in Passthrough, up to `768 kHz / DSD256 DoP` over local USB in exclusive `Hog Mode`, and up to `Native DSD512 / PCM 768 kHz` over Gigabit `UPnP / DLNA` Linux NAA endpoints).
   - Enforced `100% Volume Lock` in macOS paired with external hardware volume attenuation over TCP (`10` amplifier protocols) and lossless streamers (`BluOS / DLNA`) for zero word-length degradation.
2. **Headless Mac mini Autonomy**:
   - 24/7 background operation without requiring an open GUI window or brittle Accessibility UI scripting.
   - Native `ScriptingBridge`, AppleScript IPC, `AudioProcessTapService`, `AMRHiResBridge.driver` virtual HAL transport, and official Apple MusicKit REST API integration with zero user library pollution.
3. **Native iOS / iPadOS App & Pure OLED Web Minimalism**:
   - Official native **iOS & iPadOS App Store client** ([`amr-client-ios`](https://github.com/1orgar/amr-client-ios) — *Liquid Glass*, *Live Activities & Dynamic Island*, Bonjour discovery, Lock Screen hardware volume) paired with a zero-install `#000000` OLED Web PWA (`60 fps` PLL scrubbing, RAM `gzip`).
   - Roon-inspired Signal Path transparency, live mastering telemetry (`TT DR / EBU R128 LUFS / True Peak / 4x ISP / Phase`), and interactive multi-page digital album booklets.

---

## 📊 Release Roadmap Matrix

### Phase I — Completed & Current Releases (`v2.1.0 – v3.1.0`)

| Release | Codename | Horizon / Status | Core Theme | Key Deliverables |
| :--- | :--- | :--- | :--- | :--- |
| **v2.1.0** | **"Beethoven"** | ✅ Completed | Core Transport & Volume Lock | 1. Queue navigation (`Smart Prev`, transition isolation)<br>2. Hardware `100% Volume Lock` with drift protection<br>3. Core unit test suite & Universal 2 build pipeline |
| **v2.2.0** | **"Chopin"** | ✅ Completed | Autonomous Queue & Signal Path | 1. Autonomous catalog queue controller (`Smart Auto-Advance`)<br>2. Interactive Apple ID authorization (`Music-User-Token`)<br>3. Signal Path Inspector v1 & remote Web UI DAC switcher |
| **v2.3.0** | **"Bach"** | ✅ Completed | Process Tap & Network Lossless | 1. Bit-Perfect BluOS streaming via `AudioProcessTapService` (`24/192`)<br>2. Stream format pre-inspection & strict `Format Lock`<br>3. `MusicAppLifecycleManager` watchdog & persistent `ArtworkDiskCache` |
| **v2.4.0** | **"Brahms"** | ✅ Completed | Personalization & TV Ambilight | 1. Apple Music personalization: Listen Now, mixes & personal stations<br>2. Fullscreen StandBy / TV Mode (Motion Covers) + 40 FPS WLED DDP Ambilight<br>3. Anti-Stutter, AAC vs. ALAC detection & Zero-Stall IPC poller |
| **v2.5.0** | **"Liszt"** | ✅ Completed | Spectral Verification, Security & On-Device AI | 1. `vDSP` FFT Spectral Hi-Res Verifier + 32-band TV RTA & `DAC Muting Guard`<br>2. Multi-page Digital Album Booklets (`PDFKit`) + Studio Credits<br>3. PWA Device Authorization, QR Invite sharing & per-device Lock Screen<br>4. On-device Apple Neural Engine AI (`FoundationModels` + 512-D `NLEmbedding`): Prompt Curator & Infinite AI Wave<br>5. External Amplifier TCP volume bridge + hardware `iTunNORM` SoundCheck |
| **v3.0.0** | **"Wagner"** | ✅ Released | Hybrid 64-Bit Studio DSP, Native iOS/iPadOS App & Room Acoustics | 1. 📱 Official **Native iOS & iPadOS App Store Client** ([`amr-client-ios`](https://github.com/1orgar/amr-client-ios)): *Liquid Glass*, *Live Activities & Dynamic Island*, Bonjour & Lock Screen volume<br>2. 🎛 Hybrid 64-Bit Studio DSP + `CoreAudio Exclusive Hog Mode`: `DSD64–DSD256 DoP (7EC + Trellis)`, `2x–16x` upsampling up to `768 kHz`, 3-stage USB DAC verifier & DSP presets<br>3. 📐 In-browser iPhone/iPad Room Acoustic Measurement (`RoomAcousticService`) + 64-bit 8-band `Auto-PEQ` (Harman Target)<br>4. 📊 Live Mastering Telemetry (`TT DR`, `EBU R128 LUFS / True Peak`, `4x ISP`, `Phase`), `MasteringDeClipper`, `Weiss Dynamic De-Esser` & `Audiophile Late-Night DRC`<br>5. ☁️ Two-way **iCloud Drive** sync, `AES-256-GCM` Zero-Keychain vault, Notarized Universal DMG, `Sonic Bridge` 512-D `SLERP` AI router, split **Playlists / 4-tab Library** & sub-second Cloud Hi-Res staging |
| **v3.1.0** | **"Schumann"** | ✅ **Released (Current)** | **`SDM-Link v1` & UPnP Native DSD512, `Dynamic 7EC`, Discrete R2R NOS Ultra & iOS-Parity PWA** | 1. 🌐 **Network Native DSD512 & HQ NOS Transport (`SDM-Link v1` Direct ALSA DMA & `UPnP / DLNA` Linux NAA)**: isochronous `:49153` `UDP-ISO` / `TCP` `SDM-Link v1` (`sdm-ctl v0.8.1+`, `8 MiB` lock-free ring, Mach RT pacer, `PI-PLL`, Selective `NACK`, `"SDMV"` E2E ALSA DMA `CRC32`, In-Band `"SDMR"` & `"SDMH"` Clock-Hold) + HTTP `DSDIFF (.dff)` / `Sony DSF (.dsf)` Native `DSD64–DSD512` (`2.82–24.58 MHz` dual-grid) & `HQ NOS WAV (up to 768 kHz)`<br>2. 🎛 **`DSD512 Dynamic 7EC`, `256`-Tap `FP64` SACD ASRC & Cross-Arch Radix-4 SIMD**: Covariant State-Balanced `Lee-OBG` trajectory (`1.14–1.58`) + Markov `H2` entropy control, compiled `-O3` `ARM64 NEON` & `x86_64 AVX2/SSE4.2` Radix-4 kernels (`4–32` branches, `L=20`) & hysteresis-stabilized Multi-Tier Adaptive Trellis Governor<br>3. 🪜 **`HQ NOS PCM Ultra` for Discrete R2R Ladders + `FP64` True-Peak ISP Limiter**: `UPOLS Sinc-M 262k` (`-203 dB`) & `AMX 64k` (`0%` pre-ring), `Gerzon–Craven LNS15` (`-48 dB`) & `NS9` shapers, strict MSB-aligned **`20-bit R2R` (`<< 12`)** word masking, 5-tap exact inverse **`ZOH sinc⁻¹`**, and 4× Catmull–Rom lookahead True-Peak ISP limiter (`-0.01 dBFS`, `12 ms` release)<br>4. 🛡 **`AMRHiResBridge.driver` (`44.1–384 kHz`), `Stereo Master Enforcement`, Continuity Room `Auto-PEQ` & Headless OTA**: 1:1 zero-resampling Universal2 CoreAudio virtual HAL bridge, automatic protection against hidden `48 kHz` Dolby Atmos downmixes, 4-phase Continuity iPhone Mic Room `Auto-PEQ` over LAN HTTP, and cryptographically verified Headless OTA Self-Update<br>5. 🔗 **Per-DAC Signal Path Topology, iOS-Parity Web PWA UX, Live Queue & `10`-Brand Amp Lifecycle**: per-output-device custom hardware chain (`DDC / Clock / DAC / Preamp / Power Amp`), 3-tab Signal Path + Blind DSP A/B & PEQ A/B, Sleep Timer with TCP Amp Standby, Tandem OLED Burn-In Shield, Queue Drag-and-Drop, `10`-protocol TCP amp control, log rotation & `644` tests (`~80%` coverage) |

---

### Phase II — Planned Roadmap by Logical Stage (`v3.2.0 – v4.1.0`)

| Release | Codename | Horizon | Logical Stage & Focus | Key Planned Deliverables |
| :--- | :--- | :--- | :--- | :--- |
| **v3.2.0** | **"Mendelssohn"** | 🔜 Near-Term | **1. Daily Player UX, Taste Intelligence & Lyrics** | 1. 👎 `DislikedTracksStore` (instant skip + AI/Radio/Search exclusion) & 🧠 `CloudTasteProfileService` (`75% Taste / 25% Discovery`, `Discovery Slider` *Charts ↔ Deep Cuts*, clean studio edition filter)<br>2. 🎤 Time-synced `TTML / LRC` karaoke lyrics (Player & StandBy TV), 📈 Roon-style `Waveform Seekbar`, TV `Up Next` banner & remote keyboard hotkeys<br>3. 🎙️ Natural-language Search command parser, Recent AI Waves history, live `NLEmbedding` prompt expansion chips & macOS Menu Bar quick-launch (`★ Favorite Vibes`, `AI Track Mix`) |
| **v3.3.0** | **"Tchaikovsky"** | 🔜 Near-Term | **2. Zero-Knowledge Cloud Remote & Family RBAC** | 1. 🌐 Zero-Knowledge `E2EE` **Cloud Remote** (`remote.amraudio.app` & Self-Hosted Docker): `Ed25519` `server_id`, `P-256 ECDH + AES-256-GCM`, Hibernating Relay (`0%` idle CPU), seamless `Make-Before-Break` **`Direct LAN WebRTC`** (`< 1 ms` RTT), Multi-Host switcher & `CarPlay / AirPods WAN Guard` ([`docs/CLOUD_REMOTE_ARCHITECTURE.md`](docs/CLOUD_REMOTE_ARCHITECTURE.md))<br>2. 👥 Multi-User `RBAC` (`Owner / Member / Kiosk / Guest`), isolated *Apple Music Family* staging slots, 6-digit `WAN Pairing PIN`, `Cloud Volume Guard`, Headless `Kill Switch` & interactive Guest `Party Queue Voting` |
| **v3.4.0** | **"Debussy"** | 📅 Mid-Term | **3. Headphone DSP, Psychoacoustics & Dark-Room Ergonomics** | 1. 🎚 Per-Device & Per-Headphone output profiles + `Volume Memory`, `Safe Startup Volume & Jump Guard`, `0°/180° Phase Invert` & `0.1 dB` L/R channel balance<br>2. 🎧 Studio `Bauer / Meier Natural Crossfeed` for headphones (with 100% Bit-Perfect bypass) & equal-loudness `ISO 226 / RME Loudness Contour`<br>3. 🎛 Ballistic `IEC 60268-17` *McIntosh / Nagra* Analog VU Meters (`Peak Hold`), 🕯 `Zero-Photon Pitch-Black OLED & WLED Blackout Mode` & synchronized `Sleep Timer + WLED Sunset Fade` |
| **v3.5.0** | **"Grieg"** | 📅 Mid-Term | **4. Memory Play, Multi-Room Sync & Smart Home Automation** | 1. ⚡ `Zero-Jitter RAM Buffer (Memory Play)` via non-pageable `mlock` RAM + 🔀 phase-synchronized multi-room **`AMR SyncGroup`** (USB DAC + UPnP Native NAA + BluOS + WiiM + **ESPHome** I2S)<br>2. 🏡 Two-way **Home Assistant** MQTT / WebSocket bridge + HTTP REST / CoreMIDI preamp control (`Yamaha MusicCast`, `KEF`, `Cambridge`, `RME ADI-2 MIDI`) with `Auto-Source Input Select`<br>3. 📡 Rack mini-display & StreamDeck / E-Ink webhook API (`/api/v1/now-playing`), headless **Last.fm / ListenBrainz** scrobbler & Mac mini `Audiophile Health Monitor` |
| **v3.6.0** | **"Ravel"** | 📅 Mid-Term | **5. Sonic Object Graph, Classical Matrix & Edition Comparator** | 1. 🧬 Local SQLite `Sonic Object Graph` (*Composition ↔ Work ↔ Performance ↔ Credits ↔ Acoustic Passport*) + 🔍 multi-faceted **`Roon Focus`** filter builder (`+ Include / − Exclude` by `DR`, sample rate, decade, genre) & `Smart Bookmarks`<br>2. 🎼 Classical & Jazz `Composer / Multi-Part Work / Recording Matrix` (*Compare Performances* & `Gapless Live Guard`) + Camelot BPM harmonic queue flow<br>3. 💿 `Master Edition Comparator` (automated `DR`, `True Peak` & spectral bandwidth ranking across remasters), `Vinyl Side A & B Ritual Mode`, `3D Cover Flow / 4K Wall` & 📸 `Vinyl Barcode Camera Scanner → Play in Hi-Res`<br>4. 🎸 On-device `SoundAnalysis` instrument/vocal detector, optional `AI Radio Host & Voice Liner Notes` & private local listening analytics |
| **v4.0.0** | **"Rachmaninoff"** | 🚀 Major Flagship | **6. Precision FIR Convolution Lab, Blind ABX & `watchOS / tvOS`** | 1. 🎛 64-bit `Convolution FIR Engine` (`.wav` REW room impulses up to `65k+` taps) + `AutoEQ` (4,000+ headphone profiles) & `Personal Audiogram EQ` hearing calibration<br>2. 🔬 `0.1 LUFS` Level-Matched Blind `A/B & ABX Comparator` + `Reference Acoustic Test Suite`<br>3. ⌚ Native **`watchOS`** (tactile Digital Crown volume & transport) & **`tvOS`** Apple TV companion apps extending `amr-client-ios` over `E2EE + Direct LAN WebRTC` |
| **v4.1.0** | **"Stravinsky"** | 🔭 Far Horizon | **7. Ultra-Rate Reference DSP Lab (`PCM 1.536 MHz` & `DSD1024`)** | 1. 🪜 **`PCM 1.4112 / 1.536 MHz` (`32×` Ultra-Rate NOS Engine)**: `32×` FP64 `UPOLS` oversampling (`524k+` taps), ultra-high-rate Gerzon–Craven shapers & configurable R2R ladder settling-time / bit-depth profiles (`18–24 bit`) over CoreAudio USB & Gigabit UPnP WAV<br>2. ⚡ **Network `Native DSD1024` (`45.1584 / 49.152 MHz`) & `5EC-Analog` Modulator**: `1024×` oversampling with `Dynamic 7EC` (`M=1..M=4` on M1, `M=8..M=16` on Pro/Max) + ultra-low-Q 5th-order **`5EC-Analog`** symplectic modulator over Gigabit UPnP Native DSD & ultra-low-latency NAA raw socket transport<br>3. 🎯 **Hardware `DAC Analog Correction` & Metal `1M+` Tap Offload**: measured analog output-stage impulse/phase pre-compensation profiles and optional Apple Metal GPU `1M+` tap `sinc-L` convolution offload |

---

## 🔗 Architectural Dependency Chains

Every milestone builds directly on primitives delivered in earlier releases:

1. **64-Bit Studio DSP → `Dynamic 7EC` & `R2R NOS Ultra` → Headphone/Convolution Lab → Ultra-Rate `DSD1024 / PCM 1.536M`**:
   - `v3.0.0` *(Released)* establishes `CoreAudio Exclusive Hog Mode`, `DSD256 DoP`, `PCM 768 kHz`, and 64-bit `Room Auto-PEQ`.
   - `v3.1.0` *(Released)* adds **`UPnP / DLNA` Network Native DSD512**, **`DSD512 Dynamic 7EC`**, **`UPOLS Sinc-M 262k` + `LNS15 20-bit R2R` + `ZOH sinc⁻¹` + `FP64` True-Peak ISP Limiter**, **Per-DAC Signal Path Topology**, and **`AMRHiResBridge.driver`**.
   - `v3.4.0` layers per-device output profiles, **`Bauer / Meier Crossfeed`**, and **`ISO 226 Loudness Contour`**.
   - `v4.0.0` adds **`65k+ Convolution FIR (.wav REW)`**, **`AutoEQ`**, and **`0.1 LUFS` Blind `ABX`**.
   - `v4.1.0` *(Far Horizon)* scales the pipeline to **`PCM 1.4112 / 1.536 MHz (32×)`**, **`Network Native DSD1024 (45.16 / 49.15 MHz)`**, **`5EC-Analog`**, `1M+` tap Metal offload, and **`DAC Analog Correction`**.
2. **Mastering Telemetry → `Roon Focus` & `Sonic Object Graph` → `Master Edition Comparator` → `Blind ABX`**:
   - `v3.0.0` *(Released)* introduces streaming `TT DR`, `EBU R128 LUFS / True Peak`, `4x ISP`, and `Phase Correlation`.
   - `v3.6.0` indexes accumulated `DR` and acoustic passports inside SQLite **`Sonic Object Graph`**, **`Roon Focus`**, **`Classical / Jazz Matrix`**, and **`Master Edition Comparator`**.
   - `v4.0.0` pairs `Master Edition Comparator` with `0.1 LUFS` level matching in the **`Blind A/B & ABX Comparator`**.
3. **Zero-Keychain Vault & Native iOS/iPadOS Client → Zero-Knowledge `E2EE` Cloud Remote & `RBAC` → `watchOS / tvOS` Extensions**:
   - `v2.5.0–v3.0.0` *(Released)* establish `AES-256-GCM AppSecretStore`, QR device invites, granular permissions, and the App Store **iOS / iPadOS client** (`amr-client-ios`).
   - `v3.3.0` delivers **`Zero-Knowledge E2EE Cloud Remote`**, **`Direct LAN WebRTC`**, and **`Multi-User RBAC`** across Web PWA and `amr-client-ios` ([`docs/CLOUD_REMOTE_ARCHITECTURE.md`](docs/CLOUD_REMOTE_ARCHITECTURE.md)).
   - `v4.0.0` extends the native Apple companion suite to **`watchOS`** (Digital Crown) and **`tvOS`**.
4. **Network Renderers (`UPnP Native DSD / BluOS`) → `Memory Play` → Phase-Locked Multi-Room**:
   - `v2.3.0–v3.1.0` deliver lossless `BluOS` and `UPnP / DLNA` Native DSD512 / HQ NOS streaming.
   - `v3.5.0` introduces non-pageable `mlock` **`Memory Play`**, **`ESPHome` I2S**, and phase-locked multi-room **`AMR SyncGroup`**.

---

*Note: Every planned feature preserves AMR's core invariant — 100% Bit-Perfect audio by default with instant zero-DSP hardware bypass and headless Mac mini operation without Accessibility GUI scripting.*
