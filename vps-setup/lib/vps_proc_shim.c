#define _GNU_SOURCE
#include <dirent.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <unistd.h>

static int (*real_open)(const char *, int, ...) = NULL;
static int (*real_open64)(const char *, int, ...) = NULL;
static int (*real_openat)(int, const char *, int, ...) = NULL;
static int (*real_openat64)(int, const char *, int, ...) = NULL;
static FILE *(*real_fopen)(const char *, const char *) = NULL;
static FILE *(*real_fopen64)(const char *, const char *) = NULL;

static void init_syms(void) {
    if (!real_open) real_open = dlsym(RTLD_NEXT, "open");
    if (!real_open64) real_open64 = dlsym(RTLD_NEXT, "open64");
    if (!real_openat) real_openat = dlsym(RTLD_NEXT, "openat");
    if (!real_openat64) real_openat64 = dlsym(RTLD_NEXT, "openat64");
    if (!real_fopen) real_fopen = dlsym(RTLD_NEXT, "fopen");
    if (!real_fopen64) real_fopen64 = dlsym(RTLD_NEXT, "fopen64");
}

static long long read_ll(const char *path, long long def) {
    init_syms();
    FILE *f = real_fopen(path, "r");
    if (!f) return def;
    char buf[64];
    long long v = def;
    if (fgets(buf, sizeof(buf), f)) {
        if (strncmp(buf, "max", 3) != 0) v = atoll(buf);
    }
    fclose(f);
    return v;
}

static long long read_memstat_key(const char *key) {
    init_syms();
    FILE *f = real_fopen("/sys/fs/cgroup/memory.stat", "r");
    if (!f) return 0;
    char k[64];
    long long v = 0, res = 0;
    while (fscanf(f, "%63s %lld", k, &v) == 2) {
        if (strcmp(k, key) == 0) { res = v; break; }
    }
    fclose(f);
    return res;
}

static double get_container_uptime(void) {
    init_syms();
    double host_up = 0.0;
    FILE *f = real_fopen("/proc/uptime", "r");
    if (f) {
        if (fscanf(f, "%lf", &host_up) != 1) host_up = 0.0;
        fclose(f);
    }
    FILE *f1 = real_fopen("/proc/1/stat", "r");
    if (!f1) return host_up;
    char buf[1024];
    if (fgets(buf, sizeof(buf), f1)) {
        char *rp = strrchr(buf, ')');
        if (rp) {
            char *p = rp + 2;
            long long start_ticks = 0;
            int field = 0;
            char *tok = strtok(p, " ");
            while (tok) {
                if (field == 19) { start_ticks = atoll(tok); break; }
                tok = strtok(NULL, " ");
                field++;
            }
            long clk = sysconf(_SC_CLK_TCK);
            if (clk > 0 && start_ticks > 0) {
                double cu = host_up - ((double)start_ticks / (double)clk);
                if (cu >= 0.0) { fclose(f1); return cu; }
            }
        }
    }
    fclose(f1);
    return host_up;
}

static void count_container_procs(int *running, int *total) {
    *running = 1; *total = 1;
    DIR *d = opendir("/proc");
    if (!d) return;
    int r = 0, t = 0;
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (de->d_name[0] < '0' || de->d_name[0] > '9') continue;
        char sp[64];
        snprintf(sp, sizeof(sp), "/proc/%s/stat", de->d_name);
        FILE *f = real_fopen(sp, "r");
        if (!f) continue;
        char line[512];
        if (fgets(line, sizeof(line), f)) {
            char *rp = strrchr(line, ')');
            if (rp && rp[1] == ' ' && rp[2] == 'R') r++;
            t++;
        }
        fclose(f);
    }
    closedir(d);
    if (t > 0) { *total = t; *running = r > 0 ? r : 1; }
}

static int make_fd(const char *name, const char *buf, size_t len) {
    int fd = syscall(SYS_memfd_create, name, 0);
    if (fd < 0) return -1;
    if (write(fd, buf, len) < 0) { close(fd); return -1; }
    lseek(fd, 0, SEEK_SET);
    return fd;
}

static int make_meminfo_fd(void) {
    long long total_b = read_ll("/sys/fs/cgroup/memory.max", 4294967296LL);
    long long cur_b = read_ll("/sys/fs/cgroup/memory.current", 0);
    long long file_b = read_memstat_key("file");
    long long anon_b = read_memstat_key("anon");
    long long shmem_b = read_memstat_key("shmem");
    long long sw_total_b = read_ll("/sys/fs/cgroup/memory.swap.max", 0);
    long long sw_used_b = read_ll("/sys/fs/cgroup/memory.swap.current", 0);

    long long used_b = cur_b > file_b ? cur_b - file_b : 0;
    if (used_b > total_b) used_b = total_b;
    long long free_b = total_b > cur_b ? total_b - cur_b : 0;
    long long avail_b = total_b > used_b ? total_b - used_b : 0;
    long long sw_free_b = sw_total_b > sw_used_b ? sw_total_b - sw_used_b : 0;

    char buf[1024];
    int n = snprintf(buf, sizeof(buf),
        "MemTotal:       %8lld kB\n"
        "MemFree:        %8lld kB\n"
        "MemAvailable:   %8lld kB\n"
        "Buffers:               0 kB\n"
        "Cached:         %8lld kB\n"
        "SwapCached:            0 kB\n"
        "Active:         %8lld kB\n"
        "Inactive:       %8lld kB\n"
        "Active(anon):   %8lld kB\n"
        "Inactive(anon):        0 kB\n"
        "Active(file):   %8lld kB\n"
        "Inactive(file):        0 kB\n"
        "Shmem:          %8lld kB\n"
        "SReclaimable:          0 kB\n"
        "SwapTotal:      %8lld kB\n"
        "SwapFree:       %8lld kB\n",
        total_b / 1024, free_b / 1024, avail_b / 1024,
        file_b / 1024,
        (anon_b + file_b) / 1024, 0LL,
        anon_b / 1024, file_b / 1024, shmem_b / 1024,
        sw_total_b / 1024, sw_free_b / 1024);
    return n > 0 ? make_fd("vps_meminfo", buf, (size_t)n) : -1;
}

static int make_cpuinfo_fd(void) {
    const char *buf =
        "processor\t: 0\n"
        "model name\t: Altare NewVps vCPU (1.75 limit)\n"
        "cpu cores\t: 2\n"
        "siblings\t: 2\n\n"
        "processor\t: 1\n"
        "model name\t: Altare NewVps vCPU (1.75 limit)\n"
        "cpu cores\t: 2\n"
        "siblings\t: 2\n\n";
    return make_fd("vps_cpuinfo", buf, strlen(buf));
}

static int make_uptime_fd(void) {
    double up = get_container_uptime();
    char buf[64];
    int n = snprintf(buf, sizeof(buf), "%.2f %.2f\n", up, up * 1.5);
    return n > 0 ? make_fd("vps_uptime", buf, (size_t)n) : -1;
}

static int make_loadavg_fd(void) {
    int run = 1, tot = 1;
    count_container_procs(&run, &tot);
    double load1 = (double)run * 0.25;
    double load5 = load1 * 0.85;
    double load15 = load1 * 0.75;
    char buf[96];
    int n = snprintf(buf, sizeof(buf), "%.2f %.2f %.2f %d/%d %d\n", load1, load5, load15, run, tot, (int)getpid());
    return n > 0 ? make_fd("vps_loadavg", buf, (size_t)n) : -1;
}

static int try_intercept(const char *p) {
    if (!p) return -1;
    if (strcmp(p, "/proc/meminfo") == 0) return make_meminfo_fd();
    if (strcmp(p, "/proc/cpuinfo") == 0) return make_cpuinfo_fd();
    if (strcmp(p, "/proc/uptime") == 0) return make_uptime_fd();
    if (strcmp(p, "/proc/loadavg") == 0) return make_loadavg_fd();
    return -1;
}

int open(const char *pathname, int flags, ...) {
    init_syms();
    if ((flags & O_ACCMODE) == O_RDONLY) {
        int fd = try_intercept(pathname);
        if (fd >= 0) return fd;
    }
    if (flags & O_CREAT) {
        va_list ap; va_start(ap, flags); mode_t mode = (mode_t)va_arg(ap, int); va_end(ap);
        return real_open(pathname, flags, mode);
    }
    return real_open(pathname, flags);
}

int open64(const char *pathname, int flags, ...) {
    init_syms();
    if ((flags & O_ACCMODE) == O_RDONLY) {
        int fd = try_intercept(pathname);
        if (fd >= 0) return fd;
    }
    if (flags & O_CREAT) {
        va_list ap; va_start(ap, flags); mode_t mode = (mode_t)va_arg(ap, int); va_end(ap);
        return real_open64(pathname, flags, mode);
    }
    return real_open64(pathname, flags);
}

int openat(int dirfd, const char *pathname, int flags, ...) {
    init_syms();
    if ((flags & O_ACCMODE) == O_RDONLY) {
        int fd = try_intercept(pathname);
        if (fd >= 0) return fd;
    }
    if (flags & O_CREAT) {
        va_list ap; va_start(ap, flags); mode_t mode = (mode_t)va_arg(ap, int); va_end(ap);
        return real_openat(dirfd, pathname, flags, mode);
    }
    return real_openat(dirfd, pathname, flags);
}

int openat64(int dirfd, const char *pathname, int flags, ...) {
    init_syms();
    if ((flags & O_ACCMODE) == O_RDONLY) {
        int fd = try_intercept(pathname);
        if (fd >= 0) return fd;
    }
    if (flags & O_CREAT) {
        va_list ap; va_start(ap, flags); mode_t mode = (mode_t)va_arg(ap, int); va_end(ap);
        return real_openat64(dirfd, pathname, flags, mode);
    }
    return real_openat64(dirfd, pathname, flags);
}

FILE *fopen(const char *pathname, const char *mode) {
    init_syms();
    if (mode && mode[0] == 'r') {
        int fd = try_intercept(pathname);
        if (fd >= 0) return fdopen(fd, "r");
    }
    return real_fopen(pathname, mode);
}

FILE *fopen64(const char *pathname, const char *mode) {
    init_syms();
    if (mode && mode[0] == 'r') {
        int fd = try_intercept(pathname);
        if (fd >= 0) return fdopen(fd, "r");
    }
    return real_fopen64(pathname, mode);
}
