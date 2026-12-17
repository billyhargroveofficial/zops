const std = @import("std");
const builtin = @import("builtin");

pub const version = "0.1.0";

const inhibit_exit_code: u8 = 254;
const default_plugin_dirs = [_][]const u8{
    "/usr/share/sleep-inhibitor/plugins",
    "/usr/local/share/sleep-inhibitor/plugins",
    "/usr/lib/python3.14/site-packages/sleep_inhibitor/plugins",
    "/usr/lib/python3.12/site-packages/sleep_inhibitor/plugins",
};

var shutdown_requested = std.atomic.Value(bool).init(false);

fn handleTerminationSignal(sig: std.posix.SIG) callconv(.c) void {
    _ = sig;
    shutdown_requested.store(true, .release);
}

fn installSignalHandlers() void {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return;
    const term_sa: std.posix.Sigaction = .{
        .handler = .{ .handler = handleTerminationSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.INT, &term_sa, null);
    std.posix.sigaction(.TERM, &term_sa, null);
}

pub const CliOptions = struct {
    config_path: []const u8 = "/etc/sleep-inhibitor.conf",
    plugin_dir: []const u8 = "",
    owned_strings: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *CliOptions, allocator: std.mem.Allocator) void {
        for (self.owned_strings.items) |s| allocator.free(s);
        self.owned_strings.deinit(allocator);
        self.* = undefined;
    }

    fn dupeOwned(self: *CliOptions, allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
        const duped = try allocator.dupe(u8, s);
        errdefer allocator.free(duped);
        try self.owned_strings.append(allocator, duped);
        return duped;
    }
};

pub const CliResult = union(enum) {
    run: CliOptions,
    show_help,
    show_version,
};

pub fn parseCli(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    env: *const std.process.Environ.Map,
) !CliResult {
    var opts: CliOptions = .{};
    errdefer opts.deinit(allocator);

    if (env.get("ZINHIBIT_CONFIG")) |v| {
        const t = std.mem.trim(u8, v, " \t\r\n");
        if (t.len > 0) opts.config_path = try opts.dupeOwned(allocator, t);
    }
    if (env.get("ZINHIBIT_PLUGIN_DIR")) |v| {
        const t = std.mem.trim(u8, v, " \t\r\n");
        if (t.len > 0) opts.plugin_dir = try opts.dupeOwned(allocator, t);
    }

    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            opts.deinit(allocator);
            return .show_help;
        } else if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--version")) {
            opts.deinit(allocator);
            return .show_version;
        } else if (std.mem.eql(u8, arg, "--config")) {
            i += 1;
            if (i >= argv.len) return error.MissingArgument;
            const t = std.mem.trim(u8, argv[i], " \t\r\n");
            if (t.len == 0) return error.InvalidArgument;
            opts.config_path = try opts.dupeOwned(allocator, t);
        } else if (std.mem.eql(u8, arg, "--plugin-dir")) {
            i += 1;
            if (i >= argv.len) return error.MissingArgument;
            opts.plugin_dir = try opts.dupeOwned(allocator, std.mem.trim(u8, argv[i], " \t\r\n"));
        } else {
            return error.UnknownFlag;
        }
    }

    return .{ .run = opts };
}

fn printUsage() void {
    std.debug.print(
        \\zinhibit {s} - lightweight systemd sleep-inhibitor daemon
        \\
        \\Usage:
        \\  zinhibit [options]
        \\
        \\Options:
        \\  --config <path>       Config file path (env: ZINHIBIT_CONFIG, default: /etc/sleep-inhibitor.conf)
        \\  --plugin-dir <dir>    Override plugin directory (env: ZINHIBIT_PLUGIN_DIR)
        \\  -h, --help            Show this help message
        \\  -v, --version         Show version
        \\
    , .{version});
}

pub const PluginConfig = struct {
    path: []const u8,
    args: []const u8 = "",
    name: []const u8,
    period_min: f64,
    period_on_min: f64,
    what: []const u8,
};

pub const ParsedConfig = struct {
    plugin_dir: []const u8 = "",
    default_period_min: f64 = 5.0,
    default_what: []const u8 = "",
    plugins: []PluginConfig = &.{},
    owned_strings: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *ParsedConfig, allocator: std.mem.Allocator) void {
        if (self.plugins.len > 0) allocator.free(self.plugins);
        for (self.owned_strings.items) |s| allocator.free(s);
        self.owned_strings.deinit(allocator);
        self.* = undefined;
    }

    fn dupeOwned(self: *ParsedConfig, allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
        const duped = try allocator.dupe(u8, s);
        errdefer allocator.free(duped);
        try self.owned_strings.append(allocator, duped);
        return duped;
    }
};

fn stripYamlComment(raw_line: []const u8) []const u8 {
    var in_single = false;
    var in_double = false;
    var i: usize = 0;
    while (i < raw_line.len) : (i += 1) {
        const c = raw_line[i];
        if (c == '\'' and !in_double) {
            in_single = !in_single;
        } else if (c == '"' and !in_single) {
            in_double = !in_double;
        } else if (c == '#' and !in_single and !in_double) {
            if (i == 0 or raw_line[i - 1] == ' ' or raw_line[i - 1] == '\t') {
                return std.mem.trimEnd(u8, raw_line[0..i], " \t\r");
            }
        }
    }
    return std.mem.trimEnd(u8, raw_line, " \t\r");
}

fn unquoteYamlValue(raw: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len >= 2) {
        if ((trimmed[0] == '"' and trimmed[trimmed.len - 1] == '"') or
            (trimmed[0] == '\'' and trimmed[trimmed.len - 1] == '\''))
        {
            return trimmed[1 .. trimmed.len - 1];
        }
    }
    return trimmed;
}

pub fn parseMinutes(raw: []const u8) !f64 {
    const s = unquoteYamlValue(raw);
    if (s.len == 0) return error.InvalidNumber;
    if (s[0] == '.') {
        var buf: [64]u8 = undefined;
        if (s.len + 1 > buf.len) return error.InvalidNumber;
        buf[0] = '0';
        @memcpy(buf[1 .. 1 + s.len], s);
        const val = try std.fmt.parseFloat(f64, buf[0 .. 1 + s.len]);
        if (val <= 0 or std.math.isNan(val) or std.math.isInf(val)) return error.InvalidNumber;
        return val;
    }
    const val = try std.fmt.parseFloat(f64, s);
    if (val <= 0 or std.math.isNan(val) or std.math.isInf(val)) return error.InvalidNumber;
    return val;
}

const PluginDraft = struct {
    path: ?[]const u8 = null,
    args: ?[]const u8 = null,
    name: ?[]const u8 = null,
    period_min: ?f64 = null,
    period_on_min: ?f64 = null,
    what: ?[]const u8 = null,
};

fn finalizePluginDraft(
    allocator: std.mem.Allocator,
    cfg: *ParsedConfig,
    draft: PluginDraft,
    list: *std.ArrayList(PluginConfig),
) !void {
    const p = draft.path orelse return error.MissingPluginPath;
    if (p.len == 0) return error.MissingPluginPath;
    const period = draft.period_min orelse cfg.default_period_min;
    const period_on = draft.period_on_min orelse period;
    const what = draft.what orelse cfg.default_what;
    const name = draft.name orelse std.fs.path.basename(p);

    try list.append(allocator, .{
        .path = p,
        .args = draft.args orelse "",
        .name = name,
        .period_min = period,
        .period_on_min = period_on,
        .what = what,
    });
}

pub fn parseConfigYaml(allocator: std.mem.Allocator, content: []const u8) !ParsedConfig {
    var cfg: ParsedConfig = .{};
    errdefer cfg.deinit(allocator);

    var plugins: std.ArrayList(PluginConfig) = .empty;
    errdefer plugins.deinit(allocator);

    var in_plugins = false;
    var current: ?PluginDraft = null;

    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw_line| {
        const cleaned = stripYamlComment(raw_line);
        const trimmed = std.mem.trimStart(u8, cleaned, " \t");
        if (trimmed.len == 0) continue;

        const indent = cleaned.len - trimmed.len;

        if (indent == 0 and !std.mem.startsWith(u8, trimmed, "-")) {
            if (current) |d| {
                try finalizePluginDraft(allocator, &cfg, d, &plugins);
                current = null;
            }
            in_plugins = false;

            const colon = std.mem.indexOfScalar(u8, trimmed, ':') orelse return error.InvalidYaml;
            const key = std.mem.trim(u8, trimmed[0..colon], " \t");
            const val_raw = std.mem.trim(u8, trimmed[colon + 1 ..], " \t");

            if (std.mem.eql(u8, key, "plugins")) {
                in_plugins = true;
            } else if (std.mem.eql(u8, key, "plugin_dir")) {
                const v = unquoteYamlValue(val_raw);
                if (v.len > 0) cfg.plugin_dir = try cfg.dupeOwned(allocator, v);
            } else if (std.mem.eql(u8, key, "period")) {
                if (val_raw.len > 0) cfg.default_period_min = try parseMinutes(val_raw);
            } else if (std.mem.eql(u8, key, "what")) {
                const v = unquoteYamlValue(val_raw);
                if (v.len > 0) cfg.default_what = try cfg.dupeOwned(allocator, v);
            }
            continue;
        }

        if (!in_plugins) continue;

        var kv_part = trimmed;
        if (std.mem.startsWith(u8, trimmed, "-")) {
            if (current) |d| {
                try finalizePluginDraft(allocator, &cfg, d, &plugins);
            }
            current = .{};
            kv_part = std.mem.trimStart(u8, trimmed[1..], " \t");
            if (kv_part.len == 0) continue;
        }

        if (current == null) return error.InvalidYaml;
        const colon = std.mem.indexOfScalar(u8, kv_part, ':') orelse return error.InvalidYaml;
        const key = std.mem.trim(u8, kv_part[0..colon], " \t");
        const val_raw = std.mem.trim(u8, kv_part[colon + 1 ..], " \t");
        const val = unquoteYamlValue(val_raw);

        if (std.mem.eql(u8, key, "path")) {
            current.?.path = try cfg.dupeOwned(allocator, val);
        } else if (std.mem.eql(u8, key, "args")) {
            current.?.args = try cfg.dupeOwned(allocator, val);
        } else if (std.mem.eql(u8, key, "name")) {
            current.?.name = try cfg.dupeOwned(allocator, val);
        } else if (std.mem.eql(u8, key, "period")) {
            current.?.period_min = try parseMinutes(val_raw);
        } else if (std.mem.eql(u8, key, "period_on")) {
            current.?.period_on_min = try parseMinutes(val_raw);
        } else if (std.mem.eql(u8, key, "what")) {
            current.?.what = try cfg.dupeOwned(allocator, val);
        }
    }

    if (current) |d| {
        try finalizePluginDraft(allocator, &cfg, d, &plugins);
    }

    cfg.plugins = try plugins.toOwnedSlice(allocator);
    return cfg;
}

pub fn splitArgs(allocator: std.mem.Allocator, raw_args: []const u8) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |item| allocator.free(item);
        out.deinit(allocator);
    }

    var current: std.ArrayList(u8) = .empty;
    defer current.deinit(allocator);

    var in_single = false;
    var in_double = false;
    var has_token = false;

    for (raw_args) |c| {
        if (c == '\'' and !in_double) {
            in_single = !in_single;
            has_token = true;
        } else if (c == '"' and !in_single) {
            in_double = !in_double;
            has_token = true;
        } else if ((c == ' ' or c == '\t') and !in_single and !in_double) {
            if (has_token) {
                try out.append(allocator, try allocator.dupe(u8, current.items));
                current.clearRetainingCapacity();
                has_token = false;
            }
        } else {
            try current.append(allocator, c);
            has_token = true;
        }
    }

    if (has_token) {
        try out.append(allocator, try allocator.dupe(u8, current.items));
    }
    return out.toOwnedSlice(allocator);
}

pub fn resolvePluginPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    plugin_path: []const u8,
    cli_plugin_dir: []const u8,
    cfg_plugin_dir: []const u8,
) !?[]u8 {
    if (plugin_path.len == 0) return null;
    if (std.fs.path.isAbsolute(plugin_path)) {
        const st = std.Io.Dir.cwd().statFile(io, plugin_path, .{}) catch return null;
        if (st.kind == .file) return try allocator.dupe(u8, plugin_path);
        return null;
    }

    var candidates: [6][]const u8 = undefined;
    var n: usize = 0;
    if (cli_plugin_dir.len > 0) {
        candidates[n] = cli_plugin_dir;
        n += 1;
    }
    if (cfg_plugin_dir.len > 0) {
        candidates[n] = cfg_plugin_dir;
        n += 1;
    }
    for (default_plugin_dirs) |d| {
        candidates[n] = d;
        n += 1;
    }

    for (candidates[0..n]) |dir_path| {
        const full = try std.fs.path.join(allocator, &.{ dir_path, plugin_path });
        if (std.Io.Dir.cwd().statFile(io, full, .{})) |st| {
            if (st.kind == .file) return full;
        } else |_| {}
        allocator.free(full);
    }
    return null;
}

// ============================================================================
// Built-in Fast Checks (used when external plugin script is absent)
// ============================================================================

pub fn isSshSessionActiveContent(content: []const u8) bool {
    var is_sshd = false;
    var is_active = false;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.eql(u8, line, "SERVICE=sshd") or std.mem.eql(u8, line, "SERVICE=sshd-session")) {
            is_sshd = true;
        } else if (std.mem.eql(u8, line, "STATE=active")) {
            is_active = true;
        }
    }
    return is_sshd and is_active;
}

pub fn hasEstablishedLocalPort22(proc_net_tcp: []const u8) bool {
    var lines = std.mem.splitScalar(u8, proc_net_tcp, '\n');
    _ = lines.next(); // skip header
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        var toks = std.mem.tokenizeAny(u8, line, " \t");
        _ = toks.next() orelse continue; // sl:
        const local_addr = toks.next() orelse continue;
        _ = toks.next() orelse continue; // rem_address
        const st = toks.next() orelse continue;

        if (!std.mem.eql(u8, st, "01")) continue; // TCP_ESTABLISHED
        const colon = std.mem.lastIndexOfScalar(u8, local_addr, ':') orelse continue;
        const port_hex = local_addr[colon + 1 ..];
        if (std.ascii.eqlIgnoreCase(port_hex, "0016")) return true;
    }
    return false;
}

fn builtinCheckSshSessionOpen(allocator: std.mem.Allocator, io: std.Io) u8 {
    // 1. Check /run/systemd/sessions/*
    if (std.Io.Dir.cwd().openDir(io, "/run/systemd/sessions", .{ .iterate = true })) |sess_dir_val| {
        var sess_dir = sess_dir_val;
        defer sess_dir.close(io);
        var it = sess_dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .file) continue;
            const content = sess_dir.readFileAlloc(io, entry.name, allocator, .limited(16 * 1024)) catch continue;
            defer allocator.free(content);
            if (isSshSessionActiveContent(content)) return inhibit_exit_code;
        }
    } else |_| {}

    // 2. Check /proc/net/tcp and /proc/net/tcp6 for established local port 22 (0x0016)
    const proc_files = [_][]const u8{ "/proc/net/tcp", "/proc/net/tcp6" };
    for (proc_files) |pf| {
        if (std.Io.Dir.cwd().readFileAlloc(io, pf, allocator, .limited(1024 * 1024))) |data| {
            defer allocator.free(data);
            if (hasEstablishedLocalPort22(data)) return inhibit_exit_code;
        } else |_| {}
    }

    return 0;
}

fn builtinCheckProcessRunning(allocator: std.mem.Allocator, io: std.Io, target_comm: []const u8) u8 {
    var proc_dir = std.Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return 0;
    defer proc_dir.close(io);

    var it = proc_dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.name.len == 0) continue;
        var all_digits = true;
        for (entry.name) |c| {
            if (c < '0' or c > '9') {
                all_digits = false;
                break;
            }
        }
        if (!all_digits) continue;

        const comm_path = std.fmt.allocPrint(allocator, "{s}/comm", .{entry.name}) catch continue;
        defer allocator.free(comm_path);
        const comm = proc_dir.readFileAlloc(io, comm_path, allocator, .limited(256)) catch continue;
        defer allocator.free(comm);

        const trimmed = std.mem.trim(u8, comm, " \t\r\n");
        if (std.mem.eql(u8, trimmed, target_comm)) return inhibit_exit_code;
    }
    return 0;
}

// ============================================================================
// Plugin Runner & systemd-inhibit Lifecycle
// ============================================================================

const WorkerCtx = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    plugin: PluginConfig,
    resolved_path: ?[]const u8,
};

fn runPluginOnce(ctx: *const WorkerCtx) u8 {
    if (ctx.resolved_path) |exe_path| {
        const extra_args = splitArgs(ctx.allocator, ctx.plugin.args) catch return 0;
        defer {
            for (extra_args) |a| ctx.allocator.free(a);
            if (extra_args.len > 0) ctx.allocator.free(extra_args);
        }

        var argv = ctx.allocator.alloc([]const u8, 1 + extra_args.len) catch return 0;
        defer ctx.allocator.free(argv);
        argv[0] = exe_path;
        for (extra_args, 0..) |a, idx| argv[1 + idx] = a;

        const res = std.process.run(ctx.allocator, ctx.io, .{
            .argv = argv,
            .stdout_limit = .limited(64 * 1024),
            .stderr_limit = .limited(64 * 1024),
        }) catch return 0;
        ctx.allocator.free(res.stdout);
        ctx.allocator.free(res.stderr);

        return switch (res.term) {
            .exited => |code| code,
            else => 0,
        };
    }

    const base = std.fs.path.basename(ctx.plugin.path);
    if (std.mem.eql(u8, base, "ssh-session-open")) {
        return builtinCheckSshSessionOpen(ctx.allocator, ctx.io);
    }
    if (std.mem.eql(u8, base, "apk-running")) {
        const target = if (ctx.plugin.args.len > 0) ctx.plugin.args else "apk";
        return builtinCheckProcessRunning(ctx.allocator, ctx.io, target);
    }
    return 0;
}

fn spawnInhibitor(ctx: *const WorkerCtx) ?std.process.Child {
    var argv_list: [8][]const u8 = undefined;
    var argc: usize = 0;

    argv_list[argc] = "systemd-inhibit";
    argc += 1;

    var what_arg: ?[]u8 = null;
    defer if (what_arg) |w| ctx.allocator.free(w);
    if (ctx.plugin.what.len > 0) {
        what_arg = std.fmt.allocPrint(ctx.allocator, "--what={s}", .{ctx.plugin.what}) catch return null;
        argv_list[argc] = what_arg.?;
        argc += 1;
    }

    const who_arg = std.fmt.allocPrint(ctx.allocator, "--who={s}", .{ctx.plugin.name}) catch return null;
    defer ctx.allocator.free(who_arg);
    argv_list[argc] = who_arg;
    argc += 1;

    const why_arg = std.fmt.allocPrint(ctx.allocator, "--why={s} active", .{ctx.plugin.name}) catch return null;
    defer ctx.allocator.free(why_arg);
    argv_list[argc] = why_arg;
    argc += 1;

    argv_list[argc] = "--mode=block";
    argc += 1;
    argv_list[argc] = "sleep";
    argc += 1;
    argv_list[argc] = "infinity";
    argc += 1;

    const child = std.process.spawn(ctx.io, .{
        .argv = argv_list[0..argc],
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch |err| {
        std.log.err("[{s}] failed to spawn systemd-inhibit: {s}", .{ ctx.plugin.name, @errorName(err) });
        return null;
    };
    std.log.info("[{s}] inhibit acquired", .{ctx.plugin.name});
    return child;
}

fn stopInhibitor(ctx: *const WorkerCtx, child_opt: *?std.process.Child) void {
    if (child_opt.*) |*child| {
        if (child.id) |pid| {
            if (builtin.os.tag != .windows and builtin.os.tag != .wasi) {
                std.posix.kill(pid, .TERM) catch {};
            }
        }
        _ = child.wait(ctx.io) catch {
            child.kill(ctx.io);
        };
        child_opt.* = null;
        std.log.info("[{s}] inhibit released", .{ctx.plugin.name});
    }
}

fn sleepInterruptible(io: std.Io, minutes: f64) void {
    const total_ms_f = minutes * 60.0 * 1000.0;
    var remaining_ms: i64 = @intFromFloat(@max(200.0, total_ms_f));
    while (remaining_ms > 0 and !shutdown_requested.load(.acquire)) {
        const step: i64 = @min(remaining_ms, 200);
        io.sleep(.fromMilliseconds(step), .awake) catch {};
        remaining_ms -= step;
    }
}

fn pluginWorkerLoop(ctx: *const WorkerCtx) void {
    var inhibitor: ?std.process.Child = null;
    defer stopInhibitor(ctx, &inhibitor);

    while (!shutdown_requested.load(.acquire)) {
        const code = runPluginOnce(ctx);
        const active = (code == inhibit_exit_code);
        if (active) {
            if (inhibitor == null) {
                inhibitor = spawnInhibitor(ctx);
            }
            sleepInterruptible(ctx.io, ctx.plugin.period_on_min);
        } else {
            if (inhibitor != null) {
                stopInhibitor(ctx, &inhibitor);
            }
            sleepInterruptible(ctx.io, ctx.plugin.period_min);
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    const argv = try init.minimal.args.toSlice(allocator);
    defer allocator.free(argv);

    const cli = parseCli(allocator, argv, init.environ_map) catch |err| {
        std.log.err("zinhibit argument error: {s}", .{@errorName(err)});
        printUsage();
        return err;
    };

    var opts = switch (cli) {
        .show_help => {
            printUsage();
            return;
        },
        .show_version => {
            std.debug.print("zinhibit {s}\n", .{version});
            return;
        },
        .run => |o| o,
    };
    defer opts.deinit(allocator);

    installSignalHandlers();

    const conf_bytes = try std.Io.Dir.cwd().readFileAlloc(io, opts.config_path, allocator, .limited(1024 * 1024));
    defer allocator.free(conf_bytes);

    var cfg = try parseConfigYaml(allocator, conf_bytes);
    defer cfg.deinit(allocator);

    if (cfg.plugins.len == 0) {
        std.log.warn("zinhibit: no plugins configured in {s}; waiting for signal", .{opts.config_path});
        while (!shutdown_requested.load(.acquire)) {
            io.sleep(.fromMilliseconds(200), .awake) catch {};
        }
        return;
    }

    var resolved = try allocator.alloc(?[]u8, cfg.plugins.len);
    for (resolved) |*r| r.* = null;
    defer {
        for (resolved) |r_opt| if (r_opt) |r| allocator.free(r);
        allocator.free(resolved);
    }

    var contexts = try allocator.alloc(WorkerCtx, cfg.plugins.len);
    defer allocator.free(contexts);

    for (cfg.plugins, 0..) |p, idx| {
        resolved[idx] = try resolvePluginPath(allocator, io, p.path, opts.plugin_dir, cfg.plugin_dir);
        if (resolved[idx] == null) {
            const base = std.fs.path.basename(p.path);
            if (!std.mem.eql(u8, base, "ssh-session-open") and !std.mem.eql(u8, base, "apk-running")) {
                std.log.warn("[{s}] plugin executable not found: {s}", .{ p.name, p.path });
            }
        }
        contexts[idx] = .{
            .allocator = allocator,
            .io = io,
            .plugin = p,
            .resolved_path = resolved[idx],
        };
    }

    var threads = try allocator.alloc(?std.Thread, cfg.plugins.len);
    for (threads) |*t| t.* = null;
    defer allocator.free(threads);

    for (contexts, 0..) |*ctx, idx| {
        threads[idx] = try std.Thread.spawn(.{}, pluginWorkerLoop, .{ctx});
    }

    std.log.info("zinhibit started with {d} plugin(s) from {s}", .{ cfg.plugins.len, opts.config_path });

    for (threads) |t_opt| {
        if (t_opt) |t| t.join();
    }
}

// ============================================================================
// Unit Tests
// ============================================================================

test "parseConfigYaml parses reference sleep-inhibitor.conf with float periods and comments" {
    const alloc = std.testing.allocator;
    const sample =
        \\# Configuration file for sleep-inhibitor program.
        \\# plugin_dir:
        \\
        \\plugins:
        \\
        \\  - path: ssh-session-open
        \\    name: SSH session open
        \\    period: .1
        \\    what: sleep
        \\
        \\  - path: apk-running
        \\    name: apk running
        \\    period: .1
        \\    what: sleep
        \\
    ;

    var cfg = try parseConfigYaml(alloc, sample);
    defer cfg.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), cfg.plugins.len);
    try std.testing.expectEqualStrings("ssh-session-open", cfg.plugins[0].path);
    try std.testing.expectEqualStrings("SSH session open", cfg.plugins[0].name);
    try std.testing.expectApproxEqAbs(@as(f64, 0.1), cfg.plugins[0].period_min, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.1), cfg.plugins[0].period_on_min, 1e-9);
    try std.testing.expectEqualStrings("sleep", cfg.plugins[0].what);

    try std.testing.expectEqualStrings("apk-running", cfg.plugins[1].path);
    try std.testing.expectEqualStrings("apk running", cfg.plugins[1].name);
}

test "parseConfigYaml supports top-level defaults, args, period_on, inline comments, and separate dash" {
    const alloc = std.testing.allocator;
    const sample =
        \\plugin_dir: /opt/custom/plugins # custom dir
        \\period: 2.5
        \\what: idle:sleep
        \\
        \\plugins:
        \\  -
        \\    path: /usr/local/bin/check-job
        \\    args: "--flag 'hello world' 42"
        \\    period_on: .5
        \\  - path: simple-plugin # defaults apply
    ;

    var cfg = try parseConfigYaml(alloc, sample);
    defer cfg.deinit(alloc);

    try std.testing.expectEqualStrings("/opt/custom/plugins", cfg.plugin_dir);
    try std.testing.expectEqual(@as(usize, 2), cfg.plugins.len);

    try std.testing.expectEqualStrings("/usr/local/bin/check-job", cfg.plugins[0].path);
    try std.testing.expectEqualStrings("check-job", cfg.plugins[0].name);
    try std.testing.expectEqualStrings("--flag 'hello world' 42", cfg.plugins[0].args);
    try std.testing.expectApproxEqAbs(@as(f64, 2.5), cfg.plugins[0].period_min, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), cfg.plugins[0].period_on_min, 1e-9);
    try std.testing.expectEqualStrings("idle:sleep", cfg.plugins[0].what);

    try std.testing.expectEqualStrings("simple-plugin", cfg.plugins[1].path);
    try std.testing.expectEqualStrings("simple-plugin", cfg.plugins[1].name);
    try std.testing.expectApproxEqAbs(@as(f64, 2.5), cfg.plugins[1].period_min, 1e-9);
}

test "splitArgs splits whitespace and quoted tokens" {
    const alloc = std.testing.allocator;
    const args = try splitArgs(alloc, "--user \"alice smith\" -p '22' --fast");
    defer {
        for (args) |a| alloc.free(a);
        alloc.free(args);
    }
    try std.testing.expectEqual(@as(usize, 5), args.len);
    try std.testing.expectEqualStrings("--user", args[0]);
    try std.testing.expectEqualStrings("alice smith", args[1]);
    try std.testing.expectEqualStrings("-p", args[2]);
    try std.testing.expectEqualStrings("22", args[3]);
    try std.testing.expectEqualStrings("--fast", args[4]);
}

test "built-in ssh helpers detect active systemd sshd session and established tcp port 22" {
    const active_sess =
        \\# systemd session
        \\UID=1000
        \\SERVICE=sshd
        \\STATE=active
    ;
    try std.testing.expect(isSshSessionActiveContent(active_sess));
    try std.testing.expect(!isSshSessionActiveContent("SERVICE=sshd\nSTATE=closing\n"));
    try std.testing.expect(!isSshSessionActiveContent("SERVICE=login\nSTATE=active\n"));

    const tcp_table =
        \\  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
        \\   0: 0100007F:0016 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 12345 1 0 0 0 -1
        \\   1: 0A00000A:0016 0B00000A:D431 01 00000000:00000000 00:00000000 00000000     0        0 67890 1 0 0 0 -1
    ;
    try std.testing.expect(hasEstablishedLocalPort22(tcp_table));

    const tcp_listen_only =
        \\  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
        \\   0: 00000000:0016 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 12345 1 0 0 0 -1
    ;
    try std.testing.expect(!hasEstablishedLocalPort22(tcp_listen_only));
}

test "resolvePluginPath finds relative plugin in custom plugin directory" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "custom-check", .data = "#!/bin/sh\nexit 0\n" });
    const dir_real = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_real);

    const found = (try resolvePluginPath(alloc, io, "custom-check", dir_real, "")).?;
    defer alloc.free(found);
    try std.testing.expect(std.mem.endsWith(u8, found, "/custom-check"));

    const missing = try resolvePluginPath(alloc, io, "nonexistent-plugin-xyz", dir_real, "");
    try std.testing.expect(missing == null);
}
