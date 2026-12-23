// Each thread has one JNIEnv slot. A nested JNI block must restore the
// previous environment when it returns to its caller.

#include <stddef.h>

static _Thread_local void *sx_jni_env_tl_slot;

void *sx_jni_env_tl_get(void) {
    return sx_jni_env_tl_slot;
}

void sx_jni_env_tl_set(void *env) {
    sx_jni_env_tl_slot = env;
}
