// Mii service layer (nn::mii::Database, the Mii editor applet, and MiiModel 0100000000000802 validation/stand-in).
// When DM_MII_DB points to an NX 18 "NXM1" charinfo.db snapshot, Database serves up to 100 sanitized player Miis
// (MII_SRC_DATABASE) alongside the six console defaults (MII_SRC_DEFAULT), dm_mii_default_charinfo returns the
// Primary Mii as the Amiibo owner (hle_sdk16.c), and AppendMii / EditAndUpdateMii / ShowMiiEdit invoke
// front_mii_applet inside DM_APPLET("Mii editor") (or DM_TEST_MII_APPLET in headless unit tests).
#include "hle.h"
#include "front.h"
#include "mii_db.h"
#include <sys/stat.h>
#include <unistd.h>

uint64_t dm_entropy64(void);

#define MII_RES_NOT_FOUND 0x87Eu        // nn::mii module 126, description 4
#define MII_RES_CANCELED 0xE7Eu         // description 7: the player closed the applet (the SDK's ShowMiiEdit treats it as success)
#define MII_RES_TEST_MODE 0x1987Eu      // description 204: importing a database needs the system's test mode

enum { MII_SRC_DATABASE = 1, MII_SRC_DEFAULT = 2, MII_DEFAULTS = 6 };

static uint8_t clamp_u8(uint8_t v, uint8_t lo, uint8_t hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static void mii_lock(int take) {
    static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    if (take) pthread_mutex_lock(&mu);
    else pthread_mutex_unlock(&mu);
}

static void mii_set_utf8_name(mii_charinfo *c, const char *s) {
    memset(c->nickname, 0, sizeof c->nickname);
    if (!s || !*s) return;
    size_t o = 0;
    const unsigned char *p = (const unsigned char *)s;
    while (*p && o < 10) {
        uint32_t cp;
        int k = *p < 0x80 ? 1 : *p < 0xE0 ? 2 : *p < 0xF0 ? 3 : 4;
        cp = k == 1 ? *p : k == 2 ? (*p & 0x1F) : k == 3 ? (*p & 0x0F) : (*p & 0x07);
        for (int j = 1; j < k; j++) {
            if ((p[j] & 0xC0) != 0x80) { k = j; break; }
            cp = (cp << 6) | (p[j] & 0x3F);
        }
        p += k;
        if (cp >= 1 && cp <= 0xFFFF && !(cp >= 0xD800 && cp <= 0xDFFF)) {
            c->nickname[o++] = (uint16_t)cp;
        }
    }
    c->nickname[10] = 0;
}

void dm_mii_sanitize(mii_charinfo *c) {
    if (!c) return;
    // Non-zero RFC 4122 UUID v4 create_id
    int any = 0;
    for (int i = 0; i < 16; i++) any |= c->create_id[i];
    if (!any) {
        uint64_t a = dm_entropy64(), b = dm_entropy64();
        if (!a && !b) a = 0x4E5831384D494901ull;
        memcpy(c->create_id, &a, 8);
        memcpy(c->create_id + 8, &b, 8);
    }
    c->create_id[6] = (uint8_t)((c->create_id[6] & 0x0F) | 0x40);
    c->create_id[8] = (uint8_t)((c->create_id[8] & 0x3F) | 0x80);

    // UTF-16LE BMP nickname (1..10 code units, no surrogates, zero-padded after NUL)
    uint16_t clean_name[11] = {0};
    size_t n = 0;
    for (size_t i = 0; i < 10; i++) {
        uint16_t ch = c->nickname[i];
        if (ch == 0) break;
        if (ch < 0x20 || (ch >= 0xD800 && ch <= 0xDFFF) || ch >= 0xFFFE) continue;
        clean_name[n++] = ch;
    }
    if (n == 0) {
        clean_name[0] = 'M'; clean_name[1] = 'i'; clean_name[2] = 'i';
    }
    memcpy(c->nickname, clean_name, sizeof clean_name);

    c->font_region = clamp_u8(c->font_region, 0, 3);
    c->favorite_color = clamp_u8(c->favorite_color, 0, 11);
    c->gender = clamp_u8(c->gender, 0, 1);
    c->height = clamp_u8(c->height, 0, 127);
    c->build = clamp_u8(c->build, 0, 127);
    c->type = 0;
    c->region_move = clamp_u8(c->region_move, 0, 3);
    c->faceline_type = clamp_u8(c->faceline_type, 0, 11);
    c->faceline_color = clamp_u8(c->faceline_color, 0, 9);
    c->faceline_wrinkle = clamp_u8(c->faceline_wrinkle, 0, 11);
    c->faceline_make = clamp_u8(c->faceline_make, 0, 11);
    c->hair_type = clamp_u8(c->hair_type, 0, 131);
    c->hair_color = clamp_u8(c->hair_color, 0, 99);
    c->hair_flip = clamp_u8(c->hair_flip, 0, 1);
    c->eye_type = clamp_u8(c->eye_type, 0, 61);
    c->eye_color = clamp_u8(c->eye_color, 0, 99);
    c->eye_scale = clamp_u8(c->eye_scale, 0, 7);
    c->eye_aspect = clamp_u8(c->eye_aspect, 0, 6);
    c->eye_rotate = clamp_u8(c->eye_rotate, 0, 7);
    c->eye_x = clamp_u8(c->eye_x, 0, 12);
    c->eye_y = clamp_u8(c->eye_y, 0, 18);
    c->eyebrow_type = clamp_u8(c->eyebrow_type, 0, 23);
    c->eyebrow_color = clamp_u8(c->eyebrow_color, 0, 99);
    c->eyebrow_scale = clamp_u8(c->eyebrow_scale, 0, 7);
    c->eyebrow_aspect = clamp_u8(c->eyebrow_aspect, 0, 6);
    c->eyebrow_rotate = clamp_u8(c->eyebrow_rotate, 0, 11);
    c->eyebrow_x = clamp_u8(c->eyebrow_x, 0, 12);
    c->eyebrow_y = clamp_u8(c->eyebrow_y, 3, 18);
    c->nose_type = clamp_u8(c->nose_type, 0, 17);
    c->nose_scale = clamp_u8(c->nose_scale, 0, 8);
    c->nose_y = clamp_u8(c->nose_y, 0, 18);
    c->mouth_type = clamp_u8(c->mouth_type, 0, 36);
    c->mouth_color = clamp_u8(c->mouth_color, 0, 99);
    c->mouth_scale = clamp_u8(c->mouth_scale, 0, 8);
    c->mouth_aspect = clamp_u8(c->mouth_aspect, 0, 6);
    c->mouth_y = clamp_u8(c->mouth_y, 0, 18);
    c->beard_color = clamp_u8(c->beard_color, 0, 99);
    c->beard_type = clamp_u8(c->beard_type, 0, 5);
    c->mustache_type = clamp_u8(c->mustache_type, 0, 5);
    c->mustache_scale = clamp_u8(c->mustache_scale, 0, 8);
    c->mustache_y = clamp_u8(c->mustache_y, 0, 16);
    c->glass_type = clamp_u8(c->glass_type, 0, 19);
    c->glass_color = clamp_u8(c->glass_color, 0, 99);
    c->glass_scale = clamp_u8(c->glass_scale, 0, 7);
    c->glass_y = clamp_u8(c->glass_y, 0, 20);
    c->mole_type = clamp_u8(c->mole_type, 0, 1);
    c->mole_scale = clamp_u8(c->mole_scale, 0, 8);
    c->mole_x = clamp_u8(c->mole_x, 0, 16);
    c->mole_y = clamp_u8(c->mole_y, 0, 30);
    c->reserved = 0;
}

// index >= 0: default Mii <index> (a fixed create ID, so a game that saved one finds the same Mii again); < 0: a fresh create ID
static void mii_default(mii_charinfo *c, int gender, int index) {
    memset(c, 0, sizeof *c);
    uint64_t a = index >= 0 ? 0x4d49494e44454641ull + (uint64_t)index : dm_entropy64(), b = index >= 0 ? 0x554c54444d484f53ull : dm_entropy64();
    memcpy(c->create_id, &a, 8); memcpy(c->create_id + 8, &b, 8);
    c->create_id[6] = (uint8_t)((c->create_id[6] & 0x0f) | 0x40); c->create_id[8] = (uint8_t)((c->create_id[8] & 0x3f) | 0x80);
    if (index >= 0) c->favorite_color = (uint8_t)(index * 2);   // red, yellow, green, sky blue, purple, white
    static const char name[] = "no name";
    for (size_t i = 0; i < sizeof name - 1; i++) c->nickname[i] = (uint16_t)name[i];
    c->gender = gender == 1; c->height = 64; c->build = 64;
    c->hair_type = 33; c->hair_color = 1;
    c->eye_type = 2; c->eye_color = 8; c->eye_scale = 4; c->eye_aspect = 3; c->eye_rotate = 4; c->eye_x = 2; c->eye_y = 12;
    c->eyebrow_type = 6; c->eyebrow_color = 1; c->eyebrow_scale = 4; c->eyebrow_aspect = 3; c->eyebrow_rotate = 6; c->eyebrow_x = 2; c->eyebrow_y = 10;
    c->nose_type = 1; c->nose_scale = 4; c->nose_y = 9;
    c->mouth_type = 23; c->mouth_color = 19; c->mouth_scale = 4; c->mouth_aspect = 3; c->mouth_y = 13;
    c->beard_color = 8; c->mustache_scale = 4; c->mustache_y = 10;
    c->glass_color = 8; c->glass_scale = 4; c->glass_y = 10;
    c->mole_scale = 4; c->mole_x = 2; c->mole_y = 20;
}

void dm_mii_build_random(mii_charinfo *out, int gender, int favorite_color, const char *utf8_name) {
    if (!out) return;
    uint64_t r1 = dm_entropy64(), r2 = dm_entropy64();
    int g = (gender == 0 || gender == 1) ? gender : (int)(r1 & 1u);
    mii_default(out, g, -1);
    static const uint8_t hair_m[] = { 1, 8, 12, 24, 30, 33, 38, 44, 52, 60, 72, 85, 96, 108 };
    static const uint8_t hair_f[] = { 3, 14, 18, 28, 36, 48, 56, 65, 76, 88, 102, 114, 122, 128 };
    static const uint8_t hair_cols[] = { 1, 2, 3, 4, 5, 6, 7, 8, 18, 34, 48, 62 };
    static const uint8_t eye_cols[] = { 8, 9, 10, 11, 12, 13 };
    out->favorite_color = (favorite_color >= 0 && favorite_color <= 11) ? (uint8_t)favorite_color : (uint8_t)((r1 >> 2) % 12);
    out->height = (uint8_t)(48 + ((r1 >> 8) % 33));
    out->build = (uint8_t)(48 + ((r1 >> 16) % 33));
    out->faceline_type = (uint8_t)((r1 >> 24) % 12);
    out->faceline_color = (uint8_t)((r1 >> 32) % 6);
    out->hair_type = g ? hair_f[(r1 >> 40) % (sizeof hair_f)] : hair_m[(r1 >> 40) % (sizeof hair_m)];
    out->hair_color = hair_cols[(r1 >> 48) % (sizeof hair_cols)];
    out->hair_flip = (uint8_t)((r1 >> 56) & 1u);
    out->eye_type = (uint8_t)(r2 % 30);
    out->eye_color = eye_cols[(r2 >> 8) % (sizeof eye_cols)];
    out->eyebrow_type = (uint8_t)((r2 >> 16) % 16);
    out->eyebrow_color = out->hair_color;
    out->nose_type = (uint8_t)((r2 >> 24) % 12);
    out->mouth_type = (uint8_t)((r2 >> 32) % 28);
    out->mouth_color = (uint8_t)(19 + ((r2 >> 40) % 5));
    out->glass_type = ((r2 >> 48) % 5 == 0) ? (uint8_t)(1 + ((r2 >> 52) % 8)) : 0;
    out->beard_color = out->hair_color;
    if (utf8_name && *utf8_name) mii_set_utf8_name(out, utf8_name);
    else mii_set_utf8_name(out, "Mii");
    dm_mii_sanitize(out);
}

// ---------- In-memory Mii Database backed by DM_MII_DB ("NXM1") ----------
typedef struct {
    mii_charinfo entries[MII_DB_CAP];
    int count;
    int primary_index;
    uint64_t gen;
    uint64_t seen_db_gen;
    int loaded;
    char last_path[1024];
    time_t last_mtime_sec;
    long last_mtime_nsec;
    off_t last_size;
} mii_db_state;

static mii_db_state g_mii_db;

static int mii_db_load_locked(int force) {
    const char *path = getenv("DM_MII_DB");
    if (!path || !*path) {
        if (g_mii_db.count != 0 || g_mii_db.last_path[0] != 0) {
            g_mii_db.count = 0;
            g_mii_db.primary_index = 0;
            g_mii_db.last_path[0] = 0;
            g_mii_db.last_mtime_sec = 0;
            g_mii_db.last_mtime_nsec = 0;
            g_mii_db.last_size = 0;
            g_mii_db.gen++;
        }
        g_mii_db.loaded = 1;
        return 0;
    }
    struct stat st;
    if (stat(path, &st) != 0 || !S_ISREG(st.st_mode)) {
        if (g_mii_db.count != 0 || strcmp(g_mii_db.last_path, path) != 0) {
            g_mii_db.count = 0;
            g_mii_db.primary_index = 0;
            strlcpy(g_mii_db.last_path, path, sizeof g_mii_db.last_path);
            g_mii_db.last_mtime_sec = 0;
            g_mii_db.last_mtime_nsec = 0;
            g_mii_db.last_size = 0;
            g_mii_db.gen++;
        }
        g_mii_db.loaded = 1;
        return 0;
    }
    if (!force && g_mii_db.loaded &&
        strcmp(g_mii_db.last_path, path) == 0 &&
        g_mii_db.last_mtime_sec == st.st_mtimespec.tv_sec &&
        g_mii_db.last_mtime_nsec == st.st_mtimespec.tv_nsec &&
        g_mii_db.last_size == st.st_size) {
        return g_mii_db.count > 0;
    }

    strlcpy(g_mii_db.last_path, path, sizeof g_mii_db.last_path);
    g_mii_db.last_mtime_sec = st.st_mtimespec.tv_sec;
    g_mii_db.last_mtime_nsec = st.st_mtimespec.tv_nsec;
    g_mii_db.last_size = st.st_size;
    g_mii_db.loaded = 1;

    FILE *f = fopen(path, "rb");
    if (!f) {
        g_mii_db.count = 0;
        g_mii_db.primary_index = 0;
        return 0;
    }
    uint32_t hdr[4] = {0};
    if (fread(hdr, 4, 4, f) != 4 || hdr[0] != MII_DB_MAGIC || hdr[1] != MII_DB_VERSION || hdr[2] > MII_DB_CAP) {
        fclose(f);
        LOG("[RED] mii: ignoring invalid charinfo.db header (magic=0x%08x ver=%u count=%u)", hdr[0], hdr[1], hdr[2]);
        g_mii_db.count = 0;
        g_mii_db.primary_index = 0;
        return 0;
    }
    uint32_t count = hdr[2];
    off_t expected_size = (off_t)(16u + (size_t)count * sizeof(mii_charinfo));
    if (st.st_size != expected_size) {
        fclose(f);
        LOG("[RED] mii: ignoring truncated/oversized charinfo.db (%lld bytes, expected %lld)",
            (long long)st.st_size, (long long)expected_size);
        g_mii_db.count = 0;
        g_mii_db.primary_index = 0;
        return 0;
    }
    mii_charinfo tmp[MII_DB_CAP];
    if (count > 0 && fread(tmp, sizeof(mii_charinfo), count, f) != count) {
        fclose(f);
        LOG("[RED] mii: failed reading %u entries from charinfo.db", count);
        g_mii_db.count = 0;
        g_mii_db.primary_index = 0;
        return 0;
    }
    fclose(f);
    for (uint32_t i = 0; i < count; i++) {
        dm_mii_sanitize(&tmp[i]);
        g_mii_db.entries[i] = tmp[i];
    }
    g_mii_db.count = (int)count;
    g_mii_db.primary_index = (count > 0 && hdr[3] < count) ? (int)hdr[3] : 0;
    g_mii_db.gen++;
    return 1;
}

static int mii_db_save_locked(void) {
    const char *path = getenv("DM_MII_DB");
    if (!path || !*path) return 1; // in-memory only when DM_MII_DB unset
    char dir[1024];
    strlcpy(dir, path, sizeof dir);
    char *slash = strrchr(dir, '/');
    if (slash && slash != dir) {
        *slash = 0;
        for (char *s = dir + 1; *s; s++) {
            if (*s == '/') { *s = 0; mkdir(dir, 0755); *s = '/'; }
        }
        mkdir(dir, 0755);
    }
    char tmp_path[1152];
    if (snprintf(tmp_path, sizeof tmp_path, "%s.tmp.%d", path, (int)getpid()) >= (int)sizeof tmp_path) return 0;
    FILE *f = fopen(tmp_path, "wb");
    if (!f) return 0;
    uint32_t hdr[4] = {
        MII_DB_MAGIC,
        MII_DB_VERSION,
        (uint32_t)g_mii_db.count,
        (uint32_t)(g_mii_db.count > 0 ? g_mii_db.primary_index : 0)
    };
    int ok = fwrite(hdr, 4, 4, f) == 4;
    if (ok && g_mii_db.count > 0) {
        ok = fwrite(g_mii_db.entries, sizeof(mii_charinfo), (size_t)g_mii_db.count, f) == (size_t)g_mii_db.count;
    }
    if (fflush(f) != 0) ok = 0;
    if (fclose(f) != 0) ok = 0;
    if (!ok || rename(tmp_path, path) != 0) {
        unlink(tmp_path);
        return 0;
    }
    struct stat st;
    if (stat(path, &st) == 0) {
        strlcpy(g_mii_db.last_path, path, sizeof g_mii_db.last_path);
        g_mii_db.last_mtime_sec = st.st_mtimespec.tv_sec;
        g_mii_db.last_mtime_nsec = st.st_mtimespec.tv_nsec;
        g_mii_db.last_size = st.st_size;
    }
    return 1;
}

int dm_mii_db_reload(void) {
    mii_lock(1);
    int r = mii_db_load_locked(1);
    mii_lock(0);
    return r;
}

int dm_mii_db_count(void) {
    mii_lock(1);
    mii_db_load_locked(0);
    int n = g_mii_db.count;
    mii_lock(0);
    return n;
}

int dm_mii_db_primary_index(void) {
    mii_lock(1);
    mii_db_load_locked(0);
    int idx = g_mii_db.count > 0 ? g_mii_db.primary_index : -1;
    mii_lock(0);
    return idx;
}

int dm_mii_db_get(int index, mii_charinfo *out) {
    if (!out) return 0;
    mii_lock(1);
    mii_db_load_locked(0);
    int ok = (index >= 0 && index < g_mii_db.count);
    if (ok) *out = g_mii_db.entries[index];
    mii_lock(0);
    return ok;
}

int dm_mii_db_upsert(const mii_charinfo *in, int make_primary, int *out_index) {
    if (!in) return 0;
    mii_charinfo clean = *in;
    dm_mii_sanitize(&clean);
    mii_lock(1);
    mii_db_load_locked(0);
    int found = -1;
    for (int i = 0; i < g_mii_db.count; i++) {
        if (memcmp(g_mii_db.entries[i].create_id, clean.create_id, 16) == 0) {
            found = i;
            break;
        }
    }
    int prev_count = g_mii_db.count;
    int prev_primary = g_mii_db.primary_index;
    uint64_t prev_gen = g_mii_db.gen;
    mii_charinfo prev_entry;
    if (found >= 0) prev_entry = g_mii_db.entries[found];
    int idx = found;
    if (idx >= 0) {
        g_mii_db.entries[idx] = clean;
    } else {
        if (g_mii_db.count >= MII_DB_CAP) {
            mii_lock(0);
            return 0;
        }
        idx = g_mii_db.count++;
        g_mii_db.entries[idx] = clean;
    }
    if (make_primary || g_mii_db.count == 1) g_mii_db.primary_index = idx;
    g_mii_db.gen++;
    int saved = mii_db_save_locked();
    if (!saved) {
        g_mii_db.count = prev_count;
        g_mii_db.primary_index = prev_primary;
        g_mii_db.gen = prev_gen;
        if (found >= 0) g_mii_db.entries[idx] = prev_entry;
        else memset(&g_mii_db.entries[idx], 0, sizeof g_mii_db.entries[idx]);
    } else if (out_index) {
        *out_index = idx;
    }
    mii_lock(0);
    return saved;
}

void dm_mii_default_charinfo(void *out) {
    if (!out) return;
    mii_lock(1);
    mii_db_load_locked(0);
    if (g_mii_db.count > 0 && g_mii_db.primary_index >= 0 && g_mii_db.primary_index < g_mii_db.count) {
        memcpy(out, &g_mii_db.entries[g_mii_db.primary_index], sizeof(mii_charinfo));
        mii_lock(0);
        return;
    }
    mii_lock(0);
    mii_default((mii_charinfo *)out, 0, 0);
}

// The object keeps its service pointer at +0, which the constructor zeroes and the destructor releases through its vtable when set; the host never sets it
HLE_FORCE("_ZN2nn3mii8Database10InitializeEv", "mii:u service; NX 18 Mii database + six defaults", Result, h_mii_Init, void *self) {
    (void)self;
    mii_lock(1);
    mii_db_load_locked(0);
    g_mii_db.seen_db_gen = g_mii_db.gen;
    int n = g_mii_db.count;
    mii_lock(0);
    LOG("mii: Database::Initialize (%d player Mii%s, %d defaults)", n, n == 1 ? "" : "s", MII_DEFAULTS);
    return RES_OK;
}
HLE_FORCE("_ZN2nn3mii8Database8FinalizeEv", "mii:u service; nothing to release", void, h_mii_Fin, void *self) { (void)self; }
HLE_FORCE("_ZNK2nn3mii8Database11IsAvailableEv", "mii:u service; always available", int, h_mii_Avail, const void *self) { (void)self; return 1; }
HLE_FORCE("_ZN2nn3mii8Database9IsUpdatedEi", "mii:u service; true when the database changed since last check", int, h_mii_Updated, void *self, int src) {
    (void)self;
    if (!(src & MII_SRC_DATABASE)) return 0;
    mii_lock(1);
    mii_db_load_locked(0);
    int updated = (g_mii_db.seen_db_gen != g_mii_db.gen);
    g_mii_db.seen_db_gen = g_mii_db.gen;
    mii_lock(0);
    return updated;
}
HLE_FORCE("_ZNK2nn3mii8Database14IsFullDatabaseEv", "mii:u service; true at 100 entries", int, h_mii_Full, const void *self) {
    (void)self;
    return dm_mii_db_count() >= MII_DB_CAP ? 1 : 0;
}

static int mii_get(void *buf, int n, int src, size_t stride) {
    if (!buf || n <= 0) return 0;
    int k = 0;
    if (src & MII_SRC_DATABASE) {
        mii_lock(1);
        mii_db_load_locked(0);
        for (int i = 0; i < g_mii_db.count && k < n; i++, k++) {
            uint8_t *e = (uint8_t *)buf + (size_t)k * stride;
            memcpy(e, &g_mii_db.entries[i], sizeof(mii_charinfo));
            if (stride > sizeof(mii_charinfo)) {
                uint32_t source = 0; // 0 = database
                memcpy(e + sizeof(mii_charinfo), &source, 4);
            }
        }
        mii_lock(0);
    }
    for (int i = 0; (src & MII_SRC_DEFAULT) && k < n && i < MII_DEFAULTS; i++, k++) {
        uint8_t *e = (uint8_t *)buf + (size_t)k * stride;
        mii_default((mii_charinfo *)e, i >= 3, i);
        if (stride > sizeof(mii_charinfo)) {
            uint32_t source = 1; // 1 = default
            memcpy(e + sizeof(mii_charinfo), &source, 4);
        }
    }
    return k;
}

HLE_FORCE("_ZNK2nn3mii8Database8GetCountEi", "mii:u service; player database + default Miis", int, h_mii_Count, const void *self, int src) {
    (void)self;
    int total = 0;
    if (src & MII_SRC_DATABASE) total += dm_mii_db_count();
    if (src & MII_SRC_DEFAULT) total += MII_DEFAULTS;
    return total;
}
HLE_FORCE("_ZN2nn3mii8Database3GetEPiPNS0_15CharInfoElementEii", "mii:u service; CharInfoElement list", Result, h_mii_GetE, void *self, int *out, void *buf, int n, int src) {
    (void)self;
    int got = mii_get(buf, n, src, sizeof(mii_charinfo) + 4);
    if (out) *out = got;
    return RES_OK;
}
HLE_FORCE("_ZN2nn3mii8Database3GetEPiPNS0_8CharInfoEii", "mii:u service; CharInfo list", Result, h_mii_Get, void *self, int *out, void *buf, int n, int src) {
    (void)self;
    int got = mii_get(buf, n, src, sizeof(mii_charinfo));
    if (out) *out = got;
    return RES_OK;
}
HLE_FORCE("_ZNK2nn3mii8Database8GetIndexEPiRKNS0_8CharInfoE", "mii:u service; find Mii index in database", Result, h_mii_Index, const void *self, int *out, const void *info) {
    (void)self;
    if (out) *out = -1;
    if (!info) return MII_RES_NOT_FOUND;
    const mii_charinfo *q = (const mii_charinfo *)info;
    mii_lock(1);
    mii_db_load_locked(0);
    for (int i = 0; i < g_mii_db.count; i++) {
        if (memcmp(g_mii_db.entries[i].create_id, q->create_id, 16) == 0) {
            if (out) *out = i;
            mii_lock(0);
            return RES_OK;
        }
    }
    mii_lock(0);
    return MII_RES_NOT_FOUND;
}
HLE_FORCE("_ZNK2nn3mii8Database12UpdateLatestEPNS0_8CharInfoEi", "mii:u service; refresh CharInfo from database/defaults", Result, h_mii_Latest, const void *self, void *info, int src) {
    (void)self;
    if (!info) return MII_RES_NOT_FOUND;
    mii_charinfo *q = (mii_charinfo *)info;
    if (src & MII_SRC_DATABASE) {
        mii_lock(1);
        mii_db_load_locked(0);
        for (int i = 0; i < g_mii_db.count; i++) {
            if (memcmp(g_mii_db.entries[i].create_id, q->create_id, 16) == 0) {
                *q = g_mii_db.entries[i];
                mii_lock(0);
                return RES_OK;
            }
        }
        mii_lock(0);
    }
    if (src & MII_SRC_DEFAULT) {
        for (int i = 0; i < MII_DEFAULTS; i++) {
            mii_charinfo d;
            mii_default(&d, i >= 3, i);
            if (memcmp(d.create_id, q->create_id, 16) == 0) {
                *q = d;
                return RES_OK;
            }
        }
    }
    return MII_RES_NOT_FOUND;
}
// RandomDesc {age, gender, race}: gender 0 male, 1 female, 2 either
HLE_FORCE("_ZN2nn3mii8Database11BuildRandomEPNS0_8CharInfoERKNS0_10RandomDescE", "mii:u service; random sanitized Mii", Result, h_mii_Random, void *self, mii_charinfo *out, const int *desc) {
    (void)self;
    dm_mii_build_random(out, desc ? desc[1] : 2, -1, "Mii");
    return RES_OK;
}
HLE_FORCE("_ZNK2nn3mii8Database12BuildDefaultEPNS0_8CharInfoEi", "mii:u service; default Mii <index>", Result, h_mii_Default, const void *self, mii_charinfo *out, int index) {
    (void)self;
    mii_default(out, index >= 3, index < 0 || index >= MII_DEFAULTS ? 0 : index);
    return RES_OK;
}
HLE_FORCE("_ZN2nn3mii8Database6FormatEv", "mii:u service; format ignored on shared Beam database", Result, h_mii_Format, void *self) { (void)self; return RES_OK; }
HLE_FORCE("_ZN2nn3mii8Database6ImportEPKvm", "mii:u service; importing needs the system's test mode", Result, h_mii_Import, void *self, const void *p, size_t n) {
    (void)self; (void)p; LOG("[RED] mii: Database::Import of %zu bytes refused (the host has no test mode)", n); return MII_RES_TEST_MODE;
}
HLE_FORCE("_ZNK2nn3mii8Database6ExportEPvm", "mii:u service; nothing to export", Result, h_mii_Export, const void *self, void *p, size_t n) {
    (void)self; (void)p; (void)n; LOG("[RED] mii: Database::Export refused"); return MII_RES_TEST_MODE;
}

// ---------- MiiModel system data (0100000000000802) validation & stand-in ----------
enum { MII_TEX_SIZE = 0x64 + 0x1c * 327, MII_SHAPE_TABLES = 0x6c + 0x58 * 857 + 0x48 * 132 + 0x24 * 12, MII_MESH_AT = 0x14de0, MII_MESH = 0x20 };
_Static_assert(MII_TEX_SIZE == 0x2428 && MII_SHAPE_TABLES == 0x14dd4, "MiiModel stand-in layout");
static const uint8_t mii_mesh_z[] = {0x78, 0x01, 0x01, MII_MESH, 0, (uint8_t)~MII_MESH, 0xff, [7 ... 7 + MII_MESH - 1] = 0, 0x00, MII_MESH, 0x00, 0x01};
enum { MII_SHAPE_SIZE = MII_MESH_AT + sizeof mii_mesh_z };

static int mii_validate_tex_dat(const char *path) {
    struct stat st;
    if (stat(path, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= (off_t)MII_TEX_SIZE) return 0;
    FILE *f = fopen(path, "rb");
    if (!f) return 0;
    uint8_t hdr[MII_TEX_SIZE];
    int ok = fread(hdr, 1, sizeof hdr, f) == sizeof hdr;
    fclose(f);
    if (!ok) return 0;
    int valid_entries = 0;
    for (int i = 0; i < 327; i++) {
        const uint8_t *e = hdr + 0x64 + (size_t)i * 0x1c;
        uint32_t off = 0, inf = 0, sto = 0;
        uint16_t w = 0, h = 0;
        memcpy(&off, e + 0, 4);
        memcpy(&inf, e + 4, 4);
        memcpy(&sto, e + 8, 4);
        memcpy(&w, e + 0x14, 2);
        memcpy(&h, e + 0x16, 2);
        if (sto == 0) continue;
        if (off < MII_TEX_SIZE || (uint64_t)off + (uint64_t)sto > (uint64_t)st.st_size) return 0;
        if (w > 0 && h > 0 && inf > 0) valid_entries++;
    }
    return valid_entries > 0;
}

static int mii_validate_shape_dat(const char *path) {
    struct stat st;
    if (stat(path, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= (off_t)MII_SHAPE_SIZE) return 0;
    FILE *f = fopen(path, "rb");
    if (!f) return 0;
    uint8_t hdr[0x6c + 0x58 * 16]; // covers beards (0..3) and all 12 facelines (4..15)
    int ok = fread(hdr, 1, sizeof hdr, f) == sizeof hdr;
    fclose(f);
    if (!ok) return 0;
    const uint8_t *face0 = hdr + 0x6c + 4 * 0x58;
    uint32_t off = 0, inf = 0, sto = 0;
    memcpy(&off, face0 + 0, 4);
    memcpy(&inf, face0 + 4, 4);
    memcpy(&sto, face0 + 8, 4);
    if (inf <= MII_MESH || sto == 0 || (uint64_t)off + (uint64_t)sto > (uint64_t)st.st_size) return 0;
    return 1;
}

int dm_mii_model_dir_valid(const char *dir) {
    if (!dir || !*dir) return 0;
    static const char *tex[] = {"NXTextureLowLinear.dat", "NXTextureLowSRGB.dat", "NXTextureMidLinear.dat", "NXTextureMidSRGB.dat"};
    static const char *shape[] = {"ShapeMid.dat", "ShapeHigh.dat"};
    char p[1280];
    for (int i = 0; i < 4; i++) {
        if (snprintf(p, sizeof p, "%s/%s", dir, tex[i]) >= (int)sizeof p || !mii_validate_tex_dat(p)) return 0;
    }
    for (int i = 0; i < 2; i++) {
        if (snprintf(p, sizeof p, "%s/%s", dir, shape[i]) >= (int)sizeof p || !mii_validate_shape_dat(p)) return 0;
    }
    return 1;
}

static void mii_shapes(uint8_t *b) {
    for (int i = 0; i < 857; i++) {
        uint32_t *e = (uint32_t *)(b + 0x6c + 0x58 * i);
        e[0] = MII_MESH_AT; e[1] = MII_MESH; e[2] = sizeof mii_mesh_z;
        e[4 + 5] = 8;
        e[14] = 0x10; e[15] = 6;
    }
    memcpy(b + MII_MESH_AT, mii_mesh_z, sizeof mii_mesh_z);
}
static int mii_write(const char *dir, const char *name, int parts, size_t size) {
    char p[1280]; snprintf(p, sizeof p, "%s/%s", dir, name);
    uint8_t *b = calloc(1, size); FILE *f = fopen(p, "wb");
    for (int i = 0; b && i < parts; i++) { uint32_t page = 0x1000; memcpy(b + 0xc + 4 * i, &page, 4); memcpy(b + 0xc + 4 * parts + 4 * i, &page, 4); }
    if (b && parts == 12) mii_shapes(b);
    int ok = b && f && fwrite(b, 1, size, f) == size;
    if (f && fclose(f)) ok = 0;
    free(b);
    if (!ok) LOG("[RED] mii: cannot write the MiiModel stand-in %s", p);
    return ok;
}
int dm_mii_standin(const char *dir) {
    static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER; static int done;
    pthread_mutex_lock(&mu);
    if (done) { pthread_mutex_unlock(&mu); return done > 0; }
    char p[1024]; strlcpy(p, dir, sizeof p);
    for (char *s = p + 1; *s; s++) if (*s == '/') { *s = 0; mkdir(p, 0755); *s = '/'; }
    mkdir(p, 0755);
    static const char *tex[] = {"NXTextureLowLinear.dat", "NXTextureLowSRGB.dat", "NXTextureMidLinear.dat", "NXTextureMidSRGB.dat"}, *shape[] = {"ShapeMid.dat", "ShapeHigh.dat"};
    int ok = 1;
    for (int i = 0; i < 4; i++) ok &= mii_write(dir, tex[i], 11, MII_TEX_SIZE);
    for (int i = 0; i < 2; i++) ok &= mii_write(dir, shape[i], 12, MII_SHAPE_SIZE);
    LOG("mii: MiiModel system data is the host's stand-in (no textures, every shape one degenerate triangle: Mii heads draw nothing) in %s", dir);
    done = ok ? 1 : -1;
    pthread_mutex_unlock(&mu);
    return ok;
}

// ---------- MiiEdit library applet hooks ----------
__attribute__((weak)) int front_mii_applet(int mode, void *inout_charinfo) {
    (void)mode;
    (void)inout_charinfo;
    return -1;
}

static int mii_run_applet(int mode, mii_charinfo *inout) {
    const char *script = getenv("DM_TEST_MII_APPLET");
    if (script && *script) {
        if (strcmp(script, "cancel") == 0) return 0;
        if (mode == MII_APPLET_APPEND && strncmp(script, "append:", 7) == 0 && inout) {
            dm_mii_build_random(inout, 0, 2, script + 7);
            return 1;
        }
        if (mode == MII_APPLET_EDIT && strncmp(script, "edit:", 5) == 0 && inout) {
            mii_set_utf8_name(inout, script + 5);
            dm_mii_sanitize(inout);
            return 1;
        }
        if (mode == MII_APPLET_SHOW) return 1;
        return 0;
    }
    return front_mii_applet(mode, inout);
}

HLE_FORCE("_ZN2nn3mii9AppendMiiEPi", "MiiEdit applet; pick or create a Mii into the database", Result, h_mii_Append, int *index) {
    DM_APPLET("Mii editor");
    if (dm_mii_db_count() >= MII_DB_CAP) {
        LOG("mii: AppendMii refused (database full at %d Miis)", MII_DB_CAP);
        return MII_RES_CANCELED;
    }
    mii_charinfo work;
    dm_mii_build_random(&work, 2, -1, "Mii");
    int r = mii_run_applet(MII_APPLET_APPEND, &work);
    if (r <= 0) {
        LOG("mii: AppendMii %s", r == 0 ? "cancelled" : "headless/no window: cancelled");
        return MII_RES_CANCELED;
    }
    int idx = -1;
    if (!dm_mii_db_upsert(&work, 0, &idx)) {
        LOG("mii: AppendMii failed to persist into database");
        return MII_RES_CANCELED;
    }
    if (index) *index = idx;
    LOG("mii: AppendMii added/selected Mii at index %d", idx);
    return RES_OK;
}

HLE_FORCE("_ZN2nn3mii11ShowMiiEditEv", "MiiEdit applet; manage/create Miis", Result, h_mii_Edit, void) {
    DM_APPLET("Mii editor");
    mii_charinfo work;
    dm_mii_default_charinfo(&work);
    int r = mii_run_applet(MII_APPLET_SHOW, &work);
    if (r > 0) {
        int idx = -1;
        (void)dm_mii_db_upsert(&work, 0, &idx);
    }
    LOG("mii: ShowMiiEdit finished (status=%d)", r);
    return RES_OK;
}

HLE_FORCE("_ZN2nn3mii16EditAndUpdateMiiEPNS0_8CharInfoERKS1_", "MiiEdit applet; edit Mii and update database", Result, h_mii_EditUpdate, mii_charinfo *out, const mii_charinfo *in) {
    DM_APPLET("Mii editor");
    mii_charinfo work;
    if (in) work = *in;
    else dm_mii_default_charinfo(&work);
    dm_mii_sanitize(&work);
    int r = mii_run_applet(MII_APPLET_EDIT, &work);
    if (r > 0) {
        dm_mii_sanitize(&work);
        int idx = -1;
        (void)dm_mii_db_upsert(&work, 0, &idx);
    }
    if (out) *out = work;
    LOG("mii: EditAndUpdateMii %s", r > 0 ? "updated" : "kept unchanged");
    return RES_OK;
}
