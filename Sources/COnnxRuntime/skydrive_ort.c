// A thin C layer over the ONNX Runtime C API. The runtime is loaded at run time (dlopen), so the app links nothing:
// without the library, speech falls back to the old recogniser.
#include "skydrive_ort.h"
#include "onnxruntime_c_api.h"
#include <dlfcn.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>

static const OrtApi *g_api = NULL;
static OrtEnv *g_env = NULL;
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;

static void put(char *err, int len, const char *msg) {
    if (err && len > 0) { snprintf(err, (size_t)len, "%s", msg ? msg : "unknown error"); }
}

/// Returns 1 and fills `err` when `st` is an error (and releases it).
static int failed(OrtStatus *st, char *err, int len) {
    if (!st) return 0;
    put(err, len, g_api->GetErrorMessage(st));
    g_api->ReleaseStatus(st);
    return 1;
}

int sd_ort_load(const char *dylib_path, char *err, int err_len) {
    pthread_mutex_lock(&g_lock);
    if (g_api && g_env) { pthread_mutex_unlock(&g_lock); return 0; }
    void *h = dlopen(dylib_path, RTLD_NOW | RTLD_LOCAL);
    if (!h) { put(err, err_len, dlerror()); pthread_mutex_unlock(&g_lock); return 1; }
    typedef const OrtApiBase *(*GetBase)(void);
    GetBase getBase = (GetBase)dlsym(h, "OrtGetApiBase");
    if (!getBase) { put(err, err_len, "OrtGetApiBase not found"); pthread_mutex_unlock(&g_lock); return 1; }
    const OrtApi *api = getBase()->GetApi(ORT_API_VERSION);
    if (!api) { put(err, err_len, "ONNX Runtime API version mismatch"); pthread_mutex_unlock(&g_lock); return 1; }
    g_api = api;
    if (failed(g_api->CreateEnv(ORT_LOGGING_LEVEL_ERROR, "skydrive", &g_env), err, err_len)) {
        g_api = NULL; pthread_mutex_unlock(&g_lock); return 1;
    }
    pthread_mutex_unlock(&g_lock);
    return 0;
}

void *sd_ort_open(const char *model_path, int threads, char *err, int err_len) {
    if (!g_api || !g_env) { put(err, err_len, "ONNX Runtime is not loaded"); return NULL; }
    OrtSessionOptions *opt = NULL;
    if (failed(g_api->CreateSessionOptions(&opt), err, err_len)) return NULL;
    g_api->SetIntraOpNumThreads(opt, threads > 0 ? threads : 4);
    g_api->SetSessionGraphOptimizationLevel(opt, ORT_ENABLE_ALL);
    OrtSession *s = NULL;
    OrtStatus *st = g_api->CreateSession(g_env, model_path, opt, &s);
    g_api->ReleaseSessionOptions(opt);
    if (failed(st, err, err_len)) return NULL;
    return s;
}

void sd_ort_close(void *session) {
    if (g_api && session) g_api->ReleaseSession((OrtSession *)session);
}

int64_t sd_ort_run_ctc(void *session, const float *features, int64_t mels, int64_t frames, int head,
                       int64_t *out, int64_t cap, char *err, int err_len) {
    if (!g_api || !session) { put(err, err_len, "no session"); return -1; }
    OrtMemoryInfo *mem = NULL;
    if (failed(g_api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &mem), err, err_len)) return -1;

    int64_t fshape[3] = {1, mels, frames};
    int64_t lshape[1] = {1};
    int64_t length = frames;
    OrtValue *inputs[2] = {NULL, NULL};
    OrtValue *outputs[2] = {NULL, NULL};
    int64_t result = -1;

    if (failed(g_api->CreateTensorWithDataAsOrtValue(mem, (void *)features, (size_t)(mels * frames) * sizeof(float), fshape, 3,
                                                     ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &inputs[0]), err, err_len)) goto done;
    if (failed(g_api->CreateTensorWithDataAsOrtValue(mem, &length, sizeof(int64_t), lshape, 1,
                                                     ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &inputs[1]), err, err_len)) goto done;
    {
        const char *in_names[2] = {"audio_signal", "length"};
        const char *out_names[2] = {"encoded_len", "head_outputs"};
        if (failed(g_api->Run((OrtSession *)session, NULL, in_names, (const OrtValue *const *)inputs, 2, out_names, 2, outputs), err, err_len)) goto done;
    }
    {
        int64_t *enc_len = NULL;
        if (failed(g_api->GetTensorMutableData(outputs[0], (void **)&enc_len), err, err_len)) goto done;
        OrtTensorTypeAndShapeInfo *info = NULL;
        if (failed(g_api->GetTensorTypeAndShape(outputs[1], &info), err, err_len)) goto done;
        size_t dims = 0;
        g_api->GetDimensionsCount(info, &dims);
        int64_t shape[3] = {0, 0, 0};
        if (dims == 3) g_api->GetDimensions(info, shape, 3);
        ONNXTensorElementDataType type = ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED;
        g_api->GetTensorElementType(info, &type);
        g_api->ReleaseTensorTypeAndShapeInfo(info);
        if (dims != 3 || head < 0 || head >= shape[0]) { put(err, err_len, "unexpected head_outputs shape"); goto done; }
        int64_t n = shape[2];
        if (enc_len && enc_len[0] < n) n = enc_len[0];
        if (n > cap) n = cap;
        void *data = NULL;
        if (failed(g_api->GetTensorMutableData(outputs[1], &data), err, err_len)) goto done;
        int64_t stride = shape[1] * shape[2];          // [heads, batch, frames], batch 1
        if (type == ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64) {
            const int64_t *ids = (const int64_t *)data + head * stride;
            for (int64_t i = 0; i < n; i++) out[i] = ids[i];
        } else if (type == ONNX_TENSOR_ELEMENT_DATA_TYPE_INT32) {
            const int32_t *ids = (const int32_t *)data + head * stride;
            for (int64_t i = 0; i < n; i++) out[i] = ids[i];
        } else { put(err, err_len, "unexpected id type"); goto done; }
        result = n;
    }
done:
    for (int i = 0; i < 2; i++) { if (inputs[i]) g_api->ReleaseValue(inputs[i]); if (outputs[i]) g_api->ReleaseValue(outputs[i]); }
    g_api->ReleaseMemoryInfo(mem);
    return result;
}
