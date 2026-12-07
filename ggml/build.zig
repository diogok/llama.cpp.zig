const std = @import("std");
const builtin = @import("builtin");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    var optimize = b.standardOptimizeOption(.{});
    optimize = .ReleaseFast; // other modes are not working well

    const strip = b.option(bool, "strip", "Strip binary (default: on)") orelse true;
    const backend = b.option(Backend, "backend", "Choose backend") orelse .cpu;

    const options = Options{
        .target = target,
        .optimize = optimize,
        .backend = backend,
        .strip = strip,
    };

    if (b.isRoot()) {
        const vulkan_shaders_files = genVulkanShaders(b);
        const run_step = b.step("generate-vulkan-shaders", "Generate vulkan shaders");
        run_step.dependOn(&vulkan_shaders_files.step);
    }

    buildGGML(b, options);
}

const Options = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    strip: bool,
    backend: Backend,
};

const Backend = enum(u8) {
    cpu,
    vulkan,
    metal,
};

fn buildGGML(
    b: *std.Build,
    options: Options,
) void {
    const dep = b.dependency("ggml", .{});

    var mod = b.addModule(
        "ggml",
        .{
            .target = options.target,
            .optimize = options.optimize,
            .strip = options.strip,
            .link_libc = true,
            .link_libcpp = true,
        },
    );

    switch (options.target.result.os.tag) {
        .linux => {
            mod.addCMacro("_GNU_SOURCE", "");
        },
        else => {},
    }
    mod.addCMacro("GGML_USE_CPU", "1");
    mod.linkLibrary(buildGGMLCpu(b, options));

    switch (options.backend) {
        .vulkan => {
            mod.addCMacro("GGML_USE_VULKAN", "1");
            const vulkan_lib = buildGGMLVulkan(b, options);
            mod.linkLibrary(vulkan_lib);
            mod.lib_paths.appendSlice(b.allocator, vulkan_lib.root_module.lib_paths.items) catch unreachable;
        },
        .metal => {
            if (options.target.result.os.tag != .macos) {
                @panic("Metal backend is only supported on macOS");
            }
            mod.addCMacro("GGML_USE_METAL", "1");
            mod.linkFramework("Metal", .{});
            mod.linkFramework("MetalKit", .{});
            mod.linkFramework("Foundation", .{});
            mod.linkFramework("Accelerate", .{});
            const metal_lib = buildGGMLMetal(b, options);
            mod.linkLibrary(metal_lib);
        },
        else => {},
    }
    const ggml_commit = commitFromGitUrl(@import("build.zig.zon").dependencies.ggml.url);

    // Upstream ggml.c includes a generated ggml-version.h (see
    // ggml/src/ggml-version.h.in and ggml/CMakeLists.txt); generate it here
    // with the version numbers parsed from upstream's CMakeLists.
    const version = ggmlVersionFromCmake(b, dep.path(src_prefix ++ "CMakeLists.txt"));
    const version_h = b.addWriteFile("ggml-version.h", b.fmt(
        \\#pragma once
        \\
        \\#define GGML_VERSION "{d}.{d}.{d}"
        \\#define GGML_COMMIT "{s}"
        \\
        \\#define GGML_VERSION_MAJOR ({d})
        \\#define GGML_VERSION_MINOR ({d})
        \\#define GGML_VERSION_PATCH ({d})
        \\
    , .{
        version[0], version[1], version[2],
        ggml_commit,
        version[0], version[1], version[2],
    }));

    const src_path = dep.path(src_prefix ++ "src");

    mod.addIncludePath(version_h.getDirectory());
    mod.addIncludePath(src_path);
    mod.addIncludePath(dep.path(src_prefix ++ "include"));

    const c_files = listFilesWithExtension(b, src_path, ".c") catch @panic("can't list C files for GGML");
    for (c_files) |file| {
        mod.addCSourceFile(.{
            .file = file,
            .flags = cflags,
        });
    }

    const cpp_files = listFilesWithExtension(b, src_path, ".cpp") catch @panic("can't list C++ files for GGML");
    for (cpp_files) |file| {
        mod.addCSourceFile(.{
            .file = file,
            .flags = cppflags,
        });
    }

    var lib = b.addLibrary(.{
        .name = "ggml",
        .root_module = mod,
        .linkage = .static,
    });
    b.installArtifact(lib);

    lib.installHeadersDirectory(dep.path(src_prefix ++ "include"), "", .{});
    lib.installHeadersDirectory(dep.path(src_prefix ++ "src"), "", .{});
}

fn buildGGMLCpu(
    b: *std.Build,
    options: Options,
) *std.Build.Step.Compile {
    const dep = b.dependency("ggml", .{});

    var mod = b.addModule(
        "ggml_cpu",
        .{
            .target = options.target,
            .optimize = options.optimize,
            .strip = options.strip,
            .link_libc = true,
            .link_libcpp = true,
        },
    );

    switch (options.target.result.os.tag) {
        .linux => {
            mod.addCMacro("_GNU_SOURCE", "");
        },
        else => {},
    }

    mod.addIncludePath(dep.path(src_prefix ++ "src"));
    mod.addIncludePath(dep.path(src_prefix ++ "include"));
    mod.addIncludePath(dep.path(src_prefix ++ "src/ggml-cpu"));
    mod.addIncludePath(dep.path(src_prefix ++ "src/ggml-cpu/amx"));

    const src_path = dep.path(src_prefix ++ "src/ggml-cpu");

    const c_files = listFilesWithExtension(b, src_path, ".c") catch @panic("can't list C files for GGML");
    for (c_files) |file| {
        mod.addCSourceFile(.{
            .file = file,
            .flags = cflags,
        });
    }

    const cpp_files = listFilesWithExtension(b, src_path, ".cpp") catch @panic("can't list C++ files for GGML");
    for (cpp_files) |file| {
        mod.addCSourceFile(.{
            .file = file,
            .flags = cppflags,
        });
    }

    // tiled matmul kernels (ggml-cpu/tiled/, listed unconditionally upstream)
    mod.addCSourceFiles(.{
        .root = dep.path(src_prefix ++ "src/ggml-cpu/tiled"),
        .files = &[_][]const u8{ "tiled.cpp", "tiled-kernel.cpp" },
        .flags = cppflags,
    });

    // AMX kernels; upstream compiles these unconditionally too — the file
    // contents are guarded by the __AMX_INT8__/__AVX512VNNI__ builtins, so
    // they are empty translation units on targets built without AMX flags.
    mod.addCSourceFiles(.{
        .root = dep.path(src_prefix ++ "src/ggml-cpu/amx"),
        .files = &[_][]const u8{ "amx.cpp", "mmq.cpp" },
        .flags = cppflags,
    });

    const cpu = options.target.result.cpu;
    switch (cpu.arch) {
        .x86_64 => {
            mod.addCSourceFiles(.{
                .root = dep.path(src_prefix ++ "src/ggml-cpu/arch/x86"),
                .files = &[_][]const u8{"quants.c"},
                .flags = cflags,
            });
            mod.addCSourceFiles(.{
                .root = dep.path(src_prefix ++ "src/ggml-cpu/arch/x86"),
                .files = &[_][]const u8{ "cpu-feats.cpp", "repack.cpp" },
                .flags = cppflags,
            });
            if (cpu.has(.x86, .sse4_2)) {
                mod.addCMacro("GGML_SSE42", "");
            }
            if (cpu.has(.x86, .avx)) {
                mod.addCMacro("GGML_AVX", "");
            }
            if (cpu.has(.x86, .avx2)) {
                mod.addCMacro("GGML_AVX2", "");
            }
            if (cpu.has(.x86, .bmi2)) {
                mod.addCMacro("GGML_BMI2", "");
            }
            if (cpu.has(.x86, .avxvnni)) {
                mod.addCMacro("GGML_AVX_VNNI", "");
            }
            if (cpu.has(.x86, .fma)) {
                mod.addCMacro("GGML_FMA", "");
            }
            if (cpu.has(.x86, .f16c)) {
                mod.addCMacro("GGML_F16C", "");
            }
            if (cpu.hasAll(.x86, &[_]std.Target.x86.Feature{ .avx512f, .avx512cd, .avx512er, .avx512pf })) {
                mod.addCMacro("GGML_AVX512", "");
            }
            if (cpu.has(.x86, .avx512vbmi)) {
                mod.addCMacro("GGML_AVX512_VBMI", "");
            }
            if (cpu.has(.x86, .avx512vnni)) {
                mod.addCMacro("GGML_AVX512_VNNI", "");
            }
            if (cpu.has(.x86, .avx512bf16)) {
                mod.addCMacro("GGML_AVX512_BF16", "");
            }
            if (cpu.has(.x86, .amx_tile)) {
                mod.addCMacro("GGML_AMX_TILE", "");
            }
            if (cpu.has(.x86, .amx_int8)) {
                mod.addCMacro("GGML_AMX_INT8", "");
            }
            if (cpu.has(.x86, .amx_bf16)) {
                mod.addCMacro("GGML_AMX_BF16", "");
            }
        },
        .aarch64 => {
            mod.addCSourceFiles(.{
                .root = dep.path(src_prefix ++ "src/ggml-cpu/arch/arm"),
                .files = &[_][]const u8{"quants.c"},
                .flags = cflags,
            });
            mod.addCSourceFiles(.{
                .root = dep.path(src_prefix ++ "src/ggml-cpu/arch/arm"),
                .files = &[_][]const u8{ "cpu-feats.cpp", "repack.cpp" },
                .flags = cppflags,
            });
            if (cpu.has(.arm, .v8_2a)) {
                mod.addCMacro("GGML_USE_DOTPROD", "");
                mod.addCMacro("GGML_USE_FP16_VECTOR_ARITHMETIC", "");
                mod.addCMacro("GGML_USE_SVE", "");
            }
            if (cpu.has(.arm, .v8_6a)) {
                mod.addCMacro("GGML_USE_MATMUL_INT8", "");
                mod.addCMacro("GGML_USE_SVE2", "");
            }
            if (cpu.has(.arm, .v9_2a)) {
                mod.addCMacro("GGML_USE_SME", "");
            }
        },
        else => {},
    }

    const lib = b.addLibrary(.{
        .name = "ggml_cpu",
        .root_module = mod,
        .linkage = .static,
    });
    b.installArtifact(lib);

    return lib;
}

fn buildGGMLMetal(
    b: *std.Build,
    options: Options,
) *std.Build.Step.Compile {
    const dep = b.dependency("ggml", .{});

    var mod = b.addModule(
        "ggml_metal",
        .{
            .target = options.target,
            .optimize = options.optimize,
            .strip = options.strip,
            .link_libc = true,
            .link_libcpp = true,
        },
    );

    // Use precompiled metallib (not embedded source)
    mod.addIncludePath(dep.path(src_prefix ++ "src"));
    mod.addIncludePath(dep.path(src_prefix ++ "include"));
    mod.addIncludePath(dep.path(src_prefix ++ "src/ggml-metal"));

    // C++ source files
    mod.addCSourceFiles(.{
        .root = dep.path(src_prefix ++ "src/ggml-metal"),
        .files = &.{
            "ggml-metal.cpp",
            "ggml-metal-device.cpp",
            "ggml-metal-common.cpp",
            "ggml-metal-ops.cpp",
        },
        .flags = cppflags,
    });

    // Objective-C source files (no ARC - upstream uses manual memory management)
    const objc_flags: []const []const u8 = &.{
        "-fPIC",
        "-O3",
        "-fno-objc-arc",
    };
    mod.addCSourceFiles(.{
        .root = dep.path(src_prefix ++ "src/ggml-metal"),
        .files = &.{
            "ggml-metal-device.m",
            "ggml-metal-context.m",
        },
        .flags = objc_flags,
    });

    // Link Apple frameworks
    mod.linkFramework("Metal", .{});
    mod.linkFramework("MetalKit", .{});
    mod.linkFramework("Foundation", .{});
    mod.linkFramework("Accelerate", .{});

    // Note: metallib is compiled and installed by the main build.zig
    const lib = b.addLibrary(.{
        .name = "ggml_metal",
        .root_module = mod,
        .linkage = .static,
    });
    b.installArtifact(lib);

    return lib;
}

fn buildGGMLVulkan(
    b: *std.Build,
    options: Options,
) *std.Build.Step.Compile {
    const dep = b.dependency("ggml", .{});
    const vk_hpp = b.dependency("vulkan_hpp", .{});
    const vk_headers = b.dependency("vulkan_headers", .{});
    const spirv_headers = b.dependency("spirv_headers", .{});

    var mod = b.addModule(
        "ggml_vulkan",
        .{
            .link_libc = true,
            .link_libcpp = true,
            .target = options.target,
            .optimize = options.optimize,
            .strip = options.strip,
        },
    );

    // VK_NV_cooperative_matrix{,2} are guard macros set by vulkan_core.h itself —
    // do NOT define them on the command line, that triggers a redefinition error.
    // NDEBUG is implied by ReleaseFast/ReleaseSmall, so don't add it again.
    mod.addCMacro("GGML_VULKAN_INTEGER_DOT_GLSLC_SUPPORT", "");
    mod.addCMacro("GGML_VULKAN_BFLOAT16_GLSLC_SUPPORT", "");
    mod.addCMacro("GGML_VULKAN_COOPMAT_GLSLC_SUPPORT", "");
    mod.addCMacro("GGML_VULKAN_COOPMAT2_GLSLC_SUPPORT", "");
    //mod.addCMacro("GGML_VULKAN_MEMORY_DEBUG", "");
    //mod.addCMacro("GGML_VULKAN_DEBUG", "");

    mod.addIncludePath(dep.path(src_prefix ++ "src"));
    mod.addIncludePath(dep.path(src_prefix ++ "include"));

    mod.addIncludePath(vk_hpp.path("vulkan"));
    mod.addIncludePath(vk_headers.path("include"));
    mod.addIncludePath(spirv_headers.path("include"));

    mod.addIncludePath(b.path("src/vulkan-shaders"));

    mod.addCSourceFiles(.{
        .root = dep.path(src_prefix ++ "src/ggml-vulkan"),
        .files = &.{
            "ggml-vulkan.cpp",
            "ggml-vulkan-buffers.cpp",
            "ggml-vulkan-comm.cpp",
            "ggml-vulkan-debug.cpp",
        },
        .flags = cppflags,
    });

    addVulkanLibraryPath(b, options.target, mod);

    const vk_shaders = buildVulkanShaders(b, options);
    mod.linkLibrary(vk_shaders);

    const lib = b.addLibrary(.{
        .name = "ggml_vulkan",
        .root_module = mod,
        .linkage = .static,
    });
    b.installArtifact(lib);

    return lib;
}

fn buildVulkanShaders(
    b: *std.Build,
    options: Options,
) *std.Build.Step.Compile {
    const ggml_dep = b.dependency("ggml", .{});

    var mod = b.addModule(
        "vulkan_shaders",
        .{
            .link_libc = true,
            .link_libcpp = true,
            .target = options.target,
            .optimize = options.optimize,
            .strip = options.strip,
        },
    );
    mod.addCMacro("GGML_VULKAN_COOPMAT_GLSLC_SUPPORT", "");
    mod.addCMacro("GGML_VULKAN_COOPMAT2_GLSLC_SUPPORT", "");
    mod.addCMacro("GGML_VULKAN_INTEGER_DOT_GLSLC_SUPPORT", "");
    mod.addCMacro("GGML_VULKAN_BFLOAT16_GLSLC_SUPPORT", "");

    // Only the root package may run UpdateSourceFiles; dependency builds use
    // the committed generated shaders. See build().
    const vk_shaders = if (b.isRoot()) genVulkanShaders(b) else null;
    const vk_shaders_path = "src/vulkan-shaders";
    const gen_shader_path = b.path(vk_shaders_path);
    mod.addIncludePath(gen_shader_path);

    var shader_files: std.ArrayList([]const u8) = .empty;
    defer shader_files.deinit(b.allocator);

    // add each shader
    const io = b.graph.io;
    const src_shader_path = ggml_dep.path(src_prefix ++ "src/ggml-vulkan/vulkan-shaders/");
    var iterable_dir = std.Io.Dir.cwd().openDir(io, resolveLazyPath(b, src_shader_path), .{ .iterate = true }) catch @panic("failed to open generated shaders dir");
    defer iterable_dir.close(io);
    var it = iterable_dir.iterate();
    while (it.next(io) catch @panic("failed to iterate generated shaders dir")) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".comp")) {
            const cpp = b.fmt("{s}.cpp", .{entry.name});
            shader_files.append(b.allocator, cpp) catch @panic("failed to add generated shader cpp");
        }
    }

    mod.addCSourceFiles(.{
        .root = gen_shader_path,
        .files = shader_files.items,
        .flags = cppflags,
    });

    const lib = b.addLibrary(.{
        .name = "vulkan_shaders",
        .root_module = mod,
        .linkage = .static,
    });
    b.installArtifact(lib);
    if (vk_shaders) |s| lib.step.dependOn(&s.step);

    lib.installHeadersDirectory(gen_shader_path, "", .{});

    return lib;
}

fn genVulkanShaders(
    b: *std.Build,
) *std.Build.Step.UpdateSourceFiles {
    const shaderc = b.dependency("shaderc", .{ .optimize = .ReleaseFast });
    const glslc = shaderc.artifact("glslc");

    const dep = b.dependency("ggml", .{});

    const vulkan_shaders_gen_exe = buildVulkanShadersGen(b);

    // copy generated files
    const vulkan_shaders_files = b.addUpdateSourceFiles();

    // generate header
    const vk_hpp_cmd = b.addRunArtifact(vulkan_shaders_gen_exe);
    vk_hpp_cmd.addArg("--glslc");
    vk_hpp_cmd.addFileArg(glslc.getEmittedBin());
    vk_hpp_cmd.addArg("--output-dir");
    _ = vk_hpp_cmd.addOutputDirectoryArg("vulkan-shaders");
    vk_hpp_cmd.addArg("--target-hpp");
    const vk_hpp = vk_hpp_cmd.addOutputFileArg("ggml-vulkan-shaders.hpp");

    const hpp_path = "src/vulkan-shaders/ggml-vulkan-shaders.hpp";
    vulkan_shaders_files.addCopyFileToSource(vk_hpp, hpp_path);

    const src_shader_path = dep.path(src_prefix ++ "src/ggml-vulkan/vulkan-shaders/");
    const shaders = listFilesWithExtension(b, src_shader_path, ".comp") catch @panic("failed to list shaders files");

    for (shaders) |shader| {
        const vk_cpp_cmd = b.addRunArtifact(vulkan_shaders_gen_exe);
        vk_cpp_cmd.addArg("--glslc");
        vk_cpp_cmd.addFileArg(glslc.getEmittedBin());
        vk_cpp_cmd.addArg("--source");
        vk_cpp_cmd.addFileArg(shader);
        vk_cpp_cmd.addArg("--output-dir");
        _ = vk_cpp_cmd.addOutputDirectoryArg("vulkan-shaders");
        vk_cpp_cmd.addArg("--target-hpp");
        vk_cpp_cmd.addFileArg(vk_hpp);
        vk_cpp_cmd.addArg("--target-cpp");

        const file_path = resolveLazyPath(b, shader);
        const file_name = std.fs.path.basename(file_path);
        const cpp_path = b.fmt("src/vulkan-shaders/{s}.cpp", .{file_name});
        const vk_cpp = vk_cpp_cmd.addOutputFileArg(cpp_path);
        vulkan_shaders_files.addCopyFileToSource(vk_cpp, cpp_path);
    }

    return vulkan_shaders_files;
}

fn buildVulkanShadersGen(b: *std.Build) *std.Build.Step.Compile {
    const dep = b.dependency("ggml", .{});

    const mod = b.createModule(.{
        .target = b.graph.host,
        .optimize = .ReleaseFast,
        .link_libc = true,
        .link_libcpp = true,
    });

    mod.addCSourceFiles(.{
        .root = dep.path(src_prefix ++ "src/ggml-vulkan/vulkan-shaders/"),
        .files = &.{
            "vulkan-shaders-gen.cpp",
        },
        .flags = cppflags,
    });

    mod.addCMacro("GGML_VULKAN_COOPMAT_GLSLC_SUPPORT", "");
    mod.addCMacro("GGML_VULKAN_COOPMAT2_GLSLC_SUPPORT", "");
    mod.addCMacro("GGML_VULKAN_INTEGER_DOT_GLSLC_SUPPORT", "");
    mod.addCMacro("GGML_VULKAN_BFLOAT16_GLSLC_SUPPORT", "");
    mod.addCMacro("VK_NV_cooperative_matrix", "");
    mod.addCMacro("VK_NV_cooperative_matrix2", "");
    mod.addCMacro("COOPMAT", "");
    mod.addCMacro("COOPMAT2", "");

    const vulkan_shaders_gen_exe = b.addExecutable(.{
        .name = "vulkan-shaders-gen",
        .root_module = mod,
    });

    return vulkan_shaders_gen_exe;
}

/// Adds the Vulkan SDK library path to the module (for finding libvulkan at link time).
/// Does NOT call linkSystemLibrary — use linkVulkanSystem on the final executable module
/// to avoid embedding .so references inside static archives.
pub fn addVulkanLibraryPath(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    mod: *std.Build.Module,
) void {
    const sdk_name = b.fmt("vulkan_sdk_{s}_{s}", .{ @tagName(target.result.cpu.arch), @tagName(target.result.os.tag) });
    _ = std.mem.replaceScalar(u8, sdk_name, '-', '_');

    const vulkan_sdk_dep = b.lazyDependency(sdk_name, .{}) orelse return;

    switch (target.result.os.tag) {
        .linux => {
            const arch = @tagName(target.result.cpu.arch);
            mod.addLibraryPath(vulkan_sdk_dep.path(b.fmt("{s}/lib", .{arch})));
        },
        .windows => {
            switch (target.result.cpu.arch) {
                .x86_64 => {
                    mod.addLibraryPath(vulkan_sdk_dep.path("x64"));
                },
                .aarch64 => {
                    mod.addLibraryPath(vulkan_sdk_dep.path(""));
                },
                else => {},
            }
        },
        else => {},
    }
}

/// Links the Vulkan system library. Call this only on the final executable module.
pub fn linkVulkanSystem(
    target: std.Build.ResolvedTarget,
    mod: *std.Build.Module,
) void {
    switch (target.result.os.tag) {
        .linux => {
            mod.linkSystemLibrary("vulkan", .{});
        },
        .windows => {
            mod.linkSystemLibrary("vulkan-1", .{});
        },
        else => {},
    }
}

fn commitFromGitUrl(comptime url: []const u8) []const u8 {
    const hash_idx = comptime std.mem.indexOfScalar(u8, url, '#') orelse
    @compileError("dependency URL is missing '#<commit>' suffix: " ++ url);
    return url[hash_idx + 1 ..];
}

/// Resolves a LazyPath pointing at a source file or dependency file to a
/// filesystem path usable with std.Io (e.g. to iterate a directory at
/// configure time).
fn resolveLazyPath(b: *std.Build, lp: std.Build.LazyPath) []const u8 {
    return switch (lp) {
        .src_path => |sp| sp.owner.root.joinString(b.allocator, sp.sub_path) catch @panic("OOM"),
        .dependency => |d| d.dependency.builder.root.joinString(b.allocator, d.sub_path) catch @panic("OOM"),
        .cwd_relative => |p| p,
        else => @panic("unsupported LazyPath kind for filesystem access"),
    };
}

/// Parses `set(GGML_VERSION_{MAJOR,MINOR,PATCH} N)` out of upstream's
/// ggml/CMakeLists.txt and returns { major, minor, patch }. Unparseable
/// fields stay 0, which trips upstream's static_assert in ggml.c.
fn ggmlVersionFromCmake(b: *std.Build, cmake_lists: std.Build.LazyPath) [3]u32 {
    const io = b.graph.io;
    const path = resolveLazyPath(b, cmake_lists);
    const contents = std.Io.Dir.cwd().readFileAlloc(
        io,
        path,
        b.allocator,
        .limited(1 << 20),
    ) catch @panic("failed to read ggml/CMakeLists.txt");
    defer b.allocator.free(contents);

    const fields = [_]struct { prefix: []const u8, idx: usize }{
        .{ .prefix = "set(GGML_VERSION_MAJOR ", .idx = 0 },
        .{ .prefix = "set(GGML_VERSION_MINOR ", .idx = 1 },
        .{ .prefix = "set(GGML_VERSION_PATCH ", .idx = 2 },
    };
    var version = [3]u32{ 0, 0, 0 };
    var lines = std.mem.tokenizeScalar(u8, contents, '\n');
    while (lines.next()) |line| {
        for (fields) |field| {
            if (!std.mem.startsWith(u8, line, field.prefix)) continue;
            const rest = line[field.prefix.len..];
            const end = std.mem.indexOfScalar(u8, rest, ')') orelse rest.len;
            version[field.idx] = std.fmt.parseInt(
                u32,
                std.mem.trim(u8, rest[0..end], " "),
                10,
            ) catch 0;
        }
    }
    return version;
}

fn listFilesWithExtension(
    b: *std.Build,
    base_path: std.Build.LazyPath,
    ext: []const u8,
) ![]const std.Build.LazyPath {
    const io = b.graph.io;
    var count: usize = 0;

    var iterable_dir = try std.Io.Dir.cwd().openDir(
        io,
        resolveLazyPath(b, base_path),
        .{
            .iterate = true,
        },
    );
    defer iterable_dir.close(io);
    var it = iterable_dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.endsWith(
            u8,
            entry.name,
            ext,
        )) {
            count += 1;
        }
    }
    it.reader.reset();

    const paths = try b.allocator.alloc(std.Build.LazyPath, count);

    var i: usize = 0;
    while (try it.next(io)) |entry| {
        if (std.mem.endsWith(
            u8,
            entry.name,
            ext,
        )) {
            paths[i] = base_path.path(b, entry.name);
            i += 1;
        }
    }

    return paths;
}

const cflags: []const []const u8 = &.{
    "-fPIC",
    "-std=c11",
    "-O3",
};

const cppflags: []const []const u8 = &.{
    "-fPIC",
    "-std=c++17",
    "-O3",
};

const src_prefix = "ggml/";
