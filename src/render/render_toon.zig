const std = @import("std");

pub const RenderError = error{
    NotAnObject,
    MaxDepthExceeded,
    OutOfMemory,
};

pub const MAX_DEPTH: usize = 256;
const MAX_TASKS: usize = MAX_DEPTH * 3;

comptime {
    std.debug.assert(MAX_DEPTH > 0);
    std.debug.assert(MAX_TASKS > MAX_DEPTH);
}

pub const FieldNode = struct {
    name: []const u8,
    children: ?[]FieldNode,

    pub fn deinit(self: *const FieldNode, allocator: std.mem.Allocator) void {
        const children = self.children orelse return;
        const Frame = struct { fields: []FieldNode, index: usize };
        var stack: [MAX_DEPTH]Frame = undefined;
        var stack_len: usize = 1;
        stack[0] = .{ .fields = children, .index = 0 };
        while (stack_len > 0) {
            const frame = &stack[stack_len - 1];
            if (frame.index >= frame.fields.len) {
                allocator.free(frame.fields);
                stack_len -= 1;
                continue;
            }
            const child = &frame.fields[frame.index];
            frame.index += 1;
            if (child.children) |grandchildren| {
                std.debug.assert(stack_len < MAX_DEPTH);
                stack[stack_len] = .{ .fields = grandchildren, .index = 0 };
                stack_len += 1;
            }
        }
    }
};

const ValueTask = union(enum) {
    object: struct { object: std.json.ObjectMap, depth: usize },
    object_next: struct { iterator: std.json.ObjectMap.Iterator, depth: usize },
    key_value: struct { key: []const u8, value: std.json.Value, depth: usize },
    array: struct { key: ?[]const u8, array: std.json.Array, depth: usize },
    array_items: struct { items: []const std.json.Value, index: usize, depth: usize },
    list_item: struct { value: std.json.Value, depth: usize },
    object_list_item: struct { object: std.json.ObjectMap, depth: usize },
};

fn pushTask(
    stack: *[MAX_TASKS]ValueTask,
    stack_len: *usize,
    task: ValueTask,
) RenderError!void {
    std.debug.assert(stack_len.* <= stack.len);
    std.debug.assert(stack.len == MAX_TASKS);
    std.debug.assert(stack.len > 0);
    if (stack_len.* >= MAX_TASKS) return RenderError.MaxDepthExceeded;
    stack[stack_len.*] = task;
    stack_len.* += 1;
}

const ToonWriter = struct {
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    line_count: usize = 0,

    fn beginLine(self: *ToonWriter, depth: usize) RenderError!void {
        std.debug.assert(depth <= MAX_DEPTH);
        std.debug.assert(depth * 2 <= MAX_DEPTH * 2);
        std.debug.assert(self.line_count <= std.math.maxInt(u32));
        if (self.line_count > 0) {
            try self.out.append(self.allocator, '\n');
        }
        self.line_count += 1;
        try self.out.appendNTimes(self.allocator, ' ', depth * 2);
    }

    fn writeObject(self: *ToonWriter, object: std.json.ObjectMap, depth: usize) RenderError!void {
        std.debug.assert(depth <= MAX_DEPTH);
        std.debug.assert(object.count() <= std.math.maxInt(u32));
        var stack: [MAX_TASKS]ValueTask = undefined;
        var stack_len: usize = 0;
        try pushTask(&stack, &stack_len, .{ .object = .{ .object = object, .depth = depth } });
        while (stack_len > 0) {
            stack_len -= 1;
            try self.runTask(&stack, &stack_len, stack[stack_len]);
        }
    }

    fn runTask(
        self: *ToonWriter,
        stack: *[MAX_TASKS]ValueTask,
        stack_len: *usize,
        task: ValueTask,
    ) RenderError!void {
        std.debug.assert(stack_len.* <= MAX_TASKS);
        std.debug.assert(stack.len == MAX_TASKS);
        switch (task) {
            .object => |frame| {
                try validateDepth(frame.depth);
                try pushObjectFields(stack, stack_len, frame.object.iterator(), frame.depth);
            },
            .object_next => |frame| {
                try pushObjectFields(stack, stack_len, frame.iterator, frame.depth);
            },
            .key_value => |frame| try self.runKeyValue(
                stack,
                stack_len,
                frame.key,
                frame.value,
                frame.depth,
            ),
            .array => |frame| try self.runArray(
                stack,
                stack_len,
                frame.key,
                frame.array,
                frame.depth,
            ),
            .array_items => |frame| {
                if (frame.index < frame.items.len) {
                    try pushTask(stack, stack_len, .{ .array_items = .{
                        .items = frame.items,
                        .index = frame.index + 1,
                        .depth = frame.depth,
                    } });
                    try pushTask(stack, stack_len, .{ .list_item = .{
                        .value = frame.items[frame.index],
                        .depth = frame.depth,
                    } });
                }
            },
            .list_item => |frame| try self.runListItem(stack, stack_len, frame.value, frame.depth),
            .object_list_item => |frame| try self.runObjectListItem(
                stack,
                stack_len,
                frame.object,
                frame.depth,
            ),
        }
    }

    fn pushObjectFields(
        stack: *[MAX_TASKS]ValueTask,
        stack_len: *usize,
        iterator: std.json.ObjectMap.Iterator,
        depth: usize,
    ) RenderError!void {
        std.debug.assert(depth <= MAX_DEPTH);
        std.debug.assert(stack_len.* <= MAX_TASKS);
        var next = iterator;
        if (next.next()) |entry| {
            try pushTask(stack, stack_len, .{
                .object_next = .{ .iterator = next, .depth = depth },
            });
            try pushTask(stack, stack_len, .{ .key_value = .{
                .key = entry.key_ptr.*,
                .value = entry.value_ptr.*,
                .depth = depth,
            } });
        }
    }

    fn runKeyValue(
        self: *ToonWriter,
        stack: *[MAX_TASKS]ValueTask,
        stack_len: *usize,
        key: []const u8,
        value: std.json.Value,
        depth: usize,
    ) RenderError!void {
        std.debug.assert(depth <= MAX_DEPTH);
        std.debug.assert(key.len <= std.math.maxInt(u32));
        switch (value) {
            .array => |array| try pushTask(stack, stack_len, .{ .array = .{
                .key = key,
                .array = array,
                .depth = depth,
            } }),
            .object => |object| {
                if (try extractKeyedTabularFields(self.allocator, &object)) |fields| {
                    defer freeFields(self.allocator, fields);
                    try self.beginLine(depth);
                    try self.writeHeader(object.count(), key, fields, true);
                    try self.writeKeyedEntryRows(object, fields, depth + 1);
                    return;
                }

                try self.beginLine(depth);
                try self.writeEncodedKey(key);
                try self.out.append(self.allocator, ':');
                if (object.count() > 0) {
                    try pushTask(stack, stack_len, .{ .object = .{
                        .object = object,
                        .depth = depth + 1,
                    } });
                }
            },
            else => {
                try self.beginLine(depth);
                try self.writeEncodedKey(key);
                try self.out.appendSlice(self.allocator, ": ");
                try self.writePrimitive(value);
            },
        }
    }

    fn runArray(
        self: *ToonWriter,
        stack: *[MAX_TASKS]ValueTask,
        stack_len: *usize,
        key: ?[]const u8,
        array: std.json.Array,
        depth: usize,
    ) RenderError!void {
        try validateDepth(depth);
        std.debug.assert(array.items.len <= std.math.maxInt(u32));
        std.debug.assert(stack_len.* <= MAX_TASKS);

        if (array.items.len == 0) {
            try self.beginLine(depth);
            if (key) |name| {
                try self.writeEncodedKey(name);
                try self.out.appendSlice(self.allocator, ": []");
            } else {
                try self.out.appendSlice(self.allocator, "[]");
            }
            return;
        }

        if (allPrimitives(array.items)) {
            try self.beginLine(depth);
            try self.writeHeader(array.items.len, key, null, false);
            try self.writeInlineValues(array.items);
            return;
        }

        if (allObjects(array.items)) {
            if (try extractTabularFields(self.allocator, array.items)) |fields| {
                defer freeFields(self.allocator, fields);
                try self.beginLine(depth);
                try self.writeHeader(array.items.len, key, fields, false);
                try self.writeTabularRows(array.items, fields, depth + 1);
                return;
            }
        }

        try self.beginLine(depth);
        try self.writeHeader(array.items.len, key, null, false);
        try pushTask(stack, stack_len, .{ .array_items = .{
            .items = array.items,
            .index = 0,
            .depth = depth + 1,
        } });
    }

    fn runListItem(
        self: *ToonWriter,
        stack: *[MAX_TASKS]ValueTask,
        stack_len: *usize,
        value: std.json.Value,
        depth: usize,
    ) RenderError!void {
        std.debug.assert(depth <= MAX_DEPTH);
        std.debug.assert(stack_len.* <= MAX_TASKS);
        try validateDepth(depth);

        switch (value) {
            .array => |array| {
                try self.beginLine(depth);
                try self.out.appendSlice(self.allocator, "- ");
                try self.writeHeader(array.items.len, null, null, false);
                if (allPrimitives(array.items)) {
                    try self.writeInlineValues(array.items);
                } else {
                    try pushTask(stack, stack_len, .{ .array_items = .{
                        .items = array.items,
                        .index = 0,
                        .depth = depth + 1,
                    } });
                }
            },
            .object => |object| try pushTask(stack, stack_len, .{ .object_list_item = .{
                .object = object,
                .depth = depth,
            } }),
            else => {
                try self.beginLine(depth);
                try self.out.appendSlice(self.allocator, "- ");
                try self.writePrimitive(value);
            },
        }
    }

    fn runObjectListItem(
        self: *ToonWriter,
        stack: *[MAX_TASKS]ValueTask,
        stack_len: *usize,
        object: std.json.ObjectMap,
        depth: usize,
    ) RenderError!void {
        std.debug.assert(depth <= MAX_DEPTH);
        if (object.count() == 0) {
            try self.beginLine(depth);
            try self.out.appendSlice(self.allocator, "-");
            return;
        }
        std.debug.assert(object.count() > 0);

        var iterator = object.iterator();
        const first = iterator.next().?;
        const first_key = first.key_ptr.*;
        const first_value = first.value_ptr.*;

        if (try self.writeObjectListArrayTabular(first_value, first_key, depth)) {
            try pushTask(stack, stack_len, .{
                .object_next = .{ .iterator = iterator, .depth = depth + 1 },
            });
            return;
        }
        if (try self.writeObjectListObjectTabular(first_value, first_key, depth)) {
            try pushTask(stack, stack_len, .{
                .object_next = .{ .iterator = iterator, .depth = depth + 1 },
            });
            return;
        }
        try pushTask(stack, stack_len, .{
            .object_next = .{ .iterator = iterator, .depth = depth + 1 },
        });
        try self.runObjectListFirstValue(stack, stack_len, first_key, first_value, depth);
    }

    fn writeObjectListArrayTabular(
        self: *ToonWriter,
        first_value: std.json.Value,
        first_key: []const u8,
        depth: usize,
    ) RenderError!bool {
        std.debug.assert(depth <= MAX_DEPTH);
        std.debug.assert(first_key.len <= std.math.maxInt(u32));
        if (first_value != .array) return false;
        const array = first_value.array;
        if (array.items.len == 0 or !allObjects(array.items)) return false;
        const fields = try extractTabularFields(self.allocator, array.items) orelse return false;
        defer freeFields(self.allocator, fields);
        try self.beginLine(depth);
        try self.out.appendSlice(self.allocator, "- ");
        try self.writeHeader(array.items.len, first_key, fields, false);
        try self.writeTabularRows(array.items, fields, depth + 2);
        return true;
    }

    fn writeObjectListObjectTabular(
        self: *ToonWriter,
        first_value: std.json.Value,
        first_key: []const u8,
        depth: usize,
    ) RenderError!bool {
        std.debug.assert(depth <= MAX_DEPTH);
        std.debug.assert(first_key.len <= std.math.maxInt(u32));
        if (first_value != .object) return false;
        const first_object = first_value.object;
        const fields = try extractKeyedTabularFields(
            self.allocator,
            &first_object,
        ) orelse return false;
        defer freeFields(self.allocator, fields);
        try self.beginLine(depth);
        try self.out.appendSlice(self.allocator, "- ");
        try self.writeHeader(first_object.count(), first_key, fields, true);
        try self.writeKeyedEntryRows(first_object, fields, depth + 2);
        return true;
    }

    fn runObjectListFirstValue(
        self: *ToonWriter,
        stack: *[MAX_TASKS]ValueTask,
        stack_len: *usize,
        first_key: []const u8,
        first_value: std.json.Value,
        depth: usize,
    ) RenderError!void {
        std.debug.assert(depth <= MAX_DEPTH);
        std.debug.assert(first_key.len <= std.math.maxInt(u32));
        switch (first_value) {
            .array => |array| {
                try self.beginLine(depth);
                try self.out.appendSlice(self.allocator, "- ");
                try self.writeEncodedKey(first_key);
                if (array.items.len == 0) {
                    try self.out.appendSlice(self.allocator, ": []");
                } else {
                    try self.writeHeader(array.items.len, null, null, false);
                    if (allPrimitives(array.items)) {
                        try self.writeInlineValues(array.items);
                    } else {
                        try pushTask(stack, stack_len, .{ .array_items = .{
                            .items = array.items,
                            .index = 0,
                            .depth = depth + 2,
                        } });
                    }
                }
            },
            .object => |first_object| {
                try self.beginLine(depth);
                try self.out.appendSlice(self.allocator, "- ");
                try self.writeEncodedKey(first_key);
                try self.out.append(self.allocator, ':');
                if (first_object.count() > 0) {
                    try pushTask(stack, stack_len, .{ .object = .{
                        .object = first_object,
                        .depth = depth + 2,
                    } });
                }
            },
            else => {
                try self.beginLine(depth);
                try self.out.appendSlice(self.allocator, "- ");
                try self.writeEncodedKey(first_key);
                try self.out.appendSlice(self.allocator, ": ");
                try self.writePrimitive(first_value);
            },
        }
    }

    fn writeHeader(
        self: *ToonWriter,
        length: usize,
        key: ?[]const u8,
        fields: ?[]const FieldNode,
        keyed: bool,
    ) RenderError!void {
        std.debug.assert(length <= std.math.maxInt(u32));
        std.debug.assert(fields == null or fields.?.len > 0);
        std.debug.assert(key == null or key.?.len <= std.math.maxInt(u32));
        if (key) |name| {
            try self.writeEncodedKey(name);
        }

        if (keyed) {
            try self.out.print(self.allocator, "[{d}:]", .{length});
        } else {
            try self.out.print(self.allocator, "[{d}]", .{length});
        }

        if (fields) |field_list| {
            try self.out.append(self.allocator, '{');
            try self.writeFieldSegment(field_list);
            try self.out.append(self.allocator, '}');
        }

        try self.out.append(self.allocator, ':');
    }

    fn writeFieldSegment(self: *ToonWriter, fields: []const FieldNode) RenderError!void {
        std.debug.assert(fields.len <= std.math.maxInt(u32));
        std.debug.assert(fields.len > 0);
        const Frame = struct { fields: []const FieldNode, index: usize };
        var stack: [MAX_DEPTH]Frame = undefined;
        std.debug.assert(stack.len == MAX_DEPTH);
        var stack_len: usize = 1;
        std.debug.assert(stack_len <= stack.len);
        stack[0] = .{ .fields = fields, .index = 0 };
        while (stack_len > 0) {
            const frame = &stack[stack_len - 1];
            if (frame.index >= frame.fields.len) {
                stack_len -= 1;
                if (stack_len > 0) {
                    try self.out.append(self.allocator, '}');
                }
                continue;
            }
            const field = frame.fields[frame.index];
            const index = frame.index;
            frame.index += 1;
            if (index > 0) {
                try self.out.append(self.allocator, ',');
            }
            try self.writeEncodedKey(field.name);
            if (field.children) |children| {
                try self.out.append(self.allocator, '{');
                if (stack_len >= MAX_DEPTH) return RenderError.MaxDepthExceeded;
                stack[stack_len] = .{ .fields = children, .index = 0 };
                stack_len += 1;
            }
        }
    }

    fn writeTabularRows(
        self: *ToonWriter,
        rows: []const std.json.Value,
        fields: []const FieldNode,
        depth: usize,
    ) RenderError!void {
        std.debug.assert(rows.len > 0);
        std.debug.assert(rows.len <= std.math.maxInt(u32));
        std.debug.assert(fields.len > 0);
        for (rows) |row| {
            try self.writeTabularRow(row, fields, depth);
        }
    }

    fn writeTabularRow(
        self: *ToonWriter,
        value: std.json.Value,
        fields: []const FieldNode,
        depth: usize,
    ) RenderError!void {
        std.debug.assert(fields.len > 0);
        std.debug.assert(depth <= MAX_DEPTH + 1);
        const row = switch (value) {
            .object => |object| object,
            else => unreachable,
        };

        var leaves = try std.ArrayList(std.json.Value).initCapacity(self.allocator, 0);
        defer leaves.deinit(self.allocator);
        try collectRowLeaves(self.allocator, &row, fields, &leaves);

        try self.beginLine(depth);
        try self.writeJoinedValues(leaves.items);
    }

    fn writeKeyedEntryRows(
        self: *ToonWriter,
        object: std.json.ObjectMap,
        fields: []const FieldNode,
        depth: usize,
    ) RenderError!void {
        std.debug.assert(fields.len > 0);
        std.debug.assert(depth <= MAX_DEPTH + 1);
        var iterator = object.iterator();
        while (iterator.next()) |entry| {
            const row = switch (entry.value_ptr.*) {
                .object => |entry_object| entry_object,
                else => unreachable,
            };

            var leaves = try std.ArrayList(std.json.Value).initCapacity(self.allocator, 0);
            defer leaves.deinit(self.allocator);
            try collectRowLeaves(self.allocator, &row, fields, &leaves);

            try self.beginLine(depth);
            try self.writeEncodedKey(entry.key_ptr.*);
            try self.out.appendSlice(self.allocator, ": ");
            try self.writeJoinedValues(leaves.items);
        }
    }

    fn writeInlineValues(self: *ToonWriter, values: []const std.json.Value) RenderError!void {
        std.debug.assert(values.len <= std.math.maxInt(u32));
        if (values.len == 0) return;

        try self.out.append(self.allocator, ' ');
        try self.writeJoinedValues(values);
    }

    fn writeJoinedValues(self: *ToonWriter, values: []const std.json.Value) RenderError!void {
        std.debug.assert(self.line_count > 0);
        std.debug.assert(values.len <= std.math.maxInt(u32));
        for (values, 0..) |value, index| {
            std.debug.assert(index < values.len);
            if (index > 0) {
                try self.out.append(self.allocator, ',');
            }
            try self.writePrimitive(value);
        }
    }

    fn writePrimitive(self: *ToonWriter, value: std.json.Value) RenderError!void {
        std.debug.assert(isPrimitive(value));
        std.debug.assert(self.out.items.len <= std.math.maxInt(u32));
        switch (value) {
            .null => try self.out.appendSlice(self.allocator, "null"),
            .bool => |boolean| try self.out.appendSlice(
                self.allocator,
                if (boolean) "true" else "false",
            ),
            .integer => |integer| try self.out.print(self.allocator, "{d}", .{integer}),
            .float => |float| try writeCanonicalFloat(self, float),
            .number_string => |number| try writeCanonicalNumberString(self, number),
            .string => |string| {
                if (needsQuoting(string)) {
                    try self.writeQuotedString(string);
                } else {
                    try self.out.appendSlice(self.allocator, string);
                }
            },
            .array, .object => unreachable,
        }
    }

    fn writeEncodedKey(self: *ToonWriter, key: []const u8) RenderError!void {
        std.debug.assert(key.len <= std.math.maxInt(u32));
        if (isValidUnquotedKey(key)) {
            try self.out.appendSlice(self.allocator, key);
        } else {
            try self.writeQuotedString(key);
        }
    }

    fn writeQuotedString(self: *ToonWriter, value: []const u8) RenderError!void {
        std.debug.assert(value.len <= std.math.maxInt(u32));
        std.debug.assert(self.out.items.len <= std.math.maxInt(u32));
        try self.out.append(self.allocator, '"');
        for (value) |byte| {
            switch (byte) {
                '\\' => try self.out.appendSlice(self.allocator, "\\\\"),
                '"' => try self.out.appendSlice(self.allocator, "\\\""),
                '\n' => try self.out.appendSlice(self.allocator, "\\n"),
                '\r' => try self.out.appendSlice(self.allocator, "\\r"),
                '\t' => try self.out.appendSlice(self.allocator, "\\t"),
                else => {
                    if (byte <= 0x1f) {
                        const hex = "0123456789abcdef";
                        try self.out.appendSlice(self.allocator, "\\u00");
                        try self.out.append(self.allocator, hex[byte >> 4]);
                        try self.out.append(self.allocator, hex[byte & 0x0f]);
                    } else {
                        try self.out.append(self.allocator, byte);
                    }
                },
            }
        }
        try self.out.append(self.allocator, '"');
    }
};

pub fn renderPlanToon(
    allocator: std.mem.Allocator,
    plan_value: std.json.Value,
) RenderError![]const u8 {
    if (plan_value != .object) {
        return RenderError.NotAnObject;
    }
    std.debug.assert(plan_value.object.count() <= std.math.maxInt(u32));

    var out = try std.ArrayList(u8).initCapacity(allocator, 0);
    errdefer out.deinit(allocator);

    var writer = ToonWriter{ .out = &out, .allocator = allocator };

    if (try extractKeyedTabularFields(allocator, &plan_value.object)) |fields| {
        defer freeFields(allocator, fields);
        try writer.beginLine(0);
        try writer.writeHeader(plan_value.object.count(), null, fields, true);
        try writer.writeKeyedEntryRows(plan_value.object, fields, 1);
    } else {
        try writer.writeObject(plan_value.object, 0);
    }

    std.debug.assert(writer.line_count > 0);
    std.debug.assert(out.items.len <= std.math.maxInt(u32));
    return try out.toOwnedSlice(allocator);
}

fn freeFields(allocator: std.mem.Allocator, fields: []FieldNode) void {
    std.debug.assert(fields.len <= std.math.maxInt(u32));
    for (fields) |*field| {
        field.deinit(allocator);
    }
    allocator.free(fields);
}

fn validateDepth(depth: usize) RenderError!void {
    std.debug.assert(MAX_DEPTH > 0);
    if (depth > MAX_DEPTH) {
        return RenderError.MaxDepthExceeded;
    }
}

pub fn extractTabularFields(
    allocator: std.mem.Allocator,
    rows: []const std.json.Value,
) RenderError!?[]FieldNode {
    std.debug.assert(rows.len <= std.math.maxInt(u32));
    if (rows.len == 0) return null;

    const objects = try allocator.alloc(*const std.json.ObjectMap, rows.len);
    defer allocator.free(objects);

    for (rows, 0..) |*row, index| {
        switch (row.*) {
            .object => |*object| objects[index] = object,
            else => return null,
        }
    }

    return extractFieldsFromObjects(allocator, objects, 0);
}

pub fn extractKeyedTabularFields(
    allocator: std.mem.Allocator,
    object: *const std.json.ObjectMap,
) RenderError!?[]FieldNode {
    std.debug.assert(object.count() <= std.math.maxInt(u32));
    if (object.count() < 2) return null;

    const entry_objects = try allocator.alloc(*const std.json.ObjectMap, object.count());
    defer allocator.free(entry_objects);

    var iterator = object.iterator();
    var index: usize = 0;
    while (iterator.next()) |entry| {
        switch (entry.value_ptr.*) {
            .object => |*entry_object| {
                if (entry_object.count() == 0) return null;
                entry_objects[index] = entry_object;
            },
            else => return null,
        }
        index += 1;
    }

    return extractFieldsFromObjects(allocator, entry_objects, 0);
}

const BuildFrame = struct {
    fields: []FieldNode,
    keys: []const []const u8,
    objects: []const *const std.json.ObjectMap,
    depth: usize,
    built: usize,
    owns_objects: bool,
    parent_field: ?*FieldNode,
};

fn startBuildFrame(
    allocator: std.mem.Allocator,
    objects: []const *const std.json.ObjectMap,
    depth: usize,
    owns_objects: bool,
    parent_field: ?*FieldNode,
) RenderError!?BuildFrame {
    std.debug.assert(objects.len > 0);
    std.debug.assert(depth <= MAX_DEPTH);
    std.debug.assert(objects.len <= std.math.maxInt(u32));
    const keys = objects[0].keys();
    std.debug.assert(keys.len <= std.math.maxInt(u32));
    if (keys.len == 0) return null;
    for (objects) |object| {
        if (object.count() != keys.len) return null;
        for (keys) |key| {
            if (object.getPtr(key) == null) return null;
        }
    }
    const fields = try allocator.alloc(FieldNode, keys.len);
    return .{
        .fields = fields,
        .keys = keys,
        .objects = objects,
        .depth = depth,
        .built = 0,
        .owns_objects = owns_objects,
        .parent_field = parent_field,
    };
}

fn buildNextField(
    allocator: std.mem.Allocator,
    stack: *[MAX_DEPTH + 1]BuildFrame,
    stack_len: *usize,
) RenderError!bool {
    const frame = &stack[stack_len.* - 1];
    std.debug.assert(stack_len.* > 0);
    std.debug.assert(stack_len.* <= stack.len);
    std.debug.assert(frame.built < frame.keys.len);
    const key = frame.keys[frame.built];

    const values = try allocator.alloc(*const std.json.Value, frame.objects.len);
    defer allocator.free(values);
    for (frame.objects, 0..) |object, index| {
        const value = object.getPtr(key) orelse return false;
        values[index] = value;
    }

    var all_primitive = true;
    for (values) |value| {
        if (!isPrimitive(value.*)) {
            all_primitive = false;
            break;
        }
    }
    if (all_primitive) {
        frame.fields[frame.built] = .{ .name = key, .children = null };
        frame.built += 1;
        return true;
    }
    if (frame.depth >= MAX_DEPTH) return false;

    const child_objects = try allocator.alloc(*const std.json.ObjectMap, values.len);
    var child_objects_owned = true;
    defer if (child_objects_owned) allocator.free(child_objects);
    for (values, 0..) |value, index| {
        switch (value.*) {
            .object => |*object| {
                if (object.count() == 0) return false;
                child_objects[index] = object;
            },
            else => return false,
        }
    }

    std.debug.assert(stack_len.* < stack.len);
    frame.fields[frame.built] = .{ .name = key, .children = null };
    const parent_field = &frame.fields[frame.built];
    const child_optional = try startBuildFrame(
        allocator,
        child_objects,
        frame.depth + 1,
        true,
        parent_field,
    );
    stack[stack_len.*] = child_optional orelse return false;
    child_objects_owned = false;
    stack_len.* += 1;
    return true;
}

fn freeBuildFrames(allocator: std.mem.Allocator, frames: []BuildFrame) void {
    std.debug.assert(frames.len <= MAX_DEPTH + 1);
    for (frames) |*frame| {
        std.debug.assert(frame.built <= frame.fields.len);
        for (frame.fields[0..frame.built]) |*field| {
            field.deinit(allocator);
        }
        allocator.free(frame.fields);
        if (frame.owns_objects) allocator.free(frame.objects);
    }
}

fn extractFieldsFromObjects(
    allocator: std.mem.Allocator,
    objects: []const *const std.json.ObjectMap,
    depth: usize,
) RenderError!?[]FieldNode {
    std.debug.assert(objects.len > 0);
    std.debug.assert(depth <= MAX_DEPTH);
    var stack: [MAX_DEPTH + 1]BuildFrame = undefined;
    var stack_len: usize = 0;
    std.debug.assert(stack.len == MAX_DEPTH + 1);
    var result: ?[]FieldNode = null;
    var cleanup = true;
    defer if (cleanup) freeBuildFrames(allocator, stack[0..stack_len]);

    const root_optional = try startBuildFrame(allocator, objects, depth, false, null);
    stack[0] = root_optional orelse return null;
    stack_len = 1;

    while (stack_len > 0) {
        const frame = &stack[stack_len - 1];
        if (frame.built < frame.keys.len) {
            if (!try buildNextField(allocator, &stack, &stack_len)) return null;
            continue;
        }

        const parent_field = frame.parent_field;
        const fields = frame.fields;
        if (frame.owns_objects) allocator.free(frame.objects);
        if (parent_field) |field| {
            std.debug.assert(stack_len >= 2);
            std.debug.assert(field.children == null);
            field.children = fields;
            const parent = &stack[stack_len - 2];
            std.debug.assert(parent.built < parent.fields.len);
            parent.built += 1;
        } else {
            result = fields;
            cleanup = false;
        }
        stack_len -= 1;
    }

    return result;
}

fn collectRowLeaves(
    allocator: std.mem.Allocator,
    row: *const std.json.ObjectMap,
    fields: []const FieldNode,
    leaves: *std.ArrayList(std.json.Value),
) RenderError!void {
    const Frame = struct {
        row: *const std.json.ObjectMap,
        fields: []const FieldNode,
        index: usize,
    };
    var stack: [MAX_DEPTH]Frame = undefined;
    var stack_len: usize = 1;
    std.debug.assert(fields.len > 0);
    std.debug.assert(stack.len == MAX_DEPTH);
    stack[0] = .{ .row = row, .fields = fields, .index = 0 };
    while (stack_len > 0) {
        const frame = &stack[stack_len - 1];
        if (frame.index >= frame.fields.len) {
            stack_len -= 1;
            continue;
        }
        const field = frame.fields[frame.index];
        frame.index += 1;
        const value = frame.row.getPtr(field.name).?;
        if (field.children) |children| {
            switch (value.*) {
                .object => |*nested| {
                    if (stack_len >= MAX_DEPTH) return RenderError.MaxDepthExceeded;
                    stack[stack_len] = .{ .row = nested, .fields = children, .index = 0 };
                    stack_len += 1;
                },
                else => unreachable,
            }
        } else {
            try leaves.append(allocator, value.*);
        }
    }
}

fn allPrimitives(values: []const std.json.Value) bool {
    std.debug.assert(values.len <= std.math.maxInt(u32));
    for (values) |value| {
        if (!isPrimitive(value)) return false;
    }
    return true;
}

fn allObjects(values: []const std.json.Value) bool {
    std.debug.assert(values.len <= std.math.maxInt(u32));
    for (values) |value| {
        if (value != .object) return false;
    }
    return true;
}

fn isPrimitive(value: std.json.Value) bool {
    return switch (value) {
        .null, .bool, .integer, .float, .number_string, .string => true,
        .array, .object => false,
    };
}

fn writeCanonicalFloat(writer: *ToonWriter, value: f64) RenderError!void {
    std.debug.assert(writer.line_count > 0);
    std.debug.assert(writer.out.items.len <= std.math.maxInt(u32));
    if (!std.math.isFinite(value)) {
        try writer.out.appendSlice(writer.allocator, "null");
        return;
    }

    if (@trunc(value) == value and
        value >= -9223372036854775808.0 and
        value < 9223372036854775808.0)
    {
        const integer: i64 = @intFromFloat(value);
        try writer.out.print(writer.allocator, "{d}", .{integer});
        return;
    }

    try writer.out.print(writer.allocator, "{d}", .{value});
}

fn writeCanonicalNumberString(writer: *ToonWriter, value: []const u8) RenderError!void {
    std.debug.assert(value.len <= std.math.maxInt(u32));
    std.debug.assert(writer.line_count > 0);
    if (std.fmt.parseInt(i64, value, 10)) |integer| {
        try writer.out.print(writer.allocator, "{d}", .{integer});
        return;
    } else |_| {}

    if (std.fmt.parseInt(u64, value, 10)) |integer| {
        try writer.out.print(writer.allocator, "{d}", .{integer});
        return;
    } else |_| {}

    if (std.fmt.parseFloat(f64, value)) |float| {
        try writeCanonicalFloat(writer, float);
        return;
    } else |_| {}

    try writer.out.appendSlice(writer.allocator, value);
}

pub fn isValidUnquotedKey(key: []const u8) bool {
    std.debug.assert(key.len <= std.math.maxInt(u32));
    if (key.len == 0) return false;
    std.debug.assert(key.len >= 1);

    const first = key[0];
    if (!std.ascii.isAlphabetic(first) and first != '_') return false;

    for (key[1..]) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '.') return false;
    }
    return true;
}

pub fn isKeyword(value: []const u8) bool {
    std.debug.assert(value.len <= std.math.maxInt(u32));
    return std.mem.eql(u8, value, "null") or
        std.mem.eql(u8, value, "true") or
        std.mem.eql(u8, value, "false");
}

pub fn isNumericLike(value: []const u8) bool {
    std.debug.assert(value.len <= std.math.maxInt(u32));
    var index: usize = 0;

    if (index < value.len and (value[index] == '+' or value[index] == '-')) {
        index += 1;
    }

    const integer_start = index;
    while (index < value.len and std.ascii.isDigit(value[index])) {
        index += 1;
    }
    if (index == integer_start) return false;

    if (index < value.len and value[index] == '.') {
        index += 1;
        const fraction_start = index;
        while (index < value.len and std.ascii.isDigit(value[index])) {
            index += 1;
        }
        if (index == fraction_start) return false;
    }

    if (index < value.len and (value[index] == 'e' or value[index] == 'E')) {
        index += 1;
        if (index < value.len and (value[index] == '+' or value[index] == '-')) {
            index += 1;
        }
        const exponent_start = index;
        while (index < value.len and std.ascii.isDigit(value[index])) {
            index += 1;
        }
        if (index == exponent_start) return false;
    }

    std.debug.assert(index <= value.len);
    return index == value.len;
}

pub fn needsQuoting(value: []const u8) bool {
    std.debug.assert(value.len <= std.math.maxInt(u32));
    if (value.len == 0) return true;
    std.debug.assert(value.len >= 1);

    const first = value[0];
    const last = value[value.len - 1];
    if (first == ' ' or first == '\t' or last == ' ' or last == '\t') {
        return true;
    }

    if (isKeyword(value) or isNumericLike(value)) {
        return true;
    }

    for (value) |byte| {
        switch (byte) {
            ':', '"', '\\', '[', ']', '{', '}', ',' => return true,
            else => if (byte <= 0x1f) return true,
        }
    }

    return first == '-' or first == '#';
}

pub fn renderJson(allocator: std.mem.Allocator, source: []const u8) ![]const u8 {
    std.debug.assert(source.len <= std.math.maxInt(u32));
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, source, .{});
    defer parsed.deinit();
    return renderPlanToon(allocator, parsed.value);
}
