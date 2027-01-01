/* ---------------- CZero target scan / clean ---------------- */
typedef struct {
    char key[200];
    char label[128];
    char pkg[128];
    unsigned long long bytes;
    long count;
} Group;

static int cmp_group(const void *a, const void *b) {
    const Group *x = (const Group *)a, *y = (const Group *)b;
    if (x->bytes < y->bytes) return 1;
    if (x->bytes > y->bytes) return -1;
    return 0;
}

static int pkg_from_path(const char *path, char *out, size_t cap) {
    static const char *roots[] = {
        "/data/data/", "/data/user/0/", "/data/user_de/0/",
        "/data_mirror/data_ce/null/0/", "/data_mirror/data_de/null/0/",
        "/storage/emulated/0/Android/data/", "/data/media/0/Android/data/", NULL
    };
    for (int i = 0; roots[i]; i++) {
        const char *p = strstr(path, roots[i]);
        if (!p) continue;
        p += strlen(roots[i]);
        const char *slash = strchr(p, '/');
        size_t l = slash ? (size_t)(slash - p) : strlen(p);
        if (l < 4 || l >= cap || l >= 128) continue;
        int has_dot = 0, ok = 1;
        for (size_t k = 0; k < l; k++) {
            char c = p[k];
            if (c == '.') has_dot = 1;
            else if (!(isalnum((unsigned char)c) || c == '_')) { ok = 0; break; }
        }
        if (!ok || !has_dot) continue;
        memcpy(out, p, l);
        out[l] = 0;
        return 1;
    }
    return 0;
}

static const char *target_label(const char *t) {
    if (!strcmp(t, "wechat")) return "微信缓存";
    if (!strcmp(t, "qq")) return "QQ 缓存";
    if (!strcmp(t, "douyin")) return "抖音缓存";
    return "通用垃圾";
}

static char *target_bin(const char *t) {
    if (!strcmp(t, "wechat")) return strdup(CZ_ROOT "/list/Tencent/tencentmm");
    if (!strcmp(t, "qq")) return strdup(CZ_ROOT "/list/Tencent/mobileqq");
    if (!strcmp(t, "douyin")) return strdup(CZ_ROOT "/list/Tencent/ugcaweme");
    return strdup(CZ_ROOT "/list/customize");
}

static void do_cz_scan(const char *t, SB *out) {
    long long t0 = now_ms();
    char *bin = target_bin(t);
    char *argv[] = {bin, "scan", NULL};
    int rc = 0;
    char *txt = run_argv(argv, CZ_ROOT, 90, NULL, 0, &rc);
    free(bin);

    Group *gs = NULL;
    int ng = 0, cap = 0;
    char *save = NULL;
    unsigned long long total_b = 0;
    long total_n = 0;
    for (char *ln = strtok_r(txt, "\n", &save); ln; ln = strtok_r(NULL, "\n", &save)) {
        if (strncmp(ln, "CZS|", 4) != 0) continue;
        char *lstart = ln + 4;
        char *b1 = strchr(lstart, '|');
        if (!b1) continue;
        *b1 = 0;
        char *sstr = b1 + 1;
        char *b2 = strchr(sstr, '|');
        if (!b2) continue;
        *b2 = 0;
        char *path = b2 + 1;
        size_t pl = strlen(path);
        while (pl && (path[pl - 1] == '\r' || path[pl - 1] == '\n')) path[--pl] = 0;
        unsigned long long sz = strtoull(sstr, NULL, 10);

        char key[200] = {0};
        char pkg[128] = {0};
        char label[128] = {0};
        if (!strcmp(t, "junk")) {
            if (pkg_from_path(path, pkg, sizeof(pkg))) {
                snprintf(key, sizeof(key), "pkg:%s", pkg);
            } else {
                snprintf(key, sizeof(key), "%s", "misc");
                snprintf(label, sizeof(label), "%s", "外部存储与系统垃圾");
            }
        } else {
            if (lstart[0]) {
                snprintf(label, sizeof(label), "%s", lstart);
            } else {
                snprintf(label, sizeof(label), "应用缓存");
            }
            snprintf(key, sizeof(key), "lbl:%s", label);
        }

        Group *g = NULL;
        for (int i = 0; i < ng; i++) {
            if (strcmp(gs[i].key, key) == 0) { g = &gs[i]; break; }
        }
        if (!g) {
            if (ng >= cap) {
                cap = cap ? cap * 2 : 128;
                gs = (Group *)realloc(gs, sizeof(Group) * (size_t)cap);
            }
            g = &gs[ng++];
            memset(g, 0, sizeof(*g));
            snprintf(g->key, sizeof(g->key), "%s", key);
            snprintf(g->pkg, sizeof(g->pkg), "%s", pkg);
            snprintf(g->label, sizeof(g->label), "%s", label);
        }
        g->bytes += sz;
        g->count++;
        total_b += sz;
        total_n++;
    }
    free(txt);
    long long ms = now_ms() - t0;
    if (ng > 1) qsort(gs, (size_t)ng, sizeof(Group), cmp_group);

    sb_add(out, "{\"ok\":true,\"target\":");
    sb_json(out, t);
    sb_addf(out, ",\"total_bytes\":%llu,\"count\":%ld,\"ms\":%lld,\"groups\":[", total_b, total_n, ms);
    int maxshow = ng < 60 ? ng : 60;
    for (int i = 0; i < maxshow; i++) {
        if (i) sb_add(out, ",");
        sb_add(out, "{\"name\":");
        sb_json(out, gs[i].pkg[0] ? gs[i].pkg : (gs[i].label[0] ? gs[i].label : gs[i].key));
        sb_add(out, ",\"label\":");
        sb_json(out, gs[i].label);
        sb_add(out, ",\"pkg\":");
        sb_json(out, gs[i].pkg);
        sb_addf(out, ",\"bytes\":%llu,\"count\":%ld}", gs[i].bytes, gs[i].count);
    }
    sb_add(out, "]}");
    if (gs) free(gs);
}

static void append_history(const char *body) {
    FILE *f = fopen(HIST_LOG, "a");
    time_t t = time(NULL);
    char ts[32];
    strftime(ts, sizeof(ts), "%m-%d %H:%M", localtime(&t));
    if (f) {
        fprintf(f, "%s | %s\n", ts, body);
        fclose(f);
    }
    SB j;
    sb_init(&j);
    sb_add(&j, "{\"ts\":");
    sb_json(&j, ts);
    sb_add(&j, ",\"text\":");
    sb_json(&j, body);
    sb_add(&j, "}");
    int fd = open(LAST_JSON, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd >= 0) { write(fd, j.p, j.n); close(fd); }
    free_sb(&j);
}

