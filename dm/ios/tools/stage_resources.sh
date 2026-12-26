#!/bin/bash
# Xcode target phase: copy the active game's resources into the app before CodeSign.
# Paths come from build_ipa.sh, not from a per-game rule or a phone-visible Mac path.
set -eu
[ "${DM_COPY_GAME_RESOURCES:-YES}" != NO ] || exit 0
die() { echo "[RED] $*" >&2; exit 1; }
[ "${PLATFORM_NAME:-}" = iphoneos ] || die 'This game needs a physical iPhone or iPad; choose a device, not a simulator.'
[ -f "${SRCROOT:?}/Gen/resources.env" ] || die 'Missing game resource paths; run build_ipa_from_nsp.py --prepare-xcode first.'
source "$SRCROOT/Gen/resources.env"
APP="${TARGET_BUILD_DIR:?}/${UNLOCALIZED_RESOURCES_FOLDER_PATH:?}"
case "$APP" in /*.app) ;; *) die "Unexpected app resource destination: $APP";; esac
# Validate every source before copying or removing anything (the external drive may be disconnected).
resource_dm=$(python3 -c 'import pathlib,sys; print(pathlib.Path(sys.argv[1]).resolve().parents[2])' "$0")
romfs_stamp="$SRCROOT/Gen/.romfs.checked"
check_program() {   # RomFS, marker, shader libraries, shader folder
    local romfs_stat='' romfs_sig=''
    if [ -z "${DM_RESOURCE_PROGRAMS:-}" ] && [ -f "$1" ]; then
        romfs_stat=$(stat -f '%d:%i:%z:%m' "$1" 2>/dev/null || true)
        if [ -n "$romfs_stat" ]; then
            romfs_sig="${romfs_stat}|$1|$2"
        fi
    fi
    if [ -n "$romfs_sig" ] && [ -f "$romfs_stamp" ] && [ "$(cat "$romfs_stamp" 2>/dev/null || true)" = "$romfs_sig" ] && { [ "${DM_COPY_ROMFS:-YES}" = NO ] || [ -f "$APP/romfs.img" ]; }; then
        :
    else
        python3 "$resource_dm/tools/romfs.py" "$1" "$2" || die "Game files unavailable: $1/$2"
        if [ -n "$romfs_sig" ]; then
            mkdir -p "$SRCROOT/Gen"
            printf '%s\n' "$romfs_sig" > "$romfs_stamp.tmp-$$" && mv -f "$romfs_stamp.tmp-$$" "$romfs_stamp"
        fi
    fi
    [ -d "$3" ] || [ -f "$3" ] || die "Shader libraries unavailable: $3"
    # The host is compiled from the repository's current sources and loads only msl/b-<its chain version>: after a chain change (a pull, dmsh_chain.py --header) the prepared shaders are another chain's
    case "$4" in b-*)
        [ -f "$DM_RESOURCE_CHAIN_H" ] || die "No chain version header: $DM_RESOURCE_CHAIN_H (a project prepared before the chain version moved to dm/gfx/nvn: prepare the game again, build_ipa_from_nsp.py --prepare-xcode)"
        V=$(sed -n 's/^#define DMSH_CHAIN "\(.*\)"/\1/p' "$DM_RESOURCE_CHAIN_H")
        [ "$4" = "b-$V" ] || die "The prepared shaders are chain $4, the sources are now at b-$V: prepare the game again (build_ipa_from_nsp.py --prepare-xcode)";;
    # msl/vk or msl/gl: a Vulkan or OpenGL game's shaders, from a project prepared before NX 18 removed those layers in 0.5; the host would stop at its first Vulkan or EGL call
    *) die "The prepared shaders are $4, a Vulkan or OpenGL game's: NX 18 supports NVN games only (prepare the game again: build_ipa_from_nsp.py --prepare-xcode stops for it)";;
    esac
}
# The folders beside an extracted RomFS (nx_extract --html, the NSP script's nn::jit image) into the app folder given, where the host finds them beside its RomFS (hle_web.c, loader.c dm_jit_serve_dir)
beside_romfs() {
    for d in html jit; do
        if [ -d "$1/$d" ]; then mkdir -p "$2/$d"; /usr/bin/rsync -a --delete -- "$1/$d/" "$2/$d/"; else rm -rf "${2:?}/$d"; fi
    done
}
DM_RESOURCE_PROGRAMS=${DM_RESOURCE_PROGRAMS:-}
prog_rows() { grep -v '^#' "$DM_RESOURCE_PROGRAMS" | grep -v '^$'; }   # index, RomFS, marker, shader libraries, shader folder[, data dir]
if [ -n "$DM_RESOURCE_PROGRAMS" ]; then
    [ -f "$DM_RESOURCE_PROGRAMS" ] || die "Missing the programs' resource table $DM_RESOURCE_PROGRAMS; run build_ipa_from_nsp.py --prepare-xcode again."
    while IFS=$'\t' read -r pn romfs marker shaders msldir _data_dir; do check_program "$romfs" "$marker" "$shaders" "$msldir"; done < <(prog_rows)
else check_program "$DM_RESOURCE_ROMFS" "$DM_RESOURCE_MARKER" "$DM_RESOURCE_SHADERS" "$DM_RESOURCE_MSLDIR"; fi
[ -z "$DM_RESOURCE_AOC" ] || [ -d "$DM_RESOURCE_AOC" ] || die "Add-on content unavailable: $DM_RESOURCE_AOC"
DM_RESOURCE_PSO=${DM_RESOURCE_PSO:-}   # (a project prepared before the pipeline archive has none)
[ -z "$DM_RESOURCE_PSO" ] || [ -f "$DM_RESOURCE_PSO/prebuilt.tsv" ] || die "Pipeline archive unavailable: $DM_RESOURCE_PSO"
echo 'Copy game resources (the first build copies the complete game; later builds sync changes)'
# A first copy into an empty place is an APFS clone (cp -c, clonefile): the game's files take no more disk space until either side changes, where rsync wrote all of them again
# (BotW's app is 16.5 GB; a full copy filled a Mac that had 13 GB free). cp falls back to a plain copy on a volume without clones. Later builds sync with rsync as before
sync_file() {   # source file, destination file: O(1) stat short-circuit + APFS clonefile (cp -cp) with atomic rename
    local src="$1" dst="$2" dir base ad tmp si di ss ds
    dir=$(dirname "$dst")
    base=$(basename "$dst")
    ad="$dir/._$base"
    if [ -f "$dst" ]; then
        si=$(stat -f '%d:%i' "$src" 2>/dev/null || true)
        di=$(stat -f '%d:%i' "$dst" 2>/dev/null || true)
        if [ -n "$si" ] && [ "$si" = "$di" ]; then
            [ ! -e "$ad" ] || rm -f "$ad"
            return 0
        fi
        ss=$(stat -f '%z:%Fm' "$src" 2>/dev/null || true)
        ds=$(stat -f '%z:%Fm' "$dst" 2>/dev/null || true)
        if [ -n "$ss" ] && [ "$ss" = "$ds" ]; then
            [ ! -e "$ad" ] || rm -f "$ad"
            return 0
        fi
    fi
    mkdir -p "$dir"
    tmp="$dst.tmp-$$"
    rm -f "$tmp"
    /bin/cp -cp -- "$src" "$tmp" 2>/dev/null || /bin/cp -p -- "$src" "$tmp" || { rm -f "$tmp"; die "copy $src to $dst"; }
    rm -f "$ad"
    mv -f "$tmp" "$dst" || { rm -f "$tmp"; die "publish $dst"; }
}
sync_dir_files() {   # source folder, destination folder: clonefile for new/changed files, skip/delete AppleDouble and .DS_Store (pso/, aoc/)
    local src="$1" dst="$2" entry base
    if [ ! -d "$dst" ] || [ -z "$(ls -A "$dst" 2>/dev/null)" ]; then
        mkdir -p "$dst"
        /bin/cp -cRp -- "$src/." "$dst/" 2>/dev/null || /bin/cp -Rp -- "$src/." "$dst/" || die "copy $src to $dst"
        find "$dst" \( -name '._*' -o -name '.DS_Store' -o -name '*.tmp-*' \) -delete 2>/dev/null || true
        return 0
    fi
    for entry in "$src"/* "$src"/.*; do
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        base=${entry##*/}
        case "$base" in .|..|._*|.DS_Store|*.tmp-*) continue;; esac
        if [ -d "$entry" ] && [ ! -L "$entry" ]; then
            if [ -e "$dst/$base" ] && [ ! -d "$dst/$base" ]; then rm -f "$dst/$base"; fi
            sync_dir_files "$entry" "$dst/$base"
        else
            if [ -d "$dst/$base" ]; then rm -rf "$dst/$base"; fi
            sync_file "$entry" "$dst/$base"
        fi
    done
    for entry in "$dst"/* "$dst"/.*; do
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        base=${entry##*/}
        case "$base" in .|..) continue;; ._*|.DS_Store|*.tmp-*) rm -rf "$entry"; continue;; esac
        if [ ! -e "$src/$base" ] && [ ! -L "$src/$base" ]; then rm -rf "$entry"; fi
    done
}
sync_dir() {   # source folder, destination folder (legacy unpacked romfs/)
    if [ ! -d "$2" ] || [ -z "$(ls -A "$2" 2>/dev/null)" ]; then mkdir -p "$2"; /bin/cp -cRp -- "$1/." "$2/" || die "copy $1 to $2"
    else /usr/bin/rsync -a --delete -- "$1/" "$2/" || die "sync $1 to $2"; fi
}
sync_libraries() {   # shader libraries (a folder, or an NVN game's one file: dm/tools/shader_lib.py), the app's msl folder for them, their name there
    if [ -f "$1" ]; then
        rm -rf "${2:?}/$3"; mkdir -p "$2"
        sync_file "$1" "$2/$3.img"
    else
        rm -f "${2:?}/$3.img"; sync_dir "$1" "$2/$3"
    fi
}
sync_romfs() {   # the RomFS (an image file or a folder), the app folder it goes in
    if [ -f "$1" ]; then
        sync_file "$1" "$2/romfs.img"
        rm -rf "$2/romfs"; rm -f "$2/romfs.id"
    else
        sync_dir "$1" "$2/romfs"
        rm -f "$2/romfs.img" "$2/romfs.id"
    fi
}
if [ -n "$DM_RESOURCE_PROGRAMS" ]; then
    # A game of several programs (build_ipa.sh PROGRAMS_TSV): each program's RomFS, offline pages and nn::jit image in p<index>/, its shader libraries in msl/p<index>/, as the IPA has them (main.m)
    rm -rf "$APP/romfs" "$APP/romfs.img" "$APP/romfs.id" "$APP/html" "$APP/jit"   # one program's, from a project prepared for one program
    keep=' '
    while IFS=$'\t' read -r pn romfs marker shaders msldir data_dir; do
        mkdir -p "$APP/p$pn"
        sync_romfs "$romfs" "$APP/p$pn"
        sync_libraries "$shaders" "$APP/msl/p$pn" "$msldir"
        for old in "$APP/msl/p$pn/"*; do case "$old" in "$APP/msl/p$pn/$msldir"|"$APP/msl/p$pn/$msldir.img") ;; *) rm -rf "$old";; esac; done
        beside_romfs "${data_dir:-$(dirname "$romfs")}" "$APP/p$pn"
        keep="$keep p$pn "
    done < <(prog_rows)
    for old in "$APP"/p[0-9]* "$APP/msl/"*; do [ -e "$old" ] || continue; case "$keep" in *" $(basename "$old") "*) ;; *) rm -rf "$old";; esac; done
else
mkdir -p "$APP/msl"
# DM_COPY_ROMFS=NO: the game files stay out of the app (main.m takes Documents/romfs first, copied there once): a reinstall then sends the code and shaders, not the whole game
if [ "${DM_COPY_ROMFS:-YES}" = NO ]; then
    rm -rf "$APP/romfs" "$APP/romfs.img" "$APP/romfs.id"
    # the image's identity (dm/host/romfs_identity.h): main.m uses only a Documents/romfs.img that matches it; a RomFS folder has none yet (push_romfs.sh packs it), so no identity is written for it
    if [ -f "$DM_RESOURCE_ROMFS" ]; then
        python3 -I "$resource_dm/tools/romfs_image.py" --identity "$DM_RESOURCE_ROMFS" "${DM_RESOURCE_TITLE:-}" "${DM_RESOURCE_VERSION:-}" "${DM_RESOURCE_BUILD:-}" > "$APP/romfs.id" || die "identity of $DM_RESOURCE_ROMFS"
    fi
else sync_romfs "$DM_RESOURCE_ROMFS" "$APP"; fi
sync_libraries "$DM_RESOURCE_SHADERS" "$APP/msl" "$DM_RESOURCE_MSLDIR"
for old in "$APP/msl/"*; do
    case "$old" in "$APP/msl/$DM_RESOURCE_MSLDIR"|"$APP/msl/$DM_RESOURCE_MSLDIR.img") ;; *) rm -rf "$old";; esac
done
beside_romfs "${DM_RESOURCE_DATA_DIR:-$(dirname "$DM_RESOURCE_ROMFS")}" "$APP"
for old in "$APP"/p[0-9]*; do [ -d "$old" ] && rm -rf "$old"; done   # the programs of a project prepared for several
fi
if [ -n "$DM_RESOURCE_AOC" ]; then
    sync_dir_files "$DM_RESOURCE_AOC" "$APP/aoc"
else
    rm -rf "$APP/aoc"
fi
# The pipeline archive made offline (the shader pairs' bases, build_ipa.sh): the app hands <App>/pso to the host as DM_PSO_BUNDLE
if [ -n "$DM_RESOURCE_PSO" ]; then
    sync_dir_files "$DM_RESOURCE_PSO" "$APP/pso"
else
    rm -rf "$APP/pso"
fi
# The player's NX 18 Profile, which NX 18 Beam puts in every game it installs (DM_PROFILE_SEED, a build setting on its xcodebuild line; NX18Profile.swift applySeed): a folder with
# profile.stamp goes to <App>/NX18ProfileSeed; without one the app has none (a build after Beam's leaves no older seed behind)
if [ -n "${DM_PROFILE_SEED:-}" ] && [ -f "$DM_PROFILE_SEED/profile.stamp" ]; then
    mkdir -p "$APP/NX18ProfileSeed"; /usr/bin/rsync -a --delete -- "$DM_PROFILE_SEED/" "$APP/NX18ProfileSeed/" || die "copy the profile seed"
else
    rm -rf "$APP/NX18ProfileSeed"
fi
# The controls for all my games, which Beam puts beside it (DM_CONTROLS_SEED; LauncherSettings.swift NX18Controls.applySeed): a folder with controls.txt goes to
# <App>/NX18ControlsSeed; without one the app has none
if [ -n "${DM_CONTROLS_SEED:-}" ] && [ -f "$DM_CONTROLS_SEED/controls.txt" ]; then
    mkdir -p "$APP/NX18ControlsSeed"; /usr/bin/rsync -a --delete -- "$DM_CONTROLS_SEED/" "$APP/NX18ControlsSeed/" || die "copy the controls seed"
else
    rm -rf "$APP/NX18ControlsSeed"
fi
# This game's own controls from Beam's game page (DM_GAME_CONTROLS_SEED; TouchLayout.swift NX18TouchLayout.applySeed, LauncherSettings.swift NX18Controls.applyGameSeed): a folder
# with touch_layout.txt or controls.txt goes to <App>/NX18GameControlsSeed; without one the app has none
if [ -n "${DM_GAME_CONTROLS_SEED:-}" ] && { [ -f "$DM_GAME_CONTROLS_SEED/touch_layout.txt" ] || [ -f "$DM_GAME_CONTROLS_SEED/controls.txt" ]; }; then
    mkdir -p "$APP/NX18GameControlsSeed"; /usr/bin/rsync -a --delete -- "$DM_GAME_CONTROLS_SEED/" "$APP/NX18GameControlsSeed/" || die "copy the game controls seed"
else
    rm -rf "$APP/NX18GameControlsSeed"
fi
