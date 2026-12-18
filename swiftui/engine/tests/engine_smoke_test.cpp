#include "audacity_engine.h"

#include <rapidjson/document.h>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <iostream>
#include <map>
#include <string>
#include <vector>

#define CHECK(cond) do { \
    if (!(cond)) { \
        std::cerr << "[FAIL] Line " << __LINE__ << ": " #cond \
                  << " | last_error=" << au_engine_last_error() << std::endl; \
        return 1; \
    } \
} while (0)

static rapidjson::Document parseAndFree(char* raw) {
    if (!raw) { std::cerr << "NULL JSON" << std::endl; std::abort(); }
    rapidjson::Document d;
    d.Parse(raw);
    if (d.HasParseError()) {
        std::cerr << "JSON parse error on: " << raw << std::endl;
        std::abort();
    }
    au_engine_free_string(raw);
    return d;
}

#ifndef AU4_DEFAULT_SHARE_DIR
#define AU4_DEFAULT_SHARE_DIR "../../../share"
#endif

int main(int argc, char** argv) {
    const char* resDir = (argc > 1) ? argv[1] : AU4_DEFAULT_SHARE_DIR;
    std::cout << "[TEST] Initializing AudacityEngine with resources: " << resDir << std::endl;
    CHECK(au_engine_abi_version() == 1);
    CHECK(au_engine_init(resDir));

    // 1. Devices
    auto devs = parseAndFree(au_devices_list_json());
    std::cout << "[TEST] Audio Outputs: " << devs["outputs"].Size()
              << ", Inputs: " << devs["inputs"].Size() << std::endl;

    // 2. Effects inventory
    auto fxList = parseAndFree(au_effects_list_json());
    std::map<std::string, int> byFamily;
    for (auto& v : fxList.GetArray()) {
        byFamily[v["family"].GetString()]++;
    }
    std::cout << "[TEST] Total Registered Effects/Plugins: " << fxList.Size() << std::endl;
    for (auto& [fam, cnt] : byFamily) {
        std::cout << "  - " << fam << ": " << cnt << std::endl;
    }
    CHECK(byFamily["Audacity"] >= 30);
    CHECK(byFamily["Nyquist"] >= 20);

    // 3. Export formats
    auto fmts = parseAndFree(au_export_formats_json());
    std::cout << "[TEST] Export Formats (" << fmts.Size() << "): ";
    for (auto& f : fmts.GetArray()) std::cout << f["formatId"].GetString() << " ";
    std::cout << std::endl;
    CHECK(fmts.Size() >= 5);

    // 4. Create Multitrack tracks & generate real audio
    int64_t t1 = au_track_add_wave("Lead Synth", 2, 48000.0);
    CHECK(t1 >= 0);
    CHECK(au_track_set_selected(t1, true));
    CHECK(au_effect_apply("builtin:Tone", 0.0, 4.0, -1.0, -1.0, nullptr));

    int64_t t2 = au_track_add_wave("Ambience Bed", 2, 48000.0);
    CHECK(t2 >= 0);
    CHECK(au_track_set_selected(t1, false));
    CHECK(au_track_set_selected(t2, true));
    CHECK(au_effect_apply("builtin:Noise", 0.0, 4.0, -1.0, -1.0, nullptr));

    auto snap = parseAndFree(au_state_snapshot_json());
    CHECK(snap["tracks"].Size() == 2);
    CHECK(snap["tracks"][0]["clips"].Size() == 1);
    int64_t clip1Id = snap["tracks"][0]["clips"][0]["id"].GetInt64();
    std::cout << "[TEST] Generated 2 stereo tracks, clip1 id=" << clip1Id << std::endl;

    // 5. Multitrack editing: Razor split, trim, slip, fade, crossfade, stretch, pitch, envelope
    CHECK(au_clip_split_at(t1, 2.0));
    auto snap2 = parseAndFree(au_state_snapshot_json());
    CHECK(snap2["tracks"][0]["clips"].Size() == 2);
    int64_t leftClip = snap2["tracks"][0]["clips"][0]["id"].GetInt64();
    int64_t rightClip = snap2["tracks"][0]["clips"][1]["id"].GetInt64();
    CHECK(au_clip_trim_left(t1, rightClip, 2.2));
    CHECK(au_clip_slip(t1, rightClip, 0.1));
    CHECK(au_clip_apply_fade_in(t1, leftClip, 0.25, 1));
    CHECK(au_clip_apply_fade_out(t1, rightClip, 0.25, 2));
    CHECK(au_clip_set_stretch_ratio(t1, rightClip, 1.1));
    CHECK(au_clip_set_pitch_cents(t1, rightClip, 200));
    CHECK(au_envelope_set_point(t1, leftClip, 1.0, 0.5));
    float envCurve[16]{};
    CHECK(au_envelope_sample_curve(t1, leftClip, 0.0, 2.0, envCurve, 16));
    CHECK(au_clip_move(t1, rightClip, 2.0, t1));
    CHECK(au_clip_crossfade(t1, 1.8, 2.2, true));
    std::cout << "[TEST] Multitrack clip ops (razor/trim/slip/fade/stretch/pitch/envelope/crossfade) PASSED" << std::endl;

    // 6. Labels / Markers
    int64_t lblTrack = au_track_add_label("Markers");
    CHECK(lblTrack >= 0);
    int64_t lblId = au_label_add(lblTrack, 1.0, 2.5, "Chorus");
    CHECK(lblId >= 0);

    // 7. Realtime Effects Rack (Track + Master Bus)
    int64_t slot0 = au_rtfx_add(t1, "builtin:Reverb");
    CHECK(slot0 >= 0);
    auto rtParams = parseAndFree(au_rtfx_get_params_json(t1, 0));
    CHECK(rtParams["params"].Size() > 0);
    CHECK(au_rtfx_set_params_json(t1, 0, "{\"RoomSize\":85.0}"));
    CHECK(au_rtfx_set_slot_active(t1, 0, false));
    int64_t masterSlot = au_rtfx_add(-1, "builtin:Limiter");
    CHECK(masterSlot >= 0);
    std::cout << "[TEST] Realtime Effects Rack (Track Reverb + Master Limiter) PASSED" << std::endl;

    // 8. Destructive effects + Noise Reduction + Nyquist Prompt
    CHECK(au_track_set_selected(t1, false));
    CHECK(au_track_set_selected(t2, true));
    CHECK(au_noise_reduction_capture_profile(0.0, 0.5));
    CHECK(au_noise_reduction_has_profile());
    CHECK(au_effect_apply("builtin:Noise Reduction", 0.5, 3.5, -1.0, -1.0, nullptr));
    CHECK(au_effect_apply("builtin:Reverb", 0.0, 2.0, -1.0, -1.0, nullptr));
    auto nyqRes = parseAndFree(au_nyquist_run_prompt("(mult *track* 0.8)", 0.0, 1.0, -1.0, -1.0));
    std::cout << "[TEST] Nyquist Prompt ok=" << nyqRes["ok"].GetBool() << " err=" << nyqRes["error"].GetString() << std::endl;
    CHECK(nyqRes["ok"].GetBool());

    // 9. Waveform peaks + STFT Spectrogram + Plot Spectrum + Contrast
    auto snap3 = parseAndFree(au_state_snapshot_json());
    int64_t curClipId = snap3["tracks"][0]["clips"][0]["id"].GetInt64();
    std::vector<float> peaks(64 * 3, 0.0f);
    CHECK(au_waveform_get_peaks(t1, curClipId, 0, 0.0, 2.0, 64, peaks.data()));
    float maxPeak = 0.0f;
    for (int i = 0; i < 64; ++i) maxPeak = std::max(maxPeak, std::abs(peaks[i * 3 + 1]));
    std::cout << "[TEST] Waveform maxPeak=" << maxPeak << std::endl;
    CHECK(maxPeak > 0.05f);

    std::vector<float> spec(64 * 32, 0.0f);
    CHECK(au_spectrogram_compute(t1, curClipId, 0, 0.0, 2.0, 64, 32, 1024, 3, 1, 20.0f, 20000.0f, -90.0f, 0.0f, spec.data()));
    float maxSpec = 0.0f;
    for (float v : spec) maxSpec = std::max(maxSpec, v);
    std::cout << "[TEST] Spectrogram maxNorm=" << maxSpec << std::endl;
    CHECK(maxSpec > 0.1f);

    auto plot = parseAndFree(au_analyze_spectrum_json(0.0, 2.0, 2048, 3));
    CHECK(plot["freqs"].Size() > 100);
    auto contrast = parseAndFree(au_analyze_contrast_json(0.0, 1.0, 1.0, 2.0));
    CHECK(contrast.HasMember("diffDb"));

    // 10. Export WAV + Save/Reopen .aup3 + Undo/Redo + Re-import exported WAV
    std::string tmpWav = "/tmp/audacity_studio_smoke_test.wav";
    std::string tmpProj = "/tmp/audacity_studio_smoke_test.aup3";
    std::remove(tmpWav.c_str());
    std::remove(tmpProj.c_str());
    CHECK(au_export_audio(tmpWav.c_str(), "WAV", 48000.0, 2, false, 0.0, 0.0, nullptr));
    CHECK(au_import_file(tmpWav.c_str(), -1, 0.0));
    CHECK(au_project_save_as(tmpProj.c_str()));
    CHECK(au_history_undo());
    CHECK(au_history_redo());
    CHECK(au_project_open(tmpProj.c_str()));
    std::remove(tmpWav.c_str());
    std::remove(tmpProj.c_str());

    std::cout << "[TEST] ALL AUDACITY ENGINE SMOKE TESTS PASSED!" << std::endl;
    au_engine_shutdown();
    return 0;
}
