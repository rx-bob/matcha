const std = @import("std");
const routes = @import("../serve/serve_routes.zig");

const max_archive_bytes = 256 * 1024 * 1024;
const max_source_bytes = 2 * 1024 * 1024;
const max_entries = 100_000;

pub fn readJavaSourceAlloc(allocator: std.mem.Allocator, io: std.Io, root: []const u8, archive: []const u8, member: []const u8, deadline: i96) ![]u8 {
    try routes.validateRelativePath(member);
    if (!std.mem.endsWith(u8, member, ".java")) return error.UnsupportedArchiveMember;
    const file = try routes.openRelativeRegularFile(allocator, io, root, archive);
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.size > max_archive_bytes) return error.ArchiveTooLarge;
    var read_buffer: [8192]u8 = undefined;
    var reader = std.Io.File.Reader.initSize(file, io, &read_buffer, stat.size);
    var iterator = try std.zip.Iterator.init(&reader);
    var name_buffer: [4096]u8 = undefined;
    for (0..max_entries) |_| {
        if (std.Io.Clock.awake.now(io).toNanoseconds() >= deadline) return error.ArchiveLookupTimeout;
        const entry = try iterator.next() orelse return error.ArchiveMemberNotFound;
        if (entry.filename_len != member.len) continue;
        if (!std.mem.eql(u8, try entry.getFilename(&reader, &name_buffer, .{}), member)) continue;
        if (entry.uncompressed_size == 0 or entry.uncompressed_size > max_source_bytes) return error.ArchiveMemberTooLarge;
        if (entry.compressed_size > 4 * max_source_bytes) return error.ArchiveMemberTooLarge;
        const source = try allocator.alloc(u8, @intCast(entry.uncompressed_size));
        errdefer allocator.free(source);
        var writer: std.Io.Writer = .fixed(source);
        try entry.extractTo(&reader, &writer);
        if (writer.buffered().len != source.len or std.hash.Crc32.hash(source) != entry.crc32 or !std.unicode.utf8ValidateSlice(source) or std.mem.indexOfScalar(u8, source, 0) != null)
            return error.InvalidArchiveSource;
        return source;
    }
    return error.ArchiveEntryLimit;
}
