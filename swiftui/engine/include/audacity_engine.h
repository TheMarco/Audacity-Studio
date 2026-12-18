#ifndef AUDACITY_STUDIO_ENGINE_H
#define AUDACITY_STUDIO_ENGINE_H

#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// ============================================================================
// Lifecycle & Memory
// ============================================================================

int au_engine_abi_version(void);

/// Initialize the full Audacity AU3 engine (SQLite, Preferences, AudioIO,
/// Import/Export plugins, Built-in Effects, AudioUnit, VST3, Nyquist).
/// `resources_dir` points to the directory containing `nyquist/` and `nyquist-plug-ins/`.
bool au_engine_init(const char* resources_dir);
void au_engine_shutdown(void);

/// Pump QtCore/AU3 deferred main-thread events (call periodically on main thread).
void au_engine_pump_events(void);

/// Returns last error message (thread-local / static buffer, do not free).
const char* au_engine_last_error(void);

/// Free any JSON / string returned by `au_*` functions returning `char*`.
void au_engine_free_string(char* str);

// ============================================================================
// Audio Hardware & Devices
// ============================================================================

char* au_devices_list_json(void);
char* au_devices_get_config_json(void);
bool  au_devices_set_config_json(const char* json);
bool  au_devices_rescan(void);

// ============================================================================
// Project & File I/O (.aup3 / .aup4 + All Import/Export Formats)
// ============================================================================

bool  au_project_new(double sample_rate);
bool  au_project_open(const char* path);
bool  au_project_save(void);
bool  au_project_save_as(const char* path);
char* au_project_info_json(void);
bool  au_project_set_rate(double sample_rate);
bool  au_project_set_tempo(double bpm);
bool  au_project_set_time_signature(int upper, int lower);

/// Returns complete JSON snapshot of the project:
/// project metadata, tracks, clips, envelopes, labels, realtime racks, history, selection.
char* au_state_snapshot_json(void);

/// Import audio file (WAV, AIFF, FLAC, MP3, OGG, Opus, WavPack, FFmpeg M4A/MP4/etc.)
bool  au_import_file(const char* path, int64_t target_track_id, double insert_time);
bool  au_import_raw(const char* path, int channels, double sample_rate, int encoding_bits, bool is_float, bool big_endian, int64_t byte_offset);
bool  au_import_labels(const char* path);

/// Export formats catalog & export operations
char* au_export_formats_json(void);
bool  au_export_audio(const char* path, const char* format_id, double sample_rate, int channels,
                      bool selection_only, double t0, double t1, const char* options_json);
bool  au_export_multiple_by_tracks(const char* dir_path, const char* format_id, double sample_rate, const char* options_json);
bool  au_export_multiple_by_labels(const char* dir_path, const char* format_id, double sample_rate, const char* options_json);
bool  au_export_labels(int64_t label_track_id, const char* path);

/// Metadata / ID3 Tags
char* au_tags_get_json(void);
bool  au_tags_set_json(const char* json);

// ============================================================================
// Tracks & Multitrack Mixer
// ============================================================================

int64_t au_track_add_wave(const char* name, int channels, double sample_rate);
int64_t au_track_add_label(const char* name);
bool    au_track_delete(int64_t track_id);
int64_t au_track_duplicate(int64_t track_id);
bool    au_track_move(int64_t track_id, int new_index);
bool    au_track_rename(int64_t track_id, const char* name);
bool    au_track_set_color(int64_t track_id, int color_index);
bool    au_track_set_gain_db(int64_t track_id, float gain_db);
bool    au_track_set_pan(int64_t track_id, float pan);
bool    au_track_set_mute(int64_t track_id, bool muted);
bool    au_track_set_solo(int64_t track_id, bool soloed);
bool    au_track_set_selected(int64_t track_id, bool selected);
bool    au_track_mix_to_mono(int64_t track_id);
bool    au_track_split_stereo(int64_t track_id);
bool    au_track_swap_channels(int64_t track_id);
bool    au_track_make_stereo(int64_t left_track_id, int64_t right_track_id);
bool    au_track_resample(int64_t track_id, double new_rate);
int64_t au_track_mix_and_render(bool replace_originals, bool selected_only);

/// Master Bus controls
bool    au_master_set_gain_db(float gain_db);
float   au_master_get_gain_db(void);

// ============================================================================
// Clips (Audition Multitrack Tools: Move, Trim, Slip, Razor, Fades, Crossfade, Stretch)
// ============================================================================

bool    au_clip_move(int64_t track_id, int64_t clip_id, double new_play_start, int64_t dest_track_id);
bool    au_clip_trim_left(int64_t track_id, int64_t clip_id, double new_play_start);
bool    au_clip_trim_right(int64_t track_id, int64_t clip_id, double new_play_end);
bool    au_clip_slip(int64_t track_id, int64_t clip_id, double delta_seconds);
bool    au_clip_split_at(int64_t track_id, double time_sec);
bool    au_clip_split_all_tracks_at(double time_sec);
bool    au_clip_join(int64_t track_id, double t0, double t1);
bool    au_clip_delete(int64_t track_id, int64_t clip_id, bool ripple);
int64_t au_clip_duplicate(int64_t track_id, int64_t clip_id, double dest_time);
bool    au_clip_rename(int64_t track_id, int64_t clip_id, const char* name);
bool    au_clip_set_color(int64_t track_id, int64_t clip_id, int color_index);
bool    au_clip_set_stretch_ratio(int64_t track_id, int64_t clip_id, double ratio);
bool    au_clip_set_pitch_cents(int64_t track_id, int64_t clip_id, int cents);
bool    au_clip_set_gain_db(int64_t track_id, int64_t clip_id, float gain_db);

/// Apply smooth fade-in / fade-out envelope ramp on clip (curve: 0=linear, 1=cosine/S, 2=log)
bool    au_clip_apply_fade_in(int64_t track_id, int64_t clip_id, double duration_sec, int curve_type);
bool    au_clip_apply_fade_out(int64_t track_id, int64_t clip_id, double duration_sec, int curve_type);

/// Crossfade two adjacent/overlapping clips or a selected time range across a clip boundary
bool    au_clip_crossfade(int64_t track_id, double t0, double t1, bool equal_power);

// ============================================================================
// Range Editing, Selection & Clipboard
// ============================================================================

bool   au_selection_set(double t0, double t1, double f0, double f1);
bool   au_edit_cut(double t0, double t1, bool split_cut);
bool   au_edit_copy(double t0, double t1);
bool   au_edit_paste(double t0);
bool   au_edit_delete(double t0, double t1, bool ripple);
bool   au_edit_silence(double t0, double t1);
bool   au_edit_trim_to_selection(double t0, double t1);
bool   au_edit_insert_silence(double t0, double duration);
double au_edit_find_zero_crossing(int64_t track_id, double time_sec);

// ============================================================================
// Automation Envelopes (Real AU3 Clip Volume Envelopes)
// ============================================================================

bool au_envelope_set_point(int64_t track_id, int64_t clip_id, double time_sec, double linear_gain);
bool au_envelope_remove_point(int64_t track_id, int64_t clip_id, int point_index);
bool au_envelope_clear(int64_t track_id, int64_t clip_id);
/// Sample envelope curve across [t0, t1] into `out_values` (length `num_samples`).
bool au_envelope_sample_curve(int64_t track_id, int64_t clip_id, double t0, double t1, float* out_values, int num_samples);

// ============================================================================
// Labels / Markers (AU3 LabelTrack)
// ============================================================================

int64_t au_label_add(int64_t label_track_id, double t0, double t1, const char* title);
bool    au_label_update(int64_t label_track_id, int64_t label_id, double t0, double t1, const char* title);
bool    au_label_delete(int64_t label_track_id, int64_t label_id);

// ============================================================================
// Undo / Redo History (AU3 UndoManager)
// ============================================================================

bool  au_history_undo(void);
bool  au_history_redo(void);
bool  au_history_jump_to(int state_index);
char* au_history_list_json(void);

// ============================================================================
// Transport, Playback, Recording & Live Metering
// ============================================================================

bool  au_transport_play(double start_time, double end_time, bool loop);
bool  au_transport_pause(bool paused);
bool  au_transport_stop(void);
bool  au_transport_seek(double time_sec);
bool  au_transport_set_speed(double speed);
bool  au_transport_record(double start_time, bool overdub, bool new_track, int channels);
bool  au_transport_start_monitoring(void);
bool  au_transport_stop_monitoring(void);
char* au_transport_state_json(void);

/// Poll live master & per-track peak/RMS dB levels as JSON.
char* au_meter_poll_json(void);

/// Copy latest interleaved stereo master output samples for live FFT / Phase Scope.
/// Returns number of stereo frames copied (up to `max_frames`).
int   au_meter_read_scope_samples(float* out_left, float* out_right, int max_frames);

// ============================================================================
// High-Speed Waveform & Metal Spectrogram Data Pipelines
// ============================================================================

/// Compute min/max/rms triplets for Metal waveform rendering.
/// `out_triplets` must hold `num_columns * 3` floats: [min0, max0, rms0, min1, max1, rms1, ...].
bool au_waveform_get_peaks(int64_t track_id, int64_t clip_id, int channel,
                           double t0, double t1, int num_columns, float* out_triplets);

/// Compute STFT spectrogram dB matrix (normalized 0..1) for Metal Spectral Frequency Display.
/// `out_pixels` must hold `width * height` floats (row-major: y=0 is min_freq, y=height-1 is max_freq).
/// `scale_mode`: 0=linear, 1=logarithmic, 2=mel.
bool au_spectrogram_compute(int64_t track_id, int64_t clip_id, int channel,
                            double t0, double t1, int width, int height,
                            int fft_size, int window_type, int scale_mode,
                            float min_freq_hz, float max_freq_hz,
                            float min_db, float max_db, float* out_pixels);

/// Compute Plot Spectrum FFT analysis over selection -> JSON { freqs: [...], db: [...] }.
char* au_analyze_spectrum_json(double t0, double t1, int fft_size, int window_type);

/// Compute Contrast WCAG RMS analysis -> JSON { fg_rms_db, bg_rms_db, diff_db, wcag_pass }.
char* au_analyze_contrast_json(double fg_t0, double fg_t1, double bg_t0, double bg_t1);

/// Find Clipping across selected tracks and add markers to a LabelTrack -> returns count found.
int   au_analyze_find_clipping(double t0, double t1, int start_threshold, int stop_threshold);

// ============================================================================
// Full Effects, Generators, Analyzers, Nyquist, AudioUnit & VST3 + Realtime Rack
// ============================================================================

/// List every registered effect/generator/analyzer (Built-in, AudioUnit, VST3, Nyquist).
char* au_effects_list_json(void);
bool  au_effects_rescan_plugins(void);

/// Parameter schema, current values, and presets for any effect by plugin ID.
char* au_effect_get_params_json(const char* plugin_id);
bool  au_effect_set_params_json(const char* plugin_id, const char* params_json);
bool  au_effect_load_preset(const char* plugin_id, const char* preset_name);
bool  au_effect_save_preset(const char* plugin_id, const char* preset_name);

/// Execute effect / generator / analyzer destructively on selected tracks & [t0, t1] (+ optional [f0, f1]).
bool  au_effect_apply(const char* plugin_id, double t0, double t1, double f0, double f1, const char* params_json);

/// Noise Reduction two-step Audition-style workflow (Capture Noise Print + Apply)
bool  au_noise_reduction_capture_profile(double t0, double t1);
bool  au_noise_reduction_has_profile(void);

/// Nyquist Prompt: run arbitrary Nyquist Lisp code on selection, returns JSON { ok, output, error }.
char* au_nyquist_run_prompt(const char* code, double t0, double t1, double f0, double f1);

/// Real-Time Effects Rack (track_id == -1 targets Master Bus!)
int64_t au_rtfx_add(int64_t track_id, const char* plugin_id);
bool    au_rtfx_remove(int64_t track_id, int slot_index);
bool    au_rtfx_move(int64_t track_id, int from_index, int to_index);
bool    au_rtfx_set_slot_active(int64_t track_id, int slot_index, bool active);
bool    au_rtfx_set_rack_active(int64_t track_id, bool active);
char*   au_rtfx_get_params_json(int64_t track_id, int slot_index);
bool    au_rtfx_set_params_json(int64_t track_id, int slot_index, const char* params_json);

/// Native macOS Cocoa Plugin View Hosting (AudioUnit AUViewController / VST3 IPlugView).
/// Returns an opaque retained NSView* (bridged to Swift via Unmanaged<NSView>) or NULL if generic-only.
void*   au_plugin_ui_create_realtime_view(int64_t track_id, int slot_index, int* out_width, int* out_height);
void*   au_plugin_ui_create_offline_view(const char* plugin_id, int* out_width, int* out_height);
void    au_plugin_ui_destroy_view(void* view_handle);

// ============================================================================
// Macros / Batch Processing & Preferences
// ============================================================================

/// Run a JSON array of macro steps: [{ "command": "...", "params": {...} }, ...]
char* au_macro_run_json(const char* macro_json, const char* batch_files_json);

/// Read/write Audacity preferences
char* au_prefs_get_json(void);
bool  au_prefs_set_json(const char* json);

#ifdef __cplusplus
}
#endif

#endif // AUDACITY_STUDIO_ENGINE_H
