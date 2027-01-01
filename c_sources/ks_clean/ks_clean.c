#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include <unistd.h>
#include <dirent.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <sys/vfs.h>
#include <sys/time.h>
#include <sys/statvfs.h>
#include <sys/poll.h>
#include <fcntl.h>
#include <errno.h>
#include <signal.h>
#include <time.h>
#include <ftw.h>
#include <ctype.h>
#include <limits.h>

#define MOD_DIR "/data/adb/modules/onesuite/clean"
#define CZ_STATIC MOD_DIR "/cz"
#define CZ_ROOT  "/data/adb/onesuite_clean"
#define AP_SCAN  MOD_DIR "/engine/autopurge_scan"
#define EXT_TOOL MOD_DIR "/engine/oneclean_ext"
#define AP_WL    "/data/media/0/Android/OneClean/名单配置/白名单.conf"
#define CTL_SH   MOD_DIR "/bin/autopurge_ctl.sh"
#define USER_WL  CZ_ROOT "/user_wl.txt"
#define LAST_JSON CZ_ROOT "/last.json"
#define HIST_LOG CZ_ROOT "/history.log"
#define RECYCLE_DIR "/data/media/0/Recycle"
#define QDIR "/data/media/0/.oneclean_quarantine"

/* ---------------- dynamic string buffer ---------------- */
typedef struct { char *p; size_t n, cap; } SB;

static void sb_init(SB *b) {
    b->cap = 16384;
    b->n = 0;
    b->p = (char *)malloc(b->cap);
    if (b->p) b->p[0] = 0;
}

static void sb_reserve(SB *b, size_t add) {
    if (!b->p) return;
    if (b->n + add + 1 > b->cap) {
        size_t nc = b->cap * 2;
        while (nc < b->n + add + 1) nc *= 2;
        char *np = (char *)realloc(b->p, nc);
        if (np) { b->p = np; b->cap = nc; }
    }
}

static void sb_add(SB *b, const char *s) {
    if (!b->p || !s) return;
    size_t l = strlen(s);
    sb_reserve(b, l);
    if (b->n + l < b->cap) { memcpy(b->p + b->n, s, l); b->n += l; b->p[b->n] = 0; }
}

static void sb_addn(SB *b, const char *s, size_t l) {
    if (!b->p || !s) return;
    sb_reserve(b, l);
    if (b->n + l < b->cap) { memcpy(b->p + b->n, s, l); b->n += l; b->p[b->n] = 0; }
}

static void sb_addf(SB *b, const char *fmt, ...) {
    char tmp[2048];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(tmp, sizeof(tmp), fmt, ap);
    va_end(ap);
    sb_add(b, tmp);
}

static void sb_json(SB *b, const char *s) {
    sb_add(b, "\"");
    if (s) {
        for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
            char c[8];
            switch (*p) {
                case '"': sb_add(b, "\\\""); break;
                case '\\': sb_add(b, "\\\\"); break;
                case '\n': sb_add(b, "\\n"); break;
                case '\r': sb_add(b, "\\r"); break;
                case '\t': sb_add(b, "\\t"); break;
                default:
                    if (*p < 0x20) { snprintf(c, sizeof(c), "\\u%04x", *p); sb_add(b, c); }
                    else { char one[2] = {(char)*p, 0}; sb_add(b, one); }
            }
        }
    }
    sb_add(b, "\"");
}

static void free_sb(SB *b) { if (b->p) free(b->p); b->p = NULL; }

/* ---------------- process runner (execve, zero shell injection) ---------------- */
static char *run_argv(char *const argv[], const char *cwd, int timeout_sec,
                      const char *in_txt, size_t in_len, int *out_rc) {
    int op[2], ip[2];
    if (pipe(op) != 0) { if (out_rc) *out_rc = 127; return strdup(""); }
    if (pipe(ip) != 0) { close(op[0]); close(op[1]); if (out_rc) *out_rc = 127; return strdup(""); }
    for (int i = 0; i < 2; i++) { fcntl(op[i], F_SETFD, FD_CLOEXEC); fcntl(ip[i], F_SETFD, FD_CLOEXEC); }

    pid_t pid = fork();
    if (pid == 0) {
        setpgid(0, 0);
        dup2(ip[0], 0);
        dup2(op[1], 1);
        int dn = open("/dev/null", O_WRONLY);
        if (dn >= 0) { dup2(dn, 2); close(dn); }
        close(op[0]); close(op[1]); close(ip[0]); close(ip[1]);
        setenv("PATH", "/system/bin:/system/xbin:/data/adb/ksu/bin", 1);
        setenv("CZERO_ROOT", CZ_ROOT, 1);
        setenv("CZERO_NO_NOTIFY", "1", 1);
        setenv("CZERO_TRIGGER", "manual", 1);
        setenv("TZ", "CST-8", 1);
        if (cwd) chdir(cwd);
        execv(argv[0], argv);
        _exit(127);
    }
    close(op[1]);
    close(ip[0]);
    if (out_rc) *out_rc = 0;
    if (pid < 0) { close(op[0]); close(ip[1]); return strdup(""); }

    if (in_txt && in_len > 0) {
        size_t w = 0;
        while (w < in_len) {
            ssize_t r = write(ip[1], in_txt + w, in_len - w);
            if (r <= 0) break;
            w += (size_t)r;
        }
    }
    close(ip[1]);

    SB out;
    sb_init(&out);
    long long start_ms = (long long)time(NULL) * 1000;
    int done = 0;
    while (!done) {
        long long now_ms = (long long)time(NULL) * 1000;
        if (now_ms - start_ms > (long long)timeout_sec * 1000) {
            kill(-pid, SIGKILL);
            kill(pid, SIGKILL);
            if (out_rc) *out_rc = 124;
            break;
        }
        struct pollfd pfd;
        pfd.fd = op[0]; pfd.events = POLLIN | POLLHUP; pfd.revents = 0;
        int pr = poll(&pfd, 1, 200);
        if (pr > 0 && (pfd.revents & (POLLIN | POLLHUP))) {
            char buf[8192];
            ssize_t r = read(op[0], buf, sizeof(buf));
            if (r > 0) {
                sb_addn(&out, buf, (size_t)r);
                if (out.n > 32 * 1024 * 1024) break; /* cap 32MB */
            } else if (r == 0) {
                done = 1;
            }
        } else if (pr == 0) {
            int st = 0;
            if (waitpid(pid, &st, WNOHANG) == pid) {
                if (out_rc) *out_rc = WIFEXITED(st) ? WEXITSTATUS(st) : -1;
                /* drain remaining */
                char buf[8192];
                ssize_t r;
                while ((r = read(op[0], buf, sizeof(buf))) > 0) sb_addn(&out, buf, (size_t)r);
                done = 1;
            }
        }
    }
    close(op[0]);
    int st = 0;
    if (waitpid(pid, &st, WNOHANG) == 0) {
        /* ensure reaped */
        waitpid(pid, &st, 0);
        if (out_rc && *out_rc == 0 && WIFEXITED(st)) *out_rc = WEXITSTATUS(st);
    } else if (out_rc) {
        if (WIFEXITED(st)) *out_rc = WEXITSTATUS(st);
    }
    if (!out.p) return strdup("");
    return out.p;
}

static char *read_file(const char *path) {
    FILE *f = fopen(path, "rb");
    if (!f) return strdup("");
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    if (sz < 0 || sz > 16 * 1024 * 1024) { fclose(f); return strdup(""); }
    fseek(f, 0, SEEK_SET);
    char *buf = (char *)calloc(1, (size_t)sz + 1);
    if (!buf) { fclose(f); return strdup(""); }
    size_t n = fread(buf, 1, (size_t)sz, f);
    buf[n] = 0;
    fclose(f);
    return buf;
}

static int copy_file(const char *src, const char *dst) {
    int in = open(src, O_RDONLY);
    if (in < 0) return -1;
    int out = open(dst, O_WRONLY | O_CREAT | O_TRUNC, 0755);
    if (out < 0) { close(in); return -1; }
    char buf[32768];
    ssize_t r;
    while ((r = read(in, buf, sizeof(buf))) > 0) {
        ssize_t off = 0;
        while (off < r) {
            ssize_t w = write(out, buf + off, (size_t)(r - off));
            if (w <= 0) { close(in); close(out); return -1; }
            off += w;
        }
    }
    close(in);
    fsync(out);
    close(out);
    chmod(dst, 0755);
    return 0;
}

static void mkdir_p(const char *path) {
    char tmp[512];
    snprintf(tmp, sizeof(tmp), "%s", path);
    size_t l = strlen(tmp);
    if (l && tmp[l - 1] == '/') tmp[l - 1] = 0;
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') { *p = 0; mkdir(tmp, 0755); *p = '/'; }
    }
    mkdir(tmp, 0755);
}

#define AP_WL_M_START "# >>> onesuite-panel-managed"
#define AP_WL_M_END   "# <<< onesuite-panel-managed"

static void wl_add_pkg_json(SB *paths, int *cnt, const char *pkg) {
    const char *fmts[] = {
        "/data/data/%s/*", "/data/user/0/%s/*", "/data/user_de/0/%s/*",
        "/data/media/0/Android/data/%s/*", "/storage/emulated/0/Android/data/%s/*",
        "*/%s/*"
    };
    for (size_t k = 0; k < sizeof(fmts)/sizeof(fmts[0]); k++) {
        char pbuf[512];
        snprintf(pbuf, sizeof(pbuf), fmts[k], pkg);
        if ((*cnt)++) sb_add(paths, ",");
        sb_json(paths, pbuf);
    }
}

/* 收集某个白名单文件里的条目：
 *   - 以 / 开头：原样作为路径条目
 *   - 包名：展开成 CZero 白名单通配符
 * skip_managed=1 时忽略 AP_WL 里由面板同步的托管块（避免重复）。 */
static void wl_collect_into(SB *paths, int *cnt, const char *file, int skip_managed) {
    char *txt = read_file(file);
    if (!txt[0]) { free(txt); return; }
    int in_m = 0;
    char *save = NULL;
    for (char *ln = strtok_r(txt, "\n", &save); ln; ln = strtok_r(NULL, "\n", &save)) {
        while (*ln == ' ' || *ln == '\t') ln++;
        if (skip_managed) {
            if (strncmp(ln, AP_WL_M_START, strlen(AP_WL_M_START)) == 0) { in_m = 1; continue; }
            if (strncmp(ln, AP_WL_M_END, strlen(AP_WL_M_END)) == 0) { in_m = 0; continue; }
            if (in_m) continue;
        }
        size_t l = strlen(ln);
        while (l && (ln[l-1] == '\r' || ln[l-1] == ' ' || ln[l-1] == '\t')) ln[--l] = 0;
        if (!l || ln[0] == '#') continue;
        if (ln[0] == '/') {
            if (skip_managed) continue; /* AP_WL 里的路径条目属于旧引擎，面板只同步包名 */
            if ((*cnt)++) sb_add(paths, ",");
            sb_json(paths, ln);
        } else if (strchr(ln, '/') == NULL && strchr(ln, '.') != NULL) {
            wl_add_pkg_json(paths, cnt, ln);
        }
    }
    free(txt);
}

/* rebuild clean_whitelist.json = 默认组 + 用户白名单（USER_WL 为主，AP_WL 里手写的包名一并生效） */
static void rebuild_whitelist(void) {
    char *base = read_file(CZ_STATIC "/defaults/clean_whitelist.json");
    if (!base[0]) { free(base); return; }
    SB out;
    sb_init(&out);
    char *lastb = strrchr(base, ']');
    if (!lastb) { free(base); free_sb(&out); return; }
    size_t prefix = (size_t)(lastb - base);
    sb_addn(&out, base, prefix);

    SB paths;
    sb_init(&paths);
    int cnt = 0;
    wl_collect_into(&paths, &cnt, USER_WL, 0);
    wl_collect_into(&paths, &cnt, AP_WL, 1);
    if (cnt > 0) {
        sb_add(&out, ",{\"name\":\"用户自定义白名单\",\"enabled\":true,\"paths\":[");
        sb_add(&out, paths.p ? paths.p : "");
        sb_add(&out, "]}]");
    } else {
        sb_add(&out, "]");
    }
    sb_add(&out, "}");
    int fd = open(CZ_ROOT "/list/clean_whitelist.json", O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd >= 0) { write(fd, out.p, out.n); close(fd); }
    free(base); free_sb(&out); free_sb(&paths);
}

/* 把面板 USER_WL 里的包名条目镜像写入 AP_WL 的托管块，保持“一份白名单、两处读取”一致。
 * AP_WL 不存在时不创建（旧引擎未初始化的机器上保持简洁）。 */
static void sync_ap_wl(void) {
    char *ap = read_file(AP_WL);
    if (!ap[0]) { free(ap); return; }
    SB out; sb_init(&out);
    int in_m = 0, first = 1;
    char *save = NULL;
    for (char *ln = strtok_r(ap, "\n", &save); ln; ln = strtok_r(NULL, "\n", &save)) {
        if (strncmp(ln, AP_WL_M_START, strlen(AP_WL_M_START)) == 0) { in_m = 1; continue; }
        if (strncmp(ln, AP_WL_M_END, strlen(AP_WL_M_END)) == 0) { in_m = 0; continue; }
        if (in_m) continue;
        if (!first) sb_add(&out, "\n");
        first = 0;
        sb_add(&out, ln);
    }
    if (out.n && out.p[out.n-1] != '\n') sb_add(&out, "\n");

    /* 收集 USER_WL 的包名条目 */
    char *uw = read_file(USER_WL);
    SB blk; sb_init(&blk); int n = 0;
    save = NULL;
    for (char *ln = strtok_r(uw, "\n", &save); ln; ln = strtok_r(NULL, "\n", &save)) {
        while (*ln == ' ' || *ln == '\t') ln++;
        size_t l = strlen(ln);
        while (l && (ln[l-1] == '\r' || ln[l-1] == ' ' || ln[l-1] == '\t')) ln[--l] = 0;
        if (!l || ln[0] == '#') continue;
        if (strchr(ln, '/') != NULL) continue;
        sb_add(&blk, ln); sb_add(&blk, "\n"); n++;
    }
    if (n > 0) {
        sb_add(&out, AP_WL_M_START "\n");
        sb_add(&out, blk.p ? blk.p : "");
        sb_add(&out, AP_WL_M_END "\n");
    }
    int fd = open(AP_WL, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd >= 0) { write(fd, out.p, out.n); close(fd); }
    free(ap); free(uw); free_sb(&out); free_sb(&blk);
}

static void ensure_init(void) {
    mkdir_p(CZ_ROOT "/list/Tencent");
    mkdir_p(CZ_ROOT "/basis");
    const char *bins[] = {"customize", "Tencent/tencentmm", "Tencent/mobileqq", "Tencent/ugcaweme"};
    for (int i = 0; i < 4; i++) {
        char s[512], d[512];
        snprintf(s, sizeof(s), CZ_STATIC "/list/%s", bins[i]);
        snprintf(d, sizeof(d), CZ_ROOT "/list/%s", bins[i]);
        struct stat ss, ds;
        if (stat(s, &ss) == 0) {
            if (stat(d, &ds) != 0 || ds.st_size != ss.st_size) copy_file(s, d);
        }
    }
    struct stat st;
    if (stat(CZ_ROOT "/config.json", &st) != 0) {
        copy_file(CZ_STATIC "/defaults/config.json", CZ_ROOT "/config.json");
        chmod(CZ_ROOT "/config.json", 0644);
    }
    if (stat(CZ_ROOT "/list/clean_paths.json", &st) != 0) {
        int fd = open(CZ_ROOT "/list/clean_paths.json", O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (fd >= 0) { const char *j = "{\"version\":1,\"groups\":[]}"; write(fd, j, strlen(j)); close(fd); }
    }
    rebuild_whitelist();
}

static long long now_ms(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (long long)tv.tv_sec * 1000LL + (long long)tv.tv_usec / 1000;
}

/* ---------------- minimal JSON helpers ---------------- */
static const char *j_find_key(const char *obj, const char *end, const char *key) {
    char pat[64];
    snprintf(pat, sizeof(pat), "\"%s\"", key);
    size_t pl = strlen(pat);
    const char *p = obj;
    int in_str = 0;
    while (p < end) {
        if (*p == '"') {
            /* check if it's our key */
            if (end - p >= (long)pl && memcmp(p, pat, pl) == 0) {
                const char *q = p + pl;
                while (q < end && (*q == ' ' || *q == '\t')) q++;
                if (q < end && *q == ':') return q + 1;
            }
        }
        if (*p == '\\' && p + 1 < end) { p += 2; continue; }
        (void)in_str;
        p++;
    }
    return NULL;
}

static unsigned long long j_u64(const char *obj, const char *end, const char *key, unsigned long long def) {
    const char *p = j_find_key(obj, end, key);
    if (!p) return def;
    while (p < end && (*p == ' ' || *p == '\t')) p++;
    return strtoull(p, NULL, 10);
}

static int j_bool(const char *obj, const char *end, const char *key, int def) {
    const char *p = j_find_key(obj, end, key);
    if (!p) return def;
    while (p < end && (*p == ' ' || *p == '\t')) p++;
    if (p + 4 <= end && strncmp(p, "true", 4) == 0) return 1;
    if (p + 5 <= end && strncmp(p, "false", 5) == 0) return 0;
    return def;
}

static void j_str(const char *obj, const char *end, const char *key, char *out, size_t cap) {
    if (!cap) return;
    out[0] = 0;
    const char *p = j_find_key(obj, end, key);
    if (!p) return;
    while (p < end && (*p == ' ' || *p == '\t')) p++;
    if (p >= end || *p != '"') return;
    p++;
    size_t n = 0;
    while (p < end && *p != '"' && n + 1 < cap) {
        if (*p == '\\' && p + 1 < end) {
            p++;
            if (*p == 'n') out[n++] = '\n';
            else if (*p == 't') out[n++] = '\t';
            else if (*p == 'r') out[n++] = '\r';
            else out[n++] = *p;
            p++;
        } else {
            out[n++] = *p++;
        }
    }
    out[n] = 0;
}

/* iterate top-level {...} objects inside a text; call pattern_start=0 scans whole buffer */
static char *next_obj(char **cur, char **end_out) {
    char *p = *cur;
    while (*p) {
        if (*p == '"') {
            p++;
            while (*p && *p != '"') { if (*p == '\\' && p[1]) p += 2; else p++; }
            if (*p) p++;
            continue;
        }
        if (*p == '{') {
            char *start = p;
            int depth = 0;
            while (*p) {
                if (*p == '"') {
                    p++;
                    while (*p && *p != '"') { if (*p == '\\' && p[1]) p += 2; else p++; }
                    if (*p) p++;
                    continue;
                }
                if (*p == '{') depth++;
                else if (*p == '}') { depth--; if (depth == 0) { *cur = p + 1; *end_out = p; return start; } }
                p++;
            }
            break;
        }
        p++;
    }
    *cur = p;
    return NULL;
}

/* ---------------- recycle summary ---------------- */
typedef struct {
    long sessions;
    unsigned long long bytes;
    long items;
    SB json_list; /* array of session summary objects */
} RecInfo;

static void get_recycle(RecInfo *ri) {
    ri->sessions = 0; ri->bytes = 0; ri->items = 0;
    sb_init(&ri->json_list);
    sb_add(&ri->json_list, "[");
    char *bin = CZ_ROOT "/list/customize";
    char *argv[] = {bin, "list", NULL};
    int rc = 0;
    char *out = run_argv(argv, CZ_ROOT, 30, NULL, 0, &rc);
    char *cur = out;
    char *e = NULL;
    char *o = NULL;
    int first = 1;
    while ((o = next_obj(&cur, &e)) != NULL) {
        char id[64];
        j_str(o, e, "id", id, sizeof(id));
        unsigned long long tb = j_u64(o, e, "total_bytes", 0);
        long created = (long)j_u64(o, e, "created_at", 0);
        long expire = (long)j_u64(o, e, "expire_at", 0);
        long cnt = 0;
        for (const char *q = o; q < e; q++) {
            if (q + 10 <= e && strncmp(q, "\"original\":", 10) == 0) cnt++;
        }
        ri->sessions++;
        ri->bytes += tb;
        ri->items += cnt;
        if (ri->sessions <= 50) {
            if (!first) sb_add(&ri->json_list, ",");
            first = 0;
            sb_add(&ri->json_list, "{\"bytes\":");
            sb_addf(&ri->json_list, "%llu,\"count\":%ld,\"created\":%ld,\"expire\":%ld,\"id\":", tb, cnt, created, expire);
            sb_json(&ri->json_list, id);
            sb_add(&ri->json_list, "}");
        }
    }
    sb_add(&ri->json_list, "]");
    free(out);
}

/* ---------------- whitelist helpers for C-side safety ---------------- */
static int in_user_wl_prefix(const char *path) {
    char *uw = read_file(USER_WL);
    int hit = 0;
    char *save = NULL;
    for (char *ln = strtok_r(uw, "\n", &save); ln; ln = strtok_r(NULL, "\n", &save)) {
        while (*ln == ' ' || *ln == '\t') ln++;
        size_t l = strlen(ln);
        while (l && (ln[l-1] == '\r' || ln[l-1] == ' ')) ln[--l] = 0;
        if (!l || ln[0] != '/') continue;
        size_t ll = strlen(ln);
        if (strncmp(path, ln, ll) == 0 && (path[ll] == 0 || path[ll] == '/')) { hit = 1; break; }
    }
    free(uw);
    return hit;
}

/* app cache cleaning: only contents of cache directories, root dir itself is preserved */
static unsigned long long g_cache_freed = 0;
static int g_cache_entries = 0;
static char g_cache_root[1024] = {0};

static int rm_cache_cb(const char *fpath, const struct stat *sb, int typeflag, struct FTW *ftwbuf) {
    (void)ftwbuf;
    if (typeflag == FTW_F || typeflag == FTW_SL || typeflag == FTW_SLN) {
        if (S_ISREG(sb->st_mode)) g_cache_freed += (unsigned long long)sb->st_size;
        remove(fpath);
        g_cache_entries++;
    } else if ((typeflag == FTW_DP || typeflag == FTW_D) && strcmp(fpath, g_cache_root) != 0) {
        rmdir(fpath);
    }
    return 0;
}

static int is_running_pkg(const char *pkg) {
    DIR *d = opendir("/proc");
    if (!d) return 0;
    int found = 0;
    struct dirent *de;
    char p[512], buf[512];
    size_t pl = strlen(pkg);
    while ((de = readdir(d)) != NULL) {
        if (!isdigit((unsigned char)de->d_name[0])) continue;
        snprintf(p, sizeof(p), "/proc/%s/cmdline", de->d_name);
        int fd = open(p, O_RDONLY);
        if (fd < 0) continue;
        ssize_t n = read(fd, buf, sizeof(buf) - 1);
        close(fd);
        if (n <= 0) continue;
        buf[n] = 0;
        if ((strcmp(buf, pkg) == 0) || (strncmp(buf, pkg, pl) == 0 && buf[pl] == ':')) {
            found = 1; break;
        }
    }
    closedir(d);
    return found;
}

static int wl_pkg_in_config(const char *pkg) {
    const char *fs[2];
    fs[0] = AP_WL;
    fs[1] = USER_WL;
    for (int fi = 0; fi < 2; fi++) {
        char *txt = read_file(fs[fi]);
        char *save = NULL;
        char *ln = strtok_r(txt, "\n", &save);
        while (ln != NULL) {
            while (*ln == ' ' || *ln == 9) ln++;
            if (ln[0] != '#' && ln[0] != '/') {
                size_t l = strlen(ln);
                while (l && (ln[l-1] == '\r' || ln[l-1] == ' ')) { l--; ln[l] = 0; }
                if (strcmp(ln, pkg) == 0) { free(txt); return 1; }
            }
            ln = strtok_r(NULL, "\n", &save);
        }
        free(txt);
    }
    return 0;
}

static int ends_with(const char *s, const char *suf) {
    size_t a = strlen(s), b = strlen(suf);
    return a >= b && strcmp(s + a - b, suf) == 0;
}

static void clean_app_cache(const char *sel_pkgs_csv, SB *out) {
    char *argv[] = {AP_SCAN, "cache", "--skip-running", "--whitelist", AP_WL, NULL};
    int rc = 0;
    char *raw = run_argv(argv, "/", 90, NULL, 0, &rc);
    char *ipos = strstr(raw, "\"items\":[");
    unsigned long long freed = 0;
    int apps = 0, paths_done = 0, skipped_running = 0;

    if (ipos) {
        char *cur = ipos + 8;
        char *e = NULL, *o = NULL;
        while ((o = next_obj(&cur, &e)) != NULL) {
            char pkg[160];
            j_str(o, e, "package", pkg, sizeof(pkg));
            if (!pkg[0]) continue;
            if (sel_pkgs_csv && strcmp(sel_pkgs_csv, "all") != 0) {
                char pat[200];
                snprintf(pat, sizeof(pat), ",%s,", sel_pkgs_csv);
                char test[400];
                snprintf(test, sizeof(test), ",%s,", pkg);
                if (!strstr(pat, test)) continue;
            }
            if (!j_bool(o, e, "cleanup_allowed", 1)) continue;
            if (wl_pkg_in_config(pkg)) continue;
            if (is_running_pkg(pkg)) { skipped_running++; continue; }

            /* clean each declared /cache path (strict suffix check for safety) */
            const char *pp = j_find_key(o, e, "paths");
            if (pp && *pp == '[') {
                char *pcur = (char *)(pp + 1);
                while (*pcur && *pcur != ']') {
                    while (*pcur == ' ' || *pcur == ',' || *pcur == '\n') pcur++;
                    if (*pcur != '"') break;
                    pcur++;
                    char pbuf[512];
                    size_t pn = 0;
                    while (*pcur && *pcur != '"' && pn + 1 < sizeof(pbuf)) {
                        if (*pcur == '\\') { pcur++; }
                        pbuf[pn++] = *pcur++;
                    }
                    if (*pcur == '"') pcur++;
                    pbuf[pn] = 0;
                    if (ends_with(pbuf, "/cache") && strncmp(pbuf, "/data", 5) == 0 && !in_user_wl_prefix(pbuf)) {
                        struct stat st;
                        if (lstat(pbuf, &st) == 0 && S_ISDIR(st.st_mode) && !S_ISLNK(st.st_mode)) {
                            g_cache_freed = 0;
                            snprintf(g_cache_root, sizeof(g_cache_root), "%s", pbuf);
                            nftw(pbuf, rm_cache_cb, 16, FTW_DEPTH | FTW_PHYS);
                            freed += g_cache_freed;
                            /* clear our own tmp files inside cache? no, only app cache */
                            paths_done++;
                        }
                    }
                }
            }
            apps++;
        }
    }
    free(raw);

    /* write history */
    FILE *hf = fopen(HIST_LOG, "a");
    if (hf) {
        time_t t = time(NULL); char ts[32]; strftime(ts, sizeof(ts), "%m-%d %H:%M", localtime(&t));
        fprintf(hf, "%s | 应用缓存清理：已清理 %d 个应用缓存，释放 %.1f MB\n", ts, apps, freed / 1048576.0);
        fclose(hf);
    }

    sb_add(out, "{\"ok\":true,\"freed_bytes\":");
    sb_addf(out, "%llu,\"count\":%d,\"paths\":%d,\"skipped_running\":%d}", freed, apps, paths_done, skipped_running);
}

/* ---------------- safe empty directory scan / clean ---------------- */
typedef struct { char path[1024]; } DirItem;
static DirItem *g_dirs = NULL;
static int g_ndirs = 0, g_cap_dirs = 0;

static int is_protected_dir(const char *path) {
    const char *base = strrchr(path, '/');
    base = base ? base + 1 : path;
    if (!*base || base[0] == '.') return 1;
    static const char *protnames[] = {
        "DCIM", "Pictures", "Movies", "Music", "Documents", "Download", "Downloads",
        "Alarms", "Audiobooks", "Notifications", "Podcasts", "Ringtones", "Recordings",
        "Android", "ColorOS", "MIUI", "Recycle", "Tencent", NULL
    };
    for (int i = 0; protnames[i]; i++) if (!strcmp(base, protnames[i])) return 1;
    /* protect Android structure itself */
    if (!strcmp(path, "/data/media/0/Android") || !strcmp(path, "/data/media/0/Android/data") ||
        !strcmp(path, "/data/media/0/Android/obb") || !strcmp(path, "/data/media/0/Android/media")) return 1;
    /* protect Android/data/<pkg> root itself: count segments after /data/media/0/Android/data/ */
    const char *ap = "/data/media/0/Android/data/";
    if (strncmp(path, ap, strlen(ap)) == 0) {
        const char *rest = path + strlen(ap);
        if (strchr(rest, '/') == NULL) return 1; /* this is <pkg> itself */
    }
    if (in_user_wl_prefix(path)) return 1;
    return 0;
}

static void scan_empty_dirs_rec(const char *dir, int depth) {
    if (depth > 6 || g_ndirs >= 8000) return;
    DIR *d = opendir(dir);
    if (!d) return;
    struct dirent *de;
    int entries = 0;
    while ((de = readdir(d)) != NULL) {
        if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..")) continue;
        entries++;
    }
    closedir(d);
    if (entries == 0) {
        if (!is_protected_dir(dir)) {
            if (g_ndirs >= g_cap_dirs) {
                g_cap_dirs = g_cap_dirs ? g_cap_dirs * 2 : 1024;
                g_dirs = (DirItem *)realloc(g_dirs, sizeof(DirItem) * g_cap_dirs);
            }
            if (g_dirs) snprintf(g_dirs[g_ndirs++].path, sizeof(g_dirs[0].path), "%s", dir);
        }
        return;
    }
    /* recurse into child dirs (only non-hidden) */
    d = opendir(dir);
    if (!d) return;
    while ((de = readdir(d)) != NULL) {
        if (de->d_name[0] == '.') continue;
        char sub[1024];
        snprintf(sub, sizeof(sub), "%s/%s", dir, de->d_name);
        struct stat st;
        if (lstat(sub, &st) != 0 || !S_ISDIR(st.st_mode)) continue;
        scan_empty_dirs_rec(sub, depth + 1);
    }
    closedir(d);
}
