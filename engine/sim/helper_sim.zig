//! `helper-sim`: the deterministic simulator of the world of helper processes
//! (`computers-linux-main-on-a-mac` Cluster A `SiloHelper`; `open-limited-or-closed` and
//! `secrets-held-outside` Cluster B `SiloBoundary`; `sign-in-from-a-computer` `SiloSignInV2`).
//!
//! The world holds two computers, each with its lease file (the bytes `lease.encode` writes and
//! `lease.decode` reads), its lock, its launchd job, its helper processes, their gvproxy,
//! connections, secret values, links and one-shot port, the transport between the engine and
//! each helper (which loses, repeats and reorders), the clock and its deadlines, the guest and
//! the browser.
//!
//! The helper's decisions are the `helper_daemon` module's own: `Helper` (its two reads of the
//! lease, the one before the lock and the one under it, are separate steps, so that the engine's
//! fence falls between them), `lease.isDead`, `gvproxy.adoptForStart`, `gvproxy.Conns`,
//! `gvproxy.Belief`, `deadline.onDeadline`, `signin.Port` and `signin.Asks`, and
//! `secrets.Vault`. gvproxy itself tells `closed` from the rest, as the real one does; each host
//! is the boundary's to decide, by the policy the helper applies.
//!
//! The engine's side is written here, by the rules of the protocol models, and knows only what
//! the engine can know: its own record, the lease it wrote, whether the lock is free, what
//! `launchctl print` said when it last asked (which may be stale), and the messages it received.
//! It never looks at a helper process.
//!
//! launchd is independent of the engine: `bootout` marks a job to be unloaded, and launchd ends
//! its processes later, one step each, before the job is gone; a bootstrap can fail with the job
//! loaded or not; launchd can unload a job by itself, or start a job's program a second time.
//!
//! Each seed runs one history: random inputs, protocol steps and faults (at most the history's
//! fault budget), every safety law checked after every step; then a settle, with no input and
//! no fault, which must reach agreement within a number of steps (`liveness-has-a-number`); then,
//! in a history with no fault, probes: a start, a policy change, a request, a link, a sign-in and
//! a secret's delete, each of which must complete within its number of steps.
//!
//! Each planted fault is shown caught by a law it breaks.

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
/// Helper processes a computer may have had in one history: launchd may start a job twice.
pub const procs_max = 8;
pub const queue_cap = 6;
pub const hosts = [_][]const u8{ "h1", "h2" };
pub const refs = [_]u64{ 1, 2 };
pub const epochs_max = 12;
pub const links_max = 8;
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
    /// The helper decides by the lease it read before the lock, not the one under it.
    skip_second_lease_read,
    /// A stop reads the lock before it writes and flushes `run = false`.
    stop_checks_lock_first,
    /// gvproxy starts with the lease's newer policy, and the helper does not adopt it.
    gv_start_skips_adopt,
    /// The engine writes a link only once a fault has happened.
    links_written_only_after_fault,
    /// The helper takes gvproxy's confirmation whatever socket it came on.
    confirm_ignores_socket,
    /// The engine applies a status without checking the computer it names.
    misrouted_status_applied,
    /// A drop ends without booting the job out and seeing it gone.
    drop_without_bootout,
    /// launchd is asked to start a generation before its lease is written.
    launch_before_lease,
    /// The helper boots without claiming its generation (`daemon.claimBoot`).
    no_boot_claim,
    /// gvproxy is switched between `-closed` and `-sealed` in place, never started again.
    no_gvproxy_restart_on_sealed_flip,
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
    no_unauthorized_secret_swap,
    no_link_dropped,
    // Liveness, each within its number of steps.
    wanted_and_seen_agree,
    a_start_with_no_fault_runs,
    policy_converges,
    an_allowed_request_is_forwarded,
    a_fault_free_sign_in_completes,
    secrets_delete_converges,
    a_link_is_written,
};

/// The laws a planted fault is caught by: the first law it breaks is one of these.
pub fn caughtBy(p: Planted) []const Law {
    return switch (p) {
        .none => &.{},
        .fence_counts_as_dead => &.{ .applied_mode_never_goes_back, .recorded_stopped_is_dead, .only_the_leased_helper_runs },
        .stop_done_on_send => &.{ .recorded_stopped_is_dead, .only_the_leased_helper_runs },
        .no_gv_lease => &.{ .gvproxy_restarts_no_wider_than_the_lease, .no_request_after_a_narrowing_is_told, .no_connection_outlives_its_policy },
        .no_conn_cut => &.{.no_connection_outlives_its_policy},
        .boundary_refuses_all => &.{.an_allowed_request_is_forwarded},
        .helper_never_locks => &.{.a_start_with_no_fault_runs},
        .signin_never_binds => &.{.a_fault_free_sign_in_completes},
        .skip_second_lease_read => &.{ .recorded_stopped_is_dead, .only_the_leased_helper_runs, .applied_mode_never_goes_back, .a_deleted_secret_is_wiped },
        .stop_checks_lock_first => &.{ .recorded_stopped_is_dead, .only_the_leased_helper_runs },
        .gv_start_skips_adopt => &.{ .no_request_after_a_narrowing_is_told, .no_connection_outlives_its_policy, .applied_mode_never_goes_back },
        .links_written_only_after_fault => &.{.a_link_is_written},
        .confirm_ignores_socket => &.{.one_network_stack_per_computer},
        .misrouted_status_applied => &.{.status_is_of_this_computer},
        .drop_without_bootout => &.{.dropped_computer_leaves_nothing},
        .launch_before_lease => &.{ .a_start_with_no_fault_runs, .only_the_leased_helper_runs, .wanted_and_seen_agree },
        .no_boot_claim => &.{.a_generation_boots_once},
        .no_gvproxy_restart_on_sealed_flip => &.{.one_network_stack_per_computer},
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

const MsgKind = enum { stop, policy, control, secrets, open_port, close_port, link_ack, status, port_bound, port_failed, link };

const Msg = struct {
    kind: MsgKind,
    computer: u64,
    gen: u64,
    effect: u64 = 0,
    epoch: u64 = 0,
    running: bool = false,
    last_effect: u64 = 0,
    secrets_effect: u64 = 0,
    port_link: u64 = 0,
    link: u64 = 0,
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

const Gv = struct {
    socket: u64,
    policy: Policy,
    /// The mode gvproxy's arguments were given for: `-closed` or `-sealed` cannot change after.
    started_mode: Mode,
    /// The newest epoch this gvproxy itself confirmed.
    confirmed: ?u64 = null,
};
const Confirm = struct { socket: u64, epoch: u64 };

/// Where a helper is in its life, its two reads of the lease separate.
const Step = enum { read_before, take_lock, read_under, decide, holding, booted, exited };

/// A helper process.
const Proc = struct {
    used: bool = false,
    alive: bool = false,
    hung: bool = false,
    pid: u64 = 0,
    gen: u64 = 0,
    step: Step = .read_before,
    h: Helper,
    before: Lease,
    under: Lease,
    vm_disk: u64 = 0,
    gv: ?Gv = null,
    belief: Belief = .{},
    /// gvproxy's confirmations on their way to the helper, each on its socket. They outlive the
    /// gvproxy that sent them.
    confirms: [4]Confirm = undefined,
    confirms_len: usize = 0,
    conns: Conns = .{},
    requests: [8]u64 = undefined,
    requests_len: usize = 0,
    vault: Vault = .{},
    /// The lease as the helper last read it for its secrets.
    secrets_view: Lease,
    port: ?Port = null,
    port_link: u64 = 0,
    /// The newest link whose close the helper received.
    closed_link: u64 = 0,
    asks: hd.signin.Asks = .{},
    secrets_effect: u64 = 0,
    /// Links the guest asked for and the engine has not taken yet.
    links: [links_max]u64 = undefined,
    links_len: usize = 0,

    fn responsive(p: *const Proc) bool {
        return p.alive and !p.hung;
    }

    fn booted(p: *const Proc) bool {
        return p.alive and p.step == .booted;
    }

    fn holdsLock(p: *const Proc) bool {
        return p.alive and switch (p.step) {
            .read_under, .decide, .holding, .booted => true,
            .read_before, .take_lock, .exited => false,
        };
    }
};

const Link = enum { none, approved, listening, done };

const Job = struct {
    gen: u64,
    /// Processes launchd started for it.
    launches: u8 = 0,
    /// Booted out, or unloaded by launchd: its processes are ended, then it is gone.
    unloading: bool = false,
};

const Comp = struct {
    id: u64,
    phase: Phase = .stopped,
    /// The lease as the engine wrote it last, and the file's bytes.
    lease: Lease,
    file: [hd.lease.encoded_max]u8 = undefined,
    file_len: usize = 0,
    /// The helper's claim of the newest generation that booted (`daemon.claimBoot`).
    boot_mark: u64 = 0,
    effect: u64 = 0,
    start_effect: u64 = 0,
    stop_effect: u64 = 0,
    gen_next: u64 = 1,
    boots: [gens_max + 1]u8 = @splat(0),
    op_deadline: Deadline = .{},
    /// launchd's job, as it is.
    job: ?Job = null,
    /// What `launchctl print` said last: whether the job is loaded. It may be stale, and after
    /// a restart of the engine it is unknown until the engine asks again.
    view_loaded: bool = false,
    view_known: bool = true,
    /// Whether `view_loaded` comes from a print made since the last bootstrap that failed.
    view_fresh: bool = true,
    view_prev: bool = false,
    /// A bootstrap that returned an error: the job may be loaded or not.
    bootstrap_failed: bool = false,
    /// With `launch_before_lease`: the generation bootstrapped and the effect of its start, its
    /// lease not written yet.
    lease_late: ?struct { gen: u64, effect: u64 } = null,
    /// A stop that read the lock free before its fence (`stop_checks_lock_first`).
    stop_saw_free: bool = false,
    lock_holder: ?usize = null,
    procs: [procs_max]Proc,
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
    // A control (pause, resume, checkpoint) under way, and the heartbeat of a running computer.
    control: ?u64 = null,
    control_deadline: Deadline = .{},
    heartbeat: Deadline = .{},
    not_observed: bool = false,
    // Secrets.
    delete_effect: ?u64 = null,
    deleted_told: [refs.len]bool = @splat(false),
    secrets_pending: ?u64 = null,
    // Sign-in.
    link: Link = .none,
    link_effect: u64 = 0,
    link_gen: u64 = 0,
    link_forwards: u32 = 0,
    // Links the guest asked for: how many, which the engine wrote, and how many were lost with a
    // helper that ended.
    links_asked: u64 = 0,
    links_written: u64 = 0,
    links_lost: u64 = 0,
    forwarded: u64 = 0,
    /// The last status a helper of this computer sent: what a misrouted socket repeats.
    last_status: ?Msg = null,

    fn lockFree(c: *const Comp) bool {
        return c.lock_holder == null;
    }

    /// Whether a fence the engine wrote waits for the lock: a start given up, a stop, a restore
    /// before its swap. Until the lock is free, its helper may live under it.
    fn fencing(c: *const Comp) bool {
        if (c.lease.run or c.lease.fence_effect == 0) return false;
        return switch (c.phase) {
            .starting, .giving_up, .stopping, .restoring_stop, .restoring_start => true,
            .stopped, .running, .dropping, .dropped => false,
        };
    }

    fn anyAlive(c: *const Comp) bool {
        for (c.procs) |p| {
            if (p.alive) return true;
        }
        return false;
    }

    fn anyResponsive(c: *const Comp) bool {
        for (c.procs) |p| {
            if (p.responsive()) return true;
        }
        return false;
    }

    fn launchPending(c: *const Comp) bool {
        const j = c.job orelse return false;
        return !j.unloading and j.launches == 0;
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
    g_link,
    b_callback,
    b_extra,
    // launchd.
    launch_run,
    launchd_end,
    // The helper.
    h_read_before,
    h_take_lock,
    h_read_under,
    h_decide,
    h_boot,
    h_status,
    h_recv,
    h_link,
    h_gv_restart,
    gv_apply,
    gv_confirm,
    h_gv_confirm,
    b_fwd,
    h_load,
    // The engine.
    e_recv,
    e_resend,
    e_print,
    e_rebootstrap,
    e_late_lease,
    e_start_deadline,
    e_note_giving,
    e_give_up_done,
    e_stop_fence,
    e_stop_done,
    e_restore_swap,
    e_drop_done,
    e_bootout,
    e_kill,
    e_policy_dead,
    e_policy_deadline,
    e_control_deadline,
    e_heartbeat,
    e_secrets_dead,
    e_gone,
    timer,
    // Faults.
    f_h_crash,
    /// The machine ends from inside (`sudo reboot`): its helper exits.
    f_guest_exit,
    f_hang,
    f_gv_crash,
    f_lose,
    f_dup,
    f_reorder,
    f_misroute,
    f_launch_again,
    f_unload,
    f_bootstrap_fails,
    f_stale_print,
    f_pid_reuse,
    f_engine_crash,
};

const Class = enum { input, protocol, fault };

/// Whether an action exists only under a planted fault, and so need not fire without one.
fn plantedOnly(a: Action) bool {
    return switch (a) {
        .e_late_lease => true,
        else => false,
    };
}

fn classOf(a: Action) Class {
    return switch (a) {
        .u_start, .u_stop, .u_mode, .u_restore, .u_drop, .u_control, .u_attach, .u_detach, .u_approve, .e_expire_link, .g_open, .g_send, .g_link, .b_callback, .b_extra => .input,
        .f_h_crash, .f_guest_exit, .f_hang, .f_gv_crash, .f_lose, .f_dup, .f_reorder, .f_misroute, .f_launch_again, .f_unload, .f_bootstrap_fails, .f_stale_print, .f_pid_reuse, .f_engine_crash => .fault,
        else => .protocol,
    };
}

/// How many values of its parameter an action reads: a helper process, one of two (a host, a
/// secret, a queue, a reordered delivery), or none. Each action is a candidate once per value,
/// so that none weighs more for a parameter it ignores.
fn spanOf(a: Action) u64 {
    return switch (a) {
        .h_read_before, .h_take_lock, .h_read_under, .h_decide, .h_boot, .h_status, .h_recv, .h_link, .h_gv_restart, .gv_apply, .gv_confirm, .h_gv_confirm, .b_fwd, .h_load, .f_h_crash, .f_hang, .f_gv_crash, .f_reorder, .g_link, .f_pid_reuse => procs_max,
        .u_attach, .u_detach, .g_open, .g_send, .f_lose, .f_dup, .e_recv => 2,
        // Weighed more: a second start of a job is what BootOnce is for.
        .f_launch_again => 16,
        // Weighed as much: a machine that ends by itself is what a second start finds.
        .f_guest_exit => 16,
        else => 1,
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
    /// Pids given to programs that are not helpers, after a helper's pid was freed.
    foreign: [16]u64 = undefined,
    foreign_len: usize = 0,
    /// The computer and the process that hold the callback port on the Mac.
    port_owner: ?struct { c: usize, i: usize } = null,
    violation: ?Violation = null,
    /// Set while the world settles and is probed: no fault may happen.
    calm: bool = false,
    /// Whether this step may be a fault: faults are paced by the step, so that a history's
    /// budget lasts through it.
    fault_step: bool = false,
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
            for (&c.procs) |*p| p.* = blankProc(id);
            c.policies[0] = .{};
            w.writeLease(i);
        }
    }

    fn blankProc(id: u64) Proc {
        return .{ .h = .init(id, 0), .before = .{ .computer = id }, .under = .{ .computer = id }, .secrets_view = .{ .computer = id } };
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
        return !w.calm and w.fault_step and w.faults < w.opts.faults_max;
    }

    // ------------------------------------------------------------------ the lease file

    /// Writes the engine's lease into the file, whole and flushed (`lease.write`): the bytes
    /// `lease.encode` gives.
    fn writeLease(w: *World, ci: usize) void {
        const c = &w.comps[ci];
        var buf: [hd.lease.encoded_max]u8 = undefined;
        const bytes = hd.lease.encode(&c.lease, &buf);
        @memcpy(c.file[0..bytes.len], bytes);
        c.file_len = bytes.len;
    }

    /// The lease a helper reads: the file decoded. A file it cannot read names no helper.
    fn readLease(w: *World, ci: usize) Lease {
        const c = &w.comps[ci];
        return hd.lease.decode(c.file[0..c.file_len]) catch .{ .computer = c.id };
    }

    // ------------------------------------------------------------------ the engine's writes

    fn send(w: *World, ci: usize, m: Msg) void {
        _ = w.sendTo(ci, m);
    }

    /// Sends to the helpers of generation `m.gen` on their sockets: queued while launchd may
    /// still start one, dropped once none can read it.
    fn sendTo(w: *World, ci: usize, m: Msg) bool {
        const c = &w.comps[ci];
        if (m.gen == 0) return false;
        var reachable = if (c.job) |j| j.gen == m.gen and !j.unloading else false;
        for (c.procs) |p| {
            if (p.alive and p.gen == m.gen) reachable = true;
        }
        if (!reachable) return false;
        return c.to_h.push(m);
    }

    fn recordStopped(w: *World, ci: usize) void {
        const c = &w.comps[ci];
        c.phase = .stopped;
        if (c.lease.run) {
            c.lease.run = false;
            w.writeLease(ci);
        }
        c.op_deadline.clear();
        c.control = null;
        c.control_deadline.clear();
        c.heartbeat.clear();
        c.not_observed = false;
        c.stop_saw_free = false;
        switch (c.link) {
            .approved, .listening => c.link = .none,
            .none, .done => {},
        }
    }

    fn newEffect(c: *Comp) u64 {
        c.effect += 1;
        return c.effect;
    }

    /// Leases a new generation, flushed, then asks launchd to start it, once `print` found no
    /// job of the computer; the deadline begins once `bootstrap` returned (rule 12, A7).
    fn startGeneration(w: *World, ci: usize) bool {
        const c = &w.comps[ci];
        // The last generation is kept for the probes of a calm world.
        const last: u64 = if (w.calm) gens_max else gens_max - 1;
        if (c.gen_next > last or !c.view_known or c.view_loaded) return false;
        const g = c.gen_next;
        c.gen_next += 1;
        c.start_effect = newEffect(c);
        switch (w.opts.planted) {
            .launch_before_lease => c.lease_late = .{ .gen = g, .effect = c.start_effect },
            else => w.leaseGeneration(ci, g, c.start_effect),
        }
        w.bootstrap(ci, g);
        c.op_deadline.clear();
        c.op_deadline.set(w.now, deadline_span);
        return true;
    }

    /// Names generation `g` in the lease, to run, with its start's effect; flushed.
    fn leaseGeneration(w: *World, ci: usize, g: u64, effect: u64) void {
        const c = &w.comps[ci];
        c.lease.generation = g;
        c.lease.run = true;
        c.lease.fence_effect = 0;
        c.lease.effect = effect;
        w.writeLease(ci);
    }

    /// What a bootstrap that returned an error leaves the engine knowing.
    fn bootstrapFailed(w: *World, ci: usize) void {
        const c = &w.comps[ci];
        c.bootstrap_failed = true;
        // Whether launchd loaded the job is unknown until a fresh print says.
        c.view_known = false;
        c.view_fresh = false;
    }

    /// `launchctl bootstrap`: it may fail with the job loaded (ELaunchB) or not (ELaunchA).
    fn bootstrap(w: *World, ci: usize, g: u64) void {
        const c = &w.comps[ci];
        if (c.job != null) {
            // Already loaded: launchctl says so, and the engine knows it is.
            c.view_loaded = true;
            c.bootstrap_failed = false;
            return;
        }
        if (w.mayFault() and w.r().boolean()) {
            w.faults += 1;
            w.fired.getPtr(.f_bootstrap_fails).* += 1;
            if (w.r().boolean()) c.job = .{ .gen = g };
            w.bootstrapFailed(ci);
            return;
        }
        c.job = .{ .gen = g };
        c.view_loaded = true;
        c.bootstrap_failed = false;
    }

    /// `launchctl kill SIGKILL` by the job's label: launchd signals the job's processes, the
    /// ones it started; never a pid the engine kept. Only while the machine is wanted gone.
    fn killJob(w: *World, ci: usize) void {
        const c = &w.comps[ci];
        const j = c.job orelse return;
        if (!hd.deadline.wantsGone(opOf(c.phase))) w.fail(.engine_ends_only_what_is_wanted_gone, ci, "a helper killed while its machine is wanted");
        for (&c.procs, 0..) |*p, i| {
            if (!p.alive or p.gen != j.gen) continue;
            if (p.h.computer != c.id) w.fail(.engine_ends_only_what_is_wanted_gone, ci, "another computer's helper killed");
            for (w.foreign[0..w.foreign_len]) |f| {
                if (f == p.pid) w.fail(.engine_ends_only_what_is_wanted_gone, ci, "a pid given to another program killed");
            }
            w.die(ci, i);
        }
    }

    fn opOf(phase: Phase) Op {
        return switch (phase) {
            .starting => .start,
            .giving_up => .start_giving_up,
            .stopping => .stop,
            .dropping, .dropped => .drop,
            .restoring_stop => .restore_before_swap,
            .restoring_start => .restore_restarting,
            // A stopped computer's machine is wanted gone.
            .stopped => .stop,
            // A running computer: what a deadline then fails is a control.
            .running => .pause,
        };
    }

    // ------------------------------------------------------------------ the helper's end

    /// Helper `i` ends: the kernel lets go of its lock, launchd ends gvproxy with it
    /// (`AbandonProcessGroup` false), every connection ends, its values and its port go. Links
    /// it held and the engine never took are lost with it.
    fn die(w: *World, ci: usize, i: usize) void {
        const c = &w.comps[ci];
        const p = &c.procs[i];
        if (!p.alive) return;
        p.alive = false;
        p.hung = false;
        p.step = .exited;
        p.h.phase = .exited;
        if (c.lock_holder) |hi| {
            if (hi == i) c.lock_holder = null;
        }
        p.gv = null;
        p.belief.ended(p.belief.socket);
        p.conns.clear();
        p.requests_len = 0;
        p.vault.wipeAll();
        if (p.port) |*port| port.close();
        p.port = null;
        if (w.port_owner) |o| {
            if (o.c == ci and o.i == i) w.port_owner = null;
        }
        c.links_lost += p.links_len;
        p.links_len = 0;
        var other_alive = false;
        for (c.procs) |q| {
            if (q.alive and q.gen == p.gen) other_alive = true;
        }
        if (!other_alive) c.to_h.dropGen(p.gen);
    }

    /// gvproxy starts: with the newer of the helper's policy and the lease file's, which the
    /// helper adopts first, cutting what it no longer allows (`gvproxy.adoptForStart`).
    fn startGv(w: *World, ci: usize, i: usize) void {
        const c = &w.comps[ci];
        const p = &c.procs[i];
        const file = w.readLease(ci);
        const pol: Policy = switch (w.opts.planted) {
            .no_gv_lease => p.h.applied,
            .gv_start_skips_adopt => hd.gvproxy.restartPolicy(&p.h.applied, &file.policy).*,
            else => hd.gvproxy.adoptForStart(&p.h.applied, &p.conns, &file.policy),
        };
        const socket = w.next_socket;
        w.next_socket += 1;
        p.gv = .{ .socket = socket, .policy = pol, .started_mode = pol.mode };
        p.belief.started(socket);
    }

    /// What gvproxy lets through by itself: everything but a closed computer's traffic. The
    /// hosts are the boundary's.
    fn gvAllows(gv: *const Gv) bool {
        return switch (gv.policy.mode) {
            .closed => false,
            .limited, .open => true,
        };
    }

    /// The policy the lease file holds, applied: every connection it no longer allows is cut.
    fn applyPolicy(w: *World, ci: usize, i: usize) void {
        const c = &w.comps[ci];
        const p = &c.procs[i];
        const l = w.readLease(ci);
        if (!p.h.apply(&l.policy)) return;
        switch (w.opts.planted) {
            .no_conn_cut => {},
            else => {
                var cut: [8]u64 = undefined;
                const n = p.conns.apply(&p.h.applied, &cut);
                for (cut[0..@min(n, cut.len)]) |id| removeRequest(p, id);
            },
        }
        // `Supervisor.applyPolicy`: a policy across closed and sealed starts gvproxy again.
        const restarts = switch (w.opts.planted) {
            .no_gvproxy_restart_on_sealed_flip => false,
            else => true,
        };
        if (p.gv) |gv| {
            if (restarts and hd.gvproxy.restartsGvproxy(gv.started_mode, p.h.applied.mode)) {
                p.gv = null;
                p.belief.ended(p.belief.socket);
                p.conns.clear();
                p.requests_len = 0;
                w.startGv(ci, i);
            }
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

    fn findMsg(c: *const Comp, gen: u64) ?usize {
        for (c.to_h.items[0..c.to_h.len], 0..) |m, j| {
            if (m.gen == gen) return j;
        }
        return null;
    }

    // ------------------------------------------------------------------ actions

    /// Runs `a` for computer `ci` and parameter `g` when it is enabled; false otherwise.
    fn run(w: *World, a: Action, ci: usize, g: u64) bool {
        const c = &w.comps[ci];
        const pi: usize = @intCast(g % procs_max);
        const did = switch (a) {
            .u_start => blk: {
                if (c.phase != .stopped) break :blk false;
                if (!w.startGeneration(ci)) break :blk false;
                c.phase = .starting;
                break :blk true;
            },
            .u_stop => blk: {
                // A running computer, or one that is starting: its helper may wait for the lock.
                switch (c.phase) {
                    .running => {},
                    // Rarer: a stop of a computer still starting.
                    .starting, .restoring_start => if (w.r().uintLessThan(u8, 8) != 0) break :blk false,
                    else => break :blk false,
                }
                if (c.fencing()) break :blk false;
                c.stop_effect = newEffect(c);
                c.phase = .stopping;
                c.control = null;
                c.control_deadline.clear();
                c.heartbeat.clear();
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
                c.heartbeat.clear();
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
                const ri: usize = @intCast(g % refs.len);
                const ref = refs[ri];
                if (c.phase == .dropped or c.lease.attaches(ref) or c.delete_effect != null) break :blk false;
                c.lease.secrets[c.lease.secret_count] = ref;
                c.lease.secret_count += 1;
                c.deleted_told[ri] = false;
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
                if (p.hung) break :blk false;
                const gv = p.gv orelse break :blk false;
                const host = hosts[@intCast(g % hosts.len)];
                // gvproxy lets a closed computer's connection go nowhere; it hands the rest off
                // to the boundary, which takes one only when the policy it applies allows it.
                if (!gvAllows(&gv)) break :blk false;
                const id = w.next_conn;
                p.conns.open(&p.h.applied, id, host) catch break :blk false;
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
            .g_link => blk: {
                // The guest asks for a link to be opened: its helper keeps it until the engine
                // took it.
                const p = &c.procs[pi];
                if (!p.booted() or p.hung or p.links_len >= links_max or c.links_asked >= 64) break :blk false;
                p.links[p.links_len] = c.links_asked;
                p.links_len += 1;
                c.links_asked += 1;
                break :blk true;
            },
            .b_callback, .b_extra => blk: {
                // The browser's callback, or a request that is not it (a favicon).
                const o = w.port_owner orelse break :blk false;
                const owner = &w.comps[o.c];
                const p = &owner.procs[o.i];
                if (p.port == null) break :blk false;
                const port = &p.port.?;
                const asker = &w.comps[ci];
                const state = linkState(asker);
                const answer = if (a == .b_callback) port.request(callback_path, &state) else port.request("/favicon.ico", &state);
                switch (answer) {
                    .forward => |f| {
                        // The code reaches only the computer, and the run of it, that asked, and
                        // only while the engine still waits for it.
                        if (f.computer != asker.id or o.c != ci) w.fail(.ports_belong_to_the_guest_that_asked, ci, "a callback forwarded into another computer");
                        if (f.run != asker.link_gen or !p.booted()) w.fail(.ports_belong_to_the_guest_that_asked, ci, "a callback forwarded into a run that did not ask");
                        // A link the engine let go of: the helper forwards nothing for it once its
                        // close arrived. (A callback that comes while the close is on its way
                        // reaches the run that asked.)
                        const waited = switch (asker.link) {
                            .approved, .listening => asker.link_effect == p.port_link,
                            .none, .done => false,
                        };
                        if (!waited and p.closed_link >= p.port_link) w.fail(.ports_belong_to_the_guest_that_asked, ci, "a callback forwarded for a link whose close the helper had");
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
                const j = &(c.job orelse break :blk false);
                if (j.unloading or j.launches > 0) break :blk false;
                w.launch(ci, j);
                break :blk true;
            },
            .f_launch_again => blk: {
                // launchd starts the job's program once more, the lease unchanged.
                if (!w.mayFault()) break :blk false;
                const j = &(c.job orelse break :blk false);
                if (j.unloading or j.launches == 0 or j.launches >= 3) break :blk false;
                w.faults += 1;
                w.launch(ci, j);
                break :blk true;
            },
            .f_unload => blk: {
                // launchd unloads the job by itself: it ends its processes, then forgets it.
                if (!w.mayFault() or w.r().uintLessThan(u8, 3) != 0) break :blk false;
                const j = &(c.job orelse break :blk false);
                if (j.unloading) break :blk false;
                w.faults += 1;
                j.unloading = true;
                break :blk true;
            },
            .launchd_end => blk: {
                const j = c.job orelse break :blk false;
                if (!j.unloading) break :blk false;
                for (&c.procs, 0..) |*p, i| {
                    if (p.alive and p.gen == j.gen) {
                        w.die(ci, i);
                        break :blk true;
                    }
                }
                c.to_h.dropGen(j.gen);
                c.job = null;
                break :blk true;
            },
            .h_read_before => blk: {
                const p = &c.procs[pi];
                if (!p.responsive() or p.step != .read_before) break :blk false;
                p.before = w.readLease(ci);
                switch (p.h.whileWaiting(&p.before)) {
                    .exit, .boot => w.die(ci, pi),
                    .wait => p.step = .take_lock,
                }
                break :blk true;
            },
            .h_take_lock => blk: {
                const p = &c.procs[pi];
                if (!p.responsive() or p.step != .take_lock) break :blk false;
                switch (w.opts.planted) {
                    .helper_never_locks => if (w.faultFree()) {
                        w.die(ci, pi);
                        break :blk true;
                    },
                    else => {},
                }
                if (c.lock_holder != null) {
                    p.step = .read_before;
                    break :blk true;
                }
                c.lock_holder = pi;
                p.step = .read_under;
                break :blk true;
            },
            .h_read_under => blk: {
                const p = &c.procs[pi];
                if (!p.responsive() or p.step != .read_under) break :blk false;
                p.under = w.readLease(ci);
                p.step = .decide;
                break :blk true;
            },
            .h_decide => blk: {
                const p = &c.procs[pi];
                if (!p.responsive() or p.step != .decide) break :blk false;
                const l = switch (w.opts.planted) {
                    .skip_second_lease_read => p.before,
                    else => p.under,
                };
                switch (p.h.underLock(&l)) {
                    .boot => {
                        // BootOnce: the generation is claimed durably, under the lock.
                        const claims = switch (w.opts.planted) {
                            .no_boot_claim => false,
                            else => true,
                        };
                        if (claims and p.gen <= c.boot_mark) {
                            w.die(ci, pi);
                            break :blk true;
                        }
                        c.boot_mark = p.gen;
                        p.step = .holding;
                        p.secrets_view = l;
                    },
                    .exit, .wait => w.die(ci, pi),
                }
                break :blk true;
            },
            .h_boot => blk: {
                const p = &c.procs[pi];
                if (!p.responsive() or p.step != .holding) break :blk false;
                c.boots[p.gen] += 1;
                if (c.boots[p.gen] > 1) w.fail(.a_generation_boots_once, ci, "a generation booted twice");
                p.vm_disk = p.h.leased.disk;
                p.h.didBoot();
                p.step = .booted;
                w.startGv(ci, pi);
                break :blk true;
            },
            .h_status => blk: {
                const p = &c.procs[pi];
                if (!p.responsive() or !p.booted() or c.to_e.len >= queue_cap) break :blk false;
                c.last_status = .{
                    .kind = .status,
                    .computer = c.id,
                    .gen = p.gen,
                    .running = true,
                    .last_effect = p.h.last_effect,
                    .epoch = reportedEpoch(p),
                    .secrets_effect = p.secrets_effect,
                    .port_link = if (p.port != null) p.port_link else 0,
                };
                _ = c.to_e.push(c.last_status.?);
                break :blk true;
            },
            .h_link => blk: {
                // The helper sends a link not taken yet, again until the engine takes it.
                const p = &c.procs[pi];
                if (!p.responsive() or !p.booted() or p.links_len == 0) break :blk false;
                const k = w.r().uintLessThan(usize, p.links_len);
                if (!c.to_e.push(.{ .kind = .link, .computer = c.id, .gen = p.gen, .link = p.links[k] })) break :blk false;
                break :blk true;
            },
            .h_recv, .f_reorder => blk: {
                const p = &c.procs[pi];
                if (!p.responsive()) break :blk false;
                switch (p.step) {
                    .holding, .booted => {},
                    else => break :blk false,
                }
                var i = findMsg(c, p.gen) orelse break :blk false;
                if (a == .f_reorder) {
                    var seen: usize = 0;
                    for (c.to_h.items[0..c.to_h.len]) |m| {
                        if (m.gen == p.gen) seen += 1;
                    }
                    if (seen < 2 or !w.mayFault() or w.r().uintLessThan(u8, 3) != 0) break :blk false;
                    w.faults += 1;
                    var k = w.r().uintLessThan(usize, seen - 1) + 1;
                    for (c.to_h.items[0..c.to_h.len], 0..) |m, j| {
                        if (m.gen != p.gen) continue;
                        if (k == 0) {
                            i = j;
                            break;
                        }
                        k -= 1;
                    }
                }
                const m = c.to_h.take(i);
                w.helperGets(ci, pi, m);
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
                const gen = c.lease.generation;
                const m: Msg = switch (c.phase) {
                    .stopping, .restoring_stop, .giving_up => .{ .kind = .stop, .computer = c.id, .gen = gen, .effect = c.stop_effect },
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
            .e_print => blk: {
                // `launchctl print`: whether launchd still has the job.
                const loaded = c.job != null;
                if (c.view_known and c.view_fresh and loaded == c.view_loaded and !c.bootstrap_failed) break :blk false;
                c.view_prev = c.view_loaded;
                c.view_loaded = loaded;
                c.view_known = true;
                c.view_fresh = true;
                break :blk true;
            },
            .f_stale_print => blk: {
                // A print that answers what was true before.
                if (!w.mayFault() or !c.view_known or c.view_prev == c.view_loaded or w.r().uintLessThan(u8, 3) != 0) break :blk false;
                w.faults += 1;
                c.view_loaded = c.view_prev;
                c.view_fresh = false;
                break :blk true;
            },
            .e_rebootstrap => blk: {
                // A start the lease still wants run, while a fresh print shows no job: the
                // bootstrap failed, or the engine restarted and forgot that it did. The engine
                // asks launchd again; a second start of the generation finds its claim.
                switch (c.phase) {
                    .starting, .restoring_start => {},
                    else => break :blk false,
                }
                if (!c.lease.run or !c.view_known or !c.view_fresh or c.view_loaded or c.fencing() or c.lease_late != null) break :blk false;
                c.bootstrap_failed = false;
                w.bootstrap(ci, c.lease.generation);
                break :blk true;
            },
            .e_late_lease => blk: {
                // With `launch_before_lease`: the lease written after launchd was asked.
                // Only the generation: the policy and secrets written since stay.
                const l = c.lease_late orelse break :blk false;
                w.leaseGeneration(ci, l.gen, l.effect);
                c.lease_late = null;
                break :blk true;
            },
            .e_start_deadline => blk: {
                // A4: a start gives up only on its deadline. A2: the fence is written and flushed
                // before anything else; the record of giving up follows (`e_note_giving`).
                switch (c.phase) {
                    .starting, .restoring_start => {},
                    else => break :blk false,
                }
                if (!c.op_deadline.passed(w.now) or c.fencing() or c.lease_late != null) break :blk false;
                switch (hd.deadline.onDeadline(opOf(c.phase))) {
                    .give_up_start => {},
                    .kill_helper, .kill_gvproxy, .fail_not_observed => unreachable,
                }
                c.lease = c.lease.fenced(c.start_effect);
                w.writeLease(ci);
                break :blk true;
            },
            .e_note_giving => blk: {
                // A start whose fence is flushed is being given up, also after the engine
                // restarted: the fence in the lease carries it.
                switch (c.phase) {
                    .starting, .restoring_start => {},
                    else => break :blk false,
                }
                if (!c.fencing() or c.lease.fence_effect != c.start_effect) break :blk false;
                c.phase = .giving_up;
                c.stop_effect = newEffect(c);
                c.op_deadline.clear();
                c.op_deadline.set(w.now, deadline_span);
                w.send(ci, .{ .kind = .stop, .computer = c.id, .gen = c.lease.generation, .effect = c.stop_effect });
                break :blk true;
            },
            .e_give_up_done => blk: {
                if (c.phase != .giving_up) break :blk false;
                const fencing = switch (w.opts.planted) {
                    .fence_counts_as_dead => false,
                    else => c.fencing(),
                };
                if (!hd.lease.isDead(c.lockFree(), c.lease.run, fencing)) break :blk false;
                // Only a free lock lets the start be recorded as failed.
                w.recordStopped(ci);
                break :blk true;
            },
            .e_stop_fence => blk: {
                // A stop writes and flushes `run = false` before it reads the lock: a helper that
                // waits for the lock then exits on its read of the lease under it.
                switch (c.phase) {
                    .stopping, .restoring_stop => {},
                    else => break :blk false,
                }
                if (c.fencing()) break :blk false;
                c.lease = c.lease.fenced(c.stop_effect);
                w.writeLease(ci);
                if (c.stop_saw_free) {
                    // `stop_checks_lock_first`: the lock was read free before the fence.
                    c.stop_saw_free = false;
                    switch (c.phase) {
                        .stopping => w.recordStopped(ci),
                        else => {},
                    }
                }
                break :blk true;
            },
            .e_stop_done => blk: {
                if (c.phase != .stopping) break :blk false;
                switch (w.opts.planted) {
                    .stop_checks_lock_first => if (!c.fencing()) {
                        if (!c.lockFree() or c.stop_saw_free) break :blk false;
                        c.stop_saw_free = true;
                        break :blk true;
                    },
                    else => {},
                }
                if (!c.fencing()) break :blk false;
                if (!hd.lease.isDead(c.lockFree(), c.lease.run, c.fencing())) break :blk false;
                w.recordStopped(ci);
                break :blk true;
            },
            .e_restore_swap => blk: {
                if (c.phase != .restoring_stop or !c.fencing()) break :blk false;
                if (!hd.lease.isDead(c.lockFree(), c.lease.run, c.fencing())) break :blk false;
                // A7: the old job is booted out and seen gone before the new one is bootstrapped.
                if (!c.view_known) break :blk false;
                if (c.view_loaded) {
                    const j = &(c.job orelse {
                        c.view_loaded = false;
                        break :blk true;
                    });
                    if (j.unloading) break :blk false;
                    j.unloading = true;
                    break :blk true;
                }
                // The swap commits with the restore's effect (rule 5), then the machine starts
                // again under the same fence and waiting rules as a fresh start.
                c.lease.disk = c.stop_effect;
                w.writeLease(ci);
                if (!w.startGeneration(ci)) {
                    w.recordStopped(ci);
                    break :blk true;
                }
                c.phase = .restoring_start;
                break :blk true;
            },
            .e_drop_done => blk: {
                if (c.phase != .dropping) break :blk false;
                // A5: the lock free, and print finds no job: no helper runs or waits.
                switch (w.opts.planted) {
                    .drop_without_bootout => if (!c.lockFree()) break :blk false,
                    else => if (!c.lockFree() or !c.view_known or c.view_loaded) break :blk false,
                }
                c.phase = .dropped;
                c.op_deadline.clear();
                break :blk true;
            },
            .e_bootout => blk: {
                // The engine boots the job out once its helper is proved gone, or for a drop;
                // launchd ends what is left of it later.
                if (!c.view_known or !c.view_loaded) break :blk false;
                switch (c.phase) {
                    .dropping => switch (w.opts.planted) {
                        .drop_without_bootout => break :blk false,
                        else => {},
                    },
                    // A stopped computer's helper is wanted gone: a job left over, a helper that
                    // waits or hangs, is booted out with it.
                    .stopped => {},
                    else => break :blk false,
                }
                const j = &(c.job orelse {
                    // Print was stale: the job is gone already.
                    c.view_loaded = false;
                    break :blk true;
                });
                if (j.unloading) break :blk false;
                j.unloading = true;
                break :blk true;
            },
            .e_kill => blk: {
                switch (c.phase) {
                    .giving_up, .stopping, .restoring_stop, .dropping => {},
                    .stopped, .starting, .running, .restoring_start, .dropped => break :blk false,
                }
                if (!c.op_deadline.passed(w.now) or c.lockFree() or !c.view_known or !c.view_loaded) break :blk false;
                w.killJob(ci);
                // A kill is sent once a deadline: the next waits for the deadline again.
                c.op_deadline.clear();
                c.op_deadline.set(w.now, deadline_span);
                break :blk true;
            },
            .e_policy_dead => blk: {
                const e = c.pending_epoch orelse break :blk false;
                const fencing = switch (w.opts.planted) {
                    .fence_counts_as_dead => false,
                    else => c.fencing(),
                };
                if (!hd.lease.isDead(c.lockFree(), c.lease.run, fencing)) break :blk false;
                w.tell(ci, e, false);
                break :blk true;
            },
            .e_policy_deadline => blk: {
                const e = c.pending_epoch orelse break :blk false;
                if (!c.policy_deadline.passed(w.now)) break :blk false;
                const op: Op = if (c.narrowing) .narrowing else .widening;
                switch (hd.deadline.onDeadline(op)) {
                    .kill_gvproxy => {
                        // GvKill: the engine closes gvproxy's lifeline; its guard ends it, never
                        // the helper, and every connection with it.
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
            .e_heartbeat => blk: {
                // A running computer whose helper said nothing for a deadline is shown as not
                // observed; its helper is never ended for it.
                if (c.phase != .running or !c.heartbeat.passed(w.now)) break :blk false;
                c.not_observed = true;
                c.heartbeat.clear();
                break :blk true;
            },
            .e_secrets_dead => blk: {
                if (c.delete_effect == null and c.secrets_pending == null) break :blk false;
                if (!hd.lease.isDead(c.lockFree(), c.lease.run, c.fencing())) break :blk false;
                w.secretsTold(ci);
                break :blk true;
            },
            .e_gone => blk: {
                // A computer that stopped by itself: its helper went silent past its heartbeat,
                // and the lock the engine then reads is free.
                if (c.phase != .running or !c.lockFree()) break :blk false;
                if (c.heartbeat.at_ns != null and !c.heartbeat.passed(w.now)) break :blk false;
                w.recordStopped(ci);
                break :blk true;
            },
            .h_gv_restart => blk: {
                const p = &c.procs[pi];
                if (!p.responsive() or !p.booted() or p.gv != null) break :blk false;
                w.startGv(ci, pi);
                break :blk true;
            },
            .gv_apply => blk: {
                const p = &c.procs[pi];
                if (!p.booted()) break :blk false;
                const gv = &(p.gv orelse break :blk false);
                if (gv.policy.epoch >= p.h.applied.epoch) break :blk false;
                // Across closed and sealed, gvproxy starts again (`Supervisor.applyPolicy`).
                const in_place = switch (w.opts.planted) {
                    .no_gvproxy_restart_on_sealed_flip => true,
                    else => false,
                };
                if (!in_place and hd.gvproxy.restartsGvproxy(gv.started_mode, p.h.applied.mode)) break :blk false;
                gv.policy = p.h.applied;
                p.gv = gv.*;
                break :blk true;
            },
            .gv_confirm => blk: {
                const p = &c.procs[pi];
                if (!p.booted() or p.confirms_len >= p.confirms.len) break :blk false;
                const gv = &(p.gv orelse break :blk false);
                if (gv.confirmed) |e| {
                    if (e >= gv.policy.epoch) break :blk false;
                }
                p.confirms[p.confirms_len] = .{ .socket = gv.socket, .epoch = gv.policy.epoch };
                p.confirms_len += 1;
                gv.confirmed = gv.policy.epoch;
                p.gv = gv.*;
                break :blk true;
            },
            .h_gv_confirm => blk: {
                const p = &c.procs[pi];
                if (!p.responsive() or !p.booted() or p.confirms_len == 0) break :blk false;
                const k = p.confirms[0];
                std.mem.copyForwards(Confirm, p.confirms[0 .. p.confirms_len - 1], p.confirms[1..p.confirms_len]);
                p.confirms_len -= 1;
                const socket = switch (w.opts.planted) {
                    .confirm_ignores_socket => p.belief.socket,
                    else => k.socket,
                };
                _ = p.belief.confirm(socket, k.epoch);
                break :blk true;
            },
            .b_fwd => blk: {
                const p = &c.procs[pi];
                if (!p.responsive() or !p.booted() or p.requests_len == 0) break :blk false;
                const id = p.requests[0];
                removeRequest(p, id);
                const k = p.conns.find(id) orelse break :blk true;
                const host = k.hostName();
                const gv_allows = if (p.gv) |gv| gvAllows(&gv) else false;
                const refuse_all = switch (w.opts.planted) {
                    .boundary_refuses_all => w.faultFree(),
                    else => false,
                };
                if (!refuse_all and gv_allows and p.conns.mayForward(&p.h.applied, id)) {
                    // NoPostRevocationTraffic: a request goes out only by a policy no older than
                    // the last one you were told of, or one that told policy allows too.
                    const told = &c.policies[c.told_epoch];
                    if (p.h.applied.epoch < c.told_epoch and !told.allows(host)) w.fail(.no_request_after_a_narrowing_is_told, ci, "a request forwarded to a host a told policy refuses");
                    // HSwap: the placeholder of a secret the helper's lease attaches is swapped
                    // for its value; never one whose delete was told.
                    const ri: usize = @intCast(id % refs.len);
                    if (p.vault.get(&p.secrets_view, refs[ri])) |value| {
                        if (c.deleted_told[ri]) w.fail(.no_unauthorized_secret_swap, ci, "a value swapped in for a secret whose delete was told");
                        const want = valueOf(refs[ri]);
                        if (!std.mem.eql(u8, value, &want)) w.fail(.no_unauthorized_secret_swap, ci, "a value swapped in that is not the secret's");
                    }
                    c.forwarded += 1;
                } else {
                    _ = p.conns.close(id);
                }
                break :blk true;
            },
            .h_load => blk: {
                const p = &c.procs[pi];
                if (!p.responsive() or !p.booted()) break :blk false;
                const ref = refs[@intCast(w.r().uintLessThan(usize, refs.len))];
                if (p.vault.holds(ref)) break :blk false;
                const value = valueOf(ref);
                p.vault.put(&p.secrets_view, ref, &value, hd.secrets.digestOf(&value)) catch break :blk false;
                break :blk true;
            },
            .timer => blk: {
                var next: ?u64 = null;
                for ([_]Deadline{ c.op_deadline, c.policy_deadline, c.control_deadline, c.heartbeat }) |d| {
                    const at = d.at_ns orelse continue;
                    if (at <= w.now) continue;
                    if (next == null or at < next.?) next = at;
                }
                const at = next orelse break :blk false;
                // A deadline that passes while a helper of the computer answers, or launchd is
                // about to start one, is a fault: the helper or launchd was slow. One that passes
                // with none left, or with a hung one, is the world's course.
                if (c.anyResponsive() or c.launchPending()) {
                    if (!w.mayFault() or w.r().uintLessThan(u8, 8) != 0) break :blk false;
                    w.faults += 1;
                }
                w.now = at;
                break :blk true;
            },
            .f_h_crash => blk: {
                if (!w.mayFault() or !c.procs[pi].alive) break :blk false;
                w.faults += 1;
                w.die(ci, pi);
                break :blk true;
            },
            .f_guest_exit => blk: {
                if (!w.mayFault()) break :blk false;
                for (&c.procs, 0..) |*p, k| {
                    if (!p.booted()) continue;
                    w.faults += 1;
                    w.die(ci, k);
                    break :blk true;
                }
                break :blk false;
            },
            .f_hang => blk: {
                const p = &c.procs[pi];
                if (!w.mayFault() or !p.responsive()) break :blk false;
                w.faults += 1;
                p.hung = true;
                break :blk true;
            },
            .f_gv_crash => blk: {
                const p = &c.procs[pi];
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
                const m = other.last_status orelse break :blk false;
                if (c.to_e.len >= queue_cap) break :blk false;
                w.faults += 1;
                _ = c.to_e.push(m);
                break :blk true;
            },
            .f_pid_reuse => blk: {
                // A dead helper's pid is given to another program.
                const p = &c.procs[pi];
                if (!w.mayFault() or !p.used or p.alive or w.foreign_len >= w.foreign.len) break :blk false;
                for (w.foreign[0..w.foreign_len]) |f| {
                    if (f == p.pid) break :blk false;
                }
                w.faults += 1;
                w.foreign[w.foreign_len] = p.pid;
                w.foreign_len += 1;
                break :blk true;
            },
            // Counted by `bootstrap`, where it happens.
            .f_bootstrap_fails => false,
            .f_engine_crash => blk: {
                // The engine ends and starts again. Rarer than the faults it would starve.
                if (!w.mayFault() or w.r().uintLessThan(u8, 8) != 0) break :blk false;
                w.faults += 1;
                w.crashEngine();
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

    /// The engine ends and starts again: its sockets and timers are new, and its record and the
    /// lease are what it knows.
    fn crashEngine(w: *World) void {
        for (&w.comps) |*x| {
            x.to_h.len = 0;
            x.to_e.len = 0;
            for ([_]*Deadline{ &x.op_deadline, &x.policy_deadline, &x.control_deadline, &x.heartbeat }) |d| {
                if (d.at_ns != null) {
                    d.clear();
                    d.set(w.now, deadline_span);
                }
            }
            x.stop_saw_free = false;
            // What the engine held in memory alone is gone: what launchd holds, a
            // bootstrap's failure, what the helper said it applies, a control under way.
            // What is under way is rebuilt from the record and the lease.
            x.view_known = false;
            x.bootstrap_failed = false;
            x.acked_epoch = x.told_epoch;
            x.control = null;
            x.control_deadline.clear();
            x.narrowing = false;
            x.pending_epoch = null;
            x.policy_deadline.clear();
            if (x.lease.policy.epoch > x.told_epoch) {
                x.pending_epoch = x.lease.policy.epoch;
                var e = x.acked_epoch;
                while (e < x.lease.policy.epoch) : (e += 1) {
                    if (x.policies[e].widerThan(&x.lease.policy)) x.narrowing = true;
                }
                x.policy_deadline.set(w.now, deadline_span);
            }
        }
    }

    /// launchd starts the job's program: a new helper of the job's generation.
    fn launch(w: *World, ci: usize, j: *Job) void {
        const c = &w.comps[ci];
        j.launches += 1;
        for (&c.procs) |*p| {
            if (p.used) continue;
            p.* = blankProc(c.id);
            p.used = true;
            p.alive = true;
            p.gen = j.gen;
            p.h = .init(c.id, j.gen);
            p.pid = w.next_pid;
            w.next_pid += 1;
            return;
        }
        // No room for another process: the history has had enough of them.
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
        w.send(ci, .{ .kind = .policy, .computer = c.id, .gen = c.lease.generation, .epoch = p.epoch });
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

    fn helperGets(w: *World, ci: usize, i: usize, m: Msg) void {
        const c = &w.comps[ci];
        const p = &c.procs[i];
        switch (m.kind) {
            .stop => if (p.h.takes(m.effect)) w.die(ci, i),
            .control => _ = p.h.takes(m.effect),
            .policy => {
                // The helper reads the policy from its lease file: the newest the engine wrote.
                if (w.readLease(ci).policy.epoch >= m.epoch) w.applyPolicy(ci, i);
            },
            .secrets => {
                p.secrets_view = w.readLease(ci);
                _ = p.vault.retain(&p.secrets_view);
                p.secrets_effect = @max(p.secrets_effect, m.effect);
            },
            .open_port => {
                if (!p.booted()) return;
                switch (p.asks.on(m.effect, p.port != null)) {
                    .ignore => return,
                    .ack => {
                        _ = c.to_e.push(.{ .kind = .port_bound, .computer = c.id, .gen = p.gen, .effect = m.effect });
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
                var port: Port = .{ .port = callback_port, .computer = c.id, .run = p.gen, .path = callback_path, .state = stateOf(c.id, m.effect) };
                if (port.bound(v4, v6)) {
                    p.asks.didBind(m.effect);
                    p.port = port;
                    p.port_link = m.effect;
                    w.port_owner = .{ .c = ci, .i = i };
                    _ = c.to_e.push(.{ .kind = .port_bound, .computer = c.id, .gen = p.gen, .effect = m.effect });
                } else {
                    _ = c.to_e.push(.{ .kind = .port_failed, .computer = c.id, .gen = p.gen, .effect = m.effect });
                }
            },
            .close_port => {
                p.closed_link = @max(p.closed_link, m.effect);
                if (p.port_link != m.effect) return;
                if (p.port) |*port| {
                    port.close();
                    p.port = null;
                    if (w.port_owner) |o| {
                        if (o.c == ci and o.i == i) w.port_owner = null;
                    }
                }
            },
            .link_ack => {
                // The engine wrote the link: the helper lets go of it, and only then.
                var k: usize = 0;
                while (k < p.links_len) {
                    if (p.links[k] == m.link) {
                        if (c.links_written & (@as(u64, 1) << @intCast(m.link)) == 0) w.fail(.no_link_dropped, ci, "a link let go before the engine wrote it");
                        p.links[k] = p.links[p.links_len - 1];
                        p.links_len -= 1;
                    } else k += 1;
                }
            },
            .status, .port_bound, .port_failed, .link => {},
        }
    }

    fn engineGets(w: *World, ci: usize, m: Msg) void {
        const c = &w.comps[ci];
        // A message is of this computer and of the leased generation, or changes nothing.
        switch (w.opts.planted) {
            .misrouted_status_applied => {},
            else => if (m.computer != c.id) return,
        }
        if (m.computer != c.id) {
            w.fail(.status_is_of_this_computer, ci, "a status of another computer applied");
            return;
        }
        if (m.gen != c.lease.generation) return;
        switch (m.kind) {
            .status => {
                switch (c.phase) {
                    .starting, .restoring_start => if (m.running and !c.fencing()) {
                        c.phase = .running;
                        c.op_deadline.clear();
                    },
                    else => {},
                }
                if (c.phase == .running) {
                    c.not_observed = false;
                    c.heartbeat.clear();
                    c.heartbeat.set(w.now, deadline_span);
                }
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
            .link => {
                // The engine writes the link it was given, then tells the helper it took it.
                const write = switch (w.opts.planted) {
                    .links_written_only_after_fault => !w.faultFree(),
                    else => true,
                };
                if (!write) return;
                c.links_written |= @as(u64, 1) << @intCast(m.link);
                w.send(ci, .{ .kind = .link_ack, .computer = c.id, .gen = m.gen, .link = m.link });
            },
            .port_failed, .stop, .policy, .control, .secrets, .open_port, .close_port, .link_ack => {},
        }
    }

    // ------------------------------------------------------------------ the laws

    fn checkSafety(w: *World) void {
        for (&w.comps, 0..) |*c, ci| {
            var holders: usize = 0;
            // Helpers that decided to boot: a helper that takes the lock only to read the lease
            // under it and exit is no live helper.
            var deciders: usize = 0;
            var booted: usize = 0;
            var gvs: usize = 0;
            for (&c.procs, 0..) |*p, i| {
                if (!p.alive) continue;
                if (p.h.computer != c.id) w.fail(.status_is_of_this_computer, ci, "a helper of another computer's id");
                if (p.holdsLock()) {
                    holders += 1;
                    if (c.lock_holder == null or c.lock_holder.? != i) w.fail(.one_helper_holds_a_computer, ci, "a helper runs without the lock");
                }
                switch (p.step) {
                    .holding, .booted => deciders += 1,
                    else => {},
                }
                if (p.booted()) {
                    booted += 1;
                    // NoSplitBrain, LeaseNamesLive: the leased generation, under `run` or under the
                    // fence of an operation that still waits for the lock.
                    const leased = p.gen == c.lease.generation and (c.lease.run or c.fencing());
                    if (!leased) w.fail(.only_the_leased_helper_runs, ci, "a booted helper the lease does not name");
                    if (p.vm_disk != c.lease.disk) w.fail(.no_helper_runs_a_replaced_disk, ci, "a helper runs a disk a restore replaced");
                    // NoModeRegress: what runs is never older than what you were told.
                    if (!c.told_by_kill and p.h.applied.epoch < c.told_epoch) w.fail(.applied_mode_never_goes_back, ci, "a helper applies a policy older than one told");
                }
                if (p.gv) |gv| {
                    gvs += 1;
                    if (!p.booted()) w.fail(.one_network_stack_per_computer, ci, "gvproxy runs without its helper");
                    // gvproxy's arguments tell `-closed` from `-sealed`: the mode it runs never
                    // crosses the two without a start.
                    const started_closed = switch (gv.started_mode) {
                        .closed => true,
                        .limited, .open => false,
                    };
                    const runs_closed = switch (gv.policy.mode) {
                        .closed => true,
                        .limited, .open => false,
                    };
                    if (started_closed != runs_closed) w.fail(.one_network_stack_per_computer, ci, "gvproxy crossed closed and sealed without starting again");
                    // KillHolds: once a deadline killed gvproxy for epoch k, it never runs older.
                    if (gv.policy.epoch < c.kill_floor) w.fail(.gvproxy_restarts_no_wider_than_the_lease, ci, "gvproxy runs a policy older than the one its kill was for");
                    // GvBeliefSound: the helper believes only what the gvproxy running now
                    // confirmed.
                    if (p.belief.epoch) |e| {
                        const own = if (gv.confirmed) |x| x >= e else false;
                        if (p.belief.socket != gv.socket or !own) w.fail(.one_network_stack_per_computer, ci, "the helper believes an epoch its gvproxy did not confirm");
                    }
                    var k: usize = 0;
                    while (k < p.conns.len) : (k += 1) {
                        const host = p.conns.items[k].hostName();
                        if (!gvAllows(&gv) or !p.h.applied.allows(host)) w.fail(.no_connection_outlives_its_policy, ci, "a connection its policy no longer allows");
                    }
                    // What the boundary decides by is never behind what gvproxy was started with.
                    if (p.h.applied.epoch < gv.policy.epoch and p.conns.len > 0) w.fail(.no_connection_outlives_its_policy, ci, "connections decided by a policy older than gvproxy's");
                } else if (p.conns.len > 0) w.fail(.no_connection_outlives_its_policy, ci, "a connection outlives its gvproxy");
                if (p.port) |port| {
                    if (port.listening() and (port.computer != c.id or port.run != p.gen)) w.fail(.ports_belong_to_the_guest_that_asked, ci, "a port listens for another run");
                }
                for (refs, 0..) |ref, ri| {
                    if (!p.vault.holds(ref)) continue;
                    if (c.deleted_told[ri]) w.fail(.a_deleted_secret_is_wiped, ci, "a helper holds a secret whose delete was told");
                }
            }
            if (holders > 1) w.fail(.one_helper_holds_a_computer, ci, "two helpers hold one computer");
            if (booted > 1) w.fail(.one_helper_holds_a_computer, ci, "two machines of one computer run");
            if (gvs > 1) w.fail(.one_network_stack_per_computer, ci, "two gvproxy for one computer");
            switch (c.phase) {
                .stopped, .dropped => {
                    if (booted > 0 or deciders > 0) w.fail(.recorded_stopped_is_dead, ci, "a computer recorded stopped has a live helper");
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
            // NoLinkDropped: every link asked is written, held by a helper, or lost with one that
            // ended.
            var held: u64 = 0;
            for (c.procs) |p| held += p.links_len;
            const written: u64 = @popCount(c.links_written);
            if (written + held + c.links_lost < c.links_asked) w.fail(.no_link_dropped, ci, "a link neither written nor held");
        }
        if (w.comps[0].id == w.comps[1].id) w.fail(.status_is_of_this_computer, 0, "two computers share an id");
    }

    fn hungLive(w: *World, ci: usize) bool {
        const p = w.liveProc(ci) orelse return false;
        return p.hung;
    }

    /// Whether computer `ci` agrees with what runs: no operation under way, and a running
    /// computer has its one machine, or is shown as not observed.
    fn agrees(w: *World, ci: usize) bool {
        const c = &w.comps[ci];
        if (c.control != null) return false;
        return switch (c.phase) {
            .stopped, .dropped => !c.anyAlive() and !c.launchPending(),
            .running => blk: {
                if (c.not_observed) break :blk true;
                const p = w.liveProc(ci) orelse break :blk false;
                break :blk p.gen == c.lease.generation and !p.hung;
            },
            .starting, .giving_up, .stopping, .restoring_stop, .restoring_start, .dropping => false,
        };
    }

    fn policyConverged(w: *World, ci: usize) bool {
        const c = &w.comps[ci];
        const e = c.lease.policy.epoch;
        if (w.hungLive(ci) and c.not_observed) return true;
        if (c.pending_epoch != null or c.told_epoch != e) return false;
        const p = w.liveProc(ci) orelse return true;
        if (p.h.applied.epoch != e or c.acked_epoch != e) return false;
        const gv = p.gv orelse return false;
        return gv.policy.epoch == e and p.belief.applies(e);
    }

    fn secretsConverged(w: *World, ci: usize) bool {
        const c = &w.comps[ci];
        if (w.hungLive(ci) and c.not_observed) return true;
        if (c.delete_effect != null or c.secrets_pending != null) return false;
        for (c.procs) |p| {
            if (!p.alive) continue;
            for (refs) |ref| {
                if (p.vault.holds(ref) and !c.lease.attaches(ref)) return false;
            }
        }
        return true;
    }

    fn linksConverged(w: *World, ci: usize) bool {
        const c = &w.comps[ci];
        for (c.procs) |p| {
            if (p.responsive() and p.links_len > 0) return false;
        }
        return true;
    }

    // ------------------------------------------------------------------ running

    const all_actions = std.enums.values(Action);

    /// One step: an enabled action of the allowed classes, picked uniformly at random by
    /// rejection, then by a scan when rejection found none; false when none is enabled.
    fn stepOnce(w: *World, inputs: bool, faults: bool) bool {
        const n = all_actions.len * computers * procs_max;
        w.fault_step = faults and w.r().uintLessThan(u8, 20) == 0;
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
            // Inputs are paced, so that computers run between them.
            .input => if (!inputs or w.r().uintLessThan(u8, 6) != 0) return false,
            .fault => if (!faults) return false,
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
            if (!w.agrees(ci) or !w.policyConverged(ci) or !w.secretsConverged(ci) or !w.linksConverged(ci)) return false;
        }
        return true;
    }

    fn settle(w: *World) void {
        if (w.settleUntil(settle_bound, allAgree)) return;
        for (0..computers) |ci| {
            if (!w.agrees(ci)) return w.fail(.wanted_and_seen_agree, ci, "no agreement within the settle's steps");
            if (!w.policyConverged(ci)) return w.fail(.policy_converges, ci, "the policy did not converge within the settle's steps");
            if (!w.secretsConverged(ci)) return w.fail(.secrets_delete_converges, ci, "a deleted secret not wiped within the settle's steps");
            if (!w.linksConverged(ci)) return w.fail(.a_link_is_written, ci, "a link not written within the settle's steps");
        }
    }

    /// The probes of a fault-free history, each within `probe_bound` steps.
    fn probe(w: *World) void {
        for (0..computers) |ci| {
            if (w.violation != null) return;
            const c = &w.comps[ci];
            // A start with no fault runs, once launchd holds no job of the computer.
            const Gone = struct {
                var ci_: usize = 0;
                fn done(x: *World) bool {
                    return x.comps[ci_].view_known and !x.comps[ci_].view_loaded;
                }
            };
            Gone.ci_ = ci;
            if (c.phase == .stopped) {
                _ = w.run(.e_bootout, ci, 0);
                _ = w.settleUntil(probe_bound, Gone.done);
            }
            if (c.phase == .stopped and c.gen_next <= gens_max and c.view_known and !c.view_loaded) {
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
            // A link the guest asks for is written.
            var pi: usize = 0;
            for (c.procs, 0..) |q, k| {
                if (q.booted()) pi = k;
            }
            const asked = c.links_asked;
            if (w.run(.g_link, ci, pi)) {
                const Written = struct {
                    var ci_: usize = 0;
                    var link_: u64 = 0;
                    fn done(x: *World) bool {
                        return x.comps[ci_].links_written & (@as(u64, 1) << @intCast(link_)) != 0;
                    }
                };
                Written.ci_ = ci;
                Written.link_ = asked;
                if (!w.settleUntil(probe_bound, Written.done) and w.violation == null) return w.fail(.a_link_is_written, ci, "a link asked with no fault was not written");
                if (w.violation != null) return;
            }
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
            if (c.lease.attaches(refs[0])) continue;
            _ = w.run(.u_attach, ci, 0);
            _ = w.settleUntil(probe_bound, allAgree);
            if (w.violation != null) return;
            var tries: usize = 0;
            while (tries < 16) : (tries += 1) {
                const lp = w.liveProc(ci) orelse break;
                if (lp.vault.holds(refs[0])) break;
                for (c.procs, 0..) |q, k| {
                    if (q.booted()) _ = w.run(.h_load, ci, k);
                }
            }
            _ = w.run(.u_detach, ci, 0);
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

/// A history's fault budget, from its seed: 0 to 5, so a sixth of the histories have none and
/// are probed.
pub fn faultsOf(seed: u64) u32 {
    return @intCast(seed % 6);
}

/// Prints what computer `ci` holds: for a report of a broken law.
pub fn dump(w: *const World, ci: usize) void {
    const c = &w.comps[ci];
    std.debug.print("  computer {d}: phase {s}, lease gen {d} run {} fence {d} epoch {d}, job {?d} print {}, lock {?d}, boot mark {d}, now {d}\n", .{ ci, @tagName(c.phase), c.lease.generation, c.lease.run, c.lease.fence_effect, c.lease.policy.epoch, if (c.job) |j| j.gen else null, c.view_loaded, c.lock_holder, c.boot_mark, w.now });
    std.debug.print("    deadlines: op {?d} policy {?d} control {?d} heartbeat {?d}; pending {?d} told {d} acked {d} control {?d} not_observed {} link {s} delete {?d} secrets {?d} links asked {d} written {d} lost {d}\n", .{ c.op_deadline.at_ns, c.policy_deadline.at_ns, c.control_deadline.at_ns, c.heartbeat.at_ns, c.pending_epoch, c.told_epoch, c.acked_epoch, c.control, c.not_observed, @tagName(c.link), c.delete_effect, c.secrets_pending, c.links_asked, @popCount(c.links_written), c.links_lost });
    for (c.procs, 0..) |p, i| {
        if (!p.used) continue;
        std.debug.print("    proc {d} gen {d}: alive {} hung {} step {s} applied {d} last_effect {d} gv {?d} belief {?d} conns {d} links {d}\n", .{ i, p.gen, p.alive, p.hung, @tagName(p.step), p.h.applied.epoch, p.h.last_effect, if (p.gv) |gv| gv.policy.epoch else null, p.belief.epoch, p.conns.len, p.links_len });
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
    std.debug.print("\n", .{});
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

/// Seeds and steps the search for each planted fault uses.
pub const planted_seeds: u64 = 600;
pub const planted_steps: usize = 400;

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
        if (fired.get(a) == 0 and !plantedOnly(a)) {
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
            explain(caught.seed, planted_steps, p);
            std.process.exit(1);
        }
        std.debug.print("helper-sim: planted fault {s} caught by {s} (seed {d}, step {d})\n", .{ @tagName(p), @tagName(caught.law), caught.seed, caught.step });
    }
}

const testing = std.testing;
const fixed_seeds = 150;

test "fixed seeds: every law holds, every action fires" {
    var fired: std.EnumArray(Action, u64) = .initFill(0);
    var seed: u64 = 1;
    while (seed <= fixed_seeds) : (seed += 1) {
        if (runSeed(seed, 400, .none, &fired)) |v| {
            _ = v;
            explain(seed, 400, .none);
            return error.TestUnexpectedResult;
        }
    }
    for (std.enums.values(Action)) |a| {
        if (fired.get(a) == 0 and !plantedOnly(a)) {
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

test "a start whose bootstrap failed recovers after the engine restarts" {
    var ran: usize = 0;
    var seed: u64 = 1;
    while (seed <= 20) : (seed += 1) {
        const w = try std.testing.allocator.create(World);
        defer std.testing.allocator.destroy(w);
        w.init(.{ .seed = seed, .faults_max = 0 });
        w.calm = true;
        try testing.expect(w.run(.u_start, 0, 0));
        // The bootstrap failed, the job not loaded (ELaunchA); then the engine restarted, which
        // forgets that it failed.
        const c = &w.comps[0];
        c.job = null;
        c.bootstrap_failed = true;
        c.view_loaded = false;
        w.crashEngine();
        const Running = struct {
            fn done(x: *World) bool {
                return x.comps[0].phase == .running;
            }
        };
        _ = w.settleUntil(probe_bound, Running.done);
        if (w.violation) |v| {
            std.debug.print("seed {d}: {s}: {s}\n", .{ seed, @tagName(v.law), v.what });
            return error.TestUnexpectedResult;
        }
        // Never stranded: it runs, or its deadline gave the start up cleanly (A4).
        switch (c.phase) {
            .running => ran += 1,
            .stopped => {},
            else => return error.TestUnexpectedResult,
        }
    }
    // The lease still wants the generation and print shows no job: the engine bootstraps
    // again, and the start runs before its deadline in some histories.
    try testing.expect(ran > 0);
}

test "after a failed bootstrap the engine asks launchd again only on a fresh print" {
    const w = try std.testing.allocator.create(World);
    defer std.testing.allocator.destroy(w);
    w.init(.{ .seed = 3, .faults_max = 0 });
    w.calm = true;
    try testing.expect(w.run(.u_start, 0, 0));
    // The bootstrap returned an error, yet launchd loaded the job (ELaunchB).
    const c = &w.comps[0];
    c.bootstrap_failed = true;
    c.view_loaded = false;
    w.bootstrapFailed(0);
    try testing.expect(!w.run(.e_rebootstrap, 0, 0));
    // A print answering what was true before the bootstrap is no fresh look either.
    c.view_prev = false;
    c.view_known = true;
    c.view_fresh = false;
    try testing.expect(!w.run(.e_rebootstrap, 0, 0));
    // A fresh print finds the job loaded: nothing to bootstrap.
    try testing.expect(w.run(.e_print, 0, 0));
    try testing.expect(c.view_loaded);
    try testing.expect(!w.run(.e_rebootstrap, 0, 0));
}
