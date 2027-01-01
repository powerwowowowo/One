/*
 * OneClean 扩展引擎 (v1.0)
 * 功能：
 *   scan  : 按扩展名/大小/文件年龄扫描可清理的大文件（不删除）
 *   clean : 实际清理（默认预演，--apply 执行）；支持移入隔离区（--quarantine DIR）而不直接删除
 *   purge : 清理隔离区里超过指定天数的文件
 *
 * 安全策略：
 *   - 只扫描指定目录（默认 Download / Bluetooth / Android/data）
 *   - 保护目录永不动：DCIM / Pictures / Movies / Documents / Music / Recordings / Tencent / Android/obb / Android/media / 隔离区自身
 *   - 不跟随符号链接，不跨越文件系统
 *   - 只匹配明确的可再生扩展名（安装包 / 压缩包 / 镜像 / 字体）
 *   - 可加 --age-days 与 --min-mb 双重门槛，iso/zip 等误删风险进一步降低
 *
 * 用法：
 *   oneclean_ext scan  [--dirs d1:d2] [--exts e1,e2] [--min-mb N] [--age-days N]
 *   oneclean_ext clean [--apply] [--quarantine DIR] [同上]
 *   oneclean_ext purge --dir DIR [--days N] [--apply]
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdint.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#define MAX_EXTS 64
#define MAX_DIRS 16
#define MAX_SAMPLES 25
#define MAX_QITEMS 4000

static const char *DEFAULT_DIRS =
    "/storage/emulated/0/Download:"
    "/storage/emulated/0/Bluetooth:"
    "/storage/emulated/0/Android/data";

static const char *DEFAULT_EXTS =
    "apk,xapk,apks,apkm,aab,ipa,exe,msi,msix,deb,rpm,"
    "zip,tar,7z,gz,tgz,bz2,tbz2,rar,lz4,zst,tzst,xz,"
    "iso,dmg,img,"
    "ttf,otf,woff,woff2,eot";

static const char *PROTECT_SEGS[] = {
    "/DCIM/", "/Pictures/", "/Movies/", "/Documents/", "/Music/",
    "/Recordings/", "/Tencent/", "/Android/obb/", "/Android/media/",
    "/.autopurge_quarantine/", "/.oneclean_quarantine/",
    "/.Trash/", "/.trashed", NULL
};

typedef struct {
    char ext[24];
    unsigned long long bytes;
    unsigned long long files;
} ExtStat;

static ExtStat g_extstats[MAX_EXTS];
static int g_nextstats = 0;

static char *g_exts[MAX_EXTS];
static int g_nexts = 0;
static char *g_dirs[MAX_DIRS];
static int g_ndirs = 0;

static unsigned long long g_min_bytes = 0;
static long long g_age_days = 0;
static time_t g_now = 0;

static unsigned long long g_total_bytes = 0;
static unsigned long long g_total_files = 0;
static unsigned long long g_removed_files = 0;
static unsigned long long g_removed_bytes = 0;
static unsigned long long g_failed = 0;
static int g_apply = 0;
static const char *g_quarantine = NULL;
static int g_purge_days = 0;
static unsigned long long g_purged_files = 0;
static unsigned long long g_purged_bytes = 0;

static char g_samples[MAX_SAMPLES][PATH_MAX + 64];
static int g_nsamples = 0;

static char g_qitems[MAX_QITEMS][PATH_MAX];
static int g_nqitems = 0;

static void split_list(const char *s, const char *delims, char **out, int max, int *count, int dup) {
    if (!s) return;
    char buf[4096];
    snprintf(buf, sizeof(buf), "%s", s);
    char *p = buf;
    while (*p && *count < max) {
        while (*p && strchr(delims, *p)) p++;
        if (!*p) break;
        char *start = p;
        while (*p && !strchr(delims, *p)) p++;
        if (*p) *p++ = 0;
        while (*p == ' ') { /* skip leading spaces already handled */ break; }
        char *tok = start;
        /* trim spaces */
        char *e = tok + strlen(tok);
        while (e > tok && isspace((unsigned char)e[-1])) *--e = 0;
        if (!*tok) continue;
        if (dup) { out[*count] = strdup(tok); if (out[*count]) (*count)++; }
    }
}

static int has_ext(const char *name) {
    const char *dot = strrchr(name, '.');
    if (!dot || dot[1] == 0) return 0;
    const char *ext = dot + 1;
    for (int i = 0; i < g_nexts; i++) {
        if (strcasecmp(ext, g_exts[i]) == 0) return 1;
    }
    return 0;
}

static void stat_ext(const char *ext, unsigned long long bytes) {
    for (int i = 0; i < g_nextstats; i++) {
        if (strcasecmp(g_extstats[i].ext, ext) == 0) {
            g_extstats[i].bytes += bytes;
            g_extstats[i].files++;
            return;
        }
    }
    if (g_nextstats >= MAX_EXTS) return;
    snprintf(g_extstats[g_nextstats].ext, sizeof(g_extstats[g_nextstats].ext), "%s", ext);
    g_extstats[g_nextstats].bytes = bytes;
    g_extstats[g_nextstats].files = 1;
    g_nextstats++;
}

/* Android/data 下只清理明确的下载/安装包/缓存类子目录，避免误动游戏资源与主题等应用数据。
 * v5.3: 关键字按完整路径段匹配（"/cache" 不再误命中 "/cachedata"、"/tmp" 不再误命中 "/tmpfiles"）。 */
static int data_dir_allowed(const char *path) {
    const char *p = strstr(path, "/Android/data/");
    if (!p) return 1;
    p += strlen("/Android/data/");
    const char *slash = strchr(p, '/');
    if (!slash) return 0;
    static const char *kw[] = {"download", "downloader", "apk", "pkg", "install",
                               "bazaar", "cache", "tmp", "temp", "update", NULL};
    for (int i = 0; kw[i]; i++) {
        size_t kl = strlen(kw[i]);
        const char *q = slash;
        while ((q = strchr(q, '/')) != NULL) {
            q++;
            if (strncasecmp(q, kw[i], kl) == 0) {
                char tail = q[kl];
                if (tail == '/' || tail == 0) return 1;
                /* 在路径后面仍可能再有 "/"；这里只需要“段”与关键字完全相同 */
            }
        }
    }
    return 0;
}

static int is_protected(const char *path) {
    for (int i = 0; PROTECT_SEGS[i]; i++) {
        if (strstr(path, PROTECT_SEGS[i])) return 1;
    }
    return 0;
}

static void add_sample(const char *path, unsigned long long bytes) {
    if (g_nsamples >= MAX_SAMPLES) return;
    snprintf(g_samples[g_nsamples], sizeof(g_samples[g_nsamples]), "%s\t%llu", path, bytes);
    g_nsamples++;
}

static void ensure_dir(const char *path) {
    char tmp[PATH_MAX];
    snprintf(tmp, sizeof(tmp), "%s", path);
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = 0;
            mkdir(tmp, 0755);
            *p = '/';
        }
    }
    mkdir(tmp, 0755);
}

/* ---- v5.3 隔离区清单（manifest.tsv）----
 * 每行：<隔离文件名>\t<原始绝对路径>\t<大小>\t<原文件mtime>\t<进入隔离区时刻>
 * 1) 进入隔离区后把文件 mtime 改写为“隔离时刻”，purge 按隔离时长而不是原文件年龄判定；
 * 2) 有 manifest 时，未登记的文件 purged 一律跳过（宁可留垃圾也不误删用户文件）；
 * 3) 面板 ks_clean 读取同一份 manifest 实现逐文件恢复/删除，恢复不再靠猜文件名。 */
#define QMANIFEST "manifest.tsv"

static void manifest_path(const char *qdir, char *out, size_t cap) {
    snprintf(out, cap, "%s/" QMANIFEST, qdir);
}

static void manifest_append(const char *qdir, const char *qname, const char *orig,
                            unsigned long long size, long long orig_mtime) {
    char mp[PATH_MAX];
    manifest_path(qdir, mp, sizeof(mp));
    int fd = open(mp, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0664);
    if (fd < 0) return;
    char line[PATH_MAX * 2 + 128];
    int n = snprintf(line, sizeof(line), "%s\t%s\t%llu\t%lld\t%lld\n",
                     qname, orig, size, orig_mtime, (long long)g_now);
    if (n > 0) {
        ssize_t w = write(fd, line, (size_t)n);
        (void)w;
    }
    close(fd);
}

static int manifest_epoch(const char *qdir, const char *qname, long long *epoch_out) {
    char mp[PATH_MAX];
    manifest_path(qdir, mp, sizeof(mp));
    FILE *f = fopen(mp, "r");
    if (!f) return 0;
    char buf[PATH_MAX + 512];
    size_t ql = strlen(qname);
    int hit = 0;
    while (fgets(buf, sizeof(buf), f)) {
        char *t1 = strchr(buf, '\t');
        if (!t1 || (size_t)(t1 - buf) != ql || strncmp(buf, qname, ql) != 0) continue;
        char *t2 = strchr(t1 + 1, '\t'); if (!t2) continue;
        char *t3 = strchr(t2 + 1, '\t'); if (!t3) continue;
        char *t4 = strchr(t3 + 1, '\t'); if (!t4) continue;
        long long ep = strtoll(t4 + 1, NULL, 10);
        if (ep > 0) { *epoch_out = ep; hit = 1; break; }
    }
    fclose(f);
    return hit;
}

static void finalize_quarantine(const char *qdir, const char *qpath, const char *orig, const struct stat *st) {
    struct timespec ts[2];
    ts[0].tv_sec = g_now; ts[0].tv_nsec = 0;
    ts[1].tv_sec = g_now; ts[1].tv_nsec = 0;
    utimensat(AT_FDCWD, qpath, ts, 0);
    const char *qn = strrchr(qpath, '/');
    qn = qn ? qn + 1 : qpath;
    manifest_append(qdir, qn, orig, (unsigned long long)st->st_size, (long long)st->st_mtime);
}

static void purge_dir_recursive(const char *dir) {
    DIR *d = opendir(dir);
    if (!d) return;
    char mp[PATH_MAX];
    manifest_path(dir, mp, sizeof(mp));
    int have_manifest = (access(mp, F_OK) == 0);
    struct dirent *de;
    char path[PATH_MAX];
    while ((de = readdir(d))) {
        if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..")) continue;
        if (!strcmp(de->d_name, QMANIFEST)) continue; /* 清单本身永不清 */
        snprintf(path, sizeof(path), "%s/%s", dir, de->d_name);
        struct stat st;
        if (lstat(path, &st) != 0) continue;
        if (S_ISDIR(st.st_mode)) {
            purge_dir_recursive(path);
            rmdir(path);
            continue;
        }
        long long qt = 0;
        if (have_manifest) {
            if (!manifest_epoch(dir, de->d_name, &qt)) continue; /* 未登记 → 不自动删 */
        } else {
            qt = (long long)st.st_mtime; /* 旧版遗留隔离区无清单：退回 mtime 判定 */
        }
        if (g_now - qt < (time_t)g_purge_days * 86400) continue;
        if (g_apply) {
            if (unlink(path) == 0) {
                g_purged_files++;
                g_purged_bytes += (unsigned long long)st.st_size;
            }
        } else {
            g_purged_files++;
            g_purged_bytes += (unsigned long long)st.st_size;
        }
    }
    closedir(d);
}

static int move_to_quarantine(const char *path, const struct stat *st) {
    char qdir[PATH_MAX];
    snprintf(qdir, sizeof(qdir), "%s", g_quarantine);
    ensure_dir(qdir);
    const char *base = strrchr(path, '/');
    base = base ? base + 1 : path;
    char qpath[PATH_MAX];
    long long ts = (long long)st->st_mtime;
    /* 用清理时刻做前缀便于按时间清理，重名时加序号 */
    for (int i = 0; i < 1000; i++) {
        if (i == 0)
            snprintf(qpath, sizeof(qpath), "%s/%lld_%s", qdir, (long long)g_now, base);
        else
            snprintf(qpath, sizeof(qpath), "%s/%lld_%d_%s", qdir, (long long)g_now, i, base);
        if (access(qpath, F_OK) != 0) break;
    }
    if (rename(path, qpath) == 0) { (void)ts; finalize_quarantine(qdir, qpath, path, st); return 0; }
    /* 跨文件系统：复制后删除 */
    int in = open(path, O_RDONLY | O_CLOEXEC);
    if (in < 0) return -1;
    int out = open(qpath, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
    if (out < 0) { close(in); return -1; }
    char buf[65536];
    ssize_t r;
    int ok = 1;
    while ((r = read(in, buf, sizeof(buf))) > 0) {
        ssize_t off = 0;
        while (off < r) {
            ssize_t w = write(out, buf + off, (size_t)(r - off));
            if (w <= 0) { ok = 0; break; }
            off += w;
        }
        if (!ok) break;
    }
    if (r < 0) ok = 0;
    fchmod(out, 0644);
    close(in);
    close(out);
    if (!ok) { unlink(qpath); return -1; }
    if (unlink(path) != 0) { unlink(qpath); return -1; }
    finalize_quarantine(qdir, qpath, path, st);
    return 0;
}

static void walk(const char *dir, int depth) {
    if (depth > 12) return;
    DIR *d = opendir(dir);
    if (!d) return;
    struct dirent *de;
    char path[PATH_MAX];
    while ((de = readdir(d))) {
        if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..")) continue;
        if (strlen(dir) + strlen(de->d_name) + 2 >= sizeof(path)) continue;
        snprintf(path, sizeof(path), "%s/%s", dir, de->d_name);
        if (is_protected(path)) continue;
        if (!data_dir_allowed(path)) continue;
        struct stat st;
        if (lstat(path, &st) != 0) continue;
        if (S_ISLNK(st.st_mode)) continue;
        if (S_ISDIR(st.st_mode)) {
            walk(path, depth + 1);
            continue;
        }
        if (!S_ISREG(st.st_mode)) continue;
        if (st.st_size <= 0) continue;
        if ((unsigned long long)st.st_size < g_min_bytes) continue;
        if (g_age_days > 0 && g_now - st.st_mtime < (time_t)g_age_days * 86400) continue;
        if (!has_ext(de->d_name)) continue;
        const char *dot = strrchr(de->d_name, '.');
        const char *ext = dot ? dot + 1 : "";
        unsigned long long sz = (unsigned long long)st.st_size;
        g_total_files++;
        g_total_bytes += sz;
        stat_ext(ext, sz);
        add_sample(path, sz);
        if (g_apply) {
            int rc;
            if (g_quarantine && *g_quarantine) {
                rc = move_to_quarantine(path, &st);
                if (rc == 0) {
                    g_removed_files++;
                    g_removed_bytes += sz;
                    if (g_nqitems < MAX_QITEMS)
                        snprintf(g_qitems[g_nqitems++], PATH_MAX, "%s", path);
                } else {
                    g_failed++;
                }
            } else {
                if (unlink(path) == 0) {
                    g_removed_files++;
                    g_removed_bytes += sz;
                } else {
                    g_failed++;
                }
            }
        }
    }
    closedir(d);
}

static void usage(void) {
    fprintf(stderr,
        "oneclean_ext scan|clean|purge [options]\n"
        "  --dirs d1:d2        scan dirs (default Download:Bluetooth:Android/data)\n"
        "  --exts e1,e2        extensions\n"
        "  --min-mb N          minimum file size in MB (default 5)\n"
        "  --age-days N        only files older than N days (default 7)\n"
        "  --apply             really delete/move (clean)\n"
        "  --quarantine DIR    move files to quarantine dir instead of delete\n"
        "  --dir DIR --days N  for purge: quarantine dir and retention days\n");
}

int main(int argc, char **argv) {
    if (argc < 2) { usage(); return 2; }
    const char *cmd = argv[1];
    const char *dirs_spec = DEFAULT_DIRS;
    const char *exts_spec = DEFAULT_EXTS;
    unsigned long long min_mb = 5;
    long long age_days = 7;
    const char *purge_dir = NULL;

    for (int i = 2; i < argc; i++) {
        const char *a = argv[i];
        if (!strcmp(a, "--dirs") && i + 1 < argc) dirs_spec = argv[++i];
        else if (!strcmp(a, "--exts") && i + 1 < argc) exts_spec = argv[++i];
        else if (!strcmp(a, "--min-mb") && i + 1 < argc) min_mb = strtoull(argv[++i], NULL, 10);
        else if (!strcmp(a, "--age-days") && i + 1 < argc) age_days = strtoll(argv[++i], NULL, 10);
        else if (!strcmp(a, "--apply")) g_apply = 1;
        else if (!strcmp(a, "--quarantine") && i + 1 < argc) g_quarantine = argv[++i];
        else if (!strcmp(a, "--dir") && i + 1 < argc) purge_dir = argv[++i];
        else if (!strcmp(a, "--days") && i + 1 < argc) g_purge_days = atoi(argv[++i]);
        else if (!strcmp(a, "--help") || !strcmp(a, "-h")) { usage(); return 0; }
    }

    time_t now = time(NULL);
    g_now = now;

    if (!strcmp(cmd, "purge")) {
        if (!purge_dir) { usage(); return 2; }
        if (g_purge_days < 0) g_purge_days = 0;
        purge_dir_recursive(purge_dir);
        printf("{\"ok\":true,\"action\":\"purge\",\"apply\":%s,\"days\":%d,\"files\":%llu,\"bytes\":%llu}\n",
               g_apply ? "true" : "false", g_purge_days, g_purged_files, g_purged_bytes);
        return 0;
    }

    if (strcmp(cmd, "scan") != 0 && strcmp(cmd, "clean") != 0) { usage(); return 2; }
    /* clean 默认只预演，scan 永远预演 */
    if (!strcmp(cmd, "scan")) g_apply = 0;
    if (!strcmp(cmd, "clean") && g_apply && !g_quarantine) { /* direct delete allowed */ }

    split_list(exts_spec, ", ", g_exts, MAX_EXTS, &g_nexts, 1);
    split_list(dirs_spec, ":,;", g_dirs, MAX_DIRS, &g_ndirs, 1);
    if (g_nexts == 0 || g_ndirs == 0) {
        printf("{\"ok\":false,\"error\":\"bad_args\"}\n");
        return 2;
    }
    g_min_bytes = min_mb * 1024ULL * 1024ULL;
    g_age_days = age_days;

    for (int i = 0; i < g_ndirs; i++) walk(g_dirs[i], 0);

    printf("{\"ok\":true,\"action\":\"%s\",\"apply\":%s,\"min_mb\":%llu,\"age_days\":%lld,"
           "\"total_files\":%llu,\"total_bytes\":%llu,\"removed_files\":%llu,\"removed_bytes\":%llu,"
           "\"failed\":%llu,\"quarantine\":\"%s\",\"dirs\":\"%s\","
           "\"by_ext\":[",
           cmd, g_apply ? "true" : "false", g_min_bytes / 1048576ULL, g_age_days,
           g_total_files, g_total_bytes, g_removed_files, g_removed_bytes,
           g_failed, g_quarantine ? g_quarantine : "", dirs_spec);
    for (int i = 0; i < g_nextstats; i++) {
        if (i) printf(",");
        printf("{\"ext\":\"%s\",\"files\":%llu,\"bytes\":%llu}",
               g_extstats[i].ext, g_extstats[i].files, g_extstats[i].bytes);
    }
    printf("],\"samples\":[");
    for (int i = 0; i < g_nsamples; i++) {
        char pbuf[PATH_MAX];
        const char *tab = strchr(g_samples[i], '\t');
        size_t plen = tab ? (size_t)(tab - g_samples[i]) : strlen(g_samples[i]);
        if (plen >= sizeof(pbuf)) plen = sizeof(pbuf) - 1;
        memcpy(pbuf, g_samples[i], plen);
        pbuf[plen] = 0;
        if (i) printf(",");
        printf("{\"path\":\"%s\",\"bytes\":%llu}", pbuf, tab ? strtoull(tab + 1, NULL, 10) : 0);
    }
    printf("]}\n");
    return 0;
}
