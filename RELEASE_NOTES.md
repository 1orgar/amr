<div align="center">
  <img src="https://raw.githubusercontent.com/1orgar/amr/main/docs/images/amr-social-preview.png?v=3" alt="AMR — Audio & Music Remote 3.1.3 — Schumann" width="100%">
</div>

# AMR — Audio & Music Remote 3.1.3 — "Schumann"

**v3.1.3 ("Schumann")** eliminates cold-cache & multi-rung HLS adaptive-bitrate interruptions on `HQ NOS PCM` / `HQ SDM DoP` / `Bit-Perfect` and hardens cold-launch `Music.app` catalog queue confirmation:
* **Zero-Interruption Cold-Cache & Multi-Rung HLS ABR Clock Anchoring (`BitPerfectLogMonitor` + `AudioEngineController` + `AudioProcessTapService`)**: Holds active higher integer-multiple same-family host/DSP clocks (`96.0 / 192.0 kHz` across `48.0 kHz` AAC & 24-bit ALAC rungs, and `88.2 / 176.4 kHz` across `44.1 kHz` rungs) across both deferred `+4.2 s` cold HLS Fast-Start fallbacks and multi-step `48k AAC → 48k 24-bit ALAC → 96k/192k 24-bit ALAC` recovery climbs with `0.00 ms` interruption, while preserving `96 / 192 kHz` persistent format cache entries across transient ABR dips and restricting `Music.app` transport holds strictly to the `< 2.2 s` `0:00` track boundary.
* **Cold-Launch `Music.app` Cloud Queue Confirmation Resilience (`SystemMusicPlayerBridge` + `MusicAppLifecycleManager`)**: Expands `prepareToPlayWithCompletionHandler:` (`4.0 s`) and `MPMusicPlayerStoreQueueDescriptor` start-confirmation (`9.5 s` primary / `7.5 s` alternate) budgets during the initial cold `Music.app` warmup window (`< 90 s` after launch, first 3 cloud starts in a session, or concurrent USB UAC2 PLL clock switch) so back-to-back searches on a fresh HLS cache never false-skip valid catalog tracks.
* **Includes all `v3.1.1 – v3.1.2` Production Hardware Refinements**: Authoritative `com.apple.Music` `optimizeSongVolume` Sound Check detection with `24 s` crest-factor refinement, Rotel `:9590` ASCII v2 (`?`) + v1 (`!`) dual-protocol polling & `60 s` standby conservation, strict `clientLock` → `sendLock` WebSocket broadcast safety, and automatic OTA Software Update notifications.

🌐 **Website & Interactive Signal Lab:** [https://amraudio.app](https://amraudio.app)

---

## ✨ Full `v3.1 "Schumann"` Feature Highlights

**AMR 3.1 ("Schumann")** expands AMR's 64-bit Studio DSP and CoreAudio engine with **Network Native `DSD64–DSD512` & `HQ NOS` streaming over `SDM-Link v1` (`:49153` `UDP-ISO` / `TCP`) and `UPnP / DLNA` (`AMR NAA`)**, a covariant **`DSD512 Dynamic 7EC`** 1-bit modulator with cross-architecture **`ARM64 NEON` & `x86_64 AVX2/SSE4.2` Radix-4 Viterbi Trellis (`4–32` branches, `L=20`)**, **`HQ NOS PCM Ultra`** tailored for discrete **`20-bit` & `24-bit` R2R ladder DACs** (`UPOLS Sinc-M 262k` / `AMX 64k`, `Gerzon–Craven LNS15` & `NS9`, `ZOH sinc⁻¹`, and a **4× Catmull–Rom `FP64` True-Peak ISP Limiter**), the signed **`AMRHiResBridge.driver` (`44.1–384 kHz`)** virtual HAL transport with **`Stereo Master Enforcement`**, **4-Phase Continuity iPhone Microphone Room `Auto-PEQ` over LAN HTTP**, **Per-DAC Custom Signal Path Topology**, **Web PWA UI/UX Parity with the Native iOS Client** (3-tab Signal Path + Blind A/B & PEQ A/B, Sleep Timer with TCP Amp Standby, Showcase Detail Headers, Tandem OLED Burn-In Shield), **Linn Kazoo-style Live Queue Drag-and-Drop**, **`10`-Brand TCP Amplifier Power & Volume Lifecycle**, **Remote Headless OTA Software Updates**, **Automatic Diagnostic Log Rotation**, and **648 automated Swift unit & DSP verification tests (~80% production coverage)**.

---

## 🌐 1. Network Native DSD512 & HQ NOS Transport (`SDM-Link v1` Direct ALSA DMA & `UPnP / DLNA` NAA)
* **`SDM-Link v1` (`sdm-ctl v0.8.1+`) Isochronous Binary Transport (`SDMLinkProtocol` + `SDMLinkSessionClient` + `SDMLinkTransportManager`)**:
  * Auto-discovers Linux ALSA endpoints across **SSDP `urn:sdm-lab:service:SDMLink:1`** (`X-SDM-LINK` + `X-SDM-LINK-NAME`, resolving `LOCATION` host first for inter-VLAN router SSDP relays), **UPnP `<X_SDMLINK>` / `ConnectionManager` `Sink`**, **Bonjour `_sdmlink._tcp.`**, and manual **`sdmlink://IP[:port]`** entries, deduplicating all channels by canonical UDN / endpoint socket.
  * Decouples large `Sinc-M 262k + 7EC` convolver blocks from the network via a **`mlock`-pinned `8 MiB` Lock-Free SPSC `AudioRing` (`6240 × 1344 B = 8,386,560 B` ≈ `1.486 s` `DSD512` cushion + `120 ms` pre-handshake prefill)** and streams **Mode A Isochronous `1360 B` MTU UDP (`FlagUDPIso = 0x08`)** tagged with **`DSCP EF` (`IP_TOS / IPV6_TCLASS = 0xB8` + `NET_SERVICE_TYPE_VO` + `2 MiB` `SO_SNDBUF`)**, IEEE 802.3 CRC32, **`~1 ms` Micro-Batching (`1..8` datagrams/tick; `4` packets every `952.38 µs` @ `DSD512`)** on a dedicated **Mach Real-Time `THREAD_TIME_CONSTRAINT_POLICY` + `mach_wait_until` pacer (`< 10 µs` jitter, `0.000 ppm` sub-nanosecond & Mach-tick carry, `15 ms` `maxLag` anti-burst clamp)** driven by a smooth **`PI-PLL` (`600‰` ALSA buffer target, `>= 880‰` `-3.5%` relief)**, **`20 Hz` `SACK` beacons**, **`1024`-slot Selective `NACK` ARQ retransmission (`~244 ms` @ `DSD512`)**, a mandatory **`3.0 s` RFC 8085 UDP circuit breaker**, **End-to-End ALSA DMA Bit-Perfect `StreamCRC32` verification (`FlagStreamCRC 0x20` / `"SDMV"` → `AckVerified 0x0080` before `"SDMR"` and `EOS`)**, and automatic **Mode B Pure TCP** fallback across **Native 1-bit DSD (`DSD_U32_BE` / `DSD_U32_LE`, `DSD64–DSD512`, 0-ASRC Dual-Grid)**, **HQ NOS PCM (`S32_LE` up to `768 kHz`)**, **DoP `0x05/0xFA` fallback**, and **Bit-Perfect PCM (`S16_LE` / `S24_3LE` / lossless `S32_LE` widening)**.
  * Supports live **In-Band `"SDMR"` (`0x53444D52`)** online format/rate switching (`PCM ↔ HQ NOS ↔ Native DSD512`) and **True Gapless (`AckGapless = 0x0020`)** track transitions inside a single persistent session, **`"SDMH"` (`0x53444D48`) DAC PLL Clock-Hold** (`0x69` DSD / `0x00` PCM silence on pause), and a **macOS System Settings toggle (`Playback → SDM-Link`)** to disable `SDM-Link` on dual-stack DMRs and stream standard UPnP HTTP files (`.dff` / `.dsf` / `.wav`) with race-free ALSA `EOS`/`Stop` handoff.
* **Direct Native DSD64–DSD512 over `UPnP / DLNA` (`NetworkDSDStreamFormatter` + `DLNADiscoveryManager`)**:
  * Streams pure 1-bit **Native `DSD64 / DSD128 / DSD256 / DSD512`** (`2.8224 – 24.576 MHz`, zero DoP overhead) directly over HTTP to Linux `UPnP / DLNA` endpoints running `mpd` / `upmpdcli` (such as **NanoPi NEO3**, Holo Red, Volumio, MoOde, and GentooPlayer).
  * Automatically negotiates renderer `GetProtocolInfo` capabilities across **`DSDIFF (.dff)`** (MSB-first interleaved) and **`Sony DSF (.dsf)`** (`4096 + 4096`-byte LSB-first planar blocks), with dual-grid `44.1 kHz / 48 kHz` (`11.2896 / 12.288 MHz` & `22.5792 / 24.576 MHz`) URI cache-busting so renderers re-lock native oscillators on every grid transition.
  * Seamless **`HQ NOS WAV` (`24-bit S24_LE` up to `705.6 / 768 kHz`)** fallback for PCM network streamers, plus **Manual UPnP Endpoint IP/Host Probe** and 1-click **SSDP Multicast Rescan** in macOS Settings for VLAN / multi-subnet setups.

---

## 🎛 2. `DSD512 Dynamic 7EC`, `256`-Tap `FP64` SACD ASRC & Radix-4 SIMD Trellis
* **Covariant `DSD512 Dynamic 7EC` Modulator (`SDM7DynamicEC512`)**:
  * 32-point pre-synthesized 7th-order state-balanced trajectory smoothly interpolating out-of-band gain (`Lee-OBG ∈ [1.14, 1.58]`) with Markov 1-bit transition entropy regularization (`H₂ ≈ 0.90–0.91 bit/clk`) — delivering `+4.8 dB` higher low-level SNR while keeping peak integrator states bounded (`0.28` vs `1.32`) within real-time Apple Silicon M1 budgets.
* **Compiled `-O3` Cross-Arch Radix-4 Viterbi Kernels & Hysteresis Governor (`RealtimeMachWorker`)**:
  * Dedicated `-O3` C SIMD kernels (`ARM64 NEON` & `x86_64 AVX2+FMA / SSE4.2`) supporting `M=1..M=16` (`4–32` branches, `L=20` step lookahead) and an anti-oscillation **Multi-Tier Adaptive Trellis Governor** (`50%` ring prefill + dual buffer/CPU load hysteresis).
* **Reference `256`-Tap `FP64` SACD `44.1k` ASRC & Serialized `DSD ↔ Bit-Perfect` Switching**:
  * `256`-tap Kaiser-windowed (`β = 16`, `> 160 dB` stopband) `Float64` polyphase ASRC preserves exact `1:1` tempo and `0.00 dB` passband flatness (`20 Hz – 20 kHz`) when converting `48 / 96 / 192 kHz` tracks onto strict SACD DoP grids (`176.4 / 352.8 / 705.6 kHz`).
  * Atomic `isHardwareReconfigurationInFlight` serialization cleanly detaches `CATapDescription` prior to USB `Hog Mode` / `AMRHiResBridge` transitions — eliminating `coreaudiod` deadlocks when toggling `DSD ↔ Bit-Perfect` mid-track.

---

## 🪜 3. `HQ NOS PCM Ultra` for Discrete R2R Ladders & `FP64` True-Peak ISP Limiter
* **Uniform Partitioned Overlap-Save (`UPOLS`) `FP64` Oversampling (`PolyphaseFFTOverlapSaveEngine`)**:
  * **`Sinc-M 262,144`-tap Linear-Phase** (`-203 dB` stopband) and **`AMX 65,536`-tap Minimum-Phase** (`-194.4 dB` stopband, `0%` pre-ringing) running in `0.25–0.34 ms` per stereo tile.
* **True `20-Bit` & `24-Bit` Discrete R2R Shapers + `ZOH sinc⁻¹` (`NOSPCMDitherQuantizer`)**:
  * Selectable **15th-order `Gerzon–Craven LNS15`** (`-48 dB` psychoacoustic floor), **9th-order `NS9`**, and **`TPDF`** dither with dedicated **`20-bit R2R` (`<< 12` strict MSB ladder masking)** and **`24-bit Multibit`** targets (tailored for *Laiv Harmony DAC 2, Holo Audio May/Spring/Cyan 2, Denafrips Terminator/Venus/Pontus*), paired with an exact 5-tap inverse **`ZOH sinc⁻¹`** HF pre-emphasis filter (`+0.22 dB @ 20 kHz` at `705.6/768 kHz`).
* **Post-Oversampler `FP64` True-Peak ISP Limiter (`NOSTruePeakOversampledLimiter`)**:
  * Restores full playback loudness parity (`-0.5 / 0.0 dB` default NOS headroom — no double attenuation) while catching `+3 dBTP` inter-sample overs reconstructed by steep Sinc oversamplers via a **4× Catmull–Rom True-Peak lookahead stage** (`-0.01 dBFS` ceiling, `~0.67 ms` `C¹` dual-boxcar S-curve, `12 ms` exponential release, and **`100%` bit-linear `gain == 1.0` bypass** on clean samples).

---

## 🛡 4. `AMRHiResBridge.driver` (`44.1–384 kHz`), `Stereo Master Enforcement` & Audible HLS Guard
* **Zero-Resampling Virtual CoreAudio HAL Transport (`AMRHiResBridge.driver`)**:
  * Optional Universal 2 (`arm64` + `x86_64`) Developer ID-signed HAL driver (`44.1 – 384 kHz`, 1-click install/uninstall in macOS Settings) that isolates `Music.app` from exclusive USB `Hog Mode` sample-rate ceilings (`705.6 / 768 kHz`) so `Music.app` continues streaming native `192 kHz` Hi-Res ALAC without falling back to built-in speakers.
* **`Stereo Master Enforcement` & Live Audible-Confirmed HLS ABR (`BitPerfectLogMonitor`)**:
  * Automatically disables hidden `Music.app` `48 kHz` Dolby Atmos downmixes, Sound Check, Sound Enhancer, and software EQ while locking streaming quality to `Hi-Res Lossless 24/192` (restoring user defaults cleanly when toggled off).
  * Confirms deferred cloud HLS `AAC / ALAC → Hi-Res` upgrades against live `AudioProcessTapService` RMS/peak audio buffers (`pendingAudibleRateUpgrade`) and tracks lossless vs. lossy rate grids independently — preventing stale cache mismatches when CDN tiers change.

---

## 🔗 5. Per-DAC Signal Path Topology, iOS-Parity Web PWA UX, Continuity Room `Auto-PEQ` & `10`-Brand TCP Amp Control
* **Per-Output-Device Signal Path Topology (`SignalPathTopologyStore` + `SettingsWindow`)**:
  * Configure and persist custom intermediate hardware stages (**`DDC`, `Master Clock`, `Bridge`, custom `DAC` name/interface, `Preamp`, `Power Amp`, `Headphone Amp`, `Speakers`**) individually for every USB DAC and UPnP/DLNA/`SDM-Link` streamer (including saved offline DACs and automatic fallback when a network renderer goes offline) in macOS Settings — automatically switching the visual chain in the Web PWA whenever the output device changes, complete with color-coded upconversion status badges.
  * When External TCP Amplifier Control is active, the controlled hardware attenuator is shown as a **non-deletable configurable stage** (`Preamplifier`, `Integrated Amplifier`, `AV Processor`, `Headphone Amplifier`, or `Power Amplifier`, with custom model name and input connection such as `XLR Balanced`) so downstream `Power Amp` and `Speakers` stages can be placed after a controlled preamp.
* **Web PWA UI/UX Parity with Native iOS Client (`amr-client-ios`)**:
  * **3-Tab Signal Path Inspector & Blind A/B Comparator**: Unified `Format · DR` top pill opening *Path & Output*, *DSP & Room*, and *Analysis* tabs with **Instant Zero-Dropout DSP A/B + Blind Test** (`Slot A ↔ Slot B ↔ 0 dB Bypass` + *Reveal*) and **Room PEQ A / B / Flat Bypass** switching.
  * **Audiophile Sleep Timer**: `15 / 30 / 45 / 60 / 90 / 120 min` presets, *End of Current Track*, and *End of Current Album* modes with a smooth `30 s` volume fade-out (restoring nominal level after pause) and optional **TCP Amplifier Auto-Standby** on completion.
  * **Showcase Detail Headers, Quick Action Tiles & Tandem OLED Burn-In Shield**: 2-column Album / Playlist / Artist headers (enlarged cover art + side-by-side *Play / Shuffle* capsules + *Full Discography ↔ In My Library* toggle), pinned safe-area `⋯` Track Actions sheet with Quick Action Tiles & pure-black OLED New Playlist dialog, desktop/card OLED context menus, global keyboard shortcuts (`⌘ + →/←`, `⌘ + ↑/↓`, `⌘ + K`, `Shift + ⌘ + T`, `⌘ + S`, `⌘ + B`, `⌘ + L`, `⌘ + D`), and StandBy / TV Mode **Tandem OLED Shield** (`±4 px` 60-second pixel-shift orbit, `6 s` idle chrome auto-hide, `5 min` auto-dim, *32-Band RTA* vs *Minimal OLED*).
* **Zero-HTTPS Continuity iOS Microphone Room `Auto-PEQ` (`RoomAcousticService` + `AUHAL`)**:
  * 4-phase acoustic measurement straight from the Web PWA over pure LAN HTTP (`http://<mac-ip>:8080`) using **Apple Continuity iPhone Microphone** (prioritized by default) or USB calibration mics — decoupled from iOS WebSocket background suspension during the Continuity screen, waiting for live AWDL audio frames and room acoustic arrival (`+350 ms RT60`) before capturing a full `6.0 s` steady-state `-14 dBFS` Pink Noise window, auto-dismissing the Continuity overlay, and resuming paused music automatically.
* **Linn Kazoo-Style Live Queue & Refined Player Context Menu**:
  * Drag-and-drop track reordering in the Web PWA queue (`moveTrackInQueue`), always-expanded full playback history, `Stop After Current` toggle, deletion tombstones preventing cloud library "resurrection", context-aware `⋯` menu ordering (*Go to Artist → Go to Album → Stop After Current → Create Station → Digital Booklet → AI Wave*), and interactive Roon-style clickable credits inside Digital Booklets with `< Booklet` back-navigation.
* **`10`-Protocol TCP Hardware Amplifier Lifecycle (`ExternalAmpTCPController`)**:
  * Adds **Yamaha (`YNCA :50000`)**, **Onkyo / Integra / Pioneer (`eISCP :60128`)**, **Anthem (`:14999`)**, **McIntosh (`:5002`)**, and **Cambridge Audio (`:23`)** alongside **Rotel (`:9590`)**, **Denon / Marantz (`:23`)**, **Hegel (`:50001`)**, **NAD (`:30000`)**, and **Lyngdorf (`:84`)** — featuring `±1%` precision stepping, **`Auto-Wake on Play`**, **`Auto-Standby on Idle`**, startup volume-jump protection, exponential-backoff reconnect, a clean lockable volume slider, and a home-screen connection alert banner.
* **Remote Headless OTA Software Updates (`SoftwareUpdateService`)**:
  * Automatically checks GitHub Releases and surfaces available updates in **macOS Settings**, the **Menu Bar**, and the **Web PWA** (Home screen update banner + System & Device inspector), with 1-click remote OTA installation for authorized admin devices.
  * Enforces `SHA-256` digest verification, `Developer ID` + `TeamIdentifier` matching, Gatekeeper `spctl --assess` pre-flight validation, and `LSFileQuarantineEnabled = false` so headless Mac mini servers update and restart cleanly with **zero macOS `"downloaded from the Internet"` prompts**.
* **Automatic Diagnostic Log Rotation & `645` Unit Tests (`~80%` Coverage)**:
  * Configurable size-bounded log rotation (`MB × archive count`) in `DiagnosticLogger`, backed by **645 passing Swift unit & DSP verification tests** across `215+` production source files.

---

## 📦 Installation

### Homebrew (macOS 14.0+)
```bash
brew tap 1orgar/tap
brew trust 1orgar/tap 2>/dev/null || true
brew install --cask 1orgar/tap/amr
```

### Manual DMG
1. Download **`AMR-Universal.dmg`** below (Universal 2 binary for **Apple Silicon M1–M4** and **Intel `x86_64`**, macOS 14.0+).
2. Open the `.dmg` and drag **`Audio & Music Remote.app`** to **`/Applications`**.
3. Launch **Audio & Music Remote** from `/Applications` and grant permission to control `Music.app` when prompted.
