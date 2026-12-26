# AMR Hybrid 64-Bit Studio DSP Engine: Dynamic 7EC DSD512, Discrete R2R HQ NOS & Room Auto-PEQ

**AMR — Audio & Music Remote (`v3.1 "Schumann"`)** includes a native real-time 64-bit audio engine written in Swift and `-O3` SIMD C (`ARM64 NEON` + `x86_64 AVX2/SSE4.2` + `UPOLS FP64`), communicating directly with the **macOS CoreAudio HAL** in exclusive **`Hog Mode` + `Direct Non-Mixable Integer (0x4c)`** and streaming **Network Native `DSD64–DSD512` (`.dff` / `.dsf`)** over Gigabit Ethernet — while preserving an instant 1-click return to **100% Bit-Perfect Direct Bypass**.

---

## Table of Contents

1. [Audio Engine Modes (Bit-Perfect, DSD DoP / Native DSD512 & HQ PCM NOS)](#1-audio-engine-modes-bit-perfect-dsd-dop--native-dsd512--hq-pcm-nos)
2. [Preset Management & Built-In Factory Presets](#2-preset-management--built-in-factory-presets)
3. [DSP Parameter Reference & Sonic Impact](#3-dsp-parameter-reference--sonic-impact)
4. [CoreAudio HAL, `AMRHiResBridge.driver` & Network Native DSD (`UPnP / DLNA` NAA)](#4-coreaudio-hal-amrhiresbridgedriver--network-native-dsd-upnp--dlna-naa)
5. [Hardware Loudness Normalization (`10` TCP Amp Protocols), `iTunNORM` & Crest Compensation](#5-hardware-loudness-normalization-10-tcp-amp-protocols-itunnorm--crest-compensation)
6. [64-Bit Room Acoustic Correction (`Auto-PEQ` via iPhone / iPad Mic)](#6-64-bit-room-acoustic-correction-auto-peq-via-iphone--ipad-mic)
7. [Audiophile Late-Night Dynamic Range Control (`Late-Night DRC`)](#7-audiophile-late-night-dynamic-range-control-late-night-drc)
8. [Pre-DSP Mastering Restoration (`De-Clipper` & `Weiss Dynamic De-Esser`)](#8-pre-dsp-mastering-restoration-de-clipper--weiss-dynamic-de-esser)

---

## 1. Audio Engine Modes (Bit-Perfect, DSD DoP / Native DSD512 & HQ PCM NOS)

### 1.1. `Bit-Perfect Passthrough (Off)`
Direct bit-for-bit delivery of the native Apple Music PCM stream (`44.1 – 192 kHz`, `16/24-bit`) to your external DAC with zero oversampling, zero modulation, **`Stereo Master Enforcement`** (preventing hidden `48 kHz` Dolby Atmos downmixes), and live RMS-confirmed hardware sample-rate switching via `BitPerfectLogMonitor`.

### 1.2. `DSD DoP & Network Native DSD (7EC / Dynamic 7EC SDM)`
Converts incoming PCM into a high-rate 1-bit **DSD64 / DSD128 / DSD256 / DSD512** stream (`2.8224 – 24.576 MHz`) using a 7th-order cascaded modulator with Chebyshev NTF resonator notches (`7EC` / covariant `Dynamic 7EC`) and compiled `-O3` **Radix-4 Viterbi Trellis lookahead** (`TrellisViterbiModulator`, `4–32` branches, `L=20`):
* **Local USB DAC / DDC (`DSD64 / DSD128 / DSD256 DoP`)**: packed losslessly into **DoP v1.1 (`DSD over PCM`, `0x05 / 0xFA` markers)** up to `705.6 / 768 kHz` (`11.2896 / 12.288 MHz`), causing your external USB DAC or I²S DDC (*Singxer, Laiv Harmony, Holo Audio, Denafrips, Topping, SMSL, Chord, RME*) to bypass internal PCM interpolation filters.
* **Network Linux `SDM-Link v1` (`sdm-ctl v0.8.1+`) & `UPnP / DLNA` NAA (`Native DSD64–DSD512`)**:
  * **`SDM-Link v1` Direct ALSA DMA Transport (`:49153` TCP Control + `1360 B` MTU Isochronous UDP-ISO Data Plane)**: auto-discovered via SSDP `urn:sdm-lab:service:SDMLink:1` (`X-SDM-LINK` with inter-VLAN SSDP relay `LOCATION` resolution), UPnP `<X_SDMLINK>`, `ConnectionManager` `Sink`, Bonjour `_sdmlink._tcp.`, or `sdmlink://IP[:port]`. Decouples large `Sinc-M 262k + 7EC` convolver blocks from the network via an **`8 MiB` `mlock`-pinned Lock-Free SPSC `AudioRing` (`6240 × 1344 B = 8,386,560 B` ≈ `1.486 s` `DSD512` cushion + `120 ms` pre-handshake prefill)**, streaming `DSD_U32_BE` / `DSD_U32_LE` (`DSD64–DSD512`), `HQ NOS S32_LE` (`705.6 / 768 kHz`), and `Bit-Perfect PCM` (`S16_LE` / `S24_3LE` / `S32_LE`) tagged with **`DSCP EF` (`0xB8` + `2 MiB` `SO_SNDBUF`)**, **`~1 ms` Micro-Batching (`1..8` datagrams/tick; `4` packets every `952.38 µs` @ `DSD512`)** on a dedicated **Mach Real-Time `THREAD_TIME_CONSTRAINT_POLICY` + `mach_wait_until` pacer (`< 10 µs` jitter, `0.000 ppm` sub-nanosecond & Mach-tick carry, `15 ms` `maxLag` anti-burst clamp)** steered by a **`600‰` `PI-PLL` loop (`>= 880‰` `-3.5%` relief)**, **`20 Hz` `SACK` beacons**, **`1024`-slot Selective `NACK` ARQ (`~244 ms` @ `DSD512`)**, **`3.0 s` RFC 8085 UDP circuit breaker**, **End-to-End `"SDMV"` ALSA DMA `StreamCRC32` verification (`FlagStreamCRC 0x20` → `AckVerified 0x0080` before `"SDMR"` and `EOS`)**, **In-Band `"SDMR"` online rate/format switching & True Gapless (`AckGapless`)**, and **`"SDMH"` DAC PLL Clock-Hold** (`0x69` DSD / `0x00` PCM silence on pause).
  * **`UPnP / DLNA` HTTP NAA**: streamed directly as pure 1-bit **`DSDIFF (.dff)`** or **`Sony DSF (.dsf)`** up to **`22.5792 / 24.576 MHz` (`DSD512`)** to Linux `mpd` / `upmpdcli` renderers (*NanoPi NEO3, Holo Red, Volumio, MoOde, GentooPlayer*) with zero DoP framing overhead.

### 1.3. `HQ PCM NOS Ultra` (Discrete `20-Bit` & `24-Bit` R2R PCM up to `768 kHz`)
**`NOS` (*Non-Oversampling*)** feeds an external DAC a pre-upsampled PCM stream locked to the **maximum native sample rate of your DAC** (`705.6 / 768 kHz`, `352.8 / 384 kHz`, or `176.4 / 192 kHz` over S/PDIF).

**Why this matters acoustically:**
1. Conventional DAC chips contain small built-in hardware interpolation filters constrained by silicon die area and power budget.
2. Discrete **R2R / Multibit ladder DACs** (*Laiv Harmony DAC 2, Holo Audio May/Spring/Cyan 2, Denafrips Terminator/Venus/Pontus/Ares, Musician Pegasus, Schiit Multibit*) bypass internal digital filters in `NOS` mode. Feeding raw `44.1 kHz` into an unfiltered R2R ladder creates ultrasonic imaging aliases above `22.05 kHz` and a Zero-Order Hold (`sinc`) treble droop (`-3.92 dB` at Nyquist).
3. AMR's **`HQ PCM NOS Ultra`** runs Uniform Partitioned Overlap-Save (`UPOLS`) `Float64` convolution (**`AMX 65,536` taps** or **`Sinc-M 262,144` taps**), applies an exact 5-tap inverse **`ZOH sinc⁻¹`** HF pre-emphasis filter (`+0.22 dB @ 20 kHz` at `705.6/768 kHz`), protects reconstructed inter-sample overs through a **4× Catmull–Rom `FP64` True-Peak ISP Limiter (`NOSTruePeakOversampledLimiter`)**, and requantizes into **`20-bit R2R` (`<< 12` strict MSB masking)** or **`24-bit Multibit`** words via **`Gerzon–Craven LNS15`** (`-48 dB` psychoacoustic shaping), **`NS9`**, or **`TPDF`**.
4. Strict **`20-bit R2R` (`<< 12`)** mode zeroes the bottom 12 bits of the `S32_LE` frame so thermal noise never toggles uncalibrated lower resistor pairs on physical `20-bit` discrete R2R ladders while achieving `< -165 dBFS` audible noise floor (`20 Hz – 20 kHz`).

---

## 2. Preset Management & Built-In Factory Presets

* **Authoring & fine-tuning presets** — inside **macOS Settings → `DSP`** (`DSPPresetManager`): save custom presets, update parameters, rename, or delete. All presets sync automatically across Macs via **iCloud Drive**.
* **One-tap preset switching** — inside the **Web PWA (`Signal Path → DSP Preset`)** and the **macOS Menu Bar (`🎛️ DSP Preset`)**, while preserving your selected output DAC.

### Built-In Factory Presets (`8` Reference Profiles)

| Preset | Pipeline Configuration | Target System & Sonic Character |
| :--- | :--- | :--- |
| **Bit-Perfect Passthrough (Off)** | Direct native PCM, zero DSP | 1:1 bit-exact output locked to source sample rate (`44.1 – 192 kHz`) |
| **SACD Reference (DSD256 • 7EC-Balanced)** | `DSD256 DoP (705.6 kHz)`, `7EC-Balanced`, `Trellis M=8 (16 branches, L=20)`, `AMX 64k Min-Phase`, `Strict SACD 44.1k` (`256-tap FP64 ASRC`), `-3.5 dB` | Universal USB DoP reference: deep soundstage, analog fluidity, exact tempo & tonal balance across `44.1k` & `48k` masters |
| **Max Stage & Air (DSD256 • 7EC-Super • Metal)** | `DSD256 DoP (705.6 kHz SACD)` / `UPnP Dual-Grid`, `7EC-Super`, `Trellis M=16 (32 branches)`, `Sinc-M 262k Lin-Phase`, `Auto Clock`, `-3.5 dB` | Holographic depth and micro-detail for classical, acoustic, and jazz across USB DoP & UPnP Native DSD |
| **Network Native DSD512 (UPnP / AMR NAA • 7EC-Balanced)** | `Native DSD512 (22.58/24.58 MHz .dff/.dsf)`, `Dynamic 7EC`, `Trellis M=8 (auto M=4 on M1)`, `AMX 64k Min-Phase`, `Auto Dual-Grid (0 ASRC)`, `-3.5 dB` | Flagship Gigabit UPnP / Linux `mpd` NAA streaming (*NanoPi NEO3, Holo Red*) |
| **Attack & Drive (DSD128 • 7EC-Transient)** | `DSD128 DoP (352.8 kHz SACD)` / `UPnP Dual-Grid`, `7EC-Transient (OBG 1.38)`, `Trellis M=8`, `AMX 64k Min-Phase`, `Auto Clock`, `-3.0 dB` | Zero pre-ringing transient punch for rock, metal, funk, and electronic music |
| **Optical / Coaxial S/PDIF (DSD64 DoP)** | `DSD64 DoP (176.4 kHz / 24-bit)`, `7EC-Balanced`, `Trellis M=8`, `AMX 64k Min-Phase`, `Strict SACD 44.1k`, `-3.5 dB` | Tailored for USB-to-S/PDIF DDC bridges and coaxial/Toslink DAC inputs (`≤ 192 kHz`) |
| **Multibit / R2R 24-bit (Sinc-M 262k • LNS15)** | `HQ NOS PCM (705.6/768 kHz)`, `Sinc-M 262k Lin-Phase FP64`, `ZOH sinc⁻¹`, `Gerzon–Craven LNS15 24-bit`, `-0.5 dB` + `4× True-Peak ISP` | Maximum spatial precision and resolution for `24-bit` multibit & R2R DACs |
| **Discrete R2R 20-bit (Zero Pre-Ring • LNS15)** | `HQ NOS PCM (705.6/768 kHz)`, `AMX 64k Min-Phase (0% pre-ring)`, `ZOH sinc⁻¹`, `LNS15 True 20-bit R2R (<< 12)`, `-0.5 dB` + `4× True-Peak ISP` | Tailored for physical `20-bit` discrete R2R ladders (*Laiv Harmony DAC 2, Holo, Denafrips*) with natural transient attack |

---

## 3. DSP Parameter Reference & Sonic Impact

### 3.1. DSD Rate (`DSD64` / `DSD128` / `DSD256` / `DSD512`)
* **`DSD64`** (`2.8224 / 3.072 MHz`, DoP carrier `176.4 / 192 kHz`) — Scarlet Book SACD standard; compatible with optical Toslink and coaxial S/PDIF (`≤ 192 kHz`).
* **`DSD128`** (`5.6448 / 6.144 MHz`, DoP carrier `352.8 / 384 kHz`) — pushes ultrasonic modulation noise an octave higher with low CPU usage.
* **`DSD256`** (`11.2896 / 12.288 MHz`, DoP carrier `705.6 / 768 kHz`) — hardware DoP ceiling on macOS CoreAudio USB Audio Class 2 (`> 155 dB` audible SNR; also supported natively over UPnP NAA).
* **`DSD512`** (`22.5792 / 24.576 MHz`, Network Native `.dff` / `.dsf`) — streamed natively over Gigabit `UPnP / DLNA` to Linux NAA renderers (`mpd` / `upmpdcli`), powered by the **`Dynamic 7EC`** modulator.

### 3.2. 7th-Order Modulator Profiles (`7EC` & `DSD512 Dynamic 7EC`)
* **`7EC-Transient` (`OBG = 1.38`)**: conservative out-of-band gain with fast loop settling for tight bass and percussive slam.
* **`7EC-Balanced` (`OBG = 1.50`)**: reference compromise between audible-band SNR and integrator stability margin.
* **`7EC-Super` (`OBG = 1.62`)**: aggressive noise suppression across vocal and treble bands (best paired with `-3.5 … -4.0 dB` headroom and `Trellis M=8..16`).
* **`DSD512 Dynamic 7EC` (`SDM7DynamicEC512`)**: 32-point precomputed covariant state-balanced trajectory smoothly adapting `Lee-OBG ∈ [1.14, 1.58]` per signal envelope alongside Markov 1-bit transition entropy regularization (`H₂ ≈ 0.90–0.91 bit/clk`) — gaining `+4.8 dB` quiet-passage SNR while bounding peak integrator excursion (`0.28` vs `1.32`).

### 3.3. Radix-4 Viterbi Trellis (`M = 1..16`, `4–32` Branches, `L=20`) & Adaptive Governor
Compiled `-O3` SIMD kernels (`ARM64 NEON` & `x86_64 AVX2+FMA / SSE4.2`) evaluate `4` to `32` parallel 7-integrator state trajectories across a `20`-step lookahead window with ISI regularization. On `DSD256 M=16` and `DSD512`, a hysteresis-stabilized **Multi-Tier Adaptive Trellis Governor** monitors both ring-buffer fill (`50%` prefill) and real-time tile CPU load to prevent dropouts without branch-order oscillation.

### 3.4. `UPOLS` `FP64` Oversamplers (`AMX 64k` vs `Sinc-M 262k`) & `256`-Tap SACD ASRC
* **`AMX 65,536-Tap (FP64 UPOLS)`**: Uniform Partitioned Overlap-Save convolution in true IEEE-754 `Float64` (`-194.4 dB` Nyquist stopband, `~0.25 ms` per stereo tile).
* **`Sinc-M 262,144-Tap (FP64 UPOLS)`**: Ultra-long `262,144`-tap Kaiser-windowed Sinc convolution (`-203.0 dB` Nyquist stopband, `~0.34 ms` per stereo tile) for surgical Nyquist transition steepness and orchestral separation.
* **`256`-Tap `FP64` Kaiser (`β = 16`) Polyphase ASRC & Pure-DSD Clock Policies**: Under default **`Auto (DoP: SACD 44.1k • Native: Dual-Grid)`** (`.adaptiveDualGrid`), local macOS USB/S/PDIF DoP (`0x05/0xFA`) strictly follows the DoP v1.1 Open Standard on SACD `44.1 kHz` carriers (`176.4 / 352.8 / 705.6 kHz`, engaging the `256`-tap `FP64` polyphase ASRC on `48 / 96 / 192 kHz` tracks with `> 160 dB` alias rejection and `0.00 dB` passband flatness to `20 kHz`), while network `UPnP Native DSD` (`.dff/.dsf`) runs zero-ASRC Dual-Grid (`44.1k / 48k`). **`Strict SACD 44.1k`** locks both transports to `44.1k`, and **`Dual-Grid 44.1k / 48k (incl. 384/768k DoP)`** (`.forceDualGridDoP`) provides explicit opt-in `48k`-grid DoP without ever switching DSD mode into PCM.

### 3.5. Phase Response (`Linear-Phase` vs `Minimum-Phase`)
* **`Linear-Phase`**: zero phase dispersion across `20 Hz – 20 kHz` — preserves spatial cues and hall reverb tails.
* **`Minimum-Phase`**: computed via Kolmogorov–Hilbert cepstral factorization — eliminates pre-ringing (`0%` pre-impulse energy) for natural acoustic transient attack.

### 3.6. `HQ NOS` Word Shapers (`20/24-Bit LNS15`, `NS9`, `TPDF`), `ZOH sinc⁻¹` & `FP64` True-Peak Limiter
* **`Gerzon–Craven LNS15` (`24-bit` & `20-bit R2R << 12`)**: 15th-order psychoacoustic error-feedback shaper (`-48 dB` audible-band reduction).
* **`9th-Order NS9` (`20-bit R2R` & `24-bit`) & `TPDF`**: Milder ultrasonic energy profile for sensitive discrete analog output stages, plus flat triangular PDF dither.
* **5-Tap Exact Inverse `ZOH sinc⁻¹`**: Compensates the natural `sin(πf/fs)/(πf/fs)` staircase roll-off of filterless NOS ladders (`+0.22 dB @ 20 kHz` at `705.6/768 kHz`).
* **Post-Oversampler `FP64` True-Peak ISP Limiter (`NOSTruePeakOversampledLimiter`)**: Placed immediately after `8×/16×` oversampling (where Gibbs inter-sample peaks up to `+3 dBTP` materialize) and ahead of `LNS15` feedback quantization. Uses 4× Catmull–Rom cubic-spline True-Peak detection (`16×–64×` effective oversampled precision), a `-0.01 dBFS` ceiling (`> 600 LSB` margin @ `20-bit`), a `~0.67–0.73 ms` (`512` frames @ `705.6/768 kHz`) monotonic-deque lookahead smoothed by a dual-boxcar `C¹` S-curve, and a **`12 ms`** exponential release (`τ = 0.012 s`) that latches back to **`100%` bit-linear `gain == 1.0`** on clean signals — allowing `-0.5 dB` or `0.0 dB` NOS headroom with zero clipping and full loudness parity with Bit-Perfect & DSD modes.

---

## 4. CoreAudio HAL, `AMRHiResBridge.driver` & Network Native DSD (`UPnP / DLNA` NAA)

* **`AMRHiResBridge.driver` (`44.1 – 384 kHz`)**: Optional Universal 2 (`arm64` + `x86_64`) Developer ID-signed virtual CoreAudio HAL plug-in (`1`-click install/uninstall in macOS Settings → `DSP`). When local USB `Hog Mode` locks an external DAC at `705.6 / 768 kHz`, `AMRHiResBridge` acts as a zero-resampling `44.1 – 384 kHz` default system output sink so `Music.app` continues decoding native `192 kHz` Hi-Res ALAC without dropping back to `48 kHz` built-in speakers.
* **Atomic `DSD ↔ Bit-Perfect` HAL Serialization**: `isHardwareReconfigurationInFlight` synchronously detaches `AudioProcessTapService` (`CATapDescription`) before acquiring or releasing USB `Hog Mode` and `AMRHiResBridge`, preventing concurrent `coreaudiod` aggregate-device stalls during live mid-track mode switches.
* **Network Renderers (`SDM-Link v1`, `UPnP Native DSD512` & `BluOS`)**:
  * When a Linux **`SDM-Link v1` (`sdm-ctl v0.8.1+`)** endpoint is active, AMR opens a persistent `:49153` control & `1360 B` MTU `UDP-ISO` session backed by an `8 MiB` lock-free SPSC `AudioRing`, `~1 ms` Mach Real-Time micro-batch pacing, and `1024`-slot Selective `NACK` ARQ (with automatic Mode B Pure TCP fallback and `3.0 s` RFC 8085 UDP circuit-breaker protection), delivering raw `DSD_U32_BE` (`DSD64–DSD512`), `HQ NOS S32_LE` (`up to 768 kHz`), or `Bit-Perfect PCM` directly into the ALSA DMA ring with live In-Band `"SDMR"` sample-rate/format switching, `"SDMV"` end-to-end `StreamCRC32` verification, and `"SDMH"` Clock-Hold pause. On dual-stack DMRs advertising both `SDM-Link` and UPnP `AVTransport`, `SDM-Link` can be toggled off in **macOS Settings → `Playback → SDM-Link`** to stream standard UPnP HTTP files (`.dff` / `.dsf` / `.wav`) with race-free `EOS` / `AVTransport#Stop` handoff.
  * When a Linux `UPnP / DLNA` renderer advertising `audio/x-dff` or `audio/x-dsf` is selected while DSP is active, AMR routes the 64-bit DSP pipeline directly into `/stream/live.dff` or `/stream/live.dsf` (`DSD64–DSD512`, Dual-Grid `44.1k / 48k` with URI cache-busting) — or `/stream/live-dsp.wav` (`24-bit S24_LE` up to `768 kHz`) in `HQ NOS` mode.
  * When streaming to **Bluesound / BluOS** or a standard UPnP renderer in `Bit-Perfect Passthrough`, AMR automatically suspends local USB `Hog Mode` and streams uncompressed **Bit-Perfect LPCM / WAV (`16/24-bit`, `44.1–192 kHz`)** via `/stream/live.wav`.

---

## 5. Hardware Loudness Normalization (`10` TCP Amp Protocols), `iTunNORM` & Crest Compensation

Scaling digital samples in software destroys bit-perfect integrity (and corrupts `0x05 / 0xFA` DoP markers). AMR performs track loudness normalization and power lifecycle control strictly in the **external amplifier's hardware attenuator** over native TCP sockets (`ExternalAmpTCPController`):

* **10 Supported Hardware Protocols**: **Rotel (`:9590`)**, **Denon / Marantz (`:23`)**, **Hegel (`:50001`)**, **NAD (`:30000`)**, **Lyngdorf (`:84`)**, **Yamaha (`YNCA :50000`)**, **Onkyo / Integra / Pioneer (`eISCP :60128`)**, **Anthem (`:14999`)**, **McIntosh (`:5002`)**, and **Cambridge Audio (`:23`)** — complete with `±1%` precision stepping, **`Auto-Wake on Play`**, **`Auto-Standby on Idle`**, startup `Zero-Jump` / `Max Volume Cap` protection, and exponential-backoff reconnect.
* **3-Tier Loudness & Crest Engine**:
  1. **Tier 1 — Local Files**: `AppleSoundCheckService` reads `com.apple.iTunes:iTunNORM` atoms (`.m4a/.mp4`) or `COMM iTunNORM` frames (`.mp3/.aiff`).
  2. **Tier 2 — Apple Music Cloud Catalog**: fetches only the initial HTTP byte range (`bytes=0-98303`) of catalog headers to extract official studio `iTunNORM` values in milliseconds.
  3. **Tier 3 — Untagged Streams**: `SpectralIntegrityAnalyzer` measures real-time `ITU-R BS.1770` K-weighted loudness (`LUFS`) and caches results on disk + iCloud Drive.
  4. **Psychoacoustic Crest Compensation & `[Music.app SC Guard]`**: Restores up to `+3.5 dB` of perceived punch on hyper-compressed masters (`Crest < 10.5 dB`) while leaving dynamic `DR11+` recordings untouched (`0.0 dB`), and automatically cancels duplicate attenuation if `Music.app`'s internal Sound Check is active.

---

## 6. 64-Bit Room Acoustic Correction (`Auto-PEQ` via iPhone / iPad Mic)

* **Pink Noise & iOS MEMS Mic Calibration**: `RoomAcousticService` plays semi-correlated Paul Kellet pink noise (`85% Mid + 15% Side`) through your speakers (local DAC or `BluOS / DLNA`) while your iPhone or iPad records from the listening position directly inside the Web PWA (`4096-pt vDSP Welch FFT`, 31 ISO 1/3-octave bands `20 Hz – 20 kHz`).
* **Harman In-Room Target & Asymmetric 8-Band 64-Bit RBJ Synthesis**:
  * Prioritizes narrow cuts (`up to -9.0 dB`, `Q = 2.0 … 3.6`) on standing room modes (`35 – 220 Hz`) to eliminate bass boom and unmask midrange clarity.
  * Limits acoustic dip boosts to a gentle `+3.5 dB` (`Q = 1.1 … 1.6`) with automatic negative **`Preamp Headroom`** in `Float64` so digital clipping is mathematically impossible.
* **Zero-Overhead Bypass**: When `Auto-PEQ`, `Late-Night DRC`, and Pre-DSP Restoration are all set to `Off` in `Bit-Perfect Passthrough`, the local CoreAudio processor completely unloads for pure 1:1 hardware passthrough.

---

## 7. Audiophile Late-Night Dynamic Range Control (`Late-Night DRC`)

Designed in `64-bit Float64` for late-evening listening to wide-dynamic-range symphonic, jazz, and film score recordings (`DR14–DR20+`) without tape-hiss pumping or transient squashing:

1. **Dual-Envelope `ITU-R BS.1770` K-Weighted Detector**: combines a slow program upward-lift envelope (`~1.8 s`) for quiet passages (`pianissimo`) with a fast soft-knee crest envelope (`25 ms`) for sudden orchestral `tutti`.
2. **`-63 dBFS` Tape Hiss & Pause Gate**: smoothly returns positive make-up gain to `0.0 dB` during track intros, fades, and silent pauses.
3. **64-Sample Look-Ahead True-Peak Limiter (`-1.0 dBTP`)**: guarantees zero clipping with three selectable profiles synced via iCloud Drive: **`Off (100% Bit-Perfect)`**, **`Gentle (Jazz / Vocal)`**, and **`Night Concert (Symphony / OST)`**.

---

## 8. Pre-DSP Mastering Restoration (`De-Clipper` & `Weiss Dynamic De-Esser`)

Positioned at the very front of the `64-bit Float64` pipeline — **strictly ahead of `Headroom`, `Room Auto-PEQ`, and `Late-Night DRC`** so minimum-phase EQ filters never tilt clipped flat-top plateaus prior to reconstruction:

```text
Float32 (Tap) → [0a] Mastering De-Clipper → [0b] Weiss De-Esser → [1] Headroom → [2] Room Auto-PEQ → [3] Late-Night DRC → UPOLS Oversampler → [4] 4× True-Peak ISP / Dynamic 7EC → DAC / NAA
```

* **Loudness-War `MasteringDeClipper`**: adaptive brickwall ceiling tracker + 256-sample look-ahead **Cubic Hermite `C1` spline reconstruction** restores shaved transient peaks (up to `+4.2 dB`), while **`Auto — Smart Guard`** automatically bypasses clean audiophile masters (`DR11+`, `100% Bit-Exact` on unclipped samples).
* **Level-Independent `WeissDynamicDeEsser`**: inspired by *Weiss DS1-MK3 / DAC501*, compares Mid-weighted sibilance energy (`6.5–7.0 kHz`) against main signal body (`> 180 Hz`) so vocal harshness is tamed identically at `-26 dBFS` whispers and `0 dBFS` choruses via zero-phase-shift symmetric RBJ subtraction (`y[n] == x[n]` between sibilants).
