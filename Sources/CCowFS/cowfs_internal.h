#ifndef MONTSERRAT_COWFS_INTERNAL_H
#define MONTSERRAT_COWFS_INTERNAL_H

#ifndef __STDC_WANT_LIB_EXT1__
#define __STDC_WANT_LIB_EXT1__ 1
#endif

#include "include/cowfs_bridge.h"
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>

static inline void cowfs_secure_zero(void *ptr, size_t len) {
    if (!ptr || len == 0) return;
#if defined(__APPLE__) || defined(__STDC_LIB_EXT1__)
    (void)memset_s(ptr, len, 0, len);
#else
    volatile uint8_t *p = (volatile uint8_t *)ptr;
    while (len--) {
        *p++ = 0;
    }
#endif
}

typedef struct {
    int      fd;
    int      read_only;
    uint32_t align;
    uint64_t size;
} cowfs_fd_backend_t;

int cowfs_open_device_fd(const char *path, int read_only, int *out_fd, uint64_t *out_size, uint32_t *out_align);

static inline uint16_t cfs_le16(const void *p) {
    const uint8_t *b = (const uint8_t *)p;
    return (uint16_t)b[0] | ((uint16_t)b[1] << 8);
}
static inline uint32_t cfs_le32(const void *p) {
    const uint8_t *b = (const uint8_t *)p;
    return (uint32_t)b[0] | ((uint32_t)b[1] << 8) | ((uint32_t)b[2] << 16) | ((uint32_t)b[3] << 24);
}
static inline uint64_t cfs_le64(const void *p) {
    const uint8_t *b = (const uint8_t *)p;
    return (uint64_t)cfs_le32(b) | ((uint64_t)cfs_le32(b + 4) << 32);
}
static inline void cfs_put_le16(void *p, uint16_t v) {
    uint8_t *b = (uint8_t *)p;
    b[0] = (uint8_t)(v & 0xFFU);
    b[1] = (uint8_t)(v >> 8);
}
static inline void cfs_put_le32(void *p, uint32_t v) {
    uint8_t *b = (uint8_t *)p;
    b[0] = (uint8_t)(v & 0xFFU);
    b[1] = (uint8_t)((v >> 8) & 0xFFU);
    b[2] = (uint8_t)((v >> 16) & 0xFFU);
    b[3] = (uint8_t)((v >> 24) & 0xFFU);
}
static inline void cfs_put_le64(void *p, uint64_t v) {
    cfs_put_le32(p, (uint32_t)(v & 0xFFFFFFFFULL));
    cfs_put_le32((uint8_t *)p + 4, (uint32_t)(v >> 32));
}

static inline uint16_t cfs_be16(const void *p) {
    const uint8_t *b = (const uint8_t *)p;
    return ((uint16_t)b[0] << 8) | (uint16_t)b[1];
}
static inline uint32_t cfs_be32(const void *p) {
    const uint8_t *b = (const uint8_t *)p;
    return ((uint32_t)b[0] << 24) | ((uint32_t)b[1] << 16) | ((uint32_t)b[2] << 8) | (uint32_t)b[3];
}
static inline uint64_t cfs_be64(const void *p) {
    const uint8_t *b = (const uint8_t *)p;
    return ((uint64_t)cfs_be32(b) << 32) | (uint64_t)cfs_be32(b + 4);
}
static inline void cfs_put_be16(void *p, uint16_t v) {
    uint8_t *b = (uint8_t *)p;
    b[0] = (uint8_t)(v >> 8);
    b[1] = (uint8_t)(v & 0xFFU);
}
static inline void cfs_put_be32(void *p, uint32_t v) {
    uint8_t *b = (uint8_t *)p;
    b[0] = (uint8_t)((v >> 24) & 0xFFU);
    b[1] = (uint8_t)((v >> 16) & 0xFFU);
    b[2] = (uint8_t)((v >> 8) & 0xFFU);
    b[3] = (uint8_t)(v & 0xFFU);
}
static inline void cfs_put_be64(void *p, uint64_t v) {
    cfs_put_be32(p, (uint32_t)(v >> 32));
    cfs_put_be32((uint8_t *)p + 4, (uint32_t)(v & 0xFFFFFFFFULL));
}

#endif /* MONTSERRAT_COWFS_INTERNAL_H */
