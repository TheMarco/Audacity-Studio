#include <metal_stdlib>
using namespace metal;

// ============================================================================
// Apple Pro 120fps GPU Waveform Shader
// Final Cut Pro / Logic Pro tinted-glass body, luminous dual-layer Peak + RMS,
// subtle dB gridlines, crisp peak crest highlight, and shaded fade triangles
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
    // Final Cut Pro / Logic Pro vertical jewel-tinted dark glass gradient
    float vGrad = 1.0 - in.uv.y;
    float3 tintBg = mix(u.bgColor.rgb, u.bgColor.rgb + u.peakColor.rgb * 0.14, vGrad * 0.85);
    // Subtle dark vignette at very bottom for depth
    tintBg *= mix(0.86, 1.04, vGrad);
    float4 col = float4(tintBg, 1.0);

    // Subtle -6 dB (+/-0.5) studio headroom hairlines
    float amp = 1.0 - 2.0 * in.uv.y;
    if (abs(abs(amp) - 0.5) < 0.008) {
        col.rgb = mix(col.rgb, float3(1.0), 0.04);
    }

    // Crisp center zero-crossing hairline
    if (abs(amp) < 0.011) {
        col = mix(col, float4(u.zeroLineColor.rgb, 1.0), 0.35);
    }

    if (u.columnCount == 0) {
        return col;
    }

    // Horizontal sub-column interpolation for smooth Retina zooming
    float fx = clamp(in.uv.x, 0.0, 0.99999) * float(u.columnCount - 1);
    uint idx0 = uint(floor(fx));
    uint idx1 = min(idx0 + 1, u.columnCount - 1);
    float frac = fx - float(idx0);

    float mn  = mix(peaks[idx0 * 3 + 0], peaks[idx1 * 3 + 0], frac) * u.gainScale;
    float mx  = mix(peaks[idx0 * 3 + 1], peaks[idx1 * 3 + 1], frac) * u.gainScale;
    float rms = mix(peaks[idx0 * 3 + 2], peaks[idx1 * 3 + 2], frac) * u.gainScale;

    // Fade preview scaling when dragging fade diamonds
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

    float minBar = min(mn, -0.006);
    float maxBar = max(mx,  0.006);

    float edgeSoft = 0.018;
    float inPeak = smoothstep(minBar - edgeSoft, minBar + edgeSoft, amp)
                 * (1.0 - smoothstep(maxBar - edgeSoft, maxBar + edgeSoft, amp));

    // Subtle luminous crest rim along peak boundary (Logic Pro high-DPI waveform sheen)
    float crest = exp(-pow(abs(amp - maxBar) / 0.032, 2.0)) + exp(-pow(abs(amp - minBar) / 0.032, 2.0));
    crest *= smoothstep(0.02, 0.08, maxBar - minBar);

    float inRms = smoothstep(-rms - edgeSoft, -rms + edgeSoft, amp)
                * (1.0 - smoothstep(rms - edgeSoft, rms + edgeSoft, amp));

    // Subtle vertical tonal modulation across the waveform body
    float3 peakGrad = mix(u.peakColor.rgb * 0.82, u.peakColor.rgb * 1.12, 1.0 - abs(amp) * 0.45);
    float3 rmsGrad  = mix(u.rmsColor.rgb * 0.92,  u.rmsColor.rgb * 1.14,  1.0 - abs(amp) * 0.5);

    col.rgb = mix(col.rgb, peakGrad, inPeak * u.peakColor.a);
    col.rgb = mix(col.rgb, rmsGrad,  inRms  * u.rmsColor.a);
    col.rgb = mix(col.rgb, min(float3(1.0), u.rmsColor.rgb + 0.22), clamp(crest * 0.38, 0.0, 0.45));

    // Clipping crest highlight (> 0.99) in Apple Pro crimson
    if ((mx >= 0.99 || mn <= -0.99) && inPeak > 0.4 && abs(amp) > 0.88) {
        col.rgb = mix(col.rgb, float3(1.0, 0.24, 0.22), 0.88);
    }

    // Subtle translucent fade curve shadow mask
    if (inFadeShade) {
        col.rgb = mix(col.rgb, float3(0.02, 0.02, 0.03), 0.52);
    }

    return col;
}

// ============================================================================
// GPU Spectral Frequency Display Shader (Perceptual Magma / Cyan / Monochrome)
// ============================================================================

struct SpectrogramUniforms {
    int   colormap;     // 0=Audition Magma, 1=Cyan Thermal, 2=Grayscale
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
    float3 c2 = float3(0.58, 0.10, 0.38);
    float3 c3 = float3(0.92, 0.36, 0.14);
    float3 c4 = float3(1.00, 0.80, 0.22);
    float3 c5 = float3(1.00, 0.98, 0.90);

    if (t < 0.20) return mix(c0, c1, t / 0.20);
    if (t < 0.42) return mix(c1, c2, (t - 0.20) / 0.22);
    if (t < 0.65) return mix(c2, c3, (t - 0.42) / 0.23);
    if (t < 0.86) return mix(c3, c4, (t - 0.65) / 0.21);
    return mix(c4, c5, (t - 0.86) / 0.14);
}

static float3 cyanThermal(float t) {
    t = clamp(t, 0.0, 1.0);
    float3 c0 = float3(0.025, 0.03, 0.04);
    float3 c1 = float3(0.05, 0.24, 0.44);
    float3 c2 = float3(0.12, 0.64, 0.84);
    float3 c3 = float3(0.84, 0.97, 1.00);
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

    // Whisper-thin horizontal frequency gridlines
    float freqY = 1.0 - in.uv.y;
    float gridFrac = fract(freqY * 5.0);
    if (gridFrac < 0.006 || gridFrac > 0.994) {
        rgb = mix(rgb, float3(1.0), 0.07);
    }

    // Spectral Marquee Selection box
    if (u.hasSelection != 0) {
        float x0 = min(u.selX0, u.selX1);
        float x1 = max(u.selX0, u.selX1);
        float y0 = min(u.selY0, u.selY1);
        float y1 = max(u.selY0, u.selY1);
        bool inside = (in.uv.x >= x0 && in.uv.x <= x1 && freqY >= y0 && freqY <= y1);
        if (inside) {
            rgb = mix(rgb, float3(0.15, 0.65, 1.0), 0.20);
            bool border = (abs(in.uv.x - x0) < 0.003 || abs(in.uv.x - x1) < 0.003 ||
                           abs(freqY - y0) < 0.010 || abs(freqY - y1) < 0.010);
            if (border) {
                rgb = float3(0.45, 0.85, 1.0);
            }
        }
    }

    return float4(rgb, 1.0);
}
