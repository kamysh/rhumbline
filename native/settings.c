#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include "tomlc17.h"

int rh_executable(const char *path) {
    struct stat st;
    return stat(path, &st) == 0 && S_ISREG(st.st_mode) && access(path, X_OK) == 0;
}

static int64_t seconds(toml_datum_t value) {
    if (value.type == TOML_INT64) return value.u.int64;
    if (value.type != TOML_STRING || value.u.str.len < 2) return -1;
    int64_t n = 0;
    const char *s = value.u.str.ptr;
    int last = value.u.str.len - 1;
    for (int i = 0; i < last; i++) {
        if (s[i] < '0' || s[i] > '9' || n > 86400) return -1;
        n = n * 10 + (s[i] - '0');
    }
    switch (s[last]) {
    case 'h': return n * 3600;
    case 'm': return n * 60;
    case 's': return n;
    default: return -1;
    }
}

static int port(toml_datum_t table, uint64_t *dest) {
    toml_datum_t n = toml_get(table, "port");
    if (n.type != TOML_INT64 || n.u.int64 < 0 || n.u.int64 > 65535) return 0;
    *dest = n.u.int64;
    return 1;
}

static int copy_path(toml_datum_t table, const char *key, char *out, size_t capacity) {
    toml_datum_t s = toml_get(table, key);
    if (s.type != TOML_STRING || s.u.str.len == 0 ||
        (size_t)s.u.str.len >= capacity || strlen(s.u.s) != (size_t)s.u.str.len) return 0;
    memcpy(out, s.u.s, s.u.str.len + 1);
    return 1;
}

// Preserve caller defaults for absent keys. No TOML pointers escape the call.
int rh_settings(const char *path, uint64_t *values, char *cert, char *keyfile,
                char *socket_path, char *claude, size_t capacity) {
    const char *keys[] = {"idle", "request", "tool", "read"};
    toml_result_t doc = toml_parse_file_ex(path);
    int ok = 0;
    if (!doc.ok) {
        fprintf(stderr, "%s: %s\n", path, doc.errmsg);
        goto done;
    }
    toml_datum_t root = doc.toptab;
    for (int i = 0; i < root.u.tab.size; i++) {
        const char *key = root.u.tab.key[i];
        toml_datum_t value = root.u.tab.value[i];
        if (strlen(key) != (size_t)root.u.tab.len[i]) goto done;
        if (!strcmp(key, "claude")) {
            if (!copy_path(root, key, claude, capacity) || claude[0] != '/') {
                fprintf(stderr, "%s: claude requires an absolute executable path\n", path);
                goto done;
            }
        } else if (!strcmp(key, "http") && value.type == TOML_TABLE) {
            if (value.u.tab.size != 1 || !port(value, &values[5])) {
                fprintf(stderr, "%s: [http] requires port (0..65535)\n", path);
                goto done;
            }
        } else if (!strcmp(key, "https") && value.type == TOML_TABLE) {
            if (value.u.tab.size != 3 || !port(value, &values[6]) ||
                !copy_path(value, "cert", cert, capacity) ||
                !copy_path(value, "key", keyfile, capacity)) {
                fprintf(stderr, "%s: [https] requires port (0..65535), cert and key\n", path);
                goto done;
            }
        } else if (!strcmp(key, "unix") && value.type == TOML_TABLE) {
            values[7] = 1;
            if (value.u.tab.size == 0) continue;
            if (value.u.tab.size != 1 || !copy_path(value, "path", socket_path, capacity)
                || socket_path[0] != '/') {
                fprintf(stderr, "%s: [unix] requires an absolute path\n", path);
                goto done;
            }
        } else if (!strcmp(key, "max_workers") && root.u.tab.len[i] == 11) {
            if (value.type != TOML_INT64 || value.u.int64 < 1 || value.u.int64 > 256) {
                fprintf(stderr, "%s: max_workers must be an integer in 1..256\n", path);
                goto done;
            }
            values[4] = value.u.int64;
        } else if (!strcmp(key, "timeouts") && root.u.tab.len[i] == 8 && value.type == TOML_TABLE) {
            for (int j = 0; j < value.u.tab.size; j++) {
                const char *name = value.u.tab.key[j];
                int k = 0;
                while (k < 4 && strcmp(keys[k], name)) k++;
                int64_t n = seconds(value.u.tab.value[j]);
                if (k == 4 || (size_t)value.u.tab.len[j] != strlen(name) ||
                    n < 0 || n > 86400 || (n == 0 && (k == 1 || k == 3))) {
                    fprintf(stderr, "%s: invalid timeout or unknown key timeouts.%s\n", path, name);
                    goto done;
                }
                values[k] = n;
            }
        } else {
            fprintf(stderr, "%s: invalid setting %s\n", path, key);
            goto done;
        }
    }
    ok = 1;
done:
    toml_free(doc);
    return ok;
}
