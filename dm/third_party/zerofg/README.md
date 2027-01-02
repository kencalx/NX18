# ZeroFG 1.4.0

ZeroFG — frame generation for mobile GPUs
https://github.com/ZeroFGLabs/ZeroFG
Copyright 2026 hy300leosquizz and the ZeroFG contributors
Version: 1.4.0
Used under: Apache-2.0
Local changes: Cross-compiled prebuilt rc3 SPIR-V compute shaders to Metal 4.1 MSL via spirv-cross --msl --msl-version 30100, amalgamated into dm/gfx/msl/zerofg.metal and beam/ios/Sources/Console/BeamZeroFG.metal with per-stage C++ namespaces, and adapted zfg_fine_apple32 for Apple Silicon 32-lane SIMD-groups.

See `LICENSE` in this directory for the full Apache License 2.0 text.
