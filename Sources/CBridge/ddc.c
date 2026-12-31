#include "CBridge.h"

#include <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

// IOKit 未公开的 I2C 接口，Apple 芯片上走 DDC/CI 只有这条路。
extern CFTypeRef IOAVServiceCreateWithService(CFAllocatorRef allocator, io_service_t service);
extern IOReturn IOAVServiceReadI2C(CFTypeRef service, uint32_t chip, uint32_t offset, void *buf, uint32_t size);
extern IOReturn IOAVServiceWriteI2C(CFTypeRef service, uint32_t chip, uint32_t addr, void *buf, uint32_t size);

typedef CFDictionaryRef (*InfoDictFn)(CGDirectDisplayID);

enum { kChip = 0x37, kHost = 0x51, kTries = 4 };

static bool is_external_proxy(io_service_t entry) {
    io_name_t cls = {0};
    if (IOObjectGetClass(entry, cls) != KERN_SUCCESS || strcmp(cls, "DCPAVServiceProxy") != 0) return false;
    CFTypeRef loc = IORegistryEntryCreateCFProperty(entry, CFSTR("Location"), kCFAllocatorDefault, 0);
    bool external = loc && CFEqual(loc, CFSTR("External"));
    if (loc) CFRelease(loc);
    return external;
}

CFDictionaryRef dl_display_info(CGDirectDisplayID display) {
    static InfoDictFn fn;
    if (!fn) {
        void *lib = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY);
        if (lib) fn = (InfoDictFn)dlsym(lib, "CoreDisplay_DisplayCreateInfoDictionary");
    }
    return fn ? fn(display) : NULL;
}

/// 显示器在 IORegistry 里的路径，用来区分多台外接显示器。
static bool display_path(CGDirectDisplayID display, char *out, size_t size) {
    CFDictionaryRef info = dl_display_info(display);
    if (!info) return false;
    CFStringRef path = CFDictionaryGetValue(info, CFSTR("IODisplayLocation"));
    bool ok = path && CFGetTypeID(path) == CFStringGetTypeID()
        && CFStringGetCString(path, out, (CFIndex)size, kCFStringEncodingUTF8);
    CFRelease(info);
    return ok;
}

/// 从显示器路径里取出显示控制器的名字，如 ".../dispext1@14000000/..." 得到 "/dispext1:"。
/// 外部通道的路径里带有同样的名字（".../dispext1:dcpav-service-epic:0/..."），可以精确配对。
static bool controller_tag(const char *path, char *out, size_t size) {
    const char *start = strstr(path, "/disp");
    const char *end = start ? strchr(start, '@') : NULL;
    if (!end) return false;
    return snprintf(out, size, "%.*s:", (int)(end - start), start) < (int)size;
}

CFTypeRef dl_ddc_open(CGDirectDisplayID display) {
    char wanted[2048] = {0}, tag[64] = {0};
    const bool hasPath = display_path(display, wanted, sizeof wanted);
    const bool hasTag = hasPath && controller_tag(wanted, tag, sizeof tag);

    io_iterator_t it = 0;
    if (IORegistryEntryCreateIterator(IORegistryGetRootEntry(kIOMainPortDefault), kIOServicePlane,
                                      kIORegistryIterateRecursively, &it) != KERN_SUCCESS) return NULL;

    CFTypeRef exact = NULL, matched = NULL, only = NULL;
    int externals = 0;
    bool passed = false, tagged = false;
    io_service_t entry;
    while ((entry = IOIteratorNext(it))) {
        if (hasPath && !passed) {
            io_string_t path = {0};
            if (IORegistryEntryGetPath(entry, kIOServicePlane, path) == KERN_SUCCESS
                && strcmp(path, wanted) == 0) passed = true;
        }
        if (is_external_proxy(entry)) {
            externals++;
            io_string_t path = {0};
            if (hasTag && IORegistryEntryGetPath(entry, kIOServicePlane, path) == KERN_SUCCESS) {
                if (strstr(path, ":dcpav-service")) tagged = true;
                if (!exact && strstr(path, tag)) exact = IOAVServiceCreateWithService(kCFAllocatorDefault, entry);
            }
            // 路径里没有名字时退回按顺序配对：显示控制器之后遇到的第一个外部通道。
            if (passed && !matched) matched = IOAVServiceCreateWithService(kCFAllocatorDefault, entry);
            else if (!only) only = IOAVServiceCreateWithService(kCFAllocatorDefault, entry);
        }
        IOObjectRelease(entry);
    }
    IOObjectRelease(it);

    // 有名字却对不上，说明这台显示器的通道还没就绪，不能拿别的显示器的通道顶替。
    if (exact || tagged) {
        if (matched) CFRelease(matched);
        if (only) CFRelease(only);
        return exact;
    }
    if (matched) {
        if (only) CFRelease(only);
        return matched;
    }
    // 路径对不上时，仅在只有一个外部通道的情况下才敢用它。
    if (only && externals == 1) return only;
    if (only) CFRelease(only);
    return NULL;
}

DLDDCResult dl_ddc_read(CFTypeRef service, uint8_t code, uint16_t *current, uint16_t *max) {
    for (int t = 0; t < kTries; t++) {
        uint8_t req[4] = {0x82, 0x01, code, 0};
        req[3] = 0x6E ^ kHost ^ req[0] ^ req[1] ^ req[2];
        uint8_t rep[11] = {0};
        if (IOAVServiceWriteI2C(service, kChip, kHost, req, sizeof req) == kIOReturnSuccess) {
            usleep(50000);
            if (IOAVServiceReadI2C(service, kChip, 0, rep, sizeof rep) == kIOReturnSuccess) {
                uint8_t sum = 0x50;
                for (int i = 0; i < 10; i++) sum ^= rep[i];
                if (sum == rep[10] && rep[2] == 0x02 && rep[4] == code) {
                    if (rep[3] != 0) return DLDDCUnsupported;
                    *max = (uint16_t)(rep[6] << 8 | rep[7]);
                    *current = (uint16_t)(rep[8] << 8 | rep[9]);
                    return *max > 0 ? DLDDCOK : DLDDCUnsupported;
                }
            }
        }
        usleep(40000);
    }
    return DLDDCNoReply;
}

bool dl_ddc_write(CFTypeRef service, uint8_t code, uint16_t value) {
    uint8_t req[6] = {0x84, 0x03, code, value >> 8, value & 0xFF, 0};
    req[5] = 0x6E ^ kHost ^ req[0] ^ req[1] ^ req[2] ^ req[3] ^ req[4];
    for (int t = 0; t < kTries; t++) {
        if (IOAVServiceWriteI2C(service, kChip, kHost, req, sizeof req) == kIOReturnSuccess) {
            usleep(50000); // DDC/CI 要求两次写入之间留出间隔
            return true;
        }
        usleep(20000);
    }
    return false;
}
