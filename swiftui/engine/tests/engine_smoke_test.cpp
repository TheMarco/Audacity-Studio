#include "audacity_engine.h"
#include "test_workspace.h"

#include <rapidjson/document.h>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <map>
#include <string>
#include <thread>
#include <vector>

#define CHECK(cond) do { \
    if (!(cond)) { \
        std::cerr << "[FAIL] Line " << __LINE__ << ": " #cond \
                  << " | last_error=" << au_engine_last_error() << std::endl; \
        au_engine_shutdown(); \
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

static AUTransportSnapshot pollFor(int ms) {
    AUTransportSnapshot snap{};
    auto end = std::chrono::steady_clock::now() + std::chrono::milliseconds(ms);
    while (std::chrono::steady_clock::now() < end) {
        au_engine_pump_events();
        au_transport_poll_fast(&snap);
        std::this_thread::sleep_for(std::chrono::milliseconds(16));
    }
    return snap;
}

static AUTransportSnapshot waitForPlayheadAdvance(double basePlayhead, int maxWaitMs) {
    AUTransportSnapshot snap{};
    auto end = std::chrono::steady_clock::now() + std::chrono::milliseconds(maxWaitMs);
    while (std::chrono::steady_clock::now() < end) {
        au_engine_pump_events();
        au_transport_poll_fast(&snap);
        if (snap.playing && !snap.paused && std::abs(snap.playhead - basePlayhead) > 0.005) {
            return snap;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(12));
    }
    return snap;
}

#ifndef AU4_DEFAULT_SHARE_DIR
#define AU4_DEFAULT_SHARE_DIR "../../../share"
#endif

int main(int argc, char** argv) {
    TestWorkspace workspace;
    const char* resDir = (argc > 1) ? argv[1] : AU4_DEFAULT_SHARE_DIR;
    std::cout << "[TEST] Initializing AudacityEngine with resources: " << resDir << std::endl;
    CHECK(au_engine_abi_version() == 1);
    CHECK(au_engine_init(resDir));

    // 1. Devices & Effects inventory
    auto devs = parseAndFree(au_devices_list_json());
    bool hasOutputs = devs["outputs"].Size() > 0;
    std::cout << "[TEST] Audio Outputs: " << devs["outputs"].Size()
              << ", Inputs: " << devs["inputs"].Size() << std::endl;
    if (devs["inputs"].Empty()) {
        CHECK(!au_transport_record(0.0, false, true, 1));
        CHECK(!au_transport_start_monitoring());
        auto afterFailure = parseAndFree(au_state_snapshot_json());
        CHECK(afterFailure["tracks"].Empty());
        CHECK(!afterFailure["dirty"].GetBool());
        CHECK(!afterFailure["canUndo"].GetBool());
        std::cout << "[TEST] Missing input leaves the project unchanged" << std::endl;
    }
    if (!hasOutputs) std::cout << "[SKIP] Live playback needs an output device" << std::endl;

    auto fxList = parseAndFree(au_effects_list_json());
    std::map<std::string, int> byFamily;
    for (auto& v : fxList.GetArray()) byFamily[v["family"].GetString()]++;
    std::cout << "[TEST] Total Registered Effects/Plugins: " << fxList.Size() << std::endl;
    CHECK(byFamily["Audacity"] >= 30);
    CHECK(byFamily["Nyquist"] >= 20);

    // 2. Export formats
    auto fmts = parseAndFree(au_export_formats_json());
    CHECK(fmts.Size() >= 5);
    const bool withoutFFmpeg = argc > 2 && std::string(argv[2]) == "--without-ffmpeg";
    if (withoutFFmpeg) {
        for (const auto& f : fmts.GetArray()) {
            const std::string id = f["formatId"].GetString();
            CHECK(id != "FFMPEG" && id != "M4A" && id != "WMA" && id != "AC3" && id != "AMRNB");
        }
    }

    // 3. Create Multitrack tracks & generate real audio
    int64_t t1 = au_track_add_wave("Lead Synth", 2, 48000.0);
    CHECK(t1 >= 0);
    // Exercise a cold generator with no parameter visitor to set its endpoints.
    CHECK(au_effect_apply_targeted("builtin:Tone", t1, 0, 1, -1, -1, nullptr));
    std::vector<float> tail(4800 * 3);
    CHECK(au_waveform_get_track_peaks(t1, 0, 0.9, 1.0, 4800, tail.data()));
    int crossings = 0;
    float peak = 0;
    for (int i = 1; i < 4800; ++i) {
        if (tail[3 * (i - 1)] <= 0 && tail[3 * i] > 0) ++crossings;
        peak = std::max(peak, tail[3 * i]);
    }
    std::cout << "[TEST] Default Tone, last 100 ms: " << crossings << " cycles, peak " << peak << std::endl;
    CHECK(crossings >= 43 && crossings <= 45 && std::abs(peak - 0.8f) < 0.001f);
    CHECK(au_history_undo());
    CHECK(au_effect_apply_targeted("builtin:Tone", t1, 0.0, 4.0, -1.0, -1.0, "{\"Frequency\":440.0,\"Amplitude\":0.5}"));

    int64_t t2 = au_track_add_wave("Ambience Bed", 2, 48000.0);
    CHECK(t2 >= 0);
    CHECK(au_effect_apply_targeted("builtin:Noise", t2, 0.0, 4.0, -1.0, -1.0, "{\"Amplitude\":0.25}"));

    // 4. P0.7 Test: Targeted Amplify ONLY modifies t1, leaves t2 peak untouched!
    auto snap0 = parseAndFree(au_state_snapshot_json());
    int64_t c2Id = snap0["tracks"][1]["clips"][0]["id"].GetInt64();
    float p2Before[3]{};
    CHECK(au_waveform_get_peaks(t2, c2Id, 0, 0.5, 1.5, 1, p2Before));
    CHECK(au_effect_apply_targeted("builtin:Amplify", t1, 0.0, 4.0, -1.0, -1.0, "{\"Ratio\":0.5,\"AllowClipping\":true}"));
    auto snapAfterAmp = parseAndFree(au_state_snapshot_json());
    int64_t c1After = snapAfterAmp["tracks"][0]["clips"][0]["id"].GetInt64();
    int64_t c2After = snapAfterAmp["tracks"][1]["clips"][0]["id"].GetInt64();
    float p1After[3]{}, p2After[3]{};
    CHECK(au_waveform_get_peaks(t1, c1After, 0, 0.5, 1.5, 1, p1After));
    CHECK(au_waveform_get_peaks(t2, c2After, 0, 0.5, 1.5, 1, p2After));
    CHECK(std::abs(p1After[1] - 0.25f) < 0.03f);
    CHECK(std::abs(p2After[1] - p2Before[1]) < 0.005f);
    std::cout << "[TEST] P0.7 Targeted effect isolation PASSED (t1=" << p1After[1] << ", t2 unchanged=" << p2After[1] << ")" << std::endl;

    // 5. Multitrack editing: Razor, trim, slip, fade, stretch, pitch, envelope move (no duplicate!), crossfade
    CHECK(au_clip_split_at(t1, 2.0));
    auto snap2 = parseAndFree(au_state_snapshot_json());
    CHECK(snap2["tracks"][0]["clips"].Size() == 2);
    int64_t leftClip = snap2["tracks"][0]["clips"][0]["id"].GetInt64();
    int64_t rightClip = snap2["tracks"][0]["clips"][1]["id"].GetInt64();
    CHECK(au_clip_trim_left(t1, rightClip, 2.2));
    CHECK(au_clip_slip(t1, rightClip, 0.1));
    CHECK(au_clip_apply_fade_in(t1, leftClip, 0.25, 1));
    CHECK(au_clip_apply_fade_out(t1, rightClip, 0.25, 2));
    CHECK(au_clip_set_stretch_ratio(t1, rightClip, 1.25));
    CHECK(au_clip_set_pitch_cents(t1, rightClip, 200));

    // P1 Test: Stretched clip high-zoom waveform & spectrogram read cleanly
    std::vector<float> stretchedPeaks(64 * 3, 0.0f);
    CHECK(au_waveform_get_peaks(t1, rightClip, 0, 2.3, 2.32, 64, stretchedPeaks.data()));
    float spMax = 0.0f;
    for (int i = 0; i < 64; ++i) spMax = std::max(spMax, std::abs(stretchedPeaks[i * 3 + 1]));
    CHECK(spMax > 0.05f);

    // P1 Test: Envelope move updates existing point without duplicating
    CHECK(au_envelope_clear(t1, leftClip));
    CHECK(au_envelope_set_point(t1, leftClip, 1.0, 0.5));
    auto snapEnv1 = parseAndFree(au_state_snapshot_json());
    size_t envCountBefore = snapEnv1["tracks"][0]["clips"][0]["envelope"].Size();
    CHECK(envCountBefore == 1);
    CHECK(au_envelope_move_point(t1, leftClip, 0, 1.35, 0.75));
    auto snapEnv2 = parseAndFree(au_state_snapshot_json());
    CHECK(snapEnv2["tracks"][0]["clips"][0]["envelope"].Size() == 1);
    CHECK(std::abs(snapEnv2["tracks"][0]["clips"][0]["envelope"][0]["t"].GetDouble() - 1.35) < 0.02);

    // Crossfade across stretched clip boundary (formerly silently failed DoGet!)
    CHECK(au_clip_move(t1, rightClip, 2.0, t1));
    CHECK(au_clip_crossfade(t1, 1.8, 2.2, true));
    std::cout << "[TEST] Multitrack ops (stretched peaks, envelope move, stretched crossfade) PASSED" << std::endl;

    // 6. Realtime Effects Rack + Coalesced Flush + Rack Slot Presets + Rescan Safety (P0.8)
    int64_t slot0 = au_rtfx_add(t1, "builtin:Reverb");
    CHECK(slot0 >= 0);
    CHECK(au_rtfx_set_params_json(t1, 0, "{\"RoomSize\":85.0}"));
    CHECK(au_rtfx_flush_params(t1, 0));
    CHECK(au_rtfx_save_preset(t1, 0, "SmokeTestPreset"));
    CHECK(au_rtfx_load_preset(t1, 0, "Factory Defaults"));
    CHECK(au_rtfx_load_preset(t1, 0, "SmokeTestPreset"));
    CHECK(au_effects_rescan_plugins()); // Must preserve existing factories without dangling!
    if (hasOutputs) {
        CHECK(au_master_set_gain_db(-24));
        CHECK(au_transport_play(0, 1, false));
        CHECK(waitForPlayheadAdvance(0, 750).playhead > 0);
        CHECK(au_transport_stop());
        CHECK(au_master_set_gain_db(0));
    }
    CHECK(au_rtfx_set_slot_active(t1, 0, false));
    std::cout << "[TEST] Realtime FX rack flush, slot presets & rescan safety PASSED" << std::endl;

    // 7. Noise Reduction + Nyquist Prompt (including message capture!)
    CHECK(au_track_set_selected(t1, false));
    CHECK(au_track_set_selected(t2, true));
    CHECK(au_noise_reduction_capture_profile(0.0, 0.5));
    CHECK(au_noise_reduction_has_profile());
    CHECK(au_effect_apply("builtin:Noise Reduction", 0.5, 3.5, -1.0, -1.0, nullptr));
    auto nyqRes = parseAndFree(au_nyquist_run_prompt("(mult *track* 0.8)", 0.0, 1.0, -1.0, -1.0));
    CHECK(nyqRes["ok"].GetBool());

    // 8. P0.4 Test: Master Bus gain export parity (-6 dB export vs 0 dB export!)
    CHECK(au_project_new(48000.0));
    int64_t mTrack = au_track_add_wave("Calibration Sine", 2, 48000.0);
    CHECK(au_effect_apply_targeted("builtin:Tone", mTrack, 0.0, 3.0, -1.0, -1.0, "{\"Frequency\":1000.0,\"Amplitude\":0.5}"));
    std::string wav0 = (workspace.dir / "au_master_0db.wav").string();
    std::string wav6 = (workspace.dir / "au_master_m6db.wav").string();
    if (withoutFFmpeg) {
        const auto file = workspace.dir / "unavailable.m4a";
        CHECK(!au_export_audio(file.c_str(), "M4A", 48000, 2, false, 0, 0, nullptr));
        CHECK(std::string(au_engine_last_error()).find("FFmpeg") != std::string::npos);
        CHECK(!std::filesystem::exists(file));
    }
    CHECK(au_master_set_gain_db(0.0f));
    CHECK(au_export_audio(wav0.c_str(), "WAV", 48000.0, 2, false, 0.0, 0.0, nullptr));
    CHECK(au_master_set_gain_db(-6.0f));
    CHECK(au_export_audio(wav6.c_str(), "WAV", 48000.0, 2, false, 0.0, 0.0, nullptr));
    CHECK(au_master_set_gain_db(0.0f));

    // Re-import wav6 and verify peak dropped by ~6 dB (~0.25 linear vs ~0.50 linear)!
    CHECK(au_import_file(wav6.c_str(), -1, 0.0));
    auto snapExp = parseAndFree(au_state_snapshot_json());
    int64_t impTrackId = snapExp["tracks"][1]["id"].GetInt64();
    int64_t impClipId = snapExp["tracks"][1]["clips"][0]["id"].GetInt64();
    float impPeak[3]{};
    CHECK(au_waveform_get_peaks(impTrackId, impClipId, 0, 0.2, 2.8, 1, impPeak));
    CHECK(impPeak[1] > 0.22f && impPeak[1] < 0.28f);
    std::cout << "[TEST] P0.4 Master Bus -6dB export parity PASSED (peak=" << impPeak[1] << " vs expected 0.251)" << std::endl;

    // 9. P0.9 Test: Failed project open AND batch macro execution NEVER destroy active project!
    CHECK(!au_project_open((workspace.dir / "missing.aup3").c_str()));
    CHECK(au_master_set_gain_db(-6.0f));
    CHECK(au_transport_set_speed(1.2));
    CHECK(au_transport_set_loop(true, 0.1, 0.7));
    CHECK(au_track_set_selected(impTrackId, true));
    CHECK(au_edit_copy(0.0, 0.1));
    auto snapSurvive1 = parseAndFree(au_state_snapshot_json());
    CHECK(snapSurvive1["tracks"].Size() == 2);

    std::string batchFilesJson = "[\"" + wav0 + "\"]";
    const char* invert = R"([{"command":"builtin:Invert"}])";
    for (const char* malformed : {"", "broken", "[]", "[1]", "{}", R"([""])"})
        CHECK(!parseAndFree(au_macro_run_json(invert, malformed))["ok"].GetBool());
    CHECK(!parseAndFree(au_macro_run_json(R"([{"command":"builtin:Invert"},{"command":"unknown"}])", nullptr))["ok"].GetBool());
    const auto previous = workspace.dir / "au_master_0db_processed.wav";
    const auto processed = workspace.dir / "au_master_0db_processed_2.wav";
    std::ofstream(previous) << "keep";
    auto macroOut = parseAndFree(au_macro_run_json(
        R"([{"command":"builtin:Invert"},{"command":"ExportWAV"}])", batchFilesJson.c_str()));
    CHECK(macroOut["ok"].GetBool());
    CHECK(std::filesystem::file_size(previous) == 4 && std::filesystem::file_size(processed) > 1000);
    auto snapSurvive2 = parseAndFree(au_state_snapshot_json());
    CHECK(snapSurvive2["historyIndex"].GetInt() == snapSurvive1["historyIndex"].GetInt());
    CHECK(snapSurvive2["tracks"].Size() == 2);
    CHECK(snapSurvive2["canUndo"].GetBool());
    CHECK(std::abs(au_master_get_gain_db() + 6) < 0.001);
    AUTransportSnapshot batchTransport{};
    CHECK(au_transport_poll_fast(&batchTransport));
    CHECK(batchTransport.loop_enabled && std::abs(batchTransport.loop_end - 0.7) < 0.001);
    CHECK(std::abs(batchTransport.speed - 1.2) < 0.001);
    CHECK(au_edit_paste(3.0));
    CHECK(au_history_undo());
    std::cout << "[TEST] P0.9 Failed open & batch macro session isolation PASSED" << std::endl;

    // 10. Multi-hop Stereo Combined-Power Spectrogram (channel == -1)
    std::vector<float> spec(64 * 32, 0.0f);
    CHECK(au_spectrogram_compute(mTrack, -1, -1, 0.0, 3.0, 64, 32, 1024, 3, 1, 20.0f, 20000.0f, -96.0f, 0.0f, spec.data()));
    float maxSpec = 0.0f;
    for (float v : spec) maxSpec = std::max(maxSpec, v);
    CHECK(maxSpec > 0.3f);

    // A headless spectral selection must reach Nyquist. Remove a narrow
    // band from the middle of the tone and verify the untouched lead-in.
    {
        CHECK(au_project_new(48000.0));
        const auto id = au_track_add_wave("Spectral repair", 1, 48000.0);
        CHECK(id >= 0);
        CHECK(au_effect_apply_targeted("builtin:Tone", id, 0, 3, -1, -1,
                                       R"({"Frequency":2290,"Amplitude":0.4})"));
        CHECK(au_effect_apply_targeted("nyquist:spectral-delete", id, 1, 2, 2090, 2500, nullptr));
        float peaks[3]{};
        CHECK(au_waveform_get_track_peaks(id, 0, 0.2, 0.8, 1, peaks));
        CHECK(peaks[2] > 0.2f);
        CHECK(au_waveform_get_track_peaks(id, 0, 1.2, 1.8, 1, peaks));
        CHECK(peaks[2] < 0.02f);
        CHECK(!au_effect_apply_targeted("nyquist:spectral-delete", id, 1, 2, -1, -1, nullptr));
    }

    // 10b. builtin:Repair selection guards: empty + 129-sample selections fail without history, exact 128-sample interior repair is one undoable edit
    {
        CHECK(au_project_new(48000.0));
        int64_t repairTrack = au_track_add_wave("Repair Tone", 1, 48000.0);
        CHECK(repairTrack >= 0);
        CHECK(au_effect_apply_targeted("builtin:Tone", repairTrack, 0.0, 4.0, -1.0, -1.0, "{\"Frequency\":440.0,\"Amplitude\":0.5}"));
        auto repairBase = parseAndFree(au_state_snapshot_json());
        int repairHistory = repairBase["historyIndex"].GetInt();

        CHECK(!au_effect_apply_targeted("builtin:Repair", repairTrack, 1.0, 1.0, -1.0, -1.0, nullptr));
        std::string repairEmptyErr = au_engine_last_error();
        CHECK(!repairEmptyErr.empty());
        auto repairAfterEmpty = parseAndFree(au_state_snapshot_json());
        CHECK(repairAfterEmpty["historyIndex"].GetInt() == repairHistory);

        const double repairTooLongEnd = 1.0 + 129.0 / 48000.0;
        CHECK(!au_effect_apply_targeted("builtin:Repair", repairTrack, 1.0, repairTooLongEnd, -1.0, -1.0, nullptr));
        std::string repairLongErr = au_engine_last_error();
        CHECK(repairLongErr.find("128") != std::string::npos);
        auto repairAfterLong = parseAndFree(au_state_snapshot_json());
        CHECK(repairAfterLong["historyIndex"].GetInt() == repairHistory);

        const double repairExactEnd = 1.0 + 128.0 / 48000.0;
        CHECK(au_effect_apply_targeted("builtin:Repair", repairTrack, 1.0, repairExactEnd, -1.0, -1.0, nullptr));
        auto repairAfterOk = parseAndFree(au_state_snapshot_json());
        CHECK(repairAfterOk["historyIndex"].GetInt() == repairHistory + 1);
        CHECK(repairAfterOk["canUndo"].GetBool());
        CHECK(au_history_undo());
        auto repairAfterUndo = parseAndFree(au_state_snapshot_json());
        CHECK(repairAfterUndo["historyIndex"].GetInt() == repairHistory);
        std::cout << "[TEST] builtin:Repair selection guards PASSED" << std::endl;
    }

    // 11. UX Parity: 0-based Undo/Redo/History Jump Safety (no off-by-one crash & can undo first edit!)
    {
        CHECK(au_project_new(48000.0));
        auto hInit = parseAndFree(au_state_snapshot_json());
        CHECK(hInit["history"].Size() == 1);
        CHECK(hInit["historyIndex"].GetInt() == 0);
        CHECK(hInit["history"][0]["index"].GetInt() == 0);
        CHECK(!hInit["canUndo"].GetBool());

        int64_t ht = au_track_add_wave("Undo Track", 2, 48000.0);
        CHECK(ht >= 0);
        CHECK(au_effect_apply_targeted("builtin:Tone", ht, 0.0, 4.0, -1.0, -1.0, "{\"Frequency\":440.0,\"Amplitude\":0.4}"));
        CHECK(au_clip_split_at(ht, 2.0));

        auto hNow = parseAndFree(au_state_snapshot_json());
        int numStates = (int)hNow["history"].Size();
        int curIdx = hNow["historyIndex"].GetInt();
        CHECK(numStates >= 3);
        CHECK(curIdx == numStates - 1);
        CHECK(hNow["canUndo"].GetBool());

        // Jump to last state index (formerly segfaulted due to 1-based vs 0-based!)
        CHECK(au_history_jump_to(numStates - 1));
        // Undo all the way back to state 0 (Initial State — formerly impossible!)
        while (true) {
            auto st = parseAndFree(au_state_snapshot_json());
            if (!st["canUndo"].GetBool()) break;
            CHECK(au_history_undo());
        }
        auto hZero = parseAndFree(au_state_snapshot_json());
        CHECK(hZero["historyIndex"].GetInt() == 0);
        CHECK(!hZero["canUndo"].GetBool());
        CHECK(hZero["canRedo"].GetBool());
        CHECK(hZero["tracks"].Size() == 0);

        // Redo back to final state
        CHECK(au_history_jump_to(numStates - 1));
        auto hRestored = parseAndFree(au_state_snapshot_json());
        CHECK(hRestored["tracks"].Size() == 1);
        CHECK(hRestored["tracks"][0]["clips"].Size() == 2);
        std::cout << "[TEST] UX Parity: 0-based Undo/Redo & History jump to state 0.." << (numStates - 1) << " PASSED" << std::endl;
    }

    // 12. UX Parity: Selection Collapse & Playhead Reset on Delete/Cut/Paste/Trim + Mono->Stereo Paste
    {
        CHECK(au_project_new(48000.0));
        int64_t stId = au_track_add_wave("Edit Track", 2, 48000.0);
        CHECK(stId >= 0);
        CHECK(au_effect_apply_targeted("builtin:Tone", stId, 0.0, 4.0, -1.0, -1.0, "{\"Frequency\":440.0,\"Amplitude\":0.5}"));
        CHECK(au_track_set_selected(stId, true));

        // Ripple delete [1.0, 2.0] -> selection MUST collapse to [1.0, 1.0] & playhead == 1.0!
        CHECK(au_selection_set(1.0, 2.0, -1.0, -1.0));
        CHECK(au_edit_delete(1.0, 2.0, true));
        auto sDel = parseAndFree(au_state_snapshot_json());
        CHECK(std::abs(sDel["selection"]["t0"].GetDouble() - 1.0) < 0.005);
        CHECK(std::abs(sDel["selection"]["t1"].GetDouble() - 1.0) < 0.005);
        CHECK(std::abs(sDel["duration"].GetDouble() - 3.0) < 0.02);
        AUTransportSnapshot ts{};
        CHECK(au_transport_poll_fast(&ts));
        CHECK(std::abs(ts.playhead - 1.0) < 0.005);

        // Split delete [0.5, 1.5] -> selection MUST collapse to [0.5, 0.5] & playhead == 0.5!
        CHECK(au_selection_set(0.5, 1.5, -1.0, -1.0));
        CHECK(au_edit_delete(0.5, 1.5, false));
        auto sSplitDel = parseAndFree(au_state_snapshot_json());
        CHECK(std::abs(sSplitDel["selection"]["t0"].GetDouble() - 0.5) < 0.005);
        CHECK(std::abs(sSplitDel["selection"]["t1"].GetDouble() - 0.5) < 0.005);
        CHECK(au_transport_poll_fast(&ts));
        CHECK(std::abs(ts.playhead - 0.5) < 0.005);

        // Cut [0.0, 0.5] -> selection collapses to 0.0; Paste replacing [0.25, 0.75] collapses to 0.75!
        CHECK(au_selection_set(0.0, 0.5, -1.0, -1.0));
        CHECK(au_edit_cut(0.0, 0.5, false));
        auto sCut = parseAndFree(au_state_snapshot_json());
        CHECK(std::abs(sCut["selection"]["t0"].GetDouble() - 0.0) < 0.005);
        CHECK(std::abs(sCut["selection"]["t1"].GetDouble() - 0.0) < 0.005);
        CHECK(au_edit_paste_replacing(0.25, 0.75));
        auto sPaste = parseAndFree(au_state_snapshot_json());
        CHECK(std::abs(sPaste["selection"]["t0"].GetDouble() - 0.75) < 0.02);
        CHECK(std::abs(sPaste["selection"]["t1"].GetDouble() - 0.75) < 0.02);

        // Mono clipboard pasted into Stereo track (channel adaptation!)
        int64_t monoId = au_track_add_wave("Mono Source", 1, 48000.0);
        CHECK(monoId >= 0);
        CHECK(au_effect_apply_targeted("builtin:Tone", monoId, 0.0, 1.0, -1.0, -1.0, "{\"Frequency\":880.0,\"Amplitude\":0.5}"));
        CHECK(au_track_set_selected(stId, false));
        CHECK(au_track_set_selected(monoId, true));
        CHECK(au_edit_copy(0.0, 1.0));
        CHECK(au_track_set_selected(monoId, false));
        CHECK(au_track_set_selected(stId, true));
        CHECK(au_edit_paste_replacing(0.5, 1.0));
        auto sAdapt = parseAndFree(au_state_snapshot_json());
        CHECK(std::abs(sAdapt["selection"]["t0"].GetDouble() - 1.5) < 0.02);
        CHECK(std::abs(sAdapt["selection"]["t1"].GetDouble() - 1.5) < 0.02);

        // Trim to selection [0.5, 1.5] collapses selection cleanly to 0.5
        CHECK(au_selection_set(0.5, 1.5, -1.0, -1.0));
        CHECK(au_edit_trim_to_selection(0.5, 1.5));
        auto sTrim = parseAndFree(au_state_snapshot_json());
        CHECK(std::abs(sTrim["selection"]["t0"].GetDouble() - 0.5) < 0.01);
        CHECK(std::abs(sTrim["selection"]["t1"].GetDouble() - 0.5) < 0.01);
        std::cout << "[TEST] UX Parity: Selection collapse on delete/cut/paste/trim + mono->stereo paste PASSED" << std::endl;
    }

    // 13. UX Parity: Non-Overlap Clip Move, Cross-Track Channel Safety, Timeline-Preserving Crossfade & Non-Stacking Fades
    {
        CHECK(au_project_new(48000.0));
        int64_t sTrack = au_track_add_wave("Stereo Clips", 2, 48000.0);
        int64_t mTrack2 = au_track_add_wave("Mono Target", 1, 48000.0);
        CHECK(au_effect_apply_targeted("builtin:Tone", sTrack, 0.0, 4.0, -1.0, -1.0, "{\"Frequency\":440.0,\"Amplitude\":0.4}"));
        CHECK(au_clip_split_at(sTrack, 2.0));
        auto sp = parseAndFree(au_state_snapshot_json());
        int64_t cA = sp["tracks"][0]["clips"][0]["id"].GetInt64();
        int64_t cB = sp["tracks"][0]["clips"][1]["id"].GetInt64();
        CHECK(!au_clip_set_stretch_ratio(sTrack, cA, 1.01));
        CHECK(au_clip_duplicate(sTrack, cA, 1.0) >= 0);
        auto duplicated = parseAndFree(au_state_snapshot_json());
        CHECK(duplicated["tracks"][0]["clips"].Size() == 3);
        CHECK(duplicated["tracks"][0]["clips"][2]["start"].GetDouble() == 4.0);
        CHECK(au_history_undo());
        CHECK(au_clip_move(sTrack, cB, 4.0, sTrack));

        // Attempt moving cB onto cA [0..2] -> must clamp non-overlapping without deleting either clip!
        CHECK(au_clip_move(sTrack, cB, 1.0, sTrack));
        auto spAfter = parseAndFree(au_state_snapshot_json());
        CHECK(spAfter["tracks"][0]["clips"].Size() == 2);
        double aEnd = spAfter["tracks"][0]["clips"][0]["end"].GetDouble();
        double bStart = spAfter["tracks"][0]["clips"][1]["start"].GetDouble();
        CHECK(bStart >= aEnd - 0.002);

        // Cross-track move of stereo clip onto mono track must fail WITHOUT deleting cB!
        CHECK(!au_clip_move(sTrack, cB, 0.0, mTrack2));
        auto spIntact = parseAndFree(au_state_snapshot_json());
        CHECK(spIntact["tracks"][0]["clips"].Size() == 2);

        // Non-stacking fades: applying fade-in twice with different durations leaves clean curve
        CHECK(au_envelope_clear(sTrack, cA));
        CHECK(au_clip_apply_fade_in(sTrack, cA, 0.4, 0));
        auto firstFade = parseAndFree(au_state_snapshot_json());
        CHECK(au_clip_apply_fade_in(sTrack, cA, 0.7, 0));
        auto spFade = parseAndFree(au_state_snapshot_json());
        CHECK(spFade["tracks"][0]["clips"][0]["envelope"].Size()
            == firstFade["tracks"][0]["clips"][0]["envelope"].Size());
        const double fadeStart = spFade["tracks"][0]["clips"][0]["start"].GetDouble();
        float curve[9]{};
        CHECK(au_envelope_sample_curve(sTrack, cA, fadeStart, fadeStart + 0.7, curve, 9));
        for (int i = 0; i <= 8; ++i) CHECK(std::abs(curve[i] - i / 8.0) < 0.002);
        CHECK(au_clip_set_gain_db(sTrack, cA, -6.0206f));
        CHECK(au_envelope_sample_curve(sTrack, cA, fadeStart, fadeStart + 0.7, curve, 9));
        for (int i = 0; i <= 8; ++i) CHECK(std::abs(curve[i] - i / 16.0) < 0.002);

        // Timeline-preserving crossfade across split at 2.0s keeps exact 4.0s duration!
        int64_t cfTrack = au_track_add_wave("Crossfade Track", 2, 48000.0);
        CHECK(au_effect_apply_targeted("builtin:Tone", cfTrack, 0.0, 4.0, -1.0, -1.0, "{\"Frequency\":440.0,\"Amplitude\":0.5}"));
        CHECK(au_clip_split_at(cfTrack, 2.0));
        CHECK(au_clip_crossfade(cfTrack, 1.5, 2.5, true));
        auto spCF = parseAndFree(au_state_snapshot_json());
        double cfEnd = 0.0;
        for (auto& cl : spCF["tracks"][2]["clips"].GetArray()) {
            cfEnd = std::max(cfEnd, cl["end"].GetDouble());
        }
        CHECK(std::abs(cfEnd - 4.0) < 0.02);
        std::cout << "[TEST] UX Parity: Non-overlap move, channel safety, non-stacking fades & timeline-preserving crossfade (end=" << cfEnd << "s) PASSED" << std::endl;
    }

    // 14. UX Parity: Full Multi-Clip au_waveform_get_track_peaks, Unclamped Seek & Loop Preservation
    {
        CHECK(au_project_new(48000.0));
        int64_t wTrack = au_track_add_wave("MultiClip Track", 2, 48000.0);
        CHECK(au_effect_apply_targeted("builtin:Tone", wTrack, 0.0, 4.0, -1.0, -1.0, "{\"Frequency\":440.0,\"Amplitude\":0.5}"));
        CHECK(au_track_set_selected(wTrack, true));
        CHECK(au_edit_delete(1.0, 2.0, false)); // Split delete creates [0..1] and [2..4] with gap [1..2]

        std::vector<float> trPeaks(40 * 3, 0.0f);
        CHECK(au_waveform_get_track_peaks(wTrack, 0, 0.0, 4.0, 40, trPeaks.data()));
        // Bins 2..7 -> [0.2..0.8]s have audio; bins 12..17 -> [1.2..1.8]s are empty gap; bins 23..35 -> [2.3..3.6]s have audio!
        float maxBefore = 0.0f, maxGap = 0.0f, maxAfter = 0.0f;
        for (int i = 2; i <= 7; ++i) maxBefore = std::max(maxBefore, std::abs(trPeaks[i * 3 + 1]));
        for (int i = 12; i <= 17; ++i) maxGap = std::max(maxGap, std::abs(trPeaks[i * 3 + 1]));
        for (int i = 23; i <= 35; ++i) maxAfter = std::max(maxAfter, std::abs(trPeaks[i * 3 + 1]));
        CHECK(maxBefore > 0.3f);
        CHECK(maxGap < 0.001f);
        CHECK(maxAfter > 0.3f);

        // Unclamped seek past track end while stopped
        CHECK(au_transport_seek(12.5));
        AUTransportSnapshot ts{};
        CHECK(au_transport_poll_fast(&ts));
        CHECK(std::abs(ts.playhead - 12.5) < 0.005);

        // Loop region preserved when toggling loop off
        CHECK(au_transport_set_loop(true, 1.0, 2.0));
        CHECK(au_transport_set_loop(false, 1.0, 2.0));
        CHECK(au_transport_poll_fast(&ts));
        CHECK(!ts.loop_enabled);
        CHECK(std::abs(ts.loop_start - 1.0) < 0.005);
        CHECK(std::abs(ts.loop_end - 2.0) < 0.005);
        std::cout << "[TEST] UX Parity: Multi-clip track peaks (gap=" << maxGap << "), unclamped seek & loop bounds PASSED" << std::endl;
    }

    // 15. UX Parity: Stereo Right-Channel-Only Analyzers (Spectrum, Contrast, Find Clipping)
    {
        CHECK(au_project_new(48000.0));
        int64_t leftSilent = au_track_add_wave("Silent L", 1, 48000.0);
        int64_t rightLoud = au_track_add_wave("Clipped R", 1, 48000.0);
        CHECK(au_effect_apply_targeted("builtin:Silence", leftSilent, 0.0, 2.0, -1.0, -1.0, nullptr));
        CHECK(au_effect_apply_targeted("builtin:Tone", rightLoud, 0.0, 2.0, -1.0, -1.0, "{\"Frequency\":1000.0,\"Amplitude\":0.9}"));
        // Boost right channel slightly over 0 dBFS so Find Clipping definitely detects clipped runs on R!
        CHECK(au_effect_apply_targeted("builtin:Amplify", rightLoud, 0.0, 2.0, -1.0, -1.0, "{\"Ratio\":1.5,\"AllowClipping\":true}"));
        CHECK(au_track_make_stereo(leftSilent, rightLoud));
        auto sStereo = parseAndFree(au_state_snapshot_json());
        int64_t stereoId = sStereo["tracks"][0]["id"].GetInt64();
        CHECK(au_track_set_selected(stereoId, true));

        // Spectrum must detect strong 1kHz peak from right channel (formerly only read channel 0!)
        auto specDoc = parseAndFree(au_analyze_spectrum_json(0.1, 1.9, 2048, 3));
        float maxSpecDb = -200.0f;
        for (auto& v : specDoc["db"].GetArray()) maxSpecDb = std::max(maxSpecDb, (float)v.GetDouble());
        CHECK(maxSpecDb > -25.0f);

        // Contrast must measure real RMS on right channel (not -inf!)
        auto contrastDoc = parseAndFree(au_analyze_contrast_json(0.1, 1.0, 1.0, 1.9));
        CHECK(contrastDoc.HasMember("fgRmsDb") && contrastDoc["fgRmsDb"].GetDouble() > -25.0);

        // Find Clipping must detect clipping on right channel!
        int clipsFound = au_analyze_find_clipping(0.0, 2.0, 3, 3);
        CHECK(clipsFound > 0);
        // Read-only per-track clipping JSON must agree and change nothing.
        auto histBefore = parseAndFree(au_state_snapshot_json());
        size_t histSizeBefore = histBefore["history"].Size();
        size_t tracksBefore = histBefore["tracks"].Size();
        auto clipJson = parseAndFree(au_track_clipping_json(stereoId, 0.0, 2.0));
        CHECK(clipJson["count"].GetUint64() == static_cast<uint64_t>(clipsFound));
        CHECK(clipJson["regions"].Size() > 0);
        CHECK(clipJson["regions"][0]["t0"].GetDouble() < clipJson["regions"][0]["t1"].GetDouble());
        auto clipFull = parseAndFree(au_track_clipping_json(stereoId, 0.0, 0.0));
        CHECK(clipFull["count"].GetUint64() == static_cast<uint64_t>(clipsFound));
        CHECK(au_track_clipping_json(stereoId, 2.0, 1.0) == nullptr);
        CHECK(au_track_clipping_json(-9999, 0.0, 2.0) == nullptr);
        auto histAfter = parseAndFree(au_state_snapshot_json());
        CHECK(histAfter["history"].Size() == histSizeBefore);
        CHECK(histAfter["tracks"].Size() == tracksBefore);
        std::cout << "[TEST] UX Parity: Stereo R-only analyzers (specPeak=" << maxSpecDb
                  << " dB, rms=" << contrastDoc["fgRmsDb"].GetDouble()
                  << " dB, clipsFound=" << clipsFound << ") PASSED" << std::endl;
    }

    // 16. UX Parity: Export Unselected-Track Inclusion & Export Multiple by Labels Deduplication
    {
        CHECK(au_project_new(48000.0));
        int64_t expA = au_track_add_wave("Track A", 2, 48000.0);
        int64_t expB = au_track_add_wave("Track B", 2, 48000.0);
        CHECK(au_effect_apply_targeted("builtin:Silence", expA, 0.0, 3.0, -1.0, -1.0, nullptr));
        CHECK(au_effect_apply_targeted("builtin:Tone", expB, 0.0, 3.0, -1.0, -1.0, "{\"Frequency\":880.0,\"Amplitude\":0.5}"));
        // Only Track A (silent!) is selected; Track B has audio.
        CHECK(au_track_set_selected(expA, true));
        CHECK(au_track_set_selected(expB, false));

        int64_t lblTrack = au_track_add_label("Sections");
        CHECK(lblTrack >= 0);
        CHECK(au_label_add(lblTrack, 0.0, 1.0, "Chorus") >= 0);
        CHECK(au_label_add(lblTrack, 1.5, 2.5, "Chorus") >= 0); // Duplicate name!

        std::filesystem::path expDir = workspace.dir / "labels";
        std::filesystem::create_directories(expDir);
        CHECK(au_export_multiple_by_labels(expDir.c_str(), "WAV", 48000.0, nullptr));

        std::filesystem::path f1 = expDir / "Chorus.wav";
        std::filesystem::path f2 = expDir / "Chorus_2.wav";
        CHECK(std::filesystem::exists(f1) && std::filesystem::file_size(f1) > 1000);
        CHECK(std::filesystem::exists(f2) && std::filesystem::file_size(f2) > 1000);

        // Re-import Chorus.wav and confirm unselected Track B's 880Hz audio WAS included!
        CHECK(au_import_file(f1.c_str(), -1, 0.0));
        auto sReimp = parseAndFree(au_state_snapshot_json());
        int64_t reimpTid = sReimp["tracks"][sReimp["tracks"].Size() - 1]["id"].GetInt64();
        float reimpPeak[3]{};
        CHECK(au_waveform_get_track_peaks(reimpTid, 0, 0.1, 0.9, 1, reimpPeak));
        CHECK(reimpPeak[1] > 0.35f);
        std::cout << "[TEST] UX Parity: Export Multiple by Labels dedup (Chorus.wav & Chorus_2.wav) + unselected track mix PASSED" << std::endl;
    }

    // 17. Broadcast ITU-R BS.1770-4 Loudness Calibration, 4x True Peak & Target Normalization
    {
        CHECK(au_project_new(48000.0));
        int64_t lufsTr = au_track_add_wave("Calibration 1kHz", 2, 48000.0);
        // Stereo 1kHz sine @ -18 dBFS peak (0.1258925) -> exact ITU-R BS.1770-4 Integrated = -18.0 LUFS, True Peak = -18.0 dBTP!
        CHECK(au_effect_apply_targeted("builtin:Tone", lufsTr, 0.0, 4.0, -1.0, -1.0, "{\"Frequency\":1000.0,\"Amplitude\":0.1258925}"));

        auto before = parseAndFree(au_analyze_loudness_json(0.0, 0.0, false));
        CHECK(before["hasSignal"].GetBool());
        double iBefore = before["integratedLufs"].GetDouble();
        double tpBefore = before["truePeakMaxDbtp"].GetDouble();
        std::cout << "[TEST] BS.1770-4 Calibration (-18 dBFS stereo 1kHz): I=" << iBefore
                  << " LUFS, TP=" << tpBefore << " dBTP" << std::endl;
        CHECK(std::abs(iBefore - (-18.0)) < 0.35);
        CHECK(std::abs(tpBefore - (-18.0)) < 0.35);

        // Normalize to Spotify/YouTube target (-14.0 LUFS / -1.0 dBTP ceiling)
        CHECK(au_loudness_normalize_target(0.0, 0.0, -14.0, -1.0, false));
        auto after = parseAndFree(au_analyze_loudness_json(0.0, 0.0, false));
        double iAfter = after["integratedLufs"].GetDouble();
        double tpAfter = after["truePeakMaxDbtp"].GetDouble();
        std::cout << "[TEST] BS.1770-4 Target Normalize (-14.0 LUFS): I=" << iAfter
                  << " LUFS, TP=" << tpAfter << " dBTP, spotifyPass=" << after["compliance"]["spotifyYoutubePass"].GetBool() << std::endl;
        CHECK(std::abs(iAfter - (-14.0)) < 0.35);
        CHECK(tpAfter <= -1.0);
        CHECK(after["compliance"]["spotifyYoutubePass"].GetBool());
    }

    // 18. Live CoreAudio Transport & Lock-Free Calibrated Metering + Live LUFS Acceptance Tests
    if (hasOutputs) {
        CHECK(au_project_new(48000.0));
        au_loudness_reset();
        int64_t calTrack = au_track_add_wave("Cal -18dBFS Sine", 2, 48000.0);
        // -18 dBFS peak = 10^(-18/20) = 0.1258925 -> RMS = -21.01 dBFS, BS.1770-4 = -18.0 LUFS
        CHECK(au_effect_apply_targeted("builtin:Tone", calTrack, 0.0, 5.0, -1.0, -1.0, "{\"Frequency\":1000.0,\"Amplitude\":0.12589}"));

        // Verify non-looped play preserves previously configured loop bounds!
        CHECK(au_transport_set_loop(true, 1.0, 2.0));

        // A. Normal playback advances playhead smoothly & meters match calibrated -18 dBFS peak / -21 dBFS RMS!
        CHECK(au_transport_play(0.0, 5.0, false));
        auto sWarm = waitForPlayheadAdvance(0.0, 600);
        auto s1 = pollFor(350);
        std::cout << "[TEST] Playback progress: warm=" << sWarm.playhead << "s -> after 350ms=" << s1.playhead << "s" << std::endl;
        CHECK(s1.playing && !s1.paused);
        CHECK(s1.playhead > 0.15 && s1.playhead < 1.8);
        CHECK(!s1.loop_enabled);
        CHECK(std::abs(s1.loop_start - 1.0) < 0.01 && std::abs(s1.loop_end - 2.0) < 0.01);

        AUMeterSnapshot ms{};
        AULoudnessSnapshot ls{};
        float peakSeen = -120.0f, rmsSeen = -120.0f;
        for (int i = 0; i < 25; ++i) {
            au_meter_poll_fast(&ms);
            au_loudness_poll_fast(&ls);
            peakSeen = std::max(peakSeen, ms.master.peak_l);
            rmsSeen = std::max(rmsSeen, ms.master.rms_l);
            std::this_thread::sleep_for(std::chrono::milliseconds(20));
        }
        std::cout << "[TEST] Calibrated -18dBFS live meter: peakL=" << peakSeen << " dB, rmsL=" << rmsSeen
                  << " dB, liveLUFS(I)=" << ls.integrated_lufs << " LUFS, TP=" << ls.true_peak_max << " dBTP" << std::endl;
        CHECK(peakSeen > -20.5f && peakSeen < -16.0f);
        CHECK(rmsSeen > -23.5f && rmsSeen < -19.0f);
        CHECK(ms.track_count >= 1);
        CHECK(ls.has_signal);
        CHECK(ls.integrated_lufs > -20.5f && ls.integrated_lufs < -16.0f);
        CHECK(ls.true_peak_max > -20.5f && ls.true_peak_max < -16.0f);
        au_loudness_reset();
        AULoudnessSnapshot lsReset{};
        CHECK(au_loudness_poll_fast(&lsReset));
        CHECK(!lsReset.has_signal);

        // B. Backward seek works freely via DefaultPlaybackPolicy (and no double-jump backward!)
        CHECK(au_transport_seek(2.5));
        pollFor(140);
        CHECK(au_transport_seek(0.4));
        auto sBack = pollFor(220);
        CHECK(sBack.playhead >= 0.35 && sBack.playhead < 1.5);
        std::cout << "[TEST] P0.1 Backward seek (2.5s -> 0.4s) PASSED (now at " << sBack.playhead << "s)" << std::endl;

        // Scrub faster than the audio callback can refill the playback buffers.
        // The last absolute seek must win, including when its target is zero.
        for (int i = 0; i < 24; ++i)
            CHECK(au_transport_seek(i % 2 ? 3.5 : 1.25));
        CHECK(au_transport_seek(0));
        auto scrub = pollFor(300);
        CHECK(scrub.playing && scrub.playhead >= 0 && scrub.playhead < 0.8);
        CHECK(waitForPlayheadAdvance(scrub.playhead, 800).playhead > scrub.playhead);
        std::cout << "[TEST] Rapid forward/backward seeks to zero PASSED" << std::endl;

        // C. P0.2 Pause -> Stop -> Play starts UNPAUSED and advances!
        CHECK(au_transport_pause(true));
        auto sPaused = pollFor(120);
        CHECK(sPaused.paused);
        CHECK(au_transport_stop());
        CHECK(au_transport_play(0.0, 5.0, false));
        waitForPlayheadAdvance(0.0, 600);
        auto sResumed = pollFor(350);
        std::cout << "[TEST] P0.2 Pause -> Stop -> Play: playing=" << sResumed.playing
                  << " paused=" << sResumed.paused << " playhead=" << sResumed.playhead << "s" << std::endl;
        CHECK(sResumed.playing && !sResumed.paused);
        CHECK(sResumed.playhead > 0.15);
        std::cout << "[TEST] P0.2 Pause -> Stop -> Play unpaused recovery PASSED" << std::endl;

        // D. P0.1 Live Loop region wraps playhead cleanly!
        CHECK(au_transport_stop());
        CHECK(au_transport_play(0.0, 0.45, true));
        waitForPlayheadAdvance(0.0, 600);
        auto sLoop = pollFor(700);
        CHECK(sLoop.playing && sLoop.loop_enabled);
        CHECK(sLoop.playhead >= 0.0 && sLoop.playhead <= 0.55);
        std::cout << "[TEST] P0.1 Live 0.45s Loop playback stayed looping at " << sLoop.playhead << "s PASSED" << std::endl;

        // E. P0.1 Live variable speed (1.8x) advances noticeably faster!
        CHECK(au_transport_stop());
        CHECK(au_transport_set_speed(1.8));
        CHECK(au_transport_play(0.0, 5.0, false));
        auto sFastStart = waitForPlayheadAdvance(0.0, 600);
        auto sFast = pollFor(400);
        double fastDelta = sFast.playhead - sFastStart.playhead;
        std::cout << "[TEST] P0.1 Variable speed 1.8x playback: start=" << sFastStart.playhead
                  << "s -> end=" << sFast.playhead << "s (delta=" << fastDelta << "s in 400ms)" << std::endl;
        CHECK(fastDelta > 0.50);
        CHECK(au_transport_set_speed(1.0));
        CHECK(au_transport_stop());

        // J / K / L use the same clock as normal playback. Reverse from a
        // known location, park at the heard time, then change direction.
        CHECK(au_transport_seek(3.5));
        CHECK(au_transport_shuttle(-2.0));
        auto backwards = pollFor(500);
        CHECK(backwards.playing && backwards.shuttle == -2.0);
        CHECK(backwards.playhead > 1.25 && backwards.playhead < 3.35);
        CHECK(au_transport_shuttle(0.0));
        auto parked = pollFor(80);
        CHECK(!parked.playing && parked.shuttle == 0 && parked.speed == 1.);
        CHECK(std::abs(parked.playhead - backwards.playhead) < .25);
        CHECK(au_transport_shuttle(1.0));
        auto forwards = pollFor(410);
        CHECK(forwards.playing && forwards.playhead > parked.playhead + .05);
        CHECK(au_transport_stop());
        std::cout << "[TEST] Reverse / park / resume passed" << std::endl;

        // Let a short playback finish without an explicit stop. Poll just
        // as the UI does, including the transition back to the idle state.
        CHECK(au_track_set_selected(calTrack, false));
        CHECK(au_transport_play(0.0, 0.6, false));
        auto shortPlay = waitForPlayheadAdvance(0.0, 600);
        CHECK(shortPlay.playing && shortPlay.playhead > 0);
        CHECK(!au_edit_delete(0.1, 0.2, true)); // Rejection must not stop playback.
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
        while (shortPlay.playing && std::chrono::steady_clock::now() < deadline)
            shortPlay = pollFor(30);
        CHECK(!shortPlay.playing && !shortPlay.paused && !shortPlay.recording);
        CHECK(shortPlay.playhead > 0.5 && shortPlay.playhead < 0.7);

        // The audio thread primes a new stream before its first callback.
        // Even that first buffer must exclude a newly non-soloed channel.
        auto rightTrack = au_track_duplicate(calTrack);
        CHECK(rightTrack >= 0 && au_track_set_pan(calTrack, -1) && au_track_set_pan(rightTrack, 1));
        CHECK(au_track_set_solo(calTrack, true));
        CHECK(au_transport_play(0, 1, false));
        CHECK(waitForPlayheadAdvance(0, 600).playing);
        pollFor(100);
        CHECK(au_meter_poll_fast(&ms));
        CHECK(ms.master.peak_l > -30 && ms.master.peak_r < -90);
        CHECK(au_transport_stop());

        CHECK(au_track_set_mute(rightTrack,true));
        auto pair = parseAndFree(au_state_snapshot_json());
        const auto a = pair["tracks"][0]["clips"][0]["id"].GetInt64();
        const auto b = pair["tracks"][1]["clips"][0]["id"].GetInt64();
        CHECK(au_preview_clip_position(rightTrack,b,.327,.45,2.,calTrack,a));
        CHECK(waitForPlayheadAdvance(.45,800).playing);
        pollFor(120);
        CHECK(au_meter_poll_fast(&ms));
        CHECK(ms.master.peak_l>-30 && ms.master.peak_r>-30);
        CHECK(au_transport_stop());
        auto unchangedPair = parseAndFree(au_state_snapshot_json());
        CHECK(unchangedPair["tracks"][0]["solo"].GetBool() && unchangedPair["tracks"][1]["mute"].GetBool());
        CHECK(unchangedPair["tracks"][1]["clips"][0]["start"].GetDouble()==0.);
        std::cout<<"[TEST] Isolated alignment preview preserved source positions and mix"<<std::endl;

        CHECK(au_project_new(48000.0));
        auto voice = au_track_add_wave("Spoken",1,48000);
        CHECK(au_effect_apply_targeted("builtin:Tone",voice,0,4,-1,-1,R"({"Frequency":440,"Amplitude":0.125})"));
        const auto mix = std::string(R"({"buses":[{"id":1,"name":"Dialogue","gain":-6.0206,"mute":false,"solo":false,"output":0}],"tracks":[{"id":)") +
            std::to_string(voice) + R"(,"route":{"output":1,"sends":[],"pan":[[0,-1],[2,-1],[3,1]]}}]})";
        CHECK(au_mix_configure(mix.c_str(),true,0,4));
        CHECK(waitForPlayheadAdvance(0,800).playing);
        pollFor(200);
        CHECK(std::abs(au_bus_meter(1) - .0625) < .001);
        CHECK(au_meter_poll_fast(&ms));
        CHECK(std::abs(ms.master.peak_l + 24.0824) < 1 && ms.master.peak_r < -90);
        // Peak meters latch the maximum since the previous poll. Drain
        // queued device/transition frames before reading a steady plateau.
        auto settle = [&] {
            pollFor(370);
            au_meter_poll_fast(&ms);
            pollFor(110);
        };
        CHECK(au_mix_touch(voice,0,1,true));
        settle();
        CHECK(au_meter_poll_fast(&ms));
        CHECK(ms.master.peak_l < -75 && std::abs(ms.master.peak_r + 24.0824) < 1);
        CHECK(au_mix_touch(voice,0,0,false));
        settle();
        CHECK(au_meter_poll_fast(&ms));
        CHECK(std::abs(ms.master.peak_l + 24.0824) < 1 && ms.master.peak_r < -75);
        CHECK(au_bus_control(1,0,true,false));
        settle();
        CHECK(au_meter_poll_fast(&ms) && ms.master.peak_l < -75 && ms.master.peak_r < -75);
        CHECK(au_transport_stop());
        std::cout << "[TEST] Live bus, touch pan return and mute passed" << std::endl;

        // A held solo must override mute and another solo for monitoring
        // only, even when a frozen playback track goes through a submix.
        const auto other = au_track_add_wave("Other",1,48000);
        CHECK(au_effect_apply_targeted("builtin:Tone",other,0,4,-1,-1,R"({"Frequency":350,"Amplitude":0.04})"));
        CHECK(au_mix_configure(mix.c_str(),false,0,4));
        CHECK(au_track_freeze(voice,0));
        CHECK(au_track_set_mute(voice,true) && au_track_set_solo(other,true));
        CHECK(au_transport_play(0,4,false));
        CHECK(waitForPlayheadAdvance(0,800).playing);
        au_monitor_output(false,false,voice);
        settle();
        CHECK(au_meter_poll_fast(&ms));
        std::cout<<"[TEST] Frozen listen L/R "<<ms.master.peak_l<<" "<<ms.master.peak_r<<std::endl;
        CHECK(std::abs(ms.master.peak_l+24.0824)<1 && ms.master.peak_r < -75);
        bool metered=false;
        for (int i=0; i<ms.track_count; ++i)
            if (ms.tracks[i].track_id==voice && ms.tracks[i].meter.peak_l > -35) metered=true;
        CHECK(metered);
        au_monitor_output(false,false,-1);
        settle();
        CHECK(au_meter_poll_fast(&ms) && ms.master.peak_r > -35);
        CHECK(au_transport_stop());
        auto afterListen=parseAndFree(au_state_snapshot_json());
        CHECK(afterListen["tracks"][0]["mute"].GetBool() && afterListen["tracks"][1]["solo"].GetBool());

        CHECK(au_project_new(48000));
        voice=au_track_add_wave("Room tail",1,48000);
        CHECK(au_effect_apply_targeted("builtin:Tone",voice,0,.15,-1,-1,R"({"Frequency":330,"Amplitude":0.035})"));
        const auto send=std::string(R"({"buses":[{"id":1,"name":"Room","gain":0,"mute":false,"solo":false,"output":0,"room":{"mix":1,"decay":1.5}}],"tracks":[{"id":)")+
            std::to_string(voice)+R"(,"route":{"output":1,"sends":[]}}]})";
        CHECK(au_mix_configure(send.c_str(),false,0,0));
        CHECK(au_transport_play(0,0,false));
        CHECK(waitForPlayheadAdvance(0,800).playing);
        pollFor(290);
        CHECK(au_meter_poll_fast(&ms));
        const auto ringing=pollFor(100);
        CHECK(ringing.playing && ringing.playhead>.25);
        CHECK(au_meter_poll_fast(&ms));
        std::cout<<"[TEST] Room level after source end "<<ms.master.peak_l<<" dBFS"<<std::endl;
        CHECK(ms.master.peak_l>-85 && ms.master.peak_l < -10);
        CHECK(au_transport_stop());

        // The picture dock must not wrap at the end of a shorter soundtrack,
        // even with no audio tracks yet. The monitor is never a project track.
        const auto audioEnd=parseAndFree(au_state_snapshot_json())["duration"].GetDouble();
        CHECK(audioEnd<4);
        CHECK(au_transport_monitor_picture(4.,0.,false,7.,0.));
        auto afterAudio=pollFor(390);
        CHECK(afterAudio.playing && afterAudio.playhead>4.05);
        CHECK(au_transport_seek(5.));
        CHECK(pollFor(390).playhead>5.);
        CHECK(au_transport_monitor_picture(0.,0.,false,7.,-1.));
        auto reverseVideo=pollFor(440);
        CHECK(reverseVideo.playing && reverseVideo.playhead>4. && reverseVideo.playhead<5.25);
        CHECK(au_transport_stop());
        CHECK(parseAndFree(au_state_snapshot_json())["duration"].GetDouble()==audioEnd);
        CHECK(au_project_new(48000));
        CHECK(au_transport_monitor_picture(1.,0.,false,4.,0.));
        const auto blank=pollFor(380);
        CHECK(blank.playing && blank.playhead>1.05);
        CHECK(au_transport_stop());
        auto noAudio=parseAndFree(au_state_snapshot_json());
        CHECK(noAudio["tracks"].Empty() && noAudio["duration"].GetDouble()==0.);
        std::cout<<"[TEST] Picture-only monitoring and reverse after audio passed"<<std::endl;
    }

    // Opt in on a machine with real audio output. Vary the stop point
    // around startup, pause and completion, then reopen the device. CTest
    // supplies the external deadline even if the main thread blocks.
    if (std::getenv("STUDIO_TEST_STOP_STRESS")) {
        using namespace std::chrono;
        CHECK(hasOutputs && au_project_new(48000));
        const auto track = au_track_add_wave("Stop test", 2, 48000);
        CHECK(track >= 0 && au_effect_apply_targeted("builtin:Tone", track, 0, 5, -1, -1,
                                                     R"({"Frequency":440,"Amplitude":0.0001})"));
        milliseconds longest{0};
        int cycles = 0;
        for (int pass = 0; pass < 16; ++pass) {
            for (int delay : {0, 2, 5, 10, 20, 40, 80, 350}) {
                const bool shortPlay = pass % 4 == 3;
                CHECK(au_transport_play(0, shortPlay ? .055 : 5., false));
                std::this_thread::sleep_for(milliseconds(delay));
                if (pass % 4 == 1) CHECK(au_transport_pause(true));
                const auto start = steady_clock::now();
                CHECK(au_transport_stop());
                const auto elapsed = duration_cast<milliseconds>(steady_clock::now() - start);
                if (elapsed > longest) longest = elapsed;
                AUTransportSnapshot stopped{};
                CHECK(au_transport_poll_fast(&stopped) && !stopped.playing && !stopped.paused && !stopped.recording);
                ++cycles;
            }
            std::cout << "[TEST] " << cycles << " stops, longest " << longest.count() << " ms" << std::endl;
        }
    }

    std::cout << "[TEST] ALL AUDACITY STUDIO ACCEPTANCE TESTS PASSED!" << std::endl;
    au_engine_shutdown();
    return 0;
}
