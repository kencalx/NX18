#!/usr/bin/env python3
"""The devices NX 18's iOS app is built for, one build each (X2.0 plan C9): every place that compiles or packs the app reads its device here.

iphone (the default): the Apple A20 build, -mcpu=apple-a20, as every build before C9 (the iPhone 18 family and the iPhone Duo; the iPad mini 8 has an A20 too, so the
  app keeps the iPad family, TARGETED_DEVICE_FAMILY "1,2"). The A20 target lets the compiler use instructions an M3 or M4 does not have (CSSC's smax / umin / abs / cnt
  / ctz on general registers), so an iPad with an M chip stops with SIGILL in this build.
ipad: the build for iPads with an M3 or later, -mcpu=apple-m3 for every compiled piece (the app's C, Objective-C and assembly, the host and its libraries; the game's
  rewritten code is the rewriter's own words, no compiler target), TARGETED_DEVICE_FAMILY 2, and its pipeline archive for the M3, M4 and M5 GPUs (applegpu_g15g,
  g16g, g17g: the base chips iPads carry) and the A20 Pro's (g19p: the iPad mini 8, iPad19,1 / 19,2, which takes the iPad build in Beam). nvn_mtl.m pso_bundle_file opens
  only the file named after its own GPU (<MTLDevice.architecture.name>.mtl4a); a GPU the build has no archive for (a later iPad's, such as an M6) starts all the same and
  builds its pipeline bases on its first start ("pipeline archive bundled with the app: none for this GPU" in its log). --gpu (DM_PSO_GPUS) narrows it to one iPad's GPU:
  NX 18 Beam passes the connected iPad's when it installs (beam/Sources/Model/IPadGPU.swift), pso_offline.py then leaves only that archive in pso/bundle-ipad.
Each build's outputs have their own names (suffix): the IPA <name>-iPad.ipa, and in the work folder pkg-ipad, xcode-dd-ipad, pso/bundle-ipad and the prepared
Xcode project xcode-ipad, so building one never overwrites or rebuilds the other's. Info.plist names the device (DMDevice).
Usage: devices.py xcconfig <device>   the Gen/dm.xcconfig lines (build_ipa.sh, build_smoke.py)
       devices.py get <device> <key>   one value (cpu, family, gpus, suffix, ipa_suffix, name)
       devices.py ipa <device> <name>  the IPA's file name for the device (Game.ipa, Game-iPad.ipa)
       devices.py list                 the devices, the default first"""
import sys

DEFAULT = 'iphone'
DEVICES = {
    'iphone': {'cpu': 'apple-a20', 'family': '1,2', 'gpus': 'g19p', 'suffix': '', 'ipa_suffix': '', 'name': 'iPhone'},
    'ipad': {'cpu': 'apple-m3', 'family': '2', 'gpus': 'g15g,g16g,g17g,g19p', 'suffix': '-ipad', 'ipa_suffix': '-iPad', 'name': 'iPad'},
}


def device(name):
    """The device's settings; a ValueError names the choices for any other name (empty or None: the default)"""
    d = DEVICES.get(name or DEFAULT)
    if d is None: raise ValueError(f'the device must be one of {", ".join(DEVICES)}: {name}')
    return d


def xcconfig(name):
    """The project-level settings the target's OTHER_CFLAGS -mcpu=$(DM_CPU) and TARGETED_DEVICE_FAMILY $(DM_DEVICE_FAMILY) read (dm/ios/project.yml)"""
    d = device(name)
    return f'DM_CPU = {d["cpu"]}\nDM_DEVICE_FAMILY = {d["family"]}\n'


def ipa_name(ipa, name):
    """The IPA's file name for the device: Game.ipa stays Game.ipa for the iPhone, Game-iPad.ipa for the iPad"""
    s = device(name)['ipa_suffix']
    return ipa[:-4] + s + '.ipa' if s and ipa.endswith('.ipa') else ipa + s


def main(argv):
    try:
        if argv[:1] == ['xcconfig'] and len(argv) == 2: sys.stdout.write(xcconfig(argv[1]))
        elif argv[:1] == ['get'] and len(argv) == 3: print(device(argv[1])[argv[2]])
        elif argv[:1] == ['ipa'] and len(argv) == 3: print(ipa_name(argv[2], argv[1]))
        elif argv == ['list']: print(' '.join(DEVICES))
        else: sys.exit((__doc__ or '').split('Usage: ', 1)[-1])
    except (ValueError, KeyError) as e: sys.exit(f'devices.py: {e}')


if __name__ == '__main__': main(sys.argv[1:])
