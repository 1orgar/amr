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

/// Returns active compiled C Radix-4 SIMD ISA:
/// `1` = ARM64 NEON, `2` = x86_64 SSE4.2, `3` = x86_64 AVX2+FMA, `0` = portable Swift fallback.
int amr_sdm7_active_simd_isa(void);

/// Test hook on x86_64 (`0` = auto CPUID/XGETBV, `2` = clamp to SSE4.2, `3` = AVX2+FMA if supported).
void amr_sdm7_x86_force_isa_for_testing(int level);

#ifdef __cplusplus
}
#endif

#endif /* AMR_SDM7_NEON_H */
