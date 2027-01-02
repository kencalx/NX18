# Game profile (dm/games/<id>/): the host is built for it (make GAME=base game title ID, required: there is no default game). game_profile.h is generated from game.tsv into gen/<id>/; the chain version header dmsh_chain.h (one for every game) lives in dm/gfx/nvn
# without GAME only clean passes; anything else (a bare make too, whose default goal is the host) stops and lists the profiles
ifeq ($(strip $(GAME)),)
ifneq ($(filter-out clean,$(or $(MAKECMDGOALS),dmhost)),)
$(error GAME is not set: make GAME=<base game title ID>: $(shell python3 ../games/game.py list | awk -F'\t' '{printf "%s (%s)  ", $$1, $$3}'))
endif
endif
# A profile outside the repository (DM_GAMES_DIR, e.g. the NSP script's provisional profile) is reached through the symlink gen/<id>/profile: make cannot take paths with spaces.
# DM_GAMES_FIRST=1 (the NSP script's --provisional) takes it even when dm/games has the game
ifneq ($(strip $(GAME)),)
GAME_DIR := $(if $(and $(wildcard ../games/$(GAME)/game.tsv),$(if $(DM_GAMES_FIRST),,1)),../games/$(GAME),$(shell python3 ../games/game.py link $(GAME) gen/$(GAME)/profile >&2 && echo gen/$(GAME)/profile))
ifeq ($(GAME_DIR),)
$(error no game profile $(GAME) (neither in dm/games nor in DM_GAMES_DIR))
endif
endif
GAME_H = gen/$(GAME)/game_profile.h
include ../mac/min_os.mk
# -O2 as the other native code here (libvpx, dav1d, the launcher; the iOS host builds at -O2 too: dm/ios/project.yml GCC_OPTIMIZATION_LEVEL 2, not Xcode Release's -Os). Not -O3 (no measured gain over -O2).
# ThinLTO (-flto=thin, NX18_LTO=1) + PGO linker order file (-Wl,-order_file) pack hot 60-120 Hz code across host/NVN; hle_bigstack.c carries .alt_entry _dm_bigstack_ret and stays -fno-lto as defense-in-depth.
ARCH_CFLAGS := $(if $(filter arm64,$(shell uname -m)),-mcpu=apple-m1,)
CFLAGS=-O2 -g -Wall -Wno-unused-function -mmacosx-version-min=$(MACOS_MIN) $(ARCH_CFLAGS)
# One job per core unless the command line sets -j: the host and the libraries below build one object per source (GNU make 3.81, the system's, takes -j from MAKEFLAGS set here)
ifeq ($(filter -j%,$(MAKEFLAGS)),)
MAKEFLAGS += -j$(shell getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
endif
# Service-layer takeover hle_*.c files are included by wildcard: adding a file does not touch this line (avoids merge conflicts)
SRC=main.c loader.c hle.c crash.c stall.c probe.c thread.c frame_wg.c save_sync.c pgo.c runtime_profile.c memstat.m state_report.m haptics_apple.m pad_switch2_apple.m net_apple.m replay_clip.m dm_stream.m dm_ioreport.c dm_cssc.c $(sort $(wildcard hle_*.c)) front_mac.m web_apple.m entry.S
# NVN on Metal 4 + nn::vi (dm/gfx/; the OpenGL and Vulkan layers were removed in 0.5, see git 93c34371)
# Sources under dm/gfx, dm/gfx/nvn and dm/gfx/tex are included by wildcard (tests/ and metal/ do not go into the host): adding a file does not touch this line
GFX=$(sort $(wildcard ../gfx/*.c ../gfx/nvn/*.c ../gfx/nvn/*.m ../gfx/nvn/*.S ../gfx/tex/*.c ../gfx/tex/*.m))
# Third party: libvpx ships the VP8 and VP9 decoder sources (movie decoding, hle_movie.c), with its configuration headers in config/ (arm64, shared by Mac and iOS). Built separately into a static library, file by file, so host changes do not recompile it
VPX=../third_party/libvpx
VPX_SRC=$(sort $(shell find $(VPX) -name '*.c'))
VPX_OBJ=$(patsubst $(VPX)/%.c,gen/vpx/%.o,$(VPX_SRC))
VPX_LIB=gen/vpx/libvpx.a
gen/vpx/%.o: $(VPX)/%.c $(wildcard $(VPX)/config/*.h) ../mac/min_os.mk
	@mkdir -p $(dir $@)
	clang -O2 -g -mmacosx-version-min=$(MACOS_MIN) $(ARCH_CFLAGS) -I$(VPX) -I$(VPX)/config -c $< -o $@
$(VPX_LIB): $(VPX_OBJ)
	rm -f $@; ar rcs $@ $^
# Third party: dav1d, the AV1 decoder where VideoToolbox has none (hle_movie_av1.c), with its arm64 NEON assembly and its configuration in config/. Its *_tmpl.c files are built
# through the per-bit-depth wrappers in config/tmpl, and the assembly files other assembly files include (*_tmpl.S, util.S) are not built on their own: the list meson builds
DAV1D=../third_party/dav1d
DAV1D_SRC=$(sort $(filter-out %_tmpl.c,$(wildcard $(DAV1D)/src/*.c)) $(DAV1D)/src/arm/cpu.c $(wildcard $(DAV1D)/config/tmpl/*.c) \
          $(filter-out %_tmpl.S %/util.S,$(wildcard $(DAV1D)/src/arm/64/*.S)))
DAV1D_OBJ=$(patsubst $(DAV1D)/%,gen/dav1d/%.o,$(DAV1D_SRC))
DAV1D_LIB=gen/dav1d/libdav1d.a
DAV1D_H=$(wildcard $(DAV1D)/config/*.h $(DAV1D)/src/*.h $(DAV1D)/src/*_tmpl.c $(DAV1D)/src/arm/*.h $(DAV1D)/src/arm/asm.S $(DAV1D)/src/arm/64/*_tmpl.S $(DAV1D)/src/arm/64/util.S $(DAV1D)/include/*/*.h)
gen/dav1d/%.o: $(DAV1D)/% $(DAV1D_H) ../mac/min_os.mk
	@mkdir -p $(dir $@)
	clang -O2 -g -mmacosx-version-min=$(MACOS_MIN) $(ARCH_CFLAGS) -fvisibility=hidden -fomit-frame-pointer -fno-align-functions -I$(DAV1D) -I$(DAV1D)/include -I$(DAV1D)/config -c $< -o $@
$(DAV1D_LIB): $(DAV1D_OBJ)
	rm -f $@; ar rcs $@ $^
# Third party: Meta's Zstandard single-file decoder (zstddeclib.c + zstd.h, v1.6.0) for DMROMFS2 shader library and seekable RomFS decompression on macOS and iOS.
ZSTD=../third_party/zstd
ZSTD_OBJ=gen/zstd/zstddeclib.o
ZSTD_LIB=gen/zstd/libzstd.a
CFLAGS_ZSTD=-O3 -g -mmacosx-version-min=$(MACOS_MIN) $(ARCH_CFLAGS) -I$(ZSTD)
$(ZSTD_OBJ): $(ZSTD)/zstddeclib.c $(ZSTD)/zstd.h $(ZSTD)/zstd_errors.h ../mac/min_os.mk
	@mkdir -p $(dir $@)
	clang $(CFLAGS_ZSTD) -c $< -o $@
$(ZSTD_LIB): $(ZSTD_OBJ)
	rm -f $@; ar rcs $@ $^
# Third party: Eric Biggers's libdeflate (v1.27, decompressor + checksums) for whole-buffer DEFLATE/zlib/gzip HLE on macOS and iOS.
LIBDEFLATE=../third_party/libdeflate
LIBDEFLATE_SRC=$(addprefix $(LIBDEFLATE)/lib/,utils.c adler32.c crc32.c deflate_decompress.c zlib_decompress.c gzip_decompress.c arm/cpu_features.c x86/cpu_features.c)
LIBDEFLATE_OBJ=$(patsubst $(LIBDEFLATE)/%.c,gen/libdeflate/%.o,$(LIBDEFLATE_SRC))
LIBDEFLATE_LIB=gen/libdeflate/libdeflate.a
LIBDEFLATE_H=$(wildcard $(LIBDEFLATE)/*.h $(LIBDEFLATE)/lib/*.h $(LIBDEFLATE)/lib/arm/*.h $(LIBDEFLATE)/lib/x86/*.h)
CFLAGS_LIBDEFLATE=-O3 -g -mmacosx-version-min=$(MACOS_MIN) $(ARCH_CFLAGS) -fvisibility=hidden -I$(LIBDEFLATE)
gen/libdeflate/%.o: $(LIBDEFLATE)/%.c $(LIBDEFLATE_H) ../mac/min_os.mk
	@mkdir -p $(dir $@)
	clang $(CFLAGS_LIBDEFLATE) -c $< -o $@
$(LIBDEFLATE_LIB): $(LIBDEFLATE_OBJ)
	rm -f $@; ar rcs $@ $^
# Third party: Mattias Jansson's rpmalloc (v1.4.5, 64 KiB spans) for lock-free per-thread Unreal Engine small/medium allocation (hle_uemalloc.c, DM_RPMALLOC=1).
RPMALLOC=../third_party/rpmalloc
# NO_DAV1D=1 (the iOS build: dm/ios/tools/gen_build.py and compile_check.py) leaves dav1d out of the host: every supported iPhone and iPad (iPhone 18 on, iPad with M3 on) decodes
# AV1 in hardware, so hle_movie_av1.c (DM_NO_DAV1D) has VideoToolbox only. Every Mac build keeps it: an M1 or M2 Mac has no AV1 decoder
ifeq ($(NO_DAV1D),1)
DAV1D_CFLAGS = -DDM_NO_DAV1D
DAV1D_LINK =
else
DAV1D_CFLAGS = -I$(DAV1D)/include
DAV1D_LINK = $(DAV1D_LIB)
endif
# The host's own Metal shaders (dm/gfx/msl/*.metal) compiled for MSL_SDK into gen/msl-<sdk>/host_msl_gen.h (dm/gfx/tools/host_msl.py; dm/gfx/nvn/host_msl.m loads them), so the host
# compiles no MSL at run time. The iOS build (dm/ios/tools/gen_build.py) makes it with MSL_SDK=iphoneos, for the app's deployment target (MSL_MIN_iphoneos, as project.yml)
MSL_SDK ?= macosx
MSL_MIN_macosx = $(MACOS_MIN)
MSL_MIN_iphoneos = 27.2
MSL_SRC = $(sort $(wildcard ../gfx/msl/*.metal))
MSL_H = gen/msl-$(MSL_SDK)/host_msl_gen.h
# Recheck the toolchain and target on every build; the generator keeps the header unchanged when its inputs match.
$(MSL_H): $(MSL_SRC) ../gfx/tools/host_msl.py FORCE
	python3 ../gfx/tools/host_msl.py --sdk $(MSL_SDK) $(if $(MSL_MIN_$(MSL_SDK)),--min $(MSL_MIN_$(MSL_SDK))) $@ $(MSL_SRC)
.PHONY: host_msl
host_msl: $(MSL_H)
.DEFAULT_GOAL := dmhost   # The header generation rules are written first below, so the default goal must be stated explicitly (otherwise make only generates the headers and does not build the host)
.PHONY: game_profile
game_profile: $(GAME_H)
# Regenerated on every make (FORCE): the same GAME can come from another profile folder (DM_GAMES_FIRST), whose game.tsv may be older than the header; game.py writes it only when it changes
$(GAME_H): $(GAME_DIR)/game.tsv ../games/game.py FORCE
	@python3 ../games/game.py header $(GAME) $@
.PHONY: FORCE
FORCE:
# The host: one object per source in gen/<id>/obj (dm.h includes the profile header, so every game has its own), compiled on every core, then linked into gen/<id>/dmhost with
# the same flags (as clang's one-step compile and link gives each of its jobs the whole line) and its dSYM made from the objects, as clang does after its own link. Each object
# lists the headers its source read (-MMD; -MP: a removed header is no error), so an edit rebuilds the objects that include it and the link; the Makefile (CFLAGS, these lines)
# rebuilds them all. The generated headers come first (order-only: the dependency files name them for the sources that read them). The NSP script builds gen/<id>/dmhost and takes it
# Optional out-of-tree ZeroTier userspace Virtual-LAN stack (/Volumes/LaCie/tools/libzt; dm/tools/build_libzt.sh).
LIBZT_DIR ?= /Volumes/LaCie/tools/libzt
ifneq ($(and $(wildcard $(LIBZT_DIR)/macosx/libzt.a),$(wildcard $(LIBZT_DIR)/include/ZeroTierSockets.h)),)
LIBZT_CFLAGS = -DNX18_HAS_LIBZT=1 -I$(LIBZT_DIR)/include
LIBZT_DEP = $(LIBZT_DIR)/macosx/libzt.a
LIBZT_LINK = $(LIBZT_DIR)/macosx/libzt.a -lc++
else
LIBZT_CFLAGS =
LIBZT_DEP =
LIBZT_LINK =
endif
HOST_CFLAGS = $(CFLAGS) -I../gfx/nvn/include -I$(dir $(MSL_H)) -I$(dir $(GAME_H)) -I$(VPX) $(DAV1D_CFLAGS) $(LIBZT_CFLAGS) -DDM_ZSTD=1 -DDM_LIBDEFLATE=1 -DDM_RPMALLOC=1 -DDM_ACCELERATE=1 -DNX18_HAS_BIGSTACK=1 -I$(ZSTD) -I$(LIBDEFLATE) -I$(RPMALLOC) -I../third_party/stb_vorbis -fobjc-arc $(PGO_FLAGS)
# Profile-guided optimization of the host's C / ObjC (docs/development.md, PGO): the committed profile dm/pgo/host.profdata (dm/tools/pgo.py trains and merges it), the one
# build option NX18_PGO (environment or make variable): unset or 1 = use the profile when it is there and this toolchain reads it; 0 = off; gen = the training build, instrumented
# (-fprofile-instr-generate; pgo.c writes the counts). Only the host's own objects take it, not libvpx or dav1d. A stale profile only warns (-Wprofile-instr-out-of-date: the functions
# changed since it was made run unprofiled); one this llvm-profdata cannot read is left out with a note, so the build never fails on it. gen_build.py takes the same choice to iOS
NX18_PGO ?= 1
NX18_LTO ?= 1
PGO_PROF = ../pgo/host.profdata
ifeq ($(NX18_PGO),gen)
PGO_FLAGS = -fprofile-instr-generate -DDM_PGO_GEN=1
else ifneq ($(and $(filter-out 0,$(NX18_PGO)),$(wildcard $(PGO_PROF))),)
PGO_OK := $(shell xcrun llvm-profdata show $(PGO_PROF) >/dev/null 2>&1 && echo 1)
ifeq ($(PGO_OK),1)
PGO_FLAGS = -fprofile-instr-use=$(PGO_PROF) -Wno-profile-instr-unprofiled   # files the profile has no function of build as before: no line for each
PGO_DEP = $(PGO_PROF)
else
$(info PGO: $(PGO_PROF) is not readable by this toolchain's llvm-profdata (xcrun llvm-profdata show): building without it; retrain it with dm/tools/pgo.py)
endif
endif
PGO_MODE = $(if $(filter gen,$(NX18_PGO)),gen,$(if $(PGO_DEP),use,off))
ifeq ($(and $(filter-out gen,$(NX18_PGO)),$(filter-out 0,$(NX18_LTO))),)
LTO_MODE = off
LTO_CFLAGS =
LTO_LDFLAGS =
else
LTO_MODE = thin
LTO_CFLAGS = -flto=thin
LTO_LDFLAGS = -flto=thin -Wl,-cache_path_lto,gen/lto-cache
endif
LTO_SKIP = hle_bigstack.c
RPMALLOC_OBJ = gen/rpmalloc/rpmalloc$(if $(filter thin,$(LTO_MODE)),-lto,).o
RPMALLOC_LIB = gen/rpmalloc/librpmalloc$(if $(filter thin,$(LTO_MODE)),-lto,).a
CFLAGS_RPMALLOC = -O3 -g -mmacosx-version-min=$(MACOS_MIN) $(ARCH_CFLAGS) $(LTO_CFLAGS) -fvisibility=hidden -DENABLE_OVERRIDE=0 -DENABLE_PRELOAD=0 -I$(RPMALLOC)
$(RPMALLOC_OBJ): $(RPMALLOC)/rpmalloc.c $(RPMALLOC)/rpmalloc.h ../mac/min_os.mk
	@mkdir -p $(dir $@)
	clang $(CFLAGS_RPMALLOC) -c $< -o $@
$(RPMALLOC_LIB): $(RPMALLOC_OBJ)
	rm -f $@; ar rcs $@ $^
ifeq ($(PGO_MODE),use)
ORDER_FILE = gen/pgo/host.order
ORDER_LDFLAGS = -Wl,-order_file,$(ORDER_FILE)
else
ORDER_FILE =
ORDER_LDFLAGS =
endif
# Each mode keeps objects of its own (the training build's are instrumented), and gen/<id>/pgo_mode, rewritten only when the mode changes, relinks the host when it does
PGO_OBJ = $(if $(filter use,$(PGO_MODE)),,-pgo$(PGO_MODE))$(if $(filter thin,$(LTO_MODE)),,-nolto)
HOST_FRAMEWORKS = -framework Cocoa -framework Network -framework WebKit -framework UserNotifications -framework QuartzCore -framework CoreText -framework Metal -framework MetalFX -framework GameController -framework CoreBluetooth -framework IOBluetooth -framework CoreHaptics -framework IOKit -framework Accelerate -framework AudioToolbox -framework CoreAudio -framework CoreFoundation -framework AVFoundation -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework ImageIO -framework UniformTypeIdentifiers -framework StateReporting -framework MetricKit -framework CoreML -framework IOSurface
HOST_SRC = $(SRC) $(GFX)
# The in-game menu (dm/mac/GameMenuMac.swift: the iPhone's panel over the game window, front_mac.m opens it): one Swift object for every game (no profile header in it), compiled
# whole-module with the iOS menu's rows and panel and the launcher's model they need, and linked into the host with the system's Swift runtime. The C it calls is in the bridging header
MENU_SWIFT = ../mac/GameMenuMac.swift $(addprefix ../ios/Sources/,GameMenu.swift GameMenuPanel.swift LauncherSettings.swift LauncherRow.swift LauncherPanel.swift LauncherFocus.swift \
             NXFont.swift NX18Look.swift NX18Glass.swift NXButtonGlyph.swift NXButtonGlyphData.swift NX18Card.swift NX18Profile.swift GameDocuments.swift \
             GameDocumentsViewer.swift LauncherGuideFiles.swift)
MENU_H = ../mac/GameMenuMac-Bridging.h ../ios/Sources/DmGameMenu.h game_menu_input.h dm_input.h
MENU_OBJ = gen/menu/game_menu.o
MENU_SDK := $(shell xcrun --show-sdk-path 2>/dev/null)
MENU_LIBS = -L$(MENU_SDK)/usr/lib/swift -framework SwiftUI -framework Combine -framework PDFKit -framework AuthenticationServices -framework Security   # PDFKit: Manual & documents' PDFs (GameDocumentsViewer.swift); AuthenticationServices/Security: NX18Card.swift
$(MENU_OBJ): $(MENU_SWIFT) $(MENU_H) Makefile ../mac/min_os.mk
	@mkdir -p $(dir $@)
	xcrun swiftc -c -wmo -O -g -swift-version 6 -parse-as-library -sdk $(MENU_SDK) -target arm64-apple-macos$(MACOS_MIN) -module-name DmGameMenu -module-cache-path gen/menu/cache -import-objc-header ../mac/GameMenuMac-Bridging.h -o $@ $(MENU_SWIFT)
.PHONY: game_menu
game_menu: $(MENU_OBJ)
ifneq ($(filter ../%,$(filter-out ../gfx/%,$(HOST_SRC))),)
$(error host sources outside dm/host and dm/gfx need an object rule: $(filter ../%,$(filter-out ../gfx/%,$(HOST_SRC))))
endif
OBJ_DIR = gen/$(GAME)/obj$(PGO_OBJ)
PGO_STAMP = gen/$(GAME)/pgo_mode
$(PGO_STAMP): FORCE
	@mkdir -p $(dir $@); echo '$(PGO_MODE)-$(LTO_MODE)' | cmp -s - $@ || echo '$(PGO_MODE)-$(LTO_MODE)' > $@
ifneq ($(ORDER_FILE),)
$(ORDER_FILE): $(PGO_PROF) ../tools/pgo.py
	@mkdir -p $(dir $@)
	@python3 ../tools/pgo.py order --profile $(PGO_PROF) -o $@ >/dev/null
endif
HOST_OBJ = $(foreach s,$(HOST_SRC),$(if $(filter ../gfx/%,$(s)),$(OBJ_DIR)/gfx/$(s:../gfx/%=%).o,$(OBJ_DIR)/host/$(s).o))   # the line's order: the link lays code out in it
HOST_BIN = gen/$(GAME)/dmhost
$(OBJ_DIR)/host/%.o: % Makefile ../mac/min_os.mk $(PGO_DEP) | $(GAME_H) $(MSL_H)
	@mkdir -p $(dir $@)
	clang $(HOST_CFLAGS) $(if $(filter $(LTO_SKIP) %.S,$<),,$(LTO_CFLAGS)) -MMD -MP -c $< -o $@
$(OBJ_DIR)/gfx/%.o: ../gfx/% Makefile ../mac/min_os.mk $(PGO_DEP) | $(GAME_H) $(MSL_H)
	@mkdir -p $(dir $@)
	clang $(HOST_CFLAGS) $(if $(filter %.S,$<),,$(LTO_CFLAGS)) -MMD -MP -c $< -o $@
$(HOST_BIN): $(HOST_OBJ) $(MENU_OBJ) $(VPX_LIB) $(DAV1D_LINK) $(ZSTD_LIB) $(LIBDEFLATE_LIB) $(RPMALLOC_LIB) $(LIBZT_DEP) $(PGO_STAMP) $(ORDER_FILE) Makefile ../mac/min_os.mk
	clang $(HOST_CFLAGS) $(LTO_LDFLAGS) $(ORDER_LDFLAGS) -Wl,-dead_strip -o $@ $(HOST_OBJ) $(MENU_OBJ) $(VPX_LIB) $(DAV1D_LINK) $(ZSTD_LIB) $(LIBDEFLATE_LIB) $(RPMALLOC_LIB) $(LIBZT_LINK) $(HOST_FRAMEWORKS) $(MENU_LIBS)
	dsymutil $@
ifneq ($(strip $(GAME)),)
-include $(HOST_OBJ:.o=.d)
endif
# dm/host/dmhost (what the run commands, regress.py and CI start) is a copy of this game's gen/<id>/dmhost with its dSYM, made again whenever the two differ: another game's or
# an older build's (make's whole-second times could not tell two games' builds in one second apart)
dmhost: $(HOST_BIN) FORCE
	@cmp -s $(HOST_BIN) $@ || { rm -rf $@ $@.dSYM && cp $(HOST_BIN) $@ && cp -R $(HOST_BIN).dSYM $@.dSYM; }
clean:   # the host and everything make generates for it (gen/: the profile headers, each game's objects and host, and the libvpx and dav1d builds; dmhost_* and *.dSYM beside them, as in .gitignore)
	rm -rf gen dmhost dmhost_* *.dSYM
.PHONY: clean
