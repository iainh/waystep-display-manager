const std = @import("std");
const wstk_build = @import("wstk");

/// Libraries the greeter links (pkg-config) beyond
/// wstk's. The daemon links the same set; it uses PAM and libc from it.
const system_libs = [_][]const u8{
    "pam",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const wstk = b.dependency("wstk", .{ .target = target, .optimize = optimize, .jpeg = true, .tiff = true, .webp = true, .svg = true });

    // WayStep's data and global defaults, which the greeter reads for its
    // look: the same options as WayStep's build. The PAM service files
    // and the systemd unit go under the same prefix.
    const datadir = b.option([]const u8, "datadir", "Data directory, relative to the prefix (default: share)") orelse "share";
    const sysconfdir = b.option([]const u8, "sysconfdir", "Configuration directory, relative to the prefix (default: etc)") orelse "etc";
    const pkgdatadir = b.pathJoin(&.{ datadir, "waystep" });
    const pkgconfdir = b.pathJoin(&.{ sysconfdir, "waystep" });

    // One "c" module for both programs and the toolkit, so all see the
    // same C types.
    const tc = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });
    wstk_build.addIncludes(wstk, tc);
    tc.addIncludePath(b.path("src"));
    for (system_libs) |lib| tc.linkSystemLibrary(lib, .{});
    const c_mod = tc.createModule();

    const build_options = subst(b, b.path("src/build_options.zig.in"), "build_options.zig", &.{
        .{ "@version@", .{ .text = zon.version } },
        .{ "@pkgdatadir@", deployed(b, pkgdatadir) },
        .{ "@pkgconfdir@", deployed(b, pkgconfdir) },
        .{ "@sysconfdir@", deployed(b, sysconfdir) },
        .{ "@bindir@", deployed(b, "bin") },
    });
    const build_options_mod = b.createModule(.{ .root_source_file = build_options });

    const toolkit = wstk.module("wstk");
    toolkit.addImport("c", c_mod);

    const test_step = b.step("test", "Run unit tests");
    const programs = [_]struct { []const u8, []const u8 }{
        .{ "waystep-dm", "src/daemon.zig" },
        .{ "waystep-greeter", "src/greeter.zig" },
    };
    for (programs) |p| {
        const mod = b.createModule(.{
            .root_source_file = b.path(p[1]),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "c", .module = c_mod },
                .{ .name = "build_options", .module = build_options_mod },
                .{ .name = "toolkit", .module = toolkit },
            },
        });
        for (system_libs) |lib| mod.linkSystemLibrary(lib, .{});
        mod.addCSourceFile(.{ .file = b.path("src/shim.c") });
        const exe = b.addExecutable(.{ .name = p[0], .root_module = mod });
        b.installArtifact(exe);
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mod })).step);
    }

    const etc: std.Build.InstallDir = .{ .custom = sysconfdir };
    inline for (.{ "waystep-dm", "waystep-greeter" }) |svc|
        b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("data/pam/" ++ svc), etc, "pam.d/" ++ svc).step);
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("data/waystep-dm.conf"), etc, "waystep-dm.conf").step);
    const unit = subst(b, b.path("data/systemd/waystep-dm.service.in"), "waystep-dm.service", &.{.{ "@bindir@", deployed(b, "bin") }});
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(unit, .lib, "systemd/system/waystep-dm.service").step);
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("data/systemd/waystep-dm.sysusers"), .lib, "sysusers.d/waystep-dm.conf").step);
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("data/systemd/waystep-dm.tmpfiles"), .lib, "tmpfiles.d/waystep-dm.conf").step);
}

const zon = @import("build.zig.zon");

/// A replacement for `subst`: fixed text, or a path under the deployed
/// prefix.
const Value = union(enum) { text: []const u8, path: std.Build.LazyPath };
const Replacement = struct { []const u8, Value };

fn deployed(b: *std.Build, sub_path: []const u8) Value {
    return .{ .path = b.graph.path(.deployed_prefix, sub_path) };
}

/// `sed -e s:PLACEHOLDER:VALUE:` over `source`, as WayStep's build fills
/// in its build options: a path has its "DIR/../" parts removed, so
/// -Dsysconfdir=../etc gives /etc rather than /usr/../etc.
fn subst(b: *std.Build, source: std.Build.LazyPath, basename: []const u8, replacements: []const Replacement) std.Build.LazyPath {
    const sed = b.addSystemCommand(&.{"sed"});
    for (replacements, 0..) |r, i| switch (r[1]) {
        .text => |text| sed.addArgs(&.{ "-e", b.fmt("s|{s}|{s}|", .{ r[0], text }) }),
        .path => |path| {
            sed.addArg("-e");
            sed.addDirectoryArg2(path, .{
                .prefix = b.fmt("/{s}/{{s|{s}|", .{ r[0], r[0] }),
                .suffix = b.fmt("|;:p{d};s|/[^/][^/]*/\\.\\./|/|;tp{d};}}", .{ i, i }),
                .make_absolute = true,
            });
        },
    };
    sed.addFileArg(source);
    return sed.captureStdOut(.{ .basename = basename });
}
