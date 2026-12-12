//! Start independent host calls together and yield a scheduled task to Pumpkin.

const std = @import("std");
const pumpkin = @import("pumpkin");
const tasks = pumpkin.tasks;

pub const std_options: std.Options = .{ .logFn = pumpkin.logFn };
pub const metadata: pumpkin.Metadata = .{
    .name = "example-async",
    .version = "0.1.0",
    .description = "Reports item and enchantment information on startup.",
};

pub fn onLoad(_: pumpkin.Context) !void {
    const stack = pumpkin.item_stack.ItemStack.init("minecraft:stone", 2);
    const key = stack.getRegistryKeyAsync();
    const count = stack.getCountAsync();
    std.log.info("Stack of {d} {s}", .{ try count.wait(), try key.wait() });

    _ = tasks.after(.fromTicks(1), inspect, {});
}

fn inspect(server: pumpkin.Server) void {
    tasks.then(server.getAllEnchantmentIdsAsync(), report, server.getMinecraftVersion());
}

fn report(ids: []const []const u8, version: []const u8) void {
    std.log.info("Minecraft {s} has {d} enchantments", .{ version, ids.len });
}

comptime {
    pumpkin.register(@This());
}
