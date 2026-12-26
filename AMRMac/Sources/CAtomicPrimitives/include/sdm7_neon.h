#ifndef AMR_SDM7_NEON_H
#define AMR_SDM7_NEON_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    double b0;
    double a1, a2, a3;
    double g1, g2, g3;
    double c1, c2, c3;
    double ff0, ff1, ff2, ff3, ff4, ff5, ff6;
    double o0_0, o0_1, o0_2, o0_3, o0_4, o0_5, o0_6;
    double o1_0, o1_1, o1_2, o1_3, o1_4, o1_5, o1_6;
    double isiLambda;
    double softClipThreshold;
} AMRSDM7CoeffsC;

typedef struct {
    double s0, s1, s2, s3, s4, s5, s6;
    double isi;
    double cost;
    uint64_t hist;
} AMRSDM7SlotC;

int amr_sdm7_radix4_m1_neon(
    const double *inputSamples,
    int sampleCount,
    int byteCount,
    double tailNextSample,
    uint8_t *dsdOutputBytes,
    int L,
    int isiOn,
    double ditherAmp,
    const AMRSDM7CoeffsC *c,
    AMRSDM7SlotC *slots,
    double *ioPeakAmp,
    uint64_t *ioRng0,
    uint64_t *ioRng1
);

int amr_sdm7_radix4_m2_neon(
    const double *inputSamples,
    int sampleCount,
    int byteCount,
    double tailNextSample,
    uint8_t *dsdOutputBytes,
    int L,
    int isiOn,
    double ditherAmp,
    const AMRSDM7CoeffsC *c,
    AMRSDM7SlotC *slots,
    int *ioCurCount,
    double *ioPeakAmp,
    uint64_t *ioRng0,
    uint64_t *ioRng1
);

int amr_sdm7_radix4_m4_neon(
    const double *inputSamples,
    int sampleCount,
    int byteCount,
    double tailNextSample,
    uint8_t *dsdOutputBytes,
    int L,
    int isiOn,
    double ditherAmp,
    const AMRSDM7CoeffsC *c,
    AMRSDM7SlotC *slots,
    int *ioCurCount,
    double *ioPeakAmp,
    uint64_t *ioRng0,
    uint64_t *ioRng1
);

int amr_sdm7_radix4_m8_neon(
    const double *inputSamples,
    int sampleCount,
    int byteCount,
    double tailNextSample,
    uint8_t *dsdOutputBytes,
    int L,
    int isiOn,
    double ditherAmp,
    const AMRSDM7CoeffsC *c,
    AMRSDM7SlotC *slots,
    int *ioCurCount,
    double *ioPeakAmp,
    uint64_t *ioRng0,
    uint64_t *ioRng1
);

/// Returns active compiled C Radix-4 SIMD ISA:
/// `1` = ARM64 NEON, `2` = x86_64 SSE4.2, `3` = x86_64 AVX2+FMA, `0` = portable Swift fallback.
int amr_sdm7_active_simd_isa(void);

/// Test hook on x86_64 (`0` = auto CPUID/XGETBV, `2` = clamp to SSE4.2, `3` = AVX2+FMA if supported).
void amr_sdm7_x86_force_isa_for_testing(int level);

/// In-place 5-tap exact inverse Zero-Order Hold (`ZOH sinc^-1`) pre-emphasis for NOS R2R DACs.
/// `isMinimumPhase == 0`: 5-tap symmetric linear-phase `[3/640, -29/480, 1067/960, -29/480, 3/640]`;
/// `isMinimumPhase != 0`: 5-tap causal minimum-phase spectral equivalent (`0.0%` pre-ringing).
/// `zohHistLR8` holds 4 stereo delay pairs (`8` doubles: `[L_{n-1}, R_{n-1}, ..., L_{n-4}, R_{n-4}]`).
void amr_nos_zoh_compensate_stereo_f64(
    double *left,
    double *right,
    int frameCount,
    int isMinimumPhase,
    double *zohHistLR8
);

/// Vectorized stereo multi-bit Gerzon-Craven psychoacoustic noise-shaping quantizer (`LNS15` / `NS9` / `TPDF`)
/// packing MSB-aligned `targetBits` (`16..24`, or `32`) words into interleaved `S32_LE` (`[L0, R0, L1, R1, ...]`)
/// with unused lower bits strictly zeroed (`<< (32 - targetBits)`).
/// - `shaperOrder`: `0` (`TPDF`), `9` (`NS9`), or `15` (`LNS15`).
/// - `shaperCoeffs16`: 16 `double` feedback weights (`b_1 .. b_15`, padded to 16).
/// - `errStateLR32`: 16 stereo error-history pairs (`32` doubles: `[eL_1, eR_1, ..., eL_16, eR_16]`).
/// - `rngState4`: `4` `uint64_t` Xoroshiro128+ state words (`[s0L, s1L, s0R, s1R]`).
void amr_nos_quantize_stereo_f64(
    const double *left,
    const double *right,
    int frameCount,
    int shaperOrder,
    int targetBits,
    const double *shaperCoeffs16,
    double *errStateLR32,
    uint64_t *rngState4,
    int32_t *interleavedOut
);

#define AMR_NOS_TP_RING_CAP 1024
#define AMR_NOS_TP_BOX_CAP 512

/// Zero-allocation look-ahead post-oversampler True-Peak ISP limiter state for `HQ NOS PCM` (`176.4 .. 768 kHz`).
/// Uses 4-point Catmull-Rom 4x inter-sample peak detection on the already `4x..16x` Sinc-oversampled FP64 waveform
/// (`16x..64x` effective True-Peak precision), an `O(1)` monotonic sliding-window minimum deque, and two cascaded
/// `H`-sample (`L = 2*H`, `~0.67 ms`) moving-average filters (`C^1` Bartlett S-curve attack) for 0.00% overshoot.
typedef struct {
    int sampleRateHz;
    int lookaheadFrames;
    int halfLookahead;
    double ceiling;
    double releaseCoeff;

    double hL0, hL1, hL2;
    double hR0, hR1, hR2;
    double holdPeak1, holdPeak2, holdPeak3;

    int delayWriteIdx;
    double delayL[AMR_NOS_TP_RING_CAP];
    double delayR[AMR_NOS_TP_RING_CAP];

    int64_t stepCounter;
    int dequeHead;
    int dequeCount;
    int64_t dequeStep[AMR_NOS_TP_RING_CAP];
    double dequeGain[AMR_NOS_TP_RING_CAP];

    double releaseEnv;
    int unityRunCount;
    int boxIdx;
    double box1Sum;
    double box2Sum;
    double box1Buf[AMR_NOS_TP_BOX_CAP];
    double box2Buf[AMR_NOS_TP_BOX_CAP];
} AMRNOSTruePeakLimiterStateC;

void amr_nos_tp_limiter_init(AMRNOSTruePeakLimiterStateC *state, int sampleRateHz, double ceiling);
void amr_nos_tp_limiter_reset(AMRNOSTruePeakLimiterStateC *state);

/// Processes `frameCount` post-oversampled FP64 stereo samples in-place, returning `1` if any True-Peak ISP
/// exceeded `state->ceiling` during this block (`0` when 100% bit-linear unity pass-through).
int amr_nos_true_peak_limit_stereo_f64(
    double *left,
    double *right,
    int frameCount,
    AMRNOSTruePeakLimiterStateC *state
);

/// Clickless live-bypassable variant: when `enabled == 0`, keeps clocking audio through the `L`-sample look-ahead
/// delay ring while smoothly releasing any active gain reduction to `1.0` (`0` phase jump and `0` clicks on live toggle).
int amr_nos_true_peak_limit_stereo_f64_ex(
    double *left,
    double *right,
    int frameCount,
    int enabled,
    AMRNOSTruePeakLimiterStateC *state
);

/// Vectorized stereo Uniformly Partitioned FFT Overlap-Save (`UPOLS`) frequency-domain partition accumulator
/// for packed `vDSP_fft_zripD` split-complex spectra (`halfN` bins, where bin 0 packs DC in `realp[0]` and Nyquist in `imagp[0]`).
/// Sharing `hReal` / `hImag` across Left and Right halves filter-table memory bandwidth in L2 cache.
void amr_upols_accum_partitions_stereo_f64(
    const double *fdlRealL,
    const double *fdlImagL,
    const double *fdlRealR,
    const double *fdlImagR,
    const double *phaseHReal,
    const double *phaseHImag,
    double *outRealL,
    double *outImagL,
    double *outRealR,
    double *outImagR,
    int halfN,
    int totalPartitions,
    int startPartition,
    int endPartition,
    int fdlHead
);

/// Vectorized C SIMD symmetric Half-Band 2x stereo interpolator (handles both 127-tap `halfPairs = 32`
/// and 31-tap `halfPairs = 8` stages with exact causal half-sample phase ordering).
int amr_halfband_sym_interp2x_stereo_f64(
    const double *inL,
    const double *inR,
    int inFrames,
    const double *weights,
    int halfPairs,
    double *histL,
    double *histR,
    int *ioHistPos,
    double *outL,
    double *outR
);

/// Vectorized C SIMD 128-tap (64 taps/phase) Minimum-Phase 2x polyphase Stage 2A stereo interpolator (`0.0%` pre-ringing).
int amr_minphase_stage2a_interp2x_stereo_f64(
    const double *inL,
    const double *inR,
    int inFrames,
    const double *bank2x64,
    double *histL,
    double *histR,
    int *ioHistPos,
    double *outL,
    double *outR
);

/// Strided stereo polyphase scatter (`outL[dstStart + r * stride] = validL[r]`) without deprecated legacy CBLAS symbols.
void amr_upols_scatter_phase_stereo_f64(
    const double *validL,
    const double *validR,
    double *outL,
    double *outR,
    int dstStart,
    int stride,
    int count
);

/// Vectorized predictive lookahead envelope (`max|u[i]|`) and slew-rate (`max|u[i] - u[i-1]|`) scanner for DSD512 Dynamic 7EC.
void amr_sdm7_scan_ec_window_f64(
    const double *samples,
    int count,
    double prevSample,
    double *outPeakAbs,
    double *outMaxSlew
);

/// Hardware popcount 1-bit MSB-first DSD transition density scanner (`transitions / (byteCount * 8)` in `[0.0, 1.0]`).
double amr_sdm7_bitstream_transition_density_u8(
    const uint8_t *dsdBytes,
    int byteCount,
    uint8_t prevLSB
);

typedef struct {
    double sigma;
    double outOfBandGain;
    double ff0, ff1, ff2, ff3, ff4, ff5, ff6;
    double o0_0, o0_1, o0_2, o0_3, o0_4, o0_5, o0_6;
    double o1_0, o1_1, o1_2, o1_3, o1_4, o1_5, o1_6;
    double isiLambda;
} AMRSDM7EC512KnotC;

typedef struct {
    int sampleRateHz;
    double b0;
    double a1, a2, a3;
    double g1, g2, g3;
    double c1, c2, c3;
    double softClipThreshold;
    AMRSDM7EC512KnotC knots[4];
} AMRSDM7EC512TrajectoryC;

typedef struct {
    double polePosition;
    double currentSigma;
    double slowEnvelope;
    double transitionDensityEMA;
    double prevInputSample;
    double currentOBG;
    double minObservedOBG;
    double maxObservedOBG;
    int32_t stressHoldSamples;
    uint8_t prevOutputLSB;
    uint8_t needsInitialEnvelopeSeed;
} AMRSDM7EC512StateC;

/// Compiled `-O3` Two-Gear Predictive Dynamic Pole-Trajectory & 1-Bit Entropy Controller (`Dynamic 7EC`) for DSD512.
/// Preserves exact unit-circle Chebyshev NTF zeros (`g_k * c_k == const`) via Covariant State-Balanced Similarity
/// Gauge Rescaling (`s_m *= (sigma_new / sigma_old)^m`) and dispatches directly to hardware Radix-4 SIMD kernels (`width in {1, 2, 4, 8}`).
int amr_sdm7_dynamic_ec512_dispatch(
    const double *inputSamples,
    int sampleCount,
    int byteCount,
    double tailNextSample,
    uint8_t *dsdOutputBytes,
    int width,
    int L,
    int isiOn,
    double ditherAmp,
    const AMRSDM7EC512TrajectoryC *traj,
    AMRSDM7EC512StateC *ioECState,
    AMRSDM7SlotC *slots,
    int *ioCurCount,
    double *ioPeakAmp,
    uint64_t *ioRng0,
    uint64_t *ioRng1
);

#ifdef __cplusplus
}
#endif

#endif /* AMR_SDM7_NEON_H */
