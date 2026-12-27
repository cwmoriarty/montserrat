#define _DEFAULT_SOURCE
#define _POSIX_C_SOURCE 200809L

#include "cowfs_internal.h"
#include <fcntl.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <unistd.h>

#ifdef __APPLE__
#include <sys/disk.h>
#endif

static uint32_t g_crc32c_table[256];
static pthread_once_t g_crc32c_once = PTHREAD_ONCE_INIT;

static void init_crc32c_table(void) {
    for (uint32_t i = 0; i < 256U; i++) {
        uint32_t crc = i;
        for (int b = 0; b < 8; b++) {
            crc = (crc & 1U) ? ((crc >> 1) ^ 0x82F63B78U) : (crc >> 1);
        }
        g_crc32c_table[i] = crc;
    }
}

uint32_t cowfs_crc32c(uint32_t crc, const void *buf, size_t len) {
    pthread_once(&g_crc32c_once, init_crc32c_table);
    const uint8_t *p = (const uint8_t *)buf;
    for (size_t i = 0; i < len; i++) {
        crc = g_crc32c_table[(crc ^ p[i]) & 0xFFU] ^ (crc >> 8);
    }
    return crc;
}

int cowfs_open_device_fd(const char *path, int read_only, int *out_fd, uint64_t *out_size, uint32_t *out_align) {
    int flags = read_only ? O_RDONLY : O_RDWR;
    int fd = open(path, flags);
    if (fd < 0) return -errno;

    struct stat st;
    if (fstat(fd, &st) != 0) {
        int err = -errno;
        close(fd);
        return err;
    }

    uint64_t sz = 0;
    uint32_t align = 1U;
    if (S_ISREG(st.st_mode)) {
        sz = (uint64_t)st.st_size;
    } else {
        align = 4096U;
#ifdef __APPLE__
        uint32_t bsz = 0;
        uint64_t bcnt = 0;
        if (ioctl(fd, DKIOCGETBLOCKSIZE, &bsz) == 0 && bsz >= 512U) {
            align = (bsz < 4096U) ? 4096U : bsz;
            if (ioctl(fd, DKIOCGETBLOCKCOUNT, &bcnt) == 0) {
                sz = bcnt * (uint64_t)bsz;
            }
        }
#endif
        if (sz == 0) {
            off_t end = lseek(fd, 0, SEEK_END);
            if (end > 0) sz = (uint64_t)end;
        }
    }

    *out_fd = fd;
    *out_size = sz;
    *out_align = align;
    return 0;
}
