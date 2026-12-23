#include <metal_stdlib>
using namespace metal;

// ============================================================================
// Apple Pro 120fps GPU Waveform Shader (Logic Pro / Final Cut Pro Craft)
// - Neutral dark backdrop (no muddy tinted vignette)
// - Screen-space derivative pixel-aware AA (crisp at every lane height & Retina DPI)
// - True silence (no artificial minimum bar thickness)
// - Restrained dual-layer Peak + brighter RMS core (zero neon crest bloom)
// ============================================================================

struct WaveformUniforms {
    float4 peakColor;
    float4 rmsColor;
    float4 bgColor;
    float4 zeroLineColor;
    uint   columnCount;
    float  gainScale;
    float  fadeInFrac;
    float  fadeOutFrac;
    float  previewStart;
    float  previewEnd;
    float  previewGain;
};

struct QuadOut {
    float4 position [[position]];
    float2 uv;
};

vertex QuadOut fullscreen_quad_vertex(uint vid [[vertex_id]]) {
    float2 positions[6] = {
        float2(-1.0, -1.0), float2( 1.0, -1.0), float2(-1.0,  1.0),
        float2(-1.0,  1.0), float2( 1.0, -1.0), float2( 1.0,  1.0)
    };
    float2 uvs[6] = {
        float2(0.0, 1.0), float2(1.0, 1.0), float2(0.0, 0.0),
        float2(0.0, 0.0), float2(1.0, 1.0), float2(1.0, 0.0)
    };
    QuadOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.uv = uvs[vid];
    return out;
}

fragment float4 waveform_fragment(
    QuadOut in [[stage_in]],
    device const float* peaks [[buffer(0)]],
    constant WaveformUniforms& u [[buffer(1)]]
) {
    // Clean neutral studio backdrop with ultra-subtle top-edge depth only
    float3 col = u.bgColor.rgb;
    float amp = 1.0 - 2.0 * in.uv.y; // +1 at top, 0 at center, -1 at bottom
    float pxAmp = max(0.002, abs(dfdy(amp))); // exact vertical amplitude span of 1 physical pixel!

    // Subtle -6 dB (+/-0.5) headroom guides (1px crisp)
    float distHeadroom = abs(abs(amp) - 0.5);
    float headroomLine = 1.0 - smoothstep(0.0, pxAmp * 1.15, distHeadroom);
    col = mix(col, float3(1.0), headroomLine * 0.035);

    // Crisp 1px zero-crossing axis hairline
    float zeroLine = 1.0 - smoothstep(0.0, pxAmp * 1.1, abs(amp));
    col = mix(col, u.zeroLineColor.rgb, zeroLine * 0.24);

    if (u.columnCount == 0) {
        return float4(col, 1.0);
    }

    // Horizontal sub-column interpolation
    float fx = clamp(in.uv.x, 0.0, 0.99999) * float(u.columnCount - 1);
    uint idx0 = uint(floor(fx));
    uint idx1 = min(idx0 + 1, u.columnCount - 1);
    float frac = fx - float(idx0);

    float scale = u.gainScale;
    if (in.uv.x >= u.previewStart && in.uv.x < u.previewEnd) scale *= u.previewGain;
    float mn  = mix(peaks[idx0 * 3 + 0], peaks[idx1 * 3 + 0], frac) * scale;
    float mx  = mix(peaks[idx0 * 3 + 1], peaks[idx1 * 3 + 1], frac) * scale;
    float rms = mix(peaks[idx0 * 3 + 2], peaks[idx1 * 3 + 2], frac) * scale;

    // Live fade preview curve overlay while dragging fade handles
    float fadeMul = 1.0;
    bool inFadeShade = false;
    if (u.fadeInFrac > 0.001 && in.uv.x < u.fadeInFrac) {
        float t = in.uv.x / u.fadeInFrac;
        float curve = smoothstep(0.0, 1.0, t);
        fadeMul *= curve;
        if (in.uv.y < (1.0 - curve)) inFadeShade = true;
    }
    if (u.fadeOutFrac > 0.001 && in.uv.x > (1.0 - u.fadeOutFrac)) {
        float t = (1.0 - in.uv.x) / u.fadeOutFrac;
        float curve = smoothstep(0.0, 1.0, t);
        fadeMul *= curve;
        if (in.uv.y < (1.0 - curve)) inFadeShade = true;
    }

    mn  = clamp(mn * fadeMul, -1.0, 1.0);
    mx  = clamp(mx * fadeMul, -1.0, 1.0);
    rms = clamp(rms * fadeMul, 0.0, 1.0);

    // True silence stays cleanly on the zero hairline (no artificial minimum bar thickness!)
    float peakSpan = mx - mn;
    if (peakSpan > 1e-5 || abs(mx) > 1e-5 || abs(mn) > 1e-5) {
        // Ensure real sub-pixel non-silent waveforms stay at least 1px visible
        float lo = min(mn, mx);
        float hi = max(mn, mx);
        if (hi - lo < pxAmp) {
            float mid = 0.5 * (lo + hi);
            lo = mid - pxAmp * 0.5;
            hi = mid + pxAmp * 0.5;
        }

        float aa = pxAmp * 0.9;
        float inPeak = smoothstep(lo - aa, lo + aa, amp)
                     * (1.0 - smoothstep(hi - aa, hi + aa, amp));

        // Subtle, refined vertical tone across peak body (never washed out)
        float3 peakTone = mix(u.peakColor.rgb * 0.86, u.peakColor.rgb * 1.02, 1.0 - abs(amp) * 0.45);
        col = mix(col, peakTone, inPeak * 0.88);

        // Calm brighter inner RMS core (only when RMS is clearly non-zero)
        if (rms > pxAmp * 0.5) {
            float inRms = smoothstep(-rms - aa, -rms + aa, amp)
                        * (1.0 - smoothstep(rms - aa, rms + aa, amp));
            col = mix(col, u.rmsColor.rgb, inRms * 0.40);
        }

        // Crisp crimson clip highlight only on genuine digital clipping (>= 0.998)
        if ((mx >= 0.998 && amp >= hi - pxAmp * 3.0 && amp <= hi + aa) ||
            (mn <= -0.998 && amp <= lo + pxAmp * 3.0 && amp >= lo - aa)) {
            col = mix(col, float3(0.96, 0.25, 0.24), 0.92);
        }
    }

    if (inFadeShade) {
        col = mix(col, float3(0.03, 0.03, 0.04), 0.52);
    }

    return float4(col, 1.0);
}

// ============================================================================
// GPU Spectral Frequency Display Shader (Perceptual Magma / Glacier / Mono)
// ============================================================================

struct SpectrogramUniforms {
    int   colormap;     // 0=Audition Magma, 1=Glacier Cyan, 2=Grayscale
    float contrast;
    float brightness;
    float selX0;
    float selX1;
    float selY0;
    float selY1;
    int   hasSelection;
};

static float3 auditionMagma(float t) {
    t = clamp(t, 0.0, 1.0);
    float3 c0 = float3(0.025, 0.025, 0.035);
    float3 c1 = float3(0.16, 0.05, 0.34);
    float3 c2 = float3(0.56, 0.11, 0.38);
    float3 c3 = float3(0.90, 0.36, 0.14);
    float3 c4 = float3(0.98, 0.78, 0.22);
    float3 c5 = float3(1.00, 0.97, 0.88);

    if (t < 0.20) return mix(c0, c1, t / 0.20);
    if (t < 0.42) return mix(c1, c2, (t - 0.20) / 0.22);
    if (t < 0.65) return mix(c2, c3, (t - 0.42) / 0.23);
    if (t < 0.86) return mix(c3, c4, (t - 0.65) / 0.21);
    return mix(c4, c5, (t - 0.86) / 0.14);
}

static float3 cyanThermal(float t) {
    t = clamp(t, 0.0, 1.0);
    float3 c0 = float3(0.025, 0.032, 0.045);
    float3 c1 = float3(0.06, 0.24, 0.42);
    float3 c2 = float3(0.16, 0.62, 0.78);
    float3 c3 = float3(0.86, 0.96, 1.00);
    if (t < 0.35) return mix(c0, c1, t / 0.35);
    if (t < 0.72) return mix(c1, c2, (t - 0.35) / 0.37);
    return mix(c2, c3, (t - 0.72) / 0.28);
}

fragment float4 spectrogram_fragment(
    QuadOut in [[stage_in]],
    texture2d<float, access::sample> specTex [[texture(0)]],
    constant SpectrogramUniforms& u [[buffer(0)]]
) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float2 texUV = float2(in.uv.x, 1.0 - in.uv.y);
    float val = specTex.sample(s, texUV).r;
    val = clamp((val - 0.5) * u.contrast + 0.5 + u.brightness, 0.0, 1.0);

    float3 rgb;
    if (u.colormap == 0) {
        rgb = auditionMagma(val);
    } else if (u.colormap == 1) {
        rgb = cyanThermal(val);
    } else {
        rgb = float3(val);
    }

    float freqY = 1.0 - in.uv.y;
    float pxX = max(0.0005, abs(dfdx(in.uv.x)));
    float pxY = max(0.0005, abs(dfdy(freqY)));

    // Crisp physical-pixel Spectral Marquee Selection box
    if (u.hasSelection != 0) {
        float x0 = min(u.selX0, u.selX1);
        float x1 = max(u.selX0, u.selX1);
        float y0 = min(u.selY0, u.selY1);
        float y1 = max(u.selY0, u.selY1);
        bool inside = (in.uv.x >= x0 && in.uv.x <= x1 && freqY >= y0 && freqY <= y1);
        if (inside) {
            rgb = mix(rgb, float3(0.10, 0.55, 1.0), 0.22);
            bool border = (abs(in.uv.x - x0) <= pxX * 1.5 || abs(in.uv.x - x1) <= pxX * 1.5 ||
                           abs(freqY - y0) <= pxY * 1.5 || abs(freqY - y1) <= pxY * 1.5);
            if (border) {
                rgb = float3(0.45, 0.82, 1.0);
            }
        }
    }

    return float4(rgb, 1.0);
}
