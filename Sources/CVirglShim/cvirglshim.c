#include "cvirglshim.h"

#include <dlfcn.h>
#include <stdbool.h>
#include <stdio.h>

// virglrenderer.h, callbacks version 3 (the fields after write_context_fence
// are not read for this version).
struct virgl_callbacks {
    int version;
    void (*write_fence)(void *cookie, uint32_t fence);
    void *create_gl_context;
    void *destroy_gl_context;
    void *make_current;
    void *get_drm_fd;
    void (*write_context_fence)(void *cookie, uint32_t ctx_id, uint32_t ring_idx, uint64_t fence_id);
    void *get_server_fd;
    void *get_egl_display;
};

struct virgl_blob_args {
    uint32_t res_handle;
    uint32_t ctx_id;
    uint32_t blob_mem;
    uint32_t blob_flags;
    uint64_t blob_id;
    uint64_t size;
    const struct iovec *iovecs;
    uint32_t num_iovs;
};

enum {
    VIRGL_RENDERER_THREAD_SYNC = 2,
    VIRGL_RENDERER_VENUS = 1 << 6,
    VIRGL_RENDERER_NO_VIRGL = 1 << 7,
    VIRGL_RENDERER_ASYNC_FENCE_CB = 1 << 8,
};

static struct {
    void *handle;
    int (*init)(void *, int, struct virgl_callbacks *);
    void (*get_cap_set)(uint32_t, uint32_t *, uint32_t *);
    void (*fill_caps)(uint32_t, uint32_t, void *);
    int (*context_create_with_flags)(uint32_t, uint32_t, uint32_t, const char *);
    void (*context_destroy)(uint32_t);
    int (*submit_cmd)(void *, int, int);
    int (*context_create_fence)(uint32_t, uint32_t, uint32_t, uint64_t);
    void (*ctx_attach_resource)(int, int);
    void (*ctx_detach_resource)(int, int);
    int (*resource_create_blob)(const struct virgl_blob_args *);
    int (*resource_get_map_ptr)(uint32_t, uint64_t *);
    int (*resource_get_map_info)(uint32_t, uint32_t *);
    void (*resource_unref)(uint32_t);
} lib;

static hv_virgl_fence_fn fence_callback;

static void write_fence(void *cookie, uint32_t fence) {
    (void)cookie;
    (void)fence; // context 0 fences are not used: Venus has no virgl context
}

static void write_context_fence(void *cookie, uint32_t ctx_id, uint32_t ring_idx, uint64_t fence_id) {
    if (fence_callback) fence_callback(cookie, ctx_id, ring_idx, fence_id);
}

static struct virgl_callbacks callbacks = {
    .version = 3,
    .write_fence = write_fence,
    .write_context_fence = write_context_fence,
};

#define LOOKUP(field, name, required)                                                   \
    do {                                                                                \
        *(void **)&lib.field = dlsym(handle, name);                                     \
        if (!lib.field && (required)) {                                                 \
            snprintf(error, error_size, "%s has no %s", path, name);                    \
            return -1;                                                                  \
        }                                                                               \
    } while (0)

int hv_virgl_open(const char *path, char *error, size_t error_size) {
    if (lib.handle) return 0;
    void *handle = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!handle) {
        const char *reason = dlerror();
        snprintf(error, error_size, "%s", reason ? reason : "dlopen failed");
        return -1;
    }
    LOOKUP(init, "virgl_renderer_init", true);
    LOOKUP(get_cap_set, "virgl_renderer_get_cap_set", true);
    LOOKUP(fill_caps, "virgl_renderer_fill_caps", true);
    LOOKUP(context_create_with_flags, "virgl_renderer_context_create_with_flags", true);
    LOOKUP(context_destroy, "virgl_renderer_context_destroy", true);
    LOOKUP(submit_cmd, "virgl_renderer_submit_cmd", true);
    LOOKUP(context_create_fence, "virgl_renderer_context_create_fence", true);
    LOOKUP(ctx_attach_resource, "virgl_renderer_ctx_attach_resource", true);
    LOOKUP(ctx_detach_resource, "virgl_renderer_ctx_detach_resource", true);
    LOOKUP(resource_create_blob, "virgl_renderer_resource_create_blob", true);
    LOOKUP(resource_get_map_ptr, "virgl_renderer_resource_get_map_ptr", false);
    LOOKUP(resource_get_map_info, "virgl_renderer_resource_get_map_info", true);
    LOOKUP(resource_unref, "virgl_renderer_resource_unref", true);
    lib.handle = handle;
    return 0;
}

int hv_virgl_init(void *cookie, hv_virgl_fence_fn fence) {
    fence_callback = fence;
    int flags = VIRGL_RENDERER_VENUS | VIRGL_RENDERER_NO_VIRGL | VIRGL_RENDERER_THREAD_SYNC
        | VIRGL_RENDERER_ASYNC_FENCE_CB;
    return lib.init(cookie, flags, &callbacks);
}

void hv_virgl_get_cap_set(uint32_t set, uint32_t *max_version, uint32_t *max_size) {
    lib.get_cap_set(set, max_version, max_size);
}

void hv_virgl_fill_caps(uint32_t set, uint32_t version, void *caps) { lib.fill_caps(set, version, caps); }

int hv_virgl_context_create(uint32_t ctx_id, uint32_t ctx_flags, uint32_t name_length, const char *name) {
    return lib.context_create_with_flags(ctx_id, ctx_flags, name_length, name);
}

void hv_virgl_context_destroy(uint32_t ctx_id) { lib.context_destroy(ctx_id); }

int hv_virgl_submit(void *commands, uint32_t ctx_id, int dwords) {
    return lib.submit_cmd(commands, (int)ctx_id, dwords);
}

int hv_virgl_context_fence(uint32_t ctx_id, uint32_t flags, uint32_t ring_idx, uint64_t fence_id) {
    return lib.context_create_fence(ctx_id, flags, ring_idx, fence_id);
}

void hv_virgl_attach(uint32_t ctx_id, uint32_t resource) { lib.ctx_attach_resource((int)ctx_id, (int)resource); }
void hv_virgl_detach(uint32_t ctx_id, uint32_t resource) { lib.ctx_detach_resource((int)ctx_id, (int)resource); }

int hv_virgl_create_blob(uint32_t resource, uint32_t ctx_id, uint32_t blob_mem, uint32_t blob_flags,
                         uint64_t blob_id, uint64_t size, const struct iovec *iovecs, uint32_t iovec_count) {
    struct virgl_blob_args args = {
        .res_handle = resource,
        .ctx_id = ctx_id,
        .blob_mem = blob_mem,
        .blob_flags = blob_flags,
        .blob_id = blob_id,
        .size = size,
        .iovecs = iovecs,
        .num_iovs = iovec_count,
    };
    return lib.resource_create_blob(&args);
}

int hv_virgl_map_pointer(uint32_t resource, uint64_t *pointer) {
    if (!lib.resource_get_map_ptr) return -38;
    return lib.resource_get_map_ptr(resource, pointer);
}

int hv_virgl_map_info(uint32_t resource, uint32_t *map_info) { return lib.resource_get_map_info(resource, map_info); }

void hv_virgl_unref(uint32_t resource) { lib.resource_unref(resource); }
