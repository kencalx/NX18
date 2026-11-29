// The PGO training build's explicit count write (pgo.c): a no-op in every other build
#pragma once
void dm_pgo_write(const char *why);
