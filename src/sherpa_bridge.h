#ifndef RV_SHERPA_BRIDGE_H
#define RV_SHERPA_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct RVSherpaContext RVSherpaContext;

typedef struct RVSherpaDecodeResult {
    char *text;
    char *lang;
    char *emotion;
    char *event;
} RVSherpaDecodeResult;

// backend: 1 = sensevoice, 2 = paraformer
// lib_dir: directory containing libonnxruntime.dylib and libsherpa-onnx-c-api.dylib
RVSherpaContext *rv_sherpa_create(
    const char *lib_dir,
    int backend,
    const char *model_path,
    const char *tokens_path,
    int num_threads,
    char *err_buf,
    int err_buf_len
);

void rv_sherpa_destroy(RVSherpaContext *ctx);

const char *rv_sherpa_version(RVSherpaContext *ctx);

// Decodes mono Int16 PCM directly in memory (zero temporary WAV files).
// Returns 0 on success, non-zero on failure. Free fields via rv_sherpa_free_result().
int rv_sherpa_decode_int16(
    RVSherpaContext *ctx,
    const int16_t *samples,
    int32_t sample_count,
    int32_t sample_rate,
    RVSherpaDecodeResult *out_result
);

void rv_sherpa_free_result(RVSherpaDecodeResult *res);

#ifdef __cplusplus
}
#endif

#endif  // RV_SHERPA_BRIDGE_H
