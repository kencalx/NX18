#!/bin/bash
# Build one unsigned all-in-one IPA: the rewritten modules compiled into the executable, iOS shader libraries at DmIOS.app/msl, and the game files (RomFS) at DmIOS.app/romfs.
# In IPA mode Xcode skips the large resource copy; tools/pack_ipa.py packs the shader libraries, add-on content and RomFS straight from where they are (no Payload/ copy, nothing through the home disk).
# In --prepare-xcode mode the generated project copies those resources before Xcode signs it with the team the user selects. IPA mode signs only the executable ad-hoc to carry entitlements; this script never installs anything.
# Prerequisites: the rewriter (patched directory) and the iOS shader build (IOSOUT) have been run as in docs/building.md; Xcode and xcodegen are installed.
# Usage: dm/ios/tools/build_ipa.sh [output.ipa | --prepare-xcode]; --prepare-xcode generates the project without building, signing or packing.
#   Environment: GAME=game profile (dm/games/<base game title ID>, or one in DM_GAMES_DIR; required), W=the game's work folder (required: <NSP folder>/<title ID>-work, never the home folder), PATCHED / ROMFS / MSL_IOS can each be overridden
#   DM_COPY_ROMFS=NO leaves the game files (RomFS) out of the IPA, as it does for the Xcode build phase: the package then stays small (a large game's full package can exceed what iOS extracts), and the app takes the files from Documents/romfs.img (scripts/push_romfs.sh); default: they are packed
#   DM_SHADER_FILES=1 packs an NVN game's shader library as its separate files, msl/b-<chain>/, not as the one file b-<chain>.img, for install tools that cannot copy a large file (AltServer; pack_ipa.py --shader-files); default: off
#   DM_PROFILE_SEED=<folder> (the NSP script's --profile-seed, NX 18 Beam's IPA for other install tools) is the player's NX 18 Profile: a folder holding profile.stamp is packed as DmIOS.app/NX18ProfileSeed, which the app
#   takes on its first start or when it is newer (NX18Profile.applySeed); the Xcode route copies it in stage_resources.sh. Without one the IPA has none
#   DM_CONTROLS_SEED=<folder> (the NSP script's --controls-seed) is the player's controls for all their games, the same way: a folder holding controls.txt is packed as DmIOS.app/NX18ControlsSeed (NX18Controls.applySeed)
#   DM_GAME_CONTROLS_SEED=<folder> (the NSP script's --game-controls-seed) is this game's own controls from Beam's game page: a folder holding touch_layout.txt or controls.txt is packed as
#   DmIOS.app/NX18GameControlsSeed (NX18TouchLayout.applySeed, NX18Controls.applyGameSeed)
#   DM_ENTITLEMENTS=<plist> is the unsigned IPA's entitlements, signed ad-hoc into the executable (default: Increased Memory Limit and Extended Virtual Addressing, which need a paid developer account; an empty string = none)
#   AOC=add-on content directory (default $W/data/aoc; when it exists it goes to DmIOS.app/aoc/<index>/; an empty string = none), GFXAPI=nvn (the default; NX 18 renders NVN games only, and another value stops the build)
#   The app name is the game name in the base NSP's control data ($W/data/v0/control.nacp, else the one next to the RomFS), the app version is the display version in the packed game's control data (the one next to the RomFS:
#   nx_extract saves the update's there when an update is packed, else the base game's), the bundle ID is org.nx18.<base game title ID in lowercase> (DM_DISPLAY_NAME / DM_APP_VERSION / DM_BUNDLE_ID override them);
#   CONTROL=<control.nacp> is the file whose languages the launcher's settings offer (the NSP script's languages_control; default: the packed game's control data as above);
#   DM_METAL_CAPTURE=1 makes a development build that can write GPU frame captures (MetalCaptureEnabled in Info.plist, for the host's DM_GPU_CAPTURE switch);
#   DM_SHOW_FPS=1 turns the frame-rate counter on (DMShowFPS in Info.plist; DM_SHOW_FPS in the app's Documents/env.txt overrides it on the phone);
#   DM_LANG=<language code> is the game language (DMLanguage in Info.plist, default en-US; DM_LANG in the app's Documents/env.txt overrides it on the phone);
#   DM_ART=<image> is the launcher's key art (dm/art.jpg in the app: a JPEG as it is, the NSP script's being at most 1920 a side; a PNG converted with sips, longest side at most 1920), DM_ABOUT=<about.json> its "About this game" text (dm/about.json), DM_MANUAL=<file.pdf> the game's manual (dm/manual.pdf);
#   DM_LOGO=<image> is the game's logo, which the launcher shows in place of its name (dm/logo.png: a PNG as it is, the NSP script's being at most 1200 a side; a WebP converted with sips to a PNG keeping its alpha, longest side at most 1200);
#   the NSP script settles them once per app (scripts/game_art.py, <build folder>/art/), so they go in once, not per program; each is optional (without art the launcher blurs the app icon)
#   DM_UI_FONT=<file.ttf | .otf | .ttc> is the NX 18 UI font, the player's own (the NSP script's --ui-font / UI_FONT): dm/uifont/ui.<ext> in the app, DMUIFontFile in Info.plist, and DM_UI_FONT_NAME=<its PostScript name>
#   DMUIFontName (dm/host/ui_font.h registers it at launch; every NX 18 text takes it). Without it the app has no dm/uifont (one an earlier build left in DerivedData is removed) and draws with the system font
#   both are also the launcher's defaults (dm/launcher.json from dm/games/settings.py; the player's choice there wins over them, Documents/env.txt over the choice);
#   the IPA name, code modules, RomFS marker and shader tables come from the game profile
#   DM_DEVICE=iphone | ipad is the device the app is built for (tools/devices.py; the NSP script's --device): iphone (the default) is the A20 build, as always; ipad the build for iPads with an
#   M3 or later: -mcpu=apple-m3 and the iPad family only (DM_CPU / DM_DEVICE_FAMILY in Gen/dm.xcconfig), the M3 / M4 / M5 GPUs' pipeline archive unless DM_PSO_GPUS names others, DMDevice ipad
#   in Info.plist, the IPA <name>-iPad.ipa, and its own pkg-ipad, xcode-dd-ipad, pso/bundle-ipad and Xcode project folder (xcode-ipad), so either build leaves the other's as it is. The project's
#   "Check the CPU target" phase stops an iPad build that holds an instruction the M3 lacks (tools/cpu_scan.py)
#   PROGRAMS_TSV=<file> (the NSP script, a multi-program application: Super Mario 3D All-Stars): one app holding several programs, one row each, "<index>\t<profile>\t<patched>\t<RomFS>\t<iOS shaders>\t<graphics API>",
#   program 0's being GAME / PATCHED / ROMFS / MSL_IOS / GFXAPI (the app's name, version, icon and identity are its). Each program's modules go in sections tagged p<N> (gen_embed.py --tag),
#   its tables and launcher settings in dm/p<N>/, its RomFS and offline HTML pages in p<N>/, its shader libraries in msl/p<N>/, and the host is built over a table of their profiles
#   (game.py header_multi, the first program's profile lists them); main.m picks the program the last oe::ExecuteProgram recorded (Documents/program.bin). With --prepare-xcode the project's build phase copies them so (stage_resources.sh)
set -u
cd "$(dirname "$0")/.." || exit 1
IOS_SOURCE=$PWD; IOS=$PWD; DM=$(cd .. && pwd)
STAGE=; OUT_APP=; O=
cleanup_tmp() {
  local rc=$?
  if [ -n "${IOS:-}" ]; then
    rm -f "$IOS/Gen/Info.plist.tmp" "$IOS/Gen/dm.xcconfig.new" "$IOS/Gen/embed.S.new" "$IOS/Gen/DmIOS.entitlements.new"
  fi
  if [ -n "${STAGE:-}" ] && [ -e "$STAGE" ]; then rm -rf "$STAGE"; fi
  if [ -n "${OUT_APP:-}" ] && [ -e "${OUT_APP}.old-$$" ] && [ -e "$OUT_APP" ]; then rm -rf "${OUT_APP}.old-$$"; fi
  if [ -n "${O:-}" ]; then
    rm -f "$O/DmIOS.entitlements" "$O/romfs.id" "$O/pso_offline.log"
    if [ "$rc" = 0 ]; then rm -f "$O/build.log"; fi
  fi
}
trap cleanup_tmp EXIT
t() { echo "[$(date +%T)] $*"; }; die() { t "FAIL: $*"; exit 1; }
[ -n "${GAME:-}" ] || die "GAME is not set: GAME=<base game title ID> $0; profiles: $(python3 "$DM/games/game.py" list | awk -F'\t' '{printf "%s (%s)  ", $1, $3}')"
export GAME; GD=$(python3 "$DM/games/game.py" dir "$GAME") || die "no game profile $GAME"   # dm/games/<id>, or a profile in DM_GAMES_DIR (the NSP script's provisional one); the make that gen_build.py runs uses the same GAME
gp() { python3 "$DM/games/game.py" "$GAME" "$1" || die "game profile $GD: $1"; }   # read a key of the game profile
[ -f "$GD/game.tsv" ] || die "no game profile $GD/game.tsv"
[ -n "${W:-}" ] || die "W is not set: W=<NSP folder>/$GAME-work (the game's work folder) $0"
DM_DEVICE=${DM_DEVICE:-iphone}; export DM_DEVICE
dev() { python3 "$IOS_SOURCE/tools/devices.py" get "$DM_DEVICE" "$1"; }   # one of the device's settings (devices.py)
dev cpu > /dev/null 2>&1 || die "DM_DEVICE=$DM_DEVICE: it must be $(python3 "$IOS_SOURCE/tools/devices.py" list | sed 's/ / or /g')"
DSFX=$(dev suffix)   # the device's own folders and names: empty for the iPhone, -ipad for the iPad
PKG=$(gp package)
if [ -z "${ROMFS:-}" ] && [ -f "$W/data/$PKG/RomFS.img" ]; then ROMFS=$W/data/$PKG/RomFS.img; fi
PATCHED=${PATCHED:-$W/build/patched_$PKG}; ROMFS=${ROMFS:-$W/data/$PKG/RomFS}; ROMFS_DATA_DIR=${ROMFS_DATA_DIR:-$(dirname "$ROMFS")}; MSL_IOS=${MSL_IOS:-$W/build/ios/dmsh_b}; AOC=${AOC-$W/data/aoc}
PREPARE_XCODE=NO; OUT_APP=
if [ "${1:-}" = --prepare-xcode ]; then PREPARE_XCODE=YES
elif [ "${1:-}" = --out-app ]; then
  [ -n "${2:-}" ] || die "--out-app needs a .app path"
  case "$2" in *.app) OUT_APP=$2 ;; *) die "--out-app must end in .app: $2" ;; esac
fi
OUT_IPA=${1:-$(dirname "$W")/$(python3 "$IOS_SOURCE/tools/devices.py" ipa "$DM_DEVICE" "$(gp ipa)")}; O=$W/build/ios/pkg$DSFX; DD=$O/dd
write_if_changed() { if [ -f "$2" ] && cmp -s "$1" "$2"; then rm -f "$1"; else mv "$1" "$2"; fi; }
XCODE_DD=${DM_XCODE_DERIVED_DATA:-$W/build/ios/xcode-dd$DSFX}
MARKER=$(gp romfs_marker)
NACP=$W/data/v0/control.nacp; [ -f "$NACP" ] || NACP=$ROMFS_DATA_DIR/control.nacp
[ -n "${DM_DISPLAY_NAME:-}" ] || DM_DISPLAY_NAME=$(python3 "$DM/tools/nacp.py" "$NACP") || die "no game name in $NACP (re-extract with nx_extract, or set DM_DISPLAY_NAME)"
VNACP=$ROMFS_DATA_DIR/control.nacp; [ -f "$VNACP" ] || VNACP=$W/data/v0/control.nacp
[ -n "${DM_APP_VERSION:-}" ] || DM_APP_VERSION=$(python3 "$DM/tools/nacp.py" --version "$VNACP") || { t "no display version in $VNACP: the app version is 1.0"; DM_APP_VERSION=1.0; }
VNACP=${CONTROL:-$VNACP}   # from here on, the file that lists the game's languages for the launcher's settings
export LC_ALL=C DM_BUNDLE_ID=${DM_BUNDLE_ID:-org.nx18.$(echo "$GAME" | tr 'A-Z' 'a-z')} DM_TITLE_ID=$(echo "$GAME" | tr 'a-z' 'A-Z') DM_DISPLAY_NAME DM_APP_VERSION DM_APP_CATEGORY=$(gp app_category) DM_TEAM_ID=${DM_TEAM_ID:-0000000000}   # placeholder identity: unsigned, the install tool replaces it
if [ "${DM_SHOW_FPS:-0}" = 1 ]; then export DM_SHOW_FPS=YES; else export DM_SHOW_FPS=NO; fi
export DM_LANG=${DM_LANG:-en-US}
if [ "$PREPARE_XCODE" = YES ]; then
  IOS=${DM_XCODE_PROJECT_DIR:-$W/xcode$DSFX}
  mkdir -p "$IOS" || die "mkdir $IOS"
  IOS=$(cd "$IOS" && pwd)
  [ "$IOS" != "$IOS_SOURCE" ] || die "the per-game Xcode project must be outside dm/ios"
  # Source links follow repository edits; generated files and build products belong to this game only. Linked again each time: a project prepared from another checkout (a removed worktree) follows this one
  for item in Sources tools; do ln -sfn "$IOS_SOURCE/$item" "$IOS/$item" || die "link $item"; done
  cp "$IOS_SOURCE/project.yml" "$IOS/project.yml" || die "copy project template"
  cd "$IOS" || die "cd $IOS"
  DM_SCHEME_NAME="$(echo "$DM_DISPLAY_NAME" | tr '/:' '__') ($GAME)"   # the scheme file is named after it
  # the iPad build's project sits beside the iPhone build's in the same workspace: its scheme says so, so the one picked in Xcode for an iPad is never the A20 build
  [ -z "$DSFX" ] || DM_SCHEME_NAME="$DM_SCHEME_NAME for $(dev name)"

else DM_SCHEME_NAME=DmIOS; fi
export DM_SCHEME_NAME
# An NVN game's libraries are the folder b-$V or the one file b-$V.img beside its name (dm/tools/shader_lib.py), read in place: whether they hold a shader, one of their files, the path to what is there
lib_has() { python3 "$DM/tools/shader_lib.py" has "$1" 2> /dev/null; }
lib_cat() { python3 "$DM/tools/shader_lib.py" cat "$1" "$2" 2> /dev/null; }
lib_path() { python3 "$DM/tools/shader_lib.py" path "$1"; }
# The checks of one program's inputs (GAME, GD, PATCHED, ROMFS, MSL_IOS, GFXAPI, MODS, MARKER as set): every program of a game of several programs passes them
check_program() {
[ -f "$PATCHED/main.fixups.tsv" ] || die "no rewritten main in $PATCHED (run dm/tools/patch_nso.py first)"
MODS=$(python3 "$DM/games/game.py" modules "$GAME" "$PATCHED") || die "game profile $GD: modules"   # main's build row, as the host picks them: a version may lack a module another has
for f in $MODS; do [ -f "$PATCHED/$f.patched.bin" ] && [ -f "$PATCHED/$f.fixups.tsv" ] || die "no rewritten module $PATCHED/$f (run dm/tools/patch_nso.py first)"; done
python3 "$DM/tools/romfs.py" "$ROMFS" "$MARKER" || die "no RomFS at $ROMFS (missing $MARKER)"
V=${V:-$(sed -n 's/^#define DMSH_CHAIN "\(.*\)"/\1/p' "$DM/gfx/nvn/dmsh_chain.h")}   # the chain version the host is compiled with, one for every game
# NX 18 is Metal 4 only and renders NVN games only: the OpenGL and Vulkan layers were removed (git 989e75d4; last present at 93c34371). GFXAPI is what the NSP script detected (nvn when unset)
GFXAPI=${GFXAPI:-nvn}
[ "$GFXAPI" = nvn ] || die "$(gp name) renders with $([ "$GFXAPI" = vulkan ] && echo Vulkan || echo OpenGL); NX 18 supports NVN games only"
[ -n "$V" ] && lib_has "$MSL_IOS/b-$V" || die "no iOS shader libraries $MSL_IOS/b-$V (IOSOUT=$MSL_IOS dmsh_build.py ...)"
  # One chain version serves every game and every state of a profile's tables: the libraries' stamp (b-$V/inputs.tsv, written by a full dmsh_build.py run) must name this game and the
  # digest of its profile's current inputs, and c1_full.tsv (not in the repository: the same build makes it, and cb_extent.tsv, from its Mac outputs) must name that digest, or the host ignores it
  IN=$(DM_GAME="$GAME" python3 "$DM/gfx/tools/dmsh_chain.py" --inputs) || die "dmsh_chain.py --inputs (game profile $GD)"
  STAMP=$(lib_cat "$MSL_IOS/b-$V" inputs.tsv)
  printf '%s\n' "$STAMP" | grep -qxF "$(printf 'game\t%s' "$GAME")" && printf '%s\n' "$STAMP" | grep -qxF "$(printf 'inputs\t%s' "$IN")" ||
    die "the iOS shader libraries $MSL_IOS/b-$V are not a full build from this profile's current tables (inputs $IN; their stamp: $([ -n "$STAMP" ] && printf '%s\n' "$STAMP" | grep -v '^#' | tr '\n\t' '  ' || echo none)): build them again (IOSOUT=$MSL_IOS dmsh_build.py ...)"
  head -1 "$GD/c1_full.tsv" 2> /dev/null | grep -Eq "^# chain b-$V inputs $IN( |$)" || die "$GD/c1_full.tsv is missing or not made from these libraries (chain $V, inputs $IN): a full dmsh_build.py run makes it and cb_extent.tsv"
}
check_program
P0=$GAME; P0_PATCHED=$PATCHED; P0_ROMFS=$ROMFS; P0_DATA_DIR=$ROMFS_DATA_DIR; P0_MSL=$MSL_IOS; P0_GFX=$GFXAPI; P0_INSTALLED_LANGS=${DM_INSTALLED_LANGS:-}
prog_rows() { grep -v '^#' "$PROGRAMS_TSV" | grep -v '^$'; }   # index, profile, patched, RomFS, iOS shaders, graphics API[, data dir, installed languages]
prog_set() {   # the globals of one row's program
  PROG_INSTALLED_LANGS=
  IFS=$'\t' read -r PN GAME PATCHED ROMFS MSL_IOS GFXAPI ROMFS_DATA_DIR PROG_INSTALLED_LANGS <<< "$1"; export GAME
  [ -n "${ROMFS_DATA_DIR:-}" ] || ROMFS_DATA_DIR=$(dirname "$ROMFS")
  GD=$(python3 "$DM/games/game.py" dir "$GAME") || die "no game profile $GAME"; MODS=$(gp modules); MARKER=$(gp romfs_marker)
  MSLDIR=b-$V
}
prog_back() { GAME=$P0; export GAME; GD=$(python3 "$DM/games/game.py" dir "$GAME"); PATCHED=$P0_PATCHED; ROMFS=$P0_ROMFS; ROMFS_DATA_DIR=$P0_DATA_DIR; MSL_IOS=$P0_MSL; GFXAPI=$P0_GFX; PROG_INSTALLED_LANGS=$P0_INSTALLED_LANGS; MODS=$(gp modules); MARKER=$(gp romfs_marker); }
if [ -n "${PROGRAMS_TSV:-}" ]; then
  [ -f "$PROGRAMS_TSV" ] || die "no PROGRAMS_TSV $PROGRAMS_TSV"
  while IFS= read -r row; do prog_set "$row"; t "program $PN: $GAME ($(gp name)), $GFXAPI"; check_program; done < <(prog_rows)
  prog_back
fi

t "app: $DM_DISPLAY_NAME $DM_APP_VERSION ($DM_BUNDLE_ID), language $DM_LANG$([ $DM_SHOW_FPS = YES ] && echo ', frame-rate counter on')"
t "device: $(dev name) ($(dev cpu), device family $(dev family))"
t "generate Gen/ (host sources, embedded modules, tables)"
rm -rf Gen/dm && mkdir -p Gen/dm || die "mkdir Gen/dm"
XCC=Gen/dm.xcconfig.new
python3 tools/gen_build.py "$DM/host" Gen > "$XCC" || die "gen_build"
python3 tools/devices.py xcconfig "$DM_DEVICE" >> "$XCC" || die "devices.py xcconfig"   # DM_CPU and DM_DEVICE_FAMILY, which project.yml's -mcpu and TARGETED_DEVICE_FAMILY read
# NX18_DEV, the owner's developer switch (dm/tools/nx18_dev.py, docs/development.md): the app is compiled with DM_DEV_BUILD=1, so a player build (DM_PLAYER_BUILD=1) takes
# env.txt's DM_NVN_* and DM_SLOWFRAME lines too (player_env.h) and the app's log names a developer build. Off: Gen/dm.xcconfig as before
if NX18_DEV_SOURCE=$(python3 "$DM/tools/nx18_dev.py"); then
  echo 'GCC_PREPROCESSOR_DEFINITIONS = $(inherited) DM_DEV_BUILD=1' >> "${XCC:-Gen/dm.xcconfig}"
  t "[RED] NX18_DEV is on ($NX18_DEV_SOURCE): a developer build (DM_DEV_BUILD=1), not for players"
fi
if [ -n "${PROGRAMS_TSV:-}" ]; then   # each program's modules under its tag (the host is built over a table of the programs' profiles: the first program's profile lists them, game.py header_multi)
  F=; : > Gen/embed.S.new
  while IFS= read -r row; do prog_set "$row"
    J=(); [ -f "$ROMFS_DATA_DIR/jit/jit.img" ] && J=(--jit "$ROMFS_DATA_DIR/jit/jit.img")   # the nn::jit image (dm/tools/jit_capture.py), beside the extracted RomFS
    F="$F $(python3 tools/gen_embed.py --tag "p$PN" ${J[@]+"${J[@]}"} "$PATCHED" "Gen/embed_p$PN.S" $MODS)" || die "gen_embed (program $PN)"
    cat "Gen/embed_p$PN.S" >> Gen/embed.S.new && rm "Gen/embed_p$PN.S"
  done < <(prog_rows); prog_back
else J=(); [ -f "$ROMFS_DATA_DIR/jit/jit.img" ] && J=(--jit "$ROMFS_DATA_DIR/jit/jit.img")
  F=$(python3 tools/gen_embed.py ${J[@]+"${J[@]}"} "$PATCHED" Gen/embed.S.new $MODS) || die "gen_embed"; fi
write_if_changed Gen/embed.S.new Gen/embed.S
echo "OTHER_LDFLAGS = \$(inherited) \$(DM_FRAMEWORKS) $F" >> "$XCC"
# One program's tables into TD: the rewriter's, the shader tables and the launcher's settings
program_tables() {
cp "$PATCHED"/*.fixups.tsv "$PATCHED"/*.gates.tsv "$PATCHED"/*.cuts.tsv "$PATCHED"/*.obs.tsv $TD/ || die "copy rewriter tables"
for gbin in "$PATCHED"/*.gates.bin; do if [ -f "$gbin" ]; then cp "$gbin" "$TD/" || die "copy gates.bin"; fi; done
if [ -f "$PATCHED/nro.tsv" ]; then cp "$PATCHED/nro.tsv" $TD/ || die "copy the NRO table"; fi   # the NRO modules the game loads with nn::ro (hle_ro.c), embedded by gen_embed.py
cp "$GD/shader_map.tsv" "$GD/c1_full.tsv" $TD/ || die "copy shader tables"
# A profile may have no recorded prewarm seeds yet (upstream NXNative 0c1346416: Pokopia). The host also reads the device's own list
if [ -f "$GD/pso_manifest.tsv" ]; then cp "$GD/pso_manifest.tsv" $TD/ || die "copy pso_manifest.tsv"
elif [ -f "$GD/pso_manifest.tsv.gz" ]; then gzip -dc "$GD/pso_manifest.tsv.gz" > "$TD/pso_manifest.tsv" || die "unpack pso_manifest.tsv.gz"
else t "no $GD/pso_manifest.tsv: no bundled prewarm seed list"; fi
if [ -f "$GD/ounce_img_1x.tsv" ]; then cp "$GD/ounce_img_1x.tsv" $TD/ || die "copy ounce_img_1x.tsv"; fi
if [ -f "$GD/cb_extent.tsv" ]; then cp "$GD/cb_extent.tsv" $TD/ || die "copy cb_extent.tsv"; else t "no $GD/cb_extent.tsv: the host copies whole uniform bindings"; fi
# the shader pairs, beside the shader map where the pipeline prebuild reads them (nvn_mtl.m pso_prebuild): without them the app makes no pulling bases, and a hybrid draw has no stand-in
for f in shader_pairs.tsv pso_pairs.tsv; do if [ -f "$GD/$f" ]; then cp "$GD/$f" $TD/ || die "copy $f"; fi; done   # optional
# The launcher's settings for this game (Launcher.swift): dm/games/settings.tsv filtered by the profile, main's rewriter table and the game's languages (dm/games/settings.py)
if [ -n "${PROGRAMS_TSV:-}" ]; then
  L=$(GFXAPI="$GFXAPI" DM_INSTALLED_LANGS="${PROG_INSTALLED_LANGS:-}" python3 "$DM/games/settings.py" "$GAME" "$PATCHED" "$VNACP" $TD/launcher.json) || die "launcher settings (dm/games/settings.py)"; t "launcher: $L"
else
  L=$(GFXAPI="$GFXAPI" python3 "$DM/games/settings.py" "$GAME" "$PATCHED" "$VNACP" $TD/launcher.json) || die "launcher settings (dm/games/settings.py)"; t "launcher: $L"
fi
}
if [ -n "${PROGRAMS_TSV:-}" ]; then
  : > Gen/dm/programs.txt
  while IFS= read -r row; do prog_set "$row"; TD=Gen/dm/p$PN; mkdir -p "$TD" || die "mkdir $TD"; VNACP=$ROMFS_DATA_DIR/control.nacp; [ "$PN" != 0 ] || VNACP=${CONTROL:-$VNACP}; program_tables; echo "$PN" >> Gen/dm/programs.txt; done < <(prog_rows)
  prog_back
  LJ=Gen/dm/p0/launcher.json
else TD=Gen/dm; program_tables; LJ=Gen/dm/launcher.json; fi
# The pipeline archive made offline (dm/gfx/tools/pso_offline.py): the base of every shader pair, a pipeline per compute shader of the shader map and one per M row (task / mesh) of the prewarm list, compiled here by metal-tt for each GPU architecture in DM_PSO_GPUS (comma-separated:
# g18p = A19 / A19 Pro; another family's device has its own architecture, applegpu_g19p = the family after the A19 (its archive compiles with the current toolchain); none = no archive), so the device
# does not build them on its first start (Breath of the Wild: 15,767 bases, 7-8 minutes on an iPhone 17 Pro Max).
# Every NVN game reads it (every pipeline is built through MTL4Compiler): the default is what the profile's pso_gpu key names (whitespace-separated architectures, joined for
# pso_offline.py's --gpu), else g19p; DM_PSO_GPUS=none (the NSP script's --gpu none) builds none. It goes into the app as pso/ (main.m hands it to the host as
# DM_PSO_BUNDLE), with the pulling vertex libraries the bases are made of. Each architecture adds about 650 MB to the app (Breath of the Wild; 220 MB in the IPA) and 4 minutes to the first build;
# made again only when its inputs change (the libraries, the pairs, the profile's depth_mode, metal-tt)
PSO=; PG=$(python3 "$DM/games/game.py" "$GAME" pso_gpu '') || die "game profile $GD: pso_gpu"
PGK=g19p; N=0; for w in $PG; do case $w in none) N=9; break ;; esac; case ${w#applegpu_} in '' | *[!A-Za-z0-9]*) N=9; break ;; esac; N=$((N+1)); done
if [ "$PG" ]; then case $N in 1 | 2 | 3 | 4) PGK=$(echo "$PG" | tr -s ' \t' ',') ;; *) t "profile $GD: pso_gpu '$PG' is not 1-4 whitespace-separated GPU architectures (each one such as g18p or applegpu_g19p, with or without the applegpu_ prefix; there is no none: DM_PSO_GPUS=none builds no archive) - taking g19p" ;; esac; fi
[ -z "$DSFX" ] || PGK=$(dev gpus)   # the iPad build: the iPad GPUs (devices.py), not the profile's, which are the iPhone's
if [ -n "${DM_PSO_GPUS+set}" ]; then GPUS=$DM_PSO_GPUS; else GPUS=$PGK; fi
PSO_PID=
if [ "$GFXAPI" = nvn ] && [ -n "$GPUS" ] && [ "$GPUS" != none ] && [ -f "$GD/shader_pairs.tsv" ]; then
  PSO=$W/build/ios/pso/bundle$DSFX   # one per device: pso_offline.py removes the architectures a run does not ask for from its folder (the groups in pso/work are per architecture, shared)
  if [ "${PREPARE_XCODE:-YES}" = YES ]; then
    t "pipeline archive for $GPUS (metal-tt; minutes when its inputs changed)"
    python3 "$DM/gfx/tools/pso_offline.py" --game "$GAME" --msl "$MSL_IOS/b-$V" --out "$PSO" --work "$W/build/ios/pso/work" --gpu "$GPUS" ${DM_PSO_IOS_MIN:+--os-min "$DM_PSO_IOS_MIN"} \
      | while IFS= read -r ln; do t "$ln"; done
    if [ "${PIPESTATUS[0]}" != 0 ]; then   # an optimization: the device builds the bases on its first start without it
      t "[RED] pipeline archive: pso_offline.py failed (its output is above); the app is built without one and the device builds its pipeline bases on its first start (DM_PSO_GPUS=none skips this step)"
      rm -rf "$PSO"; PSO=
    fi
  else
    mkdir -p "$O"
    t "pipeline archive for $GPUS (overlapping with xcodebuild)"
    python3 "$DM/gfx/tools/pso_offline.py" --game "$GAME" --msl "$MSL_IOS/b-$V" --out "$PSO" --work "$W/build/ios/pso/work" --gpu "$GPUS" ${DM_PSO_IOS_MIN:+--os-min "$DM_PSO_IOS_MIN"} > "$O/pso_offline.log" 2>&1 &
    PSO_PID=$!
  fi
else [ "$GFXAPI" != nvn ] || t "no pipeline archive ($([ -n "${DM_PSO_GPUS+set}" ] && echo "DM_PSO_GPUS=${GPUS:-empty}$([ -f "$GD/shader_pairs.tsv" ] || echo ', no shader_pairs.tsv')" || echo "no shader_pairs.tsv: no shader pairs to make bases for")"; fi
# The packed language (DMLanguage) is the Game language row's default, which settings.py makes the game's first language when it lacks DM_LANG: the screen and DM_LAUNCHER=0 then agree
LD=$(python3 -c 'import json, sys; print(next((s["default"] for s in json.load(open(sys.argv[1]))["settings"] if s["env"] == "DM_LANG"), ""))' $LJ) || die "launcher settings ($LJ)"
if [ -n "$LD" ] && [ "$LD" != "$DM_LANG" ]; then t "game language: the game has no $DM_LANG; packing $LD, its first"; export DM_LANG=$LD; fi
# Diagnostic build: DM_ENV_FILE=file → dm/env.txt in the bundle (main.m sets one environment variable per line at boot)
if [ -n "${DM_ENV_FILE:-}" ]; then cp "$DM_ENV_FILE" Gen/dm/env.txt || die "copy DM_ENV_FILE"; t "env: $(grep -v '^#' "$DM_ENV_FILE" | tr '\n' ' ')"; fi
# Cheats from the NSP script's mods folder (DM_PACKED_CHEATS, dm/tools/game_mods.py): dm/cheats in the bundle, which main.m copies into Documents/cheats at each start when that folder does not have them (a file the player has there is kept)
if [ -n "${DM_PACKED_CHEATS:-}" ] && [ -d "$DM_PACKED_CHEATS" ]; then mkdir -p Gen/dm/cheats && cp "$DM_PACKED_CHEATS"/*.txt Gen/dm/cheats/ || die "copy DM_PACKED_CHEATS"; t "cheats: $(cd "$DM_PACKED_CHEATS" && ls *.txt | tr '\n' ' ')"; fi
# The launcher's key art, logo, "About this game" text and manual (DM_ART, DM_LOGO, DM_ABOUT, DM_MANUAL, from the NSP script's <build folder>/art/ and --manual): once per app in Gen/dm, a folder resource, so they reach DmIOS.app/dm/ in the IPA and the Xcode project alike
# The NSP script's art.jpg is already a JPEG of at most 1920 a side, so a JPEG is copied as it is (no second lossy pass, as pack_app.py does); another image goes through sips. Art is optional: a failure is a line, never the end of the build
# fit <format> <longest side> <image> <out>: sips to that format, with -Z only when the image is larger than that (or sips cannot tell its size), as sips -Z also enlarges a smaller image (softer, and a bigger file)
fit() { local n; n=$(sips -g pixelWidth -g pixelHeight "$3" 2> /dev/null | awk '/pixel(Width|Height):/ { if ($2 + 0 > n + 0) n = $2 } END { print n + 0 }')
  if [ "$n" -eq 0 ] || [ "$n" -gt "$2" ]; then sips -s format "$1" -Z "$2" "$3" --out "$4" > /dev/null; else sips -s format "$1" "$3" --out "$4" > /dev/null; fi; }
if [ -n "${DM_ART:-}" ] && [ -f "$DM_ART" ]; then case "$(printf %s "$DM_ART" | tr '[:upper:]' '[:lower:]')" in *.jpg|*.jpeg) cp "$DM_ART" Gen/dm/art.jpg;; *) fit jpeg 1920 "$DM_ART" Gen/dm/art.jpg;; esac \
  && t "launcher art: $DM_ART" || { rm -f Gen/dm/art.jpg; t "[RED] launcher art: cannot pack $DM_ART; the app is built without it (the launcher blurs the icon)"; }; fi
# Optional silent looping hero video clip (DM_ART_VIDEO, from Beam or --art-video): copied as dm/art_video.mp4 or .mov beside dm/art.jpg
if [ -n "${DM_ART_VIDEO:-}" ] && [ -f "$DM_ART_VIDEO" ]; then
  case "$(printf %s "$DM_ART_VIDEO" | tr '[:upper:]' '[:lower:]')" in
    *.mov) cp "$DM_ART_VIDEO" Gen/dm/art_video.mov && t "launcher art video: $DM_ART_VIDEO" || rm -f Gen/dm/art_video.mov ;;
    *.mp4|*.m4v) cp "$DM_ART_VIDEO" Gen/dm/art_video.mp4 && t "launcher art video: $DM_ART_VIDEO" || rm -f Gen/dm/art_video.mp4 ;;
    *) t "[RED] launcher art video: unsupported extension for $DM_ART_VIDEO (expected .mp4 or .mov)" ;;
  esac
fi
# The art's framing (DM_ART_FOCUS, the NSP script's --art-focus "x,y" or "x,y,zoom"): dm/art_focus.json beside the art, the part of it the Gate shows until the player frames it
# themselves (ArtFocus.swift: their own choice in the app's preferences comes first). Only with art; a value that is not numbers is a line, never the end of the build
if [ -n "${DM_ART_FOCUS:-}" ]; then n='[0-9]+(\.[0-9]+)?'; if [ ! -f Gen/dm/art.jpg ]; then t "launcher art framing: no art, so none packed"; elif [[ "$DM_ART_FOCUS" =~ ^($n),($n)(,($n))?$ ]]; then printf '{"x": %s, "y": %s, "zoom": %s}\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[6]:-1}" > Gen/dm/art_focus.json && t "launcher art framing: $DM_ART_FOCUS"; else t "[RED] launcher art framing: $DM_ART_FOCUS is not x,y or x,y,zoom; the app is built with the centre"; fi; fi
# The NSP script's logo.png is already a PNG of at most 1200 a side, copied as it is; another image (a WebP) goes through sips to a PNG, which keeps its alpha. Optional too: without it the launcher shows the name
if [ -n "${DM_LOGO:-}" ] && [ -f "$DM_LOGO" ]; then case "$(printf %s "$DM_LOGO" | tr '[:upper:]' '[:lower:]')" in *.png) cp "$DM_LOGO" Gen/dm/logo.png;; *) fit png 1200 "$DM_LOGO" Gen/dm/logo.png;; esac \
  && t "launcher logo: $DM_LOGO" || { rm -f Gen/dm/logo.png; t "[RED] launcher logo: cannot pack $DM_LOGO; the app is built without it (the launcher shows the game's name)"; }; fi
if [ -n "${DM_ABOUT:-}" ] && [ -f "$DM_ABOUT" ]; then cp "$DM_ABOUT" Gen/dm/about.json || die "copy DM_ABOUT"; t "About this game: $DM_ABOUT"; fi
if [ -n "${DM_FACTS:-}" ] && [ -f "$DM_FACTS" ]; then cp "$DM_FACTS" Gen/dm/facts.json || die "copy DM_FACTS"; t "About facts: $DM_FACTS"; fi   # age ratings, tested line, known issue, mod credits (dm/tools/about_facts.py)
if [ -n "${DM_MANUAL:-}" ] && [ -f "$DM_MANUAL" ]; then cp "$DM_MANUAL" Gen/dm/manual.pdf || die "copy DM_MANUAL"; t "manual: $DM_MANUAL"; fi
NX18_MANUAL="$(cd "$(dirname "$0")/../../.." && pwd)/docs/manual/NX18-Manual.pdf"   # the NX 18 Manual, on the NX 18 card in every app (NX18Card.swift NX18Manual)
if [ -f "$NX18_MANUAL" ]; then cp "$NX18_MANUAL" Gen/dm/nx18-manual.pdf || die "copy the NX 18 Manual"; fi
# The third-party notices (dm/tools/third_party_notices.py): every app carries them as DmIOS.app/dm/ThirdPartyNotices.txt, which the settings screen's Acknowledgements shows (GuideViewer.swift)
cp "$IOS_SOURCE/Resources/ThirdPartyNotices.txt" Gen/dm/ThirdPartyNotices.txt || die "copy the third-party notices"
# The UI font (DM_UI_FONT, the NSP script's --ui-font): dm/uifont/ui.<ext> in the app, a name that says nothing of the font; not dm/font, the game's shared-font stand-ins. Asked for, so a missing
# file ends the build. An IPA build's Gen/ is dm/ios/Gen, inside the checkout (git ignores it, but it is the repository's folder), so the font is not copied there: it goes into the built app in
# the build folder after xcodebuild (below). --prepare-xcode's Gen/dm is the per-game project's, outside the checkout (DM_XCODE_PROJECT_DIR, <build folder>/xcode), so the project gets it there
if [ "${DM_UI_FONT+x}" != "x" ] && [ -n "${IOS_SOURCE:-}" ]; then
  _LOCAL_FONTS="$(cd "$IOS_SOURCE/../.." && pwd)/local/fonts"
  if [ -d "$_LOCAL_FONTS" ]; then
    for _f in "$_LOCAL_FONTS"/*.ttf "$_LOCAL_FONTS"/*.otf "$_LOCAL_FONTS"/*.ttc; do
      [ -f "$_f" ] && DM_UI_FONT="$_f" && break
    done
  fi
fi
UI_FONT_FILE=
if [ -n "${DM_UI_FONT:-}" ] && [ "$DM_UI_FONT" != "0" ]; then
  [ -f "$DM_UI_FONT" ] && [ -r "$DM_UI_FONT" ] || die "no readable UI font at DM_UI_FONT=$DM_UI_FONT"
  case "$(printf %s "$DM_UI_FONT" | tr '[:upper:]' '[:lower:]')" in *.ttf) UI_FONT_FILE=dm/uifont/ui.ttf;; *.otf) UI_FONT_FILE=dm/uifont/ui.otf;; *.ttc) UI_FONT_FILE=dm/uifont/ui.ttc;; *) die "DM_UI_FONT must be a .ttf, .otf or .ttc file: $DM_UI_FONT";; esac
  if [ "${PREPARE_XCODE:-YES}" = YES ]; then
    mkdir -p Gen/dm/uifont && cat "$DM_UI_FONT" > "Gen/$UI_FONT_FILE" && chmod 644 "Gen/$UI_FONT_FILE" || die "copy DM_UI_FONT"
    t "UI font: ${DM_UI_FONT_NAME:-$DM_UI_FONT} (in the Xcode project: $IOS/Gen/$UI_FONT_FILE)"
  else t "UI font: ${DM_UI_FONT_NAME:-$DM_UI_FONT}"; fi
fi
# The shader libraries go into the archive as DmIOS.app/msl/<folder>, or as the file DmIOS.app/msl/<folder>.img (main.m sets DM_MSL_DIR to msl)
MSLDIR=b-$V
# Shared-font stand-ins, one per type (cached cross-game under dm/host/gen/shared-cache/fonts via shared_cache.py; FONT_PY names a python that has fontTools)
mkdir -p Gen/dm/font && FONT_PY="${FONT_PY:-python3}" "${FONT_PY:-python3}" "$DM/tools/shared_cache.py" fonts Gen/dm/font "${STD_FONT:-/System/Library/Fonts/Supplemental/Arial Unicode.ttf}" > /dev/null \
  || die "make_shared_fonts.py (pip install fonttools, or FONT_PY=python with fontTools; STD_FONT=a TTF)"
# App icon: the game's own icon (icon.jpg saved from the control data by nx_extract, the English 256x256 one). DM_ICON can point at another image; by default the icon.jpg next to the RomFS is used.
# It is scaled to a 1024x1024 PNG in the asset catalog Gen/Assets.xcassets (a single-size app icon; actool generates the other sizes); with neither, the NX 18 icon
# (docs/images/nx18/nx18-icon-square-1024.png) stands in, so the home screen does not show a blank tile.
# The catalog is always created (the project always lists it, see project.yml); without any icon it stays empty and DM_APPICON is not set
ICON=${DM_ICON:-$ROMFS_DATA_DIR/icon.jpg}
NX18_ICON="$DM/../docs/images/nx18/nx18-icon-square-1024.png"
if [ ! -f "$ICON" ] && [ -f "$NX18_ICON" ]; then t "no game icon ($ICON not found): the NX 18 icon instead"; ICON=$NX18_ICON; fi
mkdir -p Gen/Assets.xcassets
[ -f Gen/Assets.xcassets/Contents.json ] || printf '{"info":{"author":"xcode","version":1}}\n' > Gen/Assets.xcassets/Contents.json || die "asset catalog"
if [ -f "$ICON" ]; then
  ICON_SHA=$(shasum -a 256 "$ICON" | awk '{print $1}')
  AI=Gen/Assets.xcassets/AppIcon.appiconset
  if [ ! -f Gen/.icon.key ] || [ "$(cat Gen/.icon.key)" != "$ICON_SHA" ] || [ ! -s "$AI/icon-tinted.png" ] || [ ! -s "$AI/Contents.json" ]; then
    mkdir -p "$AI" || die "mkdir $AI"
    # sips skips an empty file with a warning and exits 0 without writing the PNG; actool then builds the app without an icon and says nothing, so the PNG itself is checked (upstream e8ac733c4)
    sips -s format png -z 1024 1024 "$ICON" --out "$AI/icon.png" > /dev/null && [ -s "$AI/icon.png" ] || die "the icon $ICON is not an image sips can read (empty, unreadable or not an image): give a JPEG or PNG"
    # The dark and tinted Home Screen looks (iOS 27 HIG, App icons > Icon formats): given one bitmap, iOS separates a foreground from the background itself and leaves out text and
    # fine detail, which game box art does not survive. So both are given: dark is the art as it is, tinted a greyscale copy (through the grey profile and back to sRGB) the system tints
    cp "$AI/icon.png" "$AI/icon-dark.png" || die "app icon: dark variant"
    sips -m "/System/Library/ColorSync/Profiles/Generic Gray Gamma 2.2 Profile.icc" "$AI/icon.png" --out "$AI/icon-tinted.png" > /dev/null \
      && sips -m "/System/Library/ColorSync/Profiles/sRGB Profile.icc" "$AI/icon-tinted.png" > /dev/null || die "sips: cannot make the tinted icon"
    printf '%s\n' '{"images":[{"filename":"icon.png","idiom":"universal","platform":"ios","size":"1024x1024"},' \
      '{"appearances":[{"appearance":"luminosity","value":"dark"}],"filename":"icon-dark.png","idiom":"universal","platform":"ios","size":"1024x1024"},' \
      '{"appearances":[{"appearance":"luminosity","value":"tinted"}],"filename":"icon-tinted.png","idiom":"universal","platform":"ios","size":"1024x1024"}],"info":{"author":"xcode","version":1}}' > "$AI/Contents.json"
    printf '%s\n' "$ICON_SHA" > Gen/.icon.key
  fi
  echo "DM_APPICON = AppIcon" >> "${XCC:-Gen/dm.xcconfig}"
  t "app icon: $ICON"
else
  rm -rf Gen/Assets.xcassets/AppIcon.appiconset Gen/.icon.key
  t "no app icon ($ICON not found): the home-screen icon stays blank"
fi
# A prepared Xcode project is signed in Xcode, so it asks for the Increased Memory Limit capability the bigger games need (see the README); DM_ENTITLEMENTS=another plist, or empty for none.
# The unsigned IPA carries the same request in its executable's ad-hoc signature below; the install tool replaces that signature.
if [ "$PREPARE_XCODE" = YES ] && [ -n "${DM_ENTITLEMENTS-default}" ]; then
  if [ -n "${DM_ENTITLEMENTS:-}" ]; then cp "$DM_ENTITLEMENTS" Gen/DmIOS.entitlements.new || die "copy DM_ENTITLEMENTS"
  else
    MC_XML=; [ "${DM_MULTICAST:-0}" != 1 ] || MC_XML='<key>com.apple.developer.networking.multicast</key><true/>'
    printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
      "<plist version=\"1.0\"><dict><key>com.apple.developer.kernel.increased-memory-limit</key><true/><key>com.apple.developer.kernel.extended-virtual-addressing</key><true/>${MC_XML}</dict></plist>" > Gen/DmIOS.entitlements.new || die "entitlements"; fi
  write_if_changed Gen/DmIOS.entitlements.new Gen/DmIOS.entitlements
  echo "CODE_SIGN_ENTITLEMENTS = Gen/DmIOS.entitlements" >> "$XCC"
  t "entitlements: $(plutil -convert json -o - Gen/DmIOS.entitlements)"
else rm -f Gen/DmIOS.entitlements; fi
# DM_COPY_ROMFS=NO also for the prepared project: its Copy game resources phase (stage_resources.sh) then leaves the game files out and writes the image's identity; Gen/dm.xcconfig is made again by every run
[ "${DM_COPY_ROMFS:-YES}" != NO ] || [ "$PREPARE_XCODE" != YES ] || echo "DM_COPY_ROMFS = NO" >> "$XCC"
write_if_changed "$XCC" Gen/dm.xcconfig
XCG_KEY=$({ cat project.yml; ls -1 Gen/src 2>/dev/null | grep -v '^\._' | sort; ls -1 Gen/main 2>/dev/null | grep -v '^\._' | sort; printf '\n%s\n' "$DM_SCHEME_NAME" "$DM_BUNDLE_ID" "$DM_DISPLAY_NAME" "$DM_APP_VERSION" "$DM_TEAM_ID" "$DM_APP_CATEGORY" "$DM_SHOW_FPS" "$DM_LANG" "$PREPARE_XCODE"; } | shasum -a 256 | awk '{print $1}')
if [ ! -f DmIOS.xcodeproj/project.pbxproj ] || [ ! -f Gen/Info.plist.base ] || [ ! -f Gen/.xcodegen.key ] || [ "$(cat Gen/.xcodegen.key)" != "$XCG_KEY" ]; then
  xcodegen generate -q > /dev/null || die "xcodegen"
  cp Gen/Info.plist Gen/Info.plist.base || die "save Info.plist.base"
  printf '%s\n' "$XCG_KEY" > Gen/.xcodegen.key
fi
cp Gen/Info.plist.base Gen/Info.plist.tmp || die "copy Info.plist.base"
# DMCommit / DMChain: the checkout that built the app (+dirty with uncommitted changes to tracked files) and the shader chain it carries, which the host logs at start (main.c)
COMMIT=$(git -C "$DM" rev-parse --short=12 HEAD 2> /dev/null) && { [ -z "$(git -C "$DM" status --porcelain --untracked-files=no 2> /dev/null)" ] || COMMIT=$COMMIT+dirty
  /usr/libexec/PlistBuddy -c "Add :DMCommit string $COMMIT" Gen/Info.plist.tmp > /dev/null || die "DMCommit"; t "source: $COMMIT"; }
# DMRelease: NX 18's release name (dm/RELEASE), shown under the game's version on the Gate with the commit
REL=$(head -n 1 "$DM/RELEASE" 2> /dev/null | tr -d '\r') && [ -n "$REL" ] && { /usr/libexec/PlistBuddy -c "Add :DMRelease string $REL" Gen/Info.plist.tmp > /dev/null || die "DMRelease"; }
case "$MSLDIR" in b-*) /usr/libexec/PlistBuddy -c "Add :DMChain string ${MSLDIR#b-}" Gen/Info.plist.tmp > /dev/null || die "DMChain";; esac
# DMDevice: the device the app is built for (iphone, ipad; tools/devices.py), for Beam and other tools to read from the app or the IPA (main.m's device check reads it to name the build's devices)
plutil -insert DMDevice -string "$DM_DEVICE" Gen/Info.plist.tmp || die "DMDevice"
plutil -replace DMTitleID -string "$(printf '%s' "$P0" | tr 'a-z' 'A-Z')" Gen/Info.plist.tmp || die "DMTitleID"
# Per-game URL scheme (nx18-<lowercase title ID>://): lets the NX 18 iOS Home Screen Widget and Hub app launch this game directly (or pass //game, //launcher, //guide to SceneDelegate)
URL_SCHEME="nx18-$(printf '%s' "$P0" | tr 'A-Z' 'a-z')"
/usr/libexec/PlistBuddy -c "Delete :CFBundleURLTypes" Gen/Info.plist.tmp > /dev/null 2>&1
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes array" -c "Add :CFBundleURLTypes:0 dict" \
  -c "Add :CFBundleURLTypes:0:CFBundleURLName string $DM_BUNDLE_ID" \
  -c "Add :CFBundleURLTypes:0:CFBundleURLSchemes array" \
  -c "Add :CFBundleURLTypes:0:CFBundleURLSchemes:0 string $URL_SCHEME" Gen/Info.plist.tmp > /dev/null || die "CFBundleURLTypes"
# DMBuiltBy / DMBuildID (G17, gate-ui §20.5a): the builder's Profile name at build time (only when the NSP script found one) and a build ID, new for every build (one is made
# here when the script gave none). plutil takes each value as one argument, so a space or an apostrophe in a name needs no quoting
[ -n "${DM_BUILT_BY:-}" ] && { plutil -insert DMBuiltBy -string "$DM_BUILT_BY" Gen/Info.plist.tmp || die "DMBuiltBy"; }
BID=${DM_BUILD_ID:-$(python3 -c "import secrets; a='ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; print(''.join(secrets.choice(a) for _ in range(4)) + '-' + ''.join(secrets.choice(a) for _ in range(4)))")}
plutil -insert DMBuildID -string "$BID" Gen/Info.plist.tmp || die "DMBuildID"
# DMUIFontFile / DMUIFontName: the UI font in the app and its PostScript name (ui_font.h dm_ui_font_register reads the file's own name and logs a difference)
if [ -n "$UI_FONT_FILE" ]; then /usr/libexec/PlistBuddy -c "Add :DMUIFontFile string $UI_FONT_FILE" Gen/Info.plist.tmp > /dev/null || die "DMUIFontFile"
  [ -z "${DM_UI_FONT_NAME:-}" ] || /usr/libexec/PlistBuddy -c "Add :DMUIFontName string $DM_UI_FONT_NAME" Gen/Info.plist.tmp > /dev/null || die "DMUIFontName"; fi
# DM_METAL_CAPTURE=1: a development build that may write GPU frame captures (MetalCaptureEnabled; the host's DM_GPU_CAPTURE switch writes them to Documents/gpu_captures)
if [ "${DM_METAL_CAPTURE:-0}" = 1 ]; then /usr/libexec/PlistBuddy -c "Add :MetalCaptureEnabled bool true" Gen/Info.plist.tmp > /dev/null || die "MetalCaptureEnabled"; t "Metal frame capture: enabled (DM_METAL_CAPTURE=1)"; fi
# Home screen shortcuts (UIApplicationShortcutItems; dm/ios/Sources/LauncherShortcuts.swift): holding the app's icon offers Game (the game at once with the saved choices), Launcher (the settings screen) and Guide (the settings screen with the game guide open), each this time only.
# In the Info.plist, so they are there from the install on, for the IPA and the Xcode project alike. Guide only when the app carries something for it: the game guide in the offline pages beside the RomFS (program 0's for a game of several programs,
# an HtmlDocument's .htdocs other than the legal ones), else the manual (DM_MANUAL), else About this game (DM_ABOUT) when it has some text; its subtitle names which. Both tests are the app's own, so the item never offers what the app then cannot open:
# guide_pages is LauncherArt.swift findGuide (<html>/html-document or <html>/html<n>/html-document, a .htdocs other than important, ipnotices and support, holding html/<LANG>/index.html, html/index.html or index.html)
# and about_text is LauncherAbout.hasText (a JSON object with a non-blank intro, description or publisher, or a releaseDate YYYY-MM-DD)
guide_pages() { local doc h f; for doc in "$1/html-document" "$1"/html*/html-document; do [ -d "$doc" ] && [ "$doc" != "$1/html-document/html-document" ] || continue
  for h in "$doc"/*.htdocs; do case ${h##*/} in important.htdocs|ipnotices.htdocs|support.htdocs) continue;; esac
    for f in "$h"/html/*/index.html "$h/html/index.html" "$h/index.html"; do [ -f "$f" ] && return 0; done; done; done; return 1; }
about_text() { [ -s "$1" ] && python3 -I -c 'import datetime, json, sys
try: a = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception: sys.exit(1)
def text(k): return isinstance(a.get(k), str) and a[k].strip() != ""
def date():
    try: return isinstance(a.get("releaseDate"), str) and bool(datetime.datetime.strptime(a["releaseDate"].strip(), "%Y-%m-%d"))
    except ValueError: return False
sys.exit(0 if isinstance(a, dict) and (text("intro") or text("description") or text("publisher") or date()) else 1)' "$1"; }
GUIDE=; if guide_pages "${ROMFS_DATA_DIR:-$(dirname "$ROMFS")}/html"; then GUIDE="Game guide"; elif [ -s Gen/dm/manual.pdf ]; then GUIDE=Manual; elif about_text Gen/dm/about.json; then GUIDE="About this game"; fi
SC=("game|Game|Skips the settings screen|play.fill" "launcher|Launcher|Settings before playing|slider.horizontal.3"); [ -z "$GUIDE" ] || SC+=("guide|Guide|$GUIDE|book.closed")
PLIST_DST=Gen/Info.plist.tmp; [ -f "$PLIST_DST" ] || PLIST_DST=Gen/Info.plist
/usr/libexec/PlistBuddy -c "Delete :UIApplicationShortcutItems" "$PLIST_DST" > /dev/null 2>&1; /usr/libexec/PlistBuddy -c "Add :UIApplicationShortcutItems array" "$PLIST_DST" > /dev/null || die "UIApplicationShortcutItems"
i=0; for item in "${SC[@]}"; do IFS='|' read -r ST STITLE SSUB SICON <<< "$item"; K=":UIApplicationShortcutItems:$i"
  /usr/libexec/PlistBuddy -c "Add $K dict" -c "Add $K:UIApplicationShortcutItemType string dm.shortcut.$ST" -c "Add $K:UIApplicationShortcutItemTitle string $STITLE" \
    -c "Add $K:UIApplicationShortcutItemSubtitle string $SSUB" -c "Add $K:UIApplicationShortcutItemIconSymbolName string $SICON" "$PLIST_DST" > /dev/null || die "shortcut $ST"; i=$((i + 1)); done
if [ "$PLIST_DST" != Gen/Info.plist ]; then write_if_changed "$PLIST_DST" Gen/Info.plist; fi
t "home screen shortcuts: Game, Launcher$([ -z "$GUIDE" ] && echo ' (no Guide: no guide, manual or About this game)' || echo ", Guide ($GUIDE)")"
RP=; if [ -n "${PROGRAMS_TSV:-}" ]; then   # a game of several programs: each program's files, which the Xcode build phase copies under p<index> as the IPA has them (stage_resources.sh)
  RP=Gen/resources_programs.tsv; printf '# program\tRomFS\tmarker\tiOS shaders\tshader folder\tdata dir (build_ipa.sh)\n' > "$RP"
  M0=$MSLDIR; while IFS= read -r row; do prog_set "$row"; printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$PN" "$ROMFS" "$MARKER" "$(lib_path "$MSL_IOS/$MSLDIR")" "$MSLDIR" "$ROMFS_DATA_DIR" >> "$RP"; done < <(prog_rows); prog_back; MSLDIR=$M0; fi
DM_RESOURCE_BUILD=${PKG:-} GAME=$GAME ROMFS_DATA_DIR=$ROMFS_DATA_DIR python3 tools/gen_resources.py "$IOS" "$ROMFS" "$MARKER" "$(lib_path "$MSL_IOS/$MSLDIR")" "$MSLDIR" "$AOC" "$XCODE_DD" "$DM/gfx/nvn/dmsh_chain.h" "$PSO" $RP || die "generate Xcode resource paths"
if [ "$PREPARE_XCODE" = YES ]; then
  t "Xcode project: $IOS/DmIOS.xcodeproj"
  t "Xcode derived data: $XCODE_DD"
  t "scheme: $DM_SCHEME_NAME"
  t "ready: select your Team in Signing & Capabilities, select a physical device, and Run (Release)"
  exit 0
fi

t "xcodebuild (Release, unsigned, $([ -z "$DSFX" ] && echo 'iPhone + iPad, A20' || echo 'iPad, M3'))"
mkdir -p "$O"
xcodebuild -project DmIOS.xcodeproj -scheme DmIOS -configuration Release -destination 'generic/platform=iOS' -derivedDataPath "$DD" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= DM_COPY_GAME_RESOURCES=NO \
  DM_XCODE_OUTPUT_ROOT="$DD" SYMROOT="$DD/Build/Products" OBJROOT="$DD/Build/Intermediates.noindex" build > "$O/build.log" 2>&1 \
  || { [ -z "$PSO_PID" ] || { kill "$PSO_PID" 2>/dev/null; wait "$PSO_PID" 2>/dev/null; }; grep -E 'error:|\[RED\]' "$O/build.log" | head -20; die "xcodebuild, log $O/build.log"; }
if [ -n "$PSO_PID" ]; then
  wait "$PSO_PID"; PSO_RC=$?
  while IFS= read -r ln; do t "$ln"; done < "$O/pso_offline.log"
  if [ "$PSO_RC" != 0 ]; then   # an optimization: the device builds the bases on its first start without it
    t "[RED] pipeline archive: pso_offline.py failed (its output is above); the app is built without one and the device builds its pipeline bases on its first start (DM_PSO_GPUS=none skips this step)"
    rm -rf "$PSO"; PSO=
  fi
fi
# SYMROOT and OBJROOT above keep the unsigned build separate from the interactive Xcode app.
APP=$DD/Build/Products/Release-iphoneos/DmIOS.app
[ -n "$APP" ] && [ -d "$APP" ] || die "no built app"; t "app: $APP"

# Straight from the sources: the app without its signature, and without the folders an app built before pack_ipa.py still has (DerivedData keeps resources that left the project;
# msl/ is also deleted there, it took 1.5 GB of the home disk), then the shader libraries, the add-on content (the RomFS extracted from the player's DLC NSPs, one folder per index:
# the app sets DM_AOC_DIR at launch, the host reports them as owned and mounts them from it) and the RomFS
# The UI font: into the built app here, not through Gen/ (above). A font an earlier build put there is removed first (DerivedData keeps it), so a build without one has no dm/uifont.
# cat, not cp: data only, readable by the app whatever the player's copy's permissions and extended attributes
rm -rf "$APP/dm/uifont"
if [ -n "$UI_FONT_FILE" ]; then mkdir -p "$APP/dm/uifont" && cat "$DM_UI_FONT" > "$APP/$UI_FONT_FILE" && chmod 644 "$APP/$UI_FONT_FILE" || die "copy DM_UI_FONT into the app"; fi
rm -rf "$APP/msl" "$O/Payload"   # Payload/: what the copy-and-zip packing left behind, as was out.ipa (and its index) unless it is the IPA packed here, which a repeat pack reuses
[ "$O/out.ipa" -ef "$OUT_IPA" ] || rm -f "$O/out.ipa"; [ "$O/out.ipa.idx" -ef "$OUT_IPA.idx" ] || rm -f "$O/out.ipa.idx"
# The entitlements of an unsigned IPA: an unsigned build has no signature for a sideloader to read them from, so the Increased Memory Limit request would be lost (AltStore and others carry over
# the entitlements of the signature they replace; the Xcode project gets them through CODE_SIGN_ENTITLEMENTS, above). The executable gets an ad-hoc signature that carries them: the sideloader
# replaces the signature and keeps the entitlements. Only the executable is signed: the bundle's resources are packed from elsewhere and the signature is replaced anyway
if [ -n "${DM_ENTITLEMENTS-default}" ]; then
  ENT=$O/DmIOS.entitlements
  if [ -n "${DM_ENTITLEMENTS:-}" ]; then cp "$DM_ENTITLEMENTS" "$ENT" || die "copy DM_ENTITLEMENTS"
  else
    MC_XML=; [ "${DM_MULTICAST:-0}" != 1 ] || MC_XML='<key>com.apple.developer.networking.multicast</key><true/>'
    printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
      "<plist version=\"1.0\"><dict><key>com.apple.developer.kernel.increased-memory-limit</key><true/><key>com.apple.developer.kernel.extended-virtual-addressing</key><true/>${MC_XML}</dict></plist>" > "$ENT" || die "entitlements"; fi
  EXE=$APP/DmIOS; [ ! -f "$APP/Info.plist" ] || EXE=$APP/$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$APP/Info.plist") || die "CFBundleExecutable of $APP"
  xattr -cr "$EXE" 2> /dev/null   # codesign refuses a file with a resource fork, Finder information or quarantine attributes
  codesign --force --sign - --entitlements "$ENT" "$EXE" || die "ad-hoc signature with the entitlements"
  codesign -d --entitlements - "$EXE" > /dev/null 2>&1 || die "the executable's signature has no entitlements"
  t "entitlements in the executable's ad-hoc signature (the install tool re-signs and keeps them)"
fi
P=Payload/DmIOS.app
SKIP=(--skip $P/_CodeSignature --skip $P/embedded.mobileprovision --skip $P/msl --skip $P/aoc --skip $P/romfs --skip $P/romfs.img --skip $P/romfs.id --skip $P/pso --skip $P/html --skip $P/jit --skip $P/NX18ProfileSeed --skip $P/NX18ControlsSeed --skip $P/NX18GameControlsSeed)
if [ -n "${PROGRAMS_TSV:-}" ]; then   # each program's shader libraries, RomFS, offline HTML pages and nn::jit image under its own folder
  [ "${DM_COPY_ROMFS:-YES}" != NO ] || die "DM_COPY_ROMFS=NO: a game of several programs keeps its programs' files in the app"
  MAPS=("$P=$APP")
  if [ -n "$AOC" ] && [ -d "$AOC" ]; then MAPS+=("$P/aoc=$AOC"); fi
  # The pipeline archive made above for program 0 (its shader pairs and depth mode): main.m hands <App>/pso to every program, and one whose stamp differs (prebuilt.tsv, pso_bundle_covers) builds its own bases
  if [ -n "${PSO:-}" ]; then MAPS+=("$P/pso=$PSO"); fi
  while IFS= read -r row; do prog_set "$row"; SKIP+=(--skip "$P/p$PN")
    if [ -f "$ROMFS" ]; then MAPS+=("$P/p$PN/romfs.img=$ROMFS"); else MAPS+=("$P/p$PN/romfs=$ROMFS"); fi
    MAPS+=("$P/msl/p$PN/$MSLDIR=$MSL_IOS/$MSLDIR")
    if [ -d "${ROMFS_DATA_DIR:-$(dirname "$ROMFS")}/html" ]; then MAPS+=("$P/p$PN/html=${ROMFS_DATA_DIR:-$(dirname "$ROMFS")}/html"); fi
    if [ -d "${ROMFS_DATA_DIR:-$(dirname "$ROMFS")}/jit" ]; then MAPS+=("$P/p$PN/jit=${ROMFS_DATA_DIR:-$(dirname "$ROMFS")}/jit"); t "program $PN: nn::jit image ${ROMFS_DATA_DIR:-$(dirname "$ROMFS")}/jit"; fi   # beside its extracted RomFS (loader.c dm_jit_serve_dir)
  done < <(prog_rows); prog_back
else
MAPS=()
if [ "${DM_COPY_ROMFS:-YES}" = NO ]; then
  t "no game files in the IPA (DM_COPY_ROMFS=NO): the app takes Documents/romfs.img (scripts/push_romfs.sh)"
  # The image's identity (dm/host/romfs_identity.h) goes into the app as romfs.id: main.m then uses only a Documents/romfs.img with the same size and index hash, and says so when it is another version or missing.
  # A RomFS folder has no image to name yet (push_romfs.sh packs it on the Mac), so such a build carries no identity and accepts any complete image
  if [ -f "$ROMFS" ]; then
    mkdir -p "$O" && python3 -I "$DM/tools/romfs_image.py" --identity "$ROMFS" "$GAME" "$DM_APP_VERSION" "${PKG:-}" > "$O/romfs.id" || die "identity of $ROMFS"
    MAPS=("$P/romfs.id=$O/romfs.id"); t "game files identity: $(cat "$O/romfs.id")"
  fi
elif [ -f "$ROMFS" ]; then MAPS=("$P/romfs.img=$ROMFS"); else MAPS=("$P/romfs=$ROMFS"); fi
if [ -n "$AOC" ] && [ -d "$AOC" ]; then MAPS+=("$P/aoc=$AOC"); t "add-on content: $(ls "$AOC" | tr '\n' ' ')"; fi
if [ -n "${PSO:-}" ]; then MAPS+=("$P/pso=$PSO"); fi
MAPS+=("$P/msl/$MSLDIR=$MSL_IOS/$MSLDIR" "$P=$APP")
  if [ -d "${ROMFS_DATA_DIR:-$(dirname "$ROMFS")}/html" ]; then MAPS+=("$P/html=${ROMFS_DATA_DIR:-$(dirname "$ROMFS")}/html"); t "offline HTML pages: ${ROMFS_DATA_DIR:-$(dirname "$ROMFS")}/html"; fi   # beside its extracted RomFS, where the host finds them (hle_web.c)
  if [ -d "${ROMFS_DATA_DIR:-$(dirname "$ROMFS")}/jit" ]; then MAPS+=("$P/jit=${ROMFS_DATA_DIR:-$(dirname "$ROMFS")}/jit"); t "nn::jit image: ${ROMFS_DATA_DIR:-$(dirname "$ROMFS")}/jit"; fi
fi
# The player's NX 18 Profile (DM_PROFILE_SEED): into the app before the IPA is zipped; the install tool's signature then seals it. Never logged beyond "in the app"
if [ -n "${DM_PROFILE_SEED:-}" ] && [ -f "$DM_PROFILE_SEED/profile.stamp" ]; then MAPS+=("$P/NX18ProfileSeed=$DM_PROFILE_SEED"); t "NX 18 Profile: in the app (NX18ProfileSeed)"; fi
# The controls for all my games (DM_CONTROLS_SEED), the same way
if [ -n "${DM_CONTROLS_SEED:-}" ] && [ -f "$DM_CONTROLS_SEED/controls.txt" ]; then MAPS+=("$P/NX18ControlsSeed=$DM_CONTROLS_SEED"); t "controls for all my games: in the app (NX18ControlsSeed)"; fi
# This game's own controls (DM_GAME_CONTROLS_SEED), the same way
if [ -n "${DM_GAME_CONTROLS_SEED:-}" ] && { [ -f "$DM_GAME_CONTROLS_SEED/touch_layout.txt" ] || [ -f "$DM_GAME_CONTROLS_SEED/controls.txt" ]; }; then
  MAPS+=("$P/NX18GameControlsSeed=$DM_GAME_CONTROLS_SEED"); t "this game's own controls: in the app (NX18GameControlsSeed)"; fi
if [ -n "${OUT_APP:-}" ]; then
  t "stage app (direct bundle, no zip)"
  STAGE="${OUT_APP}.partial-$$"
  rm -rf "$STAGE" && mkdir -p "$(dirname "$OUT_APP")" || die "mkdir $(dirname "$OUT_APP")"
  /bin/cp -cR "$APP" "$STAGE" 2>/dev/null || /bin/cp -R "$APP" "$STAGE" || die "stage app"
  rm -rf "$STAGE/_CodeSignature" "$STAGE/embedded.mobileprovision" "$STAGE/msl" "$STAGE/aoc" "$STAGE/romfs" "$STAGE/romfs.img" "$STAGE/romfs.id" "$STAGE/pso" "$STAGE/html" "$STAGE/jit" "$STAGE/NX18ProfileSeed" "$STAGE/NX18ControlsSeed" "$STAGE/NX18GameControlsSeed" "$STAGE"/p[0-9]*
  stage_copy() { mkdir -p "$(dirname "$2")" && { /bin/cp -cR "$1" "$2" 2>/dev/null || /bin/cp -R "$1" "$2" || die "stage $2"; }; }
  stage_msl() {
    local sh_p; sh_p=$(lib_path "$1")
    if [ "${DM_SHADER_FILES:-0}" != 1 ] && [ -f "$sh_p" ]; then stage_copy "$sh_p" "$2/$MSLDIR.img"
    else
      stage_copy "$sh_p" "$2/$MSLDIR"
      if [ -z "${PSO:-}" ] && [ "${IOS_PULL:-1}" != 1 ] && [ -d "$2/$MSLDIR" ]; then rm -f "$2/$MSLDIR/"*_bp.metallib; fi
    fi
  }
  if [ -n "${PROGRAMS_TSV:-}" ]; then
    [ "${DM_COPY_ROMFS:-YES}" != NO ] || die "DM_COPY_ROMFS=NO: a game of several programs keeps its programs' files in the app"
    if [ -n "$AOC" ] && [ -d "$AOC" ]; then stage_copy "$AOC" "$STAGE/aoc"; fi
    if [ -n "${PSO:-}" ]; then stage_copy "$PSO" "$STAGE/pso"; fi
    while IFS= read -r row; do prog_set "$row"
      if [ -f "$ROMFS" ]; then stage_copy "$ROMFS" "$STAGE/p$PN/romfs.img"; else stage_copy "$ROMFS" "$STAGE/p$PN/romfs"; fi
      stage_msl "$MSL_IOS/$MSLDIR" "$STAGE/msl/p$PN"
      RDATA=${ROMFS_DATA_DIR:-$(dirname "$ROMFS")}
      if [ -d "$RDATA/html" ]; then stage_copy "$RDATA/html" "$STAGE/p$PN/html"; fi
      if [ -d "$RDATA/jit" ]; then stage_copy "$RDATA/jit" "$STAGE/p$PN/jit"; fi
    done < <(prog_rows); prog_back
  else
    if [ "${DM_COPY_ROMFS:-YES}" = NO ]; then
      if [ -f "$ROMFS" ]; then
        mkdir -p "$O" && python3 -I "$DM/tools/romfs_image.py" --identity "$ROMFS" "$GAME" "$DM_APP_VERSION" "${PKG:-}" > "$O/romfs.id" || die "identity of $ROMFS"
        stage_copy "$O/romfs.id" "$STAGE/romfs.id"
      fi
    elif [ -f "$ROMFS" ]; then stage_copy "$ROMFS" "$STAGE/romfs.img"; else stage_copy "$ROMFS" "$STAGE/romfs"; fi
    if [ -n "$AOC" ] && [ -d "$AOC" ]; then stage_copy "$AOC" "$STAGE/aoc"; fi
    if [ -n "${PSO:-}" ]; then stage_copy "$PSO" "$STAGE/pso"; fi
    stage_msl "$MSL_IOS/$MSLDIR" "$STAGE/msl"
    if [ -d "${ROMFS_DATA_DIR:-$(dirname "$ROMFS")}/html" ]; then stage_copy "${ROMFS_DATA_DIR:-$(dirname "$ROMFS")}/html" "$STAGE/html"; fi
    if [ -d "${ROMFS_DATA_DIR:-$(dirname "$ROMFS")}/jit" ]; then stage_copy "${ROMFS_DATA_DIR:-$(dirname "$ROMFS")}/jit" "$STAGE/jit"; fi
  fi
  if [ -n "${DM_PROFILE_SEED:-}" ] && [ -f "$DM_PROFILE_SEED/profile.stamp" ]; then stage_copy "$DM_PROFILE_SEED" "$STAGE/NX18ProfileSeed"; fi
  if [ -n "${DM_CONTROLS_SEED:-}" ] && [ -f "$DM_CONTROLS_SEED/controls.txt" ]; then stage_copy "$DM_CONTROLS_SEED" "$STAGE/NX18ControlsSeed"; fi
  if [ -n "${DM_GAME_CONTROLS_SEED:-}" ] && { [ -f "$DM_GAME_CONTROLS_SEED/touch_layout.txt" ] || [ -f "$DM_GAME_CONTROLS_SEED/controls.txt" ]; }; then
    stage_copy "$DM_GAME_CONTROLS_SEED" "$STAGE/NX18GameControlsSeed"
  fi
  find "$STAGE" \( -name '._*' -o -name '.DS_Store' \) -delete 2>/dev/null || true
  rm -rf "${OUT_APP}.old-$$"
  [ ! -e "$OUT_APP" ] || mv "$OUT_APP" "${OUT_APP}.old-$$"
  mv "$STAGE" "$OUT_APP" || { [ ! -e "${OUT_APP}.old-$$" ] || mv "${OUT_APP}.old-$$" "$OUT_APP"; die "publish $OUT_APP"; }
  rm -rf "${OUT_APP}.old-$$"
  t "done: $OUT_APP ($(du -sh "$OUT_APP" | cut -f1))"
  exit 0
fi
t "pack IPA (already-compressed game files stored, everything else deflated)"
# The pulling vertex libraries (<key>_bp, dm/gfx/tools/dmsh_pull.py) serve the hybrid pipelines and the device's prebuild, which every game has, so the libraries go in for every
# game. IOS_PULL=0 explicitly omits them (a smaller app whose hybrid draws wait and whose prebuild has nothing to build); an IPA with an offline archive (pso/) always carries them, whatever IOS_PULL says (an Xcode build copies them always).
# Keep this array nonempty: macOS Bash 3.2 treats an empty array as unset under set -u.
ZS=$(gp zip_store); [ -z "${PROGRAMS_TSV:-}" ] || ZS=$(for g in $(prog_rows | cut -f2); do python3 "$DM/games/game.py" "$g" zip_store; done | tr ':' '\n' | sort -u | paste -sd: -)   # every program's
PACK_OPTS=(--store "$ZS"); [ -n "${PSO:-}" ] || [ "${IOS_PULL:-1}" = 1 ] || PACK_OPTS+=(--skip-suffix _bp.metallib)
[ "${DM_SHADER_FILES:-0}" != 1 ] || PACK_OPTS+=(--shader-files)
python3 tools/pack_ipa.py "$OUT_IPA" "${PACK_OPTS[@]}" "${SKIP[@]}" "${MAPS[@]}" || die "pack_ipa"
t "done: $OUT_IPA ($(du -h "$OUT_IPA" | cut -f1))"
