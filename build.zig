const std = @import("std");
const p3 = @import("zig_wasi_p3");
const manifest: struct {
    name: @EnumLiteral(),
    version: []const u8,
    fingerprint: u64,
    minimum_zig_version: []const u8,
    dependencies: struct { zig_wasi_p3: struct { url: []const u8, hash: []const u8 } },
    paths: []const []const u8,
} = @import("build.zig.zon");

pub const PluginOptions = struct {
    name: []const u8,
    root_source_file: std.Build.LazyPath,
    optimize: std.builtin.OptimizeMode = .ReleaseSmall,
    imports: []const std.Build.Module.Import = &.{},
};

pub const Plugin = struct {
    /// The plugin's root module, for adding imports, C sources or libc.
    module: *std.Build.Module,
    install: *std.Build.Step.InstallFile,
};

fn buildOptions(b: *std.Build) *std.Build.Step.Options {
    const options = b.addOptions();
    options.addOption([]const u8, "version", manifest.version);
    return options;
}

/// The target plugins and their dependencies are built for.
pub fn target(b: *std.Build) std.Build.ResolvedTarget {
    return p3.target(b);
}

/// Builds a plugin and installs `<name>.wasm`, ready to be dropped into the
/// server's `plugins` folder. Needs `wasm-tools` in PATH.
///
/// `api` is this package as the caller sees it:
///   const api = b.dependency("pumpkin_api_zig", .{});
pub fn addPlugin(b: *std.Build, api: *std.Build.Dependency, options: PluginOptions) Plugin {
    return addPluginFrom(b, api.builder, options);
}

fn addPluginFrom(b: *std.Build, api: *std.Build, options: PluginOptions) Plugin {
    const component = p3.addComponent(b, api.dependency("zig_wasi_p3", .{}), .{
        .name = options.name,
        .root_source_file = options.root_source_file,
        .wit = api.path("src/bindings/plugin.wit"),
        .optimize = options.optimize,
    });
    const pumpkin = api.createModule(.{
        .root_source_file = api.path("src/pumpkin.zig"),
        .target = target(b),
        .optimize = options.optimize,
    });
    pumpkin.addOptions("build_options", buildOptions(api));
    // Handles and continuations must belong to the component's single ABI scope.
    for ([_][]const u8{ "p3", "wit" }) |name|
        pumpkin.addImport(name, component.module.import_table.get(name).?);
    component.module.addImport("pumpkin", pumpkin);
    for (options.imports) |item| component.module.addImport(item.name, item.module);
    return .{ .module = component.module, .install = component.install };
}

fn addBindings(b: *std.Build, module: *std.Build.Module) void {
    const dep = b.dependency("zig_wasi_p3", .{});
    const runtime = b.createModule(.{
        .root_source_file = dep.path("src/root.zig"),
        .target = module.resolved_target,
        .optimize = module.optimize,
    });
    const wit = b.createModule(.{
        .root_source_file = b.path("src/bindings/pumpkin.zig"),
        .target = module.resolved_target,
        .optimize = module.optimize,
    });
    wit.addImport("p3", runtime);
    module.addImport("p3", runtime);
    module.addImport("wit", wit);
}

pub fn build(b: *std.Build) void {
    for ([_][]const u8{ "hello", "heal", "menu", "config", "dns", "http", "https", "tcp-server", "udp", "tasks", "async", "items", "store", "prompt", "vault", "nettest" }) |example| {
        _ = addPluginFrom(b, b, .{
            .name = b.fmt("example-{s}", .{example}),
            .root_source_file = b.path(b.fmt("examples/{s}.zig", .{example})),
        });
    }
    _ = addPluginFrom(b, b, .{
        .name = "example-realm",
        .root_source_file = b.path("examples/realm/main.zig"),
    });

    const wasitest = addPluginFrom(b, b, .{ .name = "example-wasitest", .root_source_file = b.path("examples/wasitest.zig") });
    wasitest.module.link_libc = true;
    wasitest.module.addCSourceFile(.{ .file = b.path("examples/wasitest.c") });
    b.step("wasitest", "Build the WASI compatibility probe").dependOn(&wasitest.install.step);

    const test_step = b.step("test", "Run unit tests");
    const example_api = b.createModule(.{ .root_source_file = b.path("src/pumpkin.zig"), .target = b.graph.host });
    addBindings(b, example_api);
    example_api.addOptions("build_options", buildOptions(b));
    const tests = b.addTest(.{ .root_module = example_api });
    test_step.dependOn(&b.addRunArtifact(tests).step);
    for ([_][]const u8{ "examples/vault.zig", "examples/realm/main.zig" }) |path| {
        const example_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(path),
                .target = b.graph.host,
                .imports = &.{.{ .name = "pumpkin", .module = example_api }},
            }),
        });
        test_step.dependOn(&b.addRunArtifact(example_tests).step);
    }

    const check = b.addObject(.{
        .name = "check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/check.zig"),
            .target = target(b),
            .optimize = .ReleaseSmall,
        }),
    });
    addBindings(b, check.root_module);
    b.step("check", "Compile every generated binding").dependOn(&check.step);

    const generator = b.addExecutable(.{
        .name = "wit-zig",
        .root_module = b.createModule(.{
            .root_source_file = b.dependency("zig_wasi_p3", .{}).path("tools/gen.zig"),
            .target = b.graph.host,
        }),
    });
    const merge = b.addSystemCommand(&.{ "wasm-tools", "component", "wit", "-o", "src/bindings/plugin.wit" });
    merge.addDirectoryArg(b.path("wit/v0.2"));
    merge.setCwd(b.path("."));
    merge.has_side_effects = true;

    const dump = b.addSystemCommand(&.{ "wasm-tools", "component", "wit", "--json" });
    dump.addFileArg(b.path("src/bindings/plugin.wit"));
    dump.step.dependOn(&merge.step);
    const generate = b.addRunArtifact(generator);
    generate.addFileArg(dump.captureStdOut(.{}));
    generate.addArgs(&.{ "src/bindings", "pumpkin", "p3" });
    generate.setCwd(b.path("."));
    generate.has_side_effects = true;
    const fmt = b.addFmt(.{ .paths = &.{b.path("src/bindings")} });
    fmt.step.dependOn(&generate.step);
    b.step("gen", "Regenerate Pumpkin bindings from wit/v0.2").dependOn(&fmt.step);
}
