// Exposes the C half of the libretro frontend to Swift.
#include "TexelHardwareRender.h"
#include "TexelJITProbe.h"
#include "libretro.h"
#include "vita_crypto.h"
#include "n3ds_crypto.h"
#include "nsz_convert.h"

int texel_extract_archive(const char *source, const char *kind, const char *folder, const char *password, char **error);
