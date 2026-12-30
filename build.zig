const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const enable_bmo_ko = b.option(
        bool,
        "bmo_ko",
        "Enable optional bmo-ko Korean morphological analyzer integration (lazy dependency, links libbmo)",
    ) orelse false;
    const bundle_bmo_models = b.option(
        bool,
        "bmo_ko_bundle_models",
        "Bundle bmo-ko model weights when -Dbmo_ko=true (default: true)",
    ) orelse true;
    const test_filters = b.option(
        []const []const u8,
        "test-filter",
        "Run tests whose names contain any provided filter",
    ) orelse &.{};
    const strip = b.option(
        bool,
        "strip",
        "Strip debug symbols from compiled artifacts",
    );

    // High-level embedded search API (`@import("wimble")`), 100% pure Zig, 0 C deps.
    const wimble_mod = b.addModule("wimble", .{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Low-level kernel primitives (`@import("wimble_kernel")`) for distributed
    // engines and custom search platforms built on Wimble with zero wrapper cost.
    _ = b.addModule("wimble_kernel", .{
        .root_source_file = b.path("src/kernel.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Install public C ABI headers and license notices.
    b.installFile("include/wimble.h", "include/wimble.h");
    b.installFile("include/wimble_tokenizer_plugin.h", "include/wimble_tokenizer_plugin.h");
    b.installFile("LICENSE", "share/licenses/wimble/LICENSE");
    b.installFile("THIRD_PARTY_NOTICES.md", "share/licenses/wimble/THIRD_PARTY_NOTICES.md");
    b.installFile("src/vendor/mecab_ko/LICENSE", "share/licenses/wimble/mecab-ko-zig/LICENSE");
    b.installFile("src/vendor/mecab_ko/THIRD_PARTY.md", "share/licenses/wimble/mecab-ko-zig/THIRD_PARTY.md");
    b.installDirectory(.{
        .source_dir = b.path("src/vendor/mecab_ko/third_party/licenses"),
        .install_dir = .prefix,
        .install_subdir = "share/licenses/wimble/mecab-ko-zig/third_party/licenses",
    });

    // Shared pure-Zig embedded JSON facade (`src/embedded/root.zig`, outside `src/core/`).
    const embedded_mod = b.createModule(.{
        .root_source_file = b.path("src/embedded/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "wimble", .module = wimble_mod }},
    });

    // Lightweight pure-Zig CLI (`bin/wimble`, 0 C dependencies).
    const cli_exe = b.addExecutable(.{
        .name = "wimble",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{.{ .name = "embedded", .module = embedded_mod }},
        }),
    });
    b.installArtifact(cli_exe);

    // Optional C ABI v1 shared library (`libwimble.{dylib,so}`) for Python/C/FFI consumers.
    // Built via `zig build c-lib`; keeps default `zig build` 100% pure Zig with 0 C deps.
    const c_api_mod = b.createModule(.{
        .root_source_file = b.path("src/c_api/root.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true,
        .pic = if (target.result.os.tag == .linux) true else null,
        .imports = &.{
            .{ .name = "wimble", .module = wimble_mod },
            .{ .name = "embedded", .module = embedded_mod },
        },
    });
    const c_lib = b.addLibrary(.{
        .name = "wimble",
        .linkage = .dynamic,
        .root_module = c_api_mod,
    });
    const install_c_lib = b.addInstallArtifact(c_lib, .{});
    const c_lib_step = b.step("c-lib", "Build and install libwimble C ABI v1 shared library");
    c_lib_step.dependOn(&install_c_lib.step);

    const c_api_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/c_api/root.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "wimble", .module = wimble_mod },
                .{ .name = "embedded", .module = embedded_mod },
            },
        }),
    });
    const run_c_api_tests = b.addRunArtifact(c_api_tests);
    b.step("test-c-api", "Run libwimble C ABI v1 tests").dependOn(&run_c_api_tests.step);

    const embedded_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/embedded/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "wimble", .module = wimble_mod }},
        }),
    });
    const run_embedded_tests = b.addRunArtifact(embedded_tests);
    b.step("test-embedded", "Run pure-Zig embedded JSON facade tests").dependOn(&run_embedded_tests.step);

    // Optional `bmo-ko` integration (lazy: never fetched or linked unless `-Dbmo_ko=true`).
    if (enable_bmo_ko) {
        if (b.lazyDependency("bmo_ko", .{
            .target = target,
            .optimize = optimize,
            .bundle_models = bundle_bmo_models,
        })) |bmo_dep| {
            const bmo_mod = bmo_dep.module("bmo");

            const wimble_bmo_mod = b.addModule("wimble_bmo_ko", .{
                .root_source_file = b.path("src/integrations/bmo_ko/root.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "wimble", .module = wimble_mod },
                    .{ .name = "bmo", .module = bmo_mod },
                },
            });
            switch (target.result.os.tag) {
                .macos => wimble_bmo_mod.addRPathSpecial("@loader_path"),
                .linux => wimble_bmo_mod.addRPathSpecial("$ORIGIN"),
                else => {},
            }

            // Optional C ABI v1 dynamic plugin (`libwimble_bmo_ko`) for external hosts.
            const plugin_mod = b.createModule(.{
                .root_source_file = b.path("src/integrations/bmo_ko/c_plugin.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{.{ .name = "bmo", .module = bmo_mod }},
            });
            switch (target.result.os.tag) {
                .macos => plugin_mod.addRPathSpecial("@loader_path"),
                .linux => plugin_mod.addRPathSpecial("$ORIGIN"),
                else => {},
            }
            const plugin_lib = b.addLibrary(.{
                .name = "wimble_bmo_ko",
                .linkage = .dynamic,
                .root_module = plugin_mod,
            });
            const install_plugin = b.addInstallArtifact(plugin_lib, .{});

            const plugin_step = b.step("bmo-ko-plugin", "Build and install the libwimble_bmo_ko C ABI v1 tokenizer plugin (-Dbmo_ko=true)");
            plugin_step.dependOn(&install_plugin.step);

            // Co-install prebuilt `libbmo` alongside `libwimble_bmo_ko` in `zig-out/lib/`.
            const bin_dep_name: ?[]const u8 = switch (target.result.os.tag) {
                .macos => if (target.result.cpu.arch == .aarch64) "bmo_macos_arm64" else null,
                .linux => switch (target.result.cpu.arch) {
                    .x86_64 => "bmo_linux_x86_64",
                    .aarch64 => "bmo_linux_arm64",
                    else => null,
                },
                .windows => if (target.result.cpu.arch == .x86_64) "bmo_windows_x86_64" else null,
                else => null,
            };
            const bmo_lib_filename: ?[]const u8 = switch (target.result.os.tag) {
                .macos => "libbmo.dylib",
                .linux => "libbmo.so",
                .windows => "bmo.dll",
                else => null,
            };
            var installed_bmo_lib: ?*std.Build.Step.InstallFile = null;
            var bmo_lib_path: ?std.Build.LazyPath = null;
            if (bin_dep_name) |dname| {
                if (bmo_lib_filename) |fname| {
                    if (bmo_dep.builder.lazyDependency(dname, .{})) |bin_dep| {
                        const inst = b.addInstallLibFile(
                            bin_dep.path(b.fmt("lib/{s}", .{fname})),
                            fname,
                        );
                        plugin_step.dependOn(&inst.step);
                        installed_bmo_lib = inst;
                        bmo_lib_path = bin_dep.path("lib");
                    }
                }
            }

            const bmo_tests = b.addTest(.{
                .filters = test_filters,
                .root_module = b.createModule(.{
                    .root_source_file = b.path("src/integrations/bmo_ko/root.zig"),
                    .target = target,
                    .optimize = optimize,
                    .link_libc = true,
                    .imports = &.{
                        .{ .name = "wimble", .module = wimble_mod },
                        .{ .name = "bmo", .module = bmo_mod },
                    },
                }),
            });
            if (bmo_lib_path) |lp| {
                wimble_bmo_mod.addRPath(lp);
                bmo_tests.root_module.addRPath(lp);
            }
            const run_bmo_tests = b.addRunArtifact(bmo_tests);
            if (installed_bmo_lib) |inst| {
                run_bmo_tests.step.dependOn(&inst.step);
            }
            b.step("test-bmo-ko", "Run optional bmo-ko Korean integration tests (-Dbmo_ko=true)").dependOn(&run_bmo_tests.step);

            const bmo_example_exe = b.addExecutable(.{
                .name = "wimble-example-korean-bmo-ko",
                .root_module = b.createModule(.{
                    .root_source_file = b.path("examples/korean_bmo_ko/main.zig"),
                    .target = target,
                    .optimize = optimize,
                    .link_libc = true,
                    .imports = &.{
                        .{ .name = "wimble", .module = wimble_mod },
                        .{ .name = "wimble_bmo_ko", .module = wimble_bmo_mod },
                    },
                }),
            });
            if (bmo_lib_path) |lp| bmo_example_exe.root_module.addRPath(lp);
            const run_bmo_example = b.addRunArtifact(bmo_example_exe);
            b.step("run-example-korean-bmo-ko", "Build and run the optional bmo-ko Korean example (-Dbmo_ko=true)").dependOn(&run_bmo_example.step);
        }
    }

    // Unit & contract test suites (100% pure Zig, zero C dependencies).
    const lib_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/lib.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_lib_tests = b.addRunArtifact(lib_tests);

    const kernel_default_filters = [_][]const u8{"wimble_kernel"};
    const kernel_tests = b.addTest(.{
        .filters = if (test_filters.len == 0) &kernel_default_filters else test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/kernel.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_kernel_tests = b.addRunArtifact(kernel_tests);

    const mecab_ko_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/vendor/mecab_ko/src/root.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_mecab_ko_tests = b.addRunArtifact(mecab_ko_tests);

    // Pure-Zig runnable examples.
    const pure_examples = [_]struct { step: []const u8, bin: []const u8, path: []const u8, desc: []const u8 }{
        .{
            .step = "run-example",
            .bin = "wimble-quickstart",
            .path = "examples/quickstart/main.zig",
            .desc = "Build and run the quickstart example",
        },
        .{
            .step = "run-example-vector-hybrid",
            .bin = "wimble-example-vector-hybrid",
            .path = "examples/vector_hybrid/main.zig",
            .desc = "Build and run the dense HNSW + BM25 hybrid example",
        },
        .{
            .step = "run-example-filters-and-aggs",
            .bin = "wimble-example-filters-and-aggs",
            .path = "examples/filters_and_aggs/main.zig",
            .desc = "Build and run the range filter, sort, and aggregation example",
        },
    };

    const check_examples = b.step("check-examples", "Compile all pure-Zig embedded examples");
    const run_all_examples = b.step("run-examples", "Build and run all pure-Zig embedded examples");

    for (pure_examples) |ex| {
        const exe = b.addExecutable(.{
            .name = ex.bin,
            .root_module = b.createModule(.{
                .root_source_file = b.path(ex.path),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "wimble", .module = wimble_mod }},
            }),
        });
        const run_ex = b.addRunArtifact(exe);
        check_examples.dependOn(&exe.step);
        run_all_examples.dependOn(&run_ex.step);
        b.step(ex.step, ex.desc).dependOn(&run_ex.step);
    }

    const check_benchmarks = b.step("check-benchmarks", "Compile the embedded core benchmark targets");
    const p1_bench_exe = b.addExecutable(.{
        .name = "wimble-p1-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/p1_core/wimble_p1_bench.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "wimble", .module = wimble_mod }},
        }),
    });
    const embedded_wiki_exe = b.addExecutable(.{
        .name = "wimble-embedded-wiki-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/embedded-wiki/zig.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "wimble", .module = wimble_mod }},
        }),
    });
    const korean_bridge_lib = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "wimble-korean-bridge",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/embedded-wiki/korean_bridge.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .pic = if (target.result.os.tag == .linux) true else null,
            .imports = &.{.{ .name = "wimble", .module = wimble_mod }},
        }),
    });
    check_benchmarks.dependOn(&p1_bench_exe.step);
    check_benchmarks.dependOn(&embedded_wiki_exe.step);
    check_benchmarks.dependOn(&korean_bridge_lib.step);

    const test_step = b.step("test", "Run all Wimble unit, contract, built-in analyzer, embedded, and example tests");
    test_step.dependOn(&run_lib_tests.step);
    test_step.dependOn(&run_kernel_tests.step);
    test_step.dependOn(&run_mecab_ko_tests.step);
    test_step.dependOn(&run_embedded_tests.step);
    if (test_filters.len == 0) test_step.dependOn(run_all_examples);
}
