const std = @import("std");
const options = @import("../loop_options.zig");
const config = @import("../loop_config.zig");
const models = @import("../loop_models.zig");
const backend_validation = @import("../loop_backend.zig");

pub const FormMode = enum { launch, defaults_only, @"resume" };
pub const FormAction = enum { none, start, save_defaults, cancel };
pub const View = enum { main, verifier, advanced, picker, text_input };
pub const Key = union(enum) {
    up,
    down,
    left,
    right,
    enter,
    escape,
    backspace,
    tab,
    ctrl_c,
    char: u8,
};
pub const ValidationError = enum { missing_prompt, invalid_policy, invalid_context, invalid_limit };
pub const TextField = enum {
    prompt,
    model,
    reasoning,
    compact_threshold,
    max_turns,
    turn_timeout,
    total_timeout,
    token_budget,
    backend_bin,
    verifier_model,
    verifier_reasoning,
    verifier_bin,
    verifier_args,
    context_window,
    log_dir,
    etiquette,
    env,
    env_files,
    path_prepend,
    extra_args,
};

pub const FormState = struct {
    run: options.RunOptions,
    mode: FormMode,
    overrides: config.ProjectOverrides,
    view: View = .main,
    cursor: usize = 0,
    picker_cursor: usize = 0,
    error_message: ?[]const u8 = null,
    toast_message: ?[]const u8 = null,
    editing_field: ?TextField = null,
    edit_buffer: [4096]u8 = undefined,
    edit_len: usize = 0,
    edit_cursor: usize = 0,
    storage: [21][4096]u8 = undefined,
    text_origin: View = .main,
    catalogs: [3]models.Catalog = .{ .{}, .{}, .{} },
    catalog_loaded: [3]bool = .{ false, false, false },
    picker_for_verifier: bool = false,
    edited_env: [16]options.EnvEntry = undefined,
    edited_lists: [4][16][]const u8 = undefined,
    edited_env_storage: [16][4096]u8 = undefined,
    edited_list_storage: [4][16][4096]u8 = undefined,

    pub fn init(
        run: options.RunOptions,
        overrides: config.ProjectOverrides,
        mode: FormMode,
    ) FormState {
        std.debug.assert(run.prompt.len <= 1024 * 1024);
        return .{
            .run = run,
            .overrides = overrides,
            .mode = mode,
            .cursor = if (mode == .launch) 14 else if (mode == .defaults_only) 13 else 8,
        };
    }

    pub fn deinit(self: *FormState, allocator: std.mem.Allocator) void {
        for (&self.catalogs, self.catalog_loaded) |*catalog, loaded| {
            if (loaded) catalog.deinit(allocator);
        }
        self.* = undefined;
    }

    pub fn rowCount(self: *const FormState) usize {
        return switch (self.view) {
            .main => if (self.mode == .launch) 15 else if (self.mode == .defaults_only) 14 else 9,
            .verifier => if (self.mode == .@"resume") 5 else 6,
            .advanced => if (self.mode == .@"resume") 4 else 9,
            .picker => self.pickerCount(),
            .text_input => 1,
        };
    }

    pub fn pickerCount(self: *const FormState) usize {
        const backend = self.pickerBackend();
        return self.catalogs[@backingInt(backend)].items.items.len + 2;
    }

    pub fn loadCatalog(self: *FormState, allocator: std.mem.Allocator, io: std.Io) !void {
        const backend = self.pickerBackend();
        const index = @backingInt(backend);
        if (self.catalog_loaded[index]) return;
        const backend_bin = if (self.picker_for_verifier)
            self.run.verifier_options.backend_bin
        else
            self.run.backend_bin;
        self.catalogs[index] = try models.load(allocator, io, backend, backend_bin);
        self.catalog_loaded[index] = true;
    }

    fn pickerBackend(self: *const FormState) options.BackendKind {
        if (self.picker_for_verifier) return self.run.verifier orelse self.run.backend;
        return self.run.backend;
    }

    pub fn validate(self: *const FormState) ?ValidationError {
        if (self.mode == .launch and
            std.mem.trim(u8, self.run.prompt, " \t\r\n").len == 0)
        {
            return .missing_prompt;
        }
        return self.validateSettings();
    }

    fn validateSettings(self: *const FormState) ?ValidationError {
        if (self.run.context_mode == .fresh and self.run.compact_threshold_pct != null) {
            return .invalid_context;
        }
        if (self.run.compact_threshold_pct) |pct| {
            if (!options.validCompactThreshold(pct)) return .invalid_context;
        }
        if (self.run.context_window) |count| if (count == 0) return .invalid_context;
        if (self.run.turn_timeout_seconds) |seconds| if (seconds == 0) return .invalid_limit;
        backend_validation.validatePolicy(.{
            .backend = self.run.backend,
            .sandbox = self.run.sandbox,
            .backend_bin = self.run.backend_bin,
            .model = self.run.model,
            .reasoning_effort = self.run.reasoning_effort,
            .yolo = self.run.yolo,
            .extra_args = self.run.extra_backend_args,
        }, null) catch return .invalid_policy;
        if (self.run.verify_enabled) {
            const verifier_backend = self.run.verifier orelse self.run.backend;
            backend_validation.validatePolicy(.{
                .backend = verifier_backend,
                .sandbox = self.run.sandbox,
                .backend_bin = self.run.verifier_options.backend_bin,
                .model = self.run.verifier_options.model,
                .reasoning_effort = self.run.verifier_options.reasoning_effort,
                .yolo = self.run.yolo,
                .extra_args = self.run.verifier_options.args,
            }, null) catch return .invalid_policy;
        }
        return null;
    }

    pub fn toRunOptions(self: *const FormState) options.RunOptions {
        var result = self.run;
        if (result.context_mode == .fresh) result.compact_threshold_pct = null;
        return result;
    }

    pub fn toUserConfig(self: *const FormState) config.Config {
        var result = config.Config.fromRunOptions(self.run);
        if (result.context_mode == .fresh) result.compact_threshold_pct = null;
        return result;
    }

    pub fn handleKey(self: *FormState, key: Key) FormAction {
        self.error_message = null;
        switch (key) {
            .ctrl_c => return .cancel,
            .escape => {
                if (self.view == .main) return .cancel;
                self.view = if (self.view == .text_input) self.text_origin else .main;
                self.editing_field = null;
                return .none;
            },
            .up => {
                if (self.view == .text_input) return .none;
                if (self.view == .picker) {
                    self.picker_cursor = if (self.picker_cursor == 0)
                        self.pickerCount() - 1
                    else
                        self.picker_cursor - 1;
                } else {
                    self.cursor = if (self.cursor == 0) self.rowCount() - 1 else self.cursor - 1;
                }
            },
            .down => {
                if (self.view == .text_input) return .none;
                if (self.view == .picker) {
                    self.picker_cursor = (self.picker_cursor + 1) % self.pickerCount();
                } else {
                    self.cursor = (self.cursor + 1) % self.rowCount();
                }
            },
            .tab => {
                if (self.view == .text_input) return .none;
                if (self.mode == .@"resume" and
                    !self.run.verify_enabled and
                    self.view == .main)
                {
                    self.error_message =
                        "Verifier settings cannot change while verification is disabled.";
                    return .none;
                }
                self.view = if (self.view == .main)
                    .verifier
                else if (self.view == .verifier)
                    .advanced
                else
                    .main;
                self.cursor = 0;
            },
            .left, .right => {
                if (self.view == .text_input) {
                    self.edit_cursor = if (key == .left)
                        self.previousEditCharacter()
                    else
                        self.nextEditCharacter();
                } else {
                    self.cycleSelected();
                }
            },
            .enter => return self.activate(),
            .backspace => self.editBackspace(),
            .char => |char| {
                if (char == 's' and self.view == .main and self.mode != .@"resume") {
                    return self.confirm(.save_defaults);
                }
                if (char == 'r' and self.view == .main and self.mode != .defaults_only) {
                    return self.confirm(.start);
                }
                if (self.view == .text_input) self.appendEdit(char) else self.shortcut(char);
            },
        }
        return .none;
    }

    fn activate(self: *FormState) FormAction {
        if (self.view == .main) {
            if (self.mode == .@"resume") return self.activateResumeMain();
            const count = self.rowCount();
            if (self.cursor == count - 3) {
                self.view = .verifier;
                self.cursor = 0;
                return .none;
            }
            if (self.cursor == count - 2) {
                self.view = .advanced;
                self.cursor = 0;
                return .none;
            }
            if (self.cursor == count - 1) {
                return if (self.mode == .defaults_only)
                    self.confirm(.save_defaults)
                else
                    self.confirm(.start);
            }
            if (self.mode == .launch and self.cursor == 0) return self.beginEdit(.prompt);
            if (self.cursor == mainBackendIndex(self)) {
                self.cycleBackend();
            } else if (self.cursor == mainModelIndex(self)) {
                self.picker_for_verifier = false;
                self.picker_cursor = 0;
                self.view = .picker;
                return .none;
            } else if (self.cursor == mainReasoningIndex(self)) {
                return self.beginEdit(.reasoning);
            } else if (self.cursor == mainContextIndex(self)) {
                self.toggleContextMode();
            } else if (self.cursor == mainThresholdIndex(self)) {
                if (self.run.context_mode == .fresh) return .none;
                return self.beginEdit(.compact_threshold);
            } else if (self.cursor == mainTurnsIndex(self)) {
                return self.beginEdit(.max_turns);
            } else if (self.cursor == mainTurnTimeoutIndex(self)) {
                return self.beginEdit(.turn_timeout);
            } else if (self.cursor == mainTotalTimeoutIndex(self)) {
                return self.beginEdit(.total_timeout);
            } else if (self.cursor == mainTokenIndex(self)) {
                return self.beginEdit(.token_budget);
            } else if (self.cursor == mainPolicyIndex(self)) {
                self.cyclePolicy();
            } else if (self.cursor == mainVerifyIndex(self)) {
                self.run.verify_enabled = !self.run.verify_enabled;
            }
            return .none;
        }
        if (self.view == .text_input) return self.commitEdit();
        if (self.view == .picker) return self.selectPicker();
        if (self.view == .verifier) {
            if (self.mode == .@"resume") {
                switch (self.cursor) {
                    0 => self.cycleVerifierBackend(),
                    1 => {
                        self.picker_for_verifier = true;
                        self.picker_cursor = 0;
                        self.view = .picker;
                        return .none;
                    },
                    2 => return self.beginEdit(.verifier_reasoning),
                    3 => return self.beginEdit(.verifier_bin),
                    4 => return self.beginEdit(.verifier_args),
                    else => unreachable,
                }
                return .none;
            }
            switch (self.cursor) {
                0 => self.run.verify_enabled = !self.run.verify_enabled,
                1 => self.cycleVerifierBackend(),
                2 => {
                    self.picker_for_verifier = true;
                    self.picker_cursor = 0;
                    self.view = .picker;
                    return .none;
                },
                3 => return self.beginEdit(.verifier_reasoning),
                4 => return self.beginEdit(.verifier_bin),
                5 => return self.beginEdit(.verifier_args),
                else => unreachable,
            }
        } else if (self.view == .advanced) {
            if (self.mode == .@"resume") {
                switch (self.cursor) {
                    0 => return self.beginEdit(.context_window),
                    1 => return self.beginEdit(.log_dir),
                    2 => return self.beginEdit(.env),
                    3 => return self.beginEdit(.path_prepend),
                    else => unreachable,
                }
            }
            switch (self.cursor) {
                0 => return self.beginEdit(.backend_bin),
                1 => return self.beginEdit(.context_window),
                2 => return self.beginEdit(.log_dir),
                3 => self.run.output_mode = switch (self.run.output_mode) {
                    .live => .quiet,
                    .quiet => .json,
                    .json => .live,
                },
                4 => return self.beginEdit(.etiquette),
                5 => return self.beginEdit(.env),
                6 => return self.beginEdit(.env_files),
                7 => return self.beginEdit(.path_prepend),
                8 => return self.beginEdit(.extra_args),
                else => unreachable,
            }
        }
        return .none;
    }

    fn activateResumeMain(self: *FormState) FormAction {
        switch (self.cursor) {
            0 => {
                self.picker_for_verifier = false;
                self.picker_cursor = 0;
                self.view = .picker;
            },
            1 => return self.beginEdit(.reasoning),
            2 => self.toggleContextMode(),
            3 => {
                if (self.run.context_mode == .fresh) return .none;
                return self.beginEdit(.compact_threshold);
            },
            4 => return self.beginEdit(.turn_timeout),
            5 => self.cyclePolicy(),
            6 => {
                if (!self.run.verify_enabled) {
                    self.error_message =
                        "Verifier settings cannot change while verification is disabled.";
                    return .none;
                }
                self.view = .verifier;
                self.cursor = 0;
            },
            7 => {
                self.view = .advanced;
                self.cursor = 0;
            },
            8 => return self.confirm(.start),
            else => unreachable,
        }
        return .none;
    }

    fn confirm(self: *FormState, action: FormAction) FormAction {
        std.debug.assert(action == .start or action == .save_defaults);
        const validated = if (action == .start) self.validate() else self.validateSettings();
        if (validated) |validation| {
            self.error_message = switch (validation) {
                .missing_prompt => "Enter a prompt before starting.",
                .invalid_policy => "The selected policy or reasoning effort is " ++
                    "unsupported by the backend.",
                .invalid_context => "Context values must be within supported limits.",
                .invalid_limit => "Limits must be positive values.",
            };
            if (validation == .missing_prompt) self.cursor = 0;
            return .none;
        }
        return action;
    }

    fn beginEdit(self: *FormState, field: TextField) FormAction {
        self.text_origin = self.view;
        self.editing_field = field;
        self.edit_len = 0;
        if (field == .env) {
            for (self.run.env, 0..) |entry, index| {
                if (index > 0) self.appendEditBytes(",");
                self.appendEscaped(entry.key);
                self.appendEditBytes("=");
                self.appendEscaped(entry.value);
            }
        } else if (field == .env_files) {
            self.appendList(self.run.env_files);
        } else if (field == .path_prepend) {
            self.appendList(self.run.path_prepend);
        } else if (field == .extra_args) {
            self.appendList(self.run.extra_backend_args);
        } else if (field == .verifier_args) {
            self.appendList(self.run.verifier_options.args);
        } else {
            const value = self.textValue(field);
            const count = @min(value.len, self.edit_buffer.len);
            @memcpy(self.edit_buffer[0..count], value[0..count]);
            self.edit_len = count;
        }
        switch (field) {
            .compact_threshold => {
                if (self.run.compact_threshold_pct) |v| {
                    self.edit_len = tryFmt(&self.edit_buffer, "{d}", .{v});
                }
            },
            .max_turns => {
                if (self.run.max_turns) |v| {
                    self.edit_len = tryFmt(&self.edit_buffer, "{d}", .{v});
                }
            },
            .turn_timeout => {
                if (self.run.turn_timeout_seconds) |v| {
                    self.edit_len = tryFmt(&self.edit_buffer, "{d}s", .{v});
                }
            },
            .total_timeout => {
                if (self.run.timeout_seconds) |v| {
                    self.edit_len = tryFmt(&self.edit_buffer, "{d}s", .{v});
                }
            },
            .token_budget => {
                if (self.run.token_budget) |v| {
                    self.edit_len = tryFmt(&self.edit_buffer, "{d}", .{v});
                }
            },
            .context_window => {
                if (self.run.context_window) |v| {
                    self.edit_len = tryFmt(&self.edit_buffer, "{d}", .{v});
                }
            },
            .etiquette => {
                const every = self.run.etiquette_reminder_every;
                self.edit_len = tryFmt(&self.edit_buffer, "{d}", .{every});
            },
            else => {},
        }
        self.edit_cursor = self.edit_len;
        self.view = .text_input;
        return .none;
    }

    fn textValue(self: *const FormState, field: TextField) []const u8 {
        return switch (field) {
            .prompt => self.run.prompt,
            .model => self.run.model orelse "",
            .reasoning => self.run.reasoning_effort orelse "",
            .compact_threshold, .max_turns, .turn_timeout, .total_timeout, .token_budget => "",
            .backend_bin => self.run.backend_bin orelse "",
            .verifier_model => self.run.verifier_options.model orelse "",
            .verifier_reasoning => self.run.verifier_options.reasoning_effort orelse "",
            .verifier_bin => self.run.verifier_options.backend_bin orelse "",
            .verifier_args => if (self.run.verifier_options.args.len == 0)
                ""
            else
                self.run.verifier_options.args[0],
            .context_window => "",
            .log_dir => self.run.log_dir orelse "",
            .etiquette => "",
            .env, .env_files, .path_prepend, .extra_args => "",
        };
    }

    fn commitEdit(self: *FormState) FormAction {
        const field = self.editing_field orelse unreachable;
        const raw = self.edit_buffer[0..self.edit_len];
        if (!self.validEdit(field, raw)) return .none;
        const value = self.storeText(raw);
        switch (field) {
            .prompt => {
                self.run.prompt = value;
                self.run.prompt_file = null;
                self.run.prompt_explicit = true;
            },
            .model => self.run.model = if (value.len == 0) null else value,
            .reasoning => self.run.reasoning_effort = withoutDefault(value),
            .compact_threshold => {
                self.run.compact_threshold_pct = parseCompactThreshold(value);
            },
            .max_turns => self.run.max_turns = parsePositive(u32, value),
            .turn_timeout => self.run.turn_timeout_seconds = parseDuration(value),
            .total_timeout => self.run.timeout_seconds = parseDuration(value),
            .token_budget => self.run.token_budget = parsePositive(u64, value),
            .backend_bin => self.run.backend_bin = if (value.len == 0) null else value,
            .verifier_model => self.run.verifier_options.model = if (value.len == 0)
                null
            else
                value,
            .verifier_reasoning => self.run.verifier_options.reasoning_effort =
                withoutDefault(value),
            .verifier_bin => self.run.verifier_options.backend_bin = if (value.len == 0)
                null
            else
                value,
            .verifier_args => self.replaceList(
                .verifier_args,
                value,
                &self.run.verifier_options.args,
            ),
            .context_window => self.run.context_window = parseWindowOverride(value),
            .log_dir => self.run.log_dir = if (value.len == 0) null else value,
            .etiquette => if (parsePositive(u32, value)) |parsed| {
                self.run.etiquette_reminder_every = parsed;
            },
            .env => {
                self.replaceEnv(value);
            },
            .env_files => self.replaceList(.env_files, value, &self.run.env_files),
            .path_prepend => self.replaceList(.path_prepend, value, &self.run.path_prepend),
            .extra_args => self.replaceList(.extra_args, value, &self.run.extra_backend_args),
        }
        if (field == .verifier_model) self.run.verifier_options.model_explicit = true;
        if (field == .verifier_reasoning) self.run.verifier_options.reasoning_explicit = true;
        if (field == .verifier_bin) self.run.verifier_options.backend_bin_explicit = true;
        if (field == .verifier_args) self.run.verifier_options.args_explicit = true;
        self.view = if (self.text_origin == .picker) .main else self.text_origin;
        self.editing_field = null;
        return .none;
    }

    fn validEdit(self: *FormState, field: TextField, value: []const u8) bool {
        const valid = switch (field) {
            .compact_threshold => parseCompactThreshold(value) != null or
                value.len == 0 or
                std.mem.eql(u8, value, "off"),
            .max_turns => parsePositive(u32, value) != null or
                value.len == 0 or
                std.mem.eql(u8, value, "unlimited"),
            .turn_timeout, .total_timeout => parseDuration(value) != null or
                value.len == 0 or
                std.mem.eql(u8, value, "off") or
                std.mem.eql(u8, value, "unlimited"),
            .token_budget, .context_window => parsePositive(u64, value) != null or
                value.len == 0 or
                std.mem.eql(u8, value, "off") or
                std.mem.eql(u8, value, "unlimited") or
                std.mem.eql(u8, value, "auto"),
            .etiquette => parsePositive(u32, value) != null,
            .reasoning, .verifier_reasoning => validReasoning(value),
            .env => validEnv(value),
            .env_files, .path_prepend, .extra_args, .verifier_args => validList(value),
            else => true,
        };
        if (!valid) self.error_message = switch (field) {
            .compact_threshold => "Enter off or a percentage from 1 to 100.",
            .max_turns => "Enter unlimited or a positive turn count.",
            .turn_timeout, .total_timeout => "Enter unlimited or a duration " ++
                "such as 30s, 10m, or 2h.",
            .token_budget, .context_window => "Enter auto/off or a positive token count.",
            .etiquette => "Enter a positive reminder interval.",
            .reasoning, .verifier_reasoning => "Choose default, low, medium, high, xhigh, or max.",
            .env => "Enter comma-separated KEY=VALUE entries.",
            .env_files, .path_prepend, .extra_args, .verifier_args => "Enter at most 16 " ++
                "comma-separated values.",
            else => "Invalid value.",
        };
        return valid;
    }

    fn storeText(self: *FormState, value: []const u8) []const u8 {
        std.debug.assert(value.len <= 4096);
        const index = if (self.editing_field) |field| @backingInt(field) else 20;
        @memcpy(self.storage[index][0..value.len], value);
        return self.storage[index][0..value.len];
    }

    fn replaceEnv(self: *FormState, value: []const u8) void {
        if (value.len == 0) {
            self.run.env = &.{};
            return;
        }
        var count: usize = 0;
        var offset: usize = 0;
        while (offset < value.len) {
            if (count == self.edited_env.len) {
                self.error_message = "A maximum of 16 environment entries is supported.";
                return;
            }
            const entry = decodeDelimited(value, &offset, &self.edited_env_storage[count]);
            if (entry.len == 0) continue;
            const separator = std.mem.indexOfScalar(u8, entry, '=') orelse {
                self.error_message = "Environment entries must use KEY=VALUE, separated by commas.";
                return;
            };
            self.edited_env[count] = .{
                .key = entry[0..separator],
                .value = entry[separator + 1 ..],
            };
            count += 1;
        }
        self.run.env = self.edited_env[0..count];
    }

    fn replaceList(
        self: *FormState,
        field: TextField,
        value: []const u8,
        target: *[]const []const u8,
    ) void {
        if (value.len == 0) {
            target.* = &.{};
            return;
        }
        const list_index: usize = switch (field) {
            .env_files => 0,
            .path_prepend => 1,
            .extra_args => 2,
            .verifier_args => 3,
            else => unreachable,
        };
        var count: usize = 0;
        var offset: usize = 0;
        while (offset < value.len) {
            if (count == self.edited_lists[list_index].len) {
                self.error_message = "A maximum of 16 entries is supported.";
                return;
            }
            const entry = decodeDelimited(
                value,
                &offset,
                &self.edited_list_storage[list_index][count],
            );
            if (entry.len == 0) continue;
            self.edited_lists[list_index][count] = entry;
            count += 1;
        }
        target.* = self.edited_lists[list_index][0..count];
    }

    fn appendEdit(self: *FormState, char: u8) void {
        std.debug.assert(self.edit_cursor <= self.edit_len);
        if (self.edit_len == self.edit_buffer.len or char < 0x20 or char == 0x7f) return;
        std.mem.copyBackwards(
            u8,
            self.edit_buffer[self.edit_cursor + 1 .. self.edit_len + 1],
            self.edit_buffer[self.edit_cursor..self.edit_len],
        );
        self.edit_buffer[self.edit_cursor] = char;
        self.edit_len += 1;
        self.edit_cursor += 1;
    }

    fn appendEditBytes(self: *FormState, value: []const u8) void {
        const count = @min(value.len, self.edit_buffer.len -| self.edit_len);
        @memcpy(self.edit_buffer[self.edit_len .. self.edit_len + count], value[0..count]);
        self.edit_len += count;
    }

    fn appendList(self: *FormState, values: []const []const u8) void {
        for (values, 0..) |value, index| {
            if (index > 0) self.appendEditBytes(",");
            self.appendEscaped(value);
        }
    }

    fn appendEscaped(self: *FormState, value: []const u8) void {
        for (value) |char| {
            if (char == ',' or char == '\\') self.appendEditBytes("\\");
            self.appendEditBytes((&char)[0..1]);
        }
    }

    fn editBackspace(self: *FormState) void {
        if (self.view != .text_input or self.edit_cursor == 0) return;
        const previous = self.previousEditCharacter();
        std.mem.copyForwards(
            u8,
            self.edit_buffer[previous..],
            self.edit_buffer[self.edit_cursor..self.edit_len],
        );
        self.edit_len -= self.edit_cursor - previous;
        self.edit_cursor = previous;
    }

    fn previousEditCharacter(self: *const FormState) usize {
        std.debug.assert(self.edit_cursor <= self.edit_len);
        var index = self.edit_cursor -| 1;
        while (index > 0 and self.edit_buffer[index] & 0xc0 == 0x80) index -= 1;
        return index;
    }

    pub fn nextEditCharacter(self: *const FormState) usize {
        std.debug.assert(self.edit_cursor <= self.edit_len);
        var index = @min(self.edit_cursor + 1, self.edit_len);
        while (index < self.edit_len and self.edit_buffer[index] & 0xc0 == 0x80) index += 1;
        return index;
    }

    fn shortcut(self: *FormState, char: u8) void {
        if (char == 'j') {
            self.cursor = (self.cursor + 1) % self.rowCount();
        } else if (char == 'k') {
            self.cursor = if (self.cursor == 0) self.rowCount() - 1 else self.cursor - 1;
        }
    }

    fn cycleSelected(self: *FormState) void {
        if (self.view == .main) {
            self.cycleAtMain();
        } else if (self.view == .verifier) {
            if (self.mode == .@"resume") {
                if (self.cursor == 0) self.cycleVerifierBackend();
            } else if (self.cursor == 0) {
                self.run.verify_enabled = !self.run.verify_enabled;
            } else if (self.cursor == 1) {
                self.cycleVerifierBackend();
            }
        } else if (self.view == .advanced and self.mode != .@"resume" and self.cursor == 3) {
            self.run.output_mode = switch (self.run.output_mode) {
                .live => .quiet,
                .quiet => .json,
                .json => .live,
            };
        }
    }

    fn cycleAtMain(self: *FormState) void {
        if (self.mode == .@"resume") {
            switch (self.cursor) {
                2 => self.toggleContextMode(),
                5 => self.cyclePolicy(),
                else => {},
            }
            return;
        }
        if (self.cursor == mainBackendIndex(self)) {
            self.cycleBackend();
        } else if (self.cursor == mainContextIndex(self)) {
            self.toggleContextMode();
        } else if (self.cursor == mainPolicyIndex(self)) {
            self.cyclePolicy();
        } else if (self.cursor == mainVerifyIndex(self)) {
            self.run.verify_enabled = !self.run.verify_enabled;
        }
    }

    fn toggleContextMode(self: *FormState) void {
        self.run.context_mode = if (self.run.context_mode == .fresh) .@"continue" else .fresh;
    }

    fn cycleBackend(self: *FormState) void {
        self.run.backend = switch (self.run.backend) {
            .codex => .droid,
            .droid => .agy,
            .agy => .codex,
        };
        self.run.model = null;
    }

    fn cycleVerifierBackend(self: *FormState) void {
        self.run.verifier = if (self.run.verifier) |backend| switch (backend) {
            .codex => .droid,
            .droid => .agy,
            .agy => null,
        } else .codex;
        self.run.verifier_explicit = self.run.verifier != null;
        self.run.verifier_options.model = null;
        self.run.verifier_options.model_explicit = false;
    }

    fn cyclePolicy(self: *FormState) void {
        const sandbox_supported = self.run.backend == .codex;
        if (self.run.yolo) {
            self.run.yolo = false;
            self.run.sandbox = null;
        } else if (self.run.sandbox == null) {
            self.run.sandbox = if (sandbox_supported)
                .@"workspace-write"
            else
                .@"backend-default";
        } else if (self.run.sandbox == .@"workspace-write") {
            self.run.sandbox = .@"danger-full-access";
        } else if (self.run.sandbox == .@"danger-full-access") {
            self.run.sandbox = .@"backend-default";
        } else {
            self.run.sandbox = null;
            self.run.yolo = true;
        }
    }

    fn selectPicker(self: *FormState) FormAction {
        const backend = self.pickerBackend();
        const catalog = &self.catalogs[@backingInt(backend)];
        if (self.picker_cursor == 0) {
            if (self.picker_for_verifier) {
                self.run.verifier_options.model = null;
            } else {
                self.run.model = null;
            }
        } else if (self.picker_cursor == 1) {
            const field: TextField = if (self.picker_for_verifier) .verifier_model else .model;
            self.text_origin = .picker;
            return self.beginEdit(field);
        } else if (self.picker_cursor - 2 < catalog.items.items.len) {
            const selected = catalog.items.items[self.picker_cursor - 2].id;
            if (self.picker_for_verifier) {
                self.run.verifier_options.model = selected;
            } else {
                self.run.model = selected;
            }
        }
        self.view = .main;
        self.picker_for_verifier = false;
        return .none;
    }
};

fn withoutDefault(value: []const u8) ?[]const u8 {
    if (value.len == 0 or std.mem.eql(u8, value, "default")) return null;
    return value;
}

fn parseWindowOverride(value: []const u8) ?u64 {
    if (std.mem.eql(u8, value, "auto")) return null;
    return parsePositive(u64, value);
}

fn parsePositive(comptime T: type, value: []const u8) ?T {
    if (value.len == 0) return null;
    const parsed = std.fmt.parseInt(T, value, 10) catch return null;
    return if (parsed > 0) parsed else null;
}

fn tryFmt(buffer: *[4096]u8, comptime fmt: []const u8, args: anytype) usize {
    const text = std.fmt.bufPrint(buffer, fmt, args) catch return 0;
    return text.len;
}

fn parseDuration(value: []const u8) ?u64 {
    if (value.len == 0 or
        std.mem.eql(u8, value, "unlimited") or
        std.mem.eql(u8, value, "off")) return null;
    var multiplier: u64 = 1;
    var digits = value;
    if (std.mem.endsWith(u8, value, "s")) {
        digits = value[0 .. value.len - 1];
    } else if (std.mem.endsWith(u8, value, "m")) {
        digits = value[0 .. value.len - 1];
        multiplier = 60;
    } else if (std.mem.endsWith(u8, value, "h")) {
        digits = value[0 .. value.len - 1];
        multiplier = 3600;
    }
    const amount = parsePositive(u64, digits) orelse return null;
    return std.math.mul(u64, amount, multiplier) catch null;
}

fn parseCompactThreshold(value: []const u8) ?u8 {
    if (value.len == 0 or std.mem.eql(u8, value, "off")) return null;
    const digits = if (std.mem.endsWith(u8, value, "%")) value[0 .. value.len - 1] else value;
    const parsed = parsePositive(u8, digits) orelse return null;
    return if (options.validCompactThreshold(parsed)) parsed else null;
}

fn validReasoning(value: []const u8) bool {
    if (value.len == 0 or std.mem.eql(u8, value, "default")) return true;
    inline for (.{ "low", "medium", "high", "xhigh", "max" }) |effort| {
        if (std.mem.eql(u8, value, effort)) return true;
    }
    return false;
}

fn validEnv(value: []const u8) bool {
    if (value.len == 0) return true;
    var offset: usize = 0;
    var count: usize = 0;
    while (offset < value.len) {
        var buffer: [4096]u8 = undefined;
        const entry = decodeDelimited(value, &offset, &buffer);
        const split = std.mem.indexOfScalar(u8, entry, '=') orelse return false;
        if (split == 0) return false;
        count += 1;
        if (count > 16) return false;
    }
    return true;
}

fn validList(value: []const u8) bool {
    if (value.len == 0) return true;
    var offset: usize = 0;
    var count: usize = 0;
    while (offset < value.len) {
        var buffer: [4096]u8 = undefined;
        const entry = decodeDelimited(value, &offset, &buffer);
        if (entry.len == 0) continue;
        count += 1;
        if (count > 16) return false;
    }
    return true;
}

fn decodeDelimited(input: []const u8, offset: *usize, output: *[4096]u8) []const u8 {
    std.debug.assert(offset.* <= input.len);
    var length: usize = 0;
    while (offset.* < input.len) {
        const char = input[offset.*];
        offset.* += 1;
        if (char == ',') break;
        if (char == '\\' and offset.* < input.len) {
            const escaped = input[offset.*];
            if (escaped == ',' or escaped == '\\') {
                offset.* += 1;
                output[length] = escaped;
                length += 1;
                continue;
            }
            output[length] = char;
            length += 1;
        }
        output[length] = char;
        length += 1;
    }
    return output[0..length];
}

fn mainBackendIndex(self: *const FormState) usize {
    return if (self.mode == .launch) 1 else 0;
}
fn mainModelIndex(self: *const FormState) usize {
    return if (self.mode == .launch) 2 else 1;
}
fn mainReasoningIndex(self: *const FormState) usize {
    return if (self.mode == .launch) 3 else 2;
}
fn mainContextIndex(self: *const FormState) usize {
    return if (self.mode == .launch) 4 else 3;
}
fn mainThresholdIndex(self: *const FormState) usize {
    return if (self.mode == .launch) 5 else 4;
}
fn mainTurnsIndex(self: *const FormState) usize {
    return if (self.mode == .launch) 6 else 5;
}
fn mainTurnTimeoutIndex(self: *const FormState) usize {
    return if (self.mode == .launch) 7 else 6;
}
fn mainTotalTimeoutIndex(self: *const FormState) usize {
    return if (self.mode == .launch) 8 else 7;
}
fn mainTokenIndex(self: *const FormState) usize {
    return if (self.mode == .launch) 9 else 8;
}
fn mainPolicyIndex(self: *const FormState) usize {
    return if (self.mode == .launch) 10 else 9;
}
fn mainVerifyIndex(self: *const FormState) usize {
    return if (self.mode == .launch) 11 else 10;
}
