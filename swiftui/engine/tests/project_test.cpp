#include "audacity_engine.h"
#include "test_workspace.h"
#include "../../../au3/libraries/au3-audio-io/DeviceMonitor.h"

#include <rapidjson/document.h>
#include <sqlite3.h>
#include <sstream>
#include <QDataStream>
#include <QProcess>
#include <QStandardPaths>
#include <algorithm>
#include <chrono>
#include <cmath>
#include <vector>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <memory>
#include <string>
#include <thread>

namespace fs = std::filesystem;

#define CHECK(expr) do { \
    if (!(expr)) { \
        std::cerr << "[FAIL] " << __LINE__ << ": " #expr << " | " << au_engine_last_error() << std::endl; \
        return 1; \
    } \
} while (false)

static rapidjson::Document parse(char* input) {
    std::unique_ptr<char, decltype(&au_engine_free_string)> json(input, au_engine_free_string);
    rapidjson::Document value;
    if (!json || value.Parse(json.get()).HasParseError()) std::abort();
    return value;
}

static rapidjson::Document snapshot() { return parse(au_state_snapshot_json()); }

static bool checkAudio(double amplitude) {
    auto state = snapshot();
    if (state["tracks"].Size() != 1 || std::abs(state["duration"].GetDouble() - 1.0) > 0.0001)
        return false;
    float peaks[3]{};
    return au_waveform_get_track_peaks(state["tracks"][0]["id"].GetInt64(), 0, 0, 1, 1, peaks)
        && std::abs(peaks[1] - amplitude) < 0.002;
}

static int checkShortExports(const fs::path& dir) {
    // Delayed encoders need draining even if the first frame was partial.
    const auto formats = parse(au_export_formats_json());
    for (const auto& format : formats.GetArray()) {
        const std::string id = format["formatId"].GetString();
        if (id != "M4A" && id != "FFMPEG" && id != "AC3" && id != "MP2" && id != "WMA") continue;
        const auto path = dir / (std::string("short.") + format["extensions"][0].GetString());
        const double rate = id == "WMA" ? 44100 : 48000;
        const int delay = id == "AC3" ? 256 : id == "MP2" ? 481 : 0;
        const int block = id == "AC3" ? 1536 : id == "MP2" ? 1152 : id == "WMA" ? 2048 : 1024;
        for (const int count : {480, block, block * 2 - 1}) {
            CHECK(au_project_new(rate));
            const auto track = au_track_add_wave("Short tone", 2, rate);
            CHECK(au_effect_apply_targeted("builtin:Tone", track, 0, count / rate,
                                           -1, -1, R"({"Frequency":440,"Amplitude":0.5})"));
            const bool checkTags = count == block && (id == "WMA" || id == "FFMPEG" || id == "M4A");
            if (checkTags)
                CHECK(au_tags_set_json(R"({"ARTIST":"Déjà vu","YEAR":"2026","DATE":"1999"})"));
            CHECK(au_export_audio(path.c_str(), id.c_str(), rate, 2, false, 0, 0, nullptr));
            CHECK(au_project_new(rate) && au_import_file(path.c_str(), -1, 0));
            if (checkTags) {
                const auto tags = parse(au_tags_get_json());
                CHECK(tags.HasMember("ARTIST") && tags["ARTIST"] == "Déjà vu");
                CHECK(tags.HasMember("YEAR") && tags["YEAR"] == "2026");
                std::cout << "[TEST] " << id << " artist and year round trip passed\n";
            }
            const auto state = snapshot();
            CHECK(state["tracks"].Size() == 1);
            // Account for the codec's delay and whole-block padding. Check
            // both ends because a valid file can still lose its last sound.
            const auto frames = std::llround(state["duration"].GetDouble() * rate);
            const int padding = id == "WMA" || id == "MP2" ? 2 * block : block;
            CHECK(frames >= count + delay && frames < count + delay + padding);
            for (const auto start : {delay, delay + count - 192}) {
                float peak[3]{};
                CHECK(au_waveform_get_track_peaks(state["tracks"][0]["id"].GetInt64(),
                                                  0, start / rate, (start + 192) / rate, 1, peak));
                CHECK(peak[2] > 0.15f);
            }
        }
    }
    return 0;
}

static int checkMetadata(const fs::path& dir) {
    CHECK(au_project_new(48000));
    const auto wave = au_track_add_wave("Metadata", 1, 48000);
    CHECK(au_effect_apply_targeted("builtin:Tone", wave, 0, 0.1, -1, -1, "{}"));
    const auto file = dir / "Metadata.aup3";
    const auto flac = dir / "Metadata.flac";
    const auto first = R"({"ARTIST":"Déjà vu","Custom":"🎵"})";
    auto hasFirst = [] {
        auto tags = parse(au_tags_get_json());
        return tags.HasMember("ARTIST") && tags["ARTIST"] == "Déjà vu"
            && tags.HasMember("Custom") && tags["Custom"] == "🎵";
    };
    const auto picture = R"({"id":"test","label":"Clap & Cut","rate":"ntsc24","offset":86401})";
    CHECK(au_project_set_picture(picture));
    CHECK(au_project_set_picture(""));
    CHECK(au_history_undo() && snapshot()["picture"] == picture);
    CHECK(au_tags_set_json(first));
    CHECK(au_project_save_as(file.c_str()));
    CHECK(au_tags_set_json(first) && !snapshot()["dirty"].GetBool());
    CHECK(!au_tags_set_json(R"({"ARTIST":"Changed","YEAR":2026})"));
    CHECK(!au_tags_set_json(R"({"Artist":"A","ARTIST":"B"})"));
    CHECK(hasFirst() && !snapshot()["dirty"].GetBool());
    CHECK(au_tags_set_json(R"({"TITLE":"New"})"));
    CHECK(au_history_undo() && hasFirst() && !snapshot()["dirty"].GetBool());
    CHECK(au_history_undo() && parse(au_tags_get_json()).ObjectEmpty());
    CHECK(au_history_redo() && hasFirst());
    CHECK(au_history_redo() && parse(au_tags_get_json())["TITLE"] == "New");
    CHECK(au_project_new(48000) && snapshot()["picture"] == "");
    CHECK(au_project_open(file.c_str()) && hasFirst() && snapshot()["picture"] == picture);
    const auto mp3 = dir / "Metadata.mp3";
    CHECK(au_tags_set_json(R"({"ARTIST":"Déjà vu","Custom":"🎵","Second":"Other","COMMENTS":"First take"})"));
    CHECK(au_export_audio(mp3.c_str(), "MP3", 48000, 1, false, 0, 0, nullptr));
    CHECK(au_export_audio(flac.c_str(), "FLAC", 48000, 1, false, 0, 0, nullptr));
    for (const auto& audio : {flac, mp3}) {
        CHECK(au_project_new(48000) && au_import_file(audio.c_str(), -1, 0));
        CHECK(hasFirst());
        const auto tags = parse(au_tags_get_json());
        CHECK(tags.HasMember("Second") && tags["Second"] == "Other");
        CHECK(tags.HasMember("COMMENTS") && tags["COMMENTS"] == "First take");
        CHECK(!tags.HasMember("COMM"));
        CHECK(au_history_undo() && parse(au_tags_get_json()).ObjectEmpty());
        CHECK(au_history_redo() && hasFirst());
    }
    return 0;
}

static int checkFlacPolarity(const fs::path& dir) {
    // 48 kHz mono FLAC, encoded from signed 32-bit { 2^30, -2^29, 0 }.
    // Include the small stream here since our exporter only offers 16/24 bits.
    const unsigned char data[] = {
        0x66, 0x4c, 0x61, 0x43, 0x80, 0x00, 0x00, 0x22, 0x10, 0x00, 0x10, 0x00,
        0x00, 0x00, 0x0f, 0x00, 0x00, 0x0f, 0x0b, 0xb8, 0x01, 0xf0, 0x00, 0x00,
        0x00, 0x03, 0x45, 0x2b, 0xae, 0x28, 0x4a, 0xa8, 0x8c, 0xac, 0xc4, 0x08,
        0xe7, 0x55, 0xf7, 0x6c, 0x92, 0xc1, 0xff, 0xf8, 0x6a, 0x0e, 0x00, 0x02,
        0x54, 0x03, 0x00, 0x00, 0x00, 0x0a, 0xe0, 0xfe, 0xe1
    };
    const auto file = dir / "Polarity.flac";
    std::ofstream(file, std::ios::binary).write(reinterpret_cast<const char*>(data), sizeof(data));
    CHECK(au_project_new(48000) && au_import_file(file.c_str(), -1, 0));
    float peaks[9]{};
    CHECK(au_waveform_get_track_peaks(snapshot()["tracks"][0]["id"].GetInt64(), 0, 0, 3.0 / 48000, 3, peaks));
    CHECK(peaks[0] == 0.5f && peaks[3] == -0.25f && peaks[6] == 0);
    return 0;
}

// Check the serialized bit depth, independently of Studio's own importer.
static int pcmDepth(const fs::path& path) {
    std::ifstream input(path, std::ios::binary);
    std::string header(4096, '\0');
    input.read(header.data(), header.size());
    header.resize(input.gcount());
    const bool aiff = header.compare(0, 4, "FORM") == 0;
    const auto chunk = header.find(aiff ? "COMM" : "fmt ");
    if (chunk == std::string::npos || header.size() < chunk + (aiff ? 16 : 24)) return -1;
    // COMM sampleSize is big endian, WAVE bitsPerSample little endian.
    return static_cast<unsigned char>(header[chunk + (aiff ? 15 : 22)]);
}

static int checkFitToTime(const fs::path& dir) {
    CHECK(au_project_new(48000));
    AUClipRef refs[2]{};
    const auto trim=R"({"bypass":false,"slots":[{"type":"gain","db":-12,"hz":0,"q":1,"bypass":false}]})";
    float tails[2][128]{};
    for (int i=0;i<2;++i) {
        auto id=au_track_add_wave("Guide",1,48000);
        CHECK(au_effect_apply_targeted("builtin:Tone",id,0,6,-1,-1,R"({"Frequency":440,"Amplitude":0.5})"));
        refs[i]={id,snapshot()["tracks"][i]["clips"][0]["id"].GetInt64()};
        CHECK(au_clip_rack(id,refs[i].clip_id,trim,false));
        float right[128]{};
        CHECK(au_clip_edit_range(id,refs[i].clip_id,6*48000-128,tails[i],right,128)==128);
    }
    CHECK(!au_fit_bed(refs,2,3,3.1,false));
    CHECK(au_fit_bed(refs,2,4.25,1.5,false));
    auto s=snapshot();
    CHECK(s["duration"].GetDouble()==4.25);
    CHECK(s["tracks"][2]["labels"][0]["t0"].GetDouble()==1.5);
    // The blend must not jump back to full volume for just 20 ms.
    const auto path=dir/"fitted-with-gain.wav";
    CHECK(au_track_set_selected(refs[0].track_id,true) && au_track_set_selected(refs[1].track_id,false));
    CHECK(au_export_audio_ex(path.c_str(),"WAV",48000,1,true,true,1.34,1.66,"{}"));
    const double peak=parse(au_measure_audio_json(path.c_str(),nullptr,0,0))["stats"][0]["peak"].GetDouble();
    std::cout<<"Fitted -12dB seam peak "<<peak<<"\n";
    CHECK(std::abs(peak-.1256)<.002);
    for (int i=0;i<2;++i) {
        auto& clips=s["tracks"][i]["clips"];
        CHECK(clips.Size()==3);
        for (int k=0;k<3;++k) {
            CHECK(clips[k]["groupId"].GetInt64()>=0);
            CHECK(clips[k].HasMember("clipRack") && clips[k]["clipRack"]==trim);
            CHECK(clips[k]["groupId"].GetInt64()==s["tracks"][0]["clips"][k]["groupId"].GetInt64());
        }
        auto& last=clips[2];
        const int n=int(std::llround(last["duration"].GetDouble()*48000));
        float tail[128]{},right[128]{};
        CHECK(au_clip_edit_range(refs[i].track_id,last["id"].GetInt64(),n-128,tail,right,128)==128);
        CHECK(std::equal(tail,tail+128,tails[i]));
    }
    CHECK(au_history_undo());
    s=snapshot();
    CHECK(s["duration"].GetDouble()==6 && s["tracks"].Size()==2);
    for (int i=0;i<2;++i) refs[i].clip_id=s["tracks"][i]["clips"][0]["id"].GetInt64();
    CHECK(au_fit_bed(refs,2,8,4,false));
    CHECK(snapshot()["duration"].GetDouble()==8);
    return 0;
}

static int checkMixGraph(const fs::path& dir) {
    CHECK(au_project_new(48000));
    const auto a = au_track_add_wave("Host",1,48000), b = au_track_add_wave("Guest",1,48000);
    for (auto id : {a,b})
        CHECK(au_effect_apply_targeted("builtin:Tone",id,0,3,-1,-1,R"({"Frequency":440,"Amplitude":0.25})"));
    const auto configure = [&](bool pre, bool mute, bool solo, double wet, int output, bool write) {
        const auto truth = [](bool b) { return b ? "true" : "false"; };
        std::ostringstream text;
        text << R"({"buses":[{"id":1,"name":"Dialogue","gain":-6.0206,"mute":false,"solo":false,"output":)"
             << output << R"(},{"id":2,"name":"Room","gain":0,"output":0,"mute":)" << truth(mute)
             << R"(,"solo":)" << truth(solo) << R"(,"room":{"mix":)" << wet << R"(,"decay":1.5}}],"tracks":[)";
        for (auto id : {a,b}) {
            if (id == b) text << ',';
            text << R"({"id":)" << id << R"(,"route":{"output":1,"sends":[{"bus":2,"pre":)" << truth(pre)
                 << R"(,"gain":-6.0206}])";
            if (write) text << R"(,"pan":[[0,-1],[1,-1],[2,1]],"trim":[[0,0],[1,0],[2,-6.0206]])";
            text << "}}";
        }
        text << "]}";
        return au_mix_configure(text.str().c_str(),false,0,0);
    };
    int renders = 0;
    const auto peak = [&](double t, int channel) {
        auto path = dir / ("submix-" + std::to_string(++renders) + ".wav");
        if (!au_export_audio_ex(path.c_str(),"WAV",48000,2,true,false,t,t+.25,R"({"bitDepth":32})")) return -1.;
        return parse(au_measure_audio_json(path.c_str(),nullptr,0,0))["stats"][channel]["peak"].GetDouble();
    };
    CHECK(!configure(false,false,false,0,1,false)); // reject feedback without changing any routes
    CHECK(!snapshot()["tracks"][0].HasMember("route"));
    CHECK(configure(false,true,false,0,0,false));
    CHECK(std::abs(peak(0,0)-.25)<.001);
    CHECK(au_history_undo() && std::abs(peak(0,1)-.5)<.001);
    CHECK(au_history_redo() && std::abs(peak(0,0)-.25)<.001);
    CHECK(au_track_set_gain_db(a,-6.0206) && au_track_set_gain_db(b,-6.0206));
    CHECK(configure(false,false,false,0,0,false) && std::abs(peak(.5,1)-.25)<.001);
    CHECK(configure(true,false,false,0,0,false) && std::abs(peak(.5,1)-.375)<.001);
    CHECK(configure(true,false,true,0,0,false) && std::abs(peak(.5,1)-.25)<.001);
    CHECK(configure(true,false,true,1,0,false));
    const auto room = peak(0,0);
    CHECK(room>.008 && std::abs(room-.25)>.002);
    const auto withRoom = dir/"return.wav";
    CHECK(au_export_audio_ex(withRoom.c_str(),"WAV",48000,2,false,false,0,0,"{}"));
    CHECK(parse(au_measure_audio_json(withRoom.c_str(),nullptr,0,0))["frames"].GetInt()==261600);
    CHECK(std::abs(snapshot()["duration"].GetDouble()-5.45)<.00001);
    CHECK(configure(true,false,false,1,2,false)); // send and main reach one return
    CHECK(std::abs(snapshot()["duration"].GetDouble()-5.45)<.00001);
    CHECK(configure(true,true,false,1,0,true));
    CHECK(snapshot()["duration"].GetDouble()==3.);
    CHECK(peak(.5,1)<.001 && std::abs(peak(.5,0)-.125)<.001);
    CHECK(peak(2.5,0)<.001 && std::abs(peak(2.5,1)-.0625)<.001);
    CHECK(!au_mix_configure(R"({"buses":[],"tracks":[]})",false,0,0));
    CHECK(au_track_freeze(b,0));
    CHECK(peak(2.5,0)<.001 && std::abs(peak(2.5,1)-.0625)<.001);
    const auto file = dir / "Voices.aup3";
    CHECK(au_project_save_as(file.c_str()) && au_project_new(48000) && au_project_open(file.c_str()));
    auto state = snapshot();
    CHECK(state["tracks"][0].HasMember("route") && state["tracks"][1].HasMember("frozenUntil"));
    CHECK(std::abs(peak(.5,0)-.125)<.001 && std::abs(peak(2.5,1)-.0625)<.001);
    return 0;
}


static int checkFreeze(const fs::path& dir) {
    for (const int count : {1,2}) {
        CHECK(au_project_new(48000));
        auto id=au_track_add_wave("Room",count,48000);
        CHECK(au_effect_apply_targeted("builtin:Tone",id,0,2,-1,-1,R"({"Frequency":220,"Amplitude":0.25})"));
        CHECK(au_rtfx_add(id,"builtin:Reverb")==0);
        const auto db=[&](double at, const std::string& label) {
            const auto path=dir/(label+std::to_string(count)+".wav");
            // A range for the reverb must include the sound exciting it.
            if (!au_export_audio_ex(path.c_str(),"WAV",48000,count,true,false,0,at,"{}")) return -1.;
            return parse(au_measure_audio_json(path.c_str(),nullptr,0,0))["stats"][0]["peak"].GetDouble();
        };
        auto live=db(2,"room-live");
        CHECK(live>.01);
        auto cancelled=au_freeze_begin(id,6);
        CHECK(cancelled);
        auto progress=au_freeze_step(cancelled);
        CHECK(progress>0 && progress<1);
        au_freeze_dispose(cancelled);
        CHECK(!snapshot()["tracks"][0].HasMember("frozenUntil"));
        CHECK(au_track_freeze(id,6));
        CHECK(snapshot()["tracks"][0].HasMember("frozenUntil"));
        CHECK(snapshot()["duration"].GetDouble()==8);
        auto wet=db(8,"room-wet");
        CHECK(std::abs(wet-live)<.01);
        auto tail=dir/("tail"+std::to_string(count)+".wav");
        CHECK(au_export_audio_ex(tail.c_str(),"WAV",48000,count,true,false,2.01,2.1,"{}"));
        CHECK(parse(au_measure_audio_json(tail.c_str(),nullptr,0,0))["stats"][0]["peak"].GetDouble()>.0005);
        CHECK(au_track_set_gain_db(id,-6));
        CHECK(std::abs(db(8,"room-down")-wet*.501187)<.001);
        auto file=dir/("Frozen"+std::to_string(count)+".aup3");
        CHECK(au_project_save_as(file.c_str()) && au_project_new(48000) && au_project_open(file.c_str()));
        auto s=snapshot();
        id=s["tracks"][0]["id"].GetInt64();
        CHECK(s["tracks"][0].HasMember("frozenUntil") && s["duration"].GetDouble()==8);
        CHECK(std::abs(db(8,"room-reopen")-wet*.501187)<.001);
        CHECK(au_track_freeze(id,-1));
        CHECK(!snapshot()["tracks"][0].HasMember("frozenUntil"));
        CHECK(snapshot()["tracks"][0]["extraTail"].GetDouble()==6);
        CHECK(snapshot()["duration"].GetDouble()==8);
        CHECK(std::abs(db(2,"room-restore")-live*.501187)<.001);
        const auto full=dir/("decay"+std::to_string(count)+".wav");
        CHECK(au_export_audio_ex(full.c_str(),"WAV",48000,count,false,false,0,0,"{}"));
        CHECK(parse(au_measure_audio_json(full.c_str(),nullptr,0,0))["frames"].GetInt()==8*48000);
        CHECK(!au_track_set_tail(id,121));
        CHECK(au_track_set_tail(id,1.5) && snapshot()["duration"].GetDouble()==3.5);
        CHECK(au_track_set_tail(id,0) && snapshot()["duration"].GetDouble()==2);
        CHECK(au_history_undo() && snapshot()["duration"].GetDouble()==3.5);
        CHECK(au_history_undo() && snapshot()["duration"].GetDouble()==8);
        CHECK(au_history_undo() && snapshot()["tracks"][0].HasMember("frozenUntil"));
        CHECK(au_clip_split_at(id,.7));
        CHECK(!snapshot()["tracks"][0].HasMember("frozenUntil"));
    }
    CHECK(au_project_new(48000));
    const auto dry=au_track_add_wave("Dry",1,48000);
    CHECK(au_effect_apply_targeted("builtin:Tone",dry,0,1,-1,-1,"{}"));
    CHECK(au_track_freeze(dry,2) && au_track_freeze(dry,-1));
    CHECK(snapshot()["duration"].GetDouble()==1);
    return 0;
}

static int checkClipFX(const fs::path& dir) {
    CHECK(au_project_new(48000));
    auto t=au_track_add_wave("Clips",1,48000);
    CHECK(au_effect_apply_targeted("builtin:Tone",t,0,4,-1,-1,R"({"Frequency":440,"Amplitude":0.5})"));
    CHECK(au_clip_split_at(t,2));
    auto id=snapshot()["tracks"][0]["clips"][0]["id"].GetInt64();
    const auto fx=R"({"bypass":false,"slots":[{"type":"gain","hz":0,"q":1,"db":-12,"bypass":false}]})";
    const auto off=R"({"bypass":true,"slots":[{"type":"gain","hz":0,"q":1,"db":-12,"bypass":false}]})";
    CHECK(!au_clip_rack(t,id,"{ }",false));
    CHECK(au_clip_rack(t,id,fx,false));
    CHECK(au_clip_move(t,id,5,-1));
    CHECK(au_clip_trim_right(t,id,7.5));
    auto path=dir/"ClipFX.aup3";
    CHECK(au_project_save_as(path.c_str()) && au_project_new(48000) && au_project_open(path.c_str()));
    auto s=snapshot();
    t=s["tracks"][0]["id"].GetInt64();
    for(const auto& c:s["tracks"][0]["clips"].GetArray()) {
        if(c["start"].GetDouble()==5) {
            CHECK(c["clipRack"]==fx);
            id=c["id"].GetInt64();
        } else CHECK(!c.HasMember("clipRack"));
    }
    auto peak=[&](double sec, const char* file, int rate=48000) {
        auto p=dir/file;
        if(!au_export_audio_ex(p.c_str(),"WAV",rate,1,true,false,sec,sec+.2,"{}")) return -1.;
        return parse(au_measure_audio_json(p.c_str(),nullptr,0,0))["stats"][0]["peak"].GetDouble();
    };
    CHECK(std::abs(peak(3,"dry.wav")-.5)<.002);
    CHECK(std::abs(peak(6,"wet.wav")-.1256)<.002);
    CHECK(std::abs(peak(7.2,"extended.wav",44100)-.1256)<.012);
    CHECK(au_clip_rack(t,id,off,false));
    CHECK(std::abs(peak(6,"bypass.wav")-.5)<.002);
    CHECK(au_history_undo() && std::abs(peak(6,"again.wav")-.1256)<.002);
    // A single joined clip cannot express mixed mute or FX settings.
    CHECK(!au_clip_join(t,0,8));
    const auto others=snapshot();
    for (auto& c:others["tracks"][0]["clips"].GetArray()) {
        const auto key=c["id"].GetInt64();
        if (key!=id) CHECK(au_clip_rack(t,key,fx,false));
        CHECK(au_clip_set_color(t,key,4));
        CHECK(au_clip_set_flags(t,key,true,key==id));
    }
    CHECK(!au_clip_join(t,0,8));
    CHECK(au_clip_set_flags(t,id,false,false));
    CHECK(!au_clip_join(t,0,8));
    CHECK(au_clip_set_flags(t,id,true,false));
    CHECK(au_clip_join(t,0,8));
    CHECK(au_history_undo() && snapshot()["tracks"][0]["clips"].Size()==2);
    CHECK(au_history_redo());
    CHECK(au_project_save() && au_project_new(48000) && au_project_open(path.c_str()));
    const auto result=snapshot();
    const auto& joined=result["tracks"][0]["clips"];
    CHECK(joined.Size()==1 && joined[0]["muted"].GetBool());
    CHECK(joined[0]["colorIndex"].GetInt()==4 && joined[0]["clipRack"]==fx);
    const auto silent=dir/"joined-muted.wav";
    CHECK(au_export_audio_ex(silent.c_str(),"WAV",48000,1,true,false,6,6.2,R"({"bitDepth":32})"));
    CHECK(parse(au_measure_audio_json(silent.c_str(),nullptr,0,0))["stats"][0]["peak"].GetDouble()<1.e-6);
    return 0;
}

// Rendering happens before Join compares the final audio, and inside
// ordinary effects. Exercise both entrances with actual time/pitch processing.
static int checkRenderedClips(const fs::path& dir) {
    const auto fx=R"({"bypass":false,"slots":[{"type":"gain","hz":0,"q":1,"db":-12,"bypass":false}]})";
    for (const bool speed : {false,true}) {
        for (const auto* effect : {"builtin:Reverse","builtin:Normalize"}) {
            CHECK(au_project_new(48000));
            const auto t=au_track_add_wave("Lead",1,48000);
            CHECK(au_effect_apply_targeted("builtin:Tone",t,0,2,-1,-1,"{}"));
            const auto id=snapshot()["tracks"][0]["clips"][0]["id"].GetInt64();
            CHECK(au_clip_trim_left(t,id,.25));
            CHECK(au_clip_rack(t,id,fx,false));
            CHECK(speed ? au_clip_set_stretch_ratio(t,id,1.25) : au_clip_set_pitch_cents(t,id,200));
            CHECK(au_clip_set_color(t,id,4) && au_clip_set_flags(t,id,true,true));
            const AUCue cue{.75,1,"line",2};
            const AUCueBinding binding{t,false};
            CHECK(au_label_add_set_bound("Cues",&cue,&binding,1));
            const double end=snapshot()["tracks"][0]["clips"][0]["end"].GetDouble();
            CHECK(au_effect_apply_targeted(effect,t,.25,end,-1,-1,nullptr));
            const auto doc=snapshot();
            const auto& clips=doc["tracks"][0]["clips"];
            CHECK(clips.Size()==1);
            const auto& c=clips[0];
            CHECK(c["muted"].GetBool() && c["timeLocked"].GetBool());
            CHECK(c.HasMember("clipRack") && c["clipRack"]==fx && c["colorIndex"].GetInt()==4);
            CHECK(c["stretchRatio"].GetDouble()==1 && c["centShift"].GetInt()==0);
            const auto& label=doc["tracks"][1]["labels"][0];
            CHECK(label["cueMode"].GetInt()==2 && label["t0"].GetDouble()==.75 && label["t1"].GetDouble()==1);
            CHECK(au_clip_set_flags(t,c["id"].GetInt64(),true,false));
            CHECK(au_clip_move(t,c["id"].GetInt64(),2.25,-1));
            CHECK(snapshot()["tracks"][1]["labels"][0]["t0"].GetDouble()==2.75);
        }
    }

    // A partial effect renders just the middle. Markers in the original
    // halves must not jump to a matching offset in the rendered middle.
    CHECK(au_project_new(48000));
    const auto line=au_track_add_wave("Line",1,48000);
    CHECK(au_effect_apply_targeted("builtin:Tone",line,0,2,-1,-1,"{}"));
    const auto source=snapshot()["tracks"][0]["clips"][0]["id"].GetInt64();
    CHECK(au_clip_set_stretch_ratio(line,source,1.25));
    const AUCue phrases[]={{.25,.25,"a",0},{1,1.125,"b",0},{2,2,"c",0}};
    const AUCueBinding bind[]={{line,false},{line,false},{line,false}};
    CHECK(au_label_add_set_bound("Words",phrases,bind,3));
    CHECK(au_effect_apply_targeted("builtin:Normalize",line,.5,1.5,-1,-1,nullptr));
    const auto parts=snapshot();
    CHECK(parts["tracks"][0]["clips"].Size()==3);
    for (const auto& part : parts["tracks"][0]["clips"].GetArray())
        if (part["start"].GetDouble()==.5) CHECK(au_clip_move(line,part["id"].GetInt64(),3,-1));
    const auto shifted=snapshot();
    const auto& words=shifted["tracks"][1]["labels"];
    CHECK(words[0]["t0"].GetDouble()==.25 && words[1]["t0"].GetDouble()==2);
    CHECK(words[2]["t0"].GetDouble()==3.5 && words[2]["t1"].GetDouble()==3.625);
    for (const auto& word : words.GetArray()) CHECK(word["cueMode"].GetInt()==2);

    for (int mode : {0,1,2,3}) {
        CHECK(au_project_new(48000));
        auto t=au_track_add_wave("Parts",1,48000);
        CHECK(au_effect_apply_targeted("builtin:Tone",t,0,4,-1,-1,"{}"));
        CHECK(au_clip_split_at(t,2));
        const auto initial=snapshot();
        for (const auto& part : initial["tracks"][0]["clips"].GetArray()) {
            const auto id=part["id"].GetInt64();
            CHECK(au_clip_rack(t,id,fx,false) && au_clip_set_flags(t,id,true,false));
            if (part["start"].GetDouble()==0) {
                if (mode==1) CHECK(au_clip_set_pitch_cents(t,id,200));
                if (mode==2) CHECK(au_clip_set_stretch_ratio(t,id,.75));
            } else if (mode==3) CHECK(au_clip_set_pitch_cents(t,id,-200));
        }
        // Two independent source keys, plus an unjoined sibling sharing the
        // second key. Only markers inside the join may follow the result.
        const AUCue cues[]={{.5,.75,"one",0},{2.25,2.5,"two",0},{3.25,3.25,"three",0},{8,8,"fixed",1}};
        const AUCueBinding links[]={{t,false},{t,false},{t,false},{-1,true}};
        CHECK(au_label_add_set_bound("Cues",cues,links,4));
        CHECK(au_clip_split_at(t,3));
        CHECK(au_clip_join(t,0,3));
        const auto joined=snapshot();
        CHECK(joined["tracks"][0]["clips"].Size()==2);
        for (const auto& part : joined["tracks"][0]["clips"].GetArray()) {
            CHECK(part["muted"].GetBool() && part.HasMember("clipRack") && part["clipRack"]==fx);
        }
        CHECK(au_history_undo() && snapshot()["tracks"][0]["clips"].Size()==3 && au_history_redo());
        const auto path=dir/("joined-cues-"+std::to_string(mode)+".aup3");
        CHECK(au_project_save_as(path.c_str()) && au_project_new(48000) && au_project_open(path.c_str()));
        const auto saved=snapshot();
        t=saved["tracks"][0]["id"].GetInt64();
        for (const auto& part : saved["tracks"][0]["clips"].GetArray())
            if (part["start"].GetDouble()==0) CHECK(au_clip_move(t,part["id"].GetInt64(),5,-1));
        const auto moved=snapshot();
        const auto& marks=moved["tracks"][1]["labels"];
        CHECK(marks.Size()==4 && marks[0]["t0"].GetDouble()==3.25 && marks[0]["cueMode"].GetInt()==2);
        CHECK(marks[1]["t0"].GetDouble()==5.5 && marks[1]["t1"].GetDouble()==5.75 && marks[1]["cueMode"].GetInt()==2);
        CHECK(marks[2]["t0"].GetDouble()==7.25 && marks[2]["t1"].GetDouble()==7.5 && marks[2]["cueMode"].GetInt()==2);
        CHECK(marks[3]["t0"].GetDouble()==8 && marks[3]["cueMode"].GetInt()==1);
    }
    return 0;
}

static int checkLoopClip(const fs::path& dir) {
    CHECK(au_project_new(48000));
    auto t = au_track_add_wave("Phrase", 1, 48000);
    CHECK(au_effect_apply_targeted("builtin:Tone", t, 0, 2, -1, -1, "{}"));
    auto id = snapshot()["tracks"][0]["clips"][0]["id"].GetInt64();
    CHECK(!au_clip_loop(t, id, 1.75, false));
    CHECK(au_clip_loop(t, id, 7.5, false));
    auto s = snapshot();
    CHECK(s["tracks"][0]["clips"].Size() == 4 && s["duration"].GetDouble() == 7.5);
    const auto path = dir / "Loop.aup3";
    CHECK(au_project_save_as(path.c_str()) && au_project_new(48000) && au_project_open(path.c_str()));
    s = snapshot();
    t = s["tracks"][0]["id"].GetInt64();
    auto& clips = s["tracks"][0]["clips"];
    CHECK(clips[3]["loopCell"].GetBool());
    for (int i=0; i<4; ++i) CHECK(clips[i]["start"].GetDouble() == 2*i);
    id = clips[3]["id"].GetInt64();
    CHECK(au_clip_loop(t,id,7,false));
    CHECK(snapshot()["duration"].GetDouble()==7.);
    CHECK(au_clip_loop(t,id,8.25,false));
    CHECK(snapshot()["tracks"][0]["clips"].Size()==5 && snapshot()["duration"].GetDouble()==8.25);
    CHECK(au_history_undo());
    s = snapshot();
    CHECK(s["duration"].GetDouble()==7.);
    // A duplicated track must not select or move the source loop with it.
    const auto duplicate = au_track_duplicate(t);
    CHECK(duplicate >= 0);
    s = snapshot();
    const auto& copy = s["tracks"][1]["clips"];
    const auto group = copy[0]["groupId"].GetInt64();
    CHECK(group >= 0 && group != s["tracks"][0]["clips"][0]["groupId"].GetInt64());
    for (const auto& part : copy.GetArray())
        CHECK(part["loopCell"].GetBool() && part["groupId"].GetInt64() == group);
    CHECK(au_clip_loop(duplicate, copy[0]["id"].GetInt64(), 5, false));
    s = snapshot();
    CHECK(s["tracks"][1]["clips"].Size() == 3 && s["tracks"][0]["clips"].Size() == 4);
    CHECK(au_clip_loop(t,s["tracks"][0]["clips"][3]["id"].GetInt64(),0,true));
    s = snapshot();
    CHECK(s["tracks"][0]["clips"].Size()==4 && s["tracks"][0]["clips"][0]["groupId"].GetInt64()==-1);
    return 0;
}

static int checkLinkedEditing(const fs::path& dir) {
    CHECK(au_project_new(48000));
    AUClipRef refs[6]{};
    int64_t tracks[6]{};
    for (int i = 0; i < 6; ++i) {
        auto t = tracks[i] = au_track_add_wave("Stem", 1, 48000);
        CHECK(au_effect_apply_targeted("builtin:Tone", t, 0, 1, -1, -1, "{}"));
        refs[i] = { t, snapshot()["tracks"][i]["clips"][0]["id"].GetInt64() };
    }
    CHECK(au_arrange_clips(refs, 6, "group", 0));
    CHECK(au_arrange_clips(refs, 6, "move", .01));
    CHECK(!au_arrange_clips(refs, 6, "duplicate", .99));
    CHECK(au_arrange_clips(refs, 6, "duplicate", 3.));
    auto s = snapshot();
    const auto group = s["tracks"][0]["clips"][0]["groupId"].GetInt64();
    CHECK(group >= 0);
    for (int i = 0; i < 6; ++i) {
        auto& clips = s["tracks"][i]["clips"];
        CHECK(clips.Size() == 2 && clips[0]["groupId"].GetInt64() == group);
        CHECK(clips[1]["groupId"].GetInt64() != group);
        refs[i].clip_id = clips[1]["id"].GetInt64();
    }
    CHECK(au_arrange_clips(refs, 6, "left", .25));
    CHECK(au_history_undo());
    CHECK(au_label_add(-1, 4, 4, "Chapter") >= 0);
    CHECK(au_clip_set_flags(tracks[5], refs[5].clip_id, false, true));
    AUTimeRange gap{1.5, 2.75};
    CHECK(!au_arrange_ranges(tracks, 6, &gap, 1, 2, true));
    CHECK(au_clip_set_flags(tracks[5], refs[5].clip_id, false, false));
    CHECK(au_arrange_ranges(tracks, 6, &gap, 1, 2, true));
    s = snapshot();
    for (int i = 0; i < 6; ++i) CHECK(std::abs(s["tracks"][i]["clips"][1]["start"].GetDouble() - 1.76) < 1.e-8);
    CHECK(s["tracks"][6]["labels"][0]["t0"].GetDouble() == 2.75);
    CHECK(au_history_undo());
    CHECK(au_arrange_clips(refs, 6, "split", 3.5));
    CHECK(snapshot()["tracks"][5]["clips"].Size() == 3);
    CHECK(au_history_undo());
    const auto path = dir / "Grouped.aup3";
    CHECK(au_project_save_as(path.c_str()) && au_project_new(48000) && au_project_open(path.c_str()));
    s = snapshot();
    CHECK(s["tracks"][5]["clips"][0]["groupId"].GetInt64() == group);
    CHECK(std::abs(s["tracks"][0]["clips"][1]["start"].GetDouble() - 3.01) < 1.e-8);
    return 0;
}

static int checkClipSettings(const fs::path& dir) {
    CHECK(au_project_new(48000));
    const auto t = au_track_add_wave("Pickup", 1, 48000);
    CHECK(au_effect_apply_targeted("builtin:Tone", t, 0, 1, -1, -1, "{}"));
    const auto clip = snapshot()["tracks"][0]["clips"][0]["id"].GetInt64();
    CHECK(au_envelope_set_point(t, clip, 0.5, 0.42));
    CHECK(au_clip_set_flags(t, clip, true, true));
    CHECK(!au_clip_move(t, clip, .25, -1));
    CHECK(!au_clip_trim_left(t, clip, .1) && !au_clip_delete(t, clip, true));
    CHECK(au_track_set_selected(t, true));
    CHECK(!au_edit_delete(.1, .25, true) && !au_edit_cut(.1, .25, false));
    const auto lockedStep = snapshot()["historyIndex"].GetInt();
    CHECK(!au_clip_split_at(t,.4) && !au_clip_split_all_tracks_at(.4));
    CHECK(!au_edit_trim_to_selection(.2,.8));
    CHECK(!au_edit_insert_silence(0,.5) && !au_edit_insert_silence(.25,.5));
    CHECK(snapshot()["historyIndex"].GetInt()==lockedStep);
    CHECK(au_edit_silence(.25,.5));
    CHECK(snapshot()["duration"].GetDouble()==1.0 && au_history_undo());
    const auto project = dir / "Clip settings.aup3";
    const auto path = dir / "Muted pickup.wav";
    CHECK(au_project_save_as(project.c_str()));
    CHECK(au_project_new(48000) && au_project_open(project.c_str()));
    auto s = snapshot();
    auto& c = s["tracks"][0]["clips"][0];
    CHECK(c["muted"].GetBool() && c["timeLocked"].GetBool());
    // Full mixes require at least one audible clip. An explicit range can
    // still be exported as silence and must preserve its exact duration.
    CHECK(!au_export_audio(path.c_str(), "WAV", 48000, 1, false, 0, 0, R"({"bitDepth":32})"));
    CHECK(!fs::exists(path));
    CHECK(au_export_audio(path.c_str(), "WAV", 48000, 1, true, 0, 1, R"({"bitDepth":32})"));
    CHECK(au_clip_set_flags(s["tracks"][0]["id"].GetInt64(), c["id"].GetInt64(), false, false));
    CHECK(std::abs(snapshot()["tracks"][0]["clips"][0]["envelopeStartGain"].GetDouble() - .42) < 1e-5);
    CHECK(au_project_new(48000) && au_import_file(path.c_str(), -1, 0));
    CHECK(snapshot()["duration"].GetDouble() == 1);
    float peaks[2]{};
    CHECK(au_waveform_get_track_peaks(snapshot()["tracks"][0]["id"].GetInt64(), 0, 0, 1, 1, peaks));
    CHECK(std::max(std::abs(peaks[0]), std::abs(peaks[1])) < 1.e-6);
    const char* sources[] = { path.c_str(), path.c_str() };
    const char* names[] = { "Take A", "Take B" };
    const auto target = snapshot()["tracks"][0]["id"].GetInt64();
    CHECK(au_import_audio_set(sources, names, 1, target, 12.5, false, .2, .8));
    s = snapshot();
    auto& placed = s["tracks"][0]["clips"][1];
    CHECK(placed["start"].GetDouble() == 12.5 && std::abs(placed["duration"].GetDouble() - .6) < 1.e-6);
    CHECK(std::string(placed["sourceName"].GetString()) == "Muted pickup.wav");
    CHECK(!au_import_audio_set(sources, names, 2, target, 12., true, 0, -1));
    CHECK(au_history_undo() && snapshot()["tracks"][0]["clips"].Size() == 1);
    CHECK(au_import_audio_set(sources, names, 2, target, 12.5, true, 0, -1));
    CHECK(snapshot()["tracks"][0]["clips"][2]["start"].GetDouble() == 13.5);
    CHECK(au_history_undo() && au_import_audio_set(sources, names, 2, -1, 12.5, false, 0, -1));
    CHECK(snapshot()["tracks"][2]["clips"][0]["start"].GetDouble() == 12.5);
    return 0;
}

static int checkWaveSync() {
    const int n = 48000*4, delay = 15696;
    std::vector<float> ref(n),mic(n),noise(n);
    uint32_t seed=777;
    auto sample=[&] {
        seed=seed*1664525u+1013904223u;
        return float(seed>>8)/16777216.f-.5f;
    };
    for (int i=0; i<n; ++i) {
        ref[i]=sample();
        noise[i]=sample();
        if (i>=delay) mic[i]=ref[i-delay]*-.56f+noise[i]*.015f;
    }
    AUAlignment result{};
    CHECK(au_match_audio(ref.data(),n,48000,mic.data(),n,48000,&result));
    CHECK(std::abs(result.offset+.327)<.000001 && result.inverted && result.confidence>.95);
    CHECK(au_match_audio(mic.data(),n,48000,ref.data(),n,48000,&result));
    CHECK(std::abs(result.offset-.327)<.000001);
    CHECK(au_match_audio(ref.data(),n,48000,noise.data(),n,48000,&result) && result.confidence<.3);
    CHECK(au_match_audio(ref.data(),n,48000,ref.data(),n,48000,&result));
    CHECK(result.offset==0 && result.confidence>.95);
    const int sparseDelay=15699;
    ref.assign(48000*12,0.f);
    mic=ref;
    ref[13637]=mic[13637+sparseDelay]=.81f;
    CHECK(au_match_audio(ref.data(),ref.size(),48000,mic.data(),mic.size(),48000,&result));
    CHECK(std::llround(result.offset*48000)==-sparseDelay && result.confidence>.95);
    CHECK(std::llround(result.anchor*48000)==13637);
    ref.assign(ref.size(),.125f);
    CHECK(au_match_audio(ref.data(),ref.size(),48000,ref.data(),ref.size(),48000,&result));
    CHECK(result.confidence<.1);
    return 0;
}

static int checkDuck(const fs::path& dir) {
    CHECK(checkWaveSync()==0);
    CHECK(au_project_new(48000));
    auto track = au_track_add_wave("Bed", 1, 48000);
    CHECK(au_effect_apply_targeted("builtin:Tone", track, 0, 4, -1, -1, R"({"Frequency":440,"Amplitude":0.5})"));
    const auto clip = snapshot()["tracks"][0]["clips"][0]["id"].GetInt64();
    CHECK(au_envelope_set_point(track,clip,0,.5));
    CHECK(au_envelope_set_point(track,clip,3,.5));
    CHECK(au_envelope_set_point(track,clip,4,.08));
    const auto before = snapshot();
    const AUGainPoint points[] = {{0,1},{.25,1},{.5,.2},{1,.2},{1.25,1}};
    CHECK(au_track_duck(track,points,5,"settings",0,0));
    auto project = dir / "duck.aup3";
    CHECK(au_project_save_as(project.c_str()) && au_project_new(48000) && au_project_open(project.c_str()));
    auto loaded = snapshot();
    CHECK(loaded["tracks"][0].HasMember("duckSettings"));
    track = loaded["tracks"][0]["id"].GetInt64();
    auto peak = [&](double t, const char* file) {
        auto path = dir / file;
        if (!au_export_audio_ex(path.c_str(),"WAV",48000,1,true,false,t,t+.2,"{}")) return -1.;
        return parse(au_measure_audio_json(path.c_str(),nullptr,0,0))["stats"][0]["peak"].GetDouble();
    };
    CHECK(std::abs(peak(.6,"duck-region.wav")-.05)<.001);
    CHECK(std::abs(peak(2,"duck-flat.wav")-.25)<.001);
    const auto tail = peak(3.7,"duck-tail.wav");
    CHECK(tail > 0. && tail < .2);
    const AUGainPoint moved[] = {{0,1},{1.5,1},{1.75,.2},{2.2,.2},{2.5,1}};
    CHECK(au_track_duck(track,moved,5,"new",0,0));
    CHECK(std::abs(peak(.6,"duck-updated.wav")-.25)<.001);
    CHECK(std::abs(peak(2,"duck-voice.wav")-.05)<.001);
    CHECK(std::abs(peak(3.7,"duck-manual.wav")-tail)<.001);
    CHECK(au_history_undo());
    CHECK(std::abs(peak(.6,"duck-restored.wav")-.05)<.001);

    // The selected mic is the second of two identically named tracks.
    // TrackId is transient. The saved assignment must follow that mic.
    const auto mic1=au_track_add_wave("Mic",1,48000);
    const auto mic2=au_track_add_wave("Mic",1,48000);
    CHECK(mic1>=0 && mic2>=0);
    const auto settings=std::string(R"({"voices":["Mic"],"sourceIds":[)")+std::to_string(mic2)+"]}";
    CHECK(!au_track_duck(track,points,5,R"({"sourceIds":[-1]})",0,0));
    CHECK(au_track_duck(track,points,5,settings.c_str(),0,0));
    auto assigned=snapshot();
    CHECK(!assigned["tracks"][1].HasMember("voiceKey"));
    CHECK(assigned["tracks"][2].HasMember("voiceKey"));
    const std::string key=assigned["tracks"][2]["voiceKey"].GetString();
    CHECK(!key.empty());
    CHECK(au_history_undo() && !snapshot()["tracks"][2].HasMember("voiceKey"));
    CHECK(au_history_redo() && key==snapshot()["tracks"][2]["voiceKey"].GetString());
    CHECK(au_track_duplicate(mic2)>=0);
    CHECK(au_track_rename(mic2,"Guest") && au_track_move(mic2,1));
    auto saved=dir/"duck-sources.aup3";
    CHECK(au_project_save_as(saved.c_str()) && au_project_new(48000) && au_project_open(saved.c_str()));
    auto restored=snapshot();
    rapidjson::Document sourcePlan;
    sourcePlan.Parse(restored["tracks"][0]["duckSettings"].GetString());
    CHECK(!sourcePlan.HasParseError());
    CHECK(sourcePlan.HasMember("voiceKeys") && !sourcePlan.HasMember("sourceIds"));
    CHECK(sourcePlan["voiceKeys"].Size()==1 && key==sourcePlan["voiceKeys"][0].GetString());
    CHECK(key==restored["tracks"][1]["voiceKey"].GetString());
    CHECK(!restored["tracks"][2].HasMember("voiceKey") && !restored["tracks"][3].HasMember("voiceKey"));
    return 0;
}

static int checkManyPauses(const fs::path& dir) {
    constexpr int frames=693517, origin=3587;
    // Different, exactly representable values on every sample and side.
    // The compacted audio crosses multiple database blocks.
    std::vector<float> stereo(2*frames), expected;
    for (int i=0; i<frames; ++i) {
        stereo[2*i]=float(i+1)/1048576;
        stereo[2*i+1]=-float(i+7)/1048576;
    }
    const auto raw=dir/"Conversation.f32";
    std::ofstream(raw,std::ios::binary).write(reinterpret_cast<const char*>(stereo.data()),stereo.size()*4);
    for (int rate : {44100, 48000}) {
        CHECK(au_project_new(rate) && au_import_raw(raw.c_str(),2,rate,32,true,false,0));
        const auto original=snapshot();
        const auto id=original["tracks"][0]["id"].GetInt64();
        const auto when=[&](int n) { return double(n+origin)/rate; };
        CHECK(au_clip_move(id,original["tracks"][0]["clips"][0]["id"].GetInt64(),when(0),-1));
        std::vector<AUTimeRange> cuts;
        expected.clear();
        int prev=0;
        for (int i=0;i<197;++i) {
            int a=17+3501*i, b=a+(211*i)%617+1;
            expected.insert(expected.end(),stereo.begin()+2*prev,stereo.begin()+2*a);
            cuts.push_back({when(a),when(b)});
            prev=b;
        }
        expected.insert(expected.end(),stereo.begin()+2*prev,stereo.end());
        const AUCue words[]={{when(1),when(3),"Before",3},{cuts[17].start,cuts[17].end,"Remove",3},
                             {when(prev+1),when(prev+3),"After",3},{when(prev+5),when(prev+5),"Chapter",1}};
        const AUCueBinding links[]={{-1,false},{-1,false},{-1,false},{-1,true}};
        CHECK(au_label_add_set_bound("Script",words,links,4));
        const auto check=[&](const std::vector<float>& samples) {
            const auto data=snapshot();
            const auto& t=data["tracks"][0];
            CHECK(t["clips"].Size()==1 && t["channels"].GetInt()==2);
            const auto& c=t["clips"][0];
            const auto n=static_cast<int>(samples.size()/2);
            CHECK(std::llround(c["start"].GetDouble()*rate)==origin);
            CHECK(std::llround(c["end"].GetDouble()*rate)==origin+n);
            std::vector<float> l(n),r(n);
            CHECK(au_clip_edit_range(t["id"].GetInt64(),c["id"].GetInt64(),0,l.data(),r.data(),n)==n);
            for (int i=0;i<n;++i) CHECK(l[i]==samples[2*i] && r[i]==samples[2*i+1]);
            const auto& cues=data["tracks"][1]["labels"];
            CHECK(cues.Size()==(n==frames?4:3));
            CHECK(std::llround(cues[cues.Size()-2]["t0"].GetDouble()*rate)==origin+prev+1+n-frames);
            CHECK(std::llround(cues[cues.Size()-1]["t0"].GetDouble()*rate)==origin+prev+5);
            return 0;
        };
        CHECK(au_arrange_ranges(&id,1,cuts.data(),int(cuts.size()),0,true));
        CHECK(check(expected)==0);
        CHECK(au_history_undo() && check(stereo)==0);
        CHECK(au_history_redo() && check(expected)==0);
        const auto saved=dir/("Conversation-"+std::to_string(rate)+".aup3");
        CHECK(au_project_save_as(saved.c_str()) && au_project_new(rate) && au_project_open(saved.c_str()));
        CHECK(check(expected)==0);
    }
    return 0;
}

static int checkSpeechCut() {
    CHECK(au_project_new(48000));
    const int64_t ids[] = {au_track_add_wave("Host", 1, 48000), au_track_add_wave("Guest", 1, 48000)};
    for (const auto id : ids) CHECK(au_effect_apply_targeted("builtin:Tone", id, 0, 4, -1, -1, "{}"));
    const AUCue words[] = {{.1,.4,"Take",3},{.4,.6,"two",3},{1,1.4,"Take",3},{1.4,1.5,"two",3},{2,2.3,"Next",3}};
    CHECK(au_label_add_set("Speaker",words,5));
    const auto history = snapshot()["historyIndex"].GetInt();
    const AUTimeRange cut {1.,1.5};
    CHECK(au_arrange_ranges(ids,2,&cut,1,0,true));
    auto applied = snapshot();
    CHECK(applied["tracks"][2]["labels"].Size()==3);
    CHECK(applied["tracks"][2]["labels"][2]["t0"].GetDouble()==1.5);
    for (int lane=0;lane<2;++lane) CHECK(applied["tracks"][lane]["clips"][0]["end"].GetDouble()==3.5);
    CHECK(au_history_undo() && snapshot()["historyIndex"].GetInt()==history);
    CHECK(snapshot()["tracks"][2]["labels"].Size()==5);
    return 0;
}

static int checkAttachedMarkers(const fs::path& dir) {
    CHECK(checkManyPauses(dir)==0);
    CHECK(checkSpeechCut()==0);
    CHECK(au_project_new(48000));
    const auto wave = au_track_add_wave("Host", 1, 48000);
    CHECK(au_effect_apply_targeted("builtin:Tone", wave, 0, 3, -1, -1, "{}"));
    const AUCue cues[] = {{1.75, 1.8, "breath", 2}, {60, 60, "chapter", 1}};
    CHECK(au_label_add_set("Cues", cues, 2));
    auto doc = snapshot();
    auto markers = doc["tracks"][1]["id"].GetInt64();
    const auto& first = doc["tracks"][1]["labels"][0];
    auto clip = doc["tracks"][0]["clips"][0]["id"].GetInt64();
    CHECK(au_label_properties(markers, first["id"].GetInt64(), 2, 2, wave, clip));
    CHECK(au_label_properties(markers, doc["tracks"][1]["labels"][1]["id"].GetInt64(), 1, 1, -1, -1));
    CHECK(au_track_set_selected(wave, true));
    CHECK(au_edit_delete(.25, .5, true));
    CHECK(snapshot()["tracks"][1]["labels"][0]["t0"].GetDouble() == 1.5);
    CHECK(au_history_undo());
    CHECK(au_edit_cut(.25, .5, false));
    CHECK(snapshot()["tracks"][1]["labels"][0]["t0"].GetDouble() == 1.5);
    CHECK(au_history_undo());
    CHECK(au_edit_paste(.5));
    CHECK(snapshot()["tracks"][1]["labels"][0]["t0"].GetDouble() == 2);
    CHECK(au_history_undo());
    CHECK(au_edit_paste_replacing(.25, .75));
    CHECK(snapshot()["tracks"][1]["labels"][0]["t0"].GetDouble() == 1.5);
    CHECK(au_history_undo());
    CHECK(au_clip_set_flags(wave, clip, false, true));
    const auto locked = snapshot()["historyIndex"].GetInt();
    CHECK(!au_edit_paste(.25) && !au_edit_paste_replacing(.25, .75));
    CHECK(snapshot()["historyIndex"].GetInt() == locked && snapshot()["tracks"][0]["clips"].Size() == 1);
    CHECK(au_history_undo());
    CHECK(au_edit_delete(1.5, 2, true));
    CHECK(snapshot()["tracks"][1]["labels"][0]["cueMode"].GetInt() == 1);
    CHECK(au_history_undo());
    CHECK(au_clip_split_at(wave, 1));
    clip = snapshot()["tracks"][0]["clips"][1]["id"].GetInt64();
    CHECK(au_clip_move(wave, clip, 2, -1));
    CHECK(snapshot()["tracks"][1]["labels"][0]["t0"].GetDouble() == 2.75);
    const auto path = dir / "cue-check.aup3";
    CHECK(au_project_save_as(path.c_str()));
    CHECK(au_project_new(48000));
    CHECK(au_project_open(path.c_str()));
    auto next = snapshot();
    auto host = next["tracks"][0]["id"].GetInt64();
    const auto& list = next["tracks"][1]["labels"];
    CHECK(list[0]["cueMode"].GetInt() == 2 && list[0]["cueKind"].GetInt() == 2);
    // Exposing the same source sample in the other half of a split must
    // not move a marker away from the clip it followed across the save.
    const auto& siblings = next["tracks"][0]["clips"];
    CHECK(au_clip_trim_right(host, siblings[0]["id"].GetInt64(), 1.9));
    CHECK(snapshot()["tracks"][1]["labels"][0]["t0"].GetDouble() == 2.75);
    CHECK(au_clip_move(host, siblings[1]["id"].GetInt64(), 3, -1));
    CHECK(snapshot()["tracks"][1]["labels"][0]["t0"].GetDouble() == 3.75);
    CHECK(au_history_undo() && au_history_undo());
    CHECK(snapshot()["tracks"][1]["labels"][0]["t0"].GetDouble() == 2.75);
    AUTimeRange cut{2.125, 2.375};
    CHECK(au_arrange_ranges(&host, 1, &cut, 1, 0, true));
    auto after = snapshot();
    const auto& moved = after["tracks"][1]["labels"];
    CHECK(moved[0]["t0"].GetDouble() == 2.5 && moved[1]["t0"].GetDouble() == 60);
    CHECK(au_history_undo());
    CHECK(snapshot()["tracks"][1]["labels"][0]["t0"].GetDouble() == 2.75);
    clip = snapshot()["tracks"][0]["clips"][1]["id"].GetInt64();
    CHECK(au_clip_trim_left(host, clip, 3.0));
    CHECK(snapshot()["tracks"][1]["labels"][0]["cueMode"].GetInt() == 1);
    return 0;
}

static int checkMarkers(const fs::path& dir) {
    CHECK(checkDuck(dir) == 0);
    CHECK(checkAttachedMarkers(dir) == 0);
    CHECK(au_project_new(48000));
    auto wave = au_track_add_wave("Tone", 1, 48000);
    CHECK(au_effect_apply_targeted("builtin:Tone", wave, 0, 2, -1, -1, R"({"Frequency":440,"Amplitude":0.5})"));
    auto id = au_track_add_label("Sections");
    auto a = au_label_add(id, 0, 0, "A");
    CHECK(a >= 0 && au_label_add(id, 0.5, 0.5, "B") >= 0 && au_label_add(id, 1, 1, "C") >= 0);
    CHECK(au_label_update(id, a, 1.5, 1.5, nullptr));
    CHECK(snapshot()["tracks"][1]["labels"][2]["id"].GetInt64() == a);
    const auto history = snapshot()["historyIndex"].GetInt();
    CHECK(!au_label_delete(id, -1));
    CHECK(au_label_add(wave, 1, 2, "Wrong track") == -1);
    CHECK(au_label_update(id, a, 1.5, 1.5, "A"));
    CHECK(snapshot()["historyIndex"].GetInt() == history);
    CHECK(au_label_add(id, 1, 1, "D") >= 0);
    CHECK(au_track_set_gain_db(wave, -6.0206f));
    CHECK(au_track_set_pan(wave, 1));
    auto muted = au_track_add_wave("Muted", 1, 48000);
    CHECK(au_effect_apply_targeted("builtin:Tone", muted, 0, 1, -1, -1, "{}"));
    CHECK(au_track_set_mute(muted, true));
    CHECK(au_track_set_selected(muted, true) && au_track_set_selected(wave, false));
    CHECK(au_export_multiple_by_tracks(dir.c_str(), "WAV", 48000, R"({"bitDepth":24})"));
    CHECK(fs::exists(dir / "Tone.wav") && !fs::exists(dir / "Muted.wav"));
    CHECK(pcmDepth(dir / "Tone.wav") == 24);
    CHECK(!au_export_audio((dir / "Tone.wav").c_str(), "WAV", 48000, 1, false, 0, 0, R"({"bitDepth":20})"));
    CHECK(pcmDepth(dir / "Tone.wav") == 24);
#ifdef __APPLE__
    const auto aiff = dir / "Default.aiff";
    CHECK(au_export_audio(aiff.c_str(), "AIFF", 48000, 2, false, 0, 0, nullptr));
    CHECK(pcmDepth(aiff) == 16);
    CHECK(au_export_audio(aiff.c_str(), "AIFF", 48000, 2, true, .25, .75, R"({"bitDepth":24})"));
    CHECK(pcmDepth(aiff) == 24);
#endif
    CHECK(!snapshot()["tracks"][0]["selected"].GetBool());
    CHECK(snapshot()["tracks"][2]["selected"].GetBool());
    CHECK(au_export_multiple_by_labels_ex(dir.c_str(), "WAV", 48000, 1, R"({"bitDepth":32})"));
    const auto chapterDir = dir / "Chapters";
    CHECK(fs::create_directory(chapterDir));
    const std::string longTitle = std::string(244, 'x') + "🎛️ ending";
    CHECK(au_label_add(id, .01, .04, ".Intro") >= 0);
    CHECK(au_label_add(id, .04, .07, longTitle.c_str()) >= 0);
    CHECK(au_label_add(id, .07, .10, longTitle.c_str()) >= 0);
    CHECK(au_export_multiple_by_labels(chapterDir.c_str(), "WAV", 48000, nullptr));
    CHECK(fs::exists(chapterDir / "Intro.wav"));
    CHECK(fs::exists(chapterDir / (std::string(244, 'x') + "🎛️.wav")));
    CHECK(fs::exists(chapterDir / (std::string(244, 'x') + "_2.wav")));
    for (const auto* name : {"A.wav", "B.wav", "C.wav", "D.wav"}) {
        CHECK(pcmDepth(dir / name) == 32);
        CHECK(au_project_new(48000));
        CHECK(au_import_file((dir / name).c_str(), -1, 0));
        auto mix = snapshot();
        CHECK(std::abs(mix["duration"].GetDouble() - 0.5) < 1e-7);
        CHECK(mix["tracks"][0]["channels"].GetInt() == 1);
        float peak[3]{};
        CHECK(au_waveform_get_track_peaks(mix["tracks"][0]["id"].GetInt64(), 0, 0, 0.5, 1, peak));
        // A mono export keeps the track fader but ignores its stereo pan.
        CHECK(std::abs(peak[1] - 0.25f) < 0.001f);
    }

    CHECK(au_project_new(48000));
    auto file = dir / "Cues.vtt";
    std::ofstream(file) << "WEBVTT\n\nNOTE empty\n\n";
    CHECK(!au_import_labels(file.c_str()));
    CHECK(snapshot()["tracks"].Empty());
    CHECK(!snapshot()["dirty"].GetBool());
    std::ofstream(file) << "WEBVTT\n\nNOTE metadata\n\nCue one\n"
                           "00:02.000 --> 00:04.500 align:start\nFirst\nline\n\n"
                           "00:05.000 --> 00:06.000\nSecond\n";
    CHECK(au_import_labels(file.c_str()));
    auto state = snapshot();
    CHECK(state["tracks"][0]["labels"].Size() == 2);
    CHECK(state["tracks"][0]["labels"][0]["title"] == "First line");
    id = state["tracks"][0]["id"].GetInt64();
    CHECK(au_label_add(id, 59.9996, 90000.002, "Final 🎵") >= 0);
    for (const auto* name : {"Roundtrip.srt", "Roundtrip.vtt"}) {
        const auto path = dir / name;
        CHECK(au_export_labels(id, path.c_str()) && au_import_labels(path.c_str()));
        state = snapshot();
        const auto& labels = state["tracks"][state["tracks"].Size() - 1]["labels"];
        CHECK(labels.Size() == 3);
        CHECK(labels[0]["t1"].GetDouble() == 4.5);
        CHECK(labels[2]["t0"].GetDouble() == 60);
        CHECK(std::abs(labels[2]["t1"].GetDouble() - 90000.002) < 1e-6);
        CHECK(labels[2]["title"] == "Final 🎵");
    }
    return 0;
}

static int captureSession(const fs::path& original, const fs::path& interrupted) {
    // Capture an interrupted session, including committed pages in the WAL.
    sqlite3 *src = nullptr, *dst = nullptr;
    CHECK(sqlite3_open_v2(original.c_str(), &src, SQLITE_OPEN_READONLY, nullptr) == SQLITE_OK);
    CHECK(sqlite3_open(interrupted.c_str(), &dst) == SQLITE_OK);
    auto* backup = sqlite3_backup_init(dst, "main", src, "main");
    CHECK(backup);
    CHECK(sqlite3_backup_step(backup, -1) == SQLITE_DONE);
    CHECK(sqlite3_backup_finish(backup) == SQLITE_OK);
    CHECK(sqlite3_close(src) == SQLITE_OK);
    CHECK(sqlite3_close(dst) == SQLITE_OK);
    return 0;
}

static int checkExternalReplacement(const fs::path& dir) {
    const auto active = dir / "Interview.aup3";
    const auto saved = dir / "Recovered edits.aup3";
    const auto incoming = dir / "Sync.aup3";
    CHECK(au_project_new(44100));
    const auto id = au_track_add_wave("Mic", 1, 44100);
    CHECK(au_effect_apply_targeted("builtin:Tone", id, 0, 1, -1, -1, R"({"Frequency":440,"Amplitude":0.5})"));
    CHECK(au_project_save_as(active.c_str()));
    CHECK(captureSession(active, incoming) == 0);
    CHECK(au_effect_apply_targeted("builtin:Amplify", id, 0, 1, -1, -1, R"({"Ratio":0.4,"AllowClipping":true})"));
    fs::rename(active, dir / "Moved.aup3");
    fs::copy_file(incoming, active);
    CHECK(!au_project_save() && snapshot()["dirty"].GetBool() && checkAudio(0.2));
    CHECK(au_project_save_as(saved.c_str()));
    CHECK(au_project_new(48000));
    const auto contents = [](const fs::path& path) {
        std::ifstream stream(path, std::ios::binary);
        return std::string(std::istreambuf_iterator<char>(stream), {});
    };
    CHECK(contents(incoming) == contents(active));
    CHECK(au_project_open(active.c_str()) && checkAudio(0.5));
    CHECK(au_project_open(saved.c_str()) && checkAudio(0.2));
    return 0;
}

static int checkRecovery(const fs::path& dir) {
    const auto original = dir / "Saved.aup3";
    const auto interrupted = dir / "Interrupted.aup3";
    const auto recovered = dir / "Recovered.aup3";
    const auto fader = dir / "Fader.aup3";
    const auto clean = dir / "Clean.aup3";
    CHECK(au_project_new(48000));
    const auto first = au_track_add_wave("Saved", 1, 48000);
    CHECK(first >= 0 && au_project_save_as(original.c_str()));
    const auto saved = snapshot()["historyIndex"].GetInt();
    CHECK(au_rtfx_add(-1, "builtin:Limiter") == 0);
    CHECK(au_master_set_gain_db(-6));
    CHECK(au_track_set_pan(first, 0.25) && au_track_set_pan(first, 0.5));
    std::this_thread::sleep_for(std::chrono::milliseconds(275));
    au_engine_pump_events();
    CHECK(captureSession(original, fader) == 0);
    CHECK(au_history_jump_to(saved));
    CHECK(captureSession(original, clean) == 0);
    CHECK(au_project_recovery_options(clean.c_str()) == 0);
    auto id = au_track_add_wave("Unsaved", 1, 48000);
    CHECK(au_effect_apply_targeted("builtin:Tone", id, 0, 1, -1, -1, R"({"Amplitude":0.3})"));
    CHECK(au_track_rename(id, "Undone") && au_history_undo());
    CHECK(captureSession(original, interrupted) == 0);
    CHECK(au_project_new(48000));
    CHECK(au_project_recovery_options(fader.c_str()) == 2 && au_project_open(fader.c_str()));
    CHECK(au_master_get_gain_db() == -6 && snapshot()["tracks"][0]["pan"] == 0.5);
    CHECK(snapshot()["masterRack"]["slots"].Size() == 1);
    CHECK(au_project_open_version(fader.c_str(), false));
    CHECK(snapshot()["masterRack"]["slots"].Empty() && au_master_get_gain_db() == 0);
    CHECK(au_project_recovery_options(original.c_str()) == 0);
    CHECK(au_project_recovery_options(interrupted.c_str()) == 2);
    CHECK(au_project_open_version(interrupted.c_str(), false));
    CHECK(snapshot()["tracks"].Size() == 1);
    CHECK(snapshot()["dirty"].GetBool());
    CHECK(!au_project_save());
    CHECK(au_project_open(interrupted.c_str()));
    CHECK(snapshot()["tracks"].Size() == 2);
    CHECK(snapshot()["tracks"][1]["name"] == "Unsaved");
    CHECK(snapshot()["dirty"].GetBool());
    CHECK(au_project_save_as(recovered.c_str()));
    CHECK(au_project_new(48000) && au_project_open(recovered.c_str()));
    CHECK(!snapshot()["dirty"].GetBool());
    CHECK(snapshot()["tracks"].Size() == 2);
    CHECK(au_project_recovery_options(interrupted.c_str()) == 2);
    sqlite3* dst = nullptr;
    CHECK(sqlite3_open(interrupted.c_str(), &dst) == SQLITE_OK);
    CHECK(sqlite3_exec(dst, "DELETE FROM project", nullptr, nullptr, nullptr) == SQLITE_OK);
    CHECK(sqlite3_close(dst) == SQLITE_OK);
    CHECK(au_project_recovery_options(interrupted.c_str()) == 1);
    CHECK(!au_project_open_version(interrupted.c_str(), false));
    CHECK(au_project_open(interrupted.c_str()));
    float peaks[3]{};
    CHECK(au_waveform_get_track_peaks(snapshot()["tracks"][1]["id"].GetInt64(), 0, 0, 1, 1, peaks));
    CHECK(std::abs(peaks[1] - 0.3) < 0.001);
    CHECK(au_project_new(48000));
    CHECK(au_project_recovery_options(interrupted.c_str()) == 1);
    return 0;
}

static int checkPreferences(const fs::path& dir) {
    CHECK(au_prefs_set_json(R"({"/test/large":9007199254740993,"/test/value":"old"})"));
    CHECK(!au_prefs_set_json(R"({"/test/value":"partial","/test/nested":[1]})"));
    auto prefs = parse(au_prefs_get_json());
    CHECK(std::string(prefs["/test/large"].GetString()) == "9007199254740993");
    CHECK(std::string(prefs["/test/value"].GetString()) == "old");
    CHECK(au_devices_set_config_json(R"({"automaticLatencyCompensation":false,
        "latencyCorrectionMs":-81.375,"recordChannels":1,"recordOverdub":true})"));
    CHECK(!au_devices_set_config_json(R"({"latencyCorrectionMs":30,"recordChannels":-1})"));
    auto config = parse(au_devices_get_config_json());
    CHECK(!config["automaticLatencyCompensation"].GetBool());
    CHECK(config["latencyCorrectionMs"].GetDouble() == -81.375);
    prefs = parse(au_prefs_get_json());
    CHECK(std::string(prefs["/AudioIO/LatencyCompensation"].GetString()) == "-81.375");
    CHECK(std::string(prefs["/AudioIO/AutomaticLatencyCompensation"].GetString()) == "0");
    CHECK(std::string(prefs["/Studio/RecordOverdub"].GetString()) == "1");
    // A directory at the isolated preferences path forces commit failure.
    fs::path file;
    for (const auto& item : fs::recursive_directory_iterator(dir))
        if (item.path().filename() == "preferences.json") file = item.path();
    CHECK(!file.empty());
    fs::rename(file, dir / "backup.json");
    CHECK(fs::create_directory(file));
    CHECK(!au_prefs_set_json(R"({"/test/value":"lost"})"));
    CHECK(std::string(parse(au_prefs_get_json())["/test/value"].GetString()) == "old");
    CHECK(fs::remove(file));
    fs::rename(dir / "backup.json", file);
    return 0;
}

static int checkBatchSettings(const fs::path& dir) {
    CHECK(au_project_new(48000));
    const auto id = au_track_add_wave("Batch", 1, 48000);
    CHECK(au_effect_apply_targeted("builtin:Tone", id, 0, 0.1, -1, -1, R"({"Frequency":1000,"Amplitude":0.5})"));
    const auto input = dir / "Batch.wav";
    CHECK(au_export_audio(input.c_str(), "WAV", 48000, 1, false, 0, 0, nullptr));
    CHECK(au_project_save_as((dir / "Session.aup3").c_str()));
    const auto reservation = dir / ".Session.aup3.studio-lock";
    CHECK(fs::exists(reservation));
    CHECK(au_track_rename(id, "Unsaved changes"));
    CHECK(au_effect_set_params_json("builtin:Amplify", R"({"Ratio":0.8,"AllowClipping":true})"));
    const auto files = "[\"" + input.string() + "\",\"" + input.string() + "\"]";
    const auto steps = R"([{"command":"builtin:Amplify"},
                           {"command":"builtin:Amplify","params":{"Ratio":0.2}},
                           {"command":"ExportWAV"}])";
    CHECK(parse(au_macro_run_json(steps, files.c_str()))["ok"].GetBool());
    CHECK(fs::exists(reservation) && snapshot()["dirty"].GetBool());
    CHECK(!parse(au_macro_run_json(steps, R"(["missing-source.wav"])"))["ok"].GetBool());
    CHECK(fs::exists(reservation) && snapshot()["dirty"].GetBool());
    CHECK(au_history_undo() && !snapshot()["dirty"].GetBool());
    CHECK(au_project_new(48000) && !fs::exists(reservation));
    CHECK(std::abs(parse(au_effect_get_params_json("builtin:Amplify"))["params"][0]["value"].GetDouble() - 0.8) < 1e-6);
    for (const auto* name : {"Batch_processed.wav", "Batch_processed_2.wav"}) {
        CHECK(au_project_new(48000) && au_import_file((dir / name).c_str(), -1, 0));
        float peaks[3]{};
        CHECK(au_waveform_get_track_peaks(snapshot()["tracks"][0]["id"].GetInt64(), 0, 0, 0.1, 1, peaks));
        CHECK(std::abs(peaks[1] - 0.08) < 0.001);
    }
    return 0;
}

static int checkEffectSettings() {
    CHECK(au_project_new(96000));
    const auto id = au_track_add_wave("Effects", 1, 96000);
    CHECK(au_effect_apply_targeted("builtin:Tone", id, 0, 0.255, -1, -1, R"({"Frequency":1000,"Amplitude":0.5})"));
    const auto history = snapshot()["historyIndex"].GetInt();
    // Generate at a cursor without replacing or overlapping the original.
    for (const auto* generator : {"builtin:Silence", "builtin:Tone", "nyquist:pluck"}) {
        const auto* params = std::string(generator) == "nyquist:pluck"
            ? R"({"DUR":0.05})" : R"({"__duration":0.05})";
        CHECK(au_effect_apply_targeted(generator, id, 0.1, 0.1, -1, -1, params));
        CHECK(std::abs(snapshot()["duration"].GetDouble() - 0.305) < 1e-6);
        float tail[3]{};
        CHECK(au_waveform_get_track_peaks(id, 0, 0.29, 0.30, 1, tail));
        CHECK(std::abs(tail[1] - 0.5) < 0.001);
        CHECK(au_history_undo());
        CHECK(std::abs(snapshot()["duration"].GetDouble() - 0.255) < 1e-6);
    }
    CHECK(au_effect_apply_targeted("nyquist:rms", id, 0, 0.255, -1, -1, nullptr));
    CHECK(std::string(au_effect_last_message()).find("dB") != std::string::npos);
    CHECK(!au_effect_apply_targeted("nyquist:lowpass", id, 0, 0.255, -1, -1, R"({"FREQUENCY":0})"));
    CHECK(!std::string(au_engine_last_error()).empty());
    CHECK(snapshot()["historyIndex"].GetInt() == history);
    CHECK(!au_effect_apply_targeted("builtin:Tone", id, 0, 0.255, -1, -1, R"({"Frequency":true})"));
    CHECK(!parse(au_macro_run_json(R"([{"command":"builtin:Invert"},
        {"command":"builtin:Repeat","params":{"Count":3,"unknown":true}}])", nullptr))["ok"].GetBool());
    CHECK(snapshot()["historyIndex"].GetInt() == history);
    CHECK(parse(au_effect_get_params_json("builtin:Repeat"))["params"][0]["value"].GetInt() == 1);
    CHECK(!au_effect_set_params_json("builtin:Repeat", R"({"Count":2147483647})"));
    CHECK(au_effect_set_params_json("builtin:Amplify", R"({"Ratio":0.42,"AllowClipping":true})"));
    CHECK(!au_effect_save_preset("builtin:Amplify", "A/B"));
    CHECK(!au_effect_save_preset("builtin:Amplify", "Factory Defaults"));
    CHECK(!au_effect_save_preset("builtin:Amplify", "  "));
    CHECK(au_effect_save_preset("builtin:Amplify", "Guitare 🎸"));
    CHECK(au_effect_load_preset("builtin:Amplify", "Factory Defaults"));
    auto amp = parse(au_effect_get_params_json("builtin:Amplify"));
    CHECK(!amp["params"][1]["value"].GetBool());
    CHECK(amp["userPresets"].Size() == 1);
    CHECK(au_effect_load_preset("builtin:Amplify", "Guitare 🎸"));
    CHECK(std::abs(parse(au_effect_get_params_json("builtin:Amplify"))["params"][0]["value"].GetDouble() - 0.42) < 1e-6);
    CHECK(au_effect_set_params_json("builtin:Phaser", R"({"Stages":8.0})"));
    CHECK(!au_effect_set_params_json("builtin:Phaser", R"({"Stages":9.5})"));
    CHECK(parse(au_effect_get_params_json("builtin:Phaser"))["params"][0]["value"].GetInt() == 8);
    // No prior configuration or editor interaction. A 1 kHz sine at the
    // first-order Butterworth cutoff must drop to 1/sqrt(2) amplitude.
    CHECK(au_effect_apply_targeted("builtin:Classic Filters", id, 0, 0.255, -1, -1, nullptr));
    float peaks[3]{};
    CHECK(au_waveform_get_track_peaks(id, 0, 0.1, 0.2, 1, peaks));
    CHECK(std::abs(peaks[1] - 0.5 / std::sqrt(2.0)) < 0.001);
    CHECK(au_history_undo());
    const auto filter = "nyquist:lowpass";
    CHECK(parse(au_effect_get_params_json(filter))["params"].Size() == 2);
    CHECK(au_effect_set_params_json(filter, R"({"FREQUENCY":100,"ROLLOFF":1})"));
    CHECK(au_effect_save_preset(filter, "Bass"));
    CHECK(au_effect_load_preset(filter, "Factory Defaults"));
    CHECK(au_effect_load_preset(filter, "Bass"));
    CHECK(!au_effect_set_params_json(filter, R"({"FREQUENCY":8000,"ROLLOFF":7})"));
    CHECK(au_effect_apply_targeted(filter, id, 0, 0.255, -1, -1, nullptr));
    CHECK(au_waveform_get_track_peaks(id, 0, 0.1, 0.2, 1, peaks));
    CHECK(peaks[1] > 0 && peaks[1] < 0.01);
    CHECK(au_history_undo());
    CHECK(au_effect_apply_targeted(filter, id, 0, 0.255, -1, -1, R"({"FREQUENCY":8000})"));
    CHECK(au_waveform_get_track_peaks(id, 0, 0.1, 0.2, 1, peaks));
    CHECK(peaks[1] > 0.48);
    for (const double duration : {0.255, 0.51, 0.1275}) {
        CHECK(au_effect_apply_targeted("builtin:DTMF Tones", id, 0, duration, -1, -1,
                                       R"({"Sequence":"25#","Duty Cycle":55})"));
        for (int i = 0; i < 5; ++i) {
            const double start = duration * (0.1 + i * 0.2);
            CHECK(au_waveform_get_track_peaks(id, 0, start, start + 0.004, 1, peaks));
            CHECK(i % 2 ? peaks[1] == 0 : peaks[1] > 0.4);
        }
    }
    return 0;
}

static int checkRackHistory(const fs::path& dir) {
    CHECK(au_project_new(48000));
    const auto id = au_track_add_wave("Original", 1, 48000);
    CHECK(id >= 0);
    CHECK(au_rtfx_add(id, "builtin:Tone") < 0);
    CHECK(au_rtfx_add(id, "builtin:Reverb") == 0);
    const auto copy = au_track_duplicate(id);
    CHECK(copy >= 0);
    CHECK(au_rtfx_add(-1, "builtin:Reverb") == 0);
    const auto room = [](int64_t track) {
        auto doc = parse(au_rtfx_get_params_json(track, 0));
        for (const auto& p : doc["params"].GetArray())
            if (std::string(p["key"].GetString()) == "RoomSize") return p["value"].GetDouble();
        return -1.0;
    };
    const auto initial = room(id);
    CHECK(initial > 0);
    CHECK(au_rtfx_set_params_json(copy, 0, R"({"RoomSize":21})"));
    CHECK(au_rtfx_flush_params(copy, 0));
    CHECK(room(copy) == 21 && room(id) == initial);
    CHECK(au_rtfx_set_params_json(-1, 0, R"({"RoomSize":39})"));
    CHECK(au_rtfx_flush_params(-1, 0));
    CHECK(au_rtfx_set_slot_active(copy, 0, false));
    CHECK(au_rtfx_set_rack_active(-1, false));
    char* savedChain = au_rtfx_chain_json(copy);
    CHECK(savedChain);
    std::string chain(savedChain);
    au_engine_free_string(savedChain);
    CHECK(au_rtfx_apply_chain(id, chain.c_str(), false));
    CHECK(room(id) == 21 && !snapshot()["tracks"][0]["rack"]["slots"][0]["active"].GetBool());
    CHECK(au_history_undo() && room(id) == initial);
    CHECK(au_rtfx_apply_chain(id, chain.c_str(), true));
    CHECK(snapshot()["tracks"][0]["rack"]["slots"].Size() == 2);
    CHECK(au_history_undo() && snapshot()["tracks"][0]["rack"]["slots"].Size() == 1);
    CHECK(!au_rtfx_apply_chain(id, R"({"active":true,"slots":[{"pluginId":"missing","active":true,"settings":""}]})", false));
    CHECK(room(id) == initial);
    const auto file = dir / "Racks.aup3";
    CHECK(au_project_save_as(file.c_str()));
    CHECK(au_rtfx_flush_params(-1, 0));
    CHECK(au_rtfx_set_slot_active(copy, 0, false));
    CHECK(!snapshot()["dirty"].GetBool());
    CHECK(au_history_undo());
    CHECK(snapshot()["masterRack"]["active"].GetBool());
    CHECK(!snapshot()["tracks"][1]["rack"]["slots"][0]["active"].GetBool());
    CHECK(au_history_undo());
    CHECK(snapshot()["tracks"][1]["rack"]["slots"][0]["active"].GetBool());
    CHECK(au_history_undo());
    CHECK(room(-1) == initial && room(copy) == 21);
    CHECK(au_history_undo());
    CHECK(room(copy) == initial);
    for (int i = 0; i < 4; ++i) CHECK(au_history_redo());
    CHECK(room(-1) == 39 && room(copy) == 21 && room(id) == initial);
    CHECK(!snapshot()["dirty"].GetBool());
    CHECK(!au_rtfx_save_preset(-1, 0, "A/B"));
    CHECK(au_rtfx_save_preset(-1, 0, "Studio room"));
    CHECK(au_rtfx_load_preset(-1, 0, "Studio room"));
    CHECK(!snapshot()["dirty"].GetBool());
    CHECK(au_rtfx_load_preset(-1, 0, "Factory Defaults"));
    CHECK(room(-1) == initial);
    CHECK(au_history_undo());
    CHECK(room(-1) == 39);
    return 0;
}

static int checkEffectSplits() {
    CHECK(au_project_new(48000));
    const auto track = au_track_add_wave("Adjacent clips", 1, 48000);
    CHECK(au_effect_apply_targeted("builtin:Tone", track, 0, 3, -1, -1, "{}"));
    CHECK(au_clip_split_at(track, 1) && au_clip_split_at(track, 2));
    // Replacing a whole clip must leave both of its neighbors independently editable.
    CHECK(au_effect_apply_targeted("builtin:Tone", track, 1, 2, -1, -1, R"({"Frequency":880})"));
    const auto state = snapshot();
    const auto& clips = state["tracks"][0]["clips"];
    CHECK(clips.Size() == 3);
    // A replacement clip may be appended after the surviving clips in storage.
    for (int i = 0; i < 3; ++i)
        CHECK(std::any_of(clips.Begin(), clips.End(), [i](const auto& clip) {
            return clip["start"].GetDouble() == i && clip["end"].GetDouble() == i + 1;
        }));
    return 0;
}

static bool continuousFrames(int expected) {
    auto state = snapshot();
    if (state["tracks"].Size() != 1) return false;
    const auto& track = state["tracks"][0];
    const auto rate = track["sampleRate"].GetDouble();
    std::vector<std::pair<int, int>> spans;
    for (const auto& clip : track["clips"].GetArray()) {
        spans.emplace_back(std::lround(clip["start"].GetDouble() * rate),
                           std::lround(clip["end"].GetDouble() * rate));
    }
    std::sort(spans.begin(), spans.end());
    int cursor = 0;
    for (auto [start, end] : spans) {
        if (cursor != start || end <= start) return false;
        cursor = end;
    }
    return cursor == expected;
}

static int checkMixedRatePaste(const fs::path& dir) {
    CHECK(au_project_new(44100));
    const auto src = au_track_add_wave("Interview", 1, 44100);
    CHECK(au_effect_apply_targeted("builtin:Tone", src, 0, 2, -1, -1, "{}"));
    CHECK(au_clip_split_at(src, .55) && au_track_set_selected(src, true));
    CHECK(au_edit_copy(5405. / 44100, 52971. / 44100));
    // Copy across projects, including a cursor off the source sample grid.
    CHECK(au_project_new(48000));
    const auto dst = au_track_add_wave("Program", 1, 48000);
    CHECK(au_effect_apply_targeted("builtin:Tone", dst, 0, 4, -1, -1, "{}"));
    CHECK(au_clip_split_at(dst, 2) && au_track_set_selected(dst, true));
    CHECK(au_edit_paste(45204. / 48000) && continuousFrames(243773));
    CHECK(au_history_undo() && continuousFrames(192000));
    CHECK(au_history_redo() && continuousFrames(243773));
    const auto path = dir / "Mixed rate paste.aup3";
    CHECK(au_project_save_as(path.c_str()) && au_project_new(48000));
    CHECK(au_project_open(path.c_str()) && continuousFrames(243773));
    // Paste in a loop without moving the playhead. A fractional cursor
    // would put a later paste inside the preceding clip and split its tail.
    CHECK(au_project_new(48000));
    AUTransportSnapshot transport{};
    for (int i = 1; i <= 4; ++i) {
        CHECK(au_edit_paste(transport.playhead));
        CHECK(au_transport_poll_fast(&transport));
        CHECK(std::abs(transport.playhead * 48000 - i * 51773) < 1e-6);
        CHECK(continuousFrames(i * 51773));
        CHECK(snapshot()["tracks"][0]["clips"].Size() == 2u * i);
    }

    CHECK(au_project_new(44100));
    const auto shortClip = au_track_add_wave("Short", 1, 44100);
    CHECK(au_effect_apply_targeted("builtin:Tone", shortClip, 0, 4411. / 44100, -1, -1, "{}"));
    const auto id = snapshot()["tracks"][0]["clips"][0]["id"].GetInt64();
    CHECK(au_clip_set_stretch_ratio(shortClip, id, 1.15));
    CHECK(au_track_set_selected(shortClip, true) && au_edit_copy(0, 5073. / 44100));
    CHECK(au_project_new(48000) && au_edit_paste(0) && continuousFrames(5522));

    // One 48 kHz frame cannot be pasted into a 16 kHz track. Replacing
    // a selection must not delete it or leave an empty undo step.
    const auto pasted = snapshot()["tracks"][0]["id"].GetInt64();
    CHECK(au_track_set_selected(pasted, true) && au_edit_copy(0, 1. / 48000));
    CHECK(au_project_new(16000));
    const auto voice = au_track_add_wave("Voice", 1, 16000);
    CHECK(au_effect_apply_targeted("builtin:Tone", voice, 0, 1, -1, -1, "{}"));
    CHECK(au_track_set_selected(voice, true));
    const auto index = snapshot()["historyIndex"].GetInt();
    CHECK(!au_edit_paste_replacing(.25, .75));
    CHECK(snapshot()["historyIndex"] == index && continuousFrames(16000));
    return 0;
}

static int checkStretchedRipple(const fs::path& dir) {
    constexpr double rate = 48000;
    CHECK(au_project_new(rate));
    const auto track = au_track_add_wave("Timing", 1, rate);
    CHECK(au_effect_apply_targeted("builtin:Tone", track, 0, 2, -1, -1, "{}"));
    const auto id = snapshot()["tracks"][0]["clips"][0]["id"].GetInt64();
    CHECK(au_clip_set_stretch_ratio(track, id, 1.5));
    CHECK(au_clip_split_at(track, 1));
    // Ten output frames at 1.5x cannot be expressed as a whole number of
    // source frames. Neither the cut nor the clipboard may round it again.
    for (int length : {10, 1}) {
        CHECK(au_track_set_selected(track, true));
        CHECK(au_edit_cut(100 / rate, (100 + length) / rate, false));
        CHECK(continuousFrames(144000 - length));
        CHECK(au_edit_paste(100 / rate) && continuousFrames(144000));
        CHECK(au_history_undo() && continuousFrames(144000 - length));
        CHECK(au_history_undo() && continuousFrames(144000));
    }
    CHECK(au_track_set_selected(track, true));
    CHECK(au_edit_copy(100 / rate, 110 / rate) && au_edit_paste(0.5) && continuousFrames(144010));
    CHECK(au_history_undo() && continuousFrames(144000));
    CHECK(au_track_set_selected(track, true));
    CHECK(au_edit_delete(100 / rate, 110 / rate, true) && continuousFrames(143990));
    const auto path = dir / "Stretched cut.aup3";
    CHECK(au_project_save_as(path.c_str()) && au_project_new(rate));
    CHECK(au_project_open(path.c_str()) && continuousFrames(143990));
    return 0;
}

static int checkStretchedPause(const fs::path& dir) {
    constexpr double rate = 48000;
    constexpr int start = 21315, frames = 11999;
    for (const bool insert : {false, true}) {
        CHECK(au_project_new(rate));
        const auto track = au_track_add_wave("Voice", 1, rate);
        CHECK(au_effect_apply_targeted("builtin:Tone", track, 0, 2, -1, -1, "{}"));
        const auto id = snapshot()["tracks"][0]["clips"][0]["id"].GetInt64();
        CHECK(au_clip_set_stretch_ratio(track, id, 2.01) && au_track_set_selected(track, true));
        CHECK(insert ? au_edit_insert_silence(start / rate, frames / rate)
                     : au_edit_silence(start / rate, (start + frames) / rate));
        const auto count = 192960 + (insert ? frames : 0);
        CHECK(continuousFrames(count));

        // A perfectly silent clip can still play one sample early or late
        // if the preceding stretched clip renders to the wrong length.
        const auto file = dir / (insert ? "Pause.wav" : "Silence.wav");
        CHECK(au_export_audio(file.c_str(), "WAV", rate, 1, false, 0, 0, R"({"bitDepth":32})"));
        CHECK(au_history_undo() && continuousFrames(192960));
        CHECK(au_project_new(rate) && au_import_file(file.c_str(), -1, 0));
        CHECK(continuousFrames(count));
        const auto state = snapshot();
        const auto& rendered = state["tracks"][0];
        std::vector<float> left(frames), right(frames);
        CHECK(au_clip_stem_range(rendered["id"].GetInt64(), rendered["clips"][0]["id"].GetInt64(),
                                 start, left.data(), right.data(), frames) == frames);
        CHECK(std::all_of(left.begin(), left.end(), [](float s) { return s == 0; }));
    }
    return 0;
}

static int checkStretchedReads() {
    CHECK(au_project_new(48000));
    const auto track = au_track_add_wave("Voice", 1, 48000);
    CHECK(au_effect_apply_targeted("builtin:Tone", track, 0, 4, -1, -1, R"({"Frequency":397,"Amplitude":0.45})"));
    const auto id = snapshot()["tracks"][0]["clips"][0]["id"].GetInt64();
    CHECK(au_clip_trim_left(track, id, .1375));
    CHECK(au_clip_move(track, id, 0, track));
    CHECK(au_clip_set_stretch_ratio(track, id, 1.25));
    CHECK(au_clip_set_pitch_cents(track, id, 300));
    CHECK(au_clip_apply_fade_in(track, id, 1.4, 0));
    const auto version = snapshot()["tracks"][0]["clips"][0]["version"].GetInt64();
    const int count = au_clip_stem_audio(track, id, nullptr, nullptr, 0);
    constexpr int boundary = 131072; // one staging block in the Mac editor
    CHECK(count > boundary);
    std::vector<float> full(count), left(count), right(count);
    CHECK(au_clip_stem_audio(track, id, full.data(), right.data(), count) == count);
    CHECK(au_clip_stem_range(track, id, 0, left.data(), right.data(), boundary) == boundary);
    CHECK(au_clip_stem_range(track, id, boundary, left.data()+boundary, right.data()+boundary,
                             count-boundary) == count-boundary);
    CHECK(left == full && right == full);
    // A range preview can start in the middle. Its pitch shifter needs the
    // same history as playback from the start, even on the first request.
    constexpr int first = 49615;
    CHECK(au_clip_stem_range(track, id, first, left.data(), right.data(), 333) == 333);
    CHECK(std::equal(left.begin(), left.begin()+333, full.begin()+first));
    const float zero = 0;
    const AUClipEdit edit{track, id, version, first, 1, &zero, nullptr};
    CHECK(au_apply_clip_edits(&edit, 1, "Repair"));
    const auto next = snapshot()["tracks"][0]["clips"][0]["id"].GetInt64();
    CHECK(au_clip_stem_audio(track, next, left.data(), right.data(), count) == count);
    full[first] = 0;
    for (int i = 0; i < count; ++i) CHECK(std::abs(left[i] - full[i]) < 1e-6f);
    CHECK(au_history_undo());
    return 0;
}

static int checkLinkedEdits(const fs::path& dir) {
    const auto raw = dir / "Timing.f32";
    std::vector<float> input(48000, .25f);
    std::ofstream(raw, std::ios::binary).write(reinterpret_cast<const char*>(input.data()), input.size() * 4);
    CHECK(au_project_new(48000));
    for (int i = 0; i < 2; ++i)
        CHECK(au_import_raw(raw.c_str(), 1, 48000, 32, true, false, 0));
    AUClipEdit edits[2]{};
    float change[] = {-.3f, .4f, -.5f};
    for (int i = 0; i < 2; ++i) {
        auto state = snapshot();
        const auto& track = state["tracks"][i];
        auto& edit = edits[i];
        edit.track_id = track["id"].GetInt64();
        edit.clip_id = track["clips"][0]["id"].GetInt64();
        CHECK(au_clip_trim_left(edit.track_id, edit.clip_id, .1));
        CHECK(au_clip_set_gain_db(edit.track_id, edit.clip_id, -6));
        edit.version = snapshot()["tracks"][i]["clips"][0]["version"].GetInt64();
        edit.offset = 14;
        edit.frames = 3;
        edit.left = change;
    }
    const auto matches = [&](bool processed) {
        auto state = snapshot();
        for (int i = 0; i < 2; ++i) {
            const auto& track = state["tracks"][i];
            const auto& clip = track["clips"][0];
            if (std::abs(clip["start"].GetDouble() - .1) > 1e-6) return false;
            auto id = track["id"].GetInt64(), cid = clip["id"].GetInt64();
            float l[5]{}, r[5]{};
            if (au_clip_edit_range(id, cid, 13, l, r, 5) != 5 || l[0] != .25f || l[4] != .25f) return false;
            for (int j = 0; j < 3; ++j)
                if (l[j+1] != (processed ? change[j] : .25f) || l[j+1] != r[j+1]) return false;
            if (au_clip_stem_range(id, cid, 13, l, r, 1) != 1 || std::abs(l[0] - .1253f) > .001f) return false;
        }
        return true;
    };
    CHECK(matches(false));
    const auto history = snapshot()["historyIndex"].GetInt();
    ++edits[1].version;
    CHECK(!au_apply_clip_edits(edits, 2, "Neural Quantize") && matches(false));
    --edits[1].version;
    edits[1].offset = 43200;
    CHECK(!au_apply_clip_edits(edits, 2, "Neural Quantize") && matches(false));
    edits[1].offset = 14;
    CHECK(snapshot()["historyIndex"].GetInt() == history);
    CHECK(au_apply_clip_edits(edits, 2, "Neural Quantize") && matches(true));
    CHECK(snapshot()["historyIndex"].GetInt() == history + 1);
    CHECK(au_history_undo() && matches(false));
    CHECK(au_history_redo() && matches(true));
    // Edited material is in playback time. Render only the targeted clip and
    // restore its non-destructive pitch and stretch settings on one Undo.
    auto state = snapshot();
    auto& edit = edits[0];
    edit.track_id = state["tracks"][0]["id"].GetInt64();
    edit.clip_id = state["tracks"][0]["clips"][0]["id"].GetInt64();
    CHECK(au_clip_set_stretch_ratio(edit.track_id, edit.clip_id, 1.25));
    CHECK(au_clip_set_pitch_cents(edit.track_id, edit.clip_id, 200));
    auto before = snapshot();
    const auto& clip = before["tracks"][0]["clips"][0];
    edit.version = clip["version"].GetInt64();
    edit.offset = 47000; // beyond the original trimmed length, inside the stretched clip
    CHECK(au_apply_clip_edits(&edit, 1, "Speech Cleanup"));
    auto after = snapshot();
    const auto& rendered = after["tracks"][0]["clips"][0];
    CHECK(rendered["stretchRatio"].GetDouble() == 1 && rendered["centShift"].GetInt() == 0);
    CHECK(std::abs(clip["end"].GetDouble() - rendered["end"].GetDouble()) <= 1.0 / 48000);
    float l[3]{}, r[3]{};
    CHECK(au_clip_edit_range(edit.track_id, rendered["id"].GetInt64(), edit.offset, l, r, 3) == 3);
    for (int i = 0; i < 3; ++i) CHECK(l[i] == change[i] && r[i] == change[i]);
    CHECK(au_history_undo());
    auto restored = snapshot();
    const auto& original = restored["tracks"][0]["clips"][0];
    CHECK(original["stretchRatio"].GetDouble() == 1.25 && original["centShift"].GetInt() == 200);
    // One workflow can return both mono and stereo material. A partial
    // selection starts inside the source and may never silence the whole track.
    const char* names[] = { "Dialogue", "Room" };
    int channels[] = { 1, 2 };
    const float* planes[] = { change, nullptr, change, nullptr };
    auto addParts = [&](int64_t version, int offset, bool mute) {
        return au_clip_add_stems_in_range(restored["tracks"][0]["id"].GetInt64(), original["id"].GetInt64(),
                                          version, offset, names, channels, planes, 2, 3, mute);
    };
    const auto version = original["version"].GetInt64();
    CHECK(!addParts(version, 240, false)); // missing right plane on the second part
    planes[3] = change;
    CHECK(!addParts(version + 1, 240, false));
    CHECK(!addParts(version, 240, true));
    CHECK(!addParts(version, 90000, false));
    CHECK(snapshot()["historyIndex"] == restored["historyIndex"] && snapshot()["tracks"].Size() == 2);
    CHECK(addParts(version, 240, false));
    auto separated = snapshot();
    const auto& tracks = separated["tracks"];
    CHECK(tracks.Size() == 4 && !tracks[0]["mute"].GetBool());
    for (int i = 0; i < 2; ++i) {
        const auto& part = tracks[2+i];
        CHECK(part["channels"] == channels[i] && part["mute"].GetBool());
        CHECK(std::string(part["name"].GetString()) == names[i]);
        CHECK(std::abs(part["clips"][0]["start"].GetDouble() - original["start"].GetDouble() - .005) < 1e-6);
    }
    CHECK(au_history_undo() && snapshot()["tracks"].Size() == 2);
    CHECK(au_history_redo() && snapshot()["tracks"].Size() == 4);
    return 0;
}

static int checkSamples(const fs::path& dir) {
    constexpr double rate = 48000;
    const auto raw = dir / "Known.f32";
    std::vector<float> input(960, 0.125f);
    input[14] = 0.875f;
    input[300] = -0.75f;
    std::ofstream(raw, std::ios::binary).write(reinterpret_cast<const char*>(input.data()), input.size() * sizeof(float));
    CHECK(au_project_new(rate));
    CHECK(au_import_raw(raw.c_str(), 1, rate, 32, true, false, 0));
    auto id = snapshot()["tracks"][0]["id"].GetInt64();
    CHECK(au_track_set_selected(id, true));
    CHECK(au_clip_split_at(id, 480 / rate));
    float peaks[3]{};
    CHECK(au_waveform_get_track_peaks(id, 0, 0, 960 / rate, 1, peaks));
    CHECK(peaks[0] == -0.75f && peaks[1] == 0.875f);
    const auto matches = [&](const std::vector<float>& expected) {
        std::vector<float> result(3 * expected.size());
        if (!au_waveform_get_track_peaks(id, 0, 0, expected.size() / rate,
                                         static_cast<int>(expected.size()), result.data())) return false;
        for (size_t i = 0; i < expected.size(); ++i) {
            if (result[3 * i] != expected[i] || result[3 * i + 1] != expected[i]
                || result[3 * i + 2] != std::abs(expected[i])) return false;
        }
        return std::abs(snapshot()["duration"].GetDouble() * rate - expected.size()) < 0.01;
    };
    CHECK(matches(input));
    auto right = snapshot()["tracks"][0]["clips"][1]["id"].GetInt64();
    CHECK(au_clip_set_gain_db(id, right, -27));
    auto contrast = parse(au_analyze_contrast_json(0, 10 / rate, 500 / rate, 510 / rate));
    CHECK(contrast["valid"].GetBool() && std::abs(contrast["diffDb"].GetDouble() - 27) < 0.001);
    contrast = parse(au_analyze_contrast_json(0, 10 / rate, 1, 2));
    CHECK(!contrast["valid"].GetBool() && !contrast["wcagPass"].GetBool());
    CHECK(au_history_undo());
    CHECK(au_track_set_selected(id, true));
    CHECK(au_edit_insert_silence(480 / rate, 32 / rate));
    auto edited = input;
    edited.insert(edited.begin() + 480, 32, 0.0f);
    CHECK(matches(edited));
    CHECK(au_waveform_get_track_peaks(id, 0, 464 / rate, 528 / rate, 1, peaks));
    CHECK(peaks[0] == 0 && peaks[1] == 0.125f);
    CHECK(std::abs(peaks[2] - 0.125 / std::sqrt(2.0)) < 1e-6);
    // One frame of trailing whitespace is still part of the copied range.
    CHECK(au_edit_copy(0, 481 / rate));
    CHECK(au_edit_paste(18 / rate));
    edited.insert(edited.begin() + 18, input.begin(), input.begin() + 480);
    edited.insert(edited.begin() + 498, 0.0f);
    CHECK(matches(edited));
    CHECK(au_edit_delete(1400 / rate, (edited.size() - 1) / rate, false));
    std::fill(edited.begin() + 1400, edited.end() - 1, 0);
    CHECK(matches(edited));
    CHECK(au_edit_find_zero_crossing(id, 0) == 0);
    CHECK(au_history_undo() && au_history_undo() && au_history_undo());
    CHECK(matches(input));
    return 0;
}

static int checkClipping(const fs::path& dir) {
    CHECK(au_project_new(48000));
    const auto raw = dir / "Clipping.f32";
    std::vector<float> data(49, 0.0f);
    std::fill_n(data.begin(), 3, 32766.f / 32768.f);
    std::fill_n(data.end() - 3, 3, -1.f);
    std::ofstream(raw, std::ios::binary).write(reinterpret_cast<const char*>(data.data()), data.size() * sizeof(float));
    CHECK(au_import_raw(raw.c_str(), 1, 48000, 32, true, false, 0));
    CHECK(au_analyze_find_clipping(0, 0, 3, 3) == 1);
    auto doc = snapshot();
    auto& label = doc["tracks"][1]["labels"][0];
    CHECK(std::abs(48000 * label["t0"].GetDouble() - 46) < 1e-6);
    CHECK(std::abs(48000 * label["t1"].GetDouble() - 49) < 1e-6);
    CHECK(au_history_undo());
    CHECK(snapshot()["tracks"].Size() == 1);
    const auto scan = "builtin:Find Clipping";
    const auto history = snapshot()["historyIndex"].GetInt();
    CHECK(au_effect_apply(scan, 0, 46.0 / 48000, -1, -1, nullptr));
    CHECK(snapshot()["tracks"].Size() == 1 && snapshot()["historyIndex"].GetInt() == history);
    CHECK(au_effect_apply(scan, 0, 0, -1, -1, nullptr));
    auto endScan = snapshot();
    CHECK(endScan["tracks"].Size() == 2 && endScan["tracks"][1]["labels"].Size() == 1);
    CHECK(std::abs(48000 * endScan["tracks"][1]["labels"][0]["t1"].GetDouble() - 49) < 1e-6);
    CHECK(au_history_undo());
    CHECK(au_effect_apply("builtin:Reverse", 0, 0, -1, -1, nullptr));
    CHECK(au_effect_apply(scan, 0, 0, -1, -1, nullptr));
    auto startScan = snapshot();
    CHECK(startScan["tracks"].Size() == 2 && startScan["tracks"][1]["labels"].Size() == 1);
    CHECK(std::abs(48000 * startScan["tracks"][1]["labels"][0]["t1"].GetDouble() - 3) < 1e-6);
    return 0;
}

static int checkSpectra() {
    CHECK(au_project_new(8000));
    const auto id = au_track_add_wave("Late tone", 1, 8000);
    CHECK(au_effect_apply_targeted("builtin:Tone", id, 60.2, 61.2, -1, -1, R"({"Frequency":500,"Amplitude":0.5})"));
    const auto peakDb = [](double start, double end) {
        auto result = parse(au_analyze_spectrum_json(start, end, 2048, 3));
        double peak = -200;
        for (auto& value : result["db"].GetArray()) peak = std::max(peak, value.GetDouble());
        return peak;
    };
    CHECK(peakDb(60.19, 60.2) < -100);
    CHECK(peakDb(60.2, 60.21) > -8);
    CHECK(peakDb(0, 61.2) > -30);
    const auto clip = snapshot()["tracks"][0]["clips"][0]["id"].GetInt64();
    CHECK(au_clip_set_pitch_cents(id, clip, 1200));
    std::vector<float> pixels(8 * 257);
    CHECK(au_spectrogram_compute(id, clip, 0, 60.4, 60.8, 8, 257, 512, 3, 0, 0, 4000, -96, 0, pixels.data()));
    CHECK(pixels[64 * 8 + 4] > 0.7 && pixels[32 * 8 + 4] < 0.5);
    return 0;
}

static int checkMixdown(const fs::path& dir) {
    CHECK(au_project_new(48000));
    const auto hidden = au_track_add_wave("Hidden", 1, 48000);
    const auto left = au_track_add_wave("Left", 1, 48000);
    const auto marker = au_track_add_label("Markers");
    const auto right = au_track_add_wave("Right", 1, 48000);
    const auto empty = au_track_add_wave("Empty", 1, 48000);
    for (auto track : {hidden, left, right}) {
        CHECK(au_effect_apply_targeted("builtin:Tone", track, 0.1, 0.2, -1, -1,
                                       R"({"Frequency":1000,"Amplitude":0.5})"));
    }
    CHECK(au_track_set_pan(left, -1) && au_track_set_pan(right, 1));
    CHECK(au_track_set_gain_db(right, -6));
    CHECK(au_track_set_mute(hidden, true));
    // A lock on an excluded track must not prevent an audible mixdown.
    CHECK(au_clip_set_flags(hidden, snapshot()["tracks"][0]["clips"][0]["id"].GetInt64(), false, true));
    CHECK(au_track_set_selected(hidden, true) && au_track_set_selected(empty, true));
    CHECK(au_track_set_selected(left, false) && au_track_set_selected(right, false));
    auto history = snapshot()["historyIndex"].GetInt();
    CHECK(au_track_mix_and_render(true, true) == -1 && snapshot()["historyIndex"] == history);
    const auto mix = au_track_mix_and_render(true, false);
    CHECK(mix >= 0);
    auto state = snapshot();
    const auto& tracks = state["tracks"];
    CHECK(tracks.Size() == 4 && tracks[0]["id"] == hidden && tracks[1]["id"] == mix);
    CHECK(tracks[2]["id"] == marker && tracks[3]["id"] == empty);
    CHECK(!tracks[1]["mute"].GetBool() && tracks[1]["channels"] == 2);
    float peaks[3]{};
    CHECK(au_waveform_get_track_peaks(mix, 0, 0.1, 0.2, 1, peaks) && std::abs(peaks[1] - 0.5) < 0.001);
    CHECK(au_waveform_get_track_peaks(mix, 1, 0.1, 0.2, 1, peaks) && std::abs(peaks[1] - 0.2506) < 0.001);
    CHECK(au_history_undo() && snapshot()["tracks"].Size() == 5);
    CHECK(au_track_set_solo(right, true));
    const auto solo = au_track_mix_and_render(true, false);
    CHECK(solo >= 0);
    state = snapshot();
    CHECK(state["tracks"].Size() == 5 && state["tracks"][1]["id"] == left);
    CHECK(state["tracks"][3]["id"] == solo && state["tracks"][3]["solo"].GetBool());
    CHECK(au_waveform_get_track_peaks(solo, 0, 0.1, 0.2, 1, peaks) && peaks[1] == 0);

    // A late clip starts between project frames. Compare each rendered
    // sample to the same section of an export resampled from time zero.
    CHECK(au_project_new(8000));
    const auto source = au_track_add_wave("Offset", 1, 88200);
    CHECK(au_effect_apply_targeted("builtin:Tone", source, 176524.0 / 88200, 190524.0 / 88200,
                                   -1, -1, R"({"Frequency":1300,"Amplitude":0.25})"));
    const auto wav = dir / "Reference.wav";
    CHECK(au_export_audio(wav.c_str(), "WAV", 8000, 1, false, 0, 0, nullptr));
    const auto offsetMix = au_track_mix_and_render(true, false);
    CHECK(offsetMix >= 0);
    constexpr int count = 17281 - 16011;
    std::vector<float> result(count * 3), reference(count * 3);
    auto read = [](int64_t track, float* out) {
        return au_waveform_get_track_peaks(track, 0, 16011.0 / 8000, 17281.0 / 8000, count, out);
    };
    CHECK(read(offsetMix, result.data()));
    CHECK(au_project_new(8000) && au_import_file(wav.c_str(), -1, 0));
    CHECK(read(snapshot()["tracks"][0]["id"].GetInt64(), reference.data()));
    for (int i = 0; i < count; ++i) CHECK(std::abs(result[3*i] - reference[3*i]) < 0.0005);

    // The final 518 source frames straddle the exporter's block boundary.
    // Check phase on both sides, away from either end of the resampling filter.
    CHECK(au_project_new(384000));
    const auto lowRate = au_track_add_wave("Upsample", 1, 8000);
    CHECK(au_effect_apply_targeted("builtin:Tone", lowRate, 0, 5638.0 / 8000,
                                   -1, -1, R"({"Frequency":1000,"Amplitude":0.25})"));
    CHECK(au_export_audio(wav.c_str(), "WAV", 384000, 1, false, 0, 0, nullptr));
    CHECK(au_project_new(384000) && au_import_file(wav.c_str(), -1, 0));
    constexpr int begin = 210000, length = 48000;
    reference.resize(length * 3);
    CHECK(au_waveform_get_track_peaks(snapshot()["tracks"][0]["id"].GetInt64(), 0,
                                      begin / 384000.0, (begin + length) / 384000.0,
                                      length, reference.data()));
    for (int i = 0; i < length; ++i) {
        const auto expected = 0.25 * std::sin(2 * std::acos(-1.0) * (begin + i) / 384.0);
        CHECK(std::abs(reference[3*i] - expected) < 0.0005);
    }

    CHECK(au_project_new(8000));
    const auto highRate = au_track_add_wave("Short selection", 1, 384000);
    CHECK(au_effect_apply_targeted("builtin:Tone", highRate, 217.0 / 384000, 248.0 / 384000,
                                   -1, -1, R"({"Frequency":1000,"Amplitude":0.25})"));
    CHECK(std::llround(snapshot()["duration"].GetDouble() * 384000) == 248);
    CHECK(au_effect_apply_targeted("builtin:Invert", highRate, 222.0 / 384000, 245.0 / 384000, -1, -1, "{}"));
    CHECK(au_waveform_get_track_peaks(highRate, 0, 217.0 / 384000, 248.0 / 384000, 31, reference.data()));
    for (int i = 1; i < 31; ++i)
        CHECK((reference[3*i] < 0) == (i >= 5 && i < 28));

    // Both edges are at exact half frames in the project. The short
    // preroll must preserve the rounded end when subtracting its duration.
    CHECK(au_project_new(8000));
    const auto half = au_track_add_wave("Half frames", 1, 16000);
    CHECK(au_effect_apply_targeted("builtin:Tone", half, 1037.0 / 16000, 4161.0 / 16000, -1, -1, "{}"));
    CHECK(au_track_mix_and_render(true, false) >= 0);
    CHECK(std::llround(snapshot()["duration"].GetDouble() * 8000) == 2081);

    // 6,025 input frames put the final sample exactly at 88,567.5 output
    // frames. The resampler used to replace that final frame with silence.
    CHECK(au_project_new(352800));
    const auto tail = au_track_add_wave("Tail", 1, 24000);
    CHECK(au_effect_apply_targeted("builtin:Tone", tail, 2025.0 / 24000, 6025.0 / 24000,
                                   -1, -1, R"({"Frequency":1000,"Amplitude":0.5})"));
    CHECK(au_export_audio(wav.c_str(), "WAV", 352800, 1, false, 0, 0, nullptr));
    CHECK(au_project_new(352800) && au_import_file(wav.c_str(), -1, 0));
    CHECK(au_waveform_get_track_peaks(snapshot()["tracks"][0]["id"].GetInt64(), 0,
                                      88567.0 / 352800, 88568.0 / 352800, 1, peaks));
    CHECK(peaks[0] < -0.005);
    return 0;
}

static int checkClipEdges(const fs::path& dir) {
    constexpr double rate = 48000;
    CHECK(au_project_new(rate));
    const auto t = au_track_add_wave("Edges", 1, rate);
    CHECK(au_effect_apply_targeted("builtin:Tone", t, 0, 100 / rate, -1, -1, "{}"));
    const auto id = snapshot()["tracks"][0]["clips"][0]["id"].GetInt64();
    CHECK(au_clip_set_color(t, id, 7) && au_clip_rename(t, id, "Take"));
    CHECK(au_project_save_as((dir / "Edges.aup3").c_str()));
    CHECK(au_clip_split_at(t, 1 / rate) && au_history_undo());
    // No-op edits must leave both the saved state and the redo branch intact.
    CHECK(!au_clip_split_at(t, 0.49 / rate) && !au_clip_split_all_tracks_at(99.8 / rate));
    CHECK(au_track_move(t, 0) && au_track_rename(t, "Edges") && au_track_resample(t, rate));
    CHECK(au_clip_set_color(t, id, 7) && au_clip_rename(t, id, "Take"));
    CHECK(au_clip_move(t, id, 0.24 / rate, -1) && au_clip_trim_left(t, id, 0));
    CHECK(au_clip_trim_right(t, id, 100 / rate) && au_clip_set_stretch_ratio(t, id, 1));
    CHECK(au_clip_set_pitch_cents(t, id, 0) && au_clip_set_gain_db(t, id, 0));
    CHECK(au_envelope_clear(t, id) && au_clip_join(t, 0, 100 / rate));
    CHECK(!snapshot()["dirty"].GetBool() && au_history_redo());
    const auto index = snapshot()["historyIndex"].GetInt();
    CHECK(!au_clip_set_stretch_ratio(t, id, 0.1) && !au_track_resample(t, 8000));
    CHECK(snapshot()["historyIndex"] == index && snapshot()["tracks"][0]["sampleRate"] == rate);
    CHECK(snapshot()["tracks"][0]["clips"].Size() == 2);

    // Loading should keep both automation points within the last half
    // sample. The last one sets the peak for later clip gain changes.
    CHECK(au_history_undo());
    CHECK(au_envelope_set_point(t, id, 50 / rate, 0.24));
    CHECK(au_envelope_set_point(t, id, 99.75 / rate, 0.36));
    CHECK(au_envelope_set_point(t, id, 100 / rate, 0.78));
    CHECK(au_project_save() && au_project_new(rate));
    CHECK(au_project_open((dir / "Edges.aup3").c_str()));
    const auto loaded = snapshot();
    const auto& take = loaded["tracks"][0];
    CHECK(take["clips"][0]["envelope"].Size() == 3);
    CHECK(au_clip_set_gain_db(take["id"].GetInt64(), take["clips"][0]["id"].GetInt64(), 0));
    const auto scaled = snapshot();
    CHECK(std::abs(scaled["tracks"][0]["clips"][0]["envelope"][0]["val"].GetDouble()
                   - 0.24 / 0.78) < 1e-6);

    // Even one frame of intentional silence must survive a join. The
    // difference of these timestamps is slightly under 1/rate in double.
    CHECK(au_project_new(rate));
    const auto gap = au_track_add_wave("One frame gap", 1, rate);
    // Put a known positive peak at the start of the second half.
    CHECK(au_effect_apply_targeted("builtin:Tone", gap, 0, 100 / rate, -1, -1,
                                   R"({"Frequency":250,"Amplitude":0.5})"));
    CHECK(au_clip_split_at(gap, 48 / rate));
    const auto second = snapshot()["tracks"][0]["clips"][1]["id"].GetInt64();
    CHECK(au_clip_move(gap, second, 49 / rate, -1));
    CHECK(au_clip_join(gap, 0, 101 / rate));
    const auto joined = snapshot();
    CHECK(joined["tracks"][0]["clips"].Size() == 1);
    CHECK(std::llround(joined["tracks"][0]["clips"][0]["end"].GetDouble() * rate) == 101);
    float silent[3]{}, next[3]{};
    CHECK(au_waveform_get_track_peaks(gap, 0, 48 / rate, 49 / rate, 1, silent));
    CHECK(au_waveform_get_track_peaks(gap, 0, 49 / rate, 50 / rate, 1, next));
    CHECK(silent[0] == 0 && silent[1] == 0);
    CHECK(std::abs(next[0] - .5f) < .0001f);

    // A stretched split at frame 25575 rounds to 15984 source frames.
    // Rejoining them must not mistake that rounding for actual silence.
    CHECK(au_project_new(rate));
    const auto stretched = au_track_add_wave("Stretched split", 1, rate);
    CHECK(au_effect_apply_targeted("builtin:Tone", stretched, 0, 1, -1, -1, "{}"));
    const auto source = snapshot()["tracks"][0]["clips"][0]["id"].GetInt64();
    CHECK(au_clip_set_stretch_ratio(stretched, source, 1.6));
    CHECK(au_clip_split_at(stretched, 25575 / rate));
    CHECK(au_clip_split_at(stretched, 50920 / rate));
    CHECK(au_clip_join(stretched, 0, 2));
    CHECK(std::llround(snapshot()["tracks"][0]["clips"][0]["end"].GetDouble() * rate) == 76800);

    // With an untrimmed sequence end on a half frame, the left side of
    // Split used to stop a frame before the start of the right side.
    CHECK(au_project_new(rate));
    const auto fractional = au_track_add_wave("Half frame", 1, rate);
    CHECK(au_effect_apply_targeted("builtin:Tone", fractional, 0, 55437 / rate, -1, -1, "{}"));
    const auto whole = snapshot()["tracks"][0]["clips"][0]["id"].GetInt64();
    CHECK(au_clip_trim_left(fractional, whole, 1671 / rate));
    CHECK(au_clip_trim_right(fractional, whole, 54382 / rate));
    CHECK(au_clip_set_stretch_ratio(fractional, whole, 1.25));
    CHECK(au_clip_split_at(fractional, 23744 / rate));
    CHECK(au_clip_split_at(fractional, 45619 / rate));
    const auto divided = snapshot();
    const auto& parts = divided["tracks"][0]["clips"];
    CHECK(parts.Size() == 3 && parts[0]["end"] == parts[1]["start"] && parts[1]["end"] == parts[2]["start"]);

    // Trimming hides the outer control points but the ramps they define
    // still reach into the audible region. Compare the entire visible curve.
    CHECK(au_project_new(rate));
    const auto fades = au_track_add_wave("Trimmed fades", 1, rate);
    CHECK(au_effect_apply_targeted("builtin:Tone", fades, 0, 1, -1, -1, "{}"));
    const auto original = snapshot()["tracks"][0]["clips"][0]["id"].GetInt64();
    CHECK(au_envelope_set_point(fades, original, .05, .2));
    CHECK(au_envelope_set_point(fades, original, .5, 1.7));
    CHECK(au_envelope_set_point(fades, original, .95, .1));
    CHECK(au_clip_trim_left(fades, original, .15));
    CHECK(au_clip_trim_right(fades, original, .85));
    float before[71]{}, after[71]{};
    CHECK(au_envelope_sample_curve(fades, original, .15, .85, before, 71));
    CHECK(au_clip_split_at(fades, .35));
    CHECK(au_clip_split_at(fades, .65));
    CHECK(au_clip_join(fades, 0, 1));
    const auto merged = snapshot()["tracks"][0]["clips"][0]["id"].GetInt64();
    CHECK(au_envelope_sample_curve(fades, merged, .15, .85, after, 71));
    for (int i = 0; i < 71; ++i) CHECK(std::abs(before[i] - after[i]) < 1e-5f);

    // The two halves meet at unity but only the right half is a ramp.
    // Dropping that junction would extend the fade over the flat section.
    CHECK(au_envelope_clear(fades, merged));
    CHECK(au_envelope_set_point(fades, merged, .25, .5));
    CHECK(au_envelope_set_point(fades, merged, .75, 2.));
    CHECK(au_clip_split_at(fades, .5));
    CHECK(au_envelope_clear(fades, snapshot()["tracks"][0]["clips"][0]["id"].GetInt64()));
    CHECK(au_clip_join(fades, 0, 1));
    const auto ramp = snapshot()["tracks"][0]["clips"][0]["id"].GetInt64();
    CHECK(au_envelope_sample_curve(fades, ramp, .15, .85, after, 71));
    CHECK(std::abs(after[10] - 1.f) < 1e-5f && std::abs(after[60] - 2.f) < 1e-5f);

    // Two very quiet sections can still have a large relative level change.
    CHECK(au_envelope_clear(fades, ramp));
    CHECK(au_clip_split_at(fades, .5));
    const auto halves = snapshot();
    CHECK(au_envelope_set_point(fades, halves["tracks"][0]["clips"][0]["id"].GetInt64(), .25, .0001));
    CHECK(au_envelope_set_point(fades, halves["tracks"][0]["clips"][1]["id"].GetInt64(), .75, .0009));
    CHECK(au_clip_join(fades, 0, 1));
    const auto step = snapshot()["tracks"][0]["clips"][0]["id"].GetInt64();
    CHECK(au_envelope_sample_curve(fades, step, .15, .85, after, 71));
    CHECK(std::abs(after[34] - .0001f) < 1e-7f && std::abs(after[36] - .0009f) < 1e-7f);

    // A second join at an existing level step must keep the two sides
    // distinct. Reading the right level for both creates a fade on the left.
    CHECK(au_clip_split_at(fades, .5));
    CHECK(au_clip_join(fades, 0, 1));
    const auto rejoined = snapshot()["tracks"][0]["clips"][0]["id"].GetInt64();
    CHECK(au_envelope_sample_curve(fades, rejoined, .15, .85, before, 71));
    for (int i = 0; i < 71; ++i) CHECK(std::abs(before[i] - after[i]) < 1e-7f);

    // A split can produce a one-frame gap or overlap if each side is
    // resampled and rounded independently.
    struct Case { double source, dest, begin, cut, end, boundary; };
    for (const auto test : {Case{384000, 44100, 107, 240, 492, 28},
                            Case{22050, 96000, 139, 518, 893, 2255}}) {
        CHECK(au_project_new(test.source));
        const auto track = au_track_add_wave("Split", 2, test.source);
        CHECK(au_effect_apply_targeted("builtin:Tone", track, test.begin / test.source,
                                       test.end / test.source, -1, -1, "{}"));
        CHECK(au_clip_split_at(track, test.cut / test.source));
        CHECK(au_track_set_pan(track, 0.5) && au_rtfx_add(track, "builtin:Limiter") == 0);
        CHECK(au_track_resample(track, test.dest));
        CHECK(au_history_undo() && snapshot()["tracks"][0]["sampleRate"] == test.source);
        CHECK(au_history_redo());
        const auto state = snapshot();
        const auto& wave = state["tracks"][0];
        CHECK(wave["id"] == track && wave["sampleRate"] == test.dest);
        CHECK(wave["pan"] == 0.5 && wave["rack"]["slots"].Size() == 1);
        const auto& clips = wave["clips"];
        CHECK(clips.Size() == 2 && clips[0]["end"] == clips[1]["start"]);
        CHECK(std::llround(clips[0]["end"].GetDouble() * test.dest) == test.boundary);
        const auto file = dir / "Split.aup3";
        CHECK(au_project_save_as(file.c_str()) && au_project_new(rate) && au_project_open(file.c_str()));
        const auto reopened = snapshot();
        const auto& restored = reopened["tracks"][0]["clips"];
        CHECK(restored.Size() == 2 && restored[0]["end"] == clips[0]["end"]);
        CHECK(restored[1]["start"] == clips[1]["start"] && restored[1]["end"] == clips[1]["end"]);
    }
    return 0;
}

static int checkRenderedClip(const fs::path& dir) {
    constexpr double rate = 24000;
    CHECK(au_project_new(rate));
    const auto track = au_track_add_wave("Short", 1, rate);
    CHECK(au_effect_apply_targeted("builtin:Tone", track, 0, 163 / rate, -1, -1, "{}"));
    const auto id = snapshot()["tracks"][0]["clips"][0]["id"].GetInt64();
    CHECK(au_clip_set_stretch_ratio(track, id, 1.04));
    CHECK(au_clip_move(track, id, 259 / rate, -1));
    CHECK(au_clip_set_color(track, id, 8));
    CHECK(au_envelope_set_point(track, id, 259 / rate, 0.33));
    CHECK(au_clip_set_gain_db(track, id, -6));
    CHECK(au_effect_apply_targeted("builtin:Reverse", track, 259 / rate, 429 / rate, -1, -1, nullptr));
    const auto check = [&] {
        auto state = snapshot();
        const auto& clips = state["tracks"][0]["clips"];
        return clips.Size() == 1 && clips[0]["colorIndex"].GetInt() == 8
            && std::abs(clips[0]["start"].GetDouble() * rate - 259) < 1e-6
            && std::abs(clips[0]["end"].GetDouble() * rate - 429) < 1e-6
            && clips[0]["envelope"].Size() == 1
            && std::abs(clips[0]["envelope"][0]["val"].GetDouble() - 0.501187) < 1e-5;
    };
    CHECK(check() && au_history_undo() && check() && au_history_redo() && check());
    const auto file = dir / "Rendered.aup3";
    CHECK(au_project_save_as(file.c_str()));
    CHECK(au_project_new(rate) && au_project_open(file.c_str()) && check());

    // A 27-frame offset becomes 21.42 frames at 151.25 BPM. Computing
    // source trim from the rounded start used to request sample -1.
    CHECK(au_project_new(44100));
    const auto voice = au_track_add_wave("Off grid", 1, 44100);
    CHECK(au_effect_apply_targeted("builtin:Tone", voice, 0, 0.04, -1, -1, "{}"));
    const auto cid = snapshot()["tracks"][0]["clips"][0]["id"].GetInt64();
    CHECK(au_clip_move(voice, cid, 27.0 / 44100, -1));
    CHECK(au_project_set_tempo(151.25));
    const auto before = snapshot();
    const auto& clip = before["tracks"][0]["clips"][0];
    CHECK(au_effect_apply_targeted("builtin:Reverse", voice, clip["start"].GetDouble(),
                                   clip["end"].GetDouble(), -1, -1, nullptr));
    const auto after = snapshot();
    CHECK(after["tracks"][0]["clips"].Size() == 1);
    CHECK(after["tracks"][0]["clips"][0]["start"] == clip["start"]);
    CHECK(after["tracks"][0]["clips"][0]["end"] == clip["end"]);

    // Trimming and moving to zero puts the hidden source before the
    // timeline. A partial render must keep its automation inside the clip.
    CHECK(au_project_new(rate));
    const auto lead = au_track_add_wave("Trimmed", 1, rate);
    CHECK(au_effect_apply_targeted("builtin:Tone", lead, 0, 2, -1, -1, "{}"));
    const auto take = snapshot()["tracks"][0]["clips"][0]["id"].GetInt64();
    CHECK(au_clip_set_stretch_ratio(lead, take, 1.25));
    CHECK(au_clip_trim_left(lead, take, 0.9) && au_clip_move(lead, take, 0, -1));
    CHECK(au_clip_set_gain_db(lead, take, -5));
    CHECK(au_envelope_set_point(lead, take, 0.45, 0.3));
    CHECK(au_envelope_set_point(lead, take, 0.50, 0.7));
    CHECK(au_effect_apply_targeted("builtin:Invert", lead, 0.4, 0.55, -1, -1, nullptr));
    const auto aligned = [] {
        auto state = snapshot();
        for (const auto& c : state["tracks"][0]["clips"].GetArray()) {
            if (std::abs(c["start"].GetDouble() - 0.4) > 1e-7) continue;
            int matches = 0;
            for (const auto& point : c["envelope"].GetArray()) {
                const auto time = point["t"].GetDouble(), value = point["val"].GetDouble();
                if (std::abs(time - 0.45) < 1e-7 && std::abs(value - 0.3) < 1e-6) ++matches;
                if (std::abs(time - 0.5) < 1e-7 && std::abs(value - 0.7) < 1e-6) ++matches;
            }
            return matches == 2;
        }
        return false;
    };
    const auto processed = dir / "Trimmed automation.aup3";
    CHECK(aligned() && au_project_save_as(processed.c_str()));
    CHECK(au_project_new(rate) && au_project_open(processed.c_str()) && aligned());
    return 0;
}

static int checkTempoAutomation(const fs::path& dir) {
    CHECK(au_project_new(48000) && au_project_set_tempo(120));
    const auto track = au_track_add_wave("Automation", 1, 48000);
    CHECK(au_effect_apply_targeted("builtin:Tone", track, 0.5, 0.9, -1, -1, "{}"));
    const auto clip = snapshot()["tracks"][0]["clips"][0]["id"].GetInt64();
    CHECK(au_envelope_set_point(track, clip, 0.5, 0.9));
    CHECK(au_envelope_set_point(track, clip, 0.6, 0.01));
    const auto check = [](double start, double next) {
        auto state = snapshot();
        const auto& clip = state["tracks"][0]["clips"][0];
        const auto& points = clip["envelope"];
        return points.Size() == 2 && std::abs(clip["start"].GetDouble() - start) < 1e-7
            && std::abs(points[0]["t"].GetDouble() - start) < 1e-7
            && std::abs(points[1]["t"].GetDouble() - next) < 1e-7;
    };
    CHECK(au_project_set_tempo(240) && check(0.25, 0.3));
    CHECK(au_history_undo() && check(0.5, 0.6));
    CHECK(au_history_redo() && check(0.25, 0.3));
    const auto file = dir / "Automation.aup3";
    CHECK(au_project_save_as(file.c_str()));
    CHECK(au_project_new(48000) && au_project_open(file.c_str()) && check(0.25, 0.3));
    return 0;
}

static int checkChannelEdits() {
    CHECK(au_project_new(48000));
    const auto id = au_track_add_wave("Spoken", 2, 48000);
    CHECK(au_effect_apply_targeted("builtin:Tone", id, 0, 2, -1, -1, R"({"Frequency":997,"Amplitude":0.3})"));
    CHECK(au_track_set_selected(id,true));
    auto clip = [&] { return snapshot()["tracks"][0]["clips"][0]["id"].GetInt64(); };
    std::vector<float> l(96000), r(96000), a(96000), b(96000);
    CHECK(au_clip_edit_range(id,clip(),0,l.data(),r.data(),96000)==96000);
    const AUTimeRange spans[] = {{0.01,0.1},{0.15,0.25},{0.5,0.55},{0.6,0.61}};
    CHECK(au_ranges_gain(id,spans,4,0,.5));
    CHECK(au_clip_edit_range(id,clip(),0,a.data(),b.data(),96000)==96000 && b==r);
    for (int i=0;i<96000;++i) {
        const double t = i/48000.0;
        const bool inside = std::any_of(std::begin(spans),std::end(spans),[t](auto range){
            return range.start <= t && t < range.end;
        });
        CHECK(a[i] == (inside ? l[i]*0.5f : l[i]));
    }
    CHECK(au_history_undo());
    CHECK(au_clip_edit_range(id,clip(),0,a.data(),b.data(),96000)==96000 && a==l && b==r);
    CHECK(au_effect_apply_channel("builtin:Amplify",id,1,0.2,0.3,-1,-1,R"({"Ratio":0.5,"AllowClipping":true})"));
    CHECK(au_clip_edit_range(id,clip(),0,a.data(),b.data(),96000)==96000 && a==l && b!=r);
    CHECK(au_history_undo());
    CHECK(au_effect_apply_channel("builtin:Repair",id,0,0.5,0.501,-1,-1,"{}"));
    CHECK(au_clip_edit_range(id,clip(),0,a.data(),b.data(),96000)==96000 && a!=l && b==r);
    CHECK(au_history_undo());
    CHECK(au_clip_edit_range(id,clip(),0,a.data(),b.data(),96000)==96000 && a==l && b==r);
    CHECK(au_edit_copy(0,0.5));
    AUClipboardInfo info{};
    CHECK(au_clipboard_info(&info) && info.duration==0.5 && info.channels==2);
    for (int mode : {2,1,0}) {
        CHECK(au_paste_special(id,1,mode,0.25,1,false));
        CHECK(snapshot()["duration"].GetDouble()==(mode==0 ? 2.5 : 2.0));
        if (mode==2) {
            const auto clips = snapshot();
            for (auto& c : clips["tracks"][0]["clips"].GetArray()) {
                if (c["start"].GetDouble()==1.0) {
                    CHECK(au_clip_edit_range(id,c["id"].GetInt64(),0,a.data(),b.data(),24000)==24000);
                    CHECK(std::abs(a[123]-l[48123]-l[123]*0.25f)<1e-5);
                }
            }
        }
        CHECK(au_history_undo());
        CHECK(au_clip_edit_range(id,clip(),0,a.data(),b.data(),96000)==96000 && a==l && b==r);
    }
    // Half a second copied at 48 kHz must stay half a second when
    // converting to 44.1 kHz, even at the end of an empty mono track.
    const auto mono = au_track_add_wave("Dub",1,44100);
    CHECK(mono>=0);
    for (int mode : {0,1,2}) {
        const auto step=snapshot()["historyIndex"].GetInt();
        CHECK(!au_paste_special(mono,0.25,mode,1,1,false));
        CHECK(snapshot()["historyIndex"].GetInt()==step);
        CHECK(au_paste_special(mono,0.25,mode,1,1,true));
        auto after=snapshot();
        CHECK(after["historyIndex"].GetInt()==step+1);
        const auto& parts=after["tracks"][1]["clips"];
        CHECK(parts.Size()==1);
        const auto& part=parts[0];
        CHECK(std::abs(part["start"].GetDouble()-.25) <= 1./44100);
        CHECK(au_clip_stem_audio(mono,part["id"].GetInt64(),nullptr,nullptr,0)==22050);
        CHECK(au_clip_edit_range(mono,part["id"].GetInt64(),0,a.data(),b.data(),22050)==22050);
        double energy=0;
        for (int i=0;i<22050;++i) energy+=a[i]*a[i];
        CHECK(std::abs(std::sqrt(energy/22050)-0.3/std::sqrt(2.))<0.002);
        CHECK(au_history_undo());
        CHECK(snapshot()["tracks"][1]["clips"].Empty());
    }
    CHECK(au_paste_special(mono,0,1,1,1,true));
    CHECK(au_track_set_selected(id,false) && au_track_set_selected(mono,true));
    CHECK(au_edit_copy(0,.5));
    CHECK(au_clipboard_info(&info) && info.channels==1 && info.rate==44100);
    CHECK(au_paste_special(id,1,2,1,0,true));
    const auto pasted=snapshot();
    bool found=false;
    for (const auto& c:pasted["tracks"][0]["clips"].GetArray()) {
        if (c["start"].GetDouble()!=1.0) continue;
        CHECK(au_clip_stem_audio(id,c["id"].GetInt64(),nullptr,nullptr,0)==24000);
        CHECK(au_clip_edit_range(id,c["id"].GetInt64(),0,a.data(),b.data(),24000)==24000);
        CHECK(std::equal(a.begin(),a.begin()+24000,b.begin()));
        for (int i=80;i<23920;++i) CHECK(std::abs(a[i]-l[i])<.003f);
        found=true;
    }
    CHECK(found);
    return 0;
}

static int checkDocuments(const fs::path& dir) {
    const auto original = dir / "document.aup3", setup = dir / "template.aup3",
               version = dir / "version.aup3", intro = dir / "intro.aup3";
    CHECK(au_project_new(48000));
    const auto a = au_document_current();
    const auto voice = au_track_add_wave("Guest", 1, 48000);
    CHECK(au_effect_apply_targeted("builtin:Tone", voice, 0, 2, -1, -1, "{}"));
    CHECK(au_track_set_color(voice, 3));
    CHECK(au_track_set_selected(voice, true));
    CHECK(au_project_save_as(original.c_str()));
    CHECK(au_selection_set(.125, .625, -1, -1));
    CHECK(au_edit_copy(.125, .625));
    const auto history = snapshot()["historyIndex"].GetInt();
    const auto b = au_document_new(48000);
    CHECK(b > a && snapshot()["tracks"].Empty());
    CHECK(!au_project_save_as(original.c_str()));
    CHECK(au_edit_paste(0) && snapshot()["duration"].GetDouble() == .5);
    CHECK(au_selection_set(.25, .375, -1, -1));
    CHECK(au_document_activate(a, false));
    CHECK(snapshot()["historyIndex"].GetInt() == history);
    CHECK(snapshot()["selection"]["t0"].GetDouble() == .125 && snapshot()["duration"].GetDouble() == 2);
    const auto music = au_track_add_wave("Intro", 1, 48000);
    CHECK(au_effect_apply_targeted("builtin:Tone", music, 0, 1, -1, -1, "{}"));
    CHECK(au_tags_set_json(R"({"TITLE":"Last guest"})"));
    CHECK(au_project_save());
    const AUCue cues[] = {{.25, .25, "Segment", 1}, {.5, .75, "Last guest", 3}};
    CHECK(au_label_add_set("Cues", cues, 2));
    const auto picture = R"({"id":"test","label":"Old picture","rate":"ntsc24","offset":86401})";
    CHECK(au_project_set_picture(picture));
    const AUGainPoint points[] = {{0,1},{.25,1},{.5,.2},{1,.2},{1.25,1}};
    CHECK(au_track_duck(voice,points,5,"old settings",0,0));
    CHECK(au_track_freeze(voice,0));
    std::ostringstream templateMix;
    templateMix << R"({"buses":[{"id":1,"name":"Dialogue","gain":0,"output":0,"mute":false,"solo":false}],"tracks":[{"id":)"
        << voice << R"(,"route":{"output":1,"sends":[],"pan":[[0,-1],[2,1]],"trim":[[1,-3]],"space":[[0,0]]}}]})";
    CHECK(au_mix_configure(templateMix.str().c_str(),false,0,0));
    CHECK(au_document_snapshot(setup.c_str(), false, -1));
    CHECK(au_document_snapshot(version.c_str(), true, -1));
    CHECK(au_document_snapshot(intro.c_str(), false, music));
    CHECK(!au_document_snapshot(version.c_str(), false, -1));
    CHECK(snapshot()["dirty"].GetBool() && snapshot()["duration"].GetDouble() == 2);
    sqlite3* db = nullptr;
    CHECK(sqlite3_open_v2(setup.c_str(), &db, SQLITE_OPEN_READONLY, nullptr) == SQLITE_OK);
    sqlite3_stmt* statement = nullptr;
    CHECK(sqlite3_prepare_v2(db, "select count(*) from sampleblocks", -1, &statement, nullptr) == SQLITE_OK);
    CHECK(sqlite3_step(statement) == SQLITE_ROW && sqlite3_column_int64(statement, 0) == 0);
    sqlite3_finalize(statement);
    CHECK(sqlite3_prepare_v2(db, "select count(*) from project_history", -1, &statement, nullptr) == SQLITE_OK);
    CHECK(sqlite3_step(statement) == SQLITE_ROW && sqlite3_column_int64(statement, 0) == 0);
    sqlite3_finalize(statement);
    sqlite3_close(db);
    CHECK(snapshot()["picture"] == picture && snapshot()["tracks"][0].HasMember("frozenUntil"));
    CHECK(au_document_activate(b, true));
    CHECK(snapshot()["selection"]["t0"].GetDouble() == .25);
    CHECK(!au_document_activate(a, true) && au_document_current() == b);
    CHECK(au_history_undo() && snapshot()["tracks"].Empty());
    CHECK(au_history_redo() && snapshot()["duration"].GetDouble() == .5);
    CHECK(au_document_open_copy(setup.c_str()));
    const auto blank = snapshot();
    CHECK(blank["tracks"].Size() == 3 && blank["tracks"][0]["clips"].Empty());
    CHECK(!blank["tracks"][0].HasMember("frozenUntil") && !blank["tracks"][0].HasMember("duckSettings"));
    rapidjson::Document route;
    CHECK(!route.Parse(blank["tracks"][0]["route"].GetString()).HasParseError());
    CHECK(route["output"].GetInt() == 1 && route["sends"].Empty() && route["pan"].Empty()
          && route["trim"].Empty() && route["space"].Empty());
    CHECK(blank["tracks"][2]["labels"].Size() == 1 && blank["tracks"][2]["labels"][0]["cueKind"] == 1);
    CHECK(blank["picture"].GetStringLength() == 0 && !parse(au_tags_get_json()).HasMember("TITLE"));
    CHECK(snapshot()["tracks"][0]["colorIndex"].GetInt() == 3);
    CHECK(snapshot()["path"].GetStringLength() == 0 && !snapshot()["canUndo"].GetBool());
    CHECK(au_document_open_copy(intro.c_str()));
    CHECK(snapshot()["duration"].GetDouble() == 1 && snapshot()["tracks"][0]["clips"].Empty());
    CHECK(au_document_open_copy(version.c_str()));
    CHECK(snapshot()["picture"] == picture && snapshot()["tracks"][0].HasMember("frozenUntil"));
    CHECK(snapshot()["tracks"][2]["labels"].Size() == 2 && parse(au_tags_get_json())["TITLE"] == "Last guest");
    CHECK(!route.Parse(snapshot()["tracks"][0]["route"].GetString()).HasParseError() && route["pan"].Size() == 2);
    CHECK(au_track_delete(snapshot()["tracks"][0]["id"].GetInt64()));
    CHECK(au_document_open_copy(version.c_str()));
    CHECK(snapshot()["duration"].GetDouble() == 2);
    return 0;
}

static int checkExportEnds(const fs::path& dir) {
    CHECK(checkDocuments(dir)==0);
    CHECK(checkChannelEdits()==0);
    CHECK(au_project_new(48000));
    const auto voice = au_track_add_wave("Voice", 1, 48000);
    CHECK(au_effect_apply_targeted("builtin:Tone", voice, 0, 2, -1, -1, "{}"));
    const auto markers = au_track_add_label("Notes");
    CHECK(au_label_add(markers, 10, 10, "Later") >= 0);
    const auto render = [&](const char* file, bool selected = false, double end = 0) {
        return au_export_audio_ex((dir / file).c_str(), "WAV", 48000, 1,
                                  end > 0, selected, 0, end, nullptr);
    };
    CHECK(render("marker.wav"));
    const auto bed = au_track_add_wave("Bed", 1, 48000);
    CHECK(au_effect_apply_targeted("builtin:Tone", bed, 0, 20, -1, -1, "{}"));
    CHECK(au_track_set_mute(bed, true));
    CHECK(render("muted.wav"));
    CHECK(render("range.wav", false, 3));
    CHECK(au_track_set_mute(bed, false));
    const auto bedClip = snapshot()["tracks"][2]["clips"][0]["id"].GetInt64();
    CHECK(au_clip_set_flags(bed, bedClip, true, false));
    CHECK(render("muted-clip.wav"));
    CHECK(au_clip_set_flags(bed, bedClip, false, false));
    CHECK(au_track_set_selected(voice, true) && au_track_set_selected(bed, false));
    CHECK(render("selected.wav", true));
    CHECK(au_track_set_solo(voice, true));
    CHECK(render("solo.wav"));
    CHECK(au_track_set_mute(bed, true));
    const auto before = snapshot();
    CHECK(au_export_track(bed, (dir / "focused.wav").c_str(), "WAV", 44100, 1, true, 3, 4, "{\"bitDepth\":24}"));
    CHECK(!au_export_track(bed, (dir / "bad.wav").c_str(), "BAD", 44100, 1, false, 0, 0, nullptr));
    CHECK(snapshot()["tracks"] == before["tracks"]);
    CHECK(au_project_new(48000) && au_import_file((dir / "focused.wav").c_str(), -1, 0));
    const auto copy = snapshot();
    CHECK(copy["tracks"][0]["sampleRate"].GetDouble() == 44100);
    CHECK(copy["tracks"][0]["channels"].GetInt() == 1);
    CHECK(copy["duration"].GetDouble() == 1.0);
    const auto copyID = copy["tracks"][0]["id"].GetInt64();
    auto sampleStats = parse(au_track_statistics_json(copyID, 0, 1.1));
    CHECK(sampleStats.IsObject() && sampleStats["frames"].GetInt() == 48510);
    CHECK(sampleStats["stats"][0]["peakAt"].GetInt() < 44100);
    const auto matched = dir / "voice-matched.wav";
    const auto inputWave = dir / "focused.wav";
    auto matchedStats = parse(au_measure_audio_json(inputWave.c_str(), matched.c_str(), -23, -1));
    CHECK(matchedStats.IsObject() && matchedStats["written"].GetBool());
    CHECK(std::abs(matchedStats["lufs"].GetDouble() + 23) < 0.2);
    CHECK(!au_measure_audio_json(inputWave.c_str(), matched.c_str(), -10, -1));
    const std::string conflict = au_engine_last_error();
    std::string background;
    std::thread([&] {
        auto* invalid = au_measure_audio_json(nullptr, nullptr, 0, 0);
        au_engine_free_string(invalid);
        background = au_engine_last_error();
    }).join();
    CHECK(!background.empty() && background != conflict && conflict == au_engine_last_error());
    CHECK(parse(au_measure_audio_json(matched.c_str(), nullptr, 0, 0))["stats"] == matchedStats["stats"]);
    for (const auto* file : {"marker.wav", "muted.wav", "muted-clip.wav", "selected.wav", "solo.wav", "range.wav"}) {
        CHECK(au_project_new(48000) && au_import_file((dir / file).c_str(), -1, 0));
        const auto duration = snapshot()["duration"].GetDouble();
        std::cout << "[TEST] " << file << " " << duration << "s\n";
        CHECK(duration == (std::string(file) == "range.wav" ? 3.0 : 2.0));
    }
    return 0;
}

static int checkRangeTargets(const fs::path& dir) {
    CHECK(au_project_new(48000));
    const auto a = au_track_add_wave("Take", 1, 48000);
    const auto b = au_track_add_wave("Take", 1, 48000);
    for (auto id : {a, b}) {
        CHECK(au_effect_apply_targeted("builtin:Tone", id, 0, 1, -1, -1,
                                       R"({"Frequency":440,"Amplitude":0.1})"));
        CHECK(au_track_set_selected(id, false));
    }
    CHECK(au_selection_set(0.25, 0.75, -1, -1));
    auto before = snapshot();
    CHECK(!au_edit_delete(0.25, 0.75, true));
    CHECK(!au_edit_delete(0.25, 0.75, false));
    CHECK(!au_edit_cut(0.25, 0.75, false));
    CHECK(!au_edit_copy(0.25, 0.75));
    CHECK(!au_edit_silence(0.25, 0.75));
    CHECK(!au_edit_trim_to_selection(0.25, 0.75));
    CHECK(!au_edit_insert_silence(0.25, 0.5));
    auto after = snapshot();
    CHECK(after["tracks"] == before["tracks"] && after["selection"] == before["selection"]);
    CHECK(after["historyIndex"] == before["historyIndex"]);
    CHECK(au_track_set_selected(a, true) && au_edit_copy(0.25, 0.75));
    // Both ends snap to the same frame. Keep the take, history and clipboard.
    CHECK(!au_edit_trim_to_selection(.5, .500001));
    CHECK(!au_edit_cut(.5, .500001, true));
    CHECK(!au_edit_copy(.5, .500001));
    CHECK(snapshot()["historyIndex"] == before["historyIndex"]);
    CHECK(au_track_set_selected(a, false) && au_edit_paste_replacing(0.25, 0.75));
    auto pasted = snapshot();
    CHECK(pasted["tracks"].Size() == 3 && pasted["tracks"][2]["clips"][0]["start"] == 0.25);
    CHECK(pasted["tracks"][2]["clips"][0]["end"] == 0.75);
    CHECK(au_history_undo());
    for (auto id : {a, b}) {
        float peaks[3]{};
        CHECK(au_waveform_get_track_peaks(id, 0, 0.3, 0.7, 1, peaks));
        CHECK(std::abs(peaks[1] - 0.1) < 0.001);
    }
    CHECK(!au_export_audio((dir / "missing-folder" / "test.wav").c_str(), "WAV", 48000, 1, false, 0, 0, nullptr));
    CHECK(!au_export_audio((dir / "empty-range.wav").c_str(), "WAV", 48000, 1, true, 0.5, 0.5, nullptr));
    CHECK(!fs::exists(dir / "empty-range.wav"));
    CHECK(au_export_multiple_by_tracks(dir.c_str(), "WAV", 48000, nullptr));
    CHECK(fs::exists(dir / "Take.wav") && fs::exists(dir / "Take_2.wav"));
    CHECK(au_track_set_mute(b, true));
    CHECK(au_master_set_gain_db(12));
    const auto boosted = dir / "boosted.wav";
    CHECK(au_export_audio(boosted.c_str(), "WAV", 48000, 1, false, 0, 0, nullptr));
    CHECK(au_project_new(48000) && au_import_file(boosted.c_str(), -1, 0));
    CHECK(checkAudio(0.1 * std::pow(10.0, 12.0 / 20.0)));
    return 0;
}

static int checkTrackEdits(const fs::path& dir) {
    CHECK(au_project_new(48000));
    const auto left = au_track_add_wave("Left", 1, 48000);
    const auto right = au_track_add_wave("Right", 1, 32000);
    const auto target = au_track_add_wave("Target", 1, 44100);
    CHECK(au_effect_apply_targeted("builtin:Tone", left, 0, 1, -1, -1, R"({"Frequency":440,"Amplitude":0.2})"));
    CHECK(au_effect_apply_targeted("builtin:Tone", right, 0, 1, -1, -1, R"({"Frequency":660,"Amplitude":0.4})"));
    const auto clip = snapshot()["tracks"][1]["clips"][0]["id"].GetInt64();
    CHECK(au_clip_move(right, clip, 0, target));
    const int64_t solos[] = {left, target};
    CHECK(au_track_set_solos(solos, 2));
    CHECK(au_track_set_solos(nullptr, 0));
    CHECK(au_history_undo());
    auto beforePair = snapshot();
    CHECK(beforePair["tracks"][0]["solo"].GetBool() && beforePair["tracks"][2]["solo"].GetBool());
    CHECK(!beforePair["tracks"][1]["solo"].GetBool());
    CHECK(au_history_redo());
    const auto locked = snapshot()["tracks"][2]["clips"][0]["id"].GetInt64();
    CHECK(au_clip_set_flags(target, locked, false, true));
    const auto lockHistory = snapshot()["historyIndex"].GetInt();
    CHECK(!au_track_delete(target));
    CHECK(!au_track_make_stereo(left, target));
    CHECK(au_track_mix_and_render(true, false) == -1);
    CHECK(snapshot()["historyIndex"] == lockHistory && snapshot()["tracks"].Size() == 3);
    CHECK(au_track_mix_and_render(false, false) >= 0);
    CHECK(au_history_undo());
    CHECK(au_track_pair_stereo(left, target, true) >= 0);
    auto kept = snapshot();
    CHECK(kept["tracks"].Size() == 4 && kept["tracks"][0]["channels"].GetInt() == 2);
    CHECK(kept["tracks"][1]["mute"].GetBool() && kept["tracks"][3]["mute"].GetBool());
    CHECK(au_history_undo());
    CHECK(au_clip_set_flags(target, locked, false, false));
    CHECK(au_track_make_stereo(left, target));
    auto stereo = snapshot();
    CHECK(stereo["tracks"][0]["channels"].GetInt() == 2);
    const auto id = stereo["tracks"][0]["id"].GetInt64();
    float peaks[3]{};
    CHECK(au_waveform_get_track_peaks(id, 1, 0.91, 0.98, 1, peaks));
    CHECK(std::abs(peaks[1] - 0.4) < 0.003);
    CHECK(au_track_split_stereo(id));
    auto split = snapshot();
    CHECK(split["tracks"].Size() == 3);
    CHECK(split["tracks"][0]["pan"].GetDouble() == -1);
    CHECK(split["tracks"][1]["pan"].GetDouble() == 1);
    CHECK(split["tracks"][2]["id"].GetInt64() == right);
    CHECK(au_history_undo() && snapshot()["tracks"][0]["channels"].GetInt() == 2);
    CHECK(au_history_redo());
    CHECK(au_track_delete(right));

    const auto a = split["tracks"][0]["id"].GetInt64();
    const auto b = split["tracks"][1]["id"].GetInt64();
    CHECK(au_track_set_selected(a, true) && au_track_set_selected(b, true));
    CHECK(au_edit_copy(0.2, 0.8));
    const auto saved = dir / "Channels.aup3";
    CHECK(au_project_save_as(saved.c_str()));
    CHECK(au_project_new(96000));
    CHECK(au_edit_paste(0.1));
    auto pasted = snapshot();
    CHECK(pasted["tracks"].Size() == 2);
    CHECK(std::abs(pasted["duration"].GetDouble() - 0.7) < 1e-5);
    CHECK(au_history_undo() && snapshot()["tracks"].Empty());
    CHECK(au_history_redo() && snapshot()["tracks"].Size() == 2);
    CHECK(au_project_open(saved.c_str()));
    CHECK(au_edit_paste(1.0));
    CHECK(std::abs(snapshot()["duration"].GetDouble() - 1.6) < 1e-5);

    CHECK(au_project_new(48000));
    const auto empty = au_track_add_wave("Empty", 2, 48000);
    CHECK(au_track_mix_to_mono(empty) && snapshot()["tracks"][0]["channels"] == 1);
    CHECK(au_track_delete(empty));
    const auto balanced = au_track_add_wave("Balance", 2, 48000);
    CHECK(au_effect_apply_targeted("builtin:Tone", balanced, 0.2, 0.3, -1, -1,
                                   R"({"Frequency":1000,"Amplitude":0.5})"));
    const auto take = snapshot()["tracks"][0]["clips"][0]["id"].GetInt64();
    CHECK(au_envelope_set_point(balanced, take, 0.2, 0.5));
    CHECK(au_track_set_gain_db(balanced, -6) && au_track_set_pan(balanced, -1));
    CHECK(au_track_split_stereo(balanced));
    split = snapshot();
    CHECK(std::abs(split["tracks"][0]["gainDb"].GetDouble() + 6.0) < 0.001);
    CHECK(split["tracks"][1]["gainDb"].GetDouble() <= -119);
    CHECK(au_track_make_stereo(split["tracks"][0]["id"].GetInt64(), split["tracks"][1]["id"].GetInt64()));
    const auto combined = snapshot()["tracks"][0]["id"].GetInt64();
    CHECK(au_waveform_get_track_peaks(combined, 0, 0.2, 0.3, 1, peaks));
    CHECK(std::abs(peaks[1] - 0.1253) < 0.001);
    CHECK(au_waveform_get_track_peaks(combined, 1, 0.2, 0.3, 1, peaks) && peaks[1] == 0);

    CHECK(au_project_new(48000));
    const auto voice = au_track_add_wave("Voice", 1, 48000);
    CHECK(au_effect_apply_targeted("builtin:Tone", voice, 0, 1, -1, -1, R"({"Frequency":500,"Amplitude":0.6})"));
    const auto voiceClip = snapshot()["tracks"][0]["clips"][0]["id"].GetInt64();
    CHECK(au_clip_set_gain_db(voice, voiceClip, -12.0f));
    const auto gainFile = dir / "Gain.aup3";
    CHECK(au_project_save_as(gainFile.c_str()));
    const auto level = [] { return parse(au_analyze_loudness_json(0.25, 0.75, false))["integratedLufs"].GetDouble(); };
    const auto before = level();
    CHECK(au_project_new(48000) && au_project_open(gainFile.c_str()));
    CHECK(std::abs(level() - before) < 0.01);
    const auto loaded = snapshot()["tracks"][0]["id"].GetInt64();
    CHECK(au_clip_split_at(loaded, 0.5));
    const auto unedited = snapshot();
    const auto initialLeft = unedited["tracks"][0]["clips"][0]["id"].GetInt64();
    const auto initialRight = unedited["tracks"][0]["clips"][1]["id"].GetInt64();
    CHECK(au_transition(loaded,initialLeft,initialRight,-1,.375,.625,0,0,(dir/"listen.wav").c_str()));
    CHECK(snapshot()["tracks"]==unedited["tracks"]);
    CHECK(au_transition(loaded,initialLeft,initialRight,-1,.375,.625,0,0,nullptr));
    CHECK(std::abs(level()-before)<.02);
    const auto transitionPath = dir/"Joined.aup3";
    CHECK(au_project_save_as(transitionPath.c_str()));
    CHECK(au_project_new(48000) && au_project_open(transitionPath.c_str()));
    for (const auto width : {.4,.1}) {
        const auto current = snapshot();
        const auto& row = current["tracks"][0];
        int64_t left=-1,right=-1,fade=-1;
        CHECK(row["clips"].Size()==3);
        for (auto& c : row["clips"].GetArray()) {
            const auto id = c["id"].GetInt64();
            if (c.HasMember("transitionShape")) fade=id;
            else if (c["start"].GetDouble()<.1) left=id;
            else right=id;
        }
        CHECK(left>=0 && right>=0 && fade>=0);
        CHECK(au_transition(row["id"].GetInt64(),left,right,fade,.5-width/2,.5+width/2,0,0,nullptr));
        CHECK(std::abs(level()-before)<.02);
    }
    CHECK(au_project_new(48000) && au_project_open(gainFile.c_str()));
    const auto reopened = snapshot()["tracks"][0]["id"].GetInt64();
    CHECK(au_clip_split_at(reopened, 0.5));
    CHECK(au_clip_crossfade(reopened, 0.25, 0.75, false));
    CHECK(std::abs(level() - before) < 0.02);
    CHECK(!au_clip_crossfade(reopened, 0.1, 0.9, false));
    CHECK(au_history_undo());
    CHECK(std::abs(level() - before) < 0.01);
    return 0;
}

static int checkMacImports(const fs::path& wav) {
    const auto dir = wav.parent_path();
    const auto m4a = dir / "Nativé audio.m4a";
    const auto aac = dir / "ADTS.aac";
    const auto alac = dir / "Lossless.m4a";
    auto encode = [&](const fs::path& out, const char* container, const char* codec, int channels) {
        return QProcess::execute("/usr/bin/afconvert", {"-f", container, "-d", codec, "-c",
            QString::number(channels), QString::fromStdString(wav.string()), QString::fromStdString(out.string())}) == 0;
    };
    CHECK(encode(m4a, "m4af", "aac", 2));
    CHECK(encode(aac, "adts", "aac", 1));
    CHECK(encode(alac, "m4af", "alac", 1));
    const auto renamed = dir / "Disguised.wav";
    const auto misplaced = dir / "Actually PCM.m4a";
    fs::copy_file(m4a, renamed);
    fs::copy_file(wav, misplaced);
    for (const auto& path : {m4a, aac, alac, renamed, misplaced}) {
        CHECK(au_project_new(44100));
        CHECK(au_import_file(path.c_str(), -1, 0.5));
        const auto state = snapshot();
        CHECK(state["tracks"].Size() == 1);
        const auto& track = state["tracks"][0];
        CHECK(track["channels"].GetInt() == (path == m4a || path == renamed ? 2 : 1));
        CHECK(track["sampleRate"].GetDouble() == 48000);
        CHECK(track["name"].GetString() == path.stem().string());
        CHECK(track["clips"][0]["start"].GetDouble() == 0.5);
        CHECK(std::abs(track["clips"][0]["duration"].GetDouble() - 0.25) < (path == aac ? 0.075 : 0.001));
        float peak[3]{};
        CHECK(au_waveform_get_track_peaks(track["id"].GetInt64(), 0, 0.6, 0.7, 1, peak) && peak[1] > 0.2);
        CHECK(au_history_undo() && snapshot()["tracks"].Empty());
    }
    const auto broken = dir / "Damaged.m4a";
    std::ofstream(broken, std::ios::binary) << "unrecognized file contents";
    const auto partial = dir / "Incomplete.m4a";
    fs::copy_file(m4a, partial);
    fs::resize_file(partial, 32);
    // Keep the packet table, but cut the download short during audio data.
    const auto cut = dir / "Missing tail.m4a";
    fs::copy_file(m4a, cut);
    CHECK(fs::file_size(cut) > 512);
    fs::resize_file(cut, fs::file_size(cut) - 512);
    const char* names[] = {"One", "Two"};
    const char* parts[] = {m4a.c_str(), alac.c_str()};
    CHECK(au_import_stems(parts, names, 2, 0.25));
    CHECK(snapshot()["tracks"].Size() == 2);
    const int history = snapshot()["historyIndex"].GetInt();
    for (const auto& bad : {broken, partial, cut}) {
        CHECK(!au_import_file(bad.c_str(), -1, 0));
        CHECK(std::string(au_engine_last_error()).find("FFmpeg") == std::string::npos);
        CHECK(std::string(au_engine_last_error()).find("WAV") != std::string::npos);
        parts[1] = bad.c_str();
        CHECK(!au_import_stems(parts, names, 2, 0));
        CHECK(std::string(au_engine_last_error()).find("Stem 2") != std::string::npos);
        CHECK(snapshot()["tracks"].Size() == 2 && snapshot()["historyIndex"].GetInt() == history);
    }
    CHECK(au_history_undo() && snapshot()["tracks"].Empty());
    // Where an encoder is installed, make two camera audio streams. The
    // second starts 250 ms late. Preserve both streams and the empty edit.
    const auto ffmpeg = QStandardPaths::findExecutable("ffmpeg");
    if (!ffmpeg.isEmpty()) {
        const auto movie = dir / "Dialog.mp4";
        const auto source = QString::fromStdString(wav.string());
        CHECK(QProcess::execute(ffmpeg, {"-nostdin", "-v", "error", "-i", source, "-itsoffset", "0.25",
            "-i", source, "-map", "0:a", "-map", "1:a", "-c:a", "aac", QString::fromStdString(movie.string())}) == 0);
        CHECK(au_import_file(movie.c_str(), -1, 0));
        auto state = snapshot();
        const auto& streams = state["tracks"];
        CHECK(streams.Size() == 2);
        CHECK(streams[0]["name"] != streams[1]["name"]);
        const auto id = streams[1]["id"].GetInt64();
        float peak[3]{};
        CHECK(au_waveform_get_track_peaks(id, 0, 0.03, 0.16, 1, peak) && peak[1] < 0.001);
        CHECK(au_waveform_get_track_peaks(id, 0, 0.3, 0.44, 1, peak) && peak[1] > 0.2);
        CHECK(au_history_undo() && snapshot()["tracks"].Empty());
        // A fragmented AAC stream lacking a gapless edit list can include
        // padding, but must retain the full quarter-second source.
        const auto fragmented = dir / "Fragmented.m4a";
        CHECK(QProcess::execute(ffmpeg, {"-nostdin", "-v", "error", "-i", source, "-c:a", "aac",
            "-movflags", "+frag_keyframe+empty_moov", QString::fromStdString(fragmented.string())}) == 0);
        CHECK(au_import_file(fragmented.c_str(), -1, 0));
        CHECK(snapshot()["tracks"][0]["clips"][0]["duration"].GetDouble() >= 0.25);
        CHECK(au_history_undo() && snapshot()["tracks"].Empty());
    }
    return 0;
}

static int checkStemsImport(const fs::path& dir) {
    CHECK(au_project_new(48000));
    const auto src = au_track_add_wave("StemSrc", 1, 48000);
    CHECK(src >= 0);
    CHECK(au_effect_apply_targeted("builtin:Tone", src, 0, 0.25, -1, -1, R"({"Frequency":440,"Amplitude":0.5})"));
    const auto first = dir / "StemOne.wav";
    CHECK(au_export_audio(first.c_str(), "WAV", 48000, 1, false, 0, 0, nullptr));
    CHECK(au_project_new(48000));
    const auto src2 = au_track_add_wave("StemSrc2", 1, 48000);
    CHECK(src2 >= 0);
    CHECK(au_effect_apply_targeted("builtin:Tone", src2, 0, 0.25, -1, -1, R"({"Frequency":660,"Amplitude":0.5})"));
    const auto second = dir / "StemTwo.wav";
    CHECK(au_export_audio(second.c_str(), "WAV", 48000, 1, false, 0, 0, nullptr));
    // Decoders can return success after reading just the prefix of a file.
    // A bad second stem must not add either track or replace the redo branch.
    std::vector<fs::path> partials;
    for (const auto& format : {"WAV", "AIFF", "FLAC", "OGG"}) {
        auto part = dir / (std::string("Partial.") + format);
        CHECK(au_export_audio(part.c_str(), format, 48000, 1, false, 0, 0, nullptr));
        partials.push_back(part);
    }

    CHECK(au_project_new(48000));
    const auto history = snapshot()["historyIndex"].GetInt();
    const std::string a = first.string(), b = second.string();
    const char* paths[2] = {a.c_str(), b.c_str()};
    const char* stemNames[2] = {"Drums", "Basse \xF0\x9F\x8E\xB5"};
    CHECK(au_import_stems(paths, stemNames, 2, 1.0));
    auto state = snapshot();
    CHECK(state["tracks"].Size() == 2);
    CHECK(state["historyIndex"].GetInt() == history + 1);
    for (rapidjson::SizeType i = 0; i < 2; ++i) {
        CHECK(std::string(state["tracks"][i]["name"].GetString()) == stemNames[i]);
        CHECK(state["tracks"][i]["clips"].Size() == 1);
        CHECK(std::string(state["tracks"][i]["clips"][0]["name"].GetString()) == stemNames[i]);
        CHECK(std::abs(state["tracks"][i]["clips"][0]["start"].GetDouble() - 1.0) < 1e-6);
    }
    CHECK(au_history_undo());
    CHECK(snapshot()["tracks"].Empty());
    CHECK(au_import_stems(paths, stemNames, 2, 0.0));
    CHECK(std::abs(snapshot()["tracks"][0]["clips"][0]["start"].GetDouble()) < 1e-9);
    CHECK(au_history_undo());

    const std::string missing = (dir / "NoSuchStem.wav").string();
    CHECK(!au_import_file(missing.c_str(), -1, 0.0));
    const auto empty = dir / "Empty.wav";
    std::ofstream(empty, std::ios::binary).close();
    CHECK(!au_import_file(empty.c_str(), -1, 0.0));
    const char* badPaths[2] = {a.c_str(), missing.c_str()};
    CHECK(!au_import_stems(badPaths, stemNames, 2, 0.0));
    CHECK(!std::string(au_engine_last_error()).empty());
    CHECK(snapshot()["tracks"].Empty());
    CHECK(snapshot()["historyIndex"].GetInt() == history);
    const auto corrupt = dir / "CorruptStem.wav";
    std::ofstream(corrupt, std::ios::binary) << "not audio data";
    const std::string c = corrupt.string();
    const char* corruptPaths[2] = {a.c_str(), c.c_str()};
    CHECK(!au_import_stems(corruptPaths, stemNames, 2, 0.0));
    CHECK(snapshot()["tracks"].Empty());
    CHECK(snapshot()["historyIndex"].GetInt() == history);
    for (const auto& part : partials) {
        const auto path = part.string();
        CHECK(au_import_file(path.c_str(), -1, 0) && au_history_undo());
        fs::resize_file(part, fs::file_size(part) * 2 / 3);
        const char* incomplete[] = {a.c_str(), path.c_str()};
        CHECK(!au_import_file(path.c_str(), -1, 0));
        CHECK(!au_import_stems(incomplete, stemNames, 2, 0));
        CHECK(snapshot()["tracks"].Empty());
        CHECK(snapshot()["historyIndex"].GetInt() == history);
        CHECK(snapshot()["canRedo"].GetBool());
    }
    CHECK(checkMacImports(first) == 0);
    return 0;
}

int main(int argc, char** argv) {
    {
        DeviceMonitor monitor;
        float stereo[]{.75f, -.75f, .5f, .5f};
        monitor.Apply(stereo, 2, 2);
        CHECK(stereo[0] == .75f && stereo[1] == -.75f);
        monitor.switches.store(3);
        monitor.Apply(stereo, 2, 2);
        CHECK(stereo[0] == 0 && stereo[1] == 0 && std::abs(stereo[2] - .05f) < 1e-6);
    }
    TestWorkspace workspace;
    const auto& dir = workspace.dir;
    const auto original = dir / "Original é.aup3";
    const auto copy = dir / "Copy.aup3";
#ifdef __APPLE__
    // Discover a linked external directory once, even when two links lead
    // back to the root. HOME belongs to this test process alone.
    const auto plugins = dir / "Library/Audio/Plug-ins/VST3";
    const auto external = dir / "External";
    fs::create_directories(plugins);
    fs::create_directory(external);
    fs::create_directory_symlink(external, plugins / "External");
    fs::create_directory_symlink(plugins, external / "Return A");
    fs::create_directory_symlink(plugins, external / "Return B");
#endif
    CHECK(au_engine_init(argc > 1 ? argv[1] : AU4_DEFAULT_SHARE_DIR));
    struct Shutdown {
        ~Shutdown() { au_engine_shutdown(); }
    } shutdown;

    if (argc > 2 && std::string(argv[2]) == "--without-ffmpeg") {
        const auto formats = parse(au_export_formats_json());
        for (const auto& format : formats.GetArray()) CHECK(format["formatId"] != "FFMPEG");
        return checkStemsImport(dir);
    }
    if (argc == 4 && std::string(argv[2]) == "--second-editor") {
        CHECK(au_project_new(44100));
        CHECK(au_track_add_wave("Unrelated unsaved take", 2, 44100) >= 0);
        CHECK(!au_project_open(argv[3]));
        CHECK(!au_project_save_as(argv[3]));
        CHECK(snapshot()["dirty"].GetBool() && snapshot()["tracks"][0]["name"] == "Unrelated unsaved take");
        return 0;
    }

    CHECK(au_project_new(44100));
    const auto track = au_track_add_wave("Voice", 1, 44100);
    CHECK(track >= 0);
    CHECK(au_effect_apply_targeted("builtin:Tone", track, 0, 1, -1, -1, R"({"Frequency":440,"Amplitude":0.5})"));
    CHECK(checkAudio(0.5));
    // Reusing a name after a partial sync must not attach another project's
    // recovery data to a new take or delete the remaining recovery files.
    const auto orphan = dir / "Partial sync.aup3";
    for (const auto* suffix : {"-wal", "-shm", "-journal"}) {
        const auto sidecar = orphan.string() + suffix;
        std::ofstream(sidecar, std::ios::binary) << "preserve";
        CHECK(!au_project_save_as(orphan.c_str()));
        CHECK(std::string(au_engine_last_error()).find("recovery files") != std::string::npos);
        CHECK(!fs::exists(orphan) && !fs::exists(dir / ".Partial sync.aup3.studio-lock"));
        CHECK(snapshot()["dirty"].GetBool() && checkAudio(0.5));
        std::string content;
        std::ifstream(sidecar, std::ios::binary) >> content;
        CHECK(content == "preserve" && fs::remove(sidecar));
    }
    CHECK(au_project_save_as(original.c_str()));
    CHECK(!snapshot()["dirty"].GetBool());
    // The first editor may be idle between SQLite writes. Another editor
    // must still refuse to adopt or replace its live project.
    CHECK(QProcess::execute(QString::fromUtf8(argv[0]), {AU4_DEFAULT_SHARE_DIR, "--second-editor",
                            QString::fromUtf8(original.c_str())}) == 0);
    CHECK(checkAudio(0.5));
    CHECK(au_history_undo());
    CHECK(snapshot()["dirty"].GetBool());
    CHECK(au_history_redo());
    CHECK(!snapshot()["dirty"].GetBool());

    // Abandon the saved state in the undo queue, then discard the branch.
    CHECK(au_history_undo());
    CHECK(au_track_rename(track, "Unsaved branch"));
    CHECK(au_project_new(48000));
    CHECK(snapshot()["sampleRate"].GetDouble() == 48000);
    CHECK(au_project_open(original.c_str()));
    CHECK(checkAudio(0.5));
    CHECK(snapshot()["sampleRate"].GetDouble() == 44100);
    CHECK(std::string(snapshot()["tracks"][0]["name"].GetString()) == "Voice");

    const auto loaded = snapshot()["tracks"][0]["id"].GetInt64();
    CHECK(au_track_set_gain_db(loaded, -3) && snapshot()["dirty"].GetBool());
    CHECK(au_history_undo() && !snapshot()["dirty"].GetBool());
    CHECK(au_track_set_mute(loaded, true) && snapshot()["dirty"].GetBool());
    CHECK(au_history_undo() && !snapshot()["dirty"].GetBool());
    CHECK(au_track_delete(loaded));
    // Force compaction by discarding more audio than is in the saved
    // project. The files from an earlier, interrupted compaction must
    // survive even if only a journal remains at the next available name.
    const auto unused = au_track_add_wave("Discarded take", 1, 44100);
    CHECK(unused >= 0 && au_effect_apply_targeted("builtin:Tone", unused, 0, 4, -1, -1, "{}"));
    const std::vector<fs::path> leftovers{
        original.string() + "_compact_temp", original.string() + "_compact_back",
        original.string() + "_compact_temp.2-wal", original.string() + "_compact_back.3-journal"
    };
    for (const auto& path : leftovers) {
        std::ofstream(path, std::ios::binary) << "preserve";
    }
    CHECK(au_project_new(48000));
    for (const auto& path : leftovers) {
        std::string content;
        std::ifstream(path, std::ios::binary) >> content;
        CHECK(content == "preserve" && fs::file_size(path) == 8);
    }
    CHECK(au_project_open(original.c_str()));
    CHECK(checkAudio(0.5));
    const auto reopened = snapshot()["tracks"][0]["id"].GetInt64();
    CHECK(au_effect_apply_targeted("builtin:Amplify", reopened, 0, 1, -1, -1, R"({"Ratio":0.4,"AllowClipping":true})"));
    CHECK(checkAudio(0.2));
    CHECK(au_project_save_as(copy.c_str()));
    // A recording with a long descriptive name still fits the file system
    // along with its SQLite journal. The editor lock must fit as well.
    const auto longName = dir / (std::string(241, 'x') + ".aup3");
    CHECK(au_project_save_as(longName.c_str()));
    CHECK(au_project_new(44100));
    CHECK(au_project_open(longName.c_str()));
    CHECK(checkAudio(0.2));
    CHECK(au_project_save());
    CHECK(au_project_open(original.c_str()));
    // The new attached database must use Audacity's 64 KiB project pages.
    sqlite3* saved = nullptr;
    CHECK(sqlite3_open_v2(copy.c_str(), &saved, SQLITE_OPEN_READONLY, nullptr) == SQLITE_OK);
    sqlite3_stmt* pageSize = nullptr;
    CHECK(sqlite3_prepare_v2(saved, "PRAGMA page_size", -1, &pageSize, nullptr) == SQLITE_OK);
    CHECK(sqlite3_step(pageSize) == SQLITE_ROW && sqlite3_column_int(pageSize, 0) == 65536);
    CHECK(sqlite3_finalize(pageSize) == SQLITE_OK);
    CHECK(sqlite3_close(saved) == SQLITE_OK);
    CHECK(checkAudio(0.5));
    CHECK(au_project_open(copy.c_str()));
    CHECK(checkAudio(0.2));
    CHECK(!au_project_open((dir / "." / "Copy.aup3").c_str()));
    CHECK(checkAudio(0.2));
    // Incomplete transfers must not replace the live session, turn a short
    // channel into a separate track or prune blocks from the damaged copy.
    int partialIndex = 0;
    for (const auto* damage : {
        "UPDATE sampleblocks SET samples=substr(samples,1,length(samples)-8)",
        "UPDATE sampleblocks SET samples=NULL WHERE blockid=(SELECT min(blockid) FROM sampleblocks)",
        "UPDATE project SET doc=substr(doc,1,length(doc)-3)",
        "UPDATE project SET doc=substr(doc,1,length(doc)-1)"}) {
        const auto partial = dir / ("Interrupted transfer " + std::to_string(++partialIndex) + ".aup3");
        CHECK(captureSession(copy, partial) == 0);
        sqlite3* db = nullptr;
        CHECK(sqlite3_open(partial.c_str(), &db) == SQLITE_OK);
        CHECK(sqlite3_exec(db, damage, nullptr, nullptr, nullptr) == SQLITE_OK && sqlite3_changes(db) > 0);
        CHECK(sqlite3_close(db) == SQLITE_OK);
        const auto contents = [&] {
            std::ifstream stream(partial, std::ios::binary);
            return std::string(std::istreambuf_iterator<char>(stream), {});
        };
        const auto before = contents();
        CHECK(!au_project_open(partial.c_str()));
        CHECK(checkAudio(0.2) && !before.empty() && contents() == before);
    }
    // This upstream layout fixture has valid clip lengths but missing SQLite
    // overflow pages in sampleblocks. Opening used to fail only at playback.
    const auto brokenAudio = dir / "Incomplete audio pages.aup4";
    fs::copy_file(fs::path(AU4_DEFAULT_SHARE_DIR).parent_path() / "src/project/tests/data/test.aup4", brokenAudio);
    CHECK(!au_project_open(brokenAudio.c_str()));
    CHECK(std::string(au_engine_last_error()).find("audio data") != std::string::npos);
    CHECK(checkAudio(0.2));
    const auto invalid = dir / "Empty.aup3";
    std::ofstream(invalid).close();
    CHECK(!au_project_open(invalid.c_str()));
    CHECK(fs::file_size(invalid) == 0);
    CHECK(checkAudio(0.2));

    const auto edited = snapshot()["tracks"][0]["id"].GetInt64();
    const auto clip = snapshot()["tracks"][0]["clips"][0]["id"].GetInt64();
    CHECK(au_track_set_color(edited, 5));
    CHECK(au_clip_set_color(edited, clip, 0));
    CHECK(au_master_set_gain_db(-3));
    CHECK(au_master_set_gain_db(-6));
    CHECK(au_history_undo());
    CHECK(au_master_get_gain_db() == 0);
    CHECK(au_history_redo());
    CHECK(au_master_get_gain_db() == -6);
    CHECK(au_project_set_tempo(150));
    CHECK(au_history_undo());
    CHECK(snapshot()["tempo"].GetDouble() == 120);
    CHECK(au_project_set_time_signature(3, 8));
    CHECK(au_history_undo());
    CHECK(snapshot()["timeSigUpper"].GetInt() == 4);
    CHECK(au_project_set_rate(48000));
    CHECK(au_history_undo());
    CHECK(snapshot()["sampleRate"].GetDouble() == 44100);
    CHECK(au_rtfx_add(-1, "builtin:Reverb") == 0);
    CHECK(au_history_undo());
    CHECK(snapshot()["masterRack"]["slots"].Empty());
    CHECK(au_history_redo());
    CHECK(au_project_save());
    CHECK(au_project_new(48000));
    CHECK(au_master_get_gain_db() == 0);
    CHECK(au_project_open(copy.c_str()));
    auto restored = snapshot();
    CHECK(restored["masterRack"]["slots"].Size() == 1);
    CHECK(restored["masterGainDb"].GetDouble() == -6);
    CHECK(restored["tracks"][0]["colorIndex"].GetInt() == 5);
    CHECK(restored["tracks"][0]["clips"][0]["colorIndex"].GetInt() == 0);
    CHECK(!restored["dirty"].GetBool());
    const auto voice = restored["tracks"][0]["id"].GetInt64();
    CHECK(!au_export_audio(copy.c_str(), "WAV", 48000, 1, false, 0, 0, nullptr));
    CHECK(!au_import_raw(copy.c_str(), 1, 48000, 17, false, false, 0));
    CHECK(!au_import_raw(copy.c_str(), 1, 48000, 16, true, false, 0));
    CHECK(!au_import_raw(copy.c_str(), 1, 48000, 16, false, false, -1));
    const auto wav = dir / "Voice.wav";
    std::ofstream(wav) << "keep";
    CHECK(!au_export_audio(wav.c_str(), "Opus", 44100, 1, false, 0, 0, nullptr));
    CHECK(std::string(au_engine_last_error()).find("48000") != std::string::npos);
    CHECK(!au_export_audio(wav.c_str(), "WAV", 48000, 1, true, 0.7, 0.2, nullptr));
    CHECK(!au_export_audio(wav.c_str(), "Unknown", 48000, 1, false, 0, 0, nullptr));
    CHECK(au_track_set_selected(voice, false));
    CHECK(!au_export_audio_ex(wav.c_str(), "WAV", 48000, 1, false, true, 0, 0, nullptr));
    CHECK(au_export_multiple_by_tracks(dir.c_str(), "WAV", 48000, nullptr));
    CHECK(!snapshot()["tracks"][0]["selected"].GetBool());
    CHECK(fs::file_size(wav) == 4);
    const auto stem = dir / "Voice_2.wav";
    CHECK(fs::file_size(stem) > 1000);
    CHECK(!au_import_file(stem.c_str(), voice, 0.5));
    CHECK(!snapshot()["dirty"].GetBool());
    CHECK(checkAudio(0.2));
    CHECK(au_import_file(stem.c_str(), voice, 1.0));
    auto imported = snapshot();
    CHECK(imported["tracks"].Size() == 1);
    CHECK(imported["tracks"][0]["clips"].Size() == 2);
    CHECK(std::abs(imported["duration"].GetDouble() - 2) < 0.001);
    CHECK(au_history_undo());
    CHECK(!snapshot()["dirty"].GetBool());
    CHECK(au_project_open(original.c_str()));
    CHECK(au_project_open(copy.c_str()));
    CHECK(checkAudio(0.2));
    CHECK(au_project_new(48000));
    const auto left = au_track_add_wave("A", 1, 48000);
    const auto right = au_track_add_wave("B", 1, 48000);
    CHECK(au_effect_apply_targeted("builtin:Tone", left, 0, 1, -1, -1, R"({"Amplitude":0.2,"Frequency":720})"));
    CHECK(au_effect_apply_targeted("builtin:Tone", right, 0, 1, -1, -1, R"({"Amplitude":0.2,"Frequency":1440})"));
    CHECK(au_track_set_selected(left, false) && au_track_set_selected(right, false));
    CHECK(!au_loudness_normalize_target(0, 0, -14, -1, true));
    CHECK(au_track_set_selected(left, true) && au_track_set_selected(right, true));
    const auto analyze = [] { return parse(au_analyze_loudness_json(0, 0, true)); };
    const double originalLevel = analyze()["integratedLufs"].GetDouble();
    const auto initial = snapshot()["historyIndex"].GetInt();
    const auto oldRatio = parse(au_effect_get_params_json("builtin:Amplify"))["params"][0]["value"].GetDouble();
    CHECK(au_loudness_normalize_target(0, 0, -14, -1, true));
    CHECK(std::abs(analyze()["integratedLufs"].GetDouble() + 14.0) < 0.05);
    CHECK(snapshot()["historyIndex"].GetInt() == initial + 1);
    CHECK(au_history_undo());
    CHECK(std::abs(analyze()["integratedLufs"].GetDouble() - originalLevel) < 0.01);
    CHECK(au_loudness_normalize_target(0, 0, -8, -10, true));
    CHECK(analyze()["truePeakMaxDbtp"].GetDouble() <= -10);
    CHECK(snapshot()["historyIndex"].GetInt() == initial + 1);
    CHECK(au_history_undo());
    CHECK(std::abs(analyze()["integratedLufs"].GetDouble() - originalLevel) < 0.01);
    CHECK(!au_loudness_normalize_target(0, 0, -8, -150, true));
    CHECK(snapshot()["historyIndex"].GetInt() == initial);
    CHECK(std::abs(analyze()["integratedLufs"].GetDouble() - originalLevel) < 0.01);
    CHECK(au_history_redo());
    CHECK(analyze()["trackCount"].GetInt() == 2);
    CHECK(parse(au_effect_get_params_json("builtin:Amplify"))["params"][0]["value"].GetDouble() == oldRatio);

    // A range shorter than the limiter lookahead must still export exactly its own frames.
    CHECK(au_rtfx_add(-1, "builtin:Limiter") >= 0);
    const auto shortWav = dir / "Short.wav";
    CHECK(au_export_audio(shortWav.c_str(), "WAV", 48000, 2, true, 0, 31.0/48000, nullptr));
    CHECK(au_project_new(48000));
    CHECK(au_import_file(shortWav.c_str(), -1, 0));
    CHECK(std::abs(snapshot()["duration"].GetDouble() * 48000 - 31) < 0.01);
    // Use the desktop recorder's RF64 layout with a small PCM payload.
    // A decoder can succeed at EOF even though the last frames are missing.
    QByteArray rf;
    QDataStream out(&rf, QIODevice::WriteOnly);
    out.setByteOrder(QDataStream::LittleEndian);
    out.writeRawData("RF64", 4);
    out << quint32(0xffffffff);
    out.writeRawData("WAVEds64", 8);
    out << quint32(28) << quint64(72 + 9600) << quint64(9600) << quint64(4800) << quint32(0);
    out.writeRawData("fmt ", 4);
    out << quint32(16) << quint16(1) << quint16(1) << quint32(48000) << quint32(96000)
        << quint16(2) << quint16(16);
    out.writeRawData("data", 4);
    out << quint32(0xffffffff);
    for (int i = 0; i < 4800; ++i) out << qint16(i);
    const auto rfPath = dir / "Recovered take.wav";
    std::ofstream(rfPath, std::ios::binary).write(rf.constData(), rf.size());
    CHECK(au_project_new(48000) && au_import_file(rfPath.c_str(), -1, 0));
    CHECK(std::abs(snapshot()["duration"].GetDouble() - .1) < 1e-6);
    fs::resize_file(rfPath, rf.size() - 2048);
    CHECK(!au_import_file(rfPath.c_str(), -1, 0));
    CHECK(snapshot()["tracks"].Size() == 1);
    CHECK(au_project_new(48000));
    const auto opusSource = au_track_add_wave("Opus source", 1, 48000);
    CHECK(au_effect_apply_targeted("builtin:Tone", opusSource, 0, 0.4, -1, -1, "{}"));
    const auto opus = dir / "Delay.opus";
    CHECK(au_export_audio(opus.c_str(), "Opus", 8000, 1, false, 0, 0, nullptr));
    CHECK(au_project_new(48000) && au_import_file(opus.c_str(), -1, 0));
    CHECK(std::abs(snapshot()["duration"].GetDouble() - 0.4) < 1e-6);
    CHECK(fs::create_directory(dir / "export-duration"));
    CHECK(checkExportEnds(dir / "export-duration") == 0);
    CHECK(checkRangeTargets(dir) == 0);
    CHECK(checkTrackEdits(dir) == 0);
    CHECK(checkTempoAutomation(dir) == 0);
    CHECK(checkRenderedClip(dir) == 0);
    CHECK(checkMixdown(dir) == 0);
    CHECK(checkClipEdges(dir) == 0);
    CHECK(checkEffectSplits() == 0);
    CHECK(checkStretchedRipple(dir) == 0);
    CHECK(checkMixedRatePaste(dir) == 0);
    CHECK(checkStretchedPause(dir) == 0);
    CHECK(checkStretchedReads() == 0);
    CHECK(checkLinkedEdits(dir) == 0);
    CHECK(checkSamples(dir) == 0);
    CHECK(checkClipping(dir) == 0);
    CHECK(checkEffectSettings() == 0);
    CHECK(checkBatchSettings(dir) == 0);
    CHECK(checkSpectra() == 0);
    CHECK(checkRackHistory(dir) == 0);
    CHECK(checkMetadata(dir) == 0);
    CHECK(checkShortExports(dir) == 0);
    CHECK(checkFlacPolarity(dir) == 0);
    CHECK(checkFitToTime(dir) == 0);
    CHECK(checkMixGraph(dir) == 0);
    CHECK(checkFreeze(dir) == 0);
    CHECK(checkClipFX(dir) == 0);
    CHECK(checkRenderedClips(dir) == 0);
    CHECK(checkLoopClip(dir) == 0);
    CHECK(checkLinkedEditing(dir) == 0);
    CHECK(checkClipSettings(dir) == 0);
    CHECK(checkMarkers(dir) == 0);
    CHECK(checkStemsImport(dir) == 0);
    CHECK(checkExternalReplacement(dir) == 0);
    CHECK(checkRecovery(dir) == 0);
    CHECK(checkPreferences(dir) == 0);
    std::cout << "[PASS] Project persistence, export, edits, history and loudness" << std::endl;
    return 0;
}
