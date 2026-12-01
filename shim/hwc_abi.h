/*
 * Minimal, hand-rolled declarations of the stable Android HAL ABI bits we need.
 *
 * These are byte-for-byte copies of the layouts in
 *   platform/hardware/libhardware/include/hardware/hardware.h
 * and
 *   platform/hardware/libhardware/include/hardware/hwcomposer2.h
 * but without pulling in <cutils/native_handle.h> / <system/graphics.h>,
 * which do not exist in the standalone NDK sysroot.
 *
 * If you bump any of these, re-check them against the AOSP headers.
 */
#ifndef HWC_SHIM_ABI_H
#define HWC_SHIM_ABI_H

#include <stdint.h>

/* MAKE_TAG_CONSTANT('H','W','M','T') / ('H','W','D','T') */
#define HARDWARE_MODULE_TAG 0x48574D54u
#define HARDWARE_DEVICE_TAG 0x48574454u

/* Symbol the loader dlsym()s out of every HAL shared object. */
#define HAL_MODULE_INFO_SYM_AS_STR "HMI"

typedef struct hw_module_t hw_module_t;
typedef struct hw_device_t hw_device_t;

typedef struct hw_module_methods_t {
    int (*open)(const hw_module_t *module, const char *id, hw_device_t **device);
} hw_module_methods_t;

struct hw_module_t {
    uint32_t tag;
    uint16_t module_api_version;
    uint16_t hal_api_version;
    const char *id;
    const char *name;
    const char *author;
    hw_module_methods_t *methods;
    void *dso;
    uint64_t reserved[32 - 7];
};

struct hw_device_t {
    uint32_t tag;
    uint32_t version;
    hw_module_t *module;
    uint64_t reserved[12];
    int (*close)(hw_device_t *device);
};

/* hwcomposer2.h */
typedef uint64_t hwc2_display_t;
typedef uint32_t hwc2_config_t;
typedef void *hwc2_function_pointer_t;

typedef struct hwc2_device {
    hw_device_t common;
    hwc2_function_pointer_t (*getFunction)(struct hwc2_device *device, int32_t descriptor);
} hwc2_device_t;

/* hwc2_function_descriptor_t: 0 = INVALID, entries are sequential. */
#define HWC2_FUNCTION_SET_ACTIVE_CONFIG 22
/* SurfaceFlinger prefers this one whenever the display advertises it, so the
 * plain setActiveConfig above is often never called at all. */
#define HWC2_FUNCTION_SET_ACTIVE_CONFIG_WITH_CONSTRAINTS 64

#endif /* HWC_SHIM_ABI_H */
