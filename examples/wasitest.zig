//! Run /wasitest on a test server. /wasitest http expects a local test fixture.
const std = @import("std");
const pumpkin = @import("pumpkin");
const cmd = pumpkin.cmd;
const tasks = pumpkin.tasks;
const w = std.os.wasi;
const path = "probe.bin";
const root = 3;
extern fn check_libc() c_int;
pub const std_options: std.Options = .{ .logFn = pumpkin.logFn };
pub const metadata: pumpkin.Metadata = .{
    .name = "example-wasitest",
    .version = "0.1.0",
    .description = "Tests the Zig WASI adapter.",
    .permissions = &.{ "fs.read.data", "fs.write.data", "network.tcp", "http.outbound" },
};
pub const commands: []const cmd.Spec = &.{.{
    .names = &.{"wasitest"},
    .description = "Run adapter checks.",
    .permission = "example-wasitest:command.wasitest",
    .default = .{ .op = .two },
    .run = run,
    .then = &.{ .literal("http", .{ .run = runHttp }), .literal("bench", .{ .run = bench }) },
}};

fn check(result: w.errno_t) !void {
    if (result != .SUCCESS) {
        std.log.err("WASI errno {t}", .{result});
        return error.SyscallFailed;
    }
}

fn open() !i32 {
    var fd: i32 = undefined;
    try check(w.path_open(root, .{}, path, path.len, .{ .CREAT = true, .TRUNC = true }, .{
        .FD_READ = true,
        .FD_WRITE = true,
        .FD_TELL = true,
        .FD_SEEK = true,
        .FD_ALLOCATE = true,
        .FD_ADVISE = true,
        .FD_SYNC = true,
        .FD_FILESTAT_GET = true,
        .FD_FILESTAT_SET_SIZE = true,
        .FD_FDSTAT_SET_FLAGS = true,
        .POLL_FD_READWRITE = true,
    }, .{}, .{}, &fd));
    return fd;
}

fn write(fd: i32, bytes: []const u8) !void {
    var n: usize = 0;
    try check(w.fd_write(fd, &.{.{ .base = bytes.ptr, .len = bytes.len }}, 1, &n));
    if (n != bytes.len) return error.ShortWrite;
}

fn files() !void {
    var fd = try open();
    defer _ = w.path_unlink_file(root, path, path.len);
    defer _ = w.fd_close(fd);
    try write(fd, "wa");
    try write(fd, "sm");
    try check(w.fd_sync(fd));
    var first: [2]u8 = undefined;
    var used: usize = 0;
    try check(w.fd_pread(fd, &.{.{ .base = &first, .len = 2 }}, 1, 1, &used));
    if (used != 2 or !std.mem.eql(u8, &first, "as")) return error.PositionalRead;
    try check(w.fd_pwrite(fd, &.{.{ .base = "sm", .len = 2 }}, 1, 2, &used));
    var current: u64 = 0;
    try check(w.fd_tell(fd, &current));
    if (current != 4 or used != 2) return error.PositionalWrite;
    const code = check_libc();
    if (code != 0) {
        std.log.err("libc check {d}", .{code});
        return error.Libc;
    }
    var offset: u64 = 0;
    try check(w.fd_seek(fd, 0, .SET, &offset));
    try check(w.fd_fdstat_set_flags(fd, .{ .APPEND = true }));
    try write(fd, "!");
    try check(w.fd_tell(fd, &offset));
    if (offset != 5) return error.Append;
    var st: w.filestat_t = undefined;
    try check(w.fd_filestat_get(fd, &st));
    if (st.size != 5 or st.ino == 0) return error.Stat;
    const contents = try std.Io.Dir.cwd().readFileAlloc(pumpkin.io(), path, pumpkin.abi.arena(), .limited(32));
    if (!std.mem.eql(u8, contents, "wasm!")) return error.Contents;
    try check(w.fd_allocate(fd, 5, 1024));
    try check(w.fd_filestat_get(fd, &st));
    if (st.size != 1029) return error.Size;
    const advice = w.fd_advise(fd, 0, 1029, .SEQUENTIAL);
    if (advice != .OPNOTSUPP) try check(advice);
    try check(w.path_filestat_set_times(root, .{}, path, path.len, 0, 0, .{ .MTIM_NOW = true }));
    try check(w.fd_renumber(fd, 12));
    fd = 12;
    try check(w.fd_fdstat_set_rights(fd, .{ .FD_READ = true }, .{}));
    if (w.fd_fdstat_set_rights(fd, .{ .FD_WRITE = true }, .{}) != .NOTCAPABLE) return error.RightsEscalation;
    var n: usize = 0;
    if (w.fd_write(fd, &.{.{ .base = "x", .len = 1 }}, 1, &n) != .NOTCAPABLE) return error.Rights;
    if (w.path_open(root, .{}, "../outside", 10, .{}, .{ .FD_READ = true }, .{}, .{}, &fd) == .SUCCESS) return error.Escape;
}

fn vectors() !void {
    const fd = try open();
    defer _ = w.path_unlink_file(root, path, path.len);
    defer _ = w.fd_close(fd);
    const parts = [_]w.ciovec_t{ .{ .base = "ab", .len = 2 }, .{ .base = "", .len = 0 }, .{ .base = "cde", .len = 3 } };
    var n: usize = 0;
    try check(w.fd_write(fd, &parts, parts.len, &n));
    if (n != 5) return error.VectorWrite;
    var offset: u64 = 0;
    try check(w.fd_seek(fd, 0, .SET, &offset));
    var buf: [6]u8 = @splat('?');
    const dest = [_]w.iovec_t{ .{ .base = &buf, .len = 2 }, .{ .base = &buf, .len = 0 }, .{ .base = buf[2..].ptr, .len = 4 } };
    try check(w.fd_read(fd, &dest, dest.len, &n));
    if (n != 5 or !std.mem.eql(u8, &buf, "abcde?")) return error.VectorRead;
    try check(w.fd_pwrite(fd, &parts, parts.len, 1, &n));
    if (n != 5) return error.VectorPwrite;
    @memset(&buf, '?');
    try check(w.fd_pread(fd, &dest, dest.len, 2, &n));
    if (n != 4 or !std.mem.eql(u8, &buf, "bcde??")) return error.VectorPread;
    try check(w.fd_tell(fd, &offset));
    if (offset != 5) return error.OffsetChanged;
}

fn aliases() !void {
    const writer = try open();
    defer _ = w.path_unlink_file(root, path, path.len);
    defer _ = w.fd_close(writer);
    try write(writer, "abcde");
    var st: w.filestat_t = undefined;
    try check(w.path_filestat_get(root, .{}, path, path.len, &st));
    if (st.size != 5) return error.StaleMetadata;
    var reader: i32 = undefined;
    try check(w.path_open(root, .{}, path, path.len, .{}, .{ .FD_READ = true }, .{}, .{}, &reader));
    defer _ = w.fd_close(reader);
    var byte: [1]u8 = undefined;
    const one = [_]w.iovec_t{.{ .base = &byte, .len = 1 }};
    var n: usize = 0;
    try check(w.fd_read(reader, &one, 1, &n));
    if (n != 1 or byte[0] != 'a') return error.InitialRead;
    try check(w.fd_pwrite(writer, &.{.{ .base = "X", .len = 1 }}, 1, 1, &n));
    try check(w.fd_read(reader, &one, 1, &n));
    if (n != 1 or byte[0] != 'X') return error.StaleRead;
    var pos: u64 = 0;
    try check(w.fd_seek(writer, 2, .SET, &pos));
    try write(writer, "Y");
    try check(w.fd_read(reader, &one, 1, &n));
    if (n != 1 or byte[0] != 'Y') return error.StaleWrite;
    try check(w.fd_filestat_set_size(writer, 0));
    try check(w.fd_read(reader, &one, 1, &n));
    if (n != 0) return error.StaleTruncation;
    try write(writer, "pending");
    const truncated = try open();
    defer _ = w.fd_close(truncated);
    var stat: w.filestat_t = undefined;
    try check(w.fd_filestat_get(writer, &stat));
    if (stat.size != 0) return error.TruncateOnOpen;
}

fn invalidPaths() !void {
    const bad = "bad\xff";
    var fd: i32 = undefined;
    if (w.path_open(root, .{}, bad, bad.len, .{}, .{ .FD_READ = true }, .{}, .{}, &fd) != .ILSEQ) return error.InvalidOpen;
    if (w.path_rename(root, path, path.len, root, bad, bad.len) != .ILSEQ) return error.InvalidDestination;
    if (w.path_link(root, .{}, bad, bad.len, root, path, path.len) != .ILSEQ) return error.InvalidSource;
}

fn directory() !void {
    const dir = "probe-dir";
    try check(w.path_create_directory(root, dir, dir.len));
    defer _ = w.path_remove_directory(root, dir, dir.len);
    {
        const io = pumpkin.io();
        const sub = try std.Io.Dir.cwd().openDir(io, dir, .{});
        defer sub.close(io);
        try sub.writeFile(io, .{ .sub_path = "nested", .data = "child" });
        defer sub.deleteFile(io, "nested") catch {};
        const bytes = try sub.readFileAlloc(io, "nested", pumpkin.abi.arena(), .limited(16));
        if (!std.mem.eql(u8, bytes, "child")) return error.NestedFile;
    }
    var fd: i32 = undefined;
    try check(w.path_open(root, .{}, dir, dir.len, .{ .DIRECTORY = true }, .{ .FD_READDIR = true, .PATH_CREATE_FILE = true, .PATH_OPEN = true, .PATH_UNLINK_FILE = true }, .{ .FD_WRITE = true }, .{}, &fd));
    defer _ = w.fd_close(fd);
    const names = [_][]const u8{ "a", "b", "c" };
    defer for (names) |name| {
        _ = w.path_unlink_file(fd, name.ptr, name.len);
    };
    for (names) |name| {
        var child: i32 = undefined;
        try check(w.path_open(fd, .{}, name.ptr, name.len, .{ .CREAT = true }, .{ .FD_WRITE = true }, .{}, .{}, &child));
        try check(w.fd_close(child));
    }
    var cookie: u64 = 0;
    var total: usize = 0;
    for (0..10) |_| {
        var buf: [@sizeOf(w.dirent_t) + 1]u8 = undefined;
        var used: usize = 0;
        try check(w.fd_readdir(fd, &buf, buf.len, cookie, &used));
        if (used == 0) break;
        const entry = std.mem.bytesToValue(w.dirent_t, buf[0..@sizeOf(w.dirent_t)]);
        if (entry.next <= cookie) return error.Cookie;
        cookie = entry.next;
        if (entry.namlen == 1 and buf[buf.len - 1] != '.') total += 1;
    }
    if (total != 3) return error.Directory;
}

fn clock(id: u64, delay: u64) w.subscription_t {
    return .{ .userdata = id, .u = .{ .tag = .CLOCK, .u = .{ .clock = .{ .id = .MONOTONIC, .timeout = delay, .precision = 1, .flags = 0 } } } };
}

fn polling() !void {
    const subs = [_]w.subscription_t{ clock(1, std.time.ns_per_s), clock(2, 1000000), clock(3, 1000000) };
    var events: [3]w.event_t = undefined;
    var n: usize = 0;
    try check(w.poll_oneoff(&subs[0], &events[0], subs.len, &n));
    if (n != 2 or events[0].userdata != 2 or events[1].userdata != 3) return error.Poll;
    try check(w.sched_yield());
}

fn sockets() !void {
    const io = pumpkin.io();
    const local: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try local.listen(io, .{});
    defer server.deinit(io);
    const client = try server.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    var fd: i32 = undefined;
    try check(w.sock_accept(server.socket.handle, .{ .NONBLOCK = true }, &fd));
    defer _ = w.fd_close(fd);
    var buf: [4]u8 = undefined;
    var v = [_]w.iovec_t{.{ .base = &buf, .len = buf.len }};
    var n: usize = 0;
    var flags: w.roflags_t = 0;
    if (w.sock_recv(fd, &v, 1, 0, &n, &flags) != .AGAIN) return error.WouldBlock;
    try check(w.sock_send(client.socket.handle, &.{.{ .base = "ping", .len = 4 }}, 1, 0, &n));
    const subs = [_]w.subscription_t{ .{ .userdata = 1, .u = .{ .tag = .FD_READ, .u = .{ .fd_read = .{ .fd = fd } } } }, clock(2, std.time.ns_per_s) };
    var events: [2]w.event_t = undefined;
    try check(w.poll_oneoff(&subs[0], &events[0], 2, &n));
    if (events[0].userdata != 1) return error.SocketTimeout;
    try check(w.sock_recv(fd, &v, 1, 1, &n, &flags));
    try check(w.fd_fdstat_set_flags(fd, .{}));
    try check(w.sock_send(client.socket.handle, &.{.{ .base = "pong", .len = 4 }}, 1, 0, &n));
    var both: [8]u8 = undefined;
    var all = [_]w.iovec_t{.{ .base = &both, .len = both.len }};
    try check(w.sock_recv(fd, &all, 1, 3, &n, &flags));
    if (n != 8 or !std.mem.eql(u8, &both, "pingpong")) return error.PeekWaitAll;
    @memset(&both, 0);
    try check(w.sock_recv(fd, &all, 1, 0, &n, &flags));
    if (n != 8 or !std.mem.eql(u8, &both, "pingpong")) return error.SocketData;
    try check(w.sock_shutdown(fd, .{ .WR = true }));
}

fn run(sender: cmd.Sender, _: pumpkin.Server, _: cmd.Args) cmd.Result {
    const tests = .{ files, directory, polling, sockets, vectors, aliases, invalidPaths };
    var passed: usize = 0;
    inline for (tests, .{ "files and libc", "directory", "poll", "sockets", "vectors", "aliases", "UTF-8" }) |test_fn, name| {
        if (test_fn()) |_| {
            passed += 1;
        } else |err| std.log.err("FAIL {s} {t}", .{ name, err });
    }
    sender.sendMessage(pumpkin.msg.fmt(.gold, "WASI {d}/{d} passed", .{ passed, tests.len }));
    _ = tasks.after(.fromTicks(1), asyncChecks, {});
    return cmd.ok(@intCast(passed));
}

const async_path = "probe-async.bin";
// The marker must be released even if the operation never completes.
const Marker = enum(u32) {
    suspended = 1,
    http,
    pub const resource_drop = &dropped;
    fn dropped(id: i32) callconv(.c) void {
        if (id == @backingInt(Marker.http)) return std.log.info("WASI HTTP cleanup passed", .{});
        std.log.info("WASI suspended cleanup passed", .{});
    }
};

fn suspendUntilCancelled(_: pumpkin.Server, _: *void, task: tasks.Task) void {
    pumpkin.abi.track(Marker, .suspended);
    const Stream = @FieldType(@typeInfo(@TypeOf(pumpkin.wasi.stdin.readViaStream)).@"fn".return_type.?, "0");
    const reader, _ = Stream.pipe();
    const buf = pumpkin.abi.arena().create([1]u8) catch @panic("OOM");
    tasks.then(reader.readAsync(buf), unexpected, {});
    _ = tasks.after(.fromTicks(2), stopWaiting, task);
}

fn unexpected(_: anytype, _: void) void {
    std.log.err("FAIL cancelled continuation ran", .{});
}

fn stopWaiting(_: pumpkin.Server, task: tasks.Task) void {
    task.cancel();
}

fn asyncChecks(_: pumpkin.Server) void {
    _ = tasks.after(.fromTicks(1), suspendUntilCancelled, {});
    const timer = pumpkin.wasi.monotonic_clock.waitForAsync(std.time.ns_per_s);
    timer.cancel();
    if (timer.wait()) |_| return std.log.err("timer was not cancelled", .{}) else |err| if (err != error.Consumed) return std.log.err("unexpected cancellation", .{});
    std.log.info("WASI cancellation passed", .{});
    tasks.then(pumpkin.files.readAsync("bad\xff", 32), invalidRead, {});
    var fd: i32 = undefined;
    if (w.path_open(root, .{}, async_path, async_path.len, .{ .CREAT = true, .TRUNC = true }, .{ .FD_WRITE = true }, .{}, .{}, &fd) != .SUCCESS) return std.log.err("cannot open async probe", .{});
    write(fd, "a longer pending write") catch {
        _ = w.fd_close(fd);
        return std.log.err("cannot write async probe", .{});
    };
    tasks.then(pumpkin.files.writeAsync(async_path, "async file"), written, fd);
}

fn invalidRead(result: pumpkin.files.Error![]const u8, _: void) void {
    if (result) |_| return std.log.err("invalid path accepted", .{}) else |err| if (err != error.InvalidPath) return std.log.err("path validation {t}", .{err});
    std.log.info("WASI async path passed", .{});
}

fn written(result: pumpkin.files.Error!void, fd: i32) void {
    defer _ = w.fd_close(fd);
    result catch |err| return std.log.err("async write {t}", .{err});
    tasks.then(pumpkin.files.readAsync(async_path, 32), received, {});
}

fn received(result: pumpkin.files.Error![]const u8, _: void) void {
    const bytes = result catch |err| return std.log.err("async read {t}", .{err});
    if (!std.mem.eql(u8, bytes, "async file")) return std.log.err("async contents mismatch", .{});
    tasks.then(pumpkin.files.readAsync(async_path, 4), limited, {});
}

fn limited(result: pumpkin.files.Error![]const u8, _: void) void {
    defer _ = w.path_unlink_file(root, async_path, async_path.len);
    if (result) |_| return std.log.err("file escaped size limit", .{}) else |err| if (err != error.TooLarge) return std.log.err("file limit {t}", .{err});
    std.log.info("WASI async file passed", .{});
}

fn runHttp(_: cmd.Sender, _: pumpkin.Server, _: cmd.Args) cmd.Result {
    _ = tasks.after(.fromTicks(1), httpCheck, {});
    return cmd.ok(1);
}

fn httpCheck(server: pumpkin.Server) void {
    pumpkin.abi.track(Marker, .http);
    tasks.then(pumpkin.http.getAsync("http://127.0.0.1:35675/bad path", .{}), invalidHttp, {});
    const url = "http://127.0.0.1:35675/fixture";
    tasks.then(pumpkin.http.getAsync(url, .{ .max_body = 65536 }), response, {});
    tasks.then(pumpkin.http.getAsync(url, .{ .max_body = 32 }), limitedHttp, {});
    tasks.then(pumpkin.wasi.monotonic_clock.waitForAsync(std.time.ns_per_ms), timerDone, server);
}

fn timerDone(_: void, server: pumpkin.Server) void {
    if (server.getMinecraftVersion().len == 0) return std.log.err("FAIL missing task server", .{});
    std.log.info("WASI concurrent timer passed", .{});
}

fn invalidHttp(result: pumpkin.http.AsyncResult, _: void) void {
    if (result) |_| return std.log.err("invalid URL accepted", .{}) else |err| if (err != error.InvalidUrl) return std.log.err("URL validation {t}", .{err});
    std.log.info("WASI invalid HTTP passed", .{});
}

fn limitedHttp(result: pumpkin.http.AsyncResult, _: void) void {
    if (result) |_| return std.log.err("HTTP escaped size limit", .{}) else |err| if (err != error.BodyTooLong) return std.log.err("HTTP limit {t}", .{err});
    std.log.info("WASI async HTTP limit passed", .{});
}

fn response(result: pumpkin.http.AsyncResult, _: void) void {
    const res = result catch |err| return std.log.err("async HTTP {t}", .{err});
    if (!res.ok() or res.body.len != 32768) return std.log.err("unexpected HTTP response", .{});
    std.log.info("WASI async HTTP passed", .{});
}

fn bench(_: cmd.Sender, _: pumpkin.Server, _: cmd.Args) cmd.Result {
    benchmark() catch |err| return cmd.fail(@errorName(err));
    return cmd.ok(1);
}

fn benchmark() !void {
    const fd = try open();
    defer _ = w.path_unlink_file(root, path, path.len);
    defer _ = w.fd_close(fd);
    const before = pumpkin.abi.stats();
    const clock_source = std.Io.Clock.awake;
    const io = pumpkin.io();
    const start = clock_source.now(io);
    const block: [4096]u8 = @splat(0xa5);
    for (0..256) |_| try write(fd, &block);
    try check(w.fd_sync(fd));
    var offset: u64 = 0;
    try check(w.fd_seek(fd, 0, .SET, &offset));
    const middle = clock_source.now(io);
    var buf: [4096]u8 = undefined;
    var total: usize = 0;
    while (total < 1048576) {
        var n: usize = 0;
        try check(w.fd_read(fd, &.{.{ .base = &buf, .len = buf.len }}, 1, &n));
        if (n == 0 or !std.mem.eql(u8, buf[0..n], block[0..n])) return error.Data;
        total += n;
    }
    const end = clock_source.now(io);
    const after = pumpkin.abi.stats();
    if (after.tracked_handles != before.tracked_handles) return error.HandleLeak;
    std.log.info("WASI 1 MiB write {d} us read {d} us memory {d} arena {d} handles {d}", .{ start.durationTo(middle).toMicroseconds(), middle.durationTo(end).toMicroseconds(), after.memory_bytes, after.arena_bytes, after.tracked_handles });
}

comptime {
    pumpkin.register(@This());
}
