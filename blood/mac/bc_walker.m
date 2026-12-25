#import "mac/bc_internal.h"

static int g_walk_use_defaults = 1;
static uint64_t g_walk_sig = 0;
static char g_walk_folders_buf[8192] = "";
static char g_walk_skips_buf[4096] = "";

pthread_mutex_t g_files_mu = PTHREAD_MUTEX_INITIALIZER;
dispatch_group_t g_files_group = nil;
static uint8_t *g_files_blob = NULL;
static size_t g_files_blob_len = 0;
static int g_files_scanning = 0;
static int g_files_rescan_queued = 0;
static char g_files_home[4096];
static uint8_t *g_recent_blob = NULL;
static size_t g_recent_blob_len = 0;
static int g_recent_scanning = 0;
static int g_recent_rescan_queued = 0;
static char g_recent_home[4096];

void bc_ui_set_walk_config(
    uint32_t use_defaults,
    uint64_t walk_sig,
    const uint8_t *folders_ptr,
    size_t folders_len,
    const uint8_t *skips_ptr,
    size_t skips_len
) {
    pthread_mutex_lock(&g_files_mu);
    g_walk_use_defaults = (use_defaults != 0) ? 1 : 0;
    g_walk_sig = walk_sig;
    size_t flen = (folders_ptr != NULL) ? folders_len : 0;
    if (flen >= sizeof(g_walk_folders_buf)) flen = sizeof(g_walk_folders_buf) - 1;
    if (flen > 0) memcpy(g_walk_folders_buf, folders_ptr, flen);
    g_walk_folders_buf[flen] = '\0';

    size_t slen = (skips_ptr != NULL) ? skips_len : 0;
    if (slen >= sizeof(g_walk_skips_buf)) slen = sizeof(g_walk_skips_buf) - 1;
    if (slen > 0) memcpy(g_walk_skips_buf, skips_ptr, slen);
    g_walk_skips_buf[slen] = '\0';
    pthread_mutex_unlock(&g_files_mu);
}

static const char *BC_SKIP_DIRS[] = {
    "Library", "node_modules", "target", "dist", "build", "Pods",
    "DerivedData", "vendor", "venv", "__pycache__", "Applications",
    "Caches", "Cache", NULL
};

static const char *BC_PKG_EXTS[] = {
    ".app", ".framework", ".bundle", ".plugin", ".kext", ".xcodeproj",
    ".xcworkspace", ".xcassets", ".playground", ".photoslibrary",
    ".musiclibrary", ".tvlibrary", ".lproj", ".noindex", ".pkg", ".rtfd",
    ".pages", ".numbers", ".key", ".appex", ".xpc", NULL
};

static int bc_is_skip_dir_ex(const char *name, const char *const *extra_skips, int n_extra_skips) {
    for (int i = 0; BC_SKIP_DIRS[i] != NULL; i++) {
        if (strcmp(name, BC_SKIP_DIRS[i]) == 0) return 1;
    }
    for (int i = 0; i < n_extra_skips; i++) {
        if (strcmp(name, extra_skips[i]) == 0) return 1;
    }
    return 0;
}

static int bc_split_lines_inplace(char *buf, const char **out, int max_out) {
    int n = 0;
    char *p = buf;
    while (*p != '\0' && n < max_out) {
        char *nl = strchr(p, '\n');
        if (nl != NULL) *nl = '\0';
        if (*p != '\0') {
            out[n++] = p;
        }
        if (nl == NULL) break;
        p = nl + 1;
    }
    return n;
}

static int bc_is_media_library(const char *name, size_t len) {
    static const char *LIBS[] = { ".photoslibrary", ".musiclibrary", ".tvlibrary", NULL };
    for (int i = 0; LIBS[i] != NULL; i++) {
        size_t elen = strlen(LIBS[i]);
        if (len > elen && strcasecmp(name + len - elen, LIBS[i]) == 0) return 1;
    }
    return 0;
}

static int bc_is_pkg_dir(const char *name, size_t len) {
    for (int i = 0; BC_PKG_EXTS[i] != NULL; i++) {
        size_t elen = strlen(BC_PKG_EXTS[i]);
        if (len > elen && strcasecmp(name + len - elen, BC_PKG_EXTS[i]) == 0) return 1;
    }
    return 0;
}

int bc_blob_reserve(bc_blob_t *b, size_t extra) {
    if (b->len + extra <= b->cap) return 0;
    size_t ncap = b->cap == 0 ? 65536 : b->cap * 2;
    while (ncap < b->len + extra) ncap *= 2;
    uint8_t *nd = (uint8_t *)realloc(b->data, ncap);
    if (nd == NULL) return -1;
    b->data = nd;
    b->cap = ncap;
    return 0;
}

static int bc_blob_push_rec(bc_blob_t *b, uint32_t parent, uint8_t depth, uint8_t is_dir, uint64_t mtime, const char *name, uint16_t nlen) {
    if (bc_blob_reserve(b, 16 + (size_t)nlen) != 0) return -1;
    uint8_t *p = b->data + b->len;
    memcpy(p, &parent, 4);
    p[4] = depth;
    p[5] = is_dir;
    memcpy(p + 6, &nlen, 2);
    memcpy(p + 8, &mtime, 8);
    if (nlen > 0) memcpy(p + 16, name, nlen);
    b->len += 16 + (size_t)nlen;
    return 0;
}

typedef struct {
    uint32_t idx;
    int root_fd;
    char *rel;
    uint8_t depth;
    uint8_t max_depth;
    uint8_t stat_depth;
} bc_bfs_item_t;

static void bc_write_files_cache_bg(const char *home, size_t hlen, uint64_t walk_sig, const uint8_t *blob, size_t blob_len) {
    if (home == NULL || hlen == 0 || blob == NULL || blob_len < 4) return;
    char d1[4096], d2[4096], d3[4096], final_p[4096], tmp_p[4096];
    if (snprintf(d1, sizeof(d1), "%.*s/.local", (int)hlen, home) >= (int)sizeof(d1)) return;
    if (snprintf(d2, sizeof(d2), "%.*s/.local/state", (int)hlen, home) >= (int)sizeof(d2)) return;
    if (snprintf(d3, sizeof(d3), "%.*s/.local/state/bloodcast", (int)hlen, home) >= (int)sizeof(d3)) return;
    if (snprintf(final_p, sizeof(final_p), "%s/files.bin", d3) >= (int)sizeof(final_p)) return;
    mkdir(d1, 0700);
    mkdir(d2, 0700);
    mkdir(d3, 0700);
    chmod(d3, 0700);

    int fd = -1;
    pid_t pid = getpid();
    for (int attempt = 0; attempt < 16; attempt++) {
        if (snprintf(tmp_p, sizeof(tmp_p), "%s/files.bin.tmp.%d.%d", d3, (int)pid, attempt) >= (int)sizeof(tmp_p)) return;
        fd = open(tmp_p, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
        if (fd >= 0) break;
    }
    if (fd < 0) return;

    uint8_t hdr[16] = { 'B', 'C', 'F', 'I', 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    memcpy(hdr + 8, &walk_sig, 8);
    int ok = 1;
    ssize_t w0 = write(fd, hdr, 16);
    if (w0 != 16) ok = 0;
    size_t off = 0;
    while (ok && off < blob_len) {
        ssize_t w = write(fd, blob + off, blob_len - off);
        if (w <= 0) { ok = 0; break; }
        off += (size_t)w;
    }
    if (ok && fsync(fd) != 0) ok = 0;
    if (close(fd) != 0) ok = 0;
    if (!ok || rename(tmp_p, final_p) != 0) {
        unlink(tmp_p);
    }
}

static void bc_run_file_walk(const char *home) {
    if (home == NULL || home[0] == '\0') return;

    int use_defaults = 1;
    uint64_t walk_sig = 0;
    char folders_copy[8192];
    char skips_copy[4096];
    pthread_mutex_lock(&g_files_mu);
    use_defaults = g_walk_use_defaults;
    walk_sig = g_walk_sig;
    memcpy(folders_copy, g_walk_folders_buf, sizeof(folders_copy));
    memcpy(skips_copy, g_walk_skips_buf, sizeof(skips_copy));
    pthread_mutex_unlock(&g_files_mu);

    const char *extra_folders[32];
    const char *extra_skips[64];
    int n_extra_folders = bc_split_lines_inplace(folders_copy, extra_folders, 32);
    int n_extra_skips = bc_split_lines_inplace(skips_copy, extra_skips, 64);

    bc_blob_t blob = { NULL, 0, 0 };
    if (bc_blob_reserve(&blob, 262144) != 0) return;
    uint32_t count = 0;
    blob.len = 4;

    size_t q_cap = 4096, q_head = 0, q_tail = 0;
    bc_bfs_item_t *q = (bc_bfs_item_t *)malloc(q_cap * sizeof(bc_bfs_item_t));
    if (q == NULL) {
        free(blob.data);
        return;
    }

    struct { const char *sub; uint8_t max_d; uint8_t stat_d; } roots[] = {
        { "Desktop", 6, 3 },
        { "Downloads", 6, 3 },
        { "Documents", 6, 2 },
        { "Pictures", 5, 2 },
        { "Movies", 5, 2 },
        { "Music", 5, 2 },
        { "Projects", 5, 2 },
        { "Developer", 5, 2 },
        { "code", 4, 0 },
        { "Library/Mobile Documents/com~apple~CloudDocs", 5, 1 },
        { NULL, 0, 0 }
    };

    int root_fds[64];
    int n_root_fds = 0;
    struct { dev_t dev; ino_t ino; } root_ids[64];
    int n_root_ids = 0;
    const uint32_t MAX_ENTRIES = 100000;

    size_t home_len_s = strlen(home);
    while (home_len_s > 1 && home[home_len_s - 1] == '/') {
        home_len_s--;
    }

    int home_fd = -1;
    if (use_defaults) {
        home_fd = open(home, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        if (home_fd < 0) {
            free(q);
            free(blob.data);
            return;
        }
        root_fds[n_root_fds++] = home_fd;
        struct stat hst;
        if (fstat(home_fd, &hst) == 0 && n_root_ids < 64) {
            root_ids[n_root_ids].dev = hst.st_dev;
            root_ids[n_root_ids].ino = hst.st_ino;
            n_root_ids++;
        }
        if (bc_blob_push_rec(&blob, 0xFFFFFFFFu, 0, 1, 0, home, (uint16_t)home_len_s) != 0) {
            close(home_fd);
            free(q);
            free(blob.data);
            return;
        }
        count = 1;
        char *home_rel = strdup("");
        if (home_rel != NULL) {
            q[q_tail++] = (bc_bfs_item_t){ 0u, home_fd, home_rel, 0, 1, 0 };
        }

        for (int r = 0; roots[r].sub != NULL && count < MAX_ENTRIES && n_root_fds < 64; r++) {
            int is_direct_child = (strchr(roots[r].sub, '/') == NULL);
            if (is_direct_child && bc_is_skip_dir_ex(roots[r].sub, extra_skips, n_extra_skips)) continue;
            char full[4096];
            int n = snprintf(full, sizeof(full), "%.*s/%s", (int)home_len_s, home, roots[r].sub);
            if (n <= 0 || (size_t)n >= sizeof(full)) continue;
            int rfd = openat(home_fd, roots[r].sub, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC);
            if (rfd < 0) continue;
            struct stat rst;
            if (fstat(rfd, &rst) == 0) {
                int dup_id = 0;
                for (int ri = 0; ri < n_root_ids; ri++) {
                    if (root_ids[ri].dev == rst.st_dev && root_ids[ri].ino == rst.st_ino) { dup_id = 1; break; }
                }
                if (dup_id) { close(rfd); continue; }
                if (n_root_ids < 64) {
                    root_ids[n_root_ids].dev = rst.st_dev;
                    root_ids[n_root_ids].ino = rst.st_ino;
                    n_root_ids++;
                }
            }
            root_fds[n_root_fds++] = rfd;

            uint32_t root_idx = count;
            if (is_direct_child) {
                if (bc_blob_push_rec(&blob, 0u, 1, 1, 0, roots[r].sub, (uint16_t)strlen(roots[r].sub)) != 0) break;
            } else {
                if (bc_blob_push_rec(&blob, 0xFFFFFFFFu, 0, 1, 0, full, (uint16_t)n) != 0) break;
            }
            count++;
            if (q_tail == q_cap) {
                size_t ncap = q_cap * 2;
                bc_bfs_item_t *nq = (bc_bfs_item_t *)realloc(q, ncap * sizeof(bc_bfs_item_t));
                if (nq == NULL) break;
                q = nq;
                q_cap = ncap;
            }
            char *rrel = strdup("");
            if (rrel == NULL) break;
            q[q_tail++] = (bc_bfs_item_t){ root_idx, rfd, rrel, is_direct_child ? 1 : 0, roots[r].max_d, roots[r].stat_d };
        }
    }

    int extra_roots_added = 0;
    for (int ef = 0; ef < n_extra_folders && count < MAX_ENTRIES && n_root_fds < 64; ef++) {
        const char *spec = extra_folders[ef];
        char full[4096];
        int n = 0;
        if (spec[0] == '~' && spec[1] == '\0') {
            n = snprintf(full, sizeof(full), "%.*s", (int)home_len_s, home);
        } else if (spec[0] == '~' && spec[1] == '/') {
            n = snprintf(full, sizeof(full), "%.*s/%s", (int)home_len_s, home, spec + 2);
        } else if (spec[0] == '/') {
            n = snprintf(full, sizeof(full), "%s", spec);
        } else {
            continue;
        }
        if (n <= 0 || (size_t)n >= sizeof(full)) continue;
        while (n > 1 && full[n - 1] == '/') full[--n] = '\0';

        int direct_under_home = 0;
        const char *sub_name = NULL;
        if (use_defaults && home_fd >= 0 && (size_t)n > home_len_s + 1 &&
            strncmp(full, home, home_len_s) == 0 && full[home_len_s] == '/' &&
            strchr(full + home_len_s + 1, '/') == NULL) {
            direct_under_home = 1;
            sub_name = full + home_len_s + 1;
        }

        int rfd = direct_under_home
            ? openat(home_fd, sub_name, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            : open(full, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        if (rfd < 0) continue;
        struct stat rst;
        if (fstat(rfd, &rst) == 0) {
            int dup_id = 0;
            for (int ri = 0; ri < n_root_ids; ri++) {
                if (root_ids[ri].dev == rst.st_dev && root_ids[ri].ino == rst.st_ino) { dup_id = 1; break; }
            }
            if (dup_id) { close(rfd); continue; }
            if (n_root_ids < 64) {
                root_ids[n_root_ids].dev = rst.st_dev;
                root_ids[n_root_ids].ino = rst.st_ino;
                n_root_ids++;
            }
        }
        root_fds[n_root_fds++] = rfd;
        extra_roots_added = 1;

        uint32_t root_idx = count;
        if (direct_under_home) {
            if (bc_blob_push_rec(&blob, 0u, 1, 1, 0, sub_name, (uint16_t)strlen(sub_name)) != 0) break;
        } else {
            if (bc_blob_push_rec(&blob, 0xFFFFFFFFu, 0, 1, 0, full, (uint16_t)n) != 0) break;
        }
        count++;
        if (q_tail == q_cap) {
            size_t ncap = q_cap * 2;
            bc_bfs_item_t *nq = (bc_bfs_item_t *)realloc(q, ncap * sizeof(bc_bfs_item_t));
            if (nq == NULL) break;
            q = nq;
            q_cap = ncap;
        }
        char *rrel = strdup("");
        if (rrel == NULL) break;
        q[q_tail++] = (bc_bfs_item_t){ root_idx, rfd, rrel, direct_under_home ? 1 : 0, 5, 2 };
    }

    while (q_head < q_tail && count < MAX_ENTRIES && !atomic_load(&g_should_stop)) {
        bc_bfs_item_t cur = q[q_head++];
        int dfd = cur.rel[0] == '\0'
            ? fcntl(cur.root_fd, F_DUPFD_CLOEXEC, 0)
            : openat(cur.root_fd, cur.rel, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC);
        if (dfd < 0) {
            free(cur.rel);
            continue;
        }
        DIR *dir = fdopendir(dfd);
        if (dir == NULL) {
            close(dfd);
            free(cur.rel);
            continue;
        }
        struct dirent *de;
        while ((de = readdir(dir)) != NULL && count < MAX_ENTRIES && !atomic_load(&g_should_stop)) {
            const char *nm = de->d_name;
            size_t nlen = de->d_namlen;
            if (nlen == 0 || nm[0] == '.' || nlen > 1024) continue;
            if (cur.depth == 0 && cur.max_depth == 1) {
                if (strcmp(nm, "Desktop") == 0 || strcmp(nm, "Downloads") == 0 ||
                    strcmp(nm, "Documents") == 0 || strcmp(nm, "Pictures") == 0 ||
                    strcmp(nm, "Movies") == 0 || strcmp(nm, "Music") == 0 ||
                    strcmp(nm, "Projects") == 0 || strcmp(nm, "Developer") == 0 ||
                    strcmp(nm, "code") == 0 || strcmp(nm, "Library") == 0 ||
                    strcmp(nm, "Applications") == 0) {
                    continue;
                }
            }
            int has_ctrl = 0;
            for (size_t ci = 0; ci < nlen; ci++) {
                uint8_t c = (uint8_t)nm[ci];
                if (c < 32 || c == 127) { has_ctrl = 1; break; }
            }
            if (has_ctrl) continue;

            uint8_t is_dir = 0;
            uint64_t mtime = 0;
            int have_st = 0;
            struct stat st;
            if (de->d_type == DT_DIR) {
                is_dir = 1;
            } else if (de->d_type == DT_UNKNOWN) {
                if (fstatat(dirfd(dir), nm, &st, AT_SYMLINK_NOFOLLOW) == 0) {
                    have_st = 1;
                    is_dir = S_ISDIR(st.st_mode) ? 1 : 0;
                    if (st.st_mtime > 0) mtime = (uint64_t)st.st_mtime;
                }
            }
            if (is_dir && bc_is_skip_dir_ex(nm, extra_skips, n_extra_skips)) continue;
            if (is_dir && extra_roots_added) {
                if (!have_st && fstatat(dirfd(dir), nm, &st, AT_SYMLINK_NOFOLLOW) == 0) {
                    have_st = 1;
                    if (st.st_mtime > 0) mtime = (uint64_t)st.st_mtime;
                }
                if (have_st) {
                    int is_other_root = 0;
                    for (int ri = 0; ri < n_root_ids; ri++) {
                        if (root_ids[ri].dev == st.st_dev && root_ids[ri].ino == st.st_ino) {
                            is_other_root = 1;
                            break;
                        }
                    }
                    if (is_other_root) continue;
                }
            }

            int is_pkg = (is_dir && bc_is_pkg_dir(nm, nlen));
            if (mtime == 0 && cur.depth < cur.stat_depth && !bc_is_media_library(nm, nlen)) {
                struct stat st;
                if (fstatat(dirfd(dir), nm, &st, AT_SYMLINK_NOFOLLOW) == 0 && st.st_mtime > 0) {
                    mtime = (uint64_t)st.st_mtime;
                }
            }
            if (bc_is_media_library(nm, nlen)) {
                mtime = 0;
            }

            uint8_t stored_dir = (is_dir && !is_pkg) ? 1 : 0;
            uint32_t entry_idx = count;
            if (bc_blob_push_rec(&blob, cur.idx, (uint8_t)(cur.depth + 1), stored_dir, mtime, nm, (uint16_t)nlen) != 0) {
                break;
            }
            count++;

            if (stored_dir && (uint8_t)(cur.depth + 1) < cur.max_depth) {
                size_t rlen = strlen(cur.rel);
                size_t next_len = rlen == 0 ? nlen : rlen + 1 + nlen;
                if (next_len < 3800) {
                    char *nrel = (char *)malloc(next_len + 1);
                    if (nrel != NULL) {
                        if (rlen == 0) {
                            memcpy(nrel, nm, nlen + 1);
                        } else {
                            memcpy(nrel, cur.rel, rlen);
                            nrel[rlen] = '/';
                            memcpy(nrel + rlen + 1, nm, nlen + 1);
                        }
                        if (q_tail == q_cap) {
                            size_t ncap = q_cap * 2;
                            bc_bfs_item_t *nq = (bc_bfs_item_t *)realloc(q, ncap * sizeof(bc_bfs_item_t));
                            if (nq == NULL) {
                                free(nrel);
                                break;
                            }
                            q = nq;
                            q_cap = ncap;
                        }
                        q[q_tail++] = (bc_bfs_item_t){ entry_idx, cur.root_fd, nrel, (uint8_t)(cur.depth + 1), cur.max_depth, cur.stat_depth };
                    }
                }
            }
        }
        closedir(dir);
        free(cur.rel);
    }

    while (q_head < q_tail) {
        free(q[q_head++].rel);
    }
    free(q);
    for (int i = 0; i < n_root_fds; i++) {
        close(root_fds[i]);
    }

    if (atomic_load(&g_should_stop)) {
        free(blob.data);
        return;
    }
    memcpy(blob.data, &count, 4);
    bc_write_files_cache_bg(home, home_len_s, walk_sig, blob.data, blob.len);

    int published = 0;
    pthread_mutex_lock(&g_files_mu);
    if (!atomic_load(&g_should_stop)) {
        free(g_files_blob);
        g_files_blob = blob.data;
        g_files_blob_len = blob.len;
        published = 1;
    }
    pthread_mutex_unlock(&g_files_mu);

    if (!published) {
        free(blob.data);
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!atomic_load(&g_should_stop)) {
            g_files_ready_flag = 1;
            bc_wake_if_deferred_ready();
        }
    });
}

void bc_ui_files_start(const uint8_t *home_ptr, size_t home_len) {
    if (home_ptr == NULL || home_len == 0 || home_len >= sizeof(g_files_home) || atomic_load(&g_should_stop)) {
        return;
    }
    pthread_mutex_lock(&g_files_mu);
    if (g_files_group == nil) {
        g_files_group = dispatch_group_create();
    }
    memcpy(g_files_home, home_ptr, home_len);
    g_files_home[home_len] = '\0';
    if (g_files_scanning) {
        g_files_rescan_queued = 1;
        pthread_mutex_unlock(&g_files_mu);
        return;
    }
    g_files_scanning = 1;
    g_files_rescan_queued = 0;
    dispatch_group_t grp = g_files_group;
    pthread_mutex_unlock(&g_files_mu);

    dispatch_group_async(grp, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        for (;;) {
            if (atomic_load(&g_should_stop)) {
                pthread_mutex_lock(&g_files_mu);
                g_files_scanning = 0;
                pthread_mutex_unlock(&g_files_mu);
                break;
            }
            char local_home[4096];
            pthread_mutex_lock(&g_files_mu);
            memcpy(local_home, g_files_home, sizeof(local_home));
            g_files_rescan_queued = 0;
            pthread_mutex_unlock(&g_files_mu);

            bc_run_file_walk(local_home);

            pthread_mutex_lock(&g_files_mu);
            if (!g_files_rescan_queued || atomic_load(&g_should_stop)) {
                g_files_scanning = 0;
                pthread_mutex_unlock(&g_files_mu);
                break;
            }
            pthread_mutex_unlock(&g_files_mu);
        }
    });
}

uint64_t bc_ui_files_len(void) {
    pthread_mutex_lock(&g_files_mu);
    uint64_t len = (uint64_t)g_files_blob_len;
    pthread_mutex_unlock(&g_files_mu);
    return len;
}

uint64_t bc_ui_files_copy(uint8_t *buf_ptr, size_t buf_cap) {
    if (buf_ptr == NULL || buf_cap == 0) {
        return 0;
    }
    pthread_mutex_lock(&g_files_mu);
    uint64_t copied = 0;
    if (g_files_blob != NULL && g_files_blob_len > 0 && buf_cap >= g_files_blob_len) {
        memcpy(buf_ptr, g_files_blob, g_files_blob_len);
        copied = (uint64_t)g_files_blob_len;
        free(g_files_blob);
        g_files_blob = NULL;
        g_files_blob_len = 0;
    }
    pthread_mutex_unlock(&g_files_mu);
    return copied;
}

static int bc_buf_push_rec(uint8_t *buf, size_t *pos, size_t cap, uint32_t parent, uint8_t depth, uint8_t is_dir, uint64_t mtime, const char *name, uint16_t nlen) {
    if (*pos + 16 + (size_t)nlen > cap) return -1;
    uint8_t *p = buf + *pos;
    memcpy(p, &parent, 4);
    p[4] = depth;
    p[5] = is_dir;
    memcpy(p + 6, &nlen, 2);
    memcpy(p + 8, &mtime, 8);
    if (nlen > 0) memcpy(p + 16, name, nlen);
    *pos += 16 + (size_t)nlen;
    return 0;
}

static uint64_t bc_scan_recent_dirs(const char *home_ptr, size_t home_len, uint8_t *buf_ptr, size_t buf_cap) {
    if (home_ptr == NULL || home_len == 0 || home_len >= 4000 || buf_ptr == NULL || buf_cap < 128) {
        return 0;
    }
    char home[4096];
    memcpy(home, home_ptr, home_len);
    home[home_len] = '\0';
    size_t hlen = home_len;
    while (hlen > 1 && home[hlen - 1] == '/') {
        hlen--;
    }
    home[hlen] = '\0';

    int home_fd = open(home, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (home_fd < 0) {
        return 0;
    }

    size_t pos = 4;
    uint32_t count = 0;
    if (bc_buf_push_rec(buf_ptr, &pos, buf_cap, 0xFFFFFFFFu, 0, 1, 0, home, (uint16_t)hlen) != 0) {
        close(home_fd);
        return 0;
    }
    count = 1;

    char skips_copy[4096];
    pthread_mutex_lock(&g_files_mu);
    memcpy(skips_copy, g_walk_skips_buf, sizeof(skips_copy));
    pthread_mutex_unlock(&g_files_mu);
    const char *extra_skips[64];
    int n_extra_skips = bc_split_lines_inplace(skips_copy, extra_skips, 64);

    static const char *SUBS[] = { "Downloads", "Desktop", NULL };
    const uint32_t MAX_PER_DIR = 900;
    for (int s = 0; SUBS[s] != NULL && !atomic_load(&g_should_stop); s++) {
        if (bc_is_skip_dir_ex(SUBS[s], extra_skips, n_extra_skips)) continue;
        size_t dir_cap = (s == 0) ? (buf_cap / 2) : buf_cap;
        int dfd = openat(home_fd, SUBS[s], O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC);
        if (dfd < 0) continue;
        DIR *dir = fdopendir(dfd);
        if (dir == NULL) {
            close(dfd);
            continue;
        }
        uint32_t sub_idx = count;
        if (bc_buf_push_rec(buf_ptr, &pos, dir_cap, 0u, 1, 1, 0, SUBS[s], (uint16_t)strlen(SUBS[s])) != 0) {
            closedir(dir);
            continue;
        }
        count++;
        uint32_t dir_added = 0;
        struct dirent *de;
        while ((de = readdir(dir)) != NULL && dir_added < MAX_PER_DIR && !atomic_load(&g_should_stop)) {
            const char *nm = de->d_name;
            size_t nlen = de->d_namlen;
            if (nlen == 0 || nm[0] == '.' || nlen > 1024) continue;
            int has_ctrl = 0;
            for (size_t ci = 0; ci < nlen; ci++) {
                uint8_t c = (uint8_t)nm[ci];
                if (c < 32 || c == 127) { has_ctrl = 1; break; }
            }
            if (has_ctrl) continue;
            uint8_t is_dir = 0;
            uint64_t mtime = 0;
            struct stat st;
            if (fstatat(dirfd(dir), nm, &st, AT_SYMLINK_NOFOLLOW) == 0) {
                is_dir = S_ISDIR(st.st_mode) ? 1 : 0;
                if (st.st_mtime > 0) mtime = (uint64_t)st.st_mtime;
            } else if (de->d_type == DT_DIR) {
                is_dir = 1;
            }
            if (is_dir && bc_is_skip_dir_ex(nm, extra_skips, n_extra_skips)) continue;
            int is_pkg = (is_dir && bc_is_pkg_dir(nm, nlen));
            if (bc_is_media_library(nm, nlen)) mtime = 0;
            uint8_t stored_dir = (is_dir && !is_pkg) ? 1 : 0;
            if (bc_buf_push_rec(buf_ptr, &pos, dir_cap, sub_idx, 2, stored_dir, mtime, nm, (uint16_t)nlen) != 0) {
                break;
            }
            count++;
            dir_added++;
        }
        closedir(dir);
    }
    close(home_fd);
    if (atomic_load(&g_should_stop)) {
        return 0;
    }
    memcpy(buf_ptr, &count, 4);
    return (uint64_t)pos;
}

static void bc_run_recent_snap(const char *home) {
    const size_t CAP = 262144;
    uint8_t *buf = (uint8_t *)malloc(CAP);
    if (buf == NULL) {
        return;
    }
    uint64_t got = bc_scan_recent_dirs(home, strlen(home), buf, CAP);
    if (got < 4 || atomic_load(&g_should_stop)) {
        free(buf);
        return;
    }
    int published = 0;
    pthread_mutex_lock(&g_files_mu);
    if (!atomic_load(&g_should_stop)) {
        free(g_recent_blob);
        g_recent_blob = buf;
        g_recent_blob_len = (size_t)got;
        published = 1;
    }
    pthread_mutex_unlock(&g_files_mu);
    if (!published) {
        free(buf);
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!atomic_load(&g_should_stop)) {
            g_recent_ready_flag = 1;
            bc_wake_if_deferred_ready();
        }
    });
}

void bc_ui_recent_start(const uint8_t *home_ptr, size_t home_len) {
    if (home_ptr == NULL || home_len == 0 || home_len >= sizeof(g_recent_home) || atomic_load(&g_should_stop)) {
        return;
    }
    pthread_mutex_lock(&g_files_mu);
    if (g_files_group == nil) {
        g_files_group = dispatch_group_create();
    }
    memcpy(g_recent_home, home_ptr, home_len);
    g_recent_home[home_len] = '\0';
    if (g_recent_scanning) {
        g_recent_rescan_queued = 1;
        pthread_mutex_unlock(&g_files_mu);
        return;
    }
    g_recent_scanning = 1;
    g_recent_rescan_queued = 0;
    dispatch_group_t grp = g_files_group;
    pthread_mutex_unlock(&g_files_mu);

    dispatch_group_async(grp, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (;;) {
            if (atomic_load(&g_should_stop)) {
                pthread_mutex_lock(&g_files_mu);
                g_recent_scanning = 0;
                pthread_mutex_unlock(&g_files_mu);
                break;
            }
            char local_home[4096];
            pthread_mutex_lock(&g_files_mu);
            memcpy(local_home, g_recent_home, sizeof(local_home));
            g_recent_rescan_queued = 0;
            pthread_mutex_unlock(&g_files_mu);

            bc_run_recent_snap(local_home);

            pthread_mutex_lock(&g_files_mu);
            if (!g_recent_rescan_queued || atomic_load(&g_should_stop)) {
                g_recent_scanning = 0;
                pthread_mutex_unlock(&g_files_mu);
                break;
            }
            pthread_mutex_unlock(&g_files_mu);
        }
    });
}

uint64_t bc_ui_recent_copy(uint8_t *buf_ptr, size_t buf_cap) {
    if (buf_ptr == NULL || buf_cap == 0) {
        return 0;
    }
    pthread_mutex_lock(&g_files_mu);
    uint64_t copied = 0;
    if (g_recent_blob != NULL && g_recent_blob_len > 0 && buf_cap >= g_recent_blob_len) {
        memcpy(buf_ptr, g_recent_blob, g_recent_blob_len);
        copied = (uint64_t)g_recent_blob_len;
        free(g_recent_blob);
        g_recent_blob = NULL;
        g_recent_blob_len = 0;
    }
    pthread_mutex_unlock(&g_files_mu);
    return copied;
}

void bc_walker_shutdown(void) {
    pthread_mutex_lock(&g_files_mu);
    dispatch_group_t grp = g_files_group;
    pthread_mutex_unlock(&g_files_mu);
    if (grp != nil) {
        dispatch_group_wait(grp, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
    }
    pthread_mutex_lock(&g_files_mu);
    free(g_files_blob);
    g_files_blob = NULL;
    g_files_blob_len = 0;
    free(g_recent_blob);
    g_recent_blob = NULL;
    g_recent_blob_len = 0;
    pthread_mutex_unlock(&g_files_mu);
}
