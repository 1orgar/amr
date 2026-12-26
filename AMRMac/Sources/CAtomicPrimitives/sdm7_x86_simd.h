// x86_64 Intel AVX2+FMA (256-bit __m256d) & SSE4.2 (128-bit __m128d) Radix-4 SDM7 Kernels
// Included from shim.c when defined(__x86_64__).

#ifndef AMR_SDM7_X86_SIMD_H
#define AMR_SDM7_X86_SIMD_H

#include <cpuid.h>
#include <immintrin.h>
#include <stddef.h>
#include <sys/sysctl.h>

// ============================================================================
// Runtime CPUID + XGETBV Feature Detection (Lock-Free Cached)
//   Level 3: Intel AVX2 + FMA3 + OS YMM state (Haswell 2013+ / all Sonoma+ Intel Macs)
//   Level 2: Intel SSE4.2 (Penryn/Nehalem/Westmere/Ivy Bridge / Rosetta 2 128-bit fast path)
//   Level 1: Portable Swift fallback
// ============================================================================

static int g_amr_x86_cached_isa = 0;
static int g_amr_x86_forced_isa = 0;

static inline int amr_x86_is_rosetta_translated(void) {
    int ret = 0;
    size_t size = sizeof(ret);
    if (sysctlbyname("sysctl.proc_translated", &ret, &size, NULL, 0) == 0) {
        return (ret == 1) ? 1 : 0;
    }
    return 0;
}

static inline int amr_x86_detect_hw_isa(void) {
    unsigned int eax = 0, ebx = 0, ecx = 0, edx = 0;
    if (!__get_cpuid(1, &eax, &ebx, &ecx, &edx)) {
        return 1;
    }
    const int has_sse41   = (int)((ecx >> 19) & 1U);
    const int has_sse42   = (int)((ecx >> 20) & 1U);
    const int has_osxsave = (int)((ecx >> 27) & 1U);
    const int has_avx     = (int)((ecx >> 28) & 1U);
    const int has_fma     = (int)((ecx >> 12) & 1U);

    if (has_osxsave && has_avx && has_fma) {
        uint32_t xcr0_lo = 0, xcr0_hi = 0;
        __asm__ volatile ("xgetbv" : "=a"(xcr0_lo), "=d"(xcr0_hi) : "c"(0));
        if ((xcr0_lo & 0x6U) == 0x6U) {
            unsigned int eax7 = 0, ebx7 = 0, ecx7 = 0, edx7 = 0;
            if (__get_cpuid_count(7, 0, &eax7, &ebx7, &ecx7, &edx7)) {
                if ((ebx7 >> 5) & 1U) {
                    return 3; // AVX2 + FMA
                }
            }
        }
    }
    if (has_sse41 && has_sse42) {
        return 2; // SSE4.2
    }
    return 1;
}

static inline int amr_x86_resolve_isa(void) {
    int forced = __atomic_load_n(&g_amr_x86_forced_isa, __ATOMIC_RELAXED);
    if (__builtin_expect(forced != 0, 0)) {
        int hw = amr_x86_detect_hw_isa();
        return (forced <= hw) ? forced : hw;
    }
    int lvl = __atomic_load_n(&g_amr_x86_cached_isa, __ATOMIC_RELAXED);
    if (__builtin_expect(lvl == 0, 0)) {
        int hw = amr_x86_detect_hw_isa();
        // On physical Intel CPUs (proc_translated == 0), native 256-bit AVX2+FMA is fastest;
        // under Rosetta 2 on 128-bit Apple Silicon, 128-bit SSE4.2 maps 1:1 to NEON (3.5x faster than emulated 256-bit AVX2).
        lvl = (hw >= 3 && amr_x86_is_rosetta_translated()) ? 2 : hw;
        __atomic_store_n(&g_amr_x86_cached_isa, lvl, __ATOMIC_RELAXED);
    }
    return lvl;
}

int amr_sdm7_active_simd_isa(void) {
    return amr_x86_resolve_isa();
}

void amr_sdm7_x86_force_isa_for_testing(int level) {
    __atomic_store_n(&g_amr_x86_forced_isa, level, __ATOMIC_RELAXED);
}

// ============================================================================
// AVX2 + FMA3 Helpers (256-bit __m256d = all 4 Trellis paths in ONE register!)
// ============================================================================

#define AMR_AVX2_MLA_PD(ACC, A, B)  _mm256_fmadd_pd((A), (B), (ACC))
#define AMR_AVX2_MLS_PD(ACC, A, B)  _mm256_fnmadd_pd((A), (B), (ACC))
#define AMR_AVX2_MLA_128(ACC, A, B) _mm_fmadd_pd((A), (B), (ACC))
#define AMR_AVX2_MLS_128(ACC, A, B) _mm_fnmadd_pd((A), (B), (ACC))

#define AMR_DOT7_AVX2_256(BASE, S0, S1, S2, S3, S4, S5, S6, W0, W1, W2, W3, W4, W5, W6) \
    _mm256_add_pd( \
        _mm256_add_pd( \
            AMR_AVX2_MLA_PD(AMR_AVX2_MLA_PD(BASE, S0, _mm256_set1_pd(W0)), S1, _mm256_set1_pd(W1)), \
            AMR_AVX2_MLA_PD(_mm256_mul_pd(S2, _mm256_set1_pd(W2)), S3, _mm256_set1_pd(W3)) \
        ), \
        _mm256_add_pd( \
            AMR_AVX2_MLA_PD(_mm256_mul_pd(S4, _mm256_set1_pd(W4)), S5, _mm256_set1_pd(W5)), \
            _mm256_mul_pd(S6, _mm256_set1_pd(W6)) \
        ) \
    )

#define AMR_DOT7_AVX2_128(BASE, S0, S1, S2, S3, S4, S5, S6, W0, W1, W2, W3, W4, W5, W6) \
    _mm_add_pd( \
        _mm_add_pd( \
            AMR_AVX2_MLA_128(AMR_AVX2_MLA_128(BASE, S0, _mm_set1_pd(W0)), S1, _mm_set1_pd(W1)), \
            AMR_AVX2_MLA_128(_mm_mul_pd(S2, _mm_set1_pd(W2)), S3, _mm_set1_pd(W3)) \
        ), \
        _mm_add_pd( \
            AMR_AVX2_MLA_128(_mm_mul_pd(S4, _mm_set1_pd(W4)), S5, _mm_set1_pd(W5)), \
            _mm_mul_pd(S6, _mm_set1_pd(W6)) \
        ) \
    )

static inline __attribute__((target("avx2,fma"), always_inline))
__m256d amr_avx2_abs_pd(__m256d x) {
    return _mm256_andnot_pd(_mm256_set1_pd(-0.0), x);
}

static inline __attribute__((target("avx2,fma"), always_inline))
__m128d amr_avx2_abs_pd128(__m128d x) {
    return _mm_andnot_pd(_mm_set1_pd(-0.0), x);
}

static inline __attribute__((target("avx2,fma"), always_inline))
double amr_avx2_hmax_pd(__m256d x) {
    __m128d lo = _mm256_castpd256_pd128(x);
    __m128d hi = _mm256_extractf128_pd(x, 1);
    __m128d m2 = _mm_max_pd(lo, hi);
    return _mm_cvtsd_f64(_mm_max_sd(m2, _mm_unpackhi_pd(m2, m2)));
}

static inline __attribute__((target("avx2,fma"), always_inline))
double amr_avx2_hmin_pd(__m256d x) {
    __m128d lo = _mm256_castpd256_pd128(x);
    __m128d hi = _mm256_extractf128_pd(x, 1);
    __m128d m2 = _mm_min_pd(lo, hi);
    return _mm_cvtsd_f64(_mm_min_sd(m2, _mm_unpackhi_pd(m2, m2)));
}

static inline __attribute__((target("avx2,fma"), always_inline))
__m256d amr_avx2_bcast_min_pd(__m256d x) {
    __m256d s1 = _mm256_permute_pd(x, 0x5);
    __m256d m1 = _mm256_min_pd(x, s1);
    __m256d s2 = _mm256_permute4x64_pd(m1, 0x4E);
    return _mm256_min_pd(m1, s2);
}

static inline __attribute__((target("avx2,fma"), always_inline))
__m256d amr_avx2_ex2_v4(__m256d x, __m256d vThr) {
    const __m256d vZ = _mm256_setzero_pd();
    __m256d e = _mm256_max_pd(vZ, _mm256_sub_pd(amr_avx2_abs_pd(x), vThr));
    return _mm256_mul_pd(e, e);
}

static inline __attribute__((target("avx2,fma"), always_inline))
__m128d amr_avx2_ex2_v2(__m128d x, __m128d vThr) {
    const __m128d vZ = _mm_setzero_pd();
    __m128d e = _mm_max_pd(vZ, _mm_sub_pd(amr_avx2_abs_pd128(x), vThr));
    return _mm_mul_pd(e, e);
}

static inline __attribute__((target("avx2,fma"), always_inline))
__m256d amr_avx2_soft_ceiling_v4(__m256d x) {
    __m256d ax = amr_avx2_abs_pd(x);
    if (__builtin_expect(amr_avx2_hmax_pd(ax) <= 1.20, 1)) return x;
    const __m256d c120 = _mm256_set1_pd(1.20);
    const __m256d c016 = _mm256_set1_pd(0.16);
    const __m256d vZ   = _mm256_setzero_pd();
    __m256d ov  = _mm256_max_pd(vZ, _mm256_sub_pd(ax, c120));
    __m256d sat = _mm256_add_pd(c120, _mm256_div_pd(_mm256_mul_pd(c016, ov), _mm256_add_pd(c016, ov)));
    __m256d neg = _mm256_sub_pd(vZ, sat);
    return _mm256_blendv_pd(sat, neg, _mm256_cmp_pd(x, vZ, _CMP_LT_OQ));
}

static inline __attribute__((target("avx2,fma"), always_inline))
__m128d amr_avx2_soft_ceiling_v2(__m128d x) {
    __m128d ax = amr_avx2_abs_pd128(x);
    double mx = _mm_cvtsd_f64(_mm_max_sd(ax, _mm_unpackhi_pd(ax, ax)));
    if (__builtin_expect(mx <= 1.20, 1)) return x;
    const __m128d c120 = _mm_set1_pd(1.20);
    const __m128d c016 = _mm_set1_pd(0.16);
    const __m128d vZ   = _mm_setzero_pd();
    __m128d ov  = _mm_max_pd(vZ, _mm_sub_pd(ax, c120));
    __m128d sat = _mm_add_pd(c120, _mm_div_pd(_mm_mul_pd(c016, ov), _mm_add_pd(c016, ov)));
    __m128d neg = _mm_sub_pd(vZ, sat);
    return _mm_blendv_pd(sat, neg, _mm_cmplt_pd(x, vZ));
}

static inline __attribute__((target("avx2,fma"), always_inline))
__m256d amr_avx2_sort4_pd(__m256d x) {
    __m256d p1  = _mm256_permute_pd(x, 0x5);
    __m256d s1  = _mm256_blend_pd(_mm256_min_pd(x, p1), _mm256_max_pd(x, p1), 0xA);
    __m256d p2  = _mm256_permute4x64_pd(s1, 0x1B);
    __m256d s2  = _mm256_blend_pd(_mm256_min_pd(s1, p2), _mm256_max_pd(s1, p2), 0xC);
    __m256d p3  = _mm256_permute_pd(s2, 0x5);
    return _mm256_blend_pd(_mm256_min_pd(s2, p3), _mm256_max_pd(s2, p3), 0xA);
}

#define AMR_AVX2_PERM4_PD(SRC, IDX32) \
    _mm256_castsi256_pd(_mm256_permutevar8x32_epi32(_mm256_castpd_si256(SRC), (IDX32)))
#define AMR_AVX2_PERM4_I64(SRC, IDX32) \
    _mm256_permutevar8x32_epi32((SRC), (IDX32))

// ============================================================================
// 1A. AVX2 + FMA M=1 Kernel (All 4 two-bit branches {NN, NP, PN, PP} in 1 __m256d)
// ============================================================================
static __attribute__((target("avx2,fma"), noinline))
int amr_sdm7_radix4_m1_avx2(
    const double * __restrict inputSamples,
    int sampleCount,
    int byteCount,
    double tailNextSample,
    uint8_t * __restrict dsdOutputBytes,
    int L,
    int isiOn,
    double ditherAmp,
    const AMRSDM7CoeffsC * __restrict c,
    AMRSDM7SlotC * __restrict slots,
    double * __restrict ioPeakAmp,
    uint64_t * __restrict ioRng0,
    uint64_t * __restrict ioRng1
) {
    const double b0 = c->b0, a1 = c->a1, a2 = c->a2, a3 = c->a3;
    const double g1 = c->g1, g2 = c->g2, g3 = c->g3;
    const double c1 = c->c1, c2 = c->c2, c3 = c->c3;
    const double ff[7] = {c->ff0, c->ff1, c->ff2, c->ff3, c->ff4, c->ff5, c->ff6};
    const double o0[7] = {c->o0_0, c->o0_1, c->o0_2, c->o0_3, c->o0_4, c->o0_5, c->o0_6};
    const double o1[7] = {c->o1_0, c->o1_1, c->o1_2, c->o1_3, c->o1_4, c->o1_5, c->o1_6};

    double hv1[7], q0[7], q1[7], hp0_2[7], hp1_2[7];
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, ff, hv1);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, o0, q0);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, o1, q1);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, q0, hp0_2);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, q1, hp1_2);

    const __m256d vDv1B0 = _mm256_set1_pd(ff[0] * b0);
    const __m256d vDv2Y0 = _mm256_set1_pd(hv1[0] * b0), vDv2Y1 = _mm256_set1_pd(ff[0] * b0);
    const __m256d vDp0Y0 = _mm256_set1_pd(hp0_2[0] * b0), vDp0Y1 = _mm256_set1_pd(q0[0] * b0), vDp0Y2 = _mm256_set1_pd(o0[0] * b0);
    const __m256d vDp1Y0 = _mm256_set1_pd(hp1_2[0] * b0), vDp1Y1 = _mm256_set1_pd(q1[0] * b0), vDp1Y2 = _mm256_set1_pd(o1[0] * b0);
    const __m256d vOne = _mm256_set1_pd(1.0), vNegOne = _mm256_set1_pd(-1.0), vZero = _mm256_setzero_pd();
    const __m256d vC085 = _mm256_set1_pd(0.85), vC025 = _mm256_set1_pd(0.25);
    const __m256d vy0 = _mm256_setr_pd(-1.0, -1.0, +1.0, +1.0);
    const __m256d vy1 = _mm256_setr_pd(-1.0, +1.0, -1.0, +1.0);

    double s0 = slots[0].s0, s1 = slots[0].s1, s2 = slots[0].s2, s3 = slots[0].s3;
    double s4 = slots[0].s4, s5 = slots[0].s5, s6 = slots[0].s6, isi = slots[0].isi;
    uint64_t hst = slots[0].hist;
    double maxPeak = *ioPeakAmp;
    uint64_t rng0 = *ioRng0, rng1 = *ioRng1;

    const int effL = (L < 8) ? 8 : ((L > 28) ? 28 : ((L + 1) & ~1));
    const int shift2 = effL - 2;

    for (int byteIdx = 0; byteIdx < byteCount; byteIdx++) {
        uint8_t packedByte = 0;
        for (int pairPos = 0; pairPos < 4; pairPos++) {
            int sampleIdx = (byteIdx << 3) + (pairPos << 1);
            double u0 = inputSamples[sampleIdx];
            double u1 = inputSamples[sampleIdx + 1];
            double u2 = (sampleIdx + 2 < sampleCount) ? inputSamples[sampleIdx + 2] : tailNextSample;

            uint64_t r0a = rng0 + rng1, x0a = rng1 ^ rng0;
            rng0 = ((rng0 << 24) | (rng0 >> 40)) ^ x0a ^ (x0a << 16); rng1 = (x0a << 37) | (x0a >> 27);
            uint64_t r0b = rng0 + rng1, x0b = rng1 ^ rng0;
            rng0 = ((rng0 << 24) | (rng0 >> 40)) ^ x0b ^ (x0b << 16); rng1 = (x0b << 37) | (x0b >> 27);
            uint64_t r1a = rng0 + rng1, x1a = rng1 ^ rng0;
            rng0 = ((rng0 << 24) | (rng0 >> 40)) ^ x1a ^ (x1a << 16); rng1 = (x1a << 37) | (x1a >> 27);
            uint64_t r1b = rng0 + rng1, x1b = rng1 ^ rng0;
            rng0 = ((rng0 << 24) | (rng0 >> 40)) ^ x1b ^ (x1b << 16); rng1 = (x1b << 37) | (x1b >> 27);
            double d0 = (ditherAmp > 0.0) ? ((((double)(r0a >> 11) * 0x1.0p-53 - 0.5) + ((double)(r0b >> 11) * 0x1.0p-53 - 0.5)) * ditherAmp) : 0.0;
            double d1 = (ditherAmp > 0.0) ? ((((double)(r1a >> 11) * 0x1.0p-53 - 0.5) + ((double)(r1b >> 11) * 0x1.0p-53 - 0.5)) * ditherAmp) : 0.0;

            double pk = fmax(fmax(fmax(fabs(s0), fabs(s1)), fmax(fabs(s2), fabs(s3))), fmax(fmax(fabs(s4), fabs(s5)), fabs(s6)));
            if (__builtin_expect(pk <= 0.90 && ((fabs(u0) <= 0.78 && fabs(u1) <= 0.78) || (pk <= 0.78 && fabs(u0) <= 0.97 && fabs(u1) <= 0.97)), 1)) {
                double t0 = s0 + b0 * u0;
                double t1 = s1 + a1 * s0 - g1 * s2;
                double t2 = s2 + c1 * t1;
                double t3 = s3 + a2 * s2 - g2 * s4;
                double t4 = s4 + c2 * t3;
                double t5 = s5 + a3 * s4 - g3 * s6;
                double t6 = s6 + c3 * t5;

                double r0m = t0 + b0 * u1;
                double r1m = t1 + a1 * t0 - g1 * t2;
                double r2m = t2 + c1 * r1m;
                double r3  = t3 + a2 * t2 - g2 * t4;
                double r4  = t4 + c2 * r3;
                double r5  = t5 + a3 * t4 - g3 * t6;
                double r6  = t6 + c3 * r5;

                double v0  = (u0 + d0) + (ff[0]*s0 + ff[1]*s1) + (ff[2]*s2 + ff[3]*s3) + (ff[4]*s4 + ff[5]*s5 + ff[6]*s6);
                double v1m = (u1 + d1) + (ff[0]*t0 + ff[1]*t1) + (ff[2]*t2 + ff[3]*t3) + (ff[4]*t4 + ff[5]*t5 + ff[6]*t6);
                double v2m = u2 + (ff[0]*r0m + ff[1]*r1m) + (ff[2]*r2m + ff[3]*r3) + (ff[4]*r4 + ff[5]*r5 + ff[6]*r6);
                double p0m = o0[0]*b0*u2 + (q0[0]*r0m + q0[1]*r1m) + (q0[2]*r2m + q0[3]*r3) + (q0[4]*r4 + q0[5]*r5 + q0[6]*r6);
                double p1m = o1[0]*b0*u2 + (q1[0]*r0m + q1[1]*r1m) + (q1[2]*r2m + q1[3]*r3) + (q1[4]*r4 + q1[5]*r5 + q1[6]*r6);

                double g0N = 0.92 * (v0 + 1.0) * (v0 + 1.0);
                double g0P = 0.92 * (v0 - 1.0) * (v0 - 1.0);
                if (__builtin_expect(isiOn && (fabs(v0) < 1.0e-4 || fabs(v1m) < 1.0e-4), 0)) {
                    double maxHi = fmax(fmax(fabs(s3), fabs(s4)), fmax(fabs(s5), fabs(s6)));
                    uint64_t bp1 = hst & 1ULL, bp2 = (hst >> 1) & 1ULL;
                    g0N += amr_sdm7_isi_micro_penalty(v0, maxHi, bp1, bp2, 0ULL, isi, c->isiLambda);
                    g0P += amr_sdm7_isi_micro_penalty(v0, maxHi, bp1, bp2, 1ULL, isi, c->isiLambda);
                }

                __m256d g0v = _mm256_setr_pd(g0N, g0N, g0P, g0P);
                __m256d e1  = _mm256_sub_pd(AMR_AVX2_MLS_PD(_mm256_set1_pd(v1m), vy0, vDv1B0), vy1);
                __m256d g   = AMR_AVX2_MLA_PD(g0v, e1, e1);

                __m256d v2  = AMR_AVX2_MLS_PD(AMR_AVX2_MLS_PD(_mm256_set1_pd(v2m), vy0, vDv2Y0), vy1, vDv2Y1);
                __m256d y2  = _mm256_blendv_pd(vNegOne, vOne, _mm256_cmp_pd(v2, vZero, _CMP_GE_OQ));
                __m256d e2  = _mm256_sub_pd(v2, y2);
                __m256d p0  = AMR_AVX2_MLS_PD(AMR_AVX2_MLS_PD(AMR_AVX2_MLS_PD(_mm256_set1_pd(p0m), vy0, vDp0Y0), vy1, vDp0Y1), y2, vDp0Y2);
                __m256d p1  = AMR_AVX2_MLS_PD(AMR_AVX2_MLS_PD(AMR_AVX2_MLS_PD(_mm256_set1_pd(p1m), vy0, vDp1Y0), vy1, vDp1Y1), y2, vDp1Y2);
                __m256d f   = AMR_AVX2_MLA_PD(AMR_AVX2_MLA_PD(g, _mm256_mul_pd(e2, e2), vC085),
                                              AMR_AVX2_MLA_PD(_mm256_mul_pd(p1, p1), p0, p0), vC025);

                double fArr[4];
                _mm256_storeu_pd(fArr, f);
                double mA = fArr[0] <= fArr[1] ? fArr[0] : fArr[1]; int iA = fArr[0] <= fArr[1] ? 0 : 1;
                double mB = fArr[2] <= fArr[3] ? fArr[2] : fArr[3]; int iB = fArr[2] <= fArr[3] ? 2 : 3;
                int br2 = (mA <= mB) ? iA : iB;
                uint64_t b0Bit = (uint64_t)(br2 >> 1), b1Bit = (uint64_t)(br2 & 1);
                double y0f = b0Bit ? 1.0 : -1.0, y1f = b1Bit ? 1.0 : -1.0;

                s0 = r0m - b0 * (y0f + y1f);
                s1 = r1m - (a1 * b0) * y0f;
                s2 = r2m - (c1 * a1 * b0) * y0f;
                s3 = r3; s4 = r4; s5 = r5; s6 = r6;
                uint64_t pb = hst & 1ULL;
                isi = 0.90 * isi + ((pb != b0Bit) ? 0.10 : 0.0);
                isi = 0.90 * isi + ((b0Bit != b1Bit) ? 0.10 : 0.0);
                uint64_t comm2 = (hst >> shift2) & 3ULL;
                hst = (hst << 2) | (uint64_t)br2;
                packedByte = (uint8_t)((packedByte << 2) | (uint8_t)comm2);
            } else {
                for (int sub = 0; sub < 2; sub++) {
                    double uu0 = (sub == 0) ? u0 : u1;
                    double uu1 = (sub == 0) ? u1 : u2;
                    double dd  = (sub == 0) ? d0 : d1;
                    double sN[7], sP[7], gN, fN, gP, fP;
                    amr_sdm7_eval_overload_lane(s0, s1, s2, s3, s4, s5, s6, isi, hst, 0.0, dd, uu0, uu1, isiOn, c, sN, &gN, &fN, sP, &gP, &fP);
                    uint64_t bit = (fP <= fN) ? 1ULL : 0ULL;
                    const double *ws = bit ? sP : sN;
                    s0 = ws[0]; s1 = ws[1]; s2 = ws[2]; s3 = ws[3]; s4 = ws[4]; s5 = ws[5]; s6 = ws[6];
                    isi = 0.90 * isi + (((hst & 1ULL) != bit) ? 0.10 : 0.0);
                    hst = (hst << 1) | bit;
                    uint64_t commBit = (hst >> effL) & 1ULL;
                    packedByte = (uint8_t)((packedByte << 1) | (uint8_t)commBit);
                }
            }
        }
        dsdOutputBytes[byteIdx] = packedByte;
        double pAmp = fmax(fmax(fmax(fabs(s0), fabs(s1)), fmax(fabs(s2), fabs(s3))), fmax(fmax(fabs(s4), fabs(s5)), fabs(s6)));
        if (pAmp > maxPeak) maxPeak = pAmp;
    }

    slots[0].s0 = s0; slots[0].s1 = s1; slots[0].s2 = s2; slots[0].s3 = s3;
    slots[0].s4 = s4; slots[0].s5 = s5; slots[0].s6 = s6; slots[0].isi = isi;
    slots[0].cost = 0.0; slots[0].hist = hst;
    *ioPeakAmp = maxPeak;
    *ioRng0 = rng0; *ioRng1 = rng1;
    return 1;
}

// ============================================================================
// 2A. AVX2 + FMA M=2 Kernel (8 two-bit branches/pair in VEX+FMA3 128-bit XMM)
// ============================================================================
static __attribute__((target("avx2,fma"), noinline))
int amr_sdm7_radix4_m2_avx2(
    const double * __restrict inputSamples,
    int sampleCount,
    int byteCount,
    double tailNextSample,
    uint8_t * __restrict dsdOutputBytes,
    int L,
    int isiOn,
    double ditherAmp,
    const AMRSDM7CoeffsC * __restrict c,
    AMRSDM7SlotC * __restrict slots,
    int * __restrict ioCurCount,
    double * __restrict ioPeakAmp,
    uint64_t * __restrict ioRng0,
    uint64_t * __restrict ioRng1
) {
    const double b0 = c->b0, a1 = c->a1, a2 = c->a2, a3 = c->a3;
    const double g1 = c->g1, g2 = c->g2, g3 = c->g3;
    const double c1 = c->c1, c2 = c->c2, c3 = c->c3;
    const double ff[7] = {c->ff0, c->ff1, c->ff2, c->ff3, c->ff4, c->ff5, c->ff6};
    const double o0[7] = {c->o0_0, c->o0_1, c->o0_2, c->o0_3, c->o0_4, c->o0_5, c->o0_6};
    const double o1[7] = {c->o1_0, c->o1_1, c->o1_2, c->o1_3, c->o1_4, c->o1_5, c->o1_6};

    double hv1[7], q0[7], q1[7], hp0_2[7], hp1_2[7];
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, ff, hv1);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, o0, q0);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, o1, q1);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, q0, hp0_2);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, q1, hp1_2);

    const double dv1_b0 = ff[0] * b0;
    const double dv2_y0 = hv1[0] * b0, dv2_y1 = ff[0] * b0;
    const double dp0_y0 = hp0_2[0] * b0, dp0_y1 = q0[0] * b0, dp0_y2 = o0[0] * b0;
    const double dp1_y0 = hp1_2[0] * b0, dp1_y1 = q1[0] * b0, dp1_y2 = o1[0] * b0;

    __m128d s0  = _mm_setr_pd(slots[0].s0, slots[1].s0), s1 = _mm_setr_pd(slots[0].s1, slots[1].s1);
    __m128d s2  = _mm_setr_pd(slots[0].s2, slots[1].s2), s3 = _mm_setr_pd(slots[0].s3, slots[1].s3);
    __m128d s4  = _mm_setr_pd(slots[0].s4, slots[1].s4), s5 = _mm_setr_pd(slots[0].s5, slots[1].s5);
    __m128d s6  = _mm_setr_pd(slots[0].s6, slots[1].s6), isi = _mm_setr_pd(slots[0].isi, slots[1].isi);
    __m128d cst = _mm_setr_pd(slots[0].cost, slots[1].cost);
    __m128i hst = _mm_set_epi64x((int64_t)slots[1].hist, (int64_t)slots[0].hist);
    __m128i act = _mm_set_epi64x((*ioCurCount >= 2) ? -1LL : 0LL, -1LL);

    double maxPeak = *ioPeakAmp;
    uint64_t rng0 = *ioRng0, rng1 = *ioRng1;

    const int effL = (L < 8) ? 8 : ((L > 28) ? 28 : ((L + 1) & ~1));
    const int shift2 = effL - 2;
    const __m128i tbMask2 = _mm_set1_epi64x((int64_t)(3ULL << shift2));
    const __m128i vShift2 = _mm_cvtsi32_si128(shift2);
    const double disc1 = 0.92, disc2 = 0.92 * 0.92;
    const __m128d vDisc1 = _mm_set1_pd(disc1), vDisc2 = _mm_set1_pd(disc2);
    const __m128d vOne = _mm_set1_pd(1.0), vNegOne = _mm_set1_pd(-1.0), vZero = _mm_setzero_pd();
    const __m128d vInfKey = _mm_set1_pd(1.0e300);
    const __m128i vClear3 = _mm_set1_epi64x((int64_t)(~7ULL));
    const __m128i idNN = _mm_set_epi64x(4LL, 0LL), idNP = _mm_set_epi64x(5LL, 1LL);
    const __m128i idPN = _mm_set_epi64x(6LL, 2LL), idPP = _mm_set_epi64x(7LL, 3LL);
    const __m128i byteBase = _mm_setr_epi8(0,1,2,3,4,5,6,7, 0,1,2,3,4,5,6,7);
    const __m128i bcastLo8 = _mm_setr_epi8(0,0,0,0,0,0,0,0, 8,8,8,8,8,8,8,8);

    for (int byteIdx = 0; byteIdx < byteCount; byteIdx++) {
        uint8_t packedByte = 0;
        for (int pairPos = 0; pairPos < 4; pairPos++) {
            int sampleIdx = (byteIdx << 3) + (pairPos << 1);
            double u0 = inputSamples[sampleIdx];
            double u1 = inputSamples[sampleIdx + 1];
            double u2 = (sampleIdx + 2 < sampleCount) ? inputSamples[sampleIdx + 2] : tailNextSample;

            uint64_t r0a = rng0 + rng1, x0a = rng1 ^ rng0;
            rng0 = ((rng0 << 24) | (rng0 >> 40)) ^ x0a ^ (x0a << 16); rng1 = (x0a << 37) | (x0a >> 27);
            uint64_t r0b = rng0 + rng1, x0b = rng1 ^ rng0;
            rng0 = ((rng0 << 24) | (rng0 >> 40)) ^ x0b ^ (x0b << 16); rng1 = (x0b << 37) | (x0b >> 27);
            uint64_t r1a = rng0 + rng1, x1a = rng1 ^ rng0;
            rng0 = ((rng0 << 24) | (rng0 >> 40)) ^ x1a ^ (x1a << 16); rng1 = (x1a << 37) | (x1a >> 27);
            uint64_t r1b = rng0 + rng1, x1b = rng1 ^ rng0;
            rng0 = ((rng0 << 24) | (rng0 >> 40)) ^ x1b ^ (x1b << 16); rng1 = (x1b << 37) | (x1b >> 27);
            double d0 = (ditherAmp > 0.0) ? ((((double)(r0a >> 11) * 0x1.0p-53 - 0.5) + ((double)(r0b >> 11) * 0x1.0p-53 - 0.5)) * ditherAmp) : 0.0;
            double d1 = (ditherAmp > 0.0) ? ((((double)(r1a >> 11) * 0x1.0p-53 - 0.5) + ((double)(r1b >> 11) * 0x1.0p-53 - 0.5)) * ditherAmp) : 0.0;

            __m128d mhV = _mm_max_pd(_mm_max_pd(amr_avx2_abs_pd128(s3), amr_avx2_abs_pd128(s4)),
                                     _mm_max_pd(amr_avx2_abs_pd128(s5), amr_avx2_abs_pd128(s6)));
            __m128d pk  = _mm_max_pd(_mm_max_pd(_mm_max_pd(amr_avx2_abs_pd128(s0), amr_avx2_abs_pd128(s1)), amr_avx2_abs_pd128(s2)), mhV);
            double maxPk = _mm_cvtsd_f64(_mm_max_sd(pk, _mm_unpackhi_pd(pk, pk)));
            double maxHi = _mm_cvtsd_f64(_mm_max_sd(mhV, _mm_unpackhi_pd(mhV, mhV)));

            if (__builtin_expect(maxPk <= 1.18 && maxHi <= 1.13 && ((fabs(u0) <= 0.88 && fabs(u1) <= 0.88) || (maxPk <= 0.82 && fabs(u0) <= 0.97 && fabs(u1) <= 0.97)), 1)) {
                __m128d t0 = _mm_add_pd(s0, _mm_set1_pd(b0 * u0));
                __m128d t1 = AMR_AVX2_MLS_128(AMR_AVX2_MLA_128(s1, s0, _mm_set1_pd(a1)), s2, _mm_set1_pd(g1));
                __m128d t2 = AMR_AVX2_MLA_128(s2, t1, _mm_set1_pd(c1));
                __m128d t3 = AMR_AVX2_MLS_128(AMR_AVX2_MLA_128(s3, s2, _mm_set1_pd(a2)), s4, _mm_set1_pd(g2));
                __m128d t4 = AMR_AVX2_MLA_128(s4, t3, _mm_set1_pd(c2));
                __m128d t5 = AMR_AVX2_MLS_128(AMR_AVX2_MLA_128(s5, s4, _mm_set1_pd(a3)), s6, _mm_set1_pd(g3));
                __m128d t6 = AMR_AVX2_MLA_128(s6, t5, _mm_set1_pd(c3));

                __m128d r0m = _mm_add_pd(t0, _mm_set1_pd(b0 * u1));
                __m128d r1m = AMR_AVX2_MLS_128(AMR_AVX2_MLA_128(t1, t0, _mm_set1_pd(a1)), t2, _mm_set1_pd(g1));
                __m128d r2m = AMR_AVX2_MLA_128(t2, r1m, _mm_set1_pd(c1));
                __m128d r3  = AMR_AVX2_MLS_128(AMR_AVX2_MLA_128(t3, t2, _mm_set1_pd(a2)), t4, _mm_set1_pd(g2));
                __m128d r4  = AMR_AVX2_MLA_128(t4, r3, _mm_set1_pd(c2));
                __m128d r5  = AMR_AVX2_MLS_128(AMR_AVX2_MLA_128(t5, t4, _mm_set1_pd(a3)), t6, _mm_set1_pd(g3));
                __m128d r6  = AMR_AVX2_MLA_128(t6, r5, _mm_set1_pd(c3));

                __m128d v0  = AMR_DOT7_AVX2_128(_mm_set1_pd(u0 + d0), s0, s1, s2, s3, s4, s5, s6, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                __m128d v1M = AMR_DOT7_AVX2_128(_mm_set1_pd(u1 + d1), t0, t1, t2, t3, t4, t5, t6, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                __m128d v2M = AMR_DOT7_AVX2_128(_mm_set1_pd(u2),      r0m, r1m, r2m, r3, r4, r5, r6, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                __m128d p0M = AMR_DOT7_AVX2_128(_mm_set1_pd(o0[0]*b0*u2), r0m, r1m, r2m, r3, r4, r5, r6, q0[0], q0[1], q0[2], q0[3], q0[4], q0[5], q0[6]);
                __m128d p1M = AMR_DOT7_AVX2_128(_mm_set1_pd(o1[0]*b0*u2), r0m, r1m, r2m, r3, r4, r5, r6, q1[0], q1[1], q1[2], q1[3], q1[4], q1[5], q1[6]);

                __m128d dc2 = _mm_mul_pd(cst, vDisc2);
                __m128d e0N = _mm_add_pd(v0, vOne), e0P = _mm_sub_pd(v0, vOne);
                __m128d g0N = AMR_AVX2_MLA_128(dc2, _mm_mul_pd(e0N, e0N), vDisc1);
                __m128d g0P = AMR_AVX2_MLA_128(dc2, _mm_mul_pd(e0P, e0P), vDisc1);

                __m128d v1_N = _mm_add_pd(v1M, _mm_set1_pd(dv1_b0));
                __m128d v1_P = _mm_sub_pd(v1M, _mm_set1_pd(dv1_b0));
                __m128d e1_NN = _mm_add_pd(v1_N, vOne), e1_NP = _mm_sub_pd(v1_N, vOne);
                __m128d e1_PN = _mm_add_pd(v1_P, vOne), e1_PP = _mm_sub_pd(v1_P, vOne);
                __m128d gNN = AMR_AVX2_MLA_128(g0N, e1_NN, e1_NN), gNP = AMR_AVX2_MLA_128(g0N, e1_NP, e1_NP);
                __m128d gPN = AMR_AVX2_MLA_128(g0P, e1_PN, e1_PN), gPP = AMR_AVX2_MLA_128(g0P, e1_PP, e1_PP);

                int hasMicroIsi = 0;
                if (__builtin_expect(maxPk > 0.83, 0)) {
                    hasMicroIsi = 1;
                    __m128d vThr = _mm_set1_pd(c->softClipThreshold);
                    __m128d v24  = _mm_set1_pd(24.0);
                    __m128d shT = _mm_add_pd(_mm_add_pd(amr_avx2_ex2_v2(t1, vThr), amr_avx2_ex2_v2(t2, vThr)),
                                             _mm_add_pd(_mm_add_pd(amr_avx2_ex2_v2(t3, vThr), amr_avx2_ex2_v2(t4, vThr)),
                                                        _mm_add_pd(amr_avx2_ex2_v2(t5, vThr), amr_avx2_ex2_v2(t6, vThr))));
                    __m128d shR = _mm_add_pd(_mm_add_pd(amr_avx2_ex2_v2(r3, vThr), amr_avx2_ex2_v2(r4, vThr)),
                                             _mm_add_pd(amr_avx2_ex2_v2(r5, vThr), amr_avx2_ex2_v2(r6, vThr)));
                    __m128d baseB = AMR_AVX2_MLA_128(shR, shT, vDisc1);
                    __m128d b0N = _mm_add_pd(AMR_AVX2_MLA_128(baseB, amr_avx2_ex2_v2(_mm_add_pd(t0, _mm_set1_pd(b0)), vThr), vDisc1),
                                             _mm_add_pd(amr_avx2_ex2_v2(_mm_add_pd(r1m, _mm_set1_pd(a1*b0)), vThr),
                                                        amr_avx2_ex2_v2(_mm_add_pd(r2m, _mm_set1_pd(c1*a1*b0)), vThr)));
                    __m128d b0P = _mm_add_pd(AMR_AVX2_MLA_128(baseB, amr_avx2_ex2_v2(_mm_sub_pd(t0, _mm_set1_pd(b0)), vThr), vDisc1),
                                             _mm_add_pd(amr_avx2_ex2_v2(_mm_sub_pd(r1m, _mm_set1_pd(a1*b0)), vThr),
                                                        amr_avx2_ex2_v2(_mm_sub_pd(r2m, _mm_set1_pd(c1*a1*b0)), vThr)));
                    __m128d exR0m = amr_avx2_ex2_v2(r0m, vThr);
                    gNN = AMR_AVX2_MLA_128(gNN, _mm_add_pd(b0N, amr_avx2_ex2_v2(_mm_add_pd(r0m, _mm_set1_pd(2.0*b0)), vThr)), v24);
                    gNP = AMR_AVX2_MLA_128(gNP, _mm_add_pd(b0N, exR0m), v24);
                    gPN = AMR_AVX2_MLA_128(gPN, _mm_add_pd(b0P, exR0m), v24);
                    gPP = AMR_AVX2_MLA_128(gPP, _mm_add_pd(b0P, amr_avx2_ex2_v2(_mm_sub_pd(r0m, _mm_set1_pd(2.0*b0)), vThr)), v24);
                }

                __m128d absV0 = amr_avx2_abs_pd128(v0);
                __m128d absV1 = _mm_min_pd(amr_avx2_abs_pd128(v1_N), amr_avx2_abs_pd128(v1_P));
                double minAv0 = _mm_cvtsd_f64(_mm_min_sd(absV0, _mm_unpackhi_pd(absV0, absV0)));
                double minAv1 = _mm_cvtsd_f64(_mm_min_sd(absV1, _mm_unpackhi_pd(absV1, absV1)));
                if (__builtin_expect(isiOn && (minAv0 < 1.0e-4 || minAv1 < 1.0e-4), 0)) {
                    hasMicroIsi = 1;
                    double mhA[2], vv0A[2], vv1NA[2], vv1PA[2], iA[2];
                    uint64_t hA[2];
                    _mm_storeu_pd(mhA, mhV); _mm_storeu_pd(vv0A, v0);
                    _mm_storeu_pd(vv1NA, v1_N); _mm_storeu_pd(vv1PA, v1_P);
                    _mm_storeu_pd(iA, isi); _mm_storeu_si128((__m128i *)hA, hst);
                    double dNN[2] = {0,0}, dNP[2] = {0,0}, dPN[2] = {0,0}, dPP[2] = {0,0};
                    for (int k = 0; k < 2; k++) {
                        uint64_t bp1 = hA[k] & 1ULL, bp2 = (hA[k] >> 1) & 1ULL;
                        double p0N = disc1 * amr_sdm7_isi_micro_penalty(vv0A[k], mhA[k], bp1, bp2, 0ULL, iA[k], c->isiLambda);
                        double p0P = disc1 * amr_sdm7_isi_micro_penalty(vv0A[k], mhA[k], bp1, bp2, 1ULL, iA[k], c->isiLambda);
                        double iAfterN = 0.90 * iA[k] + ((bp1 != 0ULL) ? 0.10 : 0.0);
                        double iAfterP = 0.90 * iA[k] + ((bp1 != 1ULL) ? 0.10 : 0.0);
                        dNN[k] = p0N + amr_sdm7_isi_micro_penalty(vv1NA[k], mhA[k], 0ULL, bp1, 0ULL, iAfterN, c->isiLambda);
                        dNP[k] = p0N + amr_sdm7_isi_micro_penalty(vv1NA[k], mhA[k], 0ULL, bp1, 1ULL, iAfterN, c->isiLambda);
                        dPN[k] = p0P + amr_sdm7_isi_micro_penalty(vv1PA[k], mhA[k], 1ULL, bp1, 0ULL, iAfterP, c->isiLambda);
                        dPP[k] = p0P + amr_sdm7_isi_micro_penalty(vv1PA[k], mhA[k], 1ULL, bp1, 1ULL, iAfterP, c->isiLambda);
                    }
                    gNN = _mm_add_pd(gNN, _mm_loadu_pd(dNN)); gNP = _mm_add_pd(gNP, _mm_loadu_pd(dNP));
                    gPN = _mm_add_pd(gPN, _mm_loadu_pd(dPN)); gPP = _mm_add_pd(gPP, _mm_loadu_pd(dPP));
                }

                const __m128d actD = _mm_castsi128_pd(act);
                #define AMR_LOOK3_M2_AVX2(SY0, SY1, G2, KOUT, ID2) { \
                    __m128d v2 = _mm_add_pd(v2M, _mm_set1_pd(-(SY0)*dv2_y0 - (SY1)*dv2_y1)); \
                    __m128d y2 = _mm_blendv_pd(vNegOne, vOne, _mm_cmpge_pd(v2, vZero)); \
                    __m128d e2 = _mm_sub_pd(v2, y2); \
                    __m128d p0 = AMR_AVX2_MLS_128(_mm_add_pd(p0M, _mm_set1_pd(-(SY0)*dp0_y0 - (SY1)*dp0_y1)), y2, _mm_set1_pd(dp0_y2)); \
                    __m128d p1 = AMR_AVX2_MLS_128(_mm_add_pd(p1M, _mm_set1_pd(-(SY0)*dp1_y0 - (SY1)*dp1_y1)), y2, _mm_set1_pd(dp1_y2)); \
                    __m128d f  = AMR_AVX2_MLA_128(AMR_AVX2_MLA_128(G2, _mm_mul_pd(e2, e2), _mm_set1_pd(0.85)), \
                                                  AMR_AVX2_MLA_128(_mm_mul_pd(p1, p1), p0, p0), _mm_set1_pd(0.25)); \
                    __m128i tagged = _mm_or_si128(_mm_and_si128(_mm_castpd_si128(_mm_add_pd(f, vOne)), vClear3), ID2); \
                    KOUT = _mm_blendv_pd(vInfKey, _mm_castsi128_pd(tagged), actD); \
                }
                __m128d kNN, kNP, kPN, kPP;
                AMR_LOOK3_M2_AVX2(-1.0, -1.0, gNN, kNN, idNN)
                AMR_LOOK3_M2_AVX2(-1.0, +1.0, gNP, kNP, idNP)
                AMR_LOOK3_M2_AVX2(+1.0, -1.0, gPN, kPN, idPN)
                AMR_LOOK3_M2_AVX2(+1.0, +1.0, gPP, kPP, idPP)
                #undef AMR_LOOK3_M2_AVX2

                __m128d aLo = _mm_min_pd(kNN, kNP), aHi = _mm_max_pd(kNN, kNP);
                __m128d bLo = _mm_min_pd(kPN, kPP), bHi = _mm_max_pd(kPN, kPP);
                __m128d pBest = _mm_min_pd(aLo, bLo);
                __m128d pSec  = _mm_min_pd(_mm_max_pd(aLo, bLo), _mm_min_pd(aHi, bHi));

                __m128d bestKey = _mm_min_pd(pBest, _mm_shuffle_pd(pBest, pBest, 0x1));
                __m128i bestP   = _mm_srli_epi64(_mm_and_si128(_mm_castpd_si128(bestKey), _mm_set1_epi64x(7LL)), 2);
                __m128i bpMask  = _mm_add_epi8(_mm_slli_epi16(_mm_shuffle_epi8(bestP, bcastLo8), 3), byteBase);
                __m128i bestHst = _mm_shuffle_epi8(hst, bpMask);
                uint64_t comm2  = (uint64_t)_mm_cvtsi128_si64(_mm_srl_epi64(bestHst, vShift2)) & 3ULL;
                packedByte = (uint8_t)((packedByte << 2) | (uint8_t)comm2);

                __m128i val = _mm_and_si128(act, _mm_cmpeq_epi64(_mm_and_si128(hst, tbMask2), _mm_and_si128(bestHst, tbMask2)));
                __m128d valD = _mm_castsi128_pd(val);
                __m128d lo = _mm_blendv_pd(vInfKey, pBest, valD);
                __m128d hi = _mm_blendv_pd(vInfKey, pSec,  valD);

                __m128d loSwp = _mm_shuffle_pd(lo, lo, 0x1);
                __m128d hiMin = _mm_min_pd(hi, _mm_shuffle_pd(hi, hi, 0x1));
                __m128d w0v = _mm_min_pd(lo, loSwp);
                __m128d w1v = _mm_min_pd(_mm_max_pd(lo, loSwp), hiMin);
                __m128d win = _mm_unpacklo_pd(w0v, w1v);

                __m128d winActD = _mm_cmplt_pd(win, vInfKey);
                act = _mm_castpd_si128(winActD);
                win = _mm_blendv_pd(bestKey, win, winActD);

                __m128i cIdx  = _mm_and_si128(_mm_castpd_si128(win), _mm_set1_epi64x(7LL));
                __m128i pIdx  = _mm_srli_epi64(cIdx, 2);
                __m128i br2   = _mm_and_si128(cIdx, _mm_set1_epi64x(3LL));
                __m128i b0Bit = _mm_srli_epi64(br2, 1);
                __m128i b1Bit = _mm_and_si128(br2, _mm_set1_epi64x(1LL));

                __m128i pm = _mm_add_epi8(_mm_slli_epi16(_mm_shuffle_epi8(pIdx, bcastLo8), 3), byteBase);
                #define AMR_SSE_PERM2(SRC) _mm_castsi128_pd(_mm_shuffle_epi8(_mm_castpd_si128(SRC), pm))
                __m128d wr0 = AMR_SSE_PERM2(r0m);
                __m128d wr1 = AMR_SSE_PERM2(r1m);
                __m128d wr2 = AMR_SSE_PERM2(r2m);
                s3  = AMR_SSE_PERM2(r3);
                s4  = AMR_SSE_PERM2(r4);
                s5  = AMR_SSE_PERM2(r5);
                s6  = AMR_SSE_PERM2(r6);
                isi = AMR_SSE_PERM2(isi);
                __m128i ph = _mm_shuffle_epi8(hst, pm);

                __m128d mB0 = _mm_castsi128_pd(_mm_cmpeq_epi64(b0Bit, _mm_set1_epi64x(1LL)));
                __m128d mB1 = _mm_castsi128_pd(_mm_cmpeq_epi64(b1Bit, _mm_set1_epi64x(1LL)));
                __m128d y0f = _mm_blendv_pd(vNegOne, vOne, mB0);
                __m128d y1f = _mm_blendv_pd(vNegOne, vOne, mB1);

                s0 = AMR_AVX2_MLS_128(wr0, _mm_add_pd(y0f, y1f), _mm_set1_pd(b0));
                s1 = AMR_AVX2_MLS_128(wr1, y0f, _mm_set1_pd(a1 * b0));
                s2 = AMR_AVX2_MLS_128(wr2, y0f, _mm_set1_pd(c1 * a1 * b0));
                if (__builtin_expect(maxPk > 0.94, 0)) {
                    s0 = amr_avx2_soft_ceiling_v2(s0); s1 = amr_avx2_soft_ceiling_v2(s1); s2 = amr_avx2_soft_ceiling_v2(s2);
                    s3 = amr_avx2_soft_ceiling_v2(s3); s4 = amr_avx2_soft_ceiling_v2(s4); s5 = amr_avx2_soft_ceiling_v2(s5);
                    s6 = amr_avx2_soft_ceiling_v2(s6);
                }

                __m128d wg;
                if (__builtin_expect(!hasMicroIsi, 1)) {
                    __m128d wv0  = AMR_SSE_PERM2(v0);
                    __m128d wv1m = AMR_SSE_PERM2(v1M);
                    __m128d wdc  = AMR_SSE_PERM2(dc2);
                    __m128d we0  = _mm_sub_pd(wv0, y0f);
                    __m128d we1  = _mm_sub_pd(AMR_AVX2_MLS_128(wv1m, y0f, _mm_set1_pd(dv1_b0)), y1f);
                    wg = AMR_AVX2_MLA_128(AMR_AVX2_MLA_128(wdc, _mm_mul_pd(we0, we0), vDisc1), we1, we1);
                } else {
                    __m128d pgN = _mm_blendv_pd(AMR_SSE_PERM2(gNN), AMR_SSE_PERM2(gNP), mB1);
                    __m128d pgP = _mm_blendv_pd(AMR_SSE_PERM2(gPN), AMR_SSE_PERM2(gPP), mB1);
                    wg          = _mm_blendv_pd(pgN, pgP, mB0);
                }
                #undef AMR_SSE_PERM2

                __m128d wgMasked = _mm_blendv_pd(vInfKey, wg, winActD);
                __m128d minWG = _mm_min_pd(wgMasked, _mm_shuffle_pd(wgMasked, wgMasked, 0x1));
                cst = _mm_max_pd(vZero, _mm_sub_pd(wg, minWG));

                __m128i prevB = _mm_and_si128(ph, _mm_set1_epi64x(1LL));
                __m128d c010  = _mm_set1_pd(0.10), c090 = _mm_set1_pd(0.90);
                isi = _mm_add_pd(_mm_mul_pd(isi, c090), _mm_blendv_pd(c010, vZero, _mm_castsi128_pd(_mm_cmpeq_epi64(prevB, b0Bit))));
                isi = _mm_add_pd(_mm_mul_pd(isi, c090), _mm_blendv_pd(c010, vZero, _mm_castsi128_pd(_mm_cmpeq_epi64(b0Bit, b1Bit))));
                hst = _mm_or_si128(_mm_slli_epi64(ph, 2), br2);
            } else {
                double ps[7][2], pIsi[2], pCst[2];
                uint64_t pHst[2], actArr[2];
                _mm_storeu_pd(&ps[0][0], s0); _mm_storeu_pd(&ps[1][0], s1); _mm_storeu_pd(&ps[2][0], s2);
                _mm_storeu_pd(&ps[3][0], s3); _mm_storeu_pd(&ps[4][0], s4); _mm_storeu_pd(&ps[5][0], s5);
                _mm_storeu_pd(&ps[6][0], s6); _mm_storeu_pd(pIsi, isi);     _mm_storeu_pd(pCst, cst);
                _mm_storeu_si128((__m128i *)pHst, hst); _mm_storeu_si128((__m128i *)actArr, act);

                for (int sub = 0; sub < 2; sub++) {
                    double uu0 = (sub == 0) ? u0 : u1;
                    double uu1 = (sub == 0) ? u1 : u2;
                    double dd  = (sub == 0) ? d0 : d1;
                    double candS[4][7], candG[4], candF[4], candIsi[4];
                    uint64_t candH[4];
                    for (int p = 0; p < 2; p++) {
                        if (!actArr[p]) { candF[2*p] = 1e300; candF[2*p+1] = 1e300; continue; }
                        amr_sdm7_eval_overload_lane(
                            ps[0][p], ps[1][p], ps[2][p], ps[3][p], ps[4][p], ps[5][p], ps[6][p],
                            pIsi[p], pHst[p], disc1 * pCst[p], dd, uu0, uu1, isiOn, c,
                            candS[2*p], &candG[2*p], &candF[2*p],
                            candS[2*p+1], &candG[2*p+1], &candF[2*p+1]
                        );
                        candH[2*p] = pHst[p] << 1;
                        candH[2*p+1] = (pHst[p] << 1) | 1ULL;
                        candIsi[2*p] = 0.90 * pIsi[p] + (((pHst[p] & 1ULL) != 0ULL) ? 0.10 : 0.0);
                        candIsi[2*p+1] = 0.90 * pIsi[p] + (((pHst[p] & 1ULL) != 1ULL) ? 0.10 : 0.0);
                    }
                    int bestC = 0;
                    for (int i = 1; i < 4; i++) if (candF[i] < candF[bestC]) bestC = i;
                    uint64_t commBit = (candH[bestC] >> effL) & 1ULL;
                    packedByte = (uint8_t)((packedByte << 1) | (uint8_t)commBit);

                    int validIdx[4], vCnt = 0;
                    for (int i = 0; i < 4; i++) if (candF[i] < 1e299 && ((candH[i] >> effL) & 1ULL) == commBit) validIdx[vCnt++] = i;
                    int keep = vCnt < 2 ? vCnt : 2;
                    if (keep == 2 && candF[validIdx[1]] < candF[validIdx[0]]) {
                        int tmp = validIdx[0]; validIdx[0] = validIdx[1]; validIdx[1] = tmp;
                    }
                    int c0 = validIdx[0], c1i = (keep >= 2) ? validIdx[1] : validIdx[0];
                    double minG = candG[c0] < candG[c1i] ? candG[c0] : candG[c1i];
                    int ch[2] = { c0, c1i };
                    for (int k = 0; k < 2; k++) {
                        for (int m = 0; m < 7; m++) ps[m][k] = candS[ch[k]][m];
                        pIsi[k] = candIsi[ch[k]];
                        pCst[k] = fmax(0.0, candG[ch[k]] - minG);
                        pHst[k] = candH[ch[k]];
                        actArr[k] = (k < keep) ? ~0ULL : 0ULL;
                    }
                }
                s0 = _mm_loadu_pd(&ps[0][0]); s1 = _mm_loadu_pd(&ps[1][0]); s2 = _mm_loadu_pd(&ps[2][0]);
                s3 = _mm_loadu_pd(&ps[3][0]); s4 = _mm_loadu_pd(&ps[4][0]); s5 = _mm_loadu_pd(&ps[5][0]);
                s6 = _mm_loadu_pd(&ps[6][0]); isi = _mm_loadu_pd(pIsi);     cst = _mm_loadu_pd(pCst);
                hst = _mm_loadu_si128((const __m128i *)pHst); act = _mm_loadu_si128((const __m128i *)actArr);
            }
        }
        dsdOutputBytes[byteIdx] = packedByte;
        __m128d pk = _mm_max_pd(_mm_max_pd(_mm_max_pd(amr_avx2_abs_pd128(s0), amr_avx2_abs_pd128(s1)),
                                           _mm_max_pd(amr_avx2_abs_pd128(s2), amr_avx2_abs_pd128(s3))),
                                _mm_max_pd(_mm_max_pd(amr_avx2_abs_pd128(s4), amr_avx2_abs_pd128(s5)),
                                           amr_avx2_abs_pd128(s6)));
        double pAmp = _mm_cvtsd_f64(pk);
        if (pAmp > maxPeak) maxPeak = pAmp;
    }

    double psOut[7][2], pIsiOut[2], pCstOut[2];
    uint64_t pHstOut[2];
    _mm_storeu_pd(&psOut[0][0], s0); _mm_storeu_pd(&psOut[1][0], s1); _mm_storeu_pd(&psOut[2][0], s2);
    _mm_storeu_pd(&psOut[3][0], s3); _mm_storeu_pd(&psOut[4][0], s4); _mm_storeu_pd(&psOut[5][0], s5);
    _mm_storeu_pd(&psOut[6][0], s6); _mm_storeu_pd(pIsiOut, isi);     _mm_storeu_pd(pCstOut, cst);
    _mm_storeu_si128((__m128i *)pHstOut, hst);
    for (int k = 0; k < 2; k++) {
        slots[k].s0 = psOut[0][k]; slots[k].s1 = psOut[1][k]; slots[k].s2 = psOut[2][k];
        slots[k].s3 = psOut[3][k]; slots[k].s4 = psOut[4][k]; slots[k].s5 = psOut[5][k];
        slots[k].s6 = psOut[6][k]; slots[k].isi = pIsiOut[k];
        slots[k].cost = pCstOut[k]; slots[k].hist = pHstOut[k];
    }
    int mask2 = _mm_movemask_pd(_mm_castsi128_pd(act));
    *ioCurCount = (mask2 & 2) ? 2 : 1;
    *ioPeakAmp = maxPeak;
    *ioRng0 = rng0; *ioRng1 = rng1;
    return 1;
}

// ============================================================================
// 3A. AVX2 + FMA M=4 Kernel (All 4 survivor paths in ONE 256-bit __m256d!)
// ============================================================================
static __attribute__((target("avx2,fma"), noinline))
int amr_sdm7_radix4_m4_avx2(
    const double * __restrict inputSamples,
    int sampleCount,
    int byteCount,
    double tailNextSample,
    uint8_t * __restrict dsdOutputBytes,
    int L,
    int isiOn,
    double ditherAmp,
    const AMRSDM7CoeffsC * __restrict c,
    AMRSDM7SlotC * __restrict slots,
    int * __restrict ioCurCount,
    double * __restrict ioPeakAmp,
    uint64_t * __restrict ioRng0,
    uint64_t * __restrict ioRng1
) {
    const double b0 = c->b0, a1 = c->a1, a2 = c->a2, a3 = c->a3;
    const double g1 = c->g1, g2 = c->g2, g3 = c->g3;
    const double c1 = c->c1, c2 = c->c2, c3 = c->c3;
    const double ff[7] = {c->ff0, c->ff1, c->ff2, c->ff3, c->ff4, c->ff5, c->ff6};
    const double o0[7] = {c->o0_0, c->o0_1, c->o0_2, c->o0_3, c->o0_4, c->o0_5, c->o0_6};
    const double o1[7] = {c->o1_0, c->o1_1, c->o1_2, c->o1_3, c->o1_4, c->o1_5, c->o1_6};

    double hv1[7], q0[7], q1[7], hp0_2[7], hp1_2[7];
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, ff, hv1);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, o0, q0);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, o1, q1);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, q0, hp0_2);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, q1, hp1_2);

    const double dv1_b0 = ff[0] * b0;
    const double dv2_y0 = hv1[0] * b0, dv2_y1 = ff[0] * b0;
    const double dp0_y0 = hp0_2[0] * b0, dp0_y1 = q0[0] * b0, dp0_y2 = o0[0] * b0;
    const double dp1_y0 = hp1_2[0] * b0, dp1_y1 = q1[0] * b0, dp1_y2 = o1[0] * b0;

    __m256d s0  = _mm256_setr_pd(slots[0].s0,   slots[1].s0,   slots[2].s0,   slots[3].s0);
    __m256d s1  = _mm256_setr_pd(slots[0].s1,   slots[1].s1,   slots[2].s1,   slots[3].s1);
    __m256d s2  = _mm256_setr_pd(slots[0].s2,   slots[1].s2,   slots[2].s2,   slots[3].s2);
    __m256d s3  = _mm256_setr_pd(slots[0].s3,   slots[1].s3,   slots[2].s3,   slots[3].s3);
    __m256d s4  = _mm256_setr_pd(slots[0].s4,   slots[1].s4,   slots[2].s4,   slots[3].s4);
    __m256d s5  = _mm256_setr_pd(slots[0].s5,   slots[1].s5,   slots[2].s5,   slots[3].s5);
    __m256d s6  = _mm256_setr_pd(slots[0].s6,   slots[1].s6,   slots[2].s6,   slots[3].s6);
    __m256d isi = _mm256_setr_pd(slots[0].isi,  slots[1].isi,  slots[2].isi,  slots[3].isi);
    __m256d cst = _mm256_setr_pd(slots[0].cost, slots[1].cost, slots[2].cost, slots[3].cost);
    __m256i hst = _mm256_setr_epi64x((int64_t)slots[0].hist, (int64_t)slots[1].hist,
                                     (int64_t)slots[2].hist, (int64_t)slots[3].hist);
    int curCount = *ioCurCount;
    __m256i act = _mm256_setr_epi64x(-1LL,
                                     (curCount >= 2) ? -1LL : 0LL,
                                     (curCount >= 3) ? -1LL : 0LL,
                                     (curCount >= 4) ? -1LL : 0LL);

    double maxPeak = *ioPeakAmp;
    uint64_t rng0 = *ioRng0, rng1 = *ioRng1;

    const int effL = (L < 16) ? 16 : ((L > 28) ? 28 : ((L + 1) & ~1));
    const int shift2 = effL - 2;
    const __m256i tbMask2 = _mm256_set1_epi64x((int64_t)(3ULL << shift2));
    const __m128i vShift2 = _mm_cvtsi32_si128(shift2);
    const double disc1 = 0.94, disc2 = 0.94 * 0.94;
    const __m256d vDisc1 = _mm256_set1_pd(disc1), vDisc2 = _mm256_set1_pd(disc2);
    const __m256d vOne = _mm256_set1_pd(1.0), vNegOne = _mm256_set1_pd(-1.0), vZero = _mm256_setzero_pd();
    const __m256d vInfKey = _mm256_set1_pd(1.0e300);
    const __m256i vClear4 = _mm256_set1_epi64x((int64_t)(~15ULL));
    const __m256i idNN = _mm256_setr_epi64x(0LL, 4LL,  8LL, 12LL);
    const __m256i idNP = _mm256_setr_epi64x(1LL, 5LL,  9LL, 13LL);
    const __m256i idPN = _mm256_setr_epi64x(2LL, 6LL, 10LL, 14LL);
    const __m256i idPP = _mm256_setr_epi64x(3LL, 7LL, 11LL, 15LL);
    const __m256i idx32Odd = _mm256_setr_epi32(0, 1, 0, 1, 0, 1, 0, 1);

    for (int byteIdx = 0; byteIdx < byteCount; byteIdx++) {
        uint8_t packedByte = 0;
        for (int pairPos = 0; pairPos < 4; pairPos++) {
            int sampleIdx = (byteIdx << 3) + (pairPos << 1);
            double u0 = inputSamples[sampleIdx];
            double u1 = inputSamples[sampleIdx + 1];
            double u2 = (sampleIdx + 2 < sampleCount) ? inputSamples[sampleIdx + 2] : tailNextSample;

            uint64_t r0a = rng0 + rng1, x0a = rng1 ^ rng0;
            rng0 = ((rng0 << 24) | (rng0 >> 40)) ^ x0a ^ (x0a << 16); rng1 = (x0a << 37) | (x0a >> 27);
            uint64_t r0b = rng0 + rng1, x0b = rng1 ^ rng0;
            rng0 = ((rng0 << 24) | (rng0 >> 40)) ^ x0b ^ (x0b << 16); rng1 = (x0b << 37) | (x0b >> 27);
            uint64_t r1a = rng0 + rng1, x1a = rng1 ^ rng0;
            rng0 = ((rng0 << 24) | (rng0 >> 40)) ^ x1a ^ (x1a << 16); rng1 = (x1a << 37) | (x1a >> 27);
            uint64_t r1b = rng0 + rng1, x1b = rng1 ^ rng0;
            rng0 = ((rng0 << 24) | (rng0 >> 40)) ^ x1b ^ (x1b << 16); rng1 = (x1b << 37) | (x1b >> 27);
            double d0 = (ditherAmp > 0.0) ? ((((double)(r0a >> 11) * 0x1.0p-53 - 0.5) + ((double)(r0b >> 11) * 0x1.0p-53 - 0.5)) * ditherAmp) : 0.0;
            double d1 = (ditherAmp > 0.0) ? ((((double)(r1a >> 11) * 0x1.0p-53 - 0.5) + ((double)(r1b >> 11) * 0x1.0p-53 - 0.5)) * ditherAmp) : 0.0;

            __m256d mhV = _mm256_max_pd(_mm256_max_pd(amr_avx2_abs_pd(s3), amr_avx2_abs_pd(s4)),
                                        _mm256_max_pd(amr_avx2_abs_pd(s5), amr_avx2_abs_pd(s6)));
            __m256d pk  = _mm256_max_pd(_mm256_max_pd(_mm256_max_pd(amr_avx2_abs_pd(s0), amr_avx2_abs_pd(s1)), amr_avx2_abs_pd(s2)), mhV);
            double maxPk = amr_avx2_hmax_pd(pk);
            double maxHi = amr_avx2_hmax_pd(mhV);

            if (__builtin_expect(maxPk <= 1.18 && maxHi <= 1.13 && ((fabs(u0) <= 0.88 && fabs(u1) <= 0.88) || (maxPk <= 0.82 && fabs(u0) <= 0.97 && fabs(u1) <= 0.97)), 1)) {
                __m256d t0 = _mm256_add_pd(s0, _mm256_set1_pd(b0 * u0));
                __m256d t1 = AMR_AVX2_MLS_PD(AMR_AVX2_MLA_PD(s1, s0, _mm256_set1_pd(a1)), s2, _mm256_set1_pd(g1));
                __m256d t2 = AMR_AVX2_MLA_PD(s2, t1, _mm256_set1_pd(c1));
                __m256d t3 = AMR_AVX2_MLS_PD(AMR_AVX2_MLA_PD(s3, s2, _mm256_set1_pd(a2)), s4, _mm256_set1_pd(g2));
                __m256d t4 = AMR_AVX2_MLA_PD(s4, t3, _mm256_set1_pd(c2));
                __m256d t5 = AMR_AVX2_MLS_PD(AMR_AVX2_MLA_PD(s5, s4, _mm256_set1_pd(a3)), s6, _mm256_set1_pd(g3));
                __m256d t6 = AMR_AVX2_MLA_PD(s6, t5, _mm256_set1_pd(c3));

                __m256d r0m = _mm256_add_pd(t0, _mm256_set1_pd(b0 * u1));
                __m256d r1m = AMR_AVX2_MLS_PD(AMR_AVX2_MLA_PD(t1, t0, _mm256_set1_pd(a1)), t2, _mm256_set1_pd(g1));
                __m256d r2m = AMR_AVX2_MLA_PD(t2, r1m, _mm256_set1_pd(c1));
                __m256d r3  = AMR_AVX2_MLS_PD(AMR_AVX2_MLA_PD(t3, t2, _mm256_set1_pd(a2)), t4, _mm256_set1_pd(g2));
                __m256d r4  = AMR_AVX2_MLA_PD(t4, r3, _mm256_set1_pd(c2));
                __m256d r5  = AMR_AVX2_MLS_PD(AMR_AVX2_MLA_PD(t5, t4, _mm256_set1_pd(a3)), t6, _mm256_set1_pd(g3));
                __m256d r6  = AMR_AVX2_MLA_PD(t6, r5, _mm256_set1_pd(c3));

                __m256d v0  = AMR_DOT7_AVX2_256(_mm256_set1_pd(u0 + d0), s0, s1, s2, s3, s4, s5, s6, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                __m256d v1M = AMR_DOT7_AVX2_256(_mm256_set1_pd(u1 + d1), t0, t1, t2, t3, t4, t5, t6, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                __m256d v2M = AMR_DOT7_AVX2_256(_mm256_set1_pd(u2),      r0m, r1m, r2m, r3, r4, r5, r6, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                __m256d p0M = AMR_DOT7_AVX2_256(_mm256_set1_pd(o0[0]*b0*u2), r0m, r1m, r2m, r3, r4, r5, r6, q0[0], q0[1], q0[2], q0[3], q0[4], q0[5], q0[6]);
                __m256d p1M = AMR_DOT7_AVX2_256(_mm256_set1_pd(o1[0]*b0*u2), r0m, r1m, r2m, r3, r4, r5, r6, q1[0], q1[1], q1[2], q1[3], q1[4], q1[5], q1[6]);

                __m256d dc2 = _mm256_mul_pd(cst, vDisc2);
                __m256d iNN = vZero, iNP = vZero, iPN = vZero, iPP = vZero;
                int hasMicroIsi = 0;

                if (__builtin_expect(maxPk > 0.83, 0)) {
                    hasMicroIsi = 1;
                    __m256d vThr = _mm256_set1_pd(c->softClipThreshold);
                    __m256d v24  = _mm256_set1_pd(24.0);
                    __m256d shT = _mm256_add_pd(_mm256_add_pd(amr_avx2_ex2_v4(t1, vThr), amr_avx2_ex2_v4(t2, vThr)),
                                                _mm256_add_pd(_mm256_add_pd(amr_avx2_ex2_v4(t3, vThr), amr_avx2_ex2_v4(t4, vThr)),
                                                              _mm256_add_pd(amr_avx2_ex2_v4(t5, vThr), amr_avx2_ex2_v4(t6, vThr))));
                    __m256d shR = _mm256_add_pd(_mm256_add_pd(amr_avx2_ex2_v4(r3, vThr), amr_avx2_ex2_v4(r4, vThr)),
                                                _mm256_add_pd(amr_avx2_ex2_v4(r5, vThr), amr_avx2_ex2_v4(r6, vThr)));
                    __m256d baseB = AMR_AVX2_MLA_PD(shR, shT, vDisc1);
                    __m256d b0N = _mm256_add_pd(AMR_AVX2_MLA_PD(baseB, amr_avx2_ex2_v4(_mm256_add_pd(t0, _mm256_set1_pd(b0)), vThr), vDisc1),
                                                _mm256_add_pd(amr_avx2_ex2_v4(_mm256_add_pd(r1m, _mm256_set1_pd(a1*b0)), vThr),
                                                              amr_avx2_ex2_v4(_mm256_add_pd(r2m, _mm256_set1_pd(c1*a1*b0)), vThr)));
                    __m256d b0P = _mm256_add_pd(AMR_AVX2_MLA_PD(baseB, amr_avx2_ex2_v4(_mm256_sub_pd(t0, _mm256_set1_pd(b0)), vThr), vDisc1),
                                                _mm256_add_pd(amr_avx2_ex2_v4(_mm256_sub_pd(r1m, _mm256_set1_pd(a1*b0)), vThr),
                                                              amr_avx2_ex2_v4(_mm256_sub_pd(r2m, _mm256_set1_pd(c1*a1*b0)), vThr)));
                    __m256d exR0m = amr_avx2_ex2_v4(r0m, vThr);
                    iNN = _mm256_mul_pd(_mm256_add_pd(b0N, amr_avx2_ex2_v4(_mm256_add_pd(r0m, _mm256_set1_pd(2.0*b0)), vThr)), v24);
                    iNP = _mm256_mul_pd(_mm256_add_pd(b0N, exR0m), v24);
                    iPN = _mm256_mul_pd(_mm256_add_pd(b0P, exR0m), v24);
                    iPP = _mm256_mul_pd(_mm256_add_pd(b0P, amr_avx2_ex2_v4(_mm256_sub_pd(r0m, _mm256_set1_pd(2.0*b0)), vThr)), v24);
                }

                if (__builtin_expect(isiOn && (amr_avx2_hmin_pd(amr_avx2_abs_pd(v0)) < 1.0e-4
                                            || amr_avx2_hmin_pd(amr_avx2_abs_pd(v1M)) < (dv1_b0 + 1.0e-4)), 0)) {
                    double v0A[4], v1mA[4], mhA[4], iA[4];
                    uint64_t hA[4];
                    _mm256_storeu_pd(v0A, v0); _mm256_storeu_pd(v1mA, v1M);
                    _mm256_storeu_pd(mhA, mhV); _mm256_storeu_pd(iA, isi);
                    _mm256_storeu_si256((__m256i *)hA, hst);
                    double dNN[4] = {0,0,0,0}, dNP[4] = {0,0,0,0}, dPN[4] = {0,0,0,0}, dPP[4] = {0,0,0,0};
                    for (int k = 0; k < 4; k++) {
                        double vv1N = v1mA[k] + dv1_b0, vv1P = v1mA[k] - dv1_b0;
                        if (fabs(v0A[k]) < 1.0e-4 || fabs(vv1N) < 1.0e-4 || fabs(vv1P) < 1.0e-4) {
                            hasMicroIsi = 1;
                            uint64_t bp1 = hA[k] & 1ULL, bp2 = (hA[k] >> 1) & 1ULL;
                            double p0N = disc1 * amr_sdm7_isi_micro_penalty(v0A[k], mhA[k], bp1, bp2, 0ULL, iA[k], c->isiLambda);
                            double p0P = disc1 * amr_sdm7_isi_micro_penalty(v0A[k], mhA[k], bp1, bp2, 1ULL, iA[k], c->isiLambda);
                            double iAfterN = 0.90 * iA[k] + ((bp1 != 0ULL) ? 0.10 : 0.0);
                            double iAfterP = 0.90 * iA[k] + ((bp1 != 1ULL) ? 0.10 : 0.0);
                            dNN[k] = p0N + amr_sdm7_isi_micro_penalty(vv1N, mhA[k], 0ULL, bp1, 0ULL, iAfterN, c->isiLambda);
                            dNP[k] = p0N + amr_sdm7_isi_micro_penalty(vv1N, mhA[k], 0ULL, bp1, 1ULL, iAfterN, c->isiLambda);
                            dPN[k] = p0P + amr_sdm7_isi_micro_penalty(vv1P, mhA[k], 1ULL, bp1, 0ULL, iAfterP, c->isiLambda);
                            dPP[k] = p0P + amr_sdm7_isi_micro_penalty(vv1P, mhA[k], 1ULL, bp1, 1ULL, iAfterP, c->isiLambda);
                        }
                    }
                    if (hasMicroIsi) {
                        iNN = _mm256_add_pd(iNN, _mm256_loadu_pd(dNN));
                        iNP = _mm256_add_pd(iNP, _mm256_loadu_pd(dNP));
                        iPN = _mm256_add_pd(iPN, _mm256_loadu_pd(dPN));
                        iPP = _mm256_add_pd(iPP, _mm256_loadu_pd(dPP));
                    }
                }

                __m256d e0n = _mm256_add_pd(v0, vOne), e0p = _mm256_sub_pd(v0, vOne);
                __m256d g0n = AMR_AVX2_MLA_PD(dc2, _mm256_mul_pd(e0n, e0n), vDisc1);
                __m256d g0p = AMR_AVX2_MLA_PD(dc2, _mm256_mul_pd(e0p, e0p), vDisc1);
                __m256d v1n = _mm256_add_pd(v1M, _mm256_set1_pd(dv1_b0)), v1p = _mm256_sub_pd(v1M, _mm256_set1_pd(dv1_b0));
                __m256d e1nn = _mm256_add_pd(v1n, vOne), e1np = _mm256_sub_pd(v1n, vOne);
                __m256d e1pn = _mm256_add_pd(v1p, vOne), e1pp = _mm256_sub_pd(v1p, vOne);
                __m256d gNN = _mm256_add_pd(AMR_AVX2_MLA_PD(g0n, e1nn, e1nn), iNN);
                __m256d gNP = _mm256_add_pd(AMR_AVX2_MLA_PD(g0n, e1np, e1np), iNP);
                __m256d gPN = _mm256_add_pd(AMR_AVX2_MLA_PD(g0p, e1pn, e1pn), iPN);
                __m256d gPP = _mm256_add_pd(AMR_AVX2_MLA_PD(g0p, e1pp, e1pp), iPP);

                const __m256d actD = _mm256_castsi256_pd(act);
                const __m256d vC085 = _mm256_set1_pd(0.85), vC025 = _mm256_set1_pd(0.25);
                #define AMR_LOOK3_M4_AVX2(DV2, DP0, DP1, G2, KOUT, ID4) { \
                    __m256d v2 = _mm256_add_pd(v2M, _mm256_set1_pd(DV2)); \
                    __m256d y2 = _mm256_blendv_pd(vNegOne, vOne, _mm256_cmp_pd(v2, vZero, _CMP_GE_OQ)); \
                    __m256d e2 = _mm256_sub_pd(v2, y2); \
                    __m256d p0 = AMR_AVX2_MLS_PD(_mm256_add_pd(p0M, _mm256_set1_pd(DP0)), y2, _mm256_set1_pd(dp0_y2)); \
                    __m256d p1 = AMR_AVX2_MLS_PD(_mm256_add_pd(p1M, _mm256_set1_pd(DP1)), y2, _mm256_set1_pd(dp1_y2)); \
                    __m256d f  = AMR_AVX2_MLA_PD(AMR_AVX2_MLA_PD(G2, _mm256_mul_pd(e2, e2), vC085), \
                                                 AMR_AVX2_MLA_PD(_mm256_mul_pd(p1, p1), p0, p0), vC025); \
                    __m256i tagged = _mm256_or_si256(_mm256_and_si256(_mm256_castpd_si256(_mm256_add_pd(f, vOne)), vClear4), ID4); \
                    KOUT = _mm256_blendv_pd(vInfKey, _mm256_castsi256_pd(tagged), actD); \
                }
                __m256d kNN, kNP, kPN, kPP;
                AMR_LOOK3_M4_AVX2( dv2_y0 + dv2_y1,  dp0_y0 + dp0_y1,  dp1_y0 + dp1_y1, gNN, kNN, idNN)
                AMR_LOOK3_M4_AVX2( dv2_y0 - dv2_y1,  dp0_y0 - dp0_y1,  dp1_y0 - dp1_y1, gNP, kNP, idNP)
                AMR_LOOK3_M4_AVX2(-dv2_y0 + dv2_y1, -dp0_y0 + dp0_y1, -dp1_y0 + dp1_y1, gPN, kPN, idPN)
                AMR_LOOK3_M4_AVX2(-dv2_y0 - dv2_y1, -dp0_y0 - dp0_y1, -dp1_y0 - dp1_y1, gPP, kPP, idPP)
                #undef AMR_LOOK3_M4_AVX2

                __m256d alo = _mm256_min_pd(kNN, kNP), ahi = _mm256_max_pd(kNN, kNP);
                __m256d blo = _mm256_min_pd(kPN, kPP), bhi = _mm256_max_pd(kPN, kPP);
                __m256d lo  = _mm256_min_pd(alo, blo);
                __m256d hi  = _mm256_min_pd(_mm256_max_pd(alo, blo), _mm256_min_pd(ahi, bhi));

                __m256d bestKey = amr_avx2_bcast_min_pd(lo);
                __m256i bestP64 = _mm256_srli_epi64(_mm256_and_si256(_mm256_castpd_si256(bestKey), _mm256_set1_epi64x(15LL)), 2);
                __m256i bpIdx32 = _mm256_add_epi32(_mm256_slli_epi32(_mm256_shuffle_epi32(bestP64, 0xA0), 1), idx32Odd);
                __m256i bestHst = AMR_AVX2_PERM4_I64(hst, bpIdx32);
                uint64_t comm2  = (uint64_t)_mm_cvtsi128_si64(_mm256_castsi256_si128(_mm256_srl_epi64(bestHst, vShift2))) & 3ULL;
                packedByte = (uint8_t)((packedByte << 2) | (uint8_t)comm2);

                __m256i commMasked = _mm256_and_si256(bestHst, tbMask2);
                __m256d valD = _mm256_castsi256_pd(_mm256_and_si256(act, _mm256_cmpeq_epi64(_mm256_and_si256(hst, tbMask2), commMasked)));
                lo = _mm256_blendv_pd(vInfKey, lo, valD);
                hi = _mm256_blendv_pd(vInfKey, hi, valD);

                // Exact Top-4 out of 8 via Batcher Bitonic Half-Cleaner + 4-lane sort
                __m256d sLo = amr_avx2_sort4_pd(lo);
                __m256d sHi = amr_avx2_sort4_pd(hi);
                __m256d m4  = _mm256_min_pd(sLo, _mm256_permute4x64_pd(sHi, 0x1B));
                __m256d q2  = _mm256_permute4x64_pd(m4, 0x4E);
                __m256d b2  = _mm256_blend_pd(_mm256_min_pd(m4, q2), _mm256_max_pd(m4, q2), 0xC);
                __m256d q1  = _mm256_permute_pd(b2, 0x5);
                __m256d win = _mm256_blend_pd(_mm256_min_pd(b2, q1), _mm256_max_pd(b2, q1), 0xA);

                __m256d winActD = _mm256_cmp_pd(win, vInfKey, _CMP_LT_OQ);
                act = _mm256_castpd_si256(winActD);
                win = _mm256_blendv_pd(bestKey, win, winActD);

                __m256i cIdx  = _mm256_and_si256(_mm256_castpd_si256(win), _mm256_set1_epi64x(15LL));
                __m256i pIdx  = _mm256_srli_epi64(cIdx, 2);
                __m256i br2   = _mm256_and_si256(cIdx, _mm256_set1_epi64x(3LL));
                __m256i b0Bit = _mm256_srli_epi64(br2, 1);
                __m256i b1Bit = _mm256_and_si256(br2, _mm256_set1_epi64x(1LL));

                __m256i pm32 = _mm256_add_epi32(_mm256_slli_epi32(_mm256_shuffle_epi32(pIdx, 0xA0), 1), idx32Odd);
                __m256d wr0 = AMR_AVX2_PERM4_PD(r0m, pm32);
                __m256d wr1 = AMR_AVX2_PERM4_PD(r1m, pm32);
                __m256d wr2 = AMR_AVX2_PERM4_PD(r2m, pm32);
                s3  = AMR_AVX2_PERM4_PD(r3, pm32);
                s4  = AMR_AVX2_PERM4_PD(r4, pm32);
                s5  = AMR_AVX2_PERM4_PD(r5, pm32);
                s6  = AMR_AVX2_PERM4_PD(r6, pm32);
                isi = AMR_AVX2_PERM4_PD(isi, pm32);
                __m256i ph = AMR_AVX2_PERM4_I64(hst, pm32);

                __m256d mB0 = _mm256_castsi256_pd(_mm256_cmpeq_epi64(b0Bit, _mm256_set1_epi64x(1LL)));
                __m256d mB1 = _mm256_castsi256_pd(_mm256_cmpeq_epi64(b1Bit, _mm256_set1_epi64x(1LL)));
                __m256d y0f = _mm256_blendv_pd(vNegOne, vOne, mB0);
                __m256d y1f = _mm256_blendv_pd(vNegOne, vOne, mB1);

                s0 = AMR_AVX2_MLS_PD(wr0, _mm256_add_pd(y0f, y1f), _mm256_set1_pd(b0));
                s1 = AMR_AVX2_MLS_PD(wr1, y0f, _mm256_set1_pd(a1 * b0));
                s2 = AMR_AVX2_MLS_PD(wr2, y0f, _mm256_set1_pd(c1 * a1 * b0));
                if (__builtin_expect(maxPk > 0.94, 0)) {
                    s0 = amr_avx2_soft_ceiling_v4(s0); s1 = amr_avx2_soft_ceiling_v4(s1); s2 = amr_avx2_soft_ceiling_v4(s2);
                    s3 = amr_avx2_soft_ceiling_v4(s3); s4 = amr_avx2_soft_ceiling_v4(s4); s5 = amr_avx2_soft_ceiling_v4(s5);
                    s6 = amr_avx2_soft_ceiling_v4(s6);
                }

                __m256d wg;
                if (__builtin_expect(!hasMicroIsi, 1)) {
                    __m256d wv0  = AMR_AVX2_PERM4_PD(v0, pm32);
                    __m256d wv1m = AMR_AVX2_PERM4_PD(v1M, pm32);
                    __m256d wdc  = AMR_AVX2_PERM4_PD(dc2, pm32);
                    __m256d we0  = _mm256_sub_pd(wv0, y0f);
                    __m256d we1  = _mm256_sub_pd(AMR_AVX2_MLS_PD(wv1m, y0f, _mm256_set1_pd(dv1_b0)), y1f);
                    wg = AMR_AVX2_MLA_PD(AMR_AVX2_MLA_PD(wdc, _mm256_mul_pd(we0, we0), vDisc1), we1, we1);
                } else {
                    __m256d pgN = _mm256_blendv_pd(AMR_AVX2_PERM4_PD(gNN, pm32), AMR_AVX2_PERM4_PD(gNP, pm32), mB1);
                    __m256d pgP = _mm256_blendv_pd(AMR_AVX2_PERM4_PD(gPN, pm32), AMR_AVX2_PERM4_PD(gPP, pm32), mB1);
                    wg          = _mm256_blendv_pd(pgN, pgP, mB0);
                }

                __m256d minGV = amr_avx2_bcast_min_pd(_mm256_blendv_pd(vInfKey, wg, winActD));
                cst = _mm256_max_pd(vZero, _mm256_sub_pd(wg, minGV));

                __m256i pb   = _mm256_and_si256(ph, _mm256_set1_epi64x(1LL));
                __m256d c010 = _mm256_set1_pd(0.10), c090 = _mm256_set1_pd(0.90);
                isi = _mm256_add_pd(_mm256_mul_pd(isi, c090), _mm256_blendv_pd(c010, vZero, _mm256_castsi256_pd(_mm256_cmpeq_epi64(pb, b0Bit))));
                isi = _mm256_add_pd(_mm256_mul_pd(isi, c090), _mm256_blendv_pd(c010, vZero, _mm256_castsi256_pd(_mm256_cmpeq_epi64(b0Bit, b1Bit))));
                hst = _mm256_or_si256(_mm256_slli_epi64(ph, 2), br2);
            } else {
                double ps[7][4], pIsi[4], pCst[4];
                uint64_t pHst[4], actArr[4];
                _mm256_storeu_pd(&ps[0][0], s0); _mm256_storeu_pd(&ps[1][0], s1); _mm256_storeu_pd(&ps[2][0], s2);
                _mm256_storeu_pd(&ps[3][0], s3); _mm256_storeu_pd(&ps[4][0], s4); _mm256_storeu_pd(&ps[5][0], s5);
                _mm256_storeu_pd(&ps[6][0], s6); _mm256_storeu_pd(pIsi, isi);     _mm256_storeu_pd(pCst, cst);
                _mm256_storeu_si256((__m256i *)pHst, hst); _mm256_storeu_si256((__m256i *)actArr, act);

                for (int sub = 0; sub < 2; sub++) {
                    double uu0 = (sub == 0) ? u0 : u1;
                    double uu1 = (sub == 0) ? u1 : u2;
                    double dd  = (sub == 0) ? d0 : d1;
                    double candS[8][7], candG[8], candF[8], candIsi[8];
                    uint64_t candH[8];
                    for (int p = 0; p < 4; p++) {
                        if (!actArr[p]) { candF[2*p] = 1e300; candF[2*p+1] = 1e300; continue; }
                        amr_sdm7_eval_overload_lane(
                            ps[0][p], ps[1][p], ps[2][p], ps[3][p], ps[4][p], ps[5][p], ps[6][p],
                            pIsi[p], pHst[p], disc1 * pCst[p], dd, uu0, uu1, isiOn, c,
                            candS[2*p], &candG[2*p], &candF[2*p],
                            candS[2*p+1], &candG[2*p+1], &candF[2*p+1]
                        );
                        candH[2*p] = pHst[p] << 1;
                        candH[2*p+1] = (pHst[p] << 1) | 1ULL;
                        candIsi[2*p] = 0.90 * pIsi[p] + (((pHst[p] & 1ULL) != 0ULL) ? 0.10 : 0.0);
                        candIsi[2*p+1] = 0.90 * pIsi[p] + (((pHst[p] & 1ULL) != 1ULL) ? 0.10 : 0.0);
                    }
                    int bestC = 0;
                    for (int i = 1; i < 8; i++) if (candF[i] < candF[bestC]) bestC = i;
                    uint64_t commBit = (candH[bestC] >> effL) & 1ULL;
                    packedByte = (uint8_t)((packedByte << 1) | (uint8_t)commBit);

                    int validIdx[8], vCnt = 0;
                    for (int i = 0; i < 8; i++) if (candF[i] < 1e299 && ((candH[i] >> effL) & 1ULL) == commBit) validIdx[vCnt++] = i;
                    int keep = vCnt < 4 ? vCnt : 4;
                    double minG = 1e300;
                    int chosen[4] = {0,0,0,0};
                    for (int s = 0; s < keep; s++) {
                        int bp = s;
                        for (int q = s + 1; q < vCnt; q++) if (candF[validIdx[q]] < candF[validIdx[bp]]) bp = q;
                        int tmp = validIdx[s]; validIdx[s] = validIdx[bp]; validIdx[bp] = tmp;
                        chosen[s] = validIdx[s];
                        if (candG[chosen[s]] < minG) minG = candG[chosen[s]];
                    }
                    for (int s = keep; s < 4; s++) chosen[s] = chosen[0];
                    for (int s = 0; s < 4; s++) {
                        int ci = chosen[s];
                        for (int k = 0; k < 7; k++) ps[k][s] = candS[ci][k];
                        pIsi[s] = candIsi[ci];
                        pCst[s] = fmax(0.0, candG[ci] - minG);
                        pHst[s] = candH[ci];
                        actArr[s] = (s < keep) ? ~0ULL : 0ULL;
                    }
                }
                s0  = _mm256_loadu_pd(&ps[0][0]); s1  = _mm256_loadu_pd(&ps[1][0]);
                s2  = _mm256_loadu_pd(&ps[2][0]); s3  = _mm256_loadu_pd(&ps[3][0]);
                s4  = _mm256_loadu_pd(&ps[4][0]); s5  = _mm256_loadu_pd(&ps[5][0]);
                s6  = _mm256_loadu_pd(&ps[6][0]); isi = _mm256_loadu_pd(pIsi);
                cst = _mm256_loadu_pd(pCst);
                hst = _mm256_loadu_si256((const __m256i *)pHst);
                act = _mm256_loadu_si256((const __m256i *)actArr);
            }
        }
        dsdOutputBytes[byteIdx] = packedByte;
        __m256d pk = _mm256_max_pd(_mm256_max_pd(_mm256_max_pd(amr_avx2_abs_pd(s0), amr_avx2_abs_pd(s1)),
                                                 _mm256_max_pd(amr_avx2_abs_pd(s2), amr_avx2_abs_pd(s3))),
                                   _mm256_max_pd(_mm256_max_pd(amr_avx2_abs_pd(s4), amr_avx2_abs_pd(s5)),
                                                 amr_avx2_abs_pd(s6)));
        double pAmp = _mm_cvtsd_f64(_mm256_castpd256_pd128(pk));
        if (pAmp > maxPeak) maxPeak = pAmp;
    }

    double psOut[7][4], pIsiOut[4], pCstOut[4];
    uint64_t pHstOut[4];
    _mm256_storeu_pd(&psOut[0][0], s0); _mm256_storeu_pd(&psOut[1][0], s1);
    _mm256_storeu_pd(&psOut[2][0], s2); _mm256_storeu_pd(&psOut[3][0], s3);
    _mm256_storeu_pd(&psOut[4][0], s4); _mm256_storeu_pd(&psOut[5][0], s5);
    _mm256_storeu_pd(&psOut[6][0], s6); _mm256_storeu_pd(pIsiOut, isi);
    _mm256_storeu_pd(pCstOut, cst);
    _mm256_storeu_si256((__m256i *)pHstOut, hst);
    for (int k = 0; k < 4; k++) {
        slots[k].s0 = psOut[0][k]; slots[k].s1 = psOut[1][k]; slots[k].s2 = psOut[2][k];
        slots[k].s3 = psOut[3][k]; slots[k].s4 = psOut[4][k]; slots[k].s5 = psOut[5][k];
        slots[k].s6 = psOut[6][k]; slots[k].isi = pIsiOut[k];
        slots[k].cost = pCstOut[k]; slots[k].hist = pHstOut[k];
    }
    int mask4 = _mm256_movemask_pd(_mm256_castsi256_pd(act));
    *ioCurCount = (mask4 & 8) ? 4 : ((mask4 & 4) ? 3 : ((mask4 & 2) ? 2 : 1));
    *ioPeakAmp = maxPeak;
    *ioRng0 = rng0; *ioRng1 = rng1;
    return 1;
}

// ============================================================================
// SSE4.2 Fallback Kernels (128-bit __m128d for Legacy Intel Xeon/IvyBridge & Rosetta)
// ============================================================================

#define AMR_SSE_MLA(ACC, A, B) _mm_add_pd((ACC), _mm_mul_pd((A), (B)))
#define AMR_SSE_MLS(ACC, A, B) _mm_sub_pd((ACC), _mm_mul_pd((A), (B)))

#define AMR_DOT7_SSE42(BASE, S0, S1, S2, S3, S4, S5, S6, W0, W1, W2, W3, W4, W5, W6) \
    _mm_add_pd( \
        _mm_add_pd( \
            AMR_SSE_MLA(AMR_SSE_MLA(BASE, S0, _mm_set1_pd(W0)), S1, _mm_set1_pd(W1)), \
            AMR_SSE_MLA(_mm_mul_pd(S2, _mm_set1_pd(W2)), S3, _mm_set1_pd(W3)) \
        ), \
        _mm_add_pd( \
            AMR_SSE_MLA(_mm_mul_pd(S4, _mm_set1_pd(W4)), S5, _mm_set1_pd(W5)), \
            _mm_mul_pd(S6, _mm_set1_pd(W6)) \
        ) \
    )

static inline __attribute__((target("sse4.2"), always_inline))
__m128d amr_sse42_abs_pd(__m128d x) {
    return _mm_andnot_pd(_mm_set1_pd(-0.0), x);
}

static inline __attribute__((target("sse4.2"), always_inline))
__m128d amr_sse42_ex2_v2(__m128d x, __m128d vThr) {
    const __m128d vZ = _mm_setzero_pd();
    __m128d e = _mm_max_pd(vZ, _mm_sub_pd(amr_sse42_abs_pd(x), vThr));
    return _mm_mul_pd(e, e);
}

static inline __attribute__((target("sse4.2"), always_inline))
__m128d amr_sse42_soft_ceiling_v2(__m128d x) {
    __m128d ax = amr_sse42_abs_pd(x);
    double mx = _mm_cvtsd_f64(_mm_max_sd(ax, _mm_unpackhi_pd(ax, ax)));
    if (__builtin_expect(mx <= 1.20, 1)) return x;
    const __m128d c120 = _mm_set1_pd(1.20);
    const __m128d c016 = _mm_set1_pd(0.16);
    const __m128d vZ   = _mm_setzero_pd();
    __m128d ov  = _mm_max_pd(vZ, _mm_sub_pd(ax, c120));
    __m128d sat = _mm_add_pd(c120, _mm_div_pd(_mm_mul_pd(c016, ov), _mm_add_pd(c016, ov)));
    __m128d neg = _mm_sub_pd(vZ, sat);
    return _mm_blendv_pd(sat, neg, _mm_cmplt_pd(x, vZ));
}

static __attribute__((target("sse4.2"), noinline))
int amr_sdm7_radix4_m1_sse42(
    const double * __restrict inputSamples,
    int sampleCount,
    int byteCount,
    double tailNextSample,
    uint8_t * __restrict dsdOutputBytes,
    int L,
    int isiOn,
    double ditherAmp,
    const AMRSDM7CoeffsC * __restrict c,
    AMRSDM7SlotC * __restrict slots,
    double * __restrict ioPeakAmp,
    uint64_t * __restrict ioRng0,
    uint64_t * __restrict ioRng1
) {
    const double b0 = c->b0, a1 = c->a1, a2 = c->a2, a3 = c->a3;
    const double g1 = c->g1, g2 = c->g2, g3 = c->g3;
    const double c1 = c->c1, c2 = c->c2, c3 = c->c3;
    const double ff[7] = {c->ff0, c->ff1, c->ff2, c->ff3, c->ff4, c->ff5, c->ff6};
    const double o0[7] = {c->o0_0, c->o0_1, c->o0_2, c->o0_3, c->o0_4, c->o0_5, c->o0_6};
    const double o1[7] = {c->o1_0, c->o1_1, c->o1_2, c->o1_3, c->o1_4, c->o1_5, c->o1_6};

    double hv1[7], q0[7], q1[7], hp0_2[7], hp1_2[7];
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, ff, hv1);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, o0, q0);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, o1, q1);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, q0, hp0_2);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, q1, hp1_2);

    const double dv1_b0 = ff[0] * b0;
    const double dv2_y0 = hv1[0] * b0, dv2_y1 = ff[0] * b0;
    const double dp0_y0 = hp0_2[0] * b0, dp0_y1 = q0[0] * b0, dp0_y2 = o0[0] * b0;
    const double dp1_y0 = hp1_2[0] * b0, dp1_y1 = q1[0] * b0, dp1_y2 = o1[0] * b0;

    double s0 = slots[0].s0, s1 = slots[0].s1, s2 = slots[0].s2, s3 = slots[0].s3;
    double s4 = slots[0].s4, s5 = slots[0].s5, s6 = slots[0].s6, isi = slots[0].isi;
    uint64_t hst = slots[0].hist;
    double maxPeak = *ioPeakAmp;
    uint64_t rng0 = *ioRng0, rng1 = *ioRng1;

    const int effL = (L < 8) ? 8 : ((L > 28) ? 28 : ((L + 1) & ~1));
    const int shift2 = effL - 2;

    const __m128d vOne = _mm_set1_pd(1.0), vNegOne = _mm_set1_pd(-1.0), vZero = _mm_setzero_pd();
    const __m128d vy1  = _mm_setr_pd(-1.0, +1.0);

    for (int byteIdx = 0; byteIdx < byteCount; byteIdx++) {
        uint8_t packedByte = 0;
        for (int pairPos = 0; pairPos < 4; pairPos++) {
            int sampleIdx = (byteIdx << 3) + (pairPos << 1);
            double u0 = inputSamples[sampleIdx];
            double u1 = inputSamples[sampleIdx + 1];
            double u2 = (sampleIdx + 2 < sampleCount) ? inputSamples[sampleIdx + 2] : tailNextSample;

            uint64_t r0a = rng0 + rng1, x0a = rng1 ^ rng0;
            rng0 = ((rng0 << 24) | (rng0 >> 40)) ^ x0a ^ (x0a << 16); rng1 = (x0a << 37) | (x0a >> 27);
            uint64_t r0b = rng0 + rng1, x0b = rng1 ^ rng0;
            rng0 = ((rng0 << 24) | (rng0 >> 40)) ^ x0b ^ (x0b << 16); rng1 = (x0b << 37) | (x0b >> 27);
            uint64_t r1a = rng0 + rng1, x1a = rng1 ^ rng0;
            rng0 = ((rng0 << 24) | (rng0 >> 40)) ^ x1a ^ (x1a << 16); rng1 = (x1a << 37) | (x1a >> 27);
            uint64_t r1b = rng0 + rng1, x1b = rng1 ^ rng0;
            rng0 = ((rng0 << 24) | (rng0 >> 40)) ^ x1b ^ (x1b << 16); rng1 = (x1b << 37) | (x1b >> 27);
            double d0 = (ditherAmp > 0.0) ? ((((double)(r0a >> 11) * 0x1.0p-53 - 0.5) + ((double)(r0b >> 11) * 0x1.0p-53 - 0.5)) * ditherAmp) : 0.0;
            double d1 = (ditherAmp > 0.0) ? ((((double)(r1a >> 11) * 0x1.0p-53 - 0.5) + ((double)(r1b >> 11) * 0x1.0p-53 - 0.5)) * ditherAmp) : 0.0;

            double pk = fmax(fmax(fmax(fabs(s0), fabs(s1)), fmax(fabs(s2), fabs(s3))), fmax(fmax(fabs(s4), fabs(s5)), fabs(s6)));
            if (__builtin_expect(pk <= 0.90 && ((fabs(u0) <= 0.78 && fabs(u1) <= 0.78) || (pk <= 0.78 && fabs(u0) <= 0.97 && fabs(u1) <= 0.97)), 1)) {
                double t0 = s0 + b0 * u0;
                double t1 = s1 + a1 * s0 - g1 * s2;
                double t2 = s2 + c1 * t1;
                double t3 = s3 + a2 * s2 - g2 * s4;
                double t4 = s4 + c2 * t3;
                double t5 = s5 + a3 * s4 - g3 * s6;
                double t6 = s6 + c3 * t5;

                double r0m = t0 + b0 * u1;
                double r1m = t1 + a1 * t0 - g1 * t2;
                double r2m = t2 + c1 * r1m;
                double r3  = t3 + a2 * t2 - g2 * t4;
                double r4  = t4 + c2 * r3;
                double r5  = t5 + a3 * t4 - g3 * t6;
                double r6  = t6 + c3 * r5;

                double v0  = (u0 + d0) + (ff[0]*s0 + ff[1]*s1) + (ff[2]*s2 + ff[3]*s3) + (ff[4]*s4 + ff[5]*s5 + ff[6]*s6);
                double v1m = (u1 + d1) + (ff[0]*t0 + ff[1]*t1) + (ff[2]*t2 + ff[3]*t3) + (ff[4]*t4 + ff[5]*t5 + ff[6]*t6);
                double v2m = u2 + (ff[0]*r0m + ff[1]*r1m) + (ff[2]*r2m + ff[3]*r3) + (ff[4]*r4 + ff[5]*r5 + ff[6]*r6);
                double p0m = o0[0]*b0*u2 + (q0[0]*r0m + q0[1]*r1m) + (q0[2]*r2m + q0[3]*r3) + (q0[4]*r4 + q0[5]*r5 + q0[6]*r6);
                double p1m = o1[0]*b0*u2 + (q1[0]*r0m + q1[1]*r1m) + (q1[2]*r2m + q1[3]*r3) + (q1[4]*r4 + q1[5]*r5 + q1[6]*r6);

                double g0N = 0.92 * (v0 + 1.0) * (v0 + 1.0);
                double g0P = 0.92 * (v0 - 1.0) * (v0 - 1.0);
                if (__builtin_expect(isiOn && (fabs(v0) < 1.0e-4 || fabs(v1m) < 1.0e-4), 0)) {
                    double maxHi = fmax(fmax(fabs(s3), fabs(s4)), fmax(fabs(s5), fabs(s6)));
                    uint64_t bp1 = hst & 1ULL, bp2 = (hst >> 1) & 1ULL;
                    g0N += amr_sdm7_isi_micro_penalty(v0, maxHi, bp1, bp2, 0ULL, isi, c->isiLambda);
                    g0P += amr_sdm7_isi_micro_penalty(v0, maxHi, bp1, bp2, 1ULL, isi, c->isiLambda);
                }

                __m128d e1A = _mm_sub_pd(_mm_set1_pd(v1m + dv1_b0), vy1);
                __m128d e1B = _mm_sub_pd(_mm_set1_pd(v1m - dv1_b0), vy1);
                __m128d gA  = AMR_SSE_MLA(_mm_set1_pd(g0N), e1A, e1A);
                __m128d gB  = AMR_SSE_MLA(_mm_set1_pd(g0P), e1B, e1B);

                __m128d v2A = AMR_SSE_MLS(_mm_set1_pd(v2m + dv2_y0), vy1, _mm_set1_pd(dv2_y1));
                __m128d y2A = _mm_blendv_pd(vNegOne, vOne, _mm_cmpge_pd(v2A, vZero));
                __m128d e2A = _mm_sub_pd(v2A, y2A);
                __m128d p0A = AMR_SSE_MLS(AMR_SSE_MLS(_mm_set1_pd(p0m + dp0_y0), vy1, _mm_set1_pd(dp0_y1)), y2A, _mm_set1_pd(dp0_y2));
                __m128d p1A = AMR_SSE_MLS(AMR_SSE_MLS(_mm_set1_pd(p1m + dp1_y0), vy1, _mm_set1_pd(dp1_y1)), y2A, _mm_set1_pd(dp1_y2));
                __m128d fA  = AMR_SSE_MLA(AMR_SSE_MLA(gA, _mm_mul_pd(e2A, e2A), _mm_set1_pd(0.85)),
                                          AMR_SSE_MLA(_mm_mul_pd(p0A, p0A), p1A, p1A), _mm_set1_pd(0.25));

                __m128d v2B = AMR_SSE_MLS(_mm_set1_pd(v2m - dv2_y0), vy1, _mm_set1_pd(dv2_y1));
                __m128d y2B = _mm_blendv_pd(vNegOne, vOne, _mm_cmpge_pd(v2B, vZero));
                __m128d e2B = _mm_sub_pd(v2B, y2B);
                __m128d p0B = AMR_SSE_MLS(AMR_SSE_MLS(_mm_set1_pd(p0m - dp0_y0), vy1, _mm_set1_pd(dp0_y1)), y2B, _mm_set1_pd(dp0_y2));
                __m128d p1B = AMR_SSE_MLS(AMR_SSE_MLS(_mm_set1_pd(p1m - dp1_y0), vy1, _mm_set1_pd(dp1_y1)), y2B, _mm_set1_pd(dp1_y2));
                __m128d fB  = AMR_SSE_MLA(AMR_SSE_MLA(gB, _mm_mul_pd(e2B, e2B), _mm_set1_pd(0.85)),
                                          AMR_SSE_MLA(_mm_mul_pd(p0B, p0B), p1B, p1B), _mm_set1_pd(0.25));

                double fA2[2], fB2[2];
                _mm_storeu_pd(fA2, fA); _mm_storeu_pd(fB2, fB);
                double mA = fA2[0] <= fA2[1] ? fA2[0] : fA2[1]; int iA = fA2[0] <= fA2[1] ? 0 : 1;
                double mB = fB2[0] <= fB2[1] ? fB2[0] : fB2[1]; int iB = fB2[0] <= fB2[1] ? 2 : 3;
                int br2 = (mA <= mB) ? iA : iB;
                uint64_t b0Bit = (uint64_t)(br2 >> 1), b1Bit = (uint64_t)(br2 & 1);
                double y0f = b0Bit ? 1.0 : -1.0, y1f = b1Bit ? 1.0 : -1.0;

                s0 = r0m - b0 * (y0f + y1f);
                s1 = r1m - (a1 * b0) * y0f;
                s2 = r2m - (c1 * a1 * b0) * y0f;
                s3 = r3; s4 = r4; s5 = r5; s6 = r6;
                uint64_t pb = hst & 1ULL;
                isi = 0.90 * isi + ((pb != b0Bit) ? 0.10 : 0.0);
                isi = 0.90 * isi + ((b0Bit != b1Bit) ? 0.10 : 0.0);
                uint64_t comm2 = (hst >> shift2) & 3ULL;
                hst = (hst << 2) | (uint64_t)br2;
                packedByte = (uint8_t)((packedByte << 2) | (uint8_t)comm2);
            } else {
                for (int sub = 0; sub < 2; sub++) {
                    double uu0 = (sub == 0) ? u0 : u1;
                    double uu1 = (sub == 0) ? u1 : u2;
                    double dd  = (sub == 0) ? d0 : d1;
                    double sN[7], sP[7], gN, fN, gP, fP;
                    amr_sdm7_eval_overload_lane(s0, s1, s2, s3, s4, s5, s6, isi, hst, 0.0, dd, uu0, uu1, isiOn, c, sN, &gN, &fN, sP, &gP, &fP);
                    uint64_t bit = (fP <= fN) ? 1ULL : 0ULL;
                    const double *ws = bit ? sP : sN;
                    s0 = ws[0]; s1 = ws[1]; s2 = ws[2]; s3 = ws[3]; s4 = ws[4]; s5 = ws[5]; s6 = ws[6];
                    isi = 0.90 * isi + (((hst & 1ULL) != bit) ? 0.10 : 0.0);
                    hst = (hst << 1) | bit;
                    uint64_t commBit = (hst >> effL) & 1ULL;
                    packedByte = (uint8_t)((packedByte << 1) | (uint8_t)commBit);
                }
            }
        }
        dsdOutputBytes[byteIdx] = packedByte;
        double pAmp = fmax(fmax(fmax(fabs(s0), fabs(s1)), fmax(fabs(s2), fabs(s3))), fmax(fmax(fabs(s4), fabs(s5)), fabs(s6)));
        if (pAmp > maxPeak) maxPeak = pAmp;
    }

    slots[0].s0 = s0; slots[0].s1 = s1; slots[0].s2 = s2; slots[0].s3 = s3;
    slots[0].s4 = s4; slots[0].s5 = s5; slots[0].s6 = s6; slots[0].isi = isi;
    slots[0].cost = 0.0; slots[0].hist = hst;
    *ioPeakAmp = maxPeak;
    *ioRng0 = rng0; *ioRng1 = rng1;
    return 1;
}

static __attribute__((target("sse4.2"), noinline))
int amr_sdm7_radix4_m2_sse42(
    const double * __restrict inputSamples,
    int sampleCount,
    int byteCount,
    double tailNextSample,
    uint8_t * __restrict dsdOutputBytes,
    int L,
    int isiOn,
    double ditherAmp,
    const AMRSDM7CoeffsC * __restrict c,
    AMRSDM7SlotC * __restrict slots,
    int * __restrict ioCurCount,
    double * __restrict ioPeakAmp,
    uint64_t * __restrict ioRng0,
    uint64_t * __restrict ioRng1
) {
    const double b0 = c->b0, a1 = c->a1, a2 = c->a2, a3 = c->a3;
    const double g1 = c->g1, g2 = c->g2, g3 = c->g3;
    const double c1 = c->c1, c2 = c->c2, c3 = c->c3;
    const double ff[7] = {c->ff0, c->ff1, c->ff2, c->ff3, c->ff4, c->ff5, c->ff6};
    const double o0[7] = {c->o0_0, c->o0_1, c->o0_2, c->o0_3, c->o0_4, c->o0_5, c->o0_6};
    const double o1[7] = {c->o1_0, c->o1_1, c->o1_2, c->o1_3, c->o1_4, c->o1_5, c->o1_6};

    double hv1[7], q0[7], q1[7], hp0_2[7], hp1_2[7];
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, ff, hv1);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, o0, q0);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, o1, q1);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, q0, hp0_2);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, q1, hp1_2);

    const double dv1_b0 = ff[0] * b0;
    const double dv2_y0 = hv1[0] * b0, dv2_y1 = ff[0] * b0;
    const double dp0_y0 = hp0_2[0] * b0, dp0_y1 = q0[0] * b0, dp0_y2 = o0[0] * b0;
    const double dp1_y0 = hp1_2[0] * b0, dp1_y1 = q1[0] * b0, dp1_y2 = o1[0] * b0;

    __m128d s0  = _mm_setr_pd(slots[0].s0, slots[1].s0), s1 = _mm_setr_pd(slots[0].s1, slots[1].s1);
    __m128d s2  = _mm_setr_pd(slots[0].s2, slots[1].s2), s3 = _mm_setr_pd(slots[0].s3, slots[1].s3);
    __m128d s4  = _mm_setr_pd(slots[0].s4, slots[1].s4), s5 = _mm_setr_pd(slots[0].s5, slots[1].s5);
    __m128d s6  = _mm_setr_pd(slots[0].s6, slots[1].s6), isi = _mm_setr_pd(slots[0].isi, slots[1].isi);
    __m128d cst = _mm_setr_pd(slots[0].cost, slots[1].cost);
    __m128i hst = _mm_set_epi64x((int64_t)slots[1].hist, (int64_t)slots[0].hist);
    __m128i act = _mm_set_epi64x((*ioCurCount >= 2) ? -1LL : 0LL, -1LL);

    double maxPeak = *ioPeakAmp;
    uint64_t rng0 = *ioRng0, rng1 = *ioRng1;

    const int effL = (L < 8) ? 8 : ((L > 28) ? 28 : ((L + 1) & ~1));
    const int shift2 = effL - 2;
    const __m128i tbMask2 = _mm_set1_epi64x((int64_t)(3ULL << shift2));
    const __m128i vShift2 = _mm_cvtsi32_si128(shift2);
    const double disc1 = 0.92, disc2 = 0.92 * 0.92;
    const __m128d vDisc1 = _mm_set1_pd(disc1), vDisc2 = _mm_set1_pd(disc2);
    const __m128d vOne = _mm_set1_pd(1.0), vNegOne = _mm_set1_pd(-1.0), vZero = _mm_setzero_pd();
    const __m128d vInfKey = _mm_set1_pd(1.0e300);
    const __m128i vClear3 = _mm_set1_epi64x((int64_t)(~7ULL));
    const __m128i idNN = _mm_set_epi64x(4LL, 0LL), idNP = _mm_set_epi64x(5LL, 1LL);
    const __m128i idPN = _mm_set_epi64x(6LL, 2LL), idPP = _mm_set_epi64x(7LL, 3LL);
    const __m128i byteBase = _mm_setr_epi8(0,1,2,3,4,5,6,7, 0,1,2,3,4,5,6,7);
    const __m128i bcastLo8 = _mm_setr_epi8(0,0,0,0,0,0,0,0, 8,8,8,8,8,8,8,8);

    for (int byteIdx = 0; byteIdx < byteCount; byteIdx++) {
        uint8_t packedByte = 0;
        for (int pairPos = 0; pairPos < 4; pairPos++) {
            int sampleIdx = (byteIdx << 3) + (pairPos << 1);
            double u0 = inputSamples[sampleIdx];
            double u1 = inputSamples[sampleIdx + 1];
            double u2 = (sampleIdx + 2 < sampleCount) ? inputSamples[sampleIdx + 2] : tailNextSample;

            uint64_t r0a = rng0 + rng1, x0a = rng1 ^ rng0;
            rng0 = ((rng0 << 24) | (rng0 >> 40)) ^ x0a ^ (x0a << 16); rng1 = (x0a << 37) | (x0a >> 27);
            uint64_t r0b = rng0 + rng1, x0b = rng1 ^ rng0;
            rng0 = ((rng0 << 24) | (rng0 >> 40)) ^ x0b ^ (x0b << 16); rng1 = (x0b << 37) | (x0b >> 27);
            uint64_t r1a = rng0 + rng1, x1a = rng1 ^ rng0;
            rng0 = ((rng0 << 24) | (rng0 >> 40)) ^ x1a ^ (x1a << 16); rng1 = (x1a << 37) | (x1a >> 27);
            uint64_t r1b = rng0 + rng1, x1b = rng1 ^ rng0;
            rng0 = ((rng0 << 24) | (rng0 >> 40)) ^ x1b ^ (x1b << 16); rng1 = (x1b << 37) | (x1b >> 27);
            double d0 = (ditherAmp > 0.0) ? ((((double)(r0a >> 11) * 0x1.0p-53 - 0.5) + ((double)(r0b >> 11) * 0x1.0p-53 - 0.5)) * ditherAmp) : 0.0;
            double d1 = (ditherAmp > 0.0) ? ((((double)(r1a >> 11) * 0x1.0p-53 - 0.5) + ((double)(r1b >> 11) * 0x1.0p-53 - 0.5)) * ditherAmp) : 0.0;

            __m128d mhV = _mm_max_pd(_mm_max_pd(amr_sse42_abs_pd(s3), amr_sse42_abs_pd(s4)),
                                     _mm_max_pd(amr_sse42_abs_pd(s5), amr_sse42_abs_pd(s6)));
            __m128d pk  = _mm_max_pd(_mm_max_pd(_mm_max_pd(amr_sse42_abs_pd(s0), amr_sse42_abs_pd(s1)), amr_sse42_abs_pd(s2)), mhV);
            double maxPk = _mm_cvtsd_f64(_mm_max_sd(pk, _mm_unpackhi_pd(pk, pk)));
            double maxHi = _mm_cvtsd_f64(_mm_max_sd(mhV, _mm_unpackhi_pd(mhV, mhV)));

            if (__builtin_expect(maxPk <= 1.18 && maxHi <= 1.13 && ((fabs(u0) <= 0.88 && fabs(u1) <= 0.88) || (maxPk <= 0.82 && fabs(u0) <= 0.97 && fabs(u1) <= 0.97)), 1)) {
                __m128d t0 = _mm_add_pd(s0, _mm_set1_pd(b0 * u0));
                __m128d t1 = AMR_SSE_MLS(AMR_SSE_MLA(s1, s0, _mm_set1_pd(a1)), s2, _mm_set1_pd(g1));
                __m128d t2 = AMR_SSE_MLA(s2, t1, _mm_set1_pd(c1));
                __m128d t3 = AMR_SSE_MLS(AMR_SSE_MLA(s3, s2, _mm_set1_pd(a2)), s4, _mm_set1_pd(g2));
                __m128d t4 = AMR_SSE_MLA(s4, t3, _mm_set1_pd(c2));
                __m128d t5 = AMR_SSE_MLS(AMR_SSE_MLA(s5, s4, _mm_set1_pd(a3)), s6, _mm_set1_pd(g3));
                __m128d t6 = AMR_SSE_MLA(s6, t5, _mm_set1_pd(c3));

                __m128d r0m = _mm_add_pd(t0, _mm_set1_pd(b0 * u1));
                __m128d r1m = AMR_SSE_MLS(AMR_SSE_MLA(t1, t0, _mm_set1_pd(a1)), t2, _mm_set1_pd(g1));
                __m128d r2m = AMR_SSE_MLA(t2, r1m, _mm_set1_pd(c1));
                __m128d r3  = AMR_SSE_MLS(AMR_SSE_MLA(t3, t2, _mm_set1_pd(a2)), t4, _mm_set1_pd(g2));
                __m128d r4  = AMR_SSE_MLA(t4, r3, _mm_set1_pd(c2));
                __m128d r5  = AMR_SSE_MLS(AMR_SSE_MLA(t5, t4, _mm_set1_pd(a3)), t6, _mm_set1_pd(g3));
                __m128d r6  = AMR_SSE_MLA(t6, r5, _mm_set1_pd(c3));

                __m128d v0  = AMR_DOT7_SSE42(_mm_set1_pd(u0 + d0), s0, s1, s2, s3, s4, s5, s6, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                __m128d v1M = AMR_DOT7_SSE42(_mm_set1_pd(u1 + d1), t0, t1, t2, t3, t4, t5, t6, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                __m128d v2M = AMR_DOT7_SSE42(_mm_set1_pd(u2),      r0m, r1m, r2m, r3, r4, r5, r6, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                __m128d p0M = AMR_DOT7_SSE42(_mm_set1_pd(o0[0]*b0*u2), r0m, r1m, r2m, r3, r4, r5, r6, q0[0], q0[1], q0[2], q0[3], q0[4], q0[5], q0[6]);
                __m128d p1M = AMR_DOT7_SSE42(_mm_set1_pd(o1[0]*b0*u2), r0m, r1m, r2m, r3, r4, r5, r6, q1[0], q1[1], q1[2], q1[3], q1[4], q1[5], q1[6]);

                __m128d dc2 = _mm_mul_pd(cst, vDisc2);
                __m128d e0N = _mm_add_pd(v0, vOne), e0P = _mm_sub_pd(v0, vOne);
                __m128d g0N = AMR_SSE_MLA(dc2, _mm_mul_pd(e0N, e0N), vDisc1);
                __m128d g0P = AMR_SSE_MLA(dc2, _mm_mul_pd(e0P, e0P), vDisc1);

                __m128d v1_N = _mm_add_pd(v1M, _mm_set1_pd(dv1_b0));
                __m128d v1_P = _mm_sub_pd(v1M, _mm_set1_pd(dv1_b0));
                __m128d e1_NN = _mm_add_pd(v1_N, vOne), e1_NP = _mm_sub_pd(v1_N, vOne);
                __m128d e1_PN = _mm_add_pd(v1_P, vOne), e1_PP = _mm_sub_pd(v1_P, vOne);
                __m128d gNN = AMR_SSE_MLA(g0N, e1_NN, e1_NN), gNP = AMR_SSE_MLA(g0N, e1_NP, e1_NP);
                __m128d gPN = AMR_SSE_MLA(g0P, e1_PN, e1_PN), gPP = AMR_SSE_MLA(g0P, e1_PP, e1_PP);

                int hasMicroIsi = 0;
                if (__builtin_expect(maxPk > 0.83, 0)) {
                    hasMicroIsi = 1;
                    __m128d vThr = _mm_set1_pd(c->softClipThreshold);
                    __m128d v24  = _mm_set1_pd(24.0);
                    __m128d shT = _mm_add_pd(_mm_add_pd(amr_sse42_ex2_v2(t1, vThr), amr_sse42_ex2_v2(t2, vThr)),
                                             _mm_add_pd(_mm_add_pd(amr_sse42_ex2_v2(t3, vThr), amr_sse42_ex2_v2(t4, vThr)),
                                                        _mm_add_pd(amr_sse42_ex2_v2(t5, vThr), amr_sse42_ex2_v2(t6, vThr))));
                    __m128d shR = _mm_add_pd(_mm_add_pd(amr_sse42_ex2_v2(r3, vThr), amr_sse42_ex2_v2(r4, vThr)),
                                             _mm_add_pd(amr_sse42_ex2_v2(r5, vThr), amr_sse42_ex2_v2(r6, vThr)));
                    __m128d baseB = AMR_SSE_MLA(shR, shT, vDisc1);
                    __m128d b0N = _mm_add_pd(AMR_SSE_MLA(baseB, amr_sse42_ex2_v2(_mm_add_pd(t0, _mm_set1_pd(b0)), vThr), vDisc1),
                                             _mm_add_pd(amr_sse42_ex2_v2(_mm_add_pd(r1m, _mm_set1_pd(a1*b0)), vThr),
                                                        amr_sse42_ex2_v2(_mm_add_pd(r2m, _mm_set1_pd(c1*a1*b0)), vThr)));
                    __m128d b0P = _mm_add_pd(AMR_SSE_MLA(baseB, amr_sse42_ex2_v2(_mm_sub_pd(t0, _mm_set1_pd(b0)), vThr), vDisc1),
                                             _mm_add_pd(amr_sse42_ex2_v2(_mm_sub_pd(r1m, _mm_set1_pd(a1*b0)), vThr),
                                                        amr_sse42_ex2_v2(_mm_sub_pd(r2m, _mm_set1_pd(c1*a1*b0)), vThr)));
                    __m128d exR0m = amr_sse42_ex2_v2(r0m, vThr);
                    gNN = AMR_SSE_MLA(gNN, _mm_add_pd(b0N, amr_sse42_ex2_v2(_mm_add_pd(r0m, _mm_set1_pd(2.0*b0)), vThr)), v24);
                    gNP = AMR_SSE_MLA(gNP, _mm_add_pd(b0N, exR0m), v24);
                    gPN = AMR_SSE_MLA(gPN, _mm_add_pd(b0P, exR0m), v24);
                    gPP = AMR_SSE_MLA(gPP, _mm_add_pd(b0P, amr_sse42_ex2_v2(_mm_sub_pd(r0m, _mm_set1_pd(2.0*b0)), vThr)), v24);
                }

                __m128d absV0 = amr_sse42_abs_pd(v0);
                __m128d absV1 = _mm_min_pd(amr_sse42_abs_pd(v1_N), amr_sse42_abs_pd(v1_P));
                double minAv0 = _mm_cvtsd_f64(_mm_min_sd(absV0, _mm_unpackhi_pd(absV0, absV0)));
                double minAv1 = _mm_cvtsd_f64(_mm_min_sd(absV1, _mm_unpackhi_pd(absV1, absV1)));
                if (__builtin_expect(isiOn && (minAv0 < 1.0e-4 || minAv1 < 1.0e-4), 0)) {
                    hasMicroIsi = 1;
                    double mhA[2], vv0A[2], vv1NA[2], vv1PA[2], iA[2];
                    uint64_t hA[2];
                    _mm_storeu_pd(mhA, mhV); _mm_storeu_pd(vv0A, v0);
                    _mm_storeu_pd(vv1NA, v1_N); _mm_storeu_pd(vv1PA, v1_P);
                    _mm_storeu_pd(iA, isi); _mm_storeu_si128((__m128i *)hA, hst);
                    double dNN[2] = {0,0}, dNP[2] = {0,0}, dPN[2] = {0,0}, dPP[2] = {0,0};
                    for (int k = 0; k < 2; k++) {
                        uint64_t bp1 = hA[k] & 1ULL, bp2 = (hA[k] >> 1) & 1ULL;
                        double p0N = disc1 * amr_sdm7_isi_micro_penalty(vv0A[k], mhA[k], bp1, bp2, 0ULL, iA[k], c->isiLambda);
                        double p0P = disc1 * amr_sdm7_isi_micro_penalty(vv0A[k], mhA[k], bp1, bp2, 1ULL, iA[k], c->isiLambda);
                        double iAfterN = 0.90 * iA[k] + ((bp1 != 0ULL) ? 0.10 : 0.0);
                        double iAfterP = 0.90 * iA[k] + ((bp1 != 1ULL) ? 0.10 : 0.0);
                        dNN[k] = p0N + amr_sdm7_isi_micro_penalty(vv1NA[k], mhA[k], 0ULL, bp1, 0ULL, iAfterN, c->isiLambda);
                        dNP[k] = p0N + amr_sdm7_isi_micro_penalty(vv1NA[k], mhA[k], 0ULL, bp1, 1ULL, iAfterN, c->isiLambda);
                        dPN[k] = p0P + amr_sdm7_isi_micro_penalty(vv1PA[k], mhA[k], 1ULL, bp1, 0ULL, iAfterP, c->isiLambda);
                        dPP[k] = p0P + amr_sdm7_isi_micro_penalty(vv1PA[k], mhA[k], 1ULL, bp1, 1ULL, iAfterP, c->isiLambda);
                    }
                    gNN = _mm_add_pd(gNN, _mm_loadu_pd(dNN)); gNP = _mm_add_pd(gNP, _mm_loadu_pd(dNP));
                    gPN = _mm_add_pd(gPN, _mm_loadu_pd(dPN)); gPP = _mm_add_pd(gPP, _mm_loadu_pd(dPP));
                }

                const __m128d actD = _mm_castsi128_pd(act);
                #define AMR_LOOK3_M2_SSE(SY0, SY1, G2, KOUT, ID2) { \
                    __m128d v2 = _mm_add_pd(v2M, _mm_set1_pd(-(SY0)*dv2_y0 - (SY1)*dv2_y1)); \
                    __m128d y2 = _mm_blendv_pd(vNegOne, vOne, _mm_cmpge_pd(v2, vZero)); \
                    __m128d e2 = _mm_sub_pd(v2, y2); \
                    __m128d p0 = AMR_SSE_MLS(_mm_add_pd(p0M, _mm_set1_pd(-(SY0)*dp0_y0 - (SY1)*dp0_y1)), y2, _mm_set1_pd(dp0_y2)); \
                    __m128d p1 = AMR_SSE_MLS(_mm_add_pd(p1M, _mm_set1_pd(-(SY0)*dp1_y0 - (SY1)*dp1_y1)), y2, _mm_set1_pd(dp1_y2)); \
                    __m128d f  = AMR_SSE_MLA(AMR_SSE_MLA(G2, _mm_mul_pd(e2, e2), _mm_set1_pd(0.85)), \
                                             AMR_SSE_MLA(_mm_mul_pd(p0, p0), p1, p1), _mm_set1_pd(0.25)); \
                    __m128i tagged = _mm_or_si128(_mm_and_si128(_mm_castpd_si128(_mm_add_pd(f, vOne)), vClear3), ID2); \
                    KOUT = _mm_blendv_pd(vInfKey, _mm_castsi128_pd(tagged), actD); \
                }
                __m128d kNN, kNP, kPN, kPP;
                AMR_LOOK3_M2_SSE(-1.0, -1.0, gNN, kNN, idNN)
                AMR_LOOK3_M2_SSE(-1.0, +1.0, gNP, kNP, idNP)
                AMR_LOOK3_M2_SSE(+1.0, -1.0, gPN, kPN, idPN)
                AMR_LOOK3_M2_SSE(+1.0, +1.0, gPP, kPP, idPP)
                #undef AMR_LOOK3_M2_SSE

                __m128d aLo = _mm_min_pd(kNN, kNP), aHi = _mm_max_pd(kNN, kNP);
                __m128d bLo = _mm_min_pd(kPN, kPP), bHi = _mm_max_pd(kPN, kPP);
                __m128d pBest = _mm_min_pd(aLo, bLo);
                __m128d pSec  = _mm_min_pd(_mm_max_pd(aLo, bLo), _mm_min_pd(aHi, bHi));

                __m128d bestKey = _mm_min_pd(pBest, _mm_shuffle_pd(pBest, pBest, 0x1));
                __m128i bestP   = _mm_srli_epi64(_mm_and_si128(_mm_castpd_si128(bestKey), _mm_set1_epi64x(7LL)), 2);
                __m128i bpMask  = _mm_add_epi8(_mm_slli_epi16(_mm_shuffle_epi8(bestP, bcastLo8), 3), byteBase);
                __m128i bestHst = _mm_shuffle_epi8(hst, bpMask);
                uint64_t comm2  = (uint64_t)_mm_cvtsi128_si64(_mm_srl_epi64(bestHst, vShift2)) & 3ULL;
                packedByte = (uint8_t)((packedByte << 2) | (uint8_t)comm2);

                __m128i val = _mm_and_si128(act, _mm_cmpeq_epi64(_mm_and_si128(hst, tbMask2), _mm_and_si128(bestHst, tbMask2)));
                __m128d valD = _mm_castsi128_pd(val);
                __m128d lo = _mm_blendv_pd(vInfKey, pBest, valD);
                __m128d hi = _mm_blendv_pd(vInfKey, pSec,  valD);

                __m128d loSwp = _mm_shuffle_pd(lo, lo, 0x1);
                __m128d hiMin = _mm_min_pd(hi, _mm_shuffle_pd(hi, hi, 0x1));
                __m128d w0v = _mm_min_pd(lo, loSwp);
                __m128d w1v = _mm_min_pd(_mm_max_pd(lo, loSwp), hiMin);
                __m128d win = _mm_unpacklo_pd(w0v, w1v);

                __m128d winActD = _mm_cmplt_pd(win, vInfKey);
                act = _mm_castpd_si128(winActD);
                win = _mm_blendv_pd(bestKey, win, winActD);

                __m128i cIdx  = _mm_and_si128(_mm_castpd_si128(win), _mm_set1_epi64x(7LL));
                __m128i pIdx  = _mm_srli_epi64(cIdx, 2);
                __m128i br2   = _mm_and_si128(cIdx, _mm_set1_epi64x(3LL));
                __m128i b0Bit = _mm_srli_epi64(br2, 1);
                __m128i b1Bit = _mm_and_si128(br2, _mm_set1_epi64x(1LL));

                __m128i pm = _mm_add_epi8(_mm_slli_epi16(_mm_shuffle_epi8(pIdx, bcastLo8), 3), byteBase);
                #define AMR_SSE42_PERM2(SRC) _mm_castsi128_pd(_mm_shuffle_epi8(_mm_castpd_si128(SRC), pm))
                __m128d wr0 = AMR_SSE42_PERM2(r0m);
                __m128d wr1 = AMR_SSE42_PERM2(r1m);
                __m128d wr2 = AMR_SSE42_PERM2(r2m);
                s3  = AMR_SSE42_PERM2(r3);
                s4  = AMR_SSE42_PERM2(r4);
                s5  = AMR_SSE42_PERM2(r5);
                s6  = AMR_SSE42_PERM2(r6);
                isi = AMR_SSE42_PERM2(isi);
                __m128i ph = _mm_shuffle_epi8(hst, pm);

                __m128d mB0 = _mm_castsi128_pd(_mm_cmpeq_epi64(b0Bit, _mm_set1_epi64x(1LL)));
                __m128d mB1 = _mm_castsi128_pd(_mm_cmpeq_epi64(b1Bit, _mm_set1_epi64x(1LL)));
                __m128d y0f = _mm_blendv_pd(vNegOne, vOne, mB0);
                __m128d y1f = _mm_blendv_pd(vNegOne, vOne, mB1);

                s0 = AMR_SSE_MLS(wr0, _mm_add_pd(y0f, y1f), _mm_set1_pd(b0));
                s1 = AMR_SSE_MLS(wr1, y0f, _mm_set1_pd(a1 * b0));
                s2 = AMR_SSE_MLS(wr2, y0f, _mm_set1_pd(c1 * a1 * b0));
                if (__builtin_expect(maxPk > 0.94, 0)) {
                    s0 = amr_sse42_soft_ceiling_v2(s0); s1 = amr_sse42_soft_ceiling_v2(s1); s2 = amr_sse42_soft_ceiling_v2(s2);
                    s3 = amr_sse42_soft_ceiling_v2(s3); s4 = amr_sse42_soft_ceiling_v2(s4); s5 = amr_sse42_soft_ceiling_v2(s5);
                    s6 = amr_sse42_soft_ceiling_v2(s6);
                }

                __m128d wg;
                if (__builtin_expect(!hasMicroIsi, 1)) {
                    __m128d wv0  = AMR_SSE42_PERM2(v0);
                    __m128d wv1m = AMR_SSE42_PERM2(v1M);
                    __m128d wdc  = AMR_SSE42_PERM2(dc2);
                    __m128d we0  = _mm_sub_pd(wv0, y0f);
                    __m128d we1  = _mm_sub_pd(AMR_SSE_MLS(wv1m, y0f, _mm_set1_pd(dv1_b0)), y1f);
                    wg = AMR_SSE_MLA(AMR_SSE_MLA(wdc, _mm_mul_pd(we0, we0), vDisc1), we1, we1);
                } else {
                    __m128d pgN = _mm_blendv_pd(AMR_SSE42_PERM2(gNN), AMR_SSE42_PERM2(gNP), mB1);
                    __m128d pgP = _mm_blendv_pd(AMR_SSE42_PERM2(gPN), AMR_SSE42_PERM2(gPP), mB1);
                    wg          = _mm_blendv_pd(pgN, pgP, mB0);
                }
                #undef AMR_SSE42_PERM2

                __m128d wgMasked = _mm_blendv_pd(vInfKey, wg, winActD);
                __m128d minWG = _mm_min_pd(wgMasked, _mm_shuffle_pd(wgMasked, wgMasked, 0x1));
                cst = _mm_max_pd(vZero, _mm_sub_pd(wg, minWG));

                __m128i prevB = _mm_and_si128(ph, _mm_set1_epi64x(1LL));
                __m128d c010  = _mm_set1_pd(0.10), c090 = _mm_set1_pd(0.90);
                isi = _mm_add_pd(_mm_mul_pd(isi, c090), _mm_blendv_pd(c010, vZero, _mm_castsi128_pd(_mm_cmpeq_epi64(prevB, b0Bit))));
                isi = _mm_add_pd(_mm_mul_pd(isi, c090), _mm_blendv_pd(c010, vZero, _mm_castsi128_pd(_mm_cmpeq_epi64(b0Bit, b1Bit))));
                hst = _mm_or_si128(_mm_slli_epi64(ph, 2), br2);
            } else {
                double ps[7][2], pIsi[2], pCst[2];
                uint64_t pHst[2], actArr[2];
                _mm_storeu_pd(&ps[0][0], s0); _mm_storeu_pd(&ps[1][0], s1); _mm_storeu_pd(&ps[2][0], s2);
                _mm_storeu_pd(&ps[3][0], s3); _mm_storeu_pd(&ps[4][0], s4); _mm_storeu_pd(&ps[5][0], s5);
                _mm_storeu_pd(&ps[6][0], s6); _mm_storeu_pd(pIsi, isi);     _mm_storeu_pd(pCst, cst);
                _mm_storeu_si128((__m128i *)pHst, hst); _mm_storeu_si128((__m128i *)actArr, act);

                for (int sub = 0; sub < 2; sub++) {
                    double uu0 = (sub == 0) ? u0 : u1;
                    double uu1 = (sub == 0) ? u1 : u2;
                    double dd  = (sub == 0) ? d0 : d1;
                    double candS[4][7], candG[4], candF[4], candIsi[4];
                    uint64_t candH[4];
                    for (int p = 0; p < 2; p++) {
                        if (!actArr[p]) { candF[2*p] = 1e300; candF[2*p+1] = 1e300; continue; }
                        amr_sdm7_eval_overload_lane(
                            ps[0][p], ps[1][p], ps[2][p], ps[3][p], ps[4][p], ps[5][p], ps[6][p],
                            pIsi[p], pHst[p], disc1 * pCst[p], dd, uu0, uu1, isiOn, c,
                            candS[2*p], &candG[2*p], &candF[2*p],
                            candS[2*p+1], &candG[2*p+1], &candF[2*p+1]
                        );
                        candH[2*p] = pHst[p] << 1;
                        candH[2*p+1] = (pHst[p] << 1) | 1ULL;
                        candIsi[2*p] = 0.90 * pIsi[p] + (((pHst[p] & 1ULL) != 0ULL) ? 0.10 : 0.0);
                        candIsi[2*p+1] = 0.90 * pIsi[p] + (((pHst[p] & 1ULL) != 1ULL) ? 0.10 : 0.0);
                    }
                    int bestC = 0;
                    for (int i = 1; i < 4; i++) if (candF[i] < candF[bestC]) bestC = i;
                    uint64_t commBit = (candH[bestC] >> effL) & 1ULL;
                    packedByte = (uint8_t)((packedByte << 1) | (uint8_t)commBit);

                    int validIdx[4], vCnt = 0;
                    for (int i = 0; i < 4; i++) if (candF[i] < 1e299 && ((candH[i] >> effL) & 1ULL) == commBit) validIdx[vCnt++] = i;
                    int keep = vCnt < 2 ? vCnt : 2;
                    if (keep == 2 && candF[validIdx[1]] < candF[validIdx[0]]) {
                        int tmp = validIdx[0]; validIdx[0] = validIdx[1]; validIdx[1] = tmp;
                    }
                    int c0 = validIdx[0], c1i = (keep >= 2) ? validIdx[1] : validIdx[0];
                    double minG = candG[c0] < candG[c1i] ? candG[c0] : candG[c1i];
                    int ch[2] = { c0, c1i };
                    for (int k = 0; k < 2; k++) {
                        for (int m = 0; m < 7; m++) ps[m][k] = candS[ch[k]][m];
                        pIsi[k] = candIsi[ch[k]];
                        pCst[k] = fmax(0.0, candG[ch[k]] - minG);
                        pHst[k] = candH[ch[k]];
                        actArr[k] = (k < keep) ? ~0ULL : 0ULL;
                    }
                }
                s0 = _mm_loadu_pd(&ps[0][0]); s1 = _mm_loadu_pd(&ps[1][0]); s2 = _mm_loadu_pd(&ps[2][0]);
                s3 = _mm_loadu_pd(&ps[3][0]); s4 = _mm_loadu_pd(&ps[4][0]); s5 = _mm_loadu_pd(&ps[5][0]);
                s6 = _mm_loadu_pd(&ps[6][0]); isi = _mm_loadu_pd(pIsi);     cst = _mm_loadu_pd(pCst);
                hst = _mm_loadu_si128((const __m128i *)pHst); act = _mm_loadu_si128((const __m128i *)actArr);
            }
        }
        dsdOutputBytes[byteIdx] = packedByte;
        __m128d pk = _mm_max_pd(_mm_max_pd(_mm_max_pd(amr_sse42_abs_pd(s0), amr_sse42_abs_pd(s1)),
                                           _mm_max_pd(amr_sse42_abs_pd(s2), amr_sse42_abs_pd(s3))),
                                _mm_max_pd(_mm_max_pd(amr_sse42_abs_pd(s4), amr_sse42_abs_pd(s5)),
                                           amr_sse42_abs_pd(s6)));
        double pAmp = _mm_cvtsd_f64(pk);
        if (pAmp > maxPeak) maxPeak = pAmp;
    }

    double psOut[7][2], pIsiOut[2], pCstOut[2];
    uint64_t pHstOut[2];
    _mm_storeu_pd(&psOut[0][0], s0); _mm_storeu_pd(&psOut[1][0], s1); _mm_storeu_pd(&psOut[2][0], s2);
    _mm_storeu_pd(&psOut[3][0], s3); _mm_storeu_pd(&psOut[4][0], s4); _mm_storeu_pd(&psOut[5][0], s5);
    _mm_storeu_pd(&psOut[6][0], s6); _mm_storeu_pd(pIsiOut, isi);     _mm_storeu_pd(pCstOut, cst);
    _mm_storeu_si128((__m128i *)pHstOut, hst);
    for (int k = 0; k < 2; k++) {
        slots[k].s0 = psOut[0][k]; slots[k].s1 = psOut[1][k]; slots[k].s2 = psOut[2][k];
        slots[k].s3 = psOut[3][k]; slots[k].s4 = psOut[4][k]; slots[k].s5 = psOut[5][k];
        slots[k].s6 = psOut[6][k]; slots[k].isi = pIsiOut[k];
        slots[k].cost = pCstOut[k]; slots[k].hist = pHstOut[k];
    }
    int mask2 = _mm_movemask_pd(_mm_castsi128_pd(act));
    *ioCurCount = (mask2 & 2) ? 2 : 1;
    *ioPeakAmp = maxPeak;
    *ioRng0 = rng0; *ioRng1 = rng1;
    return 1;
}

static __attribute__((target("sse4.2"), noinline))
int amr_sdm7_radix4_m4_sse42(
    const double * __restrict inputSamples,
    int sampleCount,
    int byteCount,
    double tailNextSample,
    uint8_t * __restrict dsdOutputBytes,
    int L,
    int isiOn,
    double ditherAmp,
    const AMRSDM7CoeffsC * __restrict c,
    AMRSDM7SlotC * __restrict slots,
    int * __restrict ioCurCount,
    double * __restrict ioPeakAmp,
    uint64_t * __restrict ioRng0,
    uint64_t * __restrict ioRng1
) {
    const double b0 = c->b0, a1 = c->a1, a2 = c->a2, a3 = c->a3;
    const double g1 = c->g1, g2 = c->g2, g3 = c->g3;
    const double c1 = c->c1, c2 = c->c2, c3 = c->c3;
    const double ff[7] = {c->ff0, c->ff1, c->ff2, c->ff3, c->ff4, c->ff5, c->ff6};
    const double o0[7] = {c->o0_0, c->o0_1, c->o0_2, c->o0_3, c->o0_4, c->o0_5, c->o0_6};
    const double o1[7] = {c->o1_0, c->o1_1, c->o1_2, c->o1_3, c->o1_4, c->o1_5, c->o1_6};

    double hv1[7], q0[7], q1[7], hp0_2[7], hp1_2[7];
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, ff, hv1);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, o0, q0);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, o1, q1);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, q0, hp0_2);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, q1, hp1_2);

    const double dv1_b0 = ff[0] * b0;
    const double dv2_y0 = hv1[0] * b0, dv2_y1 = ff[0] * b0;
    const double dp0_y0 = hp0_2[0] * b0, dp0_y1 = q0[0] * b0, dp0_y2 = o0[0] * b0;
    const double dp1_y0 = hp1_2[0] * b0, dp1_y1 = q1[0] * b0, dp1_y2 = o1[0] * b0;

    __m128d s0_0 = _mm_setr_pd(slots[0].s0, slots[1].s0), s0_1 = _mm_setr_pd(slots[2].s0, slots[3].s0);
    __m128d s1_0 = _mm_setr_pd(slots[0].s1, slots[1].s1), s1_1 = _mm_setr_pd(slots[2].s1, slots[3].s1);
    __m128d s2_0 = _mm_setr_pd(slots[0].s2, slots[1].s2), s2_1 = _mm_setr_pd(slots[2].s2, slots[3].s2);
    __m128d s3_0 = _mm_setr_pd(slots[0].s3, slots[1].s3), s3_1 = _mm_setr_pd(slots[2].s3, slots[3].s3);
    __m128d s4_0 = _mm_setr_pd(slots[0].s4, slots[1].s4), s4_1 = _mm_setr_pd(slots[2].s4, slots[3].s4);
    __m128d s5_0 = _mm_setr_pd(slots[0].s5, slots[1].s5), s5_1 = _mm_setr_pd(slots[2].s5, slots[3].s5);
    __m128d s6_0 = _mm_setr_pd(slots[0].s6, slots[1].s6), s6_1 = _mm_setr_pd(slots[2].s6, slots[3].s6);
    __m128d isi_0 = _mm_setr_pd(slots[0].isi, slots[1].isi),   isi_1 = _mm_setr_pd(slots[2].isi, slots[3].isi);
    __m128d cst_0 = _mm_setr_pd(slots[0].cost, slots[1].cost), cst_1 = _mm_setr_pd(slots[2].cost, slots[3].cost);
    __m128i hst_0 = _mm_set_epi64x((int64_t)slots[1].hist, (int64_t)slots[0].hist);
    __m128i hst_1 = _mm_set_epi64x((int64_t)slots[3].hist, (int64_t)slots[2].hist);
    int curCount = *ioCurCount;
    __m128i act_0 = _mm_set_epi64x((curCount >= 2) ? -1LL : 0LL, -1LL);
    __m128i act_1 = _mm_set_epi64x((curCount >= 4) ? -1LL : 0LL, (curCount >= 3) ? -1LL : 0LL);

    double maxPeak = *ioPeakAmp;
    uint64_t rng0 = *ioRng0, rng1 = *ioRng1;

    const int effL = (L < 16) ? 16 : ((L > 28) ? 28 : ((L + 1) & ~1));
    const int shift2 = effL - 2;
    const __m128i tbMask2 = _mm_set1_epi64x((int64_t)(3ULL << shift2));
    const __m128i vShift2 = _mm_cvtsi32_si128(shift2);
    const double disc1 = 0.94, disc2 = 0.94 * 0.94;
    const __m128d vDisc1 = _mm_set1_pd(disc1), vDisc2 = _mm_set1_pd(disc2);
    const __m128d vOne = _mm_set1_pd(1.0), vNegOne = _mm_set1_pd(-1.0), vZero = _mm_setzero_pd();
    const __m128d vInfKey = _mm_set1_pd(1.0e300);
    const __m128i vClear4 = _mm_set1_epi64x((int64_t)(~15ULL));
    const __m128i idNN_0 = _mm_set_epi64x(4LL, 0LL),   idNP_0 = _mm_set_epi64x(5LL, 1LL);
    const __m128i idPN_0 = _mm_set_epi64x(6LL, 2LL),   idPP_0 = _mm_set_epi64x(7LL, 3LL);
    const __m128i idNN_1 = _mm_set_epi64x(12LL, 8LL),  idNP_1 = _mm_set_epi64x(13LL, 9LL);
    const __m128i idPN_1 = _mm_set_epi64x(14LL, 10LL), idPP_1 = _mm_set_epi64x(15LL, 11LL);
    const __m128i byteBase = _mm_setr_epi8(0,1,2,3,4,5,6,7, 0,1,2,3,4,5,6,7);
    const __m128i bcastLo8 = _mm_setr_epi8(0,0,0,0,0,0,0,0, 8,8,8,8,8,8,8,8);

    for (int byteIdx = 0; byteIdx < byteCount; byteIdx++) {
        uint8_t packedByte = 0;
        for (int pairPos = 0; pairPos < 4; pairPos++) {
            int sampleIdx = (byteIdx << 3) + (pairPos << 1);
            double u0 = inputSamples[sampleIdx];
            double u1 = inputSamples[sampleIdx + 1];
            double u2 = (sampleIdx + 2 < sampleCount) ? inputSamples[sampleIdx + 2] : tailNextSample;

            uint64_t r0a = rng0 + rng1, x0a = rng1 ^ rng0;
            rng0 = ((rng0 << 24) | (rng0 >> 40)) ^ x0a ^ (x0a << 16); rng1 = (x0a << 37) | (x0a >> 27);
            uint64_t r0b = rng0 + rng1, x0b = rng1 ^ rng0;
            rng0 = ((rng0 << 24) | (rng0 >> 40)) ^ x0b ^ (x0b << 16); rng1 = (x0b << 37) | (x0b >> 27);
            uint64_t r1a = rng0 + rng1, x1a = rng1 ^ rng0;
            rng0 = ((rng0 << 24) | (rng0 >> 40)) ^ x1a ^ (x1a << 16); rng1 = (x1a << 37) | (x1a >> 27);
            uint64_t r1b = rng0 + rng1, x1b = rng1 ^ rng0;
            rng0 = ((rng0 << 24) | (rng0 >> 40)) ^ x1b ^ (x1b << 16); rng1 = (x1b << 37) | (x1b >> 27);
            double d0 = (ditherAmp > 0.0) ? ((((double)(r0a >> 11) * 0x1.0p-53 - 0.5) + ((double)(r0b >> 11) * 0x1.0p-53 - 0.5)) * ditherAmp) : 0.0;
            double d1 = (ditherAmp > 0.0) ? ((((double)(r1a >> 11) * 0x1.0p-53 - 0.5) + ((double)(r1b >> 11) * 0x1.0p-53 - 0.5)) * ditherAmp) : 0.0;

            __m128d mh0 = _mm_max_pd(_mm_max_pd(amr_sse42_abs_pd(s3_0), amr_sse42_abs_pd(s4_0)),
                                     _mm_max_pd(amr_sse42_abs_pd(s5_0), amr_sse42_abs_pd(s6_0)));
            __m128d mh1 = _mm_max_pd(_mm_max_pd(amr_sse42_abs_pd(s3_1), amr_sse42_abs_pd(s4_1)),
                                     _mm_max_pd(amr_sse42_abs_pd(s5_1), amr_sse42_abs_pd(s6_1)));
            __m128d pk0 = _mm_max_pd(_mm_max_pd(_mm_max_pd(amr_sse42_abs_pd(s0_0), amr_sse42_abs_pd(s1_0)), amr_sse42_abs_pd(s2_0)), mh0);
            __m128d pk1 = _mm_max_pd(_mm_max_pd(_mm_max_pd(amr_sse42_abs_pd(s0_1), amr_sse42_abs_pd(s1_1)), amr_sse42_abs_pd(s2_1)), mh1);
            __m128d pkM = _mm_max_pd(pk0, pk1);
            __m128d mhM = _mm_max_pd(mh0, mh1);
            double maxPk = _mm_cvtsd_f64(_mm_max_sd(pkM, _mm_unpackhi_pd(pkM, pkM)));
            double maxHi = _mm_cvtsd_f64(_mm_max_sd(mhM, _mm_unpackhi_pd(mhM, mhM)));

            if (__builtin_expect(maxPk <= 1.18 && maxHi <= 1.13 && ((fabs(u0) <= 0.88 && fabs(u1) <= 0.88) || (maxPk <= 0.82 && fabs(u0) <= 0.97 && fabs(u1) <= 0.97)), 1)) {
                __m128d t0_0 = _mm_add_pd(s0_0, _mm_set1_pd(b0 * u0)), t0_1 = _mm_add_pd(s0_1, _mm_set1_pd(b0 * u0));
                __m128d t1_0 = AMR_SSE_MLS(AMR_SSE_MLA(s1_0, s0_0, _mm_set1_pd(a1)), s2_0, _mm_set1_pd(g1));
                __m128d t1_1 = AMR_SSE_MLS(AMR_SSE_MLA(s1_1, s0_1, _mm_set1_pd(a1)), s2_1, _mm_set1_pd(g1));
                __m128d t2_0 = AMR_SSE_MLA(s2_0, t1_0, _mm_set1_pd(c1)), t2_1 = AMR_SSE_MLA(s2_1, t1_1, _mm_set1_pd(c1));
                __m128d t3_0 = AMR_SSE_MLS(AMR_SSE_MLA(s3_0, s2_0, _mm_set1_pd(a2)), s4_0, _mm_set1_pd(g2));
                __m128d t3_1 = AMR_SSE_MLS(AMR_SSE_MLA(s3_1, s2_1, _mm_set1_pd(a2)), s4_1, _mm_set1_pd(g2));
                __m128d t4_0 = AMR_SSE_MLA(s4_0, t3_0, _mm_set1_pd(c2)), t4_1 = AMR_SSE_MLA(s4_1, t3_1, _mm_set1_pd(c2));
                __m128d t5_0 = AMR_SSE_MLS(AMR_SSE_MLA(s5_0, s4_0, _mm_set1_pd(a3)), s6_0, _mm_set1_pd(g3));
                __m128d t5_1 = AMR_SSE_MLS(AMR_SSE_MLA(s5_1, s4_1, _mm_set1_pd(a3)), s6_1, _mm_set1_pd(g3));
                __m128d t6_0 = AMR_SSE_MLA(s6_0, t5_0, _mm_set1_pd(c3)), t6_1 = AMR_SSE_MLA(s6_1, t5_1, _mm_set1_pd(c3));

                __m128d r0m_0 = _mm_add_pd(t0_0, _mm_set1_pd(b0 * u1)), r0m_1 = _mm_add_pd(t0_1, _mm_set1_pd(b0 * u1));
                __m128d r1m_0 = AMR_SSE_MLS(AMR_SSE_MLA(t1_0, t0_0, _mm_set1_pd(a1)), t2_0, _mm_set1_pd(g1));
                __m128d r1m_1 = AMR_SSE_MLS(AMR_SSE_MLA(t1_1, t0_1, _mm_set1_pd(a1)), t2_1, _mm_set1_pd(g1));
                __m128d r2m_0 = AMR_SSE_MLA(t2_0, r1m_0, _mm_set1_pd(c1)), r2m_1 = AMR_SSE_MLA(t2_1, r1m_1, _mm_set1_pd(c1));
                __m128d r3_0  = AMR_SSE_MLS(AMR_SSE_MLA(t3_0, t2_0, _mm_set1_pd(a2)), t4_0, _mm_set1_pd(g2));
                __m128d r3_1  = AMR_SSE_MLS(AMR_SSE_MLA(t3_1, t2_1, _mm_set1_pd(a2)), t4_1, _mm_set1_pd(g2));
                __m128d r4_0  = AMR_SSE_MLA(t4_0, r3_0, _mm_set1_pd(c2)), r4_1 = AMR_SSE_MLA(t4_1, r3_1, _mm_set1_pd(c2));
                __m128d r5_0  = AMR_SSE_MLS(AMR_SSE_MLA(t5_0, t4_0, _mm_set1_pd(a3)), t6_0, _mm_set1_pd(g3));
                __m128d r5_1  = AMR_SSE_MLS(AMR_SSE_MLA(t5_1, t4_1, _mm_set1_pd(a3)), t6_1, _mm_set1_pd(g3));
                __m128d r6_0  = AMR_SSE_MLA(t6_0, r5_0, _mm_set1_pd(c3)), r6_1 = AMR_SSE_MLA(t6_1, r5_1, _mm_set1_pd(c3));

                __m128d bV0 = _mm_set1_pd(u0 + d0), bV1 = _mm_set1_pd(u1 + d1), bV2 = _mm_set1_pd(u2);
                __m128d bP0 = _mm_set1_pd(o0[0]*b0*u2), bP1 = _mm_set1_pd(o1[0]*b0*u2);

                __m128d v0_0  = AMR_DOT7_SSE42(bV0, s0_0, s1_0, s2_0, s3_0, s4_0, s5_0, s6_0, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                __m128d v0_1  = AMR_DOT7_SSE42(bV0, s0_1, s1_1, s2_1, s3_1, s4_1, s5_1, s6_1, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                __m128d v1M_0 = AMR_DOT7_SSE42(bV1, t0_0, t1_0, t2_0, t3_0, t4_0, t5_0, t6_0, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                __m128d v1M_1 = AMR_DOT7_SSE42(bV1, t0_1, t1_1, t2_1, t3_1, t4_1, t5_1, t6_1, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                __m128d v2M_0 = AMR_DOT7_SSE42(bV2, r0m_0, r1m_0, r2m_0, r3_0, r4_0, r5_0, r6_0, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                __m128d v2M_1 = AMR_DOT7_SSE42(bV2, r0m_1, r1m_1, r2m_1, r3_1, r4_1, r5_1, r6_1, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                __m128d p0M_0 = AMR_DOT7_SSE42(bP0, r0m_0, r1m_0, r2m_0, r3_0, r4_0, r5_0, r6_0, q0[0], q0[1], q0[2], q0[3], q0[4], q0[5], q0[6]);
                __m128d p0M_1 = AMR_DOT7_SSE42(bP0, r0m_1, r1m_1, r2m_1, r3_1, r4_1, r5_1, r6_1, q0[0], q0[1], q0[2], q0[3], q0[4], q0[5], q0[6]);
                __m128d p1M_0 = AMR_DOT7_SSE42(bP1, r0m_0, r1m_0, r2m_0, r3_0, r4_0, r5_0, r6_0, q1[0], q1[1], q1[2], q1[3], q1[4], q1[5], q1[6]);
                __m128d p1M_1 = AMR_DOT7_SSE42(bP1, r0m_1, r1m_1, r2m_1, r3_1, r4_1, r5_1, r6_1, q1[0], q1[1], q1[2], q1[3], q1[4], q1[5], q1[6]);

                __m128d dc2_0 = _mm_mul_pd(cst_0, vDisc2), dc2_1 = _mm_mul_pd(cst_1, vDisc2);
                __m128d iNN_0 = vZero, iNP_0 = vZero, iPN_0 = vZero, iPP_0 = vZero;
                __m128d iNN_1 = vZero, iNP_1 = vZero, iPN_1 = vZero, iPP_1 = vZero;
                int hasMicroIsi = 0;

                if (__builtin_expect(maxPk > 0.83, 0)) {
                    hasMicroIsi = 1;
                    __m128d vThr = _mm_set1_pd(c->softClipThreshold);
                    __m128d v24  = _mm_set1_pd(24.0);
                    #define AMR_BAR_SSE(T0,T1,T2,T3,T4,T5,T6, R0M,R1M,R2M,R3,R4,R5,R6, BNN,BNP,BPN,BPP) { \
                        __m128d shT = _mm_add_pd(_mm_add_pd(amr_sse42_ex2_v2(T1, vThr), amr_sse42_ex2_v2(T2, vThr)), \
                                                 _mm_add_pd(_mm_add_pd(amr_sse42_ex2_v2(T3, vThr), amr_sse42_ex2_v2(T4, vThr)), \
                                                            _mm_add_pd(amr_sse42_ex2_v2(T5, vThr), amr_sse42_ex2_v2(T6, vThr)))); \
                        __m128d shR = _mm_add_pd(_mm_add_pd(amr_sse42_ex2_v2(R3, vThr), amr_sse42_ex2_v2(R4, vThr)), \
                                                 _mm_add_pd(amr_sse42_ex2_v2(R5, vThr), amr_sse42_ex2_v2(R6, vThr))); \
                        __m128d baseB = AMR_SSE_MLA(shR, shT, vDisc1); \
                        __m128d b0N = _mm_add_pd(AMR_SSE_MLA(baseB, amr_sse42_ex2_v2(_mm_add_pd(T0, _mm_set1_pd(b0)), vThr), vDisc1), \
                                                 _mm_add_pd(amr_sse42_ex2_v2(_mm_add_pd(R1M, _mm_set1_pd(a1*b0)), vThr), \
                                                            amr_sse42_ex2_v2(_mm_add_pd(R2M, _mm_set1_pd(c1*a1*b0)), vThr))); \
                        __m128d b0P = _mm_add_pd(AMR_SSE_MLA(baseB, amr_sse42_ex2_v2(_mm_sub_pd(T0, _mm_set1_pd(b0)), vThr), vDisc1), \
                                                 _mm_add_pd(amr_sse42_ex2_v2(_mm_sub_pd(R1M, _mm_set1_pd(a1*b0)), vThr), \
                                                            amr_sse42_ex2_v2(_mm_sub_pd(R2M, _mm_set1_pd(c1*a1*b0)), vThr))); \
                        __m128d exR0m = amr_sse42_ex2_v2(R0M, vThr); \
                        BNN = _mm_mul_pd(_mm_add_pd(b0N, amr_sse42_ex2_v2(_mm_add_pd(R0M, _mm_set1_pd(2.0*b0)), vThr)), v24); \
                        BNP = _mm_mul_pd(_mm_add_pd(b0N, exR0m), v24); \
                        BPN = _mm_mul_pd(_mm_add_pd(b0P, exR0m), v24); \
                        BPP = _mm_mul_pd(_mm_add_pd(b0P, amr_sse42_ex2_v2(_mm_sub_pd(R0M, _mm_set1_pd(2.0*b0)), vThr)), v24); \
                    }
                    AMR_BAR_SSE(t0_0,t1_0,t2_0,t3_0,t4_0,t5_0,t6_0, r0m_0,r1m_0,r2m_0,r3_0,r4_0,r5_0,r6_0, iNN_0,iNP_0,iPN_0,iPP_0)
                    AMR_BAR_SSE(t0_1,t1_1,t2_1,t3_1,t4_1,t5_1,t6_1, r0m_1,r1m_1,r2m_1,r3_1,r4_1,r5_1,r6_1, iNN_1,iNP_1,iPN_1,iPP_1)
                    #undef AMR_BAR_SSE
                }

                __m128d minV0  = _mm_min_pd(amr_sse42_abs_pd(v0_0), amr_sse42_abs_pd(v0_1));
                __m128d minV1m = _mm_min_pd(amr_sse42_abs_pd(v1M_0), amr_sse42_abs_pd(v1M_1));
                double mV0  = _mm_cvtsd_f64(_mm_min_sd(minV0, _mm_unpackhi_pd(minV0, minV0)));
                double mV1m = _mm_cvtsd_f64(_mm_min_sd(minV1m, _mm_unpackhi_pd(minV1m, minV1m)));
                if (__builtin_expect(isiOn && (mV0 < 1.0e-4 || mV1m < (dv1_b0 + 1.0e-4)), 0)) {
                    double v0A[4], v1mA[4], mhA[4], iA[4];
                    uint64_t hA[4];
                    _mm_storeu_pd(&v0A[0], v0_0);   _mm_storeu_pd(&v0A[2], v0_1);
                    _mm_storeu_pd(&v1mA[0], v1M_0); _mm_storeu_pd(&v1mA[2], v1M_1);
                    _mm_storeu_pd(&mhA[0], mh0);    _mm_storeu_pd(&mhA[2], mh1);
                    _mm_storeu_pd(&iA[0], isi_0);   _mm_storeu_pd(&iA[2], isi_1);
                    _mm_storeu_si128((__m128i *)&hA[0], hst_0); _mm_storeu_si128((__m128i *)&hA[2], hst_1);
                    double dNN[4] = {0,0,0,0}, dNP[4] = {0,0,0,0}, dPN[4] = {0,0,0,0}, dPP[4] = {0,0,0,0};
                    for (int k = 0; k < 4; k++) {
                        double vv1N = v1mA[k] + dv1_b0, vv1P = v1mA[k] - dv1_b0;
                        if (fabs(v0A[k]) < 1.0e-4 || fabs(vv1N) < 1.0e-4 || fabs(vv1P) < 1.0e-4) {
                            hasMicroIsi = 1;
                            uint64_t bp1 = hA[k] & 1ULL, bp2 = (hA[k] >> 1) & 1ULL;
                            double p0N = disc1 * amr_sdm7_isi_micro_penalty(v0A[k], mhA[k], bp1, bp2, 0ULL, iA[k], c->isiLambda);
                            double p0P = disc1 * amr_sdm7_isi_micro_penalty(v0A[k], mhA[k], bp1, bp2, 1ULL, iA[k], c->isiLambda);
                            double iAfterN = 0.90 * iA[k] + ((bp1 != 0ULL) ? 0.10 : 0.0);
                            double iAfterP = 0.90 * iA[k] + ((bp1 != 1ULL) ? 0.10 : 0.0);
                            dNN[k] = p0N + amr_sdm7_isi_micro_penalty(vv1N, mhA[k], 0ULL, bp1, 0ULL, iAfterN, c->isiLambda);
                            dNP[k] = p0N + amr_sdm7_isi_micro_penalty(vv1N, mhA[k], 0ULL, bp1, 1ULL, iAfterN, c->isiLambda);
                            dPN[k] = p0P + amr_sdm7_isi_micro_penalty(vv1P, mhA[k], 1ULL, bp1, 0ULL, iAfterP, c->isiLambda);
                            dPP[k] = p0P + amr_sdm7_isi_micro_penalty(vv1P, mhA[k], 1ULL, bp1, 1ULL, iAfterP, c->isiLambda);
                        }
                    }
                    if (hasMicroIsi) {
                        iNN_0 = _mm_add_pd(iNN_0, _mm_loadu_pd(&dNN[0])); iNN_1 = _mm_add_pd(iNN_1, _mm_loadu_pd(&dNN[2]));
                        iNP_0 = _mm_add_pd(iNP_0, _mm_loadu_pd(&dNP[0])); iNP_1 = _mm_add_pd(iNP_1, _mm_loadu_pd(&dNP[2]));
                        iPN_0 = _mm_add_pd(iPN_0, _mm_loadu_pd(&dPN[0])); iPN_1 = _mm_add_pd(iPN_1, _mm_loadu_pd(&dPN[2]));
                        iPP_0 = _mm_add_pd(iPP_0, _mm_loadu_pd(&dPP[0])); iPP_1 = _mm_add_pd(iPP_1, _mm_loadu_pd(&dPP[2]));
                    }
                }

                #define AMR_EVAL_GRP4_SSE(V0G, V1MG, V2MG, P0MG, P1MG, DC2G, INN, INP, IPN, IPP, ACTG, IDNN, IDNP, IDPN, IDPP, GNN, GNP, GPN, GPP, PBEST, PSEC) \
                    __m128d e0n_##PBEST = _mm_add_pd(V0G, vOne), e0p_##PBEST = _mm_sub_pd(V0G, vOne); \
                    __m128d g0n_##PBEST = AMR_SSE_MLA(DC2G, _mm_mul_pd(e0n_##PBEST, e0n_##PBEST), vDisc1); \
                    __m128d g0p_##PBEST = AMR_SSE_MLA(DC2G, _mm_mul_pd(e0p_##PBEST, e0p_##PBEST), vDisc1); \
                    __m128d v1n_##PBEST = _mm_add_pd(V1MG, _mm_set1_pd(dv1_b0)), v1p_##PBEST = _mm_sub_pd(V1MG, _mm_set1_pd(dv1_b0)); \
                    __m128d e1nn_##PBEST = _mm_add_pd(v1n_##PBEST, vOne), e1np_##PBEST = _mm_sub_pd(v1n_##PBEST, vOne); \
                    __m128d e1pn_##PBEST = _mm_add_pd(v1p_##PBEST, vOne), e1pp_##PBEST = _mm_sub_pd(v1p_##PBEST, vOne); \
                    __m128d GNN = _mm_add_pd(AMR_SSE_MLA(g0n_##PBEST, e1nn_##PBEST, e1nn_##PBEST), INN); \
                    __m128d GNP = _mm_add_pd(AMR_SSE_MLA(g0n_##PBEST, e1np_##PBEST, e1np_##PBEST), INP); \
                    __m128d GPN = _mm_add_pd(AMR_SSE_MLA(g0p_##PBEST, e1pn_##PBEST, e1pn_##PBEST), IPN); \
                    __m128d GPP = _mm_add_pd(AMR_SSE_MLA(g0p_##PBEST, e1pp_##PBEST, e1pp_##PBEST), IPP); \
                    __m128d actD_##PBEST = _mm_castsi128_pd(ACTG); \
                    __m128d knn_##PBEST, knp_##PBEST, kpn_##PBEST, kpp_##PBEST; \
                    { \
                        __m128d v2 = _mm_add_pd(V2MG, _mm_set1_pd(dv2_y0 + dv2_y1)); \
                        __m128d y2 = _mm_blendv_pd(vNegOne, vOne, _mm_cmpge_pd(v2, vZero)); \
                        __m128d e2 = _mm_sub_pd(v2, y2); \
                        __m128d p0 = AMR_SSE_MLS(_mm_add_pd(P0MG, _mm_set1_pd(dp0_y0 + dp0_y1)), y2, _mm_set1_pd(dp0_y2)); \
                        __m128d p1 = AMR_SSE_MLS(_mm_add_pd(P1MG, _mm_set1_pd(dp1_y0 + dp1_y1)), y2, _mm_set1_pd(dp1_y2)); \
                        __m128d f  = AMR_SSE_MLA(AMR_SSE_MLA(GNN, _mm_mul_pd(e2, e2), _mm_set1_pd(0.85)), AMR_SSE_MLA(_mm_mul_pd(p0, p0), p1, p1), _mm_set1_pd(0.25)); \
                        knn_##PBEST = _mm_blendv_pd(vInfKey, _mm_castsi128_pd(_mm_or_si128(_mm_and_si128(_mm_castpd_si128(_mm_add_pd(f, vOne)), vClear4), IDNN)), actD_##PBEST); \
                    } \
                    { \
                        __m128d v2 = _mm_add_pd(V2MG, _mm_set1_pd(dv2_y0 - dv2_y1)); \
                        __m128d y2 = _mm_blendv_pd(vNegOne, vOne, _mm_cmpge_pd(v2, vZero)); \
                        __m128d e2 = _mm_sub_pd(v2, y2); \
                        __m128d p0 = AMR_SSE_MLS(_mm_add_pd(P0MG, _mm_set1_pd(dp0_y0 - dp0_y1)), y2, _mm_set1_pd(dp0_y2)); \
                        __m128d p1 = AMR_SSE_MLS(_mm_add_pd(P1MG, _mm_set1_pd(dp1_y0 - dp1_y1)), y2, _mm_set1_pd(dp1_y2)); \
                        __m128d f  = AMR_SSE_MLA(AMR_SSE_MLA(GNP, _mm_mul_pd(e2, e2), _mm_set1_pd(0.85)), AMR_SSE_MLA(_mm_mul_pd(p0, p0), p1, p1), _mm_set1_pd(0.25)); \
                        knp_##PBEST = _mm_blendv_pd(vInfKey, _mm_castsi128_pd(_mm_or_si128(_mm_and_si128(_mm_castpd_si128(_mm_add_pd(f, vOne)), vClear4), IDNP)), actD_##PBEST); \
                    } \
                    { \
                        __m128d v2 = _mm_add_pd(V2MG, _mm_set1_pd(-dv2_y0 + dv2_y1)); \
                        __m128d y2 = _mm_blendv_pd(vNegOne, vOne, _mm_cmpge_pd(v2, vZero)); \
                        __m128d e2 = _mm_sub_pd(v2, y2); \
                        __m128d p0 = AMR_SSE_MLS(_mm_add_pd(P0MG, _mm_set1_pd(-dp0_y0 + dp0_y1)), y2, _mm_set1_pd(dp0_y2)); \
                        __m128d p1 = AMR_SSE_MLS(_mm_add_pd(P1MG, _mm_set1_pd(-dp1_y0 + dp1_y1)), y2, _mm_set1_pd(dp1_y2)); \
                        __m128d f  = AMR_SSE_MLA(AMR_SSE_MLA(GPN, _mm_mul_pd(e2, e2), _mm_set1_pd(0.85)), AMR_SSE_MLA(_mm_mul_pd(p0, p0), p1, p1), _mm_set1_pd(0.25)); \
                        kpn_##PBEST = _mm_blendv_pd(vInfKey, _mm_castsi128_pd(_mm_or_si128(_mm_and_si128(_mm_castpd_si128(_mm_add_pd(f, vOne)), vClear4), IDPN)), actD_##PBEST); \
                    } \
                    { \
                        __m128d v2 = _mm_add_pd(V2MG, _mm_set1_pd(-dv2_y0 - dv2_y1)); \
                        __m128d y2 = _mm_blendv_pd(vNegOne, vOne, _mm_cmpge_pd(v2, vZero)); \
                        __m128d e2 = _mm_sub_pd(v2, y2); \
                        __m128d p0 = AMR_SSE_MLS(_mm_add_pd(P0MG, _mm_set1_pd(-dp0_y0 - dp0_y1)), y2, _mm_set1_pd(dp0_y2)); \
                        __m128d p1 = AMR_SSE_MLS(_mm_add_pd(P1MG, _mm_set1_pd(-dp1_y0 - dp1_y1)), y2, _mm_set1_pd(dp1_y2)); \
                        __m128d f  = AMR_SSE_MLA(AMR_SSE_MLA(GPP, _mm_mul_pd(e2, e2), _mm_set1_pd(0.85)), AMR_SSE_MLA(_mm_mul_pd(p0, p0), p1, p1), _mm_set1_pd(0.25)); \
                        kpp_##PBEST = _mm_blendv_pd(vInfKey, _mm_castsi128_pd(_mm_or_si128(_mm_and_si128(_mm_castpd_si128(_mm_add_pd(f, vOne)), vClear4), IDPP)), actD_##PBEST); \
                    } \
                    __m128d alo_##PBEST = _mm_min_pd(knn_##PBEST, knp_##PBEST), ahi_##PBEST = _mm_max_pd(knn_##PBEST, knp_##PBEST); \
                    __m128d blo_##PBEST = _mm_min_pd(kpn_##PBEST, kpp_##PBEST), bhi_##PBEST = _mm_max_pd(kpn_##PBEST, kpp_##PBEST); \
                    __m128d PBEST = _mm_min_pd(alo_##PBEST, blo_##PBEST); \
                    __m128d PSEC  = _mm_min_pd(_mm_max_pd(alo_##PBEST, blo_##PBEST), _mm_min_pd(ahi_##PBEST, bhi_##PBEST));

                AMR_EVAL_GRP4_SSE(v0_0, v1M_0, v2M_0, p0M_0, p1M_0, dc2_0, iNN_0, iNP_0, iPN_0, iPP_0, act_0, idNN_0, idNP_0, idPN_0, idPP_0, gNN_0, gNP_0, gPN_0, gPP_0, lo_0, hi_0)
                AMR_EVAL_GRP4_SSE(v0_1, v1M_1, v2M_1, p0M_1, p1M_1, dc2_1, iNN_1, iNP_1, iPN_1, iPP_1, act_1, idNN_1, idNP_1, idPN_1, idPP_1, gNN_1, gNP_1, gPN_1, gPP_1, lo_1, hi_1)
                #undef AMR_EVAL_GRP4_SSE

                __m128d m01     = _mm_min_pd(lo_0, lo_1);
                __m128d bestKey = _mm_min_pd(m01, _mm_shuffle_pd(m01, m01, 0x1));
                __m128i bestP   = _mm_srli_epi64(_mm_and_si128(_mm_castpd_si128(bestKey), _mm_set1_epi64x(15LL)), 2);
                __m128i bpSub   = _mm_and_si128(bestP, _mm_set1_epi64x(1LL));
                __m128i bpMask  = _mm_add_epi8(_mm_slli_epi16(_mm_shuffle_epi8(bpSub, bcastLo8), 3), byteBase);
                __m128i bpHiSel = _mm_cmpgt_epi64(bestP, _mm_set1_epi64x(1LL));
                __m128i bestHst = _mm_castpd_si128(_mm_blendv_pd(
                    _mm_castsi128_pd(_mm_shuffle_epi8(hst_0, bpMask)),
                    _mm_castsi128_pd(_mm_shuffle_epi8(hst_1, bpMask)),
                    _mm_castsi128_pd(bpHiSel)
                ));
                uint64_t comm2 = (uint64_t)_mm_cvtsi128_si64(_mm_srl_epi64(bestHst, vShift2)) & 3ULL;
                packedByte = (uint8_t)((packedByte << 2) | (uint8_t)comm2);

                __m128i commMasked = _mm_and_si128(bestHst, tbMask2);
                __m128d valD_0 = _mm_castsi128_pd(_mm_and_si128(act_0, _mm_cmpeq_epi64(_mm_and_si128(hst_0, tbMask2), commMasked)));
                __m128d valD_1 = _mm_castsi128_pd(_mm_and_si128(act_1, _mm_cmpeq_epi64(_mm_and_si128(hst_1, tbMask2), commMasked)));
                lo_0 = _mm_blendv_pd(vInfKey, lo_0, valD_0); hi_0 = _mm_blendv_pd(vInfKey, hi_0, valD_0);
                lo_1 = _mm_blendv_pd(vInfKey, lo_1, valD_1); hi_1 = _mm_blendv_pd(vInfKey, hi_1, valD_1);

                __m128d p0p  = _mm_unpacklo_pd(lo_0, hi_0), p1r = _mm_unpackhi_pd(hi_0, lo_0);
                __m128d mAl  = _mm_min_pd(p0p, p1r),        mAh = _mm_max_pd(p0p, p1r);
                __m128d mAls = _mm_shuffle_pd(mAl, mAl, 1), mAhs = _mm_shuffle_pd(mAh, mAh, 1);
                __m128d A_lo = _mm_unpacklo_pd(_mm_min_pd(mAl, mAls), _mm_max_pd(mAl, mAls));
                __m128d A_hi = _mm_unpacklo_pd(_mm_min_pd(mAh, mAhs), _mm_max_pd(mAh, mAhs));

                __m128d p2p  = _mm_unpacklo_pd(lo_1, hi_1), p3r = _mm_unpackhi_pd(hi_1, lo_1);
                __m128d mBl  = _mm_min_pd(p2p, p3r),        mBh = _mm_max_pd(p2p, p3r);
                __m128d mBls = _mm_shuffle_pd(mBl, mBl, 1), mBhs = _mm_shuffle_pd(mBh, mBh, 1);
                __m128d B_lo = _mm_unpacklo_pd(_mm_min_pd(mBl, mBls), _mm_max_pd(mBl, mBls));
                __m128d B_hi = _mm_unpacklo_pd(_mm_min_pd(mBh, mBhs), _mm_max_pd(mBh, mBhs));

                __m128d m4_0 = _mm_min_pd(A_lo, _mm_shuffle_pd(B_hi, B_hi, 1));
                __m128d m4_1 = _mm_min_pd(A_hi, _mm_shuffle_pd(B_lo, B_lo, 1));
                __m128d b2_0 = _mm_min_pd(m4_0, m4_1), b2_1 = _mm_max_pd(m4_0, m4_1);
                __m128d b2_0s = _mm_shuffle_pd(b2_0, b2_0, 1), b2_1s = _mm_shuffle_pd(b2_1, b2_1, 1);
                __m128d win_0 = _mm_unpacklo_pd(_mm_min_pd(b2_0, b2_0s), _mm_max_pd(b2_0, b2_0s));
                __m128d win_1 = _mm_unpacklo_pd(_mm_min_pd(b2_1, b2_1s), _mm_max_pd(b2_1, b2_1s));

                __m128d actD0 = _mm_cmplt_pd(win_0, vInfKey);
                __m128d actD1 = _mm_cmplt_pd(win_1, vInfKey);
                act_0 = _mm_castpd_si128(actD0);
                act_1 = _mm_castpd_si128(actD1);
                win_0 = _mm_blendv_pd(bestKey, win_0, actD0);
                win_1 = _mm_blendv_pd(bestKey, win_1, actD1);

                __m128i cIdx_0 = _mm_and_si128(_mm_castpd_si128(win_0), _mm_set1_epi64x(15LL));
                __m128i cIdx_1 = _mm_and_si128(_mm_castpd_si128(win_1), _mm_set1_epi64x(15LL));
                __m128i pIdx_0 = _mm_srli_epi64(cIdx_0, 2), pIdx_1 = _mm_srli_epi64(cIdx_1, 2);
                __m128i br2_0  = _mm_and_si128(cIdx_0, _mm_set1_epi64x(3LL)), br2_1 = _mm_and_si128(cIdx_1, _mm_set1_epi64x(3LL));
                __m128i b0_0   = _mm_srli_epi64(br2_0, 1), b0_1 = _mm_srli_epi64(br2_1, 1);
                __m128i b1_0   = _mm_and_si128(br2_0, _mm_set1_epi64x(1LL)), b1_1 = _mm_and_si128(br2_1, _mm_set1_epi64x(1LL));

                __m128i sub0 = _mm_and_si128(pIdx_0, _mm_set1_epi64x(1LL));
                __m128i sub1 = _mm_and_si128(pIdx_1, _mm_set1_epi64x(1LL));
                __m128i pm_0 = _mm_add_epi8(_mm_slli_epi16(_mm_shuffle_epi8(sub0, bcastLo8), 3), byteBase);
                __m128i pm_1 = _mm_add_epi8(_mm_slli_epi16(_mm_shuffle_epi8(sub1, bcastLo8), 3), byteBase);
                __m128d hiS0 = _mm_castsi128_pd(_mm_cmpgt_epi64(pIdx_0, _mm_set1_epi64x(1LL)));
                __m128d hiS1 = _mm_castsi128_pd(_mm_cmpgt_epi64(pIdx_1, _mm_set1_epi64x(1LL)));

                #define AMR_SSE_PERM4(DST0, DST1, SRC0, SRC1) do { \
                    __m128i sA = _mm_castpd_si128(SRC0), sB = _mm_castpd_si128(SRC1); \
                    DST0 = _mm_blendv_pd(_mm_castsi128_pd(_mm_shuffle_epi8(sA, pm_0)), _mm_castsi128_pd(_mm_shuffle_epi8(sB, pm_0)), hiS0); \
                    DST1 = _mm_blendv_pd(_mm_castsi128_pd(_mm_shuffle_epi8(sA, pm_1)), _mm_castsi128_pd(_mm_shuffle_epi8(sB, pm_1)), hiS1); \
                } while (0)

                __m128d wr0_0, wr0_1, wr1_0, wr1_1, wr2_0, wr2_1;
                AMR_SSE_PERM4(wr0_0, wr0_1, r0m_0, r0m_1);
                AMR_SSE_PERM4(wr1_0, wr1_1, r1m_0, r1m_1);
                AMR_SSE_PERM4(wr2_0, wr2_1, r2m_0, r2m_1);
                AMR_SSE_PERM4(s3_0, s3_1, r3_0, r3_1);
                AMR_SSE_PERM4(s4_0, s4_1, r4_0, r4_1);
                AMR_SSE_PERM4(s5_0, s5_1, r5_0, r5_1);
                AMR_SSE_PERM4(s6_0, s6_1, r6_0, r6_1);
                AMR_SSE_PERM4(isi_0, isi_1, isi_0, isi_1);

                __m128i ph_0 = _mm_castpd_si128(_mm_blendv_pd(_mm_castsi128_pd(_mm_shuffle_epi8(hst_0, pm_0)),
                                                              _mm_castsi128_pd(_mm_shuffle_epi8(hst_1, pm_0)), hiS0));
                __m128i ph_1 = _mm_castpd_si128(_mm_blendv_pd(_mm_castsi128_pd(_mm_shuffle_epi8(hst_0, pm_1)),
                                                              _mm_castsi128_pd(_mm_shuffle_epi8(hst_1, pm_1)), hiS1));

                __m128d mB0_0 = _mm_castsi128_pd(_mm_cmpeq_epi64(b0_0, _mm_set1_epi64x(1LL)));
                __m128d mB0_1 = _mm_castsi128_pd(_mm_cmpeq_epi64(b0_1, _mm_set1_epi64x(1LL)));
                __m128d mB1_0 = _mm_castsi128_pd(_mm_cmpeq_epi64(b1_0, _mm_set1_epi64x(1LL)));
                __m128d mB1_1 = _mm_castsi128_pd(_mm_cmpeq_epi64(b1_1, _mm_set1_epi64x(1LL)));
                __m128d y0f_0 = _mm_blendv_pd(vNegOne, vOne, mB0_0), y0f_1 = _mm_blendv_pd(vNegOne, vOne, mB0_1);
                __m128d y1f_0 = _mm_blendv_pd(vNegOne, vOne, mB1_0), y1f_1 = _mm_blendv_pd(vNegOne, vOne, mB1_1);

                s0_0 = AMR_SSE_MLS(wr0_0, _mm_add_pd(y0f_0, y1f_0), _mm_set1_pd(b0));
                s0_1 = AMR_SSE_MLS(wr0_1, _mm_add_pd(y0f_1, y1f_1), _mm_set1_pd(b0));
                s1_0 = AMR_SSE_MLS(wr1_0, y0f_0, _mm_set1_pd(a1 * b0));
                s1_1 = AMR_SSE_MLS(wr1_1, y0f_1, _mm_set1_pd(a1 * b0));
                s2_0 = AMR_SSE_MLS(wr2_0, y0f_0, _mm_set1_pd(c1 * a1 * b0));
                s2_1 = AMR_SSE_MLS(wr2_1, y0f_1, _mm_set1_pd(c1 * a1 * b0));
                if (__builtin_expect(maxPk > 0.94, 0)) {
                    s0_0 = amr_sse42_soft_ceiling_v2(s0_0); s0_1 = amr_sse42_soft_ceiling_v2(s0_1);
                    s1_0 = amr_sse42_soft_ceiling_v2(s1_0); s1_1 = amr_sse42_soft_ceiling_v2(s1_1);
                    s2_0 = amr_sse42_soft_ceiling_v2(s2_0); s2_1 = amr_sse42_soft_ceiling_v2(s2_1);
                    s3_0 = amr_sse42_soft_ceiling_v2(s3_0); s3_1 = amr_sse42_soft_ceiling_v2(s3_1);
                    s4_0 = amr_sse42_soft_ceiling_v2(s4_0); s4_1 = amr_sse42_soft_ceiling_v2(s4_1);
                    s5_0 = amr_sse42_soft_ceiling_v2(s5_0); s5_1 = amr_sse42_soft_ceiling_v2(s5_1);
                    s6_0 = amr_sse42_soft_ceiling_v2(s6_0); s6_1 = amr_sse42_soft_ceiling_v2(s6_1);
                }

                __m128d wg_0, wg_1;
                if (__builtin_expect(!hasMicroIsi, 1)) {
                    __m128d wv0_0, wv0_1, wv1m_0, wv1m_1, wdc_0, wdc_1;
                    AMR_SSE_PERM4(wv0_0, wv0_1, v0_0, v0_1);
                    AMR_SSE_PERM4(wv1m_0, wv1m_1, v1M_0, v1M_1);
                    AMR_SSE_PERM4(wdc_0, wdc_1, dc2_0, dc2_1);
                    __m128d we0_0 = _mm_sub_pd(wv0_0, y0f_0), we0_1 = _mm_sub_pd(wv0_1, y0f_1);
                    __m128d we1_0 = _mm_sub_pd(AMR_SSE_MLS(wv1m_0, y0f_0, _mm_set1_pd(dv1_b0)), y1f_0);
                    __m128d we1_1 = _mm_sub_pd(AMR_SSE_MLS(wv1m_1, y0f_1, _mm_set1_pd(dv1_b0)), y1f_1);
                    wg_0 = AMR_SSE_MLA(AMR_SSE_MLA(wdc_0, _mm_mul_pd(we0_0, we0_0), vDisc1), we1_0, we1_0);
                    wg_1 = AMR_SSE_MLA(AMR_SSE_MLA(wdc_1, _mm_mul_pd(we0_1, we0_1), vDisc1), we1_1, we1_1);
                } else {
                    __m128d pgNN_0, pgNN_1, pgNP_0, pgNP_1, pgPN_0, pgPN_1, pgPP_0, pgPP_1;
                    AMR_SSE_PERM4(pgNN_0, pgNN_1, gNN_0, gNN_1);
                    AMR_SSE_PERM4(pgNP_0, pgNP_1, gNP_0, gNP_1);
                    AMR_SSE_PERM4(pgPN_0, pgPN_1, gPN_0, gPN_1);
                    AMR_SSE_PERM4(pgPP_0, pgPP_1, gPP_0, gPP_1);
                    wg_0 = _mm_blendv_pd(_mm_blendv_pd(pgNN_0, pgNP_0, mB1_0), _mm_blendv_pd(pgPN_0, pgPP_0, mB1_0), mB0_0);
                    wg_1 = _mm_blendv_pd(_mm_blendv_pd(pgNN_1, pgNP_1, mB1_1), _mm_blendv_pd(pgPN_1, pgPP_1, mB1_1), mB0_1);
                }
                #undef AMR_SSE_PERM4

                __m128d minG2 = _mm_min_pd(_mm_blendv_pd(vInfKey, wg_0, actD0), _mm_blendv_pd(vInfKey, wg_1, actD1));
                __m128d minGV = _mm_min_pd(minG2, _mm_shuffle_pd(minG2, minG2, 0x1));
                cst_0 = _mm_max_pd(vZero, _mm_sub_pd(wg_0, minGV));
                cst_1 = _mm_max_pd(vZero, _mm_sub_pd(wg_1, minGV));

                __m128i pb_0 = _mm_and_si128(ph_0, _mm_set1_epi64x(1LL)), pb_1 = _mm_and_si128(ph_1, _mm_set1_epi64x(1LL));
                __m128d c010 = _mm_set1_pd(0.10), c090 = _mm_set1_pd(0.90);
                isi_0 = _mm_add_pd(_mm_mul_pd(isi_0, c090), _mm_blendv_pd(c010, vZero, _mm_castsi128_pd(_mm_cmpeq_epi64(pb_0, b0_0))));
                isi_0 = _mm_add_pd(_mm_mul_pd(isi_0, c090), _mm_blendv_pd(c010, vZero, _mm_castsi128_pd(_mm_cmpeq_epi64(b0_0, b1_0))));
                isi_1 = _mm_add_pd(_mm_mul_pd(isi_1, c090), _mm_blendv_pd(c010, vZero, _mm_castsi128_pd(_mm_cmpeq_epi64(pb_1, b0_1))));
                isi_1 = _mm_add_pd(_mm_mul_pd(isi_1, c090), _mm_blendv_pd(c010, vZero, _mm_castsi128_pd(_mm_cmpeq_epi64(b0_1, b1_1))));
                hst_0 = _mm_or_si128(_mm_slli_epi64(ph_0, 2), br2_0);
                hst_1 = _mm_or_si128(_mm_slli_epi64(ph_1, 2), br2_1);
            } else {
                double ps[7][4], pIsi[4], pCst[4];
                uint64_t pHst[4], actArr[4];
                _mm_storeu_pd(&ps[0][0], s0_0); _mm_storeu_pd(&ps[0][2], s0_1);
                _mm_storeu_pd(&ps[1][0], s1_0); _mm_storeu_pd(&ps[1][2], s1_1);
                _mm_storeu_pd(&ps[2][0], s2_0); _mm_storeu_pd(&ps[2][2], s2_1);
                _mm_storeu_pd(&ps[3][0], s3_0); _mm_storeu_pd(&ps[3][2], s3_1);
                _mm_storeu_pd(&ps[4][0], s4_0); _mm_storeu_pd(&ps[4][2], s4_1);
                _mm_storeu_pd(&ps[5][0], s5_0); _mm_storeu_pd(&ps[5][2], s5_1);
                _mm_storeu_pd(&ps[6][0], s6_0); _mm_storeu_pd(&ps[6][2], s6_1);
                _mm_storeu_pd(&pIsi[0], isi_0); _mm_storeu_pd(&pIsi[2], isi_1);
                _mm_storeu_pd(&pCst[0], cst_0); _mm_storeu_pd(&pCst[2], cst_1);
                _mm_storeu_si128((__m128i *)&pHst[0], hst_0);   _mm_storeu_si128((__m128i *)&pHst[2], hst_1);
                _mm_storeu_si128((__m128i *)&actArr[0], act_0); _mm_storeu_si128((__m128i *)&actArr[2], act_1);

                for (int sub = 0; sub < 2; sub++) {
                    double uu0 = (sub == 0) ? u0 : u1;
                    double uu1 = (sub == 0) ? u1 : u2;
                    double dd  = (sub == 0) ? d0 : d1;
                    double candS[8][7], candG[8], candF[8], candIsi[8];
                    uint64_t candH[8];
                    for (int p = 0; p < 4; p++) {
                        if (!actArr[p]) { candF[2*p] = 1e300; candF[2*p+1] = 1e300; continue; }
                        amr_sdm7_eval_overload_lane(
                            ps[0][p], ps[1][p], ps[2][p], ps[3][p], ps[4][p], ps[5][p], ps[6][p],
                            pIsi[p], pHst[p], disc1 * pCst[p], dd, uu0, uu1, isiOn, c,
                            candS[2*p], &candG[2*p], &candF[2*p],
                            candS[2*p+1], &candG[2*p+1], &candF[2*p+1]
                        );
                        candH[2*p] = pHst[p] << 1;
                        candH[2*p+1] = (pHst[p] << 1) | 1ULL;
                        candIsi[2*p] = 0.90 * pIsi[p] + (((pHst[p] & 1ULL) != 0ULL) ? 0.10 : 0.0);
                        candIsi[2*p+1] = 0.90 * pIsi[p] + (((pHst[p] & 1ULL) != 1ULL) ? 0.10 : 0.0);
                    }
                    int bestC = 0;
                    for (int i = 1; i < 8; i++) if (candF[i] < candF[bestC]) bestC = i;
                    uint64_t commBit = (candH[bestC] >> effL) & 1ULL;
                    packedByte = (uint8_t)((packedByte << 1) | (uint8_t)commBit);

                    int validIdx[8], vCnt = 0;
                    for (int i = 0; i < 8; i++) if (candF[i] < 1e299 && ((candH[i] >> effL) & 1ULL) == commBit) validIdx[vCnt++] = i;
                    int keep = vCnt < 4 ? vCnt : 4;
                    double minG = 1e300;
                    int chosen[4] = {0,0,0,0};
                    for (int s = 0; s < keep; s++) {
                        int bp = s;
                        for (int q = s + 1; q < vCnt; q++) if (candF[validIdx[q]] < candF[validIdx[bp]]) bp = q;
                        int tmp = validIdx[s]; validIdx[s] = validIdx[bp]; validIdx[bp] = tmp;
                        chosen[s] = validIdx[s];
                        if (candG[chosen[s]] < minG) minG = candG[chosen[s]];
                    }
                    for (int s = keep; s < 4; s++) chosen[s] = chosen[0];
                    for (int s = 0; s < 4; s++) {
                        int ci = chosen[s];
                        for (int k = 0; k < 7; k++) ps[k][s] = candS[ci][k];
                        pIsi[s] = candIsi[ci];
                        pCst[s] = fmax(0.0, candG[ci] - minG);
                        pHst[s] = candH[ci];
                        actArr[s] = (s < keep) ? ~0ULL : 0ULL;
                    }
                }
                s0_0 = _mm_loadu_pd(&ps[0][0]); s0_1 = _mm_loadu_pd(&ps[0][2]);
                s1_0 = _mm_loadu_pd(&ps[1][0]); s1_1 = _mm_loadu_pd(&ps[1][2]);
                s2_0 = _mm_loadu_pd(&ps[2][0]); s2_1 = _mm_loadu_pd(&ps[2][2]);
                s3_0 = _mm_loadu_pd(&ps[3][0]); s3_1 = _mm_loadu_pd(&ps[3][2]);
                s4_0 = _mm_loadu_pd(&ps[4][0]); s4_1 = _mm_loadu_pd(&ps[4][2]);
                s5_0 = _mm_loadu_pd(&ps[5][0]); s5_1 = _mm_loadu_pd(&ps[5][2]);
                s6_0 = _mm_loadu_pd(&ps[6][0]); s6_1 = _mm_loadu_pd(&ps[6][2]);
                isi_0 = _mm_loadu_pd(&pIsi[0]); isi_1 = _mm_loadu_pd(&pIsi[2]);
                cst_0 = _mm_loadu_pd(&pCst[0]); cst_1 = _mm_loadu_pd(&pCst[2]);
                hst_0 = _mm_loadu_si128((const __m128i *)&pHst[0]);   hst_1 = _mm_loadu_si128((const __m128i *)&pHst[2]);
                act_0 = _mm_loadu_si128((const __m128i *)&actArr[0]); act_1 = _mm_loadu_si128((const __m128i *)&actArr[2]);
            }
        }
        dsdOutputBytes[byteIdx] = packedByte;
        __m128d pk = _mm_max_pd(_mm_max_pd(_mm_max_pd(amr_sse42_abs_pd(s0_0), amr_sse42_abs_pd(s1_0)),
                                           _mm_max_pd(amr_sse42_abs_pd(s2_0), amr_sse42_abs_pd(s3_0))),
                                _mm_max_pd(_mm_max_pd(amr_sse42_abs_pd(s4_0), amr_sse42_abs_pd(s5_0)),
                                           amr_sse42_abs_pd(s6_0)));
        double pAmp = _mm_cvtsd_f64(pk);
        if (pAmp > maxPeak) maxPeak = pAmp;
    }

    double psOut[7][4], pIsiOut[4], pCstOut[4];
    uint64_t pHstOut[4];
    _mm_storeu_pd(&psOut[0][0], s0_0); _mm_storeu_pd(&psOut[0][2], s0_1);
    _mm_storeu_pd(&psOut[1][0], s1_0); _mm_storeu_pd(&psOut[1][2], s1_1);
    _mm_storeu_pd(&psOut[2][0], s2_0); _mm_storeu_pd(&psOut[2][2], s2_1);
    _mm_storeu_pd(&psOut[3][0], s3_0); _mm_storeu_pd(&psOut[3][2], s3_1);
    _mm_storeu_pd(&psOut[4][0], s4_0); _mm_storeu_pd(&psOut[4][2], s4_1);
    _mm_storeu_pd(&psOut[5][0], s5_0); _mm_storeu_pd(&psOut[5][2], s5_1);
    _mm_storeu_pd(&psOut[6][0], s6_0); _mm_storeu_pd(&psOut[6][2], s6_1);
    _mm_storeu_pd(&pIsiOut[0], isi_0); _mm_storeu_pd(&pIsiOut[2], isi_1);
    _mm_storeu_pd(&pCstOut[0], cst_0); _mm_storeu_pd(&pCstOut[2], cst_1);
    _mm_storeu_si128((__m128i *)&pHstOut[0], hst_0); _mm_storeu_si128((__m128i *)&pHstOut[2], hst_1);
    for (int k = 0; k < 4; k++) {
        slots[k].s0 = psOut[0][k]; slots[k].s1 = psOut[1][k]; slots[k].s2 = psOut[2][k];
        slots[k].s3 = psOut[3][k]; slots[k].s4 = psOut[4][k]; slots[k].s5 = psOut[5][k];
        slots[k].s6 = psOut[6][k]; slots[k].isi = pIsiOut[k];
        slots[k].cost = pCstOut[k]; slots[k].hist = pHstOut[k];
    }
    int m0 = _mm_movemask_pd(_mm_castsi128_pd(act_0));
    int m1 = _mm_movemask_pd(_mm_castsi128_pd(act_1));
    int cnt = 1;
    if (m0 & 2) cnt = 2;
    if (m1 & 1) cnt = 3;
    if (m1 & 2) cnt = 4;
    *ioCurCount = cnt;
    *ioPeakAmp = maxPeak;
    *ioRng0 = rng0; *ioRng1 = rng1;
    return 1;
}

// ============================================================================
// Public x86_64 Entry Points (Runtime CPUID/XGETBV Dispatch: AVX2+FMA -> SSE4.2)
// ============================================================================

int amr_sdm7_radix4_m1_neon(
    const double *inputSamples, int sampleCount, int byteCount, double tailNextSample,
    uint8_t *dsdOutputBytes, int L, int isiOn, double ditherAmp, const AMRSDM7CoeffsC *c,
    AMRSDM7SlotC *slots, double *ioPeakAmp, uint64_t *ioRng0, uint64_t *ioRng1
) {
    int isa = amr_x86_resolve_isa();
    if (__builtin_expect(isa >= 3, 1)) {
        return amr_sdm7_radix4_m1_avx2(
            inputSamples, sampleCount, byteCount, tailNextSample,
            dsdOutputBytes, L, isiOn, ditherAmp, c, slots, ioPeakAmp, ioRng0, ioRng1
        );
    }
    if (isa >= 2) {
        return amr_sdm7_radix4_m1_sse42(
            inputSamples, sampleCount, byteCount, tailNextSample,
            dsdOutputBytes, L, isiOn, ditherAmp, c, slots, ioPeakAmp, ioRng0, ioRng1
        );
    }
    return 0;
}

int amr_sdm7_radix4_m2_neon(
    const double *inputSamples, int sampleCount, int byteCount, double tailNextSample,
    uint8_t *dsdOutputBytes, int L, int isiOn, double ditherAmp, const AMRSDM7CoeffsC *c,
    AMRSDM7SlotC *slots, int *ioCurCount, double *ioPeakAmp, uint64_t *ioRng0, uint64_t *ioRng1
) {
    int isa = amr_x86_resolve_isa();
    if (__builtin_expect(isa >= 3, 1)) {
        return amr_sdm7_radix4_m2_avx2(
            inputSamples, sampleCount, byteCount, tailNextSample,
            dsdOutputBytes, L, isiOn, ditherAmp, c, slots, ioCurCount, ioPeakAmp, ioRng0, ioRng1
        );
    }
    if (isa >= 2) {
        return amr_sdm7_radix4_m2_sse42(
            inputSamples, sampleCount, byteCount, tailNextSample,
            dsdOutputBytes, L, isiOn, ditherAmp, c, slots, ioCurCount, ioPeakAmp, ioRng0, ioRng1
        );
    }
    return 0;
}

int amr_sdm7_radix4_m4_neon(
    const double *inputSamples, int sampleCount, int byteCount, double tailNextSample,
    uint8_t *dsdOutputBytes, int L, int isiOn, double ditherAmp, const AMRSDM7CoeffsC *c,
    AMRSDM7SlotC *slots, int *ioCurCount, double *ioPeakAmp, uint64_t *ioRng0, uint64_t *ioRng1
) {
    int isa = amr_x86_resolve_isa();
    if (__builtin_expect(isa >= 3, 1)) {
        return amr_sdm7_radix4_m4_avx2(
            inputSamples, sampleCount, byteCount, tailNextSample,
            dsdOutputBytes, L, isiOn, ditherAmp, c, slots, ioCurCount, ioPeakAmp, ioRng0, ioRng1
        );
    }
    if (isa >= 2) {
        return amr_sdm7_radix4_m4_sse42(
            inputSamples, sampleCount, byteCount, tailNextSample,
            dsdOutputBytes, L, isiOn, ditherAmp, c, slots, ioCurCount, ioPeakAmp, ioRng0, ioRng1
        );
    }
    return 0;
}

// ============================================================================
// 4A. AVX2 + FMA M=8 Kernel (Trellis M=16: 8 survivors x 4 Radix-4 branches = 32 paths/step
//     packed into just TWO 256-bit __m256d groups + pure in-register VPERMD gather!)
// ============================================================================

static inline __attribute__((target("avx2,fma"), always_inline))
__m256d amr_avx2_bmerge4_pd(__m256d x) {
    __m256d q2 = _mm256_permute4x64_pd(x, 0x4E);
    __m256d b2 = _mm256_blend_pd(_mm256_min_pd(x, q2), _mm256_max_pd(x, q2), 0xC);
    __m256d q1 = _mm256_permute_pd(b2, 0x5);
    return _mm256_blend_pd(_mm256_min_pd(b2, q1), _mm256_max_pd(b2, q1), 0xA);
}

static inline __attribute__((target("avx2,fma"), always_inline))
void amr_avx2_sort8_asc_pd(__m256d * __restrict io0, __m256d * __restrict io1) {
    __m256d s0 = amr_avx2_sort4_pd(*io0);
    __m256d s1 = amr_avx2_sort4_pd(*io1);
    __m256d r1 = _mm256_permute4x64_pd(s1, 0x1B);
    *io0 = amr_avx2_bmerge4_pd(_mm256_min_pd(s0, r1));
    *io1 = amr_avx2_bmerge4_pd(_mm256_max_pd(s0, r1));
}

#define AMR_AVX2_PERM8_PD(V0, V1, PM32, IS_HI_PD) \
    _mm256_blendv_pd(AMR_AVX2_PERM4_PD((V0), (PM32)), AMR_AVX2_PERM4_PD((V1), (PM32)), (IS_HI_PD))
#define AMR_AVX2_PERM8_I64(V0, V1, PM32, IS_HI_I64) \
    _mm256_blendv_epi8(AMR_AVX2_PERM4_I64((V0), (PM32)), AMR_AVX2_PERM4_I64((V1), (PM32)), (IS_HI_I64))

static __attribute__((target("avx2,fma"), noinline))
int amr_sdm7_radix4_m8_avx2(
    const double * __restrict inputSamples,
    int sampleCount,
    int byteCount,
    double tailNextSample,
    uint8_t * __restrict dsdOutputBytes,
    int L,
    int isiOn,
    double ditherAmp,
    const AMRSDM7CoeffsC * __restrict c,
    AMRSDM7SlotC * __restrict slots, // [8]
    int * __restrict ioCurCount,
    double * __restrict ioPeakAmp,
    uint64_t * __restrict ioRng0,
    uint64_t * __restrict ioRng1
) {
    const double b0 = c->b0, a1 = c->a1, a2 = c->a2, a3 = c->a3;
    const double g1 = c->g1, g2 = c->g2, g3 = c->g3;
    const double c1 = c->c1, c2 = c->c2, c3 = c->c3;
    const double ff[7] = {c->ff0, c->ff1, c->ff2, c->ff3, c->ff4, c->ff5, c->ff6};
    const double o0[7] = {c->o0_0, c->o0_1, c->o0_2, c->o0_3, c->o0_4, c->o0_5, c->o0_6};
    const double o1[7] = {c->o1_0, c->o1_1, c->o1_2, c->o1_3, c->o1_4, c->o1_5, c->o1_6};

    double hv1[7], q0[7], q1[7], hp0_2[7], hp1_2[7];
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, ff, hv1);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, o0, q0);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, o1, q1);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, q0, hp0_2);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, q1, hp1_2);

    const double dv1_b0 = ff[0] * b0;
    const double dv2_y0 = hv1[0] * b0, dv2_y1 = ff[0] * b0;
    const double dp0_y0 = hp0_2[0] * b0, dp0_y1 = q0[0] * b0, dp0_y2 = o0[0] * b0;
    const double dp1_y0 = hp1_2[0] * b0, dp1_y1 = q1[0] * b0, dp1_y2 = o1[0] * b0;

    __m256d s0[2], s1[2], s2[2], s3[2], s4[2], s5[2], s6[2], isi[2], cst[2];
    __m256i hst[2], act[2];
    int initCnt = *ioCurCount;
    if (initCnt < 1) initCnt = 1;
    if (initCnt > 8) initCnt = 8;

    for (int g = 0; g < 2; g++) {
        int b = g << 2;
        s0[g]  = _mm256_setr_pd(slots[b].s0,   slots[b+1].s0,   slots[b+2].s0,   slots[b+3].s0);
        s1[g]  = _mm256_setr_pd(slots[b].s1,   slots[b+1].s1,   slots[b+2].s1,   slots[b+3].s1);
        s2[g]  = _mm256_setr_pd(slots[b].s2,   slots[b+1].s2,   slots[b+2].s2,   slots[b+3].s2);
        s3[g]  = _mm256_setr_pd(slots[b].s3,   slots[b+1].s3,   slots[b+2].s3,   slots[b+3].s3);
        s4[g]  = _mm256_setr_pd(slots[b].s4,   slots[b+1].s4,   slots[b+2].s4,   slots[b+3].s4);
        s5[g]  = _mm256_setr_pd(slots[b].s5,   slots[b+1].s5,   slots[b+2].s5,   slots[b+3].s5);
        s6[g]  = _mm256_setr_pd(slots[b].s6,   slots[b+1].s6,   slots[b+2].s6,   slots[b+3].s6);
        isi[g] = _mm256_setr_pd(slots[b].isi,  slots[b+1].isi,  slots[b+2].isi,  slots[b+3].isi);
        cst[g] = _mm256_setr_pd(slots[b].cost, slots[b+1].cost, slots[b+2].cost, slots[b+3].cost);
        hst[g] = _mm256_setr_epi64x((int64_t)slots[b].hist,   (int64_t)slots[b+1].hist,
                                    (int64_t)slots[b+2].hist, (int64_t)slots[b+3].hist);
        act[g] = _mm256_setr_epi64x((initCnt > b)   ? -1LL : 0LL,
                                    (initCnt > b+1) ? -1LL : 0LL,
                                    (initCnt > b+2) ? -1LL : 0LL,
                                    (initCnt > b+3) ? -1LL : 0LL);
    }

    double maxPeak = *ioPeakAmp;
    uint64_t rng0 = *ioRng0, rng1 = *ioRng1;

    const int effL = (L < 16) ? 16 : ((L > 28) ? 28 : ((L + 1) & ~1));
    const int shift2 = effL - 2;
    const uint64_t tbMask2Scalar = 3ULL << shift2;
    const __m256i tbMask2 = _mm256_set1_epi64x((int64_t)tbMask2Scalar);
    const double disc1 = 0.955, disc2 = 0.955 * 0.955;
    const __m256d vDisc1 = _mm256_set1_pd(disc1), vDisc2 = _mm256_set1_pd(disc2);
    const __m256d vOne = _mm256_set1_pd(1.0), vNegOne = _mm256_set1_pd(-1.0), vZero = _mm256_setzero_pd();
    const __m256d vInfKey = _mm256_set1_pd(1.0e300);
    const __m256i vClear5 = _mm256_set1_epi64x((int64_t)(~31ULL));
    const __m256i idx32Odd = _mm256_setr_epi32(0, 1, 0, 1, 0, 1, 0, 1);

    const __m256d vA1 = _mm256_set1_pd(a1), vA2 = _mm256_set1_pd(a2), vA3 = _mm256_set1_pd(a3);
    const __m256d vG1 = _mm256_set1_pd(g1), vG2 = _mm256_set1_pd(g2), vG3 = _mm256_set1_pd(g3);
    const __m256d vC1 = _mm256_set1_pd(c1), vC2 = _mm256_set1_pd(c2), vC3 = _mm256_set1_pd(c3);
    const __m256d vB0 = _mm256_set1_pd(b0), vA1B0 = _mm256_set1_pd(a1 * b0), vC1A1B0 = _mm256_set1_pd(c1 * a1 * b0);
    const __m256d vDv1 = _mm256_set1_pd(dv1_b0), vDp0y2 = _mm256_set1_pd(dp0_y2), vDp1y2 = _mm256_set1_pd(dp1_y2);
    const __m256d vC085 = _mm256_set1_pd(0.85), vC025 = _mm256_set1_pd(0.25);
    const __m256d vC010 = _mm256_set1_pd(0.10), vC090 = _mm256_set1_pd(0.90);
    const __m256d kv2_NN = _mm256_set1_pd( dv2_y0 + dv2_y1), kp0_NN = _mm256_set1_pd( dp0_y0 + dp0_y1), kp1_NN = _mm256_set1_pd( dp1_y0 + dp1_y1);
    const __m256d kv2_NP = _mm256_set1_pd( dv2_y0 - dv2_y1), kp0_NP = _mm256_set1_pd( dp0_y0 - dp0_y1), kp1_NP = _mm256_set1_pd( dp1_y0 - dp1_y1);
    const __m256d kv2_PN = _mm256_set1_pd(-dv2_y0 + dv2_y1), kp0_PN = _mm256_set1_pd(-dp0_y0 + dp0_y1), kp1_PN = _mm256_set1_pd(-dp1_y0 + dp1_y1);
    const __m256d kv2_PP = _mm256_set1_pd(-dv2_y0 - dv2_y1), kp0_PP = _mm256_set1_pd(-dp0_y0 - dp0_y1), kp1_PP = _mm256_set1_pd(-dp1_y0 - dp1_y1);

    uint64_t hFlat[8] __attribute__((aligned(32)));
    _mm256_store_si256((__m256i *)&hFlat[0], hst[0]);
    _mm256_store_si256((__m256i *)&hFlat[4], hst[1]);

    for (int byteIdx = 0; byteIdx < byteCount; byteIdx++) {
        uint8_t packedByte = 0;

        __m256d bpkV = _mm256_max_pd(
            _mm256_max_pd(_mm256_max_pd(amr_avx2_abs_pd(s0[0]), amr_avx2_abs_pd(s0[1])),
                          _mm256_max_pd(amr_avx2_abs_pd(s1[0]), amr_avx2_abs_pd(s1[1]))),
            _mm256_max_pd(_mm256_max_pd(_mm256_max_pd(amr_avx2_abs_pd(s2[0]), amr_avx2_abs_pd(s2[1])),
                                        _mm256_max_pd(amr_avx2_abs_pd(s3[0]), amr_avx2_abs_pd(s3[1]))),
                          _mm256_max_pd(_mm256_max_pd(amr_avx2_abs_pd(s4[0]), amr_avx2_abs_pd(s4[1])),
                                        _mm256_max_pd(_mm256_max_pd(amr_avx2_abs_pd(s5[0]), amr_avx2_abs_pd(s5[1])),
                                                      _mm256_max_pd(amr_avx2_abs_pd(s6[0]), amr_avx2_abs_pd(s6[1])))))
        );
        double bytePk = amr_avx2_hmax_pd(bpkV);
        if (bytePk > maxPeak) maxPeak = bytePk;
        const int bBase = byteIdx << 3;
        const int fastByte = (bytePk <= 0.62
            && fabs(inputSamples[bBase]) <= 0.85 && fabs(inputSamples[bBase + 1]) <= 0.85
            && fabs(inputSamples[bBase + 2]) <= 0.85 && fabs(inputSamples[bBase + 3]) <= 0.85
            && fabs(inputSamples[bBase + 4]) <= 0.85 && fabs(inputSamples[bBase + 5]) <= 0.85
            && fabs(inputSamples[bBase + 6]) <= 0.85 && fabs(inputSamples[bBase + 7]) <= 0.85);

        for (int pairPos = 0; pairPos < 4; pairPos++) {
            int sampleIdx = bBase + (pairPos << 1);
            double u0 = inputSamples[sampleIdx];
            double u1 = inputSamples[sampleIdx + 1];
            double u2 = (sampleIdx + 2 < sampleCount) ? inputSamples[sampleIdx + 2] : tailNextSample;

            double d0 = 0.0, d1 = 0.0;
            if (ditherAmp > 0.0) {
                uint64_t r64 = rng0 + rng1, x64 = rng1 ^ rng0;
                rng0 = ((rng0 << 24) | (rng0 >> 40)) ^ x64 ^ (x64 << 16);
                rng1 = (x64 << 37) | (x64 >> 27);
                d0 = (((double)(r64 & 0xFFFFU) * 0x1.0p-16 - 0.5) + ((double)((r64 >> 16) & 0xFFFFU) * 0x1.0p-16 - 0.5)) * ditherAmp;
                d1 = (((double)((r64 >> 32) & 0xFFFFU) * 0x1.0p-16 - 0.5) + ((double)((r64 >> 48) & 0xFFFFU) * 0x1.0p-16 - 0.5)) * ditherAmp;
            }

            double maxPk = bytePk, maxHi = bytePk;
            __m256d mhVec[2] = { vZero, vZero };
            if (__builtin_expect(!fastByte, 0)) {
                mhVec[0] = _mm256_max_pd(_mm256_max_pd(amr_avx2_abs_pd(s3[0]), amr_avx2_abs_pd(s4[0])),
                                         _mm256_max_pd(amr_avx2_abs_pd(s5[0]), amr_avx2_abs_pd(s6[0])));
                mhVec[1] = _mm256_max_pd(_mm256_max_pd(amr_avx2_abs_pd(s3[1]), amr_avx2_abs_pd(s4[1])),
                                         _mm256_max_pd(amr_avx2_abs_pd(s5[1]), amr_avx2_abs_pd(s6[1])));
                __m256d mhAll = _mm256_max_pd(mhVec[0], mhVec[1]);
                __m256d pkAll = _mm256_max_pd(
                    _mm256_max_pd(_mm256_max_pd(amr_avx2_abs_pd(s0[0]), amr_avx2_abs_pd(s0[1])),
                                  _mm256_max_pd(_mm256_max_pd(amr_avx2_abs_pd(s1[0]), amr_avx2_abs_pd(s1[1])),
                                                _mm256_max_pd(amr_avx2_abs_pd(s2[0]), amr_avx2_abs_pd(s2[1])))),
                    mhAll
                );
                maxPk = amr_avx2_hmax_pd(pkAll);
                maxHi = amr_avx2_hmax_pd(mhAll);
                if (maxPk > maxPeak) maxPeak = maxPk;
            }

            if (__builtin_expect(fastByte || (maxPk <= 1.18 && maxHi <= 1.13 && ((fabs(u0) <= 0.88 && fabs(u1) <= 0.88) || (maxPk <= 0.82 && fabs(u0) <= 0.97 && fabs(u1) <= 0.97))), 1)) {
                __m256d r0m[2], r1m[2], r2m[2], r3[2], r4[2], r5[2], r6[2];
                __m256d gNN[2], gNP[2], gPN[2], gPP[2];
                __m256d lo[2], hi[2];

                const __m256d vB0u0 = _mm256_set1_pd(b0 * u0);
                const __m256d vB0u1 = _mm256_set1_pd(b0 * u1);
                const __m256d bV0 = _mm256_set1_pd(u0 + d0);
                const __m256d bV1 = _mm256_set1_pd(u1 + d1);
                const __m256d bV2 = _mm256_set1_pd(u2);
                const __m256d bP0 = _mm256_set1_pd(o0[0] * b0 * u2);
                const __m256d bP1 = _mm256_set1_pd(o1[0] * b0 * u2);

                for (int g = 0; g < 2; g++) {
                    __m256d t0 = _mm256_add_pd(s0[g], vB0u0);
                    __m256d t1 = AMR_AVX2_MLS_PD(AMR_AVX2_MLA_PD(s1[g], s0[g], vA1), s2[g], vG1);
                    __m256d t2 = AMR_AVX2_MLA_PD(s2[g], t1, vC1);
                    __m256d t3 = AMR_AVX2_MLS_PD(AMR_AVX2_MLA_PD(s3[g], s2[g], vA2), s4[g], vG2);
                    __m256d t4 = AMR_AVX2_MLA_PD(s4[g], t3, vC2);
                    __m256d t5 = AMR_AVX2_MLS_PD(AMR_AVX2_MLA_PD(s5[g], s4[g], vA3), s6[g], vG3);
                    __m256d t6 = AMR_AVX2_MLA_PD(s6[g], t5, vC3);

                    __m256d r0mg = _mm256_add_pd(t0, vB0u1);
                    __m256d r1mg = AMR_AVX2_MLS_PD(AMR_AVX2_MLA_PD(t1, t0, vA1), t2, vG1);
                    __m256d r2mg = AMR_AVX2_MLA_PD(t2, r1mg, vC1);
                    __m256d r3g  = AMR_AVX2_MLS_PD(AMR_AVX2_MLA_PD(t3, t2, vA2), t4, vG2);
                    __m256d r4g  = AMR_AVX2_MLA_PD(t4, r3g, vC2);
                    __m256d r5g  = AMR_AVX2_MLS_PD(AMR_AVX2_MLA_PD(t5, t4, vA3), t6, vG3);
                    __m256d r6g  = AMR_AVX2_MLA_PD(t6, r5g, vC3);

                    r0m[g] = r0mg; r1m[g] = r1mg; r2m[g] = r2mg;
                    r3[g]  = r3g;  r4[g]  = r4g;  r5[g]  = r5g;  r6[g] = r6g;

                    __m256d v0  = AMR_DOT7_AVX2_256(bV0, s0[g], s1[g], s2[g], s3[g], s4[g], s5[g], s6[g], ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                    __m256d v1M = AMR_DOT7_AVX2_256(bV1, t0, t1, t2, t3, t4, t5, t6, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                    __m256d v2M = AMR_DOT7_AVX2_256(bV2, r0mg, r1mg, r2mg, r3g, r4g, r5g, r6g, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                    __m256d p0M = AMR_DOT7_AVX2_256(bP0, r0mg, r1mg, r2mg, r3g, r4g, r5g, r6g, q0[0], q0[1], q0[2], q0[3], q0[4], q0[5], q0[6]);
                    __m256d p1M = AMR_DOT7_AVX2_256(bP1, r0mg, r1mg, r2mg, r3g, r4g, r5g, r6g, q1[0], q1[1], q1[2], q1[3], q1[4], q1[5], q1[6]);

                    __m256d dc2 = _mm256_mul_pd(cst[g], vDisc2);
                    __m256d iNN = vZero, iNP = vZero, iPN = vZero, iPP = vZero;

                    if (__builtin_expect(!fastByte && maxPk > 0.83, 0)) {
                        __m256d vThr = _mm256_set1_pd(c->softClipThreshold);
                        __m256d v24  = _mm256_set1_pd(24.0);
                        __m256d shT = _mm256_add_pd(_mm256_add_pd(amr_avx2_ex2_v4(t1, vThr), amr_avx2_ex2_v4(t2, vThr)),
                                                    _mm256_add_pd(_mm256_add_pd(amr_avx2_ex2_v4(t3, vThr), amr_avx2_ex2_v4(t4, vThr)),
                                                                  _mm256_add_pd(amr_avx2_ex2_v4(t5, vThr), amr_avx2_ex2_v4(t6, vThr))));
                        __m256d shR = _mm256_add_pd(_mm256_add_pd(amr_avx2_ex2_v4(r3g, vThr), amr_avx2_ex2_v4(r4g, vThr)),
                                                    _mm256_add_pd(amr_avx2_ex2_v4(r5g, vThr), amr_avx2_ex2_v4(r6g, vThr)));
                        __m256d baseB = AMR_AVX2_MLA_PD(shR, shT, vDisc1);
                        __m256d b0N = _mm256_add_pd(AMR_AVX2_MLA_PD(baseB, amr_avx2_ex2_v4(_mm256_add_pd(t0, vB0), vThr), vDisc1),
                                                    _mm256_add_pd(amr_avx2_ex2_v4(_mm256_add_pd(r1mg, vA1B0), vThr),
                                                                  amr_avx2_ex2_v4(_mm256_add_pd(r2mg, vC1A1B0), vThr)));
                        __m256d b0P = _mm256_add_pd(AMR_AVX2_MLA_PD(baseB, amr_avx2_ex2_v4(_mm256_sub_pd(t0, vB0), vThr), vDisc1),
                                                    _mm256_add_pd(amr_avx2_ex2_v4(_mm256_sub_pd(r1mg, vA1B0), vThr),
                                                                  amr_avx2_ex2_v4(_mm256_sub_pd(r2mg, vC1A1B0), vThr)));
                        __m256d exR0m = amr_avx2_ex2_v4(r0mg, vThr);
                        iNN = _mm256_mul_pd(_mm256_add_pd(b0N, amr_avx2_ex2_v4(_mm256_add_pd(r0mg, _mm256_add_pd(vB0, vB0)), vThr)), v24);
                        iNP = _mm256_mul_pd(_mm256_add_pd(b0N, exR0m), v24);
                        iPN = _mm256_mul_pd(_mm256_add_pd(b0P, exR0m), v24);
                        iPP = _mm256_mul_pd(_mm256_add_pd(b0P, amr_avx2_ex2_v4(_mm256_sub_pd(r0mg, _mm256_add_pd(vB0, vB0)), vThr)), v24);
                    }

                    if (__builtin_expect(isiOn && (amr_avx2_hmin_pd(amr_avx2_abs_pd(v0)) < 1.0e-4
                                                || amr_avx2_hmin_pd(amr_avx2_abs_pd(v1M)) < (dv1_b0 + 1.0e-4)), 0)) {
                        __m256d mhg = fastByte
                            ? _mm256_max_pd(_mm256_max_pd(amr_avx2_abs_pd(s3[g]), amr_avx2_abs_pd(s4[g])),
                                            _mm256_max_pd(amr_avx2_abs_pd(s5[g]), amr_avx2_abs_pd(s6[g])))
                            : mhVec[g];
                        double v0A[4], v1mA[4], mhA[4], iA[4];
                        _mm256_storeu_pd(v0A, v0); _mm256_storeu_pd(v1mA, v1M);
                        _mm256_storeu_pd(mhA, mhg); _mm256_storeu_pd(iA, isi[g]);
                        double dNN[4] = {0,0,0,0}, dNP[4] = {0,0,0,0}, dPN[4] = {0,0,0,0}, dPP[4] = {0,0,0,0};
                        int hasLocalIsi = 0;
                        for (int k = 0; k < 4; k++) {
                            double vv1N = v1mA[k] + dv1_b0, vv1P = v1mA[k] - dv1_b0;
                            if (fabs(v0A[k]) < 1.0e-4 || fabs(vv1N) < 1.0e-4 || fabs(vv1P) < 1.0e-4) {
                                hasLocalIsi = 1;
                                uint64_t hk = hFlat[(g << 2) + k];
                                uint64_t bp1 = hk & 1ULL, bp2 = (hk >> 1) & 1ULL;
                                double p0N = disc1 * amr_sdm7_isi_micro_penalty(v0A[k], mhA[k], bp1, bp2, 0ULL, iA[k], c->isiLambda);
                                double p0P = disc1 * amr_sdm7_isi_micro_penalty(v0A[k], mhA[k], bp1, bp2, 1ULL, iA[k], c->isiLambda);
                                double iAfterN = 0.90 * iA[k] + ((bp1 != 0ULL) ? 0.10 : 0.0);
                                double iAfterP = 0.90 * iA[k] + ((bp1 != 1ULL) ? 0.10 : 0.0);
                                dNN[k] = p0N + amr_sdm7_isi_micro_penalty(vv1N, mhA[k], 0ULL, bp1, 0ULL, iAfterN, c->isiLambda);
                                dNP[k] = p0N + amr_sdm7_isi_micro_penalty(vv1N, mhA[k], 0ULL, bp1, 1ULL, iAfterN, c->isiLambda);
                                dPN[k] = p0P + amr_sdm7_isi_micro_penalty(vv1P, mhA[k], 1ULL, bp1, 0ULL, iAfterP, c->isiLambda);
                                dPP[k] = p0P + amr_sdm7_isi_micro_penalty(vv1P, mhA[k], 1ULL, bp1, 1ULL, iAfterP, c->isiLambda);
                            }
                        }
                        if (hasLocalIsi) {
                            iNN = _mm256_add_pd(iNN, _mm256_loadu_pd(dNN));
                            iNP = _mm256_add_pd(iNP, _mm256_loadu_pd(dNP));
                            iPN = _mm256_add_pd(iPN, _mm256_loadu_pd(dPN));
                            iPP = _mm256_add_pd(iPP, _mm256_loadu_pd(dPP));
                        }
                    }

                    __m256d e0n = _mm256_add_pd(v0, vOne), e0p = _mm256_sub_pd(v0, vOne);
                    __m256d g0n = AMR_AVX2_MLA_PD(dc2, _mm256_mul_pd(e0n, e0n), vDisc1);
                    __m256d g0p = AMR_AVX2_MLA_PD(dc2, _mm256_mul_pd(e0p, e0p), vDisc1);
                    __m256d v1n = _mm256_add_pd(v1M, vDv1), v1p = _mm256_sub_pd(v1M, vDv1);
                    __m256d e1nn = _mm256_add_pd(v1n, vOne), e1np = _mm256_sub_pd(v1n, vOne);
                    __m256d e1pn = _mm256_add_pd(v1p, vOne), e1pp = _mm256_sub_pd(v1p, vOne);
                    __m256d gNNg = _mm256_add_pd(AMR_AVX2_MLA_PD(g0n, e1nn, e1nn), iNN);
                    __m256d gNPg = _mm256_add_pd(AMR_AVX2_MLA_PD(g0n, e1np, e1np), iNP);
                    __m256d gPNg = _mm256_add_pd(AMR_AVX2_MLA_PD(g0p, e1pn, e1pn), iPN);
                    __m256d gPPg = _mm256_add_pd(AMR_AVX2_MLA_PD(g0p, e1pp, e1pp), iPP);
                    gNN[g] = gNNg; gNP[g] = gNPg; gPN[g] = gPNg; gPP[g] = gPPg;

                    const __m256d actD = _mm256_castsi256_pd(act[g]);
                    const int64_t bId = (int64_t)(g << 4);
                    const __m256i idNN = _mm256_setr_epi64x(bId + 0LL, bId + 4LL, bId +  8LL, bId + 12LL);
                    const __m256i idNP = _mm256_setr_epi64x(bId + 1LL, bId + 5LL, bId +  9LL, bId + 13LL);
                    const __m256i idPN = _mm256_setr_epi64x(bId + 2LL, bId + 6LL, bId + 10LL, bId + 14LL);
                    const __m256i idPP = _mm256_setr_epi64x(bId + 3LL, bId + 7LL, bId + 11LL, bId + 15LL);

                    #define AMR_LOOK3_M8_AVX2(KV2, KP0, KP1, G2, KOUT, ID4) { \
                        __m256d v2 = _mm256_add_pd(v2M, (KV2)); \
                        __m256d y2 = _mm256_blendv_pd(vNegOne, vOne, _mm256_cmp_pd(v2, vZero, _CMP_GE_OQ)); \
                        __m256d e2 = _mm256_sub_pd(v2, y2); \
                        __m256d p0 = AMR_AVX2_MLS_PD(_mm256_add_pd(p0M, (KP0)), y2, vDp0y2); \
                        __m256d p1 = AMR_AVX2_MLS_PD(_mm256_add_pd(p1M, (KP1)), y2, vDp1y2); \
                        __m256d f  = AMR_AVX2_MLA_PD(AMR_AVX2_MLA_PD((G2), _mm256_mul_pd(e2, e2), vC085), \
                                                     AMR_AVX2_MLA_PD(_mm256_mul_pd(p1, p1), p0, p0), vC025); \
                        __m256i tagged = _mm256_or_si256(_mm256_and_si256(_mm256_castpd_si256(_mm256_add_pd(f, vOne)), vClear5), (ID4)); \
                        KOUT = _mm256_blendv_pd(vInfKey, _mm256_castsi256_pd(tagged), actD); \
                    }
                    __m256d kNN, kNP, kPN, kPP;
                    AMR_LOOK3_M8_AVX2(kv2_NN, kp0_NN, kp1_NN, gNNg, kNN, idNN)
                    AMR_LOOK3_M8_AVX2(kv2_NP, kp0_NP, kp1_NP, gNPg, kNP, idNP)
                    AMR_LOOK3_M8_AVX2(kv2_PN, kp0_PN, kp1_PN, gPNg, kPN, idPN)
                    AMR_LOOK3_M8_AVX2(kv2_PP, kp0_PP, kp1_PP, gPPg, kPP, idPP)
                    #undef AMR_LOOK3_M8_AVX2

                    __m256d alo = _mm256_min_pd(kNN, kNP), ahi = _mm256_max_pd(kNN, kNP);
                    __m256d blo = _mm256_min_pd(kPN, kPP), bhi = _mm256_max_pd(kPN, kPP);
                    lo[g] = _mm256_min_pd(alo, blo);
                    hi[g] = _mm256_min_pd(_mm256_max_pd(alo, blo), _mm256_min_pd(ahi, bhi));
                }

                __m256d bestKey = amr_avx2_bcast_min_pd(_mm256_min_pd(lo[0], lo[1]));
                int bestCand = (int)((uint64_t)_mm_cvtsi128_si64(_mm256_castsi256_si128(_mm256_castpd_si256(bestKey))) & 31ULL);
                uint64_t bestHstScalar = hFlat[bestCand >> 2];
                uint64_t comm2 = (bestHstScalar >> shift2) & 3ULL;
                packedByte = (uint8_t)((packedByte << 2) | (uint8_t)comm2);

                __m256i commMasked = _mm256_set1_epi64x((int64_t)(bestHstScalar & tbMask2Scalar));
                for (int g = 0; g < 2; g++) {
                    __m256d valD = _mm256_castsi256_pd(_mm256_and_si256(act[g], _mm256_cmpeq_epi64(_mm256_and_si256(hst[g], tbMask2), commMasked)));
                    lo[g] = _mm256_blendv_pd(vInfKey, lo[g], valD);
                    hi[g] = _mm256_blendv_pd(vInfKey, hi[g], valD);
                }

                // Exact Top-8 out of 16 via 256-bit Batcher Bitonic Sort(8) + Half-Cleaner(16->8)
                amr_avx2_sort8_asc_pd(&lo[0], &lo[1]);
                amr_avx2_sort8_asc_pd(&hi[0], &hi[1]);
                __m256d h0 = _mm256_min_pd(lo[0], _mm256_permute4x64_pd(hi[1], 0x1B));
                __m256d h1 = _mm256_min_pd(lo[1], _mm256_permute4x64_pd(hi[0], 0x1B));
                __m256d win[2] = {
                    amr_avx2_bmerge4_pd(_mm256_min_pd(h0, h1)),
                    amr_avx2_bmerge4_pd(_mm256_max_pd(h0, h1))
                };

                __m256d oldIsi0 = isi[0], oldIsi1 = isi[1];
                __m256i oldHst0 = hst[0], oldHst1 = hst[1];
                __m256d wg[2], winActD[2];

                for (int w = 0; w < 2; w++) {
                    winActD[w] = _mm256_cmp_pd(win[w], vInfKey, _CMP_LT_OQ);
                    act[w] = _mm256_castpd_si256(winActD[w]);
                    __m256d ww = _mm256_blendv_pd(bestKey, win[w], winActD[w]);

                    __m256i cIdx  = _mm256_and_si256(_mm256_castpd_si256(ww), _mm256_set1_epi64x(31LL));
                    __m256i pIdx  = _mm256_srli_epi64(cIdx, 2);
                    __m256i br2   = _mm256_and_si256(cIdx, _mm256_set1_epi64x(3LL));
                    __m256i b0Bit = _mm256_srli_epi64(br2, 1);
                    __m256i b1Bit = _mm256_and_si256(br2, _mm256_set1_epi64x(1LL));

                    __m256i locP  = _mm256_and_si256(pIdx, _mm256_set1_epi64x(3LL));
                    __m256i pm32  = _mm256_add_epi32(_mm256_slli_epi32(_mm256_shuffle_epi32(locP, 0xA0), 1), idx32Odd);
                    __m256i isHiI = _mm256_cmpgt_epi64(pIdx, _mm256_set1_epi64x(3LL));
                    __m256d isHiD = _mm256_castsi256_pd(isHiI);

                    __m256d wr0  = AMR_AVX2_PERM8_PD(r0m[0], r0m[1], pm32, isHiD);
                    __m256d wr1  = AMR_AVX2_PERM8_PD(r1m[0], r1m[1], pm32, isHiD);
                    __m256d wr2  = AMR_AVX2_PERM8_PD(r2m[0], r2m[1], pm32, isHiD);
                    __m256d ns3  = AMR_AVX2_PERM8_PD(r3[0],  r3[1],  pm32, isHiD);
                    __m256d ns4  = AMR_AVX2_PERM8_PD(r4[0],  r4[1],  pm32, isHiD);
                    __m256d ns5  = AMR_AVX2_PERM8_PD(r5[0],  r5[1],  pm32, isHiD);
                    __m256d ns6  = AMR_AVX2_PERM8_PD(r6[0],  r6[1],  pm32, isHiD);
                    __m256d wIsi = AMR_AVX2_PERM8_PD(oldIsi0, oldIsi1, pm32, isHiD);
                    __m256i ph   = AMR_AVX2_PERM8_I64(oldHst0, oldHst1, pm32, isHiI);

                    __m256d mB0 = _mm256_castsi256_pd(_mm256_cmpeq_epi64(b0Bit, _mm256_set1_epi64x(1LL)));
                    __m256d mB1 = _mm256_castsi256_pd(_mm256_cmpeq_epi64(b1Bit, _mm256_set1_epi64x(1LL)));
                    __m256d y0f = _mm256_blendv_pd(vNegOne, vOne, mB0);
                    __m256d y1f = _mm256_blendv_pd(vNegOne, vOne, mB1);

                    __m256d ns0 = AMR_AVX2_MLS_PD(wr0, _mm256_add_pd(y0f, y1f), vB0);
                    __m256d ns1 = AMR_AVX2_MLS_PD(wr1, y0f, vA1B0);
                    __m256d ns2 = AMR_AVX2_MLS_PD(wr2, y0f, vC1A1B0);
                    if (__builtin_expect(!fastByte && maxPk > 0.94, 0)) {
                        ns0 = amr_avx2_soft_ceiling_v4(ns0); ns1 = amr_avx2_soft_ceiling_v4(ns1); ns2 = amr_avx2_soft_ceiling_v4(ns2);
                        ns3 = amr_avx2_soft_ceiling_v4(ns3); ns4 = amr_avx2_soft_ceiling_v4(ns4); ns5 = amr_avx2_soft_ceiling_v4(ns5);
                        ns6 = amr_avx2_soft_ceiling_v4(ns6);
                    }
                    s0[w] = ns0; s1[w] = ns1; s2[w] = ns2;
                    s3[w] = ns3; s4[w] = ns4; s5[w] = ns5; s6[w] = ns6;

                    __m256d pgN = _mm256_blendv_pd(AMR_AVX2_PERM8_PD(gNN[0], gNN[1], pm32, isHiD),
                                                   AMR_AVX2_PERM8_PD(gNP[0], gNP[1], pm32, isHiD), mB1);
                    __m256d pgP = _mm256_blendv_pd(AMR_AVX2_PERM8_PD(gPN[0], gPN[1], pm32, isHiD),
                                                   AMR_AVX2_PERM8_PD(gPP[0], gPP[1], pm32, isHiD), mB1);
                    wg[w] = _mm256_blendv_pd(pgN, pgP, mB0);

                    __m256i pb = _mm256_and_si256(ph, _mm256_set1_epi64x(1LL));
                    wIsi = _mm256_add_pd(_mm256_mul_pd(wIsi, vC090), _mm256_blendv_pd(vC010, vZero, _mm256_castsi256_pd(_mm256_cmpeq_epi64(pb, b0Bit))));
                    wIsi = _mm256_add_pd(_mm256_mul_pd(wIsi, vC090), _mm256_blendv_pd(vC010, vZero, _mm256_castsi256_pd(_mm256_cmpeq_epi64(b0Bit, b1Bit))));
                    isi[w] = wIsi;
                    hst[w] = _mm256_or_si256(_mm256_slli_epi64(ph, 2), br2);
                }

                __m256d minGV = amr_avx2_bcast_min_pd(
                    _mm256_min_pd(_mm256_blendv_pd(vInfKey, wg[0], winActD[0]),
                                  _mm256_blendv_pd(vInfKey, wg[1], winActD[1]))
                );
                cst[0] = _mm256_max_pd(vZero, _mm256_sub_pd(wg[0], minGV));
                cst[1] = _mm256_max_pd(vZero, _mm256_sub_pd(wg[1], minGV));
                _mm256_store_si256((__m256i *)&hFlat[0], hst[0]);
                _mm256_store_si256((__m256i *)&hFlat[4], hst[1]);
            } else {
                double ps[7][8], pIsi[8], pCst[8];
                uint64_t pHst[8], actArr[8];
                for (int g = 0; g < 2; g++) {
                    int b = g << 2;
                    _mm256_storeu_pd(&ps[0][b], s0[g]); _mm256_storeu_pd(&ps[1][b], s1[g]); _mm256_storeu_pd(&ps[2][b], s2[g]);
                    _mm256_storeu_pd(&ps[3][b], s3[g]); _mm256_storeu_pd(&ps[4][b], s4[g]); _mm256_storeu_pd(&ps[5][b], s5[g]);
                    _mm256_storeu_pd(&ps[6][b], s6[g]); _mm256_storeu_pd(&pIsi[b], isi[g]); _mm256_storeu_pd(&pCst[b], cst[g]);
                    _mm256_storeu_si256((__m256i *)&pHst[b], hst[g]);
                    _mm256_storeu_si256((__m256i *)&actArr[b], act[g]);
                }

                for (int sub = 0; sub < 2; sub++) {
                    double uu0 = (sub == 0) ? u0 : u1;
                    double uu1 = (sub == 0) ? u1 : u2;
                    double dd  = (sub == 0) ? d0 : d1;
                    double candS[16][7], candG[16], candF[16], candIsi[16];
                    uint64_t candH[16];
                    for (int p = 0; p < 8; p++) {
                        if (!actArr[p]) { candF[2*p] = 1e300; candF[2*p+1] = 1e300; continue; }
                        amr_sdm7_eval_overload_lane(
                            ps[0][p], ps[1][p], ps[2][p], ps[3][p], ps[4][p], ps[5][p], ps[6][p],
                            pIsi[p], pHst[p], disc1 * pCst[p], dd, uu0, uu1, isiOn, c,
                            candS[2*p], &candG[2*p], &candF[2*p],
                            candS[2*p+1], &candG[2*p+1], &candF[2*p+1]
                        );
                        candH[2*p] = pHst[p] << 1;
                        candH[2*p+1] = (pHst[p] << 1) | 1ULL;
                        candIsi[2*p] = 0.90 * pIsi[p] + (((pHst[p] & 1ULL) != 0ULL) ? 0.10 : 0.0);
                        candIsi[2*p+1] = 0.90 * pIsi[p] + (((pHst[p] & 1ULL) != 1ULL) ? 0.10 : 0.0);
                    }
                    int bestC = 0;
                    for (int i = 1; i < 16; i++) if (candF[i] < candF[bestC]) bestC = i;
                    uint64_t commBit = (candH[bestC] >> effL) & 1ULL;
                    packedByte = (uint8_t)((packedByte << 1) | (uint8_t)commBit);
                    int validIdx[16], vCnt = 0;
                    for (int i = 0; i < 16; i++) if (candF[i] < 1e299 && ((candH[i] >> effL) & 1ULL) == commBit) validIdx[vCnt++] = i;
                    int keep = vCnt < 8 ? vCnt : 8;
                    double minG = 1e300;
                    int chosen[8] = {0,0,0,0,0,0,0,0};
                    for (int s = 0; s < keep; s++) {
                        int bp = s;
                        for (int q = s + 1; q < vCnt; q++) if (candF[validIdx[q]] < candF[validIdx[bp]]) bp = q;
                        int tmp = validIdx[s]; validIdx[s] = validIdx[bp]; validIdx[bp] = tmp;
                        chosen[s] = validIdx[s];
                        if (candG[chosen[s]] < minG) minG = candG[chosen[s]];
                    }
                    for (int s = keep; s < 8; s++) chosen[s] = chosen[0];
                    for (int s = 0; s < 8; s++) {
                        int ci = chosen[s];
                        for (int m = 0; m < 7; m++) ps[m][s] = candS[ci][m];
                        pIsi[s] = candIsi[ci];
                        pCst[s] = fmax(0.0, candG[ci] - minG);
                        pHst[s] = candH[ci];
                        actArr[s] = (s < keep) ? ~0ULL : 0ULL;
                    }
                }
                for (int g = 0; g < 2; g++) {
                    int b = g << 2;
                    s0[g] = _mm256_loadu_pd(&ps[0][b]); s1[g] = _mm256_loadu_pd(&ps[1][b]); s2[g] = _mm256_loadu_pd(&ps[2][b]);
                    s3[g] = _mm256_loadu_pd(&ps[3][b]); s4[g] = _mm256_loadu_pd(&ps[4][b]); s5[g] = _mm256_loadu_pd(&ps[5][b]);
                    s6[g] = _mm256_loadu_pd(&ps[6][b]); isi[g] = _mm256_loadu_pd(&pIsi[b]); cst[g] = _mm256_loadu_pd(&pCst[b]);
                    hst[g] = _mm256_loadu_si256((const __m256i *)&pHst[b]);
                    act[g] = _mm256_loadu_si256((const __m256i *)&actArr[b]);
                }
                _mm256_store_si256((__m256i *)&hFlat[0], hst[0]);
                _mm256_store_si256((__m256i *)&hFlat[4], hst[1]);
                bytePk = 1.25;
            }
        }
        dsdOutputBytes[byteIdx] = packedByte;
    }

    double ps[7][8], pIsi[8], pCst[8];
    uint64_t pHst[8], actArr[8];
    for (int g = 0; g < 2; g++) {
        int b = g << 2;
        _mm256_storeu_pd(&ps[0][b], s0[g]); _mm256_storeu_pd(&ps[1][b], s1[g]); _mm256_storeu_pd(&ps[2][b], s2[g]);
        _mm256_storeu_pd(&ps[3][b], s3[g]); _mm256_storeu_pd(&ps[4][b], s4[g]); _mm256_storeu_pd(&ps[5][b], s5[g]);
        _mm256_storeu_pd(&ps[6][b], s6[g]); _mm256_storeu_pd(&pIsi[b], isi[g]); _mm256_storeu_pd(&pCst[b], cst[g]);
        _mm256_storeu_si256((__m256i *)&pHst[b], hst[g]);
        _mm256_storeu_si256((__m256i *)&actArr[b], act[g]);
    }
    int cnt = 0;
    for (int k = 0; k < 8; k++) {
        if (actArr[k]) {
            slots[cnt].s0 = ps[0][k]; slots[cnt].s1 = ps[1][k]; slots[cnt].s2 = ps[2][k];
            slots[cnt].s3 = ps[3][k]; slots[cnt].s4 = ps[4][k]; slots[cnt].s5 = ps[5][k];
            slots[cnt].s6 = ps[6][k]; slots[cnt].isi = pIsi[k];
            slots[cnt].cost = pCst[k]; slots[cnt].hist = pHst[k];
            cnt++;
        }
    }
    if (cnt == 0) {
        slots[0].s0 = ps[0][0]; slots[0].s1 = ps[1][0]; slots[0].s2 = ps[2][0];
        slots[0].s3 = ps[3][0]; slots[0].s4 = ps[4][0]; slots[0].s5 = ps[5][0];
        slots[0].s6 = ps[6][0]; slots[0].isi = pIsi[0];
        slots[0].cost = pCst[0]; slots[0].hist = pHst[0];
        cnt = 1;
    }
    for (int k = cnt; k < 8; k++) slots[k] = slots[0];
    *ioCurCount = cnt;
    *ioPeakAmp = maxPeak;
    *ioRng0 = rng0; *ioRng1 = rng1;
    return 1;
}

// ============================================================================
// 4B. SSE4.2 M=8 Kernel (128-bit __m128d for Rosetta 2 & Legacy SSE4.2 CPUs)
// ============================================================================

typedef struct __attribute__((aligned(64))) {
    double r0m, r1m, r2m, r3, r4, r5, r6, isi;
} AMRSDM7ParentMid8X86;

static inline __attribute__((target("sse4.2"), always_inline))
void amr_sse42_sort8_asc_pd(__m128d * __restrict v) {
    __m128d v0 = v[0], v1 = v[1], v2 = v[2], v3 = v[3];
    #define AMR_SSE_SORT_INT2(X) { \
        __m128d rev = _mm_shuffle_pd((X), (X), 1); \
        (X) = _mm_unpacklo_pd(_mm_min_pd((X), rev), _mm_max_pd((X), rev)); \
    }
    AMR_SSE_SORT_INT2(v0) AMR_SSE_SORT_INT2(v1) AMR_SSE_SORT_INT2(v2) AMR_SSE_SORT_INT2(v3)
    __m128d r1 = _mm_shuffle_pd(v1, v1, 1), r3 = _mm_shuffle_pd(v3, v3, 1);
    __m128d a0 = _mm_min_pd(v0, r1), a1 = _mm_max_pd(v0, r1);
    __m128d a2 = _mm_min_pd(v2, r3), a3 = _mm_max_pd(v2, r3);
    AMR_SSE_SORT_INT2(a0) AMR_SSE_SORT_INT2(a1) AMR_SSE_SORT_INT2(a2) AMR_SSE_SORT_INT2(a3)
    __m128d rev2 = _mm_shuffle_pd(a3, a3, 1), rev3 = _mm_shuffle_pd(a2, a2, 1);
    __m128d b0 = _mm_min_pd(a0, rev2), b2 = _mm_max_pd(a0, rev2);
    __m128d b1 = _mm_min_pd(a1, rev3), b3 = _mm_max_pd(a1, rev3);
    __m128d c0 = _mm_min_pd(b0, b1), c1 = _mm_max_pd(b0, b1);
    __m128d c2 = _mm_min_pd(b2, b3), c3 = _mm_max_pd(b2, b3);
    AMR_SSE_SORT_INT2(c0) AMR_SSE_SORT_INT2(c1) AMR_SSE_SORT_INT2(c2) AMR_SSE_SORT_INT2(c3)
    #undef AMR_SSE_SORT_INT2
    v[0] = c0; v[1] = c1; v[2] = c2; v[3] = c3;
}

static __attribute__((target("sse4.2"), noinline))
int amr_sdm7_radix4_m8_sse42(
    const double * __restrict inputSamples,
    int sampleCount,
    int byteCount,
    double tailNextSample,
    uint8_t * __restrict dsdOutputBytes,
    int L,
    int isiOn,
    double ditherAmp,
    const AMRSDM7CoeffsC * __restrict c,
    AMRSDM7SlotC * __restrict slots, // [8]
    int * __restrict ioCurCount,
    double * __restrict ioPeakAmp,
    uint64_t * __restrict ioRng0,
    uint64_t * __restrict ioRng1
) {
    const double b0 = c->b0, a1 = c->a1, a2 = c->a2, a3 = c->a3;
    const double g1 = c->g1, g2 = c->g2, g3 = c->g3;
    const double c1 = c->c1, c2 = c->c2, c3 = c->c3;
    const double ff[7] = {c->ff0, c->ff1, c->ff2, c->ff3, c->ff4, c->ff5, c->ff6};
    const double o0[7] = {c->o0_0, c->o0_1, c->o0_2, c->o0_3, c->o0_4, c->o0_5, c->o0_6};
    const double o1[7] = {c->o1_0, c->o1_1, c->o1_2, c->o1_3, c->o1_4, c->o1_5, c->o1_6};

    double hv1[7], q0[7], q1[7], hp0_2[7], hp1_2[7];
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, ff, hv1);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, o0, q0);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, o1, q1);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, q0, hp0_2);
    amr_sdm7_transpose_A_step(a1, a2, a3, g1, g2, g3, c1, c2, c3, q1, hp1_2);

    const double dv1_b0 = ff[0] * b0;
    const double dv2_y0 = hv1[0] * b0, dv2_y1 = ff[0] * b0;
    const double dp0_y0 = hp0_2[0] * b0, dp0_y1 = q0[0] * b0, dp0_y2 = o0[0] * b0;
    const double dp1_y0 = hp1_2[0] * b0, dp1_y1 = q1[0] * b0, dp1_y2 = o1[0] * b0;

    __m128d s0[4], s1[4], s2[4], s3[4], s4[4], s5[4], s6[4], isi[4], cst[4];
    __m128i hst[4], act[4];
    int initCnt = *ioCurCount;
    if (initCnt < 1) initCnt = 1;
    if (initCnt > 8) initCnt = 8;

    for (int g = 0; g < 4; g++) {
        int b = g << 1;
        s0[g]  = _mm_setr_pd(slots[b].s0,   slots[b+1].s0);
        s1[g]  = _mm_setr_pd(slots[b].s1,   slots[b+1].s1);
        s2[g]  = _mm_setr_pd(slots[b].s2,   slots[b+1].s2);
        s3[g]  = _mm_setr_pd(slots[b].s3,   slots[b+1].s3);
        s4[g]  = _mm_setr_pd(slots[b].s4,   slots[b+1].s4);
        s5[g]  = _mm_setr_pd(slots[b].s5,   slots[b+1].s5);
        s6[g]  = _mm_setr_pd(slots[b].s6,   slots[b+1].s6);
        isi[g] = _mm_setr_pd(slots[b].isi,  slots[b+1].isi);
        cst[g] = _mm_setr_pd(slots[b].cost, slots[b+1].cost);
        hst[g] = _mm_set_epi64x((int64_t)slots[b+1].hist, (int64_t)slots[b].hist);
        act[g] = _mm_set_epi64x((initCnt > b+1) ? -1LL : 0LL, (initCnt > b) ? -1LL : 0LL);
    }

    double maxPeak = *ioPeakAmp;
    uint64_t rng0 = *ioRng0, rng1 = *ioRng1;

    const int effL = (L < 16) ? 16 : ((L > 28) ? 28 : ((L + 1) & ~1));
    const int shift2 = effL - 2;
    const uint64_t tbMask2Scalar = 3ULL << shift2;
    const __m128i tbMask2 = _mm_set1_epi64x((int64_t)tbMask2Scalar);
    const double disc1 = 0.955, disc2 = 0.955 * 0.955;
    const __m128d vDisc1 = _mm_set1_pd(disc1), vDisc2 = _mm_set1_pd(disc2);
    const __m128d vOne = _mm_set1_pd(1.0), vNegOne = _mm_set1_pd(-1.0), vZero = _mm_setzero_pd();
    const __m128d vInfKey = _mm_set1_pd(1.0e300);
    const __m128i vClear5 = _mm_set1_epi64x((int64_t)(~31ULL));

    const __m128d vA1 = _mm_set1_pd(a1), vA2 = _mm_set1_pd(a2), vA3 = _mm_set1_pd(a3);
    const __m128d vG1 = _mm_set1_pd(g1), vG2 = _mm_set1_pd(g2), vG3 = _mm_set1_pd(g3);
    const __m128d vC1 = _mm_set1_pd(c1), vC2 = _mm_set1_pd(c2), vC3 = _mm_set1_pd(c3);
    const __m128d vB0 = _mm_set1_pd(b0), vA1B0 = _mm_set1_pd(a1 * b0), vC1A1B0 = _mm_set1_pd(c1 * a1 * b0);
    const __m128d vDv1 = _mm_set1_pd(dv1_b0), vDp0y2 = _mm_set1_pd(dp0_y2), vDp1y2 = _mm_set1_pd(dp1_y2);
    const __m128d vC085 = _mm_set1_pd(0.85), vC025 = _mm_set1_pd(0.25);
    const __m128d vC010 = _mm_set1_pd(0.10), vC090 = _mm_set1_pd(0.90);
    const __m128d kv2_NN = _mm_set1_pd( dv2_y0 + dv2_y1), kp0_NN = _mm_set1_pd( dp0_y0 + dp0_y1), kp1_NN = _mm_set1_pd( dp1_y0 + dp1_y1);
    const __m128d kv2_NP = _mm_set1_pd( dv2_y0 - dv2_y1), kp0_NP = _mm_set1_pd( dp0_y0 - dp0_y1), kp1_NP = _mm_set1_pd( dp1_y0 - dp1_y1);
    const __m128d kv2_PN = _mm_set1_pd(-dv2_y0 + dv2_y1), kp0_PN = _mm_set1_pd(-dp0_y0 + dp0_y1), kp1_PN = _mm_set1_pd(-dp1_y0 + dp1_y1);
    const __m128d kv2_PP = _mm_set1_pd(-dv2_y0 - dv2_y1), kp0_PP = _mm_set1_pd(-dp0_y0 - dp0_y1), kp1_PP = _mm_set1_pd(-dp1_y0 - dp1_y1);

    uint64_t hFlat[8] __attribute__((aligned(32)));
    for (int g = 0; g < 4; g++) _mm_store_si128((__m128i *)&hFlat[g << 1], hst[g]);

    for (int byteIdx = 0; byteIdx < byteCount; byteIdx++) {
        uint8_t packedByte = 0;

        __m128d bpkV = vZero;
        for (int g = 0; g < 4; g++) {
            __m128d m0 = _mm_max_pd(_mm_max_pd(amr_sse42_abs_pd(s0[g]), amr_sse42_abs_pd(s1[g])),
                                    _mm_max_pd(amr_sse42_abs_pd(s2[g]), amr_sse42_abs_pd(s3[g])));
            __m128d m1 = _mm_max_pd(_mm_max_pd(amr_sse42_abs_pd(s4[g]), amr_sse42_abs_pd(s5[g])), amr_sse42_abs_pd(s6[g]));
            bpkV = _mm_max_pd(bpkV, _mm_max_pd(m0, m1));
        }
        double bytePk = _mm_cvtsd_f64(_mm_max_sd(bpkV, _mm_unpackhi_pd(bpkV, bpkV)));
        if (bytePk > maxPeak) maxPeak = bytePk;
        const int bBase = byteIdx << 3;
        const int fastByte = (bytePk <= 0.62
            && fabs(inputSamples[bBase]) <= 0.85 && fabs(inputSamples[bBase + 1]) <= 0.85
            && fabs(inputSamples[bBase + 2]) <= 0.85 && fabs(inputSamples[bBase + 3]) <= 0.85
            && fabs(inputSamples[bBase + 4]) <= 0.85 && fabs(inputSamples[bBase + 5]) <= 0.85
            && fabs(inputSamples[bBase + 6]) <= 0.85 && fabs(inputSamples[bBase + 7]) <= 0.85);

        for (int pairPos = 0; pairPos < 4; pairPos++) {
            int sampleIdx = bBase + (pairPos << 1);
            double u0 = inputSamples[sampleIdx];
            double u1 = inputSamples[sampleIdx + 1];
            double u2 = (sampleIdx + 2 < sampleCount) ? inputSamples[sampleIdx + 2] : tailNextSample;

            double d0 = 0.0, d1 = 0.0;
            if (ditherAmp > 0.0) {
                uint64_t r64 = rng0 + rng1, x64 = rng1 ^ rng0;
                rng0 = ((rng0 << 24) | (rng0 >> 40)) ^ x64 ^ (x64 << 16);
                rng1 = (x64 << 37) | (x64 >> 27);
                d0 = (((double)(r64 & 0xFFFFU) * 0x1.0p-16 - 0.5) + ((double)((r64 >> 16) & 0xFFFFU) * 0x1.0p-16 - 0.5)) * ditherAmp;
                d1 = (((double)((r64 >> 32) & 0xFFFFU) * 0x1.0p-16 - 0.5) + ((double)((r64 >> 48) & 0xFFFFU) * 0x1.0p-16 - 0.5)) * ditherAmp;
            }

            double maxPk = bytePk, maxHi = bytePk;
            __m128d mhVec[4] = { vZero, vZero, vZero, vZero };
            if (__builtin_expect(!fastByte, 0)) {
                __m128d pkAll = vZero, mhAll = vZero;
                for (int g = 0; g < 4; g++) {
                    __m128d mhg = _mm_max_pd(_mm_max_pd(amr_sse42_abs_pd(s3[g]), amr_sse42_abs_pd(s4[g])),
                                             _mm_max_pd(amr_sse42_abs_pd(s5[g]), amr_sse42_abs_pd(s6[g])));
                    mhVec[g] = mhg;
                    mhAll = _mm_max_pd(mhAll, mhg);
                    __m128d pkg = _mm_max_pd(_mm_max_pd(_mm_max_pd(amr_sse42_abs_pd(s0[g]), amr_sse42_abs_pd(s1[g])), amr_sse42_abs_pd(s2[g])), mhg);
                    pkAll = _mm_max_pd(pkAll, pkg);
                }
                maxPk = _mm_cvtsd_f64(_mm_max_sd(pkAll, _mm_unpackhi_pd(pkAll, pkAll)));
                maxHi = _mm_cvtsd_f64(_mm_max_sd(mhAll, _mm_unpackhi_pd(mhAll, mhAll)));
                if (maxPk > maxPeak) maxPeak = maxPk;
            }

            if (__builtin_expect(fastByte || (maxPk <= 1.18 && maxHi <= 1.13 && ((fabs(u0) <= 0.88 && fabs(u1) <= 0.88) || (maxPk <= 0.82 && fabs(u0) <= 0.97 && fabs(u1) <= 0.97))), 1)) {
                AMRSDM7ParentMid8X86 mid[8];
                double gByBr[4][8] __attribute__((aligned(64)));
                __m128d lo[4], hi[4];

                const __m128d vB0u0 = _mm_set1_pd(b0 * u0);
                const __m128d vB0u1 = _mm_set1_pd(b0 * u1);
                const __m128d bV0 = _mm_set1_pd(u0 + d0);
                const __m128d bV1 = _mm_set1_pd(u1 + d1);
                const __m128d bV2 = _mm_set1_pd(u2);
                const __m128d bP0 = _mm_set1_pd(o0[0] * b0 * u2);
                const __m128d bP1 = _mm_set1_pd(o1[0] * b0 * u2);

                for (int g = 0; g < 4; g++) {
                    __m128d t0 = _mm_add_pd(s0[g], vB0u0);
                    __m128d t1 = AMR_SSE_MLS(AMR_SSE_MLA(s1[g], s0[g], vA1), s2[g], vG1);
                    __m128d t2 = AMR_SSE_MLA(s2[g], t1, vC1);
                    __m128d t3 = AMR_SSE_MLS(AMR_SSE_MLA(s3[g], s2[g], vA2), s4[g], vG2);
                    __m128d t4 = AMR_SSE_MLA(s4[g], t3, vC2);
                    __m128d t5 = AMR_SSE_MLS(AMR_SSE_MLA(s5[g], s4[g], vA3), s6[g], vG3);
                    __m128d t6 = AMR_SSE_MLA(s6[g], t5, vC3);

                    __m128d r0mg = _mm_add_pd(t0, vB0u1);
                    __m128d r1mg = AMR_SSE_MLS(AMR_SSE_MLA(t1, t0, vA1), t2, vG1);
                    __m128d r2mg = AMR_SSE_MLA(t2, r1mg, vC1);
                    __m128d r3g  = AMR_SSE_MLS(AMR_SSE_MLA(t3, t2, vA2), t4, vG2);
                    __m128d r4g  = AMR_SSE_MLA(t4, r3g, vC2);
                    __m128d r5g  = AMR_SSE_MLS(AMR_SSE_MLA(t5, t4, vA3), t6, vG3);
                    __m128d r6g  = AMR_SSE_MLA(t6, r5g, vC3);

                    const int pA = g << 1, pB = pA + 1;
                    _mm_store_pd(&mid[pA].r0m, _mm_unpacklo_pd(r0mg, r1mg));
                    _mm_store_pd(&mid[pA].r2m, _mm_unpacklo_pd(r2mg, r3g));
                    _mm_store_pd(&mid[pA].r4,  _mm_unpacklo_pd(r4g,  r5g));
                    _mm_store_pd(&mid[pA].r6,  _mm_unpacklo_pd(r6g,  isi[g]));

                    _mm_store_pd(&mid[pB].r0m, _mm_unpackhi_pd(r0mg, r1mg));
                    _mm_store_pd(&mid[pB].r2m, _mm_unpackhi_pd(r2mg, r3g));
                    _mm_store_pd(&mid[pB].r4,  _mm_unpackhi_pd(r4g,  r5g));
                    _mm_store_pd(&mid[pB].r6,  _mm_unpackhi_pd(r6g,  isi[g]));

                    __m128d v0  = AMR_DOT7_SSE42(bV0, s0[g], s1[g], s2[g], s3[g], s4[g], s5[g], s6[g], ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                    __m128d v1M = AMR_DOT7_SSE42(bV1, t0, t1, t2, t3, t4, t5, t6, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                    __m128d v2M = AMR_DOT7_SSE42(bV2, r0mg, r1mg, r2mg, r3g, r4g, r5g, r6g, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                    __m128d p0M = AMR_DOT7_SSE42(bP0, r0mg, r1mg, r2mg, r3g, r4g, r5g, r6g, q0[0], q0[1], q0[2], q0[3], q0[4], q0[5], q0[6]);
                    __m128d p1M = AMR_DOT7_SSE42(bP1, r0mg, r1mg, r2mg, r3g, r4g, r5g, r6g, q1[0], q1[1], q1[2], q1[3], q1[4], q1[5], q1[6]);

                    __m128d dc2 = _mm_mul_pd(cst[g], vDisc2);
                    __m128d iNN = vZero, iNP = vZero, iPN = vZero, iPP = vZero;

                    if (__builtin_expect(!fastByte && maxPk > 0.83, 0)) {
                        __m128d vThr = _mm_set1_pd(c->softClipThreshold);
                        __m128d v24  = _mm_set1_pd(24.0);
                        __m128d shT = _mm_add_pd(_mm_add_pd(amr_sse42_ex2_v2(t1, vThr), amr_sse42_ex2_v2(t2, vThr)),
                                                 _mm_add_pd(_mm_add_pd(amr_sse42_ex2_v2(t3, vThr), amr_sse42_ex2_v2(t4, vThr)),
                                                            _mm_add_pd(amr_sse42_ex2_v2(t5, vThr), amr_sse42_ex2_v2(t6, vThr))));
                        __m128d shR = _mm_add_pd(_mm_add_pd(amr_sse42_ex2_v2(r3g, vThr), amr_sse42_ex2_v2(r4g, vThr)),
                                                 _mm_add_pd(amr_sse42_ex2_v2(r5g, vThr), amr_sse42_ex2_v2(r6g, vThr)));
                        __m128d baseB = AMR_SSE_MLA(shR, shT, vDisc1);
                        __m128d b0N = _mm_add_pd(AMR_SSE_MLA(baseB, amr_sse42_ex2_v2(_mm_add_pd(t0, vB0), vThr), vDisc1),
                                                 _mm_add_pd(amr_sse42_ex2_v2(_mm_add_pd(r1mg, vA1B0), vThr),
                                                            amr_sse42_ex2_v2(_mm_add_pd(r2mg, vC1A1B0), vThr)));
                        __m128d b0P = _mm_add_pd(AMR_SSE_MLA(baseB, amr_sse42_ex2_v2(_mm_sub_pd(t0, vB0), vThr), vDisc1),
                                                 _mm_add_pd(amr_sse42_ex2_v2(_mm_sub_pd(r1mg, vA1B0), vThr),
                                                            amr_sse42_ex2_v2(_mm_sub_pd(r2mg, vC1A1B0), vThr)));
                        __m128d exR0m = amr_sse42_ex2_v2(r0mg, vThr);
                        iNN = _mm_mul_pd(_mm_add_pd(b0N, amr_sse42_ex2_v2(_mm_add_pd(r0mg, _mm_add_pd(vB0, vB0)), vThr)), v24);
                        iNP = _mm_mul_pd(_mm_add_pd(b0N, exR0m), v24);
                        iPN = _mm_mul_pd(_mm_add_pd(b0P, exR0m), v24);
                        iPP = _mm_mul_pd(_mm_add_pd(b0P, amr_sse42_ex2_v2(_mm_sub_pd(r0mg, _mm_add_pd(vB0, vB0)), vThr)), v24);
                    }

                    if (__builtin_expect(isiOn, 1)) {
                        __m128d av0 = amr_sse42_abs_pd(v0), av1 = amr_sse42_abs_pd(v1M);
                        double minV0 = _mm_cvtsd_f64(_mm_min_sd(av0, _mm_unpackhi_pd(av0, av0)));
                        double minV1 = _mm_cvtsd_f64(_mm_min_sd(av1, _mm_unpackhi_pd(av1, av1)));
                        if (__builtin_expect(minV0 < 1.0e-4 || minV1 < (dv1_b0 + 1.0e-4), 0)) {
                            __m128d mhg = fastByte
                                ? _mm_max_pd(_mm_max_pd(amr_sse42_abs_pd(s3[g]), amr_sse42_abs_pd(s4[g])),
                                             _mm_max_pd(amr_sse42_abs_pd(s5[g]), amr_sse42_abs_pd(s6[g])))
                                : mhVec[g];
                            double v0A[2], v1mA[2], mhA[2], iA[2];
                            _mm_storeu_pd(v0A, v0); _mm_storeu_pd(v1mA, v1M);
                            _mm_storeu_pd(mhA, mhg); _mm_storeu_pd(iA, isi[g]);
                            double dNN[2] = {0,0}, dNP[2] = {0,0}, dPN[2] = {0,0}, dPP[2] = {0,0};
                            int hasLocalIsi = 0;
                            for (int k = 0; k < 2; k++) {
                                double vv1N = v1mA[k] + dv1_b0, vv1P = v1mA[k] - dv1_b0;
                                if (fabs(v0A[k]) < 1.0e-4 || fabs(vv1N) < 1.0e-4 || fabs(vv1P) < 1.0e-4) {
                                    hasLocalIsi = 1;
                                    uint64_t hk = hFlat[pA + k];
                                    uint64_t bp1 = hk & 1ULL, bp2 = (hk >> 1) & 1ULL;
                                    double p0N = disc1 * amr_sdm7_isi_micro_penalty(v0A[k], mhA[k], bp1, bp2, 0ULL, iA[k], c->isiLambda);
                                    double p0P = disc1 * amr_sdm7_isi_micro_penalty(v0A[k], mhA[k], bp1, bp2, 1ULL, iA[k], c->isiLambda);
                                    double iAfterN = 0.90 * iA[k] + ((bp1 != 0ULL) ? 0.10 : 0.0);
                                    double iAfterP = 0.90 * iA[k] + ((bp1 != 1ULL) ? 0.10 : 0.0);
                                    dNN[k] = p0N + amr_sdm7_isi_micro_penalty(vv1N, mhA[k], 0ULL, bp1, 0ULL, iAfterN, c->isiLambda);
                                    dNP[k] = p0N + amr_sdm7_isi_micro_penalty(vv1N, mhA[k], 0ULL, bp1, 1ULL, iAfterN, c->isiLambda);
                                    dPN[k] = p0P + amr_sdm7_isi_micro_penalty(vv1P, mhA[k], 1ULL, bp1, 0ULL, iAfterP, c->isiLambda);
                                    dPP[k] = p0P + amr_sdm7_isi_micro_penalty(vv1P, mhA[k], 1ULL, bp1, 1ULL, iAfterP, c->isiLambda);
                                }
                            }
                            if (hasLocalIsi) {
                                iNN = _mm_add_pd(iNN, _mm_loadu_pd(dNN));
                                iNP = _mm_add_pd(iNP, _mm_loadu_pd(dNP));
                                iPN = _mm_add_pd(iPN, _mm_loadu_pd(dPN));
                                iPP = _mm_add_pd(iPP, _mm_loadu_pd(dPP));
                            }
                        }
                    }

                    __m128d e0n = _mm_add_pd(v0, vOne), e0p = _mm_sub_pd(v0, vOne);
                    __m128d g0n = AMR_SSE_MLA(dc2, _mm_mul_pd(e0n, e0n), vDisc1);
                    __m128d g0p = AMR_SSE_MLA(dc2, _mm_mul_pd(e0p, e0p), vDisc1);
                    __m128d v1n = _mm_add_pd(v1M, vDv1), v1p = _mm_sub_pd(v1M, vDv1);
                    __m128d e1nn = _mm_add_pd(v1n, vOne), e1np = _mm_sub_pd(v1n, vOne);
                    __m128d e1pn = _mm_add_pd(v1p, vOne), e1pp = _mm_sub_pd(v1p, vOne);
                    __m128d gNN = _mm_add_pd(AMR_SSE_MLA(g0n, e1nn, e1nn), iNN);
                    __m128d gNP = _mm_add_pd(AMR_SSE_MLA(g0n, e1np, e1np), iNP);
                    __m128d gPN = _mm_add_pd(AMR_SSE_MLA(g0p, e1pn, e1pn), iPN);
                    __m128d gPP = _mm_add_pd(AMR_SSE_MLA(g0p, e1pp, e1pp), iPP);

                    _mm_store_pd(&gByBr[0][pA], gNN);
                    _mm_store_pd(&gByBr[1][pA], gNP);
                    _mm_store_pd(&gByBr[2][pA], gPN);
                    _mm_store_pd(&gByBr[3][pA], gPP);

                    const __m128d actD = _mm_castsi128_pd(act[g]);
                    const int64_t bId = (int64_t)(g << 3);
                    const __m128i idNN = _mm_set_epi64x(bId + 4LL, bId + 0LL);
                    const __m128i idNP = _mm_set_epi64x(bId + 5LL, bId + 1LL);
                    const __m128i idPN = _mm_set_epi64x(bId + 6LL, bId + 2LL);
                    const __m128i idPP = _mm_set_epi64x(bId + 7LL, bId + 3LL);

                    #define AMR_LOOK3_M8_SSE42(KV2, KP0, KP1, G2, KOUT, ID2) { \
                        __m128d v2 = _mm_add_pd(v2M, (KV2)); \
                        __m128d y2 = _mm_blendv_pd(vNegOne, vOne, _mm_cmpge_pd(v2, vZero)); \
                        __m128d e2 = _mm_sub_pd(v2, y2); \
                        __m128d p0 = AMR_SSE_MLS(_mm_add_pd(p0M, (KP0)), y2, vDp0y2); \
                        __m128d p1 = AMR_SSE_MLS(_mm_add_pd(p1M, (KP1)), y2, vDp1y2); \
                        __m128d f  = AMR_SSE_MLA(AMR_SSE_MLA((G2), _mm_mul_pd(e2, e2), vC085), \
                                                 AMR_SSE_MLA(_mm_mul_pd(p1, p1), p0, p0), vC025); \
                        __m128i tagged = _mm_or_si128(_mm_and_si128(_mm_castpd_si128(_mm_add_pd(f, vOne)), vClear5), (ID2)); \
                        KOUT = _mm_blendv_pd(vInfKey, _mm_castsi128_pd(tagged), actD); \
                    }
                    __m128d kNN, kNP, kPN, kPP;
                    AMR_LOOK3_M8_SSE42(kv2_NN, kp0_NN, kp1_NN, gNN, kNN, idNN)
                    AMR_LOOK3_M8_SSE42(kv2_NP, kp0_NP, kp1_NP, gNP, kNP, idNP)
                    AMR_LOOK3_M8_SSE42(kv2_PN, kp0_PN, kp1_PN, gPN, kPN, idPN)
                    AMR_LOOK3_M8_SSE42(kv2_PP, kp0_PP, kp1_PP, gPP, kPP, idPP)
                    #undef AMR_LOOK3_M8_SSE42

                    __m128d alo = _mm_min_pd(kNN, kNP), ahi = _mm_max_pd(kNN, kNP);
                    __m128d blo = _mm_min_pd(kPN, kPP), bhi = _mm_max_pd(kPN, kPP);
                    lo[g] = _mm_min_pd(alo, blo);
                    hi[g] = _mm_min_pd(_mm_max_pd(alo, blo), _mm_min_pd(ahi, bhi));
                }

                __m128d mLo = _mm_min_pd(_mm_min_pd(lo[0], lo[1]), _mm_min_pd(lo[2], lo[3]));
                __m128d bestKey = _mm_min_pd(mLo, _mm_shuffle_pd(mLo, mLo, 1));
                int bestCand = (int)((uint64_t)_mm_cvtsi128_si64(_mm_castpd_si128(bestKey)) & 31ULL);
                uint64_t bestHstScalar = hFlat[bestCand >> 2];
                uint64_t comm2 = (bestHstScalar >> shift2) & 3ULL;
                packedByte = (uint8_t)((packedByte << 2) | (uint8_t)comm2);

                __m128i commMasked = _mm_set1_epi64x((int64_t)(bestHstScalar & tbMask2Scalar));
                for (int g = 0; g < 4; g++) {
                    __m128d valD = _mm_castsi128_pd(_mm_and_si128(act[g], _mm_cmpeq_epi64(_mm_and_si128(hst[g], tbMask2), commMasked)));
                    lo[g] = _mm_blendv_pd(vInfKey, lo[g], valD);
                    hi[g] = _mm_blendv_pd(vInfKey, hi[g], valD);
                }

                amr_sse42_sort8_asc_pd(lo);
                amr_sse42_sort8_asc_pd(hi);
                __m128d win[4] = {
                    _mm_min_pd(lo[0], _mm_shuffle_pd(hi[3], hi[3], 1)),
                    _mm_min_pd(lo[1], _mm_shuffle_pd(hi[2], hi[2], 1)),
                    _mm_min_pd(lo[2], _mm_shuffle_pd(hi[1], hi[1], 1)),
                    _mm_min_pd(lo[3], _mm_shuffle_pd(hi[0], hi[0], 1))
                };
                amr_sse42_sort8_asc_pd(win);

                __m128d wg[4], winActD[4];
                for (int w = 0; w < 4; w++) {
                    winActD[w] = _mm_cmplt_pd(win[w], vInfKey);
                    act[w] = _mm_castpd_si128(winActD[w]);
                    __m128d ww = _mm_blendv_pd(bestKey, win[w], winActD[w]);

                    uint64_t wBits[2];
                    _mm_storeu_si128((__m128i *)wBits, _mm_castpd_si128(ww));
                    int c0i = (int)(wBits[0] & 31ULL), c1i = (int)(wBits[1] & 31ULL);
                    int p0i = c0i >> 2, p1i = c1i >> 2;
                    int br0 = c0i & 3,  br1 = c1i & 3;

                    __m128d a01 = _mm_load_pd(&mid[p0i].r0m), b01 = _mm_load_pd(&mid[p1i].r0m);
                    __m128d a23 = _mm_load_pd(&mid[p0i].r2m), b23 = _mm_load_pd(&mid[p1i].r2m);
                    __m128d a45 = _mm_load_pd(&mid[p0i].r4),  b45 = _mm_load_pd(&mid[p1i].r4);
                    __m128d a6i = _mm_load_pd(&mid[p0i].r6),  b6i = _mm_load_pd(&mid[p1i].r6);

                    __m128d wr0  = _mm_unpacklo_pd(a01, b01);
                    __m128d wr1  = _mm_unpackhi_pd(a01, b01);
                    __m128d wr2  = _mm_unpacklo_pd(a23, b23);
                    __m128d ns3  = _mm_unpackhi_pd(a23, b23);
                    __m128d ns4  = _mm_unpacklo_pd(a45, b45);
                    __m128d ns5  = _mm_unpackhi_pd(a45, b45);
                    __m128d ns6  = _mm_unpacklo_pd(a6i, b6i);
                    __m128d wIsi = _mm_unpackhi_pd(a6i, b6i);

                    __m128i br2   = _mm_set_epi64x(br1, br0);
                    __m128i b0Bit = _mm_set_epi64x((br1 >> 1) & 1, (br0 >> 1) & 1);
                    __m128i b1Bit = _mm_set_epi64x(br1 & 1, br0 & 1);
                    __m128i ph    = _mm_set_epi64x((int64_t)hFlat[p1i], (int64_t)hFlat[p0i]);

                    __m128d mB0 = _mm_castsi128_pd(_mm_cmpeq_epi64(b0Bit, _mm_set1_epi64x(1LL)));
                    __m128d mB1 = _mm_castsi128_pd(_mm_cmpeq_epi64(b1Bit, _mm_set1_epi64x(1LL)));
                    __m128d y0f = _mm_blendv_pd(vNegOne, vOne, mB0);
                    __m128d y1f = _mm_blendv_pd(vNegOne, vOne, mB1);

                    __m128d ns0 = AMR_SSE_MLS(wr0, _mm_add_pd(y0f, y1f), vB0);
                    __m128d ns1 = AMR_SSE_MLS(wr1, y0f, vA1B0);
                    __m128d ns2 = AMR_SSE_MLS(wr2, y0f, vC1A1B0);
                    if (__builtin_expect(!fastByte && maxPk > 0.94, 0)) {
                        ns0 = amr_sse42_soft_ceiling_v2(ns0); ns1 = amr_sse42_soft_ceiling_v2(ns1); ns2 = amr_sse42_soft_ceiling_v2(ns2);
                        ns3 = amr_sse42_soft_ceiling_v2(ns3); ns4 = amr_sse42_soft_ceiling_v2(ns4); ns5 = amr_sse42_soft_ceiling_v2(ns5);
                        ns6 = amr_sse42_soft_ceiling_v2(ns6);
                    }
                    s0[w] = ns0; s1[w] = ns1; s2[w] = ns2;
                    s3[w] = ns3; s4[w] = ns4; s5[w] = ns5; s6[w] = ns6;

                    wg[w] = _mm_setr_pd(gByBr[br0][p0i], gByBr[br1][p1i]);

                    __m128i pb = _mm_and_si128(ph, _mm_set1_epi64x(1LL));
                    wIsi = _mm_add_pd(_mm_mul_pd(wIsi, vC090), _mm_blendv_pd(vC010, vZero, _mm_castsi128_pd(_mm_cmpeq_epi64(pb, b0Bit))));
                    wIsi = _mm_add_pd(_mm_mul_pd(wIsi, vC090), _mm_blendv_pd(vC010, vZero, _mm_castsi128_pd(_mm_cmpeq_epi64(b0Bit, b1Bit))));
                    isi[w] = wIsi;
                    hst[w] = _mm_or_si128(_mm_slli_epi64(ph, 2), br2);
                }

                __m128d mG = _mm_min_pd(
                    _mm_min_pd(_mm_blendv_pd(vInfKey, wg[0], winActD[0]), _mm_blendv_pd(vInfKey, wg[1], winActD[1])),
                    _mm_min_pd(_mm_blendv_pd(vInfKey, wg[2], winActD[2]), _mm_blendv_pd(vInfKey, wg[3], winActD[3]))
                );
                __m128d minGV = _mm_min_pd(mG, _mm_shuffle_pd(mG, mG, 1));
                for (int w = 0; w < 4; w++) {
                    cst[w] = _mm_max_pd(vZero, _mm_sub_pd(wg[w], minGV));
                    _mm_store_si128((__m128i *)&hFlat[w << 1], hst[w]);
                }
            } else {
                double ps[7][8], pIsi[8], pCst[8];
                uint64_t pHst[8], actArr[8];
                for (int g = 0; g < 4; g++) {
                    int b = g << 1;
                    _mm_storeu_pd(&ps[0][b], s0[g]); _mm_storeu_pd(&ps[1][b], s1[g]); _mm_storeu_pd(&ps[2][b], s2[g]);
                    _mm_storeu_pd(&ps[3][b], s3[g]); _mm_storeu_pd(&ps[4][b], s4[g]); _mm_storeu_pd(&ps[5][b], s5[g]);
                    _mm_storeu_pd(&ps[6][b], s6[g]); _mm_storeu_pd(&pIsi[b], isi[g]); _mm_storeu_pd(&pCst[b], cst[g]);
                    _mm_storeu_si128((__m128i *)&pHst[b], hst[g]);
                    _mm_storeu_si128((__m128i *)&actArr[b], act[g]);
                }

                for (int sub = 0; sub < 2; sub++) {
                    double uu0 = (sub == 0) ? u0 : u1;
                    double uu1 = (sub == 0) ? u1 : u2;
                    double dd  = (sub == 0) ? d0 : d1;
                    double candS[16][7], candG[16], candF[16], candIsi[16];
                    uint64_t candH[16];
                    for (int p = 0; p < 8; p++) {
                        if (!actArr[p]) { candF[2*p] = 1e300; candF[2*p+1] = 1e300; continue; }
                        amr_sdm7_eval_overload_lane(
                            ps[0][p], ps[1][p], ps[2][p], ps[3][p], ps[4][p], ps[5][p], ps[6][p],
                            pIsi[p], pHst[p], disc1 * pCst[p], dd, uu0, uu1, isiOn, c,
                            candS[2*p], &candG[2*p], &candF[2*p],
                            candS[2*p+1], &candG[2*p+1], &candF[2*p+1]
                        );
                        candH[2*p] = pHst[p] << 1;
                        candH[2*p+1] = (pHst[p] << 1) | 1ULL;
                        candIsi[2*p] = 0.90 * pIsi[p] + (((pHst[p] & 1ULL) != 0ULL) ? 0.10 : 0.0);
                        candIsi[2*p+1] = 0.90 * pIsi[p] + (((pHst[p] & 1ULL) != 1ULL) ? 0.10 : 0.0);
                    }
                    int bestC = 0;
                    for (int i = 1; i < 16; i++) if (candF[i] < candF[bestC]) bestC = i;
                    uint64_t commBit = (candH[bestC] >> effL) & 1ULL;
                    packedByte = (uint8_t)((packedByte << 1) | (uint8_t)commBit);
                    int validIdx[16], vCnt = 0;
                    for (int i = 0; i < 16; i++) if (candF[i] < 1e299 && ((candH[i] >> effL) & 1ULL) == commBit) validIdx[vCnt++] = i;
                    int keep = vCnt < 8 ? vCnt : 8;
                    double minG = 1e300;
                    int chosen[8] = {0,0,0,0,0,0,0,0};
                    for (int s = 0; s < keep; s++) {
                        int bp = s;
                        for (int q = s + 1; q < vCnt; q++) if (candF[validIdx[q]] < candF[validIdx[bp]]) bp = q;
                        int tmp = validIdx[s]; validIdx[s] = validIdx[bp]; validIdx[bp] = tmp;
                        chosen[s] = validIdx[s];
                        if (candG[chosen[s]] < minG) minG = candG[chosen[s]];
                    }
                    for (int s = keep; s < 8; s++) chosen[s] = chosen[0];
                    for (int s = 0; s < 8; s++) {
                        int ci = chosen[s];
                        for (int m = 0; m < 7; m++) ps[m][s] = candS[ci][m];
                        pIsi[s] = candIsi[ci];
                        pCst[s] = fmax(0.0, candG[ci] - minG);
                        pHst[s] = candH[ci];
                        actArr[s] = (s < keep) ? ~0ULL : 0ULL;
                    }
                }
                for (int g = 0; g < 4; g++) {
                    int b = g << 1;
                    s0[g] = _mm_loadu_pd(&ps[0][b]); s1[g] = _mm_loadu_pd(&ps[1][b]); s2[g] = _mm_loadu_pd(&ps[2][b]);
                    s3[g] = _mm_loadu_pd(&ps[3][b]); s4[g] = _mm_loadu_pd(&ps[4][b]); s5[g] = _mm_loadu_pd(&ps[5][b]);
                    s6[g] = _mm_loadu_pd(&ps[6][b]); isi[g] = _mm_loadu_pd(&pIsi[b]); cst[g] = _mm_loadu_pd(&pCst[b]);
                    hst[g] = _mm_loadu_si128((const __m128i *)&pHst[b]);
                    act[g] = _mm_loadu_si128((const __m128i *)&actArr[b]);
                    _mm_store_si128((__m128i *)&hFlat[b], hst[g]);
                }
                bytePk = 1.25;
            }
        }
        dsdOutputBytes[byteIdx] = packedByte;
    }

    double ps[7][8], pIsi[8], pCst[8];
    uint64_t pHst[8], actArr[8];
    for (int g = 0; g < 4; g++) {
        int b = g << 1;
        _mm_storeu_pd(&ps[0][b], s0[g]); _mm_storeu_pd(&ps[1][b], s1[g]); _mm_storeu_pd(&ps[2][b], s2[g]);
        _mm_storeu_pd(&ps[3][b], s3[g]); _mm_storeu_pd(&ps[4][b], s4[g]); _mm_storeu_pd(&ps[5][b], s5[g]);
        _mm_storeu_pd(&ps[6][b], s6[g]); _mm_storeu_pd(&pIsi[b], isi[g]); _mm_storeu_pd(&pCst[b], cst[g]);
        _mm_storeu_si128((__m128i *)&pHst[b], hst[g]);
        _mm_storeu_si128((__m128i *)&actArr[b], act[g]);
    }
    int cnt = 0;
    for (int k = 0; k < 8; k++) {
        if (actArr[k]) {
            slots[cnt].s0 = ps[0][k]; slots[cnt].s1 = ps[1][k]; slots[cnt].s2 = ps[2][k];
            slots[cnt].s3 = ps[3][k]; slots[cnt].s4 = ps[4][k]; slots[cnt].s5 = ps[5][k];
            slots[cnt].s6 = ps[6][k]; slots[cnt].isi = pIsi[k];
            slots[cnt].cost = pCst[k]; slots[cnt].hist = pHst[k];
            cnt++;
        }
    }
    if (cnt == 0) {
        slots[0].s0 = ps[0][0]; slots[0].s1 = ps[1][0]; slots[0].s2 = ps[2][0];
        slots[0].s3 = ps[3][0]; slots[0].s4 = ps[4][0]; slots[0].s5 = ps[5][0];
        slots[0].s6 = ps[6][0]; slots[0].isi = pIsi[0];
        slots[0].cost = pCst[0]; slots[0].hist = pHst[0];
        cnt = 1;
    }
    for (int k = cnt; k < 8; k++) slots[k] = slots[0];
    *ioCurCount = cnt;
    *ioPeakAmp = maxPeak;
    *ioRng0 = rng0; *ioRng1 = rng1;
    return 1;
}

int amr_sdm7_radix4_m8_neon(
    const double *inputSamples, int sampleCount, int byteCount, double tailNextSample,
    uint8_t *dsdOutputBytes, int L, int isiOn, double ditherAmp, const AMRSDM7CoeffsC *c,
    AMRSDM7SlotC *slots, int *ioCurCount, double *ioPeakAmp, uint64_t *ioRng0, uint64_t *ioRng1
) {
    int isa = amr_x86_resolve_isa();
    if (isa >= 3) {
        return amr_sdm7_radix4_m8_avx2(
            inputSamples, sampleCount, byteCount, tailNextSample,
            dsdOutputBytes, L, isiOn, ditherAmp, c, slots, ioCurCount, ioPeakAmp, ioRng0, ioRng1
        );
    }
    if (isa >= 2) {
        return amr_sdm7_radix4_m8_sse42(
            inputSamples, sampleCount, byteCount, tailNextSample,
            dsdOutputBytes, L, isiOn, ditherAmp, c, slots, ioCurCount, ioPeakAmp, ioRng0, ioRng1
        );
    }
    return 0;
}

#endif /* AMR_SDM7_X86_SIMD_H */
