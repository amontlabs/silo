//! `helper-sim`: the deterministic simulator of the world of helper processes
//! (`computers-linux-main-on-a-mac` Cluster A `SiloHelper`; `open-limited-or-closed` and
//! `secrets-held-outside` Cluster B `SiloBoundary`; `sign-in-from-a-computer` `SiloSignInV2`).
//!
//! The world holds two computers, each with its durable lease, its lock, its launchd job, its
//! helper processes (one per generation), their gvproxy, connections, secret values and one-shot
//! port, the transport between the engine and each helper (which loses, repeats and reorders),
//! the clock and its deadlines, the guest and the browser. The helper's decisions are the
//! `helper_daemon` module's own: `Helper`, `lease.isDead`, `gvproxy.restartPolicy`,
//! `gvproxy.Conns`, `gvproxy.Belief`, `deadline.onDeadline`, `signin.Port` and `secrets.Vault`.
//! The engine's side is written here, by the rules of the protocol models, as the engine will.
//!
//! Each seed runs one history: random inputs, protocol steps and faults (at most the history's
//! fault budget), every safety law checked after every step; then a settle, with no input and
//! no fault, which must reach agreement within a number of steps (`liveness-has-a-number`); then,
//! in a history with no fault, probes: a start, a policy change, a request, a sign-in and a
//! secret's delete, each of which must complete within its number of steps.
//!
//! Each of the seven planted faults is shown caught by a law it breaks.

const std = @import("std");
const hd = @import("helper_daemon");

const Lease = hd.lease.Lease;
const Policy = hd.lease.Policy;
const Mode = hd.lease.Mode;
const Helper = hd.Helper;
const Conns = hd.gvproxy.Conns(8);
const Belief = hd.gvproxy.Belief;
const Vault = hd.secrets.Vault(2);
const Port = hd.signin.Port;
const Deadline = hd.deadline.Deadline;
const Op = hd.deadline.Op;

pub const computers = 2;
/// Helper generations a computer may start in one history.
pub const gens_max = 5;
pub const queue_cap = 6;
pub const hosts = [_][]const u8{ "h1", "h2" };
pub const refs = [_]u64{ 1, 2 };
pub const epochs_max = 12;
pub const deadline_span: u64 = 50;
/// The one-shot port both computers ask for: a sibling's port on the same number.
pub const callback_port: u16 = 4321;
pub const callback_path = "/callback";

/// Steps within which a settled world agrees (`liveness-has-a-number`).
pub const settle_bound: usize = 3000;
/// Steps within which each probe of a fault-free history completes.
pub const probe_bound: usize = 3000;

/// A fault planted on purpose, to show a law catches it.
pub const Planted = enum {
    none,
    /// The fence of a start being given up counts as proof that its helper is gone.
    fence_counts_as_dead,
    /// A stop ends once its command is sent.
    stop_done_on_send,
    /// gvproxy started again takes the helper's policy, not the lease's newer one.
    no_gv_lease,
    /// A policy applied cuts no connection.
    no_conn_cut,
    /// The boundary refuses every request while no fault has happened.
    boundary_refuses_all,
    /// With no fault, a helper never takes the lock and exits.
    helper_never_locks,
    /// With no fault, the helper fails every bind of a one-shot port.
    signin_never_binds,
};

pub const Law = enum {
    // Safety, checked after every step.
    one_helper_holds_a_computer,
    only_the_leased_helper_runs,
    recorded_stopped_is_dead,
    dropped_computer_leaves_nothing,
    no_helper_runs_a_replaced_disk,
    applied_mode_never_goes_back,
    a_generation_boots_once,
    status_is_of_this_computer,
    engine_ends_only_what_is_wanted_gone,
    one_network_stack_per_computer,
    no_request_after_a_narrowing_is_told,
    no_connection_outlives_its_policy,
    gvproxy_restarts_no_wider_than_the_lease,
    ports_belong_to_the_guest_that_asked,
    a_deleted_secret_is_wiped,
    // Liveness, each within its number of steps.
    wanted_and_seen_agree,
    a_start_with_no_fault_runs,
    policy_converges,
    an_allowed_request_is_forwarded,
    a_fault_free_sign_in_completes,
    secrets_delete_converges,
};

/// The laws a planted fault is caught by: the first law it breaks is one of these.
pub fn caughtBy(p: Planted) []const Law {
    return switch (p) {
        .none => &.{},
        .fence_counts_as_dead => &.{ .applied_mode_never_goes_back, .recorded_stopped_is_dead, .only_the_leased_helper_runs },
        .stop_done_on_send => &.{ .recorded_stopped_is_dead, .only_the_leased_helper_runs },
        .no_gv_lease => &.{ .gvproxy_restarts_no_wider_than_the_lease, .no_request_after_a_narrowing_is_told },
        .no_conn_cut => &.{.no_connection_outlives_its_policy},
        .boundary_refuses_all => &.{.an_allowed_request_is_forwarded},
        .helper_never_locks => &.{.a_start_with_no_fault_runs},
        .signin_never_binds => &.{.a_fault_free_sign_in_completes},
    };
}

pub const Violation = struct {
    law: Law,
    seed: u64,
    step: usize,
    computer: usize,
    what: []const u8,
};

const Phase = enum { stopped, starting, giving_up, running, stopping, restoring_stop, restoring_start, dropping, dropped };

const MsgKind = enum { stop, policy, control, secrets, open_port, close_port, status, port_bound, port_failed };

const Msg = struct {
    kind: MsgKind,
    computer: u64,
    gen: u64,
    effect: u64 = 0,
    epoch: u64 = 0,
    running: bool = false,
    last_effect: u64 = 0,
    secrets_effect: u64 = 0,
    /// The link whose one-shot port listens in the helper; 0 when none does.
    port_link: u64 = 0,
};

const Queue = struct {
    items: [queue_cap]Msg = undefined,
    len: usize = 0,

    fn push(q: *Queue, m: Msg) bool {
        if (q.len >= queue_cap) return false;
        q.items[q.len] = m;
        q.len += 1;
        return true;
    }

    fn take(q: *Queue, i: usize) Msg {
        const m = q.items[i];
        std.mem.copyForwards(Msg, q.items[i .. q.len - 1], q.items[i + 1 .. q.len]);
        q.len -= 1;
        return m;
    }

    fn dropGen(q: *Queue, gen: u64) void {
        var i: usize = 0;
        while (i < q.len) {
            if (q.items[i].gen == gen) {
                _ = q.take(i);
            } else i += 1;
        }
    }
};

const Gv = struct { socket: u64, policy: Policy };
const Confirm = struct { socket: u64, epoch: u64 };

/// A helper process, one per generation.
const Proc = struct {
    alive: bool = false,
    launched: bool = false,
    pid: u64 = 0,
    h: Helper,
    vm_disk: u64 = 0,
    gv: ?Gv = null,
    belief: Belief = .{},
    confirms: [4]Confirm = undefined,
    confirms_len: usize = 0,
    conns: Conns = .{},
    /// Requests written on a connection and not yet decided by the boundary.
    requests: [8]u64 = undefined,
    requests_len: usize = 0,
    vault: Vault = .{},
    port: ?Port = null,
    port_link: u64 = 0,
    asks: hd.signin.Asks = .{},
    secrets_effect: u64 = 0,

    fn booted(p: *const Proc) bool {
        return p.alive and p.h.phase == .booted;
    }

    fn holding(p: *const Proc) bool {
        return p.alive and (p.h.phase == .holding or p.h.phase == .booted);
    }
};

const Link = enum { none, approved, listening, done };

const Comp = struct {
    id: u64,
    phase: Phase = .stopped,
    /// The lease file, durable once written.
    lease: Lease,
    effect: u64 = 0,
    start_effect: u64 = 0,
    stop_effect: u64 = 0,
    gen_next: u64 = 1,
    leased_gens: [gens_max + 1]bool = @splat(false),
    boots: [gens_max + 1]u8 = @splat(0),
    op_deadline: Deadline = .{},
    job: ?u64 = null,
    lock_holder: ?u64 = null,
    procs: [gens_max + 1]Proc,
    to_h: Queue = .{},
    to_e: Queue = .{},
    // Network policy.
    policies: [epochs_max + 1]Policy = undefined,
    told_epoch: u64 = 0,
    told_by_kill: bool = false,
    pending_epoch: ?u64 = null,
    acked_epoch: u64 = 0,
    policy_deadline: Deadline = .{},
    narrowing: bool = false,
    kill_floor: u64 = 0,
    // A control (pause, resume, checkpoint) under way.
    control: ?u64 = null,
    control_deadline: Deadline = .{},
    not_observed: bool = false,
    // Secrets: a delete under way, and the deletes told.
    delete_effect: ?u64 = null,
    deleted_told: [refs.len]bool = @splat(false),
    secrets_pending: ?u64 = null,
    // Sign-in.
    link: Link = .none,
    link_effect: u64 = 0,
    link_gen: u64 = 0,
    link_forwards: u32 = 0,
    // Requests forwarded.
    forwarded: u64 = 0,

    fn live(c: *const Comp) ?*const Proc {
        for (&c.procs) |*p| {
            if (p.booted()) return p;
        }
        return null;
    }

    fn anyAlive(c: *const Comp) bool {
        for (c.procs) |p| {
            if (p.alive) return true;
        }
        return false;
    }

    fn lockFree(c: *const Comp) bool {
        return c.lock_holder == null;
    }

    fn giving(c: *const Comp) bool {
        return c.phase == .giving_up;
    }
};

/// Every action of the world, for coverage: each must fire in the fixed seeds.
pub const Action = enum {
    // Inputs.
    u_start,
    u_stop,
    u_mode,
    u_restore,
    u_drop,
    u_control,
    u_attach,
    u_detach,
    u_approve,
    e_expire_link,
    g_open,
    g_send,
    b_callback,
    b_extra,
    // Protocol steps.
    launch_run,
    h_wait_poll,
    h_boot,
    h_status,
    h_recv,
    e_recv,
    e_resend,
    e_start_deadline,
    e_give_up_done,
    e_stop_done,
    e_restore_swap,
    e_restore_deadline,
    e_drop_done,
    e_bootout,
    e_kill,
    e_policy_dead,
    e_policy_deadline,
    e_control_deadline,
    e_secrets_dead,
    e_gone,
    h_gv_restart,
    gv_apply,
    gv_confirm,
    h_gv_confirm,
    b_fwd,
    h_load,
    timer,
    // Faults.
    f_h_crash,
    /// The machine ends from inside (`sudo reboot`): its helper exits.
    f_guest_exit,
    f_gv_crash,
    f_lose,
    f_dup,
    f_reorder,
    f_misroute,
};

const Class = enum { input, protocol, fault };

/// How many values of its parameter an action reads: a generation, one of two (a host, a
/// secret, a queue, a reordered delivery), or none. Each action is a candidate once per value,
/// so that none weighs more for a parameter it ignores.
fn spanOf(a: Action) u64 {
    return switch (a) {
        .h_wait_poll, .h_boot, .h_status, .h_recv, .h_gv_restart, .gv_apply, .gv_confirm, .h_gv_confirm, .b_fwd, .h_load, .f_h_crash, .f_guest_exit, .f_gv_crash, .f_reorder => gens_max + 1,
        .u_attach, .u_detach, .g_open, .g_send, .f_lose, .f_dup, .e_recv => 2,
        else => 1,
    };
}

fn classOf(a: Action) Class {
    return switch (a) {
        .u_start, .u_stop, .u_mode, .u_restore, .u_drop, .u_control, .u_attach, .u_detach, .u_approve, .e_expire_link, .g_open, .g_send, .b_callback, .b_extra => .input,
        .f_h_crash, .f_guest_exit, .f_gv_crash, .f_lose, .f_dup, .f_reorder, .f_misroute => .fault,
        else => .protocol,
    };
}

pub const Options = struct {
    seed: u64,
    faults_max: u32,
    planted: Planted = .none,
};

pub const World = struct {
    rand: std.Random.DefaultPrng,
    opts: Options,
    faults: u32 = 0,
    now: u64 = 0,
    next_pid: u64 = 100,
    next_conn: u64 = 1,
    next_socket: u64 = 1,
    step: usize = 0,
    comps: [computers]Comp,
    /// The computer and generation that hold the callback port on the Mac.
    port_owner: ?struct { c: usize, gen: u64 } = null,
    violation: ?Violation = null,
    /// Set while the world settles and is probed: no fault may happen.
    calm: bool = false,
    fired: std.EnumArray(Action, u64) = .initFill(0),
    /// The last steps taken, for a report.
    trace: [40]struct { a: Action, ci: usize, g: u64 } = undefined,
    trace_len: usize = 0,

    pub fn init(w: *World, opts: Options) void {
        w.* = .{ .rand = .init(opts.seed), .opts = opts, .comps = undefined };
        for (&w.comps, 0..) |*c, i| {
            // Random 64-bit ids, never 0, never the same (A3).
            var id = w.rand.random().int(u64) | 1;
            if (i > 0 and id == w.comps[0].id) id +%= 2;
            c.* = .{ .id = id, .lease = .{ .computer = id }, .procs = undefined };
            for (&c.procs) |*p| p.* = .{ .h = .init(id, 0) };
            c.policies[0] = .{};
        }
    }

    fn r(w: *World) std.Random {
        return w.rand.random();
    }

    fn fail(w: *World, law: Law, ci: usize, what: []const u8) void {
        if (w.violation != null) return;
        w.violation = .{ .law = law, .seed = w.opts.seed, .step = w.step, .computer = ci, .what = what };
    }

    fn faultFree(w: *const World) bool {
        return w.faults == 0;
    }

    fn mayFault(w: *const World) bool {
        return !w.calm and w.faults < w.opts.faults_max;
    }

    // ------------------------------------------------------------------ the engine's writes

    fn writeLease(w: *World, ci: usize) void {
        _ = w;
        _ = ci;
        // The lease is written whole and flushed before anything that depends on it
        // (`lease.write`); a crash between its steps is `loop-sim`'s.
    }

    /// Sends to helper `m.gen` on its own socket: nothing reaches a helper that ended, and a
    /// message to one launchd has not started yet waits for it.
    fn send(w: *World, ci: usize, m: Msg) void {
        _ = w.sendTo(ci, m);
    }

    fn sendTo(w: *World, ci: usize, m: Msg) bool {
        const c = &w.comps[ci];
        if (m.gen == 0 or m.gen > gens_max) return false;
        const p = &c.procs[m.gen];
        const pending = if (c.job) |jg| jg == m.gen and !p.launched else false;
        if (!p.alive and !pending) return false;
        return c.to_h.push(m);
    }

    fn recordStopped(w: *World, ci: usize) void {
        const c = &w.comps[ci];
        c.phase = .stopped;
        c.lease.run = false;
        w.writeLease(ci);
        c.op_deadline.clear();
        c.control = null;
        c.control_deadline.clear();
        c.not_observed = false;
        switch (c.link) {
            .approved, .listening => c.link = .none,
            .none, .done => {},
        }
    }

    fn newEffect(c: *Comp) u64 {
        c.effect += 1;
        return c.effect;
    }

    /// Leases a new generation, flushed, then asks launchd to start it; the deadline begins once
    /// `bootstrap` returned (rule 12).
    fn startGeneration(w: *World, ci: usize) bool {
        const c = &w.comps[ci];
        // The last generation is kept for the probes of a calm world.
        const last: u64 = if (w.calm) gens_max else gens_max - 1;
        if (c.gen_next > last or c.job != null) return false;
        const g = c.gen_next;
        c.gen_next += 1;
        c.start_effect = newEffect(c);
        c.lease.generation = g;
        c.lease.run = true;
        c.lease.fence_effect = 0;
        c.lease.effect = c.start_effect;
        w.writeLease(ci);
        c.leased_gens[g] = true;
        c.job = g;
        c.procs[g] = .{ .h = .init(c.id, g) };
        c.op_deadline.clear();
        c.op_deadline.set(w.now, deadline_span);
        return true;
    }

    /// Kills the helper of computer `ci`'s job, by its label: only while its machine is wanted
    /// gone (rule 9, A1).
    fn killJob(w: *World, ci: usize) void {
        const c = &w.comps[ci];
        const g = c.job orelse return;
        const p = &c.procs[g];
        if (!p.alive) return;
        if (!hd.deadline.wantsGone(opOf(c.phase))) w.fail(.engine_ends_only_what_is_wanted_gone, ci, "a helper killed while its machine is wanted");
        if (p.h.computer != c.id) w.fail(.engine_ends_only_what_is_wanted_gone, ci, "another computer's helper killed");
        w.die(ci, g);
    }

    fn opOf(phase: Phase) Op {
        return switch (phase) {
            .starting => .start,
            .giving_up => .start_giving_up,
            .stopping => .stop,
            .dropping, .dropped => .drop,
            .restoring_stop => .restore_before_swap,
            .restoring_start => .restore_after_swap,
            // A running or stopped computer: what a deadline then fails is a control.
            .running, .stopped => .pause,
        };
    }

    // ------------------------------------------------------------------ the helper's end

    /// Helper `g` ends: the kernel lets go of its lock, launchd ends gvproxy with it
    /// (`AbandonProcessGroup` false), every connection ends, its values and its port go.
    fn die(w: *World, ci: usize, g: u64) void {
        const c = &w.comps[ci];
        const p = &c.procs[g];
        if (!p.alive) return;
        p.alive = false;
        p.h.phase = .exited;
        if (c.lock_holder) |hg| {
            if (hg == g) c.lock_holder = null;
        }
        p.gv = null;
        p.belief.ended(p.belief.socket);
        p.conns.clear();
        p.requests_len = 0;
        p.confirms_len = 0;
        p.vault.wipeAll();
        if (p.port) |*port| port.close();
        p.port = null;
        if (w.port_owner) |o| {
            if (o.c == ci and o.gen == g) w.port_owner = null;
        }
        c.to_h.dropGen(g);
    }

    fn startGv(w: *World, ci: usize, g: u64) void {
        const c = &w.comps[ci];
        const p = &c.procs[g];
        const pol: *const Policy = switch (w.opts.planted) {
            .no_gv_lease => &p.h.applied,
            else => hd.gvproxy.restartPolicy(&p.h.applied, &c.lease.policy),
        };
        const socket = w.next_socket;
        w.next_socket += 1;
        p.gv = .{ .socket = socket, .policy = pol.* };
        p.belief.started(socket);
        p.confirms_len = 0;
    }

    /// The policy the helper applies now, applied: cut every connection it does not allow.
    fn applyPolicy(w: *World, ci: usize, g: u64) void {
        const c = &w.comps[ci];
        const p = &c.procs[g];
        const l = c.lease;
        if (!p.h.apply(&l.policy)) return;
        switch (w.opts.planted) {
            .no_conn_cut => {},
            else => {
                var cut: [8]u64 = undefined;
                const n = p.conns.apply(&p.h.applied, &cut);
                for (cut[0..@min(n, cut.len)]) |id| removeRequest(p, id);
            },
        }
    }

    fn removeRequest(p: *Proc, id: u64) void {
        var i: usize = 0;
        while (i < p.requests_len) {
            if (p.requests[i] == id) {
                p.requests[i] = p.requests[p.requests_len - 1];
                p.requests_len -= 1;
            } else i += 1;
        }
    }

    fn reportedEpoch(p: *const Proc) u64 {
        if (p.gv == null) return p.h.applied.epoch;
        const b = p.belief.epoch orelse 0;
        return @min(b, p.h.applied.epoch);
    }

    // ------------------------------------------------------------------ actions

    /// Runs `a` for computer `ci` and generation `g` when it is enabled; false otherwise.
    fn run(w: *World, a: Action, ci: usize, g: u64) bool {
        const c = &w.comps[ci];
        const did = switch (a) {
            .u_start => blk: {
                if (c.phase != .stopped) break :blk false;
                if (!w.startGeneration(ci)) break :blk false;
                c.phase = .starting;
                break :blk true;
            },
            .u_stop => blk: {
                if (c.phase != .running) break :blk false;
                c.stop_effect = newEffect(c);
                c.phase = .stopping;
                c.control = null;
                c.control_deadline.clear();
                c.op_deadline.clear();
                c.op_deadline.set(w.now, deadline_span);
                w.closeLink(ci);
                w.send(ci, .{ .kind = .stop, .computer = c.id, .gen = c.lease.generation, .effect = c.stop_effect });
                switch (w.opts.planted) {
                    .stop_done_on_send => w.recordStopped(ci),
                    else => {},
                }
                break :blk true;
            },
            .u_mode => blk: {
                if (c.phase == .dropped or c.phase == .dropping) break :blk false;
                const epoch = c.lease.policy.epoch + 1;
                if (epoch > epochs_max) break :blk false;
                var p: Policy = .{ .epoch = epoch, .mode = switch (w.r().uintLessThan(u8, 3)) {
                    0 => .closed,
                    1 => .limited,
                    else => .open,
                } };
                for (hosts) |h| {
                    if (w.r().boolean()) p.hosts.add(h) catch unreachable;
                }
                w.setPolicy(ci, p);
                break :blk true;
            },
            .u_restore => blk: {
                if (c.phase != .running) break :blk false;
                c.stop_effect = newEffect(c);
                c.phase = .restoring_stop;
                c.control = null;
                c.control_deadline.clear();
                c.op_deadline.clear();
                c.op_deadline.set(w.now, deadline_span);
                w.closeLink(ci);
                w.send(ci, .{ .kind = .stop, .computer = c.id, .gen = c.lease.generation, .effect = c.stop_effect });
                break :blk true;
            },
            .u_drop => blk: {
                // Rarer than the other inputs: a dropped computer ends its part of the history.
                if (c.phase != .stopped or w.r().uintLessThan(u8, 16) != 0) break :blk false;
                c.phase = .dropping;
                c.op_deadline.clear();
                c.op_deadline.set(w.now, deadline_span);
                break :blk true;
            },
            .u_control => blk: {
                if (c.phase != .running or c.control != null) break :blk false;
                const e = newEffect(c);
                c.control = e;
                c.control_deadline.clear();
                c.control_deadline.set(w.now, deadline_span);
                w.send(ci, .{ .kind = .control, .computer = c.id, .gen = c.lease.generation, .effect = e });
                break :blk true;
            },
            .u_attach => blk: {
                const ref = refs[@intCast(g % refs.len)];
                if (c.phase == .dropped or c.lease.attaches(ref) or c.delete_effect != null) break :blk false;
                c.lease.secrets[c.lease.secret_count] = ref;
                c.lease.secret_count += 1;
                c.deleted_told[@intCast(g % refs.len)] = false;
                const e = newEffect(c);
                c.secrets_pending = e;
                w.writeLease(ci);
                w.send(ci, .{ .kind = .secrets, .computer = c.id, .gen = c.lease.generation, .effect = e });
                break :blk true;
            },
            .u_detach => blk: {
                const ref = refs[@intCast(g % refs.len)];
                if (!c.lease.attaches(ref) or c.delete_effect != null) break :blk false;
                w.detach(ci, ref);
                break :blk true;
            },
            .u_approve => blk: {
                if (c.phase != .running) break :blk false;
                switch (c.link) {
                    .none, .done => {},
                    .approved, .listening => break :blk false,
                }
                c.link = .approved;
                c.link_effect = newEffect(c);
                c.link_gen = c.lease.generation;
                c.link_forwards = 0;
                w.send(ci, .{ .kind = .open_port, .computer = c.id, .gen = c.lease.generation, .effect = c.link_effect });
                break :blk true;
            },
            .e_expire_link => blk: {
                switch (c.link) {
                    .approved, .listening => {},
                    .none, .done => break :blk false,
                }
                w.closeLink(ci);
                break :blk true;
            },
            .g_open => blk: {
                const p = w.liveProc(ci) orelse break :blk false;
                const gv = p.gv orelse break :blk false;
                const host = hosts[@intCast(g % hosts.len)];
                // gvproxy hands the connection off to the helper, whose boundary takes it only
                // when the policy it applies allows it.
                if (!p.h.applied.allows(host)) break :blk false;
                const id = w.next_conn;
                p.conns.open(&gv.policy, id, host) catch break :blk false;
                w.next_conn += 1;
                break :blk true;
            },
            .g_send => blk: {
                const p = w.liveProc(ci) orelse break :blk false;
                if (p.conns.len == 0 or p.requests_len >= p.requests.len) break :blk false;
                const k = p.conns.items[@intCast(g % p.conns.len)];
                for (p.requests[0..p.requests_len]) |q| {
                    if (q == k.id) break :blk false;
                }
                p.requests[p.requests_len] = k.id;
                p.requests_len += 1;
                break :blk true;
            },
            .b_callback, .b_extra => blk: {
                // The browser's callback, or a request that is not it (a favicon).
                const o = w.port_owner orelse break :blk false;
                const owner = &w.comps[o.c];
                const p = &owner.procs[o.gen];
                if (p.port == null) break :blk false;
                const port = &p.port.?;
                const asker = &w.comps[ci];
                const state = linkState(asker);
                const answer = if (a == .b_callback) port.request(callback_path, &state) else port.request("/favicon.ico", &state);
                switch (answer) {
                    .forward => |f| {
                        // The code reaches only the computer, and the run of it, that asked.
                        if (f.computer != asker.id or o.c != ci) w.fail(.ports_belong_to_the_guest_that_asked, ci, "a callback forwarded into another computer");
                        if (f.run != asker.link_gen or !p.booted()) w.fail(.ports_belong_to_the_guest_that_asked, ci, "a callback forwarded into a run that did not ask");
                        asker.link_forwards += 1;
                        if (asker.link_forwards > 1) w.fail(.ports_belong_to_the_guest_that_asked, ci, "a one-shot port forwarded twice");
                        asker.link = .done;
                        p.port = null;
                        w.port_owner = null;
                    },
                    .not_found => {},
                }
                break :blk true;
            },
            .launch_run => blk: {
                const jg = c.job orelse break :blk false;
                const p = &c.procs[jg];
                if (p.launched) break :blk false;
                // launchd starts only a generation whose lease was flushed before it was asked.
                if (!c.leased_gens[jg]) w.fail(.a_generation_boots_once, ci, "launchd started a generation never leased");
                p.launched = true;
                p.alive = true;
                p.pid = w.next_pid;
                w.next_pid += 1;
                break :blk true;
            },
            .h_wait_poll => blk: {
                const p = &c.procs[g];
                if (!p.alive or p.h.phase != .waiting) break :blk false;
                const l = c.lease;
                switch (p.h.whileWaiting(&l)) {
                    .exit, .boot => {
                        w.die(ci, g);
                        break :blk true;
                    },
                    .wait => {},
                }
                if (c.lock_holder != null) break :blk true;
                switch (w.opts.planted) {
                    .helper_never_locks => if (w.faultFree()) {
                        w.die(ci, g);
                        break :blk true;
                    },
                    else => {},
                }
                c.lock_holder = g;
                switch (p.h.underLock(&l)) {
                    .boot => {},
                    .exit, .wait => w.die(ci, g),
                }
                break :blk true;
            },
            .h_boot => blk: {
                const p = &c.procs[g];
                if (!p.alive or p.h.phase != .holding) break :blk false;
                c.boots[g] += 1;
                if (c.boots[g] > 1) w.fail(.a_generation_boots_once, ci, "a generation booted twice");
                p.vm_disk = p.h.leased.disk;
                p.h.didBoot();
                w.startGv(ci, g);
                break :blk true;
            },
            .h_status => blk: {
                const p = &c.procs[g];
                if (!p.booted() or c.to_e.len >= queue_cap) break :blk false;
                _ = c.to_e.push(.{
                    .kind = .status,
                    .computer = c.id,
                    .gen = g,
                    .running = true,
                    .last_effect = p.h.last_effect,
                    .epoch = reportedEpoch(p),
                    .secrets_effect = p.secrets_effect,
                    .port_link = if (p.port != null) p.port_link else 0,
                });
                break :blk true;
            },
            .h_recv, .f_reorder => blk: {
                const p = &c.procs[g];
                if (!p.holding()) break :blk false;
                var idx: ?usize = null;
                var seen: usize = 0;
                for (c.to_h.items[0..c.to_h.len], 0..) |m, i| {
                    if (m.gen != g) continue;
                    seen += 1;
                    if (idx == null) idx = i;
                }
                var i = idx orelse break :blk false;
                if (a == .f_reorder) {
                    // Rarer than the other faults, which would otherwise find no budget left.
                    if (seen < 2 or !w.mayFault() or w.r().uintLessThan(u8, 3) != 0) break :blk false;
                    w.faults += 1;
                    var k = w.r().uintLessThan(usize, seen - 1) + 1;
                    for (c.to_h.items[0..c.to_h.len], 0..) |m, j| {
                        if (m.gen != g) continue;
                        if (k == 0) {
                            i = j;
                            break;
                        }
                        k -= 1;
                    }
                }
                const m = c.to_h.take(i);
                w.helperGets(ci, g, m);
                break :blk true;
            },
            .e_recv => blk: {
                if (c.to_e.len == 0) break :blk false;
                const i = if (g == 0 and c.to_e.len > 1 and w.mayFault() and w.r().uintLessThan(u8, 4) == 0) inner: {
                    w.faults += 1;
                    break :inner w.r().uintLessThan(usize, c.to_e.len);
                } else 0;
                const m = c.to_e.take(i);
                w.engineGets(ci, m);
                break :blk true;
            },
            .e_resend => blk: {
                // A resend of what is under way, to the leased generation. It never moves a
                // deadline.
                if (c.job == null) break :blk false;
                const gen = c.lease.generation;
                const m: Msg = switch (c.phase) {
                    .stopping, .restoring_stop => .{ .kind = .stop, .computer = c.id, .gen = gen, .effect = c.stop_effect },
                    .giving_up => .{ .kind = .stop, .computer = c.id, .gen = gen, .effect = c.stop_effect },
                    .running => if (c.lease.policy.epoch > c.acked_epoch)
                        .{ .kind = .policy, .computer = c.id, .gen = gen, .epoch = c.lease.policy.epoch }
                    else if (c.control) |e|
                        .{ .kind = .control, .computer = c.id, .gen = gen, .effect = e }
                    else if (c.link == .approved)
                        .{ .kind = .open_port, .computer = c.id, .gen = gen, .effect = c.link_effect }
                    else if (c.secrets_pending) |e|
                        .{ .kind = .secrets, .computer = c.id, .gen = gen, .effect = e }
                    else
                        break :blk false,
                    else => break :blk false,
                };
                break :blk w.sendTo(ci, m);
            },
            .e_start_deadline => blk: {
                if (c.phase != .starting or !c.op_deadline.passed(w.now)) break :blk false;
                // A4: a start gives up only on its deadline. A2: the fence is written and flushed
                // before the lock is read.
                switch (hd.deadline.onDeadline(.start)) {
                    .give_up_start => {},
                    .kill_helper, .kill_gvproxy, .fail_not_observed => unreachable,
                }
                c.lease = c.lease.fenced(c.start_effect);
                w.writeLease(ci);
                c.phase = .giving_up;
                c.stop_effect = newEffect(c);
                c.op_deadline.clear();
                c.op_deadline.set(w.now, deadline_span);
                w.send(ci, .{ .kind = .stop, .computer = c.id, .gen = c.lease.generation, .effect = c.stop_effect });
                break :blk true;
            },
            .e_give_up_done => blk: {
                if (c.phase != .giving_up) break :blk false;
                const giving = switch (w.opts.planted) {
                    .fence_counts_as_dead => false,
                    else => c.giving(),
                };
                if (!hd.lease.isDead(c.lockFree(), c.lease.run, giving)) break :blk false;
                // Only a free lock lets the start be recorded as failed.
                w.recordStopped(ci);
                break :blk true;
            },
            .e_stop_done => blk: {
                if (c.phase != .stopping) break :blk false;
                if (!hd.lease.isDead(c.lockFree(), c.lease.run, c.giving())) break :blk false;
                w.recordStopped(ci);
                break :blk true;
            },
            .e_restore_swap => blk: {
                if (c.phase != .restoring_stop) break :blk false;
                if (!hd.lease.isDead(c.lockFree(), c.lease.run, c.giving())) break :blk false;
                if (c.job) |jg| {
                    if (c.procs[jg].alive) break :blk false;
                    c.to_h.dropGen(jg);
                    c.job = null;
                }
                // The swap commits with the restore's effect (rule 5), then the machine starts again
                // under the same fence and waiting rules as a fresh start.
                c.lease.disk = c.stop_effect;
                w.writeLease(ci);
                if (!w.startGeneration(ci)) {
                    w.recordStopped(ci);
                    break :blk true;
                }
                c.phase = .restoring_start;
                break :blk true;
            },
            .e_restore_deadline => blk: {
                if (c.phase != .restoring_start or !c.op_deadline.passed(w.now)) break :blk false;
                switch (hd.deadline.onDeadline(.restore_after_swap)) {
                    .fail_not_observed => {},
                    .give_up_start, .kill_helper, .kill_gvproxy => unreachable,
                }
                c.phase = .running;
                c.not_observed = true;
                c.op_deadline.clear();
                break :blk true;
            },
            .e_drop_done => blk: {
                if (c.phase != .dropping) break :blk false;
                // A5: no job, no launch pending, no helper alive or waiting, a free lock.
                if (c.job != null or c.anyAlive() or !c.lockFree()) break :blk false;
                c.phase = .dropped;
                c.op_deadline.clear();
                break :blk true;
            },
            .e_bootout => blk: {
                const jg = c.job orelse break :blk false;
                const p = &c.procs[jg];
                switch (c.phase) {
                    .dropping => {
                        // A drop boots the job out, ending its process group.
                        if (p.alive) w.killJob(ci);
                    },
                    .stopped, .giving_up, .stopping, .restoring_stop => if (p.alive or (!p.launched and c.phase != .stopped)) break :blk false,
                    .starting, .running, .restoring_start, .dropped => break :blk false,
                }
                c.to_h.dropGen(jg);
                c.job = null;
                break :blk true;
            },
            .e_kill => blk: {
                switch (c.phase) {
                    .giving_up, .stopping, .restoring_stop, .dropping => {},
                    .stopped, .starting, .running, .restoring_start, .dropped => break :blk false,
                }
                if (!c.op_deadline.passed(w.now)) break :blk false;
                const jg = c.job orelse break :blk false;
                if (!c.procs[jg].alive) break :blk false;
                w.killJob(ci);
                break :blk true;
            },
            .e_policy_dead => blk: {
                const e = c.pending_epoch orelse break :blk false;
                const giving = switch (w.opts.planted) {
                    .fence_counts_as_dead => false,
                    else => c.giving(),
                };
                if (!hd.lease.isDead(c.lockFree(), c.lease.run, giving)) break :blk false;
                w.tell(ci, e, false);
                break :blk true;
            },
            .e_policy_deadline => blk: {
                const e = c.pending_epoch orelse break :blk false;
                if (!c.policy_deadline.passed(w.now)) break :blk false;
                const op: Op = if (c.narrowing) .narrowing else .widening;
                switch (hd.deadline.onDeadline(op)) {
                    .kill_gvproxy => {
                        // GvKill: gvproxy ends, never the helper; every connection with it.
                        for (&c.procs) |*p| {
                            if (!p.alive) continue;
                            p.gv = null;
                            p.belief.ended(p.belief.socket);
                            p.conns.clear();
                            p.requests_len = 0;
                        }
                        c.kill_floor = @max(c.kill_floor, e);
                        w.tell(ci, e, true);
                    },
                    .fail_not_observed => {
                        c.not_observed = true;
                        c.policy_deadline.clear();
                    },
                    .give_up_start, .kill_helper => unreachable,
                }
                break :blk true;
            },
            .e_control_deadline => blk: {
                if (c.control == null or !c.control_deadline.passed(w.now)) break :blk false;
                switch (hd.deadline.onDeadline(.pause)) {
                    .fail_not_observed => {},
                    .give_up_start, .kill_helper, .kill_gvproxy => unreachable,
                }
                c.control = null;
                c.control_deadline.clear();
                c.not_observed = true;
                break :blk true;
            },
            .e_secrets_dead => blk: {
                if (c.delete_effect == null and c.secrets_pending == null) break :blk false;
                if (!hd.lease.isDead(c.lockFree(), c.lease.run, c.giving())) break :blk false;
                w.secretsTold(ci);
                break :blk true;
            },
            .e_gone => blk: {
                // A computer that stopped by itself: its helper is gone (the lock is free) while
                // the engine shows it running.
                if (c.phase != .running) break :blk false;
                const jg = c.job orelse break :blk false;
                if (c.procs[jg].alive or !c.lockFree()) break :blk false;
                w.recordStopped(ci);
                break :blk true;
            },
            .h_gv_restart => blk: {
                const p = &c.procs[g];
                if (!p.booted() or p.gv != null) break :blk false;
                w.startGv(ci, g);
                break :blk true;
            },
            .gv_apply => blk: {
                const p = &c.procs[g];
                if (!p.booted()) break :blk false;
                const gv = &(p.gv orelse break :blk false);
                if (gv.policy.epoch >= p.h.applied.epoch) break :blk false;
                gv.policy = p.h.applied;
                var cut: [8]u64 = undefined;
                const n = p.conns.apply(&gv.policy, &cut);
                for (cut[0..@min(n, cut.len)]) |id| removeRequest(p, id);
                p.gv = gv.*;
                break :blk true;
            },
            .gv_confirm => blk: {
                const p = &c.procs[g];
                if (!p.booted() or p.confirms_len >= p.confirms.len) break :blk false;
                const gv = p.gv orelse break :blk false;
                if (p.belief.epoch) |e| {
                    if (e >= gv.policy.epoch) break :blk false;
                }
                p.confirms[p.confirms_len] = .{ .socket = gv.socket, .epoch = gv.policy.epoch };
                p.confirms_len += 1;
                break :blk true;
            },
            .h_gv_confirm => blk: {
                const p = &c.procs[g];
                if (!p.booted() or p.confirms_len == 0) break :blk false;
                const k = p.confirms[0];
                std.mem.copyForwards(Confirm, p.confirms[0 .. p.confirms_len - 1], p.confirms[1..p.confirms_len]);
                p.confirms_len -= 1;
                _ = p.belief.confirm(k.socket, k.epoch);
                break :blk true;
            },
            .b_fwd => blk: {
                const p = &c.procs[g];
                if (!p.booted() or p.requests_len == 0) break :blk false;
                const id = p.requests[0];
                removeRequest(p, id);
                const k = p.conns.find(id) orelse break :blk true;
                const host = k.hostName();
                const gv_allows = if (p.gv) |gv| gv.policy.allows(host) else false;
                const refuse_all = switch (w.opts.planted) {
                    .boundary_refuses_all => w.faultFree(),
                    else => false,
                };
                if (!refuse_all and gv_allows and p.conns.mayForward(&p.h.applied, id)) {
                    // NoPostRevocationTraffic: a request goes out only by a policy no older than
                    // the last one you were told of, or one that told policy allows too.
                    const told = &c.policies[c.told_epoch];
                    const gv_epoch = if (p.gv) |gv| gv.policy.epoch else 0;
                    if (@max(p.h.applied.epoch, gv_epoch) < c.told_epoch and !told.allows(host)) w.fail(.no_request_after_a_narrowing_is_told, ci, "a request forwarded to a host a told policy refuses");
                    c.forwarded += 1;
                } else {
                    _ = p.conns.close(id);
                }
                break :blk true;
            },
            .h_load => blk: {
                const p = &c.procs[g];
                if (!p.booted()) break :blk false;
                const ref = refs[@intCast(w.r().uintLessThan(usize, refs.len))];
                if (p.vault.holds(ref)) break :blk false;
                const l = c.lease;
                const value = valueOf(ref);
                p.vault.put(&l, ref, &value, hd.secrets.digestOf(&value)) catch break :blk false;
                break :blk true;
            },
            .timer => blk: {
                var next: ?u64 = null;
                for ([_]Deadline{ c.op_deadline, c.policy_deadline, c.control_deadline }) |d| {
                    const at = d.at_ns orelse continue;
                    if (at <= w.now) continue;
                    if (next == null or at < next.?) next = at;
                }
                const at = next orelse break :blk false;
                // A deadline that passes while a helper of the computer lives is a fault: the
                // helper was slow. One that passes with none left is the world's course.
                const launching = if (c.job) |jg| !c.procs[jg].launched else false;
                if (c.anyAlive() or launching) {
                    if (!w.mayFault() or w.r().uintLessThan(u8, 8) != 0) break :blk false;
                    w.faults += 1;
                }
                w.now = at;
                break :blk true;
            },
            .f_h_crash => blk: {
                if (!w.mayFault() or !c.procs[g].alive) break :blk false;
                w.faults += 1;
                w.die(ci, g);
                break :blk true;
            },
            .f_guest_exit => blk: {
                if (!w.mayFault() or !c.procs[g].booted() or c.phase != .running) break :blk false;
                w.faults += 1;
                w.die(ci, g);
                break :blk true;
            },
            .f_gv_crash => blk: {
                const p = &c.procs[g];
                if (!w.mayFault() or !p.alive or p.gv == null) break :blk false;
                w.faults += 1;
                p.gv = null;
                p.belief.ended(p.belief.socket);
                p.conns.clear();
                p.requests_len = 0;
                break :blk true;
            },
            .f_lose => blk: {
                if (!w.mayFault() or w.r().boolean()) break :blk false;
                const q = if (g % 2 == 0) &c.to_h else &c.to_e;
                if (q.len == 0) break :blk false;
                w.faults += 1;
                _ = q.take(w.r().uintLessThan(usize, q.len));
                break :blk true;
            },
            .f_dup => blk: {
                if (!w.mayFault() or w.r().boolean()) break :blk false;
                const q = if (g % 2 == 0) &c.to_h else &c.to_e;
                if (q.len == 0 or q.len >= queue_cap) break :blk false;
                w.faults += 1;
                _ = q.push(q.items[w.r().uintLessThan(usize, q.len)]);
                break :blk true;
            },
            .f_misroute => blk: {
                // A status of the other computer arrives on this one's socket.
                if (!w.mayFault()) break :blk false;
                const other = &w.comps[(ci + 1) % computers];
                if (other.to_e.len == 0 or c.to_e.len >= queue_cap) break :blk false;
                w.faults += 1;
                _ = c.to_e.push(other.to_e.items[0]);
                break :blk true;
            },
        };
        if (did) {
            w.fired.getPtr(a).* += 1;
            w.trace[w.trace_len % w.trace.len] = .{ .a = a, .ci = ci, .g = g };
            w.trace_len += 1;
        }
        return did;
    }

    fn liveProc(w: *World, ci: usize) ?*Proc {
        for (&w.comps[ci].procs) |*p| {
            if (p.booted()) return p;
        }
        return null;
    }

    fn valueOf(ref: u64) [8]u8 {
        var v: [8]u8 = undefined;
        std.mem.writeInt(u64, &v, ref *% 0x9e37_79b9_7f4a_7c15, .little);
        return v;
    }

    /// The `state` of link `effect` of computer `id`: what its callback carries.
    fn stateOf(id: u64, effect: u64) [hd.signin.state_len]u8 {
        var s: [hd.signin.state_len]u8 = @splat(0);
        std.mem.writeInt(u64, s[0..8], id, .little);
        std.mem.writeInt(u64, s[8..16], effect, .little);
        return s;
    }

    fn linkState(c: *const Comp) [hd.signin.state_len]u8 {
        return stateOf(c.id, c.link_effect);
    }

    fn setPolicy(w: *World, ci: usize, p: Policy) void {
        const c = &w.comps[ci];
        c.lease.policy = p;
        w.writeLease(ci);
        c.policies[p.epoch] = p;
        // A narrowing lets through less than a policy the helper may apply now: any from the
        // one it last said it applies to the one before this.
        var e = c.acked_epoch;
        while (e < p.epoch) : (e += 1) {
            if (c.policies[e].widerThan(&p)) c.narrowing = true;
        }
        c.pending_epoch = p.epoch;
        c.policy_deadline.clear();
        c.policy_deadline.set(w.now, deadline_span);
        if (c.job != null) w.send(ci, .{ .kind = .policy, .computer = c.id, .gen = c.lease.generation, .epoch = p.epoch });
    }

    fn tell(w: *World, ci: usize, epoch: u64, by_kill: bool) void {
        const c = &w.comps[ci];
        c.told_epoch = epoch;
        c.told_by_kill = by_kill;
        c.pending_epoch = null;
        c.narrowing = false;
        c.policy_deadline.clear();
    }

    fn detach(w: *World, ci: usize, ref: u64) void {
        const c = &w.comps[ci];
        var out: usize = 0;
        for (c.lease.secrets[0..c.lease.secret_count]) |s| {
            if (s == ref) continue;
            c.lease.secrets[out] = s;
            out += 1;
        }
        c.lease.secret_count = @intCast(out);
        const e = newEffect(c);
        c.delete_effect = e;
        c.secrets_pending = e;
        w.writeLease(ci);
        w.send(ci, .{ .kind = .secrets, .computer = c.id, .gen = c.lease.generation, .effect = e });
    }

    fn secretsTold(w: *World, ci: usize) void {
        const c = &w.comps[ci];
        if (c.delete_effect != null) {
            for (refs, 0..) |ref, i| {
                if (!c.lease.attaches(ref)) c.deleted_told[i] = true;
            }
        }
        c.delete_effect = null;
        c.secrets_pending = null;
    }

    fn closeLink(w: *World, ci: usize) void {
        const c = &w.comps[ci];
        switch (c.link) {
            .approved, .listening => {},
            .none, .done => return,
        }
        c.link = .none;
        w.send(ci, .{ .kind = .close_port, .computer = c.id, .gen = c.lease.generation, .effect = c.link_effect });
    }

    fn helperGets(w: *World, ci: usize, g: u64, m: Msg) void {
        const c = &w.comps[ci];
        const p = &c.procs[g];
        switch (m.kind) {
            .stop => if (p.h.takes(m.effect)) w.die(ci, g),
            .control => _ = p.h.takes(m.effect),
            .policy => {
                // The helper reads the policy from its lease file: the newest the engine wrote.
                if (c.lease.policy.epoch >= m.epoch) w.applyPolicy(ci, g);
            },
            .secrets => {
                const l = c.lease;
                _ = p.vault.retain(&l);
                p.secrets_effect = @max(p.secrets_effect, m.effect);
            },
            .open_port => {
                if (!p.booted()) return;
                switch (p.asks.on(m.effect, p.port != null)) {
                    .ignore => return,
                    .ack => {
                        _ = c.to_e.push(.{ .kind = .port_bound, .computer = c.id, .gen = g, .effect = m.effect });
                        return;
                    },
                    .bind => {},
                }
                var v4 = true;
                var v6 = true;
                // A program holds one of `localhost`'s addresses, or a sibling holds the port.
                if (w.port_owner != null) v4 = false;
                if (w.mayFault() and w.r().uintLessThan(u8, 4) == 0) {
                    w.faults += 1;
                    v6 = false;
                }
                switch (w.opts.planted) {
                    .signin_never_binds => if (w.faultFree()) {
                        v4 = false;
                    },
                    else => {},
                }
                var port: Port = .{ .port = callback_port, .computer = c.id, .run = g, .path = callback_path, .state = stateOf(c.id, m.effect) };
                if (port.bound(v4, v6)) {
                    p.asks.didBind(m.effect);
                    p.port = port;
                    p.port_link = m.effect;
                    w.port_owner = .{ .c = ci, .gen = g };
                    _ = c.to_e.push(.{ .kind = .port_bound, .computer = c.id, .gen = g, .effect = m.effect });
                } else {
                    _ = c.to_e.push(.{ .kind = .port_failed, .computer = c.id, .gen = g, .effect = m.effect });
                }
            },
            .close_port => {
                if (p.port_link != m.effect) return;
                if (p.port) |*port| {
                    port.close();
                    p.port = null;
                    if (w.port_owner) |o| {
                        if (o.c == ci and o.gen == g) w.port_owner = null;
                    }
                }
            },
            .status, .port_bound, .port_failed => {},
        }
    }

    fn engineGets(w: *World, ci: usize, m: Msg) void {
        const c = &w.comps[ci];
        // A message is of this computer and of the leased generation, or changes nothing.
        if (m.computer != c.id) return;
        if (m.gen != c.lease.generation) return;
        switch (m.kind) {
            .status => {
                switch (c.phase) {
                    .starting, .restoring_start => if (m.running) {
                        c.phase = .running;
                        c.op_deadline.clear();
                    },
                    else => {},
                }
                if (c.phase == .running) c.not_observed = false;
                c.acked_epoch = @max(c.acked_epoch, m.epoch);
                if (c.pending_epoch) |e| {
                    if (c.acked_epoch >= e) w.tell(ci, e, false);
                }
                if (c.control) |e| {
                    if (m.last_effect >= e) {
                        c.control = null;
                        c.control_deadline.clear();
                    }
                }
                if (c.secrets_pending) |e| {
                    if (m.secrets_effect >= e) w.secretsTold(ci);
                }
                // A port that listens for a link the engine no longer waits on is closed: the
                // close is sent again for as long as a status shows it.
                if (m.port_link != 0) {
                    const wanted = switch (c.link) {
                        .approved, .listening => c.link_effect == m.port_link,
                        .none, .done => false,
                    };
                    if (!wanted) w.send(ci, .{ .kind = .close_port, .computer = c.id, .gen = m.gen, .effect = m.port_link });
                }
            },
            .port_bound => {
                if (c.link == .approved and m.effect == c.link_effect) c.link = .listening;
            },
            .port_failed => {},
            .stop, .policy, .control, .secrets, .open_port, .close_port => {},
        }
    }

    // ------------------------------------------------------------------ the laws

    fn checkSafety(w: *World) void {
        for (&w.comps, 0..) |*c, ci| {
            var holders: usize = 0;
            var booted: usize = 0;
            var gvs: usize = 0;
            for (&c.procs, 0..) |*p, gi| {
                const g: u64 = gi;
                if (!p.alive) continue;
                if (p.h.computer != c.id) w.fail(.status_is_of_this_computer, ci, "a helper of another computer's id");
                if (p.holding()) {
                    holders += 1;
                    if (c.lock_holder == null or c.lock_holder.? != g) w.fail(.one_helper_holds_a_computer, ci, "a helper runs without the lock");
                }
                if (p.booted()) {
                    booted += 1;
                    // NoSplitBrain, LeaseNamesLive: the leased generation, under `run` or under the
                    // fence of a start being given up.
                    const leased = g == c.lease.generation and (c.lease.run or (c.phase == .giving_up and c.lease.fence_effect == c.start_effect));
                    if (!leased) w.fail(.only_the_leased_helper_runs, ci, "a booted helper the lease does not name");
                    if (p.vm_disk != c.lease.disk) w.fail(.no_helper_runs_a_replaced_disk, ci, "a helper runs a disk a restore replaced");
                    // NoModeRegress: what runs is never older than what you were told.
                    if (!c.told_by_kill and p.h.applied.epoch < c.told_epoch) w.fail(.applied_mode_never_goes_back, ci, "a helper applies a policy older than one told");
                }
                if (p.gv) |gv| {
                    gvs += 1;
                    if (!p.booted()) w.fail(.one_network_stack_per_computer, ci, "gvproxy runs without its helper");
                    // KillHolds: once a deadline killed gvproxy for epoch k, it never runs older.
                    if (gv.policy.epoch < c.kill_floor) w.fail(.gvproxy_restarts_no_wider_than_the_lease, ci, "gvproxy runs a policy older than the one its kill was for");
                    // GvBeliefSound.
                    if (p.belief.epoch) |e| {
                        if (p.belief.socket != gv.socket or gv.policy.epoch < e) w.fail(.one_network_stack_per_computer, ci, "the helper believes an epoch its gvproxy does not apply");
                    }
                    var i: usize = 0;
                    while (i < p.conns.len) : (i += 1) {
                        const host = p.conns.items[i].hostName();
                        if (!gv.policy.allows(host) or !p.h.applied.allows(host)) w.fail(.no_connection_outlives_its_policy, ci, "a connection its policy no longer allows");
                    }
                } else if (p.conns.len > 0) w.fail(.no_connection_outlives_its_policy, ci, "a connection outlives its gvproxy");
                if (p.port) |port| {
                    if (port.listening() and (port.computer != c.id or port.run != g)) w.fail(.ports_belong_to_the_guest_that_asked, ci, "a port listens for another run");
                }
                for (refs, 0..) |ref, i| {
                    if (!p.vault.holds(ref)) continue;
                    if (c.deleted_told[i]) w.fail(.a_deleted_secret_is_wiped, ci, "a helper holds a secret whose delete was told");
                }
            }
            if (holders > 1) w.fail(.one_helper_holds_a_computer, ci, "two helpers hold one computer");
            if (booted > 1) w.fail(.one_helper_holds_a_computer, ci, "two machines of one computer run");
            if (gvs > 1) w.fail(.one_network_stack_per_computer, ci, "two gvproxy for one computer");
            switch (c.phase) {
                .stopped, .dropped => {
                    if (booted > 0 or holders > 0) w.fail(.recorded_stopped_is_dead, ci, "a computer recorded stopped has a live helper");
                },
                else => {},
            }
            if (c.phase == .dropped) {
                if (c.anyAlive() or c.job != null) w.fail(.dropped_computer_leaves_nothing, ci, "a dropped computer left a process or a job");
            }
            for (c.boots) |b| {
                if (b > 1) w.fail(.a_generation_boots_once, ci, "a generation booted twice");
            }
            if (c.acked_epoch > c.lease.policy.epoch or c.told_epoch > c.lease.policy.epoch) w.fail(.applied_mode_never_goes_back, ci, "a policy told or applied that the lease never held");
        }
        if (w.comps[0].id == w.comps[1].id) w.fail(.status_is_of_this_computer, 0, "two computers share an id");
    }

    /// Whether computer `ci` agrees with what runs: no operation under way, and a running
    /// computer has its one machine, or is shown as not observed.
    fn agrees(w: *World, ci: usize) bool {
        const c = &w.comps[ci];
        if (c.control != null) return false;
        return switch (c.phase) {
            .stopped, .dropped => !c.anyAlive(),
            .running => blk: {
                if (c.not_observed) break :blk true;
                const p = w.liveProc(ci) orelse break :blk false;
                break :blk p.h.generation == c.lease.generation;
            },
            .starting, .giving_up, .stopping, .restoring_stop, .restoring_start, .dropping => false,
        };
    }

    fn policyConverged(w: *World, ci: usize) bool {
        const c = &w.comps[ci];
        const e = c.lease.policy.epoch;
        if (c.pending_epoch != null or c.told_epoch != e) return false;
        const p = w.liveProc(ci) orelse return true;
        if (p.h.applied.epoch != e or c.acked_epoch != e) return false;
        const gv = p.gv orelse return false;
        return gv.policy.epoch == e and p.belief.applies(e);
    }

    fn secretsConverged(w: *World, ci: usize) bool {
        const c = &w.comps[ci];
        if (c.delete_effect != null or c.secrets_pending != null) return false;
        for (c.procs) |p| {
            if (!p.alive) continue;
            for (refs) |ref| {
                if (p.vault.holds(ref) and !c.lease.attaches(ref)) return false;
            }
        }
        return true;
    }

    // ------------------------------------------------------------------ running

    const all_actions = std.enums.values(Action);

    /// One step: an enabled action of the allowed classes, picked uniformly at random by
    /// rejection, then by a scan when rejection found none; false when none is enabled.
    fn stepOnce(w: *World, inputs: bool, faults: bool) bool {
        const n = all_actions.len * computers * (gens_max + 1);
        var tries: usize = 0;
        while (tries < 4 * n) : (tries += 1) {
            if (w.tryAt(w.r().uintLessThan(usize, n), inputs, faults)) return true;
        }
        var at: usize = 0;
        while (at < n) : (at += 1) {
            if (w.tryAt(at, inputs, faults)) return true;
        }
        return false;
    }

    fn tryAt(w: *World, at: usize, inputs: bool, faults: bool) bool {
        const a = all_actions[at % all_actions.len];
        const ci = (at / all_actions.len) % computers;
        const g: u64 = at / (all_actions.len * computers);
        if (g >= spanOf(a)) return false;
        switch (classOf(a)) {
            // Inputs are paced too, so that computers run between them.
            .input => if (!inputs or w.r().uintLessThan(u8, 3) != 0) return false,
            // Faults are paced, so a history's budget lasts past its first steps.
            .fault => if (!faults or w.r().uintLessThan(u8, 8) != 0) return false,
            .protocol => {},
        }
        if (a == .e_recv and !faults and g == 0) return false;
        if (!w.run(a, ci, g)) return false;
        w.step += 1;
        w.checkSafety();
        return true;
    }

    /// Runs protocol steps, no input and no fault, until `done` holds or `bound` steps passed.
    fn settleUntil(w: *World, bound: usize, comptime done: fn (*World) bool) bool {
        var i: usize = 0;
        while (i < bound) : (i += 1) {
            if (w.violation != null) return true;
            if (done(w)) return true;
            if (!w.stepOnce(false, false)) return done(w);
        }
        return done(w);
    }

    fn allAgree(w: *World) bool {
        for (0..computers) |ci| {
            if (!w.agrees(ci) or !w.policyConverged(ci) or !w.secretsConverged(ci)) return false;
        }
        return true;
    }

    fn settle(w: *World) void {
        if (w.settleUntil(settle_bound, allAgree)) return;
        for (0..computers) |ci| {
            if (!w.agrees(ci)) return w.fail(.wanted_and_seen_agree, ci, "no agreement within the settle's steps");
            if (!w.policyConverged(ci)) return w.fail(.policy_converges, ci, "the policy did not converge within the settle's steps");
            if (!w.secretsConverged(ci)) return w.fail(.secrets_delete_converges, ci, "a deleted secret not wiped within the settle's steps");
        }
    }

    /// The probes of a fault-free history, each within `probe_bound` steps.
    fn probe(w: *World) void {
        for (0..computers) |ci| {
            if (w.violation != null) return;
            const c = &w.comps[ci];
            // A start with no fault runs, once launchd holds no job of the computer.
            _ = w.run(.e_bootout, ci, 0);
            if (c.phase == .stopped and c.gen_next <= gens_max and c.job == null) {
                _ = w.run(.u_start, ci, 0);
                const ok = w.settleUntil(probe_bound, allAgree);
                if (w.violation != null) return;
                if (!ok or c.phase != .running) return w.fail(.a_start_with_no_fault_runs, ci, "a start with no fault did not run");
            }
            if (c.phase != .running or c.not_observed) continue;
            // A policy that allows `h1`, converged.
            if (!c.lease.policy.allows("h1") and c.lease.policy.epoch < epochs_max) {
                var p: Policy = .{ .epoch = c.lease.policy.epoch + 1, .mode = .limited };
                p.hosts.add("h1") catch unreachable;
                w.setPolicy(ci, p);
                if (!w.settleUntil(probe_bound, allAgree) and w.violation == null) return w.fail(.policy_converges, ci, "a policy change with no fault did not converge");
                if (w.violation != null) return;
            }
            if (!c.lease.policy.allows("h1")) continue;
            // An allowed request is forwarded.
            const p = w.liveProc(ci) orelse continue;
            const before = c.forwarded;
            if (p.requests_len >= p.requests.len) continue;
            if (!w.run(.g_open, ci, 0)) continue;
            const id = w.next_conn - 1;
            p.requests[p.requests_len] = id;
            p.requests_len += 1;
            const Fwd = struct {
                var ci_: usize = 0;
                var before_: u64 = 0;
                fn done(x: *World) bool {
                    return x.comps[ci_].forwarded > before_;
                }
            };
            Fwd.ci_ = ci;
            Fwd.before_ = before;
            if (!w.settleUntil(probe_bound, Fwd.done) and w.violation == null) return w.fail(.an_allowed_request_is_forwarded, ci, "an allowed request with no fault was not forwarded");
            if (w.violation != null) return;
            // A sign-in completes: the other computer's link is let go first.
            const other = (ci + 1) % computers;
            _ = w.run(.e_expire_link, other, 0);
            const Free = struct {
                fn done(x: *World) bool {
                    return x.port_owner == null;
                }
            };
            _ = w.settleUntil(probe_bound, Free.done);
            if (w.violation != null) return;
            if (w.port_owner != null) continue;
            if (!w.run(.u_approve, ci, 0)) continue;
            const Listen = struct {
                var ci_: usize = 0;
                fn done(x: *World) bool {
                    return x.comps[ci_].link == .listening;
                }
            };
            Listen.ci_ = ci;
            if (!w.settleUntil(probe_bound, Listen.done) and w.violation == null) return w.fail(.a_fault_free_sign_in_completes, ci, "a sign-in with no fault never listened");
            if (w.violation != null) return;
            _ = w.run(.b_extra, ci, 0);
            _ = w.run(.b_callback, ci, 0);
            if (c.link != .done) return w.fail(.a_fault_free_sign_in_completes, ci, "a sign-in's callback with no fault was not forwarded");
            // A secret attached, loaded, then deleted, is wiped.
            const ref_i: u64 = 0;
            if (c.lease.attaches(refs[0])) continue;
            _ = w.run(.u_attach, ci, ref_i);
            _ = w.settleUntil(probe_bound, allAgree);
            if (w.violation != null) return;
            // The helper takes the value of the secret it was given.
            var tries: usize = 0;
            while (tries < 16) : (tries += 1) {
                const lp = w.liveProc(ci) orelse break;
                if (lp.vault.holds(refs[0])) break;
                _ = w.run(.h_load, ci, lp.h.generation);
            }
            _ = w.run(.u_detach, ci, ref_i);
            if (!w.settleUntil(probe_bound, allAgree) and w.violation == null) return w.fail(.secrets_delete_converges, ci, "a deleted secret was not wiped");
        }
    }

    /// One whole history: `steps` random steps, the settle, and the probes when no fault happened.
    pub fn history(w: *World, steps: usize) ?Violation {
        var i: usize = 0;
        while (i < steps and w.violation == null) : (i += 1) {
            if (!w.stepOnce(true, true)) break;
        }
        w.calm = true;
        if (w.violation == null) w.settle();
        if (w.violation == null and w.faults == 0) w.probe();
        return w.violation;
    }
};

/// Prints what computer `ci` holds: for a report of a broken law.
pub fn dump(w: *const World, ci: usize) void {
    const c = &w.comps[ci];
    std.debug.print("  computer {d}: phase {s}, lease gen {d} run {} fence {d} epoch {d}, job {?d}, lock {?d}, now {d}\n", .{ ci, @tagName(c.phase), c.lease.generation, c.lease.run, c.lease.fence_effect, c.lease.policy.epoch, c.job, c.lock_holder, w.now });
    std.debug.print("    deadlines: op {?d} policy {?d} control {?d}; pending {?d} told {d} acked {d} control {?d} not_observed {} link {s} delete {?d} secrets {?d}\n", .{ c.op_deadline.at_ns, c.policy_deadline.at_ns, c.control_deadline.at_ns, c.pending_epoch, c.told_epoch, c.acked_epoch, c.control, c.not_observed, @tagName(c.link), c.delete_effect, c.secrets_pending });
    for (c.procs, 0..) |p, g| {
        if (!p.launched) continue;
        std.debug.print("    gen {d}: alive {} phase {s} applied {d} last_effect {d} gv {?d} belief {?d} conns {d}\n", .{ g, p.alive, @tagName(p.h.phase), p.h.applied.epoch, p.h.last_effect, if (p.gv) |gv| gv.policy.epoch else null, p.belief.epoch, p.conns.len });
    }
    std.debug.print("    to helper:", .{});
    for (c.to_h.items[0..c.to_h.len]) |m| std.debug.print(" {s}(g{d} e{d} p{d})", .{ @tagName(m.kind), m.gen, m.effect, m.epoch });
    std.debug.print("\n    to engine:", .{});
    for (c.to_e.items[0..c.to_e.len]) |m| std.debug.print(" {s}(g{d} e{d} p{d})", .{ @tagName(m.kind), m.gen, m.effect, m.epoch });
    std.debug.print("\n", .{});
}

/// Runs seed `seed` again and prints its world once it breaks a law.
pub fn explain(seed: u64, steps: usize, planted: Planted) void {
    const w = std.heap.page_allocator.create(World) catch @panic("out of memory");
    defer std.heap.page_allocator.destroy(w);
    w.init(.{ .seed = seed, .faults_max = faultsOf(seed), .planted = planted });
    const v = w.history(steps) orelse return;
    std.debug.print("seed {d} (faults {d} of {d}), step {d}, computer {d}: {s}: {s}\n", .{ v.seed, w.faults, w.opts.faults_max, v.step, v.computer, @tagName(v.law), v.what });
    for (0..computers) |ci| dump(w, ci);
    std.debug.print("  last steps:", .{});
    const from = if (w.trace_len > w.trace.len) w.trace_len - w.trace.len else 0;
    for (from..w.trace_len) |i| {
        const t = w.trace[i % w.trace.len];
        std.debug.print(" {s}({d},{d})", .{ @tagName(t.a), t.ci, t.g });
    }
    std.debug.print("\n  fired:", .{});
    for (std.enums.values(Action)) |a| {
        if (w.fired.get(a) > 0) std.debug.print(" {s}={d}", .{ @tagName(a), w.fired.get(a) });
    }
    std.debug.print("\n", .{});
}

/// A history's fault budget, from its seed: 0 to 5, so a sixth of the histories have none and
/// are probed.
pub fn faultsOf(seed: u64) u32 {
    return @intCast(seed % 6);
}

/// Runs seed `seed` with `planted`, its fault budget taken from the seed.
pub fn runSeed(seed: u64, steps: usize, planted: Planted, fired: ?*std.EnumArray(Action, u64)) ?Violation {
    const w = std.heap.page_allocator.create(World) catch @panic("out of memory");
    defer std.heap.page_allocator.destroy(w);
    w.init(.{ .seed = seed, .faults_max = faultsOf(seed), .planted = planted });
    const v = w.history(steps);
    if (fired) |f| {
        for (std.enums.values(Action)) |a| f.getPtr(a).* += w.fired.get(a);
    }
    return v;
}

pub const Caught = struct { seed: u64, law: Law, step: usize };

/// Searches seeds from 1 for a history in which `planted` breaks a law; null when none did in
/// `seeds` seeds.
pub fn findPlanted(planted: Planted, seeds: u64, steps: usize) ?Caught {
    var seed: u64 = 1;
    while (seed <= seeds) : (seed += 1) {
        if (runSeed(seed, steps, planted, null)) |v| return .{ .seed = seed, .law = v.law, .step = v.step };
    }
    return null;
}

fn isCaughtBy(p: Planted, law: Law) bool {
    for (caughtBy(p)) |l| {
        if (l == law) return true;
    }
    return false;
}

fn usage() noreturn {
    std.debug.print("usage: helper-sim <first seed> <seeds> <steps>\n", .{});
    std.process.exit(2);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) usage();
    const first = std.fmt.parseInt(u64, args[1], 10) catch usage();
    const count = std.fmt.parseInt(u64, args[2], 10) catch usage();
    const steps = std.fmt.parseInt(usize, args[3], 10) catch usage();
    if (count == 0 or steps == 0) usage();

    var fired: std.EnumArray(Action, u64) = .initFill(0);
    var seed = first;
    while (seed < first + count) : (seed += 1) {
        if (runSeed(seed, steps, .none, &fired)) |v| {
            std.debug.print("helper-sim: law {s} broken\n", .{@tagName(v.law)});
            explain(seed, steps, .none);
            std.process.exit(1);
        }
    }
    std.debug.print("helper-sim: seeds {d} to {d}, {d} steps each: every law held; settles within {d} steps, probes within {d}\n", .{ first, first + count - 1, steps, settle_bound, probe_bound });
    var dead: usize = 0;
    std.debug.print("helper-sim: fired:", .{});
    for (std.enums.values(Action)) |a| std.debug.print(" {s}={d}", .{ @tagName(a), fired.get(a) });
    std.debug.print("\n", .{});
    for (std.enums.values(Action)) |a| {
        if (fired.get(a) == 0) {
            std.debug.print("helper-sim: action {s} never fired\n", .{@tagName(a)});
            dead += 1;
        }
    }
    if (dead > 0) std.process.exit(1);
    std.debug.print("helper-sim: every one of the {d} actions fired\n", .{std.enums.values(Action).len});

    for (std.enums.values(Planted)) |p| {
        if (p == .none) continue;
        const caught = findPlanted(p, planted_seeds, planted_steps) orelse {
            std.debug.print("helper-sim: planted fault {s} was not caught in {d} seeds\n", .{ @tagName(p), planted_seeds });
            std.process.exit(1);
        };
        if (!isCaughtBy(p, caught.law)) {
            std.debug.print("helper-sim: planted fault {s} was caught by {s}, not a law it is planted for\n", .{ @tagName(p), @tagName(caught.law) });
            std.process.exit(1);
        }
        std.debug.print("helper-sim: planted fault {s} caught by {s} (seed {d}, step {d})\n", .{ @tagName(p), @tagName(caught.law), caught.seed, caught.step });
    }
}

/// Seeds and steps the search for each planted fault uses.
pub const planted_seeds: u64 = 400;
pub const planted_steps: usize = 300;

const testing = std.testing;
const fixed_seeds = 150;

test "fixed seeds: every law holds, every action fires" {
    var fired: std.EnumArray(Action, u64) = .initFill(0);
    var seed: u64 = 1;
    while (seed <= fixed_seeds) : (seed += 1) {
        if (runSeed(seed, 300, .none, &fired)) |v| {
            _ = v;
            explain(seed, 300, .none);
            return error.TestUnexpectedResult;
        }
    }
    for (std.enums.values(Action)) |a| {
        if (fired.get(a) == 0) {
            std.debug.print("action {s} never fired\n", .{@tagName(a)});
            return error.TestUnexpectedResult;
        }
    }
}

test "every planted fault is caught by a law it is planted for" {
    for (std.enums.values(Planted)) |p| {
        if (p == .none) continue;
        const caught = findPlanted(p, planted_seeds, planted_steps) orelse {
            std.debug.print("planted fault {s} not caught\n", .{@tagName(p)});
            return error.TestUnexpectedResult;
        };
        if (!isCaughtBy(p, caught.law)) {
            std.debug.print("planted fault {s} caught by {s}\n", .{ @tagName(p), @tagName(caught.law) });
            explain(caught.seed, planted_steps, p);
            return error.TestUnexpectedResult;
        }
    }
}

test "a history is the same for the same seed" {
    const a = runSeed(7, 200, .stop_done_on_send, null);
    const b = runSeed(7, 200, .stop_done_on_send, null);
    try testing.expectEqual(a == null, b == null);
    if (a) |va| {
        try testing.expectEqual(va.law, b.?.law);
        try testing.expectEqual(va.step, b.?.step);
    }
}
