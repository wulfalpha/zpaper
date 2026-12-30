const std = @import("std");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;

const max_recursion_depth: usize = 32;

const image_extensions = [_][]const u8{
    ".jpg", ".jpeg", ".png", ".webp", ".bmp", ".gif", ".tiff", ".tif", ".avif", ".svg",
};

fn hasImageExtension(name: []const u8) bool {
    for (image_extensions) |ext| {
        if (name.len >= ext.len) {
            const suffix = name[name.len - ext.len ..];
            if (std.ascii.eqlIgnoreCase(suffix, ext)) return true;
        }
    }
    return false;
}

fn collectDir(
    rt: Runtime,
    allocator: std.mem.Allocator,
    list: *std.ArrayList([]u8),
    dir_path: []const u8,
    recursive: bool,
    depth: usize,
) !void {
    var dir = std.Io.Dir.openDirAbsolute(rt.io, dir_path, .{ .iterate = true }) catch |err| {
        std.log.warn("cannot open directory '{s}': {}", .{ dir_path, err });
        if (depth == 0) return err;
        return;
    };
    defer dir.close(rt.io);

    var iter = dir.iterate();
    while (try iter.next(rt.io)) |entry| {
        try rt.checkCancelled();
        const kind = switch (entry.kind) {
            .sym_link, .unknown => blk: {
                const stat = dir.statFile(rt.io, entry.name, .{}) catch continue;
                break :blk stat.kind;
            },
            else => entry.kind,
        };
        switch (kind) {
            .file => {
                if (!hasImageExtension(entry.name)) continue;
                const path = try std.fs.path.join(allocator, &.{ dir_path, entry.name });
                errdefer allocator.free(path);
                try list.append(allocator, path);
            },
            .directory => {
                if (!recursive or depth >= max_recursion_depth) continue;
                const sub = try std.fs.path.join(allocator, &.{ dir_path, entry.name });
                defer allocator.free(sub);
                try collectDir(rt, allocator, list, sub, recursive, depth + 1);
            },
            else => {},
        }
    }
}

pub fn collect(rt: Runtime, allocator: std.mem.Allocator, dir_path: []const u8, recursive: bool) ![][]u8 {
    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |p| allocator.free(p);
        list.deinit(allocator);
    }
    try collectDir(rt, allocator, &list, dir_path, recursive, 0);
    return list.toOwnedSlice(allocator);
}

test "collect traverses symlinked subdirectories and guards cycles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.testing.io, "real_sub");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "real_sub/a.png", .data = "" });
    try tmp.dir.createDirPath(std.testing.io, "root");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "root/top.jpg", .data = "" });

    const base = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const real_sub = try std.fs.path.join(a, &.{ base, "real_sub" });
    const root_dir = try std.fs.path.join(a, &.{ base, "root" });

    var root_handle = try std.Io.Dir.openDirAbsolute(std.testing.io, root_dir, .{});
    defer root_handle.close(std.testing.io);
    try root_handle.symLink(std.testing.io, real_sub, "linked_sub", .{ .is_directory = true });

    const non_recursive = try collect(runtime.testing(), a, root_dir, false);
    try std.testing.expectEqual(@as(usize, 1), non_recursive.len);

    const recursive_paths = try collect(runtime.testing(), a, root_dir, true);
    try std.testing.expectEqual(@as(usize, 2), recursive_paths.len);

    // A symlink cycle stops at max_recursion_depth without looping forever.
    try root_handle.symLink(std.testing.io, root_dir, "loop", .{ .is_directory = true });
    const cyclic = try collect(runtime.testing(), a, root_dir, true);
    try std.testing.expect(cyclic.len >= 2);
}
