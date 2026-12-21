#ifndef SKYDRIVE_ORT_H
#define SKYDRIVE_ORT_H

#include <stdint.h>

/// Loads libonnxruntime.dylib from `dylib_path` (once). Returns 0 on success; `err` gets the reason otherwise.
int sd_ort_load(const char *dylib_path, char *err, int err_len);

/// Opens an ONNX model. NULL on failure (`err` says why).
void *sd_ort_open(const char *model_path, int threads, char *err, int err_len);

void sd_ort_close(void *session);

/// GigaAM CTC graph: features [1, 64, frames] (log-mel) → per head, the best token id per output frame.
/// Writes up to `cap` ids of head `head` (0 = e2e, 1 = raw) into `out`; returns their count, or -1 (`err` says why).
int64_t sd_ort_run_ctc(void *session, const float *features, int64_t mels, int64_t frames, int head,
                       int64_t *out, int64_t cap, char *err, int err_len);

#endif
