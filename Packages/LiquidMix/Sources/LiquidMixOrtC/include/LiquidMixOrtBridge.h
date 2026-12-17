#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct LmxOrtSession LmxOrtSession;

typedef struct {
    const char* name;
    const float* data;
    size_t element_count;
    const int64_t* dims;
    size_t dim_count;
} LmxOrtFloatInput;

typedef struct {
    float* data;
    size_t element_count;
    int64_t* dims;
    size_t dim_count;
} LmxOrtFloatOutput;

typedef enum {
    LMX_ORT_OPT_BASIC = 1,
    LMX_ORT_OPT_EXTENDED = 2,
    LMX_ORT_OPT_ALL = 99
} LmxOrtOptLevel;

LmxOrtSession* lmx_ort_session_create(
    const char* model_path,
    int intra_op_threads,
    LmxOrtOptLevel opt_level,
    int enable_coreml,
    char* error_buf,
    size_t error_buf_len);

void lmx_ort_session_release(LmxOrtSession* session);

int lmx_ort_session_run(
    LmxOrtSession* session,
    const LmxOrtFloatInput* inputs,
    size_t input_count,
    const char* const* output_names,
    size_t output_count,
    LmxOrtFloatOutput* out_tensors,
    char* error_buf,
    size_t error_buf_len);

void lmx_ort_free_outputs(
    LmxOrtFloatOutput* out_tensors,
    size_t output_count);

#ifdef __cplusplus
}
#endif
