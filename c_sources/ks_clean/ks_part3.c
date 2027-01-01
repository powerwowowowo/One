/* ---------------- CZero clean & recycle management ---------------- */

static void do_cz_clean(const char *t, SB *out) {
    ensure_init();
    RecInfo before, after;
    get_recycle(&before);
    long long t0 = now_ms();

    char *bin = target_bin(t);
    char *argv[] = {bin, NULL};
    int rc = 0;
    char *txt = run_argv(argv, CZ_ROOT, 180, NULL, 0, &rc);
    free(txt);
    free(bin);

    get_recycle(&after);
    long long moved_b = (long long)after.bytes - (long long)before.bytes;
    long moved_n = after.items - before.items;
    long long ms = now_ms() - t0;
    if (moved_b < 0) moved_b = 0;
    if (moved_n < 0) moved_n = 0;

    char hbuf[512];
    snprintf(hbuf, sizeof(hbuf), "%s: moved %ld items / %.1f MB into recycle bin",
             t, moved_n, moved_b / 1048576.0);
    append_history(hbuf);

    sb_add(out, "{\"ok\":");
    sb_add(out, (rc == 0 || moved_n > 0) ? "true" : "false");
    sb_addf(out, ",\"rc\":%d,\"moved_bytes\":%lld,\"moved_count\":%ld,\"recycle_bytes\":%llu,\"ms\":%lld,\"target\":",
            rc, moved_b, moved_n, after.bytes, ms);
    sb_json(out, t);
    sb_add(out, "}");
}

static void do_trash_list(SB *out) {
    RecInfo ri;
    get_recycle(&ri);
    sb_add(out, "{\"ok\":true,\"bytes\":");
    sb_addf(out, "%llu,\"sessions\":%ld,\"items\":%ld,\"list\":", ri.bytes, ri.sessions, ri.items);
    sb_add(out, ri.json_list.p ? ri.json_list.p : "[]");
    sb_add(out, "}");
    free_sb(&ri.json_list);
}

static unsigned long long rm_tree_bytes(const char *path, long *out_files) {
    DIR *d = opendir(path);
    if (!d) {
        struct stat st;
        if (lstat(path, &st) == 0 && S_ISREG(st.st_mode)) {
            unsigned long long sz = (unsigned long long)st.st_size;
            if (unlink(path) == 0) { if (out_files) (*out_files)++; return sz; }
        }
        return 0;
    }
    unsigned long long total = 0;
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..")) continue;
        char sub[1200];
        snprintf(sub, sizeof(sub), "%s/%s", path, de->d_name);
        struct stat st;
        if (lstat(sub, &st) != 0) continue;
        if (S_ISDIR(st.st_mode) && !S_ISLNK(st.st_mode)) {
            total += rm_tree_bytes(sub, out_files);
            rmdir(sub);
        } else {
            if (S_ISREG(st.st_mode)) {
                if (unlink(sub) == 0) {
                    total += (unsigned long long)st.st_size;
                    if (out_files) (*out_files)++;
                }
            } else {
                unlink(sub);
            }
        }
    }
    closedir(d);
    return total;
}

static int path_is_under_recycle(const char *p) {
    size_t l = strlen(RECYCLE_DIR);
    return strncmp(p, RECYCLE_DIR, l) == 0 && (p[l] == '/' || p[l] == 0);
}

static void do_trash_action(const char *act, const char *id, SB *out) {
    if (!strcmp(act, "restore")) {
        char *args[5];
        char bin[512];
        snprintf(bin, sizeof(bin), CZ_ROOT "/list/customize");
        args[0] = bin;
        args[1] = "restore";
        args[2] = (char *)((id && id[0]) ? id : "all");
        args[3] = NULL;
        if (strcmp(args[2], "all") != 0) {
            /* id must be alphanumeric only for safety */
            for (const char *c = args[2]; *c; c++) {
                if (!isalnum((unsigned char)*c)) {
                    sb_add(out, "{\"ok\":false,\"error\":\"bad_id\"}");
                    return;
                }
            }
        }
        int rc = 0;
        char *txt = run_argv(args, CZ_ROOT, 180, NULL, 0, &rc);
        int okflag = strstr(txt, "\"ok\":true") != NULL;
        unsigned long long restored = 0;
        char *rp = strstr(txt, "\"restored\"");
        if (rp) {
            char *col = strchr(rp, ':');
            if (col) restored = strtoull(col + 1, NULL, 10);
        }
        char hbuf[128];
        snprintf(hbuf, sizeof(hbuf), "Restored %llu items from recycle bin", restored);
        append_history(hbuf);
        free(txt);
        sb_add(out, "{\"ok\":");
        sb_add(out, okflag ? "true" : "false");
        sb_addf(out, ",\"restored\":%llu}", restored);
        return;
    }
    if (!strcmp(act, "purge")) {
        if (id && strcmp(id, "all") == 0) {
            /* Delete every session subdir directly from disk, then verify list */
            DIR *d = opendir(RECYCLE_DIR);
            if (!d) { sb_add(out, "{\"ok\":true,\"freed_bytes\":0}"); return; }
            unsigned long long freed = 0;
            struct dirent *de;
            while ((de = readdir(d)) != NULL) {
                if (de->d_name[0] == '.') continue;
                char sub[1200];
                snprintf(sub, sizeof(sub), RECYCLE_DIR "/%s", de->d_name);
                struct stat st;
                if (stat(sub, &st) == 0 && S_ISDIR(st.st_mode)) {
                    freed += rm_tree_bytes(sub, NULL);
                    rmdir(sub);
                }
            }
            closedir(d);
            /* Also drop any leftover manifest/lock files */
            char cmd[256];
            char *argv_rm[3];
            /* clean manifest json if present via direct unlink */
            snprintf(cmd, sizeof(cmd), RECYCLE_DIR "/manifest.json");
            unlink(cmd);
            char hbuf[160];
            snprintf(hbuf, sizeof(hbuf), "Cleared recycle bin, freed %.1f MB", freed / 1048576.0);
            append_history(hbuf);
            sb_addf(out, "{\"ok\":true,\"freed_bytes\":%llu,\"mode\":\"purged\"}", freed);
            return;
        }
        /* single session */
        if (!id || !*id) { sb_add(out, "{\"ok\":false,\"error\":\"no_id\"}"); return; }
        for (const char *c = id; *c; c++) {
            if (!isalnum((unsigned char)*c)) { sb_add(out, "{\"ok\":false,\"error\":\"bad_id\"}"); return; }
        }
        char sub[1200];
        snprintf(sub, sizeof(sub), RECYCLE_DIR "/%s", id);
        if (!path_is_under_recycle(sub)) { sb_add(out, "{\"ok\":false,\"error\":\"bad_path\"}"); return; }
        unsigned long long freed = rm_tree_bytes(sub, NULL);
        rmdir(sub);
        sb_addf(out, "{\"ok\":true,\"freed_bytes\":%llu,\"mode\":\"purged\"}", freed);
        return;
    }
    sb_add(out, "{\"ok\":false,\"error\":\"unknown_action\"}");
}
