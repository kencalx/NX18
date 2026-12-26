# The single compile standard for the iOS shader packaging chain: MSL from any source (PC chain / constant patches / in future, the Switch original translated via Ryujinx) → iphoneos metallib.
# Compile parameters are defined only once, here; the chain.metal record in the reflection json is generated from the same parameters, record == actual.
import os, subprocess, sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '../../gfx/tools')); import dmsh_pch   # the precompiled header, which changes no output (so RECORD does not name it)
# -fmetal-math-mode=relaxed: keep fast math's reassociation / contraction, but forbid assuming there are no NaN / Inf. The translated shaders reproduce Maxwell's NaN semantics with isnan selects (8337 / 12809 use them),
# and the default fast mode lets each GPU's backend compiler treat them as always false; on the A20 Pro the opening course's odd frames had 727k NaN pixels in the main image (a few dozen with the same AIR on the M4 Pro), which became the black band / black-edged glow
# -fpreserve-invariance: [[invariant]] position outputs only agree across shaders with this flag (as dmsh_build.py's MAC_METAL: a depth pre-pass followed by a less-or-equal G-buffer)
# -O1: -O2's switch folding leaves a control-flow graph Apple's GPU backend can only lower slowly into very large code (as dmsh_build.py's MAC_METAL)
METAL = ['xcrun', '-sdk', 'iphoneos', 'metal', '-c', '-O1', '-mios-version-min=27.2', '-std=metal4.1', '-fmetal-math-mode=relaxed', '-fpreserve-invariance', '-fwrapv']   # -fwrapv: see dmsh_build.py MAC_METAL
METALLIB = ['xcrun', '-sdk', 'iphoneos', 'metallib']
RECORD = ' '.join(METAL) + '; ' + ' '.join(METALLIB)                                # Written into json chain.metal
DEPTH = ['-fbracket-depth=1024']   # more nested brackets than the front end's 256 (as dmsh_build.py's METAL_DEPTH): no output changes with it, so RECORD does not name it

# Resolve tool paths and SDK sysroot once at import (matching dmsh_build.py MAC_RUN/MAC_LINK),
# eliminating two xcrun launches per shader compile (~100k-200k spawns on a large game).
# Falls back to xcrun invocations on platforms where xcrun is absent (e.g. Linux CI).
_IOS_RUN = None
_IOS_LINK = None


def _resolve_ios_tools():
    global _IOS_RUN, _IOS_LINK
    if _IOS_RUN is not None and _IOS_LINK is not None:
        return _IOS_RUN, _IOS_LINK
    if sys.platform == 'darwin':
        try:
            def _xcrun(*args):
                return subprocess.run(['xcrun', '-sdk', 'iphoneos', *args], capture_output=True, text=True, check=True).stdout.strip()
            metal_bin = _xcrun('-f', 'metal')
            sdk_path = _xcrun('--show-sdk-path')
            link_bin = _xcrun('-f', 'metallib')
            _IOS_RUN = [metal_bin, '-isysroot', sdk_path, *METAL[4:]]
            _IOS_LINK = [link_bin]
            return _IOS_RUN, _IOS_LINK
        except (OSError, subprocess.CalledProcessError):
            pass
    _IOS_RUN, _IOS_LINK = METAL, METALLIB
    return _IOS_RUN, _IOS_LINK


def compile(msl, air, lib, msl_bytes=None):
    run_cmd, link_cmd = _resolve_ios_tools()
    dmsh_pch.compile(run_cmd + DEPTH, msl, air, msl_bytes=msl_bytes)
    subprocess.run([*link_cmd, air, '-o', lib], check=True)
