/* ---------------- App cache / empty / corpse / bigfile / tools ---------------- */

typedef struct { char pkg[160]; unsigned long long size; int running, partial, allowed; char paths[1200]; } CacheRow;

static int cmp_cache_row(const void *a, const void *b) {
    const CacheRow *x = (const CacheRow *)a, *y = (const CacheRow *)b;
    if (x->size < y->size) return 1;
    if (x->size > y->size) return -1;
    return 0;
}

static void do_app_cache_scan(SB *out) {
    char *argv[] = {AP_SCAN, "cache", "--whitelist", AP_WL, NULL};
    int rc = 0;
    char *raw = run_argv(argv, "/", 90, NULL, 0, &rc);
    char *ipos = strstr(raw, "\"items\":[");
    CacheRow *rows = NULL;
    int nr = 0, cap = 0;
    unsigned long long total_b = 0;
    if (ipos) {
        char *cur = ipos + 8, *e = NULL, *o = NULL;
        while ((o = next_obj(&cur, &e)) != NULL) {
            CacheRow r;
            memset(&r, 0, sizeof(r));
            j_str(o, e, "package", r.pkg, sizeof(r.pkg));
            if (!r.pkg[0]) j_str(o, e, "packageName", r.pkg, sizeof(r.pkg));
            if (!r.pkg[0]) continue;
            r.size = j_u64(o, e, "size", 0);
            r.running = j_bool(o, e, "running", 0);
            r.partial = j_bool(o, e, "partial", 0);
            r.allowed = j_bool(o, e, "cleanup_allowed", 1);
            if (j_find_key(o, e, "running") == NULL) {
                /* fallback to own proc scan if running field absent */
            }
            if (is_running_pkg(r.pkg)) r.running = 1;
            /* extract paths */
            const char *pp = strstr(o, "\"paths\":[");
            if (pp) {
                pp = strchr(pp, '[');
                if (pp < (const char *)o + strlen(o) && pp) {
                    char *pcur = (char *)(pp + 1);
                    int pf = 1;
                    size_t pn = 0;
                    while (*pcur && *pcur != ']' && pn + 4 < sizeof(r.paths)) {
                        while (*pcur == ' ' || *pcur == ',') pcur++;
                        if (*pcur != '"') break;
                        pcur++;
                        if (!pf) r.paths[pn++] = ';';
                        pf = 0;
                        while (*pcur && *pcur != '"') {
                            if (*pcur == '\\' && pcur[1]) pcur++;
                            if (pn + 2 < sizeof(r.paths)) r.paths[pn++] = *pcur;
                            pcur++;
                        }
                        if (*pcur == '"') pcur++;
                    }
                    r.paths[pn] = 0;
                }
            }
            if (wl_pkg_in_config(r.pkg) || in_user_wl_prefix(r.pkg)) r.allowed = 0;
            if (nr >= cap) { cap = cap ? cap * 2 : 256; rows = (CacheRow *)realloc(rows, sizeof(CacheRow) * cap); }
            rows[nr++] = r;
            if (!r.running && r.allowed) total_b += r.size;
        }
    }
    free(raw);
    if (nr > 1) qsort(rows, (size_t)nr, sizeof(CacheRow), cmp_cache_row);
    sb_add(out, "{\"ok\":true,\"total_bytes\":");
    sb_addf(out, "%llu,\"count\":%d,\"items\":[", total_b, nr);
    int show = nr < 300 ? nr : 300;
    for (int i = 0; i < show; i++) {
        if (i) sb_add(out, ",");
        sb_add(out, "{\"pkg\":");
        sb_json(out, rows[i].pkg);
        sb_addf(out, ",\"bytes\":%llu,\"running\":%s,\"allowed\":%s,\"paths\":",
                rows[i].size, rows[i].running ? "true" : "false", (rows[i].allowed && !rows[i].running) ? "true" : "false");
        sb_json(out, rows[i].paths);
        sb_add(out, "}");
    }
    sb_add(out, "]}");
    free(rows);
}

static void do_app_cache_clean(const char *sel_pkgs, SB *out) {
    char *argv[] = {AP_SCAN, "cache", "--whitelist", AP_WL, NULL};
    int rc = 0;
    char *raw = run_argv(argv, "/", 90, NULL, 0, &rc);
    char *ipos = strstr(raw, "\"items\":[");
    unsigned long long freed = 0;
    int apps = 0, paths_done = 0, skipped_running = 0;

    if (ipos) {
        char *cur = ipos + 8, *e = NULL, *o = NULL;
        while ((o = next_obj(&cur, &e)) != NULL) {
            char pkg[160];
            j_str(o, e, "package", pkg, sizeof(pkg));
            if (!pkg[0]) continue;
            if (sel_pkgs && strcmp(sel_pkgs, "all") != 0 && strcmp(sel_pkgs, "") != 0) {
                char pat[600], test[200];
                snprintf(pat, sizeof(pat), ",%s,", sel_pkgs);
                snprintf(test, sizeof(test), ",%s,", pkg);
                if (!strstr(pat, test)) continue;
            }
            if (wl_pkg_in_config(pkg)) continue;
            if (is_running_pkg(pkg)) { skipped_running++; continue; }

            /* clean internal cache dirs plus external Android/data/<pkg>/cache only */
            const char *pre[] = {"/data/data/", "/data/user/0/", "/data/user_de/0/",
                                 "/data/media/0/Android/data/", "/storage/emulated/0/Android/data/", NULL};
            for (int k = 0; pre[k]; k++) {
                char cdir[512];
                snprintf(cdir, sizeof(cdir), "%s%s/cache", pre[k], pkg);
                struct stat st;
                if (lstat(cdir, &st) != 0 || !S_ISDIR(st.st_mode) || S_ISLNK(st.st_mode)) continue;
                if (in_user_wl_prefix(cdir)) continue;
                g_cache_freed = 0;
                snprintf(g_cache_root, sizeof(g_cache_root), "%s", cdir);
                nftw(cdir, rm_cache_cb, 16, FTW_DEPTH | FTW_PHYS);
                freed += g_cache_freed;
                paths_done++;
            }
            apps++;
        }
    }
    free(raw);

    char hbuf[256];
    snprintf(hbuf, sizeof(hbuf), "App cache cleaned: %d apps, %.1f MB freed (skipped %d running)",
             apps, freed / 1048576.0, skipped_running);
    append_history(hbuf);
    sb_addf(out, "{\"ok\":true,\"freed_bytes\":%llu,\"count\":%d,\"paths\":%d,\"skipped_running\":%d}",
            freed, apps, paths_done, skipped_running);
}

static void emit_dir_list(SB *out) {
    long long t0 = (long long)time(NULL) * 1000;
    (void)t0;
    sb_add(out, "{\"ok\":true,\"count\":");
    sb_addf(out, "%d,\"items\":[", g_ndirs);
    int lim = g_ndirs < 1000 ? g_ndirs : 1000;
    for (int i = 0; i < lim; i++) {
        if (i) sb_add(out, ",");
        sb_json(out, g_dirs[i].path);
    }
    sb_add(out, "]}");
}

static void do_empty_scan(SB *out) {
    g_ndirs = 0;
    scan_empty_dirs_rec("/data/media/0", 0);
    emit_dir_list(out);
}

static int cmp_dir_depth_desc(const void *a, const void *b) {
    const DirItem *x = (const DirItem *)a, *y = (const DirItem *)b;
    int cx = 0, cy = 0;
    for (const char *p = x->path; *p; p++) if (*p == '/') cx++;
    for (const char *p = y->path; *p; p++) if (*p == '/') cy++;
    return cy - cx;
}

static void do_empty_clean(SB *out) {
    g_ndirs = 0;
    scan_empty_dirs_rec("/data/media/0", 0);
    if (g_ndirs > 1) qsort(g_dirs, (size_t)g_ndirs, sizeof(DirItem), cmp_dir_depth_desc);
    int removed = 0;
    for (int i = 0; i < g_ndirs; i++) {
        const char *p = g_dirs[i].path;
        if (is_protected_dir(p)) continue;
        if (rmdir(p) == 0) removed++;
    }
    char hbuf[128];
    snprintf(hbuf, sizeof(hbuf), "Empty folders removed: %d", removed);
    append_history(hbuf);
    g_ndirs = 0;
    sb_addf(out, "{\"ok\":true,\"removed\":%d}", removed);
}

static int path_in_csv(const char *path, const char *csv) {
    if (!csv || !csv[0]) return 0;
    if (!strcmp(csv, "all")) return 1;
    size_t pl = strlen(path);
    const char *p = csv;
    while (*p) {
        while (*p == ',') p++;
        const char *c = strchr(p, ',');
        size_t l = c ? (size_t)(c - p) : strlen(p);
        if (l == pl && memcmp(p, path, l) == 0) return 1;
        if (!c) break;
        p = c + 1;
    }
    return 0;
}

static void do_corpse_scan(SB *out) {
    char *argv[] = {AP_SCAN, "corpse", NULL};
    int rc = 0;
    char *raw = run_argv(argv, "/", 60, NULL, 0, &rc);
    char *ipos = strstr(raw, "\"candidates\":[");
    unsigned long long total_b = 0;
    SB items;
    sb_init(&items);
    int n = 0;
    if (ipos) {
        char *cur = ipos + 14, *e = NULL, *o = NULL;
        while ((o = next_obj(&cur, &e)) != NULL) {
            char p[1024], note[256], risk[16];
            j_str(o, e, "path", p, sizeof(p));
            j_str(o, e, "note", note, sizeof(note));
            j_str(o, e, "risk", risk, sizeof(risk));
            unsigned long long sz = j_u64(o, e, "size", 0);
            if (!p[0] || sz == 0) continue;
            if (in_user_wl_prefix(p)) continue;
            total_b += sz;
            if (n++) sb_add(&items, ",");
            sb_add(&items, "{\"path\":");
            sb_json(&items, p);
            sb_addf(&items, ",\"bytes\":%llu,\"risk\":", sz);
            sb_json(&items, risk);
            sb_add(&items, ",\"note\":");
            sb_json(&items, note);
            sb_add(&items, "}");
        }
    }
    free(raw);
    sb_addf(out, "{\"ok\":true,\"total_bytes\":%llu,\"count\":%d,\"items\":[", total_b, n);
    sb_add(out, items.p ? items.p : "");
    sb_add(out, "]}");
    free_sb(&items);
}

static int path_is_safe_corpse_root(const char *p) {
    static const char *ok[] = {"/data/media/0/Android/data/", "/data/media/0/Android/obb/",
                               "/data/media/0/Android/media/", "/data/user/0/", "/data/user_de/0/", NULL};
    for (int i = 0; ok[i]; i++) if (strncmp(p, ok[i], strlen(ok[i])) == 0) return 1;
    return 0;
}

static void do_corpse_clean(const char *sel, SB *out) {
    /* Only delete paths that still appear in a fresh corpse scan AND not in whitelist */
    char *argv[] = {AP_SCAN, "corpse", NULL};
    int rc = 0;
    char *raw = run_argv(argv, "/", 60, NULL, 0, &rc);
    char *ipos = strstr(raw, "\"candidates\":[");
    unsigned long long freed = 0;
    int removed = 0, skipped = 0;
    if (ipos && sel && sel[0]) {
        char *cur = ipos + 14, *e = NULL, *o = NULL;
        while ((o = next_obj(&cur, &e)) != NULL) {
            char p[1024];
            j_str(o, e, "path", p, sizeof(p));
            if (!p[0]) continue;
            if (!path_in_csv(p, sel)) continue;
            if (!path_is_safe_corpse_root(p) || in_user_wl_prefix(p)) { skipped++; continue; }
            struct stat st;
            if (lstat(p, &st) != 0 || !S_ISDIR(st.st_mode) || S_ISLNK(st.st_mode)) { skipped++; continue; }
            unsigned long long fb = rm_tree_bytes(p, NULL);
            if (rmdir(p) == 0) { freed += fb; removed++; }
            else { skipped++; }
        }
    }
    free(raw);
    char hbuf[200];
    snprintf(hbuf, sizeof(hbuf), "Uninstalled leftovers removed: %d items, %.1f MB", removed, freed / 1048576.0);
    append_history(hbuf);
    sb_addf(out, "{\"ok\":true,\"freed_bytes\":%llu,\"removed\":%d,\"skipped\":%d}", freed, removed, skipped);
}

static void do_big_action(int apply, const char *min_mb, const char *age_days, SB *out) {
    const char *mm = (min_mb && atoi(min_mb) > 0) ? min_mb : "20";
    const char *ad = (age_days && atoi(age_days) >= 0) ? age_days : "7";
    char *argv[16];
    int k = 0;
    argv[k++] = EXT_TOOL;
    argv[k++] = (char *)(apply ? "clean" : "scan");
    argv[k++] = "--min-mb"; argv[k++] = (char *)mm;
    argv[k++] = "--age-days"; argv[k++] = (char *)ad;
    if (apply) {
        mkdir_p(QDIR);
        argv[k++] = "--apply";
        argv[k++] = "--quarantine"; argv[k++] = QDIR;
    }
    argv[k] = NULL;
    int rc = 0;
    char *txt = run_argv(argv, "/", 120, NULL, 0, &rc);
    if (apply) {
        char *rb = strstr(txt, "\"removed_bytes\":");
        unsigned long long freed = rb ? strtoull(rb + 14, NULL, 10) : 0;
        char hbuf[200];
        snprintf(hbuf, sizeof(hbuf), "Big files moved to quarantine: %.1f MB (restorable from recycle page)", freed / 1048576.0);
        append_history(hbuf);
    }
    /* compact whitespace/newlines into single JSON line */
    SB one; sb_init(&one);
    for (char *p = txt; *p; p++) if (*p != '\n' && *p != '\r' && *p != '\t') sb_addn(&one, p, 1);
    sb_add(out, one.p ? one.p : "{\"ok\":false}");
    free_sb(&one);
    free(txt);
}

static void do_system_trim(SB *out) {
    char *a1[] = {"/system/bin/pm", "trim-caches", "4096G", NULL};
    int rc1 = 0;
    char *o1 = run_argv(a1, "/", 120, NULL, 0, &rc1);
    free(o1);
    char *a2[] = {"/system/bin/sm", "fstrim", NULL};
    int rc2 = 0;
    char *o2 = run_argv(a2, "/", 180, NULL, 0, &rc2);
    free(o2);
    append_history("System cache trim (pm trim-caches + fstrim) executed");
    sb_addf(out, "{\"ok\":true,\"pm_rc\":%d,\"fstrim_rc\":%d}", rc1, rc2);
}

/* ---------------- v5.3 大文件隔离区（QDIR + manifest.tsv）管理 ----------------
 * 与 oneclean_ext.c 共用同一份清单：<隔离文件名>\t<原始绝对路径>\t<大小>\t<原mtime>\t<隔离时刻>
 * 面板可列出每个隔离文件、按原路径恢复、逐个或全部彻底删除；未登记清单的文件不会被自动删除。 */
static int q_name_ok(const char *n) {
    if (!n || !*n || strlen(n) > 240) return 0;
    if (strchr(n, '/') || strchr(n, '\\') || !strcmp(n, ".") || !strcmp(n, "..") || !strcmp(n, "manifest.tsv")) return 0;
    return 1;
}

static void quarantine_stats(unsigned long long *bytes, int *files) {
    unsigned long long b = 0; int f = 0;
    DIR *d = opendir(QDIR);
    if (d) {
        struct dirent *de;
        while ((de = readdir(d))) {
            if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..") || !strcmp(de->d_name, "manifest.tsv")) continue;
            char p[1400];
            snprintf(p, sizeof(p), QDIR "/%s", de->d_name);
            struct stat st;
            if (lstat(p, &st) == 0 && S_ISREG(st.st_mode)) { b += (unsigned long long)st.st_size; f++; }
        }
        closedir(d);
    }
    if (bytes) *bytes = b;
    if (files) *files = f;
}

static int q_manifest_lookup(const char *name, char *orig, size_t ocap, long long *ts) {
    FILE *fp = fopen(QDIR "/manifest.tsv", "r");
    if (!fp) return 0;
    char buf[2048];
    int hit = 0;
    size_t nl = strlen(name);
    while (fgets(buf, sizeof(buf), fp)) {
        char *t1 = strchr(buf, '\t');
        if (!t1 || (size_t)(t1 - buf) != nl || strncmp(buf, name, nl) != 0) continue;
        char *p = t1 + 1;
        char *t2 = strchr(p, '\t');
        if (!t2) continue;
        *t2 = 0;
        if (orig && ocap) snprintf(orig, ocap, "%s", p);
        if (ts) {
            char *t3 = strchr(t2 + 1, '\t');
            char *t4 = t3 ? strchr(t3 + 1, '\t') : NULL;
            *ts = t4 ? strtoll(t4 + 1, NULL, 10) : 0;
        }
        hit = 1;
        break;
    }
    fclose(fp);
    return hit;
}

static void q_prune_manifest(void) {
    FILE *fp = fopen(QDIR "/manifest.tsv", "r");
    if (!fp) return;
    SB keep;
    sb_init(&keep);
    char buf[2048];
    while (fgets(buf, sizeof(buf), fp)) {
        char *t1 = strchr(buf, '\t');
        if (!t1) continue;
        size_t l = (size_t)(t1 - buf);
        if (l == 0 || l >= 256) continue;
        char name[256];
        memcpy(name, buf, l);
        name[l] = 0;
        if (!q_name_ok(name)) continue;
        char p[1400];
        snprintf(p, sizeof(p), QDIR "/%s", name);
        if (access(p, F_OK) == 0) sb_add(&keep, buf);
    }
    fclose(fp);
    if (keep.p) {
        char tmp[1400];
        snprintf(tmp, sizeof(tmp), QDIR "/manifest.tsv.tmp");
        int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0664);
        if (fd >= 0) {
            if (keep.n) { ssize_t w = write(fd, keep.p, keep.n); (void)w; }
            close(fd);
            rename(tmp, QDIR "/manifest.tsv");
        }
    }
    free_sb(&keep);
}

static void do_qlist(SB *out) {
    SB items;
    sb_init(&items);
    int n = 0;
    unsigned long long total = 0;
    DIR *d = opendir(QDIR);
    if (d) {
        struct dirent *de;
        while ((de = readdir(d))) {
            if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..") || !strcmp(de->d_name, "manifest.tsv")) continue;
            if (!q_name_ok(de->d_name)) continue;
            char p[1400];
            snprintf(p, sizeof(p), QDIR "/%s", de->d_name);
            struct stat st;
            if (lstat(p, &st) != 0 || !S_ISREG(st.st_mode)) continue;
            char orig[1024] = "";
            long long ts = 0;
            int has = q_manifest_lookup(de->d_name, orig, sizeof(orig), &ts);
            if (!has || ts <= 0) ts = (long long)st.st_mtime;
            total += (unsigned long long)st.st_size;
            if (n++) sb_add(&items, ",");
            sb_add(&items, "{\"name\":");
            sb_json(&items, de->d_name);
            sb_add(&items, ",\"orig\":");
            sb_json(&items, orig);
            sb_addf(&items, ",\"bytes\":%llu,\"ts\":%lld,\"known\":%s}",
                    (unsigned long long)st.st_size, ts, (has && orig[0]) ? "true" : "false");
        }
        closedir(d);
    }
    sb_addf(out, "{\"ok\":true,\"bytes\":%llu,\"count\":%d,\"items\":[", total, n);
    sb_add(out, items.p ? items.p : "");
    sb_add(out, "]}");
    free_sb(&items);
}

/* 逐级创建目录，新目录继承“最近已存在祖先”的属主（共享存储里保持 app 属主可读写） */
static void q_ensure_parent(const char *dstdir, uid_t *u_out, gid_t *g_out) {
    struct stat st;
    if (stat(dstdir, &st) == 0 && S_ISDIR(st.st_mode)) {
        *u_out = st.st_uid;
        *g_out = st.st_gid;
        return;
    }
    uid_t u = 0;
    gid_t g = 2000;
    char anc[1200];
    snprintf(anc, sizeof(anc), "%s", dstdir);
    while (1) {
        char *sl = strrchr(anc, '/');
        if (!sl || sl == anc) break;
        *sl = 0;
        if (stat(anc, &st) == 0 && S_ISDIR(st.st_mode)) { u = st.st_uid; g = st.st_gid; break; }
    }
    char copy[1200];
    snprintf(copy, sizeof(copy), "%s", dstdir);
    char cur[1200];
    cur[0] = 0;
    char *save = NULL;
    for (char *tok = strtok_r(copy, "/", &save); tok; tok = strtok_r(NULL, "/", &save)) {
        size_t cl = strlen(cur);
        snprintf(cur + cl, sizeof(cur) - cl, "/%s", tok);
        if (mkdir(cur, 0770) == 0) {
            chown(cur, u, g);
            chmod(cur, 0770);
        }
    }
    *u_out = u;
    *g_out = g;
}

static void do_qrestore(const char *id, SB *out) {
    int all = (id && !strcmp(id, "all"));
    if (!all && !q_name_ok(id)) { sb_add(out, "{\"ok\":false,\"error\":\"bad_name\"}"); return; }
    int restored = 0, failed = 0, nomanifest = 0;
    SB items;
    sb_init(&items);
    int first = 1;
    DIR *d = opendir(QDIR);
    if (d) {
        struct dirent *de;
        while ((de = readdir(d))) {
            if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0 || strcmp(de->d_name, "manifest.tsv") == 0) continue;
            if (!q_name_ok(de->d_name)) continue;
            if (!all && strcmp(de->d_name, id) != 0) continue;
            char src[1400];
            snprintf(src, sizeof(src), QDIR "/%s", de->d_name);
            struct stat st;
            if (lstat(src, &st) != 0 || !S_ISREG(st.st_mode)) continue;
            char orig[1024] = "";
            long long ts = 0;
            if (!q_manifest_lookup(de->d_name, orig, sizeof(orig), &ts) || orig[0] != '/') {
                nomanifest++;
                failed++;
                continue;
            }
            char dst[1200];
            const char *emu = "/storage/emulated/0/";
            if (strncmp(orig, emu, strlen(emu)) == 0)
                snprintf(dst, sizeof(dst), "/data/media/0/%s", orig + strlen(emu));
            else
                snprintf(dst, sizeof(dst), "%s", orig);
            if (strncmp(dst, "/data/media/0/", 14) != 0 || strstr(dst, "/../") || strstr(dst, "/./")) {
                failed++;
                continue;
            }
            char ddir[1200];
            snprintf(ddir, sizeof(ddir), "%s", dst);
            char *sl = strrchr(ddir, '/');
            if (!sl) { failed++; continue; }
            *sl = 0;
            uid_t u = 0;
            gid_t g = 2000;
            q_ensure_parent(ddir, &u, &g);
            if (access(dst, F_OK) == 0) {
                char nb[1300];
                snprintf(nb, sizeof(nb), "%s/已恢复_%s", ddir, strrchr(dst, '/') + 1);
                snprintf(dst, sizeof(dst), "%s", nb);
            }
            int ok = (rename(src, dst) == 0);
            if (!ok) {
                ok = (copy_file(src, dst) == 0);
                if (ok) unlink(src);
            }
            if (ok) {
                chown(dst, u, g);
                chmod(dst, 0660);
                restored++;
                if (!first) sb_add(&items, ",");
                first = 0;
                sb_add(&items, "{\"name\":");
                sb_json(&items, de->d_name);
                sb_add(&items, ",\"to\":");
                sb_json(&items, dst);
                sb_add(&items, "}");
            } else {
                failed++;
            }
        }
        closedir(d);
    }
    q_prune_manifest();
    char hbuf[200];
    snprintf(hbuf, sizeof(hbuf), "Quarantine restored %d file(s), %d failed", restored, failed);
    append_history(hbuf);
    sb_addf(out, "{\"ok\":true,\"restored\":%d,\"failed\":%d,\"no_manifest\":%d,\"items\":[",
            restored, failed, nomanifest);
    sb_add(out, items.p ? items.p : "");
    sb_add(out, "]}");
    free_sb(&items);
}

static void do_qpurge(const char *id, SB *out) {
    int all = (id && !strcmp(id, "all"));
    if (!all && !q_name_ok(id)) { sb_add(out, "{\"ok\":false,\"error\":\"bad_name\"}"); return; }
    unsigned long long freed = 0;
    int files = 0;
    DIR *d = opendir(QDIR);
    if (d) {
        struct dirent *de;
        while ((de = readdir(d))) {
            if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0 || strcmp(de->d_name, "manifest.tsv") == 0) continue;
            if (!q_name_ok(de->d_name)) continue;
            if (!all && strcmp(de->d_name, id) != 0) continue;
            char p[1400];
            snprintf(p, sizeof(p), QDIR "/%s", de->d_name);
            struct stat st;
            if (lstat(p, &st) != 0) continue;
            if (S_ISREG(st.st_mode)) {
                if (unlink(p) == 0) { freed += (unsigned long long)st.st_size; files++; }
            } else if (S_ISDIR(st.st_mode) && !S_ISLNK(st.st_mode)) {
                long nf = 0;
                freed += rm_tree_bytes(p, &nf);
                rmdir(p);
                files += (int)nf;
            } else {
                unlink(p);
            }
        }
        closedir(d);
    }
    q_prune_manifest();
    char hbuf[180];
    snprintf(hbuf, sizeof(hbuf), "Quarantine purged %d file(s), freed %.1f MB", files, freed / 1048576.0);
    append_history(hbuf);
    sb_addf(out, "{\"ok\":true,\"freed_bytes\":%llu,\"files\":%d}", freed, files);
}
