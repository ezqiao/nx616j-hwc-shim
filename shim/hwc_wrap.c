/*
 * hwcomposer.qcom.so wrapper for the Nubia X (nx616j) dual-screen fix.
 *
 * Problem
 * -------
 * `service call SurfaceFlinger 1035 i32 1` switches HWC to the rear panel's
 * display config (720x1520) but HWC only reprograms the DSI timing. The layer
 * mixer *and* the framebuffer are sized once, at HWDeviceDRM::Init(), to the
 * largest timing the panel exposes (1080x2280). Nothing resizes them on a config
 * switch, so the composition lands in the top-left 2/3 of the rear panel and
 * touch is off by the same factor.
 *
 * QtI's closed-source vendor blob does call SetFrameBufferResolution() and
 * SetMixerResolution() on the switch; the open source sdm845 display HAL does
 * not. That is the whole bug, and it is userspace-only.
 *
 * What this does
 * --------------
 * Rather than rebuilding the entire display HAL, this wrapper replaces
 * /vendor/lib64/hw/hwcomposer.qcom.so, dlopen()s the stock library, and
 * intercepts the single HWC2 entry point that matters:
 *
 *   getFunction(HWC2_FUNCTION_SET_ACTIVE_CONFIG) -> our trampoline
 *
 * After the stock set_active_config() returns we look up the HWCDisplay object
 * and call the two methods the stock code forgot:
 *
 *   HWCDisplay::SetFrameBufferResolution(w, h)
 *   HWCDisplayBuiltIn::SetMixerResolution(w, h)
 *
 * Both are exported (GLOBAL DEFAULT) by the stock library, so we can bind them
 * with dlsym() without any headers or class definitions. The HWCDisplay object
 * is located by scanning the HWCSession instance for a pointer whose vptr is
 * _ZTVN3sdm17HWCDisplayBuiltInE + 16.
 *
 * Everything here is device-specific on purpose: the config -> resolution map
 * defaults to nx616j's two panels and can be overridden with
 *   setprop persist.hwcshim.cfg0 1080x2280
 *   setprop persist.hwcshim.cfg1 720x1520
 *
 * If anything goes wrong we log and return the stock result untouched, so the
 * worst case is "no fix", not "no display".
 */

#define _GNU_SOURCE

#include <android/log.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/system_properties.h>
#include <sys/prctl.h>
#include <pthread.h>
#include <unistd.h>

#include "hwc_abi.h"

#define TAG "hwcshim"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, TAG, __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN, TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, TAG, __VA_ARGS__)

/*
 * __android_log_print() is silent for this process: the HAL's own SDM tag shows
 * up in logcat, ours does not, which means the runtime never reaches these
 * calls (or liblog drops them before logd is up). Write the same text to stderr
 * as well - init redirects a service's stderr to logd/kmsg, so it shows up
 * without any logging machinery of ours.
 */
static void probe(const char *msg) {
  size_t len = strlen(msg);
  ssize_t ignored = write(STDERR_FILENO, msg, len);
  (void)ignored;
}

/* Neither logcat nor stderr reaches us from this process, so record progress in
 * the thread name instead: /proc/<pid>/comm is readable without any logging. */
static void mark(const char *name) {
  prctl(PR_SET_NAME, name, 0, 0, 0);
}

/*
 * And because a thread can only hold one name, keep a counter block too. It is
 * exported, so its address is base(.so) + st_value and root can read it straight
 * out of /proc/<pid>/mem while the HAL is running.
 */
__attribute__((visibility("default"))) volatile uint64_t hwcshim_state[80];

enum {
  ST_CTOR = 0,
  ST_OPEN,
  ST_HOOKED,
  ST_GETFN_CALLS,
  ST_INTERCEPT_22,
  ST_INTERCEPT_64,
  ST_TPL_22,
  ST_TPL_64,
  ST_DISPLAY_OFFSET,
  ST_SETFB_CALLS,
  ST_SETFB_RC,
  ST_SETMIX_CALLS,
  ST_SETMIX_RC,
  ST_LAST_DESCRIPTOR,
  ST_SCAN_HITS,
  ST_MAGIC = 15,
  ST_DESC_LOG = 16,   /* 16..63: raw descriptor argument of each getFunction */
  ST_DESC_N = 64,
  ST_DEVICE = 65,     /* device pointer we hooked */
  ST_DEV_TAG = 66,    /* *(uint32_t*)device */
  ST_DEV_VER = 67,    /* *(uint32_t*)(device+4) */
  ST_POLL_TICKS = 68,
  ST_POLL_OK = 69,
  ST_CFG_SEEN = 70,
  ST_SCAN_AT_OPEN = 71,
  ST_HIDE = 79,
};

static const char *kRealLib = "/vendor/lib64/hw/hwcomposer.qcom.real.so";

/* Verified on device with: readelf --dyn-syms /vendor/lib64/hw/hwcomposer.qcom.so */
static const char *kSymSetFrameBufferResolution = "_ZN3sdm10HWCDisplay24SetFrameBufferResolutionEjj";
static const char *kSymSetMixerResolution = "_ZN3sdm17HWCDisplayBuiltIn18SetMixerResolutionEjj";
static const char *kSymVtableBuiltIn = "_ZTVN3sdm17HWCDisplayBuiltInE";
static const char *kSymGetActiveConfigIndex = "_ZN3sdm10HWCSession20GetActiveConfigIndexEiPj";
static const char *kSymGetActiveConfig = "_ZN3sdm10HWCDisplay15GetActiveConfigEPj";

typedef int (*set_resolution_fn)(void *self, uint32_t w, uint32_t h);
typedef int32_t (*set_active_config_fn)(hwc2_device_t *, hwc2_display_t, hwc2_config_t);
/* Same as above plus the vsync-period constraints and the resulting timeline. */
typedef int32_t (*set_active_config_wc_fn)(hwc2_device_t *, hwc2_display_t, hwc2_config_t,
                                           void *, void *);
typedef hwc2_function_pointer_t (*get_function_fn)(hwc2_device_t *, int32_t);

static void *g_real_handle;
static hw_module_t *g_real_module;
static const void *g_builtin_vptr;
static set_resolution_fn g_set_fb_res;
static set_resolution_fn g_set_mixer_res;
static get_function_fn g_real_get_function;
static set_active_config_fn g_real_set_active_config;
static set_active_config_wc_fn g_real_set_active_config_wc;
static void *g_display0;
static void *g_session;              /* HWCSession, == the hwc2_device_t we hand out */
static int (*g_get_config_index)(void *, int, uint32_t *);
static int (*g_get_active_config)(void *, uint32_t *);

static int32_t shim_set_active_config(hwc2_device_t *device, hwc2_display_t display,
                                      hwc2_config_t config);
static int32_t shim_set_active_config_wc(hwc2_device_t *device, hwc2_display_t display,
                                         hwc2_config_t config, void *constraints, void *timeline);
static hwc2_function_pointer_t shim_get_function(hwc2_device_t *device, int32_t descriptor);
static int shim_open(const hw_module_t *module, const char *id, hw_device_t **device);

static hw_module_methods_t g_methods = {
    .open = shim_open,
};

/*
 * The loader reads tag/module_api_version/hal_api_version off this struct before
 * it ever calls open(), so the constructor below copies them from the stock
 * module. The values here are only a fallback.
 */
__attribute__((visibility("default"))) hw_module_t HMI = {
    .tag = HARDWARE_MODULE_TAG,
    .module_api_version = 0,
    .hal_api_version = 0,
    .id = "hwcomposer",
    .name = "hwcomposer (nx616j dual-screen shim)",
    .author = "nx616j-hwc-shim",
    .methods = &g_methods,
    .dso = NULL,
    .reserved = {0},
};

static void *read_ptr(int fd, uintptr_t addr) {
  void *value = NULL;
  if (pread(fd, &value, sizeof(value), (off_t)addr) != (ssize_t)sizeof(value)) {
    return NULL;
  }
  return value;
}

/*
 * HWCSession passes the display *index* (not an object pointer) through every
 * HWC2 entry point, so the trampoline has to dig the HWCDisplay* out of the
 * session object itself.
 *
 * hwc_display_[HWC_NUM_DISPLAY_TYPES] sits deep inside a large, inheriting class,
 * so its offset is not stable enough to hardcode. Instead we scan for a pointer
 * whose first word is the HWCDisplayBuiltIn vtable: on this device only slot 0
 * is ever populated (no external, no virtual display at boot), which makes the
 * match unique.
 *
 * Reads go through /proc/self/mem so that walking past the end of the object
 * returns EFAULT instead of killing the HAL.
 */
static void *find_display0(void *session) {
  int fd = open("/proc/self/mem", O_RDONLY | O_CLOEXEC);
  if (fd < 0) {
    LOGE("open(/proc/self/mem) failed: %s", strerror(errno));
    return NULL;
  }

  /* The vptr of a single-inheritance object points at the first virtual
   * function slot, i.e. vtable + 2 pointers; with a secondary base it can sit
   * one slot further along. Accept either. */
  void *found = NULL;
  const uintptr_t base = (uintptr_t)session;
  const uintptr_t vt = (uintptr_t)g_builtin_vptr;
  for (uintptr_t off = sizeof(void *); off < 16384; off += sizeof(void *)) {
    void *candidate = read_ptr(fd, base + off);
    if (!candidate || (uintptr_t)candidate < 0x1000) {
      continue;
    }
    uintptr_t vptr = (uintptr_t)read_ptr(fd, (uintptr_t)candidate);
    if (vptr == vt || vptr == vt + sizeof(void *)) {
      found = candidate;
      hwcshim_state[ST_DISPLAY_OFFSET] = off;
      hwcshim_state[ST_SCAN_HITS]++;
      LOGI("HWCDisplay found at session+0x%lx (vptr=%lx)", (unsigned long)off,
           (unsigned long)vptr);
      break;
    }
  }

  close(fd);
  return found;
}

static int parse_wh(const char *value, uint32_t *w, uint32_t *h) {
  if (!value || !*value) {
    return -1;
  }
  char *end = NULL;
  unsigned long a = strtoul(value, &end, 10);
  if (!end || (*end != 'x' && *end != 'X')) {
    return -1;
  }
  unsigned long b = strtoul(end + 1, NULL, 10);
  if (!a || !b) {
    return -1;
  }
  *w = (uint32_t)a;
  *h = (uint32_t)b;
  return 0;
}

static void resolution_for(hwc2_config_t config, uint32_t *w, uint32_t *h) {
  char key[PROP_NAME_MAX];
  char value[PROP_VALUE_MAX];

  snprintf(key, sizeof(key), "persist.hwcshim.cfg%u", config);
  if (__system_property_get(key, value) > 0 && parse_wh(value, w, h) == 0) {
    LOGI("config %u -> %ux%u (from %s)", config, *w, *h, key);
    return;
  }

  switch (config) {
    case 0: /* main LCD */
      *w = 1080;
      *h = 2280;
      break;
    case 1: /* rear OLED */
      *w = 720;
      *h = 1520;
      break;
    default:
      *w = 0;
      *h = 0;
      break;
  }
}

static void probe_desc(const char *what, int32_t value) {
  char buf[64];
  int n = snprintf(buf, sizeof(buf), "hwcshim: %s %d\n", what, (int)value);
  if (n > 0) {
    ssize_t ignored = write(STDERR_FILENO, buf, (size_t)n);
    (void)ignored;
  }
}

/*
 * Runs after the stock code has programmed the new DSI timing. The stock blob
 * already resizes the layer mixer on a timing change (its own log shows
 * `UpdateMixerAttributes: Mixer WxH 720x1520`), but it never touches the
 * framebuffer, which stays at the 1080x2280 it was created with. The composition
 * is then drawn into the top-left 720x1520 of that buffer and scaled into the
 * panel, which is why everything came out at 2/3 scale with black on the right
 * and bottom. Resize the framebuffer to match, then ask for the mixer too in
 * case a build ever stops doing it on its own.
 */
static void after_config_change(hwc2_device_t *device, hwc2_display_t display,
                                hwc2_config_t config) {
  if (display != 0) {
    return;
  }

  if (!g_display0) {
    g_display0 = find_display0(device);
  }
  if (!g_display0) {
    LOGE("HWCDisplay not located, leaving stock behaviour alone");
    mark("hwcshim-nodisp");
    probe("hwcshim: NO DISPLAY OBJECT\n");
    return;
  }
  mark("hwcshim-dispok");
  probe("hwcshim: display object ok\n");

  uint32_t w = 0;
  uint32_t h = 0;
  resolution_for(config, &w, &h);
  if (!w || !h) {
    LOGW("no resolution mapped for config %u", config);
    return;
  }

  if (g_set_fb_res) {
    int err = g_set_fb_res(g_display0, w, h);
    hwcshim_state[ST_SETFB_CALLS]++;
    hwcshim_state[ST_SETFB_RC] = (uint64_t)(int64_t)err;
    LOGI("SetFrameBufferResolution(%ux%u) -> %d", w, h, err);
  } else {
    LOGE("SetFrameBufferResolution not resolvable");
  }

  if (g_set_mixer_res) {
    int err = g_set_mixer_res(g_display0, w, h);
    hwcshim_state[ST_SETMIX_CALLS]++;
    hwcshim_state[ST_SETMIX_RC] = (uint64_t)(int64_t)err;
    LOGI("SetMixerResolution(%ux%u) -> %d", w, h, err);
  } else {
    LOGE("SetMixerResolution not resolvable");
  }
}

static int32_t shim_set_active_config(hwc2_device_t *device, hwc2_display_t display,
                                      hwc2_config_t config) {
  int32_t rc = g_real_set_active_config(device, display, config);
  LOGI("set_active_config(display=%llu config=%u) -> %d", (unsigned long long)display, config, rc);
  hwcshim_state[ST_TPL_22]++;
  mark("hwcshim-t22");
  probe("hwcshim: TRAMPOLINE 22\n");

  if (rc == 0) {
    after_config_change(device, display, config);
  }
  return rc;
}

static int32_t shim_set_active_config_wc(hwc2_device_t *device, hwc2_display_t display,
                                         hwc2_config_t config, void *constraints, void *timeline) {
  int32_t rc = g_real_set_active_config_wc(device, display, config, constraints, timeline);
  LOGI("set_active_config_wc(display=%llu config=%u) -> %d", (unsigned long long)display, config,
       rc);
  hwcshim_state[ST_TPL_64]++;
  mark("hwcshim-t64");
  probe("hwcshim: TRAMPOLINE 64\n");

  if (rc == 0) {
    after_config_change(device, display, config);
  }
  return rc;
}

/*
 * The composer service never asks us for setActiveConfig (it keeps its own
 * dispatch table built before our wrapper could see it), so poll the session
 * instead: HWCSession::GetActiveConfigIndex() is exported and needs nothing but
 * the session pointer we already hold.
 */
static void apply_resize(int cfg) {
  uint32_t w = 0;
  uint32_t h = 0;
  resolution_for((hwc2_config_t)cfg, &w, &h);
  if (!w || !h) {
    return;
  }

  if (!g_display0) {
    g_display0 = find_display0(g_session);
  }
  if (!g_display0) {
    mark("hwcshim-nodisp");
    return;
  }
  mark("hwcshim-dispok");

  for (int attempt = 0; attempt < 6; attempt++) {
    if (!g_set_fb_res) {
      return;
    }
    int err = g_set_fb_res(g_display0, w, h);
    hwcshim_state[ST_SETFB_CALLS]++;
    hwcshim_state[ST_SETFB_RC] = (uint64_t)(int64_t)err;
    if (err == 0) {
      return;
    }
    usleep(120 * 1000);
  }
}

static void *watch_thread(void *arg) {
  (void)arg;
  uint32_t last = 0xFFFFFFFFu;
  int pending = -1;
  int countdown = 0;

  for (;;) {
    usleep(200 * 1000);
    hwcshim_state[ST_POLL_TICKS]++;

    uint32_t cfg = 0xFFFFFFFFu;
    int ok = -1;
    if (g_display0 && g_get_active_config) {
      ok = g_get_active_config(g_display0, &cfg);
    } else if (g_session && g_get_config_index) {
      ok = g_get_config_index(g_session, 0, &cfg);
    }
    if (ok != 0) {
      continue;
    }
    hwcshim_state[ST_POLL_OK]++;
    hwcshim_state[ST_CFG_SEEN] = cfg;

    if (cfg != last) {
      int changed = (last != 0xFFFFFFFFu);
      last = cfg;
      if (changed) {
        /* Give the DSI timing switch a few frames to settle before resizing. */
        pending = (int)cfg;
        countdown = 3;
      }
      continue;
    }

    if (pending >= 0 && countdown > 0 && --countdown == 0) {
      apply_resize(pending);
      pending = -1;
    }
  }
  return NULL;
}

static hwc2_function_pointer_t shim_get_function(hwc2_device_t *device, int32_t descriptor) {
  hwc2_function_pointer_t fn = g_real_get_function(device, descriptor);
  hwcshim_state[ST_GETFN_CALLS]++;
  hwcshim_state[ST_LAST_DESCRIPTOR] = (uint64_t)(int64_t)descriptor;
  if (hwcshim_state[ST_DESC_N] < 48) {
    hwcshim_state[ST_DESC_LOG + hwcshim_state[ST_DESC_N]] = (uint64_t)(int64_t)descriptor;
    hwcshim_state[ST_DESC_N]++;
  }

  if (descriptor == HWC2_FUNCTION_SET_ACTIVE_CONFIG) {
    hwcshim_state[ST_INTERCEPT_22]++;
    g_real_set_active_config = (set_active_config_fn)fn;
    LOGI("intercepting HWC2_FUNCTION_SET_ACTIVE_CONFIG");
    probe("hwcshim: INTERCEPT 22\n");
    return (hwc2_function_pointer_t)shim_set_active_config;
  }

  if (descriptor == HWC2_FUNCTION_SET_ACTIVE_CONFIG_WITH_CONSTRAINTS) {
    hwcshim_state[ST_INTERCEPT_64]++;
    g_real_set_active_config_wc = (set_active_config_wc_fn)fn;
    LOGI("intercepting HWC2_FUNCTION_SET_ACTIVE_CONFIG_WITH_CONSTRAINTS");
    probe("hwcshim: INTERCEPT 64\n");
    return (hwc2_function_pointer_t)shim_set_active_config_wc;
  }

  probe_desc("descriptor", descriptor);
  return fn;
}

static int shim_open(const hw_module_t *module, const char *id, hw_device_t **device) {
  (void)module;
  hwcshim_state[ST_OPEN]++;
  mark("hwcshim-open");
  probe("hwcshim: open called\n");

  if (!g_real_module || !g_real_module->methods || !g_real_module->methods->open) {
    LOGE("stock hwcomposer not available at %s", kRealLib);
    probe("hwcshim: open NO REAL MODULE\n");
    return -EINVAL;
  }

  int rc = g_real_module->methods->open(g_real_module, id, device);
  if (rc != 0 || !device || !*device) {
    probe("hwcshim: open real failed\n");
    return rc;
  }

  /*
   * The device handed back by the stock open() is the HWCSession itself
   * (HWCSession derives from hwc2_device_t as its first base), so this pointer
   * doubles as the session we poll from.
   */
  g_session = (void *)*device;

  /* hwc2_device_t has a stable two-field layout: common + getFunction. */
  hwc2_device_t *hwc2 = (hwc2_device_t *)*device;
  if (hwc2->getFunction) {
    hwcshim_state[ST_DEVICE] = (uint64_t)(uintptr_t)hwc2;
    if (hwc2->common.tag) {
      hwcshim_state[ST_DEV_TAG] = ((const uint32_t *)hwc2)[0];
      hwcshim_state[ST_DEV_VER] = ((const uint32_t *)hwc2)[1];
    }
    g_real_get_function = hwc2->getFunction;
    hwc2->getFunction = shim_get_function;
    LOGI("hooked getFunction on device %p", (void *)hwc2);
    hwcshim_state[ST_HOOKED]++;
    mark("hwcshim-hooked");
    probe("hwcshim: hooked getFunction\n");
  } else {
    LOGE("stock device has no getFunction, not hooking");
    probe("hwcshim: open NO getFunction\n");
  }

  if (!g_get_config_index) {
    g_get_config_index = (int (*)(void *, int, uint32_t *))dlsym(g_real_handle,
                                                                kSymGetActiveConfigIndex);
  }
  if (!g_get_active_config) {
    g_get_active_config = (int (*)(void *, uint32_t *))dlsym(g_real_handle, kSymGetActiveConfig);
  }
  if (!g_display0) {
    g_display0 = find_display0(g_session);
    hwcshim_state[ST_SCAN_AT_OPEN] = g_display0 ? 1 : 0;
  }
  if (g_get_config_index) {
    static int started;
    if (!started) {
      pthread_t tid;
      started = 1;
      if (pthread_create(&tid, NULL, watch_thread, NULL) == 0) {
        pthread_detach(tid);
        mark("hwcshim-watch");
      }
    }
  }

  return rc;
}

__attribute__((constructor)) static void shim_init(void) {
  hwcshim_state[ST_CTOR]++;
  mark("hwcshim-init");
  probe("hwcshim: ctor start\n");
  g_real_handle = dlopen(kRealLib, RTLD_NOW | RTLD_LOCAL);
  if (!g_real_handle) {
    LOGE("dlopen(%s) failed: %s", kRealLib, dlerror());
    probe("hwcshim: ctor dlopen FAILED\n");
    return;
  }
  probe("hwcshim: ctor dlopen ok\n");

  g_real_module = (hw_module_t *)dlsym(g_real_handle, HAL_MODULE_INFO_SYM_AS_STR);
  if (g_real_module) {
    HMI.tag = g_real_module->tag;
    HMI.module_api_version = g_real_module->module_api_version;
    HMI.hal_api_version = g_real_module->hal_api_version;
  }

  const void *vtable = dlsym(g_real_handle, kSymVtableBuiltIn);
  if (vtable) {
    /* [offset_to_top][typeinfo][first virtual function] ... */
    g_builtin_vptr = (const uint8_t *)vtable + 2 * sizeof(void *);
  } else {
    LOGE("%s missing", kSymVtableBuiltIn);
  }

  g_set_fb_res = (set_resolution_fn)dlsym(g_real_handle, kSymSetFrameBufferResolution);
  g_set_mixer_res = (set_resolution_fn)dlsym(g_real_handle, kSymSetMixerResolution);

  if (!g_set_fb_res) {
    LOGE("%s missing", kSymSetFrameBufferResolution);
  }
  if (!g_set_mixer_res) {
    LOGE("%s missing", kSymSetMixerResolution);
  }

  LOGI("loaded, stock module=%s fb=%s mixer=%s vtable=%s", g_real_module ? "ok" : "MISSING",
       g_set_fb_res ? "ok" : "MISSING", g_set_mixer_res ? "ok" : "MISSING",
       g_builtin_vptr ? "ok" : "MISSING");
  hwcshim_state[ST_MAGIC] = 0x5348494DULL; /* "SHIM" */
  probe(g_real_module ? "hwcshim: ctor ok\n" : "hwcshim: ctor NO MODULE\n");
}
