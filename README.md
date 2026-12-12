# Pumpkin API for Zig

Build WebAssembly components for Pumpkin with Zig. This branch targets only `pumpkin:plugin@0.2.0`. Match your server to the [WIT revision](wit) used by the bindings.

[Migrating from v0.1 to v0.2](https://docs.pumpkinmc.org/plugin-dev/zig/migration)

## Requirements

- [Zig](https://ziglang.org/download/) 0.17.1
- [`wasm-tools`](https://github.com/bytecodealliance/wasm-tools) in your `PATH`

## Setup

Choose a release built against the v0.2 plugin API. The Zig package and the plugin API have separate version numbers.

```sh
zig fetch --save "git+https://github.com/Pumpkin-MC/pumpkin-api-zig#<release-tag>"
```

The [releases](https://github.com/Pumpkin-MC/pumpkin-api-zig/releases) list every version, and to update you run the command again with the new one. `main` contains unreleased changes. If you are working on the API itself, point the dependency at a local checkout instead:

```zig
.dependencies = .{
    .pumpkin_api_zig = .{ .path = "../pumpkin-api-zig" },
},
```

Then create a `build.zig`:

```zig
const std = @import("std");
const pumpkin_api = @import("pumpkin_api_zig");

pub fn build(b: *std.Build) void {
    _ = pumpkin_api.addPlugin(b, b.dependency("pumpkin_api_zig", .{}), .{
        .name = "my-plugin",
        .root_source_file = b.path("src/main.zig"),
    });
}
```

`zig build` produces `zig-out/my-plugin.wasm`. Copy it into the server's `plugins` folder and restart the server.

### Dependencies

Other Zig packages are added through `.imports`. They have to be built for the same target as the plugin, which `pumpkin_api.target(b)` returns:

```zig
const std = @import("std");
const pumpkin_api = @import("pumpkin_api_zig");

pub fn build(b: *std.Build) void {
    const sqlite = b.dependency("sqlite", .{
        .target = pumpkin_api.target(b),
        .optimize = .ReleaseSmall,
    });

    _ = pumpkin_api.addPlugin(b, b.dependency("pumpkin_api_zig", .{}), .{
        .name = "my-plugin",
        .root_source_file = b.path("src/main.zig"),
        .imports = &.{.{ .name = "sqlite", .module = sqlite.module("sqlite") }},
    });
}
```

`addPlugin` also returns the plugin's root module, for anything else the build needs, such as C sources of your own:

```zig
const plugin = pumpkin_api.addPlugin(b, api, .{ ... });
plugin.module.addCSourceFile(.{ .file = b.path("src/helper.c") });
plugin.module.link_libc = true;
```

C libraries work too, including ones that link libc, since Zig builds them against wasi-libc. What a library can't use is anything WASI doesn't provide to plugins, such as threads or child processes.

## A plugin

```zig
const std = @import("std");
const pumpkin = @import("pumpkin");
const cmd = pumpkin.cmd;
const msg = pumpkin.msg;

pub const std_options: std.Options = .{ .logFn = pumpkin.logFn };

const MyPlugin = struct {
    pub const metadata: pumpkin.Metadata = .{
        .name = "my-plugin",
        .version = "0.1.0",
        .authors = &.{"You"},
        .description = "Says hello.",
    };

    pub const events = .{
        .player_join = onJoin,
    };

    pub const commands: []const cmd.Spec = &.{.{
        .names = &.{ "hello", "hi" },
        .description = "Says hello.",
        .permission = "my-plugin:command.hello",
        .run = hello,
    }};

    pub fn onLoad(_: pumpkin.Context) !void {
        std.log.info("loaded", .{});
    }

    fn onJoin(_: pumpkin.Server, ev: *pumpkin.EventData(.player_join)) void {
        ev.join_message = msg.build(&.{
            .{ .text = "+ ", .color = .green, .bold = true },
            .{ .text = ev.player.getName(), .color = .yellow },
        });
    }

    fn hello(sender: cmd.Sender, _: pumpkin.Server, _: cmd.Args) cmd.Result {
        sender.sendMessage(msg.fmt(.gold, "Hello, {s}!", .{sender.getName()}));
        return cmd.ok(1);
    }
};

comptime {
    pumpkin.register(MyPlugin);
}
```

[`examples/`](examples) has a small plugin for each part of the API, and `zig build` builds them all into `zig-out/`:

| Example | Shows |
| --- | --- |
| [`hello`](examples/hello.zig) | Events, a command and styled text |
| [`heal`](examples/heal.zig) | Command arguments read with `cmd.typed` |
| [`menu`](examples/menu.zig) | Inventory menus with buttons, and a trash can with free slots |
| [`config`](examples/config.zig) | A TOML config file that can be reloaded |
| [`dns`](examples/dns.zig) | Looking up the addresses of a host name |
| [`http`](examples/http.zig) | A TCP connection with a timeout and a plain HTTP request |
| [`https`](examples/https.zig) | HTTPS with `std.http.Client` |
| [`tcp-server`](examples/tcp-server.zig) | A TCP server that bridges the chat, polled from a task |
| [`udp`](examples/udp.zig) | Receiving and answering UDP datagrams |
| [`async`](examples/async.zig) | Start host calls together and resume a task when results arrive |
| [`tasks`](examples/tasks.zig) | Delayed and repeating tasks that carry a value |
| [`items`](examples/items.zig) | Building, editing and recognizing items, and giving and taking them |
| [`store`](examples/store.zig) | Data kept for every player in a file of its own |
| [`prompt`](examples/prompt.zig) | Questions answered in chat and choices to click |
| [`vault`](examples/vault.zig) | Personal storage with a page selector, usage indicators and configurable capacity |
| [`realm`](examples/realm) | An economy built with every helper: shop, daily rewards, payments, cheques and coin rushes |
| [`nettest`](examples/nettest.zig) | Runs every networking path with `/nettest` and reports each one |
| [`wasitest`](examples/wasitest.zig) | Exercises the Preview 1 adapter, wasi-libc, async I/O and a 1 MiB benchmark |

## Working on the bindings

```sh
git submodule update --init
zig build test   # unit tests for the SDK and examples
zig build check  # compiles every generated binding
zig build gen    # regenerates src/bindings/
```

[CONTRIBUTING.md](CONTRIBUTING.md) explains how the repository is laid out and what a pull request needs.

The Pumpkin bindings are generated from the `wit` submodule, [pumpkin-plugin-wit](https://github.com/Pumpkin-MC/pumpkin-plugin-wit).

[zig-wasi-p3](https://github.com/MegalithOfficial/zig-wasi-p3) provides the WIT generator, WASI bindings and Preview 1 adapter. Zig fetches the revision pinned in `build.zig.zon` when you build a plugin.

To make a release, set the new version in `build.zig.zon`, commit it and push a matching tag such as `v0.1.0`. The Release workflow checks that the tag and `build.zig.zon` agree, runs the tests, and publishes a GitHub release with the example plugins and the plugin API revision it was built against.
