//! Zig bindings for Pumpkin's plugin API.
//!
//! The namespaces below mirror the WIT interfaces one to one and are generated.
//! What's written by hand here is the glue a plugin needs to get going:
//! `register`, typed event and task handlers, `cmd` for commands, `msg` for
//! text components, `menu` for inventory menus, `http` and `net` for
//! networking, `config` for config files, `store` for data kept per player,
//! `prompt` for questions in chat, `tasks` for scheduled work, `item` for item
//! stacks and `std.log` support.
//!
//! Whatever the API hands out is only good until the current callback returns:
//! strings, slices and records live in a per-call arena and handles are
//! released along with it. Call `keep` on a handle to hold on to it, from then
//! on it is yours to `deinit`. Functions that take a handle over are marked
//! "Consumes" in their docs.

const std = @import("std");

pub const wasi = @import("p3").wasi;
pub const abi = @import("p3").abi;
pub const cmd = @import("api/cmd.zig");
pub const msg = @import("api/msg.zig");
pub const menu = @import("api/menu.zig");
pub const http = @import("api/http.zig");
pub const files = @import("api/files.zig");
pub const net = @import("api/net.zig");
pub const config = @import("api/config.zig");
pub const tasks = @import("api/tasks.zig");
pub const item = @import("api/item.zig");
pub const store = @import("api/store.zig");
pub const prompt = @import("api/prompt.zig");
const wit = @import("wit");

pub const advancement = wit.advancement;
pub const attributes = wit.attributes;
pub const bedrock_packets = wit.bedrock_packets;
pub const biomes = wit.biomes;
pub const block_entity = wit.block_entity;
pub const boss_bar = wit.boss_bar;
pub const command = wit.command;
pub const common = wit.common;
pub const context = wit.context;
pub const damage_types = wit.damage_types;
pub const data_components = wit.data_components;
pub const datapack = wit.datapack;
pub const display = wit.display;
pub const enchantments = wit.enchantments;
pub const entity = wit.entity;
pub const entity_statuses = wit.entity_statuses;
pub const entity_types = wit.entity_types;
pub const event = wit.event;
pub const forms = wit.forms;
pub const gametest = wit.gametest;
pub const game_events = wit.game_events;
pub const game_rules = wit.game_rules;
pub const gui = wit.gui;
pub const i18n = wit.i18n;
pub const inventory = wit.inventory;
pub const ipc = wit.ipc;
pub const item_stack = wit.item_stack;
pub const java_dialogs = wit.java_dialogs;
pub const java_packets = wit.java_packets;
pub const logging = wit.logging;
pub const particles = wit.particles;
pub const permission = wit.permission;
pub const player = wit.player;
pub const potions = wit.potions;
pub const recipe = wit.recipe;
pub const scheduler = wit.scheduler;
pub const scoreboard = wit.scoreboard;
pub const screens = wit.screens;
pub const server = wit.server;
pub const sounds = wit.sounds;
pub const statistics = wit.statistics;
pub const status_effect = wit.status_effect;
pub const text = wit.text;
pub const uuid = wit.uuid;
pub const world = wit.world;

/// The plugin's name from its metadata, set when the plugin starts.
pub var plugin_name: []const u8 = "";

/// The version of these bindings the plugin was built with.
pub const version: []const u8 = @import("build_options").version;

pub const Context = context.Context;
pub const Server = server.Server;
pub const Player = player.Player;
pub const Entity = world.Entity;
pub const World = world.World;
pub const TextComponent = text.TextComponent;
pub const Event = event.Event;
pub const EventType = event.EventType;
pub const EventPriority = event.EventPriority;
pub const CommandSender = command.CommandSender;
pub const ConsumedArgs = command.ConsumedArgs;
pub const CommandError = command.CommandError;
pub const CommandResult = abi.Result(i32, CommandError);

pub const Metadata = struct {
    name: []const u8,
    version: []const u8,
    authors: []const []const u8 = &.{},
    description: []const u8 = "",
    dependencies: []const []const u8 = &.{},
    permissions: []const []const u8 = &.{},
};

/// The `std.Io` to pass to file and network calls.
pub const io = @import("p3").io;

/// Plug this into `std_options.logFn` to route `std.log` to the server console.
pub fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    const prefix = if (scope == .default) "" else "(" ++ @tagName(scope) ++ ") ";
    const message = std.fmt.allocPrint(abi.arena(), prefix ++ format, args) catch return;
    logging.log(switch (level) {
        .err => .@"error",
        .warn => .warn,
        .info => .info,
        .debug => .debug,
    }, message);
}

pub const EventOptions = struct {
    priority: EventPriority = .normal,
    /// Whether the server waits for the handler before carrying on.
    /// Changes made to the event are only seen when this is set.
    blocking: bool = true,
};

fn eventMethod(comptime prefix: []const u8, comptime kind: EventType) []const u8 {
    comptime {
        var name: []const u8 = prefix;
        var parts = std.mem.tokenizeScalar(u8, @tagName(kind), '_');
        while (parts.next()) |part| name = name ++ &[_]u8{std.ascii.toUpper(part[0])} ++ part[1..];
        return name;
    }
}

pub fn EventData(comptime kind: EventType) type {
    const getter = @field(Event, eventMethod("get", kind));
    return @FieldType(@typeInfo(@TypeOf(getter)).@"fn".return_type.?, "ok");
}

/// Registers a typed event handler. Only blocking handlers can change the event.
pub fn on(
    ctx: Context,
    comptime event_type: EventType,
    comptime handler: fn (Server, *EventData(event_type)) void,
    options: EventOptions,
) void {
    const glue = struct {
        fn dispatch(srv: Server, ev: Event, comptime blocking: bool) void {
            var data = switch (@field(Event, eventMethod("get", event_type))(ev)) {
                .ok => |payload| payload,
                .err => return std.log.err("Cannot read {t}", .{event_type}),
            };
            if (blocking and @hasField(@TypeOf(data), "player")) {
                const original: ?Player = data.player;
                handler(srv, &data);
                refreshPlayer(&data, original, ev, @field(Event, eventMethod("get", event_type))) catch
                    return std.log.err("Cannot refresh {t}", .{event_type});
            } else handler(srv, &data);
            if (blocking and @field(Event, eventMethod("set", event_type))(ev, data) == .err)
                std.log.err("Cannot update {t}", .{event_type});
        }

        fn write(srv: Server, ev: Event) void {
            dispatch(srv, ev, true);
        }

        fn read(srv: Server, ev: Event) void {
            dispatch(srv, ev, false);
        }
    };
    const callback: *const EventDispatch = if (options.blocking) &glue.write else &glue.read;
    ctx.registerEvent(handlerId(callback), event_type, options.priority, options.blocking);
}

// The setter consumes the payload. Refresh only a retained, unchanged
// player so the plugin keeps its handle without losing edits to other fields.
fn refreshPlayer(data: anytype, original: anytype, ev: anytype, comptime read: anytype) error{Unavailable}!void {
    const value = original orelse return;
    if (data.player != value or abi.isTracked(@TypeOf(value), value)) return;
    const fresh = read(ev);
    if (fresh == .err) return error.Unavailable;
    data.player = fresh.ok.player;
}

const EventDispatch = fn (Server, Event) void;

pub const CommandHandler = fn (CommandSender, Server, ConsumedArgs) CommandResult;
pub const SuggestionHandler = fn (CommandSender, Server, command.SuggestionRequest) command.CommandSuggestions;
pub const TaskHandler = fn (Server) void;
pub const GenerateHandler = fn (world.GenerationPhase, world.ChunkBuffer) void;

pub const AiGoal = struct {
    canStart: *const fn (Server, Entity) bool,
    shouldContinue: *const fn (Server, Entity) bool,
    start: *const fn (Server, Entity) void = noop,
    tick: *const fn (Server, Entity) void = noop,
    stop: *const fn (Server, Entity) void = noop,

    fn noop(_: Server, _: Entity) void {}
};

/// The server hands ids back untouched, so an id is simply the address of the
/// handler. Works for every `*-with-handler-id` style function in the API,
/// pass a pointer to a function of the matching `*Handler` type or to a
/// static `AiGoal`.
pub fn handlerId(handler: anytype) u32 {
    return @intFromPtr(handler);
}

pub fn runLater(comptime handler: TaskHandler, delay_ticks: u64) u32 {
    return scheduler.scheduleDelayedTask(handlerId(&handler), delay_ticks);
}

pub fn runEvery(comptime handler: TaskHandler, delay_ticks: u64, period_ticks: u64) u32 {
    return scheduler.scheduleRepeatingTask(handlerId(&handler), delay_ticks, period_ticks);
}

/// Registers what `Plugin.events` lists, each entry being `.event_name = handler`
/// or `.event_name = .{ handler, EventOptions{...} }`.
fn registerEvents(comptime Plugin: type, ctx: Context) void {
    const table = Plugin.events;
    inline for (@typeInfo(@TypeOf(table)).@"struct".field_names) |name| {
        if (!@hasField(EventType, name)) @compileError("no event called '" ++ name ++ "'");
        const event_type = @field(EventType, name);
        const entry = @field(table, name);
        if (@typeInfo(@TypeOf(entry)) == .@"fn") {
            on(ctx, event_type, entry, .{});
        } else {
            on(ctx, event_type, entry[0], entry[1]);
        }
    }
}

/// Exports the plugin world for `Plugin`. Call it from a `comptime` block.
///
/// `Plugin` needs a `pub const metadata: Metadata` and can have any of
///   pub const events = .{ .player_join = onJoin, ... }
///   pub const commands: []const cmd.Spec = &.{ ... }
///   pub fn onLoad(ctx: Context) !void
///   pub fn onUnload(ctx: Context) !void
///   pub fn onIpcMessage(sender: ipc.PluginId, message: ipc.IpcMessage) abi.Result(ipc.IpcMessage, []const u8)
///
/// Events and commands are registered before `onLoad` runs.
pub fn register(comptime Plugin: type) void {
    if (@import("builtin").cpu.arch == .wasm32) @import("p3").preview1.register();
    if (@hasDecl(Plugin, "commands")) {
        @setEvalBranchQuota(100_000);
        const specs: []const cmd.Spec = Plugin.commands;
        for (specs) |spec| {
            if (cmd.findUnsupported(spec.then)) |node| @compileError(std.fmt.comptimePrint(
                "/{s}: the server doesn't support the argument type .{s} of '{s}', see cmd.isSupported",
                .{ spec.names[0], @tagName(node.kind.argument.type), node.kind.argument.name },
            ));
        }
    }
    const glue = struct {
        // Pumpkin releases the scheduler's server resource at task.return.
        // Use a separate server reference for continuations after that point.
        var task_server: ?Server = null;

        fn initPlugin() void {
            plugin_name = Plugin.metadata.name;
        }

        fn getMetadata() wit.metadata.PluginMetadata {
            const meta: Metadata = Plugin.metadata;
            return .{
                .name = meta.name,
                .version = meta.version,
                .authors = meta.authors,
                .description = meta.description,
                .dependencies = meta.dependencies,
                .permissions = meta.permissions,
            };
        }

        fn onLoad(ctx: Context) abi.Result(void, []const u8) {
            if (@import("builtin").link_libc and @import("builtin").os.tag == .wasi) @import("p3").preview1.initLibc();
            if (@hasDecl(Plugin, "events")) registerEvents(Plugin, ctx);
            if (@hasDecl(Plugin, "commands")) {
                const specs: []const cmd.Spec = Plugin.commands;
                for (specs) |spec| cmd.register(ctx, spec) catch |err| return .{ .err = @errorName(err) };
            }
            const result = lifecycle("onLoad", ctx);
            if (result == .ok) {
                task_server = ctx.getServer();
                task_server.?.keep();
            }
            return result;
        }

        fn onUnload(ctx: Context) abi.Result(void, []const u8) {
            defer if (task_server) |value| {
                value.deinit();
                task_server = null;
            };
            defer tasks.cancelAll();
            defer store.flushAll();
            defer net.closeAll();
            defer http.deinit();
            return lifecycle("onUnload", ctx);
        }

        fn lifecycle(comptime name: []const u8, ctx: Context) abi.Result(void, []const u8) {
            if (!@hasDecl(Plugin, name)) return .ok;
            @field(Plugin, name)(ctx) catch |err| return .{ .err = @errorName(err) };
            return .ok;
        }

        fn handleEvent(id: u32, srv: Server, ev: abi.Borrowed(Event)) void {
            handlerFromId(EventDispatch, id)(srv, ev.handle);
        }

        fn invokeVoid(callback: gametest.VoidCallbackId) void {
            handlerFromId(fn () void, callback.id)();
        }

        fn invokeTest(callback: gametest.TestCallbackId, value: gametest.Test) void {
            handlerFromId(fn (gametest.Test) void, callback.id)(value);
        }

        fn invokeAsyncTest(callback: gametest.AsyncTestCallbackId, value: gametest.Test) void {
            handlerFromId(fn (gametest.Test) void, callback.id)(value);
        }

        fn invokeBlockPredicate(callback: gametest.BlockPredicateCallbackId, block: gametest.BlockPermutation) bool {
            return handlerFromId(fn (gametest.BlockPermutation) bool, callback.id)(block);
        }

        fn invokeEntityPredicate(callback: gametest.EntityPredicateCallbackId, mob: abi.Borrowed(Entity)) bool {
            return handlerFromId(fn (Entity) bool, callback.id)(mob.handle);
        }

        fn handleCommand(id: u32, sender: CommandSender, srv: Server, args: ConsumedArgs) CommandResult {
            return handlerFromId(CommandHandler, id)(sender, srv, args);
        }

        fn handleCommandSuggestion(
            id: u32,
            sender: CommandSender,
            srv: Server,
            request: command.SuggestionRequest,
        ) command.CommandSuggestions {
            return handlerFromId(SuggestionHandler, id)(sender, srv, request);
        }

        fn handleTask(id: u32, _: Server) void {
            const srv = task_server orelse return;
            if (id & tasks.id_bit != 0) return tasks.dispatch(id, srv);
            handlerFromId(TaskHandler, id)(srv);
        }

        fn handleIpcMessage(sender: ipc.PluginId, message: ipc.IpcMessage) abi.Result(ipc.IpcMessage, []const u8) {
            if (@hasDecl(Plugin, "onIpcMessage")) return Plugin.onIpcMessage(sender, message);
            return .{ .err = "this plugin does not take messages" };
        }

        fn aiCanStart(id: u32, srv: Server, mob: Entity) bool {
            return goalFromId(id).canStart(srv, mob);
        }

        fn aiShouldContinue(id: u32, srv: Server, mob: Entity) bool {
            return goalFromId(id).shouldContinue(srv, mob);
        }

        fn aiStart(id: u32, srv: Server, mob: Entity) void {
            goalFromId(id).start(srv, mob);
        }

        fn aiTick(id: u32, srv: Server, mob: Entity) void {
            goalFromId(id).tick(srv, mob);
        }

        fn aiStop(id: u32, srv: Server, mob: Entity) void {
            goalFromId(id).stop(srv, mob);
        }

        fn handleGeneratePhase(id: u32, phase: world.GenerationPhase, chunk: world.ChunkBuffer) void {
            handlerFromId(GenerateHandler, id)(phase, chunk);
        }
    };

    const exports = wit.exports;
    exports.initPlugin(glue.initPlugin);
    exports.getMetadata(glue.getMetadata);
    exports.onLoad(glue.onLoad);
    exports.onUnload(glue.onUnload);
    exports.handleEvent(glue.handleEvent);
    exports.invokeVoid(glue.invokeVoid);
    exports.invokeTest(glue.invokeTest);
    exports.invokeAsyncTest(glue.invokeAsyncTest);
    exports.invokeBlockPredicate(glue.invokeBlockPredicate);
    exports.invokeEntityPredicate(glue.invokeEntityPredicate);
    exports.handleCommand(glue.handleCommand);
    exports.handleCommandSuggestion(glue.handleCommandSuggestion);
    tasks.register(glue.handleTask);
    exports.handleIpcMessage(glue.handleIpcMessage);
    exports.handleAiGoalCanStart(glue.aiCanStart);
    exports.handleAiGoalShouldContinue(glue.aiShouldContinue);
    exports.handleAiGoalStart(glue.aiStart);
    exports.handleAiGoalTick(glue.aiTick);
    exports.handleAiGoalStop(glue.aiStop);
    exports.handleGeneratePhase(glue.handleGeneratePhase);
}

fn handlerFromId(comptime Fn: type, id: u32) *const Fn {
    return @ptrFromInt(id);
}

fn goalFromId(id: u32) *const AiGoal {
    return @ptrFromInt(id);
}

test {
    _ = cmd;
    _ = tasks;
    _ = config;
    _ = store;
}

test "every event has matching read and write payloads" {
    comptime {
        @setEvalBranchQuota(2_000_000);
        for (@typeInfo(EventType).@"enum".field_names) |name| {
            const kind = @field(EventType, name);
            const setter = @field(Event, eventMethod("set", kind));
            const signature: fn (Event, EventData(kind)) abi.Result(void, void) = setter;
            _ = signature;
        }
    }
}

test "blocking event writeback preserves a retained player and the handler edits" {
    const Mock = struct {
        const Handle = enum(u32) {
            _,
            pub const resource_drop = &drop;
            fn drop(_: i32) callconv(.c) void {}
        };
        player: ?Handle,
        cancelled: bool,

        fn read(_: void) abi.Result(@This(), void) {
            return .{ .ok = .{ .player = @fromBackingInt(2), .cancelled = false } };
        }
    };
    abi.beginCall();
    defer abi.endCall();
    const original: ?Mock.Handle = @fromBackingInt(1);
    var data = Mock{ .player = original, .cancelled = true };
    abi.track(Mock.Handle, original.?);
    try refreshPlayer(&data, original, {}, Mock.read);
    try std.testing.expectEqual(original, data.player);
    abi.keep(Mock.Handle, original.?);
    try refreshPlayer(&data, original, {}, Mock.read);
    try std.testing.expectEqual(2, @backingInt(data.player.?));
    try std.testing.expect(data.cancelled);
    data.player = null;
    try refreshPlayer(&data, original, {}, Mock.read);
    try std.testing.expectEqual(null, data.player);
}
