/* open, mmap and O_CLOEXEC are hidden by -std=c11 on glibc. */
#if defined(__linux__) && !defined(_POSIX_C_SOURCE)
#define _POSIX_C_SOURCE 200809L
#endif

#include "onnx_bridge.h"

#include "onnxruntime/onnxruntime_c_api.h"

#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

static wchar_t *ws_utf8_to_wide(const char *utf8) {
    int needed;
    wchar_t *wide;
    if (utf8 == NULL) return NULL;
    needed = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8, -1, NULL, 0);
    if (needed <= 0) return NULL;
    wide = (wchar_t *)malloc((size_t)needed * sizeof(wchar_t));
    if (wide == NULL) return NULL;
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8, -1, wide, needed) <= 0) {
        free(wide);
        return NULL;
    }
    return wide;
}

/* Maps a file copy-on-write: changes stay in memory and never reach the file. */
static unsigned char *map_private(const char *path, size_t *size) {
    wchar_t *wide = ws_utf8_to_wide(path);
    HANDLE file;
    HANDLE mapping = NULL;
    LARGE_INTEGER length;
    void *view = NULL;
    if (wide == NULL) return NULL;
    file = CreateFileW(wide, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    free(wide);
    if (file == INVALID_HANDLE_VALUE) return NULL;
    if (GetFileSizeEx(file, &length) && length.QuadPart > 0)
        mapping = CreateFileMappingW(file, NULL, PAGE_WRITECOPY, 0, 0, NULL);
    if (mapping != NULL) {
        view = MapViewOfFile(mapping, FILE_MAP_COPY, 0, 0, 0);
        CloseHandle(mapping);
    }
    CloseHandle(file);
    *size = (size_t)length.QuadPart;
    return (unsigned char *)view;
}
static void unmap_private(unsigned char *bytes, size_t size) { (void)size; (void)UnmapViewOfFile(bytes); }
#elif defined(__APPLE__) || defined(__linux__)
#include <dlfcn.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

/* Maps a file copy-on-write: changes stay in memory and never reach the file. */
static unsigned char *map_private(const char *path, size_t *size) {
    struct stat info;
    void *bytes = MAP_FAILED;
    int file = open(path, O_RDONLY | O_CLOEXEC);
    if (file < 0) return NULL;
    if (fstat(file, &info) == 0 && S_ISREG(info.st_mode) && info.st_size > 0)
        bytes = mmap(NULL, (size_t)info.st_size, PROT_READ | PROT_WRITE, MAP_PRIVATE, file, 0);
    close(file);
    if (bytes == MAP_FAILED) return NULL;
    *size = (size_t)info.st_size;
    return (unsigned char *)bytes;
}
static void unmap_private(unsigned char *bytes, size_t size) { (void)munmap(bytes, size); }
#else
#error "onnx_bridge currently supports macOS, Linux, and Windows dynamic loaders"
#endif

#define WS_ERROR_CAPACITY 1024
#define WS_AUDIO_SAMPLES 480000u
#define WS_TEXT_TOKENS 77u
#define WS_EMBEDDING_SIZE 512u

/* Every call below exists since the first C API, so ask for the oldest version we
 * test instead of the header's: Microsoft's last Intel Mac runtime is 1.23.2. */
#define WS_ORT_API_VERSION 23

typedef const OrtApiBase *(ORT_API_CALL *WsOrtGetApiBaseFn)(void);

typedef struct WsSpinLock {
    atomic_flag flag;
} WsSpinLock;

struct WsOnnxRuntime {
    void *library;
    const OrtApiBase *api_base;
    const OrtApi *api;
    OrtEnv *env;
    atomic_size_t references;
    WsSpinLock error_lock;
    char error[WS_ERROR_CAPACITY];
};

struct WsOnnxSession {
    WsOnnxRuntime *runtime;
    OrtSession *session;
    OrtMemoryInfo *cpu_memory;
    char *output_name;
    WsOnnxSessionKind kind;
    /* The text model accepts fewer than WS_TEXT_TOKENS tokens. */
    int any_text_length;
    WsSpinLock error_lock;
    char error[WS_ERROR_CAPACITY];
};

static void lock_init(WsSpinLock *lock) {
    atomic_flag_clear_explicit(&lock->flag, memory_order_release);
}

static void lock_acquire(WsSpinLock *lock) {
    while (atomic_flag_test_and_set_explicit(&lock->flag, memory_order_acquire)) {
    }
}

static void lock_release(WsSpinLock *lock) {
    atomic_flag_clear_explicit(&lock->flag, memory_order_release);
}

static void copy_string(char *out, size_t capacity, const char *value) {
    size_t length;
    if (out == NULL || capacity == 0) return;
    if (value == NULL) value = "";
    length = strlen(value);
    if (length >= capacity) length = capacity - 1;
    if (length != 0) memcpy(out, value, length);
    out[length] = '\0';
}

static void format_message(char *out, size_t capacity, const char *prefix, const char *detail) {
    if (out == NULL || capacity == 0) return;
    if (detail != NULL && detail[0] != '\0')
        (void)snprintf(out, capacity, "%s: %s", prefix, detail);
    else
        copy_string(out, capacity, prefix);
}

static void runtime_set_error(WsOnnxRuntime *runtime, const char *message) {
    lock_acquire(&runtime->error_lock);
    copy_string(runtime->error, sizeof(runtime->error), message);
    lock_release(&runtime->error_lock);
}

static void session_set_error(WsOnnxSession *session, const char *message) {
    lock_acquire(&session->error_lock);
    copy_string(session->error, sizeof(session->error), message);
    lock_release(&session->error_lock);
}

static int session_fail(WsOnnxSession *session, int code, const char *message) {
    session_set_error(session, message);
    return code;
}

static int session_ort_status(WsOnnxSession *session, OrtStatus *status, const char *operation) {
    char message[WS_ERROR_CAPACITY];
    const char *detail;
    if (status == NULL) return WS_ONNX_OK;
    detail = session->runtime->api->GetErrorMessage(status);
    format_message(message, sizeof(message), operation, detail);
    session->runtime->api->ReleaseStatus(status);
    session_set_error(session, message);
    return WS_ONNX_RUNTIME_ERROR;
}

static int open_ort_status(const OrtApi *api, OrtStatus *status, const char *operation,
                           char *error, size_t error_capacity) {
    char message[WS_ERROR_CAPACITY];
    const char *detail;
    if (status == NULL) return WS_ONNX_OK;
    detail = api->GetErrorMessage(status);
    format_message(message, sizeof(message), operation, detail);
    api->ReleaseStatus(status);
    copy_string(error, error_capacity, message);
    return WS_ONNX_RUNTIME_ERROR;
}

static void runtime_retain(WsOnnxRuntime *runtime) {
    (void)atomic_fetch_add_explicit(&runtime->references, 1, memory_order_relaxed);
}

static void ws_dl_close(void *library) {
    if (library == NULL) return;
#if defined(_WIN32)
    (void)FreeLibrary((HMODULE)library);
#else
    (void)dlclose(library);
#endif
}

static void runtime_release(WsOnnxRuntime *runtime) {
    if (runtime == NULL) return;
    if (atomic_fetch_sub_explicit(&runtime->references, 1, memory_order_acq_rel) != 1) return;
    if (runtime->env != NULL) runtime->api->ReleaseEnv(runtime->env);
    ws_dl_close(runtime->library);
    free(runtime);
}

int ws_onnx_runtime_open(const char *library_path, WsOnnxRuntime **out_runtime,
                         char *error, size_t error_capacity) {
    WsOnnxRuntime *runtime;
    WsOrtGetApiBaseFn get_api_base = NULL;
    int result;

    if (out_runtime != NULL) *out_runtime = NULL;
    copy_string(error, error_capacity, "");
    if (library_path == NULL || library_path[0] == '\0' || out_runtime == NULL) {
        copy_string(error, error_capacity, "library path and output runtime are required");
        return WS_ONNX_INVALID_ARGUMENT;
    }

    runtime = (WsOnnxRuntime *)calloc(1, sizeof(*runtime));
    if (runtime == NULL) {
        copy_string(error, error_capacity, "failed to allocate ONNX Runtime bridge");
        return WS_ONNX_OUT_OF_MEMORY;
    }
    lock_init(&runtime->error_lock);
    atomic_init(&runtime->references, 1);

#if defined(_WIN32)
    {
        wchar_t *wide_path = ws_utf8_to_wide(library_path);
        FARPROC proc;
        char win_err[64];
        if (wide_path == NULL) {
            copy_string(error, error_capacity, "failed to convert ONNX Runtime library path to UTF-16");
            free(runtime);
            return WS_ONNX_INVALID_ARGUMENT;
        }
        /* Resolve sibling provider DLLs in the unpacked runtime directory. */
        runtime->library = (void *)LoadLibraryExW(
            wide_path,
            NULL,
            LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
        if (runtime->library == NULL) {
            runtime->library = (void *)LoadLibraryW(wide_path);
        }
        free(wide_path);
        if (runtime->library == NULL) {
            snprintf(win_err, sizeof(win_err), "Win32 error %lu", (unsigned long)GetLastError());
            format_message(error, error_capacity, "failed to load ONNX Runtime library", win_err);
            free(runtime);
            return WS_ONNX_LIBRARY_LOAD_FAILED;
        }
        proc = GetProcAddress((HMODULE)runtime->library, "OrtGetApiBase");
        if (proc == NULL) {
            snprintf(win_err, sizeof(win_err), "Win32 error %lu", (unsigned long)GetLastError());
            format_message(error, error_capacity, "ONNX Runtime entry point OrtGetApiBase was not found", win_err);
            ws_dl_close(runtime->library);
            free(runtime);
            return WS_ONNX_SYMBOL_NOT_FOUND;
        }
        memcpy(&get_api_base, &proc, sizeof(get_api_base));
    }
#else
    {
        void *symbol;
        const char *loader_error;
        (void)dlerror();
        runtime->library = dlopen(library_path, RTLD_NOW | RTLD_LOCAL);
        if (runtime->library == NULL) {
            loader_error = dlerror();
            format_message(error, error_capacity, "failed to load ONNX Runtime library", loader_error);
            free(runtime);
            return WS_ONNX_LIBRARY_LOAD_FAILED;
        }

        (void)dlerror();
        symbol = dlsym(runtime->library, "OrtGetApiBase");
        loader_error = dlerror();
        if (loader_error != NULL || symbol == NULL) {
            format_message(error, error_capacity, "ONNX Runtime entry point OrtGetApiBase was not found", loader_error);
            ws_dl_close(runtime->library);
            free(runtime);
            return WS_ONNX_SYMBOL_NOT_FOUND;
        }
        /* POSIX specifies dlsym for function symbols. memcpy avoids a non-ISO object/function cast. */
        memcpy(&get_api_base, &symbol, sizeof(get_api_base));
    }
#endif
    runtime->api_base = get_api_base();
    if (runtime->api_base == NULL) {
        copy_string(error, error_capacity, "OrtGetApiBase returned null");
        ws_dl_close(runtime->library);
        free(runtime);
        return WS_ONNX_API_VERSION_UNSUPPORTED;
    }
    runtime->api = runtime->api_base->GetApi(WS_ORT_API_VERSION);
    if (runtime->api == NULL) {
        format_message(error, error_capacity, "ONNX Runtime is too old; 1.23 or later is needed. Installed", runtime->api_base->GetVersionString());
        ws_dl_close(runtime->library);
        free(runtime);
        return WS_ONNX_API_VERSION_UNSUPPORTED;
    }

    result = open_ort_status(runtime->api,
                             runtime->api->CreateEnv(ORT_LOGGING_LEVEL_WARNING, "wavesearch", &runtime->env),
                             "failed to create ONNX Runtime environment", error, error_capacity);
    if (result != WS_ONNX_OK) {
        ws_dl_close(runtime->library);
        free(runtime);
        return result;
    }
    runtime_set_error(runtime, "");
    *out_runtime = runtime;
    return WS_ONNX_OK;
}

void ws_onnx_runtime_close(WsOnnxRuntime **runtime) {
    WsOnnxRuntime *value;
    if (runtime == NULL || *runtime == NULL) return;
    value = *runtime;
    *runtime = NULL;
    runtime_release(value);
}

int ws_onnx_runtime_version(const WsOnnxRuntime *runtime, char *out, size_t capacity) {
    if (out != NULL && capacity != 0) out[0] = '\0';
    if (runtime == NULL || out == NULL || capacity == 0) return WS_ONNX_INVALID_ARGUMENT;
    copy_string(out, capacity, runtime->api_base->GetVersionString());
    return WS_ONNX_OK;
}

int ws_onnx_runtime_error(const WsOnnxRuntime *runtime_const, char *out, size_t capacity) {
    WsOnnxRuntime *runtime = (WsOnnxRuntime *)runtime_const;
    if (out != NULL && capacity != 0) out[0] = '\0';
    if (runtime == NULL || out == NULL || capacity == 0) return WS_ONNX_INVALID_ARGUMENT;
    lock_acquire(&runtime->error_lock);
    copy_string(out, capacity, runtime->error);
    lock_release(&runtime->error_lock);
    return WS_ONNX_OK;
}

static int tensor_info_matches(WsOnnxSession *session, const OrtTypeInfo *type_info,
                               ONNXTensorElementDataType expected_type,
                               const int64_t expected_dimensions[2], const char *description) {
    const OrtTensorTypeAndShapeInfo *tensor_info = NULL;
    ONNXTensorElementDataType element_type = ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED;
    size_t rank = 0;
    int64_t dimensions[2] = {0, 0};
    OrtStatus *status;
    char message[WS_ERROR_CAPACITY];

    status = session->runtime->api->CastTypeInfoToTensorInfo(type_info, &tensor_info);
    if (status != NULL) return session_ort_status(session, status, "failed to inspect model tensor");
    if (tensor_info == NULL)
        return session_fail(session, WS_ONNX_MODEL_CONTRACT_ERROR, "model contract requires tensor inputs and outputs");
    status = session->runtime->api->GetTensorElementType(tensor_info, &element_type);
    if (status != NULL) return session_ort_status(session, status, "failed to inspect model tensor type");
    status = session->runtime->api->GetDimensionsCount(tensor_info, &rank);
    if (status != NULL) return session_ort_status(session, status, "failed to inspect model tensor rank");
    if (rank != 2 || element_type != expected_type) {
        (void)snprintf(message, sizeof(message), "%s must have the required rank-2 element type", description);
        return session_fail(session, WS_ONNX_MODEL_CONTRACT_ERROR, message);
    }
    status = session->runtime->api->GetDimensions(tensor_info, dimensions, 2);
    if (status != NULL) return session_ort_status(session, status, "failed to inspect model tensor dimensions");
    if ((dimensions[0] != -1 && dimensions[0] != expected_dimensions[0]) ||
        (dimensions[1] != -1 && dimensions[1] != expected_dimensions[1])) {
        (void)snprintf(message, sizeof(message), "%s has an incompatible shape", description);
        return session_fail(session, WS_ONNX_MODEL_CONTRACT_ERROR, message);
    }
    return WS_ONNX_OK;
}

static int validate_named_input(WsOnnxSession *session, const char *expected_name,
                                ONNXTensorElementDataType expected_type,
                                const int64_t expected_dimensions[2]) {
    const OrtApi *api = session->runtime->api;
    OrtAllocator *allocator = NULL;
    size_t count = 0;
    size_t index;
    int found = 0;
    int result;
    OrtStatus *status;

    status = api->SessionGetInputCount(session->session, &count);
    if (status != NULL) return session_ort_status(session, status, "failed to inspect model input count");
    status = api->GetAllocatorWithDefaultOptions(&allocator);
    if (status != NULL) return session_ort_status(session, status, "failed to acquire ONNX Runtime allocator");
    for (index = 0; index < count; ++index) {
        char *name = NULL;
        status = api->SessionGetInputName(session->session, index, allocator, &name);
        if (status != NULL) return session_ort_status(session, status, "failed to inspect model input name");
        if (name != NULL && strcmp(name, expected_name) == 0) {
            OrtTypeInfo *type_info = NULL;
            found = 1;
            allocator->Free(allocator, name);
            status = api->SessionGetInputTypeInfo(session->session, index, &type_info);
            if (status != NULL) return session_ort_status(session, status, "failed to inspect model input type");
            result = tensor_info_matches(session, type_info, expected_type, expected_dimensions, expected_name);
            api->ReleaseTypeInfo(type_info);
            return result;
        }
        if (name != NULL) allocator->Free(allocator, name);
    }
    if (!found) {
        char message[WS_ERROR_CAPACITY];
        (void)snprintf(message, sizeof(message), "model input '%s' was not found", expected_name);
        return session_fail(session, WS_ONNX_MODEL_CONTRACT_ERROR, message);
    }
    return WS_ONNX_OK;
}

static int validate_model_contract(WsOnnxSession *session) {
    const OrtApi *api = session->runtime->api;
    const int64_t audio_shape[2] = {1, WS_AUDIO_SAMPLES};
    const int64_t text_shape[2] = {1, WS_TEXT_TOKENS};
    const int64_t output_shape[2] = {1, WS_EMBEDDING_SIZE};
    size_t input_count = 0;
    size_t output_count = 0;
    OrtTypeInfo *output_type = NULL;
    OrtAllocator *allocator = NULL;
    char *allocated_name = NULL;
    size_t output_name_length;
    OrtStatus *status;
    int result;

    status = api->SessionGetInputCount(session->session, &input_count);
    if (status != NULL) return session_ort_status(session, status, "failed to inspect model input count");
    if ((session->kind == WS_ONNX_SESSION_AUDIO && input_count != 1) ||
        (session->kind == WS_ONNX_SESSION_TEXT && input_count != 2))
        return session_fail(session, WS_ONNX_MODEL_CONTRACT_ERROR, "model has an unexpected number of inputs");

    if (session->kind == WS_ONNX_SESSION_AUDIO) {
        result = validate_named_input(session, "waveform", ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, audio_shape);
        if (result != WS_ONNX_OK) return result;
    } else {
        result = validate_named_input(session, "input_ids", ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, text_shape);
        if (result != WS_ONNX_OK) return result;
        result = validate_named_input(session, "attention_mask", ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, text_shape);
        if (result != WS_ONNX_OK) return result;
    }

    status = api->SessionGetOutputCount(session->session, &output_count);
    if (status != NULL) return session_ort_status(session, status, "failed to inspect model output count");
    if (output_count == 0)
        return session_fail(session, WS_ONNX_MODEL_CONTRACT_ERROR, "model has no outputs");
    status = api->SessionGetOutputTypeInfo(session->session, 0, &output_type);
    if (status != NULL) return session_ort_status(session, status, "failed to inspect first model output");
    result = tensor_info_matches(session, output_type, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,
                                 output_shape, "first model output");
    api->ReleaseTypeInfo(output_type);
    if (result != WS_ONNX_OK) return result;

    status = api->GetAllocatorWithDefaultOptions(&allocator);
    if (status != NULL) return session_ort_status(session, status, "failed to acquire ONNX Runtime allocator");
    status = api->SessionGetOutputName(session->session, 0, allocator, &allocated_name);
    if (status != NULL) return session_ort_status(session, status, "failed to inspect first model output name");
    if (allocated_name == NULL || allocated_name[0] == '\0') {
        if (allocated_name != NULL) allocator->Free(allocator, allocated_name);
        return session_fail(session, WS_ONNX_MODEL_CONTRACT_ERROR, "first model output has no name");
    }
    output_name_length = strlen(allocated_name);
    session->output_name = (char *)malloc(output_name_length + 1);
    if (session->output_name != NULL) memcpy(session->output_name, allocated_name, output_name_length + 1);
    allocator->Free(allocator, allocated_name);
    if (session->output_name == NULL)
        return session_fail(session, WS_ONNX_OUT_OF_MEMORY, "failed to copy first model output name");
    return WS_ONNX_OK;
}

/* One protobuf field: `value` holds a varint, or `data`/`size` its bytes. */
typedef struct WsField {
    uint32_t number;
    uint32_t wire;
    unsigned char *data;
    size_t size;
    uint64_t value;
} WsField;

static int read_varint(unsigned char **cursor, const unsigned char *end, uint64_t *value) {
    unsigned shift;
    *value = 0;
    for (shift = 0; shift < 64 && *cursor < end; shift += 7) {
        const unsigned char byte = *(*cursor)++;
        *value |= (uint64_t)(byte & 0x7f) << shift;
        if (byte < 0x80) return 1;
    }
    return 0;
}

/* Reads the next field of a message, or returns 0 at its end or on bad data. */
static int next_field(unsigned char **cursor, unsigned char *end, WsField *field) {
    uint64_t key;
    uint64_t size;
    if (*cursor >= end || !read_varint(cursor, end, &key) || key >> 3 > UINT32_MAX) return 0;
    field->number = (uint32_t)(key >> 3);
    field->wire = (uint32_t)(key & 7);
    field->value = 0;
    field->data = *cursor;
    if (field->wire == 0) {
        if (!read_varint(cursor, end, &field->value)) return 0;
        field->size = (size_t)(*cursor - field->data);
        return 1;
    }
    if (field->wire == 2) {
        if (!read_varint(cursor, end, &size)) return 0;
    } else if (field->wire == 1) size = 8;
    else if (field->wire == 5) size = 4;
    else return 0;
    if (size > (uint64_t)(end - *cursor)) return 0;
    field->data = *cursor;
    field->size = (size_t)size;
    *cursor += size;
    return 1;
}

/* Finds the first length-delimited field `number` of a message. */
static int find_message(WsField *message, uint32_t number) {
    unsigned char *cursor = message->data;
    unsigned char *end = message->data + message->size;
    while (next_field(&cursor, end, message))
        if (message->number == number && message->wire == 2) return 1;
    return 0;
}

/* The exported text model fixes its input length at 77 tokens although nothing
 * in the graph depends on it, so short queries spend most of their time on
 * padding. This turns the declared `dim_value: 77` of both inputs into an
 * unknown field of the same size, which leaves that dimension open. Returns
 * whether both were found; the bytes are otherwise untouched. */
static int open_text_length(unsigned char *bytes, size_t size) {
    unsigned char *lengths[2];
    size_t found = 0;
    WsField graph = {0, 2, bytes, size, 0};
    unsigned char *cursor;
    unsigned char *end;
    WsField input;
    if (!find_message(&graph, 7)) return 0; /* ModelProto.graph */
    cursor = graph.data;
    end = graph.data + graph.size;
    while (next_field(&cursor, end, &input)) {
        WsField shape = input;
        WsField dimension;
        unsigned char *dimensions;
        unsigned char *dimensions_end;
        size_t index = 0;
        if (input.number != 11 || input.wire != 2) continue; /* GraphProto.input */
        /* ValueInfoProto.type, TypeProto.tensor_type, Tensor.shape */
        if (!find_message(&shape, 2) || !find_message(&shape, 1) || !find_message(&shape, 2)) return 0;
        dimensions = shape.data;
        dimensions_end = shape.data + shape.size;
        while (next_field(&dimensions, dimensions_end, &dimension)) {
            if (dimension.number != 1 || dimension.wire != 2 || index++ != 1) continue;
            if (dimension.size != 2 || dimension.data[0] != 0x08 || dimension.data[1] != WS_TEXT_TOKENS || found == 2) return 0;
            lengths[found++] = dimension.data;
        }
    }
    if (found != 2) return 0;
    for (found = 0; found < 2; ++found) {
        lengths[found][0] = 0x78; /* Field 15, unused by TensorShapeProto.Dimension. */
        lengths[found][1] = 0;
    }
    return 1;
}

/* Leaves the session unopened when the model is not laid out as expected; the
 * caller then opens the file as it is. */
static void open_any_length_text(WsOnnxSession *session, const OrtSessionOptions *options, const char *model_path) {
    const OrtApi *api = session->runtime->api;
    size_t size = 0;
    unsigned char *bytes = map_private(model_path, &size);
    OrtStatus *status;
    if (bytes == NULL) return;
    if (open_text_length(bytes, size)) {
        status = api->CreateSessionFromArray(session->runtime->env, bytes, size, options, &session->session);
        if (status != NULL) {
            api->ReleaseStatus(status);
            session->session = NULL;
        }
        session->any_text_length = session->session != NULL;
    }
    unmap_private(bytes, size);
}

int ws_onnx_session_open(WsOnnxRuntime *runtime, const char *model_path,
                         WsOnnxSessionKind kind, int intra_op_threads,
                         WsOnnxSession **out_session,
                         char *error, size_t error_capacity) {
    WsOnnxSession *session;
    OrtSessionOptions *options = NULL;
    OrtStatus *status;
    int result;

    if (out_session != NULL) *out_session = NULL;
    copy_string(error, error_capacity, "");
    if (runtime == NULL || model_path == NULL || model_path[0] == '\0' || out_session == NULL ||
        (kind != WS_ONNX_SESSION_AUDIO && kind != WS_ONNX_SESSION_TEXT) || intra_op_threads < 0) {
        copy_string(error, error_capacity, "runtime, model path, valid kind, thread count, and output session are required");
        return WS_ONNX_INVALID_ARGUMENT;
    }
    session = (WsOnnxSession *)calloc(1, sizeof(*session));
    if (session == NULL) {
        copy_string(error, error_capacity, "failed to allocate ONNX session bridge");
        return WS_ONNX_OUT_OF_MEMORY;
    }
    lock_init(&session->error_lock);
    session->runtime = runtime;
    session->kind = kind;
    runtime_retain(runtime);

    status = runtime->api->CreateSessionOptions(&options);
    if (status != NULL) {
        result = session_ort_status(session, status, "failed to create ONNX session options");
        goto fail;
    }
    status = runtime->api->SetIntraOpNumThreads(options, intra_op_threads);
    if (status != NULL) {
        result = session_ort_status(session, status, "failed to configure intra-op threads");
        goto fail;
    }
    status = runtime->api->SetInterOpNumThreads(options, 1);
    if (status != NULL) {
        result = session_ort_status(session, status, "failed to configure inter-op threads");
        goto fail;
    }
    status = runtime->api->SetSessionGraphOptimizationLevel(options, ORT_ENABLE_ALL);
    if (status != NULL) {
        result = session_ort_status(session, status, "failed to enable graph optimization");
        goto fail;
    }
    /* The CPU execution provider is ONNX Runtime's default provider. No platform EP is appended. */
    if (kind == WS_ONNX_SESSION_TEXT) open_any_length_text(session, options, model_path);
    if (session->session == NULL) {
#if defined(_WIN32)
    {
        wchar_t *wide_model_path = ws_utf8_to_wide(model_path);
        if (wide_model_path == NULL) {
            result = session_fail(session, WS_ONNX_INVALID_ARGUMENT, "failed to convert ONNX model path to UTF-16");
            goto fail;
        }
        status = runtime->api->CreateSession(runtime->env, wide_model_path, options, &session->session);
        free(wide_model_path);
    }
#else
    status = runtime->api->CreateSession(runtime->env, model_path, options, &session->session);
#endif
    }
    runtime->api->ReleaseSessionOptions(options);
    options = NULL;
    if (status != NULL) {
        result = session_ort_status(session, status, "failed to open ONNX model");
        goto fail;
    }
    status = runtime->api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &session->cpu_memory);
    if (status != NULL) {
        result = session_ort_status(session, status, "failed to create CPU memory information");
        goto fail;
    }
    result = validate_model_contract(session);
    if (result != WS_ONNX_OK) goto fail;

    session_set_error(session, "");
    *out_session = session;
    return WS_ONNX_OK;

fail:
    if (options != NULL) runtime->api->ReleaseSessionOptions(options);
    ws_onnx_session_error(session, error, error_capacity);
    if (session->cpu_memory != NULL) runtime->api->ReleaseMemoryInfo(session->cpu_memory);
    if (session->session != NULL) runtime->api->ReleaseSession(session->session);
    free(session->output_name);
    runtime_release(runtime);
    free(session);
    return result;
}

void ws_onnx_session_close(WsOnnxSession **session_pointer) {
    WsOnnxSession *session;
    WsOnnxRuntime *runtime;
    if (session_pointer == NULL || *session_pointer == NULL) return;
    session = *session_pointer;
    *session_pointer = NULL;
    runtime = session->runtime;
    if (session->cpu_memory != NULL) runtime->api->ReleaseMemoryInfo(session->cpu_memory);
    if (session->session != NULL) runtime->api->ReleaseSession(session->session);
    free(session->output_name);
    free(session);
    runtime_release(runtime);
}

int ws_onnx_session_error(const WsOnnxSession *session_const, char *out, size_t capacity) {
    WsOnnxSession *session = (WsOnnxSession *)session_const;
    if (out != NULL && capacity != 0) out[0] = '\0';
    if (session == NULL || out == NULL || capacity == 0) return WS_ONNX_INVALID_ARGUMENT;
    lock_acquire(&session->error_lock);
    copy_string(out, capacity, session->error);
    lock_release(&session->error_lock);
    return WS_ONNX_OK;
}

static int validate_and_copy_output(WsOnnxSession *session, OrtValue *output, float *embedding) {
    const OrtApi *api = session->runtime->api;
    OrtTensorTypeAndShapeInfo *info = NULL;
    ONNXTensorElementDataType element_type = ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED;
    size_t rank = 0;
    size_t element_count = 0;
    int64_t dimensions[2] = {0, 0};
    int is_tensor = 0;
    void *data = NULL;
    OrtStatus *status;

    status = api->IsTensor(output, &is_tensor);
    if (status != NULL) return session_ort_status(session, status, "failed to identify model output");
    if (!is_tensor) return session_fail(session, WS_ONNX_OUTPUT_CONTRACT_ERROR, "first model output is not a tensor");
    status = api->GetTensorTypeAndShape(output, &info);
    if (status != NULL) return session_ort_status(session, status, "failed to inspect model output");
    status = api->GetTensorElementType(info, &element_type);
    if (status != NULL) goto ort_failure;
    status = api->GetDimensionsCount(info, &rank);
    if (status != NULL) goto ort_failure;
    if (rank != 2 || element_type != ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT) {
        api->ReleaseTensorTypeAndShapeInfo(info);
        return session_fail(session, WS_ONNX_OUTPUT_CONTRACT_ERROR, "first model output must be float32 rank 2");
    }
    status = api->GetDimensions(info, dimensions, 2);
    if (status != NULL) goto ort_failure;
    status = api->GetTensorShapeElementCount(info, &element_count);
    if (status != NULL) goto ort_failure;
    if (dimensions[0] != 1 || dimensions[1] != WS_EMBEDDING_SIZE || element_count != WS_EMBEDDING_SIZE) {
        api->ReleaseTensorTypeAndShapeInfo(info);
        return session_fail(session, WS_ONNX_OUTPUT_CONTRACT_ERROR, "first model output must have shape [1,512]");
    }
    api->ReleaseTensorTypeAndShapeInfo(info);
    status = api->GetTensorMutableData(output, &data);
    if (status != NULL) return session_ort_status(session, status, "failed to access model output data");
    if (data == NULL) return session_fail(session, WS_ONNX_OUTPUT_CONTRACT_ERROR, "first model output has no data");
    memcpy(embedding, data, WS_EMBEDDING_SIZE * sizeof(float));
    return WS_ONNX_OK;

ort_failure:
    api->ReleaseTensorTypeAndShapeInfo(info);
    return session_ort_status(session, status, "failed to validate model output shape and type");
}

static int run_values(WsOnnxSession *session, const char *const *names,
                      OrtValue *const *values, size_t value_count, float *embedding) {
    const OrtApi *api = session->runtime->api;
    const OrtValue *const *const_values = (const OrtValue *const *)values;
    const char *output_names[1];
    OrtValue *output = NULL;
    OrtStatus *status;
    int result;

    output_names[0] = session->output_name;
    status = api->Run(session->session, NULL, names, const_values, value_count,
                      output_names, 1, &output);
    if (status != NULL) {
        if (output != NULL) api->ReleaseValue(output);
        return session_ort_status(session, status, "ONNX Runtime inference failed");
    }
    if (output == NULL) return session_fail(session, WS_ONNX_OUTPUT_CONTRACT_ERROR, "ONNX Runtime returned no first output");
    result = validate_and_copy_output(session, output, embedding);
    api->ReleaseValue(output);
    return result;
}

int ws_onnx_run_audio(WsOnnxSession *session,
                      const float *waveform, size_t waveform_count,
                      float *embedding, size_t embedding_count) {
    const OrtApi *api;
    const int64_t shape[2] = {1, WS_AUDIO_SAMPLES};
    const char *names[1] = {"waveform"};
    OrtValue *input = NULL;
    OrtValue *values[1];
    OrtStatus *status;
    int result;

    if (session == NULL || waveform == NULL || embedding == NULL ||
        waveform_count != WS_AUDIO_SAMPLES || embedding_count != WS_EMBEDDING_SIZE)
        return session == NULL ? WS_ONNX_INVALID_ARGUMENT :
               session_fail(session, WS_ONNX_INVALID_ARGUMENT, "audio input must be float32 [1,480000] and output capacity 512");
    if (session->kind != WS_ONNX_SESSION_AUDIO)
        return session_fail(session, WS_ONNX_WRONG_SESSION_KIND, "audio inference requires an audio session");

    api = session->runtime->api;
    status = api->CreateTensorWithDataAsOrtValue(session->cpu_memory, (void *)waveform,
                                                  waveform_count * sizeof(float), shape, 2,
                                                  ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &input);
    if (status != NULL) {
        if (input != NULL) api->ReleaseValue(input);
        result = session_ort_status(session, status, "failed to create audio input tensor");
    } else {
        values[0] = input;
        result = run_values(session, names, values, 1, embedding);
        api->ReleaseValue(input);
    }
    if (result == WS_ONNX_OK) session_set_error(session, "");
    return result;
}

int ws_onnx_run_text(WsOnnxSession *session,
                     const int64_t *input_ids, size_t input_ids_count,
                     const int64_t *attention_mask, size_t attention_mask_count,
                     float *embedding, size_t embedding_count) {
    const OrtApi *api;
    int64_t shape[2] = {1, WS_TEXT_TOKENS};
    const char *names[2] = {"input_ids", "attention_mask"};
    OrtValue *values[2] = {NULL, NULL};
    OrtStatus *status;
    int result;

    if (session == NULL || input_ids == NULL || attention_mask == NULL || embedding == NULL ||
        input_ids_count != WS_TEXT_TOKENS || attention_mask_count != WS_TEXT_TOKENS ||
        embedding_count != WS_EMBEDDING_SIZE)
        return session == NULL ? WS_ONNX_INVALID_ARGUMENT :
               session_fail(session, WS_ONNX_INVALID_ARGUMENT, "text inputs must be int64 [1,77] and output capacity 512");
    if (session->kind != WS_ONNX_SESSION_TEXT)
        return session_fail(session, WS_ONNX_WRONG_SESSION_KIND, "text inference requires a text session");
    if (session->any_text_length) {
        /* Eight-token steps keep vectors bit-identical to the padded input. */
        size_t used = WS_TEXT_TOKENS;
        while (used > 1 && attention_mask[used - 1] == 0) --used;
        used = (used + 7) / 8 * 8;
        if (used < WS_TEXT_TOKENS) shape[1] = (int64_t)used;
        input_ids_count = attention_mask_count = (size_t)shape[1];
    }

    api = session->runtime->api;
    status = api->CreateTensorWithDataAsOrtValue(session->cpu_memory, (void *)input_ids,
                                                  input_ids_count * sizeof(int64_t), shape, 2,
                                                  ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &values[0]);
    if (status != NULL) {
        result = session_ort_status(session, status, "failed to create input_ids tensor");
        goto done;
    }
    status = api->CreateTensorWithDataAsOrtValue(session->cpu_memory, (void *)attention_mask,
                                                  attention_mask_count * sizeof(int64_t), shape, 2,
                                                  ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &values[1]);
    if (status != NULL) {
        result = session_ort_status(session, status, "failed to create attention_mask tensor");
        goto done;
    }
    result = run_values(session, names, values, 2, embedding);

done:
    if (values[1] != NULL) api->ReleaseValue(values[1]);
    if (values[0] != NULL) api->ReleaseValue(values[0]);
    if (result == WS_ONNX_OK) session_set_error(session, "");
    return result;
}
