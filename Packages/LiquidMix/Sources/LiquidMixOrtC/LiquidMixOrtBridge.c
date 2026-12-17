#include "LiquidMixOrtBridge.h"

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if __has_include(<onnxruntime/onnxruntime_c_api.h>)
#include <onnxruntime/onnxruntime_c_api.h>
#include <onnxruntime/coreml_provider_factory.h>
#elif __has_include(<onnxruntime_c_api.h>)
#include <onnxruntime_c_api.h>
#include <coreml_provider_factory.h>
#else
#error "onnxruntime C API headers not found"
#endif

struct LmxOrtSession {
    const OrtApi* api;
    OrtSession* session;
};

static pthread_once_t g_env_once = PTHREAD_ONCE_INIT;
static const OrtApi* g_api = NULL;
static OrtEnv* g_env = NULL;
static char g_env_err[256] = {0};

static void lmx_write_error(char* buf, size_t len, const char* msg) {
    if (!buf || len == 0) {
        return;
    }
    snprintf(buf, len, "%s", msg ? msg : "Unknown ONNX Runtime error");
}

static void lmx_consume_status(
    const OrtApi* api,
    OrtStatus* status,
    char* error_buf,
    size_t error_buf_len) {
    if (!status) {
        return;
    }
    if (error_buf && error_buf_len > 0) {
        lmx_write_error(error_buf, error_buf_len, api->GetErrorMessage(status));
    }
    api->ReleaseStatus(status);
}

static void lmx_init_env(void) {
    const OrtApiBase* base = OrtGetApiBase();
    if (!base) {
        snprintf(g_env_err, sizeof(g_env_err), "OrtGetApiBase() returned NULL");
        return;
    }
    g_api = base->GetApi(ORT_API_VERSION);
    if (!g_api) {
        snprintf(g_env_err, sizeof(g_env_err), "OrtApiBase::GetApi(%d) returned NULL", ORT_API_VERSION);
        return;
    }
    OrtStatus* st = g_api->CreateEnv(ORT_LOGGING_LEVEL_ERROR, "LiquidMix", &g_env);
    if (st) {
        snprintf(g_env_err, sizeof(g_env_err), "%s", g_api->GetErrorMessage(st));
        g_api->ReleaseStatus(st);
        g_env = NULL;
    }
}

static enum GraphOptimizationLevel lmx_map_opt_level(LmxOrtOptLevel level) {
    switch (level) {
        case LMX_ORT_OPT_EXTENDED:
            return ORT_ENABLE_EXTENDED;
        case LMX_ORT_OPT_ALL:
            return ORT_ENABLE_ALL;
        case LMX_ORT_OPT_BASIC:
        default:
            return ORT_ENABLE_BASIC;
    }
}

static OrtSession* lmx_try_create_session(
    const OrtApi* api,
    const char* model_path,
    int intra_op_threads,
    LmxOrtOptLevel opt_level,
    int try_coreml,
    char* error_buf,
    size_t error_buf_len) {
    OrtSessionOptions* opts = NULL;
    OrtStatus* st = api->CreateSessionOptions(&opts);
    if (st) {
        lmx_consume_status(api, st, error_buf, error_buf_len);
        return NULL;
    }

    st = api->DisableCpuMemArena(opts);
    if (st) api->ReleaseStatus(st);
    st = api->DisableMemPattern(opts);
    if (st) api->ReleaseStatus(st);

    st = api->SetSessionGraphOptimizationLevel(opts, lmx_map_opt_level(opt_level));
    if (st) api->ReleaseStatus(st);

    st = api->SetSessionExecutionMode(opts, ORT_SEQUENTIAL);
    if (st) api->ReleaseStatus(st);

    st = api->SetIntraOpNumThreads(opts, intra_op_threads > 0 ? intra_op_threads : 1);
    if (st) api->ReleaseStatus(st);

    st = api->SetInterOpNumThreads(opts, 1);
    if (st) api->ReleaseStatus(st);

    if (try_coreml) {
        uint32_t flags = COREML_FLAG_ENABLE_ON_SUBGRAPH | COREML_FLAG_ONLY_ENABLE_DEVICE_WITH_ANE;
        st = OrtSessionOptionsAppendExecutionProvider_CoreML(opts, flags);
        if (st) {
            api->ReleaseStatus(st);
        }
    }

    OrtSession* session = NULL;
    st = api->CreateSession(g_env, model_path, opts, &session);
    api->ReleaseSessionOptions(opts);

    if (st) {
        lmx_consume_status(api, st, error_buf, error_buf_len);
        return NULL;
    }
    return session;
}

LmxOrtSession* lmx_ort_session_create(
    const char* model_path,
    int intra_op_threads,
    LmxOrtOptLevel opt_level,
    int enable_coreml,
    char* error_buf,
    size_t error_buf_len) {
    if (!model_path || model_path[0] == '\0') {
        lmx_write_error(error_buf, error_buf_len, "Empty model path");
        return NULL;
    }

    pthread_once(&g_env_once, lmx_init_env);
    if (!g_api || !g_env) {
        lmx_write_error(error_buf, error_buf_len, g_env_err[0] ? g_env_err : "ORT env init failed");
        return NULL;
    }

    OrtSession* raw = lmx_try_create_session(
        g_api, model_path, intra_op_threads, opt_level, enable_coreml, error_buf, error_buf_len);
    if (!raw && enable_coreml) {
        raw = lmx_try_create_session(
            g_api, model_path, intra_op_threads, opt_level, 0, error_buf, error_buf_len);
    }
    if (!raw) {
        return NULL;
    }

    LmxOrtSession* wrapped = (LmxOrtSession*)calloc(1, sizeof(LmxOrtSession));
    if (!wrapped) {
        g_api->ReleaseSession(raw);
        lmx_write_error(error_buf, error_buf_len, "Out of memory allocating LmxOrtSession");
        return NULL;
    }
    wrapped->api = g_api;
    wrapped->session = raw;
    return wrapped;
}

void lmx_ort_session_release(LmxOrtSession* session) {
    if (!session) {
        return;
    }
    if (session->session && session->api) {
        session->api->ReleaseSession(session->session);
    }
    free(session);
}

int lmx_ort_session_run(
    LmxOrtSession* session,
    const LmxOrtFloatInput* inputs,
    size_t input_count,
    const char* const* output_names,
    size_t output_count,
    LmxOrtFloatOutput* out_tensors,
    char* error_buf,
    size_t error_buf_len) {
    if (!session || !session->api || !session->session) {
        lmx_write_error(error_buf, error_buf_len, "Invalid LmxOrtSession");
        return -1;
    }
    if (input_count == 0 || !inputs || output_count == 0 || !output_names || !out_tensors) {
        lmx_write_error(error_buf, error_buf_len, "Invalid input/output arguments");
        return -2;
    }

    memset(out_tensors, 0, output_count * sizeof(LmxOrtFloatOutput));
    const OrtApi* api = session->api;

    OrtMemoryInfo* mem_info = NULL;
    OrtStatus* st = api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &mem_info);
    if (st) {
        lmx_consume_status(api, st, error_buf, error_buf_len);
        return -3;
    }

    const char** in_names = (const char**)calloc(input_count, sizeof(char*));
    OrtValue** in_values = (OrtValue**)calloc(input_count, sizeof(OrtValue*));
    OrtValue** out_values = (OrtValue**)calloc(output_count, sizeof(OrtValue*));
    if (!in_names || !in_values || !out_values) {
        free(in_names);
        free(in_values);
        free(out_values);
        api->ReleaseMemoryInfo(mem_info);
        lmx_write_error(error_buf, error_buf_len, "Out of memory allocating ORT run arrays");
        return -4;
    }

    int rc = 0;
    for (size_t i = 0; i < input_count; ++i) {
        in_names[i] = inputs[i].name;
        st = api->CreateTensorWithDataAsOrtValue(
            mem_info,
            (void*)inputs[i].data,
            inputs[i].element_count * sizeof(float),
            inputs[i].dims,
            inputs[i].dim_count,
            ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,
            &in_values[i]);
        if (st) {
            lmx_consume_status(api, st, error_buf, error_buf_len);
            rc = -5;
            goto cleanup;
        }
    }

    st = api->Run(
        session->session,
        NULL,
        in_names,
        (const OrtValue* const*)in_values,
        input_count,
        output_names,
        output_count,
        out_values);
    if (st) {
        lmx_consume_status(api, st, error_buf, error_buf_len);
        rc = -6;
        goto cleanup;
    }

    for (size_t j = 0; j < output_count; ++j) {
        if (!out_values[j]) {
            lmx_write_error(error_buf, error_buf_len, "ORT returned null output tensor");
            rc = -7;
            goto cleanup;
        }
        OrtTensorTypeAndShapeInfo* shape_info = NULL;
        st = api->GetTensorTypeAndShape(out_values[j], &shape_info);
        if (st) {
            lmx_consume_status(api, st, error_buf, error_buf_len);
            rc = -8;
            goto cleanup;
        }

        enum ONNXTensorElementDataType elem_type = ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED;
        st = api->GetTensorElementType(shape_info, &elem_type);
        if (st || elem_type != ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT) {
            if (st) {
                lmx_consume_status(api, st, error_buf, error_buf_len);
            } else {
                lmx_write_error(error_buf, error_buf_len, "Unexpected non-float output tensor");
            }
            api->ReleaseTensorTypeAndShapeInfo(shape_info);
            rc = -9;
            goto cleanup;
        }

        size_t ndim = 0;
        st = api->GetDimensionsCount(shape_info, &ndim);
        if (st) {
            lmx_consume_status(api, st, error_buf, error_buf_len);
            api->ReleaseTensorTypeAndShapeInfo(shape_info);
            rc = -10;
            goto cleanup;
        }

        int64_t* dims = ndim > 0 ? (int64_t*)malloc(ndim * sizeof(int64_t)) : NULL;
        if (ndim > 0 && !dims) {
            api->ReleaseTensorTypeAndShapeInfo(shape_info);
            lmx_write_error(error_buf, error_buf_len, "Out of memory allocating dims");
            rc = -11;
            goto cleanup;
        }

        if (ndim > 0) {
            st = api->GetDimensions(shape_info, dims, ndim);
            if (st) {
                free(dims);
                lmx_consume_status(api, st, error_buf, error_buf_len);
                api->ReleaseTensorTypeAndShapeInfo(shape_info);
                rc = -12;
                goto cleanup;
            }
        }
        api->ReleaseTensorTypeAndShapeInfo(shape_info);

        size_t total = 1;
        for (size_t d = 0; d < ndim; ++d) {
            total *= (dims[d] > 0) ? (size_t)dims[d] : 0;
        }

        void* raw_ptr = NULL;
        st = api->GetTensorMutableData(out_values[j], &raw_ptr);
        if (st || (total > 0 && !raw_ptr)) {
            free(dims);
            if (st) {
                lmx_consume_status(api, st, error_buf, error_buf_len);
            } else {
                lmx_write_error(error_buf, error_buf_len, "Null tensor mutable data");
            }
            rc = -13;
            goto cleanup;
        }

        float* copy = total > 0 ? (float*)malloc(total * sizeof(float)) : NULL;
        if (total > 0 && !copy) {
            free(dims);
            lmx_write_error(error_buf, error_buf_len, "Out of memory copying ORT output tensor");
            rc = -14;
            goto cleanup;
        }
        if (total > 0) {
            memcpy(copy, raw_ptr, total * sizeof(float));
        }

        out_tensors[j].data = copy;
        out_tensors[j].element_count = total;
        out_tensors[j].dims = dims;
        out_tensors[j].dim_count = ndim;
    }

cleanup:
    if (rc != 0) {
        lmx_ort_free_outputs(out_tensors, output_count);
    }
    for (size_t i = 0; i < input_count; ++i) {
        if (in_values[i]) api->ReleaseValue(in_values[i]);
    }
    for (size_t j = 0; j < output_count; ++j) {
        if (out_values[j]) api->ReleaseValue(out_values[j]);
    }
    free(in_names);
    free(in_values);
    free(out_values);
    api->ReleaseMemoryInfo(mem_info);
    return rc;
}

void lmx_ort_free_outputs(LmxOrtFloatOutput* out_tensors, size_t output_count) {
    if (!out_tensors) {
        return;
    }
    for (size_t j = 0; j < output_count; ++j) {
        free(out_tensors[j].data);
        free(out_tensors[j].dims);
        out_tensors[j].data = NULL;
        out_tensors[j].dims = NULL;
        out_tensors[j].element_count = 0;
        out_tensors[j].dim_count = 0;
    }
}
