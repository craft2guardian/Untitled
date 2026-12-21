// Stage 4 host check: start virglrenderer with Venus only (no GL), on
// MoltenVK, and read the Venus capability set the guest driver would get.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <virgl/virglrenderer.h>

#define CAPSET_VENUS 4

static void write_fence(void *cookie, uint32_t fence) { (void)cookie; (void)fence; }

int main(void) {
    struct virgl_renderer_callbacks cb;
    memset(&cb, 0, sizeof cb);
    cb.version = 1;
    cb.write_fence = write_fence;
    int flags = VIRGL_RENDERER_VENUS | VIRGL_RENDERER_NO_VIRGL | VIRGL_RENDERER_THREAD_SYNC;
    int rc = virgl_renderer_init(NULL, flags, &cb);
    printf("virgl_renderer_init(VENUS|NO_VIRGL|THREAD_SYNC) = %d\n", rc);
    if (rc) return 1;

    uint32_t max_ver = 0, max_size = 0;
    virgl_renderer_get_cap_set(CAPSET_VENUS, &max_ver, &max_size);
    printf("venus capset: max version %u, size %u bytes\n", max_ver, max_size);
    if (!max_size) return 2;

    uint8_t *caps = calloc(1, max_size);
    virgl_renderer_fill_caps(CAPSET_VENUS, max_ver, caps);
    printf("caps (first 64 bytes):");
    for (uint32_t i = 0; i < max_size && i < 64; i++) printf("%s%02x", i % 16 ? " " : "\n  ", caps[i]);
    printf("\n");

    // A Venus context, as the guest driver would create one.
    rc = virgl_renderer_context_create_with_flags(1, CAPSET_VENUS, 5, "probe");
    printf("context_create_with_flags(venus) = %d\n", rc);
    if (!rc) virgl_renderer_context_destroy(1);
    virgl_renderer_cleanup(NULL);
    free(caps);
    return rc ? 3 : 0;
}
