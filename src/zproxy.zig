const std = @import("std");
const builtin = @import("builtin");

pub const version = "0.1.0";

const max_head_bytes: usize = 64 * 1024;
const max_body_bytes: usize = 64 * 1024 * 1024;
const upstream_timeout_sec: i64 = 30;
const client_timeout_sec: i64 = 30;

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

pub const HostPort = struct {
    host: []const u8,
    port: u16,
};

pub fn parseHostPort(raw: []const u8) !HostPort {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return error.InvalidHostPort;

    if (s[0] == '[') {
        const close_bracket = std.mem.indexOfScalar(u8, s, ']') orelse return error.InvalidHostPort;
        const host = s[1..close_bracket];
        if (host.len == 0) return error.InvalidHostPort;
        if (close_bracket + 1 >= s.len or s[close_bracket + 1] != ':') return error.InvalidHostPort;
        const port_str = s[close_bracket + 2 ..];
        const port = std.fmt.parseInt(u16, port_str, 10) catch return error.InvalidHostPort;
        if (port == 0) return error.InvalidHostPort;
        return .{ .host = host, .port = port };
    }

    const colon = std.mem.lastIndexOfScalar(u8, s, ':') orelse return error.InvalidHostPort;
    const host = s[0..colon];
    const port_str = s[colon + 1 ..];
    if (host.len == 0 or port_str.len == 0) return error.InvalidHostPort;
    const port = std.fmt.parseInt(u16, port_str, 10) catch return error.InvalidHostPort;
    if (port == 0) return error.InvalidHostPort;
    return .{ .host = host, .port = port };
}

pub const Config = struct {
    listen_host: []const u8 = "0.0.0.0",
    listen_port: u16 = 8080,
    web_root: []const u8 = ".",
    upstream_host: []const u8 = "127.0.0.1",
    upstream_port: u16 = 8081,
    proxy_paths: [][]const u8 = &.{},
    owned_strings: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
        if (self.proxy_paths.len > 0) allocator.free(self.proxy_paths);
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

    fn setProxyPathsCsv(self: *Config, allocator: std.mem.Allocator, csv: []const u8) !void {
        var list: std.ArrayList([]const u8) = .empty;
        errdefer list.deinit(allocator);

        var it = std.mem.splitScalar(u8, csv, ',');
        while (it.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " \t\r\n");
            if (trimmed.len == 0) continue;
            try list.append(allocator, try self.dupeOwned(allocator, trimmed));
        }
        if (self.proxy_paths.len > 0) allocator.free(self.proxy_paths);
        self.proxy_paths = try list.toOwnedSlice(allocator);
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

    var proxy_paths_csv: []const u8 = "/api,/healthz";

    if (env.get("ZPROXY_LISTEN")) |v| {
        const hp = try parseHostPort(v);
        cfg.listen_host = try cfg.dupeOwned(allocator, hp.host);
        cfg.listen_port = hp.port;
    }
    if (env.get("ZPROXY_WEB_ROOT")) |v| {
        const trimmed = std.mem.trim(u8, v, " \t\r\n");
        if (trimmed.len > 0) cfg.web_root = try cfg.dupeOwned(allocator, trimmed);
    }
    if (env.get("ZPROXY_UPSTREAM")) |v| {
        const hp = try parseHostPort(v);
        cfg.upstream_host = try cfg.dupeOwned(allocator, hp.host);
        cfg.upstream_port = hp.port;
    }
    if (env.get("ZPROXY_PROXY_PATHS")) |v| {
        proxy_paths_csv = v;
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
        } else if (std.mem.eql(u8, arg, "--listen")) {
            i += 1;
            if (i >= argv.len) return error.MissingArgument;
            const hp = try parseHostPort(argv[i]);
            cfg.listen_host = try cfg.dupeOwned(allocator, hp.host);
            cfg.listen_port = hp.port;
        } else if (std.mem.eql(u8, arg, "--web-root")) {
            i += 1;
            if (i >= argv.len) return error.MissingArgument;
            const trimmed = std.mem.trim(u8, argv[i], " \t\r\n");
            if (trimmed.len == 0) return error.InvalidArgument;
            cfg.web_root = try cfg.dupeOwned(allocator, trimmed);
        } else if (std.mem.eql(u8, arg, "--upstream")) {
            i += 1;
            if (i >= argv.len) return error.MissingArgument;
            const hp = try parseHostPort(argv[i]);
            cfg.upstream_host = try cfg.dupeOwned(allocator, hp.host);
            cfg.upstream_port = hp.port;
        } else if (std.mem.eql(u8, arg, "--proxy-paths")) {
            i += 1;
            if (i >= argv.len) return error.MissingArgument;
            proxy_paths_csv = argv[i];
        } else {
            return error.UnknownFlag;
        }
    }

    try cfg.setProxyPathsCsv(allocator, proxy_paths_csv);
    return .{ .run = cfg };
}

fn printUsage() void {
    std.debug.print(
        \\zproxy {s} - static HTTP/1.1 server & reverse proxy
        \\
        \\Usage:
        \\  zproxy [options]
        \\
        \\Options:
        \\  --listen <host:port>    Listen address (env: ZPROXY_LISTEN, default: 0.0.0.0:8080)
        \\  --web-root <dir>        Static files root (env: ZPROXY_WEB_ROOT, default: .)
        \\  --upstream <host:port>  Upstream API host:port (env: ZPROXY_UPSTREAM, default: 127.0.0.1:8081)
        \\  --proxy-paths <csv>     Exact paths to proxy (env: ZPROXY_PROXY_PATHS, default: /api,/healthz)
        \\  -h, --help              Show this help message
        \\  -v, --version           Show version
        \\
    , .{version});
}

pub fn extractRequestPath(raw_target: []const u8) []const u8 {
    var end = raw_target.len;
    if (std.mem.indexOfScalar(u8, raw_target, '?')) |q| end = @min(end, q);
    if (std.mem.indexOfScalar(u8, raw_target, '#')) |h| end = @min(end, h);
    return raw_target[0..end];
}

pub fn matchProxyPath(raw_target: []const u8, proxy_paths: []const []const u8) bool {
    const path = extractRequestPath(raw_target);
    for (proxy_paths) |p| {
        if (std.mem.eql(u8, path, p)) return true;
    }
    return false;
}

fn hexDigit(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

pub const SanitizeError = error{
    TraversalDetected,
    NullByteDetected,
    OutOfMemory,
};

/// Decodes `%XX` sequences in the request path, rejects null bytes, backslashes,
/// and `..` segments, and returns a normalized relative path (`""` for root).
pub fn sanitizeRequestPath(allocator: std.mem.Allocator, raw_target: []const u8) SanitizeError![]u8 {
    const raw_path = extractRequestPath(raw_target);
    if (std.mem.indexOfScalar(u8, raw_path, 0) != null) return error.NullByteDetected;

    var decoded: std.ArrayList(u8) = .empty;
    defer decoded.deinit(allocator);

    var i: usize = 0;
    while (i < raw_path.len) {
        if (raw_path[i] == '%' and i + 2 < raw_path.len) {
            if (hexDigit(raw_path[i + 1])) |hi| {
                if (hexDigit(raw_path[i + 2])) |lo| {
                    const byte = (hi << 4) | lo;
                    if (byte == 0) return error.NullByteDetected;
                    try decoded.append(allocator, byte);
                    i += 3;
                    continue;
                }
            }
        }
        if (raw_path[i] == 0) return error.NullByteDetected;
        try decoded.append(allocator, raw_path[i]);
        i += 1;
    }

    if (std.mem.indexOfScalar(u8, decoded.items, '\\') != null) {
        return error.TraversalDetected;
    }

    var segments: std.ArrayList([]const u8) = .empty;
    defer segments.deinit(allocator);

    var it = std.mem.splitScalar(u8, decoded.items, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) return error.TraversalDetected;
        try segments.append(allocator, seg);
    }

    if (segments.items.len == 0) return allocator.dupe(u8, "");

    return std.mem.join(allocator, "/", segments.items);
}

pub fn mimeType(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".html")) return "text/html; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".js")) return "application/javascript; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".mjs")) return "application/javascript; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".css")) return "text/css; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".json")) return "application/json; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".svg")) return "image/svg+xml";
    if (std.ascii.eqlIgnoreCase(ext, ".png")) return "image/png";
    if (std.ascii.eqlIgnoreCase(ext, ".jpg")) return "image/jpeg";
    if (std.ascii.eqlIgnoreCase(ext, ".jpeg")) return "image/jpeg";
    if (std.ascii.eqlIgnoreCase(ext, ".webp")) return "image/webp";
    if (std.ascii.eqlIgnoreCase(ext, ".gif")) return "image/gif";
    if (std.ascii.eqlIgnoreCase(ext, ".ico")) return "image/x-icon";
    if (std.ascii.eqlIgnoreCase(ext, ".woff2")) return "font/woff2";
    if (std.ascii.eqlIgnoreCase(ext, ".woff")) return "font/woff";
    if (std.ascii.eqlIgnoreCase(ext, ".txt")) return "text/plain; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".map")) return "application/json";
    return "application/octet-stream";
}

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const ParsedRequestHead = struct {
    method: []const u8,
    target: []const u8,
    version: []const u8,
    headers: []Header,
    content_length: ?usize,
    chunked: bool,

    pub fn deinit(self: *ParsedRequestHead, allocator: std.mem.Allocator) void {
        allocator.free(self.headers);
        self.* = undefined;
    }
};

pub fn parseRequestHead(allocator: std.mem.Allocator, raw_head: []const u8) !ParsedRequestHead {
    var lines = std.mem.splitScalar(u8, raw_head, '\n');
    const req_line_raw = lines.next() orelse return error.InvalidRequest;
    const req_line = std.mem.trimEnd(u8, req_line_raw, "\r");
    if (req_line.len == 0) return error.InvalidRequest;

    var parts = std.mem.tokenizeScalar(u8, req_line, ' ');
    const method = parts.next() orelse return error.InvalidRequest;
    const target = parts.next() orelse return error.InvalidRequest;
    const http_version = parts.next() orelse return error.InvalidRequest;
    if (parts.next() != null) return error.InvalidRequest;
    if (!std.mem.startsWith(u8, http_version, "HTTP/1.")) return error.InvalidRequest;

    var headers: std.ArrayList(Header) = .empty;
    errdefer headers.deinit(allocator);

    var content_length: ?usize = null;
    var chunked = false;

    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidRequest;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (name.len == 0) return error.InvalidRequest;

        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            content_length = std.fmt.parseInt(usize, value, 10) catch return error.InvalidContentLength;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (asciiContainsIgnoreCase(value, "chunked")) {
                chunked = true;
            }
        }
        try headers.append(allocator, .{ .name = name, .value = value });
    }

    return .{
        .method = method,
        .target = target,
        .version = http_version,
        .headers = try headers.toOwnedSlice(allocator),
        .content_length = content_length,
        .chunked = chunked,
    };
}

pub const ParsedResponseHead = struct {
    status: u16,
    reason: []const u8,
    headers: []Header,
    content_length: ?usize,
    chunked: bool,

    pub fn deinit(self: *ParsedResponseHead, allocator: std.mem.Allocator) void {
        allocator.free(self.headers);
        self.* = undefined;
    }
};

pub fn parseResponseHead(allocator: std.mem.Allocator, raw_head: []const u8) !ParsedResponseHead {
    var lines = std.mem.splitScalar(u8, raw_head, '\n');
    const status_line_raw = lines.next() orelse return error.InvalidResponse;
    const status_line = std.mem.trimEnd(u8, status_line_raw, "\r");
    if (!std.mem.startsWith(u8, status_line, "HTTP/1.")) return error.InvalidResponse;

    const sp1 = std.mem.indexOfScalar(u8, status_line, ' ') orelse return error.InvalidResponse;
    const after_ver = std.mem.trimStart(u8, status_line[sp1 + 1 ..], " ");
    const sp2 = std.mem.indexOfScalar(u8, after_ver, ' ');
    const code_str = if (sp2) |idx| after_ver[0..idx] else after_ver;
    const reason = if (sp2) |idx| std.mem.trimStart(u8, after_ver[idx + 1 ..], " ") else "";
    const status = std.fmt.parseInt(u16, code_str, 10) catch return error.InvalidResponse;

    var headers: std.ArrayList(Header) = .empty;
    errdefer headers.deinit(allocator);

    var content_length: ?usize = null;
    var chunked = false;

    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (name.len == 0) continue;

        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            content_length = std.fmt.parseInt(usize, value, 10) catch null;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (asciiContainsIgnoreCase(value, "chunked")) {
                chunked = true;
            }
        }
        try headers.append(allocator, .{ .name = name, .value = value });
    }

    return .{
        .status = status,
        .reason = reason,
        .headers = try headers.toOwnedSlice(allocator),
        .content_length = content_length,
        .chunked = chunked,
    };
}

fn asciiContainsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn setSocketTimeouts(fd: std.posix.socket_t, seconds: i64) void {
    const tv: std.posix.timeval = .{
        .sec = @intCast(seconds),
        .usec = 0,
    };
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&tv)) catch {};
}

fn readHeadBytes(allocator: std.mem.Allocator, reader: *std.Io.Reader) !?[]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);

    while (buf.items.len < max_head_bytes) {
        const line = reader.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => {
                if (buf.items.len == 0) {
                    buf.deinit(allocator);
                    return null;
                }
                return try buf.toOwnedSlice(allocator);
            },
            else => return err,
        };
        if (buf.items.len + line.len > max_head_bytes) return error.HeadTooLarge;
        try buf.appendSlice(allocator, line);
        if (std.mem.eql(u8, line, "\r\n") or std.mem.eql(u8, line, "\n")) {
            return try buf.toOwnedSlice(allocator);
        }
    }
    return error.HeadTooLarge;
}

fn readChunkedBody(allocator: std.mem.Allocator, reader: *std.Io.Reader) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    while (true) {
        const size_line_raw = (try reader.takeDelimiter('\n')) orelse return error.UnexpectedEof;
        const size_line = std.mem.trim(u8, std.mem.trimEnd(u8, size_line_raw, "\r"), " \t");
        const semi = std.mem.indexOfScalar(u8, size_line, ';') orelse size_line.len;
        const hex_len = std.mem.trim(u8, size_line[0..semi], " \t");
        const chunk_len = std.fmt.parseInt(usize, hex_len, 16) catch return error.InvalidChunkSize;

        if (chunk_len == 0) {
            // Drain optional trailer lines until empty line.
            while (true) {
                const tr_raw = (try reader.takeDelimiter('\n')) orelse break;
                const tr = std.mem.trimEnd(u8, tr_raw, "\r");
                if (tr.len == 0) break;
            }
            break;
        }

        if (out.items.len + chunk_len > max_body_bytes) return error.PayloadTooLarge;
        const old_len = out.items.len;
        try out.resize(allocator, old_len + chunk_len);
        try reader.readSliceAll(out.items[old_len..]);

        // Consume trailing CRLF after chunk data.
        const crlf = (try reader.takeDelimiter('\n')) orelse return error.UnexpectedEof;
        _ = crlf;
    }

    return out.toOwnedSlice(allocator);
}

fn readFixedOrEof(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    content_length: ?usize,
) ![]u8 {
    if (content_length) |len| {
        if (len > max_body_bytes) return error.PayloadTooLarge;
        if (len == 0) return allocator.dupe(u8, "");
        const buf = try allocator.alloc(u8, len);
        errdefer allocator.free(buf);
        try reader.readSliceAll(buf);
        return buf;
    }
    return reader.allocRemaining(allocator, .limited(max_body_bytes));
}

fn sendSimpleResponse(
    writer: *std.Io.Writer,
    status: u16,
    reason: []const u8,
    content_type: []const u8,
    body: []const u8,
    send_body: bool,
) void {
    writer.print(
        "HTTP/1.1 {d} {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{ status, reason, content_type, body.len },
    ) catch return;
    if (send_body and body.len > 0) {
        writer.writeAll(body) catch return;
    }
    writer.flush() catch {};
}

fn isFilteredRequestHeader(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "host") or
        std.ascii.eqlIgnoreCase(name, "connection") or
        std.ascii.eqlIgnoreCase(name, "transfer-encoding") or
        std.ascii.eqlIgnoreCase(name, "content-length");
}

fn isFilteredResponseHeader(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "transfer-encoding") or
        std.ascii.eqlIgnoreCase(name, "connection") or
        std.ascii.eqlIgnoreCase(name, "content-length");
}

const ServerContext = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: Config,
    web_root_dir: std.Io.Dir,
    web_root_real: []u8,
};

fn proxyToUpstream(
    ctx: *ServerContext,
    allocator: std.mem.Allocator,
    client_writer: *std.Io.Writer,
    req: ParsedRequestHead,
    req_body: []const u8,
) void {
    const addr = std.Io.net.IpAddress.resolve(ctx.io, ctx.cfg.upstream_host, ctx.cfg.upstream_port) catch {
        sendSimpleResponse(client_writer, 502, "Bad Gateway", "text/plain; charset=utf-8", "Bad Gateway\n", !std.ascii.eqlIgnoreCase(req.method, "HEAD"));
        return;
    };
    var up_stream = addr.connect(ctx.io, .{ .mode = .stream }) catch {
        sendSimpleResponse(client_writer, 502, "Bad Gateway", "text/plain; charset=utf-8", "Bad Gateway\n", !std.ascii.eqlIgnoreCase(req.method, "HEAD"));
        return;
    };
    defer up_stream.close(ctx.io);

    setSocketTimeouts(up_stream.socket.handle, upstream_timeout_sec);

    var up_in_buf: [16384]u8 = undefined;
    var up_out_buf: [16384]u8 = undefined;
    var up_reader = up_stream.reader(ctx.io, &up_in_buf);
    var up_writer = up_stream.writer(ctx.io, &up_out_buf);
    const ur = &up_reader.interface;
    const uw = &up_writer.interface;

    // Forward request line & filtered headers
    uw.print("{s} {s} HTTP/1.1\r\nHost: {s}:{d}\r\nConnection: close\r\n", .{
        req.method,
        req.target,
        ctx.cfg.upstream_host,
        ctx.cfg.upstream_port,
    }) catch {
        sendSimpleResponse(client_writer, 502, "Bad Gateway", "text/plain; charset=utf-8", "Bad Gateway\n", !std.ascii.eqlIgnoreCase(req.method, "HEAD"));
        return;
    };
    for (req.headers) |h| {
        if (isFilteredRequestHeader(h.name)) continue;
        uw.print("{s}: {s}\r\n", .{ h.name, h.value }) catch return;
    }
    if (req_body.len > 0 or std.ascii.eqlIgnoreCase(req.method, "POST")) {
        uw.print("Content-Length: {d}\r\n", .{req_body.len}) catch return;
    }
    uw.writeAll("\r\n") catch return;
    if (req_body.len > 0) {
        uw.writeAll(req_body) catch return;
    }
    uw.flush() catch {
        sendSimpleResponse(client_writer, 502, "Bad Gateway", "text/plain; charset=utf-8", "Bad Gateway\n", !std.ascii.eqlIgnoreCase(req.method, "HEAD"));
        return;
    };

    const up_head_raw = (readHeadBytes(allocator, ur) catch {
        sendSimpleResponse(client_writer, 502, "Bad Gateway", "text/plain; charset=utf-8", "Bad Gateway\n", !std.ascii.eqlIgnoreCase(req.method, "HEAD"));
        return;
    }) orelse {
        sendSimpleResponse(client_writer, 502, "Bad Gateway", "text/plain; charset=utf-8", "Bad Gateway\n", !std.ascii.eqlIgnoreCase(req.method, "HEAD"));
        return;
    };
    defer allocator.free(up_head_raw);

    var resp = parseResponseHead(allocator, up_head_raw) catch {
        sendSimpleResponse(client_writer, 502, "Bad Gateway", "text/plain; charset=utf-8", "Bad Gateway\n", !std.ascii.eqlIgnoreCase(req.method, "HEAD"));
        return;
    };
    defer resp.deinit(allocator);

    const is_head = std.ascii.eqlIgnoreCase(req.method, "HEAD");
    const no_body_status = resp.status < 200 or resp.status == 204 or resp.status == 304;

    var resp_body: []u8 = &.{};
    defer if (resp_body.len > 0) allocator.free(resp_body);

    if (!is_head and !no_body_status) {
        if (resp.chunked) {
            resp_body = readChunkedBody(allocator, ur) catch {
                sendSimpleResponse(client_writer, 502, "Bad Gateway", "text/plain; charset=utf-8", "Bad Gateway\n", true);
                return;
            };
        } else {
            resp_body = readFixedOrEof(allocator, ur, resp.content_length) catch {
                sendSimpleResponse(client_writer, 502, "Bad Gateway", "text/plain; charset=utf-8", "Bad Gateway\n", true);
                return;
            };
        }
    }

    const reason = if (resp.reason.len > 0) resp.reason else "OK";
    client_writer.print("HTTP/1.1 {d} {s}\r\n", .{ resp.status, reason }) catch return;
    for (resp.headers) |h| {
        if (isFilteredResponseHeader(h.name)) continue;
        client_writer.print("{s}: {s}\r\n", .{ h.name, h.value }) catch return;
    }
    const content_len: usize = if (is_head and resp.content_length != null)
        resp.content_length.?
    else
        resp_body.len;
    client_writer.print("Content-Length: {d}\r\nConnection: close\r\n\r\n", .{content_len}) catch return;
    if (!is_head and resp_body.len > 0) {
        client_writer.writeAll(resp_body) catch return;
    }
    client_writer.flush() catch {};
}

fn isWithinRoot(real_root: []const u8, real_target: []const u8) bool {
    if (std.mem.eql(u8, real_root, "/")) return std.mem.startsWith(u8, real_target, "/");
    if (std.mem.eql(u8, real_target, real_root)) return true;
    if (!std.mem.startsWith(u8, real_target, real_root)) return false;
    return real_target.len > real_root.len and real_target[real_root.len] == '/';
}

fn serveStatic(
    ctx: *ServerContext,
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    raw_target: []const u8,
    is_head: bool,
) void {
    const rel_path = sanitizeRequestPath(allocator, raw_target) catch |err| switch (err) {
        error.NullByteDetected, error.TraversalDetected => {
            sendSimpleResponse(writer, 403, "Forbidden", "text/plain; charset=utf-8", "Forbidden\n", !is_head);
            return;
        },
        error.OutOfMemory => {
            sendSimpleResponse(writer, 500, "Internal Server Error", "text/plain; charset=utf-8", "Internal Server Error\n", !is_head);
            return;
        },
    };
    defer allocator.free(rel_path);

    var target_rel_owned: ?[]u8 = null;
    defer if (target_rel_owned) |p| allocator.free(p);

    const target_rel: []const u8 = blk: {
        if (rel_path.len == 0) {
            break :blk "index.html";
        }
        const st = ctx.web_root_dir.statFile(ctx.io, rel_path, .{}) catch {
            sendSimpleResponse(writer, 404, "Not Found", "text/plain; charset=utf-8", "Not Found\n", !is_head);
            return;
        };
        if (st.kind == .directory) {
            target_rel_owned = std.fmt.allocPrint(allocator, "{s}/index.html", .{rel_path}) catch return;
            break :blk target_rel_owned.?;
        }
        if (st.kind != .file) {
            sendSimpleResponse(writer, 404, "Not Found", "text/plain; charset=utf-8", "Not Found\n", !is_head);
            return;
        }
        break :blk rel_path;
    };

    const real_target = ctx.web_root_dir.realPathFileAlloc(ctx.io, target_rel, allocator) catch {
        sendSimpleResponse(writer, 404, "Not Found", "text/plain; charset=utf-8", "Not Found\n", !is_head);
        return;
    };
    defer allocator.free(real_target);

    if (!isWithinRoot(ctx.web_root_real, real_target)) {
        sendSimpleResponse(writer, 403, "Forbidden", "text/plain; charset=utf-8", "Forbidden\n", !is_head);
        return;
    }

    const file = ctx.web_root_dir.openFile(ctx.io, target_rel, .{ .mode = .read_only, .allow_directory = false }) catch {
        sendSimpleResponse(writer, 404, "Not Found", "text/plain; charset=utf-8", "Not Found\n", !is_head);
        return;
    };
    defer file.close(ctx.io);

    const st = file.stat(ctx.io) catch {
        sendSimpleResponse(writer, 500, "Internal Server Error", "text/plain; charset=utf-8", "Internal Server Error\n", !is_head);
        return;
    };
    if (st.kind != .file) {
        sendSimpleResponse(writer, 404, "Not Found", "text/plain; charset=utf-8", "Not Found\n", !is_head);
        return;
    }

    const ctype = mimeType(target_rel);
    writer.print(
        "HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{ ctype, st.size },
    ) catch return;

    if (!is_head and st.size > 0) {
        var file_buf: [32768]u8 = undefined;
        var f_reader = file.reader(ctx.io, &file_buf);
        const fr = &f_reader.interface;
        while (true) {
            const slice = fr.take(file_buf.len) catch |err| switch (err) {
                error.EndOfStream => {
                    const rem = fr.buffered();
                    if (rem.len > 0) {
                        writer.writeAll(rem) catch return;
                        fr.toss(rem.len);
                    }
                    break;
                },
                else => return,
            };
            if (slice.len == 0) break;
            writer.writeAll(slice) catch return;
        }
    }
    writer.flush() catch {};
}

fn handleConnectionThread(ctx: *ServerContext, stream: std.Io.net.Stream) void {
    defer stream.close(ctx.io);
    setSocketTimeouts(stream.socket.handle, client_timeout_sec);

    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var in_buf: [16384]u8 = undefined;
    var out_buf: [16384]u8 = undefined;
    var s_reader = stream.reader(ctx.io, &in_buf);
    var s_writer = stream.writer(ctx.io, &out_buf);
    const r = &s_reader.interface;
    const w = &s_writer.interface;

    const raw_head = (readHeadBytes(alloc, r) catch |err| {
        if (err == error.HeadTooLarge) {
            sendSimpleResponse(w, 431, "Request Header Fields Too Large", "text/plain; charset=utf-8", "Header too large\n", true);
        }
        return;
    }) orelse return;

    var req = parseRequestHead(alloc, raw_head) catch {
        sendSimpleResponse(w, 400, "Bad Request", "text/plain; charset=utf-8", "Bad Request\n", true);
        return;
    };
    defer req.deinit(alloc);

    const is_get = std.ascii.eqlIgnoreCase(req.method, "GET");
    const is_head = std.ascii.eqlIgnoreCase(req.method, "HEAD");
    const is_post = std.ascii.eqlIgnoreCase(req.method, "POST");

    if (!is_get and !is_head and !is_post) {
        sendSimpleResponse(w, 405, "Method Not Allowed", "text/plain; charset=utf-8", "Method Not Allowed\n", true);
        return;
    }

    const is_proxy = matchProxyPath(req.target, ctx.cfg.proxy_paths);
    if (is_post and !is_proxy) {
        sendSimpleResponse(w, 405, "Method Not Allowed", "text/plain; charset=utf-8", "Method Not Allowed\n", true);
        return;
    }

    var body: []u8 = &.{};
    if (req.chunked) {
        body = readChunkedBody(alloc, r) catch |err| {
            const status: u16 = if (err == error.PayloadTooLarge) 413 else 400;
            sendSimpleResponse(w, status, "Bad Request", "text/plain; charset=utf-8", "Invalid body\n", !is_head);
            return;
        };
    } else if (req.content_length) |len| {
        body = readFixedOrEof(alloc, r, len) catch |err| {
            const status: u16 = if (err == error.PayloadTooLarge) 413 else 400;
            sendSimpleResponse(w, status, "Bad Request", "text/plain; charset=utf-8", "Invalid body\n", !is_head);
            return;
        };
    }

    if (is_proxy) {
        proxyToUpstream(ctx, alloc, w, req, body);
        return;
    }

    serveStatic(ctx, alloc, w, req.target, is_head);
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    const argv = try init.minimal.args.toSlice(allocator);
    defer allocator.free(argv);

    const cli = parseConfig(allocator, argv, init.environ_map) catch |err| {
        std.log.err("zproxy argument error: {s}", .{@errorName(err)});
        printUsage();
        return err;
    };

    var cfg = switch (cli) {
        .show_help => {
            printUsage();
            return;
        },
        .show_version => {
            std.debug.print("zproxy {s}\n", .{version});
            return;
        },
        .run => |c| c,
    };
    defer cfg.deinit(allocator);

    installSignalHandlers();

    var web_root_dir = try std.Io.Dir.cwd().openDir(io, cfg.web_root, .{});
    defer web_root_dir.close(io);
    const web_root_real = try std.Io.Dir.cwd().realPathFileAlloc(io, cfg.web_root, allocator);
    defer allocator.free(web_root_real);

    const addr = try std.Io.net.IpAddress.resolve(io, cfg.listen_host, cfg.listen_port);
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);

    var ctx: ServerContext = .{
        .allocator = allocator,
        .io = io,
        .cfg = cfg,
        .web_root_dir = web_root_dir,
        .web_root_real = web_root_real,
    };

    std.log.info("zproxy listening on http://{s}:{d} -> root={s} upstream={s}:{d}", .{
        cfg.listen_host,
        cfg.listen_port,
        web_root_real,
        cfg.upstream_host,
        cfg.upstream_port,
    });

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
        if (std.Thread.spawn(.{}, handleConnectionThread, .{ &ctx, stream })) |t| {
            t.detach();
        } else |_| {
            handleConnectionThread(&ctx, stream);
        }
    }
}

test "parseHostPort parses IPv4, hostname, IPv6 brackets, and rejects malformed" {
    const a = try parseHostPort("0.0.0.0:8080");
    try std.testing.expectEqualStrings("0.0.0.0", a.host);
    try std.testing.expectEqual(@as(u16, 8080), a.port);

    const b = try parseHostPort(" [::1]:9090 ");
    try std.testing.expectEqualStrings("::1", b.host);
    try std.testing.expectEqual(@as(u16, 9090), b.port);

    try std.testing.expectError(error.InvalidHostPort, parseHostPort("localhost"));
    try std.testing.expectError(error.InvalidHostPort, parseHostPort(":8080"));
    try std.testing.expectError(error.InvalidHostPort, parseHostPort("127.0.0.1:0"));
    try std.testing.expectError(error.InvalidHostPort, parseHostPort("[::1]"));
}

test "sanitizeRequestPath decodes URL, normalizes segments, and rejects traversal and null bytes" {
    const alloc = std.testing.allocator;

    const root = try sanitizeRequestPath(alloc, "/?foo=1");
    defer alloc.free(root);
    try std.testing.expectEqualStrings("", root);

    const norm = try sanitizeRequestPath(alloc, "/assets/./my%20file.js?v=123");
    defer alloc.free(norm);
    try std.testing.expectEqualStrings("assets/my file.js", norm);

    try std.testing.expectError(error.TraversalDetected, sanitizeRequestPath(alloc, "/../etc/passwd"));
    try std.testing.expectError(error.TraversalDetected, sanitizeRequestPath(alloc, "/assets/%2e%2e/secret"));
    try std.testing.expectError(error.TraversalDetected, sanitizeRequestPath(alloc, "/assets\\foo"));
    try std.testing.expectError(error.NullByteDetected, sanitizeRequestPath(alloc, "/index.html%00.png"));
    try std.testing.expectError(error.NullByteDetected, sanitizeRequestPath(alloc, "/a\x00b"));
}

test "isWithinRoot enforces directory boundaries" {
    try std.testing.expect(isWithinRoot("/srv/web", "/srv/web/index.html"));
    try std.testing.expect(isWithinRoot("/srv/web", "/srv/web"));
    try std.testing.expect(!isWithinRoot("/srv/web", "/srv/web2/index.html"));
    try std.testing.expect(!isWithinRoot("/srv/web", "/etc/passwd"));
}

test "mimeType resolves all expected extensions and fallback" {
    try std.testing.expectEqualStrings("text/html; charset=utf-8", mimeType("index.html"));
    try std.testing.expectEqualStrings("application/javascript; charset=utf-8", mimeType("app.js"));
    try std.testing.expectEqualStrings("application/javascript; charset=utf-8", mimeType("mod.MJS"));
    try std.testing.expectEqualStrings("text/css; charset=utf-8", mimeType("style.css"));
    try std.testing.expectEqualStrings("application/json; charset=utf-8", mimeType("data.json"));
    try std.testing.expectEqualStrings("image/svg+xml", mimeType("logo.svg"));
    try std.testing.expectEqualStrings("image/png", mimeType("a.png"));
    try std.testing.expectEqualStrings("image/jpeg", mimeType("a.jpg"));
    try std.testing.expectEqualStrings("image/jpeg", mimeType("a.jpeg"));
    try std.testing.expectEqualStrings("image/webp", mimeType("a.webp"));
    try std.testing.expectEqualStrings("image/gif", mimeType("a.gif"));
    try std.testing.expectEqualStrings("image/x-icon", mimeType("favicon.ico"));
    try std.testing.expectEqualStrings("font/woff2", mimeType("f.woff2"));
    try std.testing.expectEqualStrings("font/woff", mimeType("f.woff"));
    try std.testing.expectEqualStrings("text/plain; charset=utf-8", mimeType("robots.txt"));
    try std.testing.expectEqualStrings("application/json", mimeType("bundle.js.map"));
    try std.testing.expectEqualStrings("application/octet-stream", mimeType("archive.bin"));
}

test "parseRequestHead and matchProxyPath parse HTTP/1.1 requests accurately" {
    const alloc = std.testing.allocator;
    const raw =
        "POST /api?q=1 HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "Content-Type: application/json\r\n" ++
        "Content-Length: 13\r\n" ++
        "\r\n";

    var head = try parseRequestHead(alloc, raw);
    defer head.deinit(alloc);

    try std.testing.expectEqualStrings("POST", head.method);
    try std.testing.expectEqualStrings("/api?q=1", head.target);
    try std.testing.expectEqual(@as(?usize, 13), head.content_length);
    try std.testing.expect(!head.chunked);
    try std.testing.expectEqual(@as(usize, 3), head.headers.len);

    const paths = [_][]const u8{ "/api", "/healthz" };
    try std.testing.expect(matchProxyPath(head.target, &paths));
    try std.testing.expect(matchProxyPath("/healthz", &paths));
    try std.testing.expect(!matchProxyPath("/api/v2", &paths));
    try std.testing.expect(!matchProxyPath("/index.html", &paths));
}

test "parseResponseHead extracts status, reason, chunked flag, and headers" {
    const alloc = std.testing.allocator;
    const raw =
        "HTTP/1.1 204 No Content\r\n" ++
        "X-Custom: abc\r\n" ++
        "Transfer-Encoding: chunked\r\n" ++
        "\r\n";

    var resp = try parseResponseHead(alloc, raw);
    defer resp.deinit(alloc);

    try std.testing.expectEqual(@as(u16, 204), resp.status);
    try std.testing.expectEqualStrings("No Content", resp.reason);
    try std.testing.expect(resp.chunked);
    try std.testing.expectEqual(@as(?usize, null), resp.content_length);
}
