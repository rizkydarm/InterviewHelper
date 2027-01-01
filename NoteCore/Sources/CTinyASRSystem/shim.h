#include <zlib.h>

#include <errno.h>

#if defined(__APPLE__)
#include <stdio.h>
#elif defined(__linux__)
#include <fcntl.h>
#include <linux/fs.h>
#include <sys/syscall.h>
#include <unistd.h>
#endif

static inline int tinyasr_swap_directories(const char *staged, const char *published) {
#if defined(__APPLE__)
    int result = renamex_np(staged, published, RENAME_SWAP);
#elif defined(__linux__)
    int result = (int)syscall(SYS_renameat2, AT_FDCWD, staged, AT_FDCWD, published, RENAME_EXCHANGE);
#else
    return ENOTSUP;
#endif
#if defined(__APPLE__) || defined(__linux__)
    return result == 0 ? 0 : errno;
#endif
}
