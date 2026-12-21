#include "wavesearch.h"

#include <stddef.h>
#include <stdint.h>
#include <string.h>

extern int ws_legacy_abi_test(void);

_Static_assert(sizeof(WSResult) == 1304, "original result layout");
_Static_assert(sizeof(WSFileMetadata) == 64, "metadata layout");
_Static_assert(offsetof(WSFileMetadata, content_hash) == 40, "metadata identity");
_Static_assert(offsetof(WSResult, content_hash) == 1296, "original hash layout");

_Static_assert(WS_WAVEFORM_ANALYZER_ABI_VERSION == 1u, "analyzer ABI");
_Static_assert(sizeof(WSWaveformAnalyzerConfig) == 88, "config layout");
_Static_assert(offsetof(WSWaveformAnalyzerConfig, sample_rate) == 24, "config sample rate");
_Static_assert(offsetof(WSWaveformAnalyzerConfig, reserved) == 72, "config tail");
_Static_assert(sizeof(WSWaveformPCMBuffer) == 56, "PCM buffer layout");
_Static_assert(offsetof(WSWaveformPCMBuffer, interleaved) == 24, "PCM pointer layout");
_Static_assert(sizeof(WSWaveformResultInfo) == 128, "result info layout");
_Static_assert(offsetof(WSWaveformResultInfo, level_bucket_counts) == 56, "level counts");
_Static_assert(offsetof(WSWaveformResultInfo, integrated_lufs) == 96, "loudness fields");
_Static_assert(sizeof(WSWaveformPeak) == 8, "peak layout");

int main(void) {
    // A host can negotiate before opening any catalog or installing a model.
    if (ws_abi_version() != WS_ABI_VERSION) return 30;
    const uint64_t required_caps = WS_CAP_QUERY_CANCELLATION | WS_CAP_WAVEFORM_V1 |
        WS_CAP_EXTERNAL_SEMANTIC | WS_CAP_CLAP | WS_CAP_EXACT_DUPLICATES |
        WS_CAP_FINGERPRINT_REPACK | WS_CAP_FILE_METADATA;
    if ((ws_capabilities() & required_caps) != required_caps) return 31;
    float spectrum_pcm[1024] = {0};
    const float *spectrum_planes[] = {spectrum_pcm};
    float spectrum_bins[514];
    for (int i = 0; i < 514; ++i) spectrum_bins[i] = 42.0f;
    if (!(ws_capabilities() & WS_CAP_SPECTRUM)) return 60;
    if (ws_spectrum_column_v1(spectrum_planes, 1, 1024, spectrum_bins, 512) != -1 || spectrum_bins[0] != 42.0f) return 61;
    if (ws_spectrum_column_v1(spectrum_planes, 1, 1025, spectrum_bins, 514) != -1 || spectrum_bins[0] != 42.0f) return 62;
    if (ws_spectrum_column_v1(NULL, 1, 1024, spectrum_bins, 514) != -1 || spectrum_bins[0] != 42.0f) return 63;
    if (ws_spectrum_column_v1(spectrum_planes, 1, 1024, spectrum_bins, 514) != 0) return 64;
    for (int i = 0; i < 513; ++i) if (spectrum_bins[i] != -100.0f) return 65;
    if (spectrum_bins[513] != 42.0f) return 66;
    int legacy_status = ws_legacy_abi_test();
    if (legacy_status != 0) return legacy_status;
    if (ws_abi_version() != WS_ABI_VERSION ||
        (ws_capabilities() & required_caps) != required_caps) return 32;

    // Undersized outputs are rejected without writes; a larger caller keeps
    // its unknown tail. Operation status also works without an open catalog.
    struct { WSOperationStatus status; uint64_t tail; } extended;
    memset(&extended, 0xA5, sizeof(extended));
    extended.status.struct_size = sizeof(WSOperationStatus) - 1;
    unsigned char before[sizeof(extended)];
    memcpy(before, &extended, sizeof(extended));
    if (ws_operation_status(&extended.status) != -1 ||
        memcmp(before, &extended, sizeof(extended)) != 0) return 33;
    if (strcmp(ws_last_error_message(), "OperationStatusBufferTooSmall") != 0) return 34;
    extended.status.struct_size = sizeof(extended);
    if (ws_operation_status(&extended.status) != 0 ||
        extended.status.struct_size != sizeof(WSOperationStatus) ||
        extended.status.version != WS_OPERATION_STATUS_VERSION ||
        extended.tail != UINT64_C(0xA5A5A5A5A5A5A5A5)) return 35;

    WSQueryRequest *request = ws_query_create();
    if (!request) return 20;
    ws_query_cancel(request);
    if (ws_search_v2(request, "hit", -1, NULL, 0, WS_SEARCH_LEXICAL_ONLY) != WS_QUERY_CANCELLED) return 21;
    if (ws_search_v2(request, "hit", -1, NULL, 0, WS_SEARCH_HYBRID) != WS_QUERY_CANCELLED) return 22;
    if (ws_list_folder_v2(request, 1, NULL, 0) != WS_QUERY_CANCELLED) return 23;
    if (ws_search_by_example_v2(request, "/missing.wav", -1, NULL, 0) != WS_QUERY_CANCELLED) return 24;
    if (ws_search_by_example_pcm_v2(request, NULL, 0, 0, 0, -1, NULL, 0) != WS_QUERY_CANCELLED) return 25;
    // Cancellation is checked before argument validation on every request-aware call.
    if (ws_list_folder_page_v2(request, 1, NULL, 0, NULL, 0) != WS_QUERY_CANCELLED ||
        ws_selects_list_v1(request, WS_SELECTS_FAVOURITE, NULL, -1, 0, NULL, 0) != WS_QUERY_CANCELLED ||
        ws_duplicate_verify_v1(request, 1, NULL) != WS_QUERY_CANCELLED ||
        ws_fingerprint_storage_repack_v1(request, 1, NULL) != WS_QUERY_CANCELLED) return 26;
    if (strcmp(ws_last_error_message(), "Cancelled") != 0) return 27;
    ws_query_destroy(request);
    if (ws_search_v2(NULL, "hit", -1, NULL, 0, WS_SEARCH_LEXICAL_ONLY) != -1 ||
        strcmp(ws_last_error_message(), "NullQueryRequest") != 0) return 28;
    ws_query_cancel(NULL);
    ws_query_destroy(NULL);
    uint64_t stale_generation = ws_refinement_generation();
    if (ws_cancel_refinement() != 0) return 9;
    if (ws_acoustic_index_pending_v2(-1, 1, stale_generation) != -1) return 10;
    if (ws_clap_index_pending_v2(-1, 1, stale_generation) != -1) return 11;
    const float samples[] = {-1.0f, 0.25f, 1.0f, -0.5f};
    const float *planes[] = {samples};
    WSWaveformAnalyzerConfig config = {0};
    config.struct_size = sizeof(config);
    config.version = WS_WAVEFORM_ANALYZER_ABI_VERSION;
    config.purpose = WS_WAVEFORM_PURPOSE_DETAILED_4096;
    config.backend = WS_WAVEFORM_BACKEND_PORTABLE;
    config.sample_rate = 48000.0;
    config.total_frames = 4;
    config.channel_count = 1;

    WSWaveformAnalyzer *analyzer = NULL;
    config.struct_size--;
    if (ws_waveform_analyzer_create_v1(&config, &analyzer) != WS_WAVEFORM_ERROR_UNSUPPORTED_VERSION || analyzer) return 36;
    config.struct_size += 2;
    if (ws_waveform_analyzer_create_v1(&config, &analyzer) != WS_WAVEFORM_ERROR_UNSUPPORTED_VERSION || analyzer) return 37;
    config.struct_size = sizeof(config);
    config.version++;
    if (ws_waveform_analyzer_create_v1(&config, &analyzer) != WS_WAVEFORM_ERROR_UNSUPPORTED_VERSION || analyzer) return 38;
    config.version = WS_WAVEFORM_ANALYZER_ABI_VERSION;
    if (ws_waveform_analyzer_create_v1(&config, &analyzer) != WS_WAVEFORM_OK || !analyzer) return 1;

    WSWaveformPCMBuffer pcm = {0};
    pcm.struct_size = sizeof(pcm);
    pcm.version = WS_WAVEFORM_PCM_BUFFER_VERSION;
    pcm.layout = WS_PCM_LAYOUT_PLANAR;
    pcm.channel_count = 1;
    pcm.frame_count = 4;
    pcm.planes = planes;
    if (ws_waveform_analyzer_push_v1(analyzer, &pcm) != WS_WAVEFORM_OK) return 2;

    WSWaveformResult *result = NULL;
    if (ws_waveform_analyzer_finish_v1(analyzer, &result) != WS_WAVEFORM_OK || !result) return 3;
    ws_waveform_analyzer_destroy(analyzer);

    WSWaveformResultInfo info = {0};
    info.struct_size = sizeof(info);
    info.version = WS_WAVEFORM_RESULT_INFO_VERSION;
    if (ws_waveform_result_info_v1(result, &info) != WS_WAVEFORM_OK) return 4;
    if (info.frame_count != 4 || info.source_channel_count != 1 || info.level_count != 1) return 5;

    uint64_t required = 0;
    if (ws_waveform_result_copy_level_v1(result, 0, NULL, 0, &required) != WS_WAVEFORM_OK || required != 4) return 6;
    WSWaveformPeak peaks[4];
    if (ws_waveform_result_copy_level_v1(result, 0, peaks, 4, &required) != WS_WAVEFORM_OK) return 7;
    if (!(peaks[0].minimum <= -0.99f && peaks[2].maximum >= 0.99f)) return 8;

    ws_waveform_result_destroy(result);

    uint64_t caps = ws_capabilities();
    if ((caps & WS_CAP_LONG_PATHS) == 0 || (caps & WS_CAP_ENGINE_HANDLE) == 0) return 9;

    WSEngine *engine = ws_engine_create_v1();
    if (!engine) return 10;
    if (ws_engine_close_v1(engine) != 0) return 11;
    ws_engine_destroy_v1(engine);
    ws_engine_destroy_v1(NULL);

    WSRefinementSchedule *sched = ws_refinement_schedule_create_v1();
    if (!sched) return 12;
    uint32_t all_q = WS_REFINEMENT_QUEUE_WAVEFORM | WS_REFINEMENT_QUEUE_ACOUSTIC | WS_REFINEMENT_QUEUE_SEMANTIC;
    if (ws_refinement_schedule_next_v1(sched, all_q, 1000) != WS_REFINEMENT_QUEUE_WAVEFORM) return 13;
    ws_refinement_schedule_defer_v1(sched, WS_REFINEMENT_QUEUE_ACOUSTIC, 5000);
    if (ws_refinement_schedule_deferred_mask_v1(sched, 2000) != WS_REFINEMENT_QUEUE_ACOUSTIC) return 14;
    ws_refinement_schedule_reset_v1(sched, 0);
    if (ws_refinement_schedule_deferred_mask_v1(sched, 2000) != 0) return 15;
    ws_refinement_schedule_destroy_v1(sched);
    ws_refinement_schedule_destroy_v1(NULL);

    if ((caps & WS_CAP_REFINEMENT_POLICY) == 0) return 16;
    WSRefinementPolicyInput pin = {0};
    pin.struct_size = sizeof(pin);
    pin.version = WS_REFINEMENT_POLICY_VERSION;
    pin.mode = WS_REFINEMENT_MODE_BALANCED;
    pin.flags = WS_REFINEMENT_FLAG_HAS_AVAILABLE_LIBRARY;
    pin.idle_seconds = 10.0;
    WSRefinementPolicyDecision pdec = {0};
    pdec.struct_size = sizeof(pdec);
    if (ws_refinement_policy_evaluate_v1(&pin, &pdec) != 0) return 17;
    if (pdec.blocker != WS_REFINEMENT_BLOCKER_WAITING_FOR_IDLE || pdec.idle_seconds_remaining != 20) return 18;

    WSRefinementEstimator *est = ws_refinement_estimator_create();
    if (!est) return 19;
    double spi = 0.0;
    ws_refinement_estimator_record(est, WS_REFINEMENT_QUEUE_WAVEFORM, 1, 2.0);
    ws_refinement_estimator_record(est, WS_REFINEMENT_QUEUE_WAVEFORM, 1, 4.0);
    if (ws_refinement_estimator_seconds_per_item(est, WS_REFINEMENT_QUEUE_WAVEFORM, &spi) != 0) return 20;
    ws_refinement_estimator_record(est, WS_REFINEMENT_QUEUE_WAVEFORM, 1, 6.0);
    if (ws_refinement_estimator_seconds_per_item(est, WS_REFINEMENT_QUEUE_WAVEFORM, &spi) != 1 || !(spi > 3.9 && spi < 4.1)) return 21;
    ws_refinement_estimator_destroy(est);
    ws_refinement_estimator_destroy(NULL);

    uint64_t path_req = 123;
    if (ws_file_path_v1(0, NULL, 0, &path_req) != -1) return 22;
    if (ws_file_path_v1(1, NULL, 0, NULL) != -1) return 23;
    return 0;
}
