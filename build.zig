const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug symbols") orelse (optimize != .Debug);

    const zproxy_mod = b.createModule(.{
        .root_source_file = b.path("src/zproxy.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });
    const zproxy_exe = b.addExecutable(.{
        .name = "zproxy",
        .root_module = zproxy_mod,
    });
    b.installArtifact(zproxy_exe);

    const zpub_mod = b.createModule(.{
        .root_source_file = b.path("src/zpub.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });
    const zpub_exe = b.addExecutable(.{
        .name = "zpub",
        .root_module = zpub_mod,
    });
    b.installArtifact(zpub_exe);

    const zinhibit_mod = b.createModule(.{
        .root_source_file = b.path("src/zinhibit.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });
    const zinhibit_exe = b.addExecutable(.{
        .name = "zinhibit",
        .root_module = zinhibit_mod,
    });
    b.installArtifact(zinhibit_exe);

    const test_step = b.step("test", "Run all unit tests");

    const zproxy_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zproxy.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(zproxy_tests).step);

    const zpub_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zpub.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(zpub_tests).step);

    const zinhibit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zinhibit.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(zinhibit_tests).step);
}
