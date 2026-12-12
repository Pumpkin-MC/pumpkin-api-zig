//! Delayed and repeating tasks that carry a value, such as the UUID of the
//! player they are about. Tasks still pending when the plugin unloads are
//! cancelled.
//!
//!     _ = pumpkin.tasks.after(.seconds(5), teleport, player.getId());

const std = @import("std");
const abi = @import("p3").abi;
const scheduler = @import("wit").scheduler;
const Server = @import("wit").server.Server;

/// A span of game time. The server runs 20 ticks per second.
pub const Duration = struct {
    ticks: u64,

    pub fn fromTicks(n: u64) Duration {
        return .{ .ticks = n };
    }

    /// Rounds up to whole ticks.
    pub fn milliseconds(n: u64) Duration {
        return .{ .ticks = (n + 49) / 50 };
    }

    pub fn seconds(n: u64) Duration {
        return .{ .ticks = n * 20 };
    }

    pub fn minutes(n: u64) Duration {
        return .{ .ticks = n * 20 * 60 };
    }
};

/// A scheduled task. Cancelling one that already ran or was cancelled does nothing.
pub const Task = struct {
    slot: u32,
    generation: u32,

    pub fn cancel(task: Task) void {
        const s = slotOf(task) orelse return;
        if (s.running) {
            s.cancelled = true;
            closeSignal(s);
            return;
        }
        scheduler.cancelTask(s.task_id);
        free(task.slot);
    }

    /// Whether the task is still scheduled.
    pub fn pending(task: Task) bool {
        const s = slotOf(task) orelse return false;
        return !s.cancelled;
    }
};

/// Runs `handler` once, `delay` from now. `handler` is a
/// `fn (Server, T) void`, where `T` is the type of `data`, or
/// `fn (Server, *T, Task) void` to change the stored value or cancel the task
/// from inside. With `{}` as `data` it can also be a `fn (Server) void`.
/// `data` is copied, so any slices it holds have to outlive the task.
pub fn after(delay: Duration, comptime handler: anytype, data: anytype) Task {
    return schedule(delay, null, handler, data);
}

/// Runs `handler` every `period`, starting one period from now, until the
/// task is cancelled. `handler` and `data` work as in `after`.
pub fn every(period: Duration, comptime handler: anytype, data: anytype) Task {
    return schedule(period, period, handler, data);
}

/// Like `every`, but the first run is `delay` from now instead of one period.
pub fn repeat(delay: Duration, period: Duration, comptime handler: anytype, data: anytype) Task {
    return schedule(delay, period, handler, data);
}

/// Runs `handler(result, data)` in this task when the host call completes.
/// The task yields to Pumpkin after the current handler returns. Data is copied
/// by value, so pointers into the handler's stack must not escape.
pub fn then(pending: anytype, comptime handler: anytype, data: anytype) void {
    if (!inTask()) @panic("tasks.then requires a scheduled task");
    pending.continueWith(handler, data);
}

/// Task handler ids with this bit set belong to this module. The other ids
/// are function pointers, which are small table indices on wasm32.
pub const id_bit: u32 = 1 << 31;

const Signal = @FieldType(@typeInfo(@TypeOf(@import("p3").wasi.stdin.readViaStream)).@"fn".return_type.?, "0");

const Slot = struct {
    wake: ?Signal.Writer = null,
    generation: u32 = 0,
    used: bool = false,
    task_id: u32 = 0,
    repeating: bool = false,
    running: bool = false,
    cancelled: bool = false,
    data: *anyopaque = undefined,
    run: *const fn (Server, *anyopaque, Task) void = undefined,
    destroy: *const fn (*anyopaque) void = undefined,
};

var slots: std.ArrayList(Slot) = .empty;
var next_generation: u32 = 1;

// Pumpkin can already have queued a callback when cancelTask runs. Its ID
// must never dispatch a new occupant of the same slot.
fn registration() u32 {
    if (next_generation == id_bit) @panic("task registration IDs exhausted");
    defer next_generation += 1;
    return next_generation;
}

fn findRegistration(id: u32) ?u32 {
    for (slots.items, 0..) |s, index| {
        if (s.used and s.generation == id) return @intCast(index);
    }
    return null;
}

fn schedule(delay: Duration, period: ?Duration, comptime handler: anytype, data: anytype) Task {
    const T = @TypeOf(data);
    const glue = Glue(T, handler);

    const stored = abi.heap.create(T) catch @panic("OOM");
    stored.* = data;

    const index = for (slots.items, 0..) |s, i| {
        if (!s.used) break i;
    } else blk: {
        slots.append(abi.heap, .{}) catch @panic("OOM");
        break :blk slots.items.len - 1;
    };
    const s = &slots.items[index];
    s.* = .{
        .generation = registration(),
        .used = true,
        .repeating = period != null,
        .data = @ptrCast(stored),
        .run = glue.run,
        .destroy = glue.destroy,
    };
    const task: Task = .{ .slot = @intCast(index), .generation = s.generation };

    const handler_id = id_bit | task.generation;
    const task_id = if (period) |p|
        scheduler.scheduleRepeatingTask(handler_id, delay.ticks, @max(p.ticks, 1))
    else
        scheduler.scheduleDelayedTask(handler_id, delay.ticks);
    slots.items[index].task_id = task_id;
    return task;
}

fn Glue(comptime T: type, comptime handler: anytype) type {
    const params = @typeInfo(@TypeOf(handler)).@"fn".param_types.len;
    if (params < 1 or params > 3) @compileError("a task handler takes (Server), (Server, T) or (Server, *T, Task)");

    return struct {
        fn run(srv: Server, data: *anyopaque, task: Task) void {
            const value: *T = @ptrCast(@alignCast(data));
            switch (params) {
                1 => handler(srv),
                2 => handler(srv, value.*),
                else => handler(srv, value, task),
            }
        }

        fn destroy(data: *anyopaque) void {
            abi.heap.destroy(@as(*T, @ptrCast(@alignCast(data))));
        }
    };
}

fn slotOf(task: Task) ?*Slot {
    if (task.slot >= slots.items.len) return null;
    const s = &slots.items[task.slot];
    return if (s.used and s.generation == task.generation) s else null;
}

fn free(index: u32) void {
    const s = &slots.items[index];
    s.destroy(s.data);
    s.used = false;
}

/// Runs the task behind `handler_id`. `register` calls this for every task
/// handler id with `id_bit` set.
pub fn dispatch(handler_id: u32, srv: Server) void {
    const index = findRegistration(handler_id & ~id_bit) orelse return;
    const s = &slots.items[index];
    if (s.cancelled or s.running) return;

    const task: Task = .{ .slot = index, .generation = s.generation };
    s.running = true;
    active.?.slot = index;
    s.run(srv, s.data, task);
}

// Closing the write end wakes the suspended export in its own context.
// This pipe is entirely guest-local and never reads from the host's stdin.
fn arm(index: u32) void {
    const reader, const writer = Signal.pipe();
    abi.keep(Signal.Writer, writer);
    slots.items[index].wake = writer;
    const byte = abi.arena().create([1]u8) catch @panic("OOM");
    reader.readAsync(byte).continueWith(woken, {});
}

fn woken(_: @import("p3").stream.Error!usize, _: void) void {}

fn closeSignal(s: *Slot) void {
    const writer = s.wake orelse return;
    s.wake = null;
    abi.drop(Signal.Writer, writer);
}

fn cancelled(index: u32) bool {
    return slots.items[index].cancelled;
}

fn finish(index: u32) void {
    // A continuation may have scheduled more tasks, which can move the slots.
    const after_run = &slots.items[index];
    closeSignal(after_run);
    after_run.running = false;
    if (after_run.cancelled and after_run.repeating) scheduler.cancelTask(after_run.task_id);
    if (after_run.cancelled or !after_run.repeating) free(index);
}

/// Cancels every pending task. `register` calls this when the plugin unloads.
pub fn cancelAll() void {
    for (slots.items, 0..) |s, i| {
        if (!s.used) continue;
        if (s.running) {
            slots.items[i].cancelled = true;
            closeSignal(&slots.items[i]);
            continue;
        }
        scheduler.cancelTask(s.task_id);
        free(@intCast(i));
    }
}

extern "$root" fn @"[context-get-0]"() u32;
extern "$root" fn @"[context-set-0]"(value: u32) void;
extern "[export]$root" fn @"[task-return]handle-task"() void;
extern "[export]$root" fn @"[task-cancel]"() void;

const event_subtask = 1;
const event_cancel = 6;
const callback_wait = 2;
const callback_exit = 0;
const status_bits = 4;

const Invocation = struct {
    scope: abi.Scope = .{},
    slot: ?u32 = null,
    armed: bool = false,

    fn activate(self: *Invocation) Context {
        const previous: Context = .{ .scope = abi.activate(&self.scope), .invocation = active };
        active = self;
        return previous;
    }

    fn stopped(self: *Invocation) bool {
        return abi.calls().host_cancelled or (if (self.slot) |index| cancelled(index) else false);
    }
};

const Context = struct {
    scope: *abi.Scope,
    invocation: ?*Invocation,

    fn restore(self: Context) void {
        active = self.invocation;
        _ = abi.activate(self.scope);
    }
};

var active: ?*Invocation = null;

fn inTask() bool {
    const invocation = active orelse return false;
    // Nested exports share the arena but have their own continuation queues.
    return invocation.scope.frames.items.len == 1;
}

/// Installs the callback-style canonical ABI for scheduled tasks.
/// Each suspended invocation has its own context slot.
pub fn register(comptime handler: fn (u32, Server) void) void {
    const glue = struct {
        fn enter(id: u32, server: i32) callconv(.c) u32 {
            const invocation = abi.heap.create(Invocation) catch @panic("OOM");
            invocation.* = .{};
            const previous = invocation.activate();
            defer previous.restore();
            abi.beginCall();
            const srv = abi.liftArgs(struct { Server }, .{server})[0];
            handler(id, srv);
            return drive(invocation, srv);
        }

        fn wake(event: u32, handle: u32, status: u32) callconv(.c) u32 {
            const invocation: *Invocation = @ptrFromInt(@"[context-get-0]"());
            const previous = invocation.activate();
            defer previous.restore();
            abi.resumeTask();
            if (event >= event_subtask and event < event_cancel) abi.calls().notify(event, handle, status);
            if (event == event_cancel) abi.calls().host_cancelled = true;
            return drive(invocation, null);
        }

        fn drive(invocation: *Invocation, initial: ?Server) u32 {
            // A continuation can register more work or re-enter the plugin.
            while (!invocation.stopped()) {
                const next = abi.calls().pop() orelse break;
                next.run(next);
            }
            const calls = abi.calls();
            if (!invocation.stopped() and calls.waiting > @as(usize, @intFromBool(invocation.armed))) {
                if (!invocation.armed) {
                    if (invocation.slot) |index| {
                        arm(index);
                        invocation.armed = true;
                    }
                }
                // The host admits one root call at a time. Release it before
                // waiting so another export can cancel this invocation.
                if (initial) |srv| {
                    srv.deinit();
                    @"[task-return]handle-task"();
                }
                abi.suspendTask();
                @"[context-set-0]"(@intFromPtr(invocation));
                return (abi.calls().set << status_bits) | callback_wait;
            }
            const host_cancelled = calls.host_cancelled;
            if (invocation.slot) |index| finish(index);
            abi.endCall();
            invocation.scope.deinit();
            abi.heap.destroy(invocation);
            if (initial != null) {
                if (host_cancelled) @"[task-cancel]"() else @"[task-return]handle-task"();
            }
            return callback_exit;
        }
    };
    @export(&glue.enter, .{ .name = "[async-lift]handle-task" });
    @export(&glue.wake, .{ .name = "[callback][async-lift]handle-task" });
}

test "a delayed dispatch cannot run the next occupant of a recycled slot" {
    const previous = registration();
    try slots.append(std.testing.allocator, .{ .used = true, .generation = previous });
    defer {
        slots.deinit(std.testing.allocator);
        slots = .empty;
    }
    try std.testing.expectEqual(0, findRegistration(previous).?);
    slots.items[0].generation = registration();
    try std.testing.expectEqual(null, findRegistration(previous));
    try std.testing.expectEqual(0, findRegistration(slots.items[0].generation).?);
}

test "a nested export cannot attach continuations to its caller's task" {
    var invocation: Invocation = .{};
    defer invocation.scope.deinit();
    const previous = invocation.activate();
    defer previous.restore();
    abi.beginCall();
    defer abi.endCall();
    try std.testing.expect(inTask());
    abi.beginCall();
    try std.testing.expect(!inTask());
    abi.endCall();
    try std.testing.expect(inTask());
}
