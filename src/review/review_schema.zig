const std = @import("std");

const signals_schema = @import("signals/schema.zig");

pub const max_records: usize = 10_000;
pub const max_string_bytes: usize = 8 * 1024 * 1024;
pub const max_raw_patch_bytes: usize = 16 * 1024 * 1024;
pub const max_document_bytes: usize = 32 * 1024 * 1024;

pub const SourceKind = enum { commit_range, pr };
pub const DiffStatus = enum { added, modified, deleted, renamed, copied, untracked };
pub const ReviewStatus = enum { ok, failed, timed_out, skipped };
pub const FindingSeverity = enum { critical, warning, suggestion, nit };
pub const AnchorSide = enum { new, old, file };

pub const CommitSummary = struct {
    sha: []const u8,
    subject: []const u8,
};

pub const ReviewSource = struct {
    kind: SourceKind,
    repoRoot: []const u8,
    checkoutRoot: []const u8,
    baseRef: []const u8,
    baseSha: []const u8,
    headRef: []const u8,
    headSha: []const u8,
    prUrl: ?[]const u8 = null,
    prNumber: ?u32 = null,
    commits: []CommitSummary,
};

pub const DiffFileSummary = struct {
    oldPath: []const u8,
    newPath: []const u8,
    status: DiffStatus,
    additions: u32,
    deletions: u32,
};

pub const DiffDocument = struct {
    rawPatch: []const u8,
    files: []DiffFileSummary,
};

pub const FindingAnchor = struct {
    file: []const u8,
    side: AnchorSide,
    startLine: u32,
    endLine: u32,
};

pub const RelatedLocation = struct {
    file: []const u8,
    startLine: u32,
    endLine: u32,
    label: []const u8,
};

pub const Finding = struct {
    id: []const u8,
    severity: FindingSeverity,
    title: []const u8,
    reason: []const u8,
    anchor: ?FindingAnchor,
    suggestedFix: ?[]const u8 = null,
    relatedLocations: []RelatedLocation,
};

pub const PersonaReview = struct {
    personaId: []const u8,
    personaName: []const u8,
    description: []const u8,
    backend: []const u8,
    model: []const u8,
    status: ReviewStatus,
    errorMessage: ?[]const u8 = null,
    durationMs: u64,
    summary: []const u8,
    findings: []Finding,
};

pub const ReviewDocument = struct {
    schemaVersion: u32,
    id: []const u8,
    title: []const u8,
    project: []const u8,
    generatedAt: []const u8,
    source: ReviewSource,
    diff: DiffDocument,
    reviews: []PersonaReview,
    signals: ?signals_schema.ReviewSignals = null,
    arena: ?std.heap.ArenaAllocator = null,

    pub fn jsonStringify(self: ReviewDocument, writer: anytype) !void {
        try writer.write(.{
            .schemaVersion = self.schemaVersion,
            .id = self.id,
            .title = self.title,
            .project = self.project,
            .generatedAt = self.generatedAt,
            .source = self.source,
            .diff = self.diff,
            .reviews = self.reviews,
            .signals = self.signals,
        });
    }

    pub fn deinit(self: *ReviewDocument, allocator: std.mem.Allocator) void {
        _ = allocator;
        if (self.arena) |*arena| arena.deinit();
        self.arena = null;
    }
};

const ReviewDocumentWire = struct {
    schemaVersion: u32,
    id: []const u8,
    title: []const u8,
    project: []const u8,
    generatedAt: []const u8,
    source: ReviewSource,
    diff: DiffDocument,
    reviews: []PersonaReview,
    signals: ?signals_schema.ReviewSignals = null,
};

pub const ReviewError = error{
    InvalidJson,
    InvalidDocument,
    DuplicateFindingId,
    OutOfMemory,
    DocumentTooLarge,
};

pub fn parseAndValidate(allocator: std.mem.Allocator, bytes: []const u8) ReviewError!ReviewDocument {
    if (bytes.len == 0 or bytes.len > max_document_bytes) return error.DocumentTooLarge;

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const wire = std.json.parseFromSliceLeaky(
        ReviewDocumentWire,
        arena.allocator(),
        bytes,
        .{ .allocate = .alloc_always },
    ) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidJson,
    };
    var document: ReviewDocument = .{
        .schemaVersion = wire.schemaVersion,
        .id = wire.id,
        .title = wire.title,
        .project = wire.project,
        .generatedAt = wire.generatedAt,
        .source = wire.source,
        .diff = wire.diff,
        .reviews = wire.reviews,
        .signals = wire.signals,
    };
    try validate(arena.allocator(), &document);
    if (document.signals) |signals| {
        try signals_schema.validateUniqueIds(arena.allocator(), signals.items);
    }
    document.arena = arena;
    return document;
}

pub fn serializeAlloc(allocator: std.mem.Allocator, document: ReviewDocument) ReviewError![]u8 {
    try validateConst(allocator, &document);
    if (document.signals) |signals| {
        try signals_schema.validateUniqueIds(allocator, signals.items);
    }
    return std.json.Stringify.valueAlloc(allocator, document, .{ .emit_null_optional_fields = true }) catch error.OutOfMemory;
}

fn validateConst(allocator: std.mem.Allocator, document: *const ReviewDocument) ReviewError!void {
    if (document.schemaVersion != 1 and document.schemaVersion != 2) return error.InvalidDocument;
    try requireText(document.id);
    try requireText(document.title);
    try requireText(document.project);
    try requireText(document.generatedAt);
    try requireText(document.source.repoRoot);
    try requireText(document.source.checkoutRoot);
    try requireText(document.source.baseRef);
    try requireText(document.source.baseSha);
    try requireText(document.source.headRef);
    try requireText(document.source.headSha);
    try requireCount(document.source.commits.len);
    for (document.source.commits) |commit| {
        try requireText(commit.sha);
        try requireText(commit.subject);
    }
    if (document.diff.rawPatch.len > max_raw_patch_bytes) return error.InvalidDocument;
    try requireCount(document.diff.files.len);
    for (document.diff.files) |file| {
        if (file.status != .added and file.status != .untracked) try requireText(file.oldPath);
        if (file.status != .deleted) try requireText(file.newPath);
    }
    try requireCount(document.reviews.len);
    for (document.reviews) |review| {
        try requireText(review.personaId);
        try requireText(review.personaName);
        try requireText(review.description);
        try requireText(review.backend);
        try requireText(review.model);
        try requireCount(review.findings.len);
        var finding_ids: std.StringHashMapUnmanaged(void) = .empty;
        defer finding_ids.deinit(allocator);
        for (review.findings) |finding| {
            try requireText(finding.id);
            const entry = try finding_ids.getOrPut(allocator, finding.id);
            if (entry.found_existing) return error.DuplicateFindingId;
            try requireText(finding.title);
            try requireText(finding.reason);
            try requireCount(finding.relatedLocations.len);
            if (finding.anchor) |anchor| {
                try requireText(anchor.file);
                if (anchor.side != .file and (anchor.startLine == 0 or anchor.endLine < anchor.startLine)) return error.InvalidDocument;
            }
            for (finding.relatedLocations) |location| {
                try requireText(location.file);
                try requireText(location.label);
                if (location.startLine == 0 or location.endLine < location.startLine) return error.InvalidDocument;
            }
        }
    }
    if (document.signals) |signals| {
        try signals_schema.validateSignals(&signals);
    }
}

fn validate(allocator: std.mem.Allocator, document: *const ReviewDocument) ReviewError!void {
    try validateConst(allocator, document);
}

fn requireText(value: []const u8) ReviewError!void {
    if (value.len == 0 or value.len > max_string_bytes) return error.InvalidDocument;
}

fn requireCount(value: usize) ReviewError!void {
    if (value > max_records) return error.InvalidDocument;
}
