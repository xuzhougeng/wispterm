//! `wisptermctl host`, `pair`, `add` and `unpair`: setting device control up
//! from the command line, on either side, without the app's windows.
//!
//! A pairing code is a key to the other machine's terminals. It goes to the
//! clipboard and comes from there, so that a script or an agent can run these
//! commands without the code passing through its transcript; `--print` and
//! standard input are for a machine without a clipboard. It is never taken as
//! an argument: arguments end up in shell histories.
//! Spec: docs/protocols/device-control.md
const std = @import("std");
const builtin = @import("builtin");
const app_io = @import("../runtime.zig");
const protocol = @import("protocol.zig");
const pairing = @import("pairing.zig");
const peers_mod = @import("peers.zig");
const remote_link = @import("remote_link.zig");
const setup = @import("setup.zig");
const setup_args = @import("setup_args.zig");
const remote_endpoint = @import("../remote_endpoint.zig");
const config_text = @import("../config_text.zig");
const platform_dirs = @import("../platform/dirs.zig");
const platform_atomic_file = @import("../platform/atomic_file.zig");
const platform_device_name = @import("../platform/device_name.zig");
const clipboard_command = @import("../platform/clipboard_command.zig");

const max_config_bytes = 1024 * 1024;
const max_code_bytes = 8 * 1024;
/// As deep as the app follows `config-file`.
const max_include_depth = 8;

/// What the commands touch besides the config file. Tests replace it.
pub const Env = struct {
    wires: remote_link.WireFactory,
    clock: remote_link.Clock = .{},
    store: pairing.Store = pairing.file_store,
    copy_fn: *const fn (text: []const u8) clipboard_command.Error!void = clipboard_command.copy,
    paste_fn: *const fn (allocator: std.mem.Allocator, max_bytes: usize) clipboard_command.Error![]u8 = clipboard_command.paste,
    input_fn: *const fn (allocator: std.mem.Allocator, what: []const u8) anyerror![]u8 = readSecret,
    /// Whether WispTerm can be controlled on this system: it needs a relay
    /// connection (platform/remote_transport.zig).
    can_host: bool = builtin.os.tag == .windows or builtin.os.tag == .macos,
    out: *std.Io.Writer,
    err: *std.Io.Writer,

    fn fail(self: Env, comptime fmt: []const u8, args: anytype) !u8 {
        try self.err.print("wisptermctl: " ++ fmt ++ "\n", args);
        return 1;
    }

    fn note(self: Env, comptime fmt: []const u8, args: anytype) !void {
        try self.err.print("wisptermctl: " ++ fmt ++ "\n", args);
    }
};

/// Run one command. Returns the exit code. `a` is an arena.
pub fn run(a: std.mem.Allocator, env: Env, command: setup_args.Command) !u8 {
    return switch (command) {
        .host_enable => |c| hostEnable(a, env, c),
        .host_disable => |c| hostDisable(a, env, c.config),
        .host_status => |c| hostStatus(a, env, c.config),
        .pair => |c| pair(a, env, c),
        .add => |c| add(a, env, c),
        .unpair => |c| unpair(a, env, c.name, c.side),
    } catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.ConfigNotFound => env.fail("no such config file", .{}),
        error.ConfigUnreadable => env.fail("cannot read the WispTerm config file", .{}),
        error.ConfigUnwritable => env.fail("cannot write the WispTerm config file", .{}),
        error.StoreUnreadable => env.fail("cannot read the device pairing file", .{}),
        error.StoreUnwritable => env.fail("cannot write the device pairing file", .{}),
        error.InvalidName => env.fail("a device name is 1 to 64 bytes without control characters", .{}),
        error.InvalidRelay => env.fail("not a relay address: use one like https://remote.example.com", .{}),
        error.NoRelay => env.fail("no relay address: run `wisptermctl host enable --relay https://remote.example.com`", .{}),
        else => env.fail("{s}", .{@errorName(err)}),
    };
}

/// What this machine calls itself with other devices.
pub fn deviceName(a: std.mem.Allocator, buf: *platform_device_name.Buffer) []const u8 {
    const configured: ?[]const u8 = configured: {
        const file = ConfigFile.open(a, null) catch break :configured null;
        const content = file.effective(a, file.content) catch break :configured null;
        break :configured setup.Settings.read(content).device_name;
    };
    return platform_device_name.local(a, configured, buf);
}

// ---- the controlled side ---------------------------------------------------

const no_host = "WispTerm cannot be controlled on this system yet: it has no relay connection here. This machine can still control others (`wisptermctl add`)";
const give_relay_key = "Copy the relay's RELAY_KEY to the clipboard and run `wisptermctl host enable` with `--relay-key clipboard`";
const not_on_relay = "WispTerm is not on the relay yet. Start it, or restart it if it is running.";

fn hostEnable(a: std.mem.Allocator, env: Env, args: @FieldType(setup_args.Command, "host_enable")) !u8 {
    if (!env.can_host) return env.fail(no_host, .{});
    const file = try ConfigFile.open(a, args.config);
    const now = setup.Settings.read(try file.effective(a, file.content));

    const relay_key: ?[]const u8 = if (args.relay_key) |source| key: {
        const text = switch (source) {
            .none => break :key "",
            .clipboard => env.paste_fn(a, max_code_bytes) catch |err| switch (err) {
                error.OutOfMemory => return err,
                error.ClipboardUnavailable => return env.fail("cannot read the clipboard. `--relay-key stdin` reads the key from standard input", .{}),
            },
            .stdin => try env.input_fn(a, "relay key"),
        };
        const key = std.mem.trim(u8, text, " \t\r\n");
        if (!remote_endpoint.validRelayKey(key))
            return env.fail("{s} no relay key: one is at most {d} letters, digits and symbols, without spaces or double quotes", .{
                if (source == .clipboard) "the clipboard holds" else "that is",
                remote_endpoint.max_relay_key_len,
            });
        break :key key;
    } else null;

    var random: [16]u8 = undefined;
    app_io.randomBytes(&random);
    const new_key = std.fmt.bytesToHex(random, .lower);
    const plan = try setup.Plan.make(now, .{ .relay = args.relay, .relay_key = relay_key, .access = args.access }, &new_key);

    // Before anything is changed: an address that is no relay is a typo.
    const presence = remote_link.presence(a, env.wires, env.clock, plan.address());
    switch (presence) {
        .online => {},
        .failure => |failure| switch (failure) {
            .relay_unsupported => return env.fail("{s} is not a relay that supports device control; nothing was changed", .{pairing.relayHost(plan.relay)}),
            .bad_relay_url => return error.InvalidRelay,
            .relay_key_refused => return if (plan.relay_key.len == 0)
                env.fail("{s} wants a relay key; nothing was changed. Copy the relay's RELAY_KEY to the clipboard and run this again with `--relay-key clipboard`", .{pairing.relayHost(plan.relay)})
            else
                env.fail("{s} does not accept this relay key; nothing was changed. Copy the relay's RELAY_KEY to the clipboard and run this again with `--relay-key clipboard`", .{pairing.relayHost(plan.relay)}),
            else => {},
        },
    }

    if (!plan.holds(try file.effective(a, file.content))) {
        const next = try plan.apply(a, file.content);
        if (!plan.holds(try file.effective(a, next)))
            return env.fail("a file that {s} includes (config-file) sets this differently; change it there", .{file.path});
        try file.write(next);
    }

    try env.out.print("Paired devices may now {s} on this machine, through {s}.\n", .{
        switch (plan.access) {
            .read => "read WispTerm's terminals",
            .write => "read and type into WispTerm's terminals",
        },
        pairing.relayHost(plan.relay),
    });
    if (now.session_key.len == 0) try env.out.print("A session key for the relay was made: remote-session-key in {s}\n", .{file.path});
    switch (presence) {
        .online => |online| try env.out.print("{s}\n", .{if (online) "WispTerm is on the relay." else not_on_relay}),
        .failure => |failure| try env.note("could not check the relay from here: {s}", .{failure.message()}),
    }
    try env.out.writeAll("Next: wisptermctl pair <name of the other device>\n");
    return 0;
}

fn hostDisable(a: std.mem.Allocator, env: Env, config: ?[]const u8) !u8 {
    const file = try ConfigFile.open(a, config);
    if (setup.Settings.read(try file.effective(a, file.content)).access != null) {
        const next = try setup.disable(a, file.content);
        if (setup.Settings.read(try file.effective(a, next)).access != null)
            return env.fail("a file that {s} includes (config-file) turns device control on; change it there", .{file.path});
        try file.write(next);
    }
    try env.out.writeAll("Paired devices can no longer control this WispTerm. The pairings are kept; `wisptermctl unpair` removes one.\n");
    return 0;
}

fn hostStatus(a: std.mem.Allocator, env: Env, config: ?[]const u8) !u8 {
    const file = try ConfigFile.open(a, config);
    const now = setup.Settings.read(try file.effective(a, file.content));

    const Controller = struct { name: []const u8, access: []const u8 };
    var controllers: std.ArrayListUnmanaged(Controller) = .empty;
    const entries = try pairing.list(a, env.store);
    for (entries) |*entry| {
        if (entry.side == .controller) try controllers.append(a, .{ .name = entry.name(), .access = entry.access.label() });
    }

    var online: ?bool = null;
    var problem: ?[]const u8 = if (env.can_host) now.missing() else no_host;
    if (problem == null) switch (remote_link.presence(a, env.wires, env.clock, now.address())) {
        .online => |is_online| {
            online = is_online;
            if (!is_online) problem = not_on_relay;
        },
        .failure => |failure| problem = if (failure == .relay_key_refused)
            "the relay wants a relay key, and remote-relay-key is missing or wrong. " ++ give_relay_key
        else
            failure.message(),
    };
    var name_buf: platform_device_name.Buffer = undefined;
    const json = try std.json.Stringify.valueAlloc(a, .{
        .config = file.path,
        .device = platform_device_name.local(a, now.device_name, &name_buf),
        .relay = now.relay,
        .hasRelayKey = now.relay_key.len != 0,
        .access = if (now.access) |access| access.label() else "off",
        // Null when it could not be told.
        .online = online,
        .problem = problem,
        .controllers = controllers.items,
    }, .{});
    try env.out.print("{s}\n", .{json});
    return 0;
}

fn pair(a: std.mem.Allocator, env: Env, args: @FieldType(setup_args.Command, "pair")) !u8 {
    if (!env.can_host) return env.fail(no_host, .{});
    const name = try pairing.cleanName(args.name);
    const file = try ConfigFile.open(a, args.config);
    const now = setup.Settings.read(try file.effective(a, file.content));
    if (now.missing()) |what|
        return env.fail("device control is not set up ({s}): run `wisptermctl host enable --relay https://remote.example.com` first", .{what});
    if (!args.replace and try pairing.controllerExists(a, env.store, name))
        return env.fail("{s} is already paired. `--replace` makes a new code and ends the old pairing", .{name});

    var name_buf: platform_device_name.Buffer = undefined;
    const local: pairing.Local = .{
        .server_url = now.relay,
        .session_key = now.session_key,
        .relay_key = now.relay_key,
        .device_name = platform_device_name.local(a, now.device_name, &name_buf),
    };
    const code = pairing.pairController(a, env.store, local, name, args.access orelse now.access.?) catch |err| switch (err) {
        error.NotReachable => return env.fail("the name of this device cannot be used: set remote-device-name in {s} to a name of at most {d} bytes", .{ file.path, peers_mod.max_name_len }),
        else => return err,
    };
    defer std.crypto.secureZero(u8, code);

    if (args.print) {
        try env.out.print("{s}\n", .{code});
        try env.note("this is the pairing code for {s}. It works like a password. On that device: wisptermctl add <name for this one>", .{name});
    } else {
        env.copy_fn(code) catch {
            // A code nobody has is a pairing nobody can use.
            _ = pairing.unpair(a, env.store, .controller, name) catch {};
            return env.fail("cannot reach a clipboard, so {s} was not paired. `--print` prints the code instead", .{name});
        };
        try env.out.print(
            "The pairing code for {s} is on the clipboard. It works like a password.\n" ++
                "Copy it to that device's clipboard and run there: wisptermctl add <name for this one> --clipboard\n",
            .{name},
        );
    }

    // As the other device will do it. Nothing is run, and nobody is shown as
    // in control.
    var target = try peers_mod.parsePairing(a, code);
    defer target.deinit();
    switch (checkTarget(a, env, &.{
        .name = name,
        .server_url = target.value.server_url,
        .session_key = target.value.session_key,
        .relay_key = target.value.relay_key,
        .key = target.value.key,
    })) {
        .connected => {},
        .failure => |failure| switch (failure) {
            .device_offline => try env.note(not_on_relay, .{}),
            .relay_key_refused => try env.note("the relay does not accept the relay key in the code. " ++ give_relay_key ++ ", then pair again with `--replace`", .{}),
            .pairing_rejected => try env.note("WispTerm is on the relay but does not accept paired devices yet. Restart it.", .{}),
            else => try env.note("could not check the pairing from here: {s}", .{failure.message()}),
        },
    }
    return 0;
}

// ---- the controlling side --------------------------------------------------

fn add(a: std.mem.Allocator, env: Env, args: @FieldType(setup_args.Command, "add")) !u8 {
    const code = if (args.clipboard)
        env.paste_fn(a, max_code_bytes) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.ClipboardUnavailable => return env.fail("cannot read the clipboard. Without `--clipboard` the code is read from standard input", .{}),
        }
    else
        try env.input_fn(a, "pairing code");
    defer std.crypto.secureZero(u8, code);

    const shown = pairing.preview(a, code) catch |err| switch (err) {
        error.NotPairingString => return env.fail("{s} no pairing code. Make one on the other device with `wisptermctl pair <name of this one>`", .{
            if (args.clipboard) "the clipboard holds" else "that is",
        }),
        error.InvalidPairing => return env.fail("the pairing code is damaged: copy it again, whole", .{}),
        else => return err,
    };
    const name = try pairing.cleanName(if (args.name.len != 0) args.name else shown.deviceName());
    if (!args.replace and try pairing.deviceExists(a, env.store, name))
        return env.fail("there is a device called {s} already. Choose another name, or `--replace` it", .{name});
    try pairing.addDevice(a, env.store, code, name);

    var peers = env.store.load_fn(env.store.ctx, a) catch return error.StoreUnreadable;
    defer peers.deinit();
    const target = peers.findTarget(name) orelse return error.StoreUnreadable;
    switch (checkTarget(a, env, target)) {
        .connected => |status| try env.out.print("{s} is added and answers. Access: {s}\n", .{ name, status.access.label() }),
        .failure => |failure| {
            try env.out.print("{s} is added.\n", .{name});
            try env.note("it does not answer yet: {s}", .{failure.message()});
            if (failure == .relay_key_refused) try env.note("make a new pairing code on {s} once it is on the relay again", .{name});
        },
    }
    const quote = if (std.mem.indexOfScalar(u8, name, ' ') != null) "\"" else "";
    try env.out.print("Use it with: wisptermctl --remote {s}{s}{s} panes\n", .{ quote, name, quote });
    return 0;
}

fn unpair(a: std.mem.Allocator, env: Env, wanted: []const u8, wanted_side: ?pairing.Side) !u8 {
    const name = try pairing.cleanName(wanted);
    var is_controller = false;
    var is_device = false;
    for (try pairing.list(a, env.store)) |*entry| {
        if (!std.ascii.eqlIgnoreCase(entry.name(), name)) continue;
        switch (entry.side) {
            .controller => is_controller = true,
            .device => is_device = true,
        }
    }
    const side = wanted_side orelse side: {
        if (is_controller and is_device)
            return env.fail("{s} can control this machine and be controlled from it: say `--controller` or `--device`", .{name});
        break :side if (is_controller) pairing.Side.controller else .device;
    };
    if (!try pairing.unpair(a, env.store, side, name)) return env.fail("no such paired device: {s}", .{name});
    switch (side) {
        .controller => try env.out.print("{s} can no longer control this WispTerm.\n", .{name}),
        .device => try env.out.print("{s} can no longer be controlled from here. To end the pairing there too, run `wisptermctl unpair` on it.\n", .{name}),
    }
    return 0;
}

fn checkTarget(a: std.mem.Allocator, env: Env, target: *const peers_mod.Target) remote_link.Check {
    return remote_link.check(a, env.wires, env.clock, target);
}

/// A secret from standard input: the first line that is not blank.
fn readSecret(a: std.mem.Allocator, what: []const u8) ![]u8 {
    const stdin = std.Io.File.stdin();
    if (stdin.isTty(app_io.io()) catch false)
        try std.Io.File.stderr().writeStreamingAll(app_io.io(), try a.print("Paste the {s} and press Enter: ", .{what}));
    return firstLine(a, stdin);
}

fn firstLine(a: std.mem.Allocator, file: std.Io.File) ![]u8 {
    var text: std.ArrayListUnmanaged(u8) = .empty;
    var chunk: [512]u8 = undefined;
    defer std.crypto.secureZero(u8, &chunk);
    while (text.items.len < max_code_bytes) {
        const n = try app_io.read(file, &chunk);
        if (n == 0) break;
        try text.appendSlice(a, chunk[0..n]);
        const start = std.mem.indexOfNone(u8, text.items, " \t\r\n") orelse continue;
        if (std.mem.indexOfScalarPos(u8, text.items, start, '\n') != null) break;
    }
    return text.toOwnedSlice(a);
}

// ---- the config file -------------------------------------------------------

const ConfigFile = struct {
    path: []const u8,
    content: []const u8,
    exists: bool,

    /// The file `explicit` names, else the one WispTerm reads: a portable
    /// `wispterm.conf` when wisptermctl is next to one, or the one in the
    /// config directory, which need not exist yet.
    fn open(a: std.mem.Allocator, explicit: ?[]const u8) !ConfigFile {
        const path = explicit orelse path: {
            if (try platform_dirs.portableConfigFilePath(a)) |portable| {
                if (std.Io.Dir.cwd().access(app_io.io(), portable, .{})) |_| break :path portable else |_| {}
            }
            break :path try platform_dirs.configFilePath(a);
        };
        const content = readFile(a, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => {
                if (explicit != null) return error.ConfigNotFound;
                return .{ .path = path, .content = "", .exists = false };
            },
            else => return error.ConfigUnreadable,
        };
        return .{ .path = path, .content = content, .exists = true };
    }

    /// `content` with the files it includes put in their place: what the app
    /// makes of it.
    fn effective(self: ConfigFile, a: std.mem.Allocator, content: []const u8) error{OutOfMemory}![]const u8 {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        try expand(a, &out, content, std.fs.path.dirname(self.path) orelse ".", 0);
        return out.items;
    }

    fn write(self: ConfigFile, content: []const u8) !void {
        // It holds the session key: a new file is for its owner only, one
        // that is there keeps the permissions it has.
        var mode: u32 = 0o600;
        if (builtin.os.tag != .windows and self.exists) {
            const stat = std.Io.Dir.cwd().statFile(app_io.io(), self.path, .{}) catch return error.ConfigUnwritable;
            mode = @intCast(stat.permissions.toMode() & 0o777);
        }
        platform_atomic_file.writeFileReplaceSafeWithOptions(self.path, content, .{ .mode = mode }) catch return error.ConfigUnwritable;
    }
};

fn readFile(a: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(app_io.io(), path, a, .limited(max_config_bytes));
}

fn expand(a: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), content: []const u8, dir: []const u8, depth: usize) error{OutOfMemory}!void {
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        const setting = config_text.parseLine(line) orelse continue;
        if (!std.mem.eql(u8, setting.key, "config-file")) {
            try out.appendSlice(a, line);
            try out.append(a, '\n');
            continue;
        }
        const name = std.mem.trimStart(u8, setting.value, "?");
        if (name.len == 0 or depth >= max_include_depth) continue;
        const path = if (std.fs.path.isAbsolute(name)) name else try std.fs.path.join(a, &.{ dir, name });
        const included = readFile(a, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        try expand(a, out, included, std.fs.path.dirname(path) orelse ".", depth + 1);
    }
}

// ---- tests ----
const t = std.testing;

/// A relay that answers every connection the same way.
const FakeRelay = struct {
    refuse: ?remote_link.ConnectError = null,
    online: bool = false,
    relay_key: []const u8 = "",
    connects: usize = 0,

    const Wire = struct { relay: *FakeRelay, allocator: std.mem.Allocator, told: bool = false };

    fn factory(self: *FakeRelay) remote_link.WireFactory {
        return .{ .ctx = self, .create_fn = create };
    }
    fn create(ctx: ?*anyopaque, allocator: std.mem.Allocator) error{OutOfMemory}!remote_link.Wire {
        const wire = try allocator.create(Wire);
        wire.* = .{ .relay = @ptrCast(@alignCast(ctx.?)), .allocator = allocator };
        return .{ .ctx = wire, .vtable = &.{
            .connect = connect,
            .send = send,
            .receive = receive,
            .close = close,
            .interrupt = close,
            .destroy = destroy,
        } };
    }
    fn from(ctx: *anyopaque) *Wire {
        return @ptrCast(@alignCast(ctx));
    }
    fn connect(ctx: *anyopaque, address: remote_endpoint.Address) remote_link.ConnectError!void {
        from(ctx).relay.connects += 1;
        if (from(ctx).relay.refuse) |err| return err;
        if (!std.mem.eql(u8, address.relay_key, from(ctx).relay.relay_key)) return error.KeyRefused;
    }
    fn send(_: *anyopaque, _: []const u8) bool {
        return true;
    }
    fn receive(ctx: *anyopaque, _: u32) remote_link.Received {
        const self = from(ctx);
        if (self.told) return .closed;
        self.told = true;
        const text: []const u8 = if (self.relay.online)
            "{\"type\":\"peer-status\",\"wisptermConnected\":true}"
        else
            "{\"type\":\"peer-status\",\"wisptermConnected\":false}";
        return .{ .message = self.allocator.dupe(u8, text) catch return .closed };
    }
    fn close(_: *anyopaque) void {}
    fn destroy(ctx: *anyopaque) void {
        from(ctx).allocator.destroy(from(ctx));
    }
};

threadlocal var test_clipboard: ?[]const u8 = null;

/// One machine: a config file in a temp directory, a pairing file in memory.
const Rig = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    store: pairing.MemoryStore = .{},
    relay: FakeRelay = .{},
    path: []const u8 = "",
    out: std.Io.Writer.Allocating,
    err: std.Io.Writer.Allocating,
    can_host: bool = true,

    fn start(content: []const u8) !Rig {
        var self: Rig = .{
            .tmp = std.testing.tmpDir(.{}),
            .arena = .init(t.allocator),
            .out = .init(t.allocator),
            .err = .init(t.allocator),
        };
        self.path = try self.file("config", content);
        return self;
    }

    fn file(self: *Rig, name: []const u8, content: []const u8) ![]const u8 {
        try self.tmp.dir.writeFile(app_io.io(), .{ .sub_path = name, .data = content });
        return self.arena.allocator().print(".zig-cache/tmp/{s}/{s}", .{ self.tmp.sub_path, name });
    }

    fn deinit(self: *Rig) void {
        self.store.deinit();
        self.out.deinit();
        self.err.deinit();
        self.arena.deinit();
        self.tmp.cleanup();
        test_clipboard = null;
    }

    fn command(self: *Rig, args: []const []const u8) !u8 {
        self.out.clearRetainingCapacity();
        self.err.clearRetainingCapacity();
        return run(self.arena.allocator(), .{
            .wires = self.relay.factory(),
            .store = self.store.store(),
            .copy_fn = copy,
            .paste_fn = paste,
            .input_fn = noInput,
            .can_host = self.can_host,
            .out = &self.out.writer,
            .err = &self.err.writer,
        }, (try setup_args.parse(args)).?);
    }

    fn copy(text: []const u8) clipboard_command.Error!void {
        if (test_clipboard != null) return error.ClipboardUnavailable;
        // Leaked into the page allocator on purpose: a test's clipboard.
        test_clipboard = std.heap.page_allocator.dupe(u8, text) catch return error.OutOfMemory;
    }
    fn paste(allocator: std.mem.Allocator, _: usize) clipboard_command.Error![]u8 {
        return allocator.dupe(u8, test_clipboard orelse return error.ClipboardUnavailable);
    }
    fn noInput(allocator: std.mem.Allocator, _: []const u8) anyerror![]u8 {
        return allocator.dupe(u8, "hello\n");
    }

    fn config(self: *Rig) ![]const u8 {
        return readFile(self.arena.allocator(), self.path);
    }
    fn said(self: *Rig, text: []const u8) !void {
        if (std.mem.indexOf(u8, self.out.written(), text) != null) return;
        if (std.mem.indexOf(u8, self.err.written(), text) != null) return;
        std.debug.print("expected \"{s}\" in:\n{s}{s}", .{ text, self.out.written(), self.err.written() });
        return error.NotSaid;
    }
};

test "from nothing to a paired device: enable, pair here, add there" {
    var host = try Rig.start("font-size = 14\n");
    defer host.deinit();
    try t.expectEqual(0, try host.command(&.{ "host", "enable", "--relay", "https://relay.test", "--config", host.path }));
    try host.said("restart it if it is running");
    const settings = setup.Settings.read(try host.config());
    try t.expect(settings.missing() == null);
    try t.expectEqual(32, settings.session_key.len);
    // The key is for the config file, not for the screen.
    try t.expect(std.mem.indexOf(u8, host.out.written(), settings.session_key) == null);

    try t.expectEqual(0, try host.command(&.{ "pair", "laptop", "--config", host.path }));
    const code = test_clipboard.?;
    try t.expect(std.mem.startsWith(u8, code, peers_mod.pairing_prefix));
    try t.expect(std.mem.indexOf(u8, host.out.written(), peers_mod.pairing_prefix) == null);
    try t.expect(std.mem.indexOf(u8, host.err.written(), peers_mod.pairing_prefix) == null);
    const paired = try pairing.list(t.allocator, host.store.store());
    defer t.allocator.free(paired);
    try t.expectEqualStrings("laptop", paired[0].name());
    try t.expectEqual(protocol.Access.read, paired[0].access);

    var laptop = try Rig.start("");
    defer laptop.deinit();
    test_clipboard = code;
    try t.expectEqual(0, try laptop.command(&.{ "add", "ws", "--clipboard" }));
    try laptop.said("ws is added");
    try laptop.said("device offline");
    try t.expect(try pairing.deviceExists(t.allocator, laptop.store.store(), "ws"));
    // A second time is a mistake unless it is said to be meant.
    try t.expectEqual(1, try laptop.command(&.{ "add", "ws", "--clipboard" }));
    try t.expectEqual(0, try laptop.command(&.{ "add", "ws", "--clipboard", "--replace" }));

    try t.expectEqual(0, try laptop.command(&.{ "unpair", "WS" }));
    try t.expectEqual(1, try laptop.command(&.{ "unpair", "ws" }));
}

test "an address that is no relay changes nothing; one that cannot be reached is saved with a warning" {
    var rig = try Rig.start("font-size = 14\n");
    defer rig.deinit();
    rig.relay.refuse = error.NotSupported;
    try t.expectEqual(1, try rig.command(&.{ "host", "enable", "--relay", "https://relay.test", "--config", rig.path }));
    try t.expectEqualStrings("font-size = 14\n", try rig.config());

    rig.relay.refuse = error.Unreachable;
    try t.expectEqual(0, try rig.command(&.{ "host", "enable", "--relay", "https://relay.test", "--config", rig.path }));
    try rig.said("could not check the relay");
    try t.expect(setup.Settings.read(try rig.config()).missing() == null);
}

test "a relay with a key: asked for, stored, never shown, and handed on by pairing" {
    const key = "0123456789abcdef-relay";
    var host = try Rig.start("font-size = 14\n");
    defer host.deinit();
    host.relay.relay_key = key;
    const enable = [_][]const u8{ "host", "enable", "--relay", "https://relay.test", "--config", host.path };
    try t.expectEqual(1, try host.command(&enable));
    try host.said("wants a relay key");
    try t.expectEqualStrings("font-size = 14\n", try host.config());

    // `noInput` types "hello", which is not it.
    try t.expectEqual(1, try host.command(&(enable ++ [_][]const u8{ "--relay-key", "stdin" })));
    try host.said("does not accept this relay key");
    test_clipboard = "two words";
    try t.expectEqual(1, try host.command(&(enable ++ [_][]const u8{ "--relay-key", "clipboard" })));
    try host.said("the clipboard holds no relay key");
    try t.expectEqualStrings("font-size = 14\n", try host.config());

    test_clipboard = key ++ "\n";
    try t.expectEqual(0, try host.command(&(enable ++ [_][]const u8{ "--relay-key", "clipboard" })));
    try t.expectEqualStrings(key, setup.Settings.read(try host.config()).relay_key);
    try t.expect(std.mem.indexOf(u8, host.out.written(), key) == null);
    try t.expectEqual(0, try host.command(&.{ "host", "status", "--config", host.path }));
    try host.said("\"hasRelayKey\":true");
    try t.expect(std.mem.indexOf(u8, host.out.written(), key) == null);

    test_clipboard = null;
    try t.expectEqual(0, try host.command(&.{ "pair", "laptop", "--config", host.path }));
    var laptop = try Rig.start("");
    defer laptop.deinit();
    laptop.relay.relay_key = key;
    try t.expectEqual(0, try laptop.command(&.{ "add", "ws", "--clipboard" }));
    try laptop.said("device offline"); // past the relay, that is
    // The relay got a new key since.
    laptop.relay.relay_key = "another-relay-key";
    try t.expectEqual(0, try laptop.command(&.{ "add", "ws", "--clipboard", "--replace" }));
    try laptop.said("make a new pairing code");

    host.relay.relay_key = "another-relay-key";
    try t.expectEqual(0, try host.command(&.{ "host", "status", "--config", host.path }));
    try host.said("remote-relay-key is missing or wrong");
}

test "a setting made in an included file is read, and not quietly overruled" {
    var rig = try Rig.start("config-file = ?remote.conf\nconfig-file = ?missing.conf\n");
    defer rig.deinit();
    _ = try rig.file("remote.conf", "remote-enabled = true\nremote-server-url = https://relay.test\nremote-session-key = shared\nagent-control-remote = read\n");
    const before = try rig.config();
    try t.expectEqual(0, try rig.command(&.{ "host", "enable", "--config", rig.path }));
    try t.expectEqualStrings(before, try rig.config());

    // Appended after the include, so it wins there as it does in the app.
    try t.expectEqual(0, try rig.command(&.{ "host", "enable", "--access", "write", "--config", rig.path }));
    try rig.said("read and type into");

    // A line before the include loses to it.
    rig.path = try rig.file("config", "agent-control-remote = read\nconfig-file = remote.conf\n");
    try t.expectEqual(1, try rig.command(&.{ "host", "enable", "--access", "write", "--config", rig.path }));
    try rig.said("change it there");
    try t.expectEqual(1, try rig.command(&.{ "host", "disable", "--config", rig.path }));
}

test "a configured device name that is too long is refused, with what to change" {
    try t.expectEqual(peers_mod.max_name_len, platform_device_name.max_len);
    const long: [peers_mod.max_name_len + 1]u8 = @splat('n');
    var rig = try Rig.start("remote-device-name = " ++ long ++ "\n");
    defer rig.deinit();
    try t.expectEqual(0, try rig.command(&.{ "host", "enable", "--relay", "https://relay.test", "--config", rig.path }));
    try t.expectEqual(1, try rig.command(&.{ "pair", "laptop", "--print", "--config", rig.path }));
    try rig.said("set remote-device-name in");
    try t.expectEqual(0, rig.store.saves);
}

test "pairing needs the host side set up, and a clipboard or --print" {
    var rig = try Rig.start("");
    defer rig.deinit();
    try t.expectEqual(1, try rig.command(&.{ "pair", "laptop", "--config", rig.path }));
    try rig.said("host enable");
    try t.expectEqual(0, rig.store.saves);

    try t.expectEqual(0, try rig.command(&.{ "host", "enable", "--relay", "https://relay.test", "--config", rig.path }));
    test_clipboard = "in use"; // `copy` fails
    try t.expectEqual(1, try rig.command(&.{ "pair", "laptop", "--config", rig.path }));
    try rig.said("was not paired");
    try t.expect(!try pairing.controllerExists(t.allocator, rig.store.store(), "laptop"));

    try t.expectEqual(0, try rig.command(&.{ "pair", "laptop", "--print", "--config", rig.path }));
    // Nothing but the code on standard output.
    try t.expectEqual(1, std.mem.count(u8, rig.out.written(), "\n"));
    try t.expect(std.mem.startsWith(u8, rig.out.written(), peers_mod.pairing_prefix));
    try t.expectEqual(1, try rig.command(&.{ "pair", "LAPTOP", "--print", "--config", rig.path }));
    try rig.said("already paired");
}

test "status says what is wrong, and shows no secret" {
    var rig = try Rig.start("remote-enabled = true\nremote-server-url = https://relay.test\nremote-session-key = s3cret\nagent-control-remote = write\n");
    defer rig.deinit();
    try t.expectEqual(0, try rig.command(&.{ "host", "status", "--config", rig.path }));
    try rig.said("\"online\":false");
    try rig.said("\"access\":\"write\"");
    try t.expect(std.mem.indexOf(u8, rig.out.written(), "s3cret") == null);
    rig.relay.online = true;
    try t.expectEqual(0, try rig.command(&.{ "host", "status", "--config", rig.path }));
    try rig.said("\"online\":true,\"problem\":null");

    try t.expectEqual(0, try rig.command(&.{ "host", "disable", "--config", rig.path }));
    const connects = rig.relay.connects;
    try t.expectEqual(0, try rig.command(&.{ "host", "status", "--config", rig.path }));
    try rig.said("\"access\":\"off\",\"online\":null,\"problem\":\"agent-control-remote is off\"");
    try t.expectEqual(connects, rig.relay.connects);
}

test "a system without a relay connection can control but not be controlled" {
    var rig = try Rig.start("");
    defer rig.deinit();
    rig.can_host = false;
    try t.expectEqual(1, try rig.command(&.{ "host", "enable", "--relay", "https://relay.test", "--config", rig.path }));
    try t.expectEqual(1, try rig.command(&.{ "pair", "laptop", "--config", rig.path }));
    try t.expectEqualStrings("", try rig.config());
    try t.expectEqual(1, try rig.command(&.{"add"}));
    try rig.said("that is no pairing code");
}

test "a name on both sides has to be told apart" {
    var rig = try Rig.start("remote-enabled = true\nremote-server-url = https://relay.test\nremote-session-key = k\nagent-control-remote = read\n");
    defer rig.deinit();
    try t.expectEqual(0, try rig.command(&.{ "pair", "ws", "--config", rig.path }));
    try t.expectEqual(0, try rig.command(&.{ "add", "ws", "--clipboard" }));
    try t.expectEqual(1, try rig.command(&.{ "unpair", "ws" }));
    try t.expectEqual(0, try rig.command(&.{ "unpair", "ws", "--controller" }));
    try t.expectEqual(0, try rig.command(&.{ "unpair", "ws" }));
}

test "a config file that was named must be there" {
    var rig = try Rig.start("");
    defer rig.deinit();
    try t.expectEqual(1, try rig.command(&.{ "host", "status", "--config", ".zig-cache/tmp/none/config" }));
    try rig.said("no such config file");
}
