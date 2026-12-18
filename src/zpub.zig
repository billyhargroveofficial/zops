const std = @import("std");
const builtin = @import("builtin");

pub const version = "0.1.0";

const mib: usize = 1024 * 1024;
const max_src_files: usize = 64;
const max_src_file_bytes: usize = 1 * mib;
const max_src_total_bytes: usize = 4 * mib;
const max_index_bytes: usize = 32 * 1024;
const max_dist_assets: usize = 128;
const max_dist_total_bytes: usize = 8 * mib;
const max_live_assets_bytes: usize = 64 * mib;
const build_timeout_sec: i64 = 60;
const verify_total_timeout_sec: i64 = 30;
const verify_single_timeout_sec: i64 = 8;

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

    const ign_sa: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.PIPE, &ign_sa, null);
}

pub const Config = struct {
    root: []const u8 = "",
    src: []const u8 = "",
    tmp: []const u8 = "",
    web: []const u8 = "",
    node: []const u8 = "/usr/local/bin/node",
    tsc_rel: []const u8 = "@typescript/typescript-linux-arm64/lib/tsc",
    wrapper_user: []const u8 = "",
    wrapper_bin: []const u8 = "",
    sudo_bin: []const u8 = "/usr/bin/sudo",
    health_url: []const u8 = "",
    public_base: []const u8 = "",
    required_files: [][]const u8 = &.{},
    required_files_csv: []const u8 = "main.tsx,gull.svg",
    owned_strings: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
        if (self.required_files.len > 0) allocator.free(self.required_files);
        for (self.owned_strings.items) |s| allocator.free(s);
        self.owned_strings.deinit(allocator);
        self.* = undefined;
    }

    fn dupeOwned(self: *Config, allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
        const duped = try allocator.dupe(u8, s);
        errdefer allocator.free(duped);
        try self.owned_strings.append(allocator, duped);
        return duped;
    }

    fn setRequiredFilesCsv(self: *Config, allocator: std.mem.Allocator, csv: []const u8) !void {
        var list: std.ArrayList([]const u8) = .empty;
        errdefer list.deinit(allocator);
        var it = std.mem.splitScalar(u8, csv, ',');
        while (it.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " \t\r\n");
            if (trimmed.len == 0) continue;
            try list.append(allocator, try self.dupeOwned(allocator, trimmed));
        }
        if (self.required_files.len > 0) allocator.free(self.required_files);
        self.required_files = try list.toOwnedSlice(allocator);
        self.required_files_csv = try self.dupeOwned(allocator, csv);
    }
};

pub const CliResult = union(enum) {
    run: Config,
    show_help,
    show_version,
};

pub fn parseConfig(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    env: *const std.process.Environ.Map,
) !CliResult {
    var cfg: Config = .{};
    errdefer cfg.deinit(allocator);

    var req_csv: []const u8 = "main.tsx,gull.svg";

    if (env.get("ZPUB_ROOT")) |v| {
        const t = std.mem.trim(u8, v, " \t\r\n");
        if (t.len > 0) cfg.root = try cfg.dupeOwned(allocator, t);
    }
    if (env.get("ZPUB_SRC")) |v| {
        const t = std.mem.trim(u8, v, " \t\r\n");
        if (t.len > 0) cfg.src = try cfg.dupeOwned(allocator, t);
    }
    if (env.get("ZPUB_TMP")) |v| {
        const t = std.mem.trim(u8, v, " \t\r\n");
        if (t.len > 0) cfg.tmp = try cfg.dupeOwned(allocator, t);
    }
    if (env.get("ZPUB_WEB")) |v| {
        const t = std.mem.trim(u8, v, " \t\r\n");
        if (t.len > 0) cfg.web = try cfg.dupeOwned(allocator, t);
    }
    if (env.get("ZPUB_NODE")) |v| {
        const t = std.mem.trim(u8, v, " \t\r\n");
        if (t.len > 0) cfg.node = try cfg.dupeOwned(allocator, t);
    }
    if (env.get("ZPUB_TSC_REL")) |v| {
        const t = std.mem.trim(u8, v, " \t\r\n");
        if (t.len > 0) cfg.tsc_rel = try cfg.dupeOwned(allocator, t);
    }
    if (env.get("ZPUB_WRAPPER_USER")) |v| {
        cfg.wrapper_user = try cfg.dupeOwned(allocator, std.mem.trim(u8, v, " \t\r\n"));
    }
    if (env.get("ZPUB_WRAPPER_BIN")) |v| {
        cfg.wrapper_bin = try cfg.dupeOwned(allocator, std.mem.trim(u8, v, " \t\r\n"));
    }
    if (env.get("ZPUB_SUDO_BIN")) |v| {
        const t = std.mem.trim(u8, v, " \t\r\n");
        if (t.len > 0) cfg.sudo_bin = try cfg.dupeOwned(allocator, t);
    }
    if (env.get("ZPUB_HEALTH_URL")) |v| {
        cfg.health_url = try cfg.dupeOwned(allocator, std.mem.trim(u8, v, " \t\r\n"));
    }
    if (env.get("ZPUB_PUBLIC_BASE")) |v| {
        cfg.public_base = try cfg.dupeOwned(allocator, std.mem.trimEnd(u8, std.mem.trim(u8, v, " \t\r\n"), "/"));
    }
    if (env.get("ZPUB_REQUIRED_FILES")) |v| {
        req_csv = v;
    }

    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            cfg.deinit(allocator);
            return .show_help;
        } else if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--version")) {
            cfg.deinit(allocator);
            return .show_version;
        } else if (std.mem.eql(u8, arg, "--root")) {
            i += 1;
            if (i >= argv.len) return error.MissingArgument;
            cfg.root = try cfg.dupeOwned(allocator, std.mem.trim(u8, argv[i], " \t\r\n"));
        } else if (std.mem.eql(u8, arg, "--src")) {
            i += 1;
            if (i >= argv.len) return error.MissingArgument;
            cfg.src = try cfg.dupeOwned(allocator, std.mem.trim(u8, argv[i], " \t\r\n"));
        } else if (std.mem.eql(u8, arg, "--tmp")) {
            i += 1;
            if (i >= argv.len) return error.MissingArgument;
            cfg.tmp = try cfg.dupeOwned(allocator, std.mem.trim(u8, argv[i], " \t\r\n"));
        } else if (std.mem.eql(u8, arg, "--web")) {
            i += 1;
            if (i >= argv.len) return error.MissingArgument;
            cfg.web = try cfg.dupeOwned(allocator, std.mem.trim(u8, argv[i], " \t\r\n"));
        } else if (std.mem.eql(u8, arg, "--node")) {
            i += 1;
            if (i >= argv.len) return error.MissingArgument;
            cfg.node = try cfg.dupeOwned(allocator, std.mem.trim(u8, argv[i], " \t\r\n"));
        } else if (std.mem.eql(u8, arg, "--tsc-rel")) {
            i += 1;
            if (i >= argv.len) return error.MissingArgument;
            cfg.tsc_rel = try cfg.dupeOwned(allocator, std.mem.trim(u8, argv[i], " \t\r\n"));
        } else if (std.mem.eql(u8, arg, "--wrapper-user")) {
            i += 1;
            if (i >= argv.len) return error.MissingArgument;
            cfg.wrapper_user = try cfg.dupeOwned(allocator, std.mem.trim(u8, argv[i], " \t\r\n"));
        } else if (std.mem.eql(u8, arg, "--wrapper-bin")) {
            i += 1;
            if (i >= argv.len) return error.MissingArgument;
            cfg.wrapper_bin = try cfg.dupeOwned(allocator, std.mem.trim(u8, argv[i], " \t\r\n"));
        } else if (std.mem.eql(u8, arg, "--sudo-bin")) {
            i += 1;
            if (i >= argv.len) return error.MissingArgument;
            cfg.sudo_bin = try cfg.dupeOwned(allocator, std.mem.trim(u8, argv[i], " \t\r\n"));
        } else if (std.mem.eql(u8, arg, "--health-url")) {
            i += 1;
            if (i >= argv.len) return error.MissingArgument;
            cfg.health_url = try cfg.dupeOwned(allocator, std.mem.trim(u8, argv[i], " \t\r\n"));
        } else if (std.mem.eql(u8, arg, "--public-base")) {
            i += 1;
            if (i >= argv.len) return error.MissingArgument;
            cfg.public_base = try cfg.dupeOwned(allocator, std.mem.trimEnd(u8, std.mem.trim(u8, argv[i], " \t\r\n"), "/"));
        } else if (std.mem.eql(u8, arg, "--required-files")) {
            i += 1;
            if (i >= argv.len) return error.MissingArgument;
            req_csv = argv[i];
        } else {
            return error.UnknownFlag;
        }
    }

    if (cfg.root.len == 0 or cfg.src.len == 0 or cfg.tmp.len == 0 or cfg.web.len == 0) {
        return error.MissingRequiredDirectory;
    }

    try cfg.setRequiredFilesCsv(allocator, req_csv);
    return .{ .run = cfg };
}

fn printUsage() void {
    std.debug.print(
        \\zpub {s} - serialized atomic frontend publisher over Unix socket
        \\
        \\Usage:
        \\  zpub --root <dir> --src <dir> --tmp <dir> --web <dir> [options]
        \\
        \\Required (CLI or env):
        \\  --root <dir>             Publisher root (env: ZPUB_ROOT)
        \\  --src <dir>              Source directory to snapshot (env: ZPUB_SRC)
        \\  --tmp <dir>              Staging temp directory (env: ZPUB_TMP)
        \\  --web <dir>              Live web root with index.html & assets/ (env: ZPUB_WEB)
        \\
        \\Options:
        \\  --node <path>            Node.js binary (env: ZPUB_NODE, default: /usr/local/bin/node)
        \\  --tsc-rel <relpath>      tsc path relative to node_modules (env: ZPUB_TSC_REL)
        \\  --wrapper-user <user>    Optional sandbox user for sudo wrapper (env: ZPUB_WRAPPER_USER)
        \\  --wrapper-bin <path>     Optional sandbox wrapper binary (env: ZPUB_WRAPPER_BIN)
        \\  --health-url <url>       Optional health probe URL expecting HTTP 204 (env: ZPUB_HEALTH_URL)
        \\  --public-base <url>      Optional public base URL to probe /, /api, /assets/* (env: ZPUB_PUBLIC_BASE)
        \\  --required-files <csv>   Required files in src (env: ZPUB_REQUIRED_FILES, default: main.tsx,gull.svg)
        \\  -h, --help               Show this help message
        \\  -v, --version            Show version
        \\
    , .{version});
}

// ============================================================================
// Validators (exact parity with publisher.py)
// ============================================================================

fn isAlnum(c: u8) bool {
    return (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9');
}

fn isIdentChar(c: u8) bool {
    return isAlnum(c) or c == '_' or c == '-';
}

fn isWordChar(c: u8) bool {
    return isAlnum(c) or c == '_';
}

/// Matches `^[A-Za-z0-9][A-Za-z0-9_-]{0,64}\.(?:ts|tsx|css|svg|png|webp|jpg)$`.
pub fn isValidSourceName(name: []const u8) bool {
    const dot = std.mem.indexOfScalar(u8, name, '.') orelse return false;
    if (dot == 0 or dot > 65) return false;
    const stem = name[0..dot];
    const ext = name[dot + 1 ..];
    if (std.mem.indexOfScalar(u8, ext, '.') != null) return false;

    if (!isAlnum(stem[0])) return false;
    for (stem[1..]) |c| {
        if (!isIdentChar(c)) return false;
    }

    const valid_exts = [_][]const u8{ "ts", "tsx", "css", "svg", "png", "webp", "jpg" };
    for (valid_exts) |ve| {
        if (std.mem.eql(u8, ext, ve)) return true;
    }
    return false;
}

/// Matches `^[A-Za-z0-9_-]{1,96}-[A-Za-z0-9_-]{8,32}\.(?:js|css|woff2|svg|png|webp|jpg)$`.
pub fn isValidAssetName(name: []const u8) bool {
    const dot = std.mem.indexOfScalar(u8, name, '.') orelse return false;
    if (dot == 0) return false;
    const stem = name[0..dot];
    const ext = name[dot + 1 ..];
    if (std.mem.indexOfScalar(u8, ext, '.') != null) return false;

    const valid_exts = [_][]const u8{ "js", "css", "woff2", "svg", "png", "webp", "jpg" };
    var ext_ok = false;
    for (valid_exts) |ve| {
        if (std.mem.eql(u8, ext, ve)) {
            ext_ok = true;
            break;
        }
    }
    if (!ext_ok) return false;

    for (stem) |c| {
        if (!isIdentChar(c)) return false;
    }

    for (stem, 0..) |c, idx| {
        if (c == '-') {
            const prefix_len = idx;
            const suffix_len = stem.len - idx - 1;
            if (prefix_len >= 1 and prefix_len <= 96 and suffix_len >= 8 and suffix_len <= 32) {
                return true;
            }
        }
    }
    return false;
}

pub const Failure = struct {
    message: ?[]u8 = null,

    pub fn set(self: *Failure, allocator: std.mem.Allocator, msg: []const u8) void {
        if (self.message) |existing| allocator.free(existing);
        self.message = allocator.dupe(u8, msg) catch null;
    }

    pub fn setFmt(self: *Failure, allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) void {
        if (self.message) |existing| allocator.free(existing);
        self.message = std.fmt.allocPrint(allocator, fmt, args) catch null;
    }

    pub fn deinit(self: *Failure, allocator: std.mem.Allocator) void {
        if (self.message) |msg| {
            allocator.free(msg);
            self.message = null;
        }
    }
};

fn hasBangDirectiveOutsideComments(text: []const u8) bool {
    var i: usize = 0;
    while (i + 1 < text.len) {
        if (text[i] == '<' and text[i + 1] == '!') {
            if (i + 3 < text.len and text[i + 2] == '-' and text[i + 3] == '-') {
                i += 4;
                continue;
            }
            return true;
        }
        i += 1;
    }
    return false;
}

fn isXmlWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

fn isXmlNameChar(c: u8) bool {
    return isAlnum(c) or c == '_' or c == '-' or c == ':' or c == '.';
}

fn isAllowedSvgElement(raw_tag: []const u8) bool {
    const allowed = [_][]const u8{
        "svg",            "g",      "path",   "circle",   "ellipse",
        "rect",           "line",   "polygon", "polyline", "title",
        "desc",           "defs",   "clipPath", "linearGradient", "radialGradient",
        "stop",
    };
    const local = if (std.mem.indexOfScalar(u8, raw_tag, ':')) |colon|
        raw_tag[colon + 1 ..]
    else
        raw_tag;
    for (allowed) |a| {
        if (std.mem.eql(u8, local, a)) return true;
    }
    return false;
}

fn isForbiddenSvgAttr(attr_name: []const u8) bool {
    if (attr_name.len >= 2 and (attr_name[0] == 'o' or attr_name[0] == 'O') and (attr_name[1] == 'n' or attr_name[1] == 'N')) {
        return true;
    }
    if (attr_name.len >= 4) {
        var i: usize = 0;
        while (i + 4 <= attr_name.len) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(attr_name[i .. i + 4], "href")) return true;
        }
    }
    return false;
}

fn validateSvg(allocator: std.mem.Allocator, name: []const u8, text: []const u8, fail: *Failure) !void {
    if (hasBangDirectiveOutsideComments(text) or std.mem.indexOf(u8, text, "<?") != null) {
        fail.set(allocator, "Нужен простой SVG без XML-директив");
        return error.ValidationFailed;
    }

    var stack: std.ArrayList([]const u8) = .empty;
    defer stack.deinit(allocator);

    var i: usize = 0;
    if (std.mem.startsWith(u8, text, "\xEF\xBB\xBF")) i = 3;

    var root_count: usize = 0;
    while (i < text.len) {
        if (text[i] != '<') {
            if (stack.items.len == 0 and !isXmlWhitespace(text[i])) {
                fail.setFmt(allocator, "Неверный формат {s}", .{name});
                return error.ValidationFailed;
            }
            i += 1;
            continue;
        }

        // Comment
        if (std.mem.startsWith(u8, text[i..], "<!--")) {
            const end_comment = std.mem.indexOfPos(u8, text, i + 4, "-->") orelse {
                fail.setFmt(allocator, "Неверный формат {s}", .{name});
                return error.ValidationFailed;
            };
            i = end_comment + 3;
            continue;
        }

        // Closing tag
        if (i + 1 < text.len and text[i + 1] == '/') {
            i += 2;
            const start = i;
            while (i < text.len and isXmlNameChar(text[i])) : (i += 1) {}
            const tag_name = text[start..i];
            if (tag_name.len == 0) {
                fail.setFmt(allocator, "Неверный формат {s}", .{name});
                return error.ValidationFailed;
            }
            while (i < text.len and isXmlWhitespace(text[i])) : (i += 1) {}
            if (i >= text.len or text[i] != '>') {
                fail.setFmt(allocator, "Неверный формат {s}", .{name});
                return error.ValidationFailed;
            }
            i += 1;
            if (stack.items.len == 0 or !std.mem.eql(u8, stack.items[stack.items.len - 1], tag_name)) {
                fail.setFmt(allocator, "Неверный формат {s}", .{name});
                return error.ValidationFailed;
            }
            _ = stack.pop();
            continue;
        }

        // Opening tag
        if (stack.items.len == 0) {
            if (root_count > 0) {
                fail.setFmt(allocator, "Неверный формат {s}", .{name});
                return error.ValidationFailed;
            }
            root_count += 1;
        }

        i += 1;
        const name_start = i;
        while (i < text.len and isXmlNameChar(text[i])) : (i += 1) {}
        const tag_name = text[name_start..i];
        if (tag_name.len == 0) {
            fail.setFmt(allocator, "Неверный формат {s}", .{name});
            return error.ValidationFailed;
        }
        if (!isAllowedSvgElement(tag_name)) {
            fail.setFmt(allocator, "Неподдерживаемый элемент SVG в {s}", .{name});
            return error.ValidationFailed;
        }

        var self_closing = false;
        while (i < text.len) {
            while (i < text.len and isXmlWhitespace(text[i])) : (i += 1) {}
            if (i >= text.len) {
                fail.setFmt(allocator, "Неверный формат {s}", .{name});
                return error.ValidationFailed;
            }
            if (text[i] == '>') {
                i += 1;
                break;
            }
            if (text[i] == '/' and i + 1 < text.len and text[i + 1] == '>') {
                self_closing = true;
                i += 2;
                break;
            }

            const attr_start = i;
            while (i < text.len and isXmlNameChar(text[i])) : (i += 1) {}
            const attr_name = text[attr_start..i];
            if (attr_name.len == 0) {
                fail.setFmt(allocator, "Неверный формат {s}", .{name});
                return error.ValidationFailed;
            }
            if (isForbiddenSvgAttr(attr_name)) {
                fail.set(allocator, "Ссылки и события SVG запрещены");
                return error.ValidationFailed;
            }

            while (i < text.len and isXmlWhitespace(text[i])) : (i += 1) {}
            if (i >= text.len or text[i] != '=') {
                fail.setFmt(allocator, "Неверный формат {s}", .{name});
                return error.ValidationFailed;
            }
            i += 1;
            while (i < text.len and isXmlWhitespace(text[i])) : (i += 1) {}
            if (i >= text.len or (text[i] != '"' and text[i] != '\'')) {
                fail.setFmt(allocator, "Неверный формат {s}", .{name});
                return error.ValidationFailed;
            }
            const quote = text[i];
            i += 1;
            while (i < text.len and text[i] != quote) : (i += 1) {}
            if (i >= text.len) {
                fail.setFmt(allocator, "Неверный формат {s}", .{name});
                return error.ValidationFailed;
            }
            i += 1;
        }

        if (!self_closing) {
            try stack.append(allocator, tag_name);
        }
    }

    if (root_count != 1 or stack.items.len != 0) {
        fail.setFmt(allocator, "Неверный формат {s}", .{name});
        return error.ValidationFailed;
    }
}

fn isValidCssUrlPath(path: []const u8) bool {
    // 1. (?:\./)?[A-Za-z0-9_-]+\.(?:svg|png|webp|jpg)
    blk_local: {
        const p = if (std.mem.startsWith(u8, path, "./")) path[2..] else path;
        const dot = std.mem.indexOfScalar(u8, p, '.') orelse break :blk_local;
        if (dot == 0) break :blk_local;
        const stem = p[0..dot];
        const ext = p[dot + 1 ..];
        for (stem) |c| {
            if (!isIdentChar(c)) break :blk_local;
        }
        const exts = [_][]const u8{ "svg", "png", "webp", "jpg" };
        for (exts) |e| {
            if (std.mem.eql(u8, ext, e)) return true;
        }
    }

    // 2. @fontsource-variable/(?:onest|literata)/files/[a-z-]+\.woff2
    const prefix = "@fontsource-variable/";
    if (std.mem.startsWith(u8, path, prefix)) {
        const rest = path[prefix.len..];
        const after_pkg = if (std.mem.startsWith(u8, rest, "onest/files/"))
            rest["onest/files/".len..]
        else if (std.mem.startsWith(u8, rest, "literata/files/"))
            rest["literata/files/".len..]
        else
            return false;

        if (!std.mem.endsWith(u8, after_pkg, ".woff2")) return false;
        const fname = after_pkg[0 .. after_pkg.len - ".woff2".len];
        if (fname.len == 0) return false;
        for (fname) |c| {
            if (!((c >= 'a' and c <= 'z') or c == '-')) return false;
        }
        return true;
    }
    return false;
}

fn validateCss(allocator: std.mem.Allocator, text: []const u8, fail: *Failure) !void {
    if (std.mem.indexOfScalar(u8, text, '\\') != null) {
        fail.set(allocator, "CSS без @import и экранирования");
        return error.ValidationFailed;
    }
    // Case-insensitive @import check
    if (text.len >= 7) {
        var idx: usize = 0;
        while (idx + 7 <= text.len) : (idx += 1) {
            if (text[idx] == '@' and std.ascii.eqlIgnoreCase(text[idx .. idx + 7], "@import")) {
                fail.set(allocator, "CSS без @import и экранирования");
                return error.ValidationFailed;
            }
        }
    }

    var i: usize = 0;
    while (i + 4 <= text.len) {
        if (std.ascii.eqlIgnoreCase(text[i .. i + 4], "url(")) {
            var j = i + 4;
            while (j < text.len and isXmlWhitespace(text[j])) : (j += 1) {}
            if (j >= text.len) {
                fail.set(allocator, "Недопустимый путь в CSS");
                return error.ValidationFailed;
            }
            var quoted: ?u8 = null;
            if (text[j] == '"' or text[j] == '\'') {
                quoted = text[j];
                j += 1;
            }
            const path_start = j;
            while (j < text.len) : (j += 1) {
                if (quoted) |q| {
                    if (text[j] == q) break;
                } else {
                    if (text[j] == ')') break;
                }
            }
            if (j >= text.len) {
                fail.set(allocator, "Недопустимый путь в CSS");
                return error.ValidationFailed;
            }
            const raw_path = if (quoted == null)
                std.mem.trimEnd(u8, text[path_start..j], " \t\r\n")
            else
                text[path_start..j];

            if (!isValidCssUrlPath(raw_path)) {
                fail.set(allocator, "Недопустимый путь в CSS");
                return error.ValidationFailed;
            }
            i = j + 1;
        } else {
            i += 1;
        }
    }
}

fn skipWs(text: []const u8, start: usize) usize {
    var i = start;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t' or text[i] == '\r' or text[i] == '\n')) : (i += 1) {}
    return i;
}

fn hasForbiddenTsPattern(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        // 1. import\s*\.\s*meta or \bimport\s*\(
        if (std.mem.startsWith(u8, text[i..], "import")) {
            const after = skipWs(text, i + "import".len);
            if (after < text.len and text[after] == '.') {
                const after_dot = skipWs(text, after + 1);
                if (std.mem.startsWith(u8, text[after_dot..], "meta")) {
                    return true;
                }
            }
            const word_boundary = (i == 0 or !isWordChar(text[i - 1]));
            if (word_boundary and after < text.len and text[after] == '(') {
                return true;
            }
        }

        // 2. \bnew\s+(?:URL|Worker|SharedWorker)\s*\(
        if (std.mem.startsWith(u8, text[i..], "new")) {
            const word_boundary = (i == 0 or !isWordChar(text[i - 1]));
            if (word_boundary) {
                const after_new = skipWs(text, i + 3);
                if (after_new > i + 3) {
                    const targets = [_][]const u8{ "URL", "Worker", "SharedWorker" };
                    for (targets) |t| {
                        if (std.mem.startsWith(u8, text[after_new..], t)) {
                            const after_t = skipWs(text, after_new + t.len);
                            if (after_t < text.len and text[after_t] == '(') {
                                return true;
                            }
                        }
                    }
                }
            }
        }

        // 3. ///\s*<reference
        if (std.mem.startsWith(u8, text[i..], "///")) {
            const after_slashes = skipWs(text, i + 3);
            if (std.mem.startsWith(u8, text[after_slashes..], "<reference")) {
                return true;
            }
        }
    }
    return false;
}

pub fn checkSource(allocator: std.mem.Allocator, name: []const u8, data: []const u8, fail: *Failure) !void {
    if (std.mem.endsWith(u8, name, ".tsx") or
        std.mem.endsWith(u8, name, ".ts") or
        std.mem.endsWith(u8, name, ".css") or
        std.mem.endsWith(u8, name, ".svg"))
    {
        if (!std.unicode.utf8ValidateSlice(data) or std.mem.indexOfScalar(u8, data, 0) != null) {
            fail.setFmt(allocator, "Неверный формат {s}", .{name});
            return error.ValidationFailed;
        }
        if (std.mem.endsWith(u8, name, ".svg")) {
            try validateSvg(allocator, name, data, fail);
        } else if (std.mem.endsWith(u8, name, ".css")) {
            try validateCss(allocator, data, fail);
        } else {
            if (hasForbiddenTsPattern(data)) {
                fail.setFmt(allocator, "Используйте статические импорты из src в {s}", .{name});
                return error.ValidationFailed;
            }
        }
    } else if (std.mem.endsWith(u8, name, ".png")) {
        if (!std.mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n")) {
            fail.set(allocator, "Неверный PNG");
            return error.ValidationFailed;
        }
    } else if (std.mem.endsWith(u8, name, ".jpg")) {
        if (!std.mem.startsWith(u8, data, "\xff\xd8\xff")) {
            fail.set(allocator, "Неверный JPEG");
            return error.ValidationFailed;
        }
    } else {
        if (data.len < 12 or !std.mem.eql(u8, data[0..4], "RIFF") or !std.mem.eql(u8, data[8..12], "WEBP")) {
            fail.set(allocator, "Неверный WebP");
            return error.ValidationFailed;
        }
    }
}

pub fn extractReferences(allocator: std.mem.Allocator, index: []const u8, fail: *Failure) ![][]u8 {
    if (index.len > max_index_bytes) {
        fail.set(allocator, "Слишком большой index.html");
        return error.ValidationFailed;
    }
    if (!std.unicode.utf8ValidateSlice(index)) {
        fail.set(allocator, "В index.html нет корректных ссылок на сборку");
        return error.ValidationFailed;
    }

    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
    }

    const prefixes = [_][]const u8{ "src=\"./assets/", "href=\"./assets/" };
    var has_js = false;

    var i: usize = 0;
    while (i < index.len) {
        var matched_prefix: ?[]const u8 = null;
        for (prefixes) |p| {
            if (std.mem.startsWith(u8, index[i..], p)) {
                matched_prefix = p;
                break;
            }
        }
        if (matched_prefix) |p| {
            const val_start = i + p.len;
            const end_quote = std.mem.indexOfScalarPos(u8, index, val_start, '"') orelse {
                fail.set(allocator, "В index.html нет корректных ссылок на сборку");
                return error.ValidationFailed;
            };
            const ref_name = index[val_start..end_quote];
            if (!isValidAssetName(ref_name)) {
                fail.set(allocator, "В index.html нет корректных ссылок на сборку");
                return error.ValidationFailed;
            }
            if (std.mem.endsWith(u8, ref_name, ".js")) has_js = true;
            try names.append(allocator, try allocator.dupe(u8, ref_name));
            i = end_quote + 1;
        } else {
            i += 1;
        }
    }

    if (!has_js) {
        fail.set(allocator, "В index.html нет корректных ссылок на сборку");
        return error.ValidationFailed;
    }

    return names.toOwnedSlice(allocator);
}

pub fn versionHex(index: []const u8) [12]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(index, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return hex[0..12].*;
}

// ============================================================================
// POSIX Helpers (cross-platform macOS & aarch64-linux-musl)
// ============================================================================

fn setUmask077() void {
    if (builtin.os.tag == .linux) {
        _ = std.os.linux.syscall1(.umask, 0o077);
    } else if (builtin.os.tag != .windows and builtin.os.tag != .wasi) {
        _ = std.c.umask(0o077);
    }
}

fn currentUid() std.posix.uid_t {
    if (builtin.os.tag == .linux) {
        return std.os.linux.getuid();
    }
    return std.c.getuid();
}

const DarwinExtern = if (builtin.os.tag.isDarwin()) struct {
    extern "c" fn setpriority(which: c_int, who: c_uint, prio: c_int) c_int;
} else struct {};

fn applyChildLimits() void {
    _ = std.posix.system.setsid();
    if (builtin.os.tag == .linux) {
        _ = std.os.linux.syscall3(.setpriority, 0, 0, 5);
    } else if (builtin.os.tag.isDarwin()) {
        _ = DarwinExtern.setpriority(0, 0, 5);
    }
    std.posix.setrlimit(.FSIZE, .{ .cur = 8 * mib, .max = 8 * mib }) catch {};
    std.posix.setrlimit(.CPU, .{ .cur = 35, .max = 40 }) catch {};
}

fn waitpidStatus(pid: std.posix.pid_t, nonblocking: bool) ?u32 {
    if (builtin.os.tag == .linux) {
        var status: u32 = 0;
        const flags: u32 = if (nonblocking) std.os.linux.W.NOHANG else 0;
        while (true) {
            const rc = std.os.linux.waitpid(pid, &status, flags);
            switch (std.posix.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return null;
                    return status;
                },
                .INTR => continue,
                else => return 0,
            }
        }
    } else {
        var status: c_int = 0;
        const flags: c_int = if (nonblocking) std.c.W.NOHANG else 0;
        while (true) {
            const rc = std.c.waitpid(pid, &status, flags);
            if (rc > 0) return @bitCast(status);
            if (rc == 0) return null;
            if (std.posix.errno(rc) == .INTR) continue;
            return 0;
        }
    }
}

fn setSocketTimeouts(fd: std.posix.socket_t, seconds: i64) void {
    const tv: std.posix.timeval = .{
        .sec = @intCast(@max(@as(i64, 1), seconds)),
        .usec = 0,
    };
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&tv)) catch {};
}

fn atomicWriteDir(dir: std.Io.Dir, io: std.Io, sub_path: []const u8, data: []const u8) !void {
    var af = try dir.createFileAtomic(io, sub_path, .{ .replace = true });
    defer af.deinit(io);
    try af.file.writeStreamingAll(io, data);
    try af.file.sync(io);
    try af.replace(io);
}

fn atomicWriteAbsolute(io: std.Io, abs_path: []const u8, data: []const u8) !void {
    const parent_path = std.fs.path.dirname(abs_path) orelse ".";
    const base_name = std.fs.path.basename(abs_path);
    var dir = try std.Io.Dir.cwd().openDir(io, parent_path, .{});
    defer dir.close(io);
    try atomicWriteDir(dir, io, base_name, data);
}

// ============================================================================
// State & Crash Recovery (state.json)
// ============================================================================

pub const StateJson = struct {
    history: [][]const u8 = &.{},
    pending: ?[]const u8 = null,
};

pub fn parseStateJson(allocator: std.mem.Allocator, raw: []const u8) !std.json.Parsed(StateJson) {
    return std.json.parseFromSlice(StateJson, allocator, raw, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
}

pub fn serializeStateJson(
    allocator: std.mem.Allocator,
    history: []const []const u8,
    pending: ?[]const u8,
) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, StateJson{
        .history = @constCast(history),
        .pending = pending,
    }, .{});
}

pub fn saveState(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: std.Io.Dir,
    history: []const []const u8,
    pending: ?[]const u8,
) !void {
    const encoded = try serializeStateJson(allocator, history, pending);
    defer allocator.free(encoded);
    try atomicWriteDir(root_dir, io, "state.json", encoded);
}

pub fn recoverState(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: std.Io.Dir,
    web_dir: std.Io.Dir,
) ![][]u8 {
    const raw = root_dir.readFileAlloc(io, "state.json", allocator, .limited(4 * mib)) catch |err| switch (err) {
        error.FileNotFound => return allocator.alloc([]u8, 0),
        else => return err,
    };
    defer allocator.free(raw);

    var parsed = try parseStateJson(allocator, raw);
    defer parsed.deinit();

    var history = try allocator.alloc([]u8, parsed.value.history.len);
    var init_count: usize = 0;
    errdefer {
        for (history[0..init_count]) |h| allocator.free(h);
        allocator.free(history);
    }
    for (parsed.value.history, 0..) |item, idx| {
        history[idx] = try allocator.dupe(u8, item);
        init_count += 1;
    }

    if (parsed.value.pending) |pending_html| {
        try atomicWriteDir(web_dir, io, "index.html", pending_html);
        try saveState(allocator, io, root_dir, history, null);
    }

    return history;
}

pub fn freeStringSlice(allocator: std.mem.Allocator, items: [][]u8) void {
    for (items) |item| allocator.free(item);
    if (items.len > 0) allocator.free(items);
}

// ============================================================================
// Snapshot, Build, Verify, Publish
// ============================================================================

fn prepareTmp(allocator: std.mem.Allocator, io: std.Io, cfg: *const Config, fail: *Failure) !void {
    std.Io.Dir.cwd().createDirPath(io, cfg.tmp) catch {
        fail.set(allocator, "Неверный каталог сборки");
        return error.ValidationFailed;
    };
    var tmp_dir = std.Io.Dir.cwd().openDir(io, cfg.tmp, .{ .follow_symlinks = false }) catch {
        fail.set(allocator, "Неверный каталог сборки");
        return error.ValidationFailed;
    };
    defer tmp_dir.close(io);

    tmp_dir.setPermissions(io, .fromMode(0o700)) catch {};

    const real = std.Io.Dir.cwd().realPathFileAlloc(io, cfg.tmp, allocator) catch {
        fail.set(allocator, "Неверный каталог сборки");
        return error.ValidationFailed;
    };
    defer allocator.free(real);

    const st = tmp_dir.stat(io) catch {
        fail.set(allocator, "Неверный каталог сборки");
        return error.ValidationFailed;
    };
    if (!std.mem.eql(u8, real, cfg.tmp)) {
        fail.set(allocator, "Неверный каталог сборки");
        return error.ValidationFailed;
    }
    _ = st;
    if (builtin.os.tag == .linux) {
        var stx = std.mem.zeroes(std.os.linux.Statx);
        const rc = std.os.linux.statx(
            tmp_dir.handle,
            "",
            std.os.linux.AT.EMPTY_PATH,
            .{ .UID = true, .MODE = true },
            &stx,
        );
        if (std.posix.errno(rc) != .SUCCESS) {
            fail.set(allocator, "Неверный каталог сборки");
            return error.ValidationFailed;
        }
        if (stx.uid != currentUid()) {
            fail.set(allocator, "Неверный каталог сборки");
            return error.ValidationFailed;
        }
        if ((stx.mode & 0o007) != 0) {
            fail.set(allocator, "Небезопасные права каталога сборки");
            return error.ValidationFailed;
        }
    } else if (builtin.os.tag != .windows and builtin.os.tag != .wasi) {
        var st_c: std.c.Stat = undefined;
        if (std.c.fstat(tmp_dir.handle, &st_c) != 0) {
            fail.set(allocator, "Неверный каталог сборки");
            return error.ValidationFailed;
        }
        if (st_c.uid != currentUid()) {
            fail.set(allocator, "Неверный каталог сборки");
            return error.ValidationFailed;
        }
        if ((st_c.mode & 0o007) != 0) {
            fail.set(allocator, "Небезопасные права каталога сборки");
            return error.ValidationFailed;
        }
    }
}

fn snapshotSrc(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: *const Config,
    job_dir: std.Io.Dir,
    fail: *Failure,
) !void {
    const real_src = std.Io.Dir.cwd().realPathFileAlloc(io, cfg.src, allocator) catch {
        fail.set(allocator, "Символические ссылки в пути src запрещены");
        return error.ValidationFailed;
    };
    defer allocator.free(real_src);

    if (!std.mem.eql(u8, real_src, cfg.src)) {
        fail.set(allocator, "Символические ссылки в пути src запрещены");
        return error.ValidationFailed;
    }

    try job_dir.createDirPath(io, "src");
    var target_src_dir = try job_dir.openDir(io, "src", .{});
    defer target_src_dir.close(io);

    var src_dir = std.Io.Dir.cwd().openDir(io, cfg.src, .{ .iterate = true, .follow_symlinks = false }) catch {
        fail.set(allocator, "Символические ссылки в пути src запрещены");
        return error.ValidationFailed;
    };
    defer src_dir.close(io);

    var it = src_dir.iterate();
    var count: usize = 0;
    var total_bytes: usize = 0;

    while (try it.next(io)) |entry| {
        if (count >= max_src_files or !isValidSourceName(entry.name)) {
            fail.set(allocator, "Нужны до 64 файлов в src без подпапок");
            return error.ValidationFailed;
        }
        count += 1;

        const file = src_dir.openFile(io, entry.name, .{
            .mode = .read_only,
            .allow_directory = false,
            .follow_symlinks = false,
        }) catch {
            fail.setFmt(allocator, "Нужен обычный файл {s}", .{entry.name});
            return error.ValidationFailed;
        };
        defer file.close(io);

        const st = file.stat(io) catch {
            fail.setFmt(allocator, "Нужен обычный файл {s}", .{entry.name});
            return error.ValidationFailed;
        };
        if (st.kind != .file or st.nlink != 1) {
            fail.setFmt(allocator, "Нужен обычный файл {s}", .{entry.name});
            return error.ValidationFailed;
        }

        if (st.size == 0 or st.size > max_src_file_bytes) {
            fail.set(allocator, "Пределы src — 1 МиБ на файл и 4 МиБ суммарно");
            return error.ValidationFailed;
        }

        var read_buf: [4096]u8 = undefined;
        var f_reader = file.reader(io, &read_buf);
        const data = f_reader.interface.allocRemaining(allocator, .limited(max_src_file_bytes + 1)) catch {
            fail.set(allocator, "Пределы src — 1 МиБ на файл и 4 МиБ суммарно");
            return error.ValidationFailed;
        };
        defer allocator.free(data);

        total_bytes += data.len;
        if (data.len == 0 or data.len > max_src_file_bytes or total_bytes > max_src_total_bytes) {
            fail.set(allocator, "Пределы src — 1 МиБ на файл и 4 МиБ суммарно");
            return error.ValidationFailed;
        }

        try checkSource(allocator, entry.name, data, fail);

        try target_src_dir.writeFile(io, .{
            .sub_path = entry.name,
            .data = data,
        });
    }

    for (cfg.required_files) |req_file| {
        const st = target_src_dir.statFile(io, req_file, .{ .follow_symlinks = false }) catch {
            if (std.mem.eql(u8, cfg.required_files_csv, "main.tsx,gull.svg")) {
                fail.set(allocator, "Нужны main.tsx и gull.svg");
            } else {
                fail.setFmt(allocator, "Отсутствует обязательный файл {s}", .{req_file});
            }
            return error.ValidationFailed;
        };
        if (st.kind != .file) {
            if (std.mem.eql(u8, cfg.required_files_csv, "main.tsx,gull.svg")) {
                fail.set(allocator, "Нужны main.tsx и gull.svg");
            } else {
                fail.setFmt(allocator, "Отсутствует обязательный файл {s}", .{req_file});
            }
            return error.ValidationFailed;
        }
    }
}

fn chmodJobTree(io: std.Io, job_dir: std.Io.Dir) void {
    job_dir.setPermissions(io, .fromMode(0o777)) catch {};

    // Walk job_dir non-recursively + job_dir/src (skip symlinks).
    var top_iter = job_dir.iterate();
    while (top_iter.next(io) catch null) |entry| {
        const st = job_dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        if (st.kind == .sym_link) continue;
        if (st.kind == .directory) {
            job_dir.setFilePermissions(io, entry.name, .fromMode(0o755), .{ .follow_symlinks = false }) catch {};
        } else if (st.kind == .file) {
            job_dir.setFilePermissions(io, entry.name, .fromMode(0o644), .{ .follow_symlinks = false }) catch {};
        }
    }

    var src_dir = job_dir.openDir(io, "src", .{ .iterate = true, .follow_symlinks = false }) catch return;
    defer src_dir.close(io);
    var src_iter = src_dir.iterate();
    while (src_iter.next(io) catch null) |entry| {
        const st = src_dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        if (st.kind == .sym_link) continue;
        if (st.kind == .file) {
            src_dir.setFilePermissions(io, entry.name, .fromMode(0o644), .{ .follow_symlinks = false }) catch {};
        }
    }
}

fn runBuildTool(
    allocator: std.mem.Allocator,
    io: std.Io,
    job_path: []const u8,
    job_dir: std.Io.Dir,
    tool_path: []const u8,
    cmd_args: []const []const u8,
    deadline_ns: i96,
    fail: *Failure,
) !void {
    const out_name = ".zpub-tool-out";
    const out_file = try job_dir.createFile(io, out_name, .{ .read = true, .truncate = true });
    defer {
        out_file.close(io);
        job_dir.deleteFile(io, out_name) catch {};
    }

    const dev_null_fd = std.posix.openat(std.posix.AT.FDCWD, "/dev/null", .{ .ACCMODE = .RDONLY }, 0) catch -1;
    defer if (dev_null_fd >= 0) std.Io.Threaded.closeFd(dev_null_fd);

    const exe_z = try allocator.dupeZ(u8, cmd_args[0]);
    defer allocator.free(exe_z);
    const job_z = try allocator.dupeZ(u8, job_path);
    defer allocator.free(job_z);

    var argv_z = try allocator.alloc(?[*:0]const u8, cmd_args.len + 1);
    var argv_count: usize = 0;
    defer {
        for (0..argv_count) |idx| allocator.free(std.mem.span(argv_z[idx].?));
        allocator.free(argv_z);
    }
    for (cmd_args, 0..) |a, idx| {
        argv_z[idx] = (try allocator.dupeZ(u8, a)).ptr;
        argv_count += 1;
    }
    argv_z[cmd_args.len] = null;

    const env_kv = [_][]const u8{
        "PATH=/usr/bin:/bin",
        try std.fmt.allocPrint(allocator, "HOME={s}", .{job_path}),
        try std.fmt.allocPrint(allocator, "TMPDIR={s}", .{job_path}),
        "OPENSSL_CONF=/dev/null",
        "LANG=en_US.UTF-8",
        "NODE_OPTIONS=--max-old-space-size=256 --v8-pool-size=1",
        "RAYON_NUM_THREADS=1",
        "UV_THREADPOOL_SIZE=1",
        "GOMAXPROCS=1",
        "GOMEMLIMIT=256MiB",
    };
    defer {
        allocator.free(env_kv[1]);
        allocator.free(env_kv[2]);
    }

    var envp_z: [env_kv.len + 1]?[*:0]const u8 = undefined;
    var env_count: usize = 0;
    defer for (0..env_count) |idx| allocator.free(std.mem.span(envp_z[idx].?));
    for (env_kv, 0..) |kv, idx| {
        envp_z[idx] = (try allocator.dupeZ(u8, kv)).ptr;
        env_count += 1;
    }
    envp_z[env_kv.len] = null;

    const fork_rc = std.posix.system.fork();
    const fork_err = std.posix.errno(fork_rc);
    if (fork_err != .SUCCESS) return error.ForkFailed;

    if (fork_rc == 0) {
        // Child process
        applyChildLimits();
        if (dev_null_fd >= 0) {
            _ = std.posix.system.dup2(dev_null_fd, std.posix.STDIN_FILENO);
            if (dev_null_fd > 2) _ = std.posix.system.close(dev_null_fd);
        }
        _ = std.posix.system.dup2(out_file.handle, std.posix.STDOUT_FILENO);
        _ = std.posix.system.dup2(out_file.handle, std.posix.STDERR_FILENO);
        _ = std.posix.system.chdir(job_z.ptr);
        _ = std.posix.system.execve(exe_z.ptr, @ptrCast(argv_z.ptr), @ptrCast(&envp_z));
        if (builtin.os.tag == .linux) {
            std.os.linux.exit(127);
        } else {
            std.c._exit(127);
        }
    }

    const child_pid: std.posix.pid_t = @intCast(fork_rc);
    var status: u32 = 0;
    while (true) {
        if (waitpidStatus(child_pid, true)) |st| {
            status = st;
            break;
        }
        const now_ns = std.Io.Clock.awake.now(io).nanoseconds;
        if (now_ns >= deadline_ns) {
            _ = std.posix.system.kill(-child_pid, .KILL);
            _ = waitpidStatus(child_pid, false);
            fail.set(allocator, "Сборка превысила 60 секунд");
            return error.BuildTimeout;
        }
        io.sleep(.fromMilliseconds(20), .awake) catch {};
    }

    const exited_ok = std.posix.W.IFEXITED(status);
    const exit_code: i32 = if (exited_ok)
        @as(i32, std.posix.W.EXITSTATUS(status))
    else
        -@as(i32, @intCast(@intFromEnum(std.posix.W.TERMSIG(status))));

    if (!exited_ok or exit_code != 0) {
        var snippet_buf: [3000]u8 = undefined;
        const n = out_file.readPositionalAll(io, &snippet_buf, 0) catch 0;
        const tool_name = std.fs.path.basename(tool_path);
        fail.setFmt(allocator, "Ошибка {s} ({d}). {s}", .{ tool_name, exit_code, snippet_buf[0..n] });
        return error.BuildToolFailed;
    }
}

pub const AssetEntry = struct {
    name: []u8,
    data: []u8,
};

pub const BuildOutput = struct {
    index: []u8,
    files: []AssetEntry,

    pub fn deinit(self: *BuildOutput, allocator: std.mem.Allocator) void {
        allocator.free(self.index);
        for (self.files) |f| {
            allocator.free(f.name);
            allocator.free(f.data);
        }
        if (self.files.len > 0) allocator.free(self.files);
        self.* = undefined;
    }
};

fn buildJob(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: *const Config,
    root_dir: std.Io.Dir,
    job_path: []const u8,
    fail: *Failure,
) !BuildOutput {
    var job_dir = try std.Io.Dir.cwd().openDir(io, job_path, .{ .iterate = true });
    defer job_dir.close(io);

    try snapshotSrc(allocator, io, cfg, job_dir, fail);

    const template_nm_rel = try std.fs.path.join(allocator, &.{ cfg.root, "template", "node_modules" });
    defer allocator.free(template_nm_rel);
    const deps_real = try std.Io.Dir.cwd().realPathFileAlloc(io, template_nm_rel, allocator);
    defer allocator.free(deps_real);

    try job_dir.symLink(io, deps_real, "node_modules", .{ .is_directory = true });

    const template_files = [_][]const u8{ "index.html", "package.json", "tsconfig.json" };
    var template_dir = try root_dir.openDir(io, "template", .{});
    defer template_dir.close(io);
    for (template_files) |tf| {
        try template_dir.copyFile(tf, job_dir, tf, io, .{});
    }
    try root_dir.copyFile("build.mjs", job_dir, "build.mjs", io, .{});

    chmodJobTree(io, job_dir);

    const tsc_joined = try std.fs.path.join(allocator, &.{ deps_real, cfg.tsc_rel });
    defer allocator.free(tsc_joined);
    const tsc_real = try std.Io.Dir.cwd().realPathFileAlloc(io, tsc_joined, allocator);
    defer allocator.free(tsc_real);

    const node_real = try std.Io.Dir.cwd().realPathFileAlloc(io, cfg.node, allocator);
    defer allocator.free(node_real);

    const deadline_ns = std.Io.Clock.awake.now(io).nanoseconds + @as(i96, build_timeout_sec) * std.time.ns_per_s;
    const use_wrapper = cfg.wrapper_user.len > 0 and cfg.wrapper_bin.len > 0;

    // Step 1: tsc --noEmit --pretty false
    if (use_wrapper) {
        const argv = [_][]const u8{
            cfg.sudo_bin, "-u",       cfg.wrapper_user, cfg.wrapper_bin,
            job_path,     deps_real,  tsc_real,         "--noEmit",
            "--pretty",   "false",
        };
        try runBuildTool(allocator, io, job_path, job_dir, tsc_real, &argv, deadline_ns, fail);
    } else {
        const argv = [_][]const u8{ tsc_real, "--noEmit", "--pretty", "false" };
        try runBuildTool(allocator, io, job_path, job_dir, tsc_real, &argv, deadline_ns, fail);
    }

    // Step 2: node build.mjs
    if (use_wrapper) {
        const argv = [_][]const u8{
            cfg.sudo_bin, "-u", cfg.wrapper_user, cfg.wrapper_bin,
            job_path, deps_real, node_real, "build.mjs",
        };
        try runBuildTool(allocator, io, job_path, job_dir, node_real, &argv, deadline_ns, fail);
    } else {
        const argv = [_][]const u8{ node_real, "build.mjs" };
        try runBuildTool(allocator, io, job_path, job_dir, node_real, &argv, deadline_ns, fail);
    }

    // Verify dist structure (no symlinks)
    const dist_st = job_dir.statFile(io, "dist", .{ .follow_symlinks = false }) catch {
        fail.set(allocator, "Неверная структура dist");
        return error.ValidationFailed;
    };
    const idx_st = job_dir.statFile(io, "dist/index.html", .{ .follow_symlinks = false }) catch {
        fail.set(allocator, "Неверная структура dist");
        return error.ValidationFailed;
    };
    const assets_st = job_dir.statFile(io, "dist/assets", .{ .follow_symlinks = false }) catch {
        fail.set(allocator, "Неверная структура dist");
        return error.ValidationFailed;
    };
    if (dist_st.kind != .directory or idx_st.kind != .file or assets_st.kind != .directory) {
        fail.set(allocator, "Неверная структура dist");
        return error.ValidationFailed;
    }

    const index = try job_dir.readFileAlloc(io, "dist/index.html", allocator, .limited(max_index_bytes + 1));
    errdefer allocator.free(index);

    var assets_dir = try job_dir.openDir(io, "dist/assets", .{ .iterate = true, .follow_symlinks = false });
    defer assets_dir.close(io);

    var files: std.ArrayList(AssetEntry) = .empty;
    errdefer {
        for (files.items) |f| {
            allocator.free(f.name);
            allocator.free(f.data);
        }
        files.deinit(allocator);
    }

    var total_assets: usize = 0;
    var a_it = assets_dir.iterate();
    while (try a_it.next(io)) |entry| {
        if (files.items.len >= max_dist_assets or !isValidAssetName(entry.name)) {
            fail.setFmt(allocator, "Неподдерживаемый ресурс {s}", .{entry.name});
            return error.ValidationFailed;
        }
        const st = assets_dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch {
            fail.setFmt(allocator, "Неподдерживаемый ресурс {s}", .{entry.name});
            return error.ValidationFailed;
        };
        if (st.kind != .file) {
            fail.setFmt(allocator, "Неподдерживаемый ресурс {s}", .{entry.name});
            return error.ValidationFailed;
        }
        total_assets += @intCast(st.size);
        if (total_assets > max_dist_total_bytes) {
            fail.set(allocator, "Сборка больше 8 МиБ");
            return error.ValidationFailed;
        }

        const data = try assets_dir.readFileAlloc(io, entry.name, allocator, .limited(max_dist_total_bytes + 1));
        errdefer allocator.free(data);
        const name_copy = try allocator.dupe(u8, entry.name);
        errdefer allocator.free(name_copy);

        try files.append(allocator, .{ .name = name_copy, .data = data });
    }

    const refs = try extractReferences(allocator, index, fail);
    defer freeStringSlice(allocator, refs);

    for (refs) |r| {
        var found = false;
        for (files.items) |f| {
            if (std.mem.eql(u8, f.name, r)) {
                found = true;
                break;
            }
        }
        if (!found) {
            fail.set(allocator, "В сборке нет нужных ресурсов");
            return error.ValidationFailed;
        }
    }

    return .{
        .index = index,
        .files = try files.toOwnedSlice(allocator),
    };
}

fn httpProbe(
    allocator: std.mem.Allocator,
    client: *std.http.Client,
    url: []const u8,
    display_path: []const u8,
    method: std.http.Method,
    expected_status: std.http.Status,
    expected_body: ?[]const u8,
    deadline_ns: i96,
    fail: *Failure,
) !void {
    const now_ns = std.Io.Clock.awake.now(client.io).nanoseconds;
    const rem_sec: i64 = @divFloor(@as(i64, @intCast(@max(@as(i96, 0), deadline_ns - now_ns))), std.time.ns_per_s);
    if (rem_sec <= 0) {
        fail.set(allocator, "Истекло время проверки сайта");
        return error.VerifyTimeout;
    }
    const timeout_sec = @min(verify_single_timeout_sec, rem_sec);

    const uri = std.Uri.parse(url) catch {
        fail.setFmt(allocator, "Неверный URL проверки {s}", .{url});
        return error.VerifyFailed;
    };
    if (std.http.Client.Protocol.fromUri(uri) == null) {
        fail.setFmt(allocator, "Неверный URL проверки {s}", .{url});
        return error.VerifyFailed;
    }

    const extra_headers = [_]std.http.Header{
        .{ .name = "Cache-Control", .value = "no-cache" },
    };
    var req = client.request(method, uri, .{
        .keep_alive = false,
        .redirect_behavior = .not_allowed,
        .headers = .{
            .accept_encoding = .{ .override = "identity" },
        },
        .extra_headers = &extra_headers,
    }) catch |err| {
        fail.setFmt(allocator, "Ошибка соединения {s}: {s}", .{ display_path, @errorName(err) });
        return error.VerifyFailed;
    };
    defer req.deinit();

    if (req.connection) |conn| {
        conn.closing = true;
        setSocketTimeouts(conn.stream_writer.stream.socket.handle, timeout_sec);
    }

    if (method.requestHasBody()) {
        var empty_body: [0]u8 = .{};
        req.sendBodyComplete(&empty_body) catch |err| {
            fail.setFmt(allocator, "Ошибка отправки {s}: {s}", .{ display_path, @errorName(err) });
            return error.VerifyFailed;
        };
    } else {
        req.sendBodiless() catch |err| {
            fail.setFmt(allocator, "Ошибка отправки {s}: {s}", .{ display_path, @errorName(err) });
            return error.VerifyFailed;
        };
    }

    var redirect_buf: [2048]u8 = undefined;
    var resp = req.receiveHead(&redirect_buf) catch |err| {
        fail.setFmt(allocator, "Ошибка ответа {s}: {s}", .{ display_path, @errorName(err) });
        return error.VerifyFailed;
    };

    if (resp.head.status != expected_status) {
        fail.setFmt(allocator, "{s} вернул HTTP {d} вместо {d}", .{
            display_path,
            @intFromEnum(resp.head.status),
            @intFromEnum(expected_status),
        });
        return error.VerifyFailed;
    }

    if (expected_body) |expected| {
        var transfer_buf: [8192]u8 = undefined;
        const body_reader = resp.reader(&transfer_buf);
        const actual = body_reader.allocRemaining(allocator, .limited(expected.len + 1)) catch |err| {
            if (err == error.StreamTooLong) {
                fail.setFmt(allocator, "Не совпало содержимое {s}", .{display_path});
            } else {
                fail.setFmt(allocator, "Ошибка чтения {s}: {s}", .{ display_path, @errorName(err) });
            }
            return error.VerifyFailed;
        };
        defer allocator.free(actual);
        if (!std.mem.eql(u8, actual, expected)) {
            fail.setFmt(allocator, "Не совпало содержимое {s}", .{display_path});
            return error.VerifyFailed;
        }
    }
}

fn verifySite(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: *const Config,
    web_dir: std.Io.Dir,
    index: []const u8,
    fail: *Failure,
) !void {
    if (cfg.health_url.len == 0 and cfg.public_base.len == 0) return;

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    const deadline_ns = std.Io.Clock.awake.now(io).nanoseconds + @as(i96, verify_total_timeout_sec) * std.time.ns_per_s;

    if (cfg.health_url.len > 0) {
        const uri = std.Uri.parse(cfg.health_url) catch {
            fail.setFmt(allocator, "Неверный URL проверки {s}", .{cfg.health_url});
            return error.VerifyFailed;
        };
        const p = if (uri.path.percent_encoded.len > 0) uri.path.percent_encoded else "/";
        try httpProbe(allocator, &client, cfg.health_url, p, .GET, .no_content, null, deadline_ns, fail);
    }

    if (cfg.public_base.len > 0) {
        const base = std.mem.trimEnd(u8, cfg.public_base, "/");
        const base_uri = std.Uri.parse(base) catch {
            fail.setFmt(allocator, "Неверный URL проверки {s}", .{base});
            return error.VerifyFailed;
        };
        const base_path = std.mem.trimEnd(u8, base_uri.path.percent_encoded, "/");

        const idx_url = try std.fmt.allocPrint(allocator, "{s}/", .{base});
        defer allocator.free(idx_url);
        const idx_disp = try std.fmt.allocPrint(allocator, "{s}/", .{base_path});
        defer allocator.free(idx_disp);
        try httpProbe(allocator, &client, idx_url, idx_disp, .GET, .ok, index, deadline_ns, fail);

        const api_url = try std.fmt.allocPrint(allocator, "{s}/api", .{base});
        defer allocator.free(api_url);
        const api_disp = try std.fmt.allocPrint(allocator, "{s}/api", .{base_path});
        defer allocator.free(api_disp);
        try httpProbe(allocator, &client, api_url, api_disp, .POST, .unauthorized, null, deadline_ns, fail);

        const refs = try extractReferences(allocator, index, fail);
        defer freeStringSlice(allocator, refs);

        var assets_dir = try web_dir.openDir(io, "assets", .{});
        defer assets_dir.close(io);

        for (refs) |name| {
            const asset_bytes = try assets_dir.readFileAlloc(io, name, allocator, .limited(max_live_assets_bytes));
            defer allocator.free(asset_bytes);

            const asset_url = try std.fmt.allocPrint(allocator, "{s}/assets/{s}", .{ base, name });
            defer allocator.free(asset_url);
            const asset_disp = try std.fmt.allocPrint(allocator, "{s}/assets/{s}", .{ base_path, name });
            defer allocator.free(asset_disp);

            try httpProbe(allocator, &client, asset_url, asset_disp, .GET, .ok, asset_bytes, deadline_ns, fail);
        }
    }
}

fn publishBuild(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: *const Config,
    root_dir: std.Io.Dir,
    web_dir: std.Io.Dir,
    index: []const u8,
    files: []const AssetEntry,
    history: [][]u8,
    rollback: bool,
    fail: *Failure,
) ![]u8 {
    const old = try web_dir.readFileAlloc(io, "index.html", allocator, .limited(max_index_bytes + 1));
    defer allocator.free(old);

    const old_refs = try extractReferences(allocator, old, fail);
    defer freeStringSlice(allocator, old_refs);

    var assets_dir = try web_dir.openDir(io, "assets", .{ .iterate = true });
    defer assets_dir.close(io);

    var total_size: usize = 0;
    var a_it = assets_dir.iterate();
    while (try a_it.next(io)) |entry| {
        const st = assets_dir.statFile(io, entry.name, .{}) catch continue;
        if (st.kind == .file) total_size += @intCast(st.size);
    }

    for (files) |f| {
        if (assets_dir.readFileAlloc(io, f.name, allocator, .limited(max_dist_total_bytes + 1))) |existing| {
            defer allocator.free(existing);
            if (!std.mem.eql(u8, existing, f.data)) {
                fail.setFmt(allocator, "Конфликт ресурса {s}", .{f.name});
                return error.ValidationFailed;
            }
        } else |err| switch (err) {
            error.FileNotFound => total_size += f.data.len,
            else => return err,
        }
    }

    if (!rollback and total_size > max_live_assets_bytes) {
        fail.set(allocator, "Ресурсы занимают более 64 МиБ, нужна архивная очистка");
        return error.ValidationFailed;
    }

    for (files) |f| {
        const exists = if (assets_dir.statFile(io, f.name, .{})) |_| true else |_| false;
        if (!exists) {
            try atomicWriteDir(assets_dir, io, f.name, f.data);
        }
    }

    const refs = try extractReferences(allocator, index, fail);
    defer freeStringSlice(allocator, refs);
    for (refs) |r| {
        const st = assets_dir.statFile(io, r, .{}) catch {
            fail.setFmt(allocator, "Нет ресурса для публикации {s}", .{r});
            return error.ValidationFailed;
        };
        if (st.kind != .file) {
            fail.setFmt(allocator, "Нет ресурса для публикации {s}", .{r});
            return error.ValidationFailed;
        }
    }

    const ver = versionHex(index);
    if (std.mem.eql(u8, old, index)) {
        try verifySite(allocator, io, cfg, web_dir, index, fail);
        return std.fmt.allocPrint(allocator, "Уже опубликована версия {s}", .{&ver});
    }

    var hist_ro = try allocator.alloc([]const u8, history.len);
    defer allocator.free(hist_ro);
    for (history, 0..) |h, idx| hist_ro[idx] = h;

    try saveState(allocator, io, root_dir, hist_ro, old);

    var inner_fail: Failure = .{};
    defer inner_fail.deinit(allocator);

    atomicWriteDir(web_dir, io, "index.html", index) catch |err| {
        const recovered = recoverState(allocator, io, root_dir, web_dir) catch null;
        if (recovered) |rec| freeStringSlice(allocator, rec);
        fail.setFmt(allocator, "Возвращён прежний интерфейс. Причина — {s}", .{@errorName(err)});
        return error.PublishFailed;
    };

    verifySite(allocator, io, cfg, web_dir, index, &inner_fail) catch |err| {
        const recovered = recoverState(allocator, io, root_dir, web_dir) catch null;
        if (recovered) |rec| freeStringSlice(allocator, rec);
        const reason = inner_fail.message orelse @errorName(err);
        fail.setFmt(allocator, "Возвращён прежний интерфейс. Причина — {s}", .{reason});
        return error.PublishFailed;
    };

    if (rollback) {
        const new_hist = if (hist_ro.len > 0) hist_ro[0 .. hist_ro.len - 1] else hist_ro;
        try saveState(allocator, io, root_dir, new_hist, null);
    } else {
        const start = if (hist_ro.len >= 4) hist_ro.len - 3 else 0;
        var next_hist = try allocator.alloc([]const u8, (hist_ro.len - start) + 1);
        defer allocator.free(next_hist);
        for (hist_ro[start..], 0..) |h, idx| next_hist[idx] = h;
        next_hist[next_hist.len - 1] = old;
        try saveState(allocator, io, root_dir, next_hist, null);
    }

    const verb = if (rollback) "Восстановлена" else "Опубликована";
    return std.fmt.allocPrint(allocator, "{s} версия {s}", .{ verb, &ver });
}

fn createTempJobDir(allocator: std.mem.Allocator, io: std.Io, tmp_path: []const u8) ![]u8 {
    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const job_name = try std.fmt.allocPrint(allocator, "job-{s}", .{&hex});
    defer allocator.free(job_name);

    var tmp_dir = try std.Io.Dir.cwd().openDir(io, tmp_path, .{});
    defer tmp_dir.close(io);
    try tmp_dir.createDirPath(io, job_name);

    return std.fs.path.join(allocator, &.{ tmp_path, job_name });
}

fn executeCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: *const Config,
    root_dir: std.Io.Dir,
    web_dir: std.Io.Dir,
    action: []const u8,
    fail: *Failure,
) ![]u8 {
    try prepareTmp(allocator, io, cfg, fail);

    const history = try recoverState(allocator, io, root_dir, web_dir);
    defer freeStringSlice(allocator, history);

    if (std.mem.eql(u8, action, "status")) {
        const live_index = try web_dir.readFileAlloc(io, "index.html", allocator, .limited(max_index_bytes + 1));
        defer allocator.free(live_index);
        const ver = versionHex(live_index);
        return std.fmt.allocPrint(allocator, "На сайте версия {s}. Доступно откатов — {d}.", .{ &ver, history.len });
    }

    if (std.mem.eql(u8, action, "rollback")) {
        if (history.len == 0) {
            fail.set(allocator, "Нет предыдущей версии");
            return error.ValidationFailed;
        }
        return publishBuild(allocator, io, cfg, root_dir, web_dir, history[history.len - 1], &.{}, history, true, fail);
    }

    if (!std.mem.eql(u8, action, "check") and !std.mem.eql(u8, action, "deploy")) {
        fail.set(allocator, "Неизвестная команда");
        return error.ValidationFailed;
    }

    const job_path = try createTempJobDir(allocator, io, cfg.tmp);
    defer {
        std.Io.Dir.cwd().deleteTree(io, job_path) catch {};
        allocator.free(job_path);
    }

    var built = try buildJob(allocator, io, cfg, root_dir, job_path, fail);
    defer built.deinit(allocator);

    if (std.mem.eql(u8, action, "check")) {
        const ver = versionHex(built.index);
        return std.fmt.allocPrint(allocator, "Сборка проверена, версия {s}. Сайт не изменён.", .{&ver});
    }

    return publishBuild(allocator, io, cfg, root_dir, web_dir, built.index, built.files, history, false, fail);
}

fn handleClient(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: *const Config,
    root_dir: std.Io.Dir,
    web_dir: std.Io.Dir,
    stream: std.Io.net.Stream,
) void {
    defer stream.close(io);
    setSocketTimeouts(stream.socket.handle, 2);

    var in_buf: [128]u8 = undefined;
    var s_reader = stream.reader(io, &in_buf);
    const r = &s_reader.interface;

    var cmd_buf: [17]u8 = undefined;
    var total_read: usize = 0;
    while (total_read < cmd_buf.len) {
        const slice = r.take(1) catch |err| switch (err) {
            error.EndOfStream => break,
            else => {
                _ = writeAllStream(stream, io, "ERR Ошибка чтения команды");
                return;
            },
        };
        cmd_buf[total_read] = slice[0];
        total_read += 1;
    }

    const raw_cmd = cmd_buf[0..total_read];
    const valid_cmd = std.mem.eql(u8, raw_cmd, "status\n") or
        std.mem.eql(u8, raw_cmd, "check\n") or
        std.mem.eql(u8, raw_cmd, "deploy\n") or
        std.mem.eql(u8, raw_cmd, "rollback\n");

    if (!valid_cmd) {
        _ = writeAllStream(stream, io, "ERR Допустимы только status, check, deploy, rollback");
        return;
    }

    const action = std.mem.trimEnd(u8, raw_cmd, "\r\n");
    var fail: Failure = .{};
    defer fail.deinit(allocator);

    const msg = executeCommand(allocator, io, cfg, root_dir, web_dir, action, &fail) catch |err| {
        const err_text = fail.message orelse @errorName(err);
        const clipped = err_text[0..@min(err_text.len, 1800)];
        const reply = std.fmt.allocPrint(allocator, "ERR {s}", .{clipped}) catch "ERR internal";
        defer if (!std.mem.eql(u8, reply, "ERR internal")) allocator.free(reply);
        _ = writeAllStream(stream, io, reply);
        return;
    };
    defer allocator.free(msg);

    const reply = std.fmt.allocPrint(allocator, "OK {s}", .{msg}) catch return;
    defer allocator.free(reply);
    _ = writeAllStream(stream, io, reply);
}

fn writeAllStream(stream: std.Io.net.Stream, io: std.Io, data: []const u8) bool {
    var out_buf: [2048]u8 = undefined;
    var s_writer = stream.writer(io, &out_buf);
    s_writer.interface.writeAll(data) catch return false;
    s_writer.interface.flush() catch return false;
    return true;
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    const argv = try init.minimal.args.toSlice(allocator);
    defer allocator.free(argv);

    const cli = parseConfig(allocator, argv, init.environ_map) catch |err| {
        std.log.err("zpub argument error: {s}", .{@errorName(err)});
        printUsage();
        return err;
    };

    var cfg = switch (cli) {
        .show_help => {
            printUsage();
            return;
        },
        .show_version => {
            std.debug.print("zpub {s}\n", .{version});
            return;
        },
        .run => |c| c,
    };
    defer cfg.deinit(allocator);

    installSignalHandlers();
    setUmask077();

    var fail: Failure = .{};
    defer fail.deinit(allocator);
    prepareTmp(allocator, io, &cfg, &fail) catch |err| {
        if (fail.message) |m| std.log.err("{s}", .{m});
        return err;
    };

    var root_dir = try std.Io.Dir.cwd().openDir(io, cfg.root, .{ .iterate = true });
    defer root_dir.close(io);
    var web_dir = try std.Io.Dir.cwd().openDir(io, cfg.web, .{ .iterate = true });
    defer web_dir.close(io);

    // Exclusive non-blocking flock on <root>/lock
    const lock_file = try root_dir.createFile(io, "lock", .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
    });
    defer lock_file.close(io);

    const initial_hist = try recoverState(allocator, io, root_dir, web_dir);
    freeStringSlice(allocator, initial_hist);

    const sock_path = try std.fs.path.join(allocator, &.{ cfg.root, "site.sock" });
    defer allocator.free(sock_path);

    root_dir.deleteFile(io, "site.sock") catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };

    const addr = try std.Io.net.UnixAddress.init(sock_path);
    var server = try addr.listen(io, .{ .kernel_backlog = 2 });
    defer {
        server.deinit(io);
        root_dir.deleteFile(io, "site.sock") catch {};
    }

    try root_dir.setFilePermissions(io, "site.sock", .fromMode(0o600), .{});

    std.log.info("zpub listening on unix://{s}", .{sock_path});

    while (!shutdown_requested.load(.acquire)) {
        const stream = server.accept(io) catch |err| switch (err) {
            error.Canceled => break,
            error.ConnectionAborted => continue,
            else => {
                if (shutdown_requested.load(.acquire)) break;
                return err;
            },
        };
        if (shutdown_requested.load(.acquire)) {
            stream.close(io);
            break;
        }
        handleClient(allocator, io, &cfg, root_dir, web_dir, stream);
    }
}

// ============================================================================
// Unit Tests
// ============================================================================

test "isValidSourceName validates filename pattern and extensions" {
    try std.testing.expect(isValidSourceName("main.tsx"));
    try std.testing.expect(isValidSourceName("gull.svg"));
    try std.testing.expect(isValidSourceName("App_1-2.ts"));
    try std.testing.expect(isValidSourceName("bg-hero.webp"));
    try std.testing.expect(isValidSourceName("photo.jpg"));
    try std.testing.expect(isValidSourceName("icon.png"));
    try std.testing.expect(isValidSourceName("theme.css"));

    try std.testing.expect(!isValidSourceName(".hidden.ts"));
    try std.testing.expect(!isValidSourceName("-dash.ts"));
    try std.testing.expect(!isValidSourceName("a.b.ts"));
    try std.testing.expect(!isValidSourceName("dir/main.tsx"));
    try std.testing.expect(!isValidSourceName("main.js"));
    try std.testing.expect(!isValidSourceName("main.html"));
}

test "isValidAssetName validates hashed bundle asset names" {
    try std.testing.expect(isValidAssetName("index-AbCdEf12.js"));
    try std.testing.expect(isValidAssetName("main-style-0123456789ab.css"));
    try std.testing.expect(isValidAssetName("onest-latin-ext-12345678.woff2"));
    try std.testing.expect(isValidAssetName("gull-a1b2c3d4.svg"));

    try std.testing.expect(!isValidAssetName("index-short.js")); // hash < 8
    try std.testing.expect(!isValidAssetName("nohash.js"));
    try std.testing.expect(!isValidAssetName("index-AbCdEf12.html"));
    try std.testing.expect(!isValidAssetName("index-AbCdEf12.map"));
}

test "checkSource validates SVG tags, XML directives, and forbidden attributes" {
    const alloc = std.testing.allocator;
    var fail: Failure = .{};
    defer fail.deinit(alloc);

    const good_svg =
        \\<!-- gull icon -->
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">
        \\  <defs><linearGradient id="g"><stop offset="0%"/></linearGradient></defs>
        \\  <g><path d="M0 0h24v24H0z"/></g>
        \\</svg>
    ;
    try checkSource(alloc, "gull.svg", good_svg, &fail);

    const bad_doctype = "<!DOCTYPE svg><svg><path d='M0 0'/></svg>";
    try std.testing.expectError(error.ValidationFailed, checkSource(alloc, "a.svg", bad_doctype, &fail));
    try std.testing.expectEqualStrings("Нужен простой SVG без XML-директив", fail.message.?);

    const bad_pi = "<?xml version=\"1.0\"?><svg/>";
    try std.testing.expectError(error.ValidationFailed, checkSource(alloc, "a.svg", bad_pi, &fail));
    try std.testing.expectEqualStrings("Нужен простой SVG без XML-директив", fail.message.?);

    const bad_script = "<svg><script>alert(1)</script></svg>";
    try std.testing.expectError(error.ValidationFailed, checkSource(alloc, "a.svg", bad_script, &fail));
    try std.testing.expectEqualStrings("Неподдерживаемый элемент SVG в a.svg", fail.message.?);

    const bad_onclick = "<svg><rect onclick=\"evil()\"/></svg>";
    try std.testing.expectError(error.ValidationFailed, checkSource(alloc, "a.svg", bad_onclick, &fail));
    try std.testing.expectEqualStrings("Ссылки и события SVG запрещены", fail.message.?);

    const bad_href = "<svg><path xlink:href=\"#x\"/></svg>";
    try std.testing.expectError(error.ValidationFailed, checkSource(alloc, "a.svg", bad_href, &fail));
    try std.testing.expectEqualStrings("Ссылки и события SVG запрещены", fail.message.?);
}

test "checkSource validates CSS @import, backslashes, and url() allowlist" {
    const alloc = std.testing.allocator;
    var fail: Failure = .{};
    defer fail.deinit(alloc);

    const good_css =
        \\@font-face { src: url("@fontsource-variable/onest/files/onest-latin-wght-normal.woff2"); }
        \\.hero { background: url('./gull.svg'); }
        \\.bg { background: url(bg-1.webp); }
    ;
    try checkSource(alloc, "app.css", good_css, &fail);

    try std.testing.expectError(error.ValidationFailed, checkSource(alloc, "a.css", "@import 'x.css';", &fail));
    try std.testing.expectEqualStrings("CSS без @import и экранирования", fail.message.?);

    try std.testing.expectError(error.ValidationFailed, checkSource(alloc, "a.css", ".x { content: '\\00'; }", &fail));
    try std.testing.expectEqualStrings("CSS без @import и экранирования", fail.message.?);

    try std.testing.expectError(error.ValidationFailed, checkSource(alloc, "a.css", ".x { background: url('https://evil.example/x.png'); }", &fail));
    try std.testing.expectEqualStrings("Недопустимый путь в CSS", fail.message.?);
}

test "checkSource validates TS/TSX static imports and rejects dynamic/meta/reference" {
    const alloc = std.testing.allocator;
    var fail: Failure = .{};
    defer fail.deinit(alloc);

    const good_ts =
        \\import React from 'react';
        \\import { Gull } from './gull';
        \\export const x = 1;
    ;
    try checkSource(alloc, "main.tsx", good_ts, &fail);

    try std.testing.expectError(error.ValidationFailed, checkSource(alloc, "main.tsx", "console.log(import.meta.url);", &fail));
    try std.testing.expectEqualStrings("Используйте статические импорты из src в main.tsx", fail.message.?);

    try std.testing.expectError(error.ValidationFailed, checkSource(alloc, "main.tsx", "const w = new Worker('a.js');", &fail));
    try std.testing.expectError(error.ValidationFailed, checkSource(alloc, "main.tsx", "const m = import('./lazy');", &fail));
    try std.testing.expectError(error.ValidationFailed, checkSource(alloc, "main.tsx", "/// <reference path=\"x.d.ts\" />", &fail));
}

test "checkSource validates PNG, JPEG, and WebP magic bytes" {
    const alloc = std.testing.allocator;
    var fail: Failure = .{};
    defer fail.deinit(alloc);

    try checkSource(alloc, "a.png", "\x89PNG\r\n\x1a\nxxxx", &fail);
    try std.testing.expectError(error.ValidationFailed, checkSource(alloc, "a.png", "notpng", &fail));

    try checkSource(alloc, "a.jpg", "\xff\xd8\xff\xe0xxxx", &fail);
    try std.testing.expectError(error.ValidationFailed, checkSource(alloc, "a.jpg", "notjpg", &fail));

    try checkSource(alloc, "a.webp", "RIFF\x10\x00\x00\x00WEBPVP8 ", &fail);
    try std.testing.expectError(error.ValidationFailed, checkSource(alloc, "a.webp", "RIFF\x10\x00\x00\x00WAVE", &fail));
}

test "extractReferences parses asset references and enforces limits" {
    const alloc = std.testing.allocator;
    var fail: Failure = .{};
    defer fail.deinit(alloc);

    const html =
        \\<!doctype html><html><head>
        \\<link rel="stylesheet" href="./assets/main-12345678.css">
        \\<script type="module" src="./assets/index-abcdef12.js"></script>
        \\</head><body></body></html>
    ;
    const refs = try extractReferences(alloc, html, &fail);
    defer freeStringSlice(alloc, refs);
    try std.testing.expectEqual(@as(usize, 2), refs.len);
    try std.testing.expectEqualStrings("main-12345678.css", refs[0]);
    try std.testing.expectEqualStrings("index-abcdef12.js", refs[1]);

    try std.testing.expectError(error.ValidationFailed, extractReferences(alloc, "<html><link rel=\"stylesheet\" href=\"./assets/main-12345678.css\"></html>", &fail));
    try std.testing.expectError(error.ValidationFailed, extractReferences(alloc, "<script src=\"./assets/bad.js\"></script>", &fail));
}

test "state.json serialization and crash recovery restores pending index" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "root");
    try tmp.dir.createDirPath(io, "web");
    var root_dir = try tmp.dir.openDir(io, "root", .{});
    defer root_dir.close(io);
    var web_dir = try tmp.dir.openDir(io, "web", .{});
    defer web_dir.close(io);

    try web_dir.writeFile(io, .{ .sub_path = "index.html", .data = "broken" });

    const hist = [_][]const u8{ "v1", "v2" };
    try saveState(alloc, io, root_dir, &hist, "restored-old");

    const recovered_hist = try recoverState(alloc, io, root_dir, web_dir);
    defer freeStringSlice(alloc, recovered_hist);

    try std.testing.expectEqual(@as(usize, 2), recovered_hist.len);
    try std.testing.expectEqualStrings("v1", recovered_hist[0]);
    try std.testing.expectEqualStrings("v2", recovered_hist[1]);

    const live_after = try web_dir.readFileAlloc(io, "index.html", alloc, .limited(1024));
    defer alloc.free(live_after);
    try std.testing.expectEqualStrings("restored-old", live_after);

    const state_raw = try root_dir.readFileAlloc(io, "state.json", alloc, .limited(1024));
    defer alloc.free(state_raw);
    var parsed = try parseStateJson(alloc, state_raw);
    defer parsed.deinit();
    try std.testing.expect(parsed.value.pending == null);
}

test "verifySite probes GET healthz, GET index, POST api, and GET assets without panicking" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const index_html =
        \\<!doctype html><html><head>
        \\<script type="module" src="./assets/index-abcdef12.js"></script>
        \\</head><body>ok</body></html>
    ;
    const asset_js = "console.log('ok');";

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "web/assets");
    var web_dir = try tmp.dir.openDir(io, "web", .{});
    defer web_dir.close(io);
    try web_dir.writeFile(io, .{ .sub_path = "assets/index-abcdef12.js", .data = asset_js });

    const listen_addr: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const ServerCtx = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        index_body: []const u8,
        asset_body: []const u8,
    };
    var ctx: ServerCtx = .{
        .srv = &server,
        .io = io,
        .index_body = index_html,
        .asset_body = asset_js,
    };

    const server_thread = try std.Thread.spawn(.{}, struct {
        fn run(c: *ServerCtx) void {
            for (0..4) |_| {
                const stream = c.srv.accept(c.io) catch return;
                defer stream.close(c.io);
                var rbuf: [4096]u8 = undefined;
                var wbuf: [4096]u8 = undefined;
                var sr = stream.reader(c.io, &rbuf);
                var sw = stream.writer(c.io, &wbuf);
                var hs = std.http.Server.init(&sr.interface, &sw.interface);
                var req = hs.receiveHead() catch return;
                if (req.head.method == .GET and std.mem.eql(u8, req.head.target, "/healthz")) {
                    req.respond("", .{ .status = .no_content, .keep_alive = false }) catch return;
                } else if (req.head.method == .GET and std.mem.eql(u8, req.head.target, "/app/")) {
                    req.respond(c.index_body, .{ .status = .ok, .keep_alive = false }) catch return;
                } else if (req.head.method == .POST and std.mem.eql(u8, req.head.target, "/app/api")) {
                    req.respond("{\"error\":\"unauthorized\"}", .{ .status = .unauthorized, .keep_alive = false }) catch return;
                } else if (req.head.method == .GET and std.mem.eql(u8, req.head.target, "/app/assets/index-abcdef12.js")) {
                    req.respond(c.asset_body, .{ .status = .ok, .keep_alive = false }) catch return;
                } else {
                    req.respond("not found", .{ .status = .not_found, .keep_alive = false }) catch return;
                }
            }
        }
    }.run, .{&ctx});
    defer server_thread.join();

    const health_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/healthz", .{port});
    defer alloc.free(health_url);
    const public_base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/app", .{port});
    defer alloc.free(public_base);

    const cfg: Config = .{
        .health_url = health_url,
        .public_base = public_base,
    };
    var fail: Failure = .{};
    defer fail.deinit(alloc);

    try verifySite(alloc, io, &cfg, web_dir, index_html, &fail);
}
