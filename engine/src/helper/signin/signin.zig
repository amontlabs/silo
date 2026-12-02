//! A sign-in started in a computer, finished in the browser on the Mac
//! (`sign-in-from-a-computer`, `SiloSignInV2`).
//!
//! - `url`: reads the link a computer asks to open, and its `redirect_uri` and `state`, strictly.
//! - `listener`: the one-shot callback port on the Mac, bound on every address `localhost`
//!   names, forwarding the one request that is the callback and nothing else.
//! - `opener`: opens the link in the browser, only once the port is bound.
//! - `browser`: the computer's `BROWSER` command, which sends the link to the helper.
//!
//! `Session.begin` is the owner's yes made into action: read the link, bind its port, open the
//! browser, in that order, and undo the bind when a later step fails.

pub const url = @import("url.zig");
pub const listener = @import("listener.zig");
pub const opener = @import("opener.zig");
pub const browser = @import("browser.zig");

pub const Session = struct {
    link: url.Link = .{},
    port: listener.Listener = .{},

    pub const BeginError = url.Error || listener.OpenError || opener.OpenError;

    /// Reads `link_text`, binds the port its `redirect_uri` names, then opens the link. When it
    /// fails, nothing is bound and no browser was sent anywhere.
    pub fn begin(
        self: *Session,
        link_text: []const u8,
        port_id: u32,
        hooks: listener.Hooks,
        runner: opener.Runner,
    ) BeginError!void {
        self.link = try url.parse(link_text);
        try self.port.open(listener.Config.of(&self.link, port_id), hooks);
        errdefer self.port.close();
        try opener.openLink(link_text, &self.port, runner);
    }

    /// Serves the port: see `Listener.pump`.
    pub fn pump(self: *Session, timeout_ms: u32) listener.PumpError!void {
        return self.port.pump(timeout_ms);
    }

    /// Ends the sign-in: the time limit, the computer's stop or its restore.
    pub fn end(self: *Session) void {
        self.port.close();
    }
};

test {
    _ = url;
    _ = listener;
    _ = opener;
    _ = browser;
    _ = @import("signin_test.zig");
}
