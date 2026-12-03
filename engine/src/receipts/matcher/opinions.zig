//! The opinions, stored apart from the facts and the reports (`opinion-stored-apart`). An
//! opinion names the fact or the report it is about by its place and is never written into
//! either; each is written once and never changed (`OpinionsFinal`). A fact with none is not
//! matched yet.

const std = @import("std");
const types = @import("types.zig");

const limits = types.limits;
const Error = types.Error;
const FactOpinion = types.FactOpinion;
const ReportOpinion = types.ReportOpinion;

pub const Opinions = struct {
    facts: [limits.facts]?FactOpinion = @splat(null),
    reports: [limits.reports]?ReportOpinion = @splat(null),
    /// How many facts have one, from the first: facts are decided in the record's order.
    decided_facts: u32 = 0,

    /// The opinion of the fact at `index`, or null while it is not matched yet.
    pub fn ofFact(self: *const Opinions, index: u32) ?FactOpinion {
        if (index >= limits.facts) return null;
        return self.facts[index];
    }

    pub fn ofReport(self: *const Opinions, index: u32) ?ReportOpinion {
        if (index >= limits.reports) return null;
        return self.reports[index];
    }

    pub fn setFact(self: *Opinions, index: u32, opinion: FactOpinion) Error!void {
        if (index >= limits.facts) return error.TooMany;
        if (self.facts[index] != null) return error.AlreadyDecided;
        self.facts[index] = opinion;
    }

    pub fn setReport(self: *Opinions, index: u32, opinion: ReportOpinion) Error!void {
        if (index >= limits.reports) return error.TooMany;
        if (self.reports[index] != null) return error.AlreadyDecided;
        self.reports[index] = opinion;
    }
};

test "an opinion is written once" {
    var o: Opinions = .{};
    try o.setFact(3, .{ .matched = 1 });
    try std.testing.expectError(error.AlreadyDecided, o.setFact(3, .{ .unattributed = .gap }));
    try std.testing.expect(o.ofFact(3).?.eql(.{ .matched = 1 }));
    try std.testing.expect(o.ofFact(4) == null);
}
