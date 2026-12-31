// Mii database, sanitizer, MiiEdit applet hooks, and MiiModel validation unit tests.
#include "../hle_mii.c"
#include <fcntl.h>
#include <unistd.h>

static uint64_t g_rng_state = 0x123456789ABCDEF0ull;
uint64_t dm_entropy64(void) {
    g_rng_state ^= g_rng_state << 13;
    g_rng_state ^= g_rng_state >> 7;
    g_rng_state ^= g_rng_state << 17;
    return g_rng_state;
}
void dm_applet_enter(const char *name) { (void)name; }
void dm_applet_leave(void) {}

static int checks, fails;
#define CHECK(c, s) do { checks++; int ok = !!(c); fails += !ok; printf("%s %s\n", ok ? "✓" : "✗", s); } while (0)

static int write_nxm1(const char *path, uint32_t magic, uint32_t ver, uint32_t count, uint32_t primary, const mii_charinfo *items, size_t n_items) {
    FILE *f = fopen(path, "wb");
    if (!f) return 0;
    uint32_t hdr[4] = { magic, ver, count, primary };
    int ok = fwrite(hdr, 4, 4, f) == 4;
    if (ok && n_items > 0) ok = fwrite(items, sizeof(mii_charinfo), n_items, f) == n_items;
    if (fclose(f) != 0) ok = 0;
    return ok;
}

static void make_named_mii(mii_charinfo *c, uint8_t tag, uint8_t fav, const char *name) {
    mii_default(c, tag & 1, -1);
    for (int i = 0; i < 16; i++) c->create_id[i] = (uint8_t)(0xA0 + tag + i);
    c->create_id[6] = (uint8_t)((c->create_id[6] & 0x0F) | 0x40);
    c->create_id[8] = (uint8_t)((c->create_id[8] & 0x3F) | 0x80);
    c->favorite_color = fav;
    memset(c->nickname, 0, sizeof c->nickname);
    for (size_t i = 0; name[i] && i < 10; i++) c->nickname[i] = (uint16_t)(unsigned char)name[i];
    dm_mii_sanitize(c);
}

static int make_valid_model_dir(const char *dir) {
    mkdir(dir, 0755);
    static const char *tex[] = {
        "NXTextureLowLinear.dat", "NXTextureLowSRGB.dat",
        "NXTextureMidLinear.dat", "NXTextureMidSRGB.dat"
    };
    static const char *shape[] = { "ShapeMid.dat", "ShapeHigh.dat" };
    char p[1024];
    for (int i = 0; i < 4; i++) {
        snprintf(p, sizeof p, "%s/%s", dir, tex[i]);
        size_t sz = MII_TEX_SIZE + 64;
        uint8_t *b = calloc(1, sz);
        uint32_t page = 0x1000;
        for (int k = 0; k < 11; k++) {
            memcpy(b + 0x0c + 4 * k, &page, 4);
            memcpy(b + 0x38 + 4 * k, &page, 4);
        }
        uint32_t off = MII_TEX_SIZE, inf = 64, sto = 16;
        uint16_t w = 64, h = 64;
        memcpy(b + 0x64 + 0, &off, 4);
        memcpy(b + 0x64 + 4, &inf, 4);
        memcpy(b + 0x64 + 8, &sto, 4);
        memcpy(b + 0x64 + 0x14, &w, 2);
        memcpy(b + 0x64 + 0x16, &h, 2);
        FILE *f = fopen(p, "wb");
        int ok = f && fwrite(b, 1, sz, f) == sz && fclose(f) == 0;
        free(b);
        if (!ok) return 0;
    }
    for (int i = 0; i < 2; i++) {
        snprintf(p, sizeof p, "%s/%s", dir, shape[i]);
        size_t sz = MII_SHAPE_SIZE + 128;
        uint8_t *b = calloc(1, sz);
        uint32_t page = 0x1000;
        for (int k = 0; k < 12; k++) {
            memcpy(b + 0x0c + 4 * k, &page, 4);
            memcpy(b + 0x3c + 4 * k, &page, 4);
        }
        // Faceline 0 is entry index 4 (after 4 beards)
        uint32_t *e = (uint32_t *)(b + 0x6c + 4 * 0x58);
        e[0] = MII_MESH_AT;
        e[1] = 0x100;
        e[2] = 64;
        FILE *f = fopen(p, "wb");
        int ok = f && fwrite(b, 1, sz, f) == sz && fclose(f) == 0;
        free(b);
        if (!ok) return 0;
    }
    return 1;
}

int main(void) {
    // 1. Sanitizer (Review Focus #1): all-zero and all-0xFF CharInfo bytes
    mii_charinfo zero = {0};
    dm_mii_sanitize(&zero);
    int zero_id_nonzero = 0;
    for (int i = 0; i < 16; i++) zero_id_nonzero |= zero.create_id[i];
    CHECK(zero_id_nonzero != 0 && (zero.create_id[6] & 0xF0) == 0x40 && (zero.create_id[8] & 0xC0) == 0x80,
          "sanitize: all-zero create_id repaired to valid non-zero UUID v4");
    CHECK(zero.nickname[0] == 'M' && zero.nickname[1] == 'i' && zero.nickname[2] == 'i' && zero.nickname[3] == 0,
          "sanitize: empty nickname defaults to 'Mii'");
    CHECK(zero.eyebrow_y == 3, "sanitize: eyebrow_y 0 clamped up to 3");
    CHECK(zero.type == 0 && zero.reserved == 0, "sanitize: type and reserved forced to 0");

    mii_charinfo maxb;
    memset(&maxb, 0xFF, sizeof maxb);
    maxb.nickname[0] = 0xD83D; // surrogate invalid in BMP
    maxb.nickname[1] = 'A';
    maxb.nickname[2] = 0;
    maxb.nickname[3] = 'Z';    // trailing garbage after NUL must be zeroed
    dm_mii_sanitize(&maxb);
    CHECK(maxb.eyebrow_y == 18 && maxb.hair_type == 131 && maxb.hair_color == 99 &&
          maxb.eye_type == 61 && maxb.mouth_type == 36 && maxb.glass_type == 19 &&
          maxb.faceline_color == 9 && maxb.favorite_color == 11 && maxb.height == 127 &&
          maxb.build == 127 && maxb.type == 0 && maxb.reserved == 0,
          "sanitize: 0xFF fields clamped to CharInfoRaw::Verify maxima");
    CHECK(maxb.nickname[0] == 'A' && maxb.nickname[1] == 0 && maxb.nickname[3] == 0 && maxb.nickname[10] == 0,
          "sanitize: surrogate dropped and nickname tail zero-padded");

    // 2. Empty / missing / corrupt NXM1 DB (Review Focus #2)
    unsetenv("DM_MII_DB");
    unsetenv("DM_TEST_MII_APPLET");
    uint8_t db_obj[64] = {0};
    CHECK(h_mii_Init(db_obj) == RES_OK, "Database::Initialize succeeds without DM_MII_DB");
    CHECK(h_mii_Count(db_obj, MII_SRC_DATABASE) == 0, "unset DM_MII_DB: database count is 0");
    CHECK(h_mii_Count(db_obj, MII_SRC_DEFAULT) == 6, "unset DM_MII_DB: default count is 6");
    CHECK(h_mii_Count(db_obj, MII_SRC_DATABASE | MII_SRC_DEFAULT) == 6, "unset DM_MII_DB: combined count is 6");

    char db_path[] = "/tmp/nx18_t_mii_db_XXXXXX";
    int fd = mkstemp(db_path);
    CHECK(fd >= 0, "created temp charinfo.db path");
    close(fd);
    setenv("DM_MII_DB", db_path, 1);

    // Bad magic
    CHECK(write_nxm1(db_path, 0xDEADBEEFu, 1, 0, 0, NULL, 0), "wrote bad-magic DB");
    CHECK(dm_mii_db_reload() == 0 && h_mii_Count(db_obj, MII_SRC_DATABASE) == 0, "bad magic rejected safely");

    // Truncated file (claims 2 entries, writes 1)
    mii_charinfo pair[2];
    make_named_mii(&pair[0], 1, 3, "Alpha");
    make_named_mii(&pair[1], 2, 7, "Primary");
    CHECK(write_nxm1(db_path, MII_DB_MAGIC, 1, 2, 0, pair, 1), "wrote truncated DB");
    CHECK(dm_mii_db_reload() == 0 && h_mii_Count(db_obj, MII_SRC_DATABASE) == 0, "truncated DB rejected safely");

    // Count > 100
    CHECK(write_nxm1(db_path, MII_DB_MAGIC, 1, 101, 0, NULL, 0), "wrote >100 DB");
    CHECK(dm_mii_db_reload() == 0 && h_mii_Count(db_obj, MII_SRC_DATABASE) == 0, "count > 100 rejected safely");

    // 3. Valid NXM1 DB + Primary Amiibo owner + Get / GetElement / GetIndex / UpdateLatest
    CHECK(write_nxm1(db_path, MII_DB_MAGIC, 1, 2, 1, pair, 2), "wrote valid 2-Mii DB (primary=1)");
    CHECK(dm_mii_db_reload() == 1, "valid NXM1 DB reloaded");
    CHECK(h_mii_Count(db_obj, MII_SRC_DATABASE) == 2, "DB count is 2");
    CHECK(h_mii_Count(db_obj, MII_SRC_DATABASE | MII_SRC_DEFAULT) == 8, "combined count is 8");

    uint8_t elem_buf[8 * (sizeof(mii_charinfo) + 4)];
    int got = 0;
    CHECK(h_mii_GetE(db_obj, &got, elem_buf, 8, MII_SRC_DATABASE | MII_SRC_DEFAULT) == RES_OK && got == 8,
          "GetElement returns 2 DB + 6 default Miis");
    uint32_t src0 = 99, src2 = 99;
    memcpy(&src0, elem_buf + sizeof(mii_charinfo), 4);
    memcpy(&src2, elem_buf + 2 * (sizeof(mii_charinfo) + 4) + sizeof(mii_charinfo), 4);
    CHECK(src0 == 0 && src2 == 1, "GetElement tags DB entries source=0 and default entries source=1");

    int idx = -99;
    CHECK(h_mii_Index(db_obj, &idx, &pair[1]) == RES_OK && idx == 1, "GetIndex finds Primary Mii at index 1");
    mii_charinfo missing;
    make_named_mii(&missing, 99, 1, "Ghost");
    CHECK(h_mii_Index(db_obj, &idx, &missing) == MII_RES_NOT_FOUND && idx == -1, "GetIndex returns NOT_FOUND for unknown Mii");

    mii_charinfo stale = pair[0];
    stale.favorite_color = 11;
    CHECK(h_mii_Latest(db_obj, &stale, MII_SRC_DATABASE) == RES_OK && stale.favorite_color == 3,
          "UpdateLatest refreshes stale CharInfo from DB");

    mii_charinfo amiibo_owner = {0};
    dm_mii_default_charinfo(&amiibo_owner);
    CHECK(memcmp(amiibo_owner.create_id, pair[1].create_id, 16) == 0 && amiibo_owner.nickname[0] == 'P',
          "dm_mii_default_charinfo returns Primary Mii for Amiibo owner");

    // 4. Applet hooks, IsUpdated, and 100-Mii cap (Review Focus #3)
    (void)h_mii_Updated(db_obj, MII_SRC_DATABASE); // clear baseline
    CHECK(h_mii_Updated(db_obj, MII_SRC_DATABASE) == 0, "IsUpdated is 0 before mutation");

    setenv("DM_TEST_MII_APPLET", "cancel", 1);
    int app_idx = -1;
    CHECK(h_mii_Append(&app_idx) == MII_RES_CANCELED, "AppendMii cancel returns MII_RES_CANCELED");

    setenv("DM_TEST_MII_APPLET", "append:Ken", 1);
    CHECK(h_mii_Append(&app_idx) == RES_OK && app_idx == 2, "AppendMii appends Ken at index 2");
    CHECK(h_mii_Updated(db_obj, MII_SRC_DATABASE) == 1, "IsUpdated flips to 1 after AppendMii");
    CHECK(h_mii_Updated(db_obj, MII_SRC_DATABASE) == 0, "IsUpdated clears after read");
    CHECK(h_mii_Count(db_obj, MII_SRC_DATABASE) == 3, "DB count is now 3");

    mii_charinfo edited = {0};
    setenv("DM_TEST_MII_APPLET", "edit:Updated", 1);
    CHECK(h_mii_EditUpdate(&edited, &pair[0]) == RES_OK && edited.nickname[0] == 'U' &&
          memcmp(edited.create_id, pair[0].create_id, 16) == 0,
          "EditAndUpdateMii updates nickname and preserves create_id");

    // Fill to 100 and verify IsFullDatabase + 101st AppendMii refusal
    for (int i = 3; i < 100; i++) {
        mii_charinfo m;
        make_named_mii(&m, (uint8_t)(i + 10), (uint8_t)(i % 12), "Filler");
        int oi = -1;
        if (!dm_mii_db_upsert(&m, 0, &oi)) break;
    }
    CHECK(h_mii_Count(db_obj, MII_SRC_DATABASE) == 100 && h_mii_Full(db_obj) == 1,
          "IsFullDatabase returns 1 at 100 entries");
    setenv("DM_TEST_MII_APPLET", "append:Overflow", 1);
    CHECK(h_mii_Append(&app_idx) == MII_RES_CANCELED && h_mii_Count(db_obj, MII_SRC_DATABASE) == 100,
          "101st AppendMii refused cleanly without corrupting 100 entries");

    // 5. MiiModel stand-in rejection vs real archive validation (Review Focus #2)
    char standin_dir[] = "/tmp/nx18_t_mii_standin_XXXXXX";
    CHECK(mkdtemp(standin_dir) != NULL, "created temp stand-in dir");
    CHECK(dm_mii_standin(standin_dir) == 1, "dm_mii_standin wrote 6 stand-in files");
    CHECK(dm_mii_model_dir_valid(standin_dir) == 0, "dm_mii_model_dir_valid rejects dm_mii_standin files");

    char valid_dir[] = "/tmp/nx18_t_mii_valid_XXXXXX";
    CHECK(mkdtemp(valid_dir) != NULL && make_valid_model_dir(valid_dir), "created synthetic valid MiiModel dir");
    CHECK(dm_mii_model_dir_valid(valid_dir) == 1, "dm_mii_model_dir_valid accepts valid non-stand-in MiiModel dir");

    unlink(db_path);
    printf("t_mii: %d/%d checks passed\n", checks - fails, checks);
    return fails ? 1 : 0;
}
