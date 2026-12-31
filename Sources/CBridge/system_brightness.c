#include "CBridge.h"

#include <dlfcn.h>

// 内置屏幕不走 DDC，用系统私有框架 DisplayServices 调节，与键盘亮度键效果相同。
static void *symbol(const char *name) {
    static void *lib;
    if (!lib) lib = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY);
    return lib ? dlsym(lib, name) : NULL;
}

bool dl_system_brightness_get(CGDirectDisplayID display, float *value) {
    int (*fn)(CGDirectDisplayID, float *) = (int (*)(CGDirectDisplayID, float *))symbol("DisplayServicesGetBrightness");
    return fn && fn(display, value) == 0;
}

bool dl_system_brightness_set(CGDirectDisplayID display, float value) {
    int (*fn)(CGDirectDisplayID, float) = (int (*)(CGDirectDisplayID, float))symbol("DisplayServicesSetBrightness");
    return fn && fn(display, value) == 0;
}
