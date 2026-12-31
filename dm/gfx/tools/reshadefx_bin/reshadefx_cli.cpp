// Standalone POSIX/macOS CLI wrapper around crosire/reshade's platform-independent
// ReShade FX compiler (effect_preprocessor + effect_parser + effect_codegen_spirv).
// Built by dm/gfx/tools/reshadefx_bin/build.sh into universal arm64+x86_64 binary `reshadefx`.
#include "effect_codegen.hpp"
#include "effect_module.hpp"
#include "effect_parser.hpp"
#include "effect_preprocessor.hpp"

#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <sstream>
#include <string>
#include <vector>

#ifndef RESHADEFX_VERSION_STR
#define RESHADEFX_VERSION_STR "v6.9.1"
#endif
#ifndef RESHADEFX_COMMIT_STR
#define RESHADEFX_COMMIT_STR "564c6c1b0c5fe5861ce3adc3ce8573ef9ecd492a"
#endif

static std::string json_escape(const std::string &s) {
    std::string out;
    out.reserve(s.size() + 8);
    for (unsigned char c : s) {
        switch (c) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20) {
                    char buf[8];
                    std::snprintf(buf, sizeof(buf), "\\u%04x", static_cast<unsigned>(c));
                    out += buf;
                } else {
                    out.push_back(static_cast<char>(c));
                }
                break;
        }
    }
    return out;
}

static const char *shader_type_name(reshadefx::shader_type t) {
    switch (t) {
        case reshadefx::shader_type::vertex: return "vertex";
        case reshadefx::shader_type::pixel: return "pixel";
        case reshadefx::shader_type::compute: return "compute";
        default: return "unknown";
    }
}

static void write_reflection_json(
    std::ostream &os,
    const reshadefx::effect::effect_module &mod,
    const std::string &selected_entry) {
    os << "{\n";
    os << "  \"version\": \"" << json_escape(RESHADEFX_VERSION_STR) << "\",\n";
    os << "  \"selected_entry_point\": \"" << json_escape(selected_entry) << "\",\n";
    os << "  \"total_uniform_size\": " << mod.total_uniform_size << ",\n";

    os << "  \"entry_points\": [";
    for (size_t i = 0; i < mod.entry_points.size(); ++i) {
        if (i) os << ", ";
        os << "{\"name\": \"" << json_escape(mod.entry_points[i].first)
           << "\", \"stage\": \"" << shader_type_name(mod.entry_points[i].second) << "\"}";
    }
    os << "],\n";

    os << "  \"textures\": [";
    for (size_t i = 0; i < mod.textures.size(); ++i) {
        if (i) os << ", ";
        const auto &t = mod.textures[i];
        os << "{\"name\": \"" << json_escape(t.name)
           << "\", \"unique_name\": \"" << json_escape(t.unique_name)
           << "\", \"semantic\": \"" << json_escape(t.semantic) << "\"}";
    }
    os << "],\n";

    os << "  \"samplers\": [";
    for (size_t i = 0; i < mod.samplers.size(); ++i) {
        if (i) os << ", ";
        const auto &s = mod.samplers[i];
        os << "{\"name\": \"" << json_escape(s.name)
           << "\", \"unique_name\": \"" << json_escape(s.unique_name)
           << "\", \"texture_name\": \"" << json_escape(s.texture_name)
           << "\", \"srgb\": " << (s.srgb ? "true" : "false") << "}";
    }
    os << "],\n";

    os << "  \"uniforms\": [";
    for (size_t i = 0; i < mod.uniforms.size(); ++i) {
        if (i) os << ", ";
        const auto &u = mod.uniforms[i];
        os << "{\"name\": \"" << json_escape(u.name)
           << "\", \"offset\": " << u.offset
           << ", \"size\": " << u.size << "}";
    }
    os << "],\n";

    os << "  \"techniques\": [";
    for (size_t i = 0; i < mod.techniques.size(); ++i) {
        if (i) os << ", ";
        const auto &tech = mod.techniques[i];
        os << "{\"name\": \"" << json_escape(tech.name) << "\", \"passes\": [";
        for (size_t j = 0; j < tech.passes.size(); ++j) {
            if (j) os << ", ";
            const auto &p = tech.passes[j];
            os << "{\"name\": \"" << json_escape(p.name)
               << "\", \"vs\": \"" << json_escape(p.vs_entry_point)
               << "\", \"ps\": \"" << json_escape(p.ps_entry_point)
               << "\", \"cs\": \"" << json_escape(p.cs_entry_point) << "\"}";
        }
        os << "]}";
    }
    os << "]\n";
    os << "}\n";
}

static void print_usage(const char *argv0) {
    std::cerr << "usage: " << argv0
              << " <input.fx> -o <out.spv> [--entry <name>] [-I <dir>]... [-D <K=V>]... [--json <reflect.json>] [--width N] [--height N] [--version]\n";
}

int main(int argc, char *argv[]) {
    std::string input_file;
    std::string output_file;
    std::string entry_point;
    std::string json_file;
    std::string width = "1920";
    std::string height = "1080";
    std::vector<std::string> include_dirs;
    std::vector<std::pair<std::string, std::string>> defines;

    for (int i = 1; i < argc; ++i) {
        const char *arg = argv[i];
        if (std::strcmp(arg, "-h") == 0 || std::strcmp(arg, "--help") == 0) {
            print_usage(argv[0]);
            return 0;
        }
        if (std::strcmp(arg, "--version") == 0 || std::strcmp(arg, "--revision") == 0) {
            std::cout << "reshadefx " << RESHADEFX_VERSION_STR << " (" << RESHADEFX_COMMIT_STR << ")\n";
            return 0;
        }
        if (std::strcmp(arg, "-o") == 0 || std::strcmp(arg, "-Fo") == 0 ||
            std::strcmp(arg, "--entry") == 0 || std::strcmp(arg, "-E") == 0 ||
            std::strcmp(arg, "--json") == 0 || std::strcmp(arg, "--width") == 0 ||
            std::strcmp(arg, "--height") == 0 || std::strcmp(arg, "-I") == 0 ||
            std::strcmp(arg, "-D") == 0) {
            if (i + 1 >= argc) {
                std::cerr << "error: missing value for " << arg << "\n";
                return 1;
            }
            const char *val = argv[++i];
            if (std::strcmp(arg, "-o") == 0 || std::strcmp(arg, "-Fo") == 0) {
                output_file = val;
            } else if (std::strcmp(arg, "--entry") == 0 || std::strcmp(arg, "-E") == 0) {
                entry_point = val;
            } else if (std::strcmp(arg, "--json") == 0) {
                json_file = val;
            } else if (std::strcmp(arg, "--width") == 0) {
                width = val;
            } else if (std::strcmp(arg, "--height") == 0) {
                height = val;
            } else if (std::strcmp(arg, "-I") == 0) {
                include_dirs.emplace_back(val);
            } else {
                std::string kv = val;
                size_t eq = kv.find('=');
                if (eq == std::string::npos) {
                    defines.emplace_back(kv, "1");
                } else {
                    defines.emplace_back(kv.substr(0, eq), kv.substr(eq + 1));
                }
            }
        } else if (arg[0] == '-') {
            std::cerr << "error: unknown option: " << arg << "\n";
            return 1;
        } else if (input_file.empty()) {
            input_file = arg;
        } else {
            std::cerr << "error: unexpected positional argument: " << arg << "\n";
            return 1;
        }
    }

    if (input_file.empty() || (output_file.empty() && json_file.empty())) {
        print_usage(argv[0]);
        return 1;
    }

    reshadefx::preprocessor pp;
    pp.add_macro_definition("__RESHADE__", "60901");
    pp.add_macro_definition("__RESHADE_FXC__", "1");
    pp.add_macro_definition("BUFFER_WIDTH", width);
    pp.add_macro_definition("BUFFER_HEIGHT", height);
    pp.add_macro_definition("BUFFER_RCP_WIDTH", "(1.0 / BUFFER_WIDTH)");
    pp.add_macro_definition("BUFFER_RCP_HEIGHT", "(1.0 / BUFFER_HEIGHT)");
    pp.add_macro_definition("BUFFER_COLOR_SPACE", "1");
    pp.add_macro_definition("BUFFER_COLOR_FORMAT", "28");
    pp.add_macro_definition("BUFFER_COLOR_BIT_DEPTH", "8");

    for (const auto &kv : defines) {
        pp.add_macro_definition(kv.first, kv.second);
    }

    std::filesystem::path in_path(input_file);
    if (in_path.has_parent_path()) {
        pp.add_include_path(in_path.parent_path());
    }
    for (const auto &inc : include_dirs) {
        pp.add_include_path(inc);
    }

    if (!pp.append_file(in_path)) {
        std::cerr << pp.errors() << std::endl;
        return 2;
    }

    reshadefx::parser parser;
    parser.set_codegen_spirv(
        /* vulkan_semantics = */ true,
        /* debug_info = */ false,
        /* uniforms_to_spec_constants = */ false,
        /* enable_16bit_types = */ false,
        /* flip_vert_y = */ false);

    if (!parser.parse(pp.output())) {
        std::cerr << pp.errors() << parser.errors() << std::endl;
        return 2;
    }

    const auto &mod = parser.output()->module();
    std::string chosen = entry_point;
    if (chosen.empty()) {
        for (const auto &ep : mod.entry_points) {
            if (ep.second == reshadefx::shader_type::pixel) {
                chosen = ep.first;
                break;
            }
        }
        if (chosen.empty() && !mod.entry_points.empty()) {
            chosen = mod.entry_points.front().first;
        }
    }

    if (!output_file.empty()) {
        if (chosen.empty()) {
            std::cerr << "error: no shader entry points found in " << input_file << "\n";
            return 2;
        }
        std::string code, assembly, errors;
        if (!parser.output()->assemble_code_for_entry_point(chosen, code, assembly, errors)) {
            std::cerr << pp.errors() << parser.errors() << errors << std::endl;
            return 2;
        }
        std::ofstream ofs(output_file, std::ios::binary);
        if (!ofs) {
            std::cerr << "error: failed to open output file: " << output_file << "\n";
            return 2;
        }
        ofs.write(code.data(), static_cast<std::streamsize>(code.size()));
        if (!ofs.good()) {
            std::cerr << "error: failed writing output file: " << output_file << "\n";
            return 2;
        }
    }

    if (!json_file.empty()) {
        std::ofstream jfs(json_file);
        if (!jfs) {
            std::cerr << "error: failed to open reflection JSON file: " << json_file << "\n";
            return 2;
        }
        write_reflection_json(jfs, mod, chosen);
    }

    return 0;
}
