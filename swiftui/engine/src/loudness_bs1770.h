#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <deque>
#include <vector>

namespace au_studio {

// ============================================================================
// ITU-R BS.1770-4 / EBU R128 Loudness (M / S / I / LRA) & 4x True Peak (dBTP)
// Exact sample-rate-adaptive K-weighting biquads + 48-tap 4x polyphase FIR.
// ============================================================================

struct LoudnessMetrics {
    float momentaryLufs  = -70.0f; // 400 ms sliding window
    float shortTermLufs  = -70.0f; // 3.0 s sliding window
    float integratedLufs = -70.0f; // Dual-gated ITU-R BS.1770-4 integrated loudness
    float loudnessRange  = 0.0f;   // EBU Tech 3342 LRA (LU)
    float truePeakL      = -120.0f;
    float truePeakR      = -120.0f;
    float truePeakMax    = -120.0f;
    float samplePeakMax  = -120.0f;
    float momentaryMax   = -70.0f;
    float shortTermMax   = -70.0f;
    bool  hasSignal      = false;
};

class LoudnessMeterBS1770 {
public:
    static constexpr double kPi = 3.14159265358979323846;
    static constexpr int kSubBlocksMomentary = 4;   // 4 * 100ms = 400ms
    static constexpr int kSubBlocksShortTerm = 30;  // 30 * 100ms = 3.0s
    static constexpr int kOversampleTapsPerPhase = 12;

    explicit LoudnessMeterBS1770(double sampleRate = 48000.0) {
        initTruePeakKernel();
        reset(sampleRate);
    }

    void reset(double sampleRate) {
        m_sampleRate = (sampleRate >= 8000.0 && sampleRate <= 384000.0) ? sampleRate : 48000.0;
        m_subBlockFrames = std::max<size_t>(1, static_cast<size_t>(std::llround(m_sampleRate * 0.1)));
        designKWeighting(m_sampleRate);

        for (int ch = 0; ch < 2; ++ch) {
            m_stage1[ch].reset();
            m_stage2[ch].reset();
            m_tpHistory[ch].fill(0.0f);
        }
        m_tpWriteIdx = 0;
        m_subBlockCount = 0;
        m_subAccL = 0.0;
        m_subAccR = 0.0;
        m_recentSubBlocks.clear();
        m_gated400msEnergies.clear();
        m_gated3sEnergies.clear();

        m_truePeakLinL = 0.0f;
        m_truePeakLinR = 0.0f;
        m_samplePeakLin = 0.0f;
        m_momentaryLufs = -70.0f;
        m_shortTermLufs = -70.0f;
        m_momentaryMax  = -70.0f;
        m_shortTermMax  = -70.0f;
        m_integratedLufs = -70.0f;
        m_loudnessRange = 0.0f;
        m_hasSignal = false;
        m_integratedDirty = false;
    }

    double sampleRate() const noexcept { return m_sampleRate; }

    void processStereo(const float* left, const float* right, size_t frames) {
        if (!left || frames == 0) return;
        const bool hasRight = (right != nullptr);

        for (size_t i = 0; i < frames; ++i) {
            const float inL = left[i];
            const float inR = hasRight ? right[i] : inL;

            const float absL = std::abs(inL);
            const float absR = std::abs(inR);
            if (absL > m_samplePeakLin) m_samplePeakLin = absL;
            if (absR > m_samplePeakLin) m_samplePeakLin = absR;

            // 4x Oversampled True Peak (BS.1770-4 Annex 2)
            updateTruePeakChannel(0, inL, m_truePeakLinL);
            if (hasRight) {
                updateTruePeakChannel(1, inR, m_truePeakLinR);
            } else if (m_truePeakLinL > m_truePeakLinR) {
                m_truePeakLinR = m_truePeakLinL;
            }
            m_tpWriteIdx = (m_tpWriteIdx + 1) % kOversampleTapsPerPhase;

            // K-Weighting biquad cascade (Stage 1 Pre-filter -> Stage 2 RLB High-pass)
            const double yL = m_stage2[0].process(m_stage1[0].process(static_cast<double>(inL)));
            const double yR = hasRight
                ? m_stage2[1].process(m_stage1[1].process(static_cast<double>(inR)))
                : yL;

            m_subAccL += yL * yL;
            m_subAccR += yR * yR;
            ++m_subBlockCount;

            if (m_subBlockCount >= m_subBlockFrames) {
                commitSubBlock(m_subAccL / static_cast<double>(m_subBlockFrames),
                               m_subAccR / static_cast<double>(m_subBlockFrames));
                m_subAccL = 0.0;
                m_subAccR = 0.0;
                m_subBlockCount = 0;
            }
        }
    }

    // Flush trailing audio for short clips (< 400ms) in offline analysis
    void finishOffline() {
        if (m_subBlockCount > 0 && m_recentSubBlocks.empty()) {
            const double denom = static_cast<double>(m_subBlockCount);
            const double eSum = (m_subAccL + m_subAccR) / denom;
            if (eSum > 1e-12) {
                const float lufs = energyToLufs(eSum);
                m_momentaryLufs = lufs;
                m_shortTermLufs = lufs;
                m_momentaryMax = std::max(m_momentaryMax, lufs);
                m_shortTermMax = std::max(m_shortTermMax, lufs);
                if (lufs > -70.0f) {
                    m_gated400msEnergies.push_back(eSum);
                    m_hasSignal = true;
                    m_integratedDirty = true;
                }
            }
        }
        recomputeIntegratedIfNeeded();
    }

    LoudnessMetrics metrics() {
        recomputeIntegratedIfNeeded();
        LoudnessMetrics out;
        out.momentaryLufs  = m_momentaryLufs;
        out.shortTermLufs  = m_shortTermLufs;
        out.integratedLufs = m_integratedLufs;
        out.loudnessRange  = m_loudnessRange;
        out.truePeakL      = linearToDbTp(m_truePeakLinL);
        out.truePeakR      = linearToDbTp(m_truePeakLinR);
        out.truePeakMax    = std::max(out.truePeakL, out.truePeakR);
        out.samplePeakMax  = linearToDbTp(m_samplePeakLin);
        out.momentaryMax   = m_momentaryMax;
        out.shortTermMax   = m_shortTermMax;
        out.hasSignal      = m_hasSignal;
        return out;
    }

private:
    struct Biquad {
        double b0 = 1.0, b1 = 0.0, b2 = 0.0;
        double a1 = 0.0, a2 = 0.0;
        double z1 = 0.0, z2 = 0.0;

        void reset() noexcept { z1 = 0.0; z2 = 0.0; }

        double process(double x) noexcept {
            const double y = b0 * x + z1;
            z1 = b1 * x - a1 * y + z2;
            z2 = b2 * x - a2 * y;
            return y;
        }
    };

    static float energyToLufs(double zSum) noexcept {
        if (zSum <= 1e-10) return -70.0f;
        const double lufs = -0.691 + 10.0 * std::log10(zSum);
        return static_cast<float>(std::max(-70.0, lufs));
    }

    static float linearToDbTp(float lin) noexcept {
        if (lin <= 1e-6f) return -120.0f;
        return 20.0f * std::log10(lin);
    }

    void designKWeighting(double fs) {
        // Stage 1: Acoustic head-model high-shelf (ITU-R BS.1770-4, analytical for any fs)
        const double f0_s1 = 1681.974450955533;
        const double G_s1  = 3.999843853973347;
        const double Q_s1  = 0.7071752369554196;
        const double K1    = std::tan(kPi * f0_s1 / fs);
        const double Vh    = std::pow(10.0, G_s1 / 20.0);
        const double Vb    = std::pow(Vh, 0.4996667741545416);
        const double a0_1  = 1.0 + K1 / Q_s1 + K1 * K1;

        Biquad s1;
        s1.b0 = (Vh + Vb * K1 / Q_s1 + K1 * K1) / a0_1;
        s1.b1 = 2.0 * (K1 * K1 - Vh) / a0_1;
        s1.b2 = (Vh - Vb * K1 / Q_s1 + K1 * K1) / a0_1;
        s1.a1 = 2.0 * (K1 * K1 - 1.0) / a0_1;
        s1.a2 = (1.0 - K1 / Q_s1 + K1 * K1) / a0_1;

        // Stage 2: RLB high-pass weighting filter (ITU-R BS.1770-4, analytical for any fs)
        const double f0_s2 = 38.13547087602444;
        const double Q_s2  = 0.5003270373238773;
        const double K2    = std::tan(kPi * f0_s2 / fs);
        const double a0_2  = 1.0 + K2 / Q_s2 + K2 * K2;

        Biquad s2;
        s2.b0 = 1.0;
        s2.b1 = -2.0;
        s2.b2 = 1.0;
        s2.a1 = 2.0 * (K2 * K2 - 1.0) / a0_2;
        s2.a2 = (1.0 - K2 / Q_s2 + K2 * K2) / a0_2;

        m_stage1[0] = m_stage1[1] = s1;
        m_stage2[0] = m_stage2[1] = s2;
    }

    void initTruePeakKernel() {
        // 48-tap Blackman-Harris windowed sinc split into 4 polyphase branches (12 taps each)
        constexpr int N = 4 * kOversampleTapsPerPhase; // 48
        constexpr double center = (N - 1) * 0.5;
        std::array<double, N> h{};
        for (int n = 0; n < N; ++n) {
            const double x = (static_cast<double>(n) - center) * 0.25;
            const double sinc = (std::abs(x) < 1e-12) ? 1.0 : std::sin(kPi * x) / (kPi * x);
            const double wPos = static_cast<double>(n) / static_cast<double>(N - 1);
            const double win = 0.35875
                             - 0.48829 * std::cos(2.0 * kPi * wPos)
                             + 0.14128 * std::cos(4.0 * kPi * wPos)
                             - 0.01168 * std::cos(6.0 * kPi * wPos);
            h[static_cast<size_t>(n)] = sinc * win;
        }
        for (int phase = 0; phase < 4; ++phase) {
            double sum = 0.0;
            for (int t = 0; t < kOversampleTapsPerPhase; ++t) {
                sum += h[static_cast<size_t>(t * 4 + phase)];
            }
            const double invSum = (std::abs(sum) > 1e-12) ? (1.0 / sum) : 1.0;
            for (int t = 0; t < kOversampleTapsPerPhase; ++t) {
                m_tpKernel[static_cast<size_t>(phase)][static_cast<size_t>(t)] =
                    static_cast<float>(h[static_cast<size_t>(t * 4 + phase)] * invSum);
            }
        }
    }

    inline void updateTruePeakChannel(int ch, float sample, float& peakOut) noexcept {
        auto& hist = m_tpHistory[static_cast<size_t>(ch)];
        hist[m_tpWriteIdx] = sample;

        const float absIn = std::abs(sample);
        if (absIn > peakOut) peakOut = absIn;

        // Evaluate all 4 oversampled phases
        for (int phase = 0; phase < 4; ++phase) {
            const auto& coeffs = m_tpKernel[static_cast<size_t>(phase)];
            float acc = 0.0f;
            size_t idx = m_tpWriteIdx;
            for (int t = 0; t < kOversampleTapsPerPhase; ++t) {
                acc += coeffs[static_cast<size_t>(t)] * hist[idx];
                idx = (idx == 0) ? (kOversampleTapsPerPhase - 1) : (idx - 1);
            }
            const float a = std::abs(acc);
            if (a > peakOut) peakOut = a;
        }
    }

    void commitSubBlock(double meanSqL, double meanSqR) {
        const double subEnergy = meanSqL + meanSqR; // Stereo channel weight = 1.0 each
        m_recentSubBlocks.push_back(subEnergy);
        while (m_recentSubBlocks.size() > static_cast<size_t>(kSubBlocksShortTerm)) {
            m_recentSubBlocks.pop_front();
        }

        // Momentary (400 ms = 4 x 100ms sub-blocks)
        if (m_recentSubBlocks.size() >= static_cast<size_t>(kSubBlocksMomentary)) {
            double sumM = 0.0;
            const size_t n = m_recentSubBlocks.size();
            for (size_t i = n - kSubBlocksMomentary; i < n; ++i) sumM += m_recentSubBlocks[i];
            const double zM = sumM / static_cast<double>(kSubBlocksMomentary);
            m_momentaryLufs = energyToLufs(zM);
            if (m_momentaryLufs > m_momentaryMax) m_momentaryMax = m_momentaryLufs;

            // BS.1770-4 absolute gate (-70 LUFS)
            if (m_momentaryLufs > -70.0f) {
                // Cap live history at ~3 hours (108,000 blocks) to bound memory in long sessions
                if (m_gated400msEnergies.size() < 108000) {
                    m_gated400msEnergies.push_back(zM);
                }
                m_hasSignal = true;
                m_integratedDirty = true;
            }
        }

        // Short-Term (3.0 s = 30 x 100ms sub-blocks)
        if (m_recentSubBlocks.size() >= static_cast<size_t>(kSubBlocksShortTerm)) {
            double sumS = 0.0;
            for (double v : m_recentSubBlocks) sumS += v;
            const double zS = sumS / static_cast<double>(kSubBlocksShortTerm);
            m_shortTermLufs = energyToLufs(zS);
            if (m_shortTermLufs > m_shortTermMax) m_shortTermMax = m_shortTermLufs;

            if (m_shortTermLufs > -70.0f && m_gated3sEnergies.size() < 108000) {
                m_gated3sEnergies.push_back(zS);
                m_integratedDirty = true;
            }
        }
    }

    void recomputeIntegratedIfNeeded() {
        if (!m_integratedDirty) return;
        m_integratedDirty = false;

        // 1. BS.1770-4 Integrated Loudness (Absolute -70 LUFS + Relative -10 LU gate)
        if (!m_gated400msEnergies.empty()) {
            double absSum = 0.0;
            for (double z : m_gated400msEnergies) absSum += z;
            const double zAbsMean = absSum / static_cast<double>(m_gated400msEnergies.size());
            const double relGateEnergy = zAbsMean * 0.1; // -10 LU == factor of 10^(-10/10) = 0.1

            double relSum = 0.0;
            size_t relCount = 0;
            for (double z : m_gated400msEnergies) {
                if (z > relGateEnergy) {
                    relSum += z;
                    ++relCount;
                }
            }
            if (relCount > 0) {
                m_integratedLufs = energyToLufs(relSum / static_cast<double>(relCount));
            } else {
                m_integratedLufs = energyToLufs(zAbsMean);
            }
        }

        // 2. EBU Tech 3342 Loudness Range (LRA): -70 LUFS absolute + -20 LU relative, P95 - P10
        if (m_gated3sEnergies.size() >= 2) {
            double absSum = 0.0;
            for (double z : m_gated3sEnergies) absSum += z;
            const double zAbsMean = absSum / static_cast<double>(m_gated3sEnergies.size());
            const double relGate = zAbsMean * 0.01; // -20 LU == factor 0.01

            std::vector<float> lufsVals;
            lufsVals.reserve(m_gated3sEnergies.size());
            for (double z : m_gated3sEnergies) {
                if (z > relGate) {
                    lufsVals.push_back(energyToLufs(z));
                }
            }
            if (lufsVals.size() >= 2) {
                std::sort(lufsVals.begin(), lufsVals.end());
                const size_t n = lufsVals.size();
                const size_t i10 = static_cast<size_t>(std::floor(0.10 * static_cast<double>(n - 1)));
                const size_t i95 = static_cast<size_t>(std::floor(0.95 * static_cast<double>(n - 1)));
                m_loudnessRange = std::max(0.0f, lufsVals[i95] - lufsVals[i10]);
            }
        }
    }

    double m_sampleRate = 48000.0;
    size_t m_subBlockFrames = 4800;

    Biquad m_stage1[2];
    Biquad m_stage2[2];

    std::array<std::array<float, kOversampleTapsPerPhase>, 4> m_tpKernel{};
    std::array<std::array<float, kOversampleTapsPerPhase>, 2> m_tpHistory{};
    size_t m_tpWriteIdx = 0;

    size_t m_subBlockCount = 0;
    double m_subAccL = 0.0;
    double m_subAccR = 0.0;
    std::deque<double> m_recentSubBlocks;
    std::vector<double> m_gated400msEnergies;
    std::vector<double> m_gated3sEnergies;

    float m_truePeakLinL = 0.0f;
    float m_truePeakLinR = 0.0f;
    float m_samplePeakLin = 0.0f;
    float m_momentaryLufs = -70.0f;
    float m_shortTermLufs = -70.0f;
    float m_momentaryMax  = -70.0f;
    float m_shortTermMax  = -70.0f;
    float m_integratedLufs = -70.0f;
    float m_loudnessRange = 0.0f;
    bool  m_hasSignal = false;
    bool  m_integratedDirty = false;
};

} // namespace au_studio
