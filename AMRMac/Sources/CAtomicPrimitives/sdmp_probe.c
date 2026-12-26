#include "include/amr_atomics.h"
#include <fcntl.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#define AMR_SDMP_MAGIC   0x53444D50u /* 'SDMP' LE */
#define AMR_SDMP_VERSION 1u

enum {
    AMR_SDMP_DTYPE_FLOAT32 = 1,
    AMR_SDMP_DTYPE_FLOAT64 = 2,
    AMR_SDMP_DTYPE_INT32   = 3,
    AMR_SDMP_DTYPE_DOP32   = 4,
    AMR_SDMP_DTYPE_DSD_U32 = 5
};

typedef struct __attribute__((aligned(8))) {
    uint32_t magic;
    uint32_t version;
    uint32_t sample_rate;
    uint16_t channels;
    uint16_t dtype_code;
    uint64_t capacity_frames;
    uint64_t write_frame_cursor;
    uint64_t stream_generation;
    uint8_t  reserved[24];
} amr_sdmp_header_t;

_Static_assert(sizeof(amr_sdmp_header_t) == 64, "SDMP v1 header must be 64 bytes");

typedef struct {
    int                fd;
    size_t             mapped_bytes;
    size_t             frame_bytes;
    amr_sdmp_header_t *hdr;
    uint8_t           *ring;
    uint32_t           last_rate;
    uint16_t           last_dtype;
} amr_sdmp_slot_t;

#define AMR_SDMP_MAX_SLOTS 4

static int g_amr_sdmp_enabled = 0;
static amr_sdmp_slot_t g_amr_sdmp_slots[AMR_SDMP_MAX_SLOTS];

static void amr_sdmp_open_slot(
    int slot,
    const char *shm_name,
    uint32_t init_rate,
    uint16_t dtype_code,
    uint64_t capacity_frames
) {
    if (slot < 0 || slot >= AMR_SDMP_MAX_SLOTS) return;
    amr_sdmp_slot_t *s = &g_amr_sdmp_slots[slot];
    memset(s, 0, sizeof(*s));
    s->fd = -1;

    size_t sample_bytes = (dtype_code == AMR_SDMP_DTYPE_FLOAT64) ? 8u : 4u;
    s->frame_bytes = sample_bytes * 2u;
    s->mapped_bytes = sizeof(amr_sdmp_header_t) + (size_t)capacity_frames * s->frame_bytes;

    shm_unlink(shm_name);
    int fd = shm_open(shm_name, O_CREAT | O_RDWR, 0666);
    if (fd < 0) return;
    if (ftruncate(fd, (off_t)s->mapped_bytes) != 0) {
        close(fd);
        return;
    }
    void *ptr = mmap(NULL, s->mapped_bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (ptr == MAP_FAILED) {
        close(fd);
        return;
    }
    memset(ptr, 0, s->mapped_bytes);
    (void)mlock(ptr, s->mapped_bytes);

    s->fd = fd;
    s->hdr = (amr_sdmp_header_t *)ptr;
    s->ring = (uint8_t *)ptr + sizeof(amr_sdmp_header_t);
    s->last_rate = init_rate;
    s->last_dtype = dtype_code;

    s->hdr->magic = AMR_SDMP_MAGIC;
    s->hdr->version = AMR_SDMP_VERSION;
    s->hdr->sample_rate = init_rate;
    s->hdr->channels = 2u;
    s->hdr->dtype_code = dtype_code;
    s->hdr->capacity_frames = capacity_frames;
    __atomic_store_n(&s->hdr->write_frame_cursor, 0ULL, __ATOMIC_RELAXED);
    __atomic_store_n(&s->hdr->stream_generation, 1ULL, __ATOMIC_RELEASE);
}

__attribute__((constructor))
static void amr_sdmp_init_ctor(void) {
    const char *env = getenv("AMR_SDMP_PROBES");
    if (!env || env[0] != '1') {
        g_amr_sdmp_enabled = 0;
        return;
    }
    amr_sdmp_open_slot(0, "/sdm_probe_amr_raw_tap", 96000u,  AMR_SDMP_DTYPE_FLOAT32, 1048576ULL);
    amr_sdmp_open_slot(1, "/sdm_probe_amr_tap_in",  96000u,  AMR_SDMP_DTYPE_FLOAT32, 1048576ULL);
    amr_sdmp_open_slot(2, "/sdm_probe_amr_os_f64",  768000u, AMR_SDMP_DTYPE_FLOAT64, 2097152ULL);
    amr_sdmp_open_slot(3, "/sdm_probe_amr_hal_out", 768000u, AMR_SDMP_DTYPE_INT32,   2097152ULL);
    g_amr_sdmp_enabled = 1;
}

static inline amr_sdmp_slot_t *amr_sdmp_prepare_slot(int slot, uint32_t sample_rate, uint16_t dtype_code) {
    if (__builtin_expect(!g_amr_sdmp_enabled, 1)) return NULL;
    if (slot < 0 || slot >= AMR_SDMP_MAX_SLOTS) return NULL;
    amr_sdmp_slot_t *s = &g_amr_sdmp_slots[slot];
    if (!s->hdr) return NULL;
    if ((sample_rate > 0 && s->last_rate != sample_rate) || (dtype_code > 0 && s->last_dtype != dtype_code)) {
        if (sample_rate > 0) {
            s->last_rate = sample_rate;
            s->hdr->sample_rate = sample_rate;
        }
        if (dtype_code > 0) {
            s->last_dtype = dtype_code;
            s->hdr->dtype_code = dtype_code;
        }
        __atomic_fetch_add(&s->hdr->stream_generation, 1ULL, __ATOMIC_RELEASE);
    }
    return s;
}

void amr_sdmp_push_planar_f32(
    int slot,
    uint32_t sample_rate,
    const float *left,
    const float *right,
    int frames
) {
    if (__builtin_expect(!g_amr_sdmp_enabled, 1)) return;
    if (frames <= 0 || !left || !right) return;
    amr_sdmp_slot_t *s = amr_sdmp_prepare_slot(slot, sample_rate, AMR_SDMP_DTYPE_FLOAT32);
    if (!s) return;

    uint64_t cap = s->hdr->capacity_frames;
    uint64_t cur = __atomic_load_n(&s->hdr->write_frame_cursor, __ATOMIC_RELAXED);
    float *dst = (float *)s->ring;
    uint64_t n = (uint64_t)frames;
    for (uint64_t i = 0; i < n; i++) {
        uint64_t pos = ((cur + i) % cap) * 2ULL;
        dst[pos]     = left[i];
        dst[pos + 1] = right[i];
    }
    __atomic_store_n(&s->hdr->write_frame_cursor, cur + n, __ATOMIC_RELEASE);
}

void amr_sdmp_push_interleaved_f32(
    int slot,
    uint32_t sample_rate,
    const float *interleaved,
    int channels,
    int frames
) {
    if (__builtin_expect(!g_amr_sdmp_enabled, 1)) return;
    if (frames <= 0 || channels <= 0 || !interleaved) return;
    amr_sdmp_slot_t *s = amr_sdmp_prepare_slot(slot, sample_rate, AMR_SDMP_DTYPE_FLOAT32);
    if (!s) return;

    uint64_t cap = s->hdr->capacity_frames;
    uint64_t cur = __atomic_load_n(&s->hdr->write_frame_cursor, __ATOMIC_RELAXED);
    uint64_t n = (uint64_t)frames;
    if (channels == 2) {
        uint64_t idx = cur % cap;
        uint64_t first = (n < (cap - idx)) ? n : (cap - idx);
        memcpy(s->ring + idx * 8ULL, interleaved, (size_t)(first * 8ULL));
        uint64_t rem = n - first;
        if (rem > 0) {
            memcpy(s->ring, interleaved + first * 2ULL, (size_t)(rem * 8ULL));
        }
    } else {
        float *dst = (float *)s->ring;
        for (uint64_t i = 0; i < n; i++) {
            uint64_t pos = ((cur + i) % cap) * 2ULL;
            float l = interleaved[i * (uint64_t)channels];
            float r = (channels > 1) ? interleaved[i * (uint64_t)channels + 1ULL] : l;
            dst[pos]     = l;
            dst[pos + 1] = r;
        }
    }
    __atomic_store_n(&s->hdr->write_frame_cursor, cur + n, __ATOMIC_RELEASE);
}

void amr_sdmp_push_planar_f64(
    int slot,
    uint32_t sample_rate,
    const double *left,
    const double *right,
    int frames
) {
    if (__builtin_expect(!g_amr_sdmp_enabled, 1)) return;
    if (frames <= 0 || !left || !right) return;
    amr_sdmp_slot_t *s = amr_sdmp_prepare_slot(slot, sample_rate, AMR_SDMP_DTYPE_FLOAT64);
    if (!s) return;

    uint64_t cap = s->hdr->capacity_frames;
    uint64_t cur = __atomic_load_n(&s->hdr->write_frame_cursor, __ATOMIC_RELAXED);
    double *dst = (double *)s->ring;
    uint64_t n = (uint64_t)frames;
    for (uint64_t i = 0; i < n; i++) {
        uint64_t pos = ((cur + i) % cap) * 2ULL;
        dst[pos]     = left[i];
        dst[pos + 1] = right[i];
    }
    __atomic_store_n(&s->hdr->write_frame_cursor, cur + n, __ATOMIC_RELEASE);
}

void amr_sdmp_push_interleaved_i32(
    int slot,
    uint32_t sample_rate,
    int is_dop,
    const int32_t *interleaved_lr,
    int frames
) {
    if (__builtin_expect(!g_amr_sdmp_enabled, 1)) return;
    if (frames <= 0 || !interleaved_lr) return;
    uint16_t dtype = is_dop ? AMR_SDMP_DTYPE_DOP32 : AMR_SDMP_DTYPE_INT32;
    amr_sdmp_slot_t *s = amr_sdmp_prepare_slot(slot, sample_rate, dtype);
    if (!s) return;

    uint64_t cap = s->hdr->capacity_frames;
    uint64_t cur = __atomic_load_n(&s->hdr->write_frame_cursor, __ATOMIC_RELAXED);
    uint64_t idx = cur % cap;
    uint64_t n = (uint64_t)frames;
    uint64_t first = (n < (cap - idx)) ? n : (cap - idx);
    memcpy(s->ring + idx * 8ULL, interleaved_lr, (size_t)(first * 8ULL));
    uint64_t rem = n - first;
    if (rem > 0) {
        memcpy(s->ring, interleaved_lr + first * 2ULL, (size_t)(rem * 8ULL));
    }
    __atomic_store_n(&s->hdr->write_frame_cursor, cur + n, __ATOMIC_RELEASE);
}
