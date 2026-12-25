#include "CSceneShim.h"
#include <sys/mman.h>

int vx_shm_open(const char *name, int oflag, mode_t mode) { return shm_open(name, oflag, mode); }
