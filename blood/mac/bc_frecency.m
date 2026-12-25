#import "mac/bc_internal.h"

static pthread_mutex_t g_frec_mu = PTHREAD_MUTEX_INITIALIZER;
static dispatch_queue_t g_frec_queue = nil;
static dispatch_group_t g_frec_group = nil;
static atomic_int g_frec_pending = 0;
static atomic_uint_fast64_t g_frec_seq = 0;
static atomic_uint g_persist_errors = 0;

static pthread_mutex_t g_apps_mu = PTHREAD_MUTEX_INITIALIZER;
static int g_apps_checking = 0;
static int g_apps_stamp_init = 0;
static uint64_t g_last_apps_stamp = 0;
static uint64_t g_last_frec_stamp = 0;
static uint64_t g_own_frec_stamp = 0;

static uint64_t bc_fnv1a_mix(uint64_t h, const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    for (size_t i = 0; i < len; i++) {
        h = (h ^ (uint64_t)p[i]) * 1099511628211ULL;
    }
    return h;
}

static uint64_t bc_stat_stamp(const char *path) {
    if (path == NULL || path[0] == '\0') {
        return 0;
    }
    struct stat st;
    if (stat(path, &st) != 0) {
        return 0;
    }
    uint64_t vals[4] = {
        (uint64_t)st.st_mtimespec.tv_sec,
        (uint64_t)st.st_mtimespec.tv_nsec,
        (uint64_t)st.st_size,
        (uint64_t)st.st_ino,
    };
    uint64_t h = bc_fnv1a_mix(14695981039346656037ULL, vals, sizeof(vals));
    return h == 0 ? 1ULL : h;
}

static void bc_mkdir_p_parent(const char *path) {
    char dir[4096];
    size_t len = strlen(path);
    if (len == 0 || len >= sizeof(dir)) return;
    memcpy(dir, path, len + 1);
    char *slash = strrchr(dir, '/');
    if (slash == NULL || slash == dir) return;
    *slash = '\0';
    for (char *p = dir + 1; *p != '\0'; p++) {
        if (*p == '/') {
            *p = '\0';
            mkdir(dir, 0755);
            *p = '/';
        }
    }
    mkdir(dir, 0700);
    chmod(dir, 0700);
}

static int bc_valid_tsv_field(const uint8_t *p, size_t len, size_t max_len) {
    if (p == NULL || len == 0 || len >= max_len) return 0;
    for (size_t i = 0; i < len; i++) {
        uint8_t c = p[i];
        if (c < 32 || c == 127) return 0;
    }
    return 1;
}

static int bc_valid_path_arg(const uint8_t *p, size_t len) {
    if (p == NULL || len == 0 || len >= 3900) return 0;
    for (size_t i = 0; i < len; i++) {
        if (p[i] == 0) return 0;
    }
    return 1;
}

static int bc_parse_u64_strict(const char *s, size_t len, uint64_t *out) {
    if (len == 0 || len > 20) return -1;
    uint64_t v = 0;
    for (size_t i = 0; i < len; i++) {
        unsigned char c = (unsigned char)s[i];
        if (c < '0' || c > '9') return -1;
        uint64_t d = (uint64_t)(c - '0');
        if (v > (UINT64_MAX - d) / 10ULL) return -1;
        v = v * 10ULL + d;
    }
    *out = v;
    return 0;
}

static int bc_write_all_fd(int fd, const uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t w = write(fd, buf + off, len - off);
        if (w < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (w == 0) return -1;
        off += (size_t)w;
    }
    return 0;
}

int bc_write_file_atomic(
    const char *path,
    const uint8_t *hdr,
    size_t hdr_len,
    const uint8_t *body,
    size_t body_len
) {
    if (path == NULL || path[0] == '\0') return -1;
    bc_mkdir_p_parent(path);
    char tmp_p[4096];
    int wfd = -1;
    pid_t pid = getpid();
    uint64_t seq = atomic_fetch_add(&g_frec_seq, 1ULL) + 1ULL;
    for (int attempt = 0; attempt < 64; attempt++) {
        if (snprintf(tmp_p, sizeof(tmp_p), "%s.tmp.%d.%llu.%d", path, (int)pid, (unsigned long long)seq, attempt) >= (int)sizeof(tmp_p)) {
            return -1;
        }
        wfd = open(tmp_p, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
        if (wfd >= 0) break;
        if (errno != EEXIST) return -1;
    }
    if (wfd < 0) return -1;

    int ok = 1;
    if (hdr != NULL && hdr_len > 0 && bc_write_all_fd(wfd, hdr, hdr_len) != 0) ok = 0;
    if (ok && body != NULL && body_len > 0 && bc_write_all_fd(wfd, body, body_len) != 0) ok = 0;
    if (ok) {
        if (fcntl(wfd, F_FULLFSYNC) != 0) {
            int src;
            do {
                src = fsync(wfd);
            } while (src != 0 && errno == EINTR);
            if (src != 0) ok = 0;
        }
    }
    if (close(wfd) != 0) ok = 0;
    if (!ok || rename(tmp_p, path) != 0) {
        unlink(tmp_p);
        return -1;
    }
    return 0;
}

static int bc_open_exclusive_lock(const char *path) {
    bc_mkdir_p_parent(path);
    char lock_p[4096];
    if (snprintf(lock_p, sizeof(lock_p), "%s.lock", path) >= (int)sizeof(lock_p)) {
        return -1;
    }
    int lock_fd = open(lock_p, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (lock_fd < 0) return -1;
    int lrc;
    do {
        lrc = flock(lock_fd, LOCK_EX);
    } while (lrc != 0 && errno == EINTR);
    if (lrc != 0) {
        close(lock_fd);
        return -1;
    }
    return lock_fd;
}

static void bc_close_exclusive_lock(int lock_fd) {
    int lrc;
    do {
        lrc = flock(lock_fd, LOCK_UN);
    } while (lrc != 0 && errno == EINTR);
    close(lock_fd);
}

static int bc_read_file_bounded(const char *path, size_t max_bytes, char **out_buf, size_t *out_len) {
    *out_buf = NULL;
    *out_len = 0;
    int rfd = open(path, O_RDONLY | O_CLOEXEC);
    if (rfd < 0) {
        return (errno == ENOENT) ? 0 : -1;
    }
    size_t cap = 4096;
    char *raw = (char *)malloc(cap);
    if (raw == NULL) {
        close(rfd);
        return -1;
    }
    size_t len = 0;
    for (;;) {
        if (len + 4096 > cap) {
            if (cap >= max_bytes) {
                free(raw);
                close(rfd);
                return -1;
            }
            size_t ncap = cap * 2;
            char *nr = (char *)realloc(raw, ncap);
            if (nr == NULL) {
                free(raw);
                close(rfd);
                return -1;
            }
            raw = nr;
            cap = ncap;
        }
        ssize_t n = read(rfd, raw + len, cap - len);
        if (n < 0) {
            if (errno == EINTR) continue;
            free(raw);
            close(rfd);
            return -1;
        }
        if (n == 0) break;
        len += (size_t)n;
    }
    close(rfd);
    *out_buf = raw;
    *out_len = len;
    return 0;
}

typedef struct {
    const char *id;
    size_t id_len;
    uint64_t count;
    uint64_t last_ts;
} bc_frec_row_t;

static int bc_write_frecency_bg(const char *path, const char *id, size_t id_len, uint64_t now_ts) {
    int lock_fd = bc_open_exclusive_lock(path);
    if (lock_fd < 0) return -1;

    char *raw = NULL;
    size_t raw_len = 0;
    int ok = (bc_read_file_bounded(path, 16 * 1024 * 1024, &raw, &raw_len) == 0);

    size_t row_cap = 64;
    size_t row_cnt = 0;
    bc_frec_row_t *rows = ok ? (bc_frec_row_t *)malloc(row_cap * sizeof(bc_frec_row_t)) : NULL;
    if (ok && rows == NULL) ok = 0;

    int found = 0;
    size_t pos = 0;
    while (ok && pos < raw_len) {
        size_t start = pos;
        while (pos < raw_len && raw[pos] != '\n') pos++;
        size_t end = pos;
        if (pos < raw_len && raw[pos] == '\n') pos++;
        if (end > start && raw[end - 1] == '\r') end--;
        if (end == start) continue;

        const char *line = raw + start;
        size_t llen = end - start;
        const char *t1 = (const char *)memchr(line, '\t', llen);
        if (t1 == NULL) { ok = 0; break; }
        size_t klen = (size_t)(t1 - line);
        if (!bc_valid_tsv_field((const uint8_t *)line, klen, 4000)) { ok = 0; break; }
        const char *rest1 = t1 + 1;
        size_t rlen1 = llen - klen - 1;
        const char *t2 = (const char *)memchr(rest1, '\t', rlen1);
        if (t2 == NULL) { ok = 0; break; }
        size_t clen = (size_t)(t2 - rest1);
        const char *rest2 = t2 + 1;
        size_t tlen = rlen1 - clen - 1;
        if (memchr(rest2, '\t', tlen) != NULL) { ok = 0; break; }

        uint64_t cnt = 0, ts = 0;
        if (bc_parse_u64_strict(rest1, clen, &cnt) != 0 || cnt == 0 ||
            bc_parse_u64_strict(rest2, tlen, &ts) != 0) {
            ok = 0;
            break;
        }
        for (size_t j = 0; j < row_cnt; j++) {
            if (rows[j].id_len == klen && memcmp(rows[j].id, line, klen) == 0) {
                ok = 0;
                break;
            }
        }
        if (!ok) break;
        if (klen == id_len && memcmp(line, id, klen) == 0) {
            if (cnt < 1000000ULL) cnt++;
            if (now_ts > ts) ts = now_ts;
            found = 1;
        }
        if (row_cnt == row_cap) {
            size_t ncap = row_cap * 2;
            bc_frec_row_t *nr = (bc_frec_row_t *)realloc(rows, ncap * sizeof(bc_frec_row_t));
            if (nr == NULL) { ok = 0; break; }
            rows = nr;
            row_cap = ncap;
        }
        rows[row_cnt++] = (bc_frec_row_t){ line, klen, cnt, ts };
    }

    if (ok && !found) {
        if (row_cnt == row_cap) {
            size_t ncap = row_cap * 2;
            bc_frec_row_t *nr = (bc_frec_row_t *)realloc(rows, ncap * sizeof(bc_frec_row_t));
            if (nr == NULL) ok = 0;
            else { rows = nr; row_cap = ncap; }
        }
        if (ok) rows[row_cnt++] = (bc_frec_row_t){ id, id_len, 1ULL, now_ts };
    }

    bc_blob_t out = { NULL, 0, 0 };
    if (ok) {
        for (size_t i = 0; i < row_cnt; i++) {
            char tail[64];
            int tlen = snprintf(tail, sizeof(tail), "\t%llu\t%llu\n",
                                (unsigned long long)rows[i].count,
                                (unsigned long long)rows[i].last_ts);
            if (tlen <= 0 || (size_t)tlen >= sizeof(tail) ||
                bc_blob_reserve(&out, rows[i].id_len + (size_t)tlen) != 0) {
                ok = 0;
                break;
            }
            memcpy(out.data + out.len, rows[i].id, rows[i].id_len);
            out.len += rows[i].id_len;
            memcpy(out.data + out.len, tail, (size_t)tlen);
            out.len += (size_t)tlen;
        }
    }

    if (ok) {
        if (bc_write_file_atomic(path, NULL, 0, out.data, out.len) == 0) {
            uint64_t stamp = bc_stat_stamp(path);
            pthread_mutex_lock(&g_apps_mu);
            g_own_frec_stamp = stamp;
            g_last_frec_stamp = stamp;
            pthread_mutex_unlock(&g_apps_mu);
        } else {
            ok = 0;
        }
    }

    free(out.data);
    free(rows);
    free(raw);
    bc_close_exclusive_lock(lock_fd);
    return ok ? 0 : -1;
}

typedef struct {
    const char *q;
    size_t q_len;
    const char *id;
    size_t id_len;
    uint64_t count;
    uint64_t last_ts;
} bc_qhist_row_t;

static int bc_write_query_history_bg(
    const char *path,
    const char *q,
    size_t q_len,
    const char *id,
    size_t id_len,
    uint64_t now_ts
) {
    int lock_fd = bc_open_exclusive_lock(path);
    if (lock_fd < 0) return -1;

    char *raw = NULL;
    size_t raw_len = 0;
    int ok = (bc_read_file_bounded(path, 4 * 1024 * 1024, &raw, &raw_len) == 0);

    size_t row_cap = 64;
    size_t row_cnt = 0;
    bc_qhist_row_t *rows = ok ? (bc_qhist_row_t *)malloc(row_cap * sizeof(bc_qhist_row_t)) : NULL;
    if (ok && rows == NULL) ok = 0;

    int found = 0;
    size_t pos = 0;
    while (ok && pos < raw_len) {
        size_t start = pos;
        while (pos < raw_len && raw[pos] != '\n') pos++;
        size_t end = pos;
        if (pos < raw_len && raw[pos] == '\n') pos++;
        if (end > start && raw[end - 1] == '\r') end--;
        if (end == start) continue;

        const char *line = raw + start;
        size_t llen = end - start;
        const char *t1 = (const char *)memchr(line, '\t', llen);
        if (t1 == NULL) continue;
        size_t ql = (size_t)(t1 - line);
        const char *r1 = t1 + 1;
        size_t rl1 = llen - ql - 1;
        const char *t2 = (const char *)memchr(r1, '\t', rl1);
        if (t2 == NULL) continue;
        size_t il = (size_t)(t2 - r1);
        const char *r2 = t2 + 1;
        size_t rl2 = rl1 - il - 1;
        const char *t3 = (const char *)memchr(r2, '\t', rl2);
        if (t3 == NULL) continue;
        size_t cl = (size_t)(t3 - r2);
        const char *r3 = t3 + 1;
        size_t tl = rl2 - cl - 1;
        if (!bc_valid_tsv_field((const uint8_t *)line, ql, 256) ||
            !bc_valid_tsv_field((const uint8_t *)r1, il, 4000) ||
            memchr(r3, '\t', tl) != NULL) {
            continue;
        }
        uint64_t cnt = 0, ts = 0;
        if (bc_parse_u64_strict(r2, cl, &cnt) != 0 || cnt == 0 ||
            bc_parse_u64_strict(r3, tl, &ts) != 0) {
            continue;
        }
        if (ql == q_len && il == id_len && memcmp(line, q, ql) == 0 && memcmp(r1, id, il) == 0) {
            if (cnt < 1000000ULL) cnt++;
            if (now_ts > ts) ts = now_ts;
            found = 1;
        }
        if (row_cnt == row_cap) {
            size_t ncap = row_cap * 2;
            bc_qhist_row_t *nr = (bc_qhist_row_t *)realloc(rows, ncap * sizeof(bc_qhist_row_t));
            if (nr == NULL) { ok = 0; break; }
            rows = nr;
            row_cap = ncap;
        }
        rows[row_cnt++] = (bc_qhist_row_t){ line, ql, r1, il, cnt, ts };
    }

    if (ok && !found) {
        if (row_cnt == row_cap) {
            size_t ncap = row_cap * 2;
            bc_qhist_row_t *nr = (bc_qhist_row_t *)realloc(rows, ncap * sizeof(bc_qhist_row_t));
            if (nr == NULL) ok = 0;
            else { rows = nr; row_cap = ncap; }
        }
        if (ok) rows[row_cnt++] = (bc_qhist_row_t){ q, q_len, id, id_len, 1ULL, now_ts };
    }

    while (ok && row_cnt > 500u) {
        size_t drop = 0;
        for (size_t i = 1; i < row_cnt; i++) {
            if (rows[i].last_ts < rows[drop].last_ts) drop = i;
        }
        rows[drop] = rows[row_cnt - 1];
        row_cnt--;
    }

    bc_blob_t out = { NULL, 0, 0 };
    if (ok) {
        for (size_t i = 0; i < row_cnt; i++) {
            char tail[64];
            int tn = snprintf(tail, sizeof(tail), "\t%llu\t%llu\n",
                              (unsigned long long)rows[i].count,
                              (unsigned long long)rows[i].last_ts);
            if (tn <= 0 || bc_blob_reserve(&out, rows[i].q_len + 1 + rows[i].id_len + (size_t)tn) != 0) {
                ok = 0;
                break;
            }
            memcpy(out.data + out.len, rows[i].q, rows[i].q_len);
            out.len += rows[i].q_len;
            out.data[out.len++] = '\t';
            memcpy(out.data + out.len, rows[i].id, rows[i].id_len);
            out.len += rows[i].id_len;
            memcpy(out.data + out.len, tail, (size_t)tn);
            out.len += (size_t)tn;
        }
    }

    if (ok && bc_write_file_atomic(path, NULL, 0, out.data, out.len) != 0) {
        ok = 0;
    }

    free(out.data);
    free(rows);
    free(raw);
    bc_close_exclusive_lock(lock_fd);
    return ok ? 0 : -1;
}

static char *bc_dup_bytes(const uint8_t *p, size_t len) {
    char *s = (char *)malloc(len + 1);
    if (s == NULL) return NULL;
    memcpy(s, p, len);
    s[len] = '\0';
    return s;
}

void bc_ui_record_usage_async(
    const uint8_t *frec_path_ptr,
    size_t frec_path_len,
    const uint8_t *qh_path_ptr,
    size_t qh_path_len,
    const uint8_t *id_ptr,
    size_t id_len,
    const uint8_t *norm_q_ptr,
    size_t norm_q_len,
    uint64_t now_ts
) {
    if (!bc_valid_tsv_field(id_ptr, id_len, 4000)) {
        return;
    }
    int do_frec = bc_valid_path_arg(frec_path_ptr, frec_path_len);
    int do_qh = bc_valid_path_arg(qh_path_ptr, qh_path_len) &&
                bc_valid_tsv_field(norm_q_ptr, norm_q_len, 256);
    if (!do_frec && !do_qh) {
        return;
    }
    char *frec_copy = do_frec ? bc_dup_bytes(frec_path_ptr, frec_path_len) : NULL;
    char *qh_copy = do_qh ? bc_dup_bytes(qh_path_ptr, qh_path_len) : NULL;
    char *id_copy = bc_dup_bytes(id_ptr, id_len);
    char *q_copy = do_qh ? bc_dup_bytes(norm_q_ptr, norm_q_len) : NULL;
    if (id_copy == NULL || (do_frec && frec_copy == NULL) || (do_qh && (qh_copy == NULL || q_copy == NULL))) {
        free(frec_copy);
        free(qh_copy);
        free(id_copy);
        free(q_copy);
        atomic_fetch_add(&g_persist_errors, 1u);
        return;
    }

    pthread_mutex_lock(&g_frec_mu);
    if (g_frec_queue == nil) {
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        g_frec_queue = dispatch_queue_create("com.bloodcast.frecency", attr);
    }
    if (g_frec_group == nil) {
        g_frec_group = dispatch_group_create();
    }
    dispatch_queue_t q = g_frec_queue;
    dispatch_group_t grp = g_frec_group;
    pthread_mutex_unlock(&g_frec_mu);

    atomic_fetch_add(&g_frec_pending, 1);
    dispatch_group_async(grp, q, ^{
        if (frec_copy != NULL && bc_write_frecency_bg(frec_copy, id_copy, id_len, now_ts) != 0) {
            atomic_fetch_add(&g_persist_errors, 1u);
        }
        if (qh_copy != NULL && q_copy != NULL &&
            bc_write_query_history_bg(qh_copy, q_copy, norm_q_len, id_copy, id_len, now_ts) != 0) {
            atomic_fetch_add(&g_persist_errors, 1u);
        }
        free(frec_copy);
        free(qh_copy);
        free(id_copy);
        free(q_copy);
        atomic_fetch_sub(&g_frec_pending, 1);
    });
}

uint32_t bc_ui_frecency_pending(void) {
    int v = atomic_load(&g_frec_pending);
    return v > 0 ? (uint32_t)v : 0u;
}

uint32_t bc_ui_persist_errors(void) {
    return (uint32_t)atomic_load(&g_persist_errors);
}

static void bc_run_apps_check_bg(const char *home, const char *frec_path) {
    uint64_t apps_h = 14695981039346656037ULL;
    static const char *DIRS[] = {
        "/Applications",
        "/System/Applications",
        "/System/Applications/Utilities",
        "/Applications/Utilities",
        NULL
    };
    for (int i = 0; DIRS[i] != NULL; i++) {
        uint64_t s = bc_stat_stamp(DIRS[i]);
        apps_h = bc_fnv1a_mix(apps_h, &s, sizeof(s));
    }
    if (home != NULL && home[0] != '\0') {
        char user_apps[4096];
        if (snprintf(user_apps, sizeof(user_apps), "%s/Applications", home) < (int)sizeof(user_apps)) {
            uint64_t s = bc_stat_stamp(user_apps);
            apps_h = bc_fnv1a_mix(apps_h, &s, sizeof(s));
        }
    }
    uint64_t frec_s = (frec_path != NULL && frec_path[0] != '\0') ? bc_stat_stamp(frec_path) : 0ULL;

    int changed = 0;
    pthread_mutex_lock(&g_apps_mu);
    if (!g_apps_stamp_init) {
        g_last_apps_stamp = apps_h;
        g_last_frec_stamp = frec_s;
        g_apps_stamp_init = 1;
    } else {
        int apps_changed = (apps_h != g_last_apps_stamp);
        int frec_changed = (atomic_load(&g_frec_pending) == 0 &&
                            frec_s != g_last_frec_stamp &&
                            frec_s != g_own_frec_stamp);
        g_last_apps_stamp = apps_h;
        g_last_frec_stamp = frec_s;
        changed = (apps_changed || frec_changed) ? 1 : 0;
    }
    g_apps_checking = 0;
    pthread_mutex_unlock(&g_apps_mu);

    if (changed && !atomic_load(&g_should_stop)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!atomic_load(&g_should_stop)) {
                g_apps_refresh_flag = 1;
                bc_wake_if_deferred_ready();
            }
        });
    }
}

void bc_ui_apps_check_start(
    const uint8_t *home_ptr,
    size_t home_len,
    const uint8_t *frec_ptr,
    size_t frec_len
) {
    if (atomic_load(&g_should_stop)) {
        return;
    }
    pthread_mutex_lock(&g_apps_mu);
    if (g_apps_checking) {
        pthread_mutex_unlock(&g_apps_mu);
        return;
    }
    g_apps_checking = 1;
    pthread_mutex_unlock(&g_apps_mu);

    pthread_mutex_lock(&g_files_mu);
    if (g_files_group == nil) {
        g_files_group = dispatch_group_create();
    }
    dispatch_group_t grp = g_files_group;
    pthread_mutex_unlock(&g_files_mu);

    char *home_copy = bc_valid_path_arg(home_ptr, home_len) ? bc_dup_bytes(home_ptr, home_len) : NULL;
    char *frec_copy = bc_valid_path_arg(frec_ptr, frec_len) ? bc_dup_bytes(frec_ptr, frec_len) : NULL;

    dispatch_group_async(grp, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if (!atomic_load(&g_should_stop)) {
            bc_run_apps_check_bg(home_copy, frec_copy);
        } else {
            pthread_mutex_lock(&g_apps_mu);
            g_apps_checking = 0;
            pthread_mutex_unlock(&g_apps_mu);
        }
        free(home_copy);
        free(frec_copy);
    });
}

void bc_frecency_shutdown(void) {
    pthread_mutex_lock(&g_frec_mu);
    dispatch_group_t fgrp = g_frec_group;
    pthread_mutex_unlock(&g_frec_mu);
    if (fgrp != nil) {
        dispatch_group_wait(fgrp, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    }
    pthread_mutex_lock(&g_apps_mu);
    g_apps_stamp_init = 0;
    g_last_apps_stamp = 0;
    g_last_frec_stamp = 0;
    g_own_frec_stamp = 0;
    pthread_mutex_unlock(&g_apps_mu);
    atomic_store(&g_persist_errors, 0u);
}
