#pragma once
#include <sys/types.h>

/// shm_open is variadic in C, so Swift can't call it directly. This passes the mode through unchanged.
int vx_shm_open(const char *name, int oflag, mode_t mode);
