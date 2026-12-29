// CPython C-API binding for ARM64 Capstone 5.0.9 (_nx18_capstone).
#pragma once

#ifdef __cplusplus
extern "C" {
#endif

// Register `_nx18_capstone` with PyImport_AppendInittab before Py_InitializeFromConfig.
int nx18_capstone_register_inittab(void);

#ifdef __cplusplus
}
#endif
