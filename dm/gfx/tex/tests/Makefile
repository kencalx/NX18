# Texture sub-module unit tests (seconds): make run
CFLAGS = -O2 -g -Wall -Wextra
# SAN: extra compiler flags, O: the output folder (with a trailing slash) of a sanitizer or coverage build (make asan and make coverage below set both); both empty otherwise
SAN ?=
O ?=
CLANG = clang $(SAN)
$(O)t_tex: t_tex.c ../nvn_deswizzle.c ../nvn_deswizzle.h ../../nvn/nvn_tex.c ../../nvn/nvn_tex.h
	$(CLANG) $(CFLAGS) -o $@ t_tex.c ../nvn_deswizzle.c ../../nvn/nvn_tex.c -lm
$(O)t_fmt_mtl: t_fmt_mtl.m ../nvn_fmt_mtl.c ../nvn_fmt_mtl.h
	$(CLANG) $(CFLAGS) -fobjc-arc -o $@ t_fmt_mtl.m ../nvn_fmt_mtl.c -framework Metal -framework Foundation
$(O)t_w34_view_pool_apple11: t_w34_view_pool_apple11.m
	$(CLANG) $(CFLAGS) -fobjc-arc -o $@ t_w34_view_pool_apple11.m -framework Metal -framework Foundation
$(O)t_w35_view_pool_pcm_fb: t_w35_view_pool_pcm_fb.m
	$(CLANG) $(CFLAGS) -fobjc-arc -o $@ t_w35_view_pool_pcm_fb.m -framework Metal -framework Foundation
$(O)t_w36_argtable_present_cache: t_w36_argtable_present_cache.m
	$(CLANG) $(CFLAGS) -fobjc-arc -o $@ t_w36_argtable_present_cache.m -framework Metal -framework Foundation
$(O)t_w37_archive_and_viewpool: t_w37_archive_and_viewpool.m
	$(CLANG) $(CFLAGS) -fobjc-arc -o $@ t_w37_archive_and_viewpool.m -framework Metal -framework Foundation
$(O)t_w38_msl_file_slab: t_w38_msl_file_slab.m ../../nvn/msl_image.h ../../../host/romfs_image.h ../../../host/dm_zstd.h ../../../third_party/zstd/zstddeclib.c
	$(CLANG) $(CFLAGS) -Wno-unused-function -DDM_ZSTD=1 -I../../nvn -I../../../host -I../../../third_party/zstd -fobjc-arc -o $@ t_w38_msl_file_slab.m ../../../third_party/zstd/zstddeclib.c -framework Metal -framework Foundation -lpthread
$(O)t_w39_metal4_rt_clear_and_fit_views: t_w39_metal4_rt_clear_and_fit_views.m
	$(CLANG) $(CFLAGS) -fobjc-arc -o $@ t_w39_metal4_rt_clear_and_fit_views.m -framework Metal -framework Foundation
$(O)t_w40_metal4_zero_objc_views: t_w40_metal4_zero_objc_views.m
	$(CLANG) $(CFLAGS) -fobjc-arc -o $@ t_w40_metal4_zero_objc_views.m -framework Metal -framework Foundation
$(O)t_w41_draw_vbuf_rec_diet: t_w41_draw_vbuf_rec_diet.m
	$(CLANG) $(CFLAGS) -fobjc-arc -o $@ t_w41_draw_vbuf_rec_diet.m -framework Metal -framework Foundation
$(O)t_w42_metal4_deswz_alias_u0: t_w42_metal4_deswz_alias_u0.m ../nvn_deswizzle.c ../nvn_deswizzle.h ../../nvn/nvn_tex.c ../../nvn/nvn_tex.h ../../nvn/nvn_hmap.h ../../msl/deswz.metal
	$(CLANG) $(CFLAGS) -Wno-unused-function -I.. -I../../nvn -I../../nvn/include -fobjc-arc -o $@ t_w42_metal4_deswz_alias_u0.m ../nvn_deswizzle.c ../../nvn/nvn_tex.c -framework Metal -framework Foundation
$(O)t_w43_gmem_radix_icb_bindless: t_w43_gmem_radix_icb_bindless.m ../../nvn/dmsh_abi.h ../../msl/mdx.metal
	$(CLANG) $(CFLAGS) -Wno-unused-function -I../../nvn -fobjc-arc -o $@ t_w43_gmem_radix_icb_bindless.m -framework Metal -framework Foundation
$(O)t_w44_deswz_batch_sparse: t_w44_deswz_batch_sparse.m ../nvn_deswizzle_gpu.m ../nvn_deswizzle_gpu.h ../nvn_deswizzle.c ../nvn_deswizzle.h ../../nvn/nvn_tex.c ../../nvn/nvn_tex.h ../../nvn/host_msl.h ../../msl/deswz.metal
	$(CLANG) $(CFLAGS) -Wno-unused-function -I.. -I../../nvn -I../../nvn/include -fobjc-arc -o $@ t_w44_deswz_batch_sparse.m ../nvn_deswizzle_gpu.m ../nvn_deswizzle.c ../../nvn/nvn_tex.c -framework Metal -framework Foundation
$(O)t_w45_rec_encode_diet: t_w45_rec_encode_diet.m ../../nvn/nvn_rec.h ../../../host/dm_spin.h ../../../host/dm_line.h
	$(CLANG) $(CFLAGS) -Wno-unused-function -I../../../host -fobjc-arc -o $@ t_w45_rec_encode_diet.m -framework Metal -framework Foundation -framework QuartzCore -lpthread
$(O)t_w46_dirty_queue_diet: t_w46_dirty_queue_diet.m ../../nvn/nvn_dirty.c ../../nvn/nvn_dirty.h ../../nvn/nvn_obj.h ../../nvn/nvn_hmap.h ../../../host/dm_line.h
	$(CLANG) $(CFLAGS) -Wno-unused-function -I../../nvn -I../../nvn/include -I../../../host -I../../../host/tests/memory_profile -fobjc-arc -o $@ t_w46_dirty_queue_diet.m -framework Foundation -framework QuartzCore -lpthread
run: t_tex t_fmt_mtl t_w34_view_pool_apple11 t_w35_view_pool_pcm_fb t_w36_argtable_present_cache t_w37_archive_and_viewpool t_w38_msl_file_slab t_w39_metal4_rt_clear_and_fit_views t_w40_metal4_zero_objc_views t_w41_draw_vbuf_rec_diet t_w42_metal4_deswz_alias_u0 t_w43_gmem_radix_icb_bindless t_w44_deswz_batch_sparse t_w45_rec_encode_diet t_w46_dirty_queue_diet
	./t_fmt_mtl && ./t_tex && ./t_w34_view_pool_apple11 && ./t_w35_view_pool_pcm_fb && ./t_w36_argtable_present_cache && ./t_w37_archive_and_viewpool && ./t_w38_msl_file_slab && ./t_w39_metal4_rt_clear_and_fit_views && ./t_w40_metal4_zero_objc_views && ./t_w41_draw_vbuf_rec_diet && ./t_w42_metal4_deswz_alias_u0 && ./t_w43_gmem_radix_icb_bindless && ./t_w44_deswz_batch_sparse && ./t_w45_rec_encode_diet && ./t_w46_dirty_queue_diet
.PHONY: run
# ASan and UBSan (../../../sanitizers/sanitizers.mk): the CPU test t_tex, built into asan/ (t_fmt_mtl creates Metal textures and stays local)
include ../../../sanitizers/sanitizers.mk
.PHONY: asan
asan:
	@$(call san_fresh,asan,$(ASAN_FLAGS))
	$(MAKE) O=asan/ SAN="$(ASAN_FLAGS)" asan/t_tex
	$(ASAN_ENV) ./asan/t_tex
# Line coverage (../../../sanitizers/coverage.mk): t_tex built into cov/ with COV_FLAGS and run; writes cov/coverage.lcov
include ../../../sanitizers/coverage.mk
.PHONY: coverage
coverage:
	@$(call san_fresh,cov,$(COV_FLAGS))
	rm -rf cov/prof
	$(MAKE) O=cov/ SAN="$(COV_FLAGS)" cov/t_tex
	-LLVM_PROFILE_FILE="$(call cov_profile,cov)" ./cov/t_tex
	@$(call cov_export,cov)
