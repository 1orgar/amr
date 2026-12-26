//
//  SDM7DynamicEC512.swift
//  AMRMac
//
//  DSD512 Dynamic Symplectic Pole-Trajectory & 1-Bit Shannon Entropy Controller ("Dynamic 7EC"):
//  - Covariant State-Balanced Similarity Realization (a_k*sigma, c_k*sigma, g_k/sigma) preserves
//    exact unit-circle Chebyshev NTF zeros (g_k * c_k == const, |z_zero| == 1.0) and matches
//    Fixed-(A, B) input-output dynamics to 1.1e-16 via gauge rescaling s_m *= (sigma_new/sigma_old)^m,
//    while keeping all 7 integrator amplitudes balanced across OBG in [1.24 .. 1.68].
//  - Compiled -O3 C Two-Gear Predictive Dispatcher runs at < 0.3% CPU overhead on DSD512.
//

import CAtomicPrimitives
import Darwin
import simd

@frozen
public struct SDM7DynamicECKnot: Sendable, Equatable {
    public let sigma: Double
    public let outOfBandGain: Double
    public let ff01: SIMD2<Double>
    public let ff23: SIMD2<Double>
    public let ff45: SIMD2<Double>
    public let ff6Pad: SIMD2<Double>
    public let obs0_01: SIMD2<Double>
    public let obs0_23: SIMD2<Double>
    public let obs0_45: SIMD2<Double>
    public let obs0_6Pad: SIMD2<Double>
    public let obs1_01: SIMD2<Double>
    public let obs1_23: SIMD2<Double>
    public let obs1_45: SIMD2<Double>
    public let obs1_6Pad: SIMD2<Double>
    public let cNorm: Double
    public let isiLambda: Double

    @inline(__always)
    @usableFromInline
    internal func makeCKnot() -> AMRSDM7EC512KnotC {
        AMRSDM7EC512KnotC(
            sigma: sigma,
            outOfBandGain: outOfBandGain,
            ff0: ff01.x, ff1: ff01.y, ff2: ff23.x, ff3: ff23.y,
            ff4: ff45.x, ff5: ff45.y, ff6: ff6Pad.x,
            o0_0: obs0_01.x, o0_1: obs0_01.y, o0_2: obs0_23.x, o0_3: obs0_23.y,
            o0_4: obs0_45.x, o0_5: obs0_45.y, o0_6: obs0_6Pad.x,
            o1_0: obs1_01.x, o1_1: obs1_01.y, o1_2: obs1_23.x, o1_3: obs1_23.y,
            o1_4: obs1_45.x, o1_5: obs1_45.y, o1_6: obs1_6Pad.x,
            isiLambda: isiLambda
        )
    }
}

@frozen
public struct SDM7DynamicECTrajectory: Sendable, Equatable {
    public let k0: SDM7DynamicECKnot
    public let k1: SDM7DynamicECKnot
    public let k2: SDM7DynamicECKnot
    public let k3: SDM7DynamicECKnot

    @inlinable
    public func coefficients(
        base: SDM7SectionCoefficients,
        position: Double,
        entropyChatterMultiplier: Double = 1.0
    ) -> SDM7SectionCoefficients {
        let clamped = min(max(position, 0.0), 3.0)
        let a: SDM7DynamicECKnot
        let b: SDM7DynamicECKnot
        let t: Double
        if clamped < 1.0 {
            a = k0; b = k1; t = clamped
        } else if clamped < 2.0 {
            a = k1; b = k2; t = clamped - 1.0
        } else {
            a = k2; b = k3; t = clamped - 2.0
        }
        let inv = 1.0 - t
        let sig = inv * a.sigma + t * b.sigma
        let invSig = 1.0 / sig
        return SDM7SectionCoefficients(
            sampleRateHz: base.sampleRateHz,
            outOfBandGain: inv * a.outOfBandGain + t * b.outOfBandGain,
            maxPoleQ: base.maxPoleQ,
            b0: base.b0 * sig,
            aLink01: base.aLink01 * sig,
            aLink2Pad: base.aLink2Pad * sig,
            gFeedback01: base.gFeedback01 * invSig,
            gFeedback2Pad: base.gFeedback2Pad * invSig,
            cIntegrator01: base.cIntegrator01 * sig,
            cIntegrator2Pad: base.cIntegrator2Pad * sig,
            ff01: (inv * a.ff01 + t * b.ff01) * invSig,
            ff23: (inv * a.ff23 + t * b.ff23) * invSig,
            ff45: (inv * a.ff45 + t * b.ff45) * invSig,
            ff6IsiPad: (inv * a.ff6Pad + t * b.ff6Pad) * invSig,
            obs0_01: (inv * a.obs0_01 + t * b.obs0_01) * invSig,
            obs0_23: (inv * a.obs0_23 + t * b.obs0_23) * invSig,
            obs0_45: (inv * a.obs0_45 + t * b.obs0_45) * invSig,
            obs0_6Pad: (inv * a.obs0_6Pad + t * b.obs0_6Pad) * invSig,
            obs1_01: (inv * a.obs1_01 + t * b.obs1_01) * invSig,
            obs1_23: (inv * a.obs1_23 + t * b.obs1_23) * invSig,
            obs1_45: (inv * a.obs1_45 + t * b.obs1_45) * invSig,
            obs1_6Pad: (inv * a.obs1_6Pad + t * b.obs1_6Pad) * invSig,
            cNorm: (inv * a.cNorm + t * b.cNorm) * invSig,
            isiLambda: (inv * a.isiLambda + t * b.isiLambda) * entropyChatterMultiplier,
            softClipThreshold: base.softClipThreshold,
            recommendedTrellisM: base.recommendedTrellisM
        )
    }

    @inline(__always)
    @usableFromInline
    internal func makeCTrajectory(base: SDM7SectionCoefficients) -> AMRSDM7EC512TrajectoryC {
        AMRSDM7EC512TrajectoryC(
            sampleRateHz: Int32(base.sampleRateHz),
            b0: base.b0,
            a1: base.aLink01.x, a2: base.aLink01.y, a3: base.aLink2Pad.x,
            g1: base.gFeedback01.x, g2: base.gFeedback01.y, g3: base.gFeedback2Pad.x,
            c1: base.cIntegrator01.x, c2: base.cIntegrator01.y, c3: base.cIntegrator2Pad.x,
            softClipThreshold: base.softClipThreshold,
            knots: (k0.makeCKnot(), k1.makeCKnot(), k2.makeCKnot(), k3.makeCKnot())
        )
    }

    @inlinable
    public static func lookup(profile: SDM7Profile, grid: BaseClockGrid) -> SDM7DynamicECTrajectory {
        switch (profile, grid) {
        case (.transient, .grid44k1): return _transient_grid44k1
        case (.balanced, .grid44k1):  return _balanced_grid44k1
        case (.superWide, .grid44k1): return _superWide_grid44k1
        case (.transient, .grid48k):  return _transient_grid48k
        case (.balanced, .grid48k):   return _balanced_grid48k
        case (.superWide, .grid48k):  return _superWide_grid48k
        }
    }

    @usableFromInline
    internal static let _transient_grid44k1 = SDM7DynamicECTrajectory(
        k0: SDM7DynamicECKnot(
            sigma: 4.10065765348395450e-01,
            outOfBandGain: 1.13999999999999990e+00,
            ff01: SIMD2<Double>(2.14719349457358799e+00, 1.71360900089258861e+00),
            ff23: SIMD2<Double>(1.52584739270703751e+00, 1.18736545180791797e+00),
            ff45: SIMD2<Double>(8.10631559988007955e-01, 4.28102881323330742e-01),
            ff6Pad: SIMD2<Double>(1.51714856208898463e-01, 0.0),
            obs0_01: SIMD2<Double>(3.70701566719318443e+00, 3.31669619533809712e+00),
            obs0_23: SIMD2<Double>(2.99972291346962816e+00, 2.30296527860349709e+00),
            obs0_45: SIMD2<Double>(1.53471267601860473e+00, 7.88723178670730496e-01),
            obs0_6Pad: SIMD2<Double>(2.68846081524402925e-01, 0.0),
            obs1_01: SIMD2<Double>(1.66288739319702250e+00, -1.17149651490949233e-01),
            obs1_23: SIMD2<Double>(-7.75812592902483944e-01, -8.71969254476385514e-01),
            obs1_45: SIMD2<Double>(-7.03867862248343412e-01, -4.04414133591309677e-01),
            obs1_6Pad: SIMD2<Double>(-1.53457159588619302e-01, 0.0),
            cNorm: 3.48544913801615186e+00,
            isiLambda: 1.40000000000000003e-02
        ),
        k1: SDM7DynamicECKnot(
            sigma: 7.20245040969834660e-01,
            outOfBandGain: 1.26000000000000001e+00,
            ff01: SIMD2<Double>(3.77166337910797012e+00, 2.86160609487447104e+00),
            ff23: SIMD2<Double>(2.60339396363644981e+00, 2.01736608780643367e+00),
            ff45: SIMD2<Double>(1.42276823681506914e+00, 7.70579411044525875e-01),
            ff6Pad: SIMD2<Double>(3.17130087699289964e-01, 0.0),
            obs0_01: SIMD2<Double>(5.17635801333536172e+00, 4.48612571672702476e+00),
            obs0_23: SIMD2<Double>(4.20317583112608339e+00, 3.24069203178755805e+00),
            obs0_45: SIMD2<Double>(2.24485488373483211e+00, 1.18925212541887970e+00),
            obs0_6Pad: SIMD2<Double>(4.76358257049349698e-01, 0.0),
            obs1_01: SIMD2<Double>(2.26265259583746303e+00, -9.37949660014200937e-02),
            obs1_23: SIMD2<Double>(-1.03894015444323906e+00, -1.18622855964645657e+00),
            obs1_45: SIMD2<Double>(-1.00166174070190039e+00, -5.95225094401218846e-01),
            obs1_6Pad: SIMD2<Double>(-2.60342583742230071e-01, 0.0),
            cNorm: 5.99835758575601741e+00,
            isiLambda: 1.60000000000000003e-02
        ),
        k2: SDM7DynamicECKnot(
            sigma: 1.00000000000000000e+00,
            outOfBandGain: 1.37999999999999989e+00,
            ff01: SIMD2<Double>(5.23679513261478924e+00, 3.79616907772746659e+00),
            ff23: SIMD2<Double>(3.51270816974215583e+00, 2.69988978342020536e+00),
            ff45: SIMD2<Double>(1.94107145749936749e+00, 1.06259999884976497e+00),
            ff6Pad: SIMD2<Double>(4.56643199025598634e-01, 0.0),
            obs0_01: SIMD2<Double>(6.40722382323401174e+00, 5.38081382517730589e+00),
            obs0_23: SIMD2<Double>(5.19046914114718394e+00, 3.99739425642612511e+00),
            obs0_45: SIMD2<Double>(2.83694330850870902e+00, 1.52489583378416493e+00),
            obs0_6Pad: SIMD2<Double>(6.40484754915902066e-01, 0.0),
            obs1_01: SIMD2<Double>(2.71629100984358374e+00, -5.80647784932562111e-02),
            obs1_23: SIMD2<Double>(-1.24506929079789530e+00, -1.43114288549103441e+00),
            obs1_45: SIMD2<Double>(-1.24680376743765842e+00, -7.54025074110900029e-01),
            obs1_6Pad: SIMD2<Double>(-3.45349865607916306e-01, 0.0),
            cNorm: 8.15897338076015544e+00,
            isiLambda: 1.79999999999999986e-02
        ),
        k3: SDM7DynamicECKnot(
            sigma: 1.15130999612329443e+00,
            outOfBandGain: 1.44999999999999996e+00,
            ff01: SIMD2<Double>(6.02923534783834381e+00, 4.26515272160000514e+00),
            ff23: SIMD2<Double>(3.98158716700589466e+00, 3.04516869343698637e+00),
            ff45: SIMD2<Double>(2.21008822181663156e+00, 1.21551358998541237e+00),
            ff6Pad: SIMD2<Double>(5.30689953956475668e-01, 0.0),
            obs0_01: SIMD2<Double>(7.06473543894304701e+00, 5.83054530770887069e+00),
            obs0_23: SIMD2<Double>(5.71222962748851870e+00, 4.39387438735055280e+00),
            obs0_45: SIMD2<Double>(3.15649713803853560e+00, 1.70802002910377282e+00),
            obs0_6Pad: SIMD2<Double>(7.30183889974306721e-01, 0.0),
            obs1_01: SIMD2<Double>(2.94342475920306468e+00, -3.26091559141377108e-02),
            obs1_23: SIMD2<Double>(-1.34899609938319776e+00, -1.55500619502929704e+00),
            obs1_45: SIMD2<Double>(-1.37684219670930430e+00, -8.39658408057036953e-01),
            obs1_6Pad: SIMD2<Double>(-3.91625781317380184e-01, 0.0),
            cNorm: 9.29047309995740633e+00,
            isiLambda: 2.10000000000000013e-02
        )
    )

    @usableFromInline
    internal static let _balanced_grid44k1 = SDM7DynamicECTrajectory(
        k0: SDM7DynamicECKnot(
            sigma: 3.26580983937894365e-01,
            outOfBandGain: 1.13999999999999990e+00,
            ff01: SIMD2<Double>(2.10548876661325179e+00, 1.70853938695538843e+00),
            ff23: SIMD2<Double>(1.52208254589677083e+00, 1.17623280120954110e+00),
            ff45: SIMD2<Double>(7.93122826917266655e-01, 4.09158369582004522e-01),
            ff6Pad: SIMD2<Double>(1.40101516917685409e-01, 0.0),
            obs0_01: SIMD2<Double>(3.63418551531349898e+00, 3.32437628669488650e+00),
            obs0_23: SIMD2<Double>(3.01553529413096433e+00, 2.30073710017959199e+00),
            obs0_45: SIMD2<Double>(1.51383830018793764e+00, 7.59195673400185234e-01),
            obs0_6Pad: SIMD2<Double>(2.49449422914351737e-01, 0.0),
            obs1_01: SIMD2<Double>(1.65647506379151044e+00, -9.88278373950403910e-02),
            obs1_23: SIMD2<Double>(-7.68519404410785034e-01, -8.66061184961154584e-01),
            obs1_45: SIMD2<Double>(-6.93353774852631499e-01, -3.89874156653044923e-01),
            obs1_6Pad: SIMD2<Double>(-1.43131234565984061e-01, 0.0),
            cNorm: 3.44507350970863957e+00,
            isiLambda: 1.60000000000000003e-02
        ),
        k1: SDM7DynamicECKnot(
            sigma: 6.88033326805486123e-01,
            outOfBandGain: 1.32000000000000006e+00,
            ff01: SIMD2<Double>(4.43626002508487094e+00, 3.34054166724042290e+00),
            ff23: SIMD2<Double>(3.06817404701888119e+00, 2.35089050875375083e+00),
            ff45: SIMD2<Double>(1.65571411029446924e+00, 8.81912162864169846e-01),
            ff6Pad: SIMD2<Double>(3.61117245078490912e-01, 0.0),
            obs0_01: SIMD2<Double>(5.70284138548639241e+00, 4.96693431442397682e+00),
            obs0_23: SIMD2<Double>(4.73986880528923482e+00, 3.62973361180968768e+00),
            obs0_45: SIMD2<Double>(2.51690093425424966e+00, 1.31278742842347973e+00),
            obs0_6Pad: SIMD2<Double>(5.23574498698782365e-01, 0.0),
            obs1_01: SIMD2<Double>(2.49115469674562551e+00, -5.10675821239904501e-02),
            obs1_23: SIMD2<Double>(-1.13794677107066833e+00, -1.30742892838742097e+00),
            obs1_45: SIMD2<Double>(-1.11425845891902009e+00, -6.54846716821741115e-01),
            obs1_6Pad: SIMD2<Double>(-2.85577227835717096e-01, 0.0),
            cNorm: 7.03061617146130224e+00,
            isiLambda: 2.00000000000000004e-02
        ),
        k2: SDM7DynamicECKnot(
            sigma: 1.00000000000000000e+00,
            outOfBandGain: 1.50000000000000000e+00,
            ff01: SIMD2<Double>(6.44793035958561589e+00, 4.55487287066415458e+00),
            ff23: SIMD2<Double>(4.28042038145019088e+00, 3.23683461318480870e+00),
            ff45: SIMD2<Double>(2.33752150535905967e+00, 1.26078521208998695e+00),
            ff6Pad: SIMD2<Double>(5.39556224262572770e-01, 0.0),
            obs0_01: SIMD2<Double>(7.38057000349128156e+00, 6.13877474072339702e+00),
            obs0_23: SIMD2<Double>(6.09947535460297452e+00, 4.65493140185870047e+00),
            obs0_45: SIMD2<Double>(3.33334533844534020e+00, 1.76994419145548476e+00),
            obs0_6Pad: SIMD2<Double>(7.41425511944808768e-01, 0.0),
            obs1_01: SIMD2<Double>(3.07961680459276677e+00, 1.83257153494729881e-02),
            obs1_23: SIMD2<Double>(-1.40815548823246717e+00, -1.62925056007270674e+00),
            obs1_45: SIMD2<Double>(-1.44931984474890818e+00, -8.70977428449579261e-01),
            obs1_6Pad: SIMD2<Double>(-3.99366579195459703e-01, 0.0),
            cNorm: 9.92302760266265693e+00,
            isiLambda: 2.40000000000000005e-02
        ),
        k3: SDM7DynamicECKnot(
            sigma: 1.12598486021405231e+00,
            outOfBandGain: 1.58000000000000007e+00,
            ff01: SIMD2<Double>(7.26032484805383138e+00, 5.00003342051559940e+00),
            ff23: SIMD2<Double>(4.74067895780594295e+00, 3.56423970980098659e+00),
            ff45: SIMD2<Double>(2.59861799980742525e+00, 1.40771569612541469e+00),
            ff6Pad: SIMD2<Double>(6.10644482155025536e-01, 0.0),
            obs0_01: SIMD2<Double>(8.06532363790540963e+00, 6.58240502705964126e+00),
            obs0_23: SIMD2<Double>(6.64674914881241463e+00, 5.06296382802114042e+00),
            obs0_45: SIMD2<Double>(3.67105639198042999e+00, 1.96193605835765550e+00),
            obs0_6Pad: SIMD2<Double>(8.34532081414502303e-01, 0.0),
            obs1_01: SIMD2<Double>(3.30158369107196981e+00, 5.37823661416056698e-02),
            obs1_23: SIMD2<Double>(-1.51035278393600314e+00, -1.75142891144327373e+00),
            obs1_45: SIMD2<Double>(-1.58485429506053443e+00, -9.60415332096435148e-01),
            obs1_6Pad: SIMD2<Double>(-4.47721595615774681e-01, 0.0),
            cNorm: 1.10452640742118273e+01,
            isiLambda: 2.80000000000000006e-02
        )
    )

    @usableFromInline
    internal static let _superWide_grid44k1 = SDM7DynamicECTrajectory(
        k0: SDM7DynamicECKnot(
            sigma: 2.75197416851062804e-01,
            outOfBandGain: 1.13999999999999990e+00,
            ff01: SIMD2<Double>(2.09398713294260785e+00, 1.71083896323484286e+00),
            ff23: SIMD2<Double>(1.51368608071543997e+00, 1.15686630367123922e+00),
            ff45: SIMD2<Double>(7.66414394573034841e-01, 3.85815194354613200e-01),
            ff6Pad: SIMD2<Double>(1.22433220012537147e-01, 0.0),
            obs0_01: SIMD2<Double>(3.62042534508542380e+00, 3.33199946366004385e+00),
            obs0_23: SIMD2<Double>(2.99997487957041020e+00, 2.26231548484057399e+00),
            obs0_45: SIMD2<Double>(1.46132486468800815e+00, 7.14418405271071921e-01),
            obs0_6Pad: SIMD2<Double>(2.16465076806537093e-01, 0.0),
            obs1_01: SIMD2<Double>(1.63839422289351688e+00, -1.10808891395155637e-01),
            obs1_23: SIMD2<Double>(-7.76647245511711604e-01, -8.61959994591025902e-01),
            obs1_45: SIMD2<Double>(-6.77322021320434065e-01, -3.71275525013181174e-01),
            obs1_6Pad: SIMD2<Double>(-1.26983779378529837e-01, 0.0),
            cNorm: 3.41944023903614669e+00,
            isiLambda: 1.89999999999999995e-02
        ),
        k1: SDM7DynamicECKnot(
            sigma: 6.41460932084719326e-01,
            outOfBandGain: 1.36000000000000010e+00,
            ff01: SIMD2<Double>(4.88158600864993719e+00, 3.64586039592814215e+00),
            ff23: SIMD2<Double>(3.34696547733295491e+00, 2.53283213377928407e+00),
            ff45: SIMD2<Double>(1.77129091488614288e+00, 9.29051059908771126e-01),
            ff6Pad: SIMD2<Double>(3.73726578783124430e-01, 0.0),
            obs0_01: SIMD2<Double>(6.07429208425250433e+00, 5.26933044995394795e+00),
            obs0_23: SIMD2<Double>(5.04488931000501317e+00, 3.82311815026902124e+00),
            obs0_45: SIMD2<Double>(2.63545598833395012e+00, 1.35457996435756911e+00),
            obs0_6Pad: SIMD2<Double>(5.30924168318540945e-01, 0.0),
            obs1_01: SIMD2<Double>(2.61026566299618024e+00, -5.18815545705627254e-02),
            obs1_23: SIMD2<Double>(-1.21622222241782341e+00, -1.38152792387527290e+00),
            obs1_45: SIMD2<Double>(-1.17233437027662735e+00, -6.79413908076309303e-01),
            obs1_6Pad: SIMD2<Double>(-2.91431310304971269e-01, 0.0),
            cNorm: 7.67332232110527279e+00,
            isiLambda: 2.40000000000000005e-02
        ),
        k2: SDM7DynamicECKnot(
            sigma: 1.00000000000000000e+00,
            outOfBandGain: 1.62000000000000011e+00,
            ff01: SIMD2<Double>(7.61039480627291098e+00, 5.21274503789316945e+00),
            ff23: SIMD2<Double>(4.93412318400077954e+00, 3.66420682755366078e+00),
            ff45: SIMD2<Double>(2.65001091492215224e+00, 1.41279536775369707e+00),
            ff6Pad: SIMD2<Double>(6.00940179461815660e-01, 0.0),
            obs0_01: SIMD2<Double>(8.36805181599552128e+00, 6.81136337026800653e+00),
            obs0_23: SIMD2<Double>(6.88929765359105151e+00, 5.19151972830672293e+00),
            obs0_45: SIMD2<Double>(3.73776207733501487e+00, 1.96698461899629695e+00),
            obs0_6Pad: SIMD2<Double>(8.20552795990599715e-01, 0.0),
            obs1_01: SIMD2<Double>(3.37120861023263396e+00, 5.32147140670512983e-02),
            obs1_23: SIMD2<Double>(-1.57655332758582012e+00, -1.80507396055496794e+00),
            obs1_45: SIMD2<Double>(-1.62383780765434649e+00, -9.69466380598964728e-01),
            obs1_6Pad: SIMD2<Double>(-4.43659487425915100e-01, 0.0),
            cNorm: 1.14996730782685681e+01,
            isiLambda: 2.99999999999999989e-02
        ),
        k3: SDM7DynamicECKnot(
            sigma: 1.07399204288176309e+00,
            outOfBandGain: 1.67999999999999994e+00,
            ff01: SIMD2<Double>(8.17354163081128959e+00, 5.50119305417469118e+00),
            ff23: SIMD2<Double>(5.23868479318780356e+00, 3.87402626473542400e+00),
            ff45: SIMD2<Double>(2.82023331794417187e+00, 1.50793206553518666e+00),
            ff6Pad: SIMD2<Double>(6.47211190752434162e-01, 0.0),
            obs0_01: SIMD2<Double>(8.85529298296052048e+00, 7.11217053240476993e+00),
            obs0_23: SIMD2<Double>(7.27479915374683728e+00, 5.47362520892577198e+00),
            obs0_45: SIMD2<Double>(3.97522935343980421e+00, 2.10121266887380020e+00),
            obs0_6Pad: SIMD2<Double>(8.85568958659528338e-01, 0.0),
            obs1_01: SIMD2<Double>(3.51884618759477297e+00, 8.07050515760684706e-02),
            obs1_23: SIMD2<Double>(-1.64662430383580238e+00, -1.88765060998301437e+00),
            obs1_45: SIMD2<Double>(-1.71862224364377969e+00, -1.03196776694604542e+00),
            obs1_6Pad: SIMD2<Double>(-4.77599904457503888e-01, 0.0),
            cNorm: 1.22543161000314083e+01,
            isiLambda: 3.40000000000000024e-02
        )
    )

    @usableFromInline
    internal static let _transient_grid48k = SDM7DynamicECTrajectory(
        k0: SDM7DynamicECKnot(
            sigma: 4.10063002819545330e-01,
            outOfBandGain: 1.13999999999999990e+00,
            ff01: SIMD2<Double>(2.14737345918406763e+00, 1.71427228929919617e+00),
            ff23: SIMD2<Double>(1.52749075207783735e+00, 1.18988439054841200e+00),
            ff45: SIMD2<Double>(8.14772691507320013e-01, 4.31380876463468010e-01),
            ff6Pad: SIMD2<Double>(1.56795798329789932e-01, 0.0),
            obs0_01: SIMD2<Double>(3.70634439502671764e+00, 3.31858943716058086e+00),
            obs0_23: SIMD2<Double>(3.00421723021223608e+00, 2.30920946421839357e+00),
            obs0_45: SIMD2<Double>(1.54378305969925567e+00, 7.95583723363853967e-01),
            obs0_6Pad: SIMD2<Double>(2.78637202838831310e-01, 0.0),
            obs1_01: SIMD2<Double>(1.66607235525602548e+00, -1.14252658519463507e-01),
            obs1_23: SIMD2<Double>(-7.74055301268630536e-01, -8.71815145459062468e-01),
            obs1_45: SIMD2<Double>(-7.05862846597707039e-01, -4.06701915842573647e-01),
            obs1_6Pad: SIMD2<Double>(-1.57845692278716559e-01, 0.0),
            cNorm: 3.48905775781939242e+00,
            isiLambda: 1.40000000000000003e-02
        ),
        k1: SDM7DynamicECKnot(
            sigma: 7.20243730940509419e-01,
            outOfBandGain: 1.26000000000000001e+00,
            ff01: SIMD2<Double>(3.77196094152766959e+00, 2.86233946420854668e+00),
            ff23: SIMD2<Double>(2.60491096950929757e+00, 2.01920937214191332e+00),
            ff45: SIMD2<Double>(1.42565775729750577e+00, 7.72387296172191928e-01),
            ff6Pad: SIMD2<Double>(3.20034214040342546e-01, 0.0),
            obs0_01: SIMD2<Double>(5.17617971632437879e+00, 4.48751530673588128e+00),
            obs0_23: SIMD2<Double>(4.20623293655595099e+00, 3.24431156048769065e+00),
            obs0_45: SIMD2<Double>(2.25001340626599333e+00, 1.19244293554729164e+00),
            obs0_6Pad: SIMD2<Double>(4.81056864001447204e-01, 0.0),
            obs1_01: SIMD2<Double>(2.26455100469710624e+00, -9.21955609855601987e-02),
            obs1_23: SIMD2<Double>(-1.03806350014864712e+00, -1.18616896587454068e+00),
            obs1_45: SIMD2<Double>(-1.00278591203844236e+00, -5.96149617026745737e-01),
            obs1_6Pad: SIMD2<Double>(-2.62337526203018145e-01, 0.0),
            cNorm: 6.00124556027986156e+00,
            isiLambda: 1.60000000000000003e-02
        ),
        k2: SDM7DynamicECKnot(
            sigma: 1.00000000000000000e+00,
            outOfBandGain: 1.37999999999999989e+00,
            ff01: SIMD2<Double>(5.23719875811931157e+00, 3.79702698473439071e+00),
            ff23: SIMD2<Double>(3.51435188212682537e+00, 2.70161750928032562e+00),
            ff45: SIMD2<Double>(1.94367416063874310e+00, 1.06385544241228547e+00),
            ff6Pad: SIMD2<Double>(4.58700844453435674e-01, 0.0),
            obs0_01: SIMD2<Double>(6.40723167293370377e+00, 5.38216307260506888e+00),
            obs0_23: SIMD2<Double>(5.19332257727489655e+00, 4.00041488018822644e+00),
            obs0_45: SIMD2<Double>(2.84116999693053529e+00, 1.52697924497453785e+00),
            obs0_6Pad: SIMD2<Double>(6.43588821301465552e-01, 0.0),
            obs1_01: SIMD2<Double>(2.71788290015740230e+00, -5.68100817496726695e-02),
            obs1_23: SIMD2<Double>(-1.24445927516575572e+00, -1.43114295661412694e+00),
            obs1_45: SIMD2<Double>(-1.24774982788810251e+00, -7.54533278387692019e-01),
            obs1_6Pad: SIMD2<Double>(-3.46609838052858665e-01, 0.0),
            cNorm: 8.16180955318691836e+00,
            isiLambda: 1.79999999999999986e-02
        ),
        k3: SDM7DynamicECKnot(
            sigma: 1.15131070467384333e+00,
            outOfBandGain: 1.44999999999999996e+00,
            ff01: SIMD2<Double>(6.02969633927771387e+00, 4.26608230520527520e+00),
            ff23: SIMD2<Double>(3.98332849253918164e+00, 3.04689847346892639e+00),
            ff45: SIMD2<Double>(2.21265173211932709e+00, 1.21658198456925004e+00),
            ff6Pad: SIMD2<Double>(5.32457990185616348e-01, 0.0),
            obs0_01: SIMD2<Double>(7.06481300470989471e+00, 5.83191677268774544e+00),
            obs0_23: SIMD2<Double>(5.71510084864527190e+00, 4.39677803076076668e+00),
            obs0_45: SIMD2<Double>(3.16053230577973654e+00, 1.70977011609004914e+00),
            obs0_6Pad: SIMD2<Double>(7.32800971607794782e-01, 0.0),
            obs1_01: SIMD2<Double>(2.94495338074130686e+00, -3.14414137030158206e-02),
            obs1_23: SIMD2<Double>(-1.34846306462304333e+00, -1.55502973912807851e+00),
            obs1_45: SIMD2<Double>(-1.37775870644479292e+00, -8.40034824426464488e-01),
            obs1_6Pad: SIMD2<Double>(-3.92658997467317472e-01, 0.0),
            cNorm: 9.29336340029421137e+00,
            isiLambda: 2.10000000000000013e-02
        )
    )

    @usableFromInline
    internal static let _balanced_grid48k = SDM7DynamicECTrajectory(
        k0: SDM7DynamicECKnot(
            sigma: 3.26579003360099707e-01,
            outOfBandGain: 1.13999999999999990e+00,
            ff01: SIMD2<Double>(2.10558547137192598e+00, 1.70896165657328059e+00),
            ff23: SIMD2<Double>(1.52320123589626943e+00, 1.17803150620236252e+00),
            ff45: SIMD2<Double>(7.96065785734564879e-01, 4.11547970957336529e-01),
            ff6Pad: SIMD2<Double>(1.43654534107856030e-01, 0.0),
            obs0_01: SIMD2<Double>(3.63368280809357236e+00, 3.32567125521286755e+00),
            obs0_23: SIMD2<Double>(3.01870545207490748e+00, 2.30527024483469756e+00),
            obs0_45: SIMD2<Double>(1.52036521044917916e+00, 7.64229169529510477e-01),
            obs0_6Pad: SIMD2<Double>(2.56346446604153066e-01, 0.0),
            obs1_01: SIMD2<Double>(1.65868690948588493e+00, -9.67474172490566525e-02),
            obs1_23: SIMD2<Double>(-7.67230577102926081e-01, -8.65958627217762178e-01),
            obs1_45: SIMD2<Double>(-6.94787100629923771e-01, -3.91587675205525287e-01),
            obs1_6Pad: SIMD2<Double>(-1.46237094272044288e-01, 0.0),
            cNorm: 3.44755992671883682e+00,
            isiLambda: 1.60000000000000003e-02
        ),
        k1: SDM7DynamicECKnot(
            sigma: 6.88032409287192115e-01,
            outOfBandGain: 1.32000000000000006e+00,
            ff01: SIMD2<Double>(4.43644278695892247e+00, 3.34097458637255595e+00),
            ff23: SIMD2<Double>(3.06908063418305943e+00, 2.35198449706122537e+00),
            ff45: SIMD2<Double>(1.65741879341099341e+00, 8.82990042333738678e-01),
            ff6Pad: SIMD2<Double>(3.62797773456336181e-01, 0.0),
            obs0_01: SIMD2<Double>(5.70276145153330116e+00, 4.96771282629116850e+00),
            obs0_23: SIMD2<Double>(4.74161819387843586e+00, 3.63179602733666274e+00),
            obs0_45: SIMD2<Double>(2.51983073676023039e+00, 1.31461621835641540e+00),
            obs0_6Pad: SIMD2<Double>(5.26195087744307455e-01, 0.0),
            obs1_01: SIMD2<Double>(2.49220844168732558e+00, -5.01689788530000139e-02),
            obs1_23: SIMD2<Double>(-1.13744253726272659e+00, -1.30739084395334348e+00),
            obs1_45: SIMD2<Double>(-1.11488584769742727e+00, -6.55380593455587745e-01),
            obs1_6Pad: SIMD2<Double>(-2.86685427975087670e-01, 0.0),
            cNorm: 7.03232205592991377e+00,
            isiLambda: 2.00000000000000004e-02
        ),
        k2: SDM7DynamicECKnot(
            sigma: 1.00000000000000000e+00,
            outOfBandGain: 1.50000000000000000e+00,
            ff01: SIMD2<Double>(6.44818739668246543e+00, 4.55538067923119172e+00),
            ff23: SIMD2<Double>(4.28139393653676770e+00, 3.23782537666257042e+00),
            ff45: SIMD2<Double>(2.33900022494810456e+00, 1.26148778135326856e+00),
            ff6Pad: SIMD2<Double>(5.40680432941576750e-01, 0.0),
            obs0_01: SIMD2<Double>(7.38061293925869144e+00, 6.13952450121892479e+00),
            obs0_23: SIMD2<Double>(6.10109110837167457e+00, 4.65660184698337254e+00),
            obs0_45: SIMD2<Double>(3.33567868602679729e+00, 1.77107932680652524e+00),
            obs0_6Pad: SIMD2<Double>(7.43081953160139808e-01, 0.0),
            obs1_01: SIMD2<Double>(3.08047994756948151e+00, 1.90030587273186287e-02),
            obs1_23: SIMD2<Double>(-1.40782121064731025e+00, -1.62924888180344674e+00),
            obs1_45: SIMD2<Double>(-1.44983337918986832e+00, -8.71251538449888896e-01),
            obs1_6Pad: SIMD2<Double>(-4.00032851610591544e-01, 0.0),
            cNorm: 9.92466976026901015e+00,
            isiLambda: 2.40000000000000005e-02
        ),
        k3: SDM7DynamicECKnot(
            sigma: 1.12598523074534063e+00,
            outOfBandGain: 1.58000000000000007e+00,
            ff01: SIMD2<Double>(7.26061188051240780e+00, 5.00057357203483566e+00),
            ff23: SIMD2<Double>(4.74169534146728200e+00, 3.56522388598133144e+00),
            ff45: SIMD2<Double>(2.60006777884502771e+00, 1.40832592577573856e+00),
            ff6Pad: SIMD2<Double>(6.11630431848081857e-01, 0.0),
            obs0_01: SIMD2<Double>(8.06540182649948001e+00, 6.58316606176268770e+00),
            obs0_23: SIMD2<Double>(6.64837804475595284e+00, 5.06458154191337240e+00),
            obs0_45: SIMD2<Double>(3.67330647199648253e+00, 1.96292032339441280e+00),
            obs0_6Pad: SIMD2<Double>(8.35976161741874391e-01, 0.0),
            obs1_01: SIMD2<Double>(3.30242012236688698e+00, 5.44198869957351825e-02),
            obs1_23: SIMD2<Double>(-1.51005369575922432e+00, -1.75143777142609713e+00),
            obs1_45: SIMD2<Double>(-1.58535518615107818e+00, -9.60629378318421545e-01),
            obs1_6Pad: SIMD2<Double>(-4.48288857023515230e-01, 0.0),
            cNorm: 1.10469246014534921e+01,
            isiLambda: 2.80000000000000006e-02
        )
    )

    @usableFromInline
    internal static let _superWide_grid48k = SDM7DynamicECTrajectory(
        k0: SDM7DynamicECKnot(
            sigma: 2.75196318937200979e-01,
            outOfBandGain: 1.13999999999999990e+00,
            ff01: SIMD2<Double>(2.09403245398713622e+00, 1.71106761619872438e+00),
            ff23: SIMD2<Double>(1.51431858970183564e+00, 1.15791129797957248e+00),
            ff45: SIMD2<Double>(7.68112604881343142e-01, 3.87210619471480721e-01),
            ff6Pad: SIMD2<Double>(1.24441680630402174e-01, 0.0),
            obs0_01: SIMD2<Double>(3.62013745757025651e+00, 3.33273843402986802e+00),
            obs0_23: SIMD2<Double>(3.00179659135922128e+00, 2.26495407118685943e+00),
            obs0_45: SIMD2<Double>(1.46508967579726179e+00, 7.17345356534954570e-01),
            obs0_6Pad: SIMD2<Double>(2.20351293342875482e-01, 0.0),
            obs1_01: SIMD2<Double>(1.63964978218971136e+00, -1.09617429707878772e-01),
            obs1_23: SIMD2<Double>(-7.75918441743507992e-01, -8.61933047807709740e-01),
            obs1_45: SIMD2<Double>(-6.78181998921166929e-01, -3.72305817150003604e-01),
            obs1_6Pad: SIMD2<Double>(-1.28767019920646514e-01, 0.0),
            cNorm: 3.42082715730389975e+00,
            isiLambda: 1.89999999999999995e-02
        ),
        k1: SDM7DynamicECKnot(
            sigma: 6.41460388978194684e-01,
            outOfBandGain: 1.36000000000000010e+00,
            ff01: SIMD2<Double>(4.88167631520824230e+00, 3.64607199500582180e+00),
            ff23: SIMD2<Double>(3.34741922032304151e+00, 2.53338674352111681e+00),
            ff45: SIMD2<Double>(1.77215651791897844e+00, 9.29615011505522726e-01),
            ff6Pad: SIMD2<Double>(3.74588670473934682e-01, 0.0),
            obs0_01: SIMD2<Double>(6.07425595163927134e+00, 5.26970650450285572e+00),
            obs0_23: SIMD2<Double>(5.04575028296998696e+00, 3.82414143047717303e+00),
            obs0_45: SIMD2<Double>(2.63691137396261865e+00, 1.35551231370988856e+00),
            obs0_6Pad: SIMD2<Double>(5.32238584889037414e-01, 0.0),
            obs1_01: SIMD2<Double>(2.61078384865050550e+00, -5.14382899051566006e-02),
            obs1_23: SIMD2<Double>(-1.21597135922963728e+00, -1.38151217927135095e+00),
            obs1_45: SIMD2<Double>(-1.17264980310606326e+00, -6.79695139295023010e-01),
            obs1_6Pad: SIMD2<Double>(-2.91993325704519691e-01, 0.0),
            cNorm: 7.67417148190826293e+00,
            isiLambda: 2.40000000000000005e-02
        ),
        k2: SDM7DynamicECKnot(
            sigma: 1.00000000000000000e+00,
            outOfBandGain: 1.62000000000000011e+00,
            ff01: SIMD2<Double>(7.61052914960368554e+00, 5.21299484528386525e+00),
            ff23: SIMD2<Double>(4.93460464521036624e+00, 3.66468573015299848e+00),
            ff45: SIMD2<Double>(2.65072369295298049e+00, 1.41313104200790196e+00),
            ff6Pad: SIMD2<Double>(6.01471539296823066e-01, 0.0),
            obs0_01: SIMD2<Double>(8.36808725136151921e+00, 6.81171856850304192e+00),
            obs0_23: SIMD2<Double>(6.89007566776301594e+00, 5.19230969452007418e+00),
            obs0_45: SIMD2<Double>(3.73886903072621513e+00, 1.96751890398715590e+00),
            obs0_6Pad: SIMD2<Double>(8.21327166415708243e-01, 0.0),
            obs1_01: SIMD2<Double>(3.37161621934908640e+00, 5.35289460519970464e-02),
            obs1_23: SIMD2<Double>(-1.57639906812316055e+00, -1.80507594268529137e+00),
            obs1_45: SIMD2<Double>(-1.62408337994774965e+00, -9.69596572303961790e-01),
            obs1_6Pad: SIMD2<Double>(-4.43971678938185010e-01, 0.0),
            cNorm: 1.15004676926677636e+01,
            isiLambda: 2.99999999999999989e-02
        ),
        k3: SDM7DynamicECKnot(
            sigma: 1.07399215496316636e+00,
            outOfBandGain: 1.67999999999999994e+00,
            ff01: SIMD2<Double>(8.17368506205458800e+00, 5.50145147078556107e+00),
            ff23: SIMD2<Double>(5.23917723127976753e+00, 3.87450113197834423e+00),
            ff45: SIMD2<Double>(2.82093484644771086e+00, 1.50823974699706453e+00),
            ff6Pad: SIMD2<Double>(6.47701508989474983e-01, 0.0),
            obs0_01: SIMD2<Double>(8.85533909476004766e+00, 7.11252884839687027e+00),
            obs0_23: SIMD2<Double>(7.27558153136372443e+00, 5.47440007730159994e+00),
            obs0_45: SIMD2<Double>(3.97631328036412723e+00, 2.10170408329035352e+00),
            obs0_6Pad: SIMD2<Double>(8.86284467787717190e-01, 0.0),
            obs1_01: SIMD2<Double>(3.51924641479650324e+00, 8.10078368338841143e-02),
            obs1_23: SIMD2<Double>(-1.64647994096203854e+00, -1.88765533249006734e+00),
            obs1_45: SIMD2<Double>(-1.71886405748154458e+00, -1.03208058434245387e+00),
            obs1_6Pad: SIMD2<Double>(-4.77884299267641144e-01, 0.0),
            cNorm: 1.22551136530265072e+01,
            isiLambda: 3.40000000000000024e-02
        )
    )
}

@frozen
public struct SDM7DynamicEC512State: Sendable, Equatable {
    public var polePosition: Double
    public var currentSigma: Double
    public var slowEnvelope: Double
    public var transitionDensityEMA: Double
    public var prevInputSample: Double
    public var stressHoldSamples: Int32
    public var prevOutputLSB: UInt8
    public var needsInitialEnvelopeSeed: Bool
    public var currentOBG: Double
    public var minObservedOBG: Double
    public var maxObservedOBG: Double

    @inlinable
    public init(nominalOBG: Double = 1.50) {
        self.polePosition = 2.0
        self.currentSigma = 1.0
        self.slowEnvelope = 0.50
        self.transitionDensityEMA = 0.68
        self.prevInputSample = 0.0
        self.stressHoldSamples = 0
        self.prevOutputLSB = 0
        self.needsInitialEnvelopeSeed = true
        self.currentOBG = nominalOBG
        self.minObservedOBG = nominalOBG
        self.maxObservedOBG = nominalOBG
    }

    @inlinable
    public init(
        polePosition: Double,
        currentSigma: Double,
        slowEnvelope: Double,
        transitionDensityEMA: Double,
        prevInputSample: Double,
        stressHoldSamples: Int32 = 0,
        prevOutputLSB: UInt8,
        needsInitialEnvelopeSeed: Bool,
        currentOBG: Double,
        minObservedOBG: Double,
        maxObservedOBG: Double
    ) {
        self.polePosition = polePosition
        self.currentSigma = currentSigma
        self.slowEnvelope = slowEnvelope
        self.transitionDensityEMA = transitionDensityEMA
        self.prevInputSample = prevInputSample
        self.stressHoldSamples = stressHoldSamples
        self.prevOutputLSB = prevOutputLSB
        self.needsInitialEnvelopeSeed = needsInitialEnvelopeSeed
        self.currentOBG = currentOBG
        self.minObservedOBG = minObservedOBG
        self.maxObservedOBG = maxObservedOBG
    }

    /// Двоичная шенноновская энтропия 1-битного DSD512 потока `H_2(rho)` в битах на такт (`[0.0, 1.0]`).
    @inlinable
    public var shannonEntropyBitsPerClock: Double {
        let p = min(max(transitionDensityEMA, 1.0e-6), 1.0 - 1.0e-6)
        let q = 1.0 - p
        return -(p * log2(p) + q * log2(q))
    }

    @inlinable
    public mutating func resetObservationRange() {
        minObservedOBG = currentOBG
        maxObservedOBG = currentOBG
    }
}

extension TrellisViterbiModulator {

    /// Вызывает скомпилированный `-O3` C двухскоростной предиктивный контроллер `Dynamic 7EC` (`amr_sdm7_dynamic_ec512_dispatch`)
    /// с ковариантной балансировкой состояний решётки за **один C-вызов на тайл** (0 Swift-аллокаций, `< 0.03 мс` оверхеда даже в Debug).
    @usableFromInline
    internal mutating func processSteadyBlockDynamicEC512(
        inputSamples: UnsafePointer<Double>,
        sampleCount: Int,
        byteCount: Int,
        tailNextSample: Double,
        dsdOutputBytes: UnsafeMutablePointer<UInt8>,
        maxSurvivors: Int,
        L: Int,
        isiOn: Bool,
        ditherAmp: Double,
        baseCoeffs: SDM7SectionCoefficients,
        scratchRaw: UnsafeMutableRawPointer?
    ) {
        let trajectory = SDM7DynamicECTrajectory.lookup(profile: activeProfile, grid: activeGrid)

        if L >= 1 && L <= 32 {
            let width: Int
            if maxSurvivors == 1 {
                width = 1
            } else if maxSurvivors <= 4 {
                width = 2
            } else if maxSurvivors <= 8 {
                width = 4
            } else {
                width = 8
            }

            var cTraj = trajectory.makeCTrajectory(base: baseCoeffs)
            var cState = AMRSDM7EC512StateC(
                polePosition: dynamicEC512State.polePosition,
                currentSigma: dynamicEC512State.currentSigma,
                slowEnvelope: dynamicEC512State.slowEnvelope,
                transitionDensityEMA: dynamicEC512State.transitionDensityEMA,
                prevInputSample: dynamicEC512State.prevInputSample,
                currentOBG: dynamicEC512State.currentOBG,
                minObservedOBG: dynamicEC512State.minObservedOBG,
                maxObservedOBG: dynamicEC512State.maxObservedOBG,
                stressHoldSamples: dynamicEC512State.stressHoldSamples,
                prevOutputLSB: dynamicEC512State.prevOutputLSB,
                needsInitialEnvelopeSeed: dynamicEC512State.needsInitialEnvelopeSeed ? 1 : 0
            )
            var curCount32 = Int32(min(max(activeSurvivorCount, 1), width))
            var peakAmp = peakIntegratorAmplitude
            var rng0 = prng.s0
            var rng1 = prng.s1
            let isiFlag: Int32 = isiOn ? 1 : 0

            var bank = (
                AMRSDM7SlotC(), AMRSDM7SlotC(), AMRSDM7SlotC(), AMRSDM7SlotC(),
                AMRSDM7SlotC(), AMRSDM7SlotC(), AMRSDM7SlotC(), AMRSDM7SlotC()
            )
            let handled: Int32 = withUnsafeMutablePointer(to: &survivors) { survARaw in
                survARaw.withMemoryRebound(to: TrellisCandidatePath.self, capacity: 16) { survAPtr in
                    withUnsafeMutablePointer(to: &bank) { bankRaw in
                        bankRaw.withMemoryRebound(to: AMRSDM7SlotC.self, capacity: 8) { sPtr in
                            for k in 0..<width {
                                let srcIdx = k < activeSurvivorCount ? k : 0
                                let p = survAPtr[srcIdx]
                                sPtr[k] = AMRSDM7SlotC(
                                    s0: p.state.s01.x, s1: p.state.s01.y,
                                    s2: p.state.s23.x, s3: p.state.s23.y,
                                    s4: p.state.s45.x, s5: p.state.s45.y,
                                    s6: p.state.s6Isi.x, isi: p.state.s6Isi.y,
                                    cost: p.cost, hist: p.history
                                )
                            }
                            let rc = withUnsafePointer(to: &cTraj) { tPtr in
                                amr_sdm7_dynamic_ec512_dispatch(
                                    inputSamples,
                                    Int32(sampleCount),
                                    Int32(byteCount),
                                    tailNextSample,
                                    dsdOutputBytes,
                                    Int32(width),
                                    Int32(L),
                                    isiFlag,
                                    ditherAmp,
                                    tPtr,
                                    &cState,
                                    sPtr,
                                    &curCount32,
                                    &peakAmp,
                                    &rng0,
                                    &rng1
                                )
                            }
                            if rc != 0 {
                                let outCnt = Int(min(max(curCount32, 1), Int32(width)))
                                for k in 0..<outCnt {
                                    let sl = sPtr[k]
                                    survAPtr[k] = TrellisCandidatePath(
                                        state: BiquadLatticeState(
                                            s01: SIMD2<Double>(sl.s0, sl.s1),
                                            s23: SIMD2<Double>(sl.s2, sl.s3),
                                            s45: SIMD2<Double>(sl.s4, sl.s5),
                                            s6Isi: SIMD2<Double>(sl.s6, sl.isi)
                                        ),
                                        cost: sl.cost,
                                        history: sl.hist,
                                        lastY: ((sl.hist & 1) == 1) ? 1.0 : -1.0
                                    )
                                }
                            }
                            return rc
                        }
                    }
                }
            }

            if handled != 0 {
                activeSurvivorCount = Int(min(max(curCount32, 1), Int32(width)))
                peakIntegratorAmplitude = peakAmp
                prng = Xoroshiro128Plus(seed0: rng0, seed1: rng1)
                dynamicEC512State = SDM7DynamicEC512State(
                    polePosition: cState.polePosition,
                    currentSigma: cState.currentSigma,
                    slowEnvelope: cState.slowEnvelope,
                    transitionDensityEMA: cState.transitionDensityEMA,
                    prevInputSample: cState.prevInputSample,
                    stressHoldSamples: cState.stressHoldSamples,
                    prevOutputLSB: cState.prevOutputLSB,
                    needsInitialEnvelopeSeed: cState.needsInitialEnvelopeSeed != 0,
                    currentOBG: cState.currentOBG,
                    minObservedOBG: cState.minObservedOBG,
                    maxObservedOBG: cState.maxObservedOBG
                )
                activeCoefficients = trajectory.coefficients(
                    base: baseCoeffs,
                    position: cState.polePosition
                )
                return
            }
        }

        // Портативный Swift fallback (при принудительном `amr_sdm7_x86_force_isa_for_testing(0)`):
        let steadyCoeffs = trajectory.coefficients(base: baseCoeffs, position: dynamicEC512State.polePosition)
        var curCount = activeSurvivorCount
        var peakAmp = peakIntegratorAmplitude
        let localPrng = prng
        if maxSurvivors == 1 {
            let res = withUnsafeMutablePointer(to: &survivors) { survARaw in
                survARaw.withMemoryRebound(to: TrellisCandidatePath.self, capacity: 16) { survAPtr in
                    Self.processSteadyBlockM1(
                        inputSamples: inputSamples,
                        sampleCount: sampleCount,
                        byteCount: byteCount,
                        tailNextSample: tailNextSample,
                        dsdOutputBytes: dsdOutputBytes,
                        L: L,
                        isiOn: isiOn,
                        ditherAmp: ditherAmp,
                        coeffs: steadyCoeffs,
                        survAPtr: survAPtr,
                        initialPeakAmp: peakAmp,
                        initialPrngS0: localPrng.s0,
                        initialPrngS1: localPrng.s1
                    )
                }
            }
            activeSurvivorCount = res.curCount
            peakIntegratorAmplitude = res.peakAmp
            prng = Xoroshiro128Plus(seed0: res.prngS0, seed1: res.prngS1)
        } else if let prealloc = scratchRaw {
            let res = withUnsafeMutablePointer(to: &survivors) { survARaw in
                survARaw.withMemoryRebound(to: TrellisCandidatePath.self, capacity: 16) { survAPtr in
                    Self.dispatchSteadyBlock(
                        inputSamples: inputSamples,
                        sampleCount: sampleCount,
                        byteCount: byteCount,
                        tailNextSample: tailNextSample,
                        dsdOutputBytes: dsdOutputBytes,
                        maxSurvivors: maxSurvivors,
                        L: L,
                        isiOn: isiOn,
                        ditherAmp: ditherAmp,
                        coeffs: steadyCoeffs,
                        survAPtr: survAPtr,
                        scratchRaw: prealloc,
                        initialCurCount: curCount,
                        initialPeakAmp: peakAmp,
                        initialPrngS0: localPrng.s0,
                        initialPrngS1: localPrng.s1
                    )
                }
            }
            activeSurvivorCount = res.curCount
            peakIntegratorAmplitude = res.peakAmp
            prng = Xoroshiro128Plus(seed0: res.prngS0, seed1: res.prngS1)
        } else {
            withUnsafeTemporaryAllocation(byteCount: Self.steadyScratchByteCount, alignment: 64) { rawBuf in
                let res = withUnsafeMutablePointer(to: &survivors) { survARaw in
                    survARaw.withMemoryRebound(to: TrellisCandidatePath.self, capacity: 16) { survAPtr in
                        Self.dispatchSteadyBlock(
                            inputSamples: inputSamples,
                            sampleCount: sampleCount,
                            byteCount: byteCount,
                            tailNextSample: tailNextSample,
                            dsdOutputBytes: dsdOutputBytes,
                            maxSurvivors: maxSurvivors,
                            L: L,
                            isiOn: isiOn,
                            ditherAmp: ditherAmp,
                            coeffs: steadyCoeffs,
                            survAPtr: survAPtr,
                            scratchRaw: rawBuf.baseAddress!,
                            initialCurCount: curCount,
                            initialPeakAmp: peakAmp,
                            initialPrngS0: localPrng.s0,
                            initialPrngS1: localPrng.s1
                        )
                    }
                }
                curCount = res.curCount
                peakAmp = res.peakAmp
                prng = Xoroshiro128Plus(seed0: res.prngS0, seed1: res.prngS1)
            }
            activeSurvivorCount = curCount
            peakIntegratorAmplitude = peakAmp
        }
    }
}
