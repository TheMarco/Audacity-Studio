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

/// Last error on this thread, valid until its next error. Do not free.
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
// Interactive documents retain their own AU3 project, undo manager and file lock.
int64_t au_document_current(void);
int64_t au_document_new(double sample_rate);
bool au_document_activate(int64_t document, bool discard_current);
// Keep all audio for versions, or just the specified reusable track (-1 for none).
bool au_document_snapshot(const char* new_path, bool all_audio, int64_t reusable_track);
bool au_document_open_copy(const char* path);
/// 0 for no autosave, 1 for autosave only, 2 for both versions, -1 on read failure.
int   au_project_recovery_options(const char* path);
/// With an autosave, edit a private, unsaved copy. Open defaults to the autosave.
bool  au_project_open_version(const char* path, bool use_autosave);
bool  au_project_open(const char* path);
bool  au_project_save(void);
bool  au_project_save_as(const char* path);
char* au_project_info_json(void);
// Local media reference and timecode for the silent picture monitor.
bool  au_project_set_picture(const char* json);
bool  au_project_set_rate(double sample_rate);
bool  au_project_set_tempo(double bpm);
bool  au_project_set_time_signature(int upper, int lower);

/// Returns complete JSON snapshot of the project:
/// project metadata, tracks, clips, envelopes, labels, realtime racks, history, selection.
char* au_state_snapshot_json(void);

/// Import audio file (WAV, AIFF, FLAC, MP3, OGG, Opus, WavPack, FFmpeg M4A/MP4/etc.)
bool  au_import_file(const char* path, int64_t target_track_id, double insert_time);
/// Restore ordered cuts and clip metadata on a freshly rendered 48 kHz lane.
bool  au_restore_rendered_layout(int64_t track, const char* clips_json);
/// Interchange worker only. Render the selected strip without its editable
/// clip mutes, clip processors and (optionally) speech ducking. Restores them
/// immediately, including on failed exports.
bool au_export_editable_track(int64_t track, const char* path, double end, const char* options, bool separate_duck);
/// Import 1-24 mono/stereo files as stems: decode all first, then attach one
/// wave track per file named `names[i]` with all clips aligned to insert_time.
// Decode all sources before insertion. Stack creates a lane per file,
// sequence appends to one lane. Source bounds apply to single-file trims.
bool au_import_audio_set(const char* const* paths, const char* const* names, int count,
                         int64_t target, double at, bool sequence, double source_in, double source_out);
bool  au_import_stems(const char* const* paths, const char* const* names, int count, double insert_time);
/// Read just the visible clip, including pitch, stretch and envelope, before
/// track / master processing. Pass two null buffers to query the frame count.
int au_clip_stem_audio(int64_t track_id, int64_t clip_id, float* left, float* right, int frames);
/// Read a bounded window at a frame offset relative to the visible clip.
int au_clip_stem_range(int64_t track_id, int64_t clip_id, int offset, float* left, float* right, int frames);
/// Render the source before clip automation and mixer gain. Offsets are
/// relative to the visible (trimmed) start, in track-rate samples.
int au_clip_edit_range(int64_t track_id, int64_t clip_id, int offset, float* left, float* right, int frames);
typedef struct AUClipEdit {
    int64_t track_id, clip_id, version;
    int offset, frames;
    const float* left;
    const float* right;
} AUClipEdit;
/// Validate all regions first, then replace them together under one Undo.
bool au_apply_clip_edits(const AUClipEdit* edits, int count, const char* title);
/// Two planar float buffers per part, left then right. Insert at the original
/// clip position and mute either the source track or the new parts in one edit.
bool au_clip_add_stems(int64_t track_id, int64_t clip_id, const char* const* names,
                       const float* const* planes, int count, int frames, bool mute_source);
/// Keep the source's Solo routing when a previous clip in the same queue
/// has already muted the source and transferred Solo to its own stems.
bool au_clip_add_queued_stems(int64_t track_id, int64_t clip_id, const char* const* names,
                             const float* const* planes, int count, int frames, bool mute_source,
                             bool previously_soloed);
/// Add 2–12 mono or stereo workflow outputs at a visible clip offset in samples.
/// Two pointers per output, as above. A partial range never mutes the source.
bool au_clip_add_stems_in_range(int64_t track_id, int64_t clip_id, int64_t version, int offset,
                                const char* const* names, const int* channels,
                                const float* const* planes, int count, int frames, bool mute_source);
bool  au_import_raw(const char* path, int channels, double sample_rate, int encoding_bits, bool is_float, bool big_endian, int64_t byte_offset);
bool  au_import_labels(const char* path);

/// Export formats catalog & export operations
char* au_export_formats_json(void);
/// options_json accepts {"bitDepth":16} or 24 for WAV, AIFF and FLAC.
/// For WAV and AIFF, 32 means floating point. Null uses the format default.
bool  au_export_audio(const char* path, const char* format_id, double sample_rate, int channels,
                      bool selection_only, double t0, double t1, const char* options_json);
bool  au_export_audio_ex(const char* path, const char* format_id, double sample_rate, int channels,
                         bool use_time_range, bool selected_tracks_only, double t0, double t1, const char* options_json);
// Export one track, regardless of track mute/solo. Clip mutes, track and master FX are printed.
// A false use_time_range trims the leading gap and excludes other tracks.
bool  au_export_track(int64_t track_id, const char* path, const char* format_id, double sample_rate,
                      int channels, bool use_time_range, double t0, double t1, const char* options_json);
bool  au_export_multiple_by_tracks(const char* dir_path, const char* format_id, double sample_rate, const char* options_json);
bool  au_export_multiple_by_labels(const char* dir_path, const char* format_id, double sample_rate, const char* options_json);
bool  au_export_multiple_by_labels_ex(const char* dir_path, const char* format_id, double sample_rate, int channels, const char* options_json);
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
typedef struct AUGainPoint { double time, value; } AUGainPoint;
// A non-empty preview range auditions a copy. Empty points clear only ducking.
// Render in small, cancellable steps on the host thread. The last step
// publishes the cache. Release the job on every path, including Cancel.
typedef struct AUFreezeJob AUFreezeJob;
AUFreezeJob* au_freeze_begin(int64_t track, double tail);
double au_freeze_step(AUFreezeJob* job); // negative on failure, 1 when done
void au_freeze_dispose(AUFreezeJob* job);
// A negative tail removes the cache. Otherwise reserve up to 120 s.
bool au_track_freeze(int64_t track, double tail);
bool au_track_set_tail(int64_t track, double seconds);
// Single undoable routing/automation pass. Preview snapshots a temporary
// graph into the playback stream and leaves the project untouched.
bool au_mix_configure(const char* plan, bool preview, double from, double until);
bool au_bus_control(int bus, double db, bool mute, bool solo);
double au_bus_meter(int bus);
bool au_mix_touch(int64_t track, int parameter, double value, bool active);
// Lossless source for editable music ducking during AUP3 interchange.
char* au_track_duck_points_json(int64_t track);
bool au_track_duck(int64_t track, const AUGainPoint* points, int count, const char* settings, double from, double until);
bool    au_track_set_gain_db(int64_t track_id, float gain_db);
bool    au_track_set_pan(int64_t track_id, float pan);
bool    au_track_set_mute(int64_t track_id, bool muted);
bool    au_track_set_solo(int64_t track_id, bool soloed);
// Replace the complete solo set atomically. Pass NULL, 0 to clear it.
bool    au_track_set_solos(const int64_t* track_ids, int count);
bool    au_track_set_selected(int64_t track_id, bool selected);
bool    au_track_mix_to_mono(int64_t track_id);
bool    au_track_split_stereo(int64_t track_id);
bool    au_track_swap_channels(int64_t track_id);
bool    au_track_make_stereo(int64_t left_track_id, int64_t right_track_id);
// On success returns the stereo track id. Keeping originals also mutes them.
int64_t au_track_pair_stereo(int64_t left_track_id, int64_t right_track_id, bool keep_originals);
bool    au_track_resample(int64_t track_id, double new_rate);
/// Renders audible nonempty tracks, optionally restricted to the selection.
/// Replacement removes only the tracks included in the mix.
int64_t au_track_mix_and_render(bool replace_originals, bool selected_only);

/// Master Bus controls
bool    au_master_set_gain_db(float gain_db);
float   au_master_get_gain_db(void);

// ============================================================================
// Clips (Audition Multitrack Tools: Move, Trim, Slip, Razor, Fades, Crossfade, Stretch)
// ============================================================================

typedef struct AUAlignment { double offset, confidence; bool inverted; double anchor; } AUAlignment;
// Match at most 18 seconds at a time. Offset is moving start minus reference start.
bool au_match_audio(const float* ref, int ref_count, int ref_rate, const float* moving,
                    int count, int rate, AUAlignment* out);
bool au_preview_clip_position(int64_t track, int64_t clip, double position, double from, double until,
                              int64_t reference_track, int64_t reference_clip);
bool    au_clip_move(int64_t track_id, int64_t clip_id, double new_play_start, int64_t dest_track_id);
// Duration includes the original. Convert keeps every repeat as an independent clip.
bool    au_clip_loop(int64_t track_id, int64_t clip_id, double duration, bool convert);
bool    au_clip_trim_left(int64_t track_id, int64_t clip_id, double new_play_start);
bool    au_clip_trim_right(int64_t track_id, int64_t clip_id, double new_play_end);
bool    au_clip_slip(int64_t track_id, int64_t clip_id, double delta_seconds);
bool    au_clip_split_at(int64_t track_id, double time_sec);
bool    au_clip_split_all_tracks_at(double time_sec);
bool    au_clip_join(int64_t track_id, double t0, double t1);
bool    au_clip_delete(int64_t track_id, int64_t clip_id, bool ripple);
int64_t au_clip_duplicate(int64_t track_id, int64_t clip_id, double dest_time);
bool    au_clip_rename(int64_t track_id, int64_t clip_id, const char* name);
// -1 removes the clip override and follows the track color.
typedef struct AUClipRef { int64_t track_id, clip_id; } AUClipRef;
typedef struct AUTimeRange { double start, end; } AUTimeRange;
// Group, Ungroup, Move, Duplicate, Trim Left, Trim Right or Split.
// Amount is a signed offset in seconds, or absolute project time for Split.
bool au_fit_bed(const AUClipRef* clips, int count, double duration, double seam, bool preview);
bool au_arrange_clips(const AUClipRef* clips, int count, const char* operation, double amount);
// Ordered, non-overlapping intervals. Mode 0 ripples, 1 splits, 2 closes
// empty space only, 3 removes audio without shifting downstream clips.
bool au_arrange_ranges(const int64_t* tracks, int count, const AUTimeRange* ranges, int range_count,
                       int mode, bool move_markers);
// Clip processing is applied after the clip envelope, before the track rack.
bool    au_clip_rack(int64_t track_id, int64_t clip_id, const char* settings, bool preview);
bool    au_clip_set_flags(int64_t track_id, int64_t clip_id, bool muted, bool time_locked);
bool    au_clip_set_color(int64_t track_id, int64_t clip_id, int color_index);
bool    au_clip_set_stretch_ratio(int64_t track_id, int64_t clip_id, double ratio);
bool    au_clip_set_pitch_cents(int64_t track_id, int64_t clip_id, int cents);
bool    au_clip_set_gain_db(int64_t track_id, int64_t clip_id, float gain_db);

/// Apply smooth fade-in / fade-out envelope ramp on clip (curve: 0=linear, 1=cosine/S, 2=log)
bool    au_clip_apply_fade_in(int64_t track_id, int64_t clip_id, double duration_sec, int curve_type);
bool    au_clip_apply_fade_out(int64_t track_id, int64_t clip_id, double duration_sec, int curve_type);

/// Crossfade two adjacent/overlapping clips or a selected time range across a clip boundary
bool    au_clip_crossfade(int64_t track_id, double t0, double t1, bool equal_power);
/// Supply an output path for a non-mutating audition or null to commit.
bool au_transition(int64_t track, int64_t left, int64_t right, int64_t replacing,
                   double t0, double t1, int fade_out, int fade_in, const char* preview);

// ============================================================================
// Range Editing, Selection & Clipboard
// ============================================================================

bool   au_selection_set(double t0, double t1, double f0, double f1);
/// Range edits require selected audio tracks. With none selected, paste
/// creates new tracks and leaves all existing audio untouched.
bool   au_edit_cut(double t0, double t1, bool split_cut);
bool   au_edit_copy(double t0, double t1);
bool   au_edit_paste(double t0);
typedef struct AUClipboardInfo { int tracks, channels; double rate, duration; } AUClipboardInfo;
bool au_clipboard_info(AUClipboardInfo* out);
/// Paste into one focused track. 0 inserts, 1 overwrites and 2 mixes in place.
bool au_paste_special(int64_t track_id, double at, int mode, double source_gain, double bed_gain, bool convert);
/// Apply one linear gain to ordered, disjoint ranges. -1 selects both channels.
bool au_transport_preview_ranges(int64_t track_id, const AUTimeRange* ranges, int count);
bool au_ranges_gain(int64_t track_id, const AUTimeRange* ranges, int count, int channel, double gain);
bool   au_edit_paste_replacing(double t0, double t1);
bool   au_edit_delete(double t0, double t1, bool ripple);
bool   au_edit_silence(double t0, double t1);
bool   au_edit_trim_to_selection(double t0, double t1);
bool   au_edit_insert_silence(double t0, double duration);
double au_edit_find_zero_crossing(int64_t track_id, double time_sec);

// ============================================================================
// Automation Envelopes (Real AU3 Clip Volume Envelopes)
// ============================================================================

bool au_envelope_set_point(int64_t track_id, int64_t clip_id, double time_sec, double linear_gain);
bool au_envelope_move_point(int64_t track_id, int64_t clip_id, int point_index, double new_time_sec, double new_linear_gain);
bool au_envelope_remove_point(int64_t track_id, int64_t clip_id, int point_index);
bool au_envelope_clear(int64_t track_id, int64_t clip_id);
/// Sample envelope curve across [t0, t1] into `out_values` (length `num_samples`).
bool au_envelope_sample_curve(int64_t track_id, int64_t clip_id, double t0, double t1, float* out_values, int num_samples);

// ============================================================================
// Labels / Markers (AU3 LabelTrack)
// ============================================================================

// mode 0 follows timeline ripple, 1 pins time, 2 follows the audio under the cue, -1 preserves it.
bool au_label_properties(int64_t lane, int64_t id, int kind, int mode, int64_t track, int64_t clip);
typedef struct AUCue { double t0, t1; const char* title; int kind; } AUCue;
bool au_label_add_set(const char* name, const AUCue* cues, int count);
// Attach to the clip containing the cue on track >= 0. A missing anchor
// retains its time as a pin, so rendered handoffs never discard a note.
typedef struct AUCueBinding { int64_t track; bool pinned; } AUCueBinding;
bool au_label_add_set_bound(const char* name, const AUCue* cues, const AUCueBinding* bindings, int count);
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
typedef struct AUHistorySnapshot {
    int32_t current;
    int32_t count;
    bool can_undo;
    bool can_redo;
    bool dirty;
} AUHistorySnapshot;
bool au_history_poll_fast(AUHistorySnapshot* out_snapshot);

// ============================================================================
// Transport, Playback, Recording & Lock-Free Live Metering (Typed C ABI)
// ============================================================================

typedef struct AUTransportSnapshot {
    uint64_t generation;
    double   playhead;
    double   sample_rate;
    double   loop_start;
    double   loop_end;
    double   speed;
    double   shuttle; // signed multiple while shuttling, zero in normal playback
    bool     playing;
    bool     paused;
    bool     recording;
    bool     monitoring;
    bool     loop_enabled;
    bool     recording_pending; // Capture stopped. A write failed and the take is still held for retry.
    bool     recovery_failed;   // The current project recovery data could not be updated.
    bool     recording_interrupted; // Input ended without Stop. Check recording_pending before retrying.
    int      punch_pass, punch_passes; // 0 for lead-in, passes + 1 for tail
    double   count_in_seconds; // device time left before capture starts
} AUTransportSnapshot;

typedef struct AUChannelMeterData {
    float peak_l;
    float peak_r;
    float rms_l;
    float rms_r;
    bool  clipped;
} AUChannelMeterData;

typedef struct AUTrackMeterData {
    int64_t            track_id;
    AUChannelMeterData meter;
} AUTrackMeterData;

#define AU_MAX_TRACK_METERS 64

typedef struct AUMeterSnapshot {
    AUChannelMeterData master;
    AUChannelMeterData input;
    int32_t            track_count;
    AUTrackMeterData   tracks[AU_MAX_TRACK_METERS];
} AUMeterSnapshot;

// Preview controls never enter project state or the offline mixer.
void  au_monitor_output(bool mono, bool dim, int64_t isolated_track_id);
// Audition a ripple deletion on copies of selected tracks with short handles.
bool  au_transport_preview_cut(double t0, double t1, double handle);
bool au_preview_edit(const int64_t* lanes, int count, const AUTimeRange* cuts, int cut_count, double from, double until);
bool  au_transport_shuttle(double signed_speed);
bool  au_transport_play(double start_time, double end_time, bool loop);
// A visible reference movie can extend the monitor, never the audio mix.
// A signed nonzero shuttle speed starts at the current transport position.
bool  au_transport_monitor_picture(double start_time, double end_time, bool loop, double picture_end, double shuttle);
bool  au_transport_pause(bool paused);
bool  au_transport_stop(void);
// Only discards a stopped take whose final write failed. Never stops live capture.
bool  au_transport_discard_pending_recording(void);
bool  au_transport_seek(double time_sec);
bool  au_transport_set_speed(double speed);
bool  au_transport_set_loop(bool enabled, double t0, double t1);
bool  au_transport_record(double start_time, bool overdub, bool new_track, int channels);
// Zero-based hardware channel. A stereo lane consumes two adjacent inputs.
// Use -1 to create a lane. All destinations share one device, clock and undo.
typedef struct AURecordingInput {
    int64_t track_id;
    int first_channel;
    int channels;
} AURecordingInput;
// Applies to the next playback or recording. Live device output only.
bool au_metronome_configure(bool enabled, bool record_only, int count_in_bars, double level_db);
bool au_transport_record_inputs(double start_time, bool overdub, const AURecordingInput* inputs, int count);
// A bounded capture replaces nothing until au_take_comp(..., false).
// Times are project seconds. An input is zero-based. Passes share one clock.
typedef struct AUPunchSpec {
    int64_t track_id, clip_id;
    double from, until, lead, tail;
    int passes, first_channel, channels;
} AUPunchSpec;
bool au_transport_punch(AUPunchSpec spec);
// Folders are indexed per clip. Source 0 is the original, 1...passes
// are alternate recordings. The edit list contains [startFrame, source].
char* au_take_folders_json(int64_t track_id, int64_t clip_id);
bool au_take_peaks(int64_t track_id, int64_t clip_id, int folder, int source, float* peaks, int width);
bool au_take_comp(int64_t track_id, int64_t clip_id, int folder, const char* cuts_json, double join_ms, bool preview);
bool au_take_extract(int64_t track_id, int64_t clip_id, int folder, int source, bool handles);
bool  au_transport_record_targeted(double start_time, bool overdub, bool new_track, int channels, int64_t target_track_id);
bool  au_transport_start_monitoring(void);
bool  au_transport_stop_monitoring(void);
bool  au_transport_poll_fast(AUTransportSnapshot* out_snapshot);
// Project time in seconds of the first dropout in the just-finished take.
// Returns -1 when none was reported or the take still needs a save retry.
double au_transport_first_dropout(void);
char* au_transport_state_json(void);

/// Lock-free live master, input & per-track peak/RMS dB polling (zero allocation!)
bool  au_meter_poll_fast(AUMeterSnapshot* out_snapshot);
char* au_meter_poll_json(void);

/// Copy latest interleaved stereo master output samples for live FFT / Phase Scope.
/// Returns number of stereo frames copied (up to `max_frames`).
int   au_meter_read_scope_samples(float* out_left, float* out_right, int max_frames);

/// Real-time ITU-R BS.1770-4 / EBU R128 Loudness (M/S/I/LRA) & 4x Oversampled True Peak (dBTP).
typedef struct AULoudnessSnapshot {
    float momentary_lufs;
    float short_term_lufs;
    float integrated_lufs;
    float loudness_range;
    float true_peak_l;
    float true_peak_r;
    float true_peak_max;
    float sample_peak_max;
    float momentary_max;
    float short_term_max;
    bool  has_signal;
    bool  incomplete;  ///< Live meter missed playback samples since the last reset.
} AULoudnessSnapshot;

bool  au_loudness_poll_fast(AULoudnessSnapshot* out_snapshot);
void  au_loudness_reset(void);

// ============================================================================
// High-Speed Waveform & Metal Spectrogram Data Pipelines
// ============================================================================

/// Compute min/max/rms triplets for Metal waveform rendering.
/// `out_triplets` must hold `num_columns * 3` floats: [min0, max0, rms0, min1, max1, rms1, ...].
bool au_waveform_get_peaks(int64_t track_id, int64_t clip_id, int channel,
                           double t0, double t1, int num_columns, float* out_triplets);
/// Compute track-wide min/max/rms triplets spanning ALL clips on `track_id` (gaps are zero-filled).
bool au_waveform_get_track_peaks(int64_t track_id, int channel,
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

/// RMS contrast on the first selected audio track, including clip envelopes.
/// Returns {valid, fgRmsDb, bgRmsDb, diffDb, wcagPass}. Invalid ranges cannot pass.
char* au_analyze_contrast_json(double fg_t0, double fg_t1, double bg_t0, double bg_t1);

/// Find Clipping across selected tracks and add markers to a LabelTrack -> returns count found.
int   au_analyze_find_clipping(double t0, double t1, int start_threshold, int stop_threshold);

/// Read-only per-track clipping scan -> owned JSON {"count":Int,"regions":[{"t0":Double,"t1":Double}]}.
/// Equal t0/t1 means the full track. First 256 regions are returned with the full count.
/// Returns NULL (with au_engine_last_error set) on reversed/nonfinite bounds, missing track, or read failure.
/// Never changes project history, markers, selection, or audio.
char* au_track_clipping_json(int64_t track_id, double t0, double t1);

/// Planar mono/stereo followed by an optional mono query. Render edits a scratch buffer in place.
char* au_audio_review(const char* request, float* audio, int samples);
/// Scan a file. An optional destination writes a new 24-bit WAV, reopens it and reports measured levels.
char* au_measure_audio_json(const char* source, const char* destination, double target, double ceiling);
char* au_track_statistics_json(int64_t track_id, double begin, double end);
char* au_clip_statistics_json(int64_t track_id, int64_t clip_id, int first, int frames);
/// Offline ITU-R BS.1770-4 loudness and 4x true peak over [t0, t1] (full mix if t1 <= t0).
char* au_analyze_loudness_json(double t0, double t1, bool selected_tracks_only);

/// Normalize tracks over [t0, t1] (or full duration if t1 <= t0) to target Integrated LUFS
/// with optional True Peak ceiling enforcement (e.g. -14.0 LUFS, -1.0 dBTP).
bool  au_loudness_normalize_target(double t0, double t1, double target_lufs, double max_true_peak_dbtp, bool selected_tracks_only);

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

/// Execute effect / generator / analyzer destructively on selected tracks (or explicit track_id >= 0).
bool  au_effect_apply(const char* plugin_id, double t0, double t1, double f0, double f1, const char* params_json);
/// Process an isolated stereo channel. Reject any change in duration.
bool  au_effect_apply_channel(const char* plugin_id, int64_t track_id, int channel, double t0, double t1, double f0, double f1, const char* params_json);
bool  au_effect_apply_targeted(const char* plugin_id, int64_t track_id, double t0, double t1, double f0, double f1, const char* params_json);
/// Last informational message output by an Analyzer / Nyquist effect (do not free).
const char* au_effect_last_message(void);

/// Noise Reduction two-step Audition-style workflow (Capture Noise Print + Apply)
bool  au_noise_reduction_capture_profile(double t0, double t1);
bool  au_noise_reduction_capture_profile_targeted(int64_t track_id, double t0, double t1);
bool  au_noise_reduction_has_profile(void);

/// Nyquist Prompt: run arbitrary Nyquist Lisp code on selection, returns JSON { ok, output, error }.
char* au_nyquist_run_prompt(const char* code, double t0, double t1, double f0, double f1);

/// Real-Time Effects Rack (track_id == -1 targets Master Bus!)
char* au_rtfx_chain_json(int64_t track_id);
bool au_rtfx_apply_chain(int64_t track_id, const char* json, bool append);
int64_t au_rtfx_add(int64_t track_id, const char* plugin_id);
bool    au_rtfx_remove(int64_t track_id, int slot_index);
bool    au_rtfx_move(int64_t track_id, int from_index, int to_index);
bool    au_rtfx_set_slot_active(int64_t track_id, int slot_index, bool active);
bool    au_rtfx_set_rack_active(int64_t track_id, bool active);
char*   au_rtfx_get_params_json(int64_t track_id, int slot_index);
bool    au_rtfx_set_params_json(int64_t track_id, int slot_index, const char* params_json);
bool    au_rtfx_flush_params(int64_t track_id, int slot_index);
bool    au_rtfx_load_preset(int64_t track_id, int slot_index, const char* preset_name);
bool    au_rtfx_save_preset(int64_t track_id, int slot_index, const char* preset_name);

/// Native macOS Cocoa Plugin View Hosting (AudioUnit AUViewController / VST3 IPlugView).
/// Returns an opaque retained NSView* (bridged to Swift via Unmanaged<NSView>) or NULL if generic-only.
void*   au_plugin_ui_create_realtime_view(int64_t track_id, int slot_index, int* out_width, int* out_height);
bool    au_plugin_ui_commit_realtime_view(void* view_handle, int64_t track_id, int slot_index);
void*   au_plugin_ui_create_offline_view(const char* plugin_id, int* out_width, int* out_height);
bool    au_plugin_ui_commit_offline_view(void* view_handle, const char* plugin_id);
void    au_plugin_ui_destroy_view(void* view_handle);

// ============================================================================
// Macros / Batch Processing & Preferences
// ============================================================================

/// Run a JSON array of macro steps: [{ "command": "...", "params": {...} }, ...]
/// Pass NULL to process the open project or a nonempty JSON array of file paths for an isolated batch.
char* au_macro_run_json(const char* macro_json, const char* batch_files_json);

/// Read/write Audacity preferences
char* au_prefs_get_json(void);
bool  au_prefs_set_json(const char* json);

#ifdef __cplusplus
}
#endif

#endif // AUDACITY_STUDIO_ENGINE_H
