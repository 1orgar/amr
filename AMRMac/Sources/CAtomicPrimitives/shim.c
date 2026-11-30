// Compiled ARM64 NEON & x86_64 AVX2+FMA / SSE4.2 Radix-4 SDM7 Kernels.
#include "include/sdm7_neon.h"
#include <math.h>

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
        vaddq_f64(vfmaq_n_f64(vfmaq_n_f64(BASE, S0, W0), S1, W1), \
                  vfmaq_n_f64(vmulq_n_f64(S2, W2), S3, W3)), \
        vaddq_f64(vfmaq_n_f64(vmulq_n_f64(S4, W4), S5, W5), \
                  vmulq_n_f64(S6, W6)) \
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
            if (__builtin_expect(pk <= 0.90 && fabs(u0) <= 0.78 && fabs(u1) <= 0.78, 1)) {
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
                hst = (hst << 2) | (uint64_t)br2;
                packedByte = (uint8_t)((packedByte << 2) | (uint8_t)br2);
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
                    packedByte = (uint8_t)((packedByte << 1) | (uint8_t)bit);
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

    const int effL = (L < 8) ? 8 : ((L > 24) ? 24 : ((L + 1) & ~1));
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

            if (__builtin_expect(maxPk <= 1.18 && maxHi <= 1.13 && fabs(u0) <= 0.88 && fabs(u1) <= 0.88, 1)) {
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

                act = vdupq_n_u64(~0ULL);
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

            if (__builtin_expect(maxPk <= 1.18 && maxHi <= 1.13 && fabs(u0) <= 0.88 && fabs(u1) <= 0.88, 1)) {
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

                float64x2_t win_0 = vminnmq_f64(A_lo, vextq_f64(B_hi, B_hi, 1));
                float64x2_t win_1 = vminnmq_f64(A_hi, vextq_f64(B_lo, B_lo, 1));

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
    uint8_t *dsdOutputBytes, int isiOn, double ditherAmp, const AMRSDM7CoeffsC *c,
    AMRSDM7SlotC *slots, double *ioPeakAmp, uint64_t *ioRng0, uint64_t *ioRng1
) {
    (void)inputSamples; (void)sampleCount; (void)byteCount; (void)tailNextSample;
    (void)dsdOutputBytes; (void)isiOn; (void)ditherAmp; (void)c;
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

#endif /* __aarch64__ / __x86_64__ */

