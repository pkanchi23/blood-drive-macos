#pragma once
#include "RelayCore.h"
#include <stdint.h>
#include <stddef.h>
#include <sys/types.h>
#include <sys/stat.h>
#include <sys/fcntl.h>
#include <stdio.h>
#include <unistd.h>
typedef struct {
    uint64_t ino;
    int64_t size, mt, ct;
    uint32_t flags, kind, links;
    int32_t dev;
    char *name;
} RLInfo;

typedef struct {
    RLInfo *items;
    size_t count, capacity;
} RLListing;

int rl_list(const char *path, RLListing *list, uint64_t expected);
void rl_free(RLListing *list);
int rl_stat(const char *path, RLInfo *info);
int rl_fstat(int file, RLInfo *info);
int rl_clone(int from, int dest, const char *name);
int rl_setdate(int file, int64_t ns);
int rl_space(int fd, int64_t bytes);

// macOS supplies libarchive. Read only the ZIP directory, never extract any member.
struct archive; struct archive_entry;
struct archive *archive_read_new(void);
int archive_read_support_format_zip_seekable(struct archive *);
int archive_read_open_fd(struct archive *, int, size_t);
int archive_read_next_header(struct archive *, struct archive_entry **);
const char *archive_entry_pathname(struct archive_entry *);
int archive_read_free(struct archive *);
