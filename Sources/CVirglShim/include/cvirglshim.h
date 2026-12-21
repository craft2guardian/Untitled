// A thin loader for virglrenderer (built by scripts/build-venus-deps.sh).
// The library is opened at run time with dlopen, so the app builds and runs
// without it; only the gpu-venus device needs it. Signatures follow
// virglrenderer.h of the krunkit fork (tag 0.10.4e-krunkit).
#ifndef CVIRGLSHIM_H
#define CVIRGLSHIM_H

#include <stddef.h>
#include <stdint.h>
#include <sys/uio.h>

typedef void (*hv_virgl_fence_fn)(void *cookie, uint32_t ctx_id, uint32_t ring_idx, uint64_t fence_id);

/// Opens the library and looks up every function. Returns 0, or -1 with a
/// message in `error`. Safe to call again after success (no-op).
int hv_virgl_open(const char *path, char *error, size_t error_size);

/// virgl_renderer_init with Venus only (no virgl/GL), fences reported
/// through `fence` from virglrenderer's own threads. Returns its result.
int hv_virgl_init(void *cookie, hv_virgl_fence_fn fence);

void hv_virgl_get_cap_set(uint32_t set, uint32_t *max_version, uint32_t *max_size);
void hv_virgl_fill_caps(uint32_t set, uint32_t version, void *caps);
int hv_virgl_context_create(uint32_t ctx_id, uint32_t ctx_flags, uint32_t name_length, const char *name);
void hv_virgl_context_destroy(uint32_t ctx_id);
int hv_virgl_submit(void *commands, uint32_t ctx_id, int dwords);
int hv_virgl_context_fence(uint32_t ctx_id, uint32_t flags, uint32_t ring_idx, uint64_t fence_id);
void hv_virgl_attach(uint32_t ctx_id, uint32_t resource);
void hv_virgl_detach(uint32_t ctx_id, uint32_t resource);
int hv_virgl_create_blob(uint32_t resource, uint32_t ctx_id, uint32_t blob_mem, uint32_t blob_flags,
                         uint64_t blob_id, uint64_t size, const struct iovec *iovecs, uint32_t iovec_count);
/// The host address of a blob's memory (macOS builds of the fork only).
/// Returns -38 (ENOSYS) when the library has no such function.
int hv_virgl_map_pointer(uint32_t resource, uint64_t *pointer);
int hv_virgl_map_info(uint32_t resource, uint32_t *map_info);
void hv_virgl_unref(uint32_t resource);

#endif
