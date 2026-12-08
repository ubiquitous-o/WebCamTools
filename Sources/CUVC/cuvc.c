#include "CUVC.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/usb/IOUSBLib.h>

#define UVC_SET_CUR 0x01
#define REQUEST_TIMEOUT_MS 1000

struct cuvc_device {
    IOUSBDeviceInterface **dev;
    IOUSBInterfaceInterface **intf;
    uint8_t ifnum;
    int unit[2];
    uint8_t bm[2][8];
    int bmlen[2];
};

// UVC 1.1 の標準コントロール（Processing Unit / Camera Terminal）
static const cuvc_control_t CONTROLS[] = {
    {"brightness",                     CUVC_KIND_PU,  0, 0x02, 2, 1, 1},
    {"contrast",                       CUVC_KIND_PU,  1, 0x03, 2, 0, 1},
    {"hue",                            CUVC_KIND_PU,  2, 0x06, 2, 1, 1},
    {"saturation",                     CUVC_KIND_PU,  3, 0x07, 2, 0, 1},
    {"sharpness",                      CUVC_KIND_PU,  4, 0x08, 2, 0, 1},
    {"gamma",                          CUVC_KIND_PU,  5, 0x09, 2, 0, 1},
    {"white_balance_temperature",      CUVC_KIND_PU,  6, 0x0A, 2, 0, 1},
    {"backlight_compensation",         CUVC_KIND_PU,  8, 0x01, 2, 0, 1},
    {"gain",                           CUVC_KIND_PU,  9, 0x04, 2, 0, 1},
    {"power_line_frequency",           CUVC_KIND_PU, 10, 0x05, 1, 0, 1},
    {"white_balance_temperature_auto", CUVC_KIND_PU, 12, 0x0B, 1, 0, 0},
    {"auto_exposure_mode",             CUVC_KIND_CT,  1, 0x02, 1, 0, 0},
    {"exposure_time_absolute",         CUVC_KIND_CT,  3, 0x04, 4, 0, 1},
    {"focus_absolute",                 CUVC_KIND_CT,  5, 0x06, 2, 0, 1},
    {"zoom_absolute",                  CUVC_KIND_CT,  9, 0x0B, 2, 0, 1},
    {"focus_auto",                     CUVC_KIND_CT, 17, 0x08, 1, 0, 0},
};
#define NCONTROLS ((int)(sizeof(CONTROLS) / sizeof(CONTROLS[0])))

static char g_error[256] = "";

int cuvc_control_count(void) { return NCONTROLS; }

const cuvc_control_t *cuvc_control_at(int index) {
    return (index >= 0 && index < NCONTROLS) ? &CONTROLS[index] : NULL;
}

const cuvc_control_t *cuvc_find_control(const char *name) {
    if (!name) return NULL;
    for (int i = 0; i < NCONTROLS; i++)
        if (strcmp(CONTROLS[i].name, name) == 0) return &CONTROLS[i];
    return NULL;
}

const char *cuvc_last_error(void) { return g_error; }

// ---------- USB ----------

static IOReturn uvc_req(cuvc_device_t *d, int dir_in, uint8_t req, uint8_t sel, uint8_t unit,
                        void *buf, uint16_t len) {
    IOUSBDevRequestTO r;
    memset(&r, 0, sizeof(r));
    r.bmRequestType = USBmakebmRequestType(dir_in ? kUSBIn : kUSBOut, kUSBClass, kUSBInterface);
    r.bRequest = req;
    r.wValue = (uint16_t)(sel << 8);
    r.wIndex = (uint16_t)((unit << 8) | d->ifnum);
    r.wLength = len;
    r.pData = buf;
    r.noDataTimeout = REQUEST_TIMEOUT_MS;
    r.completionTimeout = REQUEST_TIMEOUT_MS;
    if (d->intf) return (*d->intf)->ControlRequestTO(d->intf, 0, &r);
    if (d->dev) return (*d->dev)->DeviceRequestTO(d->dev, &r);
    return kIOReturnNoDevice;
}

static long decode(const uint8_t *b, int len, int sgn) {
    uint32_t v = 0;
    for (int i = 0; i < len; i++) v |= ((uint32_t)b[i]) << (8 * i);
    if (sgn && len == 1) return (int8_t)v;
    if (sgn && len == 2) return (int16_t)v;
    if (sgn && len == 4) return (int32_t)v;
    return (long)v;
}

int cuvc_supported(const cuvc_device_t *d, const cuvc_control_t *c) {
    if (!d || !c || d->unit[c->kind] < 0) return 0;
    int byte = c->bit / 8, bit = c->bit % 8;
    return byte < d->bmlen[c->kind] && ((d->bm[c->kind][byte] >> bit) & 1);
}

int cuvc_get(cuvc_device_t *d, const cuvc_control_t *c, int req, long *out) {
    if (!d || !c || d->unit[c->kind] < 0) return (int)kIOReturnBadArgument;
    uint8_t buf[8] = {0};
    IOReturn kr = uvc_req(d, 1, (uint8_t)req, c->sel, (uint8_t)d->unit[c->kind], buf, c->len);
    if (kr == kIOReturnSuccess && out) *out = decode(buf, c->len, c->sgn);
    return (int)kr;
}

int cuvc_set(cuvc_device_t *d, const cuvc_control_t *c, long value) {
    if (!d || !c || d->unit[c->kind] < 0) return (int)kIOReturnBadArgument;
    uint8_t buf[8] = {0};
    uint32_t u = (uint32_t)value;
    for (int i = 0; i < c->len; i++) buf[i] = (uint8_t)(u >> (8 * i));
    return (int)uvc_req(d, 0, UVC_SET_CUR, c->sel, (uint8_t)d->unit[c->kind], buf, c->len);
}

// ---------- open / close ----------

static CFMutableDictionaryRef match_device(const char *cls, int vid, int pid) {
    CFMutableDictionaryRef m = IOServiceMatching(cls);
    if (!m) return NULL;
    CFNumberRef v = CFNumberCreate(NULL, kCFNumberIntType, &vid);
    CFNumberRef p = CFNumberCreate(NULL, kCFNumberIntType, &pid);
    CFDictionarySetValue(m, CFSTR(kUSBVendorID), v);
    CFDictionarySetValue(m, CFSTR(kUSBProductID), p);
    CFRelease(v);
    CFRelease(p);
    return m;
}

void cuvc_close(cuvc_device_t *d) {
    if (!d) return;
    if (d->intf) (*d->intf)->Release(d->intf);
    if (d->dev) (*d->dev)->Release(d->dev);
    free(d);
}

static cuvc_device_t *fail(cuvc_device_t *d, const char *msg, int code) {
    snprintf(g_error, sizeof(g_error), "%s (0x%08x)", msg, code);
    cuvc_close(d);
    return NULL;
}

cuvc_device_t *cuvc_open(int vid, int pid, int verbose) {
    g_error[0] = 0;
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, match_device("IOUSBHostDevice", vid, pid));
    if (!svc) svc = IOServiceGetMatchingService(kIOMainPortDefault, match_device("IOUSBDevice", vid, pid));
    if (!svc) {
        snprintf(g_error, sizeof(g_error), "カメラが見つからない (vendor=0x%04x product=0x%04x)", vid, pid);
        return NULL;
    }

    cuvc_device_t *d = calloc(1, sizeof(*d));
    if (!d) {
        IOObjectRelease(svc);
        return NULL;
    }
    d->unit[0] = d->unit[1] = -1;

    IOCFPlugInInterface **plug = NULL;
    SInt32 score = 0;
    kern_return_t kr = IOCreatePlugInInterfaceForService(svc, kIOUSBDeviceUserClientTypeID,
                                                         kIOCFPlugInInterfaceID, &plug, &score);
    IOObjectRelease(svc);
    if (kr != kIOReturnSuccess || !plug) return fail(d, "device plugin 作成失敗", kr);
    HRESULT hr = (*plug)->QueryInterface(plug, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID), (LPVOID *)&d->dev);
    (*plug)->Release(plug);
    if (hr || !d->dev) return fail(d, "device interface 取得失敗", (int)hr);

    // configuration descriptor を解析して、VideoControl interface と各ユニットを見つける
    IOUSBConfigurationDescriptorPtr cfg = NULL;
    kr = (*d->dev)->GetConfigurationDescriptorPtr(d->dev, 0, &cfg);
    if (kr != kIOReturnSuccess || !cfg) return fail(d, "configuration descriptor 取得失敗", kr);

    const uint8_t *p = (const uint8_t *)cfg;
    int total = USBToHostWord(cfg->wTotalLength);
    int in_vc = 0, vc_ifnum = -1;
    if (verbose)
        printf("vendor=0x%04x product=0x%04x config=%d bytes interfaces=%u\n", vid, pid, total, cfg->bNumInterfaces);

    for (int off = 0; off + 2 <= total;) {
        int len = p[off], type = p[off + 1];
        if (len < 2 || off + len > total) break;
        const uint8_t *e = p + off;
        if (type == 0x04 && len >= 9) { // INTERFACE
            in_vc = (e[5] == 0x0E && e[6] == 0x01);
            if (verbose)
                printf("interface #%u alt=%u class=0x%02x subclass=0x%02x%s\n", e[2], e[3], e[5], e[6],
                       in_vc ? "  <- VideoControl" : "");
            if (in_vc && vc_ifnum < 0) vc_ifnum = e[2];
        } else if (type == 0x24 && in_vc && len >= 4) { // CS_INTERFACE
            int kind = -1, bmoff = 0, bmlen = 0;
            if (e[2] == 0x02 && len >= 15 && (e[4] | (e[5] << 8)) == 0x0201) {
                kind = CUVC_KIND_CT;
                bmlen = e[14];
                bmoff = 15;
            } else if (e[2] == 0x05 && len >= 8) {
                kind = CUVC_KIND_PU;
                bmlen = e[7];
                bmoff = 8;
            }
            if (kind >= 0) {
                if (bmlen > 8) bmlen = 8;
                if (bmoff + bmlen > len) bmlen = len - bmoff;
                d->unit[kind] = e[3];
                d->bmlen[kind] = bmlen;
                memcpy(d->bm[kind], e + bmoff, (size_t)bmlen);
                if (verbose) {
                    printf("  %s id=%u bmControls=", kind == CUVC_KIND_PU ? "processing unit" : "camera terminal", e[3]);
                    for (int i = 0; i < bmlen; i++) printf("%02x ", d->bm[kind][i]);
                    printf("\n");
                }
            } else if (verbose && e[2] == 0x06 && len >= 22) {
                printf("  extension unit id=%u numControls=%u guid=", e[3], e[20]);
                for (int i = 0; i < 16; i++) printf("%02x", e[4 + i]);
                printf("\n");
            }
        }
        off += len;
    }
    if (vc_ifnum < 0) return fail(d, "VideoControl interface が見つからない", 0);
    d->ifnum = (uint8_t)vc_ifnum;

    // VideoControl interface のハンドルを取る。USBInterfaceOpen はしない。
    IOUSBFindInterfaceRequest fr;
    fr.bInterfaceClass = 0x0E;
    fr.bInterfaceSubClass = 0x01;
    fr.bInterfaceProtocol = kIOUSBFindInterfaceDontCare;
    fr.bAlternateSetting = kIOUSBFindInterfaceDontCare;
    io_iterator_t it = 0;
    kr = (*d->dev)->CreateInterfaceIterator(d->dev, &fr, &it);
    if (kr == kIOReturnSuccess && it) {
        io_service_t isvc = IOIteratorNext(it);
        if (isvc) {
            IOCFPlugInInterface **iplug = NULL;
            kr = IOCreatePlugInInterfaceForService(isvc, kIOUSBInterfaceUserClientTypeID,
                                                   kIOCFPlugInInterfaceID, &iplug, &score);
            IOObjectRelease(isvc);
            if (kr == kIOReturnSuccess && iplug) {
                (*iplug)->QueryInterface(iplug, CFUUIDGetUUIDBytes(kIOUSBInterfaceInterfaceID), (LPVOID *)&d->intf);
                (*iplug)->Release(iplug);
            }
        }
        IOObjectRelease(it);
    }
    if (verbose) printf("VideoControl interface #%u, 経路=%s\n", d->ifnum, d->intf ? "interface" : "device");
    return d;
}
