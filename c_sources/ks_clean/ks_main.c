/* ---------------- Settings / WL / Status / main ---------------- */

static int get_recycle_keep_days(void) {
    char *cfg = read_file(CZ_ROOT "/config.json");
    int days = (int)j_u64(cfg, cfg + strlen(cfg), "recycle_keep_days", 2);
    free(cfg);
    if (days < 0) days = 0;
    if (days > 30) days = 30;
    return days;
}

static void set_recycle_keep_days(int days) {
    if (days < 0) days = 0;
    if (days > 30) days = 30;
    char *cfg = read_file(CZ_ROOT "/config.json");
    char needle[64];
    snprintf(needle, sizeof(needle), "\"recycle_keep_days\": %d", days);
    /* find numeric value after recycle_keep_days and replace */
    char *p = strstr(cfg, "\"recycle_keep_days\"");
    SB out; sb_init(&out);
    if (p) {
        sb_addn(&out, cfg, (size_t)(p - cfg));
        sb_addf(&out, "\"recycle_keep_days\": %d", days);
        char *colon = strchr(p, ':');
        char *v = colon ? colon + 1 : p;
        while (*v == ' ') v++;
        while (isdigit((unsigned char)*v)) v++;
        sb_add(&out, v);
    } else {
        sb_add(&out, cfg);
    }
    int fd = open(CZ_ROOT "/config.json", O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd >= 0) { write(fd, out.p, out.n); close(fd); }
    free(cfg);
    free_sb(&out);
}

static void do_wl_list(SB *out) {
    char *uw = read_file(USER_WL);
    sb_add(out, "{\"ok\":true,\"lines\":[");
    int n = 0;
    char *save = NULL;
    for (char *ln = strtok_r(uw, "\n", &save); ln; ln = strtok_r(NULL, "\n", &save)) {
        while (*ln == ' ') ln++;
        size_t l = strlen(ln);
        while (l && (ln[l-1] == '\r' || ln[l-1] == ' ')) ln[--l] = 0;
        if (!l || ln[0] == '#') continue;
        if (n++) sb_add(out, ",");
        sb_json(out, ln);
    }
    sb_addf(out, "],\"count\":%d}", n);
    free(uw);
}

static void do_wl_edit(const char *op, const char *val, SB *out) {
    if (!val || !*val || strlen(val) > 200 || strchr(val, '\n') || strchr(val, '\r')) {
        sb_add(out, "{\"ok\":false,\"error\":\"bad_value\"}");
        return;
    }
    char *uw = read_file(USER_WL);
    SB outbuf; sb_init(&outbuf);
    int found = 0;
    char *save = NULL;
    for (char *ln = strtok_r(uw, "\n", &save); ln; ln = strtok_r(NULL, "\n", &save)) {
        while (*ln == ' ') ln++;
        size_t l = strlen(ln);
        while (l && (ln[l-1] == '\r' || ln[l-1] == ' ')) ln[--l] = 0;
        if (!l || ln[0] == '#') continue;
        if (strcmp(ln, val) == 0) { found = 1; continue; }
        sb_add(&outbuf, ln);
        sb_add(&outbuf, "\n");
    }
    if (!strcmp(op, "add") && !found) {
        sb_add(&outbuf, val);
        sb_add(&outbuf, "\n");
    }
    int fd = open(USER_WL, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd >= 0) { write(fd, outbuf.p, outbuf.n); close(fd); }
    rebuild_whitelist();
    sync_ap_wl();     /* v5.3: 包名条目镜像到 AP_WL 托管块，白名单单轨化 */
    free(uw);
    free_sb(&outbuf);
    do_wl_list(out);
}

static void do_history(SB *out) {
    char *txt = read_file(HIST_LOG);
    char *lines[40];
    int n = 0;
    char *save = NULL;
    for (char *ln = strtok_r(txt, "\n", &save); ln; ln = strtok_r(NULL, "\n", &save)) {
        if (!*ln) continue;
        if (n < 40) lines[n++] = ln;
    }
    sb_add(out, "{\"ok\":true,\"items\":[");
    int start = n > 25 ? n - 25 : 0;
    int first = 1;
    for (int i = n - 1; i >= start; i--) {
        if (!first) sb_add(out, ",");
        first = 0;
        char *sep = strstr(lines[i], " | ");
        char ts[32] = "", msg[512] = "";
        if (sep) {
            size_t tl = (size_t)(sep - lines[i]);
            if (tl >= sizeof(ts)) tl = sizeof(ts) - 1;
            memcpy(ts, lines[i], tl); ts[tl] = 0;
            snprintf(msg, sizeof(msg), "%s", sep + 3);
        } else {
            snprintf(msg, sizeof(msg), "%s", lines[i]);
        }
        sb_add(out, "{\"ts\":");
        sb_json(out, ts);
        sb_add(out, ",\"text\":");
        sb_json(out, msg);
        sb_add(out, "}");
    }
    sb_add(out, "]}");
    free(txt);
}

static void do_status(SB *out) {
    ensure_init();
    struct statvfs vfs;
    unsigned long long total = 0, freeb = 0;
    if (statvfs("/data/media/0", &vfs) == 0) {
        total = (unsigned long long)vfs.f_blocks * (unsigned long long)vfs.f_frsize;
        freeb = (unsigned long long)vfs.f_bavail * (unsigned long long)vfs.f_frsize;
    }
    RecInfo ri;
    get_recycle(&ri);
    unsigned long long qb = 0; int qf = 0;
    quarantine_stats(&qb, &qf);
    sb_add(out, "{\"ok\":true,\"version\":\"5.3\",\"disk_total\":");
    sb_addf(out, "%llu,\"disk_free\":%llu,\"recycle_bytes\":%llu,\"recycle_items\":%ld,\"recycle_sessions\":%ld,",
            total, freeb, ri.bytes, ri.items, ri.sessions);
    sb_addf(out, "\"q_bytes\":%llu,\"q_files\":%d,", qb, qf);
    int days = get_recycle_keep_days();
    sb_addf(out, "\"recycle_days\":%d,\"last\":", days);
    char *last = read_file(LAST_JSON);
    /* last.json contains a JSON object {"ts":..,"text":..}; validate it starts with { */
    if (last[0] == '{') sb_add(out, last);
    else sb_add(out, "null");
    free(last);
    sb_add(out, "}");
    free_sb(&ri.json_list);
}

int main(int argc, char **argv) {
    const char *cmd = (argc > 1) ? argv[1] : "status";
    SB out;
    sb_init(&out);
    ensure_init();

    if (!strcmp(cmd, "status")) {
        do_status(&out);
    } else if (!strcmp(cmd, "scan")) {
        const char *t = (argc > 2) ? argv[2] : "junk";
        if (!strcmp(t, "appcache")) do_app_cache_scan(&out);
        else if (!strcmp(t, "empty")) do_empty_scan(&out);
        else if (!strcmp(t, "corpse")) do_corpse_scan(&out);
        else if (!strcmp(t, "bigfile")) do_big_action(0, argc > 3 ? argv[3] : "20", argc > 4 ? argv[4] : "7", &out);
        else do_cz_scan(t, &out);
    } else if (!strcmp(cmd, "clean")) {
        const char *t = (argc > 2) ? argv[2] : "junk";
        if (!strcmp(t, "appcache")) do_app_cache_clean(argc > 3 ? argv[3] : "all", &out);
        else if (!strcmp(t, "empty")) do_empty_clean(&out);
        else if (!strcmp(t, "corpse")) do_corpse_clean(argc > 3 ? argv[3] : "", &out);
        else if (!strcmp(t, "bigfile")) do_big_action(1, argc > 3 ? argv[3] : "20", argc > 4 ? argv[4] : "7", &out);
        else do_cz_clean(t, &out);
    } else if (!strcmp(cmd, "trash")) {
        const char *act = (argc > 2) ? argv[2] : "list";
        if (!strcmp(act, "list")) do_trash_list(&out);
        else do_trash_action(act, argc > 3 ? argv[3] : "all", &out);
    } else if (!strcmp(cmd, "wl")) {
        const char *op = (argc > 2) ? argv[2] : "list";
        if (!strcmp(op, "list")) do_wl_list(&out);
        else do_wl_edit(op, argc > 3 ? argv[3] : "", &out);
    } else if (!strcmp(cmd, "set")) {
        const char *k = (argc > 2) ? argv[2] : "";
        const char *v = (argc > 3) ? argv[3] : "";
        if (!strcmp(k, "recycle_days")) set_recycle_keep_days(atoi(v));
        do_status(&out);
    } else if (!strcmp(cmd, "trim")) {
        do_system_trim(&out);
    } else if (!strcmp(cmd, "qlist")) {
        do_qlist(&out);
    } else if (!strcmp(cmd, "qrestore")) {
        do_qrestore(argc > 2 ? argv[2] : "all", &out);
    } else if (!strcmp(cmd, "qpurge") || !strcmp(cmd, "qclear")) {
        do_qpurge(argc > 2 && strcmp(cmd, "qpurge") == 0 ? argv[2] : "all", &out);
    } else if (!strcmp(cmd, "history")) {
        do_history(&out);
    } else {
        sb_add(&out, "{\"ok\":false,\"error\":\"unknown_cmd\"}");
    }

    /* strip newlines inside raw outputs so bridge stdout is single-line */
    if (out.p) {
        for (char *p = out.p; *p; p++) {
            if (*p == '\n' || *p == '\r') *p = ' ';
        }
        fwrite(out.p, 1, out.n, stdout);
    }
    putchar('\n');
    free_sb(&out);
    return 0;
}
