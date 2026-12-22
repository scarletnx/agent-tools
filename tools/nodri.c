/* SPDX-License-Identifier: GPL-3.0-or-later
 * nodri.c: an LD_PRELOAD library that hides the GPUs' render nodes from xspe's ctil, and from nobody else.
 *
 * ctil probes the GPUs at run time and sends one its own command buffers, past Vulkan. On a machine whose GPU drives a person's
 * screen that is not wanted. An empty /dev/dri for a whole build hides them from cmake as well, which then writes the Vulkan
 * limits and the cost model of some other GPU into the tree and says nothing (2026-12-22). So: a program named ctil* finds no
 * /dev/dri/render*, and no driver finds one in it either; every other program opens what it likes.
 *
 *   cc -O2 -shared -fPIC -o nodri.so nodri.c -ldl      (lock.sh makes it, for 64 and 32 bits)
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <string.h>

extern char *program_invocation_short_name;

static int hidden(const char *path)
{
	return path && !strncmp(path, "/dev/dri/render", 15) && !strncmp(program_invocation_short_name, "ctil", 4);
}

#define MODE(flags, mode)                                          \
	mode_t mode = 0;                                               \
	if ((flags) & O_CREAT || ((flags) & O_TMPFILE) == O_TMPFILE) { \
		va_list ap;                                                \
		va_start(ap, flags);                                       \
		mode = va_arg(ap, int);                                    \
		va_end(ap);                                                \
	}

#define OPEN(name)                                                 \
	int name(const char *path, int flags, ...)                     \
	{                                                              \
		static int (*next)(const char *, int, ...);                \
		MODE(flags, mode)                                          \
		if (hidden(path)) {                                        \
			errno = ENOENT;                                        \
			return -1;                                             \
		}                                                          \
		if (!next)                                                 \
			*(void **)&next = dlsym(RTLD_NEXT, #name);             \
		return next(path, flags, mode);                            \
	}

#define OPENAT(name)                                               \
	int name(int at, const char *path, int flags, ...)             \
	{                                                              \
		static int (*next)(int, const char *, int, ...);           \
		MODE(flags, mode)                                          \
		if (hidden(path)) {                                        \
			errno = ENOENT;                                        \
			return -1;                                             \
		}                                                          \
		if (!next)                                                 \
			*(void **)&next = dlsym(RTLD_NEXT, #name);             \
		return next(at, path, flags, mode);                        \
	}

OPEN(open)
OPEN(open64)
OPENAT(openat)
OPENAT(openat64)
