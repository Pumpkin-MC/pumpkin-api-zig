//! Synchronous requests use `std.http.Client`. For task-based requests use
//! `getAsync` with the host HTTP client and the `http.outbound` permission.
//! Synchronous HTTPS trusts the certificates in `ca_file`, relative to the plugin's data
//! folder. A request blocks until the response arrives, so don't send them
//! from events that fire every tick.
//!
//!     const res = try pumpkin.http.get("https://api.example.com/status", .{});

const std = @import("std");
const deliver = @import("p3").deliver;
const abi = @import("p3").abi;
const pumpkin = @import("../pumpkin.zig");

pub const Method = std.http.Method;
pub const Status = std.http.Status;
pub const Header = std.http.Header;

/// The certificate bundle to load on the first HTTPS request. Call `deinit`
/// before changing it after requests have been made.
pub var ca_file: []const u8 = "ca-certificates.crt";

pub const Options = struct {
    headers: []const Header = &.{},
    /// Sent as the Content-Type header when the request has a body.
    content_type: ?[]const u8 = null,
    authorization: ?[]const u8 = null,
    user_agent: []const u8 = "pumpkin-api-zig",
    /// Requests whose response body is longer fail with `error.BodyTooLong`.
    max_body: usize = 8 * 1024 * 1024,
};

pub const Response = struct {
    status: Status,
    /// Valid until the current callback returns.
    body: []const u8,

    /// Reports whether the status is in the 2xx range.
    pub fn ok(res: Response) bool {
        return res.status.class() == .success;
    }

    /// Parses the body as JSON into a `T` that is valid until the current
    /// callback returns.
    pub fn json(res: Response, comptime T: type) !T {
        return std.json.parseFromSliceLeaky(T, abi.arena(), res.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    }
};

pub const Error = std.http.Client.FetchError || error{ BodyTooLong, NoCertificates };

pub fn get(url: []const u8, options: Options) Error!Response {
    return request(.GET, url, null, options);
}

pub fn head(url: []const u8, options: Options) Error!Response {
    return request(.HEAD, url, null, options);
}

pub fn delete(url: []const u8, options: Options) Error!Response {
    return request(.DELETE, url, null, options);
}

pub fn post(url: []const u8, body: []const u8, options: Options) Error!Response {
    return request(.POST, url, body, options);
}

pub fn put(url: []const u8, body: []const u8, options: Options) Error!Response {
    return request(.PUT, url, body, options);
}

pub fn patch(url: []const u8, body: []const u8, options: Options) Error!Response {
    return request(.PATCH, url, body, options);
}

/// Sends `value` encoded as JSON, with the given method.
pub fn sendJson(method: Method, url: []const u8, value: anytype, options: Options) Error!Response {
    const body = std.json.Stringify.valueAlloc(abi.arena(), value, .{}) catch return error.OutOfMemory;
    var with_type = options;
    if (with_type.content_type == null) with_type.content_type = "application/json";
    return request(method, url, body, with_type);
}

pub fn request(method: Method, url: []const u8, body: ?[]const u8, options: Options) Error!Response {
    const c = client();
    if (std.mem.startsWith(u8, url, "https://")) try loadCertificates(c);

    var response: std.Io.Writer.Allocating = .init(abi.arena());
    var limited = LimitedWriter.init(&response.writer, options.max_body);
    const result = c.fetch(.{
        .location = .{ .url = url },
        .method = method,
        .payload = body,
        .response_writer = &limited.writer,
        .headers = .{
            .content_type = if (body != null and options.content_type != null) .{ .override = options.content_type.? } else .default,
            .authorization = if (options.authorization) |value| .{ .override = value } else .default,
            .user_agent = .{ .override = options.user_agent },
        },
        .extra_headers = options.headers,
    }) catch |err| return if (limited.exceeded) error.BodyTooLong else err;
    return .{ .status = result.status, .body = response.written() };
}

var shared: ?std.http.Client = null;
var certificates_loaded = false;

fn client() *std.http.Client {
    if (shared == null) shared = .{ .allocator = abi.heap, .io = pumpkin.io() };
    return &shared.?;
}

fn loadCertificates(c: *std.http.Client) error{NoCertificates}!void {
    if (certificates_loaded) return;
    const io = pumpkin.io();
    const now = std.Io.Clock.real.now(io);
    c.ca_bundle.addCertsFromFilePath(abi.heap, io, now, .cwd(), ca_file) catch |err| {
        std.log.err(
            "HTTPS can't load {s}; the plugin needs the certificate file and fs.read.data permission ({t})",
            .{ ca_file, err },
        );
        return error.NoCertificates;
    };
    c.now = now;
    certificates_loaded = true;
}

/// Closes the shared client. `register` calls this when the plugin unloads.
pub fn deinit() void {
    if (shared) |*c| c.deinit();
    shared = null;
    certificates_loaded = false;
}

/// Forwards writes until `limit` bytes have passed through, then fails them.
const LimitedWriter = struct {
    inner: *std.Io.Writer,
    left: usize,
    exceeded: bool = false,
    writer: std.Io.Writer,

    fn init(inner: *std.Io.Writer, limit: usize) LimitedWriter {
        return .{ .inner = inner, .left = limit, .writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} } };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *LimitedWriter = @alignCast(@fieldParentPtr("writer", w));
        var len: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| len += bytes.len;
        len += data[data.len - 1].len * splat;
        if (len > self.left) {
            self.exceeded = true;
            return error.WriteFailed;
        }
        const n = try self.inner.writeSplat(data, splat);
        self.left -= n;
        return n;
    }
};

const wasi = @import("p3").wasi;
const p3 = wasi.http;
const stream = @import("p3").stream;
const Trailers = @typeInfo(@TypeOf(p3.Request.new)).@"fn".param_types[2].?;
const Receipt = @typeInfo(@TypeOf(p3.Response.consumeBody)).@"fn".param_types[1].?;
const Incoming = abi.Result(p3.Response, p3.ErrorCode);
pub const AsyncError = error{ InvalidUrl, InvalidHeader, AccessDenied, RequestFailed, ReadFailed, BodyTooLong };
pub const AsyncResult = AsyncError!Response;

/// Uses Pumpkin's HTTP client and the http.outbound permission inside tasks.then.
pub fn getAsync(url: []const u8, options: Options) AsyncGet {
    return .{ .url = url, .options = options };
}

pub const AsyncGet = struct {
    url: []const u8,
    options: Options,

    fn start(self: AsyncGet) AsyncError!abi.Pending(Incoming) {
        if (!std.unicode.utf8ValidateSlice(self.url)) return error.InvalidUrl;
        const uri = std.Uri.parse(self.url) catch return error.InvalidUrl;
        if (uri.host == null or uri.user != null or uri.password != null) return error.InvalidUrl;
        const scheme: p3.Scheme = if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) .HTTPS else if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) .HTTP else return error.InvalidUrl;
        const rest = self.url[uri.scheme.len + 3 ..];
        const authority = rest[0 .. std.mem.findAny(u8, rest, "/?#") orelse rest.len];
        const path = uri.path.percent_encoded;
        const target = if (uri.query) |q| std.fmt.allocPrint(abi.arena(), "{s}?{s}", .{ if (path.len == 0) "/" else path, q.percent_encoded }) catch @panic("OOM") else if (path.len == 0) "/" else path;
        const fields = p3.Fields.init();
        if (fields.append("user-agent", self.options.user_agent) == .err) return error.InvalidHeader;
        if (self.options.authorization) |value| if (fields.append("authorization", value) == .err) return error.InvalidHeader;
        for (self.options.headers) |header| if (fields.append(header.name, header.value) == .err) return error.InvalidHeader;
        const trailers, const writer = Trailers.pipe();
        const req, const sent = p3.Request.new(fields, null, trailers, null);
        // An unsent request owns the trailer reader. Waiting for the write
        // before dropping the request would keep this task suspended forever.
        errdefer req.deinit();
        errdefer writer.resolve(.{ .ok = null });
        if (req.setScheme(scheme) == .err or req.setAuthority(authority) == .err or req.setPathWithQuery(target) == .err) return error.InvalidUrl;
        const pending = wasi.client.sendAsync(req);
        writer.resolve(.{ .ok = null });
        sent.continueWith(sentRequest, {});
        return pending;
    }

    fn sentRequest(_: stream.Error!abi.Result(void, p3.ErrorCode), _: void) void {}

    pub fn continueWith(self: AsyncGet, comptime handler: anytype, data: anytype) void {
        const State = struct {
            data: @TypeOf(data),
            limit: usize,
            response: Response = undefined,
            trailers: Trailers = undefined,

            fn headers(result: Incoming, state: *@This()) void {
                if (result == .err) return handler(@as(AsyncResult, if (result.err == .HTTP_request_denied) error.AccessDenied else error.RequestFailed), state.data);
                const code = result.ok.getStatusCode();
                if (code < 100 or code > 999) return handler(@as(AsyncResult, error.RequestFailed), state.data);
                state.response = .{ .status = @fromBackingInt(@intCast(code)), .body = &.{} };
                const receipt, const writer = Receipt.pipe();
                const reader, const trailers = p3.Response.consumeBody(result.ok, receipt);
                writer.resolve(.{ .ok = {} });
                state.trailers = trailers;
                stream.readAll(reader, state.limit, body, state);
            }

            fn body(result: stream.ReadResult, state: *@This()) void {
                state.response.body = result catch |err| {
                    abi.drop(Trailers, state.trailers);
                    return handler(@as(AsyncResult, if (err == error.TooLarge) error.BodyTooLong else error.ReadFailed), state.data);
                };
                state.trailers.continueWith(done, state);
            }

            fn done(result: stream.Error!abi.Result(?p3.Trailers, p3.ErrorCode), state: *@This()) void {
                const trailers = result catch return handler(@as(AsyncResult, error.ReadFailed), state.data);
                if (trailers == .err) return handler(@as(AsyncResult, error.ReadFailed), state.data);
                handler(@as(AsyncResult, state.response), state.data);
            }
        };
        const pending = self.start() catch |err| return deliver(handler, @as(AsyncResult, err), data);
        const state = abi.arena().create(State) catch @panic("OOM");
        state.* = .{ .data = data, .limit = self.options.max_body };
        pending.continueWith(State.headers, state);
    }
};
