const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // shutterpipe — combined sidecar binary used by Uptrack probe nodes.
    // Subcommands:
    //   shutterpipe diff   <baseline.png> <new.png> [--manifest out.json]
    //   shutterpipe upload <manifest.json>

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        // System C libraries:
        //   - libcurl: HTTPS PUT to Cloudflare R2 (see src/r2_curl.zig).
        //     Per openspec decision, R2 upload links libcurl instead of
        //     going through std.crypto.tls / std.http.Client.
        .link_libc = true,
    });
    exe_mod.linkSystemLibrary("curl", .{});

    // External Zig dependencies declared in build.zig.zon:
    //   - zignal: visual regression / image diff (MIT)
    //
    // Wire it up here once the .zon file is fetched:
    //   const zignal = b.dependency("zignal", .{ .target = target, .optimize = optimize });
    //   exe_mod.addImport("zignal", zignal.module("zignal"));

    const exe = b.addExecutable(.{
        .name = "shutterpipe",
        .root_module = exe_mod,
    });

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);

    const run_step = b.step("run", "Run shutterpipe locally");
    run_step.dependOn(&run_cmd.step);

    // Test runner — uses its own module so we don't accidentally inherit
    // executable-only settings later.
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    test_mod.linkSystemLibrary("curl", .{});

    const tests = b.addTest(.{ .root_module = test_mod });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}
