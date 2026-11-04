// nvidia-smi for macOS/NVK, part of the SMCNvidiaGPU project.
//
// Native C, no runtime dependency beyond the system frameworks.  GPU identity
// comes from IOKit (IOPCIDevice); live counters come from the SMCNvidiaGPU
// kext's kern.nvg* sysctls, falling back to the NVAccel IOAccelerator
// PerformanceStatistics dictionary when the kext is not loaded.
//
//     clang -O2 -framework IOKit -framework CoreFoundation -framework CoreGraphics \
//           -o nvidia-smi nvidia-smi.c
//
// MIT licensed, same as the rest of the repository.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <time.h>
#include <dlfcn.h>
#include <libproc.h>
#include <sys/sysctl.h>
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <IOKit/IOKitLib.h>

#define VERSION "1.2 (NVK)"

static const char *THROTTLE_NAMES[] = {
    "idle", "app-clock", "sw-power-cap", "hw-slowdown", "sync-boost",
    "sw-thermal", "hw-thermal", "power-brakes", "display-clock",
    "board-limit", "reliability",
};
#define THROTTLE_NAMES_N ((int)(sizeof(THROTTLE_NAMES) / sizeof(THROTTLE_NAMES[0])))

/* ---------- data ---------- */

typedef struct {
    char name[128];
    char bus[64];
    int mem_total_mib;
    int mem_used_mib;
    int temp;
    int vram_temp;
    double power;          /* instant when available, else average */
    double power_avg;
    double power_instant;  /* < 0 when unknown */
    double power_module;
    double tgp;
    double power_limit;
    int util;
    double util_fb, util_enc, util_dec, util_jpg, util_ofa;
    int have_fb, have_enc, have_dec, have_jpg, have_ofa;
    int pstate;            /* -1 when unknown */
    int gfxclk, memclk, smclk, nvdclk;
    int fan_rpm[8];
    int fan_count;
    int fan_max;
    int fan_pct;           /* -1 when unknown */
    int disp_active;
    int pcie_gen, pcie_width, pcie_width_max;
    long long pcie_errs[8];
    long long ecc_corr, ecc_uncorr;
    int throttle;
    int have_throttle;
    long long bar1_total, bar1_free;
    char vbios[64];
    int live;
} gpu_info;

static int si_int(const char *name, long long *out)
{
    long long value = 0;
    size_t len = sizeof(value);
    if (sysctlbyname(name, &value, &len, NULL, 0) != 0) return 0;
    *out = value;
    return 1;
}

static int si_str(const char *name, char *buf, size_t buflen)
{
    size_t len = buflen;
    if (sysctlbyname(name, buf, &len, NULL, 0) != 0) return 0;
    if (len > 0 && buf[len - 1] == '\0') return 1;
    if (len < buflen) buf[len] = '\0';
    return 1;
}

static int si_or(const char *name, int fallback)
{
    long long v;
    return si_int(name, &v) ? (int)v : fallback;
}

/* Reads a string property, CFNumber as text, or data as bytes. */
static int ioreg_prop(io_registry_entry_t entry, const char *key, char *buf, size_t buflen, long long *num, int *is_num)
{
    CFStringRef cfkey = CFStringCreateWithCString(kCFAllocatorDefault, key, kCFStringEncodingUTF8);
    if (!cfkey) return 0;
    CFTypeRef prop = IORegistryEntryCreateCFProperty(entry, cfkey, kCFAllocatorDefault, 0);
    CFRelease(cfkey);
    if (!prop) return 0;
    int ok = 0;
    CFTypeID tid = CFGetTypeID(prop);
    if (tid == CFStringGetTypeID()) {
        ok = CFStringGetCString((CFStringRef)prop, buf, (CFIndex)buflen, kCFStringEncodingUTF8);
    } else if (tid == CFNumberGetTypeID()) {
        long long v = 0;
        if (CFNumberGetValue((CFNumberRef)prop, kCFNumberLongLongType, &v)) {
            if (num) *num = v;
            if (is_num) *is_num = 1;
            snprintf(buf, buflen, "%lld", v);
            ok = 1;
        }
    } else if (tid == CFDataGetTypeID()) {
        CFDataRef d = (CFDataRef)prop;
        CFIndex n = CFDataGetLength(d);
        const UInt8 *p = CFDataGetBytePtr(d);
        CFIndex copy = n < (CFIndex)buflen - 1 ? n : (CFIndex)buflen - 1;
        memcpy(buf, p, (size_t)copy);
        buf[copy] = '\0';
        ok = 1;
    }
    CFRelease(prop);
    return ok;
}

static void find_pci_gpu(gpu_info *g)
{
    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOPCIDevice"), &it) != KERN_SUCCESS) return;
    io_registry_entry_t entry;
    while ((entry = IOIteratorNext(it))) {
        char model[128] = {0};
        long long vram = 0;
        int is_num = 0;
        if (ioreg_prop(entry, "model", model, sizeof(model), NULL, NULL) && strstr(model, "NVIDIA")) {
            char bus[64] = {0};
            ioreg_prop(entry, "pcidebug", bus, sizeof(bus), NULL, NULL);
            ioreg_prop(entry, "VRAM,totalsize", model, 0, &vram, &is_num); /* numeric probe, keeps name below */
            strncpy(g->name, model, sizeof(g->name) - 1);
            if (bus[0]) snprintf(g->bus, sizeof(g->bus), "%s", bus);
            if (vram > 0) g->mem_total_mib = (int)((vram + 1048575) / 1048576);
            IOObjectRelease(entry);
            break;
        }
        IOObjectRelease(entry);
    }
    IOObjectRelease(it);
}

static CFDictionaryRef accel_stats(void)
{
    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &it) != KERN_SUCCESS) return NULL;
    CFDictionaryRef stats = NULL;
    io_registry_entry_t entry = IOIteratorNext(it);
    if (entry) {
        CFTypeRef prop = IORegistryEntryCreateCFProperty(entry, CFSTR("PerformanceStatistics"), kCFAllocatorDefault, 0);
        if (prop && CFGetTypeID(prop) == CFDictionaryGetTypeID()) stats = (CFDictionaryRef)prop;
        else if (prop) CFRelease(prop);
        IOObjectRelease(entry);
    }
    IOObjectRelease(it);
    return stats;
}

static double accel_number(CFDictionaryRef stats, const char *key, double fallback)
{
    if (!stats) return fallback;
    CFStringRef cfkey = CFStringCreateWithCString(kCFAllocatorDefault, key, kCFStringEncodingUTF8);
    if (!cfkey) return fallback;
    CFTypeRef v = CFDictionaryGetValue(stats, cfkey);
    CFRelease(cfkey);
    if (!v || CFGetTypeID(v) != CFNumberGetTypeID()) return fallback;
    long long n = 0;
    CFNumberGetValue((CFNumberRef)v, kCFNumberLongLongType, &n);
    return (double)n;
}

static void driver_version(char *buf, size_t buflen)
{
    snprintf(buf, buflen, "N/A");
    FILE *f = fopen("/Library/NullMoth/driver-version", "r");
    if (!f) return;
    if (fgets(buf, (int)buflen, f)) {
        size_t n = strlen(buf);
        while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r')) buf[--n] = '\0';
    } else {
        snprintf(buf, buflen, "N/A");
    }
    fclose(f);
}

static void cuda_version(char *buf, size_t buflen)
{
    snprintf(buf, buflen, "N/A");
    const char *paths[3];
    char home[512] = {0};
    const char *h = getenv("HOME");
    if (h) snprintf(home, sizeof(home), "%s/Library/Application Support/GeekAudio/NVK-CUDA-SDK/current/bin/libcuda.dylib", h);
    paths[0] = home[0] ? home : NULL;
    paths[1] = "/Library/GPUBundles/nvmtl/libcuda_nvk.dylib";
    paths[2] = NULL;
    for (int i = 0; paths[i]; i++) {
        if (access(paths[i], R_OK) != 0) continue;
        void *lib = dlopen(paths[i], RTLD_LAZY | RTLD_LOCAL);
        if (!lib) continue;
        int (*getver)(int *) = (int (*)(int *))dlsym(lib, "cuDriverGetVersion");
        int v = 0;
        if (getver && getver(&v) == 0 && v > 0) {
            snprintf(buf, buflen, "%d.%d", v / 1000, (v % 1000) / 10);
            dlclose(lib);
            return;
        }
        dlclose(lib);
    }
}


/* VRAM total as CUDA reports it (dev 0), 0 when CUDA is unavailable. */
static int cuda_total_mib(void)
{
    const char *paths[3];
    char home[512] = {0};
    const char *h = getenv("HOME");
    if (h) snprintf(home, sizeof(home), "%s/Library/Application Support/GeekAudio/NVK-CUDA-SDK/current/bin/libcuda.dylib", h);
    paths[0] = home[0] ? home : NULL;
    paths[1] = "/Library/GPUBundles/nvmtl/libcuda_nvk.dylib";
    paths[2] = NULL;

    for (int i = 0; paths[i]; i++) {
        if (access(paths[i], R_OK) != 0) continue;
        void *lib = dlopen(paths[i], RTLD_LAZY | RTLD_LOCAL);
        if (!lib) continue;
        int (*init)(unsigned) = (int (*)(unsigned))dlsym(lib, "cuInit");
        int (*count)(int *) = (int (*)(int *))dlsym(lib, "cuDeviceGetCount");
        int (*getdev)(int *, int) = (int (*)(int *, int))dlsym(lib, "cuDeviceGet");
        int (*total)(size_t *, int) = (int (*)(size_t *, int))dlsym(lib, "cuDeviceTotalMem_v2");
        if (!total) total = (int (*)(size_t *, int))dlsym(lib, "cuDeviceTotalMem");
        int mib = 0;
        if (init && count && getdev && total && init(0) == 0) {
            int n = 0;
            if (count(&n) == 0 && n > 0) {
                int dev = 0;
                size_t bytes = 0;
                if (getdev(&dev, 0) == 0 && total(&bytes, dev) == 0 && bytes > 0)
                    mib = (int)(bytes / 1048576);
            }
        }
        dlclose(lib);
        if (mib > 0) return mib;
    }
    return 0;
}

static int display_active(void)
{
    uint32_t n = 0;
    if (CGGetOnlineDisplayList(0, NULL, &n) == kCGErrorSuccess) return n > 0;
    return 1;
}

static void fmt_bus(const char *in, char *out, size_t outlen)
{
    int a = 0, b = 0, c = 0, d = 0;
    if (sscanf(in, "%d:%d:%d.%d", &a, &b, &c, &d) == 4) {
        snprintf(out, outlen, "%08x:%02x:%02x.%x", a, b, c, d);
    } else if (sscanf(in, "%x:%x:%x.%x", &a, &b, &c, &d) == 4) {
        snprintf(out, outlen, "%08x:%02x:%02x.%x", a, b, c, d);
    } else if (sscanf(in, "%d:%d:%d", &a, &b, &c) == 3) {
        /* macOS pcidebug: bus:device:function */
        snprintf(out, outlen, "%08x:%02x:%02x.0", 0, a, b);
    } else {
        snprintf(out, outlen, "%s", in);
    }
}

static void gather(gpu_info *g)
{
    memset(g, 0, sizeof(*g));
    g->power_instant = -1;
    g->power_module = -1;
    g->tgp = -1;
    g->pstate = -1;
    g->fan_pct = -1;
    snprintf(g->name, sizeof(g->name), "NVIDIA GPU");
    find_pci_gpu(g);

    char tmp[128];
    if (si_str("kern.nvgpumodel", tmp, sizeof(tmp)) && tmp[0]) snprintf(g->name, sizeof(g->name), "%s", tmp);

    long long v;
    int nvk_total = 0;
    if (si_int("kern.nvgvramtotal", &v) && v > 0) nvk_total = (int)v;
    if (!g->mem_total_mib) g->mem_total_mib = nvk_total;
    g->mem_used_mib = si_or("kern.nvgvramused", 0);

    CFDictionaryRef stats = accel_stats();
    if (!g->mem_used_mib) g->mem_used_mib = (int)(accel_number(stats, "vramUsedBytes", 0) / 1048576.0);
    if (!g->mem_total_mib) g->mem_total_mib = (int)(accel_number(stats, "vramTotalBytes", 0) / 1048576.0);
    {
        /* CUDA first, then our kext, then IOAccel, then the IORegistry hint. */
        int cuda_mib = cuda_total_mib();
        if (cuda_mib > 0) g->mem_total_mib = cuda_mib;
        else if (nvk_total > 0) g->mem_total_mib = nvk_total;
    }

    g->temp = si_or("kern.nvgputemp", (int)accel_number(stats, "Temperature(C)", 0));
    g->vram_temp = si_or("kern.nvgpuvramtemp", 0);

    long long pw = 0, ip = 0, ipm = 0, tgp = 0, pl = 0;
    g->power_avg = si_int("kern.nvgpupower", &pw) ? pw / 1000.0 : accel_number(stats, "Power(W)", 0);
    g->power = g->power_avg;
    if (si_int("kern.nvgpuinstpower", &ip) && ip > 0) {
        g->power_instant = ip / 1000.0;
        g->power = g->power_instant;
    }
    if (si_int("kern.nvgpuinstpower_mod", &ipm) && ipm > 0) g->power_module = ipm / 1000.0;
    if (si_int("kern.nvgputgp", &tgp) && tgp > 0) g->tgp = tgp / 1000.0;
    g->power_limit = si_int("kern.nvgpupwrlimit", &pl) && pl > 0 ? pl / 1000.0
                                                                : accel_number(stats, "Power Limit(W)", 0);

    long long u = 0;
    g->util = si_int("kern.nvgutil", &u) ? (int)((u + 50) / 100) : (int)accel_number(stats, "GPU Core Utilization %", 0);

#define PCT(field, have, name) do { long long _v; if (si_int(name, &_v)) { g->field = _v / 100.0; g->have = 1; } } while (0)
    PCT(util_fb, have_fb, "kern.nvgutilfb");
    PCT(util_enc, have_enc, "kern.nvgutilenc");
    PCT(util_dec, have_dec, "kern.nvgutildec");
    PCT(util_jpg, have_jpg, "kern.nvgutiljpg");
    PCT(util_ofa, have_ofa, "kern.nvgutilofa");
#undef PCT

    long long ps = 0;
    if (si_int("kern.nvgpstate", &ps)) g->pstate = (int)ps;
    else g->pstate = g->util > 5 ? 0 : 8;

    g->gfxclk = si_or("kern.nvggpcclk", (int)accel_number(stats, "Core Clock(MHz)", 0));
    g->memclk = si_or("kern.nvgdramclk", (int)accel_number(stats, "Memory Clock(MHz)", 0));
    g->smclk = si_or("kern.nvgpusmclk", 0);
    g->nvdclk = si_or("kern.nvgnvdclk", 0);

    for (int i = 0; i < 8; i++) {
        char key[32];
        snprintf(key, sizeof(key), "kern.nvgpufan%d", i);
        long long rpm = 0;
        if (si_int(key, &rpm) && rpm > 0) g->fan_rpm[g->fan_count++] = (int)rpm;
    }
    g->fan_max = si_or("kern.nvgpufanmax", 0);
    int fan = si_or("kern.nvgpufan", g->fan_count > 0 ? g->fan_rpm[0] : 0);
    if (g->fan_max > 0 && fan > 0) g->fan_pct = (int)((fan * 100.0 / g->fan_max) + 0.5);
    else {
        double p = accel_number(stats, "Fan Speed(%)", -1);
        if (p >= 0) g->fan_pct = (int)p;
    }

    g->disp_active = display_active();
    g->pcie_gen = si_or("kern.nvgpupciegen", 0);
    g->pcie_width = si_or("kern.nvgpupciewidth", 0);
    g->pcie_width_max = si_or("kern.nvgpupciewidthmax", g->pcie_width);
    const char *err_keys[8] = {"kern.nvgpupcie_linecode", "kern.nvgpupcie_crc", "kern.nvgpupcie_naks",
                               "kern.nvgpupcie_l0s", "kern.nvgpupcie_corr", "kern.nvgpupcie_nonfatal",
                               "kern.nvgpupcie_fatal", "kern.nvgpupcie_unsupported"};
    for (int i = 0; i < 8; i++) {
        long long e = 0;
        si_int(err_keys[i], &e);
        g->pcie_errs[i] = e;
    }
    g->ecc_corr = si_or("kern.nvgpuecccorr", 0);
    g->ecc_uncorr = si_or("kern.nvgpueccuncorr", 0);
    if (si_int("kern.nvgputhrottle", &v)) { g->have_throttle = 1; g->throttle = (int)v; }
    g->bar1_total = si_or("kern.nvgpubar1total", 0);
    g->bar1_free = si_or("kern.nvgpubar1free", 0);
    si_str("kern.nvgpuvbios", g->vbios, sizeof(g->vbios));
    g->live = si_or("kern.nvgpulive", 0);

    if (stats) CFRelease(stats);
}

/* ---------- text helpers ---------- */

static const char *throttle_text(const gpu_info *g, char *buf, size_t buflen)
{
    if (!g->have_throttle) return "N/A";
    if (g->throttle == 0) return "none";
    if (g->throttle == 0x400) return "none (reliability flag)";
    size_t used = 0;
    buf[0] = '\0';
    for (int i = 0; i < THROTTLE_NAMES_N; i++) {
        if (g->throttle & (1 << i)) {
            int n = snprintf(buf + used, buflen - used, "%s%s", used ? ", " : "", THROTTLE_NAMES[i]);
            if (n > 0) used += (size_t)n;
            if (used >= buflen) break;
        }
    }
    if (!used) snprintf(buf, buflen, "0x%x", g->throttle);
    return buf;
}

/* ---------- processes ---------- */

typedef struct { int pid; int util; char name[64]; } proc_row;

static int proc_list(proc_row *rows, int max)
{
    int n = 0;
    for (int i = 0; i < 5 && n < max; i++) {
        char key[40];
        long long pid = 0, util = 0;
        snprintf(key, sizeof(key), "kern.nvgpuprocpid%d", i);
        if (!si_int(key, &pid) || pid <= 0) continue;
        snprintf(key, sizeof(key), "kern.nvgpuprocutil%d", i);
        if (!si_int(key, &util)) util = 0;
        rows[n].pid = (int)pid;
        rows[n].util = (int)util;
        char path[4096] = {0};
        if (proc_pidpath((int)pid, path, sizeof(path)) > 0) {
            const char *base = strrchr(path, '/');
            snprintf(rows[n].name, sizeof(rows[n].name), "%s", base ? base + 1 : path);
        } else {
            snprintf(rows[n].name, sizeof(rows[n].name), "pid %d", (int)pid);
        }
        n++;
    }
    return n;
}

/* ---------- output ---------- */

/* Linux nvidia-smi uses a 89-character box: 41 + 1 + 22 + 1 + 22 columns. */
#define COL_A 41
#define COL_B 22
#define COL_C 22
#define BOX_IN 87

static void szstr(char *dst, size_t dstlen, const char *src, int width)
{
    snprintf(dst, dstlen, "%-*.*s", width, width, src);
}

static void row3(const char *a, const char *b, const char *c)
{
    char pa[128], pb[128], pc[128];
    szstr(pa, sizeof(pa), a, COL_A);
    szstr(pb, sizeof(pb), b, COL_B);
    szstr(pc, sizeof(pc), c, COL_C);
    printf("|%s|%s|%s|\n", pa, pb, pc);
}

/* "+-----+------+------+" used both as a separator and as the outer border. */
static void rule3(const char *ch)
{
    putchar('|');
    for (int i = 0; i < COL_A; i++) fputs(ch, stdout);
    putchar('+');
    for (int i = 0; i < COL_B; i++) fputs(ch, stdout);
    putchar('+');
    for (int i = 0; i < COL_C; i++) fputs(ch, stdout);
    printf("|\n");
}

static void rule3close(const char *ch)
{
    putchar('+');
    for (int i = 0; i < COL_A; i++) fputs(ch, stdout);
    putchar('+');
    for (int i = 0; i < COL_B; i++) fputs(ch, stdout);
    putchar('+');
    for (int i = 0; i < COL_C; i++) fputs(ch, stdout);
    printf("+\n");
}

static void rule89(const char *ch)
{
    putchar('+');
    for (int i = 0; i < BOX_IN; i++) fputs(ch, stdout);
    printf("+\n");
}

static void box89(const char *text)
{
    printf("|%-*.*s|\n", BOX_IN, BOX_IN, text);
}

static void print_table(const gpu_info *g, const char *drv, const char *cuda)
{
    char bus[64];
    fmt_bus(g->bus, bus, sizeof(bus));
    if (!bus[0]) snprintf(bus, sizeof(bus), "00000000:01:00.0");

    time_t now = time(NULL);
    char ts[64];
    strftime(ts, sizeof(ts), "%a %b %e %H:%M:%S %Y", localtime(&now));
    printf("%s\n", ts);

    char head[160];
    snprintf(head, sizeof(head), " NVIDIA-SMI %-22s Driver Version: %-12s CUDA Version: %s",
             VERSION, drv, cuda);
    rule89("-");
    box89(head);
    rule3("-");

    row3(" GPU  Name                 Persistence-M", " Bus-Id        Disp.A", " Volatile Uncorr. ECC");
    row3(" Fan  Temp   Perf          Pwr:Usage/Cap", "         Memory-Usage ", " GPU-Util  Compute M.");
    row3("", "", "               MIG M. ");
    rule3("=");

    char a1[128], b1[128], c1[128];
    snprintf(a1, sizeof(a1), "%4d  %-30.30s Off ", 0, g->name);
    snprintf(b1, sizeof(b1), " %16s  %-3s", bus, g->disp_active ? "On" : "Off");
    snprintf(c1, sizeof(c1), "%21s", "N/A");
    row3(a1, b1, c1);

    char fan[16], perf[8], prefix[64], pwr[32], a2[128], b2[128], c2[128];
    if (g->fan_pct >= 0) snprintf(fan, sizeof(fan), "%3d%%", g->fan_pct);
    else snprintf(fan, sizeof(fan), "n/a");
    if (g->pstate >= 0) snprintf(perf, sizeof(perf), "P%d", g->pstate);
    else snprintf(perf, sizeof(perf), "N/A");
    snprintf(prefix, sizeof(prefix), "%s  %3dC   %-2s", fan, g->temp, perf);
    snprintf(pwr, sizeof(pwr), "%5.0fW / %3.0fW", g->power, g->power_limit);
    int gap = COL_A - 1 - (int)strlen(prefix) - (int)strlen(pwr);
    if (gap < 0) gap = 0;
    snprintf(a2, sizeof(a2), "%s%*s%s ", prefix, gap, "", pwr);
    snprintf(b2, sizeof(b2), " %5dMiB / %6dMiB ", g->mem_used_mib, g->mem_total_mib);
    snprintf(c2, sizeof(c2), "%6d%%      Default ", g->util);
    row3(a2, b2, c2);

    snprintf(c2, sizeof(c2), "%21s", "N/A");
    row3("", "", c2);
    rule3close("-");

    /* Processes: same 89-character box, Linux-like columns. */
    proc_row rows[5];
    int nrows = proc_list(rows, 5);
    rule89("-");
    box89(" Processes:");
    {
        char hdr[160];
        snprintf(hdr, sizeof(hdr), "  %3s  %7s   %4s   %-36s %-4s       %s",
                 "GPU", "PID", "Type", "Process name", "GR%*", "GPU Memory");
        box89(hdr);
    }
    printf("|");
    for (int i = 0; i < BOX_IN; i++) fputs("=", stdout);
    printf("|\n");
    if (!nrows) {
        box89("  No running compute processes found (SMCNvidiaGPU reports none)");
    } else {
        for (int i = 0; i < nrows; i++) {
            char line[160];
            snprintf(line, sizeof(line), "  %3d  %7d   %4s   %-36.36s %3d %%       N/A",
                     0, rows[i].pid, "C", rows[i].name, rows[i].util);
            box89(line);
        }
    }
    rule89("-");
    if (nrows) printf("  * GR%% is the peak of the last 5 RUSD procUtil samples, not instantaneous.\n");
}

static void print_list(const gpu_info *g)
{
    char bus[64];
    fmt_bus(g->bus, bus, sizeof(bus));
    printf("GPU 0: %s (PCI: %s, UUID: N/A)\n", g->name, bus);
}

static void print_query(const gpu_info *g, const char *drv, const char *cuda, char **fields, int nfields)
{
    for (int i = 0; i < nfields; i++) {
        const char *f = fields[i];
        char out[256];
        if (!strcmp(f, "name") || !strcmp(f, "product_name")) snprintf(out, sizeof(out), "%s", g->name);
        else if (!strcmp(f, "uuid") || !strcmp(f, "serial")) snprintf(out, sizeof(out), "N/A");
        else if (!strcmp(f, "driver_version")) snprintf(out, sizeof(out), "%s", drv);
        else if (!strcmp(f, "cuda_version")) snprintf(out, sizeof(out), "%s", cuda);
        else if (!strcmp(f, "vbios_version")) snprintf(out, sizeof(out), "%s", g->vbios[0] ? g->vbios : "N/A");
        else if (!strcmp(f, "memory.total")) snprintf(out, sizeof(out), "%d MiB", g->mem_total_mib);
        else if (!strcmp(f, "memory.used")) snprintf(out, sizeof(out), "%d MiB", g->mem_used_mib);
        else if (!strcmp(f, "memory.free")) snprintf(out, sizeof(out), "%d MiB", g->mem_total_mib - g->mem_used_mib);
        else if (!strcmp(f, "utilization.gpu")) snprintf(out, sizeof(out), "%d %%", g->util);
        else if (!strcmp(f, "utilization.memory")) g->have_fb ? snprintf(out, sizeof(out), "%.2f %%", g->util_fb) : snprintf(out, sizeof(out), "N/A %%");
        else if (!strcmp(f, "utilization.encoder")) g->have_enc ? snprintf(out, sizeof(out), "%.2f %%", g->util_enc) : snprintf(out, sizeof(out), "N/A %%");
        else if (!strcmp(f, "utilization.decoder")) g->have_dec ? snprintf(out, sizeof(out), "%.2f %%", g->util_dec) : snprintf(out, sizeof(out), "N/A %%");
        else if (!strcmp(f, "utilization.jpeg")) g->have_jpg ? snprintf(out, sizeof(out), "%.2f %%", g->util_jpg) : snprintf(out, sizeof(out), "N/A %%");
        else if (!strcmp(f, "utilization.ofa")) g->have_ofa ? snprintf(out, sizeof(out), "%.2f %%", g->util_ofa) : snprintf(out, sizeof(out), "N/A %%");
        else if (!strcmp(f, "temperature.gpu")) snprintf(out, sizeof(out), "%d", g->temp);
        else if (!strcmp(f, "temperature.memory")) g->vram_temp ? snprintf(out, sizeof(out), "%d", g->vram_temp) : snprintf(out, sizeof(out), "N/A");
        else if (!strcmp(f, "fan.speed")) g->fan_pct >= 0 ? snprintf(out, sizeof(out), "%d %%", g->fan_pct) : snprintf(out, sizeof(out), "N/A");
        else if (!strcmp(f, "fan.speed.rpm")) {
            out[0] = '\0';
            for (int k = 0; k < g->fan_count; k++) {
                char part[16];
                snprintf(part, sizeof(part), "%s%d", k ? " " : "", g->fan_rpm[k]);
                strncat(out, part, sizeof(out) - strlen(out) - 1);
            }
            if (!out[0]) snprintf(out, sizeof(out), "N/A");
        }
        else if (!strcmp(f, "power.draw")) snprintf(out, sizeof(out), "%.2f W", g->power);
        else if (!strcmp(f, "power.draw.instant")) g->power_instant > 0 ? snprintf(out, sizeof(out), "%.2f W", g->power_instant) : snprintf(out, sizeof(out), "N/A");
        else if (!strcmp(f, "power.limit")) snprintf(out, sizeof(out), "%.2f W", g->power_limit);
        else if (!strcmp(f, "tgp") || !strcmp(f, "power.tgp")) g->tgp > 0 ? snprintf(out, sizeof(out), "%.2f W", g->tgp) : snprintf(out, sizeof(out), "N/A");
        else if (!strcmp(f, "power.draw.module")) g->power_module > 0 ? snprintf(out, sizeof(out), "%.2f W", g->power_module) : snprintf(out, sizeof(out), "N/A");
        else if (!strcmp(f, "clocks.current.graphics")) snprintf(out, sizeof(out), "%d MHz", g->gfxclk);
        else if (!strcmp(f, "clocks.current.memory")) snprintf(out, sizeof(out), "%d MHz", g->memclk);
        else if (!strcmp(f, "clocks.current.sm")) g->smclk ? snprintf(out, sizeof(out), "%d MHz", g->smclk) : snprintf(out, sizeof(out), "N/A");
        else if (!strcmp(f, "pstate")) g->pstate >= 0 ? snprintf(out, sizeof(out), "P%d", g->pstate) : snprintf(out, sizeof(out), "N/A");
        else if (!strcmp(f, "pci.bus_id")) { char bus[64]; fmt_bus(g->bus, bus, sizeof(bus)); snprintf(out, sizeof(out), "%s", bus); }
        else if (!strcmp(f, "pci.domain")) snprintf(out, sizeof(out), "0");
        else if (!strcmp(f, "pcie.link.gen.current")) snprintf(out, sizeof(out), "Gen%d", g->pcie_gen);
        else if (!strcmp(f, "pcie.link.width.current")) snprintf(out, sizeof(out), "x%d", g->pcie_width);
        else if (!strcmp(f, "pcie.link.width.max")) snprintf(out, sizeof(out), "x%d", g->pcie_width_max);
        else if (!strcmp(f, "ecc.errors.corrected")) snprintf(out, sizeof(out), "%lld", g->ecc_corr);
        else if (!strcmp(f, "ecc.errors.uncorrected")) snprintf(out, sizeof(out), "%lld", g->ecc_uncorr);
        else if (!strcmp(f, "throttle.reasons")) { char t[64]; snprintf(out, sizeof(out), "%s", throttle_text(g, t, sizeof(t))); }
        else if (!strcmp(f, "compute_mode")) snprintf(out, sizeof(out), "Default");
        else if (!strcmp(f, "index")) snprintf(out, sizeof(out), "0");
        else snprintf(out, sizeof(out), "N/A");
        printf("%s%s", i ? "," : "", out);
    }
    printf("\n");
}

static void print_compute_apps(char **fields, int nfields, int noheader, int csv)
{
    proc_row rows[5];
    int n = proc_list(rows, 5);
    if (csv && !noheader) {
        for (int i = 0; i < nfields; i++) printf("%s%s", i ? "," : "", fields[i]);
        printf("\n");
    }
    for (int i = 0; i < n; i++) {
        for (int k = 0; k < nfields; k++) {
            const char *f = fields[k];
            char out[128];
            if (!strcmp(f, "pid")) snprintf(out, sizeof(out), "%d", rows[i].pid);
            else if (!strcmp(f, "process_name")) snprintf(out, sizeof(out), "%s", rows[i].name);
            else if (!strcmp(f, "gpu_uuid")) snprintf(out, sizeof(out), "N/A");
            else if (!strcmp(f, "used_memory")) snprintf(out, sizeof(out), "N/A");
            else snprintf(out, sizeof(out), "N/A");
            printf("%s%s", k ? "," : "", out);
        }
        printf("\n");
    }
    if (!csv && !n) printf("No running compute processes found.\n");
}

static void print_detailed(const gpu_info *g, const char *drv, const char *cuda)
{
    char bus[64], tbuf[64];
    fmt_bus(g->bus, bus, sizeof(bus));
    printf("==============NVSMI LOG==============\n\n");
    {
        time_t now = time(NULL);
        char stamp[64];
        strftime(stamp, sizeof(stamp), "%a %b %e %H:%M:%S %Y", localtime(&now));
        printf("Timestamp                                 : %s\n", stamp);
    }
    printf("Driver Version                            : %s\n", drv);
    printf("CUDA Version                              : %s\n\n", cuda);
    printf("Attached GPUs                             : 1\n");
    printf("GPU %s\n", bus);
    printf("    Product Name                          : %s\n", g->name);
    printf("    Product Brand                         : N/A\n");
    printf("    Display Mode                          : %s\n", g->disp_active ? "Enabled" : "Disabled");
    printf("    Display Active                        : %s\n", g->disp_active ? "Enabled" : "Disabled");
    printf("    Persistence Mode                      : N/A\n");
    printf("    MIG Mode                              : N/A\n");
    printf("    Compute Mode                          : Default\n\n");

    printf("    Fan Speed                             : %s\n", g->fan_pct >= 0 ? "Supported" : "N/A");
    if (g->fan_pct >= 0) printf("        Fan                               : %d%%\n", g->fan_pct);
    for (int i = 0; i < g->fan_count; i++) printf("        Fan %d RPM                         : %d\n", i + 1, g->fan_rpm[i]);
    printf("    Performance State                     : %s\n", g->pstate >= 0 ? "Supported" : "N/A");
    if (g->pstate >= 0) printf("        P-State                           : P%d\n", g->pstate);
    printf("    GPU Operation Mode                    : N/A\n");
    printf("    Power Readings\n");
    printf("        Power Management                  : Supported\n");
    printf("        Power Draw                        : %.2f W\n", g->power);
    printf("        Power Limit                       : %.2f W\n", g->power_limit);
    if (g->power_instant > 0) printf("        Instant Power                     : %.2f W\n", g->power_instant);
    if (g->tgp > 0) printf("        TGP                               : %.2f W\n", g->tgp);
    printf("    Clocks\n");
    printf("        Graphics                          : %d MHz\n", g->gfxclk);
    printf("        SM                                : %d MHz\n", g->smclk);
    printf("        Memory                            : %d MHz\n", g->memclk);
    printf("        NVD                               : %d MHz\n", g->nvdclk);
    printf("    Temperature\n");
    printf("        GPU Current Temp                  : %d C\n", g->temp);
    if (g->vram_temp) printf("        Memory Current Temp               : %d C\n", g->vram_temp);
    printf("    Utilization\n");
    printf("        GPU                               : %d %%\n", g->util);
    if (g->have_fb) printf("        Memory                            : %.2f %%\n", g->util_fb);
    if (g->have_enc) printf("        Encoder                           : %.2f %%\n", g->util_enc);
    if (g->have_dec) printf("        Decoder                           : %.2f %%\n", g->util_dec);
    if (g->have_jpg) printf("        JPEG                              : %.2f %%\n", g->util_jpg);
    if (g->have_ofa) printf("        OFA                               : %.2f %%\n", g->util_ofa);
    printf("    ECC Mode                              : N/A\n");
    printf("        ECC Errors                        : corrected %lld, uncorrected %lld\n", g->ecc_corr, g->ecc_uncorr);
    printf("    PCI\n");
    printf("        Bus Id                            : %s\n", bus);
    printf("        Link Gen (Current)                : Gen%d\n", g->pcie_gen);
    printf("        Link Width (Current)              : x%d\n", g->pcie_width);
    printf("        Link Width (Max)                  : x%d\n", g->pcie_width_max);
    printf("    Inforom Version                       : N/A\n");
    printf("    VBIOS Version                         : %s\n", g->vbios[0] ? g->vbios : "N/A");
    printf("    Throttle Reasons                      : %s\n", throttle_text(g, tbuf, sizeof(tbuf)));
    printf("    BAR1 Memory Usage\n");
    printf("        Total                             : %lld MiB\n", g->bar1_total / 1048576);
    printf("        Used                              : %lld MiB\n", (g->bar1_total - g->bar1_free) / 1048576);
    printf("\n");
}

/* ---------- main ---------- */

static void usage(FILE *out)
{
    fprintf(out,
            "nvidia-smi for macOS/NVK, part of the SMCNvidiaGPU project.\n\n"
            "GPU identity comes from IOKit; live counters come from the SMCNvidiaGPU kext's\n"
            "kern.nvg* sysctls, falling back to the NVAccel PerformanceStatistics dictionary.\n\n"
            "Options: -L, -q, -V, dmon [-d sec] [-c count], pmon [-d sec],\n"
            "         --query-gpu=..., --query-compute-apps=..., --format=csv[,noheader]\n");
}

int main(int argc, char **argv)
{
    gpu_info g;
    char drv[64], cuda[64];

    if (argc > 1 && (!strcmp(argv[1], "-h") || !strcmp(argv[1], "--help"))) { usage(stdout); return 0; }
    if (argc > 1 && (!strcmp(argv[1], "-V") || !strcmp(argv[1], "--version"))) {
        printf("nvidia-smi %s (SMCNvidiaGPU)\n", VERSION);
        return 0;
    }

    gather(&g);
    driver_version(drv, sizeof(drv));
    cuda_version(cuda, sizeof(cuda));

    if (argc > 1 && !strcmp(argv[1], "-L")) { print_list(&g); return 0; }
    if (argc > 1 && !strcmp(argv[1], "-q")) { print_detailed(&g, drv, cuda); return 0; }

    /* --query-gpu / --query-compute-apps / --format */
    char *gpu_fields[32]; int ngpu = 0;
    char *app_fields[16]; int napp = 0;
    int noheader = 0;
    for (int i = 1; i < argc; i++) {
        if (!strncmp(argv[i], "--query-gpu=", 12)) {
            char *list = argv[i] + 12, *save = NULL;
            for (char *tok = strtok_r(list, ",", &save); tok && ngpu < 32; tok = strtok_r(NULL, ",", &save)) gpu_fields[ngpu++] = tok;
        } else if (!strncmp(argv[i], "--query-compute-apps=", 21)) {
            char *list = argv[i] + 21, *save = NULL;
            for (char *tok = strtok_r(list, ",", &save); tok && napp < 16; tok = strtok_r(NULL, ",", &save)) app_fields[napp++] = tok;
        } else if (!strncmp(argv[i], "--format=", 9)) {
            if (strstr(argv[i], "noheader")) noheader = 1;
        }
    }
    if (napp) { print_compute_apps(app_fields, napp, noheader, 1); return 0; }
    if (ngpu) { print_query(&g, drv, cuda, gpu_fields, ngpu); return 0; }

    /* dmon [-d sec] [-c count] / pmon [-d sec] */
    if (argc > 1 && (!strcmp(argv[1], "dmon") || !strcmp(argv[1], "pmon"))) {
        int dmon = !strcmp(argv[1], "dmon");
        double delay = 1.0;
        int count = 0;
        for (int i = 2; i < argc; i++) {
            if (!strcmp(argv[i], "-d") && i + 1 < argc) delay = atof(argv[++i]);
            else if (!strcmp(argv[i], "-c") && i + 1 < argc) count = atoi(argv[++i]);
        }
        if (dmon) printf("# gpu   pwr  temp    sm   mem   enc   dec  mclk  pclk    fb  bar1\n");
        else printf("# gpu        pid  type    sm   mem   enc   dec   command\n");
        for (int tick = 0; (!count || tick < count); tick++) {
            gather(&g);
            if (dmon) {
                printf("%4d %6.0f %5d %5d %5d %5d %5d %5d %5d %5d %5d\n", 0, g.power, g.temp,
                       g.have_fb ? (int)g.util_fb : 0, g.util, g.have_enc ? (int)g.util_enc : 0,
                       g.have_dec ? (int)g.util_dec : 0, g.memclk, g.gfxclk, g.util, 0);
            } else {
                proc_row rows[5];
                int n = proc_list(rows, 5);
                for (int i = 0; i < n; i++) {
                    char cmd[40];
                    snprintf(cmd, sizeof(cmd), "%.32s", rows[i].name);
                    printf("%4d %10d   %4s %5d %5d %5d %5d   %s\n", 0, rows[i].pid, "C",
                           rows[i].util, 0, 0, 0, cmd);
                }
            }
            fflush(stdout);
            if (count && tick + 1 >= count) break;
            usleep((useconds_t)(delay * 1000000));
        }
        return 0;
    }

    print_table(&g, drv, cuda);
    return 0;
}
