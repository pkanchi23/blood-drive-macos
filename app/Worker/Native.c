#include "Native.h"
#include <sys/attr.h>
#include <sys/clonefile.h>
#include <sys/mount.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <dirent.h>
#include <limits.h>

// Darwin's bulk directory records are packed on 4-byte boundaries. Only trust
// fields whose bits were returned. Unknown record layouts use fstatat instead.
typedef struct __attribute__((packed, aligned(4))) {
    uint32_t length;
    attribute_set_t returned;
    uint32_t error;
    attrreference_t name;
    dev_t device;
    uint32_t type;
    struct timespec mt, ct;
    uint32_t flags;
    uint64_t id;
    uint32_t links;
    int64_t size;
} Record;

static int64_t nanos(struct timespec t) {
    if (t.tv_sec > INT64_MAX/1000000000 || t.tv_sec < INT64_MIN/1000000000) return INT64_MIN;
    int64_t base = t.tv_sec*1000000000;
    if (t.tv_nsec < 0 || t.tv_nsec >= 1000000000 || base > INT64_MAX-t.tv_nsec) return INT64_MIN;
    return base+t.tv_nsec;
}
static void pack(const struct stat *s, RLInfo *o) {
    o->ino=s->st_ino; o->size=s->st_size;
    o->mt=nanos(s->st_mtimespec); o->ct=nanos(s->st_ctimespec);
    o->flags=s->st_flags; o->dev=s->st_dev; o->links=s->st_nlink;
    o->kind=S_ISREG(s->st_mode)?1:S_ISDIR(s->st_mode)?2:S_ISLNK(s->st_mode)?5:0;
}
int rl_stat(const char *path, RLInfo *out) {
    struct stat s;
    if (fstatat(AT_FDCWD,path,&s,AT_SYMLINK_NOFOLLOW_ANY)) return errno;
    pack(&s,out); return 0;
}
int rl_fstat(int fd, RLInfo *out) {
    struct stat s;
    if (fstat(fd,&s)) return errno;
    pack(&s,out); return 0;
}

void rl_free(RLListing *list) {
    for (size_t i=0;i<list->count;i++) free(list->items[i].name);
    free(list->items); *list=(RLListing){0};
}
static int append(RLListing *list, const char *name, RLInfo v) {
    if (list->count==list->capacity) {
        size_t n=list->capacity?list->capacity*2:32;
        if (n < list->capacity || n > SIZE_MAX/sizeof(RLInfo)) return ENOMEM;
        RLInfo *xs=realloc(list->items,n*sizeof(RLInfo));
        if (!xs) return ENOMEM;
        list->capacity=n; list->items=xs;
    }
    v.name=strdup(name);
    if (!v.name) return ENOMEM;
    list->items[list->count++]=v;
    return 0;
}
static int by_name(int fd, const char *name, RLListing *list) {
    struct stat s;
    if (fstatat(fd,name,&s,AT_SYMLINK_NOFOLLOW)) return errno;
    RLInfo v={0}; pack(&s,&v);
    return append(list,name,v);
}
static int slow(int fd, RLListing *list) {
    int other=openat(fd,".",O_RDONLY|O_DIRECTORY|O_CLOEXEC);
    if (other<0) return errno;
    DIR *d=fdopendir(other);
    if (!d) {int e=errno; close(other);return e;}
    int e=0;
    for (;;) {
        errno=0;
        struct dirent *p=readdir(d);
        if (!p) {e=errno;break;}
        if (!strcmp(p->d_name,".") || !strcmp(p->d_name,"..")) continue;
        if ((e=by_name(fd,p->d_name,list))) break;
    }
    closedir(d);
    return e;
}
static int bulk(int fd,RLListing *list) {
    struct attrlist attrs={.bitmapcount=ATTR_BIT_MAP_COUNT,
        .commonattr=ATTR_CMN_RETURNED_ATTRS|ATTR_CMN_ERROR|ATTR_CMN_NAME|ATTR_CMN_DEVID|ATTR_CMN_OBJTYPE|ATTR_CMN_MODTIME|ATTR_CMN_CHGTIME|ATTR_CMN_FLAGS|ATTR_CMN_FILEID,
        .fileattr=ATTR_FILE_LINKCOUNT|ATTR_FILE_DATALENGTH};
    _Alignas(8) char buffer[65536];
    for (;;) {
        int n=getattrlistbulk(fd,&attrs,buffer,sizeof(buffer),FSOPT_PACK_INVAL_ATTRS);
        if (n<0) return errno;
        if (!n) return 0;
        size_t off=0;
        for (int i=0;i<n;i++) {
            const size_t base=offsetof(Record,links);
            if (off>sizeof(buffer)-base) return ENOTSUP;
            const Record *row=(const Record *)(buffer+off);
            if (row->length<base || row->length>sizeof(buffer)-off || row->length%4!=0) return ENOTSUP;
            if ((row->returned.commonattr & ATTR_CMN_ERROR) && row->error) return row->error;
            if (!(row->returned.commonattr & ATTR_CMN_NAME)) return ENOTSUP;
            int64_t start=(int64_t)offsetof(Record,name)+row->name.attr_dataoffset;
            size_t len=row->name.attr_length;
            if (start<(int64_t)base || start>=row->length || !len || len>(size_t)(row->length-start)) return ENOTSUP;
            const char *name=buffer+off+start;
            if (name[len-1] || len<=1 || strnlen(name,len)!=len-1 || strchr(name,'/')) return ENOTSUP;
            attrgroup_t need=attrs.commonattr & ~(ATTR_CMN_ERROR|ATTR_CMN_RETURNED_ATTRS);
            int ret;
            if ((row->returned.commonattr&need)!=need ||
                (row->type==1 && ((row->returned.fileattr & attrs.fileattr)!=attrs.fileattr || start<(int64_t)sizeof(Record)))) {
                ret=by_name(fd,name,list);
            } else {
                RLInfo v={.kind=row->type,.dev=row->device,.flags=row->flags,.ino=row->id,
                          .size=row->type==1?row->size:0,.links=row->type==1?row->links:0,.mt=nanos(row->mt),.ct=nanos(row->ct)};
                ret=append(list,name,v);
            }
            if (ret) return ret;
            off+=row->length;
        }
    }
}
int rl_list(const char *path, RLListing *list, uint64_t expected) {
    int fd=open(path,O_DIRECTORY|O_NOFOLLOW_ANY|O_RDONLY|O_CLOEXEC);
    if (fd<0) return errno;
    RLInfo before={0},after={0};
    int rc=rl_fstat(fd,&before);
    if (!rc && expected!=before.ino) rc=ESTALE;
    if (!rc) {
        rc=bulk(fd,list);
        if (rc==ENOTSUP || rc==EINVAL || rc==ENOSYS || rc==ERANGE) {
            rl_free(list); rc=slow(fd,list);
        }
    }
    if (!rc) rc=rl_fstat(fd,&after);
    if (!rc && (before.mt!=after.mt || before.ct!=after.ct)) rc=ESTALE;
    close(fd); return rc;
}
int rl_clone(int from,int dest,const char *name) {
    return fclonefileat(from,dest,name,CLONE_NOFOLLOW|CLONE_NOOWNERCOPY)==0?0:errno;
}
int rl_setdate(int fd,int64_t ns) {
    struct timespec t={.tv_sec=ns/1000000000,.tv_nsec=ns%1000000000};
    if(t.tv_nsec<0){ t.tv_nsec+=1000000000; t.tv_sec--; }
    struct timespec both[2]={t,t};
    return futimens(fd,both)==0?0:errno;
}
int rl_space(int fd,int64_t bytes) {
    struct statfs s;
    if(fstatfs(fd,&s))return errno;
    if(bytes<0 || (uint64_t)bytes+128*1024*1024>s.f_bavail*(uint64_t)s.f_bsize)return ENOSPC;
    return 0;
}
