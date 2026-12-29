#include "nx18_spvc.h"

#include "spirv_glsl.hpp"
#include "spirv_msl.hpp"
#include "spirv_parser.hpp"

#include <cstdlib>
#include <cstring>
#include <exception>
#include <string>
#include <vector>

#define NX18_SPVC_EXPORT __attribute__((visibility("default")))

namespace {

void set_err(char *err_buf, size_t err_cap, const char *msg)
{
	if (!err_buf || err_cap == 0)
		return;
	if (!msg)
		msg = "unknown error";
	size_t n = std::strlen(msg);
	if (n >= err_cap)
		n = err_cap - 1;
	std::memcpy(err_buf, msg, n);
	err_buf[n] = '\0';
}

int return_string(const std::string &src, char **out_str, size_t *out_len,
                  char *err_buf, size_t err_cap)
{
	char *buf = static_cast<char *>(std::malloc(src.size() + 1));
	if (!buf)
	{
		set_err(err_buf, err_cap, "out of memory allocating SPIRV-Cross output");
		return -2;
	}
	if (!src.empty())
		std::memcpy(buf, src.data(), src.size());
	buf[src.size()] = '\0';
	*out_str = buf;
	if (out_len)
		*out_len = src.size();
	return 0;
}

int read_spirv_words(const uint8_t *spv_bytes, size_t spv_len,
                     std::vector<uint32_t> &words,
                     char *err_buf, size_t err_cap)
{
	if (!spv_bytes || spv_len < 20 || (spv_len & 3) != 0)
	{
		set_err(err_buf, err_cap, "invalid SPIR-V buffer (null, too short, or not 4-byte aligned)");
		return -1;
	}
	words.resize(spv_len / 4);
	std::memcpy(words.data(), spv_bytes, spv_len);
	return 0;
}

} // namespace

extern "C" {

NX18_SPVC_EXPORT int nx18_spvc_compile_msl(const uint8_t *spv_bytes, size_t spv_len,
                                           int pad_fragment_output, int emit_wrap_ops,
                                           char **out_msl, size_t *out_msl_len,
                                           char *err_buf, size_t err_cap)
{
	if (err_buf && err_cap > 0)
		err_buf[0] = '\0';
	if (out_msl)
		*out_msl = nullptr;
	if (out_msl_len)
		*out_msl_len = 0;
	if (!out_msl)
	{
		set_err(err_buf, err_cap, "out_msl is null");
		return -1;
	}

	std::vector<uint32_t> words;
	if (int rc = read_spirv_words(spv_bytes, spv_len, words, err_buf, err_cap); rc != 0)
		return rc;

	try
	{
		spirv_cross::Parser parser(std::move(words));
		parser.parse();

		spirv_cross::CompilerMSL compiler(std::move(parser.get_parsed_ir()));

		// Match `spirv-cross --msl --msl-version 30200 --msl-argument-buffers
		// --msl-texture-buffer-native [--msl-pad-fragment-output]` in main.cpp.
		auto msl_opts = compiler.get_msl_options();
		msl_opts.msl_version = spirv_cross::CompilerMSL::Options::make_msl_version(3, 2, 0);
		msl_opts.argument_buffers = true;
		msl_opts.argument_buffers_tier = spirv_cross::CompilerMSL::Options::ArgumentBuffersTier::Tier1;
		msl_opts.texture_buffer_native = true;
		msl_opts.pad_fragment_output_components = (pad_fragment_output != 0);
		msl_opts.ios_support_base_vertex_instance = true;
		msl_opts.emit_wrap_ops = (emit_wrap_ops != 0);
		compiler.set_msl_options(msl_opts);

		std::string msl = compiler.compile();
		return return_string(msl, out_msl, out_msl_len, err_buf, err_cap);
	}
	catch (const std::exception &e)
	{
		set_err(err_buf, err_cap, e.what());
		return -3;
	}
	catch (...)
	{
		set_err(err_buf, err_cap, "unknown C++ exception in SPIRV-Cross MSL compilation");
		return -3;
	}
}

NX18_SPVC_EXPORT int nx18_spvc_compile_glsl450(const uint8_t *spv_bytes, size_t spv_len,
                                               char **out_glsl, size_t *out_glsl_len,
                                               char *err_buf, size_t err_cap)
{
	if (err_buf && err_cap > 0)
		err_buf[0] = '\0';
	if (out_glsl)
		*out_glsl = nullptr;
	if (out_glsl_len)
		*out_glsl_len = 0;
	if (!out_glsl)
	{
		set_err(err_buf, err_cap, "out_glsl is null");
		return -1;
	}

	std::vector<uint32_t> words;
	if (int rc = read_spirv_words(spv_bytes, spv_len, words, err_buf, err_cap); rc != 0)
		return rc;

	try
	{
		spirv_cross::Parser parser(std::move(words));
		parser.parse();

		spirv_cross::CompilerGLSL compiler(std::move(parser.get_parsed_ir()));

		// Match `spirv-cross <spv> --version 450` in main.cpp.
		auto opts = compiler.get_common_options();
		opts.version = 450;
		opts.es = false;
		compiler.set_common_options(opts);

		uint32_t dummy_sampler = compiler.build_dummy_sampler_for_combined_images();
		if (dummy_sampler != 0)
		{
			compiler.set_decoration(dummy_sampler, spv::DecorationDescriptorSet, 0);
			compiler.set_decoration(dummy_sampler, spv::DecorationBinding, 0);
		}

		compiler.build_combined_image_samplers();
		for (auto &remap : compiler.get_combined_image_samplers())
		{
			compiler.set_name(remap.combined_id,
			                  "SPIRV_Cross_Combined" + compiler.get_name(remap.image_id) +
			                      compiler.get_name(remap.sampler_id));
		}

		std::string glsl = compiler.compile();
		return return_string(glsl, out_glsl, out_glsl_len, err_buf, err_cap);
	}
	catch (const std::exception &e)
	{
		set_err(err_buf, err_cap, e.what());
		return -3;
	}
	catch (...)
	{
		set_err(err_buf, err_cap, "unknown C++ exception in SPIRV-Cross GLSL 450 compilation");
		return -3;
	}
}

NX18_SPVC_EXPORT void nx18_spvc_free(char *ptr)
{
	std::free(ptr);
}

} // extern "C"
