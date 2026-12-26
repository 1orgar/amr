// Compiled ARM64 NEON & x86_64 AVX2+FMA / SSE4.2 Radix-4 SDM7 Kernels.
#include "include/sdm7_neon.h"
#include <math.h>
#include <string.h>

static inline void amr_sdm7_transpose_A_step(
    double a1, double a2, double a3,
    double g1, double g2, double g3,
    double c1, double c2, double c3,
    const double w[7], double h[7]
) {
    double w12 = w[1] + c1 * w[2];
    double w34 = w[3] + c2 * w[4];
    double w56 = w[5] + c3 * w[6];
    h[0] = w[0] + a1 * w12;
    h[1] = w12;
    h[2] = -g1 * w12 + w[2] + a2 * w34;
    h[3] = w34;
    h[4] = -g2 * w34 + w[4] + a3 * w56;
    h[5] = w56;
    h[6] = -g3 * w56 + w[6];
}

static inline double amr_sdm7_soft_ceiling_scalar(double x) {
    double ax = fabs(x);
    if (ax <= 1.20) return x;
    double ov = ax - 1.20;
    double sat = 1.20 + (0.16 * ov) / (0.16 + ov);
    return x >= 0.0 ? sat : -sat;
}

static inline double amr_sdm7_isi_micro_penalty(
    double v, double maxHi, uint64_t bPrev1, uint64_t bPrev2,
    uint64_t candBit, double prevIsi, double isiLambda
) {
    double av = fabs(v);
    if (av >= 1.0e-4 || maxHi >= 0.14 || candBit == bPrev1) return 0.0;
    double w = 1.0 - av * 1.0e4;
    double pulse = (bPrev1 != bPrev2) ? 1.5e-4 : 0.0;
    double chat = prevIsi > 0.46 ? (prevIsi - 0.46) : 0.0;
    return isiLambda * (w * w) * (pulse + 6.0e-4 * chat);
}

static inline void amr_sdm7_eval_overload_lane(
    double ps0, double ps1, double ps2, double ps3, double ps4, double ps5, double ps6,
    double prevIsi, uint64_t pHist, double baseCost, double dither,
    double u0, double u1, int isiOn, const AMRSDM7CoeffsC *c,
    double *outRN, double *outGN, double *outFN,
    double *outRP, double *outGP, double *outFP
) {
    double maxHi = fmax(fmax(fabs(ps3), fabs(ps4)), fmax(fabs(ps5), fabs(ps6)));
    double v0;
    if (maxHi <= 1.14) {
        v0 = u0 + dither + c->ff0*ps0 + c->ff1*ps1 + c->ff2*ps2 + c->ff3*ps3 + c->ff4*ps4 + c->ff5*ps5 + c->ff6*ps6;
    } else {
        double gov = fmin(0.85, (maxHi - 1.14) * (1.0 / 0.30));
        v0 = u0 + dither + (c->ff0*ps0 + c->ff1*ps1 + c->ff2*ps2)
           + (1.0 - 0.50*gov)*(c->ff3*ps3 + c->ff4*ps4)
           + (1.0 - 0.85*gov)*(c->ff5*ps5 + c->ff6*ps6);
    }

    double gov1 = (maxHi > 1.14) ? fmin(0.85, (maxHi - 1.14) * (1.0 / 0.30)) : 0.0;
    double a2s = (gov1 > 0.0) ? (1.0 - 0.45 * gov1) : 1.0;
    double a3s = (gov1 > 0.0) ? (1.0 - 0.80 * gov1) : 1.0;

    double raw1 = ps1 + c->a1 * ps0 - c->g1 * ps2;
    double ns1 = amr_sdm7_soft_ceiling_scalar(raw1);
    double raw2 = ps2 + c->c1 * ns1;
    double ns2 = amr_sdm7_soft_ceiling_scalar(raw2);

    double raw3 = ps3 + (a2s * c->a2) * ps2 - c->g2 * ps4;
    double ns3 = amr_sdm7_soft_ceiling_scalar(raw3);
    double raw4 = ps4 + c->c2 * ns3;
    double ns4 = amr_sdm7_soft_ceiling_scalar(raw4);

    double raw5 = ps5 + (a3s * c->a3) * ps4 - c->g3 * ps6;
    double ns5 = amr_sdm7_soft_ceiling_scalar(raw5);
    double raw6 = ps6 + c->c3 * ns5;
    double ns6 = amr_sdm7_soft_ceiling_scalar(raw6);

    double thr = c->softClipThreshold;
    double ex1 = fmax(0.0, fabs(raw1) - thr), ex2 = fmax(0.0, fabs(raw2) - thr);
    double ex3 = fmax(0.0, fabs(raw3) - thr), ex4 = fmax(0.0, fabs(raw4) - thr);
    double ex5 = fmax(0.0, fabs(raw5) - thr), ex6 = fmax(0.0, fabs(raw6) - thr);
    double shBar = ex1*ex1 + ex2*ex2 + ex3*ex3 + ex4*ex4 + ex5*ex5 + ex6*ex6;

    uint64_t bPrev1 = pHist & 1ULL, bPrev2 = (pHist >> 1) & 1ULL;

    for (int br = 0; br < 2; br++) {
        double y0 = br ? 1.0 : -1.0;
        double raw0 = ps0 + c->b0 * (u0 - y0);
        double ns0 = amr_sdm7_soft_ceiling_scalar(raw0);
        double ex0 = fmax(0.0, fabs(raw0) - thr);
        double bar1 = shBar + ex0 * ex0;
        double e0 = v0 - y0;
        double isiPen = isiOn ? amr_sdm7_isi_micro_penalty(v0, maxHi, bPrev1, bPrev2, (uint64_t)br, prevIsi, c->isiLambda) : 0.0;
        double g = baseCost + e0 * e0 + 24.0 * bar1 + isiPen;

        double maxHi2 = fmax(fmax(fabs(ns3), fabs(ns4)), fmax(fabs(ns5), fabs(ns6)));
        double v1;
        if (maxHi2 <= 1.14) {
            v1 = u1 + c->ff0*ns0 + c->ff1*ns1 + c->ff2*ns2 + c->ff3*ns3 + c->ff4*ns4 + c->ff5*ns5 + c->ff6*ns6;
        } else {
            double gov2 = fmin(0.85, (maxHi2 - 1.14) * (1.0 / 0.30));
            v1 = u1 + (c->ff0*ns0 + c->ff1*ns1 + c->ff2*ns2)
               + (1.0 - 0.50*gov2)*(c->ff3*ns3 + c->ff4*ns4)
               + (1.0 - 0.85*gov2)*(c->ff5*ns5 + c->ff6*ns6);
        }
        double y1 = (v1 >= 0.0) ? 1.0 : -1.0;
        double e1 = v1 - y1;
        double gov2 = (maxHi2 > 1.14) ? fmin(0.85, (maxHi2 - 1.14) * (1.0 / 0.30)) : 0.0;
        double a2s2 = (gov2 > 0.0) ? (1.0 - 0.45 * gov2) : 1.0;
        double a3s2 = (gov2 > 0.0) ? (1.0 - 0.80 * gov2) : 1.0;

        double r2_0 = ns0 + c->b0 * (u1 - y1);
        double r2_1 = ns1 + c->a1 * ns0 - c->g1 * ns2;
        double s2_1 = amr_sdm7_soft_ceiling_scalar(r2_1);
        double r2_2 = ns2 + c->c1 * s2_1;
        double r2_3 = ns3 + (a2s2 * c->a2) * ns2 - c->g2 * ns4;
        double s2_3 = amr_sdm7_soft_ceiling_scalar(r2_3);
        double r2_4 = ns4 + c->c2 * s2_3;
        double r2_5 = ns5 + (a3s2 * c->a3) * ns4 - c->g3 * ns6;
        double s2_5 = amr_sdm7_soft_ceiling_scalar(r2_5);
        double r2_6 = ns6 + c->c3 * s2_5;

        double s2_0 = amr_sdm7_soft_ceiling_scalar(r2_0), s2_2 = amr_sdm7_soft_ceiling_scalar(r2_2);
        double s2_4 = amr_sdm7_soft_ceiling_scalar(r2_4), s2_6 = amr_sdm7_soft_ceiling_scalar(r2_6);

        double b2_0 = fmax(0.0, fabs(r2_0)-thr), b2_1 = fmax(0.0, fabs(r2_1)-thr), b2_2 = fmax(0.0, fabs(r2_2)-thr);
        double b2_3 = fmax(0.0, fabs(r2_3)-thr), b2_4 = fmax(0.0, fabs(r2_4)-thr), b2_5 = fmax(0.0, fabs(r2_5)-thr), b2_6 = fmax(0.0, fabs(r2_6)-thr);
        double bar2 = b2_0*b2_0 + b2_1*b2_1 + b2_2*b2_2 + b2_3*b2_3 + b2_4*b2_4 + b2_5*b2_5 + b2_6*b2_6;

        double p0 = c->o0_0*s2_0 + c->o0_1*s2_1 + c->o0_2*s2_2 + c->o0_3*s2_3 + c->o0_4*s2_4 + c->o0_5*s2_5 + c->o0_6*s2_6;
        double p1 = c->o1_0*s2_0 + c->o1_1*s2_1 + c->o1_2*s2_2 + c->o1_3*s2_3 + c->o1_4*s2_4 + c->o1_5*s2_5 + c->o1_6*s2_6;
        double f = g + 0.85 * (e1 * e1) + 0.25 * (p0 * p0 + p1 * p1) + 36.0 * bar2;

        if (br == 0) {
            outRN[0] = ns0; outRN[1] = ns1; outRN[2] = ns2; outRN[3] = ns3; outRN[4] = ns4; outRN[5] = ns5; outRN[6] = ns6;
            *outGN = g; *outFN = f;
        } else {
            outRP[0] = ns0; outRP[1] = ns1; outRP[2] = ns2; outRP[3] = ns3; outRP[4] = ns4; outRP[5] = ns5; outRP[6] = ns6;
            *outGP = g; *outFP = f;
        }
    }
}

#if defined(__aarch64__) && defined(__ARM_NEON)

#include <arm_neon.h>

#pragma clang fp contract(fast)

int amr_sdm7_active_simd_isa(void) {
    return 1;
}

void amr_sdm7_x86_force_isa_for_testing(int level) {
    (void)level;
}

static inline float64x2_t amr_sdm7_ex2_v2(float64x2_t x, float64x2_t vThr) {
    const float64x2_t vZ = vdupq_n_f64(0.0);
    float64x2_t e = vmaxnmq_f64(vZ, vsubq_f64(vabsq_f64(x), vThr));
    return vmulq_f64(e, e);
}

static inline float64x2_t amr_sdm7_soft_ceiling_v2(float64x2_t x) {
    const float64x2_t c120 = vdupq_n_f64(1.20);
    float64x2_t ax = vabsq_f64(x);
    if (__builtin_expect(vmaxnmvq_f64(ax) <= 1.20, 1)) return x;
    const float64x2_t c016 = vdupq_n_f64(0.16);
    const float64x2_t vZ = vdupq_n_f64(0.0);
    float64x2_t ov = vmaxnmq_f64(vZ, vsubq_f64(ax, c120));
    float64x2_t sat = vaddq_f64(c120, vdivq_f64(vmulq_f64(c016, ov), vaddq_f64(c016, ov)));
    return vbslq_f64(vcltq_f64(x, vZ), vnegq_f64(sat), sat);
}

#define AMR_DOT7_BALANCED_F64(BASE, S0, S1, S2, S3, S4, S5, S6, W0, W1, W2, W3, W4, W5, W6) \
    vaddq_f64( \
        vfmaq_n_f64(vfmaq_n_f64(vfmaq_n_f64(BASE, S0, W0), S1, W1), S2, W2), \
        vfmaq_n_f64(vfmaq_n_f64(vfmaq_n_f64(vmulq_n_f64(S3, W3), S4, W4), S5, W5), S6, W6) \
    )

// ============================================================================
// 1. Radix-4 (2-bit-per-step) Pure-NEON M=1 Kernel (4 two-bit branches/pair)
// ============================================================================
int amr_sdm7_radix4_m1_neon(
    const double * __restrict inputSamples,
    int sampleCount,
    int byteCount,
    double tailNextSample,
    uint8_t * __restrict dsdOutputBytes,
    int L,
    int isiOn,
    double ditherAmp,
    const AMRSDM7CoeffsC * __restrict c,
    AMRSDM7SlotC * __restrict slots, // [1]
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

    const float64x2_t vOne = vdupq_n_f64(1.0), vNegOne = vdupq_n_f64(-1.0), vZero = vdupq_n_f64(0.0);
    // Lane 0 = y1=-1, Lane 1 = y1=+1; Vector A = y0=-1 (NN, NP), Vector B = y0=+1 (PN, PP)
    const float64x2_t vy1 = { -1.0, +1.0 };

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

                // Evaluate A=(NN, NP) and B=(PN, PP) in 2 parallel float64x2_t vectors!
                float64x2_t e1A = vsubq_f64(vdupq_n_f64(v1m + dv1_b0), vy1);
                float64x2_t e1B = vsubq_f64(vdupq_n_f64(v1m - dv1_b0), vy1);
                float64x2_t gA  = vfmaq_f64(vdupq_n_f64(g0N), e1A, e1A);
                float64x2_t gB  = vfmaq_f64(vdupq_n_f64(g0P), e1B, e1B);


                float64x2_t v2A = vfmsq_n_f64(vdupq_n_f64(v2m + dv2_y0), vy1, dv2_y1);
                float64x2_t y2A = vbslq_f64(vcgeq_f64(v2A, vZero), vOne, vNegOne);
                float64x2_t e2A = vsubq_f64(v2A, y2A);
                float64x2_t p0A = vfmsq_n_f64(vfmsq_n_f64(vdupq_n_f64(p0m + dp0_y0), vy1, dp0_y1), y2A, dp0_y2);
                float64x2_t p1A = vfmsq_n_f64(vfmsq_n_f64(vdupq_n_f64(p1m + dp1_y0), vy1, dp1_y1), y2A, dp1_y2);
                float64x2_t fA  = vfmaq_n_f64(vfmaq_n_f64(gA, vmulq_f64(e2A, e2A), 0.85), vfmaq_f64(vmulq_f64(p0A, p0A), p1A, p1A), 0.25);

                float64x2_t v2B = vfmsq_n_f64(vdupq_n_f64(v2m - dv2_y0), vy1, dv2_y1);
                float64x2_t y2B = vbslq_f64(vcgeq_f64(v2B, vZero), vOne, vNegOne);
                float64x2_t e2B = vsubq_f64(v2B, y2B);
                float64x2_t p0B = vfmsq_n_f64(vfmsq_n_f64(vdupq_n_f64(p0m - dp0_y0), vy1, dp0_y1), y2B, dp0_y2);
                float64x2_t p1B = vfmsq_n_f64(vfmsq_n_f64(vdupq_n_f64(p1m - dp1_y0), vy1, dp1_y1), y2B, dp1_y2);
                float64x2_t fB  = vfmaq_n_f64(vfmaq_n_f64(gB, vmulq_f64(e2B, e2B), 0.85), vfmaq_f64(vmulq_f64(p0B, p0B), p1B, p1B), 0.25);

                double f0 = vgetq_lane_f64(fA, 0), f1 = vgetq_lane_f64(fA, 1);
                double f2 = vgetq_lane_f64(fB, 0), f3 = vgetq_lane_f64(fB, 1);
                double mA = f0 <= f1 ? f0 : f1; int iA = f0 <= f1 ? 0 : 1;
                double mB = f2 <= f3 ? f2 : f3; int iB = f2 <= f3 ? 2 : 3;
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
// 2. Radix-4 (2-bit-per-step) Pure-NEON M=2 Kernel (8 two-bit branches/pair)
//    ~1.74 ms/tile on M5 (~3.74 ms = 32% P-core on M1), 217.2 dB SNR on Balanced!
// ============================================================================
int amr_sdm7_radix4_m2_neon(
    const double * __restrict inputSamples,
    int sampleCount,
    int byteCount,
    double tailNextSample,
    uint8_t * __restrict dsdOutputBytes,
    int L,
    int isiOn,
    double ditherAmp,
    const AMRSDM7CoeffsC * __restrict c,
    AMRSDM7SlotC * __restrict slots, // [2]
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

    float64x2_t s0  = { slots[0].s0, slots[1].s0 }, s1 = { slots[0].s1, slots[1].s1 };
    float64x2_t s2  = { slots[0].s2, slots[1].s2 }, s3 = { slots[0].s3, slots[1].s3 };
    float64x2_t s4  = { slots[0].s4, slots[1].s4 }, s5 = { slots[0].s5, slots[1].s5 };
    float64x2_t s6  = { slots[0].s6, slots[1].s6 }, isi = { slots[0].isi, slots[1].isi };
    float64x2_t cst = { slots[0].cost, slots[1].cost };
    uint64x2_t  hst = { slots[0].hist, slots[1].hist };
    uint64x2_t  act = { ~0ULL, (*ioCurCount >= 2) ? ~0ULL : 0ULL };

    double maxPeak = *ioPeakAmp;
    uint64_t rng0 = *ioRng0, rng1 = *ioRng1;

    const int effL = (L < 8) ? 8 : ((L > 28) ? 28 : ((L + 1) & ~1));
    const int shift2 = effL - 2;
    const uint64x2_t tbMask2 = vdupq_n_u64(3ULL << shift2);
    const int64x2_t vNegShift2 = vdupq_n_s64(-shift2);
    const double disc1 = 0.92, disc2 = 0.92 * 0.92;

    const float64x2_t vOne = vdupq_n_f64(1.0), vNegOne = vdupq_n_f64(-1.0), vZero = vdupq_n_f64(0.0);
    const float64x2_t vInfKey = vdupq_n_f64(1.0e300);
    const uint64x2_t vClear3 = vdupq_n_u64(~7ULL);
    const uint64x2_t idNN = {0ULL, 4ULL}, idNP = {1ULL, 5ULL}, idPN = {2ULL, 6ULL}, idPP = {3ULL, 7ULL};
    const uint8x16_t byteBase = {0,1,2,3,4,5,6,7, 0,1,2,3,4,5,6,7};
    const uint8x16_t broadcastLo8 = {0,0,0,0,0,0,0,0, 8,8,8,8,8,8,8,8};

    for (int byteIdx = 0; byteIdx < byteCount; byteIdx++) {
        uint64x2_t byteAcc = vdupq_n_u64(0);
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

            float64x2_t pk = vmaxnmq_f64(vmaxnmq_f64(vmaxnmq_f64(vabsq_f64(s0), vabsq_f64(s1)), vmaxnmq_f64(vabsq_f64(s2), vabsq_f64(s3))),
                                         vmaxnmq_f64(vmaxnmq_f64(vabsq_f64(s4), vabsq_f64(s5)), vabsq_f64(s6)));

            double maxPk = vmaxnmvq_f64(pk);
            double maxHi = vmaxnmvq_f64(vmaxnmq_f64(vmaxnmq_f64(vabsq_f64(s3), vabsq_f64(s4)), vmaxnmq_f64(vabsq_f64(s5), vabsq_f64(s6))));

            if (__builtin_expect(maxPk <= 1.18 && maxHi <= 1.13 && ((fabs(u0) <= 0.88 && fabs(u1) <= 0.88) || (maxPk <= 0.82 && fabs(u0) <= 0.97 && fabs(u1) <= 0.97)), 1)) {
                float64x2_t t0 = vaddq_f64(s0, vdupq_n_f64(b0 * u0));
                float64x2_t t1 = vfmsq_n_f64(vfmaq_n_f64(s1, s0, a1), s2, g1);
                float64x2_t t2 = vfmaq_n_f64(s2, t1, c1);
                float64x2_t t3 = vfmsq_n_f64(vfmaq_n_f64(s3, s2, a2), s4, g2);
                float64x2_t t4 = vfmaq_n_f64(s4, t3, c2);
                float64x2_t t5 = vfmsq_n_f64(vfmaq_n_f64(s5, s4, a3), s6, g3);
                float64x2_t t6 = vfmaq_n_f64(s6, t5, c3);

                float64x2_t r0m = vaddq_f64(t0, vdupq_n_f64(b0 * u1));
                float64x2_t r1m = vfmsq_n_f64(vfmaq_n_f64(t1, t0, a1), t2, g1);
                float64x2_t r2m = vfmaq_n_f64(t2, r1m, c1);
                float64x2_t r3  = vfmsq_n_f64(vfmaq_n_f64(t3, t2, a2), t4, g2);
                float64x2_t r4  = vfmaq_n_f64(t4, r3, c2);
                float64x2_t r5  = vfmsq_n_f64(vfmaq_n_f64(t5, t4, a3), t6, g3);
                float64x2_t r6  = vfmaq_n_f64(t6, r5, c3);

                float64x2_t v0  = AMR_DOT7_BALANCED_F64(vdupq_n_f64(u0 + d0), s0, s1, s2, s3, s4, s5, s6, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                float64x2_t v1M = AMR_DOT7_BALANCED_F64(vdupq_n_f64(u1 + d1), t0, t1, t2, t3, t4, t5, t6, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                float64x2_t v2M = AMR_DOT7_BALANCED_F64(vdupq_n_f64(u2),      r0m, r1m, r2m, r3, r4, r5, r6, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                float64x2_t p0M = AMR_DOT7_BALANCED_F64(vdupq_n_f64(o0[0]*b0*u2), r0m, r1m, r2m, r3, r4, r5, r6, q0[0], q0[1], q0[2], q0[3], q0[4], q0[5], q0[6]);
                float64x2_t p1M = AMR_DOT7_BALANCED_F64(vdupq_n_f64(o1[0]*b0*u2), r0m, r1m, r2m, r3, r4, r5, r6, q1[0], q1[1], q1[2], q1[3], q1[4], q1[5], q1[6]);

                float64x2_t dc2 = vmulq_n_f64(cst, disc2);
                float64x2_t e0N = vaddq_f64(v0, vOne), e0P = vsubq_f64(v0, vOne);
                float64x2_t g0N = vfmaq_n_f64(dc2, vmulq_f64(e0N, e0N), disc1);
                float64x2_t g0P = vfmaq_n_f64(dc2, vmulq_f64(e0P, e0P), disc1);

                float64x2_t v1_N = vaddq_f64(v1M, vdupq_n_f64(dv1_b0));
                float64x2_t v1_P = vsubq_f64(v1M, vdupq_n_f64(dv1_b0));
                float64x2_t e1_NN = vaddq_f64(v1_N, vOne), e1_NP = vsubq_f64(v1_N, vOne);
                float64x2_t e1_PN = vaddq_f64(v1_P, vOne), e1_PP = vsubq_f64(v1_P, vOne);
                float64x2_t gNN = vfmaq_f64(g0N, e1_NN, e1_NN), gNP = vfmaq_f64(g0N, e1_NP, e1_NP);
                float64x2_t gPN = vfmaq_f64(g0P, e1_PN, e1_PN), gPP = vfmaq_f64(g0P, e1_PP, e1_PP);

                int hasMicroIsi = 0;
                if (__builtin_expect(maxPk > 0.83, 0)) {
                    hasMicroIsi = 1;
                    float64x2_t vThr = vdupq_n_f64(c->softClipThreshold);
                    float64x2_t shT = vaddq_f64(vaddq_f64(amr_sdm7_ex2_v2(t1, vThr), amr_sdm7_ex2_v2(t2, vThr)),
                                                vaddq_f64(vaddq_f64(amr_sdm7_ex2_v2(t3, vThr), amr_sdm7_ex2_v2(t4, vThr)),
                                                          vaddq_f64(amr_sdm7_ex2_v2(t5, vThr), amr_sdm7_ex2_v2(t6, vThr))));
                    float64x2_t shR = vaddq_f64(vaddq_f64(amr_sdm7_ex2_v2(r3, vThr), amr_sdm7_ex2_v2(r4, vThr)),
                                                vaddq_f64(amr_sdm7_ex2_v2(r5, vThr), amr_sdm7_ex2_v2(r6, vThr)));
                    float64x2_t baseB = vfmaq_n_f64(shR, shT, disc1);
                    float64x2_t b0N = vaddq_f64(vfmaq_n_f64(baseB, amr_sdm7_ex2_v2(vaddq_f64(t0, vdupq_n_f64(b0)), vThr), disc1),
                                                vaddq_f64(amr_sdm7_ex2_v2(vaddq_f64(r1m, vdupq_n_f64(a1*b0)), vThr),
                                                          amr_sdm7_ex2_v2(vaddq_f64(r2m, vdupq_n_f64(c1*a1*b0)), vThr)));
                    float64x2_t b0P = vaddq_f64(vfmaq_n_f64(baseB, amr_sdm7_ex2_v2(vsubq_f64(t0, vdupq_n_f64(b0)), vThr), disc1),
                                                vaddq_f64(amr_sdm7_ex2_v2(vsubq_f64(r1m, vdupq_n_f64(a1*b0)), vThr),
                                                          amr_sdm7_ex2_v2(vsubq_f64(r2m, vdupq_n_f64(c1*a1*b0)), vThr)));
                    float64x2_t exR0m = amr_sdm7_ex2_v2(r0m, vThr);
                    gNN = vfmaq_n_f64(gNN, vaddq_f64(b0N, amr_sdm7_ex2_v2(vaddq_f64(r0m, vdupq_n_f64(2.0*b0)), vThr)), 24.0);
                    gNP = vfmaq_n_f64(gNP, vaddq_f64(b0N, exR0m), 24.0);
                    gPN = vfmaq_n_f64(gPN, vaddq_f64(b0P, exR0m), 24.0);
                    gPP = vfmaq_n_f64(gPP, vaddq_f64(b0P, amr_sdm7_ex2_v2(vsubq_f64(r0m, vdupq_n_f64(2.0*b0)), vThr)), 24.0);
                }
                if (__builtin_expect(isiOn && (vminnmvq_f64(vabsq_f64(v0)) < 1.0e-4 || vminnmvq_f64(vminnmq_f64(vabsq_f64(v1_N), vabsq_f64(v1_P))) < 1.0e-4), 0)) {
                    hasMicroIsi = 1;
                    float64x2_t mHiV = vmaxnmq_f64(vmaxnmq_f64(vabsq_f64(s3), vabsq_f64(s4)), vmaxnmq_f64(vabsq_f64(s5), vabsq_f64(s6)));
                    double dNN[2] = {0,0}, dNP[2] = {0,0}, dPN[2] = {0,0}, dPP[2] = {0,0};
                    for (int k = 0; k < 2; k++) {
                        double mh = (k == 0) ? vgetq_lane_f64(mHiV, 0) : vgetq_lane_f64(mHiV, 1);
                        double vv0 = (k == 0) ? vgetq_lane_f64(v0, 0) : vgetq_lane_f64(v0, 1);
                        double vv1N = (k == 0) ? vgetq_lane_f64(v1_N, 0) : vgetq_lane_f64(v1_N, 1);
                        double vv1P = (k == 0) ? vgetq_lane_f64(v1_P, 0) : vgetq_lane_f64(v1_P, 1);
                        double i0 = (k == 0) ? vgetq_lane_f64(isi, 0) : vgetq_lane_f64(isi, 1);
                        uint64_t hk = (k == 0) ? vgetq_lane_u64(hst, 0) : vgetq_lane_u64(hst, 1);
                        uint64_t bp1 = hk & 1ULL, bp2 = (hk >> 1) & 1ULL;
                        double p0N = disc1 * amr_sdm7_isi_micro_penalty(vv0, mh, bp1, bp2, 0ULL, i0, c->isiLambda);
                        double p0P = disc1 * amr_sdm7_isi_micro_penalty(vv0, mh, bp1, bp2, 1ULL, i0, c->isiLambda);
                        double iAfterN = 0.90 * i0 + ((bp1 != 0ULL) ? 0.10 : 0.0);
                        double iAfterP = 0.90 * i0 + ((bp1 != 1ULL) ? 0.10 : 0.0);
                        dNN[k] = p0N + amr_sdm7_isi_micro_penalty(vv1N, mh, 0ULL, bp1, 0ULL, iAfterN, c->isiLambda);
                        dNP[k] = p0N + amr_sdm7_isi_micro_penalty(vv1N, mh, 0ULL, bp1, 1ULL, iAfterN, c->isiLambda);
                        dPN[k] = p0P + amr_sdm7_isi_micro_penalty(vv1P, mh, 1ULL, bp1, 0ULL, iAfterP, c->isiLambda);
                        dPP[k] = p0P + amr_sdm7_isi_micro_penalty(vv1P, mh, 1ULL, bp1, 1ULL, iAfterP, c->isiLambda);
                    }
                    gNN = vaddq_f64(gNN, vld1q_f64(dNN)); gNP = vaddq_f64(gNP, vld1q_f64(dNP));
                    gPN = vaddq_f64(gPN, vld1q_f64(dPN)); gPP = vaddq_f64(gPP, vld1q_f64(dPP));
                }

                #define AMR_LOOK3_M2(SY0, SY1, G2, KOUT, ID2) { \
                    float64x2_t v2 = vaddq_f64(v2M, vdupq_n_f64(-(SY0)*dv2_y0 - (SY1)*dv2_y1)); \
                    float64x2_t y2 = vbslq_f64(vcgeq_f64(v2, vZero), vOne, vNegOne); \
                    float64x2_t e2 = vsubq_f64(v2, y2); \
                    float64x2_t p0 = vfmsq_n_f64(vaddq_f64(p0M, vdupq_n_f64(-(SY0)*dp0_y0 - (SY1)*dp0_y1)), y2, dp0_y2); \
                    float64x2_t p1 = vfmsq_n_f64(vaddq_f64(p1M, vdupq_n_f64(-(SY0)*dp1_y0 - (SY1)*dp1_y1)), y2, dp1_y2); \
                    float64x2_t f  = vfmaq_n_f64(vfmaq_n_f64(G2, vmulq_f64(e2, e2), 0.85), vfmaq_f64(vmulq_f64(p0, p0), p1, p1), 0.25); \
                    KOUT = vbslq_f64(act, vreinterpretq_f64_u64(vorrq_u64(vandq_u64(vreinterpretq_u64_f64(vaddq_f64(f, vOne)), vClear3), ID2)), vInfKey); \
                }
                float64x2_t kNN, kNP, kPN, kPP;
                AMR_LOOK3_M2(-1.0, -1.0, gNN, kNN, idNN)
                AMR_LOOK3_M2(-1.0, +1.0, gNP, kNP, idNP)
                AMR_LOOK3_M2(+1.0, -1.0, gPN, kPN, idPN)
                AMR_LOOK3_M2(+1.0, +1.0, gPP, kPP, idPP)
                #undef AMR_LOOK3_M2

                float64x2_t aLo = vminnmq_f64(kNN, kNP), aHi = vmaxnmq_f64(kNN, kNP);
                float64x2_t bLo = vminnmq_f64(kPN, kPP), bHi = vmaxnmq_f64(kPN, kPP);
                float64x2_t pBest = vminnmq_f64(aLo, bLo);
                float64x2_t pSec  = vminnmq_f64(vmaxnmq_f64(aLo, bLo), vminnmq_f64(aHi, bHi));

                float64x2_t bestKey = vpminnmq_f64(pBest, pBest);
                uint64x2_t bestP = vshrq_n_u64(vandq_u64(vreinterpretq_u64_f64(bestKey), vdupq_n_u64(7ULL)), 2);
                uint8x16_t bpMask = vaddq_u8(vshlq_n_u8(vqtbl1q_u8(vreinterpretq_u8_u64(bestP), broadcastLo8), 3), byteBase);
                uint64x2_t bestHst = vreinterpretq_u64_u8(vqtbl1q_u8(vreinterpretq_u8_u64(hst), bpMask));
                uint64x2_t comm2 = vandq_u64(vshlq_u64(bestHst, vNegShift2), vdupq_n_u64(3ULL));
                byteAcc = vorrq_u64(vshlq_n_u64(byteAcc, 2), comm2);

                uint64x2_t val = vandq_u64(act, vceqq_u64(vandq_u64(hst, tbMask2), vandq_u64(bestHst, tbMask2)));
                float64x2_t lo = vbslq_f64(val, pBest, vInfKey);
                float64x2_t hi = vbslq_f64(val, pSec,  vInfKey);

                float64x2_t loSwp = vextq_f64(lo, lo, 1);
                float64x2_t w0v = vminnmq_f64(lo, loSwp);
                float64x2_t w1v = vminnmq_f64(vmaxnmq_f64(lo, loSwp), vpminnmq_f64(hi, hi));
                float64x2_t win = vtrn1q_f64(w0v, w1v);

                act = vcltq_f64(win, vInfKey);
                win = vbslq_f64(act, win, bestKey);
                uint64x2_t cIdx = vandq_u64(vreinterpretq_u64_f64(win), vdupq_n_u64(7ULL));
                uint64x2_t pIdx = vshrq_n_u64(cIdx, 2);
                uint64x2_t br2  = vandq_u64(cIdx, vdupq_n_u64(3ULL));
                uint64x2_t b0Bit = vshrq_n_u64(br2, 1);
                uint64x2_t b1Bit = vandq_u64(br2, vdupq_n_u64(1ULL));

                uint8x16_t pm = vaddq_u8(vshlq_n_u8(vqtbl1q_u8(vreinterpretq_u8_u64(pIdx), broadcastLo8), 3), byteBase);
                float64x2_t wr0 = vreinterpretq_f64_u8(vqtbl1q_u8(vreinterpretq_u8_f64(r0m), pm));
                float64x2_t wr1 = vreinterpretq_f64_u8(vqtbl1q_u8(vreinterpretq_u8_f64(r1m), pm));
                float64x2_t wr2 = vreinterpretq_f64_u8(vqtbl1q_u8(vreinterpretq_u8_f64(r2m), pm));
                s3  = vreinterpretq_f64_u8(vqtbl1q_u8(vreinterpretq_u8_f64(r3), pm));
                s4  = vreinterpretq_f64_u8(vqtbl1q_u8(vreinterpretq_u8_f64(r4), pm));
                s5  = vreinterpretq_f64_u8(vqtbl1q_u8(vreinterpretq_u8_f64(r5), pm));
                s6  = vreinterpretq_f64_u8(vqtbl1q_u8(vreinterpretq_u8_f64(r6), pm));
                isi = vreinterpretq_f64_u8(vqtbl1q_u8(vreinterpretq_u8_f64(isi), pm));
                uint64x2_t ph = vreinterpretq_u64_u8(vqtbl1q_u8(vreinterpretq_u8_u64(hst), pm));

                float64x2_t y0f = vbslq_f64(vceqq_u64(b0Bit, vdupq_n_u64(1ULL)), vOne, vNegOne);
                float64x2_t y1f = vbslq_f64(vceqq_u64(b1Bit, vdupq_n_u64(1ULL)), vOne, vNegOne);
                s0 = vfmsq_n_f64(wr0, vaddq_f64(y0f, y1f), b0);
                s1 = vfmsq_n_f64(wr1, y0f, a1 * b0);
                s2 = vfmsq_n_f64(wr2, y0f, c1 * a1 * b0);
                if (__builtin_expect(maxPk > 0.94, 0)) {
                    s0 = amr_sdm7_soft_ceiling_v2(s0); s1 = amr_sdm7_soft_ceiling_v2(s1); s2 = amr_sdm7_soft_ceiling_v2(s2);
                    s3 = amr_sdm7_soft_ceiling_v2(s3); s4 = amr_sdm7_soft_ceiling_v2(s4); s5 = amr_sdm7_soft_ceiling_v2(s5);
                    s6 = amr_sdm7_soft_ceiling_v2(s6);
                }

                float64x2_t wg;
                if (__builtin_expect(!hasMicroIsi, 1)) {
                    float64x2_t wv0  = vreinterpretq_f64_u8(vqtbl1q_u8(vreinterpretq_u8_f64(v0), pm));
                    float64x2_t wv1m = vreinterpretq_f64_u8(vqtbl1q_u8(vreinterpretq_u8_f64(v1M), pm));
                    float64x2_t wdc  = vreinterpretq_f64_u8(vqtbl1q_u8(vreinterpretq_u8_f64(dc2), pm));
                    float64x2_t we0  = vsubq_f64(wv0, y0f);
                    float64x2_t we1  = vsubq_f64(vfmsq_n_f64(wv1m, y0f, dv1_b0), y1f);
                    wg = vfmaq_f64(vfmaq_n_f64(wdc, vmulq_f64(we0, we0), disc1), we1, we1);
                } else {
                    uint8x16x4_t gTab = {{
                        vreinterpretq_u8_f64(vtrn1q_f64(gNN, gNP)),
                        vreinterpretq_u8_f64(vtrn1q_f64(gPN, gPP)),
                        vreinterpretq_u8_f64(vtrn2q_f64(gNN, gNP)),
                        vreinterpretq_u8_f64(vtrn2q_f64(gPN, gPP))
                    }};
                    uint8x16_t gm = vaddq_u8(vshlq_n_u8(vqtbl1q_u8(vreinterpretq_u8_u64(cIdx), broadcastLo8), 3), byteBase);
                    wg = vreinterpretq_f64_u8(vqtbl4q_u8(gTab, gm));
                }
                cst = vmaxnmq_f64(vZero, vsubq_f64(wg, vpminnmq_f64(wg, wg)));

                uint64x2_t prevB = vandq_u64(ph, vdupq_n_u64(1ULL));
                isi = vaddq_f64(vmulq_n_f64(isi, 0.90), vbslq_f64(vceqq_u64(prevB, b0Bit), vZero, vdupq_n_f64(0.10)));
                isi = vaddq_f64(vmulq_n_f64(isi, 0.90), vbslq_f64(vceqq_u64(b0Bit, b1Bit), vZero, vdupq_n_f64(0.10)));
                hst = vorrq_u64(vshlq_n_u64(ph, 2), br2);
            } else {
                double ps[7][2], pIsi[2], pCst[2];
                uint64_t pHst[2], actArr[2];
                vst1q_f64(&ps[0][0], s0); vst1q_f64(&ps[1][0], s1); vst1q_f64(&ps[2][0], s2);
                vst1q_f64(&ps[3][0], s3); vst1q_f64(&ps[4][0], s4); vst1q_f64(&ps[5][0], s5);
                vst1q_f64(&ps[6][0], s6); vst1q_f64(pIsi, isi); vst1q_f64(pCst, cst);
                vst1q_u64(pHst, hst); vst1q_u64(actArr, act);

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
                    byteAcc = vorrq_u64(vshlq_n_u64(byteAcc, 1), vdupq_n_u64(commBit));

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
                s0 = vld1q_f64(&ps[0][0]); s1 = vld1q_f64(&ps[1][0]); s2 = vld1q_f64(&ps[2][0]);
                s3 = vld1q_f64(&ps[3][0]); s4 = vld1q_f64(&ps[4][0]); s5 = vld1q_f64(&ps[5][0]);
                s6 = vld1q_f64(&ps[6][0]); isi = vld1q_f64(pIsi); cst = vld1q_f64(pCst);
                hst = vld1q_u64(pHst); act = vld1q_u64(actArr);
            }
        }
        dsdOutputBytes[byteIdx] = (uint8_t)vgetq_lane_u64(byteAcc, 0);
        float64x2_t pk = vmaxnmq_f64(vmaxnmq_f64(vmaxnmq_f64(vabsq_f64(s0), vabsq_f64(s1)), vmaxnmq_f64(vabsq_f64(s2), vabsq_f64(s3))),
                                     vmaxnmq_f64(vmaxnmq_f64(vabsq_f64(s4), vabsq_f64(s5)), vabsq_f64(s6)));
        double pAmp = vgetq_lane_f64(pk, 0);
        if (pAmp > maxPeak) maxPeak = pAmp;
    }

    for (int k = 0; k < 2; k++) {
        slots[k].s0 = (k == 0) ? vgetq_lane_f64(s0, 0) : vgetq_lane_f64(s0, 1);
        slots[k].s1 = (k == 0) ? vgetq_lane_f64(s1, 0) : vgetq_lane_f64(s1, 1);
        slots[k].s2 = (k == 0) ? vgetq_lane_f64(s2, 0) : vgetq_lane_f64(s2, 1);
        slots[k].s3 = (k == 0) ? vgetq_lane_f64(s3, 0) : vgetq_lane_f64(s3, 1);
        slots[k].s4 = (k == 0) ? vgetq_lane_f64(s4, 0) : vgetq_lane_f64(s4, 1);
        slots[k].s5 = (k == 0) ? vgetq_lane_f64(s5, 0) : vgetq_lane_f64(s5, 1);
        slots[k].s6 = (k == 0) ? vgetq_lane_f64(s6, 0) : vgetq_lane_f64(s6, 1);
        slots[k].isi = (k == 0) ? vgetq_lane_f64(isi, 0) : vgetq_lane_f64(isi, 1);
        slots[k].cost = (k == 0) ? vgetq_lane_f64(cst, 0) : vgetq_lane_f64(cst, 1);
        slots[k].hist = (k == 0) ? vgetq_lane_u64(hst, 0) : vgetq_lane_u64(hst, 1);
    }
    *ioCurCount = vgetq_lane_u64(act, 1) ? 2 : 1;
    *ioPeakAmp = maxPeak;
    *ioRng0 = rng0; *ioRng1 = rng1;
    return 1;
}

// ============================================================================
// 3. Radix-4 (2-bit-per-step) Pure-NEON M=4 Kernel (16 two-bit branches/pair)
//    ~2.71 ms/tile on M5 (~5.84 ms = 50% P-core on M1), 221.6 dB SNR on SuperWide!
// ============================================================================
int amr_sdm7_radix4_m4_neon(
    const double * __restrict inputSamples,
    int sampleCount,
    int byteCount,
    double tailNextSample,
    uint8_t * __restrict dsdOutputBytes,
    int L,
    int isiOn,
    double ditherAmp,
    const AMRSDM7CoeffsC * __restrict c,
    AMRSDM7SlotC * __restrict slots, // [4]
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

    float64x2_t s0_0 = { slots[0].s0, slots[1].s0 }, s0_1 = { slots[2].s0, slots[3].s0 };
    float64x2_t s1_0 = { slots[0].s1, slots[1].s1 }, s1_1 = { slots[2].s1, slots[3].s1 };
    float64x2_t s2_0 = { slots[0].s2, slots[1].s2 }, s2_1 = { slots[2].s2, slots[3].s2 };
    float64x2_t s3_0 = { slots[0].s3, slots[1].s3 }, s3_1 = { slots[2].s3, slots[3].s3 };
    float64x2_t s4_0 = { slots[0].s4, slots[1].s4 }, s4_1 = { slots[2].s4, slots[3].s4 };
    float64x2_t s5_0 = { slots[0].s5, slots[1].s5 }, s5_1 = { slots[2].s5, slots[3].s5 };
    float64x2_t s6_0 = { slots[0].s6, slots[1].s6 }, s6_1 = { slots[2].s6, slots[3].s6 };
    float64x2_t isi_0 = { slots[0].isi, slots[1].isi },   isi_1 = { slots[2].isi, slots[3].isi };
    float64x2_t cst_0 = { slots[0].cost, slots[1].cost }, cst_1 = { slots[2].cost, slots[3].cost };
    uint64x2_t  hst_0 = { slots[0].hist, slots[1].hist }, hst_1 = { slots[2].hist, slots[3].hist };

    int curCount = *ioCurCount;
    uint64x2_t act_0 = { ~0ULL, (curCount >= 2) ? ~0ULL : 0ULL };
    uint64x2_t act_1 = { (curCount >= 3) ? ~0ULL : 0ULL, (curCount >= 4) ? ~0ULL : 0ULL };

    double maxPeak = *ioPeakAmp;
    uint64_t rng0 = *ioRng0, rng1 = *ioRng1;

    const int effL = (L < 16) ? 16 : ((L > 28) ? 28 : ((L + 1) & ~1));
    const int shift2 = effL - 2;
    const uint64x2_t tbMask2 = vdupq_n_u64(3ULL << shift2);
    const int64x2_t vNegShift2 = vdupq_n_s64(-shift2);
    const double disc1 = 0.94, disc2 = 0.94 * 0.94;

    const float64x2_t vOne = vdupq_n_f64(1.0), vNegOne = vdupq_n_f64(-1.0), vZero = vdupq_n_f64(0.0);
    const float64x2_t vInfKey = vdupq_n_f64(1.0e300);
    const uint64x2_t vClear4 = vdupq_n_u64(~15ULL);
    const uint64x2_t idNN_0 = {0ULL, 4ULL},  idNP_0 = {1ULL, 5ULL},  idPN_0 = {2ULL, 6ULL},  idPP_0 = {3ULL, 7ULL};
    const uint64x2_t idNN_1 = {8ULL, 12ULL}, idNP_1 = {9ULL, 13ULL}, idPN_1 = {10ULL, 14ULL}, idPP_1 = {11ULL, 15ULL};
    const uint8x16_t byteBase = {0,1,2,3,4,5,6,7, 0,1,2,3,4,5,6,7};
    const uint8x16_t broadcastLo8 = {0,0,0,0,0,0,0,0, 8,8,8,8,8,8,8,8};

    for (int byteIdx = 0; byteIdx < byteCount; byteIdx++) {
        uint64x2_t byteAcc = vdupq_n_u64(0);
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

            float64x2_t pk0 = vmaxnmq_f64(vmaxnmq_f64(vmaxnmq_f64(vabsq_f64(s0_0), vabsq_f64(s1_0)), vmaxnmq_f64(vabsq_f64(s2_0), vabsq_f64(s3_0))),
                                          vmaxnmq_f64(vmaxnmq_f64(vabsq_f64(s4_0), vabsq_f64(s5_0)), vabsq_f64(s6_0)));
            float64x2_t pk1 = vmaxnmq_f64(vmaxnmq_f64(vmaxnmq_f64(vabsq_f64(s0_1), vabsq_f64(s1_1)), vmaxnmq_f64(vabsq_f64(s2_1), vabsq_f64(s3_1))),
                                          vmaxnmq_f64(vmaxnmq_f64(vabsq_f64(s4_1), vabsq_f64(s5_1)), vabsq_f64(s6_1)));

            double maxPk = vmaxnmvq_f64(vmaxnmq_f64(pk0, pk1));
            float64x2_t mh0_pre = vmaxnmq_f64(vmaxnmq_f64(vabsq_f64(s3_0), vabsq_f64(s4_0)), vmaxnmq_f64(vabsq_f64(s5_0), vabsq_f64(s6_0)));
            float64x2_t mh1_pre = vmaxnmq_f64(vmaxnmq_f64(vabsq_f64(s3_1), vabsq_f64(s4_1)), vmaxnmq_f64(vabsq_f64(s5_1), vabsq_f64(s6_1)));
            double maxHi = vmaxnmvq_f64(vmaxnmq_f64(mh0_pre, mh1_pre));

            if (__builtin_expect(maxPk <= 1.18 && maxHi <= 1.13 && ((fabs(u0) <= 0.88 && fabs(u1) <= 0.88) || (maxPk <= 0.82 && fabs(u0) <= 0.97 && fabs(u1) <= 0.97)), 1)) {
                float64x2_t t0_0 = vaddq_f64(s0_0, vdupq_n_f64(b0 * u0)), t0_1 = vaddq_f64(s0_1, vdupq_n_f64(b0 * u0));
                float64x2_t t1_0 = vfmsq_n_f64(vfmaq_n_f64(s1_0, s0_0, a1), s2_0, g1), t1_1 = vfmsq_n_f64(vfmaq_n_f64(s1_1, s0_1, a1), s2_1, g1);
                float64x2_t t2_0 = vfmaq_n_f64(s2_0, t1_0, c1), t2_1 = vfmaq_n_f64(s2_1, t1_1, c1);
                float64x2_t t3_0 = vfmsq_n_f64(vfmaq_n_f64(s3_0, s2_0, a2), s4_0, g2), t3_1 = vfmsq_n_f64(vfmaq_n_f64(s3_1, s2_1, a2), s4_1, g2);
                float64x2_t t4_0 = vfmaq_n_f64(s4_0, t3_0, c2), t4_1 = vfmaq_n_f64(s4_1, t3_1, c2);
                float64x2_t t5_0 = vfmsq_n_f64(vfmaq_n_f64(s5_0, s4_0, a3), s6_0, g3), t5_1 = vfmsq_n_f64(vfmaq_n_f64(s5_1, s4_1, a3), s6_1, g3);
                float64x2_t t6_0 = vfmaq_n_f64(s6_0, t5_0, c3), t6_1 = vfmaq_n_f64(s6_1, t5_1, c3);

                float64x2_t r0m_0 = vaddq_f64(t0_0, vdupq_n_f64(b0 * u1)), r0m_1 = vaddq_f64(t0_1, vdupq_n_f64(b0 * u1));
                float64x2_t r1m_0 = vfmsq_n_f64(vfmaq_n_f64(t1_0, t0_0, a1), t2_0, g1), r1m_1 = vfmsq_n_f64(vfmaq_n_f64(t1_1, t0_1, a1), t2_1, g1);
                float64x2_t r2m_0 = vfmaq_n_f64(t2_0, r1m_0, c1), r2m_1 = vfmaq_n_f64(t2_1, r1m_1, c1);
                float64x2_t r3_0  = vfmsq_n_f64(vfmaq_n_f64(t3_0, t2_0, a2), t4_0, g2), r3_1  = vfmsq_n_f64(vfmaq_n_f64(t3_1, t2_1, a2), t4_1, g2);
                float64x2_t r4_0  = vfmaq_n_f64(t4_0, r3_0, c2), r4_1  = vfmaq_n_f64(t4_1, r3_1, c2);
                float64x2_t r5_0  = vfmsq_n_f64(vfmaq_n_f64(t5_0, t4_0, a3), t6_0, g3), r5_1  = vfmsq_n_f64(vfmaq_n_f64(t5_1, t4_1, a3), t6_1, g3);
                float64x2_t r6_0  = vfmaq_n_f64(t6_0, r5_0, c3), r6_1  = vfmaq_n_f64(t6_1, r5_1, c3);

                float64x2_t bV0 = vdupq_n_f64(u0 + d0), bV1 = vdupq_n_f64(u1 + d1), bV2 = vdupq_n_f64(u2);
                float64x2_t bP0 = vdupq_n_f64(o0[0]*b0*u2), bP1 = vdupq_n_f64(o1[0]*b0*u2);

                float64x2_t v0_0  = AMR_DOT7_BALANCED_F64(bV0, s0_0, s1_0, s2_0, s3_0, s4_0, s5_0, s6_0, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                float64x2_t v0_1  = AMR_DOT7_BALANCED_F64(bV0, s0_1, s1_1, s2_1, s3_1, s4_1, s5_1, s6_1, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                float64x2_t v1M_0 = AMR_DOT7_BALANCED_F64(bV1, t0_0, t1_0, t2_0, t3_0, t4_0, t5_0, t6_0, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                float64x2_t v1M_1 = AMR_DOT7_BALANCED_F64(bV1, t0_1, t1_1, t2_1, t3_1, t4_1, t5_1, t6_1, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                float64x2_t v2M_0 = AMR_DOT7_BALANCED_F64(bV2, r0m_0, r1m_0, r2m_0, r3_0, r4_0, r5_0, r6_0, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                float64x2_t v2M_1 = AMR_DOT7_BALANCED_F64(bV2, r0m_1, r1m_1, r2m_1, r3_1, r4_1, r5_1, r6_1, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                float64x2_t p0M_0 = AMR_DOT7_BALANCED_F64(bP0, r0m_0, r1m_0, r2m_0, r3_0, r4_0, r5_0, r6_0, q0[0], q0[1], q0[2], q0[3], q0[4], q0[5], q0[6]);
                float64x2_t p0M_1 = AMR_DOT7_BALANCED_F64(bP0, r0m_1, r1m_1, r2m_1, r3_1, r4_1, r5_1, r6_1, q0[0], q0[1], q0[2], q0[3], q0[4], q0[5], q0[6]);
                float64x2_t p1M_0 = AMR_DOT7_BALANCED_F64(bP1, r0m_0, r1m_0, r2m_0, r3_0, r4_0, r5_0, r6_0, q1[0], q1[1], q1[2], q1[3], q1[4], q1[5], q1[6]);
                float64x2_t p1M_1 = AMR_DOT7_BALANCED_F64(bP1, r0m_1, r1m_1, r2m_1, r3_1, r4_1, r5_1, r6_1, q1[0], q1[1], q1[2], q1[3], q1[4], q1[5], q1[6]);

                float64x2_t dc2_0 = vmulq_n_f64(cst_0, disc2), dc2_1 = vmulq_n_f64(cst_1, disc2);

                int hasMicroIsi = 0;
                float64x2_t iNN_0 = vZero, iNP_0 = vZero, iPN_0 = vZero, iPP_0 = vZero;
                float64x2_t iNN_1 = vZero, iNP_1 = vZero, iPN_1 = vZero, iPP_1 = vZero;
                if (__builtin_expect(maxPk > 0.83, 0)) {
                    hasMicroIsi = 1;
                    float64x2_t vThr = vdupq_n_f64(c->softClipThreshold);
                    #define AMR_BAR_PAIR(T0,T1,T2,T3,T4,T5,T6, R0M,R1M,R2M,R3,R4,R5,R6, BNN,BNP,BPN,BPP) { \
                        float64x2_t shT = vaddq_f64(vaddq_f64(amr_sdm7_ex2_v2(T1, vThr), amr_sdm7_ex2_v2(T2, vThr)), \
                                                    vaddq_f64(vaddq_f64(amr_sdm7_ex2_v2(T3, vThr), amr_sdm7_ex2_v2(T4, vThr)), \
                                                              vaddq_f64(amr_sdm7_ex2_v2(T5, vThr), amr_sdm7_ex2_v2(T6, vThr)))); \
                        float64x2_t shR = vaddq_f64(vaddq_f64(amr_sdm7_ex2_v2(R3, vThr), amr_sdm7_ex2_v2(R4, vThr)), \
                                                    vaddq_f64(amr_sdm7_ex2_v2(R5, vThr), amr_sdm7_ex2_v2(R6, vThr))); \
                        float64x2_t baseB = vfmaq_n_f64(shR, shT, disc1); \
                        float64x2_t b0N = vaddq_f64(vfmaq_n_f64(baseB, amr_sdm7_ex2_v2(vaddq_f64(T0, vdupq_n_f64(b0)), vThr), disc1), \
                                                    vaddq_f64(amr_sdm7_ex2_v2(vaddq_f64(R1M, vdupq_n_f64(a1*b0)), vThr), \
                                                              amr_sdm7_ex2_v2(vaddq_f64(R2M, vdupq_n_f64(c1*a1*b0)), vThr))); \
                        float64x2_t b0P = vaddq_f64(vfmaq_n_f64(baseB, amr_sdm7_ex2_v2(vsubq_f64(T0, vdupq_n_f64(b0)), vThr), disc1), \
                                                    vaddq_f64(amr_sdm7_ex2_v2(vsubq_f64(R1M, vdupq_n_f64(a1*b0)), vThr), \
                                                              amr_sdm7_ex2_v2(vsubq_f64(R2M, vdupq_n_f64(c1*a1*b0)), vThr))); \
                        float64x2_t exR0m = amr_sdm7_ex2_v2(R0M, vThr); \
                        BNN = vmulq_n_f64(vaddq_f64(b0N, amr_sdm7_ex2_v2(vaddq_f64(R0M, vdupq_n_f64(2.0*b0)), vThr)), 24.0); \
                        BNP = vmulq_n_f64(vaddq_f64(b0N, exR0m), 24.0); \
                        BPN = vmulq_n_f64(vaddq_f64(b0P, exR0m), 24.0); \
                        BPP = vmulq_n_f64(vaddq_f64(b0P, amr_sdm7_ex2_v2(vsubq_f64(R0M, vdupq_n_f64(2.0*b0)), vThr)), 24.0); \
                    }
                    AMR_BAR_PAIR(t0_0,t1_0,t2_0,t3_0,t4_0,t5_0,t6_0, r0m_0,r1m_0,r2m_0,r3_0,r4_0,r5_0,r6_0, iNN_0,iNP_0,iPN_0,iPP_0)
                    AMR_BAR_PAIR(t0_1,t1_1,t2_1,t3_1,t4_1,t5_1,t6_1, r0m_1,r1m_1,r2m_1,r3_1,r4_1,r5_1,r6_1, iNN_1,iNP_1,iPN_1,iPP_1)
                    #undef AMR_BAR_PAIR
                }
                if (__builtin_expect(isiOn && (vminnmvq_f64(vminnmq_f64(vabsq_f64(v0_0), vabsq_f64(v0_1))) < 1.0e-4
                                            || vminnmvq_f64(vminnmq_f64(vabsq_f64(v1M_0), vabsq_f64(v1M_1))) < (dv1_b0 + 1.0e-4)), 0)) {
                    double v0A[4]  = { vgetq_lane_f64(v0_0,0),  vgetq_lane_f64(v0_0,1),  vgetq_lane_f64(v0_1,0),  vgetq_lane_f64(v0_1,1) };
                    double v1mA[4] = { vgetq_lane_f64(v1M_0,0), vgetq_lane_f64(v1M_0,1), vgetq_lane_f64(v1M_1,0), vgetq_lane_f64(v1M_1,1) };
                    float64x2_t mh0 = vmaxnmq_f64(vmaxnmq_f64(vabsq_f64(s3_0), vabsq_f64(s4_0)), vmaxnmq_f64(vabsq_f64(s5_0), vabsq_f64(s6_0)));
                    float64x2_t mh1 = vmaxnmq_f64(vmaxnmq_f64(vabsq_f64(s3_1), vabsq_f64(s4_1)), vmaxnmq_f64(vabsq_f64(s5_1), vabsq_f64(s6_1)));
                    double mhA[4]  = { vgetq_lane_f64(mh0,0), vgetq_lane_f64(mh0,1), vgetq_lane_f64(mh1,0), vgetq_lane_f64(mh1,1) };
                    double iA[4]   = { vgetq_lane_f64(isi_0,0), vgetq_lane_f64(isi_0,1), vgetq_lane_f64(isi_1,0), vgetq_lane_f64(isi_1,1) };
                    uint64_t hA[4] = { vgetq_lane_u64(hst_0,0), vgetq_lane_u64(hst_0,1), vgetq_lane_u64(hst_1,0), vgetq_lane_u64(hst_1,1) };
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
                        iNN_0 = vaddq_f64(iNN_0, vld1q_f64(&dNN[0])); iNN_1 = vaddq_f64(iNN_1, vld1q_f64(&dNN[2]));
                        iNP_0 = vaddq_f64(iNP_0, vld1q_f64(&dNP[0])); iNP_1 = vaddq_f64(iNP_1, vld1q_f64(&dNP[2]));
                        iPN_0 = vaddq_f64(iPN_0, vld1q_f64(&dPN[0])); iPN_1 = vaddq_f64(iPN_1, vld1q_f64(&dPN[2]));
                        iPP_0 = vaddq_f64(iPP_0, vld1q_f64(&dPP[0])); iPP_1 = vaddq_f64(iPP_1, vld1q_f64(&dPP[2]));
                    }
                }

                #define AMR_EVAL_GRP4(V0G, V1MG, V2MG, P0MG, P1MG, DC2G, INN, INP, IPN, IPP, ACTG, IDNN, IDNP, IDPN, IDPP, GNN, GNP, GPN, GPP, PBEST, PSEC) \
                    float64x2_t e0n_##PBEST = vaddq_f64(V0G, vOne), e0p_##PBEST = vsubq_f64(V0G, vOne); \
                    float64x2_t g0n_##PBEST = vfmaq_n_f64(DC2G, vmulq_f64(e0n_##PBEST, e0n_##PBEST), disc1); \
                    float64x2_t g0p_##PBEST = vfmaq_n_f64(DC2G, vmulq_f64(e0p_##PBEST, e0p_##PBEST), disc1); \
                    float64x2_t v1n_##PBEST = vaddq_f64(V1MG, vdupq_n_f64(dv1_b0)), v1p_##PBEST = vsubq_f64(V1MG, vdupq_n_f64(dv1_b0)); \
                    float64x2_t e1nn_##PBEST = vaddq_f64(v1n_##PBEST, vOne), e1np_##PBEST = vsubq_f64(v1n_##PBEST, vOne); \
                    float64x2_t e1pn_##PBEST = vaddq_f64(v1p_##PBEST, vOne), e1pp_##PBEST = vsubq_f64(v1p_##PBEST, vOne); \
                    float64x2_t GNN = vaddq_f64(vfmaq_f64(g0n_##PBEST, e1nn_##PBEST, e1nn_##PBEST), INN); \
                    float64x2_t GNP = vaddq_f64(vfmaq_f64(g0n_##PBEST, e1np_##PBEST, e1np_##PBEST), INP); \
                    float64x2_t GPN = vaddq_f64(vfmaq_f64(g0p_##PBEST, e1pn_##PBEST, e1pn_##PBEST), IPN); \
                    float64x2_t GPP = vaddq_f64(vfmaq_f64(g0p_##PBEST, e1pp_##PBEST, e1pp_##PBEST), IPP); \
                    float64x2_t knn_##PBEST, knp_##PBEST, kpn_##PBEST, kpp_##PBEST; \
                    { \
                        float64x2_t v2 = vaddq_f64(V2MG, vdupq_n_f64(dv2_y0 + dv2_y1)); \
                        float64x2_t y2 = vbslq_f64(vcgeq_f64(v2, vZero), vOne, vNegOne); \
                        float64x2_t e2 = vsubq_f64(v2, y2); \
                        float64x2_t p0 = vfmsq_n_f64(vaddq_f64(P0MG, vdupq_n_f64(dp0_y0 + dp0_y1)), y2, dp0_y2); \
                        float64x2_t p1 = vfmsq_n_f64(vaddq_f64(P1MG, vdupq_n_f64(dp1_y0 + dp1_y1)), y2, dp1_y2); \
                        float64x2_t f  = vfmaq_n_f64(vfmaq_n_f64(GNN, vmulq_f64(e2, e2), 0.85), vfmaq_f64(vmulq_f64(p0, p0), p1, p1), 0.25); \
                        knn_##PBEST = vbslq_f64(ACTG, vreinterpretq_f64_u64(vorrq_u64(vandq_u64(vreinterpretq_u64_f64(vaddq_f64(f, vOne)), vClear4), IDNN)), vInfKey); \
                    } \
                    { \
                        float64x2_t v2 = vaddq_f64(V2MG, vdupq_n_f64(dv2_y0 - dv2_y1)); \
                        float64x2_t y2 = vbslq_f64(vcgeq_f64(v2, vZero), vOne, vNegOne); \
                        float64x2_t e2 = vsubq_f64(v2, y2); \
                        float64x2_t p0 = vfmsq_n_f64(vaddq_f64(P0MG, vdupq_n_f64(dp0_y0 - dp0_y1)), y2, dp0_y2); \
                        float64x2_t p1 = vfmsq_n_f64(vaddq_f64(P1MG, vdupq_n_f64(dp1_y0 - dp1_y1)), y2, dp1_y2); \
                        float64x2_t f  = vfmaq_n_f64(vfmaq_n_f64(GNP, vmulq_f64(e2, e2), 0.85), vfmaq_f64(vmulq_f64(p0, p0), p1, p1), 0.25); \
                        knp_##PBEST = vbslq_f64(ACTG, vreinterpretq_f64_u64(vorrq_u64(vandq_u64(vreinterpretq_u64_f64(vaddq_f64(f, vOne)), vClear4), IDNP)), vInfKey); \
                    } \
                    { \
                        float64x2_t v2 = vaddq_f64(V2MG, vdupq_n_f64(-dv2_y0 + dv2_y1)); \
                        float64x2_t y2 = vbslq_f64(vcgeq_f64(v2, vZero), vOne, vNegOne); \
                        float64x2_t e2 = vsubq_f64(v2, y2); \
                        float64x2_t p0 = vfmsq_n_f64(vaddq_f64(P0MG, vdupq_n_f64(-dp0_y0 + dp0_y1)), y2, dp0_y2); \
                        float64x2_t p1 = vfmsq_n_f64(vaddq_f64(P1MG, vdupq_n_f64(-dp1_y0 + dp1_y1)), y2, dp1_y2); \
                        float64x2_t f  = vfmaq_n_f64(vfmaq_n_f64(GPN, vmulq_f64(e2, e2), 0.85), vfmaq_f64(vmulq_f64(p0, p0), p1, p1), 0.25); \
                        kpn_##PBEST = vbslq_f64(ACTG, vreinterpretq_f64_u64(vorrq_u64(vandq_u64(vreinterpretq_u64_f64(vaddq_f64(f, vOne)), vClear4), IDPN)), vInfKey); \
                    } \
                    { \
                        float64x2_t v2 = vaddq_f64(V2MG, vdupq_n_f64(-dv2_y0 - dv2_y1)); \
                        float64x2_t y2 = vbslq_f64(vcgeq_f64(v2, vZero), vOne, vNegOne); \
                        float64x2_t e2 = vsubq_f64(v2, y2); \
                        float64x2_t p0 = vfmsq_n_f64(vaddq_f64(P0MG, vdupq_n_f64(-dp0_y0 - dp0_y1)), y2, dp0_y2); \
                        float64x2_t p1 = vfmsq_n_f64(vaddq_f64(P1MG, vdupq_n_f64(-dp1_y0 - dp1_y1)), y2, dp1_y2); \
                        float64x2_t f  = vfmaq_n_f64(vfmaq_n_f64(GPP, vmulq_f64(e2, e2), 0.85), vfmaq_f64(vmulq_f64(p0, p0), p1, p1), 0.25); \
                        kpp_##PBEST = vbslq_f64(ACTG, vreinterpretq_f64_u64(vorrq_u64(vandq_u64(vreinterpretq_u64_f64(vaddq_f64(f, vOne)), vClear4), IDPP)), vInfKey); \
                    } \
                    float64x2_t alo_##PBEST = vminnmq_f64(knn_##PBEST, knp_##PBEST), ahi_##PBEST = vmaxnmq_f64(knn_##PBEST, knp_##PBEST); \
                    float64x2_t blo_##PBEST = vminnmq_f64(kpn_##PBEST, kpp_##PBEST), bhi_##PBEST = vmaxnmq_f64(kpn_##PBEST, kpp_##PBEST); \
                    float64x2_t PBEST = vminnmq_f64(alo_##PBEST, blo_##PBEST); \
                    float64x2_t PSEC  = vminnmq_f64(vmaxnmq_f64(alo_##PBEST, blo_##PBEST), vminnmq_f64(ahi_##PBEST, bhi_##PBEST));

                AMR_EVAL_GRP4(v0_0, v1M_0, v2M_0, p0M_0, p1M_0, dc2_0, iNN_0, iNP_0, iPN_0, iPP_0, act_0, idNN_0, idNP_0, idPN_0, idPP_0, gNN_0, gNP_0, gPN_0, gPP_0, lo_0, hi_0)
                AMR_EVAL_GRP4(v0_1, v1M_1, v2M_1, p0M_1, p1M_1, dc2_1, iNN_1, iNP_1, iPN_1, iPP_1, act_1, idNN_1, idNP_1, idPN_1, idPP_1, gNN_1, gNP_1, gPN_1, gPP_1, lo_1, hi_1)
                #undef AMR_EVAL_GRP4

                float64x2_t m01 = vminnmq_f64(lo_0, lo_1);
                float64x2_t bestKey = vpminnmq_f64(m01, m01);
                uint64x2_t bestP = vshrq_n_u64(vandq_u64(vreinterpretq_u64_f64(bestKey), vdupq_n_u64(15ULL)), 2);
                uint8x16_t bpMask = vaddq_u8(vshlq_n_u8(vqtbl1q_u8(vreinterpretq_u8_u64(bestP), broadcastLo8), 3), byteBase);
                uint8x16x2_t hstTab0 = {{ vreinterpretq_u8_u64(hst_0), vreinterpretq_u8_u64(hst_1) }};
                uint64x2_t bestHst = vreinterpretq_u64_u8(vqtbl2q_u8(hstTab0, bpMask));
                uint64x2_t comm2 = vandq_u64(vshlq_u64(bestHst, vNegShift2), vdupq_n_u64(3ULL));
                byteAcc = vorrq_u64(vshlq_n_u64(byteAcc, 2), comm2);

                uint64x2_t commMasked = vandq_u64(bestHst, tbMask2);
                uint64x2_t val_0 = vandq_u64(act_0, vceqq_u64(vandq_u64(hst_0, tbMask2), commMasked));
                uint64x2_t val_1 = vandq_u64(act_1, vceqq_u64(vandq_u64(hst_1, tbMask2), commMasked));
                lo_0 = vbslq_f64(val_0, lo_0, vInfKey); hi_0 = vbslq_f64(val_0, hi_0, vInfKey);
                lo_1 = vbslq_f64(val_1, lo_1, vInfKey); hi_1 = vbslq_f64(val_1, hi_1, vInfKey);

                float64x2_t p0p = vtrn1q_f64(lo_0, hi_0), p1r = vtrn2q_f64(hi_0, lo_0);
                float64x2_t mAl = vminnmq_f64(p0p, p1r), mAh = vmaxnmq_f64(p0p, p1r);
                float64x2_t mAls = vextq_f64(mAl, mAl, 1), mAhs = vextq_f64(mAh, mAh, 1);
                float64x2_t A_lo = vtrn1q_f64(vminnmq_f64(mAl, mAls), vmaxnmq_f64(mAl, mAls));
                float64x2_t A_hi = vtrn1q_f64(vminnmq_f64(mAh, mAhs), vmaxnmq_f64(mAh, mAhs));

                float64x2_t p2p = vtrn1q_f64(lo_1, hi_1), p3r = vtrn2q_f64(hi_1, lo_1);
                float64x2_t mBl = vminnmq_f64(p2p, p3r), mBh = vmaxnmq_f64(p2p, p3r);
                float64x2_t mBls = vextq_f64(mBl, mBl, 1), mBhs = vextq_f64(mBh, mBh, 1);
                float64x2_t B_lo = vtrn1q_f64(vminnmq_f64(mBl, mBls), vmaxnmq_f64(mBl, mBls));
                float64x2_t B_hi = vtrn1q_f64(vminnmq_f64(mBh, mBhs), vmaxnmq_f64(mBh, mBhs));

                float64x2_t m4_0 = vminnmq_f64(A_lo, vextq_f64(B_hi, B_hi, 1));
                float64x2_t m4_1 = vminnmq_f64(A_hi, vextq_f64(B_lo, B_lo, 1));
                float64x2_t b2_0 = vminnmq_f64(m4_0, m4_1), b2_1 = vmaxnmq_f64(m4_0, m4_1);
                float64x2_t b2_0s = vextq_f64(b2_0, b2_0, 1), b2_1s = vextq_f64(b2_1, b2_1, 1);
                float64x2_t win_0 = vtrn1q_f64(vminnmq_f64(b2_0, b2_0s), vmaxnmq_f64(b2_0, b2_0s));
                float64x2_t win_1 = vtrn1q_f64(vminnmq_f64(b2_1, b2_1s), vmaxnmq_f64(b2_1, b2_1s));

                act_0 = vcltq_f64(win_0, vInfKey);
                act_1 = vcltq_f64(win_1, vInfKey);
                win_0 = vbslq_f64(act_0, win_0, bestKey);
                win_1 = vbslq_f64(act_1, win_1, bestKey);

                uint64x2_t cIdx_0 = vandq_u64(vreinterpretq_u64_f64(win_0), vdupq_n_u64(15ULL));
                uint64x2_t cIdx_1 = vandq_u64(vreinterpretq_u64_f64(win_1), vdupq_n_u64(15ULL));
                uint64x2_t pIdx_0 = vshrq_n_u64(cIdx_0, 2), pIdx_1 = vshrq_n_u64(cIdx_1, 2);
                uint64x2_t br2_0  = vandq_u64(cIdx_0, vdupq_n_u64(3ULL)), br2_1 = vandq_u64(cIdx_1, vdupq_n_u64(3ULL));
                uint64x2_t b0_0   = vshrq_n_u64(br2_0, 1), b0_1 = vshrq_n_u64(br2_1, 1);
                uint64x2_t b1_0   = vandq_u64(br2_0, vdupq_n_u64(1ULL)), b1_1 = vandq_u64(br2_1, vdupq_n_u64(1ULL));

                uint8x16_t pm_0 = vaddq_u8(vshlq_n_u8(vqtbl1q_u8(vreinterpretq_u8_u64(pIdx_0), broadcastLo8), 3), byteBase);
                uint8x16_t pm_1 = vaddq_u8(vshlq_n_u8(vqtbl1q_u8(vreinterpretq_u8_u64(pIdx_1), broadcastLo8), 3), byteBase);

                #define AMR_PERM4_R4(DST0, DST1, SRC0, SRC1) do { \
                    uint8x16x2_t tab = {{ vreinterpretq_u8_f64(SRC0), vreinterpretq_u8_f64(SRC1) }}; \
                    DST0 = vreinterpretq_f64_u8(vqtbl2q_u8(tab, pm_0)); \
                    DST1 = vreinterpretq_f64_u8(vqtbl2q_u8(tab, pm_1)); \
                } while (0)

                float64x2_t wr0_0, wr0_1, wr1_0, wr1_1, wr2_0, wr2_1;
                AMR_PERM4_R4(wr0_0, wr0_1, r0m_0, r0m_1);
                AMR_PERM4_R4(wr1_0, wr1_1, r1m_0, r1m_1);
                AMR_PERM4_R4(wr2_0, wr2_1, r2m_0, r2m_1);
                AMR_PERM4_R4(s3_0, s3_1, r3_0, r3_1);
                AMR_PERM4_R4(s4_0, s4_1, r4_0, r4_1);
                AMR_PERM4_R4(s5_0, s5_1, r5_0, r5_1);
                AMR_PERM4_R4(s6_0, s6_1, r6_0, r6_1);
                AMR_PERM4_R4(isi_0, isi_1, isi_0, isi_1);

                uint8x16x2_t hTab = {{ vreinterpretq_u8_u64(hst_0), vreinterpretq_u8_u64(hst_1) }};
                uint64x2_t ph_0 = vreinterpretq_u64_u8(vqtbl2q_u8(hTab, pm_0));
                uint64x2_t ph_1 = vreinterpretq_u64_u8(vqtbl2q_u8(hTab, pm_1));

                float64x2_t y0f_0 = vbslq_f64(vceqq_u64(b0_0, vdupq_n_u64(1ULL)), vOne, vNegOne);
                float64x2_t y0f_1 = vbslq_f64(vceqq_u64(b0_1, vdupq_n_u64(1ULL)), vOne, vNegOne);
                float64x2_t y1f_0 = vbslq_f64(vceqq_u64(b1_0, vdupq_n_u64(1ULL)), vOne, vNegOne);
                float64x2_t y1f_1 = vbslq_f64(vceqq_u64(b1_1, vdupq_n_u64(1ULL)), vOne, vNegOne);

                s0_0 = vfmsq_n_f64(wr0_0, vaddq_f64(y0f_0, y1f_0), b0);
                s0_1 = vfmsq_n_f64(wr0_1, vaddq_f64(y0f_1, y1f_1), b0);
                s1_0 = vfmsq_n_f64(wr1_0, y0f_0, a1 * b0);
                s1_1 = vfmsq_n_f64(wr1_1, y0f_1, a1 * b0);
                s2_0 = vfmsq_n_f64(wr2_0, y0f_0, c1 * a1 * b0);
                s2_1 = vfmsq_n_f64(wr2_1, y0f_1, c1 * a1 * b0);
                if (__builtin_expect(maxPk > 0.94, 0)) {
                    s0_0 = amr_sdm7_soft_ceiling_v2(s0_0); s0_1 = amr_sdm7_soft_ceiling_v2(s0_1);
                    s1_0 = amr_sdm7_soft_ceiling_v2(s1_0); s1_1 = amr_sdm7_soft_ceiling_v2(s1_1);
                    s2_0 = amr_sdm7_soft_ceiling_v2(s2_0); s2_1 = amr_sdm7_soft_ceiling_v2(s2_1);
                    s3_0 = amr_sdm7_soft_ceiling_v2(s3_0); s3_1 = amr_sdm7_soft_ceiling_v2(s3_1);
                    s4_0 = amr_sdm7_soft_ceiling_v2(s4_0); s4_1 = amr_sdm7_soft_ceiling_v2(s4_1);
                    s5_0 = amr_sdm7_soft_ceiling_v2(s5_0); s5_1 = amr_sdm7_soft_ceiling_v2(s5_1);
                    s6_0 = amr_sdm7_soft_ceiling_v2(s6_0); s6_1 = amr_sdm7_soft_ceiling_v2(s6_1);
                }

                float64x2_t wg_0, wg_1;
                if (__builtin_expect(!hasMicroIsi, 1)) {
                    float64x2_t wv0_0, wv0_1, wv1m_0, wv1m_1, wdc_0, wdc_1;
                    AMR_PERM4_R4(wv0_0, wv0_1, v0_0, v0_1);
                    AMR_PERM4_R4(wv1m_0, wv1m_1, v1M_0, v1M_1);
                    AMR_PERM4_R4(wdc_0, wdc_1, dc2_0, dc2_1);
                    float64x2_t we0_0 = vsubq_f64(wv0_0, y0f_0), we0_1 = vsubq_f64(wv0_1, y0f_1);
                    float64x2_t we1_0 = vsubq_f64(vfmsq_n_f64(wv1m_0, y0f_0, dv1_b0), y1f_0);
                    float64x2_t we1_1 = vsubq_f64(vfmsq_n_f64(wv1m_1, y0f_1, dv1_b0), y1f_1);
                    wg_0 = vfmaq_f64(vfmaq_n_f64(wdc_0, vmulq_f64(we0_0, we0_0), disc1), we1_0, we1_0);
                    wg_1 = vfmaq_f64(vfmaq_n_f64(wdc_1, vmulq_f64(we0_1, we0_1), disc1), we1_1, we1_1);
                } else {
                    uint8x16x4_t gTabLo = {{
                        vreinterpretq_u8_f64(vtrn1q_f64(gNN_0, gNP_0)),
                        vreinterpretq_u8_f64(vtrn1q_f64(gPN_0, gPP_0)),
                        vreinterpretq_u8_f64(vtrn2q_f64(gNN_0, gNP_0)),
                        vreinterpretq_u8_f64(vtrn2q_f64(gPN_0, gPP_0))
                    }};
                    uint8x16x4_t gTabHi = {{
                        vreinterpretq_u8_f64(vtrn1q_f64(gNN_1, gNP_1)),
                        vreinterpretq_u8_f64(vtrn1q_f64(gPN_1, gPP_1)),
                        vreinterpretq_u8_f64(vtrn2q_f64(gNN_1, gNP_1)),
                        vreinterpretq_u8_f64(vtrn2q_f64(gPN_1, gPP_1))
                    }};
                    uint8x16_t gm_0 = vaddq_u8(vshlq_n_u8(vqtbl1q_u8(vreinterpretq_u8_u64(cIdx_0), broadcastLo8), 3), byteBase);
                    uint8x16_t gm_1 = vaddq_u8(vshlq_n_u8(vqtbl1q_u8(vreinterpretq_u8_u64(cIdx_1), broadcastLo8), 3), byteBase);
                    wg_0 = vreinterpretq_f64_u8(vqtbx4q_u8(vqtbl4q_u8(gTabLo, gm_0), gTabHi, vsubq_u8(gm_0, vdupq_n_u8(64))));
                    wg_1 = vreinterpretq_f64_u8(vqtbx4q_u8(vqtbl4q_u8(gTabLo, gm_1), gTabHi, vsubq_u8(gm_1, vdupq_n_u8(64))));
                }
                #undef AMR_PERM4_R4

                float64x2_t minG2 = vminnmq_f64(vbslq_f64(act_0, wg_0, vInfKey), vbslq_f64(act_1, wg_1, vInfKey));
                float64x2_t minGV = vpminnmq_f64(minG2, minG2);
                cst_0 = vmaxnmq_f64(vZero, vsubq_f64(wg_0, minGV));
                cst_1 = vmaxnmq_f64(vZero, vsubq_f64(wg_1, minGV));

                uint64x2_t pb_0 = vandq_u64(ph_0, vdupq_n_u64(1ULL)), pb_1 = vandq_u64(ph_1, vdupq_n_u64(1ULL));
                isi_0 = vaddq_f64(vmulq_n_f64(isi_0, 0.90), vbslq_f64(vceqq_u64(pb_0, b0_0), vZero, vdupq_n_f64(0.10)));
                isi_0 = vaddq_f64(vmulq_n_f64(isi_0, 0.90), vbslq_f64(vceqq_u64(b0_0, b1_0), vZero, vdupq_n_f64(0.10)));
                isi_1 = vaddq_f64(vmulq_n_f64(isi_1, 0.90), vbslq_f64(vceqq_u64(pb_1, b0_1), vZero, vdupq_n_f64(0.10)));
                isi_1 = vaddq_f64(vmulq_n_f64(isi_1, 0.90), vbslq_f64(vceqq_u64(b0_1, b1_1), vZero, vdupq_n_f64(0.10)));
                hst_0 = vorrq_u64(vshlq_n_u64(ph_0, 2), br2_0);
                hst_1 = vorrq_u64(vshlq_n_u64(ph_1, 2), br2_1);
            } else {
                double ps[7][4], pIsi[4], pCst[4];
                uint64_t pHst[4], actArr[4];
                vst1q_f64(&ps[0][0], s0_0); vst1q_f64(&ps[0][2], s0_1);
                vst1q_f64(&ps[1][0], s1_0); vst1q_f64(&ps[1][2], s1_1);
                vst1q_f64(&ps[2][0], s2_0); vst1q_f64(&ps[2][2], s2_1);
                vst1q_f64(&ps[3][0], s3_0); vst1q_f64(&ps[3][2], s3_1);
                vst1q_f64(&ps[4][0], s4_0); vst1q_f64(&ps[4][2], s4_1);
                vst1q_f64(&ps[5][0], s5_0); vst1q_f64(&ps[5][2], s5_1);
                vst1q_f64(&ps[6][0], s6_0); vst1q_f64(&ps[6][2], s6_1);
                vst1q_f64(&pIsi[0], isi_0); vst1q_f64(&pIsi[2], isi_1);
                vst1q_f64(&pCst[0], cst_0); vst1q_f64(&pCst[2], cst_1);
                vst1q_u64(&pHst[0], hst_0); vst1q_u64(&pHst[2], hst_1);
                vst1q_u64(&actArr[0], act_0); vst1q_u64(&actArr[2], act_1);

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
                    byteAcc = vorrq_u64(vshlq_n_u64(byteAcc, 1), vdupq_n_u64(commBit));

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
                s0_0 = vld1q_f64(&ps[0][0]); s0_1 = vld1q_f64(&ps[0][2]);
                s1_0 = vld1q_f64(&ps[1][0]); s1_1 = vld1q_f64(&ps[1][2]);
                s2_0 = vld1q_f64(&ps[2][0]); s2_1 = vld1q_f64(&ps[2][2]);
                s3_0 = vld1q_f64(&ps[3][0]); s3_1 = vld1q_f64(&ps[3][2]);
                s4_0 = vld1q_f64(&ps[4][0]); s4_1 = vld1q_f64(&ps[4][2]);
                s5_0 = vld1q_f64(&ps[5][0]); s5_1 = vld1q_f64(&ps[5][2]);
                s6_0 = vld1q_f64(&ps[6][0]); s6_1 = vld1q_f64(&ps[6][2]);
                isi_0 = vld1q_f64(&pIsi[0]); isi_1 = vld1q_f64(&pIsi[2]);
                cst_0 = vld1q_f64(&pCst[0]); cst_1 = vld1q_f64(&pCst[2]);
                hst_0 = vld1q_u64(&pHst[0]); hst_1 = vld1q_u64(&pHst[2]);
                act_0 = vld1q_u64(&actArr[0]); act_1 = vld1q_u64(&actArr[2]);
            }
        }
        dsdOutputBytes[byteIdx] = (uint8_t)vgetq_lane_u64(byteAcc, 0);
        float64x2_t pk = vmaxnmq_f64(vmaxnmq_f64(vmaxnmq_f64(vabsq_f64(s0_0), vabsq_f64(s1_0)), vmaxnmq_f64(vabsq_f64(s2_0), vabsq_f64(s3_0))),
                                     vmaxnmq_f64(vmaxnmq_f64(vabsq_f64(s4_0), vabsq_f64(s5_0)), vabsq_f64(s6_0)));
        double pAmp = vgetq_lane_f64(pk, 0);
        if (pAmp > maxPeak) maxPeak = pAmp;
    }

    double psOut[7][4], pIsiOut[4], pCstOut[4];
    uint64_t pHstOut[4];
    vst1q_f64(&psOut[0][0], s0_0); vst1q_f64(&psOut[0][2], s0_1);
    vst1q_f64(&psOut[1][0], s1_0); vst1q_f64(&psOut[1][2], s1_1);
    vst1q_f64(&psOut[2][0], s2_0); vst1q_f64(&psOut[2][2], s2_1);
    vst1q_f64(&psOut[3][0], s3_0); vst1q_f64(&psOut[3][2], s3_1);
    vst1q_f64(&psOut[4][0], s4_0); vst1q_f64(&psOut[4][2], s4_1);
    vst1q_f64(&psOut[5][0], s5_0); vst1q_f64(&psOut[5][2], s5_1);
    vst1q_f64(&psOut[6][0], s6_0); vst1q_f64(&psOut[6][2], s6_1);
    vst1q_f64(&pIsiOut[0], isi_0); vst1q_f64(&pIsiOut[2], isi_1);
    vst1q_f64(&pCstOut[0], cst_0); vst1q_f64(&pCstOut[2], cst_1);
    vst1q_u64(&pHstOut[0], hst_0); vst1q_u64(&pHstOut[2], hst_1);
    for (int k = 0; k < 4; k++) {
        slots[k].s0 = psOut[0][k]; slots[k].s1 = psOut[1][k]; slots[k].s2 = psOut[2][k];
        slots[k].s3 = psOut[3][k]; slots[k].s4 = psOut[4][k]; slots[k].s5 = psOut[5][k];
        slots[k].s6 = psOut[6][k]; slots[k].isi = pIsiOut[k];
        slots[k].cost = pCstOut[k]; slots[k].hist = pHstOut[k];
    }
    int cnt = 1;
    if (vgetq_lane_u64(act_0, 1)) cnt = 2;
    if (vgetq_lane_u64(act_1, 0)) cnt = 3;
    if (vgetq_lane_u64(act_1, 1)) cnt = 4;
    *ioCurCount = cnt;
    *ioPeakAmp = maxPeak;
    *ioRng0 = rng0; *ioRng1 = rng1;
    return 1;
}

// ============================================================================
// 4. Radix-4 (2-bit-per-step) Pure-NEON M=8 Kernel (32 two-bit branches/pair)
//    8 surviving parents x 4 Radix-4 branches = 32 trajectories/step, L=20..28,
//    single-instruction 64-byte vqtbl4q_u8 state permutation + Bitonic Top-8!
// ============================================================================

static inline void amr_sdm7_sort8_asc_f64(
    float64x2_t lo0, float64x2_t hi0,
    float64x2_t lo1, float64x2_t hi1,
    float64x2_t out[4]
) {
    float64x2_t p0p = vtrn1q_f64(lo0, hi0), p1r = vtrn2q_f64(hi0, lo0);
    float64x2_t mAl = vminnmq_f64(p0p, p1r), mAh = vmaxnmq_f64(p0p, p1r);
    float64x2_t mAls = vextq_f64(mAl, mAl, 1), mAhs = vextq_f64(mAh, mAh, 1);
    float64x2_t X0 = vtrn1q_f64(vminnmq_f64(mAl, mAls), vmaxnmq_f64(mAl, mAls));
    float64x2_t X1 = vtrn1q_f64(vminnmq_f64(mAh, mAhs), vmaxnmq_f64(mAh, mAhs));

    float64x2_t p2p = vtrn1q_f64(lo1, hi1), p3r = vtrn2q_f64(hi1, lo1);
    float64x2_t mBl = vminnmq_f64(p2p, p3r), mBh = vmaxnmq_f64(p2p, p3r);
    float64x2_t mBls = vextq_f64(mBl, mBl, 1), mBhs = vextq_f64(mBh, mBh, 1);
    float64x2_t Y0 = vtrn1q_f64(vminnmq_f64(mBl, mBls), vmaxnmq_f64(mBl, mBls));
    float64x2_t Y1 = vtrn1q_f64(vminnmq_f64(mBh, mBhs), vmaxnmq_f64(mBh, mBhs));

    float64x2_t Yr0 = vextq_f64(Y1, Y1, 1);
    float64x2_t Yr1 = vextq_f64(Y0, Y0, 1);

    float64x2_t s1_0 = vminnmq_f64(X0, Yr0), s1_2 = vmaxnmq_f64(X0, Yr0);
    float64x2_t s1_1 = vminnmq_f64(X1, Yr1), s1_3 = vmaxnmq_f64(X1, Yr1);

    float64x2_t s2_0 = vminnmq_f64(s1_0, s1_1), s2_1 = vmaxnmq_f64(s1_0, s1_1);
    float64x2_t s2_2 = vminnmq_f64(s1_2, s1_3), s2_3 = vmaxnmq_f64(s1_2, s1_3);

    float64x2_t w0 = vextq_f64(s2_0, s2_0, 1);
    float64x2_t w1 = vextq_f64(s2_1, s2_1, 1);
    float64x2_t w2 = vextq_f64(s2_2, s2_2, 1);
    float64x2_t w3 = vextq_f64(s2_3, s2_3, 1);

    out[0] = vtrn1q_f64(vminnmq_f64(s2_0, w0), vmaxnmq_f64(s2_0, w0));
    out[1] = vtrn1q_f64(vminnmq_f64(s2_1, w1), vmaxnmq_f64(s2_1, w1));
    out[2] = vtrn1q_f64(vminnmq_f64(s2_2, w2), vmaxnmq_f64(s2_2, w2));
    out[3] = vtrn1q_f64(vminnmq_f64(s2_3, w3), vmaxnmq_f64(s2_3, w3));
}

static inline void amr_sdm7_bmerge8_asc_f64(float64x2_t io[4]) {
    float64x2_t c0 = vminnmq_f64(io[0], io[2]), c2 = vmaxnmq_f64(io[0], io[2]);
    float64x2_t c1 = vminnmq_f64(io[1], io[3]), c3 = vmaxnmq_f64(io[1], io[3]);
    float64x2_t d0 = vminnmq_f64(c0, c1), d1 = vmaxnmq_f64(c0, c1);
    float64x2_t d2 = vminnmq_f64(c2, c3), d3 = vmaxnmq_f64(c2, c3);
    float64x2_t w0 = vextq_f64(d0, d0, 1), w1 = vextq_f64(d1, d1, 1);
    float64x2_t w2 = vextq_f64(d2, d2, 1), w3 = vextq_f64(d3, d3, 1);
    io[0] = vtrn1q_f64(vminnmq_f64(d0, w0), vmaxnmq_f64(d0, w0));
    io[1] = vtrn1q_f64(vminnmq_f64(d1, w1), vmaxnmq_f64(d1, w1));
    io[2] = vtrn1q_f64(vminnmq_f64(d2, w2), vmaxnmq_f64(d2, w2));
    io[3] = vtrn1q_f64(vminnmq_f64(d3, w3), vmaxnmq_f64(d3, w3));
}

typedef struct __attribute__((aligned(64))) {
    float64x2_t s0, s1, s2, s3;
    float64x2_t s4, s5, s6, isi;
    float64x2_t cst;
} AMRSDM7Group2Vec;

typedef struct __attribute__((aligned(32))) {
    float64x2_t r01;   // { r0m, r1m }
    float64x2_t r23;   // { r2m, r3  }
    float64x2_t r45;   // { r4,  r5  }
    float64x2_t r6isi; // { r6,  isi }
    float64x2_t v01m;  // { v0,  v1m }
    float64x2_t dchst; // { dc2, reinterpret_f64(hst) }
} AMRSDM7MidParentVec;

int amr_sdm7_radix4_m8_neon(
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
    const double ab0 = a1 * b0, cab0 = c1 * a1 * b0;

    AMRSDM7Group2Vec grp[4];
    AMRSDM7MidParentVec mid[8];
    uint64x2_t hst[4], act[4];
    int curCount = *ioCurCount;
    if (curCount < 1) curCount = 1;
    if (curCount > 8) curCount = 8;

    for (int g = 0; g < 4; g++) {
        int i0 = 2 * g, i1 = 2 * g + 1;
        int s0Idx = (i0 < curCount) ? i0 : 0;
        int s1Idx = (i1 < curCount) ? i1 : 0;
        grp[g].s0  = (float64x2_t){ slots[s0Idx].s0,   slots[s1Idx].s0 };
        grp[g].s1  = (float64x2_t){ slots[s0Idx].s1,   slots[s1Idx].s1 };
        grp[g].s2  = (float64x2_t){ slots[s0Idx].s2,   slots[s1Idx].s2 };
        grp[g].s3  = (float64x2_t){ slots[s0Idx].s3,   slots[s1Idx].s3 };
        grp[g].s4  = (float64x2_t){ slots[s0Idx].s4,   slots[s1Idx].s4 };
        grp[g].s5  = (float64x2_t){ slots[s0Idx].s5,   slots[s1Idx].s5 };
        grp[g].s6  = (float64x2_t){ slots[s0Idx].s6,   slots[s1Idx].s6 };
        grp[g].isi = (float64x2_t){ slots[s0Idx].isi,  slots[s1Idx].isi };
        grp[g].cst = (float64x2_t){ slots[s0Idx].cost, slots[s1Idx].cost };
        hst[g] = (uint64x2_t){ slots[s0Idx].hist,  slots[s1Idx].hist };
        act[g] = (uint64x2_t){ (i0 < curCount) ? ~0ULL : 0ULL, (i1 < curCount) ? ~0ULL : 0ULL };
    }

    double maxPeak = *ioPeakAmp;
    uint64_t rng0 = *ioRng0, rng1 = *ioRng1;

    const int effL = (L < 16) ? 16 : ((L > 28) ? 28 : ((L + 1) & ~1));
    const int shift2 = effL - 2;
    const uint64x2_t tbMask2 = vdupq_n_u64(3ULL << shift2);
    const int64x2_t vNegShift2 = vdupq_n_s64(-shift2);
    const double disc1 = 0.955, disc2 = 0.955 * 0.955;
    const double ditherScale = ditherAmp * (1.0 / 65536.0);

    const float64x2_t vOne = vdupq_n_f64(1.0), vNegOne = vdupq_n_f64(-1.0), vZero = vdupq_n_f64(0.0);
    const float64x2_t vInfKey = vdupq_n_f64(1.0e300);
    const uint64x2_t vClear5 = vdupq_n_u64(~31ULL);
    const uint8x16_t byteBase = {0,1,2,3,4,5,6,7, 0,1,2,3,4,5,6,7};
    const uint8x16_t broadcastLo8 = {0,0,0,0,0,0,0,0, 8,8,8,8,8,8,8,8};
    const uint64x2_t idNN_tbl[4] = { {0ULL, 4ULL}, {8ULL, 12ULL}, {16ULL, 20ULL}, {24ULL, 28ULL} };
    const uint64x2_t idNP_tbl[4] = { {1ULL, 5ULL}, {9ULL, 13ULL}, {17ULL, 21ULL}, {25ULL, 29ULL} };
    const uint64x2_t idPN_tbl[4] = { {2ULL, 6ULL}, {10ULL, 14ULL}, {18ULL, 22ULL}, {26ULL, 30ULL} };
    const uint64x2_t idPP_tbl[4] = { {3ULL, 7ULL}, {11ULL, 15ULL}, {19ULL, 23ULL}, {27ULL, 31ULL} };
    const float64x2_t vDv1B0 = vdupq_n_f64(dv1_b0);
    const double kv2_nn_s = dv2_y0 + dv2_y1,  kv2_np_s = dv2_y0 - dv2_y1;
    const double kv2_pn_s = -dv2_y0 + dv2_y1, kv2_pp_s = -dv2_y0 - dv2_y1;
    const double kp0_nn_s = dp0_y0 + dp0_y1,  kp0_np_s = dp0_y0 - dp0_y1;
    const double kp0_pn_s = -dp0_y0 + dp0_y1, kp0_pp_s = -dp0_y0 - dp0_y1;
    const double kp1_nn_s = dp1_y0 + dp1_y1,  kp1_np_s = dp1_y0 - dp1_y1;
    const double kp1_pn_s = -dp1_y0 + dp1_y1, kp1_pp_s = -dp1_y0 - dp1_y1;

    double gFlat[32] __attribute__((aligned(64)));

    for (int byteIdx = 0; byteIdx < byteCount; byteIdx++) {
        uint64x2_t byteAcc = vdupq_n_u64(0);

        float64x2_t bHiAcc = vZero, bLoAcc = vZero;
        #pragma clang loop unroll(disable)
        for (int g = 0; g < 4; g++) {
            bHiAcc = vmaxnmq_f64(bHiAcc, vmaxnmq_f64(vmaxnmq_f64(vabsq_f64(grp[g].s3), vabsq_f64(grp[g].s4)),
                                                     vmaxnmq_f64(vabsq_f64(grp[g].s5), vabsq_f64(grp[g].s6))));
            bLoAcc = vmaxnmq_f64(bLoAcc, vmaxnmq_f64(vmaxnmq_f64(vabsq_f64(grp[g].s0), vabsq_f64(grp[g].s1)),
                                                     vabsq_f64(grp[g].s2)));
        }
        double byteHi = vmaxnmvq_f64(bHiAcc);
        double bytePk = fmax(byteHi, vmaxnmvq_f64(bLoAcc));
        if (bytePk > maxPeak) maxPeak = bytePk;
        const int bBase = byteIdx << 3;
        float64x2_t uMax01 = vmaxnmq_f64(vabsq_f64(vld1q_f64(&inputSamples[bBase])),
                                         vabsq_f64(vld1q_f64(&inputSamples[bBase + 2])));
        float64x2_t uMax23 = vmaxnmq_f64(vabsq_f64(vld1q_f64(&inputSamples[bBase + 4])),
                                         vabsq_f64(vld1q_f64(&inputSamples[bBase + 6])));
        double uByteMax = vmaxnmvq_f64(vmaxnmq_f64(uMax01, uMax23));
        int needPerPairBounds = (bytePk > 0.62 || uByteMax > 0.85);

        for (int pairPos = 0; pairPos < 4; pairPos++) {
            int sampleIdx = (byteIdx << 3) + (pairPos << 1);
            double u0 = inputSamples[sampleIdx];
            double u1 = inputSamples[sampleIdx + 1];
            double u2 = (sampleIdx + 2 < sampleCount) ? inputSamples[sampleIdx + 2] : tailNextSample;

            uint64_t r64 = rng0 + rng1, xr = rng1 ^ rng0;
            rng0 = ((rng0 << 24) | (rng0 >> 40)) ^ xr ^ (xr << 16);
            rng1 = (xr << 37) | (xr >> 27);
            double d0 = (double)((int32_t)(r64 & 0xFFFFULL) - (int32_t)((r64 >> 16) & 0xFFFFULL)) * ditherScale;
            double d1 = (double)((int32_t)((r64 >> 32) & 0xFFFFULL) - (int32_t)(r64 >> 48)) * ditherScale;

            double maxPk = bytePk, maxHi = byteHi;
            if (__builtin_expect(needPerPairBounds && pairPos > 0, 0)) {
                float64x2_t pkMaxV = vZero, hiMaxV = vZero;
                #pragma clang loop unroll(disable)
                for (int g = 0; g < 4; g++) {
                    float64x2_t mhG = vmaxnmq_f64(vmaxnmq_f64(vabsq_f64(grp[g].s3), vabsq_f64(grp[g].s4)),
                                                  vmaxnmq_f64(vabsq_f64(grp[g].s5), vabsq_f64(grp[g].s6)));
                    float64x2_t pkG = vmaxnmq_f64(vmaxnmq_f64(vmaxnmq_f64(vabsq_f64(grp[g].s0), vabsq_f64(grp[g].s1)), vabsq_f64(grp[g].s2)), mhG);
                    pkMaxV = vmaxnmq_f64(pkMaxV, pkG);
                    hiMaxV = vmaxnmq_f64(hiMaxV, mhG);
                }
                maxPk = vmaxnmvq_f64(pkMaxV);
                maxHi = vmaxnmvq_f64(hiMaxV);
                if (maxPk > maxPeak) maxPeak = maxPk;
            }

            if (__builtin_expect(maxPk <= 1.18 && maxHi <= 1.13 && ((fabs(u0) <= 0.88 && fabs(u1) <= 0.88) || (maxPk <= 0.82 && fabs(u0) <= 0.97 && fabs(u1) <= 0.97)), 1)) {
                float64x2_t lo[4], hi[4];
                int hasBonus = 0;

                const float64x2_t bU0 = vdupq_n_f64(b0 * u0), bU1 = vdupq_n_f64(b0 * u1);
                const float64x2_t bV0 = vdupq_n_f64(u0 + d0), bV1 = vdupq_n_f64(u1 + d1), bV2 = vdupq_n_f64(u2);
                const float64x2_t bP0 = vdupq_n_f64(o0[0] * b0 * u2), bP1 = vdupq_n_f64(o1[0] * b0 * u2);

                #pragma clang loop unroll(disable)
                for (int g = 0; g < 4; g++) {
                    float64x2_t s0G = grp[g].s0, s1G = grp[g].s1, s2G = grp[g].s2, s3G = grp[g].s3;
                    float64x2_t s4G = grp[g].s4, s5G = grp[g].s5, s6G = grp[g].s6, isiG = grp[g].isi;
                    float64x2_t cstG = grp[g].cst;
                    uint64x2_t hstG = hst[g], actG = act[g];

                    float64x2_t t0 = vaddq_f64(s0G, bU0);
                    float64x2_t t1 = vfmsq_n_f64(vfmaq_n_f64(s1G, s0G, a1), s2G, g1);
                    float64x2_t t2 = vfmaq_n_f64(s2G, t1, c1);
                    float64x2_t t3 = vfmsq_n_f64(vfmaq_n_f64(s3G, s2G, a2), s4G, g2);
                    float64x2_t t4 = vfmaq_n_f64(s4G, t3, c2);
                    float64x2_t t5 = vfmsq_n_f64(vfmaq_n_f64(s5G, s4G, a3), s6G, g3);
                    float64x2_t t6 = vfmaq_n_f64(s6G, t5, c3);

                    float64x2_t r0mG = vaddq_f64(t0, bU1);
                    float64x2_t r1mG = vfmsq_n_f64(vfmaq_n_f64(t1, t0, a1), t2, g1);
                    float64x2_t r2mG = vfmaq_n_f64(t2, r1mG, c1);
                    float64x2_t r3G  = vfmsq_n_f64(vfmaq_n_f64(t3, t2, a2), t4, g2);
                    float64x2_t r4G  = vfmaq_n_f64(t4, r3G, c2);
                    float64x2_t r5G  = vfmsq_n_f64(vfmaq_n_f64(t5, t4, a3), t6, g3);
                    float64x2_t r6G  = vfmaq_n_f64(t6, r5G, c3);

                    float64x2_t v0G  = AMR_DOT7_BALANCED_F64(bV0, s0G, s1G, s2G, s3G, s4G, s5G, s6G, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                    float64x2_t v1MG = AMR_DOT7_BALANCED_F64(bV1, t0, t1, t2, t3, t4, t5, t6, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                    float64x2_t v2MG = AMR_DOT7_BALANCED_F64(bV2, r0mG, r1mG, r2mG, r3G, r4G, r5G, r6G, ff[0], ff[1], ff[2], ff[3], ff[4], ff[5], ff[6]);
                    float64x2_t p0MG = AMR_DOT7_BALANCED_F64(bP0, r0mG, r1mG, r2mG, r3G, r4G, r5G, r6G, q0[0], q0[1], q0[2], q0[3], q0[4], q0[5], q0[6]);
                    float64x2_t p1MG = AMR_DOT7_BALANCED_F64(bP1, r0mG, r1mG, r2mG, r3G, r4G, r5G, r6G, q1[0], q1[1], q1[2], q1[3], q1[4], q1[5], q1[6]);
                    float64x2_t dc2G = vmulq_n_f64(cstG, disc2);

                    // Store 16-byte per-parent vectors for 1-cycle Store-to-Load Forwarding during winner gather
                    AMRSDM7MidParentVec *m0 = &mid[2 * g];
                    AMRSDM7MidParentVec *m1 = &mid[2 * g + 1];
                    m0->r01   = vtrn1q_f64(r0mG, r1mG); m1->r01   = vtrn2q_f64(r0mG, r1mG);
                    m0->r23   = vtrn1q_f64(r2mG, r3G);  m1->r23   = vtrn2q_f64(r2mG, r3G);
                    m0->r45   = vtrn1q_f64(r4G,  r5G);  m1->r45   = vtrn2q_f64(r4G,  r5G);
                    m0->r6isi = vtrn1q_f64(r6G,  isiG); m1->r6isi = vtrn2q_f64(r6G,  isiG);
                    m0->v01m  = vtrn1q_f64(v0G,  v1MG); m1->v01m  = vtrn2q_f64(v0G,  v1MG);
                    float64x2_t hstF = vreinterpretq_f64_u64(hstG);
                    m0->dchst = vtrn1q_f64(dc2G, hstF); m1->dchst = vtrn2q_f64(dc2G, hstF);

                    int grpBonus = 0;
                    float64x2_t iNN = vZero, iNP = vZero, iPN = vZero, iPP = vZero;
                    if (__builtin_expect(maxPk > 0.83, 0)) {
                        float64x2_t pkTR = vmaxnmq_f64(
                            vmaxnmq_f64(vmaxnmq_f64(vabsq_f64(t1), vabsq_f64(t2)),
                                        vmaxnmq_f64(vmaxnmq_f64(vabsq_f64(t3), vabsq_f64(t4)),
                                                    vmaxnmq_f64(vabsq_f64(t5), vabsq_f64(t6)))),
                            vmaxnmq_f64(vmaxnmq_f64(vmaxnmq_f64(vabsq_f64(r3G), vabsq_f64(r4G)),
                                                    vmaxnmq_f64(vabsq_f64(r5G), vabsq_f64(r6G))),
                                        vmaxnmq_f64(vmaxnmq_f64(vaddq_f64(vabsq_f64(t0), vdupq_n_f64(b0)),
                                                                vaddq_f64(vabsq_f64(r0mG), vdupq_n_f64(2.0 * b0))),
                                                    vmaxnmq_f64(vaddq_f64(vabsq_f64(r1mG), vdupq_n_f64(ab0)),
                                                                vaddq_f64(vabsq_f64(r2mG), vdupq_n_f64(cab0)))))
                        );
                        if (__builtin_expect(vmaxnmvq_f64(pkTR) > c->softClipThreshold, 0)) {
                            grpBonus = 1;
                            float64x2_t vThr = vdupq_n_f64(c->softClipThreshold);
                            float64x2_t shT = vaddq_f64(vaddq_f64(amr_sdm7_ex2_v2(t1, vThr), amr_sdm7_ex2_v2(t2, vThr)),
                                                        vaddq_f64(vaddq_f64(amr_sdm7_ex2_v2(t3, vThr), amr_sdm7_ex2_v2(t4, vThr)),
                                                                  vaddq_f64(amr_sdm7_ex2_v2(t5, vThr), amr_sdm7_ex2_v2(t6, vThr))));
                            float64x2_t shR = vaddq_f64(vaddq_f64(amr_sdm7_ex2_v2(r3G, vThr), amr_sdm7_ex2_v2(r4G, vThr)),
                                                        vaddq_f64(amr_sdm7_ex2_v2(r5G, vThr), amr_sdm7_ex2_v2(r6G, vThr)));
                            float64x2_t baseB = vfmaq_n_f64(shR, shT, disc1);
                            float64x2_t b0N = vaddq_f64(vfmaq_n_f64(baseB, amr_sdm7_ex2_v2(vaddq_f64(t0, vdupq_n_f64(b0)), vThr), disc1),
                                                        vaddq_f64(amr_sdm7_ex2_v2(vaddq_f64(r1mG, vdupq_n_f64(ab0)), vThr),
                                                                  amr_sdm7_ex2_v2(vaddq_f64(r2mG, vdupq_n_f64(cab0)), vThr)));
                            float64x2_t b0P = vaddq_f64(vfmaq_n_f64(baseB, amr_sdm7_ex2_v2(vsubq_f64(t0, vdupq_n_f64(b0)), vThr), disc1),
                                                        vaddq_f64(amr_sdm7_ex2_v2(vsubq_f64(r1mG, vdupq_n_f64(ab0)), vThr),
                                                                  amr_sdm7_ex2_v2(vsubq_f64(r2mG, vdupq_n_f64(cab0)), vThr)));
                            float64x2_t exR0m = amr_sdm7_ex2_v2(r0mG, vThr);
                            iNN = vmulq_n_f64(vaddq_f64(b0N, amr_sdm7_ex2_v2(vaddq_f64(r0mG, vdupq_n_f64(2.0 * b0)), vThr)), 24.0);
                            iNP = vmulq_n_f64(vaddq_f64(b0N, exR0m), 24.0);
                            iPN = vmulq_n_f64(vaddq_f64(b0P, exR0m), 24.0);
                            iPP = vmulq_n_f64(vaddq_f64(b0P, amr_sdm7_ex2_v2(vsubq_f64(r0mG, vdupq_n_f64(2.0 * b0)), vThr)), 24.0);
                        }
                    }
                    if (__builtin_expect(isiOn && (vminnmvq_f64(vabsq_f64(v0G)) < 1.0e-4 || vminnmvq_f64(vabsq_f64(v1MG)) < (dv1_b0 + 1.0e-4)), 0)) {
                        float64x2_t mhG = vmaxnmq_f64(vmaxnmq_f64(vabsq_f64(s3G), vabsq_f64(s4G)),
                                                      vmaxnmq_f64(vabsq_f64(s5G), vabsq_f64(s6G)));
                        double dNN[2] = {0, 0}, dNP[2] = {0, 0}, dPN[2] = {0, 0}, dPP[2] = {0, 0};
                        int hitIsi = 0;
                        for (int k = 0; k < 2; k++) {
                            double vv0 = (k == 0) ? vgetq_lane_f64(v0G, 0) : vgetq_lane_f64(v0G, 1);
                            double vv1m = (k == 0) ? vgetq_lane_f64(v1MG, 0) : vgetq_lane_f64(v1MG, 1);
                            double vv1N = vv1m + dv1_b0, vv1P = vv1m - dv1_b0;
                            if (fabs(vv0) < 1.0e-4 || fabs(vv1N) < 1.0e-4 || fabs(vv1P) < 1.0e-4) {
                                hitIsi = 1;
                                double mh = (k == 0) ? vgetq_lane_f64(mhG, 0) : vgetq_lane_f64(mhG, 1);
                                double i0 = (k == 0) ? vgetq_lane_f64(isiG, 0) : vgetq_lane_f64(isiG, 1);
                                uint64_t hk = (k == 0) ? vgetq_lane_u64(hstG, 0) : vgetq_lane_u64(hstG, 1);
                                uint64_t bp1 = hk & 1ULL, bp2 = (hk >> 1) & 1ULL;
                                double p0N = disc1 * amr_sdm7_isi_micro_penalty(vv0, mh, bp1, bp2, 0ULL, i0, c->isiLambda);
                                double p0P = disc1 * amr_sdm7_isi_micro_penalty(vv0, mh, bp1, bp2, 1ULL, i0, c->isiLambda);
                                double iAfterN = 0.90 * i0 + ((bp1 != 0ULL) ? 0.10 : 0.0);
                                double iAfterP = 0.90 * i0 + ((bp1 != 1ULL) ? 0.10 : 0.0);
                                dNN[k] = p0N + amr_sdm7_isi_micro_penalty(vv1N, mh, 0ULL, bp1, 0ULL, iAfterN, c->isiLambda);
                                dNP[k] = p0N + amr_sdm7_isi_micro_penalty(vv1N, mh, 0ULL, bp1, 1ULL, iAfterN, c->isiLambda);
                                dPN[k] = p0P + amr_sdm7_isi_micro_penalty(vv1P, mh, 1ULL, bp1, 0ULL, iAfterP, c->isiLambda);
                                dPP[k] = p0P + amr_sdm7_isi_micro_penalty(vv1P, mh, 1ULL, bp1, 1ULL, iAfterP, c->isiLambda);
                            }
                        }
                        if (hitIsi) {
                            grpBonus = 1;
                            iNN = vaddq_f64(iNN, vld1q_f64(dNN));
                            iNP = vaddq_f64(iNP, vld1q_f64(dNP));
                            iPN = vaddq_f64(iPN, vld1q_f64(dPN));
                            iPP = vaddq_f64(iPP, vld1q_f64(dPP));
                        }
                    }

                    float64x2_t dc2Plus1 = vaddq_f64(dc2G, vOne);
                    float64x2_t e0n = vaddq_f64(v0G, vOne), e0p = vsubq_f64(v0G, vOne);
                    float64x2_t g0n = vfmaq_n_f64(dc2Plus1, vmulq_f64(e0n, e0n), disc1);
                    float64x2_t g0p = vfmaq_n_f64(dc2Plus1, vmulq_f64(e0p, e0p), disc1);
                    float64x2_t v1n = vaddq_f64(v1MG, vDv1B0), v1p = vsubq_f64(v1MG, vDv1B0);
                    float64x2_t e1nn = vaddq_f64(v1n, vOne), e1np = vsubq_f64(v1n, vOne);
                    float64x2_t e1pn = vaddq_f64(v1p, vOne), e1pp = vsubq_f64(v1p, vOne);
                    float64x2_t gNN = vfmaq_f64(g0n, e1nn, e1nn);
                    float64x2_t gNP = vfmaq_f64(g0n, e1np, e1np);
                    float64x2_t gPN = vfmaq_f64(g0p, e1pn, e1pn);
                    float64x2_t gPP = vfmaq_f64(g0p, e1pp, e1pp);
                    if (__builtin_expect(grpBonus, 0)) {
                        gNN = vaddq_f64(gNN, iNN);
                        gNP = vaddq_f64(gNP, iNP);
                        gPN = vaddq_f64(gPN, iPN);
                        gPP = vaddq_f64(gPP, iPP);
                        if (!hasBonus) {
                            for (int prev = 0; prev < 8 * g; prev++) gFlat[prev] = 0.0;
                            hasBonus = 1;
                        }
                    }
                    if (__builtin_expect(hasBonus, 0)) {
                        vst1q_f64(&gFlat[8 * g + 0], vtrn1q_f64(iNN, iNP));
                        vst1q_f64(&gFlat[8 * g + 2], vtrn1q_f64(iPN, iPP));
                        vst1q_f64(&gFlat[8 * g + 4], vtrn2q_f64(iNN, iNP));
                        vst1q_f64(&gFlat[8 * g + 6], vtrn2q_f64(iPN, iPP));
                    }

                    float64x2_t knn, knp, kpn, kpp;
                    {
                        float64x2_t v2 = vaddq_f64(v2MG, vdupq_n_f64(kv2_nn_s));
                        float64x2_t y2 = vbslq_f64(vcgeq_f64(v2, vZero), vOne, vNegOne);
                        float64x2_t e2 = vsubq_f64(vabsq_f64(v2), vOne);
                        float64x2_t p0 = vfmsq_n_f64(vaddq_f64(p0MG, vdupq_n_f64(kp0_nn_s)), y2, dp0_y2);
                        float64x2_t p1 = vfmsq_n_f64(vaddq_f64(p1MG, vdupq_n_f64(kp1_nn_s)), y2, dp1_y2);
                        float64x2_t f1 = vfmaq_n_f64(vfmaq_n_f64(gNN, vmulq_f64(e2, e2), 0.85), vfmaq_f64(vmulq_f64(p0, p0), p1, p1), 0.25);
                        knn = vbslq_f64(actG, vreinterpretq_f64_u64(vorrq_u64(vandq_u64(vreinterpretq_u64_f64(f1), vClear5), idNN_tbl[g])), vInfKey);
                    }
                    {
                        float64x2_t v2 = vaddq_f64(v2MG, vdupq_n_f64(kv2_np_s));
                        float64x2_t y2 = vbslq_f64(vcgeq_f64(v2, vZero), vOne, vNegOne);
                        float64x2_t e2 = vsubq_f64(vabsq_f64(v2), vOne);
                        float64x2_t p0 = vfmsq_n_f64(vaddq_f64(p0MG, vdupq_n_f64(kp0_np_s)), y2, dp0_y2);
                        float64x2_t p1 = vfmsq_n_f64(vaddq_f64(p1MG, vdupq_n_f64(kp1_np_s)), y2, dp1_y2);
                        float64x2_t f1 = vfmaq_n_f64(vfmaq_n_f64(gNP, vmulq_f64(e2, e2), 0.85), vfmaq_f64(vmulq_f64(p0, p0), p1, p1), 0.25);
                        knp = vbslq_f64(actG, vreinterpretq_f64_u64(vorrq_u64(vandq_u64(vreinterpretq_u64_f64(f1), vClear5), idNP_tbl[g])), vInfKey);
                    }
                    {
                        float64x2_t v2 = vaddq_f64(v2MG, vdupq_n_f64(kv2_pn_s));
                        float64x2_t y2 = vbslq_f64(vcgeq_f64(v2, vZero), vOne, vNegOne);
                        float64x2_t e2 = vsubq_f64(vabsq_f64(v2), vOne);
                        float64x2_t p0 = vfmsq_n_f64(vaddq_f64(p0MG, vdupq_n_f64(kp0_pn_s)), y2, dp0_y2);
                        float64x2_t p1 = vfmsq_n_f64(vaddq_f64(p1MG, vdupq_n_f64(kp1_pn_s)), y2, dp1_y2);
                        float64x2_t f1 = vfmaq_n_f64(vfmaq_n_f64(gPN, vmulq_f64(e2, e2), 0.85), vfmaq_f64(vmulq_f64(p0, p0), p1, p1), 0.25);
                        kpn = vbslq_f64(actG, vreinterpretq_f64_u64(vorrq_u64(vandq_u64(vreinterpretq_u64_f64(f1), vClear5), idPN_tbl[g])), vInfKey);
                    }
                    {
                        float64x2_t v2 = vaddq_f64(v2MG, vdupq_n_f64(kv2_pp_s));
                        float64x2_t y2 = vbslq_f64(vcgeq_f64(v2, vZero), vOne, vNegOne);
                        float64x2_t e2 = vsubq_f64(vabsq_f64(v2), vOne);
                        float64x2_t p0 = vfmsq_n_f64(vaddq_f64(p0MG, vdupq_n_f64(kp0_pp_s)), y2, dp0_y2);
                        float64x2_t p1 = vfmsq_n_f64(vaddq_f64(p1MG, vdupq_n_f64(kp1_pp_s)), y2, dp1_y2);
                        float64x2_t f1 = vfmaq_n_f64(vfmaq_n_f64(gPP, vmulq_f64(e2, e2), 0.85), vfmaq_f64(vmulq_f64(p0, p0), p1, p1), 0.25);
                        kpp = vbslq_f64(actG, vreinterpretq_f64_u64(vorrq_u64(vandq_u64(vreinterpretq_u64_f64(f1), vClear5), idPP_tbl[g])), vInfKey);
                    }

                    float64x2_t alo = vminnmq_f64(knn, knp), ahi = vmaxnmq_f64(knn, knp);
                    float64x2_t blo = vminnmq_f64(kpn, kpp), bhi = vmaxnmq_f64(kpn, kpp);
                    lo[g] = vminnmq_f64(alo, blo);
                    hi[g] = vminnmq_f64(vmaxnmq_f64(alo, blo), vminnmq_f64(ahi, bhi));
                }

                float64x2_t m0123 = vminnmq_f64(vminnmq_f64(lo[0], lo[1]), vminnmq_f64(lo[2], lo[3]));
                float64x2_t bestKey = vpminnmq_f64(m0123, m0123);
                uint64x2_t bestP = vshrq_n_u64(vandq_u64(vreinterpretq_u64_f64(bestKey), vdupq_n_u64(31ULL)), 2);
                uint8x16_t bpMask = vaddq_u8(vshlq_n_u8(vqtbl1q_u8(vreinterpretq_u8_u64(bestP), broadcastLo8), 3), byteBase);
                uint8x16x4_t hTab = {{
                    vreinterpretq_u8_u64(hst[0]), vreinterpretq_u8_u64(hst[1]),
                    vreinterpretq_u8_u64(hst[2]), vreinterpretq_u8_u64(hst[3])
                }};
                uint64x2_t bestHst = vreinterpretq_u64_u8(vqtbl4q_u8(hTab, bpMask));
                uint64x2_t comm2 = vandq_u64(vshlq_u64(bestHst, vNegShift2), vdupq_n_u64(3ULL));
                byteAcc = vorrq_u64(vshlq_n_u64(byteAcc, 2), comm2);

                uint64x2_t commMasked = vandq_u64(bestHst, tbMask2);
                for (int g = 0; g < 4; g++) {
                    uint64x2_t val = vandq_u64(act[g], vceqq_u64(vandq_u64(hst[g], tbMask2), commMasked));
                    lo[g] = vbslq_f64(val, lo[g], vInfKey);
                    hi[g] = vbslq_f64(val, hi[g], vInfKey);
                }

                float64x2_t A[4], B[4], win[4];
                amr_sdm7_sort8_asc_f64(lo[0], hi[0], lo[1], hi[1], A);
                amr_sdm7_sort8_asc_f64(lo[2], hi[2], lo[3], hi[3], B);
                win[0] = vminnmq_f64(A[0], vextq_f64(B[3], B[3], 1));
                win[1] = vminnmq_f64(A[1], vextq_f64(B[2], B[2], 1));
                win[2] = vminnmq_f64(A[2], vextq_f64(B[1], B[1], 1));
                win[3] = vminnmq_f64(A[3], vextq_f64(B[0], B[0], 1));
                amr_sdm7_bmerge8_asc_f64(win);

                float64x2_t wg[4];
                #pragma clang loop unroll(disable)
                for (int g = 0; g < 4; g++) {
                    uint64x2_t actG = vcltq_f64(win[g], vInfKey);
                    act[g] = actG;
                    float64x2_t wKey = vbslq_f64(actG, win[g], bestKey);
                    uint64x2_t cIdx = vandq_u64(vreinterpretq_u64_f64(wKey), vdupq_n_u64(31ULL));
                    uint64x2_t pIdx = vshrq_n_u64(cIdx, 2);
                    uint64x2_t br2  = vandq_u64(cIdx, vdupq_n_u64(3ULL));
                    uint64x2_t b0B  = vshrq_n_u64(br2, 1);
                    uint64x2_t b1B  = vandq_u64(br2, vdupq_n_u64(1ULL));
                    float64x2_t y0f = vbslq_f64(vceqq_u64(b0B, vdupq_n_u64(1ULL)), vOne, vNegOne);
                    float64x2_t y1f = vbslq_f64(vceqq_u64(b1B, vdupq_n_u64(1ULL)), vOne, vNegOne);

                    const AMRSDM7MidParentVec *mp0 = &mid[vgetq_lane_u64(pIdx, 0)];
                    const AMRSDM7MidParentVec *mp1 = &mid[vgetq_lane_u64(pIdx, 1)];
                    float64x2_t p0_r01 = mp0->r01,   p1_r01 = mp1->r01;
                    float64x2_t p0_r23 = mp0->r23,   p1_r23 = mp1->r23;
                    float64x2_t p0_r45 = mp0->r45,   p1_r45 = mp1->r45;
                    float64x2_t p0_r6i = mp0->r6isi, p1_r6i = mp1->r6isi;
                    float64x2_t p0_v01 = mp0->v01m,  p1_v01 = mp1->v01m;
                    float64x2_t p0_dch = mp0->dchst, p1_dch = mp1->dchst;

                    float64x2_t wr0  = vtrn1q_f64(p0_r01, p1_r01);
                    float64x2_t wr1  = vtrn2q_f64(p0_r01, p1_r01);
                    float64x2_t wr2  = vtrn1q_f64(p0_r23, p1_r23);
                    float64x2_t ns3  = vtrn2q_f64(p0_r23, p1_r23);
                    float64x2_t ns4  = vtrn1q_f64(p0_r45, p1_r45);
                    float64x2_t ns5  = vtrn2q_f64(p0_r45, p1_r45);
                    float64x2_t ns6  = vtrn1q_f64(p0_r6i, p1_r6i);
                    float64x2_t wisi = vtrn2q_f64(p0_r6i, p1_r6i);
                    float64x2_t wv0  = vtrn1q_f64(p0_v01, p1_v01);
                    float64x2_t wv1m = vtrn2q_f64(p0_v01, p1_v01);
                    float64x2_t wdc  = vtrn1q_f64(p0_dch, p1_dch);
                    uint64x2_t  phG  = vreinterpretq_u64_f64(vtrn2q_f64(p0_dch, p1_dch));

                    float64x2_t ns0 = vfmsq_n_f64(wr0, vaddq_f64(y0f, y1f), b0);
                    float64x2_t ns1 = vfmsq_n_f64(wr1, y0f, ab0);
                    float64x2_t ns2 = vfmsq_n_f64(wr2, y0f, cab0);

                    if (__builtin_expect(maxPk > 0.94, 0)) {
                        ns0 = amr_sdm7_soft_ceiling_v2(ns0);
                        ns1 = amr_sdm7_soft_ceiling_v2(ns1);
                        ns2 = amr_sdm7_soft_ceiling_v2(ns2);
                        ns3 = amr_sdm7_soft_ceiling_v2(ns3);
                        ns4 = amr_sdm7_soft_ceiling_v2(ns4);
                        ns5 = amr_sdm7_soft_ceiling_v2(ns5);
                        ns6 = amr_sdm7_soft_ceiling_v2(ns6);
                    }
                    grp[g].s0 = ns0; grp[g].s1 = ns1; grp[g].s2 = ns2; grp[g].s3 = ns3;
                    grp[g].s4 = ns4; grp[g].s5 = ns5; grp[g].s6 = ns6;

                    uint64x2_t pb = vandq_u64(phG, vdupq_n_u64(1ULL));
                    float64x2_t isiStep = vaddq_f64(vmulq_n_f64(wisi, 0.90), vbslq_f64(vceqq_u64(pb, b0B), vZero, vdupq_n_f64(0.10)));
                    grp[g].isi = vaddq_f64(vmulq_n_f64(isiStep, 0.90), vbslq_f64(vceqq_u64(b0B, b1B), vZero, vdupq_n_f64(0.10)));
                    hst[g] = vorrq_u64(vshlq_n_u64(phG, 2), br2);

                    float64x2_t we0 = vsubq_f64(wv0, y0f);
                    float64x2_t we1 = vsubq_f64(vfmsq_n_f64(wv1m, y0f, dv1_b0), y1f);
                    float64x2_t baseG = vfmaq_f64(vfmaq_n_f64(wdc, vmulq_f64(we0, we0), disc1), we1, we1);
                    if (__builtin_expect(hasBonus, 0)) {
                        uint64_t c0 = vgetq_lane_u64(cIdx, 0), c1i = vgetq_lane_u64(cIdx, 1);
                        baseG = vaddq_f64(baseG, (float64x2_t){ gFlat[c0], gFlat[c1i] });
                    }
                    wg[g] = baseG;
                }

                float64x2_t minG01 = vminnmq_f64(vbslq_f64(act[0], wg[0], vInfKey), vbslq_f64(act[1], wg[1], vInfKey));
                float64x2_t minG23 = vminnmq_f64(vbslq_f64(act[2], wg[2], vInfKey), vbslq_f64(act[3], wg[3], vInfKey));
                float64x2_t minGAll = vminnmq_f64(minG01, minG23);
                float64x2_t minGV = vpminnmq_f64(minGAll, minGAll);
                grp[0].cst = vmaxnmq_f64(vZero, vsubq_f64(wg[0], minGV));
                grp[1].cst = vmaxnmq_f64(vZero, vsubq_f64(wg[1], minGV));
                grp[2].cst = vmaxnmq_f64(vZero, vsubq_f64(wg[2], minGV));
                grp[3].cst = vmaxnmq_f64(vZero, vsubq_f64(wg[3], minGV));
            } else {
                double ps[7][8], pIsi[8], pCst[8];
                uint64_t pHst[8], actArr[8];
                for (int g = 0; g < 4; g++) {
                    vst1q_f64(&ps[0][2 * g], grp[g].s0); vst1q_f64(&ps[1][2 * g], grp[g].s1);
                    vst1q_f64(&ps[2][2 * g], grp[g].s2); vst1q_f64(&ps[3][2 * g], grp[g].s3);
                    vst1q_f64(&ps[4][2 * g], grp[g].s4); vst1q_f64(&ps[5][2 * g], grp[g].s5);
                    vst1q_f64(&ps[6][2 * g], grp[g].s6);
                    vst1q_f64(&pIsi[2 * g], grp[g].isi); vst1q_f64(&pCst[2 * g], grp[g].cst);
                    vst1q_u64(&pHst[2 * g], hst[g]); vst1q_u64(&actArr[2 * g], act[g]);
                }

                for (int sub = 0; sub < 2; sub++) {
                    double uu0 = (sub == 0) ? u0 : u1;
                    double uu1 = (sub == 0) ? u1 : u2;
                    double dd  = (sub == 0) ? d0 : d1;
                    double candS[16][7], candG[16], candF[16], candIsi[16];
                    uint64_t candH[16];
                    for (int p = 0; p < 8; p++) {
                        if (!actArr[p]) { candF[2 * p] = 1e300; candF[2 * p + 1] = 1e300; continue; }
                        amr_sdm7_eval_overload_lane(
                            ps[0][p], ps[1][p], ps[2][p], ps[3][p], ps[4][p], ps[5][p], ps[6][p],
                            pIsi[p], pHst[p], disc1 * pCst[p], dd, uu0, uu1, isiOn, c,
                            candS[2 * p], &candG[2 * p], &candF[2 * p],
                            candS[2 * p + 1], &candG[2 * p + 1], &candF[2 * p + 1]
                        );
                        candH[2 * p] = pHst[p] << 1;
                        candH[2 * p + 1] = (pHst[p] << 1) | 1ULL;
                        candIsi[2 * p] = 0.90 * pIsi[p] + (((pHst[p] & 1ULL) != 0ULL) ? 0.10 : 0.0);
                        candIsi[2 * p + 1] = 0.90 * pIsi[p] + (((pHst[p] & 1ULL) != 1ULL) ? 0.10 : 0.0);
                    }
                    int bestC = 0;
                    for (int i = 1; i < 16; i++) if (candF[i] < candF[bestC]) bestC = i;
                    uint64_t commBit = (candH[bestC] >> effL) & 1ULL;
                    byteAcc = vorrq_u64(vshlq_n_u64(byteAcc, 1), vdupq_n_u64(commBit));

                    int validIdx[16], vCnt = 0;
                    for (int i = 0; i < 16; i++) {
                        if (candF[i] < 1e299 && ((candH[i] >> effL) & 1ULL) == commBit) validIdx[vCnt++] = i;
                    }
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
                        for (int k = 0; k < 7; k++) ps[k][s] = candS[ci][k];
                        pIsi[s] = candIsi[ci];
                        pCst[s] = fmax(0.0, candG[ci] - minG);
                        pHst[s] = candH[ci];
                        actArr[s] = (s < keep) ? ~0ULL : 0ULL;
                    }
                }
                for (int g = 0; g < 4; g++) {
                    grp[g].s0 = vld1q_f64(&ps[0][2 * g]); grp[g].s1 = vld1q_f64(&ps[1][2 * g]);
                    grp[g].s2 = vld1q_f64(&ps[2][2 * g]); grp[g].s3 = vld1q_f64(&ps[3][2 * g]);
                    grp[g].s4 = vld1q_f64(&ps[4][2 * g]); grp[g].s5 = vld1q_f64(&ps[5][2 * g]);
                    grp[g].s6 = vld1q_f64(&ps[6][2 * g]);
                    grp[g].isi = vld1q_f64(&pIsi[2 * g]); grp[g].cst = vld1q_f64(&pCst[2 * g]);
                    hst[g] = vld1q_u64(&pHst[2 * g]); act[g] = vld1q_u64(&actArr[2 * g]);
                }
                needPerPairBounds = 1;
                bytePk = 1.25;
                byteHi = 1.25;
            }
        }
        dsdOutputBytes[byteIdx] = (uint8_t)vgetq_lane_u64(byteAcc, 0);
    }

    double psOut[7][8], pIsiOut[8], pCstOut[8];
    uint64_t pHstOut[8], pActOut[8];
    for (int g = 0; g < 4; g++) {
        vst1q_f64(&psOut[0][2 * g], grp[g].s0); vst1q_f64(&psOut[1][2 * g], grp[g].s1);
        vst1q_f64(&psOut[2][2 * g], grp[g].s2); vst1q_f64(&psOut[3][2 * g], grp[g].s3);
        vst1q_f64(&psOut[4][2 * g], grp[g].s4); vst1q_f64(&psOut[5][2 * g], grp[g].s5);
        vst1q_f64(&psOut[6][2 * g], grp[g].s6);
        vst1q_f64(&pIsiOut[2 * g], grp[g].isi); vst1q_f64(&pCstOut[2 * g], grp[g].cst);
        vst1q_u64(&pHstOut[2 * g], hst[g]); vst1q_u64(&pActOut[2 * g], act[g]);
    }
    int cnt = 0;
    for (int k = 0; k < 8; k++) {
        if (pActOut[k]) {
            slots[cnt].s0 = psOut[0][k]; slots[cnt].s1 = psOut[1][k]; slots[cnt].s2 = psOut[2][k];
            slots[cnt].s3 = psOut[3][k]; slots[cnt].s4 = psOut[4][k]; slots[cnt].s5 = psOut[5][k];
            slots[cnt].s6 = psOut[6][k]; slots[cnt].isi = pIsiOut[k];
            slots[cnt].cost = pCstOut[k]; slots[cnt].hist = pHstOut[k];
            cnt++;
        }
    }
    if (cnt == 0) {
        slots[0].s0 = psOut[0][0]; slots[0].s1 = psOut[1][0]; slots[0].s2 = psOut[2][0];
        slots[0].s3 = psOut[3][0]; slots[0].s4 = psOut[4][0]; slots[0].s5 = psOut[5][0];
        slots[0].s6 = psOut[6][0]; slots[0].isi = pIsiOut[0];
        slots[0].cost = pCstOut[0]; slots[0].hist = pHstOut[0];
        cnt = 1;
    }
    for (int k = cnt; k < 8; k++) {
        slots[k] = slots[0];
    }
    *ioCurCount = cnt;
    *ioPeakAmp = maxPeak;
    *ioRng0 = rng0; *ioRng1 = rng1;
    return 1;
}

#elif defined(__x86_64__)

#include "sdm7_x86_simd.h"

#else /* Other architectures: handled by portable Swift kernel */

int amr_sdm7_active_simd_isa(void) {
    return 0;
}

void amr_sdm7_x86_force_isa_for_testing(int level) {
    (void)level;
}

int amr_sdm7_radix4_m1_neon(
    const double *inputSamples, int sampleCount, int byteCount, double tailNextSample,
    uint8_t *dsdOutputBytes, int L, int isiOn, double ditherAmp, const AMRSDM7CoeffsC *c,
    AMRSDM7SlotC *slots, double *ioPeakAmp, uint64_t *ioRng0, uint64_t *ioRng1
) {
    (void)inputSamples; (void)sampleCount; (void)byteCount; (void)tailNextSample;
    (void)dsdOutputBytes; (void)L; (void)isiOn; (void)ditherAmp; (void)c;
    (void)slots; (void)ioPeakAmp; (void)ioRng0; (void)ioRng1;
    return 0;
}

int amr_sdm7_radix4_m2_neon(
    const double *inputSamples, int sampleCount, int byteCount, double tailNextSample,
    uint8_t *dsdOutputBytes, int L, int isiOn, double ditherAmp, const AMRSDM7CoeffsC *c,
    AMRSDM7SlotC *slots, int *ioCurCount, double *ioPeakAmp, uint64_t *ioRng0, uint64_t *ioRng1
) {
    (void)inputSamples; (void)sampleCount; (void)byteCount; (void)tailNextSample;
    (void)dsdOutputBytes; (void)L; (void)isiOn; (void)ditherAmp; (void)c;
    (void)slots; (void)ioCurCount; (void)ioPeakAmp; (void)ioRng0; (void)ioRng1;
    return 0;
}

int amr_sdm7_radix4_m4_neon(
    const double *inputSamples, int sampleCount, int byteCount, double tailNextSample,
    uint8_t *dsdOutputBytes, int L, int isiOn, double ditherAmp, const AMRSDM7CoeffsC *c,
    AMRSDM7SlotC *slots, int *ioCurCount, double *ioPeakAmp, uint64_t *ioRng0, uint64_t *ioRng1
) {
    (void)inputSamples; (void)sampleCount; (void)byteCount; (void)tailNextSample;
    (void)dsdOutputBytes; (void)L; (void)isiOn; (void)ditherAmp; (void)c;
    (void)slots; (void)ioCurCount; (void)ioPeakAmp; (void)ioRng0; (void)ioRng1;
    return 0;
}

int amr_sdm7_radix4_m8_neon(
    const double *inputSamples, int sampleCount, int byteCount, double tailNextSample,
    uint8_t *dsdOutputBytes, int L, int isiOn, double ditherAmp, const AMRSDM7CoeffsC *c,
    AMRSDM7SlotC *slots, int *ioCurCount, double *ioPeakAmp, uint64_t *ioRng0, uint64_t *ioRng1
) {
    (void)inputSamples; (void)sampleCount; (void)byteCount; (void)tailNextSample;
    (void)dsdOutputBytes; (void)L; (void)isiOn; (void)ditherAmp; (void)c;
    (void)slots; (void)ioCurCount; (void)ioPeakAmp; (void)ioRng0; (void)ioRng1;
    return 0;
}

#endif /* __aarch64__ / __x86_64__ */

// ============================================================================
// 5. HQ NOS PCM Hardware-SIMD Kernels (ARM64 NEON + x86_64 SSE4.2 + Portable):
//    - 5-Tap Exact Inverse Zero-Order Hold (`ZOH sinc^-1`) Pre-Emphasis
//    - 15th/9th-Order Gerzon-Craven Multi-Bit R2R Psychoacoustic Noise Shaper
//    - Uniformly Partitioned Polyphase FFT Overlap-Save (`UPOLS`) Accumulator
// ============================================================================

static inline uint64_t amr_nos_rotl64(const uint64_t x, int k) {
    return (x << k) | (x >> (64 - k));
}

static inline double amr_nos_next_tpdf(uint64_t *s0, uint64_t *s1) {
    const double inv2p53 = 1.0 / 9007199254740992.0; // 2^-53
    uint64_t a0 = *s0, a1 = *s1;
    uint64_t r1 = a0 + a1;
    a1 ^= a0;
    a0 = amr_nos_rotl64(a0, 55) ^ a1 ^ (a1 << 14);
    a1 = amr_nos_rotl64(a1, 36);

    uint64_t r2 = a0 + a1;
    a1 ^= a0;
    a0 = amr_nos_rotl64(a0, 55) ^ a1 ^ (a1 << 14);
    a1 = amr_nos_rotl64(a1, 36);

    *s0 = a0;
    *s1 = a1;
    double u1 = (double)(r1 >> 11) * inv2p53;
    double u2 = (double)(r2 >> 11) * inv2p53;
    return u1 - u2;
}

#if defined(__aarch64__)

void amr_nos_zoh_compensate_stereo_f64(
    double * __restrict left,
    double * __restrict right,
    int frameCount,
    int isMinimumPhase,
    double * __restrict zohHistLR8
) {
    if (frameCount <= 0) return;
    for (int k = 0; k < 8; k++) {
        if (__builtin_expect(!isfinite(zohHistLR8[k]), 0)) zohHistLR8[k] = 0.0;
    }
    float64x2_t z1 = vld1q_f64(&zohHistLR8[0]);
    float64x2_t z2 = vld1q_f64(&zohHistLR8[2]);
    float64x2_t z3 = vld1q_f64(&zohHistLR8[4]);
    float64x2_t z4 = vld1q_f64(&zohHistLR8[6]);

    if (isMinimumPhase) {
        // Exact 5-tap causal minimum-phase spectral equivalent of ZOH sinc^-1 (0.0% pre-ringing)
        const double c0 =  1.1081723271815214;
        const double c1 = -0.1203243687394418;
        const double c2 =  0.0126411783184416;
        const double c3 = -0.0005089645938931;
        const double c4 =  0.0000198278333719;
        for (int i = 0; i < frameCount; i++) {
            double inL = left[i], inR = right[i];
            if (__builtin_expect(!isfinite(inL), 0)) inL = 0.0;
            if (__builtin_expect(!isfinite(inR), 0)) inR = 0.0;
            float64x2_t x = { inL, inR };
            float64x2_t y = vmulq_n_f64(x, c0);
            y = vfmaq_n_f64(y, z1, c1);
            y = vfmaq_n_f64(y, z2, c2);
            y = vfmaq_n_f64(y, z3, c3);
            y = vfmaq_n_f64(y, z4, c4);
            z4 = z3; z3 = z2; z2 = z1; z1 = x;
            left[i]  = vgetq_lane_f64(y, 0);
            right[i] = vgetq_lane_f64(y, 1);
        }
    } else {
        // Exact 5-tap symmetric linear-phase ZOH sinc^-1: [3/640, -29/480, 1067/960, -29/480, 3/640]
        const double cOuter  =  3.0 / 640.0;
        const double cInner  = -29.0 / 480.0;
        const double cCenter =  1067.0 / 960.0;
        for (int i = 0; i < frameCount; i++) {
            double inL = left[i], inR = right[i];
            if (__builtin_expect(!isfinite(inL), 0)) inL = 0.0;
            if (__builtin_expect(!isfinite(inR), 0)) inR = 0.0;
            float64x2_t x = { inL, inR };
            float64x2_t y = vmulq_n_f64(z2, cCenter);
            y = vfmaq_n_f64(y, vaddq_f64(z1, z3), cInner);
            y = vfmaq_n_f64(y, vaddq_f64(x, z4), cOuter);
            z4 = z3; z3 = z2; z2 = z1; z1 = x;
            left[i]  = vgetq_lane_f64(y, 0);
            right[i] = vgetq_lane_f64(y, 1);
        }
    }

    vst1q_f64(&zohHistLR8[0], z1);
    vst1q_f64(&zohHistLR8[2], z2);
    vst1q_f64(&zohHistLR8[4], z3);
    vst1q_f64(&zohHistLR8[6], z4);
}

void amr_nos_quantize_stereo_f64(
    const double * __restrict left,
    const double * __restrict right,
    int frameCount,
    int shaperOrder,
    int targetBits,
    const double * __restrict shaperCoeffs16,
    double * __restrict errStateLR32,
    uint64_t * __restrict rngState4,
    int32_t * __restrict interleavedOut
) {
    if (frameCount <= 0) return;
    int effBits = targetBits;
    if (effBits < 16) effBits = 16;
    if (effBits > 24 && effBits < 32) effBits = 24;
    if (effBits > 32) effBits = 32;

    const double scaleLSB = (effBits == 32) ? 2147483648.0 : (double)(1LL << (effBits - 1));
    const int shiftBits = 32 - effBits;
    const float64x2_t vScale   = vdupq_n_f64(scaleLSB);
    const float64x2_t vMinLSB  = vdupq_n_f64(-scaleLSB);
    const float64x2_t vMaxLSB  = vdupq_n_f64(scaleLSB - 1.0);
    const float64x2_t vMinNorm = vdupq_n_f64(-1.0);
    const float64x2_t vMaxNorm = vdupq_n_f64(0.9999999995343387);
    const float64x2_t vHalf    = vdupq_n_f64(0.5);
    const float64x2_t vErrMin  = vdupq_n_f64(-16.0);
    const float64x2_t vErrMax  = vdupq_n_f64(16.0);
    const int64x2_t   vShift   = vdupq_n_s64((int64_t)shiftBits);

    uint64_t s0L = rngState4[0], s1L = rngState4[1];
    uint64_t s0R = rngState4[2], s1R = rngState4[3];
    for (int k = 0; k < 32; k++) {
        if (__builtin_expect(!isfinite(errStateLR32[k]), 0)) errStateLR32[k] = 0.0;
    }

    if (shaperOrder >= 15) {
        const double b0  = shaperCoeffs16[0],  b1  = shaperCoeffs16[1],  b2  = shaperCoeffs16[2];
        const double b3  = shaperCoeffs16[3],  b4  = shaperCoeffs16[4],  b5  = shaperCoeffs16[5];
        const double b6  = shaperCoeffs16[6],  b7  = shaperCoeffs16[7],  b8  = shaperCoeffs16[8];
        const double b9  = shaperCoeffs16[9],  b10 = shaperCoeffs16[10], b11 = shaperCoeffs16[11];
        const double b12 = shaperCoeffs16[12], b13 = shaperCoeffs16[13], b14 = shaperCoeffs16[14];

        float64x2_t e0  = vld1q_f64(&errStateLR32[0]),  e1  = vld1q_f64(&errStateLR32[2]);
        float64x2_t e2  = vld1q_f64(&errStateLR32[4]),  e3  = vld1q_f64(&errStateLR32[6]);
        float64x2_t e4  = vld1q_f64(&errStateLR32[8]),  e5  = vld1q_f64(&errStateLR32[10]);
        float64x2_t e6  = vld1q_f64(&errStateLR32[12]), e7  = vld1q_f64(&errStateLR32[14]);
        float64x2_t e8  = vld1q_f64(&errStateLR32[16]), e9  = vld1q_f64(&errStateLR32[18]);
        float64x2_t e10 = vld1q_f64(&errStateLR32[20]), e11 = vld1q_f64(&errStateLR32[22]);
        float64x2_t e12 = vld1q_f64(&errStateLR32[24]), e13 = vld1q_f64(&errStateLR32[26]);
        float64x2_t e14 = vld1q_f64(&errStateLR32[28]);

        for (int i = 0; i < frameCount; i++) {
            double inL = left[i], inR = right[i];
            if (__builtin_expect(!isfinite(inL), 0)) inL = 0.0;
            if (__builtin_expect(!isfinite(inR), 0)) inR = 0.0;
            float64x2_t xRaw = { inL, inR };
            float64x2_t xClamp = vminnmq_f64(vmaxnmq_f64(xRaw, vMinNorm), vMaxNorm);
            float64x2_t xLSB = vmulq_f64(xClamp, vScale);

            float64x2_t dVec = {
                amr_nos_next_tpdf(&s0L, &s1L),
                amr_nos_next_tpdf(&s0R, &s1R)
            };

            float64x2_t accA = vfmaq_n_f64(xLSB, e0, b0);
            float64x2_t accB = vmulq_n_f64(e1, b1);
            accA = vfmaq_n_f64(accA, e2, b2);
            accB = vfmaq_n_f64(accB, e3, b3);
            accA = vfmaq_n_f64(accA, e4, b4);
            accB = vfmaq_n_f64(accB, e5, b5);
            accA = vfmaq_n_f64(accA, e6, b6);
            accB = vfmaq_n_f64(accB, e7, b7);
            accA = vfmaq_n_f64(accA, e8, b8);
            accB = vfmaq_n_f64(accB, e9, b9);
            accA = vfmaq_n_f64(accA, e10, b10);
            accB = vfmaq_n_f64(accB, e11, b11);
            accA = vfmaq_n_f64(accA, e12, b12);
            accB = vfmaq_n_f64(accB, e13, b13);
            accA = vfmaq_n_f64(accA, e14, b14);
            float64x2_t u = vaddq_f64(accA, accB);

            float64x2_t q = vrndmq_f64(vaddq_f64(vaddq_f64(u, dVec), vHalf));
            q = vminnmq_f64(vmaxnmq_f64(q, vMinLSB), vMaxLSB);

            float64x2_t eNew = vminnmq_f64(vmaxnmq_f64(vsubq_f64(u, q), vErrMin), vErrMax);
            e14 = e13; e13 = e12; e12 = e11; e11 = e10; e10 = e9;
            e9 = e8; e8 = e7; e7 = e6; e6 = e5; e5 = e4;
            e4 = e3; e3 = e2; e2 = e1; e1 = e0; e0 = eNew;

            int64x2_t qi64 = vshlq_s64(vcvtq_s64_f64(q), vShift);
            vst1_s32(&interleavedOut[i * 2], vmovn_s64(qi64));
        }

        vst1q_f64(&errStateLR32[0], e0);   vst1q_f64(&errStateLR32[2], e1);
        vst1q_f64(&errStateLR32[4], e2);   vst1q_f64(&errStateLR32[6], e3);
        vst1q_f64(&errStateLR32[8], e4);   vst1q_f64(&errStateLR32[10], e5);
        vst1q_f64(&errStateLR32[12], e6);  vst1q_f64(&errStateLR32[14], e7);
        vst1q_f64(&errStateLR32[16], e8);  vst1q_f64(&errStateLR32[18], e9);
        vst1q_f64(&errStateLR32[20], e10); vst1q_f64(&errStateLR32[22], e11);
        vst1q_f64(&errStateLR32[24], e12); vst1q_f64(&errStateLR32[26], e13);
        vst1q_f64(&errStateLR32[28], e14);
    } else if (shaperOrder >= 9) {
        const double b0 = shaperCoeffs16[0], b1 = shaperCoeffs16[1], b2 = shaperCoeffs16[2];
        const double b3 = shaperCoeffs16[3], b4 = shaperCoeffs16[4], b5 = shaperCoeffs16[5];
        const double b6 = shaperCoeffs16[6], b7 = shaperCoeffs16[7], b8 = shaperCoeffs16[8];

        float64x2_t e0 = vld1q_f64(&errStateLR32[0]),  e1 = vld1q_f64(&errStateLR32[2]);
        float64x2_t e2 = vld1q_f64(&errStateLR32[4]),  e3 = vld1q_f64(&errStateLR32[6]);
        float64x2_t e4 = vld1q_f64(&errStateLR32[8]),  e5 = vld1q_f64(&errStateLR32[10]);
        float64x2_t e6 = vld1q_f64(&errStateLR32[12]), e7 = vld1q_f64(&errStateLR32[14]);
        float64x2_t e8 = vld1q_f64(&errStateLR32[16]);

        for (int i = 0; i < frameCount; i++) {
            double inL = left[i], inR = right[i];
            if (__builtin_expect(!isfinite(inL), 0)) inL = 0.0;
            if (__builtin_expect(!isfinite(inR), 0)) inR = 0.0;
            float64x2_t xRaw = { inL, inR };
            float64x2_t xClamp = vminnmq_f64(vmaxnmq_f64(xRaw, vMinNorm), vMaxNorm);
            float64x2_t xLSB = vmulq_f64(xClamp, vScale);

            float64x2_t dVec = {
                amr_nos_next_tpdf(&s0L, &s1L),
                amr_nos_next_tpdf(&s0R, &s1R)
            };

            float64x2_t accA = vfmaq_n_f64(xLSB, e0, b0);
            float64x2_t accB = vmulq_n_f64(e1, b1);
            accA = vfmaq_n_f64(accA, e2, b2);
            accB = vfmaq_n_f64(accB, e3, b3);
            accA = vfmaq_n_f64(accA, e4, b4);
            accB = vfmaq_n_f64(accB, e5, b5);
            accA = vfmaq_n_f64(accA, e6, b6);
            accB = vfmaq_n_f64(accB, e7, b7);
            accA = vfmaq_n_f64(accA, e8, b8);
            float64x2_t u = vaddq_f64(accA, accB);

            float64x2_t q = vrndmq_f64(vaddq_f64(vaddq_f64(u, dVec), vHalf));
            q = vminnmq_f64(vmaxnmq_f64(q, vMinLSB), vMaxLSB);

            float64x2_t eNew = vminnmq_f64(vmaxnmq_f64(vsubq_f64(u, q), vErrMin), vErrMax);
            e8 = e7; e7 = e6; e6 = e5; e5 = e4;
            e4 = e3; e3 = e2; e2 = e1; e1 = e0; e0 = eNew;

            int64x2_t qi64 = vshlq_s64(vcvtq_s64_f64(q), vShift);
            vst1_s32(&interleavedOut[i * 2], vmovn_s64(qi64));
        }

        vst1q_f64(&errStateLR32[0], e0);  vst1q_f64(&errStateLR32[2], e1);
        vst1q_f64(&errStateLR32[4], e2);  vst1q_f64(&errStateLR32[6], e3);
        vst1q_f64(&errStateLR32[8], e4);  vst1q_f64(&errStateLR32[10], e5);
        vst1q_f64(&errStateLR32[12], e6); vst1q_f64(&errStateLR32[14], e7);
        vst1q_f64(&errStateLR32[16], e8);
    } else {
        for (int i = 0; i < frameCount; i++) {
            double inL = left[i], inR = right[i];
            if (__builtin_expect(!isfinite(inL), 0)) inL = 0.0;
            if (__builtin_expect(!isfinite(inR), 0)) inR = 0.0;
            float64x2_t xRaw = { inL, inR };
            float64x2_t xClamp = vminnmq_f64(vmaxnmq_f64(xRaw, vMinNorm), vMaxNorm);
            float64x2_t xLSB = vmulq_f64(xClamp, vScale);

            float64x2_t dVec = {
                amr_nos_next_tpdf(&s0L, &s1L),
                amr_nos_next_tpdf(&s0R, &s1R)
            };

            float64x2_t q = vrndmq_f64(vaddq_f64(vaddq_f64(xLSB, dVec), vHalf));
            q = vminnmq_f64(vmaxnmq_f64(q, vMinLSB), vMaxLSB);

            int64x2_t qi64 = vshlq_s64(vcvtq_s64_f64(q), vShift);
            vst1_s32(&interleavedOut[i * 2], vmovn_s64(qi64));
        }
    }

    rngState4[0] = s0L; rngState4[1] = s1L;
    rngState4[2] = s0R; rngState4[3] = s1R;
}

#elif defined(__x86_64__)

__attribute__((target("sse4.2")))
void amr_nos_zoh_compensate_stereo_f64(
    double * __restrict left,
    double * __restrict right,
    int frameCount,
    int isMinimumPhase,
    double * __restrict zohHistLR8
) {
    if (frameCount <= 0) return;
    for (int k = 0; k < 8; k++) {
        if (__builtin_expect(!isfinite(zohHistLR8[k]), 0)) zohHistLR8[k] = 0.0;
    }
    __m128d z1 = _mm_loadu_pd(&zohHistLR8[0]);
    __m128d z2 = _mm_loadu_pd(&zohHistLR8[2]);
    __m128d z3 = _mm_loadu_pd(&zohHistLR8[4]);
    __m128d z4 = _mm_loadu_pd(&zohHistLR8[6]);

    if (isMinimumPhase) {
        const __m128d c0 = _mm_set1_pd( 1.1081723271815214);
        const __m128d c1 = _mm_set1_pd(-0.1203243687394418);
        const __m128d c2 = _mm_set1_pd( 0.0126411783184416);
        const __m128d c3 = _mm_set1_pd(-0.0005089645938931);
        const __m128d c4 = _mm_set1_pd( 0.0000198278333719);
        for (int i = 0; i < frameCount; i++) {
            double inL = left[i], inR = right[i];
            if (__builtin_expect(!isfinite(inL), 0)) inL = 0.0;
            if (__builtin_expect(!isfinite(inR), 0)) inR = 0.0;
            __m128d x = _mm_set_pd(inR, inL);
            __m128d y = _mm_mul_pd(x, c0);
            y = _mm_add_pd(y, _mm_mul_pd(z1, c1));
            y = _mm_add_pd(y, _mm_mul_pd(z2, c2));
            y = _mm_add_pd(y, _mm_mul_pd(z3, c3));
            y = _mm_add_pd(y, _mm_mul_pd(z4, c4));
            z4 = z3; z3 = z2; z2 = z1; z1 = x;
            double pair[2];
            _mm_storeu_pd(pair, y);
            left[i]  = pair[0];
            right[i] = pair[1];
        }
    } else {
        const __m128d cOuter  = _mm_set1_pd( 3.0 / 640.0);
        const __m128d cInner  = _mm_set1_pd(-29.0 / 480.0);
        const __m128d cCenter = _mm_set1_pd( 1067.0 / 960.0);
        for (int i = 0; i < frameCount; i++) {
            double inL = left[i], inR = right[i];
            if (__builtin_expect(!isfinite(inL), 0)) inL = 0.0;
            if (__builtin_expect(!isfinite(inR), 0)) inR = 0.0;
            __m128d x = _mm_set_pd(inR, inL);
            __m128d y = _mm_mul_pd(z2, cCenter);
            y = _mm_add_pd(y, _mm_mul_pd(_mm_add_pd(z1, z3), cInner));
            y = _mm_add_pd(y, _mm_mul_pd(_mm_add_pd(x, z4), cOuter));
            z4 = z3; z3 = z2; z2 = z1; z1 = x;
            double pair[2];
            _mm_storeu_pd(pair, y);
            left[i]  = pair[0];
            right[i] = pair[1];
        }
    }

    _mm_storeu_pd(&zohHistLR8[0], z1);
    _mm_storeu_pd(&zohHistLR8[2], z2);
    _mm_storeu_pd(&zohHistLR8[4], z3);
    _mm_storeu_pd(&zohHistLR8[6], z4);
}

__attribute__((target("sse4.2")))
void amr_nos_quantize_stereo_f64(
    const double * __restrict left,
    const double * __restrict right,
    int frameCount,
    int shaperOrder,
    int targetBits,
    const double * __restrict shaperCoeffs16,
    double * __restrict errStateLR32,
    uint64_t * __restrict rngState4,
    int32_t * __restrict interleavedOut
) {
    if (frameCount <= 0) return;
    int effBits = targetBits;
    if (effBits < 16) effBits = 16;
    if (effBits > 24 && effBits < 32) effBits = 24;
    if (effBits > 32) effBits = 32;

    const double scaleLSB = (effBits == 32) ? 2147483648.0 : (double)(1LL << (effBits - 1));
    const int shiftBits = 32 - effBits;
    const __m128d vScale   = _mm_set1_pd(scaleLSB);
    const __m128d vMinLSB  = _mm_set1_pd(-scaleLSB);
    const __m128d vMaxLSB  = _mm_set1_pd(scaleLSB - 1.0);
    const __m128d vMinNorm = _mm_set1_pd(-1.0);
    const __m128d vMaxNorm = _mm_set1_pd(0.9999999995343387);
    const __m128d vHalf    = _mm_set1_pd(0.5);
    const __m128d vErrMin  = _mm_set1_pd(-16.0);
    const __m128d vErrMax  = _mm_set1_pd(16.0);

    uint64_t s0L = rngState4[0], s1L = rngState4[1];
    uint64_t s0R = rngState4[2], s1R = rngState4[3];
    for (int k = 0; k < 32; k++) {
        if (__builtin_expect(!isfinite(errStateLR32[k]), 0)) errStateLR32[k] = 0.0;
    }

    if (shaperOrder >= 15) {
        const __m128d b0  = _mm_set1_pd(shaperCoeffs16[0]),  b1  = _mm_set1_pd(shaperCoeffs16[1]);
        const __m128d b2  = _mm_set1_pd(shaperCoeffs16[2]),  b3  = _mm_set1_pd(shaperCoeffs16[3]);
        const __m128d b4  = _mm_set1_pd(shaperCoeffs16[4]),  b5  = _mm_set1_pd(shaperCoeffs16[5]);
        const __m128d b6  = _mm_set1_pd(shaperCoeffs16[6]),  b7  = _mm_set1_pd(shaperCoeffs16[7]);
        const __m128d b8  = _mm_set1_pd(shaperCoeffs16[8]),  b9  = _mm_set1_pd(shaperCoeffs16[9]);
        const __m128d b10 = _mm_set1_pd(shaperCoeffs16[10]), b11 = _mm_set1_pd(shaperCoeffs16[11]);
        const __m128d b12 = _mm_set1_pd(shaperCoeffs16[12]), b13 = _mm_set1_pd(shaperCoeffs16[13]);
        const __m128d b14 = _mm_set1_pd(shaperCoeffs16[14]);

        __m128d e0  = _mm_loadu_pd(&errStateLR32[0]),  e1  = _mm_loadu_pd(&errStateLR32[2]);
        __m128d e2  = _mm_loadu_pd(&errStateLR32[4]),  e3  = _mm_loadu_pd(&errStateLR32[6]);
        __m128d e4  = _mm_loadu_pd(&errStateLR32[8]),  e5  = _mm_loadu_pd(&errStateLR32[10]);
        __m128d e6  = _mm_loadu_pd(&errStateLR32[12]), e7  = _mm_loadu_pd(&errStateLR32[14]);
        __m128d e8  = _mm_loadu_pd(&errStateLR32[16]), e9  = _mm_loadu_pd(&errStateLR32[18]);
        __m128d e10 = _mm_loadu_pd(&errStateLR32[20]), e11 = _mm_loadu_pd(&errStateLR32[22]);
        __m128d e12 = _mm_loadu_pd(&errStateLR32[24]), e13 = _mm_loadu_pd(&errStateLR32[26]);
        __m128d e14 = _mm_loadu_pd(&errStateLR32[28]);

        for (int i = 0; i < frameCount; i++) {
            double inL = left[i], inR = right[i];
            if (__builtin_expect(!isfinite(inL), 0)) inL = 0.0;
            if (__builtin_expect(!isfinite(inR), 0)) inR = 0.0;
            __m128d xRaw = _mm_set_pd(inR, inL);
            __m128d xClamp = _mm_min_pd(_mm_max_pd(xRaw, vMinNorm), vMaxNorm);
            __m128d xLSB = _mm_mul_pd(xClamp, vScale);

            double dL = amr_nos_next_tpdf(&s0L, &s1L);
            double dR = amr_nos_next_tpdf(&s0R, &s1R);
            __m128d dVec = _mm_set_pd(dR, dL);

            __m128d accA = _mm_add_pd(xLSB, _mm_mul_pd(e0, b0));
            __m128d accB = _mm_mul_pd(e1, b1);
            accA = _mm_add_pd(accA, _mm_mul_pd(e2, b2));
            accB = _mm_add_pd(accB, _mm_mul_pd(e3, b3));
            accA = _mm_add_pd(accA, _mm_mul_pd(e4, b4));
            accB = _mm_add_pd(accB, _mm_mul_pd(e5, b5));
            accA = _mm_add_pd(accA, _mm_mul_pd(e6, b6));
            accB = _mm_add_pd(accB, _mm_mul_pd(e7, b7));
            accA = _mm_add_pd(accA, _mm_mul_pd(e8, b8));
            accB = _mm_add_pd(accB, _mm_mul_pd(e9, b9));
            accA = _mm_add_pd(accA, _mm_mul_pd(e10, b10));
            accB = _mm_add_pd(accB, _mm_mul_pd(e11, b11));
            accA = _mm_add_pd(accA, _mm_mul_pd(e12, b12));
            accB = _mm_add_pd(accB, _mm_mul_pd(e13, b13));
            accA = _mm_add_pd(accA, _mm_mul_pd(e14, b14));
            __m128d u = _mm_add_pd(accA, accB);

            __m128d q = _mm_floor_pd(_mm_add_pd(_mm_add_pd(u, dVec), vHalf));
            q = _mm_min_pd(_mm_max_pd(q, vMinLSB), vMaxLSB);

            __m128d eNew = _mm_min_pd(_mm_max_pd(_mm_sub_pd(u, q), vErrMin), vErrMax);
            e14 = e13; e13 = e12; e12 = e11; e11 = e10; e10 = e9;
            e9 = e8; e8 = e7; e7 = e6; e6 = e5; e5 = e4;
            e4 = e3; e3 = e2; e2 = e1; e1 = e0; e0 = eNew;

            double qPair[2];
            _mm_storeu_pd(qPair, q);
            uint32_t wL = ((uint32_t)(int32_t)(int64_t)qPair[0]) << shiftBits;
            uint32_t wR = ((uint32_t)(int32_t)(int64_t)qPair[1]) << shiftBits;
            interleavedOut[i * 2]     = (int32_t)wL;
            interleavedOut[i * 2 + 1] = (int32_t)wR;
        }

        _mm_storeu_pd(&errStateLR32[0], e0);   _mm_storeu_pd(&errStateLR32[2], e1);
        _mm_storeu_pd(&errStateLR32[4], e2);   _mm_storeu_pd(&errStateLR32[6], e3);
        _mm_storeu_pd(&errStateLR32[8], e4);   _mm_storeu_pd(&errStateLR32[10], e5);
        _mm_storeu_pd(&errStateLR32[12], e6);  _mm_storeu_pd(&errStateLR32[14], e7);
        _mm_storeu_pd(&errStateLR32[16], e8);  _mm_storeu_pd(&errStateLR32[18], e9);
        _mm_storeu_pd(&errStateLR32[20], e10); _mm_storeu_pd(&errStateLR32[22], e11);
        _mm_storeu_pd(&errStateLR32[24], e12); _mm_storeu_pd(&errStateLR32[26], e13);
        _mm_storeu_pd(&errStateLR32[28], e14);
    } else if (shaperOrder >= 9) {
        const __m128d b0 = _mm_set1_pd(shaperCoeffs16[0]), b1 = _mm_set1_pd(shaperCoeffs16[1]);
        const __m128d b2 = _mm_set1_pd(shaperCoeffs16[2]), b3 = _mm_set1_pd(shaperCoeffs16[3]);
        const __m128d b4 = _mm_set1_pd(shaperCoeffs16[4]), b5 = _mm_set1_pd(shaperCoeffs16[5]);
        const __m128d b6 = _mm_set1_pd(shaperCoeffs16[6]), b7 = _mm_set1_pd(shaperCoeffs16[7]);
        const __m128d b8 = _mm_set1_pd(shaperCoeffs16[8]);

        __m128d e0 = _mm_loadu_pd(&errStateLR32[0]),  e1 = _mm_loadu_pd(&errStateLR32[2]);
        __m128d e2 = _mm_loadu_pd(&errStateLR32[4]),  e3 = _mm_loadu_pd(&errStateLR32[6]);
        __m128d e4 = _mm_loadu_pd(&errStateLR32[8]),  e5 = _mm_loadu_pd(&errStateLR32[10]);
        __m128d e6 = _mm_loadu_pd(&errStateLR32[12]), e7 = _mm_loadu_pd(&errStateLR32[14]);
        __m128d e8 = _mm_loadu_pd(&errStateLR32[16]);

        for (int i = 0; i < frameCount; i++) {
            double inL = left[i], inR = right[i];
            if (__builtin_expect(!isfinite(inL), 0)) inL = 0.0;
            if (__builtin_expect(!isfinite(inR), 0)) inR = 0.0;
            __m128d xRaw = _mm_set_pd(inR, inL);
            __m128d xClamp = _mm_min_pd(_mm_max_pd(xRaw, vMinNorm), vMaxNorm);
            __m128d xLSB = _mm_mul_pd(xClamp, vScale);

            double dL = amr_nos_next_tpdf(&s0L, &s1L);
            double dR = amr_nos_next_tpdf(&s0R, &s1R);
            __m128d dVec = _mm_set_pd(dR, dL);

            __m128d accA = _mm_add_pd(xLSB, _mm_mul_pd(e0, b0));
            __m128d accB = _mm_mul_pd(e1, b1);
            accA = _mm_add_pd(accA, _mm_mul_pd(e2, b2));
            accB = _mm_add_pd(accB, _mm_mul_pd(e3, b3));
            accA = _mm_add_pd(accA, _mm_mul_pd(e4, b4));
            accB = _mm_add_pd(accB, _mm_mul_pd(e5, b5));
            accA = _mm_add_pd(accA, _mm_mul_pd(e6, b6));
            accB = _mm_add_pd(accB, _mm_mul_pd(e7, b7));
            accA = _mm_add_pd(accA, _mm_mul_pd(e8, b8));
            __m128d u = _mm_add_pd(accA, accB);

            __m128d q = _mm_floor_pd(_mm_add_pd(_mm_add_pd(u, dVec), vHalf));
            q = _mm_min_pd(_mm_max_pd(q, vMinLSB), vMaxLSB);

            __m128d eNew = _mm_min_pd(_mm_max_pd(_mm_sub_pd(u, q), vErrMin), vErrMax);
            e8 = e7; e7 = e6; e6 = e5; e5 = e4;
            e4 = e3; e3 = e2; e2 = e1; e1 = e0; e0 = eNew;

            double qPair[2];
            _mm_storeu_pd(qPair, q);
            uint32_t wL = ((uint32_t)(int32_t)(int64_t)qPair[0]) << shiftBits;
            uint32_t wR = ((uint32_t)(int32_t)(int64_t)qPair[1]) << shiftBits;
            interleavedOut[i * 2]     = (int32_t)wL;
            interleavedOut[i * 2 + 1] = (int32_t)wR;
        }

        _mm_storeu_pd(&errStateLR32[0], e0);  _mm_storeu_pd(&errStateLR32[2], e1);
        _mm_storeu_pd(&errStateLR32[4], e2);  _mm_storeu_pd(&errStateLR32[6], e3);
        _mm_storeu_pd(&errStateLR32[8], e4);  _mm_storeu_pd(&errStateLR32[10], e5);
        _mm_storeu_pd(&errStateLR32[12], e6); _mm_storeu_pd(&errStateLR32[14], e7);
        _mm_storeu_pd(&errStateLR32[16], e8);
    } else {
        for (int i = 0; i < frameCount; i++) {
            double inL = left[i], inR = right[i];
            if (__builtin_expect(!isfinite(inL), 0)) inL = 0.0;
            if (__builtin_expect(!isfinite(inR), 0)) inR = 0.0;
            __m128d xRaw = _mm_set_pd(inR, inL);
            __m128d xClamp = _mm_min_pd(_mm_max_pd(xRaw, vMinNorm), vMaxNorm);
            __m128d xLSB = _mm_mul_pd(xClamp, vScale);

            double dL = amr_nos_next_tpdf(&s0L, &s1L);
            double dR = amr_nos_next_tpdf(&s0R, &s1R);
            __m128d dVec = _mm_set_pd(dR, dL);

            __m128d q = _mm_floor_pd(_mm_add_pd(_mm_add_pd(xLSB, dVec), vHalf));
            q = _mm_min_pd(_mm_max_pd(q, vMinLSB), vMaxLSB);

            double qPair[2];
            _mm_storeu_pd(qPair, q);
            uint32_t wL = ((uint32_t)(int32_t)(int64_t)qPair[0]) << shiftBits;
            uint32_t wR = ((uint32_t)(int32_t)(int64_t)qPair[1]) << shiftBits;
            interleavedOut[i * 2]     = (int32_t)wL;
            interleavedOut[i * 2 + 1] = (int32_t)wR;
        }
    }

    rngState4[0] = s0L; rngState4[1] = s1L;
    rngState4[2] = s0R; rngState4[3] = s1R;
}

#else

void amr_nos_zoh_compensate_stereo_f64(
    double *left, double *right, int frameCount, int isMinimumPhase, double *zohHistLR8
) {
    if (frameCount <= 0) return;
    for (int k = 0; k < 8; k++) {
        if (!isfinite(zohHistLR8[k])) zohHistLR8[k] = 0.0;
    }
    for (int i = 0; i < frameCount; i++) {
        double xL = left[i], xR = right[i];
        if (!isfinite(xL)) xL = 0.0;
        if (!isfinite(xR)) xR = 0.0;
        double yL, yR;
        if (isMinimumPhase) {
            yL = 1.1081723271815214 * xL - 0.1203243687394418 * zohHistLR8[0]
               + 0.0126411783184416 * zohHistLR8[2] - 0.0005089645938931 * zohHistLR8[4]
               + 0.0000198278333719 * zohHistLR8[6];
            yR = 1.1081723271815214 * xR - 0.1203243687394418 * zohHistLR8[1]
               + 0.0126411783184416 * zohHistLR8[3] - 0.0005089645938931 * zohHistLR8[5]
               + 0.0000198278333719 * zohHistLR8[7];
        } else {
            yL = (1067.0 / 960.0) * zohHistLR8[2] - (29.0 / 480.0) * (zohHistLR8[0] + zohHistLR8[4])
               + (3.0 / 640.0) * (xL + zohHistLR8[6]);
            yR = (1067.0 / 960.0) * zohHistLR8[3] - (29.0 / 480.0) * (zohHistLR8[1] + zohHistLR8[5])
               + (3.0 / 640.0) * (xR + zohHistLR8[7]);
        }
        zohHistLR8[6] = zohHistLR8[4]; zohHistLR8[7] = zohHistLR8[5];
        zohHistLR8[4] = zohHistLR8[2]; zohHistLR8[5] = zohHistLR8[3];
        zohHistLR8[2] = zohHistLR8[0]; zohHistLR8[3] = zohHistLR8[1];
        zohHistLR8[0] = xL;            zohHistLR8[1] = xR;
        left[i] = yL; right[i] = yR;
    }
}

void amr_nos_quantize_stereo_f64(
    const double *left, const double *right, int frameCount, int shaperOrder, int targetBits,
    const double *shaperCoeffs16, double *errStateLR32, uint64_t *rngState4, int32_t *interleavedOut
) {
    if (frameCount <= 0) return;
    int effBits = targetBits < 16 ? 16 : (targetBits > 24 && targetBits < 32 ? 24 : (targetBits > 32 ? 32 : targetBits));
    const double scaleLSB = (effBits == 32) ? 2147483648.0 : (double)(1LL << (effBits - 1));
    const int shiftBits = 32 - effBits;
    const int ord = shaperOrder > 15 ? 15 : (shaperOrder < 0 ? 0 : shaperOrder);
    for (int i = 0; i < frameCount; i++) {
        for (int ch = 0; ch < 2; ch++) {
            double x = ch == 0 ? left[i] : right[i];
            if (!isfinite(x)) x = 0.0;
            if (x < -1.0) x = -1.0;
            if (x > 0.9999999995343387) x = 0.9999999995343387;
            double u = x * scaleLSB;
            for (int k = 0; k < ord; k++) u += shaperCoeffs16[k] * errStateLR32[2 * k + ch];
            double d = amr_nos_next_tpdf(&rngState4[2 * ch], &rngState4[2 * ch + 1]);
            double q = floor(u + d + 0.5);
            if (q < -scaleLSB) q = -scaleLSB;
            if (q > scaleLSB - 1.0) q = scaleLSB - 1.0;
            if (ord > 0) {
                double e = u - q;
                if (e < -16.0) e = -16.0;
                if (e > 16.0) e = 16.0;
                for (int k = ord - 1; k > 0; k--) errStateLR32[2 * k + ch] = errStateLR32[2 * (k - 1) + ch];
                errStateLR32[ch] = e;
            }
            uint32_t w = ((uint32_t)(int32_t)(int64_t)q) << shiftBits;
            interleavedOut[2 * i + ch] = (int32_t)w;
        }
    }
}

#endif

static inline int amr_nos_tp_half_lookahead_for_rate(int sampleRateHz) {
    if (sampleRateHz >= 600000) return 256; // L = 512 (~0.67..0.73 ms @ 705.6/768 kHz)
    if (sampleRateHz >= 300000) return 128; // L = 256 (~0.67..0.73 ms @ 352.8/384 kHz)
    if (sampleRateHz >= 150000) return 64;  // L = 128 (~0.67..0.73 ms @ 176.4/192 kHz)
    return 32;                              // L = 64  (~0.67..1.45 ms @ 44.1..96 kHz)
}

void amr_nos_tp_limiter_reset(AMRNOSTruePeakLimiterStateC *state) {
    if (!state) return;
    const int safeRate = (state->sampleRateHz >= 44100) ? state->sampleRateHz : 705600;
    const int H = amr_nos_tp_half_lookahead_for_rate(safeRate);
    const int L = H * 2;
    const double safeCeil = (state->ceiling > 0.5 && state->ceiling < 1.0)
        ? state->ceiling
        : 0.9988493699365051; // -0.01 dBFS

    state->sampleRateHz = safeRate;
    state->halfLookahead = H;
    state->lookaheadFrames = L;
    state->ceiling = safeCeil;
    state->releaseCoeff = exp(-1.0 / (0.012 * (double)safeRate));

    state->hL0 = 0.0; state->hL1 = 0.0; state->hL2 = 0.0;
    state->hR0 = 0.0; state->hR1 = 0.0; state->hR2 = 0.0;
    state->holdPeak1 = 0.0; state->holdPeak2 = 0.0; state->holdPeak3 = 0.0;

    state->delayWriteIdx = 0;
    memset(state->delayL, 0, sizeof(state->delayL));
    memset(state->delayR, 0, sizeof(state->delayR));

    state->stepCounter = 0;
    state->dequeHead = 0;
    state->dequeCount = 0;

    state->releaseEnv = 1.0;
    state->unityRunCount = L + 4;
    state->boxIdx = 0;
    state->box1Sum = (double)H;
    state->box2Sum = (double)H;
    for (int k = 0; k < AMR_NOS_TP_BOX_CAP; k++) {
        state->box1Buf[k] = 1.0;
        state->box2Buf[k] = 1.0;
    }
}

void amr_nos_tp_limiter_init(AMRNOSTruePeakLimiterStateC *state, int sampleRateHz, double ceiling) {
    if (!state) return;
    state->sampleRateHz = (sampleRateHz >= 44100) ? sampleRateHz : 705600;
    state->ceiling = (ceiling > 0.5 && ceiling < 1.0) ? ceiling : 0.9988493699365051;
    amr_nos_tp_limiter_reset(state);
}

int amr_nos_true_peak_limit_stereo_f64_ex(
    double *left,
    double *right,
    int frameCount,
    int enabled,
    AMRNOSTruePeakLimiterStateC *state
) {
    if (frameCount <= 0 || !left || !right || !state) return 0;

    const int H = state->halfLookahead;
    const int L = state->lookaheadFrames;
    if (H <= 0 || L <= 0 || H > AMR_NOS_TP_BOX_CAP || L >= AMR_NOS_TP_RING_CAP) {
        amr_nos_tp_limiter_reset(state);
    }

    const int effH = state->halfLookahead;
    const int effL = state->lookaheadFrames;
    const double invH = 1.0 / (double)effH;
    const double ceilVal = state->ceiling;
    const double relCoeff = state->releaseCoeff;
    const double oneMinusRel = 1.0 - relCoeff;
    const int ringMask = AMR_NOS_TP_RING_CAP - 1;
    const int isActive = (enabled != 0) ? 1 : 0;

    double l0 = state->hL0, l1 = state->hL1, l2 = state->hL2;
    double r0 = state->hR0, r1 = state->hR1, r2 = state->hR2;
    double hold1 = state->holdPeak1, hold2 = state->holdPeak2, hold3 = state->holdPeak3;

    int writeIdx = state->delayWriteIdx;
    int64_t step = state->stepCounter;
    int dqHead = state->dequeHead;
    int dqCount = state->dequeCount;

    double relEnv = state->releaseEnv;
    int unityRun = state->unityRunCount;
    int bIdx = state->boxIdx;
    double b1Sum = state->box1Sum;
    double b2Sum = state->box2Sum;

    double * const delayL = state->delayL;
    double * const delayR = state->delayR;
    int64_t * const dqStep = state->dequeStep;
    double * const dqGain = state->dequeGain;
    double * const b1Buf = state->box1Buf;
    double * const b2Buf = state->box2Buf;

    int clippedInBlock = 0;

    for (int i = 0; i < frameCount; i++) {
        double rawL = left[i];
        double rawR = right[i];
        if (__builtin_expect(!isfinite(rawL), 0)) rawL = 0.0;
        else if (__builtin_expect(rawL > 64.0, 0)) rawL = 64.0;
        else if (__builtin_expect(rawL < -64.0, 0)) rawL = -64.0;
        if (__builtin_expect(!isfinite(rawR), 0)) rawR = 0.0;
        else if (__builtin_expect(rawR > 64.0, 0)) rawR = 64.0;
        else if (__builtin_expect(rawR < -64.0, 0)) rawR = -64.0;
        const double l3 = rawL;
        const double r3 = rawR;

        double effPeak = 0.0;
        if (isActive) {
            // 4-point Catmull-Rom 4x True Peak on [l1, l2] & [r1, r2] (16x..64x effective precision post-Sinc)
            const double cL1 = fabs((-9.0 * l0 + 111.0 * l1 + 29.0 * l2 - 3.0 * l3) * (1.0 / 128.0));
            const double cL2 = fabs((-l0 + 9.0 * l1 + 9.0 * l2 - l3) * (1.0 / 16.0));
            const double cL3 = fabs((-3.0 * l0 + 29.0 * l1 + 111.0 * l2 - 9.0 * l3) * (1.0 / 128.0));
            const double dL  = fmax(fmax(fabs(l0), fabs(l1)), fmax(fabs(l2), fabs(l3)));
            const double tpL = fmax(dL, fmax(cL1, fmax(cL2, cL3)));

            const double cR1 = fabs((-9.0 * r0 + 111.0 * r1 + 29.0 * r2 - 3.0 * r3) * (1.0 / 128.0));
            const double cR2 = fabs((-r0 + 9.0 * r1 + 9.0 * r2 - r3) * (1.0 / 16.0));
            const double cR3 = fabs((-3.0 * r0 + 29.0 * r1 + 111.0 * r2 - 9.0 * r3) * (1.0 / 128.0));
            const double dR  = fmax(fmax(fabs(r0), fabs(r1)), fmax(fabs(r2), fabs(r3)));
            const double tpR = fmax(dR, fmax(cR1, fmax(cR2, cR3)));

            const double intervalPeak = fmax(tpL, tpR);
            if (intervalPeak > ceilVal) {
                clippedInBlock = 1;
            }

            // Constrain all 4 cubic-spline support points (l0, l1, l2, l3) as they enter the L-sample delay ring
            effPeak = fmax(fmax(intervalPeak, hold1), fmax(hold2, hold3));
            hold3 = hold2;
            hold2 = hold1;
            hold1 = intervalPeak;
        } else {
            hold3 = hold2;
            hold2 = hold1;
            hold1 = 0.0;
        }

        // Read delayed sample exiting L steps after entering, then push (l0, r0) into delay ring
        const int readIdx = (writeIdx - effL) & ringMask;
        const double outL = delayL[readIdx];
        const double outR = delayR[readIdx];
        delayL[writeIdx] = l0;
        delayR[writeIdx] = r0;
        writeIdx = (writeIdx + 1) & ringMask;

        l0 = l1; l1 = l2; l2 = l3;
        r0 = r1; r1 = r2; r2 = r3;

        // Expire sliding-window minimum entries older than (step - effL)
        const int64_t minValidStep = step - (int64_t)effL;
        while (dqCount > 0 && dqStep[dqHead] < minValidStep) {
            dqHead = (dqHead + 1) & ringMask;
            dqCount--;
        }

        if (isActive && effPeak > ceilVal) {
            const double reqGain = ceilVal / effPeak;
            while (dqCount > 0) {
                const int backIdx = (dqHead + dqCount - 1) & ringMask;
                if (dqGain[backIdx] >= reqGain) {
                    dqCount--;
                } else {
                    break;
                }
            }
            const int pushIdx = (dqHead + dqCount) & ringMask;
            dqStep[pushIdx] = step;
            dqGain[pushIdx] = reqGain;
            dqCount++;
        }

        const double wMin = (isActive && dqCount > 0) ? dqGain[dqHead] : 1.0;
        if (wMin < relEnv) {
            relEnv = wMin;
        } else if (relEnv < 1.0) {
            relEnv = relEnv * relCoeff + oneMinusRel;
            if (relEnv > wMin) relEnv = wMin;
            if (relEnv > 0.999999999999) relEnv = 1.0;
        }

        double g;
        if (relEnv >= 1.0 && unityRun >= effL) {
            g = 1.0;
        } else {
            if (relEnv >= 1.0) {
                unityRun++;
            } else {
                unityRun = 0;
            }
            b1Sum += relEnv - b1Buf[bIdx];
            b1Buf[bIdx] = relEnv;
            const double b1 = b1Sum * invH;

            b2Sum += b1 - b2Buf[bIdx];
            b2Buf[bIdx] = b1;
            g = b2Sum * invH;

            bIdx++;
            if (bIdx >= effH) bIdx = 0;

            if (unityRun >= effL) {
                for (int k = 0; k < effH; k++) {
                    b1Buf[k] = 1.0;
                    b2Buf[k] = 1.0;
                }
                b1Sum = (double)effH;
                b2Sum = (double)effH;
                bIdx = 0;
                g = 1.0;
            }
        }

        double yL = (g < 1.0) ? (outL * g) : outL;
        double yR = (g < 1.0) ? (outR * g) : outR;
        if (isActive) {
            if (yL > ceilVal) yL = ceilVal;
            else if (yL < -ceilVal) yL = -ceilVal;
            if (yR > ceilVal) yR = ceilVal;
            else if (yR < -ceilVal) yR = -ceilVal;
        }

        left[i]  = yL;
        right[i] = yR;
        step++;
    }

    state->hL0 = l0; state->hL1 = l1; state->hL2 = l2;
    state->hR0 = r0; state->hR1 = r1; state->hR2 = r2;
    state->holdPeak1 = hold1; state->holdPeak2 = hold2; state->holdPeak3 = hold3;
    state->delayWriteIdx = writeIdx;
    state->stepCounter = step;
    state->dequeHead = dqHead;
    state->dequeCount = dqCount;
    state->releaseEnv = relEnv;
    state->unityRunCount = unityRun;
    state->boxIdx = bIdx;
    state->box1Sum = b1Sum;
    state->box2Sum = b2Sum;

    return clippedInBlock;
}

int amr_nos_true_peak_limit_stereo_f64(
    double *left,
    double *right,
    int frameCount,
    AMRNOSTruePeakLimiterStateC *state
) {
    return amr_nos_true_peak_limit_stereo_f64_ex(left, right, frameCount, 1, state);
}

void amr_upols_accum_partitions_stereo_f64(
    const double * __restrict fdlRealL,
    const double * __restrict fdlImagL,
    const double * __restrict fdlRealR,
    const double * __restrict fdlImagR,
    const double * __restrict phaseHReal,
    const double * __restrict phaseHImag,
    double * __restrict outRealL,
    double * __restrict outImagL,
    double * __restrict outRealR,
    double * __restrict outImagR,
    int halfN,
    int totalPartitions,
    int startPartition,
    int endPartition,
    int fdlHead
) {
    for (int k = 0; k < halfN; k++) {
        outRealL[k] = 0.0;
        outImagL[k] = 0.0;
        outRealR[k] = 0.0;
        outImagR[k] = 0.0;
    }
    if (startPartition >= endPartition || halfN <= 0) return;

    int slot = fdlHead - startPartition;
    while (slot < 0) slot += totalPartitions;
    while (slot >= totalPartitions) slot -= totalPartitions;

    for (int j = startPartition; j < endPartition; j++) {
        const int fdlOff = slot * halfN;
        const int hOff   = j * halfN;
        const double * __restrict xrL = fdlRealL + fdlOff;
        const double * __restrict xiL = fdlImagL + fdlOff;
        const double * __restrict xrR = fdlRealR + fdlOff;
        const double * __restrict xiR = fdlImagR + fdlOff;
        const double * __restrict hr  = phaseHReal + hOff;
        const double * __restrict hi  = phaseHImag + hOff;

        // Bin 0 in vDSP_fft_zripD packs pure-real DC in realp[0] and pure-real Nyquist in imagp[0]
        outRealL[0] += xrL[0] * hr[0];
        outImagL[0] += xiL[0] * hi[0];
        outRealR[0] += xrR[0] * hr[0];
        outImagR[0] += xiR[0] * hi[0];

        for (int k = 1; k < halfN; k++) {
            const double hrk = hr[k];
            const double hik = hi[k];
            const double xrl = xrL[k], xil = xiL[k];
            const double xrr = xrR[k], xir = xiR[k];
            outRealL[k] += xrl * hrk - xil * hik;
            outImagL[k] += xrl * hik + xil * hrk;
            outRealR[k] += xrr * hrk - xir * hik;
            outImagR[k] += xrr * hik + xir * hrk;
        }

        slot--;
        if (slot < 0) slot += totalPartitions;
    }
}

int amr_halfband_sym_interp2x_stereo_f64(
    const double * __restrict inL,
    const double * __restrict inR,
    int inFrames,
    const double * __restrict weights,
    int halfPairs,
    double * __restrict histL,
    double * __restrict histR,
    int * __restrict ioHistPos,
    double * __restrict outL,
    double * __restrict outR
) {
    if (inFrames <= 0 || halfPairs <= 0) return 0;
    const int len = halfPairs * 2;
    const int centerOffset = halfPairs;
    const int loBase = halfPairs - 1;
    int pos = *ioHistPos;
    int outIdx = 0;

    if (halfPairs == 32) {
        for (int i = 0; i < inFrames; i++) {
            const double xL = inL[i];
            const double xR = inR[i];
            histL[pos] = xL;
            histL[pos + 64] = xL;
            histR[pos] = xR;
            histR[pos + 64] = xR;

            const double * __restrict baseL = histL + (pos + 1);
            const double * __restrict baseR = histR + (pos + 1);

            double accL0 = 0.0, accL1 = 0.0, accR0 = 0.0, accR1 = 0.0;
            for (int m = 0; m < 32; m += 2) {
                const double c0 = weights[m];
                const double c1 = weights[m + 1];
                const int lo0 = 31 - m, hi0 = 32 + m;
                const int lo1 = 30 - m, hi1 = 33 + m;
                accL0 += c0 * (baseL[lo0] + baseL[hi0]);
                accL1 += c1 * (baseL[lo1] + baseL[hi1]);
                accR0 += c0 * (baseR[lo0] + baseR[hi0]);
                accR1 += c1 * (baseR[lo1] + baseR[hi1]);
            }
            outL[outIdx] = accL0 + accL1;
            outR[outIdx] = accR0 + accR1;
            outIdx++;

            outL[outIdx] = baseL[32];
            outR[outIdx] = baseR[32];
            outIdx++;

            pos++;
            if (pos >= 64) pos = 0;
        }
    } else if (halfPairs == 8) {
        for (int i = 0; i < inFrames; i++) {
            const double xL = inL[i];
            const double xR = inR[i];
            histL[pos] = xL;
            histL[pos + 16] = xL;
            histR[pos] = xR;
            histR[pos + 16] = xR;

            const double * __restrict baseL = histL + (pos + 1);
            const double * __restrict baseR = histR + (pos + 1);

            double accL0 = 0.0, accL1 = 0.0, accR0 = 0.0, accR1 = 0.0;
            for (int m = 0; m < 8; m += 2) {
                const double c0 = weights[m];
                const double c1 = weights[m + 1];
                const int lo0 = 7 - m, hi0 = 8 + m;
                const int lo1 = 6 - m, hi1 = 9 + m;
                accL0 += c0 * (baseL[lo0] + baseL[hi0]);
                accL1 += c1 * (baseL[lo1] + baseL[hi1]);
                accR0 += c0 * (baseR[lo0] + baseR[hi0]);
                accR1 += c1 * (baseR[lo1] + baseR[hi1]);
            }
            outL[outIdx] = accL0 + accL1;
            outR[outIdx] = accR0 + accR1;
            outIdx++;

            outL[outIdx] = baseL[8];
            outR[outIdx] = baseR[8];
            outIdx++;

            pos++;
            if (pos >= 16) pos = 0;
        }
    } else {
        for (int i = 0; i < inFrames; i++) {
            const double xL = inL[i];
            const double xR = inR[i];
            histL[pos] = xL;
            histL[pos + len] = xL;
            histR[pos] = xR;
            histR[pos + len] = xR;

            const double * __restrict baseL = histL + (pos + 1);
            const double * __restrict baseR = histR + (pos + 1);

            double accL = 0.0, accR = 0.0;
            for (int m = 0; m < halfPairs; m++) {
                const double c = weights[m];
                accL += c * (baseL[loBase - m] + baseL[centerOffset + m]);
                accR += c * (baseR[loBase - m] + baseR[centerOffset + m]);
            }
            outL[outIdx] = accL;
            outR[outIdx] = accR;
            outIdx++;

            outL[outIdx] = baseL[centerOffset];
            outR[outIdx] = baseR[centerOffset];
            outIdx++;

            pos++;
            if (pos >= len) pos = 0;
        }
    }

    *ioHistPos = pos;
    return outIdx;
}

int amr_minphase_stage2a_interp2x_stereo_f64(
    const double * __restrict inL,
    const double * __restrict inR,
    int inFrames,
    const double * __restrict bank2x64,
    double * __restrict histL,
    double * __restrict histR,
    int * __restrict ioHistPos,
    double * __restrict outL,
    double * __restrict outR
) {
    if (inFrames <= 0) return 0;
    const double * __restrict p0 = bank2x64;
    const double * __restrict p1 = bank2x64 + 64;
    int pos = *ioHistPos;
    int outIdx = 0;

    for (int i = 0; i < inFrames; i++) {
        const double xL = inL[i];
        const double xR = inR[i];
        histL[pos] = xL;
        histL[pos + 64] = xL;
        histR[pos] = xR;
        histR[pos + 64] = xR;

        const double * __restrict winL = histL + (pos + 1);
        const double * __restrict winR = histR + (pos + 1);

        double y0L_a = 0.0, y0L_b = 0.0;
        double y0R_a = 0.0, y0R_b = 0.0;
        double y1L_a = 0.0, y1L_b = 0.0;
        double y1R_a = 0.0, y1R_b = 0.0;

        for (int k = 0; k < 64; k += 2) {
            const double wL0 = winL[k], wL1 = winL[k + 1];
            const double wR0 = winR[k], wR1 = winR[k + 1];
            const double h00 = p0[k],   h01 = p0[k + 1];
            const double h10 = p1[k],   h11 = p1[k + 1];

            y0L_a += wL0 * h00; y0L_b += wL1 * h01;
            y0R_a += wR0 * h00; y0R_b += wR1 * h01;
            y1L_a += wL0 * h10; y1L_b += wL1 * h11;
            y1R_a += wR0 * h10; y1R_b += wR1 * h11;
        }

        outL[outIdx] = y0L_a + y0L_b;
        outR[outIdx] = y0R_a + y0R_b;
        outIdx++;
        outL[outIdx] = y1L_a + y1L_b;
        outR[outIdx] = y1R_a + y1R_b;
        outIdx++;

        pos++;
        if (pos >= 64) pos = 0;
    }

    *ioHistPos = pos;
    return outIdx;
}

void amr_upols_scatter_phase_stereo_f64(
    const double * __restrict validL,
    const double * __restrict validR,
    double * __restrict outL,
    double * __restrict outR,
    int dstStart,
    int stride,
    int count
) {
    int idx = dstStart;
    for (int r = 0; r < count; r++) {
        outL[idx] = validL[r];
        outR[idx] = validR[r];
        idx += stride;
    }
}

void amr_sdm7_scan_ec_window_f64(
    const double * __restrict samples,
    int count,
    double prevSample,
    double * __restrict outPeakAbs,
    double * __restrict outMaxSlew
) {
    if (count <= 0) {
        *outPeakAbs = 0.0;
        *outMaxSlew = 0.0;
        return;
    }
#if defined(__aarch64__) && defined(__ARM_NEON)
    float64x2_t pkA = vdupq_n_f64(0.0), pkB = vdupq_n_f64(0.0);
    float64x2_t slA = vdupq_n_f64(0.0), slB = vdupq_n_f64(0.0);
    double firstSlew = fabs(samples[0] - prevSample);
    int i = 0;
    if (count >= 5) {
        pkA = vdupq_n_f64(fabs(samples[0]));
        i = 1;
        for (; i + 3 < count; i += 4) {
            float64x2_t cur0 = vld1q_f64(&samples[i]);
            float64x2_t cur1 = vld1q_f64(&samples[i + 2]);
            float64x2_t prv0 = vld1q_f64(&samples[i - 1]);
            float64x2_t prv1 = vld1q_f64(&samples[i + 1]);
            pkA = vmaxnmq_f64(pkA, vabsq_f64(cur0));
            pkB = vmaxnmq_f64(pkB, vabsq_f64(cur1));
            slA = vmaxnmq_f64(slA, vabsq_f64(vsubq_f64(cur0, prv0)));
            slB = vmaxnmq_f64(slB, vabsq_f64(vsubq_f64(cur1, prv1)));
        }
    }
    double maxPk = vmaxnmvq_f64(vmaxnmq_f64(pkA, pkB));
    double maxSl = fmax(firstSlew, vmaxnmvq_f64(vmaxnmq_f64(slA, slB)));
    double prev = (i > 0) ? samples[i - 1] : prevSample;
    for (; i < count; i++) {
        double x = samples[i];
        double ax = fabs(x);
        double ds = fabs(x - prev);
        if (ax > maxPk) maxPk = ax;
        if (ds > maxSl) maxSl = ds;
        prev = x;
    }
    *outPeakAbs = maxPk;
    *outMaxSlew = maxSl;
#else
    double maxPk = 0.0, maxSl = 0.0, prev = prevSample;
    for (int i = 0; i < count; i++) {
        double x = samples[i];
        double ax = fabs(x);
        double ds = fabs(x - prev);
        if (ax > maxPk) maxPk = ax;
        if (ds > maxSl) maxSl = ds;
        prev = x;
    }
    *outPeakAbs = maxPk;
    *outMaxSlew = maxSl;
#endif
}

double amr_sdm7_bitstream_transition_density_u8(
    const uint8_t * __restrict dsdBytes,
    int byteCount,
    uint8_t prevLSB
) {
    if (byteCount <= 0) return 0.5;
    uint64_t transitions = 0;
    uint32_t prev = (uint32_t)(prevLSB & 1U);
    for (int i = 0; i < byteCount; i++) {
        uint32_t b = (uint32_t)dsdBytes[i];
        uint32_t intra = (b ^ (b >> 1)) & 0x7FU;
        uint32_t inter = prev ^ ((b >> 7) & 1U);
        transitions += (uint64_t)__builtin_popcount((intra << 1) | inter);
        prev = b & 1U;
    }
    return (double)transitions / (double)(byteCount * 8);
}

static inline void amr_sdm7_ec512_eval_coeffs(
    const AMRSDM7EC512TrajectoryC * __restrict traj,
    double position,
    double chatterMult,
    double * __restrict outSigma,
    double * __restrict outOBG,
    AMRSDM7CoeffsC * __restrict outC
) {
    double pos = position < 0.0 ? 0.0 : (position > 3.0 ? 3.0 : position);
    int seg = (pos < 1.0) ? 0 : ((pos < 2.0) ? 1 : 2);
    double t = pos - (double)seg;
    double inv = 1.0 - t;
    const AMRSDM7EC512KnotC *a = &traj->knots[seg];
    const AMRSDM7EC512KnotC *b = &traj->knots[seg + 1];

    double sig = inv * a->sigma + t * b->sigma;
    double invSig = 1.0 / sig;
    *outSigma = sig;
    *outOBG = inv * a->outOfBandGain + t * b->outOfBandGain;

    outC->b0 = traj->b0 * sig;
    outC->a1 = traj->a1 * sig; outC->a2 = traj->a2 * sig; outC->a3 = traj->a3 * sig;
    outC->g1 = traj->g1 * invSig; outC->g2 = traj->g2 * invSig; outC->g3 = traj->g3 * invSig;
    outC->c1 = traj->c1 * sig; outC->c2 = traj->c2 * sig; outC->c3 = traj->c3 * sig;

    outC->ff0 = (inv * a->ff0 + t * b->ff0) * invSig; outC->ff1 = (inv * a->ff1 + t * b->ff1) * invSig;
    outC->ff2 = (inv * a->ff2 + t * b->ff2) * invSig; outC->ff3 = (inv * a->ff3 + t * b->ff3) * invSig;
    outC->ff4 = (inv * a->ff4 + t * b->ff4) * invSig; outC->ff5 = (inv * a->ff5 + t * b->ff5) * invSig;
    outC->ff6 = (inv * a->ff6 + t * b->ff6) * invSig;

    outC->o0_0 = (inv * a->o0_0 + t * b->o0_0) * invSig; outC->o0_1 = (inv * a->o0_1 + t * b->o0_1) * invSig;
    outC->o0_2 = (inv * a->o0_2 + t * b->o0_2) * invSig; outC->o0_3 = (inv * a->o0_3 + t * b->o0_3) * invSig;
    outC->o0_4 = (inv * a->o0_4 + t * b->o0_4) * invSig; outC->o0_5 = (inv * a->o0_5 + t * b->o0_5) * invSig;
    outC->o0_6 = (inv * a->o0_6 + t * b->o0_6) * invSig;

    outC->o1_0 = (inv * a->o1_0 + t * b->o1_0) * invSig; outC->o1_1 = (inv * a->o1_1 + t * b->o1_1) * invSig;
    outC->o1_2 = (inv * a->o1_2 + t * b->o1_2) * invSig; outC->o1_3 = (inv * a->o1_3 + t * b->o1_3) * invSig;
    outC->o1_4 = (inv * a->o1_4 + t * b->o1_4) * invSig; outC->o1_5 = (inv * a->o1_5 + t * b->o1_5) * invSig;
    outC->o1_6 = (inv * a->o1_6 + t * b->o1_6) * invSig;

    outC->isiLambda = (inv * a->isiLambda + t * b->isiLambda) * chatterMult;
    outC->softClipThreshold = traj->softClipThreshold;
}

int amr_sdm7_dynamic_ec512_dispatch(
    const double * __restrict inputSamples,
    int sampleCount,
    int byteCount,
    double tailNextSample,
    uint8_t * __restrict dsdOutputBytes,
    int width,
    int L,
    int isiOn,
    double ditherAmp,
    const AMRSDM7EC512TrajectoryC * __restrict traj,
    AMRSDM7EC512StateC * __restrict ioECState,
    AMRSDM7SlotC * __restrict slots,
    int * __restrict ioCurCount,
    double * __restrict ioPeakAmp,
    uint64_t * __restrict ioRng0,
    uint64_t * __restrict ioRng1
) {
    if (amr_sdm7_active_simd_isa() == 0 || byteCount <= 0 || sampleCount < (byteCount << 3)) {
        return 0;
    }

    AMRSDM7EC512StateC st = *ioECState;
    if (st.currentSigma <= 0.05) {
        st.currentSigma = 1.0;
    }
    if (st.needsInitialEnvelopeSeed && sampleCount > 0) {
        int seedWin = sampleCount < 16384 ? sampleCount : 16384;
        double seedPk = 0.0, seedSl = 0.0;
        amr_sdm7_scan_ec_window_f64(inputSamples, seedWin, inputSamples[0], &seedPk, &seedSl);
        st.slowEnvelope = seedPk;
        st.prevInputSample = inputSamples[0];
        st.needsInitialEnvelopeSeed = 0;
    }

    const double fsHz = (double)(traj->sampleRateHz >= 22579200 ? traj->sampleRateHz : 22579200);
    const double invFs = 1.0 / fsHz;
    const int32_t holdReloadSamples = (int32_t)(0.000400 * fsHz); // 400 us peak-hold prevents zero-crossing audio-rate OBG pumping
    const int isSuperGreedy = (width == 1 && traj->knots[2].outOfBandGain > 1.55);
    const double uOnset = isSuperGreedy ? 0.56 : 0.68;
    const double uInvSpan = isSuperGreedy ? (1.0 / 0.20) : (1.0 / 0.105);
    int curCount = *ioCurCount;
    if (curCount < 1) curCount = 1;
    if (curCount > width) curCount = width;
    double peakAmp = *ioPeakAmp;
    uint64_t rng0 = *ioRng0, rng1 = *ioRng1;

    AMRSDM7CoeffsC cCoeffs;
    int doneBytes = 0;

    while (doneBytes < byteCount) {
        const int remBytes = byteCount - doneBytes;
        const int startSample = doneBytes << 3;
        const int lookWin = (sampleCount - startSample) < 1024 ? (sampleCount - startSample) : 1024;

        double uPeak512 = 0.0, uSlew512 = 0.0;
        amr_sdm7_scan_ec_window_f64(&inputSamples[startSample], lookWin, st.prevInputSample, &uPeak512, &uSlew512);

        double beamMaxHi = 0.0, beamMaxPk = 0.0;
        for (int m = 0; m < curCount; m++) {
            double hi = fmax(fmax(fabs(slots[m].s3), fabs(slots[m].s4)), fmax(fabs(slots[m].s5), fabs(slots[m].s6)));
            double lo = fmax(fmax(fabs(slots[m].s0), fabs(slots[m].s1)), fabs(slots[m].s2));
            double pk = fmax(hi, lo);
            if (hi > beamMaxHi) beamMaxHi = hi;
            if (pk > beamMaxPk) beamMaxPk = pk;
        }

        const double ampStress  = uPeak512 > uOnset ? ((uPeak512 - uOnset) * uInvSpan) : 0.0;
        const double slewStress = uSlew512 > 0.0028 ? ((uSlew512 - 0.0028) * (1.0 / 0.0045)) : 0.0;
        const double stStress   = (beamMaxHi > 0.92 ? ((beamMaxHi - 0.92) * (1.0 / 0.24)) : 0.0)
                                + (beamMaxPk > 1.00 ? ((beamMaxPk - 1.00) * (1.0 / 0.22)) : 0.0);
        const double entRail    = st.transitionDensityEMA < 0.35 ? ((0.35 - st.transitionDensityEMA) * (1.0 / 0.18)) : 0.0;
        const double totalStress = fmin(2.0, 1.45 * ampStress + 0.75 * slewStress + 1.10 * stStress + 1.15 * entRail);

        double pTarget = 2.0;
        if (totalStress > 0.0) {
            pTarget = fmax(0.0, 2.0 - totalStress);
        } else if (st.stressHoldSamples <= 0
                   && st.slowEnvelope < 0.28
                   && uPeak512 < 0.28
                   && beamMaxHi < 0.65
                   && st.transitionDensityEMA >= 0.38
                   && st.transitionDensityEMA <= 0.80) {
            double refEnv = fmax(st.slowEnvelope, uPeak512);
            double qGain = fmin(1.0, (0.28 - refEnv) * (1.0 / 0.20));
            pTarget = 2.0 + qGain;
        }

        int subBytes;
        if (totalStress > 0.0 || st.stressHoldSamples > 0 || st.polePosition < 1.992 || (pTarget < st.polePosition - 0.008)) {
            subBytes = remBytes < 16 ? remBytes : 16; // Gear 2: 128 DSD512 clocks = 5.67 us (176.4/192 kHz)
        } else {
            int coarse = remBytes < 512 ? remBytes : 512; // Gear 1: 4096 DSD512 clocks = 181.4 us
            int farSamples = (coarse << 3) + 256;
            if (farSamples > (sampleCount - startSample)) {
                farSamples = sampleCount - startSample;
            }
            double farPeak = uPeak512, farSlew = uSlew512;
            if (farSamples > lookWin) {
                double tPk = 0.0, tSl = 0.0;
                amr_sdm7_scan_ec_window_f64(
                    &inputSamples[startSample + lookWin],
                    farSamples - lookWin,
                    inputSamples[startSample + lookWin - 1],
                    &tPk,
                    &tSl
                );
                if (tPk > farPeak) farPeak = tPk;
                if (tSl > farSlew) farSlew = tSl;
            }
            const double gear1PeakLimit = (st.polePosition > 2.01) ? 0.26 : uOnset;
            if (farPeak <= gear1PeakLimit && farSlew <= 0.0028) {
                subBytes = coarse;
            } else {
                subBytes = remBytes < 32 ? remBytes : 32;
            }
        }

        const int subSamples = subBytes << 3;
        const double dt = (double)subSamples * invFs;

        if (totalStress > 0.0) {
            st.stressHoldSamples = holdReloadSamples;
        }

        if (pTarget < st.polePosition) {
            double atk = 1.0 - exp(-dt * (1.0 / 0.000008));
            st.polePosition += atk * (pTarget - st.polePosition);
        } else if (st.polePosition < 2.0) {
            if (st.stressHoldSamples > 0) {
                st.stressHoldSamples -= subSamples;
                if (st.stressHoldSamples < 0) st.stressHoldSamples = 0;
            } else {
                double clampTgt = pTarget < 2.0 ? pTarget : 2.0;
                double rec = 1.0 - exp(-dt * (1.0 / 0.000330));
                st.polePosition += rec * (clampTgt - st.polePosition);
                if (st.polePosition > 1.995 && pTarget >= 2.0) {
                    st.polePosition = 2.0;
                }
            }
        } else if (fabs(pTarget - st.polePosition) > 1.0e-5) {
            double qAlpha = 1.0 - exp(-dt * (1.0 / 0.001400));
            st.polePosition += qAlpha * (pTarget - st.polePosition);
        }

        const double chatterMult = (st.transitionDensityEMA > 0.76)
            ? (1.0 + fmin(1.8, (st.transitionDensityEMA - 0.76) * 12.0))
            : 1.0;

        double newSigma = 1.0, curOBG = 1.50;
        amr_sdm7_ec512_eval_coeffs(traj, st.polePosition, chatterMult, &newSigma, &curOBG, &cCoeffs);

        // Full Norm-Balanced Covariant Gauge Rescaling D_full(sigma) = diag(sigma, sigma^2, ..., sigma^7):
        if (fabs(newSigma - st.currentSigma) > 1.0e-12) {
            const double r = newSigma / st.currentSigma;
            const double r2 = r * r;
            const double r3 = r2 * r;
            const double r4 = r2 * r2;
            const double r5 = r4 * r;
            const double r6 = r3 * r3;
            const double r7 = r6 * r;
            for (int m = 0; m < curCount; m++) {
                slots[m].s0 *= r;
                slots[m].s1 *= r2;
                slots[m].s2 *= r3;
                slots[m].s3 *= r4;
                slots[m].s4 *= r5;
                slots[m].s5 *= r6;
                slots[m].s6 *= r7;
            }
            st.currentSigma = newSigma;
        }

        st.currentOBG = curOBG;
        if (curOBG < st.minObservedOBG) st.minObservedOBG = curOBG;
        if (curOBG > st.maxObservedOBG) st.maxObservedOBG = curOBG;

        const double subTail = (startSample + subSamples < sampleCount)
            ? inputSamples[startSample + subSamples]
            : tailNextSample;

        int rc;
        if (width == 1) {
            rc = amr_sdm7_radix4_m1_neon(
                &inputSamples[startSample], subSamples, subBytes, subTail,
                &dsdOutputBytes[doneBytes], L, isiOn, ditherAmp, &cCoeffs,
                slots, &peakAmp, &rng0, &rng1
            );
            curCount = 1;
        } else if (width == 2) {
            rc = amr_sdm7_radix4_m2_neon(
                &inputSamples[startSample], subSamples, subBytes, subTail,
                &dsdOutputBytes[doneBytes], L, isiOn, ditherAmp, &cCoeffs,
                slots, &curCount, &peakAmp, &rng0, &rng1
            );
        } else if (width == 4) {
            rc = amr_sdm7_radix4_m4_neon(
                &inputSamples[startSample], subSamples, subBytes, subTail,
                &dsdOutputBytes[doneBytes], L, isiOn, ditherAmp, &cCoeffs,
                slots, &curCount, &peakAmp, &rng0, &rng1
            );
        } else {
            rc = amr_sdm7_radix4_m8_neon(
                &inputSamples[startSample], subSamples, subBytes, subTail,
                &dsdOutputBytes[doneBytes], L, isiOn, ditherAmp, &cCoeffs,
                slots, &curCount, &peakAmp, &rng0, &rng1
            );
        }
        if (!rc) {
            return 0;
        }

        double chunkPeak = uPeak512, chunkSlew = 0.0;
        if (subSamples != lookWin) {
            amr_sdm7_scan_ec_window_f64(
                &inputSamples[startSample],
                subSamples,
                st.prevInputSample,
                &chunkPeak,
                &chunkSlew
            );
        }
        if (chunkPeak >= st.slowEnvelope) {
            st.slowEnvelope = chunkPeak;
        } else {
            double envDecay = exp(-dt * (1.0 / 0.022));
            st.slowEnvelope = chunkPeak + envDecay * (st.slowEnvelope - chunkPeak);
        }

        const double outDens = amr_sdm7_bitstream_transition_density_u8(
            &dsdOutputBytes[doneBytes],
            subBytes,
            st.prevOutputLSB
        );
        const double entAlpha = 1.0 - exp(-dt * (1.0 / 0.000045));
        st.transitionDensityEMA += entAlpha * (outDens - st.transitionDensityEMA);
        st.prevOutputLSB = (uint8_t)(dsdOutputBytes[doneBytes + subBytes - 1] & 1U);
        st.prevInputSample = inputSamples[startSample + subSamples - 1];

        doneBytes += subBytes;
    }

    *ioECState = st;
    *ioCurCount = curCount;
    *ioPeakAmp = peakAmp;
    *ioRng0 = rng0;
    *ioRng1 = rng1;
    return 1;
}


