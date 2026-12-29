const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const wimble = b.dependency("wimble", .{ .target = target, .optimize = optimize }).module("wimble");

    const exe = b.addExecutable(.{
        .name = "wimble-quickstart",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "wimble", .module = wimble }},
        }),
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Create, index, and search a Wimble embedded index").dependOn(&run.step);
}
