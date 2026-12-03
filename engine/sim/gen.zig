//! The generator: a history's actions, one after the other, from a seed.
//!
//! It reads nothing of the world. Calls, reads and observations are made from the types of the
//! protocol and of the core (`@typeInfo`): a call, a read the core's tables answer, an
//! observation, a driver's answer or failure, a kind of port or a field added to one of them is
//! generated with no line changed here, and a type the generator cannot fill does not compile.
//! Where one case of a type comes more often than the others, it is its first, whatever its
//! name (`mostlyFirst`). Ids are picks, which the world turns into the ids of rows it holds when
//! the action is applied (`actions.Pick`).
//!
//! Chance alone does not fill a table of the size `prod` gives it, so the generator also makes
//! pressure on purpose (`Pressure`): link requests until the table of links is full and pushes
//! its oldest out, a jump of the clock that leaves links past their time, and approvals with no
//! driver answering until no operation has room. Nor does chance ask for a drop of a computer in
//! the few steps it is between two states: every history opens with a drop of main while its
//! setup is under way, and half the controls and restores are chased by a drop of their computer.

const std = @import("std");
const engine = @import("engine");
const actions = @import("actions.zig");
const reads = @import("reads.zig");

const api = engine.api;
const core = engine.core;
const ids = core.ids;
const input = core.input;
const limits = core.limits;
const meta = core.meta;
const Action = actions.Action;
const Pick = actions.Pick;

const host_pool = [_][]const u8{ "api.github.com", "pypi.org", "registry.npmjs.org", "8.8.8.8", "api.anthropic.com", "crates.io" };
const env_pool = [_][]const u8{ "GITHUB_TOKEN", "NPM_TOKEN", "API_KEY" };
pub const port_pool = [_]u16{ 3000, 8080, 8085, 5173 };
pub const url = "https://accounts.example.com/o/oauth2/auth?redirect_uri=http://127.0.0.1:8085/";
pub const plain_url = "https://docs.example.com/start";

/// How often each kind of action comes, out of `weights_sum`. An action added to `Action` does
/// not compile until it has its weight.
const weights: std.enums.EnumFieldStruct(actions.Kind, u32, null) = .{
    .call = 3600,
    .register = 40,
    .registers = 150,
    .driver = 2300,
    .stale_result = 400,
    .observe = 500,
    .clock = 450,
    .malformed = 400,
    .follow = 1300,
    .connect = 200,
    .restart = 150,
    .save = 60,
    .rebuild = 2,
    .read = 438,
    .settle = 10,
};

const weights_sum = blk: {
    var sum: u32 = 0;
    for (@typeInfo(actions.Kind).@"enum".field_names) |name| sum += @field(weights, name);
    break :blk sum;
};

/// Steps between two follows of the first client, which follows so rarely that the ring has
/// wrapped under it: more steps than the ring holds events, twice over.
pub const sleepy_period: u64 = @max(4000, 2 * limits.events);
/// Steps between two rounds of pressure, and the step of the first.
pub const pressure_period: u64 = 7000;
pub const pressure_first: u64 = 2500;

/// Pressure made on purpose, as a short script of calm actions. Nothing else happens meanwhile:
/// no driver answers and the clock does not tick but where the script says.
const Pressure = struct {
    stage: Stage = .idle,
    left: u32 = 0,
    round: u32 = 0,

    const Stage = enum {
        idle,
        /// The opening of a history: the first caller sets main up, and no driver answers.
        open,
        /// A drop of main while its setup is under way.
        drop_being_set_up,
        /// The first caller sets main up, in case nothing is.
        set_up,
        /// The driver asked last answers: main is set up.
        answer,
        /// Main is started, and its driver answers: only a computer that runs asks for links.
        start_main,
        answer_start,
        /// Ports opened into main until it holds its share, and one more is refused.
        fill_ports,
        /// Computers set up beside main, enough that their shares of links fill the table.
        grow,
        /// Link requests until the table is full and its oldest are pushed out.
        fill_links,
        /// The clock jumps past the links' time: one tick expires only its bound of them.
        jump,
        /// An approval of a link whose time has passed and that is still pending.
        approve_expired,
        /// Ticks until no link is pending.
        clear,
        /// A link with a callback, approved, then the faults stop while its port is being bound:
        /// the sign-in completes.
        sign_in_request,
        sign_in_approve,
        sign_in_settle,
        /// Link requests, then as many approvals, with no driver answering.
        request,
        approve,
        /// One approval more than the operations have room for.
        overflow_request,
        overflow_approve,
        /// The clock passes every link's time, then drivers fail what was asked last: a bind
        /// that fails once its link's time passed ends, failed.
        late_jump,
        late_failures,
    };

    /// Rounds of requests and approvals until no operation has room.
    const rounds: u32 = (limits.operations + limits.links - 1) / limits.links;
    /// Calls beyond those counted: a caller's first call registers it, and its next may be the
    /// repeat of one whose reply was lost.
    const slack: u32 = 3;

    fn start(p: *Pressure) void {
        p.* = .{ .stage = .set_up, .left = slack };
    }

    /// The first actions of a history: the first caller's first call opens its session, and its
    /// second sets main up.
    const opening: Pressure = .{ .stage = .open, .left = 2 };

    fn next(p: *Pressure, out: *Action) bool {
        switch (p.stage) {
            .idle => return false,
            .drop_being_set_up => out.* = call(.{ .computers = .{ .drop = .{ .computer = (Pick{ .held = true, .index = 0 }).as(ids.ComputerId) } } }),
            .open, .set_up => out.* = call(.{ .computers = .{ .setup = .{ .name = text(api.ComputerName, "main"), .network_mode = .limited } } }),
            .answer, .answer_start => out.* = .{ .driver = .{ .pick = actions.asked_last, .outcome = .ok, .around = actions.calm } },
            .start_main => out.* = call(.{ .computers = .{ .start = .{ .computer = (Pick{ .held = true, .index = 0 }).as(ids.ComputerId) } } }),
            .grow => out.* = if (p.left % 2 == 0)
                call(.{ .computers = .{ .setup = .{ .name = numbered(api.ComputerName, "load-", p.left / 2), .network_mode = .open } } })
            else
                .{ .driver = .{ .pick = actions.asked_last, .outcome = .ok, .around = actions.calm } },
            .fill_ports => out.* = call(.{ .ports = .{ .open = .{
                .computer = (Pick{ .held = true, .index = 0 }).as(ids.ComputerId),
                .guest_port = 4000 + @as(u16, @intCast(p.left)),
                .kind = .oneshot_callback,
            } } }),
            // Each computer holds its share of links: the table fills from all of them, each
            // started first so that it asks.
            .fill_links => out.* = switch (p.left % 3) {
                2 => call(.{ .computers = .{ .start = .{ .computer = (Pick{ .held = true, .index = p.left / 3 }).as(ids.ComputerId) } } }),
                1 => .{ .driver = .{ .pick = actions.asked_last, .outcome = .ok, .around = actions.calm } },
                else => linkRequestOf(p.left / 3, plain_url),
            },
            // Links of every computer that runs, none with a callback: approved, each starts an
            // operation, until no operation has room.
            .sign_in_request => out.* = linkRequestOf(0, url),
            .sign_in_settle => out.* = .{ .settle = .{ .clients = false } },
            .request, .overflow_request => out.* = linkRequestOf(p.left, if (p.left % 2 == 0) url else plain_url),
            .late_jump => out.* = .{ .clock = .{ .advance_ns = limits.link_ttl_ns, .backwards = false, .around = actions.calm } },
            .late_failures => out.* = .{ .driver = .{ .pick = actions.asked_last, .outcome = if (p.left % 2 == 0) .{ .failed = .failed } else .gave_up, .around = actions.calm } },
            .jump => out.* = .{ .clock = .{ .advance_ns = limits.link_ttl_ns, .backwards = false, .around = actions.calm } },
            .clear => out.* = .{ .clock = .{ .advance_ns = 0, .backwards = false, .around = actions.calm } },
            // The first caller approves the oldest pending link.
            .approve_expired, .sign_in_approve, .approve, .overflow_approve => out.* = call(.{ .links = .{ .approve = .{ .link = (Pick{ .held = true, .index = 0 }).as(ids.LinkId) } } }),
        }
        p.left -= 1;
        if (p.left == 0) p.advance();
        return true;
    }

    fn advance(p: *Pressure) void {
        const per_tick: u32 = limits.link_expiries_per_tick;
        switch (p.stage) {
            .idle => {},
            .open => p.* = .{ .stage = .drop_being_set_up, .left = 1 },
            .drop_being_set_up => p.* = .{},
            .set_up => p.* = .{ .stage = .answer, .left = 1 },
            .answer => p.* = .{ .stage = .start_main, .left = 1 },
            .start_main => p.* = .{ .stage = .answer_start, .left = 1 },
            .answer_start => p.* = .{ .stage = .fill_ports, .left = limits.ports_per_computer + 1 },
            .fill_ports => p.* = .{ .stage = .grow, .left = 2 * (limits.links / limits.links_per_computer + 1) },
            .grow => p.* = .{ .stage = .fill_links, .left = 3 * (limits.links + 2) },
            .fill_links => p.* = .{ .stage = .jump, .left = 1 },
            .jump => p.* = .{ .stage = .approve_expired, .left = slack },
            .approve_expired => p.* = .{ .stage = .clear, .left = (limits.links + per_tick - 1) / per_tick },
            .clear => p.* = .{ .stage = .sign_in_request, .left = 1 },
            .sign_in_request => p.* = .{ .stage = .sign_in_approve, .left = 1 },
            .sign_in_approve => p.* = .{ .stage = .sign_in_settle, .left = 1 },
            .sign_in_settle => p.* = .{ .stage = .request, .left = limits.links, .round = 0 },
            .request => p.* = .{ .stage = .approve, .left = limits.links, .round = p.round },
            .approve => p.* = if (p.round + 1 < rounds)
                .{ .stage = .request, .left = limits.links, .round = p.round + 1 }
            else
                .{ .stage = .overflow_request, .left = 2 },
            .overflow_request => p.* = .{ .stage = .overflow_approve, .left = slack },
            .overflow_approve => p.* = .{ .stage = .late_jump, .left = 1 },
            .late_jump => p.* = .{ .stage = .late_failures, .left = limits.operations },
            .late_failures => p.* = .{},
        }
    }

    fn linkRequest() Action {
        return linkRequestOf(0, url);
    }

    /// A link the current helper of the computer at place `index` asks to open.
    fn linkRequestOf(index: u32, the_url: []const u8) Action {
        return .{ .observe = .{
            .observation = .{ .link_requested = .{
                .computer = (Pick{ .held = true, .index = index }).as(ids.ComputerId),
                .helper_gen = 0,
                .url = text(api.Url, the_url),
            } },
            .around = actions.calm,
        } };
    }

    /// A call of the first caller, with nothing going wrong around it.
    fn call(c: api.MutationCall) Action {
        return .{ .call = .{
            .client = 1,
            .mode = .fresh,
            .origin = .host,
            .call = c,
            .distance = 0,
            .same_call_other_value = false,
            .reply_lost = false,
            .around = actions.calm,
        } };
    }
};

pub const Gen = struct {
    prng: std.Random.DefaultPrng,
    clients: u8,
    step: u64 = 0,
    pressure: Pressure = .{},
    /// The computer the last control or restore named, when a drop of it comes next: the drop
    /// then meets its computer while that call's operation is under way.
    chase: ?ids.ComputerId = null,

    pub fn init(seed: u64, clients: usize) Gen {
        return .{ .prng = .init(seed), .clients = @intCast(@min(clients, std.math.maxInt(u8))), .pressure = Pressure.opening };
    }

    /// The next action of the history.
    pub fn next(g: *Gen, out: *Action) void {
        const step = g.step;
        g.step += 1;
        const r = g.prng.random();
        // A drop chases the move before it, with nothing between them.
        if (g.chase) |computer| {
            g.chase = null;
            out.* = Pressure.call(.{ .computers = .{ .drop = .{ .computer = computer } } });
            return;
        }
        // The first client follows once in a while, after the ring has wrapped.
        if (step % sleepy_period == sleepy_period - 1) {
            out.* = .{ .follow = .{ .client = 0, .wake = true, .cut_after = 0 } };
            return;
        }
        if (step % pressure_period == pressure_first) g.pressure.start();
        if (g.pressure.next(out)) return;

        var roll = r.uintLessThan(u32, weights_sum);
        inline for (@typeInfo(actions.Kind).@"enum".field_names) |name| {
            const weight = @field(weights, name);
            if (roll < weight) {
                out.* = @unionInit(Action, name, g.make(@FieldType(Action, name), r));
                g.chase = if (r.boolean()) moved(out) else null;
                return;
            }
            roll -= weight;
        }
        out.* = .{ .settle = .{ .clients = true } };
    }

    /// The computer `action` moves between two states, when it is a control or a restore: the
    /// same pick names the same computer in the action that follows.
    fn moved(action: *const Action) ?ids.ComputerId {
        const made = switch (action.*) {
            .call => |*c| &c.call,
            .register, .registers, .driver, .stale_result, .observe, .clock, .malformed, .follow, .connect, .restart, .save, .rebuild, .read, .settle => return null,
        };
        return switch (made.*) {
            .computers => |c| switch (c) {
                .start, .stop, .pause, .@"resume" => |a| a.computer,
                .setup, .drop => null,
            },
            .checkpoints => |c| switch (c) {
                .restore => |a| a.computer,
                .create, .fork => null,
            },
            .network, .secrets, .links, .ports => null,
        };
    }

    /// The payload of one kind of action.
    fn make(g: *Gen, comptime T: type, r: std.Random) T {
        return switch (T) {
            void => {},
            actions.Call => blk: {
                const mode_roll = r.uintLessThan(u8, 100);
                break :blk .{
                    .client = r.uintLessThan(u8, g.clients),
                    .mode = if (mode_roll < 75) .fresh else if (mode_roll < 87) .again else if (mode_roll < 93) .other_content else if (mode_roll < 98) .old_number else .skipped_number,
                    .origin = if (r.uintLessThan(u8, 200) < 3) .computer else .host,
                    .call = leaf(api.MutationCall, r),
                    .distance = r.int(u16),
                    .same_call_other_value = r.boolean(),
                    .reply_lost = r.uintLessThan(u8, 10) == 0,
                    .around = around(r),
                };
            },
            actions.Register => .{
                .client = r.uintLessThan(u8, g.clients),
                .origin = if (r.uintLessThan(u8, 8) == 0) .computer else .host,
                .reply_lost = r.uintLessThan(u8, 20) == 0,
                .around = around(r),
            },
            // A few sessions nobody keeps; once in a while as many as the table holds, which
            // pushes out every session a caller still uses.
            actions.Registers => .{ .count = if (r.uintLessThan(u8, 10) == 0) limits.sessions + 1 else 1 + r.uintLessThan(u16, @min(limits.sessions, 8)) },
            // Most drivers do what they are asked.
            actions.Driver => .{ .pick = r.int(u16), .outcome = mostlyFirst(core.effects.DriverOutcome, r, 50), .around = around(r) },
            actions.StaleResult => .{ .how = r.enumValue(actions.Stale), .pick = r.int(u16), .outcome = mostlyFirst(core.effects.DriverOutcome, r, 50) },
            actions.Observe => .{ .observation = arbitrary(input.RawObservation, r), .around = around(r) },
            actions.Clock => blk: {
                const roll = r.uintLessThan(u8, 100);
                const some = r.uintLessThan(u64, 240 * std.time.ns_per_s);
                break :blk .{
                    // Once in a while the clock jumps past a link's whole time.
                    .advance_ns = if (roll < 5) limits.link_ttl_ns + some else some,
                    .backwards = roll >= 95,
                    .around = around(r),
                };
            },
            actions.Bad => .{ .kind = r.enumValue(actions.Malformed), .pick = r.int(u32) },
            actions.Follow => .{
                // The first client follows only when woken.
                .client = if (g.clients > 1) 1 + r.uintLessThan(u8, g.clients - 1) else 0,
                .wake = r.uintLessThan(u8, 30) == 0,
                .cut_after = if (r.uintLessThan(u8, 5) == 0) 1 + r.uintLessThan(u8, 8) else 0,
            },
            actions.Connect => .{ .client = r.uintLessThan(u8, g.clients) },
            actions.Restart => .{ .reconnect = r.int(u8) },
            actions.Read => .{ .call = readOfTheCore(r) },
            // Mostly the engine alone settles, so the client that follows rarely stays behind.
            actions.Settle => .{ .clients = r.uintLessThan(u8, 10) == 0 },
            else => @compileError("the generator makes no " ++ @typeName(T)),
        };
    }
};

fn around(r: std.Random) actions.Around {
    const crash: actions.Crash = if (r.uintLessThan(u8, 100) >= 2) .none else switch (r.uintLessThan(u8, 3)) {
        0 => .before_write,
        1 => .torn_write,
        else => .after_flush,
    };
    return .{ .crash = crash, .reconnect = r.int(u8) };
}

/// Whether `T` is one of the kinds of id.
pub fn isId(comptime T: type) bool {
    for (@typeInfo(ids).@"struct".decl_names) |name| {
        const decl = @field(ids, name);
        if (@TypeOf(decl) == type and decl == T) return true;
    }
    return false;
}

fn cannotMake(comptime T: type) noreturn {
    @compileError("the generator has no way to make a " ++ @typeName(T));
}

/// How many actions a half of the calls has, over all its groups.
fn leaves(comptime Half: type) usize {
    var n: usize = 0;
    for (@typeInfo(Half).@"union".field_types) |Group| n += @typeInfo(Group).@"union".field_names.len;
    return n;
}

/// A call of `Half` (`api.MutationCall` or `api.ReadCall`): each action of each group as often
/// as any other.
pub fn leaf(comptime Half: type, r: std.Random) Half {
    const groups = @typeInfo(Half).@"union";
    const n = r.uintLessThan(usize, comptime leaves(Half));
    comptime var base: usize = 0;
    inline for (groups.field_names, groups.field_types) |group, Group| {
        const u = @typeInfo(Group).@"union";
        inline for (u.field_names, u.field_types, 0..) |action, Payload, i| {
            if (n == base + i) return @unionInit(Half, group, @unionInit(Group, action, arbitrary(Payload, r)));
        }
        base += u.field_names.len;
    }
    // `n` is below the number of actions, so one of them was returned.
    const Group = groups.field_types[0];
    const first = @typeInfo(Group).@"union";
    return @unionInit(Half, groups.field_names[0], @unionInit(Group, first.field_names[0], arbitrary(first.field_types[0], r)));
}

/// A read the core's tables answer, each as often as any other. A read the loop alone answers
/// reads nothing of the core, so the core's simulator makes none (`reads.answeredBy`).
fn readOfTheCore(r: std.Random) api.ReadCall {
    // More than half of the reads are the loop's: a hundred draws in a row never are.
    for (0..100) |_| {
        const call = leaf(api.ReadCall, r);
        switch (reads.answeredBy(&call)) {
            .core => return call,
            .server_only => {},
        }
    }
    return .{ .engine = .status };
}

/// A value of `T`, a union or an enum whose first case is the one that goes well: that case
/// `first_percent` times in a hundred, and otherwise any case, each as often as any other. Every
/// case is made from `@typeInfo`, so a case added to `T` is made with no line changed here.
fn mostlyFirst(comptime T: type, r: std.Random, comptime first_percent: u8) T {
    if (r.uintLessThan(u8, 100) >= first_percent) return arbitrary(T, r);
    switch (@typeInfo(T)) {
        .@"union" => |u| return @unionInit(T, u.field_names[0], arbitrary(u.field_types[0], r)),
        .@"enum" => return std.enums.values(T)[0],
        .void, .bool, .int, .optional, .@"struct", .array => cannotMake(T),
        .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => cannotMake(T),
        .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => cannotMake(T),
        .enum_literal, .spirv => cannotMake(T),
    }
}

/// The text `s`, which fits `T`.
fn text(comptime T: type, s: []const u8) T {
    return T.init(s) catch |err| switch (err) {
        error.TooLong => .{},
    };
}

fn numbered(comptime T: type, comptime prefix: []const u8, n: u32) T {
    var buf: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, prefix ++ "{d}", .{n}) catch |err| switch (err) {
        error.NoSpaceLeft => prefix,
    };
    return text(T, s);
}

/// A text that validation lets through, by what the text is.
fn arbitraryText(comptime T: type, r: std.Random) T {
    return switch (T.text_kind) {
        .computer_name => numbered(T, "fork-", r.uintLessThan(u32, 50)),
        .secret_name => numbered(T, "s", r.uintLessThan(u32, 6)),
        .host => text(T, host_pool[r.uintLessThan(usize, host_pool.len)]),
        .env_var => text(T, env_pool[r.uintLessThan(usize, env_pool.len)]),
        .label => numbered(T, "label-", r.uintLessThan(u32, 4)),
        // A link with a loopback callback, or one without.
        .url => text(T, if (r.boolean()) url else plain_url),
        .path => numbered(T, "/tmp/silo-", r.uintLessThan(u32, 4)),
        .secret_value => numbered(T, "value-", r.int(u32)),
        .placeholder, .ssh_alias, .ssh_user, .ssh_command, .record_lines, .receipt_title, .fact, .chunk => text(T, "x"),
    };
}

/// A value of `T`, as a caller or a driver may send it.
pub fn arbitrary(comptime T: type, r: std.Random) T {
    if (comptime isId(T)) {
        // Mostly a row the state holds, sometimes one it does not. The first row comes more
        // often than the others: it is the oldest, with the longest history behind it.
        const pick: Pick = .{
            .held = r.uintLessThan(u8, 10) != 0,
            .index = if (r.uintLessThan(u8, 10) < 3) 0 else r.uintLessThan(u32, 64),
        };
        return pick.as(T);
    }
    switch (T) {
        // Hosts are listed once each; once in a while a secret names none.
        api.SecretHosts => {
            var out: api.SecretHosts = .{};
            const first = r.uintLessThan(usize, host_pool.len);
            const count = switch (r.uintLessThan(u8, 10)) {
                0 => @as(usize, 0),
                1, 2 => 2,
                else => 1,
            };
            for (0..count) |i| out.appendAssumeCapacity(text(api.Host, host_pool[(first + i) % host_pool.len]));
            return out;
        },
        else => {},
    }
    switch (@typeInfo(T)) {
        .void => return {},
        .bool => return r.boolean(),
        // A small number: a time, a count or a place in a list.
        .int => return @intCast(r.uintLessThan(u8, 8)),
        .@"enum" => return r.enumValue(T),
        .optional => |o| return if (r.uintLessThan(u8, 10) < 4) null else arbitrary(o.child, r),
        .@"struct" => |s| {
            if (comptime meta.isText(T)) return arbitraryText(T, r);
            if (comptime meta.isList(T)) cannotMake(T);
            var out: T = undefined;
            inline for (s.field_names, s.field_types) |name, F| @field(out, name) = field(T, name, F, r);
            return out;
        },
        .@"union" => |u| {
            const n = r.uintLessThan(usize, u.field_names.len);
            inline for (u.field_names, u.field_types, 0..) |name, F, i| {
                if (n == i) return @unionInit(T, name, arbitrary(F, r));
            }
            // `n` is below the number of fields, so one of them was returned.
            return @unionInit(T, u.field_names[0], arbitrary(u.field_types[0], r));
        },
        .array, .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => cannotMake(T),
        .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => cannotMake(T),
        .enum_literal, .spirv => cannotMake(T),
    }
}

/// One field of a call or an observation: by its type, but where its name says more.
fn field(comptime Parent: type, comptime name: []const u8, comptime F: type, r: std.Random) F {
    // A port a program listens on, never 0.
    if (F == u16 and comptime std.mem.eql(u8, name, "guest_port")) return port_pool[r.uintLessThan(usize, port_pool.len)];
    // Mostly the kind of port the engine opens.
    if (F == api.PortKind) return mostlyFirst(F, r, 70);
    if (F == ?u16 and comptime std.mem.eql(u8, name, "callback_port")) {
        return if (r.uintLessThan(u8, 10) < 6) port_pool[r.uintLessThan(usize, port_pool.len)] else null;
    }
    // Main is set up under its name; once in a while under a fork's.
    if (Parent == api.Setup and F == api.ComputerName) {
        return if (r.uintLessThan(u8, 10) == 0) arbitraryText(F, r) else text(F, "main");
    }
    return arbitrary(F, r);
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "the generator makes every kind of action, every call, every read the core answers and every observation" {
    var g = Gen.init(11, 3);
    const action = try testing.allocator.create(Action);
    defer testing.allocator.destroy(action);
    var kinds: std.EnumArray(actions.Kind, u32) = .initFill(0);
    var calls: std.EnumArray(std.meta.Tag(input.Call), u32) = .initFill(0);
    var observations: std.EnumArray(std.meta.Tag(input.RawObservation), u32) = .initFill(0);
    var outcomes: std.EnumArray(std.meta.Tag(core.effects.DriverOutcome), u32) = .initFill(0);
    var stale_outcomes: std.EnumArray(std.meta.Tag(core.effects.DriverOutcome), u32) = .initFill(0);
    var failures: std.EnumArray(core.effects.DriverFailure, u32) = .initFill(0);
    var port_kinds: std.EnumArray(api.PortKind, u32) = .initFill(0);
    var reads_made: [@import("coverage.zig").reads.count]u32 = @splat(0);
    var reads_of_the_loop: u32 = 0;
    var malformed: std.EnumArray(actions.Malformed, u32) = .initFill(0);
    var modes: std.EnumArray(actions.CallMode, u32) = .initFill(0);
    var crashes: std.EnumArray(actions.Crash, u32) = .initFill(0);
    // Restores and forks let off because their pick is the number 0.
    var checkpoints_zero: u32 = 0;
    for (0..40_000) |_| {
        g.next(action);
        kinds.getPtr(std.meta.activeTag(action.*)).* += 1;
        switch (action.*) {
            .call => |*c| {
                modes.getPtr(c.mode).* += 1;
                crashes.getPtr(c.around.crash).* += 1;
                // The call is one validation lets through, whatever rows its picks name.
                const sealed: api.SealedCall = switch (c.call) {
                    .computers => |x| .{ .computers = x },
                    .network => |x| .{ .network = x },
                    .secrets => |*x| .{ .secrets = switch (x.*) {
                        .add => |*a| .{ .add = .{ .name = a.name, .allowed_hosts = a.allowed_hosts, .value_digest = @splat(0) } },
                        .attach => |a| .{ .attach = a },
                        .detach => |a| .{ .detach = a },
                        .delete => |a| .{ .delete = a },
                    } },
                    .checkpoints => |x| .{ .checkpoints = x },
                    .links => |x| .{ .links = x },
                    .ports => |x| .{ .ports = x },
                };
                var buf: [8192]u8 = undefined;
                const request: api.SealedRequest = .{ .history = ids.make(ids.HistoryId, 1), .call = sealed };
                const bytes = try api.encodeToBuffer(api.SealedRequest, &request, &buf);
                const head: api.Header = .{ .version = api.version, .kind = .request, .body_size = @intCast(bytes.len), .body_crc = api.crc32c(bytes), .session = 1, .number = 1 };
                // A pick is not an id yet: the world makes it one. A pick of the first row is the
                // number 0, and checkpoint 0 is the one id validation refuses: only a restore or
                // a fork that names it is let off here, and every other refusal fails the test.
                const in = input.validate(&.{ .frame = .{ .origin = .host, .header = head, .sealed = bytes } }) catch |err| switch (err) {
                    error.InvalidInput => {
                        const named: u64 = switch (c.call) {
                            .checkpoints => |x| switch (x) {
                                .restore => |a| ids.raw(a.checkpoint),
                                .fork => |*a| ids.raw(a.checkpoint),
                                .create => return err,
                            },
                            .computers, .network, .secrets, .links, .ports => return err,
                        };
                        if (named != 0) return err;
                        checkpoints_zero += 1;
                        continue;
                    },
                    error.InvalidHost, error.VersionUnsupported => return err,
                };
                calls.getPtr(std.meta.activeTag(in.body.request.call)).* += 1;
                switch (in.body.request.call) {
                    .ports_open => |a| port_kinds.getPtr(a.kind).* += 1,
                    .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => {},
                    .network_set_mode, .network_allow_host, .network_revoke_host, .secrets_add, .secrets_attach, .secrets_detach => {},
                    .secrets_delete, .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .links_approve, .links_deny => {},
                    .ports_close => {},
                }
            },
            .observe => |*o| observations.getPtr(std.meta.activeTag(o.observation)).* += 1,
            .driver => |d| {
                outcomes.getPtr(std.meta.activeTag(d.outcome)).* += 1;
                switch (d.outcome) {
                    .ok, .gave_up => {},
                    .failed => |f| failures.getPtr(f).* += 1,
                }
            },
            .stale_result => |stale| stale_outcomes.getPtr(std.meta.activeTag(stale.outcome)).* += 1,
            .read => |*read| if (@import("coverage.zig").reads.indexOf(&read.call)) |made| {
                reads_made[made] += 1;
            } else {
                reads_of_the_loop += 1;
            },
            .malformed => |bad| malformed.getPtr(bad.kind).* += 1,
            .register, .registers, .clock, .follow, .connect, .restart, .save, .rebuild, .settle => {},
        }
    }
    // Every case of every list, a driver's answers and a port's kinds among them: a case added to
    // one of them is one the generator has to make.
    inline for (.{ &kinds, &calls, &observations, &outcomes, &stale_outcomes, &failures, &port_kinds, &malformed, &modes, &crashes }) |seen| {
        for (std.enums.values(@TypeOf(seen.*).Key)) |key| {
            if (seen.get(key) == 0) {
                std.debug.print("never made: {s}\n", .{@tagName(key)});
                return error.TestUnexpectedResult;
            }
        }
    }
    // Every read the core's tables answer, and none the loop alone answers.
    for (reads_made) |made| try testing.expect(made > 0);
    try testing.expectEqual(@as(u32, 0), reads_of_the_loop);
    // Most drivers do what they are asked, and most ports are of the kind the engine opens.
    try testing.expect(outcomes.get(.ok) > 2 * outcomes.get(.failed));
    try testing.expect(port_kinds.get(.oneshot_callback) > 3 * port_kinds.get(.forward));
    try testing.expect(checkpoints_zero > 0);
}

test "the same seed gives the same history, and another seed another" {
    var a = Gen.init(5, 3);
    var b = Gen.init(5, 3);
    var c = Gen.init(6, 3);
    const x = try testing.allocator.create(Action);
    defer testing.allocator.destroy(x);
    const y = try testing.allocator.create(Action);
    defer testing.allocator.destroy(y);
    var differs = false;
    for (0..500) |_| {
        a.next(x);
        b.next(y);
        try testing.expect(@import("same.zig").eql(Action, x, y));
        c.next(y);
        if (!@import("same.zig").eql(Action, x, y)) differs = true;
    }
    try testing.expect(differs);
}

test "pressure fills the links, leaves some past their time and asks for one operation too many" {
    var p: Pressure = .{};
    p.start();
    const action = try testing.allocator.create(Action);
    defer testing.allocator.destroy(action);
    var requests: usize = 0;
    var approvals: usize = 0;
    var ticks: usize = 0;
    var settles: usize = 0;
    var steps: usize = 0;
    while (p.next(action)) : (steps += 1) {
        try testing.expect(steps < 100_000);
        switch (action.*) {
            .observe => requests += 1,
            .call => approvals += 1,
            .clock => ticks += 1,
            .driver => {},
            // Once: the faults stop while a sign-in's port is being bound.
            .settle => settles += 1,
            .register, .registers, .stale_result, .malformed, .follow, .connect, .restart, .save, .rebuild, .read => return error.TestUnexpectedResult,
        }
    }
    try testing.expectEqual(@as(usize, 1), settles);
    try testing.expect(requests > limits.links + limits.operations);
    try testing.expect(approvals > limits.operations);
    try testing.expect(ticks >= 2);
}

test "a history opens with a setup of main and a drop of it while it is being set up" {
    var g = Gen.init(3, 3);
    const action = try testing.allocator.create(Action);
    defer testing.allocator.destroy(action);
    // The first caller's first call opens its session, and its second sets main up.
    for (0..2) |_| {
        g.next(action);
        try testing.expect(action.call.call.computers == .setup);
        try testing.expectEqual(actions.Crash.none, action.call.around.crash);
    }
    g.next(action);
    const dropped = Pick.of(action.call.call.computers.drop.computer);
    try testing.expect(dropped.held and dropped.index == 0);
    // From there on the history is the seed's.
    try testing.expectEqual(Pressure.Stage.idle, g.pressure.stage);
}

test "half the controls and restores are followed by a drop of the same computer" {
    var g = Gen.init(9, 3);
    const action = try testing.allocator.create(Action);
    defer testing.allocator.destroy(action);
    var moves: u32 = 0;
    var chased: u32 = 0;
    var before: ?ids.ComputerId = null;
    for (0..20_000) |_| {
        g.next(action);
        if (before) |computer| {
            // Only a drop of that computer, made on purpose, follows: nothing else comes between.
            switch (action.call.call.computers) {
                .drop => |a| if (a.computer == computer) {
                    chased += 1;
                },
                .setup, .start, .stop, .pause, .@"resume" => return error.TestUnexpectedResult,
            }
        }
        before = g.chase;
        if (Gen.moved(action) != null) moves += 1;
    }
    try testing.expect(moves > 500);
    try testing.expect(chased > moves / 3 and chased < 2 * moves / 3);
}
