// Shared NX 18 Mii database & CharInfo definitions used by dm/host/hle_mii.c, dm/host/hle_fs.c,
// dm/host/front_mac.m, dm/ios/Sources/front_ios.m, and dm/host/tests/t_mii.c.
#pragma once
#include <stddef.h>
#include <stdint.h>

enum {
    MII_DB_MAGIC = 0x314D584Eu, /* "NXM1" little-endian */
    MII_DB_VERSION = 1,
    MII_DB_CAP = 100,
    MII_APPLET_SHOW = 0,
    MII_APPLET_APPEND = 1,
    MII_APPLET_EDIT = 2,
};

typedef struct __attribute__((packed)) {
    uint8_t create_id[16];
    uint16_t nickname[11];
    uint8_t font_region, favorite_color, gender, height, build, type, region_move;
    uint8_t faceline_type, faceline_color, faceline_wrinkle, faceline_make;
    uint8_t hair_type, hair_color, hair_flip;
    uint8_t eye_type, eye_color, eye_scale, eye_aspect, eye_rotate, eye_x, eye_y;
    uint8_t eyebrow_type, eyebrow_color, eyebrow_scale, eyebrow_aspect, eyebrow_rotate, eyebrow_x, eyebrow_y;
    uint8_t nose_type, nose_scale, nose_y;
    uint8_t mouth_type, mouth_color, mouth_scale, mouth_aspect, mouth_y;
    uint8_t beard_color, beard_type, mustache_type, mustache_scale, mustache_y;
    uint8_t glass_type, glass_color, glass_scale, glass_y;
    uint8_t mole_type, mole_scale, mole_x, mole_y, reserved;
} mii_charinfo;
_Static_assert(sizeof(mii_charinfo) == 0x58, "nn::mii::CharInfo is 0x58 bytes");

#ifdef __cplusplus
extern "C" {
#endif

void dm_mii_sanitize(mii_charinfo *c);
void dm_mii_build_random(mii_charinfo *out, int gender, int favorite_color, const char *utf8_name);
int dm_mii_db_reload(void);
int dm_mii_db_count(void);
int dm_mii_db_primary_index(void);
int dm_mii_db_get(int index, mii_charinfo *out);
int dm_mii_db_upsert(const mii_charinfo *in, int make_primary, int *out_index);
int dm_mii_model_dir_valid(const char *dir);

#ifdef __cplusplus
}
#endif
