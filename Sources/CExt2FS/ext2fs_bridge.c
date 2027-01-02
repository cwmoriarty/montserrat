#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/stat.h>
#include <pthread.h>

#include <ext2fs/ext2fs.h>
#include <ext2fs/ext2_io.h>
#include "ext2fs_bridge.h"

typedef struct {
    void *io_ctx;
    uint32_t phys_block_size;
    ext4_io_read_fn read_fn;
    ext4_io_write_fn write_fn;
    ext4_io_flush_fn flush_fn;
} ext4_io_backend_t;

#define EXT4_READ_CACHE_SLOTS 8

typedef struct {
    ext2_ino_t ino;
    ext2_file_t file;
    uint64_t last_used;
    uint64_t current_pos;
} ext4_cached_read_t;

struct ext4_context {
    ext2_filsys fs;
    int read_only;
    pthread_mutex_t lock;
    ext4_io_backend_t *io_backend;
    ext2_ino_t cached_write_ino;
    ext2_file_t cached_write_file;
    ext4_cached_read_t read_cache[EXT4_READ_CACHE_SLOTS];
    uint64_t read_cache_clock;
};

static int init_recursive_mutex(pthread_mutex_t *mutex) {
    pthread_mutexattr_t attr;
    if (pthread_mutexattr_init(&attr) != 0) {
        return pthread_mutex_init(mutex, NULL);
    }
    pthread_mutexattr_settype(&attr, PTHREAD_MUTEX_RECURSIVE);
    int rc = pthread_mutex_init(mutex, &attr);
    pthread_mutexattr_destroy(&attr);
    return rc;
}

static int is_valid_entry_name(const char *name) {
    if (!name || name[0] == '\0') return 0;
    if (strcmp(name, ".") == 0 || strcmp(name, "..") == 0) return 0;
    if (strchr(name, '/') != NULL) return 0;
    return 1;
}

static void close_cached_read_slot_locked(ext4_cached_read_t *slot) {
    if (slot && slot->file) {
        ext2fs_file_close(slot->file);
        slot->file = NULL;
        slot->ino = 0;
        slot->last_used = 0;
        slot->current_pos = 0;
    }
}

static void invalidate_cached_read_file_locked(ext4_context_t *ctx, ext2_ino_t ino) {
    if (!ctx || ino == 0) return;
    for (int i = 0; i < EXT4_READ_CACHE_SLOTS; i++) {
        if (ctx->read_cache[i].file && ctx->read_cache[i].ino == ino) {
            close_cached_read_slot_locked(&ctx->read_cache[i]);
        }
    }
}

static void close_all_cached_read_files_locked(ext4_context_t *ctx) {
    if (!ctx) return;
    for (int i = 0; i < EXT4_READ_CACHE_SLOTS; i++) {
        close_cached_read_slot_locked(&ctx->read_cache[i]);
    }
}

static void close_cached_write_file_locked(ext4_context_t *ctx) {
    if (ctx && ctx->cached_write_file) {
        ext2_ino_t dirty_ino = ctx->cached_write_ino;
        ext2fs_file_close(ctx->cached_write_file);
        ctx->cached_write_file = NULL;
        ctx->cached_write_ino = 0;
        invalidate_cached_read_file_locked(ctx, dirty_ino);
    }
}

static void flush_cached_write_file_locked(ext4_context_t *ctx, uint64_t ino) {
    if (ctx && ctx->cached_write_file && (ino == 0 || ctx->cached_write_ino == (ext2_ino_t)ino)) {
        ext2fs_file_flush(ctx->cached_write_file);
        invalidate_cached_read_file_locked(ctx, ctx->cached_write_ino);
    }
}

static pthread_mutex_t g_pending_io_lock = PTHREAD_MUTEX_INITIALIZER;
static ext4_io_backend_t *g_pending_io_backend = NULL;
static struct struct_io_manager g_callback_io_manager;

static errcode_t cb_io_open(const char *name, int flags, io_channel *channel) {
    (void)flags;
    if (!channel || !g_pending_io_backend) {
        return EINVAL;
    }
    io_channel io = (io_channel)calloc(1, sizeof(struct struct_io_channel));
    if (!io) {
        return ENOMEM;
    }
    io->magic = EXT2_ET_MAGIC_IO_CHANNEL;
    io->manager = &g_callback_io_manager;
    io->name = strdup(name ? name : "fskit-resource");
    io->block_size = 1024;
    io->refcount = 1;
    io->private_data = g_pending_io_backend;
    *channel = io;
    return 0;
}

static errcode_t cb_io_close(io_channel channel) {
    if (!channel) return 0;
    if (--channel->refcount > 0) return 0;
    free(channel->name);
    free(channel);
    return 0;
}

static errcode_t cb_io_set_blksize(io_channel channel, int blksize) {
    if (!channel || blksize <= 0) return EINVAL;
    channel->block_size = blksize;
    return 0;
}

static errcode_t cb_io_rw_bytes(ext4_io_backend_t *backend, uint64_t offset, size_t bytes, void *data, int is_write) {
    if (!backend || (!is_write && !backend->read_fn) || (is_write && !backend->write_fn)) {
        return EIO;
    }
    if (bytes == 0) return 0;

    uint32_t pbs = backend->phys_block_size > 1 ? backend->phys_block_size : 1;
    if (pbs == 1 || ((offset % pbs) == 0 && (bytes % pbs) == 0)) {
        size_t done = 0;
        int rc = is_write
            ? backend->write_fn(backend->io_ctx, offset, bytes, data, &done)
            : backend->read_fn(backend->io_ctx, offset, bytes, data, &done);
        return (rc == 0 && done == bytes) ? 0 : EIO;
    }

    uint64_t aligned_start = (offset / pbs) * pbs;
    uint64_t end = offset + bytes;
    uint64_t aligned_end = ((end + pbs - 1) / pbs) * pbs;
    size_t aligned_len = (size_t)(aligned_end - aligned_start);
    uint8_t stack_buf[8192];
    uint8_t *heap_buf = NULL;
    uint8_t *bounce = (aligned_len <= sizeof(stack_buf)) ? stack_buf : (heap_buf = (uint8_t *)malloc(aligned_len));
    if (!bounce) return ENOMEM;

    size_t got = 0;
    int rc = backend->read_fn(backend->io_ctx, aligned_start, aligned_len, bounce, &got);
    if (rc != 0 || got < (size_t)(end - aligned_start)) {
        free(heap_buf);
        return EIO;
    }

    size_t inner_off = (size_t)(offset - aligned_start);
    if (!is_write) {
        memcpy(data, bounce + inner_off, bytes);
    } else {
        memcpy(bounce + inner_off, data, bytes);
        size_t put = 0;
        rc = backend->write_fn(backend->io_ctx, aligned_start, aligned_len, bounce, &put);
        if (rc != 0 || put != aligned_len) {
            free(heap_buf);
            return EIO;
        }
    }
    free(heap_buf);
    return 0;
}

static errcode_t cb_io_read_blk64(io_channel channel, unsigned long long block, int count, void *data) {
    if (!channel || !channel->private_data || !data) return EINVAL;
    size_t bytes = (count < 0) ? (size_t)(-count) : (size_t)count * (size_t)channel->block_size;
    uint64_t offset = (uint64_t)block * (uint64_t)channel->block_size;
    return cb_io_rw_bytes((ext4_io_backend_t *)channel->private_data, offset, bytes, data, 0);
}

static errcode_t cb_io_write_blk64(io_channel channel, unsigned long long block, int count, const void *data) {
    if (!channel || !channel->private_data || !data) return EINVAL;
    size_t bytes = (count < 0) ? (size_t)(-count) : (size_t)count * (size_t)channel->block_size;
    uint64_t offset = (uint64_t)block * (uint64_t)channel->block_size;
    return cb_io_rw_bytes((ext4_io_backend_t *)channel->private_data, offset, bytes, (void *)data, 1);
}

static errcode_t cb_io_read_blk(io_channel channel, unsigned long block, int count, void *data) {
    return cb_io_read_blk64(channel, (unsigned long long)block, count, data);
}

static errcode_t cb_io_write_blk(io_channel channel, unsigned long block, int count, const void *data) {
    return cb_io_write_blk64(channel, (unsigned long long)block, count, data);
}

static errcode_t cb_io_flush(io_channel channel) {
    if (!channel || !channel->private_data) return 0;
    ext4_io_backend_t *backend = (ext4_io_backend_t *)channel->private_data;
    if (backend->flush_fn) {
        return backend->flush_fn(backend->io_ctx) == 0 ? 0 : EIO;
    }
    return 0;
}

static struct struct_io_manager g_callback_io_manager = {
    .magic = EXT2_ET_MAGIC_IO_MANAGER,
    .name = "Montserrat Callback I/O Manager",
    .open = cb_io_open,
    .close = cb_io_close,
    .set_blksize = cb_io_set_blksize,
    .read_blk = cb_io_read_blk,
    .write_blk = cb_io_write_blk,
    .flush = cb_io_flush,
    .read_blk64 = cb_io_read_blk64,
    .write_blk64 = cb_io_write_blk64
};

static int finish_mount_setup(ext4_context_t *ctx) {
    if (!ctx->read_only) {
        errcode_t bmerr = ext2fs_read_inode_bitmap(ctx->fs);
        if (!bmerr) {
            bmerr = ext2fs_read_block_bitmap(ctx->fs);
        }
        if (bmerr) {
            ctx->read_only = 1;
        }
    }
    return 0;
}

int ext4_bridge_mount(const char *device_path, int read_only, ext4_context_t **out_ctx) {
    if (!device_path || !out_ctx) {
        return -EINVAL;
    }

    ext4_context_t *ctx = (ext4_context_t *)calloc(1, sizeof(ext4_context_t));
    if (!ctx) {
        return -ENOMEM;
    }

    init_recursive_mutex(&ctx->lock);
    ctx->read_only = read_only;

    int flags = EXT2_FLAG_64BITS;
    if (!read_only) {
        flags |= EXT2_FLAG_RW;
    }

    errcode_t err = ext2fs_open2(device_path, NULL, flags, 0, 0, unix_io_manager, &ctx->fs);
    if ((err == EPERM || err == EACCES) && !read_only) {
        // Fallback to read-only mount
        flags &= ~EXT2_FLAG_RW;
        ctx->read_only = 1;
        err = ext2fs_open2(device_path, NULL, flags, 0, 0, unix_io_manager, &ctx->fs);
    }

    if (err) {
        pthread_mutex_destroy(&ctx->lock);
        free(ctx);
        return -EIO;
    }

    finish_mount_setup(ctx);
    *out_ctx = ctx;
    return 0;
}

int ext4_bridge_mount_io(
    const char *name,
    int read_only,
    uint32_t phys_block_size,
    void *io_ctx,
    ext4_io_read_fn read_fn,
    ext4_io_write_fn write_fn,
    ext4_io_flush_fn flush_fn,
    ext4_context_t **out_ctx
) {
    if (!out_ctx || !read_fn) {
        return -EINVAL;
    }

    ext4_io_backend_t *backend = (ext4_io_backend_t *)calloc(1, sizeof(ext4_io_backend_t));
    ext4_context_t *ctx = (ext4_context_t *)calloc(1, sizeof(ext4_context_t));
    if (!backend || !ctx) {
        free(backend);
        free(ctx);
        return -ENOMEM;
    }

    backend->io_ctx = io_ctx;
    backend->phys_block_size = phys_block_size > 0 ? phys_block_size : 1;
    backend->read_fn = read_fn;
    backend->write_fn = write_fn;
    backend->flush_fn = flush_fn;

    init_recursive_mutex(&ctx->lock);
    ctx->read_only = read_only || !write_fn;
    ctx->io_backend = backend;

    int flags = EXT2_FLAG_64BITS;
    if (!ctx->read_only) {
        flags |= EXT2_FLAG_RW;
    }

    pthread_mutex_lock(&g_pending_io_lock);
    g_pending_io_backend = backend;
    errcode_t err = ext2fs_open2(name ? name : "fskit-resource", NULL, flags, 0, 0, &g_callback_io_manager, &ctx->fs);
    g_pending_io_backend = NULL;
    pthread_mutex_unlock(&g_pending_io_lock);

    if (err) {
        pthread_mutex_destroy(&ctx->lock);
        free(backend);
        free(ctx);
        return -EIO;
    }

    finish_mount_setup(ctx);
    *out_ctx = ctx;
    return 0;
}

void ext4_bridge_unmount(ext4_context_t *ctx) {
    if (!ctx) return;

    pthread_mutex_lock(&ctx->lock);
    close_cached_write_file_locked(ctx);
    close_all_cached_read_files_locked(ctx);
    if (ctx->fs) {
        if (!ctx->read_only) {
            ext2fs_flush2(ctx->fs, 0);
        }
        ext2fs_close2(ctx->fs, 0);
        ctx->fs = NULL;
    }
    pthread_mutex_unlock(&ctx->lock);
    pthread_mutex_destroy(&ctx->lock);
    free(ctx->io_backend);
    free(ctx);
}

int ext4_bridge_sync(ext4_context_t *ctx) {
    if (!ctx || !ctx->fs) return -EINVAL;
    if (ctx->read_only) return 0;

    pthread_mutex_lock(&ctx->lock);
    close_cached_write_file_locked(ctx);
    close_all_cached_read_files_locked(ctx);
    errcode_t err = ext2fs_flush2(ctx->fs, 0);
    pthread_mutex_unlock(&ctx->lock);

    return err ? -EIO : 0;
}

int ext4_bridge_statfs(ext4_context_t *ctx, uint64_t *total_bytes, uint64_t *free_bytes, uint32_t *block_size) {
    if (!ctx || !ctx->fs) return -EINVAL;

    pthread_mutex_lock(&ctx->lock);
    flush_cached_write_file_locked(ctx, 0);
    uint32_t bsize = ctx->fs->blocksize;
    uint64_t total_blocks = ext2fs_blocks_count(ctx->fs->super);
    uint64_t free_blocks = ext2fs_free_blocks_count(ctx->fs->super);
    pthread_mutex_unlock(&ctx->lock);

    if (total_bytes) *total_bytes = total_blocks * (uint64_t)bsize;
    if (free_bytes) *free_bytes = free_blocks * (uint64_t)bsize;
    if (block_size) *block_size = bsize;

    return 0;
}

int ext4_bridge_lookup(ext4_context_t *ctx, uint64_t parent_ino, const char *name, uint64_t *out_ino) {
    if (!ctx || !ctx->fs || !name || !out_ino) return -EINVAL;

    pthread_mutex_lock(&ctx->lock);
    ext2_ino_t ino = 0;
    errcode_t err = ext2fs_lookup(ctx->fs, (ext2_ino_t)parent_ino, name, (int)strlen(name), NULL, &ino);
    pthread_mutex_unlock(&ctx->lock);

    if (err == EXT2_ET_FILE_NOT_FOUND) {
        return -ENOENT;
    }
    if (err) {
        return -EIO;
    }

    *out_ino = (uint64_t)ino;
    return 0;
}

static int get_attrs_locked(ext4_context_t *ctx, uint64_t ino, ext4_item_attrs_t *out_attrs) {
    if (!ctx || !ctx->fs || !out_attrs) return -EINVAL;

    flush_cached_write_file_locked(ctx, ino);
    struct ext2_inode_large inode;
    memset(&inode, 0, sizeof(inode));
    errcode_t err = ext2fs_read_inode_full(ctx->fs, (ext2_ino_t)ino, (struct ext2_inode *)&inode, sizeof(inode));
    if (err) {
        return -ENOENT;
    }
    uint64_t stat_blocks = (uint64_t)ext2fs_get_stat_i_blocks(ctx->fs, (struct ext2_inode *)&inode);

    memset(out_attrs, 0, sizeof(ext4_item_attrs_t));
    out_attrs->ino = ino;
    out_attrs->mode = inode.i_mode;
    out_attrs->link_count = inode.i_links_count;
    out_attrs->uid = inode.i_uid | ((uint32_t)inode.osd2.linux2.l_i_uid_high << 16);
    out_attrs->gid = inode.i_gid | ((uint32_t)inode.osd2.linux2.l_i_gid_high << 16);

    uint64_t size = inode.i_size;
    if (LINUX_S_ISREG(inode.i_mode)) {
        size = EXT2_I_SIZE(&inode);
    }
    out_attrs->size = size;
    out_attrs->alloc_size = stat_blocks * 512ULL;
    out_attrs->flags = inode.i_flags;

    out_attrs->atime_sec = inode.i_atime;
    out_attrs->mtime_sec = inode.i_mtime;
    out_attrs->ctime_sec = inode.i_ctime;
    out_attrs->btime_sec = inode.i_ctime; // fallback birth time

    if (inode.i_extra_isize >= 8) {
        out_attrs->ctime_sec |= ((uint64_t)(inode.i_ctime_extra & 0x3U) << 32);
        out_attrs->ctime_nsec = (inode.i_ctime_extra >> 2) & 0x3FFFFFFFU;
    }
    if (inode.i_extra_isize >= 12) {
        out_attrs->mtime_sec |= ((uint64_t)(inode.i_mtime_extra & 0x3U) << 32);
        out_attrs->mtime_nsec = (inode.i_mtime_extra >> 2) & 0x3FFFFFFFU;
    }
    if (inode.i_extra_isize >= 16) {
        out_attrs->atime_sec |= ((uint64_t)(inode.i_atime_extra & 0x3U) << 32);
        out_attrs->atime_nsec = (inode.i_atime_extra >> 2) & 0x3FFFFFFFU;
    }
    if (inode.i_extra_isize >= 24) {
        out_attrs->btime_sec = inode.i_crtime | ((uint64_t)(inode.i_crtime_extra & 0x3U) << 32);
        out_attrs->btime_nsec = (inode.i_crtime_extra >> 2) & 0x3FFFFFFFU;
    }

    if (LINUX_S_ISDIR(inode.i_mode)) {
        out_attrs->file_type = 2; // Directory
    } else if (LINUX_S_ISREG(inode.i_mode)) {
        out_attrs->file_type = 1; // Regular file
    } else if (LINUX_S_ISLNK(inode.i_mode)) {
        out_attrs->file_type = 3; // Symlink
    } else {
        out_attrs->file_type = 0; // Other
    }

    return 0;
}

int ext4_bridge_get_attrs(ext4_context_t *ctx, uint64_t ino, ext4_item_attrs_t *out_attrs) {
    if (!ctx || !ctx->fs || !out_attrs) return -EINVAL;

    pthread_mutex_lock(&ctx->lock);
    int rc = get_attrs_locked(ctx, ino, out_attrs);
    pthread_mutex_unlock(&ctx->lock);
    return rc;
}

int ext4_bridge_set_attrs(ext4_context_t *ctx, uint64_t ino, uint32_t mask, const ext4_item_attrs_t *in_attrs) {
    if (!ctx || !ctx->fs || !in_attrs) return -EINVAL;
    if (ctx->read_only) return -EROFS;

    pthread_mutex_lock(&ctx->lock);
    if (ctx->cached_write_file && ctx->cached_write_ino == (ext2_ino_t)ino) {
        close_cached_write_file_locked(ctx);
    }
    invalidate_cached_read_file_locked(ctx, (ext2_ino_t)ino);
    struct ext2_inode_large inode;
    memset(&inode, 0, sizeof(inode));
    errcode_t err = ext2fs_read_inode_full(ctx->fs, (ext2_ino_t)ino, (struct ext2_inode *)&inode, sizeof(inode));
    if (err) {
        pthread_mutex_unlock(&ctx->lock);
        return -ENOENT;
    }

    if (mask & 0x01) { // mode
        inode.i_mode = (inode.i_mode & ~07777) | (in_attrs->mode & 07777);
    }
    if (mask & 0x02) { // uid
        inode.i_uid = (uint16_t)(in_attrs->uid & 0xFFFF);
        inode.osd2.linux2.l_i_uid_high = (uint16_t)((in_attrs->uid >> 16) & 0xFFFF);
    }
    if (mask & 0x04) { // gid
        inode.i_gid = (uint16_t)(in_attrs->gid & 0xFFFF);
        inode.osd2.linux2.l_i_gid_high = (uint16_t)((in_attrs->gid >> 16) & 0xFFFF);
    }
    if (mask & 0x08) { // mtime
        inode.i_mtime = (uint32_t)(in_attrs->mtime_sec & 0xFFFFFFFFULL);
        if (inode.i_extra_isize >= 12) {
            inode.i_mtime_extra = ((in_attrs->mtime_nsec & 0x3FFFFFFFU) << 2) |
                                  ((uint32_t)((in_attrs->mtime_sec >> 32) & 0x3U));
        }
    }
    if (mask & 0x10) { // atime
        inode.i_atime = (uint32_t)(in_attrs->atime_sec & 0xFFFFFFFFULL);
        if (inode.i_extra_isize >= 16) {
            inode.i_atime_extra = ((in_attrs->atime_nsec & 0x3FFFFFFFU) << 2) |
                                  ((uint32_t)((in_attrs->atime_sec >> 32) & 0x3U));
        }
    }
    uint64_t now_sec = (uint64_t)time(NULL);
    inode.i_ctime = (uint32_t)(now_sec & 0xFFFFFFFFULL);
    if (inode.i_extra_isize >= 8) {
        inode.i_ctime_extra = (uint32_t)((now_sec >> 32) & 0x3U);
    }

    err = ext2fs_write_inode_full(ctx->fs, (ext2_ino_t)ino, (struct ext2_inode *)&inode, sizeof(inode));
    if (err) {
        pthread_mutex_unlock(&ctx->lock);
        return -EIO;
    }

    if (mask & 0x20) { // size / truncate
        ext2_file_t file;
        err = ext2fs_file_open(ctx->fs, (ext2_ino_t)ino, EXT2_FILE_WRITE, &file);
        if (err) {
            pthread_mutex_unlock(&ctx->lock);
            return -EIO;
        }
        errcode_t trunc_err = ext2fs_file_set_size2(file, (ext2_off64_t)in_attrs->size);
        errcode_t close_err = ext2fs_file_close(file);
        if (trunc_err || close_err) {
            pthread_mutex_unlock(&ctx->lock);
            return -EIO;
        }
    }

    ext2fs_flush2(ctx->fs, 0);
    pthread_mutex_unlock(&ctx->lock);
    return 0;
}

struct readdir_context {
    ext4_context_t *ctx;
    ext4_dir_packer_fn packer;
    ext4_dir_plus_packer_fn plus_packer;
    int include_attrs;
    void *user_ctx;
    uint64_t count;
    uint64_t start_cookie;
};

static int readdir_iterator(ext2_ino_t dir, int entry, struct ext2_dir_entry *dirent,
                            int offset, int blocksize, char *buf, void *data) {
    (void)dir; (void)entry; (void)offset; (void)blocksize; (void)buf;
    struct readdir_context *rctx = (struct readdir_context *)data;
    if (!dirent || dirent->inode == 0) return 0;

    rctx->count++;
    if (rctx->count <= rctx->start_cookie) {
        return 0;
    }

    char name[EXT2_NAME_LEN + 1];
    int len = ext2fs_dirent_name_len(dirent);
    if (len < 0) len = 0;
    if (len > EXT2_NAME_LEN) len = EXT2_NAME_LEN;
    memcpy(name, dirent->name, (size_t)len);
    name[len] = '\0';

    uint8_t file_type = 0;
    switch (ext2fs_dirent_file_type(dirent) & 0x07) {
        case EXT2_FT_REG_FILE: file_type = 1; break;
        case EXT2_FT_DIR:      file_type = 2; break;
        case EXT2_FT_SYMLINK:  file_type = 3; break;
        default:               file_type = 0; break;
    }

    int keep_going = 0;
    if (rctx->plus_packer) {
        ext4_item_attrs_t attrs;
        const ext4_item_attrs_t *attrs_ptr = NULL;
        if (rctx->include_attrs && get_attrs_locked(rctx->ctx, (uint64_t)dirent->inode, &attrs) == 0) {
            attrs_ptr = &attrs;
            if (file_type == 0) {
                file_type = attrs.file_type;
            }
        }
        keep_going = rctx->plus_packer(rctx->user_ctx, name, (uint64_t)dirent->inode, file_type, rctx->count, attrs_ptr);
    } else {
        keep_going = rctx->packer(rctx->user_ctx, name, (uint64_t)dirent->inode, file_type, rctx->count);
    }
    if (!keep_going) {
        return DIRENT_ABORT;
    }
    return 0;
}

int ext4_bridge_readdir(ext4_context_t *ctx, uint64_t dir_ino, uint64_t start_cookie, ext4_dir_packer_fn packer, void *user_ctx) {
    if (!ctx || !ctx->fs || !packer) return -EINVAL;

    struct readdir_context rctx;
    memset(&rctx, 0, sizeof(rctx));
    rctx.ctx = ctx;
    rctx.packer = packer;
    rctx.user_ctx = user_ctx;
    rctx.start_cookie = start_cookie;

    pthread_mutex_lock(&ctx->lock);
    errcode_t err = ext2fs_dir_iterate2(ctx->fs, (ext2_ino_t)dir_ino, 0, NULL, readdir_iterator, &rctx);
    pthread_mutex_unlock(&ctx->lock);

    return (err && err != DIRENT_ABORT) ? -EIO : 0;
}

int ext4_bridge_readdir_plus(ext4_context_t *ctx, uint64_t dir_ino, uint64_t start_cookie, int include_attrs, ext4_dir_plus_packer_fn packer, void *user_ctx) {
    if (!ctx || !ctx->fs || !packer) return -EINVAL;

    struct readdir_context rctx;
    memset(&rctx, 0, sizeof(rctx));
    rctx.ctx = ctx;
    rctx.plus_packer = packer;
    rctx.include_attrs = include_attrs;
    rctx.user_ctx = user_ctx;
    rctx.start_cookie = start_cookie;

    pthread_mutex_lock(&ctx->lock);
    errcode_t err = ext2fs_dir_iterate2(ctx->fs, (ext2_ino_t)dir_ino, 0, NULL, readdir_iterator, &rctx);
    pthread_mutex_unlock(&ctx->lock);

    return (err && err != DIRENT_ABORT) ? -EIO : 0;
}

static ext4_cached_read_t *acquire_read_handle_locked(ext4_context_t *ctx, ext2_ino_t ino, errcode_t *out_err) {
    int victim = 0;
    uint64_t oldest = UINT64_MAX;
    for (int i = 0; i < EXT4_READ_CACHE_SLOTS; i++) {
        if (ctx->read_cache[i].file && ctx->read_cache[i].ino == ino) {
            ctx->read_cache[i].last_used = ++ctx->read_cache_clock;
            if (out_err) *out_err = 0;
            return &ctx->read_cache[i];
        }
        if (!ctx->read_cache[i].file) {
            victim = i;
            oldest = 0;
        } else if (ctx->read_cache[i].last_used < oldest) {
            oldest = ctx->read_cache[i].last_used;
            victim = i;
        }
    }

    close_cached_read_slot_locked(&ctx->read_cache[victim]);
    ext2_file_t file = NULL;
    errcode_t err = ext2fs_file_open(ctx->fs, ino, 0, &file);
    if (err || !file) {
        if (out_err) *out_err = err ? err : EIO;
        return NULL;
    }

    ctx->read_cache[victim].ino = ino;
    ctx->read_cache[victim].file = file;
    ctx->read_cache[victim].last_used = ++ctx->read_cache_clock;
    ctx->read_cache[victim].current_pos = 0;
    if (out_err) *out_err = 0;
    return &ctx->read_cache[victim];
}

int ext4_bridge_read(ext4_context_t *ctx, uint64_t ino, uint64_t offset, size_t length, void *buffer, size_t *actually_read) {
    if (!ctx || !ctx->fs || !buffer) return -EINVAL;
    if (length == 0) {
        if (actually_read) *actually_read = 0;
        return 0;
    }

    pthread_mutex_lock(&ctx->lock);
    flush_cached_write_file_locked(ctx, ino);

    errcode_t err = 0;
    ext4_cached_read_t *slot = acquire_read_handle_locked(ctx, (ext2_ino_t)ino, &err);
    if (!slot) {
        pthread_mutex_unlock(&ctx->lock);
        return -EIO;
    }

    if (slot->current_pos != offset) {
        err = ext2fs_file_llseek(slot->file, offset, SEEK_SET, NULL);
        if (err) {
            close_cached_read_slot_locked(slot);
            pthread_mutex_unlock(&ctx->lock);
            return -EIO;
        }
        slot->current_pos = offset;
    }

    size_t total_got = 0;
    uint8_t *dst = (uint8_t *)buffer;
    size_t rem = length;
    while (rem > 0) {
        unsigned int chunk = (rem > 0x7FFFF000U) ? 0x7FFFF000U : (unsigned int)rem;
        unsigned int got = 0;
        err = ext2fs_file_read(slot->file, dst + total_got, chunk, &got);
        if (err) break;
        total_got += got;
        rem -= got;
        if (got < chunk) break;
    }

    if (err) {
        close_cached_read_slot_locked(slot);
    } else {
        slot->current_pos = offset + total_got;
    }
    pthread_mutex_unlock(&ctx->lock);

    if (actually_read) {
        *actually_read = total_got;
    }
    return err ? -EIO : 0;
}

int ext4_bridge_write(ext4_context_t *ctx, uint64_t ino, uint64_t offset, size_t length, const void *buffer, size_t *actually_written) {
    if (!ctx || !ctx->fs || !buffer) return -EINVAL;
    if (ctx->read_only) return -EROFS;

    pthread_mutex_lock(&ctx->lock);
    invalidate_cached_read_file_locked(ctx, (ext2_ino_t)ino);
    if (ctx->cached_write_file && ctx->cached_write_ino != (ext2_ino_t)ino) {
        close_cached_write_file_locked(ctx);
    }
    errcode_t err = 0;
    if (!ctx->cached_write_file) {
        err = ext2fs_file_open(ctx->fs, (ext2_ino_t)ino, EXT2_FILE_WRITE, &ctx->cached_write_file);
        if (err) {
            ctx->cached_write_file = NULL;
            pthread_mutex_unlock(&ctx->lock);
            return -EIO;
        }
        ctx->cached_write_ino = (ext2_ino_t)ino;
    }
    ext2_file_t file = ctx->cached_write_file;

    err = ext2fs_file_llseek(file, offset, SEEK_SET, NULL);
    if (err) {
        close_cached_write_file_locked(ctx);
        pthread_mutex_unlock(&ctx->lock);
        return -EIO;
    }

    size_t total_written = 0;
    const uint8_t *src = (const uint8_t *)buffer;
    size_t rem = length;
    while (rem > 0) {
        unsigned int chunk = (rem > 0x7FFFF000U) ? 0x7FFFF000U : (unsigned int)rem;
        unsigned int written = 0;
        err = ext2fs_file_write(file, src + total_written, chunk, &written);
        if (err) break;
        total_written += written;
        rem -= written;
        if (written < chunk) break;
    }
    if (!err && total_written > 0) {
        __u64 cur_size = 0;
        if (ext2fs_file_get_lsize(file, &cur_size) == 0) {
            __u64 end_pos = (__u64)(offset + total_written);
            if (end_pos > cur_size) {
                err = ext2fs_file_set_size2(file, (ext2_off64_t)end_pos);
            }
        }
    }
    if (err) {
        close_cached_write_file_locked(ctx);
    }
    pthread_mutex_unlock(&ctx->lock);

    if (actually_written) {
        *actually_written = total_written;
    }
    return err ? -EIO : 0;
}

int ext4_bridge_readlink(ext4_context_t *ctx, uint64_t ino, char *buf, size_t buflen, size_t *out_len) {
    if (!ctx || !ctx->fs || !buf || buflen == 0) return -EINVAL;

    pthread_mutex_lock(&ctx->lock);
    struct ext2_inode inode;
    errcode_t err = ext2fs_read_inode(ctx->fs, (ext2_ino_t)ino, &inode);
    if (err) {
        pthread_mutex_unlock(&ctx->lock);
        return -ENOENT;
    }

    if (!LINUX_S_ISLNK(inode.i_mode)) {
        pthread_mutex_unlock(&ctx->lock);
        return -EINVAL;
    }

    if (ext2fs_inode_data_blocks2(ctx->fs, &inode) == 0) {
        // Fast symlink: target is stored inline in i_block (60 bytes max)
        if (inode.i_size > sizeof(inode.i_block)) {
            pthread_mutex_unlock(&ctx->lock);
            return -EIO;
        }
        size_t len = inode.i_size;
        if (len >= buflen) len = buflen - 1;
        memcpy(buf, (const char *)inode.i_block, len);
        buf[len] = '\0';
        pthread_mutex_unlock(&ctx->lock);
        if (out_len) *out_len = len;
        return 0;
    }

    size_t len = inode.i_size;
    if (len >= buflen) len = buflen - 1;

    // Slow symlink: read block
    ext2_file_t file;
    err = ext2fs_file_open(ctx->fs, (ext2_ino_t)ino, 0, &file);
    if (err) {
        pthread_mutex_unlock(&ctx->lock);
        return -EIO;
    }

    unsigned int got = 0;
    err = ext2fs_file_read(file, buf, (unsigned int)len, &got);
    ext2fs_file_close(file);
    pthread_mutex_unlock(&ctx->lock);

    if ((size_t)got >= buflen) {
        got = (unsigned int)(buflen - 1);
    }
    buf[got] = '\0';
    if (out_len) *out_len = got;
    return err ? -EIO : 0;
}

static int dir_empty_check_cb(ext2_ino_t dir, int entry, struct ext2_dir_entry *dirent,
                                int offset, int blocksize, char *buf, void *data) {
    (void)dir; (void)entry; (void)offset; (void)blocksize; (void)buf;
    if (!dirent || dirent->inode == 0) return 0;
    int len = ext2fs_dirent_name_len(dirent);
    if (len == 1 && dirent->name[0] == '.') return 0;
    if (len == 2 && dirent->name[0] == '.' && dirent->name[1] == '.') return 0;
    int *has_entries = (int *)data;
    *has_entries = 1;
    return DIRENT_ABORT;
}

static int is_dir_empty_locked(ext2_filsys fs, ext2_ino_t dir_ino) {
    int has_entries = 0;
    errcode_t err = ext2fs_dir_iterate2(fs, dir_ino, 0, NULL, dir_empty_check_cb, &has_entries);
    if (err && err != DIRENT_ABORT) return -1;
    return has_entries ? 0 : 1;
}

static int file_type_for_mode(uint16_t mode) {
    if (LINUX_S_ISDIR(mode)) return EXT2_FT_DIR;
    if (LINUX_S_ISLNK(mode)) return EXT2_FT_SYMLINK;
    return EXT2_FT_REG_FILE;
}

static void decrement_inode_links_locked(ext2_filsys fs, ext2_ino_t target_ino, int force_zero_dir) {
    struct ext2_inode inode;
    if (ext2fs_read_inode(fs, target_ino, &inode)) return;
    int is_dir = LINUX_S_ISDIR(inode.i_mode);
    if (force_zero_dir && is_dir) {
        inode.i_links_count = 0;
    } else if (inode.i_links_count > 0) {
        inode.i_links_count--;
    }
    inode.i_dtime = (inode.i_links_count == 0) ? (uint32_t)time(NULL) : 0;
    if (inode.i_links_count == 0 && !(is_dir == 0 && LINUX_S_ISLNK(inode.i_mode) && ext2fs_inode_data_blocks2(fs, &inode) == 0)) {
        (void)ext2fs_punch(fs, target_ino, &inode, NULL, 0, ~0ULL);
        inode.i_size = 0;
    }
    ext2fs_write_inode(fs, target_ino, &inode);
    if (inode.i_links_count == 0) {
        ext2fs_inode_alloc_stats2(fs, target_ino, -1, is_dir);
    }
}

int ext4_bridge_symlink(ext4_context_t *ctx, uint64_t parent_ino, const char *name, const char *target, uint64_t *out_ino) {
    if (!ctx || !ctx->fs || !is_valid_entry_name(name) || !target || !out_ino) return -EINVAL;
    if (ctx->read_only) return -EROFS;

    pthread_mutex_lock(&ctx->lock);
    close_cached_write_file_locked(ctx);
    errcode_t err = ext2fs_symlink(ctx->fs, (ext2_ino_t)parent_ino, 0, name, target);
    if (err) {
        pthread_mutex_unlock(&ctx->lock);
        return (err == EXT2_ET_INVALID_ARGUMENT) ? -ENAMETOOLONG : -EIO;
    }

    ext2_ino_t new_ino = 0;
    err = ext2fs_lookup(ctx->fs, (ext2_ino_t)parent_ino, name, (int)strlen(name), NULL, &new_ino);
    if (err) {
        pthread_mutex_unlock(&ctx->lock);
        return -EIO;
    }

    ext2fs_flush2(ctx->fs, 0);
    pthread_mutex_unlock(&ctx->lock);

    *out_ino = (uint64_t)new_ino;
    return 0;
}

int ext4_bridge_link(ext4_context_t *ctx, uint64_t target_ino, uint64_t parent_ino, const char *name) {
    if (!ctx || !ctx->fs || !is_valid_entry_name(name)) return -EINVAL;
    if (ctx->read_only) return -EROFS;

    pthread_mutex_lock(&ctx->lock);
    close_cached_write_file_locked(ctx);
    struct ext2_inode inode;
    errcode_t err = ext2fs_read_inode(ctx->fs, (ext2_ino_t)target_ino, &inode);
    if (err) {
        pthread_mutex_unlock(&ctx->lock);
        return -ENOENT;
    }
    if (LINUX_S_ISDIR(inode.i_mode)) {
        pthread_mutex_unlock(&ctx->lock);
        return -EPERM;
    }

    ext2_ino_t existing = 0;
    if (ext2fs_lookup(ctx->fs, (ext2_ino_t)parent_ino, name, (int)strlen(name), NULL, &existing) == 0) {
        pthread_mutex_unlock(&ctx->lock);
        return -EEXIST;
    }

    int ft = file_type_for_mode(inode.i_mode);
    err = ext2fs_link(ctx->fs, (ext2_ino_t)parent_ino, name, (ext2_ino_t)target_ino, EXT2FS_LINK_EXPAND | ft);
    if (err) {
        pthread_mutex_unlock(&ctx->lock);
        return -EIO;
    }

    inode.i_links_count++;
    inode.i_ctime = (uint32_t)time(NULL);
    ext2fs_write_inode(ctx->fs, (ext2_ino_t)target_ino, &inode);
    ext2fs_flush2(ctx->fs, 0);
    pthread_mutex_unlock(&ctx->lock);
    return 0;
}

int ext4_bridge_rename(ext4_context_t *ctx, uint64_t old_parent_ino, const char *old_name, uint64_t new_parent_ino, const char *new_name) {
    if (!ctx || !ctx->fs || !is_valid_entry_name(old_name) || !is_valid_entry_name(new_name)) return -EINVAL;
    if (ctx->read_only) return -EROFS;

    pthread_mutex_lock(&ctx->lock);
    close_cached_write_file_locked(ctx);
    close_all_cached_read_files_locked(ctx);
    ext2_ino_t src_ino = 0;
    errcode_t err = ext2fs_lookup(ctx->fs, (ext2_ino_t)old_parent_ino, old_name, (int)strlen(old_name), NULL, &src_ino);
    if (err) {
        pthread_mutex_unlock(&ctx->lock);
        return -ENOENT;
    }

    if (old_parent_ino == new_parent_ino && strcmp(old_name, new_name) == 0) {
        pthread_mutex_unlock(&ctx->lock);
        return 0;
    }

    struct ext2_inode src_inode;
    if (ext2fs_read_inode(ctx->fs, src_ino, &src_inode)) {
        pthread_mutex_unlock(&ctx->lock);
        return -EIO;
    }
    int src_is_dir = LINUX_S_ISDIR(src_inode.i_mode);

    // Reject moving a directory into itself or any of its descendants
    if (src_is_dir && old_parent_ino != new_parent_ino) {
        if ((ext2_ino_t)new_parent_ino == src_ino) {
            pthread_mutex_unlock(&ctx->lock);
            return -EINVAL;
        }
        ext2_ino_t cur = (ext2_ino_t)new_parent_ino;
        for (int depth = 0; depth < 4096 && cur != EXT2_ROOT_INO && cur != 0; depth++) {
            ext2_ino_t parent = 0;
            if (ext2fs_lookup(ctx->fs, cur, "..", 2, NULL, &parent) != 0) {
                break;
            }
            if (parent == src_ino) {
                pthread_mutex_unlock(&ctx->lock);
                return -EINVAL;
            }
            if (parent == cur) {
                break;
            }
            cur = parent;
        }
    }

    ext2_ino_t dst_ino = 0;
    int dst_is_dir = 0;
    int dst_ft = EXT2_FT_REG_FILE;
    if (ext2fs_lookup(ctx->fs, (ext2_ino_t)new_parent_ino, new_name, (int)strlen(new_name), NULL, &dst_ino) == 0) {
        if (dst_ino == src_ino) {
            pthread_mutex_unlock(&ctx->lock);
            return 0;
        }
        struct ext2_inode dst_inode;
        if (ext2fs_read_inode(ctx->fs, dst_ino, &dst_inode)) {
            pthread_mutex_unlock(&ctx->lock);
            return -EIO;
        }
        dst_is_dir = LINUX_S_ISDIR(dst_inode.i_mode);
        dst_ft = file_type_for_mode(dst_inode.i_mode);
        if (src_is_dir && !dst_is_dir) {
            pthread_mutex_unlock(&ctx->lock);
            return -ENOTDIR;
        }
        if (!src_is_dir && dst_is_dir) {
            pthread_mutex_unlock(&ctx->lock);
            return -EISDIR;
        }
        if (dst_is_dir && is_dir_empty_locked(ctx->fs, dst_ino) != 1) {
            pthread_mutex_unlock(&ctx->lock);
            return -ENOTEMPTY;
        }

        // Detach destination directory entry first, but DO NOT punch/free dst_ino until src link & unlink succeed
        if (ext2fs_unlink(ctx->fs, (ext2_ino_t)new_parent_ino, new_name, dst_ino, 0)) {
            pthread_mutex_unlock(&ctx->lock);
            return -EIO;
        }
    }

    int ft = file_type_for_mode(src_inode.i_mode);
    if (ext2fs_link(ctx->fs, (ext2_ino_t)new_parent_ino, new_name, src_ino, EXT2FS_LINK_EXPAND | ft)) {
        if (dst_ino != 0) {
            (void)ext2fs_link(ctx->fs, (ext2_ino_t)new_parent_ino, new_name, dst_ino, EXT2FS_LINK_EXPAND | dst_ft);
        }
        pthread_mutex_unlock(&ctx->lock);
        return -EIO;
    }

    if (ext2fs_unlink(ctx->fs, (ext2_ino_t)old_parent_ino, old_name, src_ino, 0)) {
        if (ext2fs_unlink(ctx->fs, (ext2_ino_t)new_parent_ino, new_name, src_ino, 0) == 0) {
            if (dst_ino != 0) {
                (void)ext2fs_link(ctx->fs, (ext2_ino_t)new_parent_ino, new_name, dst_ino, EXT2FS_LINK_EXPAND | dst_ft);
            }
        } else {
            // Keep link count consistent if rollback unlink also failed
            src_inode.i_links_count++;
            ext2fs_write_inode(ctx->fs, src_ino, &src_inode);
        }
        pthread_mutex_unlock(&ctx->lock);
        return -EIO;
    }

    if (dst_ino != 0) {
        decrement_inode_links_locked(ctx->fs, dst_ino, 1);
        if (dst_is_dir) {
            struct ext2_inode np_inode;
            if (!ext2fs_read_inode(ctx->fs, (ext2_ino_t)new_parent_ino, &np_inode) && np_inode.i_links_count > 0) {
                np_inode.i_links_count--;
                ext2fs_write_inode(ctx->fs, (ext2_ino_t)new_parent_ino, &np_inode);
            }
        }
    }

    if (src_is_dir && old_parent_ino != new_parent_ino) {
        (void)ext2fs_unlink(ctx->fs, src_ino, "..", 0, EXT2FS_UNLINK_FORCE);
        (void)ext2fs_link(ctx->fs, src_ino, "..", (ext2_ino_t)new_parent_ino, EXT2FS_LINK_EXPAND | EXT2_FT_DIR);

        struct ext2_inode p_inode;
        if (!ext2fs_read_inode(ctx->fs, (ext2_ino_t)old_parent_ino, &p_inode) && p_inode.i_links_count > 0) {
            p_inode.i_links_count--;
            ext2fs_write_inode(ctx->fs, (ext2_ino_t)old_parent_ino, &p_inode);
        }
        if (!ext2fs_read_inode(ctx->fs, (ext2_ino_t)new_parent_ino, &p_inode)) {
            p_inode.i_links_count++;
            ext2fs_write_inode(ctx->fs, (ext2_ino_t)new_parent_ino, &p_inode);
        }
    }

    ext2fs_flush2(ctx->fs, 0);
    pthread_mutex_unlock(&ctx->lock);
    return 0;
}

int ext4_bridge_create(ext4_context_t *ctx, uint64_t parent_ino, const char *name, uint32_t mode, uint64_t *out_ino) {
    if (!ctx || !ctx->fs || !is_valid_entry_name(name) || !out_ino) return -EINVAL;
    if (ctx->read_only) return -EROFS;

    pthread_mutex_lock(&ctx->lock);
    close_cached_write_file_locked(ctx);
    ext2_ino_t existing = 0;
    if (ext2fs_lookup(ctx->fs, (ext2_ino_t)parent_ino, name, (int)strlen(name), NULL, &existing) == 0) {
        pthread_mutex_unlock(&ctx->lock);
        return -EEXIST;
    }

    ext2_ino_t new_ino = 0;
    errcode_t err = ext2fs_new_inode(ctx->fs, (ext2_ino_t)parent_ino, LINUX_S_IFREG | (mode & 07777), NULL, &new_ino);
    if (err) {
        pthread_mutex_unlock(&ctx->lock);
        return -ENOSPC;
    }

    struct ext2_inode inode;
    memset(&inode, 0, sizeof(inode));
    inode.i_mode = LINUX_S_IFREG | (mode & 07777);
    inode.i_links_count = 1;
    inode.i_atime = inode.i_ctime = inode.i_mtime = (uint32_t)time(NULL);

    err = ext2fs_write_new_inode(ctx->fs, new_ino, &inode);
    if (err) {
        pthread_mutex_unlock(&ctx->lock);
        return -EIO;
    }

    ext2fs_inode_alloc_stats2(ctx->fs, new_ino, +1, 0);

    err = ext2fs_link(ctx->fs, (ext2_ino_t)parent_ino, name, new_ino, EXT2FS_LINK_EXPAND | EXT2_FT_REG_FILE);
    if (err) {
        ext2fs_inode_alloc_stats2(ctx->fs, new_ino, -1, 0);
        pthread_mutex_unlock(&ctx->lock);
        return -EIO;
    }

    ext2fs_flush2(ctx->fs, 0);
    pthread_mutex_unlock(&ctx->lock);

    *out_ino = (uint64_t)new_ino;
    return 0;
}

int ext4_bridge_mkdir(ext4_context_t *ctx, uint64_t parent_ino, const char *name, uint32_t mode, uint64_t *out_ino) {
    if (!ctx || !ctx->fs || !is_valid_entry_name(name) || !out_ino) return -EINVAL;
    if (ctx->read_only) return -EROFS;

    pthread_mutex_lock(&ctx->lock);
    close_cached_write_file_locked(ctx);
    ext2_ino_t existing = 0;
    if (ext2fs_lookup(ctx->fs, (ext2_ino_t)parent_ino, name, (int)strlen(name), NULL, &existing) == 0) {
        pthread_mutex_unlock(&ctx->lock);
        return -EEXIST;
    }

    ext2_ino_t new_ino = 0;
    errcode_t err = ext2fs_mkdir(ctx->fs, (ext2_ino_t)parent_ino, 0, name);
    if (err) {
        pthread_mutex_unlock(&ctx->lock);
        return (err == EXT2_ET_FILE_EXISTS) ? -EEXIST : -EIO;
    }

    err = ext2fs_lookup(ctx->fs, (ext2_ino_t)parent_ino, name, (int)strlen(name), NULL, &new_ino);
    if (err) {
        pthread_mutex_unlock(&ctx->lock);
        return -EIO;
    }

    struct ext2_inode dir_inode;
    if (ext2fs_read_inode(ctx->fs, new_ino, &dir_inode) == 0) {
        dir_inode.i_mode = LINUX_S_IFDIR | (mode & 07777);
        (void)ext2fs_write_inode(ctx->fs, new_ino, &dir_inode);
    }

    ext2fs_flush2(ctx->fs, 0);
    pthread_mutex_unlock(&ctx->lock);

    *out_ino = (uint64_t)new_ino;
    return 0;
}

int ext4_bridge_unlink(ext4_context_t *ctx, uint64_t parent_ino, const char *name) {
    if (!ctx || !ctx->fs || !is_valid_entry_name(name)) return -EINVAL;
    if (ctx->read_only) return -EROFS;

    pthread_mutex_lock(&ctx->lock);
    close_cached_write_file_locked(ctx);
    close_all_cached_read_files_locked(ctx);
    ext2_ino_t target_ino = 0;
    errcode_t err = ext2fs_lookup(ctx->fs, (ext2_ino_t)parent_ino, name, (int)strlen(name), NULL, &target_ino);
    if (err) {
        pthread_mutex_unlock(&ctx->lock);
        return -ENOENT;
    }

    struct ext2_inode target_inode;
    int is_dir = 0;
    if (!ext2fs_read_inode(ctx->fs, target_ino, &target_inode) && LINUX_S_ISDIR(target_inode.i_mode)) {
        is_dir = 1;
        if (is_dir_empty_locked(ctx->fs, target_ino) != 1) {
            pthread_mutex_unlock(&ctx->lock);
            return -ENOTEMPTY;
        }
    }

    err = ext2fs_unlink(ctx->fs, (ext2_ino_t)parent_ino, name, target_ino, 0);
    if (err) {
        pthread_mutex_unlock(&ctx->lock);
        return -EIO;
    }

    decrement_inode_links_locked(ctx->fs, target_ino, 1);
    if (is_dir) {
        struct ext2_inode p_inode;
        if (!ext2fs_read_inode(ctx->fs, (ext2_ino_t)parent_ino, &p_inode) && p_inode.i_links_count > 0) {
            p_inode.i_links_count--;
            ext2fs_write_inode(ctx->fs, (ext2_ino_t)parent_ino, &p_inode);
        }
    }

    ext2fs_flush2(ctx->fs, 0);
    pthread_mutex_unlock(&ctx->lock);
    return 0;
}

#ifdef ENOATTR
#define EXT4_ENOATTR ENOATTR
#else
#define EXT4_ENOATTR ENODATA
#endif

static int format_ext4_xattr_key(const char *mac_name, char *out_key, size_t cap) {
    if (!mac_name || mac_name[0] == '\0' || !out_key || cap < 8) return -EINVAL;
    if (strncmp(mac_name, "user.", 5) == 0 ||
        strncmp(mac_name, "security.", 9) == 0 ||
        strncmp(mac_name, "trusted.", 8) == 0 ||
        strncmp(mac_name, "system.", 7) == 0) {
        int n = snprintf(out_key, cap, "%s", mac_name);
        return (n > 0 && (size_t)n < cap) ? 0 : -ENAMETOOLONG;
    }
    int n = snprintf(out_key, cap, "user.%s", mac_name);
    return (n > 0 && (size_t)n < cap) ? 0 : -ENAMETOOLONG;
}

int ext4_bridge_getxattr(ext4_context_t *ctx, uint64_t ino, const char *name, void *buf, size_t buflen, size_t *out_len) {
    if (!ctx || !ctx->fs || !name || !out_len) return -EINVAL;
    char key[512];
    int krc = format_ext4_xattr_key(name, key, sizeof(key));
    if (krc != 0) return krc;

    pthread_mutex_lock(&ctx->lock);
    flush_cached_write_file_locked(ctx, ino);

    struct ext2_xattr_handle *xh = NULL;
    errcode_t err = ext2fs_xattrs_open(ctx->fs, (ext2_ino_t)ino, &xh);
    if (err || !xh) {
        pthread_mutex_unlock(&ctx->lock);
        return -EIO;
    }
    err = ext2fs_xattrs_read(xh);
    if (err) {
        ext2fs_xattrs_close(&xh);
        pthread_mutex_unlock(&ctx->lock);
        return -EIO;
    }

    void *val = NULL;
    size_t vlen = 0;
    err = ext2fs_xattr_get(xh, key, &val, &vlen);
    ext2fs_xattrs_close(&xh);
    pthread_mutex_unlock(&ctx->lock);

    if (err == EXT2_ET_EA_KEY_NOT_FOUND) {
        return -EXT4_ENOATTR;
    }
    if (err) {
        if (val) ext2fs_free_mem(&val);
        return -EIO;
    }

    *out_len = vlen;
    int rc = 0;
    if (buf != NULL && buflen > 0) {
        if (vlen > buflen) {
            rc = -ERANGE;
        } else if (vlen > 0 && val) {
            memcpy(buf, val, vlen);
        }
    } else if (vlen > 0 && buf != NULL) {
        rc = -ERANGE;
    }

    if (val) ext2fs_free_mem(&val);
    return rc;
}

int ext4_bridge_setxattr(ext4_context_t *ctx, uint64_t ino, const char *name, const void *value, size_t value_len, int policy) {
    if (!ctx || !ctx->fs || !name) return -EINVAL;
    if (ctx->read_only) return -EROFS;
    if (policy != 3 && value == NULL && value_len > 0) return -EINVAL;

    char key[512];
    int krc = format_ext4_xattr_key(name, key, sizeof(key));
    if (krc != 0) return krc;

    pthread_mutex_lock(&ctx->lock);
    if (ctx->cached_write_file && ctx->cached_write_ino == (ext2_ino_t)ino) {
        close_cached_write_file_locked(ctx);
    }
    invalidate_cached_read_file_locked(ctx, (ext2_ino_t)ino);

    struct ext2_xattr_handle *xh = NULL;
    errcode_t err = ext2fs_xattrs_open(ctx->fs, (ext2_ino_t)ino, &xh);
    if (err || !xh) {
        pthread_mutex_unlock(&ctx->lock);
        return -EIO;
    }
    err = ext2fs_xattrs_read(xh);
    if (err) {
        ext2fs_xattrs_close(&xh);
        pthread_mutex_unlock(&ctx->lock);
        return -EIO;
    }

    void *existing = NULL;
    size_t existing_len = 0;
    int exists = (ext2fs_xattr_get(xh, key, &existing, &existing_len) == 0);
    if (existing) ext2fs_free_mem(&existing);

    if (policy == 1 && exists) {
        ext2fs_xattrs_close(&xh);
        pthread_mutex_unlock(&ctx->lock);
        return -EEXIST;
    }
    if ((policy == 2 || policy == 3) && !exists) {
        ext2fs_xattrs_close(&xh);
        pthread_mutex_unlock(&ctx->lock);
        return -EXT4_ENOATTR;
    }

    if (policy == 3) {
        err = ext2fs_xattr_remove(xh, key);
    } else {
        static const uint8_t empty_byte = 0;
        err = ext2fs_xattr_set(xh, key, value ? value : &empty_byte, value_len);
    }

    int rc = 0;
    if (err == EXT2_ET_EA_NO_SPACE || err == ENOSPC) {
        rc = -ENOSPC;
    } else if (err == EXT2_ET_EA_BAD_NAME_LEN || err == EXT2_ET_EA_BAD_VALUE_SIZE) {
        rc = -EINVAL;
    } else if (err) {
        rc = -EIO;
    } else {
        err = ext2fs_xattrs_write(xh);
        if (err == EXT2_ET_EA_NO_SPACE || err == ENOSPC) {
            rc = -ENOSPC;
        } else if (err) {
            rc = -EIO;
        } else {
            ext2fs_flush2(ctx->fs, 0);
        }
    }

    ext2fs_xattrs_close(&xh);
    pthread_mutex_unlock(&ctx->lock);
    return rc;
}

struct xattr_iter_ctx {
    ext4_xattr_cb_fn cb;
    void *user_ctx;
};

static int xattr_iter_trampoline(char *name, char *value, size_t value_len, void *data) {
    (void)value;
    (void)value_len;
    struct xattr_iter_ctx *ictx = (struct xattr_iter_ctx *)data;
    if (!name || !ictx || !ictx->cb) return 0;
    const char *exposed = (strncmp(name, "user.", 5) == 0) ? (name + 5) : name;
    if (exposed[0] == '\0') return 0;
    return ictx->cb(ictx->user_ctx, exposed) ? 0 : XATTR_ABORT;
}

int ext4_bridge_listxattr(ext4_context_t *ctx, uint64_t ino, ext4_xattr_cb_fn cb, void *user_ctx) {
    if (!ctx || !ctx->fs || !cb) return -EINVAL;

    pthread_mutex_lock(&ctx->lock);
    flush_cached_write_file_locked(ctx, ino);

    struct ext2_xattr_handle *xh = NULL;
    errcode_t err = ext2fs_xattrs_open(ctx->fs, (ext2_ino_t)ino, &xh);
    if (err || !xh) {
        pthread_mutex_unlock(&ctx->lock);
        return -EIO;
    }
    err = ext2fs_xattrs_read(xh);
    if (err) {
        ext2fs_xattrs_close(&xh);
        pthread_mutex_unlock(&ctx->lock);
        return -EIO;
    }

    struct xattr_iter_ctx ictx = { .cb = cb, .user_ctx = user_ctx };
    err = ext2fs_xattrs_iterate(xh, xattr_iter_trampoline, &ictx);
    ext2fs_xattrs_close(&xh);
    pthread_mutex_unlock(&ctx->lock);

    return (err && err != XATTR_ABORT) ? -EIO : 0;
}
