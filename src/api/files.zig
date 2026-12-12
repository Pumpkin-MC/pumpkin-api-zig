//! Bounded, task-driven I/O in the plugin data directory.
const std = @import("std");
const deliver = @import("p3").deliver;
const adapter = @import("p3").preview1;
const abi = @import("p3").abi;
const wasi = @import("p3").wasi;
const fs = wasi.filesystem;
const stream = @import("p3").stream;

pub const Error = error{ InvalidPath, AccessDenied, FileNotFound, OpenFailed, ReadFailed, WriteFailed, TooLarge, OutOfMemory };
const Open = abi.Result(fs.Descriptor, fs.ErrorCode);
const Done = abi.Result(void, fs.ErrorCode);

fn openError(code: fs.ErrorCode) Error {
    return switch (code) {
        .no_entry => error.FileNotFound,
        .access, .not_permitted, .read_only => error.AccessDenied,
        else => error.OpenFailed,
    };
}

/// Reads at most limit bytes. Pass the result to tasks.then in a scheduled task.
pub fn readAsync(path: []const u8, limit: usize) Request(false) {
    return .{ .path = path, .input = limit };
}

/// Creates or truncates a file, copying the input when attached to a task.
pub fn writeAsync(path: []const u8, bytes: []const u8) Request(true) {
    return .{ .path = path, .input = bytes };
}

fn Request(comptime writing: bool) type {
    const Input = if (writing) []const u8 else usize;
    const Result = if (writing) Error!void else Error![]const u8;
    const Pair = @typeInfo(@TypeOf(fs.Descriptor.readViaStream)).@"fn".return_type.?;
    const Bytes = @FieldType(Pair, "0");
    const Completion = @FieldType(Pair, "1");
    return struct {
        path: []const u8,
        input: Input,

        pub fn continueWith(self: @This(), comptime handler: anytype, data: anytype) void {
            const State = struct {
                input: Input,
                data: @TypeOf(data),
                descriptor: fs.Descriptor = undefined,
                resize: bool,
                completion: Completion = undefined,
                writer: Bytes.Writer = undefined,
                body: []const u8 = undefined,

                fn finish(state: *@This(), result: Result) void {
                    state.descriptor.deinit();
                    handler(result, state.data);
                }

                fn opened(result: Open, state: *@This()) void {
                    if (result == .err) return handler(@as(Result, openError(result.err)), state.data);
                    state.descriptor = result.ok;
                    if (adapter.synchronize(result.ok, writing) != .SUCCESS) return state.finish(if (writing) error.WriteFailed else error.ReadFailed);
                    if (writing) {
                        if (state.resize) return result.ok.setSizeAsync(0).continueWith(resized, state);
                        state.beginWrite();
                    } else {
                        const reader, const completion = result.ok.readViaStream(0);
                        state.completion = completion;
                        stream.readAll(reader, state.input, received, state);
                    }
                }

                fn resized(result: Done, state: *@This()) void {
                    if (result == .err) return state.finish(error.WriteFailed);
                    state.beginWrite();
                }

                fn beginWrite(state: *@This()) void {
                    const reader, const writer = Bytes.pipe();
                    state.writer = writer;
                    state.completion = state.descriptor.writeViaStream(reader, 0);
                    state.more();
                }

                fn more(state: *@This()) void {
                    if (state.input.len == 0) {
                        abi.drop(Bytes.Writer, state.writer);
                        state.completion.continueWith(completed, state);
                    } else state.writer.writeAsync(state.input).continueWith(sent, state);
                }

                fn sent(result: stream.Error!usize, state: *@This()) void {
                    const n = result catch 0;
                    if (n == 0) {
                        abi.drop(Bytes.Writer, state.writer);
                        abi.drop(Completion, state.completion);
                        return state.finish(error.WriteFailed);
                    }
                    state.input = state.input[n..];
                    state.more();
                }

                fn received(result: stream.ReadResult, state: *@This()) void {
                    state.body = result catch |err| {
                        abi.drop(Completion, state.completion);
                        return state.finish(err);
                    };
                    state.completion.continueWith(completed, state);
                }

                fn completed(result: stream.Error!Done, state: *@This()) void {
                    const failed = if (writing) error.WriteFailed else error.ReadFailed;
                    const done = result catch return state.finish(failed);
                    if (done == .err) return state.finish(failed);
                    state.finish(if (writing) {} else state.body);
                }
            };
            if (!std.unicode.utf8ValidateSlice(self.path)) return deliver(handler, @as(Result, error.InvalidPath), data);
            const dirs = wasi.preopens.getDirectories();
            if (dirs.len == 0) return deliver(handler, @as(Result, error.AccessDenied), data);

            const state = abi.arena().create(State) catch @panic("OOM");
            state.* = .{ .data = data, .resize = writing and adapter.hasWriter(), .input = if (writing) abi.arena().dupe(u8, self.input) catch @panic("OOM") else self.input };
            const path = abi.arena().dupe(u8, self.path) catch @panic("OOM");
            dirs[0][0].openAtAsync(.{}, path, .{ .create = writing, .truncate = writing and !state.resize }, .{ .read = !writing, .write = writing }).continueWith(State.opened, state);
        }
    };
}
