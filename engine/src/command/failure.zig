//! Every way a `silo` command ends without doing what it was asked, each with its name, its exit
//! code and a sentence that says what happened. A name is the protocol's when the protocol has
//! one: the engine's refusals keep theirs, and so do the client's failures the protocol names.

const std = @import("std");
const engine = @import("engine");
const client_mod = @import("client");
const parse = @import("parse.zig");
const table = @import("table.zig");

const api = engine.api;
const Exit = table.Exit;

pub const Failure = union(enum) {
    /// The engine refused, with its named error.
    refused: api.ErrorCode,
    engine_unreachable,
    version_unsupported,
    unauthenticated,
    outcome_unknown,
    protocol_violation,
    /// The engine was rebuilt with a new history while the command ran: nothing of it is read or
    /// carried out there, where the same ids may name other rows.
    history_changed,
    socket_path_too_long,
    out_of_memory,
    /// No `--data`, no `$SILO_DATA`, no `$HOME`, and on Linux no `$XDG_DATA_HOME`.
    no_data_dir,
    /// The default data directory's path is longer than a path holds.
    data_dir_too_long,
    /// The command line is wrong; or it is right and gives a text the engine's validation
    /// refuses whatever its state, which is refused by the engine's name before it is sent.
    usage: parse.Usage,
    secret_value_empty,
    secret_value_too_long,
    /// More than one line was typed or pasted at the prompt.
    secret_value_lines,
    /// `secrets add` asks for the value at a prompt, and standard input is not a terminal.
    not_a_terminal,
    read_failed,
    /// What the command prints could not be written: its standard output or error. The engine's
    /// own `write_failed` is a refusal, another name.
    output_failed,
    /// The clock could not be read, to know when `engine follow` stops.
    clock_failed,
    /// `record verify` found a damaged line.
    check_failed,
    /// The process could not be kept from writing a core file, which would hold what it reads:
    /// a secret's value. It does nothing then.
    core_dumps_on,
};

/// The failure of each way the client fails, by the protocol's name when it has one.
pub fn fromClient(err: client_mod.Error) Failure {
    return switch (err) {
        error.EngineUnreachable => .engine_unreachable,
        error.VersionUnsupported => .version_unsupported,
        error.Unauthenticated => .unauthenticated,
        error.OutcomeUnknown => .outcome_unknown,
        error.ProtocolViolation => .protocol_violation,
        error.SocketPathTooLong => .socket_path_too_long,
        error.OutOfMemory => .out_of_memory,
        error.HistoryChanged => .history_changed,
    };
}

/// The name a program reads: the error's in `--json`, and the manifest's.
pub fn nameOf(f: Failure) []const u8 {
    return switch (f) {
        .refused => |code| @tagName(code),
        .usage => |*u| if (u.refusal()) |code| @tagName(code) else "usage",
        .engine_unreachable, .version_unsupported, .unauthenticated, .outcome_unknown, .protocol_violation, .history_changed => @tagName(f),
        .socket_path_too_long, .out_of_memory, .no_data_dir, .data_dir_too_long, .secret_value_empty => @tagName(f),
        .secret_value_too_long, .secret_value_lines, .not_a_terminal, .read_failed, .output_failed, .clock_failed, .check_failed, .core_dumps_on => @tagName(f),
    };
}

/// The exit code of a refusal, by its name: a refusal that says the call never reached the
/// engine, or that its outcome is unknown, is not one the engine made.
pub fn exitOfCode(code: api.ErrorCode) Exit {
    return switch (code) {
        .engine_unreachable => .engine_unreachable,
        .version_unsupported, .unauthenticated, .outcome_unknown => .failed,
        .invalid_input, .session_evicted, .number_too_low, .content_differs, .source_full, .table_full => .refused,
        .record_behind, .not_allowed, .disk_too_small, .unknown_computer, .invalid_state => .refused,
        .operation_under_way, .computer_running, .invalid_host, .duplicate_secret_name => .refused,
        .empty_hosts, .unknown_secret, .unknown_checkpoint, .unknown_link, .port_busy, .expired, .unknown_port => .refused,
        .not_supported_in_mvp, .unknown_receipt, .write_failed, .state_damaged, .log_damaged, .driver_failed => .refused,
    };
}

pub fn exitOf(f: Failure) Exit {
    return switch (f) {
        .refused => |code| exitOfCode(code),
        .usage => |*u| if (u.refusal()) |code| exitOfCode(code) else .failed,
        .engine_unreachable => .engine_unreachable,
        .check_failed => .refused,
        .version_unsupported, .unauthenticated, .outcome_unknown, .protocol_violation, .history_changed, .socket_path_too_long => .failed,
        .out_of_memory, .no_data_dir, .data_dir_too_long, .secret_value_empty, .secret_value_too_long => .failed,
        .secret_value_lines, .not_a_terminal, .read_failed, .output_failed, .clock_failed, .core_dumps_on => .failed,
    };
}

/// What a refusal of the engine means, in a sentence.
pub fn aboutCode(code: api.ErrorCode) []const u8 {
    return switch (code) {
        .engine_unreachable => "No engine answers on the data directory's socket.",
        .version_unsupported => "The engine speaks no protocol version this command speaks.",
        .unauthenticated => "The call is not authenticated.",
        .invalid_input => "The engine does not take the call's input as it is.",
        .session_evicted => "The engine no longer holds this command's session, or the call named a history the engine is no longer in.",
        .number_too_low => "The call's number is older than the engine keeps.",
        .content_differs => "A call was sent before with this number and other content.",
        .source_full => "The answer is larger than the engine sends.",
        .table_full => "A table of the engine is full.",
        .record_behind => "The record has not caught up with the engine yet.",
        .outcome_unknown => "The call was sent, and whether it was carried out is unknown. Look before you send it again.",
        .not_allowed => "The engine does not allow this: a call from inside a computer, or an export inside the engine's data, through a link, or over a directory that holds more than an earlier bundle.",
        .disk_too_small => "The disk has too little room for this.",
        .unknown_computer => "No computer has this id.",
        .invalid_state => "The computer is not in a state this action applies to.",
        .operation_under_way => "An operation is already under way on this computer.",
        .computer_running => "The computer is running: stop it first.",
        .invalid_host => "This is not a host the engine takes.",
        .duplicate_secret_name => "A secret already has this name.",
        .empty_hosts => "A secret needs at least one host.",
        .unknown_secret => "No secret has this id.",
        .unknown_checkpoint => "No checkpoint has this id where it is named: the checkpoint a receipt ends at is the computer's own, and the one it starts from is the computer's or one of a computer it was forked from, at or before the checkpoint of the fork.",
        .unknown_link => "No link waits with this id.",
        .port_busy => "The port is already in use.",
        .expired => "The link waited too long and has expired.",
        .unknown_port => "No port has this id.",
        .not_supported_in_mvp => "This is not available yet.",
        .unknown_receipt => "No receipt has this id.",
        .write_failed => "The engine could not write it.",
        .state_damaged => "The engine's saved state is damaged.",
        .log_damaged => "The engine's log is damaged.",
        .driver_failed => "A driver could not do what was asked.",
    };
}

/// What a failure means, in a sentence. A usage error's sentence is the parser's to give.
pub fn about(f: Failure) []const u8 {
    return switch (f) {
        .refused => |code| aboutCode(code),
        .engine_unreachable => "No engine answers on the data directory's socket. Start silo-engine, or give --data.",
        .version_unsupported => "The engine speaks no protocol version this command speaks.",
        .unauthenticated => "The socket's other end is not an engine of your user: nothing was sent to it.",
        .outcome_unknown => "The call was sent and the engine went away before it answered: it may or may not have been carried out. Look before you send it again.",
        .protocol_violation => "The engine sent something protocol 2 does not allow.",
        .history_changed => "The engine was rebuilt with a new history while the command ran: nothing was read or carried out there. Run the command again.",
        .socket_path_too_long => "The data directory's path is too long for its socket.",
        .out_of_memory => "The command ran out of memory.",
        .no_data_dir => "No data directory: give --data, or set SILO_DATA or HOME, or XDG_DATA_HOME on Linux.",
        .data_dir_too_long => "The default data directory's path is too long: give --data.",
        .usage => "The command line is wrong.",
        .secret_value_empty => "The secret's value is empty.",
        .secret_value_too_long => "The secret's value is longer than 4096 bytes.",
        .secret_value_lines => "A value is one line: one of more lines is read with --value-stdin or --value-fd, not typed or pasted at the prompt.",
        .not_a_terminal => "Standard input is not a terminal to type the value at: give --value-stdin to read it from standard input, or --value-fd.",
        .read_failed => "The secret's value could not be read.",
        .output_failed => "The command's output could not be written.",
        .clock_failed => "The clock could not be read.",
        .check_failed => "A line of the record is damaged: it does not hold together with the line before it. first_bad_seq is its number.",
        .core_dumps_on => "Core files could not be turned off, and a core file would hold what the command reads: nothing was done.",
    };
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "every refusal of the engine exits with 1, but those that never reached it or whose outcome is unknown" {
    for (std.enums.values(api.ErrorCode)) |code| {
        const want: Exit = switch (code) {
            .engine_unreachable => .engine_unreachable,
            .version_unsupported, .unauthenticated, .outcome_unknown => .failed,
            else => .refused,
        };
        try testing.expectEqual(want, exitOf(.{ .refused = code }));
        try testing.expect(aboutCode(code).len > 0);
    }
    try testing.expectEqual(Exit.engine_unreachable, exitOf(fromClient(error.EngineUnreachable)));
    try testing.expectEqual(Exit.failed, exitOf(fromClient(error.ProtocolViolation)));
    try testing.expectEqual(Exit.refused, exitOf(.check_failed));
    try testing.expectEqualStrings("unknown_computer", nameOf(.{ .refused = .unknown_computer }));
    try testing.expectEqualStrings("engine_unreachable", nameOf(fromClient(error.EngineUnreachable)));
    // An input the engine refuses whatever its state, found before it is sent: 1, by the
    // engine's name. A wrong command line: 2, `usage`.
    const host: Failure = .{ .usage = .{ .scope = .{}, .problem = .{ .invalid = .invalid_host } } };
    try testing.expectEqual(Exit.refused, exitOf(host));
    try testing.expectEqualStrings("invalid_host", nameOf(host));
    const wrong: Failure = .{ .usage = .{ .scope = .{}, .problem = .no_group } };
    try testing.expectEqual(Exit.failed, exitOf(wrong));
    try testing.expectEqualStrings("usage", nameOf(wrong));
    // An engine rebuilt while the command ran: a failure on the way, named by the client.
    try testing.expectEqual(Exit.failed, exitOf(fromClient(error.HistoryChanged)));
    try testing.expectEqualStrings("history_changed", nameOf(fromClient(error.HistoryChanged)));
}
