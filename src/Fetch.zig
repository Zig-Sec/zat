const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const fs = std.fs;
const process = std.process;
const fatal = process.fatal;
const Color = std.zig.Color;
const Ast = std.zig.Ast;
const ThreadPool = std.Thread.Pool;
const Directory = std.Build.Cache.Directory;

const PackageInfo = @import("PackageInfo.zig");
const DepMap = PackageInfo.Map;

const InspectBuild = @import("InspectBuild.zig");

const misc = @import("misc.zig");

pub fn fetchPackageDependencies(
    allocator: Allocator,
    arena: Allocator,
    node: std.Progress.Node,
    inspect: bool,
) !struct { PackageInfo, DepMap } {
    const color: Color = .auto;

    var fetch_node = node.start("Fetch Dependencies", 0);
    defer fetch_node.end();

    const cwd_path = try std.process.getCwdAlloc(allocator);
    defer allocator.free(cwd_path);

    var build_root = try misc.findBuildRoot(arena, .{
        .cwd_path = cwd_path,
    });
    defer build_root.deinit();

    const init_root_name = fs.path.basename(build_root.directory.path orelse cwd_path);
    var manifest, var ast = try misc.loadManifest(allocator, arena, .{
        .root_name = try misc.sanitizeExampleName(arena, init_root_name),
        .dir = build_root.directory.handle,
        .color = color,
    });
    defer {
        manifest.deinit(allocator);
        ast.deinit(allocator);
    }

    var dep_map = DepMap.init(arena);
    errdefer {
        var iter = dep_map.iterator();
        while (iter.next()) |dep| dep.value_ptr.deinit(allocator);
        dep_map.deinit();
    }

    var dependencies: std.ArrayListUnmanaged([]const u8) = .empty;
    defer dependencies.deinit(allocator);

    var deps_iter = manifest.dependencies.iterator();
    while (deps_iter.next()) |dep| {
        switch (dep.value_ptr.location) {
            .url => try dependencies.append(allocator, dep.value_ptr.location.url),
            .path => {}, // TODO
        }
    }

    // +++++++++++++++++++++++++++++++++++++++
    // Infos about the package
    // +++++++++++++++++++++++++++++++++++++++
    const fp = genFingerprint(manifest.name, manifest.id);
    const v = try PackageInfo.allocVersion(manifest.version, allocator);
    errdefer allocator.free(v);
    const ref = try PackageInfo.allocReference(manifest.name, fp, v, allocator);
    errdefer allocator.free(ref);

    // TODO: provide all information
    var root_package = PackageInfo{
        .name = try allocator.dupe(u8, manifest.name),
        .hash = try allocator.dupe(u8, ""),
        .url = try allocator.dupe(u8, ""),
        .fingerprint = fp,
        .version = manifest.version,
        .children = .empty,
        .ref = ref,
        .sversion = v,
    };
    errdefer root_package.deinit(allocator);

    if (inspect) {
        // Try to inspect the build graph to get more detailed infromation
        // about the given package.
        var inspect_build_node = fetch_node.start("inspecting build", 0);
        outer: {
            root_package.components = InspectBuild.inspect(build_root.directory.handle, allocator) catch |e| {
                std.log.err(
                    "inspecting the `build.zig` of package `{s}` failed.\nReason: {any}",
                    .{
                        manifest.name,
                        e,
                    },
                );
                break :outer;
            };
        }
        inspect_build_node.end();
    }

    // +++++++++++++++++++++++++++++++++++++++
    // Infos about its dependencies
    // +++++++++++++++++++++++++++++++++++++++

    try fetchDependencies(
        allocator,
        arena,
        dependencies.items,
        fetch_node,
        &dep_map,
        &root_package,
    );

    return .{ root_package, dep_map };
}

pub fn fetchDependencies(
    allocator: Allocator,
    arena: Allocator,
    dep_paths: []const []const u8,
    node: std.Progress.Node,
    map: *DepMap,
    parent: ?*PackageInfo,
) !void {
    for (dep_paths) |dep| {
        //std.debug.print("{s}\n", .{dep});

        const dep_, const children = fetchDependency(
            allocator,
            arena,
            dep,
            node,
            parent,
        ) catch {
            std.log.warn("{s} is missing a manifest", .{dep});
            continue;
        };

        defer {
            for (children) |child| allocator.free(child);
            allocator.free(children);
        }

        if (!map.contains(dep_.ref)) {
            try map.put(try allocator.dupe(u8, dep_.ref), dep_);

            try fetchDependencies(
                allocator,
                arena,
                children,
                node,
                map,
                map.getPtr(dep_.ref).?,
            );
        }
    }
}

pub fn fetchDependency(
    allocator: Allocator,
    arena: Allocator,
    path_or_url: []const u8,
    node: std.Progress.Node,
    parent: ?*PackageInfo,
) !DependencyInfo {
    _ = arena;
    return inspectPackage(.fetch, allocator, path_or_url, node, parent);
}

const DependencyInfo = struct { PackageInfo, []const []const u8 };
const Operation = enum { fetch, hash_directory };

pub fn hashDirectory(allocator: Allocator, path: []const u8) !PackageInfo.Package.Hash {
    return inspectPackage(.hash_directory, allocator, path, .none, null);
}

fn inspectPackage(
    comptime operation: Operation,
    allocator: Allocator,
    path_or_url: []const u8,
    node: std.Progress.Node,
    parent: ?*PackageInfo,
) !switch (operation) {
    .fetch => DependencyInfo,
    .hash_directory => PackageInfo.Package.Hash,
} {
    var node2 = node.start(path_or_url, 0);
    defer node2.end();

    const color: Color = .auto;
    const work_around_btrfs_bug = builtin.os.tag == .linux and
        std.zig.EnvVar.ZIG_BTRFS_WORKAROUND.isSet();

    var thread_pool: ThreadPool = undefined;
    try thread_pool.init(.{ .allocator = allocator });
    defer thread_pool.deinit();

    var http_client: std.http.Client = .{ .allocator = allocator };
    defer http_client.deinit();

    if (operation == .fetch) try http_client.initDefaultProxies(allocator);
    //defer {
    //    http_client.connection_pool.deinit(allocator);
    //    http_client.deinit();
    //}

    const cache_path: ?[]u8 = if (operation == .fetch) try resolveGlobalCacheDir(allocator) else null;
    defer if (cache_path) |path| allocator.free(path);
    const global_cache_directory: Directory = if (cache_path) |path| .{
        .handle = try fs.cwd().makeOpenPath(path, .{}),
        .path = path,
    } else .{
        .handle = fs.cwd(),
        .path = null,
    };
    defer if (cache_path != null) global_cache_directory.handle.close();

    var job_queue: PackageInfo.Package.Fetch.JobQueue = .{
        .http_client = &http_client,
        .thread_pool = &thread_pool,
        .global_cache = global_cache_directory,
        .recursive = false,
        .read_only = operation == .hash_directory,
        .debug_hash = false,
        .work_around_btrfs_bug = work_around_btrfs_bug,
        .mode = .all,
    };
    defer job_queue.deinit();

    var fetch: PackageInfo.Package.Fetch = .{
        .arena = std.heap.ArenaAllocator.init(allocator),
        .location = .{ .path_or_url = path_or_url },
        .location_tok = 0,
        .hash_tok = .fromToken(0),
        .name_tok = 0,
        .lazy_status = .eager,
        .parent_package_root = undefined,
        .parent_manifest_ast = null,
        .prog_node = node,
        .job_queue = &job_queue,
        .omit_missing_hash_error = true,
        .allow_missing_paths_field = false,
        .allow_missing_fingerprint = true,
        .allow_name_string = true,
        .use_latest_commit = true,

        .package_root = undefined,
        .error_bundle = undefined,
        .manifest = null,
        .manifest_ast = undefined,
        .computed_hash = undefined,
        .has_build_zig = false,
        .oom_flag = false,
        .latest_commit = null,

        //.module = null,
    };
    defer fetch.deinit();

    if (operation == .hash_directory) {
        fetch.runLocalHash(path_or_url) catch |err| {
            if (err == error.FetchFailed) {
                const errors = try fetch.error_bundle.toOwnedBundle("");
                defer errors.deinit(allocator);
                errors.renderToStdErr(color.renderOptions());
            }
            return err;
        };
        return fetch.computedPackageHash();
    }

    fetch.run() catch |err| switch (err) {
        error.OutOfMemory => fatal("out of memory", .{}),
        error.FetchFailed => {}, // error bundle checked below
    };

    if (fetch.error_bundle.root_list.items.len > 0) {
        var errors = try fetch.error_bundle.toOwnedBundle("");
        errors.renderToStdErr(color.renderOptions());
        process.exit(1);
    }

    var child_deps: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer child_deps.deinit(allocator);

    if (fetch.manifest) |manifest| {
        const fp = genFingerprint(manifest.name, manifest.id);
        const v = try PackageInfo.allocVersion(manifest.version, allocator);
        errdefer allocator.free(v);
        const ref = try PackageInfo.allocReference(manifest.name, fp, v, allocator);
        errdefer allocator.free(ref);

        var children_iter = manifest.dependencies.iterator();
        while (children_iter.next()) |child| {
            try child_deps.append(allocator, try allocator.dupe(u8, child.value_ptr.location.url));
        }

        const pi = PackageInfo{
            .name = try allocator.dupe(u8, manifest.name),
            .hash = try allocator.dupe(u8, fetch.computedPackageHash().toSlice()),
            .url = try allocator.dupe(u8, path_or_url),
            .fingerprint = fp,
            .version = manifest.version,
            .children = .empty,
            .ref = ref,
            .sversion = v,
        };

        // Connect the package to the parent
        if (parent) |p| try p.children.append(allocator, try allocator.dupe(u8, ref));

        return .{
            pi,
            try child_deps.toOwnedSlice(allocator),
        };
    }

    return error.NoManifest;
}

/// Caller owns returned memory.
pub fn resolveGlobalCacheDir(allocator: Allocator) ![]u8 {
    if (builtin.os.tag == .wasi)
        @compileError("on WASI the global cache dir must be resolved with preopens");

    if (try std.zig.EnvVar.ZIG_GLOBAL_CACHE_DIR.get(allocator)) |value| return value;

    const appname = "zig";

    if (builtin.os.tag != .windows) {
        if (std.zig.EnvVar.XDG_CACHE_HOME.getPosix()) |cache_root| {
            if (cache_root.len > 0) {
                return fs.path.join(allocator, &[_][]const u8{ cache_root, appname });
            }
        }
        if (std.zig.EnvVar.HOME.getPosix()) |home| {
            return fs.path.join(allocator, &[_][]const u8{ home, ".cache", appname });
        }
    }

    return fs.getAppDataDir(allocator, appname);
}

pub fn genFingerprint(name: []const u8, id: u32) u64 {
    return @as(u64, @intCast(std.hash.Crc32.hash(name))) << 32 | id;
}

test "local package hash honors manifest paths without removing files" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(path);

    try tmp.dir.writeFile(.{ .sub_path = "build.zig.zon", .data =
        \\.{
        \\    .name = .zat,
        \\    .version = "0.1.0",
        \\    .fingerprint = 0x8da9db57279b8109,
        \\    .paths = .{ "build.zig.zon", "included.txt" },
        \\}
    });
    try tmp.dir.writeFile(.{ .sub_path = "included.txt", .data = "original" });
    try tmp.dir.writeFile(.{ .sub_path = "excluded.txt", .data = "excluded" });
    const original = try hashDirectory(allocator, path);
    // Zig 0.15.1 fetch reports this hash for an archive of the same fixture.
    try std.testing.expectEqualStrings(
        "zat-0.1.0-CYGbJ5AAAACg_JWZb2FxPdNjuaSeNipyNNFevSKm2qm3",
        original.toSlice(),
    );

    try tmp.dir.writeFile(.{ .sub_path = "excluded.txt", .data = "changed" });
    const unchanged = try hashDirectory(allocator, path);
    try std.testing.expectEqualStrings(original.toSlice(), unchanged.toSlice());
    const contents = try tmp.dir.readFileAlloc(allocator, "excluded.txt", 32);
    defer allocator.free(contents);
    try std.testing.expectEqualStrings("changed", contents);

    try tmp.dir.writeFile(.{ .sub_path = "included.txt", .data = "modified" });
    const modified = try hashDirectory(allocator, path);
    try std.testing.expect(!std.mem.eql(u8, original.toSlice(), modified.toSlice()));
}
