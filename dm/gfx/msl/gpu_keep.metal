// The GPU clock keeper's spin (nvn_gpu_keep.inc gk_spin_once; the Mac's only, ported from NXNative e227582a5): one threadgroup of 32 threads, each a dependent chain of n fused
// multiply-adds, about 0.8 ms at the top clock for the keeper's n (GK_SPIN). The count comes from a buffer, so the compiler cannot fold the chain, and the result is written only
// for a value the chain never reaches: the kernel keeps the GPU busy and leaves its buffer as it is.
#include <metal_stdlib>
using namespace metal;
kernel void dm_keep(device float *o [[buffer(0)]], constant uint &n [[buffer(1)]], uint t [[thread_position_in_grid]]) {
  float x = t;
  for (uint i = 0; i < n; i++) x = fma(x, 1.0000001f, 0.5f);
  if (x == 12345.f) o[t] = x; }
