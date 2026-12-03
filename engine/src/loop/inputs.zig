//! The steps an input goes through between where it came from and the disk, which `runtime.zig`
//! runs in order for the server and the loop's simulator alike (`core-and-its-loop-simulated`):
//! a call's secret value is taken out before the core sees it, a call that would write one where
//! it stays is refused, a URL a program asked to open loses any value it holds, and once the core
//! changed the state and the input's slot is flushed, the vault follows the secrets and the record
//! is written.

const std = @import("std");
const engine = @import("engine");
const secret_vault = @import("secret_vault.zig");
const recording_mod = @import("recording.zig");

const api = engine.api;
const core = engine.core;
const input = core.input;
const Vault = secret_vault.Vault;

/// A call as the core may see it: its frame, the body sealed, and the secret's value it carried,
/// which points into the body it came in; or the refusal it gets before the core sees it.
pub const Sealed = union(enum) {
    ok: struct { frame: input.Frame, secret_value: ?[]const u8 },
    refused: api.ErrorCode,
};

/// Seals a request's body with `seal_key`: a `secrets.add` carries its value's digest in place of
/// its value. One whose name or hosts hold its own value is refused: they enter the state and the
/// log as they are. `body_buf` holds the sealed body, and `scratch` is wiped.
pub fn seal(
    seal_key: *const [32]u8,
    origin: api.CallerOrigin,
    header: api.Header,
    body: []const u8,
    body_buf: []u8,
    scratch: *api.Request,
) Sealed {
    const sealed = api.seal(seal_key, header, body, body_buf, scratch) catch |err| switch (err) {
        error.BodyTooLarge, error.BodySizeMismatch, error.CrcMismatch => return .{ .refused = .invalid_input },
        error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return .{ .refused = .invalid_input },
        error.NoSpace => return .{ .refused = .invalid_input },
    };
    if (guardSecrets(sealed)) |code| return .{ .refused = code };
    return .{ .ok = .{ .frame = .{ .origin = origin, .header = header, .sealed = sealed.body }, .secret_value = sealed.secret_value } };
}

/// The refusal of a `secrets.add` whose value is empty, or whose name or hosts hold its value in
/// any form the vault looks for: a name may hold the value's URL-safe base64, which the vault
/// does not know yet when the name enters the state and the log. A client checks the value as it
/// is before it sends, so a refusal here is for a client that did not, or for another form.
fn guardSecrets(sealed: api.Sealed) ?api.ErrorCode {
    const value = sealed.secret_value orelse return null;
    if (value.len == 0) return .invalid_input;
    var req: api.SealedRequest = undefined;
    defer std.crypto.secureZero(u8, std.mem.asBytes(&req));
    api.decodeAll(api.SealedRequest, sealed.body, &req) catch |err| switch (err) {
        error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return .invalid_input,
    };
    switch (req.call) {
        .secrets => |s| switch (s) {
            .add => |*a| {
                var forms: secret_vault.Forms = undefined;
                forms.fill(value);
                defer forms.wipe();
                if (forms.foundIn(a.name.slice())) return .invalid_input;
                for (a.allowed_hosts.constSlice()) |*h| {
                    if (forms.foundIn(h.slice())) return .invalid_input;
                }
            },
            .attach, .detach, .delete => {},
        },
        .computers, .network, .checkpoints, .links, .ports => {},
    }
    return null;
}

/// Whether a validated request must be refused before the core sees it: text it carries that
/// enters the state, the log, the events and the record as it is (a name, a host, a label, a
/// variable's name) holds the value of a secret the vault holds, or the value a `secrets.add`
/// carries is already in text the state holds, which is already on disk. Such a call is refused,
/// never changed. Only a call the core has not answered yet is held to it: a repeat gets its first
/// reply, as every repeat.
pub fn refused(state: *const core.State, vault: *const Vault, in: *const input.Input, sealed_body: []const u8, secret_value: ?[]const u8) bool {
    if (!isFreshRequest(state, in)) return false;
    var req: api.SealedRequest = undefined;
    defer std.crypto.secureZero(u8, std.mem.asBytes(&req));
    api.decodeAll(api.SealedRequest, sealed_body, &req) catch |err| switch (err) {
        // Validation refuses it by name.
        error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return false,
    };
    if (callHoldsSecret(vault, &req.call)) return true;
    if (secret_value) |v| if (stateHoldsValue(state, v)) return true;
    return false;
}

pub fn isFreshRequest(state: *const core.State, in: *const input.Input) bool {
    const r = switch (in.body) {
        .request => |*req| req,
        .register, .driver, .clock, .observation => return false,
    };
    const idx = for (state.sessions.constSlice(), 0..) |*s, i| {
        if (s.id == r.session) break i;
    } else return false;
    const last = state.sessions.items[idx].last orelse return r.number == 1;
    const next = std.math.add(u64, last.number, 1) catch |err| switch (err) {
        error.Overflow => return false,
    };
    return r.number == next;
}

/// Whether any text of `call` that the engine keeps holds a value the vault holds. Every call is
/// named, so a call added later does not compile until it says what text it carries.
fn callHoldsSecret(vault: *const Vault, call: *const api.SealedCall) bool {
    return switch (call.*) {
        .computers => |*c| switch (c.*) {
            .setup => |*s| textHolds(vault, &s.name),
            .start, .stop, .pause, .@"resume", .drop => false,
        },
        .network => |*n| switch (n.*) {
            .allow_host, .revoke_host => |*h| textHolds(vault, &h.host),
            .set_mode => false,
        },
        .secrets => |*sc| switch (sc.*) {
            .add => |*a| textHolds(vault, &a.name) or hostsHold(vault, &a.allowed_hosts),
            .attach => |*a| textHolds(vault, &a.env_var),
            .detach, .delete => false,
        },
        .checkpoints => |*cp| switch (cp.*) {
            .create => |*cr| if (cr.label) |*l| textHolds(vault, l) else false,
            .fork => |*f| textHolds(vault, &f.name),
            .restore => false,
        },
        .links => |l| switch (l) {
            .approve, .deny => false,
        },
        .ports => |pc| switch (pc) {
            .open, .close => false,
        },
    };
}

fn textHolds(vault: *const Vault, t: anytype) bool {
    const bytes = t.checkedSlice() orelse return false;
    return vault.appearsIn(bytes);
}

fn hostsHold(vault: *const Vault, hosts: *const api.SecretHosts) bool {
    const list = hosts.checkedSlice() orelse return false;
    for (list) |*h| {
        if (textHolds(vault, h)) return true;
    }
    return false;
}

/// Whether `value`, in any form the vault looks for, is in any text from outside the state holds,
/// all of which a save writes as it is: the names and hosts of computers and secrets, the
/// variables secrets are attached as, labels and the URLs of links, in the rows, the replies kept
/// for sessions, the operations under way, and every event of the ring, of things since gone
/// too. The engine's own words, such as a placeholder, are not looked at, as the vault never
/// looks at them: a short value such as `1` is no more refused than it is redacted from them.
fn stateHoldsValue(state: *const core.State, value: []const u8) bool {
    var forms: secret_vault.Forms = undefined;
    forms.fill(value);
    defer forms.wipe();
    return textsHold(&forms, state);
}

/// Whether any `api.Text` from outside in `item`, through its structs, lists, tagged unions and
/// optionals, holds one of `forms`. A ring is read as it holds its events: the live ones alone.
fn textsHold(forms: *const secret_vault.Forms, item: anytype) bool {
    const T = @TypeOf(item.*);
    if (comptime !holdsText(T)) return false;
    if (T == core.events.Ring) {
        var seq = item.oldest();
        while (seq <= item.last) : (seq += 1) {
            const r = item.get(seq) orelse continue;
            if (textsHold(forms, r)) return true;
        }
        return false;
    }
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            if (comptime @hasDecl(T, "text_kind")) {
                if (comptime !fromOutside(T.text_kind)) return false;
                return forms.foundIn(item.checkedSlice() orelse return false);
            }
            if (comptime @hasDecl(T, "Item")) {
                for (item.checkedSlice() orelse return false) |*x| {
                    if (textsHold(forms, x)) return true;
                }
                return false;
            }
            inline for (info.field_names) |name| {
                if (textsHold(forms, &@field(item.*, name))) return true;
            }
            return false;
        },
        .@"union" => switch (item.*) {
            inline else => |*payload| return textsHold(forms, payload),
        },
        .optional => return if (item.*) |*v| textsHold(forms, v) else false,
        .array => {
            for (item) |*x| {
                if (textsHold(forms, x)) return true;
            }
            return false;
        },
        else => return false,
    }
}

/// Whether text of `kind` is chosen outside the engine, by a caller or a program inside a
/// computer, and enters the state as it came.
fn fromOutside(comptime kind: api.TextKind) bool {
    return switch (kind) {
        .computer_name, .secret_name, .host, .env_var, .label, .url, .path => true,
        // A value never enters the state; the others are the engine's own words, or never in the
        // state.
        .secret_value, .placeholder, .ssh_alias, .ssh_user, .ssh_command, .record_lines, .receipt_title, .fact, .chunk => false,
    };
}

/// Whether a value of `T` can hold an `api.Text` from outside.
fn holdsText(comptime T: type) bool {
    @setEvalBranchQuota(100_000);
    return switch (@typeInfo(T)) {
        .@"struct" => |info| blk: {
            if (@hasDecl(T, "text_kind")) break :blk fromOutside(T.text_kind);
            if (@hasDecl(T, "Item")) break :blk holdsText(T.Item);
            for (info.field_types) |F| {
                if (holdsText(F)) break :blk true;
            }
            break :blk false;
        },
        .@"union" => |info| blk: {
            if (info.tag_type == null) break :blk false;
            for (info.field_types) |F| {
                if (holdsText(F)) break :blk true;
            }
            break :blk false;
        },
        .optional => |info| holdsText(info.child),
        .array => |info| holdsText(info.child),
        else => false,
    };
}

/// What becomes of a driver's word before validation: kept as it came, kept with a secret's value
/// taken out, or dropped.
pub const Taken = enum { keep, redacted, drop };

/// Whether `raw` brings text a program inside a computer chose, which is dropped, its text wiped,
/// while a secret of the state has no value in the vault to take out of it (`VaultGate`): a URL
/// a program asked to open. Results of effects and the clock carry none, and pass.
pub fn dropWhileGated(raw: *input.Raw) bool {
    switch (raw.*) {
        .observation => |*o| switch (o.*) {
            .link_requested => |*l| {
                _ = wipeAndDrop(&l.url);
                return true;
            },
            .port_finished, .computer_exited => return false,
        },
        .frame, .driver, .clock => return false,
    }
}

/// Replaces a secret's value in a URL a program inside asked to open by the secret's placeholder,
/// before it enters the state, the log or an event: the URL is text the program chose. The
/// observation is dropped when there is no memory to take the value out, when the URL with its
/// placeholders is longer than `api.Url.capacity`, or when the URL with its `%XX` escapes undone
/// still holds a value: a library that puts a value in a query escapes the bytes a URL reserves,
/// and a browser undoes them. A dropped observation's URL is wiped, so the value is left in no
/// byte of it.
pub fn redactObservation(gpa: std.mem.Allocator, vault: *const Vault, raw: *input.Raw) Taken {
    switch (raw.*) {
        .observation => |*o| switch (o.*) {
            .link_requested => |*l| if (l.url.checkedSlice()) |text| {
                var taken: Taken = .keep;
                if (vault.appearsIn(text)) {
                    const redacted = vault.redact(gpa, text) catch |err| switch (err) {
                        error.OutOfMemory => return wipeAndDrop(&l.url),
                    };
                    defer {
                        std.crypto.secureZero(u8, redacted);
                        gpa.free(redacted);
                    }
                    // A placeholder is longer than some values: a URL that no longer fits a link
                    // is dropped whole, never cut, which would end it inside a placeholder and
                    // send the browser where the program never asked.
                    l.url = api.Url.init(redacted) catch |err| switch (err) {
                        error.TooLong => return wipeAndDrop(&l.url),
                    };
                    taken = .redacted;
                }
                if (escapedHoldsValue(vault, l.url.slice())) return wipeAndDrop(&l.url);
                return taken;
            },
            .port_finished, .computer_exited => {},
        },
        .frame, .driver, .clock => {},
    }
    return .keep;
}

/// How many times a URL's escapes are undone: a URL nested in a query is escaped once more for
/// each level, `/` written `%2F`, then `%252F`, and each page it passes through undoes one.
const escape_levels_max = 4;

/// Whether `url` with its `%XX` escapes undone, once or again up to `escape_levels_max` times,
/// and with `+` read as a space too, as a query is read, holds a value the vault holds. Each
/// decoded copy is wiped.
fn escapedHoldsValue(vault: *const Vault, url: []const u8) bool {
    if (std.mem.indexOfAny(u8, url, "%+") == null) return false;
    var bufs: [2][api.Url.capacity]u8 = undefined;
    defer std.crypto.secureZero(u8, std.mem.asBytes(&bufs));
    for ([_]bool{ false, true }) |plus_is_space| {
        var text = url;
        for (0..escape_levels_max) |level| {
            const decoded = percentDecode(text, &bufs[level % 2], plus_is_space);
            if (std.mem.eql(u8, decoded, text)) break;
            if (vault.appearsIn(decoded)) return true;
            text = decoded;
        }
    }
    return false;
}

/// `url` with each `%` and two hex digits, of either case, as the byte they name, into `out`,
/// which is as long as any URL. A `%` not followed by two hex digits stays as it is.
fn percentDecode(url: []const u8, out: *[api.Url.capacity]u8, plus_is_space: bool) []const u8 {
    var o: usize = 0;
    var i: usize = 0;
    while (i < url.len and o < out.len) : (o += 1) {
        if (url[i] == '%' and i + 2 < url.len) {
            const hi = std.fmt.charToDigit(url[i + 1], 16) catch |err| switch (err) {
                error.InvalidCharacter => null,
            };
            const lo = std.fmt.charToDigit(url[i + 2], 16) catch |err| switch (err) {
                error.InvalidCharacter => null,
            };
            if (hi != null and lo != null) {
                out[o] = hi.? * 16 + lo.?;
                i += 3;
                continue;
            }
        }
        out[o] = if (plus_is_space and url[i] == '+') ' ' else url[i];
        i += 1;
    }
    return out[0..o];
}

/// Zeroes every byte of a URL that held a secret's value, and drops the observation it came in.
fn wipeAndDrop(url: *api.Url) Taken {
    std.crypto.secureZero(u8, &url.bytes);
    url.len = 0;
    return .drop;
}

pub const RecordError = error{ WriteFailed, OutOfMemory };

/// The secrets an input deleted, each with the value its tombstone holds, valid until the
/// tombstone is erased: what the runtime writes to the Keychain once the input is durable.
pub const Buried = struct {
    items: [core.limits.events_per_input_max]struct { id: api.SecretId, value: []const u8 } = undefined,
    len: usize = 0,
};

/// After `core.apply` changed the state and the input's slot is flushed at `wall_ns`: the vault
/// follows the secrets the input added and deleted, then the input's record lines are written and
/// made durable. `secret_value` is the value of a `secrets.add`: it goes into the vault before the
/// lines are written, so they are written with it known. A value is kept only for a secret this
/// input added: a repeated `secrets.add` whose secret was deleted since never brings it back.
pub fn followAndRecord(
    state: *const core.State,
    vault: *Vault,
    recording: *recording_mod.Recording,
    events: ?core.EventRange,
    secret_value: ?[]const u8,
    wall_ns: i64,
    buried: *Buried,
) RecordError!void {
    const range = events orelse return;
    var seq = range.first;
    while (seq <= range.last) : (seq += 1) {
        const r = state.ring.get(seq) orelse continue;
        switch (r.event) {
            .secret_added => |e| if (secret_value) |v| {
                // The vault holds as many values as the state holds secrets, and only theirs, so
                // there is always room. Were there none, the value could not be taken out of what
                // the engine writes: the engine stops rather than carry on without it.
                vault.put(e.secret, v) catch |err| switch (err) {
                    error.Full, error.TooLong => return error.WriteFailed,
                };
            },
            // The value stays, searched for only, until you say the secret is revoked.
            .secret_deleted => |e| if (vault.bury(e.secret)) |v| {
                buried.items[buried.len] = .{ .id = e.secret, .value = v };
                buried.len += 1;
            },
            .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state => {},
            .computer_dropped, .computer_checkpoint, .network_mode, .host_allowed, .host_revoked => {},
            .secret_host, .secret_attached, .secret_detached, .link_requested => {},
            .link_resolved, .port_opening, .port_state, .port_closed, .operation_started, .operation_finished => {},
            .computer_epochs => {},
        }
    }
    recording.record(state, range, wall_ns) catch |err| switch (err) {
        error.WriteFailed, error.Damaged, error.VersionUnsupported, error.ReadFailed, error.NameTooLong => return error.WriteFailed,
        error.OutOfMemory => return error.OutOfMemory,
    };
}

/// A repeat of a `secrets.add` answered with its first reply, after a restart emptied the vault:
/// its digest, made with the same key, shows it carries the same value, which goes back in the
/// vault while the secret still exists. A secret deleted since stays deleted. A value that text
/// the state took since the restart already holds stays out, as a new `secrets.add` of it is
/// refused: the secret is as after a restart before it is added again, and nothing the engine
/// hands out from the state, an event a follower replays or a row of a read, holds a value the
/// vault holds. A value the vault cannot keep is one the engine could not take out of what it
/// writes: it stops rather than carry on without it.
pub fn keepRepeatedValue(state: *const core.State, vault: *Vault, reply: api.Reply, secret_value: ?[]const u8) error{WriteFailed}!void {
    const v = secret_value orelse return;
    switch (reply) {
        .accepted => |acc| switch (acc) {
            .secret => |added| {
                const exists = for (state.secrets.constSlice()) |*s| {
                    if (s.id == added.secret) break true;
                } else false;
                if (exists and !vault.has(added.secret) and !stateHoldsValue(state, v)) vault.put(added.secret, v) catch |err| switch (err) {
                    error.Full, error.TooLong => return error.WriteFailed,
                };
            },
            .unchanged, .op, .computer, .attachment, .checkpoint, .link, .link_callback, .link_denied, .port => {},
        },
        .refused => {},
    }
}
// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

/// An observation that a program inside computer 1 asked to open `url`.
fn linkRequested(url: []const u8) !input.Raw {
    return .{ .observation = .{ .link_requested = .{ .computer = @fromBackingInt(1), .helper_gen = 1, .url = try api.Url.init(url) } } };
}

test "AUDIT-L: a URL that grows past its bound once a value is taken out is dropped, never cut" {
    var vault = try Vault.init(testing.allocator);
    defer vault.deinit();
    try vault.put(@fromBackingInt(1), "hunter2");
    // Each `hunter2` becomes `silo-secret-1`, six bytes longer: the URL fits as it came, and
    // would not once its values are taken out.
    var url: [api.Url.capacity]u8 = undefined;
    var w: std.Io.Writer = .fixed(&url);
    try w.writeAll("https://x.example/?");
    while (w.end + "hunter2&".len <= url.len) try w.writeAll("hunter2&");
    var raw = try linkRequested(w.buffered());
    const taken = redactObservation(testing.allocator, &vault, &raw);
    if (taken != .drop) {
        const kept = raw.observation.link_requested.url.slice();
        std.debug.print("{t}: a URL of {d} bytes, ending {s}\n", .{ taken, kept.len, kept[kept.len - 16 ..] });
        return error.TestUnexpectedResult;
    }
    try expectWiped(&raw);

    // One that still fits is kept, with its value taken out whole.
    var short = try linkRequested("https://x.example/?code=hunter2");
    try testing.expectEqual(Taken.redacted, redactObservation(testing.allocator, &vault, &short));
    try testing.expectEqualStrings("https://x.example/?code=silo-secret-1", short.observation.link_requested.url.slice());
}

/// A URL of `len` bytes, `https://x.example/?` then `a`s, ending in `hunter2`.
fn paddedToSecret(buf: *[api.Url.capacity]u8, len: usize) []const u8 {
    const head = "https://x.example/?";
    const tail = "hunter2";
    @memcpy(buf[0..head.len], head);
    @memset(buf[head.len .. len - tail.len], 'a');
    @memcpy(buf[len - tail.len .. len], tail);
    return buf[0..len];
}

/// Fails unless no byte of the observation's URL is left: a dropped URL held a secret's value.
fn expectWiped(raw: *const input.Raw) !void {
    const url = &raw.observation.link_requested.url;
    try testing.expectEqual(0, url.len);
    try testing.expect(std.mem.allEqual(u8, &url.bytes, 0));
}

test "AUDIT-L: a URL redacted to exactly its bound is kept, one byte past it is dropped and wiped" {
    var vault = try Vault.init(testing.allocator);
    defer vault.deinit();
    try vault.put(@fromBackingInt(1), "hunter2");
    const grows = "silo-secret-1".len - "hunter2".len;
    var buf: [api.Url.capacity]u8 = undefined;

    var fits = try linkRequested(paddedToSecret(&buf, api.Url.capacity - grows));
    try testing.expectEqual(Taken.redacted, redactObservation(testing.allocator, &vault, &fits));
    const kept = fits.observation.link_requested.url.slice();
    try testing.expectEqual(api.Url.capacity, kept.len);
    try testing.expect(std.mem.endsWith(u8, kept, "a" ++ "silo-secret-1"));

    var past = try linkRequested(paddedToSecret(&buf, api.Url.capacity - grows + 1));
    try testing.expectEqual(Taken.drop, redactObservation(testing.allocator, &vault, &past));
    try expectWiped(&past);
}

test "AUDIT-L: a URL dropped for want of memory is wiped" {
    var vault = try Vault.init(testing.allocator);
    defer vault.deinit();
    try vault.put(@fromBackingInt(1), "hunter2");
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    var raw = try linkRequested("https://x.example/?code=hunter2");
    try testing.expectEqual(Taken.drop, redactObservation(failing.allocator(), &vault, &raw));
    try expectWiped(&raw);
}

test "AUDIT-L: every secret in one URL is taken out, each by its own placeholder" {
    var vault = try Vault.init(testing.allocator);
    defer vault.deinit();
    try vault.put(@fromBackingInt(1), "hunter2");
    try vault.put(@fromBackingInt(2), "s3cr3t");
    var raw = try linkRequested("https://x.example/?a=hunter2&b=s3cr3t&c=hunter2");
    try testing.expectEqual(Taken.redacted, redactObservation(testing.allocator, &vault, &raw));
    try testing.expectEqualStrings(
        "https://x.example/?a=silo-secret-1&b=silo-secret-2&c=silo-secret-1",
        raw.observation.link_requested.url.slice(),
    );
}
