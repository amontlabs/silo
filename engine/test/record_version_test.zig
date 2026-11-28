//! `old-records-stay-readable` (record): a newer Silo reads the records of an older one and never
//! rewrites them (`formats-carry-versions`).
//!
//! `fixtures/record-v1/000001.silorec` is a segment of format 1 written by the recorder of the
//! first version, frozen: its bytes are checked against their SHA-256 below and are never written
//! again. This build reads it without changing a byte, finds a byte changed in it, and refuses a
//! format it does not know by name.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const recorder = @import("recorder");
const support = @import("support");

const sys = io.sys;
const segment = recorder.segment;
const testing = std.testing;
const gpa = testing.allocator;

const fixture = @embedFile("fixtures/record-v1/000001.silorec");
/// The fixture's SHA-256, so that nobody writes it again by mistake.
const fixture_sha256 = "da85fa8ebf8567d174209be36c5bcfde77df0cd7036b6f9324999302de4cd414";
const fixture_lines = 4;
const fixture_computer = 1;

/// Puts `bytes` as the only segment of a scope `c1` under `tmp`.
fn scopeWith(tmp: *const support.TmpDir, bytes: []const u8, buf: *sys.PathBuf) ![:0]const u8 {
    const dir = try tmp.sub(buf, "c1");
    try sys.mkdirPrivate(dir);
    var seg_buf: sys.PathBuf = undefined;
    const fd = try sys.open(try segmentPath(dir, &seg_buf), .write_create);
    defer sys.close(fd);
    try sys.writeAll(fd, bytes);
    return dir;
}

fn segmentPath(dir: [:0]const u8, buf: *sys.PathBuf) ![:0]const u8 {
    return sys.pathZ(buf, "{s}/000001.silorec", .{dir});
}

fn readBack(dir: [:0]const u8) ![]u8 {
    var buf: sys.PathBuf = undefined;
    return sys.readFileAlloc(gpa, try segmentPath(dir, &buf), 1 << 20);
}

/// The offset of each frame of the fixture, and the hash of its line.
const FixtureFrame = struct { offset: usize, end: usize, hash: [32]u8 };

fn fixtureFrames() [fixture_lines]FixtureFrame {
    var out: [fixture_lines]FixtureFrame = undefined;
    var frames: segment.Frames = .{ .bytes = fixture };
    var i: usize = 0;
    while (i < fixture_lines) : (i += 1) {
        const l = frames.next().line;
        out[i] = .{ .offset = l.offset, .end = l.offset + segment.frame_header_size + l.bytes.len, .hash = segment.lineHash(l.bytes) };
    }
    return out;
}

/// Writes a scope's `head` naming line `seq` of the fixture.
fn writeHead(dir: [:0]const u8, seq: u64) !void {
    const frames = fixtureFrames();
    var buf: [160]u8 = undefined;
    const hex = segment.hexOf(&frames[seq - 1].hash);
    try sys.writeFileAtomic(dir, "head", try std.fmt.bufPrint(&buf, "{{\"v\":1,\"seq\":{d},\"hash\":\"{s}\",\"segment\":1}}\n", .{ seq, &hex }));
}

test "a line the head names is never cut, and damage before it stops the start" {
    var tmp = try support.TmpDir.make("record-head");
    defer tmp.remove();
    const copy = try gpa.dupe(u8, fixture);
    defer gpa.free(copy);
    // The last line's checksum fails, as a write cut short would leave it; but the head says it
    // was committed.
    const frames = fixtureFrames();
    copy[frames[fixture_lines - 1].offset + 4] ^= 0xff;
    var dir_buf: sys.PathBuf = undefined;
    const dir = try scopeWith(&tmp, copy, &dir_buf);
    try writeHead(dir, fixture_lines);
    try testing.expectError(error.Damaged, recorder.Scope.open(gpa, dir, fixture_computer));
    const back = try readBack(dir);
    defer gpa.free(back);
    try testing.expectEqualSlices(u8, copy, back);

    // With the head one line before it, the same bytes are a write cut short: the line is cut.
    try writeHead(dir, fixture_lines - 1);
    var scope = try recorder.Scope.open(gpa, dir, fixture_computer);
    defer scope.close();
    try testing.expectEqual(@as(u64, fixture_lines - 1), scope.head().?.seq);
}

test "lines cut from the end are found against the head" {
    var tmp = try support.TmpDir.make("record-cut");
    defer tmp.remove();
    const frames = fixtureFrames();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try scopeWith(&tmp, fixture[0..frames[fixture_lines - 2].end], &dir_buf);
    try writeHead(dir, fixture_lines);
    try testing.expectEqual(recorder.Outcome.damaged, (try recorder.verify(gpa, dir, fixture_computer)).outcome);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    // A query reads to the end too, past the page it hands out.
    try testing.expectError(error.Damaged, recorder.query(gpa, dir, fixture_computer, .{}, &out));
    try testing.expectError(error.Damaged, recorder.query(gpa, dir, fixture_computer, .{ .limit = 1 }, &out));
    try testing.expectError(error.Damaged, recorder.Scope.open(gpa, dir, fixture_computer));
}

test "lines past the head, or a head of another segment, are found by readers" {
    var tmp = try support.TmpDir.make("record-suffix");
    defer tmp.remove();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try scopeWith(&tmp, fixture, &dir_buf);
    try writeHead(dir, 2);
    try testing.expectEqual(recorder.Outcome.damaged, (try recorder.verify(gpa, dir, fixture_computer)).outcome);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try testing.expectError(error.Damaged, recorder.query(gpa, dir, fixture_computer, .{}, &out));
    // The right line, named in a segment that is not its own.
    const frames = fixtureFrames();
    var buf: [160]u8 = undefined;
    const hex = segment.hexOf(&frames[fixture_lines - 1].hash);
    try sys.writeFileAtomic(dir, "head", try std.fmt.bufPrint(&buf, "{{\"v\":1,\"seq\":{d},\"hash\":\"{s}\",\"segment\":2}}\n", .{ fixture_lines, &hex }));
    try testing.expectEqual(recorder.Outcome.damaged, (try recorder.verify(gpa, dir, fixture_computer)).outcome);
    try writeHead(dir, fixture_lines);
    try testing.expectEqual(recorder.Outcome.intact, (try recorder.verify(gpa, dir, fixture_computer)).outcome);
}

test "whole lines past the head are kept, flushed and named in the head on start" {
    var tmp = try support.TmpDir.make("record-past");
    defer tmp.remove();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try scopeWith(&tmp, fixture, &dir_buf);
    try writeHead(dir, 2);
    var scope = try recorder.Scope.open(gpa, dir, fixture_computer);
    scope.close();
    const head = (try recorder.readHeadFile(gpa, dir)).?;
    try testing.expectEqual(@as(u64, fixture_lines), head.seq);
    try testing.expectEqual(recorder.Outcome.intact, (try recorder.verify(gpa, dir, fixture_computer)).outcome);
}

test "a segment begun and cut short is removed, and the next line follows the one before it" {
    // Segment 2's header cut short, or whole in length but never written right.
    for ([_]usize{ 50, segment.header_size }) |len| {
        var tmp = try support.TmpDir.make("record-rotate");
        defer tmp.remove();
        var dir_buf: sys.PathBuf = undefined;
        const dir = try scopeWith(&tmp, fixture, &dir_buf);
        try writeHead(dir, fixture_lines);
        var seg2_buf: sys.PathBuf = undefined;
        const seg2 = try sys.pathZ(&seg2_buf, "{s}/000002.silorec", .{dir});
        {
            const fd = try sys.open(seg2, .write_create);
            defer sys.close(fd);
            var junk: [segment.header_size]u8 = @splat(0xab);
            @memcpy(junk[0..8], &segment.magic);
            try sys.writeAll(fd, junk[0..len]);
        }
        var scope = try recorder.Scope.open(gpa, dir, fixture_computer);
        defer scope.close();
        try testing.expectError(error.NotFound, sys.stat(seg2));
        try scope.append(1_764_288_100_000_000_000, .fact, "gap", .{ .outside = "test" }, NoFields{});
        try scope.commit();
        const report = try recorder.verify(gpa, dir, fixture_computer);
        try testing.expectEqual(recorder.Outcome.intact, report.outcome);
        try testing.expectEqual(@as(u64, fixture_lines + 1), report.lines);
        // Segment 1 keeps every byte it had, and the new line after them.
        const back = try readBack(dir);
        defer gpa.free(back);
        try testing.expectEqualSlices(u8, fixture, back[0..fixture.len]);
    }
}

// Writes a fixture, only when `SILO_WRITE_RECORD_FIXTURE` names a directory. The first version
// ran it once and its output is the frozen fixture; as it stands now it writes lines of today's
// form, whose engine sources also name their history.
test "write the fixture" {
    const dest = sys.getenv("SILO_WRITE_RECORD_FIXTURE") orelse return error.SkipZigTest;
    var buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&buf, "{s}", .{dest});
    var scope = try recorder.Scope.open(gpa, dir, fixture_computer);
    defer scope.close();
    const t0: i64 = 1_764_288_000_000_000_000;
    try scope.append(t0, .fact, "computer_added", .{ .engine_event = .{ .seq = 4, .history = 1 } }, FixtureLine{ .fields = &.{ .{ "name", "main" }, .{ "role", "main" } } });
    try scope.append(t0 + 1_000_000_000, .fact, "network", .{ .outside = "boundary" }, FixtureLine{ .fields = &.{.{ "host", "pypi.org" }} });
    try scope.append(t0 + 2_000_000_000, .report, "agent_summary", .{ .outside = "probe" }, FixtureLine{ .fields = &.{.{ "text", "Fixed the tests." }} });
    try scope.append(t0 + 3_000_000_000, .fact, "computer_checkpoint", .{ .engine_event = .{ .seq = 9, .history = 1 } }, FixtureLine{ .fields = &.{.{ "label", "one" }} });
    try scope.commit();
}

test "the frozen fixture is the one the first version wrote" {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(fixture, &sum, .{});
    const hex = std.fmt.bytesToHex(sum, .lower);
    try testing.expectEqualStrings(fixture_sha256, &hex);
}

test "a segment of format 1 is read without changing a byte" {
    var tmp = try support.TmpDir.make("record-v1");
    defer tmp.remove();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try scopeWith(&tmp, fixture, &dir_buf);
    var seg_buf: sys.PathBuf = undefined;
    const before = try sys.stat(try segmentPath(dir, &seg_buf));
    // Clocks have coarse ticks: wait so that a write would show in the time.
    sys.sleepMs(20);

    const report = try recorder.verify(gpa, dir, fixture_computer);
    try testing.expectEqual(recorder.Outcome.intact, report.outcome);
    try testing.expectEqual(@as(u64, fixture_lines), report.lines);
    try testing.expectEqual(@as(u64, fixture_lines), report.head.?.seq);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try testing.expectEqual(@as(u64, fixture_lines), (try recorder.query(gpa, dir, fixture_computer, .{}, &out)).lines);
    try testing.expect(std.mem.startsWith(u8, out.items, "{\"v\":1,\"seq\":1,"));
    out.clearRetainingCapacity();
    const page = try recorder.query(gpa, dir, fixture_computer, .{ .limit = 2 }, &out);
    try testing.expectEqual(@as(u64, 2), page.lines);
    try testing.expectEqual(@as(?u64, 2), page.next_seq);
    // The next page starts after it, and the kinds asked for are the kinds handed out.
    out.clearRetainingCapacity();
    const reports = try recorder.query(gpa, dir, fixture_computer, .{ .after_seq = 2, .is = .report }, &out);
    try testing.expectEqual(@as(u64, 1), reports.lines);
    try testing.expect(std.mem.indexOf(u8, out.items, "\"agent_summary\"") != null);

    // The writer opens it to append and finds where it stops, without writing.
    var scope = try recorder.Scope.open(gpa, dir, fixture_computer);
    try testing.expectEqual(@as(u64, fixture_lines), scope.head().?.seq);
    scope.close();

    const bytes = try readBack(dir);
    defer gpa.free(bytes);
    try testing.expectEqualSlices(u8, fixture, bytes);
    const after = try sys.stat(try segmentPath(dir, &seg_buf));
    try testing.expectEqual(before.mtime_ns, after.mtime_ns);
    try testing.expectEqual(before.size, after.size);
}

test "a byte changed in a segment is found" {
    // A byte of the header, of a frame's checksum, and of a line.
    for ([_]usize{ 20, segment.header_size + 6, segment.header_size + 8 + 30 }) |at| {
        var tmp = try support.TmpDir.make("record-tamper");
        defer tmp.remove();
        const copy = try gpa.dupe(u8, fixture);
        defer gpa.free(copy);
        copy[at] ^= 0x01;
        var dir_buf: sys.PathBuf = undefined;
        const dir = try scopeWith(&tmp, copy, &dir_buf);
        try testing.expectEqual(recorder.Outcome.damaged, (try recorder.verify(gpa, dir, fixture_computer)).outcome);
    }

    // A line changed with its checksum made to match is caught by the chain of hashes.
    var tmp = try support.TmpDir.make("record-chain");
    defer tmp.remove();
    const copy = try gpa.dupe(u8, fixture);
    defer gpa.free(copy);
    const first_len = std.mem.readInt(u32, copy[segment.header_size..][0..4], .little);
    const line = copy[segment.header_size + 8 ..][0..first_len];
    const at = std.mem.indexOf(u8, line, "\"main\"").?;
    @memcpy(line[at..][0..6], "\"evil\"");
    std.mem.writeInt(u32, copy[segment.header_size + 4 ..][0..4], engine.api.crc32c(line), .little);
    var dir_buf: sys.PathBuf = undefined;
    const dir = try scopeWith(&tmp, copy, &dir_buf);
    const report = try recorder.verify(gpa, dir, fixture_computer);
    try testing.expectEqual(recorder.Outcome.damaged, report.outcome);
    try testing.expectEqual(@as(?u32, 1), report.bad_segment);
    try testing.expectEqual(@as(u64, 1), report.lines);
}

test "a format this build does not read is refused by name" {
    // A segment of format 2, its header's checksum made to match.
    {
        var tmp = try support.TmpDir.make("record-v2");
        defer tmp.remove();
        const copy = try gpa.dupe(u8, fixture);
        defer gpa.free(copy);
        std.mem.writeInt(u16, copy[8..10], 2, .little);
        std.crypto.hash.sha2.Sha256.hash(copy[0..96], copy[96..128], .{});
        var dir_buf: sys.PathBuf = undefined;
        const dir = try scopeWith(&tmp, copy, &dir_buf);
        try testing.expectEqual(recorder.Outcome.version_unsupported, (try recorder.verify(gpa, dir, fixture_computer)).outcome);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try testing.expectError(error.VersionUnsupported, recorder.query(gpa, dir, fixture_computer, .{}, &out));
        try testing.expectError(error.VersionUnsupported, recorder.Scope.open(gpa, dir, fixture_computer));
        // Refusing it changed nothing.
        const bytes = try readBack(dir);
        defer gpa.free(bytes);
        try testing.expectEqualSlices(u8, copy, bytes);
    }
    // A line of version 2 in a segment of format 1.
    {
        var tmp = try support.TmpDir.make("record-line-v2");
        defer tmp.remove();
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(gpa);
        try bytes.appendSlice(gpa, fixture);
        const line = "{\"v\":2,\"seq\":5}";
        var fh: [segment.frame_header_size]u8 = undefined;
        segment.encodeFrameHeader(line, &fh);
        try bytes.appendSlice(gpa, &fh);
        try bytes.appendSlice(gpa, line);
        var dir_buf: sys.PathBuf = undefined;
        const dir = try scopeWith(&tmp, bytes.items, &dir_buf);
        const report = try recorder.verify(gpa, dir, fixture_computer);
        try testing.expectEqual(recorder.Outcome.version_unsupported, report.outcome);
        try testing.expectEqual(@as(u64, fixture_lines), report.lines);
        try testing.expectError(error.VersionUnsupported, recorder.Scope.open(gpa, dir, fixture_computer));
        const back = try readBack(dir);
        defer gpa.free(back);
        try testing.expectEqualSlices(u8, bytes.items, back);
    }
}

test "a frame cut short by a stop is dropped on start, and no committed line with it" {
    var tmp = try support.TmpDir.make("record-torn");
    defer tmp.remove();
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    try bytes.appendSlice(gpa, fixture);
    try bytes.appendSlice(gpa, "\x40\x00\x00\x00\x00\x00\x00\x00{\"v\":1,\"se");
    var dir_buf: sys.PathBuf = undefined;
    const dir = try scopeWith(&tmp, bytes.items, &dir_buf);
    try testing.expectEqual(recorder.Outcome.torn_tail, (try recorder.verify(gpa, dir, fixture_computer)).outcome);

    var scope = try recorder.Scope.open(gpa, dir, fixture_computer);
    defer scope.close();
    try testing.expectEqual(@as(u64, fixture_lines), scope.head().?.seq);
    const back = try readBack(dir);
    defer gpa.free(back);
    try testing.expectEqualSlices(u8, fixture, back);

    // The next line follows the last committed one.
    try scope.append(1_764_000_000_000_000_000, .fact, "gap", .{ .outside = "test" }, NoFields{});
    try scope.commit();
    const report = try recorder.verify(gpa, dir, fixture_computer);
    try testing.expectEqual(recorder.Outcome.intact, report.outcome);
    try testing.expectEqual(@as(u64, fixture_lines + 1), report.lines);
    const head = (try recorder.readHeadFile(gpa, dir)).?;
    try testing.expectEqual(@as(u64, fixture_lines + 1), head.seq);
    try testing.expectEqualSlices(u8, &report.head.?.hash, &head.hash);
}

test "uncommitted line in segment 1 followed by empty valid segment 2 header recovers with head.segment == 1" {
    var tmp = try support.TmpDir.make("record-empty-seg2");
    defer tmp.remove();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try scopeWith(&tmp, fixture, &dir_buf);

    // Append a valid header-only segment 2 (0 frames) while no head file exists yet, so recovery
    // promotes segment 1's lines into `head` while segment 2 is already present on disk.
    const seg1_report = try recorder.verify(gpa, dir, fixture_computer);
    try testing.expectEqual(recorder.Outcome.intact, seg1_report.outcome);
    var seg2_path: sys.PathBuf = undefined;
    const p2 = try sys.pathZ(&seg2_path, "{s}/000002.silorec", .{dir});
    var hdr2: [segment.header_size]u8 = undefined;
    segment.encodeHeader(.{
        .computer = fixture_computer,
        .segment = 2,
        .first_seq = fixture_lines + 1,
        .prev = seg1_report.head.?.hash,
    }, &hdr2);
    const fd2 = try sys.open(p2, .create_exclusive);
    defer sys.close(fd2);
    try sys.pwriteAll(fd2, &hdr2, 0);
    try sys.flush(fd2);

    var scope = try recorder.Scope.open(gpa, dir, fixture_computer);
    defer scope.close();
    const head1 = (try recorder.readHeadFile(gpa, dir)).?;
    try testing.expectEqual(@as(u32, 1), head1.segment);
    try testing.expectEqual(@as(u64, fixture_lines), head1.seq);
    try testing.expectEqual(recorder.Outcome.intact, (try recorder.verify(gpa, dir, fixture_computer)).outcome);

    // Next append writes into segment 2 and advances head.segment to 2.
    try scope.append(1_764_000_000_000_000_000, .fact, "gap", .{ .outside = "test" }, NoFields{});
    try scope.commit();
    const head2 = (try recorder.readHeadFile(gpa, dir)).?;
    try testing.expectEqual(@as(u32, 2), head2.segment);
    try testing.expectEqual(@as(u64, fixture_lines + 1), head2.seq);
    try testing.expectEqual(recorder.Outcome.intact, (try recorder.verify(gpa, dir, fixture_computer)).outcome);
}

test "query with limit 0 still checks head and chain integrity" {
    var tmp = try support.TmpDir.make("record-limit0-damaged");
    defer tmp.remove();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try scopeWith(&tmp, fixture, &dir_buf);
    var scope = try recorder.Scope.open(gpa, dir, fixture_computer);
    scope.close();
    // Truncate segment 1 so it is missing committed lines behind `head`.
    var seg1_path: sys.PathBuf = undefined;
    const p1 = try sys.pathZ(&seg1_path, "{s}/000001.silorec", .{dir});
    const fd = try sys.open(p1, .read_write_create);
    defer sys.close(fd);
    try sys.truncate(fd, segment.header_size);
    try sys.flush(fd);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try testing.expectError(error.Damaged, recorder.query(gpa, dir, fixture_computer, .{ .limit = 0 }, &out));
}

const NoFields = struct {
    pub fn writeFields(_: NoFields, _: *io.json.Stringify) io.json.Error!void {}
};

const FixtureLine = struct {
    fields: []const [2][]const u8,

    pub fn writeFields(self: FixtureLine, jw: *io.json.Stringify) io.json.Error!void {
        for (self.fields) |f| {
            try jw.objectField(f[0]);
            try jw.write(f[1]);
        }
    }
};
