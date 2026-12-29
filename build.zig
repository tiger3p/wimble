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

    // Install tokenizer plugin C ABI header and license notices.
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

    // Optional `bmo-ko` integration (lazy: never fetched or linked unless `-Dbmo-ko=true`).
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

    // Quickstart example.
    const quickstart_exe = b.addExecutable(.{
        .name = "wimble-quickstart",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/quickstart/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "wimble", .module = wimble_mod }},
        }),
    });
    const run_quickstart = b.addRunArtifact(quickstart_exe);

    b.step("check-examples", "Compile the embedded quickstart example").dependOn(&quickstart_exe.step);
    b.step("run-example", "Build and run the embedded quickstart example").dependOn(&run_quickstart.step);

    const test_step = b.step("test", "Run all Wimble unit, contract, MeCab-ko, and example tests");
    test_step.dependOn(&run_lib_tests.step);
    test_step.dependOn(&run_kernel_tests.step);
    test_step.dependOn(&run_mecab_ko_tests.step);
    if (test_filters.len == 0) test_step.dependOn(&run_quickstart.step);
}
