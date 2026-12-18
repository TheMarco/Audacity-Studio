#include <metal_stdlib>
using namespace metal;

// ============================================================================
// GPU 120fps Waveform Shader (Interleaved [min, max, rms] per column)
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
    float4 col = u.bgColor;
    if (u.columnCount == 0) {
        return col;
    }

    // Horizontal column lookup with sub-column linear blend for anti-aliased zoom
    float fx = clamp(in.uv.x, 0.0, 0.99999) * float(u.columnCount - 1);
    uint idx0 = uint(floor(fx));
    uint idx1 = min(idx0 + 1, u.columnCount - 1);
    float frac = fx - float(idx0);

    float mn = mix(peaks[idx0 * 3 + 0], peaks[idx1 * 3 + 0], frac) * u.gainScale;
    float mx = mix(peaks[idx0 * 3 + 1], peaks[idx1 * 3 + 1], frac) * u.gainScale;
    float rms = mix(peaks[idx0 * 3 + 2], peaks[idx1 * 3 + 2], frac) * u.gainScale;

    // Subtle fade preview scaling if handles are dragged
    float fadeMul = 1.0;
    if (u.fadeInFrac > 0.001 && in.uv.x < u.fadeInFrac) {
        fadeMul *= smoothstep(0.0, u.fadeInFrac, in.uv.x);
    }
    if (u.fadeOutFrac > 0.001 && in.uv.x > (1.0 - u.fadeOutFrac)) {
        fadeMul *= smoothstep(0.0, u.fadeOutFrac, 1.0 - in.uv.x);
    }
    mn = clamp(mn * fadeMul, -1.0, 1.0);
    mx = clamp(mx * fadeMul, -1.0, 1.0);
    rms = clamp(rms * fadeMul, 0.0, 1.0);

    // Map uv.y (0=top, 1=bottom) to audio amplitude (+1 .. -1)
    float amp = 1.0 - 2.0 * in.uv.y;

    // Ensure at least a hairline signal on silent clips
    float minBar = min(mn, -0.008);
    float maxBar = max(mx,  0.008);

    // Center zero-crossing reference line
    if (abs(amp) < 0.015) {
        col = mix(col, u.zeroLineColor, 0.65);
    }

    // Peak envelope fill with soft AA edge
    float edgeSoft = 0.022;
    float inPeak = smoothstep(minBar - edgeSoft, minBar + edgeSoft, amp)
                 * (1.0 - smoothstep(maxBar - edgeSoft, maxBar + edgeSoft, amp));

    // Inner RMS body (Adobe Audition dual-tone waveform signature!)
    float inRms = smoothstep(-rms - edgeSoft, -rms + edgeSoft, amp)
                * (1.0 - smoothstep(rms - edgeSoft, rms + edgeSoft, amp));

    col = mix(col, u.peakColor, inPeak * u.peakColor.a);
    col = mix(col, u.rmsColor,  inRms  * u.rmsColor.a);

    // Highlight clipping (> 0.99) in crisp studio crimson
    if ((mx >= 0.99 || mn <= -0.99) && inPeak > 0.4 && abs(amp) > 0.90) {
        col = mix(col, float4(1.0, 0.22, 0.25, 1.0), 0.85);
    }

    return col;
}

// ============================================================================
// GPU Adobe Audition Spectral Frequency Display Shader (Perceptual Colormaps)
// ============================================================================

struct SpectrogramUniforms {
    int   colormap;     // 0=Audition Magma, 1=Inferno, 2=Cyan-Ice, 3=Grayscale
    float contrast;
    float brightness;
    float selX0;
    float selX1;
    float selY0;        // 0=bottom (low freq), 1=top (high freq)
    float selY1;
    int   hasSelection;
};

static float3 auditionMagma(float t) {
    // Calibrated Adobe Audition Spectral Frequency Display palette:
    // Void Black -> Deep Violet -> Magenta Crimson -> Amber Orange -> Blazing Yellow-White
    t = clamp(t, 0.0, 1.0);
    float3 c0 = float3(0.02, 0.02, 0.04);
    float3 c1 = float3(0.16, 0.04, 0.32);
    float3 c2 = float3(0.56, 0.08, 0.36);
    float3 c3 = float3(0.92, 0.33, 0.12);
    float3 c4 = float3(1.00, 0.78, 0.18);
    float3 c5 = float3(1.00, 0.98, 0.86);

    if (t < 0.20) return mix(c0, c1, t / 0.20);
    if (t < 0.42) return mix(c1, c2, (t - 0.20) / 0.22);
    if (t < 0.65) return mix(c2, c3, (t - 0.42) / 0.23);
    if (t < 0.86) return mix(c3, c4, (t - 0.65) / 0.21);
    return mix(c4, c5, (t - 0.86) / 0.14);
}

static float3 cyanThermal(float t) {
    t = clamp(t, 0.0, 1.0);
    float3 c0 = float3(0.02, 0.03, 0.06);
    float3 c1 = float3(0.04, 0.24, 0.42);
    float3 c2 = float3(0.08, 0.68, 0.66);
    float3 c3 = float3(0.76, 1.00, 0.92);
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
    // Texture row y=0 is lowest frequency -> flip uv.y so low freq is at bottom, high freq at top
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

    // Subtle horizontal frequency reference gridlines
    float freqY = 1.0 - in.uv.y;
    float gridFrac = fract(freqY * 5.0);
    if (gridFrac < 0.008 || gridFrac > 0.992) {
        rgb = mix(rgb, float3(0.45, 0.52, 0.65), 0.16);
    }

    // Adobe Audition Spectral Marquee Selection box
    if (u.hasSelection != 0) {
        float x0 = min(u.selX0, u.selX1);
        float x1 = max(u.selX0, u.selX1);
        float y0 = min(u.selY0, u.selY1);
        float y1 = max(u.selY0, u.selY1);
        bool inside = (in.uv.x >= x0 && in.uv.x <= x1 && freqY >= y0 && freqY <= y1);
        if (inside) {
            rgb = mix(rgb, float3(0.0, 0.95, 0.80), 0.22);
            bool border = (abs(in.uv.x - x0) < 0.004 || abs(in.uv.x - x1) < 0.004 ||
                           abs(freqY - y0) < 0.012 || abs(freqY - y1) < 0.012);
            if (border) {
                rgb = float3(0.15, 1.0, 0.85);
            }
        }
    }

    return float4(rgb, 1.0);
}
