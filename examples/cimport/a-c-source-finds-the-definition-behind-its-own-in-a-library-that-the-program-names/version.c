#include <dlfcn.h>

const char *zlibVersion(void) { return "of the program"; }

int next_is_of_the_library(void) {
    const char *(*next)(void) = (const char *(*)(void))dlsym(RTLD_NEXT, "zlibVersion");
    return next && next != zlibVersion && next()[0] == '1';
}
