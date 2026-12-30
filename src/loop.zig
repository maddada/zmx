const std = @import("std");
const ipc = @import("ipc.zig");
const log = @import("log.zig");
const util = @import("util.zig");
const cross = @import("cross");
const socket = @import("socket.zig");
const label = @import("label.zig");
const title_events = @import("title_events.zig");
const program_status = @import("program_status.zig");
const lib_posix = @import("posix.zig");
const Cfg = @import("cfg.zig");
const signal = @import("signal.zig");
const assert = std.debug.assert;
const daemonize = @import("daemonize.zig");
const builtin = @import("builtin");
const terminal = @import("terminal.zig");
const ghostty_vt = terminal.ghostty_vt;
const kitty_replay = @import("kitty_replay.zig");

/// Prompt-editor capability bits advertised by an attaching client on .Init.
pub const prompt_editor_capability_monaco: u8 = 1;
pub const prompt_editor_capability_code_server: u8 = 2;

/// Ghostex sends this private OSC through the attached terminal to ask for a
/// display refresh. `clientLoop` consumes the exact sequence locally and turns
/// it into a Refresh IPC so the shell/PTY never receives the control bytes.
pub const ghostex_refresh_sequence = "\x1b]1337;ZMX_REFRESH\x07";

/// CDXC:Zmx 2026-09-03: every Ghostex private OSC shares this
/// prefix. The body between the prefix and the BEL terminator selects the IPC:
///   REFRESH               -> `.Refresh`
///   VISIBLE=<rows>,<cols> -> `.Visibility{ state = .visible, resize = rows x cols }`
///   CHAT=<rows>,<cols>    -> `.Visibility{ state = .chat, resize = rows x cols }`
///   HIDDEN=<rows>,<cols>  -> `.Visibility{ state = .parked, resize = rows x cols }`
///   PAUSE=1 / PAUSE=0     -> no IPC: this attach client holds back the daemon's output, or
///                            resumes and asks for a repaint (`ClientDisplay`)
///   BATCH=<ms>            -> no IPC: this attach client gathers output for up to <ms> (0 to 250)
///                            before writing it (`ClientDisplay`)
/// `<rows>` and `<cols>` are decimal u16, both > 0. A terminated sequence with
/// any other body (unknown name, missing comma, zero, overflow, junk) is
/// consumed and dropped: the ZMX_ namespace is ours, so its control bytes are
/// never forwarded to the PTY. A prefix without a BEL in the same read is
/// forwarded untouched, matching the pre-existing REFRESH behaviour, which
/// also never reassembled a sequence split across two stdin reads.
pub const ghostex_osc_prefix = "\x1b]1337;ZMX_";
pub const ghostex_visible_body_prefix = "VISIBLE=";
pub const ghostex_chat_body_prefix = "CHAT=";
pub const ghostex_hidden_body_prefix = "HIDDEN=";
pub const ghostex_pause_body_prefix = "PAUSE=";
pub const ghostex_batch_body_prefix = "BATCH=";
const ghostex_refresh_body = "REFRESH";
const osc_bel: u8 = 0x07;

fn nowMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .real).toMilliseconds();
}

const GhostexOscMessage = union(enum) {
    refresh,
    visibility: ipc.Visibility,
    pause: bool,
    batch: u16,
    /// Terminated but not a message we understand: consume silently.
    malformed,
};

/// Parse "<rows>,<cols>" as two decimal u16 values, both non-zero.
fn parseRowsCols(body: []const u8) ?ipc.Resize {
    const comma = std.mem.indexOfScalar(u8, body, ',') orelse return null;
    const rows = std.fmt.parseInt(u16, body[0..comma], 10) catch return null;
    const cols = std.fmt.parseInt(u16, body[comma + 1 ..], 10) catch return null;
    if (rows == 0 or cols == 0) return null;
    return .{ .rows = rows, .cols = cols };
}

fn parseGhostexOscBody(body: []const u8) GhostexOscMessage {
    if (std.mem.eql(u8, body, ghostex_refresh_body)) return .refresh;
    if (std.mem.startsWith(u8, body, ghostex_visible_body_prefix)) {
        const resize = parseRowsCols(body[ghostex_visible_body_prefix.len..]) orelse return .malformed;
        return .{ .visibility = .{ .state = .visible, .resize = resize } };
    }
    if (std.mem.startsWith(u8, body, ghostex_chat_body_prefix)) {
        const resize = parseRowsCols(body[ghostex_chat_body_prefix.len..]) orelse return .malformed;
        return .{ .visibility = .{ .state = .chat, .resize = resize } };
    }
    if (std.mem.startsWith(u8, body, ghostex_hidden_body_prefix)) {
        const resize = parseRowsCols(body[ghostex_hidden_body_prefix.len..]) orelse return .malformed;
        return .{ .visibility = .{ .state = .parked, .resize = resize } };
    }
    if (std.mem.startsWith(u8, body, ghostex_pause_body_prefix)) {
        const value = body[ghostex_pause_body_prefix.len..];
        if (std.mem.eql(u8, value, "1")) return .{ .pause = true };
        if (std.mem.eql(u8, value, "0")) return .{ .pause = false };
        return .malformed;
    }
    if (std.mem.startsWith(u8, body, ghostex_batch_body_prefix)) {
        const ms = std.fmt.parseInt(u16, body[ghostex_batch_body_prefix.len..], 10) catch return .malformed;
        if (ms > client_batch_max_ms) return .malformed;
        return .{ .batch = ms };
    }
    return .malformed;
}

/// The longest gathering an outer terminal may ask for with `ZMX_BATCH`.
const client_batch_max_ms: u16 = 250;
/// Gathered output this large goes out at once, whatever is left of the batch window.
const client_batch_flush_bytes: usize = 32 * 1024;
/// Output within this long of the outer terminal's last keystroke is written at once, so typing
/// echoes without the batch delay; only output nobody is typing into is gathered.
const client_batch_typing_ms: i64 = 150;

/// CDXC:Zmx 2026-11-12 DECISION:
/// The user chose to quiet the terminals the phone cannot see (Q2720, "quiet hidden terminals"): every warm terminal tab kept receiving all of a working agent's output over the phone's link (151 KiB a minute and 36 writes a second measured for one agent), shown or not. Only the phone opts in, through two private OSCs this attach client consumes itself: `ZMX_PAUSE=1` while its tab is hidden or shows the session's chat (the client drops the daemon's output, so nothing crosses the link) and `ZMX_PAUSE=0` when the terminal is shown (the client asks the daemon to repaint it, `RefreshSelf`, or `Refresh` from a daemon too old to know it), and `ZMX_BATCH=<ms>` to write output in fewer, larger pieces. A desktop pane, the web terminal and a plain `ghostex attach` never send them and are unchanged; an older attach client drops both as malformed Ghostex OSCs.
/// SEE-ALSO: apps/mobile/app/src/terminal/zmxDisplay.ts (the sender), `terminalPause` in server/src/cli.rs.
pub const ClientDisplay = struct {
    paused: bool = false,
    /// Output was dropped while paused, so the resume needs a repaint.
    dropped: bool = false,
    /// A resume asked for a repaint that has not been answered yet.
    awaiting_repaint: bool = false,
    /// The resume's repaint request is due on the daemon socket.
    repaint_due: bool = false,
    batch_ms: u16 = 0,

    /// Whether gathered output waits (`ZMX_BATCH`): the window is open, it is not large yet, and
    /// nobody typed just now.
    fn holds(self: *const ClientDisplay, gathered: usize, gathered_since_ms: i64, typed_at_ms: i64, now_ms: i64) bool {
        return self.batch_ms > 0 and gathered > 0 and gathered < client_batch_flush_bytes and
            now_ms - gathered_since_ms < self.batch_ms and now_ms - typed_at_ms >= client_batch_typing_ms;
    }

    fn setPaused(self: *ClientDisplay, paused: bool) void {
        if (self.paused and !paused and self.dropped) self.repaint_due = true;
        if (!paused) self.dropped = false;
        self.paused = paused;
    }
};

fn monotonicMs() i64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

/// clientLoop sends ipc commands to its corresponding daemon.  It uses poll() as its non-blocking
/// mechanism. It will send stdin to the daemon and receive stdout from the daemon.
/// Split raw client stdin into IPC messages, converting Ghostex's private
/// OSCs (refresh, visible, chat, hidden) into IPC instead of forwarding them to the PTY.
///
/// CDXC:Zmx 2026-05-20-09:57: Ghostex sends a private OSC refresh
/// request through the attached terminal because that path is already connected
/// to the correct zmx client. zmx must consume that exact sequence locally and
/// convert it to Refresh IPC so the shell/PTY never receives the control bytes.
/// Output the attach client holds for its outer terminal before it stops reading the daemon.
const CLIENT_STDOUT_BACKLOG_MAX: usize = 256 * 1024;

fn appendClientInputMessages(gpa: std.mem.Allocator, sock_write_buf: *std.ArrayList(u8), input: []const u8) !void {
    return appendClientInputMessagesFor(gpa, sock_write_buf, input, null);
}

/// `display` takes the OSCs that steer this attach client itself (`ZMX_PAUSE`, `ZMX_BATCH`).
fn appendClientInputMessagesFor(
    gpa: std.mem.Allocator,
    sock_write_buf: *std.ArrayList(u8),
    input: []const u8,
    display: ?*ClientDisplay,
) !void {
    var remaining = input;
    while (std.mem.indexOf(u8, remaining, ghostex_osc_prefix)) |index| {
        const tail = remaining[index..];
        // No terminator in this read: forward the rest verbatim, as the
        // REFRESH-only implementation did.
        const bel = std.mem.indexOfScalar(u8, tail, osc_bel) orelse break;
        if (index > 0) {
            try ipc.appendMessage(gpa, sock_write_buf, .Input, remaining[0..index]);
        }
        switch (parseGhostexOscBody(tail[ghostex_osc_prefix.len..bel])) {
            .refresh => try ipc.appendMessage(gpa, sock_write_buf, .Refresh, ""),
            .visibility => |visibility| try ipc.appendMessage(
                gpa,
                sock_write_buf,
                .Visibility,
                &visibility.encode(),
            ),
            .pause => |paused| if (display) |state| state.setPaused(paused),
            .batch => |ms| if (display) |state| {
                state.batch_ms = ms;
            },
            .malformed => std.log.warn("dropping malformed Ghostex OSC len={d}", .{bel + 1}),
        }
        remaining = tail[bel + 1 ..];
    }
    if (remaining.len > 0) {
        try ipc.appendMessage(gpa, sock_write_buf, .Input, remaining);
    }
}

test "appendClientInputMessages converts Ghostex refresh OSC to Refresh IPC" {
    const alloc = std.testing.allocator;
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);

    try appendClientInputMessages(alloc, &out, "before" ++ ghostex_refresh_sequence ++ "after");

    var offset: usize = 0;
    const first_header = std.mem.bytesToValue(ipc.Header, out.items[offset..][0..@sizeOf(ipc.Header)]);
    offset += @sizeOf(ipc.Header);
    try std.testing.expectEqual(ipc.Tag.Input, first_header.tag);
    const first_len: usize = @intCast(first_header.len);
    try std.testing.expectEqualStrings("before", out.items[offset..][0..first_len]);
    offset += first_len;

    const refresh_header = std.mem.bytesToValue(ipc.Header, out.items[offset..][0..@sizeOf(ipc.Header)]);
    offset += @sizeOf(ipc.Header);
    try std.testing.expectEqual(ipc.Tag.Refresh, refresh_header.tag);
    try std.testing.expectEqual(@as(u32, 0), refresh_header.len);

    const second_header = std.mem.bytesToValue(ipc.Header, out.items[offset..][0..@sizeOf(ipc.Header)]);
    offset += @sizeOf(ipc.Header);
    try std.testing.expectEqual(ipc.Tag.Input, second_header.tag);
    const second_len: usize = @intCast(second_header.len);
    try std.testing.expectEqualStrings("after", out.items[offset..][0..second_len]);
}

pub fn clientLoop(client_sock_fd: i32, env_str: []const u8, prompt_editor_capabilities: u8) !ClientResult {
    std.log.info("client loop fd={d}", .{client_sock_fd});
    const gpa: std.mem.Allocator = blk: {
        if (builtin.mode == .debug) {
            const GPA = std.heap.DebugAllocator(.{});
            const Static = struct {
                var gpa: GPA = .{};
            };
            break :blk Static.gpa.allocator();
        }
        break :blk std.heap.c_allocator;
    };
    defer lib_posix.close(client_sock_fd);

    try signal.openSignalPipe();
    defer signal.closeSignalPipe();
    const handlers = [_]signal.WakeHandler{
        signal.installWakeHandler(@backingInt(lib_posix.SIG.WINCH)),
        signal.installWakeHandler(@backingInt(lib_posix.SIG.TERM)),
        signal.installWakeHandler(@backingInt(lib_posix.SIG.HUP)),
        signal.installWakeHandler(@backingInt(lib_posix.SIG.INT)),
    };
    // Restore the caller's handlers before closing their wake pipe. Otherwise
    // Ctrl C (SIGINT), SIGTERM, and SIGHUP would reach handlers that can no
    // longer wake the client. These signals could not stop it while its
    // terminal is being attached to another session.
    defer for (handlers) |handler| handler.restore();

    // Make socket non-blocking to avoid blocking on writes
    var sock_flags = try lib_posix.fcntl(client_sock_fd, lib_posix.F.GETFL, 0);
    sock_flags |= lib_posix.O_NONBLOCK;
    _ = try lib_posix.fcntl(client_sock_fd, lib_posix.F.SETFL, sock_flags);

    // Buffer for outgoing socket writes
    var sock_write_buf = try std.ArrayList(u8).initCapacity(gpa, 4096);
    defer sock_write_buf.deinit(gpa);

    if (env_str.len > 0) {
        try ipc.appendMessage(gpa, &sock_write_buf, .EnvSet, env_str);
    }

    // Send init message with terminal size (buffered), plus the client's
    // prompt-editor capability byte. Omitting the byte means "machine editor".
    const size = ipc.getTerminalSize(lib_posix.STDOUT_FILENO);
    var init_payload: [@sizeOf(ipc.Resize) + 1]u8 = undefined;
    @memcpy(init_payload[0..@sizeOf(ipc.Resize)], std.mem.asBytes(&size));
    init_payload[@sizeOf(ipc.Resize)] = prompt_editor_capabilities;
    try ipc.appendMessage(gpa, &sock_write_buf, .Init, &init_payload);

    var poll_fds = try std.ArrayList(lib_posix.pollfd).initCapacity(gpa, 4);
    defer poll_fds.deinit(gpa);

    var read_buf = try ipc.SocketBuffer.init(gpa);
    defer read_buf.deinit();

    var stdout_buf = try std.ArrayList(u8).initCapacity(gpa, 4096);
    defer stdout_buf.deinit(gpa);

    const stdin_fd = lib_posix.STDIN_FILENO;

    // Make stdin non-blocking. O_NONBLOCK is set on the open file description,
    // which is shared with the parent shell; restore on exit to avoid
    // corrupting the parent's stdin.
    const stdin_orig_flags = try lib_posix.fcntl(stdin_fd, lib_posix.F.GETFL, 0);
    _ = try lib_posix.fcntl(stdin_fd, lib_posix.F.SETFL, stdin_orig_flags | lib_posix.O_NONBLOCK);
    defer _ = lib_posix.fcntl(stdin_fd, lib_posix.F.SETFL, stdin_orig_flags) catch {};

    const detach_key_disabled = util.isDetachKeyDisabled();
    var display = ClientDisplay{};
    // When the gathered output started waiting, and the last keystroke (`ZMX_BATCH`).
    var gathered_since_ms: i64 = 0;
    var typed_at_ms: i64 = 0;

    while (true) {
        poll_fds.clearRetainingCapacity();
        // Gathering (`ZMX_BATCH`): hold the write until the window closes or enough has gathered.
        const holding = display.holds(stdout_buf.items.len, gathered_since_ms, typed_at_ms, monotonicMs());
        const poll_timeout: i32 = if (holding)
            @intCast(@max(1, @as(i64, display.batch_ms) - (monotonicMs() - gathered_since_ms)))
        else
            -1;

        try poll_fds.append(gpa, .{
            .fd = stdin_fd,
            .events = lib_posix.POLL.IN,
            .revents = 0,
        });

        // Poll socket for read, and also for write if we have pending data.
        // CDXC:Zmx 2026-11-06 WHY:
        // Stop reading Output while the outer terminal is this far behind (a remote link, a stalled
        // viewer). The backlog then waits in the daemon, which skips a lagging terminal client ahead
        // to a snapshot (`Daemon.CLIENT_BACKLOG_MAX`) instead of growing this buffer without bound
        // and streaming every byte of an agent's redraw over the link (GitHub #429).
        var sock_events: i16 = if (stdout_buf.items.len < CLIENT_STDOUT_BACKLOG_MAX) lib_posix.POLL.IN else 0;
        if (sock_write_buf.items.len > 0) {
            sock_events |= lib_posix.POLL.OUT;
        }
        try poll_fds.append(gpa, .{
            .fd = client_sock_fd,
            .events = sock_events,
            .revents = 0,
        });

        try poll_fds.append(gpa, .{ .fd = signal.sig_pipe[0], .events = lib_posix.POLL.IN, .revents = 0 });

        if (stdout_buf.items.len > 0 and !holding) {
            try poll_fds.append(gpa, .{
                .fd = lib_posix.STDOUT_FILENO,
                .events = lib_posix.POLL.OUT,
                .revents = 0,
            });
        }

        _ = try lib_posix.poll(poll_fds.items, poll_timeout);

        if (poll_fds.items[2].revents & lib_posix.POLL.IN != 0) {
            try signal.drainSignalPipe();
            const next_size = ipc.getTerminalSize(lib_posix.STDOUT_FILENO);
            try ipc.appendMessage(
                gpa,
                &sock_write_buf,
                .Resize,
                std.mem.asBytes(&next_size),
            );
        }

        // Handle stdin -> socket (Input)
        const inp_flags = (lib_posix.POLL.IN | lib_posix.POLL.HUP | lib_posix.POLL.ERR | lib_posix.POLL.NVAL);
        if (poll_fds.items[0].revents & inp_flags != 0) {
            var buf: [4096]u8 = undefined;
            const n_opt: ?usize = lib_posix.read(stdin_fd, &buf) catch |err| blk: {
                if (err == error.WouldBlock) break :blk null;
                return err;
            };

            if (n_opt) |n| {
                if (n > 0) {
                    // A keystroke (not a Ghostex OSC): its echo is written without the batch delay.
                    if (std.mem.indexOf(u8, buf[0..n], ghostex_osc_prefix) == null) typed_at_ms = monotonicMs();
                    // Check for detach sequences (ctrl+\ as first byte or Kitty escape sequence)
                    if (!detach_key_disabled and util.isCtrlBackslash(buf[0..n])) {
                        std.log.info("detach key detected", .{});
                        try ipc.appendMessage(gpa, &sock_write_buf, .Detach, "");
                    } else {
                        try appendClientInputMessagesFor(gpa, &sock_write_buf, buf[0..n], &display);
                        if (display.repaint_due) {
                            display.repaint_due = false;
                            display.awaiting_repaint = true;
                            try ipc.appendMessage(gpa, &sock_write_buf, .RefreshSelf, "");
                        }
                    }
                } else {
                    std.log.info("eof stdin", .{});
                    // EOF on stdin
                    return ClientResult{ .kind = .detach, .session_name = null };
                }
            }
        }

        // Handle socket read (incoming Output messages from daemon)
        if (poll_fds.items[1].revents & lib_posix.POLL.IN != 0) {
            const n = read_buf.read(client_sock_fd) catch |err| {
                if (err == error.WouldBlock) continue;
                if (err == error.ConnectionResetByPeer or err == error.BrokenPipe) {
                    return ClientResult{ .kind = .detach, .session_name = null };
                }
                std.log.err("daemon read err={s}", .{@errorName(err)});
                return err;
            };
            if (n == 0) {
                std.log.info("server closed connection", .{});
                // Server closed connection
                return ClientResult{ .kind = .detach, .session_name = null };
            }

            while (read_buf.next()) |msg| {
                switch (msg.header.tag) {
                    .Output => {
                        if (display.paused) {
                            if (msg.payload.len > 0) display.dropped = true;
                        } else if (msg.payload.len > 0) {
                            if (stdout_buf.items.len == 0) gathered_since_ms = monotonicMs();
                            try stdout_buf.appendSlice(gpa, msg.payload);
                            display.awaiting_repaint = false;
                        }
                    },
                    // A daemon too old for `RefreshSelf` repaints every terminal client instead.
                    .Unsupported => if (display.awaiting_repaint) {
                        display.awaiting_repaint = false;
                        try ipc.appendMessage(gpa, &sock_write_buf, .Refresh, "");
                    },
                    .Resize => {
                        // daemon is asking for the client's window size usually in response
                        // to this client being set as leader.
                        const next_size = ipc.getTerminalSize(lib_posix.STDOUT_FILENO);
                        try ipc.appendMessage(
                            gpa,
                            &sock_write_buf,
                            .Resize,
                            std.mem.asBytes(&next_size),
                        );
                    },
                    .Switch => {
                        std.log.info("switch session", .{});
                        // Payload format: "session_name\ncwd" from the daemon
                        const newline_idx = std.mem.indexOfScalar(u8, msg.payload, '\n') orelse {
                            // No cwd provided (backward compat or old daemon)
                            return ClientResult{ .kind = .switch_session, .session_name = try gpa.dupe(u8, msg.payload) };
                        };
                        return ClientResult{
                            .kind = .switch_session,
                            .session_name = try gpa.dupe(u8, msg.payload[0..newline_idx]),
                            .cwd = if (newline_idx + 1 < msg.payload.len) try gpa.dupe(u8, msg.payload[newline_idx + 1 ..]) else null,
                        };
                    },
                    else => {},
                }
            }
        }

        // Handle socket write (flush buffered messages to daemon)
        if (poll_fds.items[1].revents & lib_posix.POLL.OUT != 0) {
            if (sock_write_buf.items.len > 0) {
                const n = lib_posix.write(client_sock_fd, sock_write_buf.items) catch |err| blk: {
                    if (err == error.WouldBlock) break :blk 0;
                    if (err == error.ConnectionResetByPeer or err == error.BrokenPipe) {
                        std.log.info("connection reset or broken pipe", .{});
                        return ClientResult{ .kind = .detach, .session_name = null };
                    }
                    return err;
                };
                if (n > 0) {
                    try sock_write_buf.replaceRange(gpa, 0, n, &[_]u8{});
                }
            }
        }

        // Asked again: output read in this pass may start a new gathering window.
        if (stdout_buf.items.len > 0 and !display.holds(stdout_buf.items.len, gathered_since_ms, typed_at_ms, monotonicMs())) {
            const n = lib_posix.write(lib_posix.STDOUT_FILENO, stdout_buf.items) catch |err| blk: {
                if (err == error.WouldBlock) break :blk 0;
                return err;
            };
            if (n > 0) {
                try stdout_buf.replaceRange(gpa, 0, n, &[_]u8{});
            }
        }

        if (poll_fds.items[1].revents & (lib_posix.POLL.HUP | lib_posix.POLL.ERR | lib_posix.POLL.NVAL) != 0) {
            std.log.info("poll hup|err|nval", .{});
            return ClientResult{ .kind = .detach, .session_name = null };
        }
    }
}

fn initTerminal(gpa: std.mem.Allocator, io: std.Io, size: ipc.Resize, cfg: *const Cfg) !ghostty_vt.Terminal {
    kitty_replay.installPngDecoder();
    return ghostty_vt.Terminal.init(io, gpa, .{
        .cols = size.cols,
        .rows = size.rows,
        .max_scrollback_lines = cfg.max_scrollback_lines,
        .max_scrollback_bytes = null, // Let the line limit control scrollback.
        .kitty_image_storage_limit = kitty_replay.storage_limit,
    });
}

/// dameonLoop is what the daemon runs to send and receive ipc commands from its corresponding
/// clients.  It uses poll() as its non-blocking mechanism.
fn daemonLoop(daemon: *Daemon, gpa: std.mem.Allocator, io: std.Io, server_sock_fd: lib_posix.socket_t, pty_fd: i32) !void {
    std.log.info("daemon started session=<redacted> pty_fd={d}", .{pty_fd});

    try signal.openSignalPipe();
    _ = signal.installWakeHandler(@backingInt(lib_posix.SIG.TERM));
    var poll_fds = try std.ArrayList(lib_posix.pollfd).initCapacity(gpa, 8);
    defer poll_fds.deinit(gpa);

    const init_size = ipc.getTerminalSize(pty_fd);
    var term = try initTerminal(gpa, io, init_size, daemon.cfg);
    defer term.deinit(gpa);
    var vt_stream = term.vtStream();
    defer vt_stream.deinit();
    daemon.pty_fd = pty_fd;
    daemon.term = &term;
    defer daemon.term = null;

    // Carries the tail of the previous PTY read so the task-exit marker
    // search below can see across a read() boundary. Sized to comfortably
    // hold "ZMX_TASK_COMPLETED:" (19 bytes) plus a u8 exit code and CRLF.
    var marker_carry: [32]u8 = undefined;
    var marker_carry_len: usize = 0;

    var had_terminal_client = daemon.hasTerminalClient();

    daemon_loop: while (daemon.running) {
        // If the program asked for focus reports (DECSET 1004), send focus-out
        // when the last attached client leaves and focus-in when one returns,
        // as a terminal would when its window loses/gains focus.
        const has_terminal_client = daemon.hasTerminalClient();
        if (has_terminal_client != had_terminal_client and term.modes.get(.focus_event)) {
            daemon.queuePtyInput(gpa, if (has_terminal_client) "\x1b[I" else "\x1b[O");
        }
        had_terminal_client = has_terminal_client;

        poll_fds.clearRetainingCapacity();

        try poll_fds.append(gpa, .{
            .fd = server_sock_fd,
            .events = lib_posix.POLL.IN,
            .revents = 0,
        });

        var pty_events: i16 = lib_posix.POLL.IN;
        if (daemon.pendingPtyWriteLen() > 0) {
            pty_events |= lib_posix.POLL.OUT;
        }
        try poll_fds.append(gpa, .{
            .fd = pty_fd,
            .events = pty_events,
            .revents = 0,
        });

        try poll_fds.append(gpa, .{ .fd = signal.sig_pipe[0], .events = lib_posix.POLL.IN, .revents = 0 });

        for (daemon.clients.items) |client| {
            var events: i16 = lib_posix.POLL.IN;
            if (client.has_pending_output) {
                events |= lib_posix.POLL.OUT;
            }
            try poll_fds.append(gpa, .{
                .fd = client.socket_fd,
                .events = events,
                .revents = 0,
            });
        }

        // A pending title observation needs a bounded poll so the coalescer's
        // debounce / max-settle / heartbeat deadlines still fire on an
        // otherwise idle session. -1 when nothing is pending.
        var poll_timeout = daemon.pollTimeoutMs(io);
        // A pending write needs a clock tick even when nothing else happens.
        if (daemon.pending_write != null and (poll_timeout < 0 or poll_timeout > 1000)) poll_timeout = 1000;
        _ = try lib_posix.poll(poll_fds.items, poll_timeout);
        try daemon.flushTitleIfDue(gpa, io);
        daemon.flushProgramStatusIfDue(gpa, io);

        if (daemon.pending_write != null) {
            try daemon.checkWriteDeadline(gpa, std.Io.Timestamp.now(io, .awake).toMilliseconds());
        }

        if (poll_fds.items[2].revents & lib_posix.POLL.IN != 0) {
            signal.drainSignalPipe() catch {};
            std.log.info(
                "SIGTERM received, shutting down gracefully session=<redacted>",
                .{},
            );
            break :daemon_loop;
        }

        if (poll_fds.items[0].revents & (lib_posix.POLL.ERR | lib_posix.POLL.HUP | lib_posix.POLL.NVAL) != 0) {
            std.log.err("server socket error revents={d}", .{poll_fds.items[0].revents});
            break :daemon_loop;
        } else if (poll_fds.items[0].revents & lib_posix.POLL.IN != 0) {
            const client_fd = try lib_posix.accept(
                server_sock_fd,
                null,
                null,
                lib_posix.SOCK.NONBLOCK | lib_posix.SOCK.CLOEXEC,
            );
            const client = try gpa.create(Client);
            client.* = Client{
                .alloc = gpa,
                .socket_fd = client_fd,
                .read_buf = try ipc.SocketBuffer.init(gpa),
                .write_buf = undefined,
            };
            // 64KB initial capacity lets ~15 broadcast cycles (N_TTY_BUF_SIZE reads
            // * header) accumulate before the first ArrayList growth. The write
            // buffer is userspace-only: it drains via POLLOUT to the client socket,
            // which has no corresponding kernel-imposed per-write limit.
            client.write_buf = try std.ArrayList(u8).initCapacity(client.alloc, 65536);
            try daemon.clients.append(gpa, client);
            std.log.info(
                "client connected fd={d} total={d}",
                .{ client_fd, daemon.clients.items.len },
            );
        }

        const inp_flags = lib_posix.POLL.IN | lib_posix.POLL.HUP | lib_posix.POLL.ERR | lib_posix.POLL.NVAL;
        if (poll_fds.items[1].revents & inp_flags != 0) {
            // Read from PTY. Buffer is sized to N_TTY_BUF_SIZE (4096): the hard
            // kernel limit for the N_TTY line discipline. A larger buffer doesn't
            // help: each read() from a PTY master returns at most 4096 bytes
            // regardless of the userspace buffer size.
            var buf: [4096]u8 = undefined;
            const n_opt: ?usize = lib_posix.read(pty_fd, &buf) catch |err| blk: {
                if (err == error.WouldBlock) break :blk null;
                break :blk 0;
            };

            if (n_opt) |n| {
                if (n == 0) {
                    // EOF: Shell exited
                    std.log.info("shell exited pty_fd={d}", .{pty_fd});
                    // Let the rest of this poll iteration complete so client
                    // write buffers are flushed via the normal POLLOUT path.
                    // On the next iteration, daemon.running will be false.
                    daemon.running = false;
                } else {
                    // Feed PTY output to terminal emulator for state tracking
                    vt_stream.nextSlice(buf[0..n]);
                    daemon.scanProgramStatus(gpa, io, buf[0..n]);
                    daemon.setPwd(&term);
                    if (term.getTitle()) |title| {
                        try daemon.observeTerminalTitle(gpa, io, title);
                    }
                    daemon.has_pty_output = true;

                    // When no real terminal client has attached yet, respond to
                    // terminal queries (e.g. DA1/DA2) on behalf of the terminal.
                    // This prevents fish from waiting 10s for unanswered queries.
                    // Only clients that sent .Init (a real zmx attach) count,
                    // not a `zmx run` tail-only client.
                    if (!daemon.hasTerminalClient() and
                        daemon.pending_write == null and
                        daemon.pendingPtyWriteLen() < Daemon.PTY_WRITE_BUF_MAX)
                    {
                        util.respondToDeviceAttributes(gpa, &daemon.pty_write_buf, buf[0..n]);
                    }

                    // In run mode, scan output for exit code marker. The marker
                    // can straddle two PTY reads (more likely under a throttled
                    // scheduler, e.g. containers), so prepend the tail carried
                    // over from the previous read before searching.
                    if (daemon.is_task_mode and daemon.task_exit_code == null) {
                        var scan_buf: [marker_carry.len + buf.len]u8 = undefined;
                        @memcpy(scan_buf[0..marker_carry_len], marker_carry[0..marker_carry_len]);
                        @memcpy(scan_buf[marker_carry_len..][0..n], buf[0..n]);
                        const scan_len = marker_carry_len + n;

                        if (try util.findTaskExitMarker(scan_buf[0..scan_len], daemon.task_id)) |exit_code| {
                            daemon.task_exit_code = exit_code;
                            daemon.task_ended_at = @intCast(std.Io.Timestamp.now(io, .real).toSeconds());

                            std.log.info("task completed exit_code={d}", .{exit_code});

                            // Notify connected clients
                            for (daemon.clients.items) |c| {
                                if (!c.wants_output) continue;
                                ipc.appendMessage(gpa, &c.write_buf, .TaskComplete, &[_]u8{exit_code}) catch {};
                                c.has_pending_output = true;
                            }
                        }

                        marker_carry_len = @min(marker_carry.len, scan_len);
                        @memcpy(
                            marker_carry[0..marker_carry_len],
                            scan_buf[scan_len - marker_carry_len .. scan_len],
                        );
                    }

                    try daemon.scanWriteMarkers(gpa, buf[0..n]);

                    // Broadcast data to subscribed clients.
                    // The daemon answered any OSC 7501 feature query above, so
                    // client terminals must not see (and answer) it again.
                    const stripped = program_status.stripQueries(gpa, buf[0..n]);
                    defer if (stripped) |value| gpa.free(value);
                    const broadcast_data = stripped orelse buf[0..n];
                    for (daemon.clients.items) |client| {
                        if (!client.wants_output) continue;
                        client.queueLiveOutput(gpa, broadcast_data) catch |err| {
                            std.log.warn(
                                "failed to buffer output for client err={s}",
                                .{@errorName(err)},
                            );
                        };
                    }
                }
            }
        }

        if (poll_fds.items[1].revents & lib_posix.POLL.OUT != 0) {
            while (daemon.pendingPtyWriteLen() > 0) {
                const n = lib_posix.write(pty_fd, daemon.pendingPtyWriteSlice()) catch |err| {
                    if (err != error.WouldBlock) {
                        // Everything still queued for the pty is thrown away
                        // here, which silently eats already-acked `.Send` /
                        // `.SendAcked` payloads. Log it as an error with the
                        // byte count so the loss is attributable. Session
                        // names stay out of daemon logs on purpose
                        // (CDXC:Telemetry); the log file is named
                        // after this daemon's pid, which identifies it.
                        std.log.err(
                            "pty write failed: {s}; dropped {d} unflushed pty input bytes session=<redacted>",
                            .{ @errorName(err), daemon.pendingPtyWriteLen() },
                        );
                        daemon.clearPtyWriteBuf();
                    }
                    break;
                };
                if (n == 0) break;
                daemon.consumePtyWritten(n);
                if (daemon.pending_write) |*pending| pending.progress_ms = 0;
            }
        }

        var i: usize = daemon.clients.items.len;
        // Only iterate over clients that were present when poll_fds was constructed
        // poll_fds contains [server, pty, sig_pipe, client0, client1, ...]
        // So number of clients in poll_fds is poll_fds.items.len - 3
        const num_polled_clients = poll_fds.items.len - 3;
        if (i > num_polled_clients) {
            // If we have more clients than polled (i.e. we just accepted one), start from the
            // polled ones
            i = num_polled_clients;
        }

        clients_loop: while (i > 0) {
            i -= 1;
            const client = daemon.clients.items[i];
            const revents = poll_fds.items[i + 3].revents;

            if (revents & lib_posix.POLL.IN != 0) {
                const n = client.read_buf.read(client.socket_fd) catch |err| {
                    if (err == error.WouldBlock) continue;
                    std.log.debug(
                        "client read err={s} fd={d}",
                        .{ @errorName(err), client.socket_fd },
                    );
                    const last = daemon.closeClient(gpa, client, i, false);
                    if (last) break :daemon_loop;
                    continue;
                };

                if (n == 0) {
                    // Client closed connection
                    const last = daemon.closeClient(gpa, client, i, false);
                    if (last) break :daemon_loop;
                    continue;
                }

                while (client.read_buf.next()) |msg| {
                    switch (msg.header.tag) {
                        .Input => try daemon.handleInput(gpa, client, msg.payload, nowMs(io)),
                        .Send => daemon.handleSend(gpa, msg.payload),
                        .SendAcked => try daemon.handleSendAcked(gpa, client, msg.payload),
                        .Output => try daemon.handleOutput(gpa, msg.payload, &term, &vt_stream),
                        .Init => try daemon.handleInit(gpa, client, pty_fd, &term, msg.payload),
                        .Switch => try daemon.handleSwitch(gpa, msg.payload),
                        .Resize => try daemon.handleResize(gpa, client, pty_fd, &term, msg.payload),
                        .Detach => {
                            daemon.handleDetach(gpa, client, i);
                            break :clients_loop;
                        },
                        .DetachAll => {
                            daemon.handleDetachAll(gpa);
                            break :clients_loop;
                        },
                        .Kill => {
                            break :daemon_loop;
                        },
                        .Info => try daemon.handleInfo(gpa, client, &term),
                        .LabelGet => try daemon.handleLabelGet(gpa, client),
                        .LabelSet => try daemon.handleLabelSet(gpa, client, msg.payload),
                        .LabelClear => try daemon.handleLabelClear(gpa, client),
                        .EnvGet => try daemon.handleEnvGet(gpa, client),
                        .EnvSet => try daemon.handleEnvSet(gpa, client, msg.payload),
                        .History => try daemon.handleHistory(gpa, client, &term, msg.payload),
                        .Capture => try daemon.handleCapture(gpa, client, &term, msg.payload),
                        .Tail => client.wants_output = true,
                        .Run => try daemon.handleRun(gpa, io, client, msg.payload),
                        .Refresh => try daemon.handleRefresh(gpa, client, &term),
                        .RefreshSelf => daemon.appendVisibleRefresh(gpa, client, &term),
                        .RefreshIfStale => try daemon.handleRefreshIfStale(gpa, client, pty_fd, &term, msg.payload),
                        .PromptEditorCapability => try daemon.handlePromptEditorCapability(gpa, client),
                        .Visibility => try daemon.handleVisibility(gpa, client, msg.payload),
                        .GridInfo => try daemon.handleGridInfo(gpa, client, &term),
                        .ChatClaim => try daemon.handleChatClaim(gpa, client),
                        .TitleSubscribe => try daemon.handleTitleSubscribe(gpa, io, client, &term),
                        .ProgramStatusSubscribe => try daemon.handleProgramStatusSubscribe(gpa, io, client),
                        // Daemon -> client tags. A client never sends these.
                        .Ack, .TaskComplete, .LabelData, .EnvData, .TitleObserved, .SendAck, .ProgramStatus, .Unsupported => {},
                        .Write => try daemon.handleWrite(gpa, client, msg.payload),
                        _ => {
                            std.log.warn(
                                "ignoring unknown IPC tag={d}",
                                .{@backingInt(msg.header.tag)},
                            );
                            ipc.appendMessage(gpa, &client.write_buf, .Unsupported, "") catch {};
                            client.has_pending_output = true;
                        },
                    }
                }
            }

            if (revents & lib_posix.POLL.OUT != 0) {
                // Flush pending output buffers
                const n = lib_posix.write(client.socket_fd, client.pendingWriteSlice()) catch |err| blk: {
                    if (err == error.WouldBlock) break :blk 0;
                    // Error on write, close client
                    const last = daemon.closeClient(gpa, client, i, false);
                    if (last) break :daemon_loop;
                    continue;
                };

                if (n > 0) {
                    client.sent_output = true;
                    client.consumeWritten(n);
                    client.resync_bytes -|= n;
                }

                // Everything queued before the skip has reached the client: send it
                // the current screen and history in place of the output it missed.
                if (client.pendingWriteLen() == 0 and client.resync_pending) {
                    daemon.appendResync(gpa, client, &term);
                }

                if (client.pendingWriteLen() == 0) {
                    client.has_pending_output = false;
                }
            }

            if (revents & (lib_posix.POLL.HUP | lib_posix.POLL.ERR | lib_posix.POLL.NVAL) != 0) {
                // A client that writes and exits (`zmx send`, `zmx run -d`) is
                // reported HUP with part of its message still unread: a pass
                // reads at most 4 KiB. Closing now drops the rest. Leave it to
                // the next pass, which reads on until EOF closes the client.
                if (revents & lib_posix.POLL.IN != 0 and
                    revents & (lib_posix.POLL.ERR | lib_posix.POLL.NVAL) == 0) continue;
                const last = daemon.closeClient(gpa, client, i, false);
                if (last) break :daemon_loop;
            }
        }
    }
}

const ClientResult = struct {
    kind: enum {
        detach,
        switch_session,
    },
    session_name: ?[]const u8,
    cwd: ?[]const u8 = null,
};

/// Client represents each terminal that has connected to a session.
///
/// Multiple Clients can connect to a single session.
pub const Client = struct {
    alloc: std.mem.Allocator,
    socket_fd: i32,
    has_pending_output: bool = false,
    /// True once any byte of `write_buf` reached the socket (see `handleInit`).
    sent_output: bool = false,
    /// True once the client sent .Init, i.e. it is a real attached terminal
    /// that can render an Output repaint.
    is_terminal: bool = false,
    /// Subscribed to Output/TaskComplete: sent .Init, .Run or .Tail. Plumbing
    /// connections (`isPlumbing`) never send those, so they never get either.
    wants_output: bool = false,
    /// True for `zmx watch-title` clients. They are process plumbing, not a
    /// user-visible client: they never receive Output/TaskComplete and are
    /// excluded from the `zmx list` client count.
    is_title_watcher: bool = false,
    /// True for a `.ChatClaim` connection (gxserver holding the chat claim of a
    /// chat shown without a terminal). Plumbing like a title watcher: no Output,
    /// not counted by `zmx list`, never a leader.
    is_chat_claimant: bool = false,
    /// True for a `.ProgramStatusSubscribe` connection (`zmx watch-title`).
    /// Plumbing like a title watcher: no Output, not counted by `zmx list`.
    is_status_watcher: bool = false,
    /// Prompt-editor capability bits this client advertised on .Init.
    /// See `prompt_editor_capability_monaco` / `_code_server`.
    prompt_editor_capabilities: u8 = 0,
    /// CDXC:Zmx 2026-09-03: the last grid this client reported
    /// (Init, Resize, or Visibility payload). `electLeader` applies it without
    /// a `.Resize` round trip.
    last_size: ?ipc.Resize = null,
    /// Explicit terminal/chat/parked claim; input and Init promote to visible.
    visibility: ipc.VisibilityState = .visible,
    /// CDXC:Zmx 2026-09-05 WHY:
    /// Pinning a parked emulator sends SIGWINCH before its OSC can arrive, briefly resizing the shared PTY to 200 even without chat.
    /// Once a client opts into visibility claims, only those ordered claims carry its grid; plain attach clients still use Resize.
    /// SEE-ALSO: apps/desktop/src/terminal_element.rs, server/src/terminal_ws.rs, apps/mobile/app/src/terminal/zmxDisplay.ts.
    uses_visibility_claims: bool = false,
    /// Copy of `Daemon.activity_clock` taken the last time this client
    /// attached, typed, or claimed visibility. Higher = more recent.
    activity: u64 = 0,
    read_buf: ipc.SocketBuffer,
    write_buf: std.ArrayList(u8),
    write_offset: usize = 0,
    /// The escape sequence this client's last read left open while it was not the leader,
    /// kept to be judged with the next read (`Daemon.handleInput`).
    held_input: std.ArrayList(u8) = .empty,
    held_input_at_ms: i64 = 0,
    env_str: ?[]u8 = null,
    /// CDXC:Zmx 2026-11-06: this terminal client fell more than `Daemon.CLIENT_BACKLOG_MAX`
    /// behind, so live output is no longer queued for it; once `write_buf` drains it gets one
    /// snapshot of the screen and its history instead (`Daemon.appendResync`).
    resync_pending: bool = false,
    /// Bytes of the queued resync snapshot still in `write_buf`. They are not backlog: counting
    /// them would skip the client again the moment its snapshot was queued.
    resync_bytes: usize = 0,
    /// Live output dropped since this client started skipping, for the resync log line.
    skipped_bytes: usize = 0,
    /// Set once a stalled non-terminal client hits `NON_TERMINAL_BACKLOG_MAX` so the warning logs once.
    non_terminal_backlog_warned: bool = false,

    pub fn pendingWriteSlice(self: *const Client) []const u8 {
        return self.write_buf.items[self.write_offset..];
    }

    pub fn pendingWriteLen(self: *const Client) usize {
        return self.write_buf.items.len -| self.write_offset;
    }

    pub fn clearWriteBuf(self: *Client) void {
        self.write_buf.clearRetainingCapacity();
        self.write_offset = 0;
    }

    pub fn consumeWritten(self: *Client, n: usize) void {
        self.write_offset += n;
        if (self.write_offset >= self.write_buf.items.len) {
            self.write_buf.clearRetainingCapacity();
            self.write_offset = 0;
            self.non_terminal_backlog_warned = false;
        } else if (self.write_offset >= 64 * 1024 and self.write_offset * 2 >= self.write_buf.items.len) {
            const remaining = self.write_buf.items.len - self.write_offset;
            std.mem.copyForwards(u8, self.write_buf.items[0..remaining], self.write_buf.items[self.write_offset..]);
            self.write_buf.items.len = remaining;
            self.write_offset = 0;
        }
    }

    /// Live output queued for this client and not yet written to its socket.
    pub fn outputBacklog(self: *const Client) usize {
        return self.pendingWriteLen() -| self.resync_bytes;
    }

    /// Queue PTY output, unless this terminal client is too far behind to take it: then it skips
    /// ahead and waits for its resync snapshot (`resync_pending`). Non-terminal `tail` clients get
    /// a much higher hard ceiling so a wedged reader cannot OOM the daemon.
    pub fn queueLiveOutput(self: *Client, gpa: std.mem.Allocator, data: []const u8) !void {
        if (self.is_terminal) {
            if (self.resync_pending) {
                self.skipped_bytes += data.len;
                return;
            }
            if (self.outputBacklog() + data.len > Daemon.CLIENT_BACKLOG_MAX) {
                std.log.info(
                    "client far behind, skipping ahead client_fd={d} backlog={d}",
                    .{ self.socket_fd, self.outputBacklog() },
                );
                self.resync_pending = true;
                self.skipped_bytes = data.len;
                return;
            }
        } else if (self.pendingWriteLen() + data.len > Daemon.NON_TERMINAL_BACKLOG_MAX) {
            if (!self.non_terminal_backlog_warned) {
                self.non_terminal_backlog_warned = true;
                std.log.warn(
                    "non-terminal client backlog cap reached, dropping output client_fd={d} backlog={d}",
                    .{ self.socket_fd, self.pendingWriteLen() },
                );
            }
            return;
        }
        try ipc.appendMessage(gpa, &self.write_buf, .Output, data);
        self.has_pending_output = true;
    }

    /// Process plumbing rather than a user-visible client: never receives
    /// Output or TaskComplete and is left out of client counts.
    pub fn isPlumbing(self: *const Client) bool {
        return self.is_title_watcher or self.is_chat_claimant or self.is_status_watcher;
    }

    pub fn deinit(self: *Client, gpa: std.mem.Allocator) void {
        lib_posix.close(self.socket_fd);
        self.read_buf.deinit();
        self.write_buf.deinit(self.alloc);
        self.held_input.deinit(gpa);
        if (self.env_str) |s| gpa.free(s);
    }

    fn setEnv(self: *Client, gpa: std.mem.Allocator, env_str: []const u8) !void {
        if (self.env_str) |s| gpa.free(s);
        self.env_str = if (env_str.len > 0) try gpa.dupe(u8, env_str) else null;
    }
};

const write_ready_marker = "ZMX_WRITE_READY";
const write_done_marker = "ZMX_WRITE_DONE:";
const write_status_busy = 255;
const write_stall_ms = 60 * 1000;
// A full-screen app may have eaten the command, so READY never comes.
const write_abandon_ms = 10 * 60 * 1000;

/// A `zmx write` waiting on the shell in the session.
const PendingWrite = struct {
    const carry_max = 32;

    client: ?*Client,
    encoded: []u8,
    streaming: bool = false,
    // When the shell last made progress, 0 until the next clock tick.
    progress_ms: i64 = 0,
    // A marker can straddle two PTY reads.
    carry: [carry_max]u8 = undefined,
    carry_len: usize = 0,
};

/// Daemon is responsible for managing a zmx session.
///
/// It holds all the state for a running session.  Instead of a single daemon for all sessions, we
/// create a daemon for every session.  This has some benefits. The ipc communication between
/// session clients and the daemon doesn't need to be tagged with the session name.  If a daemon
/// crashes for one session won't crash all the other sessions.
///
/// Conceptually it's also much simpler to reason about.
pub const Daemon = struct {
    cfg: *Cfg,
    session_name: []const u8,
    socket_path: []const u8,
    // === opt ===
    pty_write_buf: std.ArrayList(u8) = .empty,
    pty_write_offset: usize = 0,
    pending_write: ?PendingWrite = null,
    // Input that arrives during a write: it would land in the file otherwise.
    held_pty_input: std.ArrayList(u8) = .empty,
    kitty_cache: kitty_replay.TransmitCache = .{},
    clients: std.ArrayList(*Client) = .empty,
    labels: std.StringHashMapUnmanaged([]u8) = .empty,
    // This control which client is the leader.  The leader controls terminal state and
    // cols/rows of session.
    leader_client_fd: ?i32 = null,
    running: bool = true,
    pid: i32 = undefined,
    command: ?[]const []const u8 = null,
    /// The session's working directory in OSC 7 form, `file://<host><path>`.
    /// Kept as a URI rather than a path so `zmx list` shows the host, which is
    /// what tells you a session is inside SSH. Points into `cwd_buf` once set,
    /// so a Daemon must not be copied by value after that.
    cwd: []const u8 = "",
    /// The same directory as a path that can be opened: percent-decoding
    /// applied, scheme and host stripped. Empty when the cwd is on another
    /// host, since then it names no directory here and nothing should chdir
    /// into it. Points into `cwd_path_buf`.
    cwd_path: []const u8 = "",
    cwd_buf: [std.fs.max_path_bytes]u8 = undefined,
    cwd_path_buf: [std.fs.max_path_bytes]u8 = undefined,
    has_pty_output: bool = false,
    created_at: u64, // unix timestamp (ns)
    is_task_mode: bool = false, // flag for when session is run as a task
    task_id: [4]u8 = undefined,
    task_exit_code: ?u8 = null, // null = running or n/a, set when task completes
    task_ended_at: ?u64 = null, // timestamp when task exited
    pty_fd: i32 = -1, // set by daemonLoop
    /// The daemon's own terminal, set by daemonLoop. Needed by grid changes
    /// that start from places without a `term` parameter (`closeClient`).
    term: ?*ghostty_vt.Terminal = null,
    /// CDXC:Zmx 2026-09-03: monotonic counter behind
    /// `Client.activity`; bumped on attach, user input, and visible claims.
    activity_clock: u64 = 0,
    shell: []const u8 = "/bin/sh",
    title_coalescer: title_events.Coalescer = .{},
    /// OSC 7501 records of this terminal and the scanner that finds them in
    /// pty output (see program_status.zig).
    program_status: program_status.Store = .{},
    program_status_scanner: program_status.Scanner = .{},
    /// `program_status.generation` last sent to status watchers.
    program_status_sent_generation: u64 = 0,
    program_status_last_emit_ms: i64 = 0,
    program_status_last_exit_check_ms: i64 = 0,
    /// Set by `run()` when this process actually created the session. Lets a
    /// caller tell "created" from "already existed", which `ensureSession`'s
    /// is-daemon-proc return value cannot express on its own.
    created_session: bool = false,
    quiet: bool = false,
    /// `run --foreground`: this process becomes the daemon, no fork (see daemonize()).
    foreground: bool = false,

    /// Create a Daemon. Caller is responsible for freeing all variables passed
    /// into the init fn.
    pub fn init(io: std.Io, cfg: *Cfg, sesh_name: []const u8, socket_path: []const u8) Daemon {
        return .{
            .cfg = cfg,
            .session_name = sesh_name,
            .socket_path = socket_path,
            .created_at = @intCast(std.Io.Timestamp.now(io, .real).toSeconds()),
        };
    }

    pub fn deinit(self: *Daemon, gpa: std.mem.Allocator) void {
        self.clients.deinit(gpa);
        var it = self.labels.iterator();
        while (it.next()) |entry| {
            gpa.free(entry.key_ptr.*);
            gpa.free(entry.value_ptr.*);
        }
        self.labels.deinit(gpa);
        if (self.pending_write) |pending| gpa.free(pending.encoded);
        self.held_pty_input.deinit(gpa);
        self.pty_write_buf.deinit(gpa);
        self.kitty_cache.deinit(gpa);
        self.title_coalescer.deinit(gpa);
        self.program_status.deinit(gpa);
        // socket_path is NOT freed here: init()'s contract says the caller
        // owns everything passed into it, and in the daemon process it is a
        // PRE-fork allocation that must never be freed post-fork (see the
        // CDXC:Zmx comment in run()). The client process
        // frees it via its own defer at the attach call site in main.zig.
    }

    pub fn shutdown(self: *Daemon, gpa: std.mem.Allocator) void {
        std.log.info("shutting down daemon session=<redacted>", .{});
        self.running = false;

        for (self.clients.items) |client| {
            client.deinit(gpa);
            gpa.destroy(client);
        }
        self.clients.clearRetainingCapacity();
    }

    /// Resize the daemon's terminal with prompt_redraw disabled. On resize the
    /// terminal would clear prompt lines expecting the shell to redraw them,
    /// but the shell's redraw goes to the PTY (forwarded to clients), not to
    /// this terminal, so the clearing only corrupts our snapshot state.
    fn resizeTerm(gpa: std.mem.Allocator, term: *ghostty_vt.Terminal, cols: u16, rows: u16) !void {
        const saved = term.flags.shell_redraws_prompt;
        term.flags.shell_redraws_prompt = .false;
        defer term.flags.shell_redraws_prompt = saved;
        try term.resize(gpa, .{ .cols = cols, .rows = rows });
    }

    /// True while a client that sent .Init (a real `zmx attach`) is connected.
    fn hasTerminalClient(self: *const Daemon) bool {
        for (self.clients.items) |c| {
            if (c.is_terminal) return true;
        }
        return false;
    }

    pub fn closeClient(self: *Daemon, gpa: std.mem.Allocator, client: *Client, i: usize, shutdown_on_last: bool) bool {
        const fd = client.socket_fd;
        const was_leader = self.leader_client_fd == client.socket_fd;
        if (was_leader) {
            std.log.info(
                "unsetting leader session=<redacted> fd={d}",
                .{client.socket_fd},
            );
            self.leader_client_fd = null;
        }
        if (self.pending_write) |*pending| {
            if (pending.client == client) pending.client = null;
        }
        client.deinit(gpa);
        gpa.destroy(client);
        _ = self.clients.orderedRemove(i);
        std.log.info("client disconnected fd={d} remaining={d}", .{ fd, self.clients.items.len });
        if (shutdown_on_last and self.clients.items.len == 0) {
            self.shutdown(gpa);
            return true;
        }
        // The leader left: hand the grid to whoever is still looking, or
        // honor a remaining chat claim. Must run after the removal so the departed
        // client is not a candidate.
        if (was_leader) {
            self.electLeader(gpa) catch |err| {
                std.log.warn("leader election failed err={s}", .{@errorName(err)});
            };
        }
        return false;
    }

    /// ensureSession will either create or re-use the daemon used for a session.
    /// It will spin up a unix socket, double-fork the process (so it survives
    /// the terminal dying), and automatically attach the client to the ipc unix
    /// socket.
    ///
    /// The return bool value indicates if the current process is the daemon
    /// or the client since they have different behaviors post-fork.
    ///
    /// E.g. If it's the client process then we need to connect to the unix socket
    /// and run the clientLoop.  If it's the daemon then we need to bail since
    /// the daemonLoop is created inside this fn and when it returns that means
    /// the daemon stopped and needs to exit.
    pub fn ensureSession(self: *Daemon, io: std.Io) !bool {
        const sesh_name = self.session_name;
        std.log.info("ensure session session=<redacted>", .{});
        var dir = try std.Io.Dir.openDirAbsolute(io, self.cfg.socket_dir, .{});
        defer dir.close(io);

        const exists = try socket.sessionExists(io, dir, sesh_name);
        // if daemon is gone then we flip this to true
        var should_create = !exists;

        if (exists) {
            if (ipc.connectSession(self.socket_path)) |fd| {
                lib_posix.close(fd);
                if (self.command != null) {
                    std.log.warn(
                        "session already exists, ignoring command session=<redacted>",
                        .{},
                    );
                }
            } else |err| switch (err) {
                // Daemon is definitively gone: safe to replace.
                error.ConnectionRefused => {
                    socket.cleanupStaleSocket(io, dir, sesh_name);
                    should_create = true;
                },
                // Connect failed for an unusual reason. The check is only to
                // decide create-vs-attach; the socket file exists, so proceed
                // to attach rather than fail or orphan.
                else => {
                    std.log.warn(
                        "connect failed ({s}), proceeding to attach session=<redacted>",
                        .{@errorName(err)},
                    );
                },
            }
        }

        if (!should_create) {
            return false;
        }

        return self.run(io, dir, sesh_name);
    }

    fn run(self: *Daemon, io: std.Io, dir: std.Io.Dir, sesh_name: []const u8) !bool {
        std.log.info("creating session=<redacted>", .{});
        self.created_session = true;
        const server_sock_fd: lib_posix.socket_t = try socket.createSocket(self.socket_path);
        const log_fd = if (log.log_system.file) |f| f.handle else -1;

        var keep_fds_open = [_]i32{ server_sock_fd, dir.handle, log_fd };
        const cmd = try daemonize.createCmdZ(self.shell, self.is_task_mode, self.command);

        // `cwd_path` is the decoded path, and is empty when the cwd is on
        // another host: OSC 7 crosses SSH boundaries, so a session that ssh'd
        // elsewhere reports a directory that does not exist on this machine.
        std.log.info("checking pwd=<redacted> has_local_path={}", .{self.cwd_path.len > 0});
        if (self.cwd_path.len > 0) {
            const pwd_dir = std.Io.Dir.openDirAbsolute(io, self.cwd_path, .{}) catch |err| blk: {
                std.log.warn("failed to open session dir=<redacted> err={s}", .{@errorName(err)});
                break :blk null;
            };
            if (pwd_dir) |pdir| {
                defer std.Io.Dir.close(pdir, io);
                std.log.info("set directory dir=<redacted>", .{});
                try std.process.setCurrentDir(io, pdir);
            }
        }

        const pty_info = daemonize.daemonize(
            sesh_name,
            cmd,
            &keep_fds_open,
            self.foreground,
        ) catch |err| {
            switch (err) {
                error.IsClientProc => {
                    // send a msg to the client that the session was created.
                    if (!self.quiet) {
                        var w_buf: [2048]u8 = undefined;
                        var w = std.Io.File.stdout().writer(io, &w_buf);
                        try w.interface.print("session \"{s}\" created\n", .{sesh_name});
                        try w.interface.flush();
                    }
                    lib_posix.close(server_sock_fd);
                    return false;
                },
                else => {
                    lib_posix.close(server_sock_fd);
                    dir.deleteFile(io, self.session_name) catch {};
                    return err;
                },
            }
        };
        // =======
        // WARNING: cannot use upstream allocator or io after this point since
        // we forked the process and there's a risk of a mutex (e.g. thread-safe
        // allocator) being locked by a thread prior to fork which can cause a
        // deadlock.
        // =======

        self.pid = pty_info.pid;

        var threaded: std.Io.Threaded = .init_single_threaded;
        defer threaded.deinit();
        const new_io = threaded.io();

        { // re-initialize logs under a name that does not leak the session
            // CDXC:Telemetry 2026-05-31-00:18:
            // Users must be able to zip and send zmx log directories without
            // exposing session names. Use the daemon process id in the
            // per-session log filename so support can still correlate
            // child-daemon logs without leaking the user-provided label.
            log.log_system.deinit();
            var log_buf: [4096]u8 = undefined;
            const session_log_name = try std.fmt.bufPrint(
                &log_buf,
                "zmx-daemon-{d}.log",
                .{std.c.getpid()},
            );
            var fba_buf: [4096]u8 = undefined;
            var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
            const session_log_path = try std.fs.path.join(
                fba.allocator(),
                &.{ self.cfg.log_dir, session_log_name },
            );
            const log_mode = std.Io.File.Permissions.fromMode(@intCast(self.cfg.log_mode));
            log.log_system.init(new_io, session_log_path, log_mode) catch {};
        }

        const gpa: std.mem.Allocator = blk: {
            if (builtin.mode == .debug) {
                const GPA = std.heap.DebugAllocator(.{});
                const Static = struct {
                    var gpa: GPA = .{};
                };
                break :blk Static.gpa.allocator();
            }
            break :blk std.heap.c_allocator;
        };

        var daemon_exit_status: u8 = 0;
        daemonLoop(self, gpa, new_io, server_sock_fd, pty_info.master_fd) catch |err| {
            std.log.err("daemon loop failed err={s}", .{@errorName(err)});
            daemon_exit_status = 1;
        };
        if (daemon_exit_status == 0) std.log.info("daemon loop shutdown", .{});

        // Close and unlink the listen socket BEFORE handleKill()'s
        // 500ms SIGHUP->SIGKILL grace sleep. Otherwise a `zmx run`
        // for the same name issued in that window will hang waiting
        // for a connect.
        lib_posix.close(server_sock_fd);
        std.log.info("deleting socket file session=<redacted>", .{});
        dir.deleteFile(new_io, sesh_name) catch |err| {
            std.log.warn("failed to delete socket file err={s}", .{@errorName(err)});
        };
        self.handleKill(gpa, new_io);
        self.deinit(gpa);
        lib_posix.close(pty_info.master_fd);
        _ = lib_posix.waitpid(self.pid, 0);

        // CDXC:Zmx 2026-08-30:
        // The daemon process is the child of daemonize()'s fork and never
        // execs. Zig 0.16's std.process.Init starts a std.Io.Threaded pool
        // before main(), so the client is multi-threaded when it forks, and on
        // macOS 26+ libmalloc therefore keeps the child on its fork-safe
        // fallback allocator (mfm_*) for the child's entire life: the pre-fork
        // xzone heap may have been forked mid-mutation, so free() of any
        // PRE-fork allocation aborts with "BUG IN CLIENT OF LIBMALLOC: not an
        // allocated block". Returning from here would unwind into exactly such
        // frees (main()'s defers on sesh/log_path/cfg and std.start's
        // environ/arena teardown), which SIGTRAP'd the daemon on every single
        // `zmx kill` (156+ crash reports in two days). Post-fork allocations
        // (clients, labels, buffers — everything deinit() still frees above)
        // are fork-child-owned and safe. Pre-fork memory is reclaimed by
        // process exit, so the daemon must leave via exit() and never unwind
        // past this function. The `return true` "is daemon proc" contract this
        // replaces only told callers to unwind straight out anyway.
        lib_posix.exit(daemon_exit_status);
    }

    fn setLeader(self: *Daemon, gpa: std.mem.Allocator, client: *Client) !void {
        std.log.info("setting new leader client_fd={d}", .{client.socket_fd});
        self.leader_client_fd = client.socket_fd;
        if (client.last_size) |resize| {
            // The client already told us its grid: apply it directly.
            _ = try self.applyGridIfChanged(gpa, resize);
            return;
        }
        // Send a resize message to the client so it can send us back their window size
        // so we can resize the pty and ghostty state.
        try ipc.appendMessage(gpa, &client.write_buf, .Resize, "");
        client.has_pending_output = true;
    }

    fn touchActivity(self: *Daemon, client: *Client) void {
        self.activity_clock += 1;
        client.activity = self.activity_clock;
    }

    fn currentGrid(term: *ghostty_vt.Terminal) ipc.Resize {
        return .{
            .rows = @intCast(term.screens.active.pages.rows),
            .cols = @intCast(term.screens.active.pages.cols),
        };
    }

    /// Resize the pty and the daemon terminal to `resize` unless that is
    /// already the grid. Returns whether anything changed.
    fn applyGridIfChanged(self: *Daemon, gpa: std.mem.Allocator, resize: ipc.Resize) !bool {
        const term = self.term orelse return false;
        const current = currentGrid(term);
        if (current.rows == resize.rows and current.cols == resize.cols) return false;
        try self.applyTerminalResize(gpa, self.pty_fd, term, resize);
        return true;
    }

    /// CDXC:Zmx 2026-09-05 DECISION:
    /// User: a client is chat exactly when it would report visible if the session were in terminal view, on screen right now.
    /// Visible terminals always own the PTY; the most recently active visible client wins.
    /// Without a visible client, only a chat claim may widen the grid to at least 200 columns, using the freshest parked rows.
    /// With neither claim, retain the grid unchanged so terminal tab switches do not reflow the agent TUI.
    /// Dropping a chat claim never narrows an unattended grid. Headless sessions still start at 50x200.
    /// SEE-ALSO: apps/desktop/src/terminal_model.rs, server/src/terminal_ws.rs, apps/web/src/terminal/session-terminal.tsx, apps/mobile/app/src/terminal/zmxDisplay.ts.
    fn electLeader(self: *Daemon, gpa: std.mem.Allocator) !void {
        const term = self.term orelse return;
        var visible: ?*Client = null;
        var hidden: ?*Client = null;
        var chat_claim = false;
        for (self.clients.items) |client| {
            if (!client.is_terminal) {
                // A `.ChatClaim` connection: a chat shown without any terminal.
                chat_claim = chat_claim or client.is_chat_claimant;
                continue;
            }
            chat_claim = chat_claim or client.visibility == .chat;
            if (client.visibility != .visible) {
                if (hidden == null or client.activity > hidden.?.activity) hidden = client;
            } else {
                if (visible == null or client.activity > visible.?.activity) visible = client;
            }
        }

        var changed = false;
        if (visible) |client| {
            std.log.info("elected leader client_fd={d}", .{client.socket_fd});
            self.leader_client_fd = client.socket_fd;
            if (client.last_size) |resize| {
                changed = try self.applyGridIfChanged(gpa, resize);
            } else {
                try ipc.appendMessage(gpa, &client.write_buf, .Resize, "");
                client.has_pending_output = true;
            }
        } else {
            self.leader_client_fd = null;
            if (!chat_claim) return;
            const rows: u16 = blk: {
                if (hidden) |client| {
                    if (client.last_size) |resize| break :blk resize.rows;
                }
                break :blk currentGrid(term).rows;
            };
            std.log.info(
                "no displayed client, resting grid rows={d} cols={d} hidden_clients={}",
                .{ rows, ipc.RESTING_GRID_COLS, hidden != null },
            );
            changed = try self.applyGridIfChanged(gpa, .{ .rows = rows, .cols = @max(currentGrid(term).cols, ipc.RESTING_GRID_COLS) });
        }

        if (changed) {
            for (self.clients.items) |client| {
                if (!client.is_terminal) continue;
                self.appendVisibleRefresh(gpa, client, term);
            }
        }
    }

    /// `.Visibility`: the attach client relayed a `ZMX_VISIBLE` / `ZMX_CHAT` / `ZMX_HIDDEN`
    /// OSC. Only terminal clients (those that sent `.Init`) may claim.
    pub fn handleVisibility(self: *Daemon, gpa: std.mem.Allocator, client: *Client, payload: []const u8) !void {
        const visibility = ipc.Visibility.decode(payload) orelse return;
        if (!client.is_terminal) return;
        client.uses_visibility_claims = true;
        client.last_size = visibility.resize;
        if (visibility.state == .visible) {
            client.visibility = .visible;
            self.touchActivity(client);
            std.log.info(
                "client visible, taking leadership client_fd={d} rows={d} cols={d}",
                .{ client.socket_fd, visibility.resize.rows, visibility.resize.cols },
            );
            self.leader_client_fd = client.socket_fd;
            // A claim that changes the grid repaints every client
            // from the daemon's screen, exactly like `refresh-if-stale` when
            // stale: the client's own reflow of the resting-width content and
            // the daemon's reflow diverge otherwise, and a shell prompt never
            // repaints on SIGWINCH by itself.
            if (try self.applyGridIfChanged(gpa, visibility.resize)) {
                const term = self.term orelse return;
                for (self.clients.items) |existing| {
                    if (!existing.is_terminal) continue;
                    self.appendVisibleRefresh(gpa, existing, term);
                }
            }
            return;
        }
        const changed = client.visibility != visibility.state;
        client.visibility = visibility.state;
        std.log.info("client {s} client_fd={d}", .{ @tagName(client.visibility), client.socket_fd });
        if (changed) {
            try self.electLeader(gpa);
        }
    }

    /// `.ChatClaim`: this connection holds a chat claim until it closes (see
    /// `ipc.Tag.ChatClaim`). A terminal client cannot turn into one.
    pub fn handleChatClaim(self: *Daemon, gpa: std.mem.Allocator, client: *Client) !void {
        if (client.is_terminal or client.is_chat_claimant) return;
        client.is_chat_claimant = true;
        std.log.info("chat claim held client_fd={d}", .{client.socket_fd});
        try self.electLeader(gpa);
    }

    /// `.GridInfo`: answer with one JSON object describing the grid, the
    /// leader, and every terminal client. Diagnostics for `zmx grid`.
    pub fn handleGridInfo(self: *Daemon, gpa: std.mem.Allocator, client: *Client, term: *ghostty_vt.Terminal) !void {
        var builder: std.Io.Writer.Allocating = .init(gpa);
        defer builder.deinit();
        const w = &builder.writer;
        const grid = currentGrid(term);
        var chat_claim = false;
        for (self.clients.items) |existing| {
            chat_claim = chat_claim or (existing.is_terminal and existing.visibility == .chat) or existing.is_chat_claimant;
        }
        try w.print(
            "{{\"rows\":{d},\"cols\":{d},\"leader_fd\":{d},\"resting_rows\":{d},\"resting_cols\":{d},\"chat_claim\":{},\"clients\":[",
            .{ grid.rows, grid.cols, self.leader_client_fd orelse -1, ipc.RESTING_GRID_ROWS, ipc.RESTING_GRID_COLS, chat_claim },
        );
        var first = true;
        for (self.clients.items) |existing| {
            if (existing.is_chat_claimant) {
                if (!first) try w.writeByte(',');
                first = false;
                try w.print(
                    "{{\"fd\":{d},\"state\":\"chat\",\"activity\":0,\"last_size\":null,\"kind\":\"chat-claim\"}}",
                    .{existing.socket_fd},
                );
                continue;
            }
            if (!existing.is_terminal) continue;
            if (!first) try w.writeByte(',');
            first = false;
            try w.print(
                "{{\"fd\":{d},\"state\":\"{s}\",\"activity\":{d},\"kind\":\"terminal\",\"last_size\":",
                .{ existing.socket_fd, @tagName(existing.visibility), existing.activity },
            );
            if (existing.last_size) |resize| {
                try w.print("{{\"rows\":{d},\"cols\":{d}}}", .{ resize.rows, resize.cols });
            } else {
                try w.writeAll("null");
            }
            try w.writeByte('}');
        }
        try w.writeAll("]}");
        try ipc.appendMessage(gpa, &client.write_buf, .GridInfo, builder.written());
        client.has_pending_output = true;
    }

    fn getLeaderClient(self: *Daemon) ?*Client {
        for (self.clients.items) |client| {
            if (self.leader_client_fd == client.socket_fd) {
                return client;
            }
        }
        return null;
    }

    const PTY_WRITE_BUF_MAX = 256 * 1024;

    /// CDXC:Zmx 2026-11-06 WHY:
    /// How far a terminal client may fall behind the PTY before it skips ahead. An agent built on
    /// pi-tui (ZCode, Pi) reprints its whole conversation on every width change; over a remote
    /// link every byte of that streamed for minutes after a Chat to Terminal switch (GitHub #429).
    /// A client this far behind stops receiving live output and, once it has drained what was
    /// queued, gets the current screen and history instead, so a flood ends a snapshot's transfer
    /// after the agent stops writing. A local viewer drains far faster than any agent writes and
    /// never reaches it. The attach client stops reading past its own smaller cap
    /// (`CLIENT_STDOUT_BACKLOG_MAX`), which is what keeps a slow link's backlog here.
    pub const CLIENT_BACKLOG_MAX: usize = 1024 * 1024;
    /// Hard ceiling for non-terminal `tail` clients so a wedged reader cannot grow `write_buf` without bound.
    pub const NON_TERMINAL_BACKLOG_MAX: usize = 16 * 1024 * 1024;
    /// Cap for title and program-status plumbing watchers so a wedged watcher cannot grow `write_buf` without bound.
    pub const PLUMBING_BACKLOG_MAX: usize = 256 * 1024;

    pub fn pendingPtyWriteSlice(self: *const Daemon) []const u8 {
        return self.pty_write_buf.items[self.pty_write_offset..];
    }

    pub fn pendingPtyWriteLen(self: *const Daemon) usize {
        return self.pty_write_buf.items.len -| self.pty_write_offset;
    }

    pub fn clearPtyWriteBuf(self: *Daemon) void {
        self.pty_write_buf.clearRetainingCapacity();
        self.pty_write_offset = 0;
    }

    pub fn consumePtyWritten(self: *Daemon, n: usize) void {
        self.pty_write_offset += n;
        if (self.pty_write_offset >= self.pty_write_buf.items.len) {
            self.pty_write_buf.clearRetainingCapacity();
            self.pty_write_offset = 0;
        } else if (self.pty_write_offset >= 64 * 1024 and self.pty_write_offset * 2 >= self.pty_write_buf.items.len) {
            const remaining = self.pty_write_buf.items.len - self.pty_write_offset;
            std.mem.copyForwards(u8, self.pty_write_buf.items[0..remaining], self.pty_write_buf.items[self.pty_write_offset..]);
            self.pty_write_buf.items.len = remaining;
            self.pty_write_offset = 0;
        }
    }

    /// Queue the resync snapshot for a client that skipped live output (`Client.resync_pending`).
    pub fn appendResync(self: *Daemon, gpa: std.mem.Allocator, client: *Client, term: *ghostty_vt.Terminal) void {
        client.resync_pending = false;
        const skipped = client.skipped_bytes;
        client.skipped_bytes = 0;
        if (!self.has_pty_output) return;
        const restore_data = util.serializeResyncStateCached(gpa, term, &self.kitty_cache) orelse return;
        defer gpa.free(restore_data);
        ipc.appendMessage(gpa, &client.write_buf, .Output, restore_data) catch |err| {
            std.log.warn("failed to buffer resync snapshot err={s}", .{@errorName(err)});
            return;
        };
        client.resync_bytes = client.pendingWriteLen();
        client.has_pending_output = true;
        std.log.info(
            "client resynced client_fd={d} skipped_bytes={d} snapshot_bytes={d}",
            .{ client.socket_fd, skipped, restore_data.len },
        );
    }

    /// Queue bytes for the PTY's stdin. Flushed by daemonLoop on POLLOUT.
    /// Drops the payload if the buffer is over cap -- same failure mode as
    /// the old direct-write ptyWrite (drop on EAGAIN), just at a 64x higher
    /// threshold. Capping avoids OOM when the shell stops reading; dropping
    /// new (not old) bytes avoids tearing a partially-accepted sequence.
    fn queuePtyInput(self: *Daemon, gpa: std.mem.Allocator, data: []const u8) void {
        _ = self.queuePtyInputChecked(gpa, data);
    }

    /// Same as `queuePtyInput`, but reports the outcome so `.SendAcked`
    /// senders learn about a drop instead of it living only in this log.
    fn queuePtyInputChecked(
        self: *Daemon,
        gpa: std.mem.Allocator,
        data: []const u8,
    ) ipc.SendAckStatus {
        if (data.len == 0) return .queued;
        const queue = if (self.pending_write != null) &self.held_pty_input else &self.pty_write_buf;
        const pending_len = if (self.pending_write != null) self.held_pty_input.items.len else self.pendingPtyWriteLen();
        if (pending_len + data.len > PTY_WRITE_BUF_MAX) {
            std.log.warn(
                "pty input dropped {d} bytes (buffer full, shell not reading)",
                .{data.len},
            );
            return .dropped_pty_buffer_full;
        }

        // NOTE: for local dev only
        // std.log.debug("buffering pty input data={x}", .{data});

        queue.appendSlice(gpa, data) catch |err| {
            std.log.warn(
                "pty input dropped {d} bytes: {s}",
                .{ data.len, @errorName(err) },
            );
            return .dropped_out_of_memory;
        };
        return .queued;
    }

    /// An open escape sequence is only joined to a read that follows this soon: the two halves
    /// of one answer arrive together, while an Alt+[ typed long ago must not swallow the next key.
    const HELD_INPUT_MAX_AGE_MS: i64 = 2000;
    /// Enough of an open sequence to know which kind it is; the rest of a long one is not kept.
    const HELD_INPUT_MAX: usize = 4096;

    pub fn handleInput(self: *Daemon, gpa: std.mem.Allocator, client: *Client, payload: []const u8, now_ms: i64) !void {
        // NOTE: for local dev only
        // std.log.debug("buffering pty input data={x}", .{payload});

        // The sequence this client's last read left open comes first again.
        var input = payload;
        var joined = false;
        if (client.held_input.items.len > 0) {
            if (now_ms - client.held_input_at_ms <= HELD_INPUT_MAX_AGE_MS) {
                if (client.held_input.appendSlice(gpa, payload)) {
                    input = client.held_input.items;
                    joined = true;
                } else |_| {}
            }
            if (!joined) client.held_input.clearRetainingCapacity();
        }

        // Only a client that is not the leader waits for the rest of a sequence: the leader's
        // bytes all reach the program, in order.
        const is_leader = self.leader_client_fd == client.socket_fd;
        const whole = if (is_leader) input.len else util.unfinishedSequenceStart(input);

        const is_user_input = util.isUserInput(input[0..whole]);
        if (is_user_input) {
            // A keystroke proves someone is at this terminal.
            client.visibility = .visible;
            self.touchActivity(client);
        }

        // client is leader, send entire payload (ansi escape codes + text)
        if (is_leader) {
            self.program_status.noteInput(input);
            self.queuePtyInput(gpa, input);
            client.held_input.clearRetainingCapacity();
            return;
        }

        // check if leader needs to be updated by detecting any user input
        if (is_user_input) {
            try self.setLeader(gpa, client);
            self.program_status.noteInput(input);
            self.queuePtyInput(gpa, input);
            client.held_input.clearRetainingCapacity();
            return;
        }

        // Nothing typed: what this terminal answered is dropped, and a sequence the read left
        // open waits for its end (see `unfinishedSequenceStart`).
        const open = input[whole..@min(input.len, whole + HELD_INPUT_MAX)];
        if (joined) {
            std.mem.copyForwards(u8, client.held_input.items[0..open.len], open);
            client.held_input.shrinkRetainingCapacity(open.len);
        } else {
            client.held_input.clearRetainingCapacity();
            client.held_input.appendSlice(gpa, open) catch {};
        }
        client.held_input_at_ms = now_ms;
    }

    /// Queue input from `zmx send` without changing interactive client leadership.
    pub fn handleSend(self: *Daemon, gpa: std.mem.Allocator, payload: []const u8) void {
        self.program_status.noteInput(payload);
        self.queuePtyInput(gpa, payload);
    }

    /// `.SendAcked` is `.Send` plus a receipt.
    ///
    /// Ghostex's gxserver treats a zero exit from `zmx send` as proof the
    /// agent received the text, so whether the payload made it into the pty
    /// queue has to travel back to the sender. The receipt covers the
    /// enqueue only; the final pty flush happens later in the poll loop.
    ///
    /// An empty payload is the client's capability ping: it queues nothing
    /// and still acks, which is how a new client learns this daemon
    /// understands the tag before it commits a real payload to it.
    pub fn handleSendAcked(
        self: *Daemon,
        gpa: std.mem.Allocator,
        client: *Client,
        payload: []const u8,
    ) !void {
        const status = self.queuePtyInputChecked(gpa, payload);
        if (status == .queued) self.program_status.noteInput(payload);
        try ipc.appendMessage(
            gpa,
            &client.write_buf,
            .SendAck,
            &[_]u8{@intFromEnum(status)},
        );
        client.has_pending_output = true;
    }

    pub fn handleSwitch(self: *Daemon, gpa: std.mem.Allocator, session_name: []const u8) !void {
        for (self.clients.items) |client| {
            if (self.leader_client_fd == client.socket_fd) {
                // Include the daemon's current cwd so the new session can start
                // in the right directory. A remote cwd is left out: it names no
                // directory here, so the new session is better off with the
                // attaching client's own cwd than with a path it cannot enter.
                if (self.cwd.len > 0 and self.cwd_path.len > 0) {
                    var payload = gpa.alloc(u8, session_name.len + 1 + self.cwd.len) catch return;
                    defer gpa.free(payload);
                    @memcpy(payload[0..session_name.len], session_name);
                    payload[session_name.len] = '\n';
                    @memcpy(payload[session_name.len + 1 ..], self.cwd);
                    ipc.appendMessage(gpa, &client.write_buf, .Switch, payload) catch |err| {
                        std.log.warn(
                            "failed to buffer terminal state for client err={s}",
                            .{@errorName(err)},
                        );
                    };
                } else {
                    ipc.appendMessage(gpa, &client.write_buf, .Switch, session_name) catch |err| {
                        std.log.warn(
                            "failed to buffer terminal state for client err={s}",
                            .{@errorName(err)},
                        );
                    };
                }
                client.has_pending_output = true;
                return;
            }
        }
    }

    /// Resize the PTY and the daemon's own terminal to `resize`.
    ///
    /// Extracted from handleInit/handleResize because handleRefreshIfStale
    /// needs the same sequence from a third call site.
    fn applyTerminalResize(
        self: *Daemon,
        gpa: std.mem.Allocator,
        pty_fd: i32,
        term: *ghostty_vt.Terminal,
        resize: ipc.Resize,
    ) !void {
        _ = self;
        var ws = resize.winsize();
        _ = cross.ioctl(pty_fd, cross.TIOCSWINSZ, &ws);
        try resizeTerm(gpa, term, resize.cols, resize.rows);
    }

    pub fn handleInit(
        self: *Daemon,
        gpa: std.mem.Allocator,
        client: *Client,
        pty_fd: i32,
        term: *ghostty_vt.Terminal,
        payload: []const u8,
    ) !void {
        if (payload.len < @sizeOf(ipc.Resize)) return;

        // CDXC:Zmx 2026-10-24 WHY:
        // Pty output broadcast between accept() and this Init is raw output the snapshot below already holds, including device queries the session has answered; a terminal that received it would answer them again. Drop it, but only while nothing has reached the socket yet: frames are written without regard to their boundaries, so a partly written buffer starts mid-frame and dropping its tail would break the client's framing.
        if (!client.is_terminal and !client.sent_output) {
            client.clearWriteBuf();
            client.has_pending_output = false;
        }
        client.is_terminal = true;
        // CDXC:PromptEditor 2026-06-06-16:40: zmx attach clients advertise
        // prompt-editor support explicitly; an omitted capability byte means
        // the machine editor, so inherited shell environment cannot make SSH,
        // mobile, or TUI clients open a host-only popup.
        client.prompt_editor_capabilities = if (payload.len > @sizeOf(ipc.Resize))
            payload[@sizeOf(ipc.Resize)]
        else
            0;
        client.wants_output = true;

        // A client that just attached is being looked at, so it always takes
        // leadership and its grid is applied at once (CDXC:Zmx).
        const resize = std.mem.bytesToValue(ipc.Resize, payload[0..@sizeOf(ipc.Resize)]);
        client.visibility = .visible;
        client.last_size = resize;
        self.touchActivity(client);
        std.log.info("init: new leader client_fd={d}", .{client.socket_fd});
        self.leader_client_fd = client.socket_fd;

        // Resize our terminal (not yet the PTY) to the leader's size before
        // serializing, so the snapshot is laid out for the width the client
        // will render it at instead of being wrapped a second time on arrival.
        // Cursor position stays consistent because it is serialized from the
        // same, already-resized terminal; the PTY is resized below, so the
        // shell's own SIGWINCH redraw still arrives after the snapshot.
        try resizeTerm(gpa, term, resize.cols, resize.rows);

        // Detached startup can finish before the first terminal attaches. Restore
        // its retained output too; this snapshot does not replay device queries.
        if (self.has_pty_output) {
            const cursor = &term.screens.active.cursor;
            std.log.debug(
                "cursor before serialize: x={d} y={d} pending_wrap={}",
                .{ cursor.x, cursor.y, cursor.pending_wrap },
            );
            if (util.serializeTerminalStateCached(gpa, term, &self.kitty_cache)) |term_output| {
                std.log.debug("serialize terminal state", .{});
                defer gpa.free(term_output);
                ipc.appendMessage(gpa, &client.write_buf, .Output, term_output) catch |err| {
                    std.log.warn(
                        "failed to buffer terminal state for client err={s}",
                        .{@errorName(err)},
                    );
                };
                client.has_pending_output = true;
            }
        }

        var ws = resize.winsize();
        _ = cross.ioctl(pty_fd, cross.TIOCSWINSZ, &ws);

        // On attach, deliver SIGWINCH to the foreground process group so
        // incremental renderers (Ink, Claude Code, etc.) know to repaint.
        // If the size changed, TIOCSWINSZ above already sent SIGWINCH; if the size
        // was unchanged, the kernel suppressed it, so signal the pgrp explicitly.
        if (self.has_pty_output) {
            var pgrp: lib_posix.pid_t = 0;
            if (cross.ioctl(pty_fd, cross.TIOCGPGRP, &pgrp) == 0 and pgrp > 0) {
                lib_posix.kill(-pgrp, .WINCH) catch {};
            }
        }

        std.log.debug("init resize rows={d} cols={d}", .{ resize.rows, resize.cols });
    }

    pub fn handleResize(
        self: *Daemon,
        gpa: std.mem.Allocator,
        client: *Client,
        pty_fd: i32,
        term: *ghostty_vt.Terminal,
        payload: []const u8,
    ) !void {
        if (payload.len != @sizeOf(ipc.Resize)) return;
        if (client.uses_visibility_claims) return;
        const resize = std.mem.bytesToValue(ipc.Resize, payload);
        client.last_size = resize;
        if (self.leader_client_fd == null) {
            std.log.info("resize with no leader: sender becomes leader client_fd={d}", .{client.socket_fd});
            self.leader_client_fd = client.socket_fd;
        }
        // only leader can resize
        if (self.leader_client_fd != client.socket_fd) return;

        try self.applyTerminalResize(gpa, pty_fd, term, resize);
        std.log.debug("resize rows={d} cols={d}", .{ resize.rows, resize.cols });
    }

    // ==================================================================
    // Ghostex fork: display refresh, title observation, prompt editor
    // ==================================================================

    fn appendVisibleRefresh(self: *Daemon, gpa: std.mem.Allocator, client: *Client, term: *ghostty_vt.Terminal) void {
        if (!self.has_pty_output) return;
        // A skipping client is about to get a full snapshot; a repaint now would only add backlog.
        if (client.resync_pending) return;
        if (util.serializeVisibleTerminalStateCached(gpa, term, &self.kitty_cache)) |term_output| {
            std.log.debug("serialize visible terminal state", .{});
            defer gpa.free(term_output);
            ipc.appendMessage(gpa, &client.write_buf, .Output, term_output) catch |err| {
                std.log.warn(
                    "failed to buffer visible terminal refresh for client err={s}",
                    .{@errorName(err)},
                );
                return;
            };
            client.has_pending_output = true;
        }
    }

    /// CDXC:Zmx 2026-05-20-09:57: Ghostex refreshes stale zmx-backed
    /// panes by asking the zmx daemon to repaint attached terminal clients from
    /// tracked VT state. This is intentionally an IPC/display operation, never
    /// PTY input, so refresh cannot type escape bytes into the user's shell.
    pub fn handleRefresh(self: *Daemon, gpa: std.mem.Allocator, requesting_client: *Client, term: *ghostty_vt.Terminal) !void {
        var refreshed_count: usize = 0;
        for (self.clients.items) |client| {
            if (!client.is_terminal) continue;
            self.appendVisibleRefresh(gpa, client, term);
            refreshed_count += 1;
        }
        if (refreshed_count == 0) {
            self.appendVisibleRefresh(gpa, requesting_client, term);
        }
        try ipc.appendMessage(gpa, &requesting_client.write_buf, .Ack, "");
        requesting_client.has_pending_output = true;
    }

    /// CDXC:Zmx 2026-06-05-21:27: Mac pane clicks should repair
    /// sessions resized by another client, such as an iPhone attach, without
    /// repainting on every normal terminal click. Compare the caller's current
    /// grid to the daemon VT grid; ACK without Output when they already match
    /// so clicks do not scroll the terminal to the bottom.
    pub fn handleRefreshIfStale(
        self: *Daemon,
        gpa: std.mem.Allocator,
        requesting_client: *Client,
        pty_fd: i32,
        term: *ghostty_vt.Terminal,
        payload: []const u8,
    ) !void {
        if (payload.len != @sizeOf(ipc.Resize)) {
            try ipc.appendMessage(gpa, &requesting_client.write_buf, .Ack, "0");
            requesting_client.has_pending_output = true;
            return;
        }

        const resize = std.mem.bytesToValue(ipc.Resize, payload[0..@sizeOf(ipc.Resize)]);
        const current_rows: u16 = @intCast(term.screens.active.pages.rows);
        const current_cols: u16 = @intCast(term.screens.active.pages.cols);
        const is_stale = resize.rows != current_rows or resize.cols != current_cols;
        if (is_stale) {
            try self.applyTerminalResize(gpa, pty_fd, term, resize);
            for (self.clients.items) |client| {
                if (!client.is_terminal) continue;
                self.appendVisibleRefresh(gpa, client, term);
            }
        }
        try ipc.appendMessage(gpa, &requesting_client.write_buf, .Ack, if (is_stale) "1" else "0");
        requesting_client.has_pending_output = true;
    }

    /// CDXC:PromptEditor 2026-06-06-16:40:
    /// Ctrl+G prompt-editor routing must use the current zmx attach client, not
    /// stale shell environment inherited when the long-lived session was
    /// created. Only a leader client that explicitly advertised support may open
    /// a host editor; every missing or non-advertised client returns "editor" so
    /// TUI, mobile, and plain SSH attaches stay on the machine editor.
    /// CDXC:PromptEditor 2026-06-30-03:11: Non-Monaco zmx clients
    /// advertise "editor" instead of the old gte sentinel because Ctrl+G
    /// fallback now runs the machine's EDITOR/VISUAL command.
    pub fn handlePromptEditorCapability(self: *Daemon, gpa: std.mem.Allocator, client: *Client) !void {
        var capability: []const u8 = "editor";
        if (self.leader_client_fd) |leader_fd| {
            for (self.clients.items) |existing_client| {
                if (existing_client.socket_fd == leader_fd) {
                    if (existing_client.prompt_editor_capabilities & prompt_editor_capability_code_server != 0) {
                        capability = "code-server";
                    } else if (existing_client.prompt_editor_capabilities & prompt_editor_capability_monaco != 0) {
                        capability = "monaco";
                    }
                    break;
                }
            }
        }
        try ipc.appendMessage(gpa, &client.write_buf, .PromptEditorCapability, capability);
        client.has_pending_output = true;
    }

    /// CDXC:SessionStatus 2026-06-01-10:17:
    /// Title watchers should not receive the raw title captured at subscription
    /// time unless zmx has already emitted it as stable. New or restored
    /// surfaces can briefly expose shell/bootstrap titles before the agent
    /// redraws, so the first observed title must pass through the same 1s
    /// debounce and 6s max-settle window as later changes.
    pub fn handleTitleSubscribe(
        self: *Daemon,
        gpa: std.mem.Allocator,
        io: std.Io,
        client: *Client,
        term: *ghostty_vt.Terminal,
    ) !void {
        client.is_title_watcher = true;
        if (self.title_coalescer.lastEmittedTitle()) |title| {
            try self.sendTitleToClient(gpa, client, title);
        }
        if (term.getTitle()) |title| {
            try self.title_coalescer.observe(gpa, title, nowMs(io));
        }
    }

    pub fn observeTerminalTitle(self: *Daemon, gpa: std.mem.Allocator, io: std.Io, title: []const u8) !void {
        try self.title_coalescer.observe(gpa, title, nowMs(io));
    }

    pub fn titlePollTimeoutMs(self: *const Daemon, io: std.Io) i32 {
        return self.title_coalescer.pollTimeoutMs(nowMs(io));
    }

    pub fn flushTitleIfDue(self: *Daemon, gpa: std.mem.Allocator, io: std.Io) !void {
        const title = try self.title_coalescer.takeDue(gpa, nowMs(io));
        if (title) |value| {
            defer gpa.free(value);
            try self.broadcastTitle(gpa, value);
        }
    }

    /// Shortest wait the poll loop may block for: title coalescing deadlines
    /// and the program-status snapshot / exited-process checks.
    pub fn pollTimeoutMs(self: *const Daemon, io: std.Io) i32 {
        const title_timeout = self.titlePollTimeoutMs(io);
        const status_timeout = self.programStatusPollTimeoutMs(nowMs(io));
        if (title_timeout < 0) return status_timeout;
        if (status_timeout < 0) return title_timeout;
        return @min(title_timeout, status_timeout);
    }

    /// Minimum gap between two snapshots, so a program changing state as fast
    /// as it can write costs gxserver at most ten snapshots a second.
    const program_status_min_interval_ms: i64 = 100;
    /// How often working/blocked records are checked against their process
    /// group while nothing else wakes the loop.
    const program_status_exit_check_ms: i64 = 1_000;

    fn programStatusPollTimeoutMs(self: *const Daemon, now_ms: i64) i32 {
        var due: ?i64 = null;
        if (self.program_status.generation != self.program_status_sent_generation and self.hasStatusWatcher()) {
            due = self.program_status_last_emit_ms + program_status_min_interval_ms;
        }
        if (self.program_status.watchesProcesses()) {
            const check_due = self.program_status_last_exit_check_ms + program_status_exit_check_ms;
            due = if (due) |value| @min(value, check_due) else check_due;
        }
        const value = due orelse return -1;
        if (value <= now_ms) return 0;
        return @intCast(@min(value - now_ms, std.math.maxInt(i32)));
    }

    fn hasStatusWatcher(self: *const Daemon) bool {
        for (self.clients.items) |client| if (client.is_status_watcher) return true;
        return false;
    }

    const ProgramStatusHandler = struct {
        daemon: *Daemon,
        gpa: std.mem.Allocator,
        now_ms: i64,

        pub fn onEvent(self: *ProgramStatusHandler, event: program_status.Scanner.Event) void {
            const daemon = self.daemon;
            switch (event) {
                .program_status => |status| {
                    const body = status.body orelse return;
                    var parsed: program_status.Parsed = undefined;
                    switch (program_status.parseBody(body, status.sequence_len, &parsed)) {
                        .query => daemon.queuePtyInput(self.gpa, program_status.queryReply(status.terminator)),
                        .report => daemon.program_status.apply(self.gpa, &parsed, self.now_ms, daemon.foregroundProcessGroup()) catch |err| {
                            std.log.warn("program status report dropped err={s}", .{@errorName(err)});
                        },
                        .ignored => {},
                    }
                },
                .prompt_start => daemon.program_status.onPromptStart(self.gpa, daemon.foregroundProcessGroup(), daemon.pid),
                .full_reset => daemon.program_status.onFullReset(self.gpa),
            }
        }
    };

    /// Feed pty output to the OSC 7501 scanner: store reports, answer the
    /// feature query, and apply the prompt-start and full-reset lifetimes.
    pub fn scanProgramStatus(self: *Daemon, gpa: std.mem.Allocator, io: std.Io, bytes: []const u8) void {
        var handler = ProgramStatusHandler{ .daemon = self, .gpa = gpa, .now_ms = nowMs(io) };
        self.program_status_scanner.feed(bytes, &handler);
    }

    fn foregroundProcessGroup(self: *const Daemon) i32 {
        if (self.pty_fd < 0) return 0;
        var pgrp: lib_posix.pid_t = 0;
        if (cross.ioctl(self.pty_fd, cross.TIOCGPGRP, &pgrp) == 0 and pgrp > 0) return @intCast(pgrp);
        return 0;
    }

    fn processGroupAlive(_: void, pgid: i32) bool {
        lib_posix.kill(-pgid, @enumFromInt(0)) catch |err| return err != error.ProcessNotFound;
        return true;
    }

    /// Drop records of exited processes, then send a snapshot to status
    /// watchers when the records changed and the minimum interval passed.
    pub fn flushProgramStatusIfDue(self: *Daemon, gpa: std.mem.Allocator, io: std.Io) void {
        const now_ms = nowMs(io);
        if (self.program_status.watchesProcesses() and
            now_ms - self.program_status_last_exit_check_ms >= program_status_exit_check_ms)
        {
            self.program_status_last_exit_check_ms = now_ms;
            self.program_status.dropExited(gpa, {}, processGroupAlive);
            self.program_status.dropExitedReporter({}, processGroupAlive);
        }
        if (self.program_status.generation == self.program_status_sent_generation) return;
        if (now_ms - self.program_status_last_emit_ms < program_status_min_interval_ms) return;
        var sent = false;
        for (self.clients.items) |client| {
            if (!client.is_status_watcher) continue;
            self.sendProgramStatus(gpa, client) catch |err| {
                std.log.warn("program status snapshot failed err={s}", .{@errorName(err)});
                continue;
            };
            sent = true;
        }
        // With no watcher nothing is owed: a new subscriber gets a snapshot.
        self.program_status_sent_generation = self.program_status.generation;
        if (sent) self.program_status_last_emit_ms = now_ms;
    }

    fn sendProgramStatus(self: *Daemon, gpa: std.mem.Allocator, client: *Client) !void {
        if (client.pendingWriteLen() >= PLUMBING_BACKLOG_MAX) return;
        var builder: std.Io.Writer.Allocating = .init(gpa);
        defer builder.deinit();
        try self.program_status.writeJson(&builder.writer);
        try ipc.appendMessage(gpa, &client.write_buf, .ProgramStatus, builder.written());
        client.has_pending_output = true;
    }

    /// `.ProgramStatusSubscribe`: answer with the current snapshot at once (it
    /// doubles as the "this daemon speaks OSC 7501" probe reply) and keep the
    /// connection as a status watcher.
    pub fn handleProgramStatusSubscribe(self: *Daemon, gpa: std.mem.Allocator, io: std.Io, client: *Client) !void {
        client.is_status_watcher = true;
        if (self.program_status.watchesProcesses()) {
            self.program_status_last_exit_check_ms = nowMs(io);
            self.program_status.dropExited(gpa, {}, processGroupAlive);
            self.program_status.dropExitedReporter({}, processGroupAlive);
        }
        try self.sendProgramStatus(gpa, client);
    }

    fn broadcastTitle(self: *Daemon, gpa: std.mem.Allocator, title: []const u8) !void {
        for (self.clients.items) |client| {
            if (!client.is_title_watcher) continue;
            try self.sendTitleToClient(gpa, client, title);
        }
    }

    fn sendTitleToClient(self: *Daemon, gpa: std.mem.Allocator, client: *Client, title: []const u8) !void {
        _ = self;
        if (client.pendingWriteLen() >= PLUMBING_BACKLOG_MAX) return;
        try ipc.appendMessage(gpa, &client.write_buf, .TitleObserved, title);
        client.has_pending_output = true;
    }

    pub fn handleDetach(self: *Daemon, gpa: std.mem.Allocator, client: *Client, i: usize) void {
        std.log.info("client detach session=<redacted> fd={d}", .{client.socket_fd});
        _ = self.closeClient(gpa, client, i, false);
    }

    pub fn handleDetachAll(self: *Daemon, gpa: std.mem.Allocator) void {
        std.log.info("detach all clients={d}", .{self.clients.items.len});
        // Go through closeClient so the leader is cleared like any other detach.
        while (self.clients.items.len > 0) {
            const last = self.clients.items.len - 1;
            _ = self.closeClient(gpa, self.clients.items[last], last, false);
        }
        // Nobody is looking any more: rest the grid wide.
        self.leader_client_fd = null;
        self.electLeader(gpa) catch |err| {
            std.log.warn("leader election failed err={s}", .{@errorName(err)});
        };
    }

    pub fn handleKill(self: *Daemon, gpa: std.mem.Allocator, io: std.Io) void {
        std.log.info("kill received session=<redacted>", .{});
        self.shutdown(gpa);
        // gracefully shutdown shell processes, shells tend to ignore SIGTERM so we send SIGHUP
        // instead
        //   https://www.gnu.org/software/bash/manual/html_node/Signals.html
        // negative pid means kill process and children
        std.log.info("sending SIGHUP session=<redacted> pid={d}", .{self.pid});
        lib_posix.kill(-self.pid, lib_posix.SIG.HUP) catch |err| {
            std.log.warn("failed to send SIGHUP to pty child err={s}", .{@errorName(err)});
        };
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(500), .real) catch unreachable;
        lib_posix.kill(-self.pid, lib_posix.SIG.KILL) catch |err| {
            std.log.warn("failed to send SIGKILL to pty child err={s}", .{@errorName(err)});
        };
    }

    pub fn handleInfo(self: *Daemon, gpa: std.mem.Allocator, client: *Client, term: *ghostty_vt.Terminal) !void {
        self.setPwd(term);

        // zeroes() so asBytes() doesn't ship struct padding + unused cmd/cwd
        // tail bytes (daemon stack contents) to clients.
        var info = std.mem.zeroes(ipc.Info);
        info.protocol_version = ipc.PROTOCOL_VERSION;
        // CDXC:SessionStatus 2026-06-01-10:17:
        // gxserver keeps a long-lived title watcher attached to each observed
        // zmx session. That watcher is process plumbing, not a user-visible
        // client, so `zmx list` client counts must ignore it while still
        // excluding this transient Info request.
        var visible_client_count: usize = 0;
        for (self.clients.items) |existing_client| {
            if (!existing_client.isPlumbing()) visible_client_count += 1;
        }
        info.clients_len = if (visible_client_count > 0) visible_client_count - 1 else 0;
        info.pid = self.pid;
        info.created_at = self.created_at;
        info.task_ended_at = self.task_ended_at orelse 0;
        info.task_exit_code = self.task_exit_code orelse 0;

        // Build command string from args, re-quoting args that contain
        // shell-special characters so the displayed command is copy-pasteable.
        const cur_cmd = self.command;
        if (cur_cmd) |args| {
            for (args, 0..) |arg, i| {
                const quoted = if (util.shellNeedsQuoting(arg))
                    util.shellQuote(gpa, arg) catch null
                else
                    null;
                defer if (quoted) |q| gpa.free(q);
                const src = quoted orelse arg;

                const need = src.len + @as(usize, if (i > 0) 1 else 0);
                if (info.cmd_len + need > ipc.MAX_CMD_LEN) {
                    const ellipsis = "...";
                    if (info.cmd_len + ellipsis.len <= ipc.MAX_CMD_LEN) {
                        @memcpy(info.cmd[info.cmd_len..][0..ellipsis.len], ellipsis);
                        info.cmd_len += ellipsis.len;
                    }
                    break;
                }

                if (i > 0) {
                    info.cmd[info.cmd_len] = ' ';
                    info.cmd_len += 1;
                }
                @memcpy(info.cmd[info.cmd_len..][0..src.len], src);
                info.cmd_len += @intCast(src.len);
            }
        }

        info.cwd_len = @intCast(@min(self.cwd.len, ipc.MAX_CWD_LEN));
        @memcpy(info.cwd[0..info.cwd_len], self.cwd[0..info.cwd_len]);

        try ipc.appendMessage(gpa, &client.write_buf, .Info, std.mem.asBytes(&info));
        client.has_pending_output = true;
    }

    pub fn handleHistory(
        self: *Daemon,
        gpa: std.mem.Allocator,
        client: *Client,
        term: *ghostty_vt.Terminal,
        payload: []const u8,
    ) !void {
        self.setPwd(term);
        const format: util.HistoryFormat = if (payload.len > 0)
            @fromBackingInt(@intCast(payload[0]))
        else
            .plain;
        if (util.serializeTerminal(gpa, term, format)) |output| {
            defer gpa.free(output);
            try ipc.appendMessage(gpa, &client.write_buf, .History, output);
            client.has_pending_output = true;
        } else {
            try ipc.appendMessage(gpa, &client.write_buf, .History, "");
            client.has_pending_output = true;
        }
    }

    pub fn handleCapture(
        self: *Daemon,
        gpa: std.mem.Allocator,
        client: *Client,
        term: *ghostty_vt.Terminal,
        payload: []const u8,
    ) !void {
        if (payload.len != @sizeOf(ipc.Capture)) return;
        const request = std.mem.bytesToValue(ipc.Capture, payload);
        const format = std.enums.fromInt(util.HistoryFormat, request.format) orelse return;
        self.setPwd(term);
        const output = util.serializeTerminalRange(gpa, term, format, request.rows);
        defer if (output) |text| gpa.free(text);
        try ipc.appendMessage(gpa, &client.write_buf, .Capture, output orelse "");
        client.has_pending_output = true;
    }

    pub fn handleRun(self: *Daemon, gpa: std.mem.Allocator, io: std.Io, client: *Client, payload: []const u8) !void {
        // Reset task tracking so the new command's exit marker is detected.
        // Without this, a second `zmx run` on the same session is ignored
        // because task_exit_code is still set from the first run.
        self.task_exit_code = null;
        self.task_ended_at = null;
        self.is_task_mode = true;
        self.task_id = util.generateTaskId(io);

        if (payload.len == 0) return;

        client.wants_output = true;
        const cmd = payload;

        // Chain the exit marker with `;` on the same line. `$?` captures the
        // exit code of the command (not the `;`). The sole exception is when
        // the command contains a heredoc (`<<`), the delimiter must be alone
        // on its line, so the marker goes on the next line instead.
        var buf: [1024]u8 = undefined;
        const marker = try util.getTaskExitMarker(&buf, self.task_id);
        var single_buf: [1024]u8 = undefined;
        const single_line_marker = try std.fmt.bufPrint(&single_buf, "; echo {s}$?\r", .{marker});
        var here_buf: [1024]u8 = undefined;
        const heredoc_marker = try std.fmt.bufPrint(&here_buf, "\r\necho {s}$?\r", .{marker});
        const uses_heredoc = std.mem.indexOf(u8, cmd, "<<") != null;

        self.program_status.noteInput("\r");
        if (cmd.len > 0 and cmd[cmd.len - 1] == '\r') {
            self.queuePtyInput(gpa, cmd[0 .. cmd.len - 1]);
        } else {
            self.queuePtyInput(gpa, cmd);
        }
        self.queuePtyInput(gpa, if (uses_heredoc) heredoc_marker else single_line_marker);

        try ipc.appendMessage(gpa, &client.write_buf, .Ack, "");
        client.has_pending_output = true;
        std.log.debug("run command len={d}", .{payload.len});
    }

    /// Store the session's working directory as a plain path.
    ///
    /// Accepts either an OSC 7 value (`file://<host><path>`, percent-encoded)
    /// or a path. Decoding here rather than at each use keeps `zmx list`
    /// printing a path and lets the chdir on session create find directories
    /// whose names needed escaping.
    ///
    /// The value is copied, so callers may pass a temporary.
    pub fn setCwd(self: *Daemon, value: []const u8) void {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        var host_buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
        const hostname = std.posix.gethostname(&host_buf) catch "";
        const cwd = util.parseOsc7Cwd(&buf, value, hostname) orelse {
            std.log.warn("ignoring unusable cwd=<redacted>", .{});
            return;
        };

        // Store the URI form. A caller that handed us a plain path gets one
        // built here, so `cwd` has the same shape no matter the source. A value
        // that already was a URI is kept verbatim, so `list` shows what the
        // shell actually reported.
        self.cwd = if (std.fs.path.isAbsolute(value))
            util.toOsc7Cwd(&self.cwd_buf, value, hostname) orelse return
        else blk: {
            if (value.len > self.cwd_buf.len) return;
            @memcpy(self.cwd_buf[0..value.len], value);
            break :blk self.cwd_buf[0..value.len];
        };

        // Only keep an openable path when it names a directory on this host.
        if (cwd.is_local and cwd.path.len <= self.cwd_path_buf.len) {
            @memcpy(self.cwd_path_buf[0..cwd.path.len], cwd.path);
            self.cwd_path = self.cwd_path_buf[0..cwd.path.len];
        } else {
            self.cwd_path = "";
        }
        std.log.info("set cwd=<redacted> has_local_path={}", .{self.cwd_path.len > 0});
    }

    fn setPwd(self: *Daemon, term: *ghostty_vt.Terminal) void {
        const pwd = term.getPwd() orelse return;
        if (std.mem.eql(u8, self.cwd, pwd)) return;
        self.setCwd(pwd);
    }

    pub fn handleOutput(self: *Daemon, gpa: std.mem.Allocator, payload: []const u8, term: *ghostty_vt.Terminal, vt_stream: anytype) !void {
        vt_stream.nextSlice(payload);
        self.setPwd(term);
        self.has_pty_output = true;
        for (self.clients.items) |client| {
            if (client.isPlumbing()) continue;
            try client.queueLiveOutput(gpa, payload);
        }
        if (self.clients.items.len > 0) {
            lib_posix.kill(self.pid, lib_posix.SIG.WINCH) catch |err| {
                std.log.warn("failed to send SIGWINCH err={s}", .{@errorName(err)});
            };
        }
    }

    pub fn handleWrite(self: *Daemon, gpa: std.mem.Allocator, client: *Client, payload: []const u8) !void {
        // Wire format: [u32 path len][path bytes][file content]
        if (payload.len < @sizeOf(u32)) return error.InvalidPayload;
        const path_len = std.mem.bytesToValue(u32, payload[0..@sizeOf(u32)]);
        if (payload.len < @sizeOf(u32) + path_len) return error.InvalidPayload;
        const file_path = payload[@sizeOf(u32)..][0..path_len];
        const file_content = payload[@sizeOf(u32) + path_len ..];

        if (self.pending_write != null) {
            try ipc.appendMessage(gpa, &client.write_buf, .Ack, &[_]u8{write_status_busy});
            client.has_pending_output = true;
            return;
        }

        const encoded = try gpa.alloc(u8, std.base64.standard.Encoder.calcSize(file_content.len));
        errdefer gpa.free(encoded);
        _ = std.base64.standard.Encoder.encode(encoded, file_content);

        // Inject file creation through the PTY so it works over SSH. The
        // base64 is streamed only after the remote tty is non-canonical: in
        // canonical mode the kernel cuts long lines (4096 on Linux, 1024 on
        // BSD). The empty quotes keep the echoed command from matching the
        // markers. Skip head/base64 for empty files because BSD head rejects
        // `-c 0`.
        if (encoded.len == 0) {
            try self.pty_write_buf.print(
                gpa,
                "sh -c 'if (: >\"$0\");then r=0;else r=1;fi;echo ZMX_WR\"\"ITE_DONE:$r' '{s}'\r",
                .{file_path},
            );
        } else {
            try self.pty_write_buf.print(
                gpa,
                "sh -c 's=$(stty -g);if (: >\"$0\");then stty -icanon -echo;echo ZMX_WR\"\"ITE_READY;" ++
                    "head -c {d}|base64 -d >\"$0\";r=$?;stty \"$s\";else r=1;fi;echo ZMX_WR\"\"ITE_DONE:$r' '{s}'\r",
                .{ encoded.len, file_path },
            );
        }
        self.pending_write = .{ .client = client, .encoded = encoded };
        std.log.debug(
            "write command len={d} file_path=<redacted>",
            .{file_content.len},
        );
    }

    /// End the pending write and let the held input through.
    fn finishWrite(self: *Daemon, gpa: std.mem.Allocator, status: u8) !void {
        const pending = self.pending_write.?;
        gpa.free(pending.encoded);
        self.pending_write = null;

        try self.pty_write_buf.appendSlice(gpa, self.held_pty_input.items);
        self.held_pty_input.clearRetainingCapacity();

        if (pending.client) |c| {
            try ipc.appendMessage(gpa, &c.write_buf, .Ack, &[_]u8{status});
            c.has_pending_output = true;
        }
    }

    /// Give up on a write the shell stopped answering.
    fn checkWriteDeadline(self: *Daemon, gpa: std.mem.Allocator, now_ms: i64) !void {
        const pending = &self.pending_write.?;
        if (pending.progress_ms == 0) pending.progress_ms = now_ms;
        const idle_ms = now_ms - pending.progress_ms;

        if (pending.streaming) {
            if (idle_ms < write_stall_ms) return;
            // Whatever is left would be typed at the shell; held input isn't queued yet.
            self.clearPtyWriteBuf();
            try self.finishWrite(gpa, 1);
            return;
        }

        // The command is still queued, so the shell may run it later: tell the
        // client, but keep the write until then so another can't collide with it.
        if (idle_ms >= write_stall_ms) {
            if (pending.client) |c| {
                try ipc.appendMessage(gpa, &c.write_buf, .Ack, &[_]u8{1});
                c.has_pending_output = true;
                pending.client = null;
            }
        }
        if (idle_ms >= write_abandon_ms) try self.finishWrite(gpa, 1);
    }

    /// Follow a pending write through the shell's output: stream the file
    /// after READY, answer the client after DONE.
    fn scanWriteMarkers(self: *Daemon, gpa: std.mem.Allocator, data: []const u8) !void {
        const pending = if (self.pending_write) |*p| p else return;

        var scan_buf: [PendingWrite.carry_max + 4096]u8 = undefined;
        @memcpy(scan_buf[0..pending.carry_len], pending.carry[0..pending.carry_len]);
        @memcpy(scan_buf[pending.carry_len..][0..data.len], data);
        var rest: []const u8 = scan_buf[0 .. pending.carry_len + data.len];

        if (!pending.streaming) {
            if (std.mem.indexOf(u8, rest, write_ready_marker)) |i| {
                rest = rest[i + write_ready_marker.len ..];
                pending.streaming = true;
                pending.progress_ms = 0;
                try self.pty_write_buf.appendSlice(gpa, pending.encoded);
            }
        }

        // DONE also comes without READY when the file can't be created.
        if (std.mem.indexOf(u8, rest, write_done_marker)) |i| {
            const tail = rest[i + write_done_marker.len ..];
            if (std.mem.indexOfAny(u8, tail, "\r\n")) |end| {
                try self.finishWrite(gpa, std.fmt.parseInt(u8, tail[0..end], 10) catch 1);
                return;
            }
        }

        pending.carry_len = @min(PendingWrite.carry_max, rest.len);
        @memcpy(pending.carry[0..pending.carry_len], rest[rest.len - pending.carry_len ..]);
    }

    fn handleEnvGet(self: *Daemon, gpa: std.mem.Allocator, client: *Client) !void {
        const leader_opt = self.getLeaderClient();
        const payload = if (leader_opt) |leader| leader.env_str orelse "" else "";
        try ipc.appendMessage(gpa, &client.write_buf, .EnvData, payload);
        client.has_pending_output = true;
    }

    fn handleEnvSet(_: *Daemon, gpa: std.mem.Allocator, client: *Client, env_str: []const u8) !void {
        std.log.info("handle env set payload={s}", .{env_str});
        try client.setEnv(gpa, env_str);

        try ipc.appendMessage(gpa, &client.write_buf, .Ack, "");
        client.has_pending_output = true;
    }

    fn handleLabelGet(self: *Daemon, gpa: std.mem.Allocator, client: *Client) !void {
        const out = try label.labelsToU8(gpa, self.labels);
        defer gpa.free(out);
        try ipc.appendMessage(gpa, &client.write_buf, .LabelData, out);
        client.has_pending_output = true;
    }

    fn handleLabelSet(self: *Daemon, gpa: std.mem.Allocator, client: *Client, labels: []const u8) !void {
        std.log.info("handle label set payload_len={d}", .{labels.len});

        var kvs = label.LabelIterator.init(labels);
        while (kvs.next()) |kv| {
            if (kv.value.len == 0) {
                if (self.labels.fetchRemove(kv.key)) |existing| {
                    gpa.free(existing.key);
                    gpa.free(existing.value);
                }
                continue;
            }

            const owned_key = try gpa.dupe(u8, kv.key);
            errdefer gpa.free(owned_key);
            const owned_value = try gpa.dupe(u8, kv.value);
            errdefer gpa.free(owned_value);
            if (try self.labels.fetchPut(gpa, owned_key, owned_value)) |existing| {
                // fetchPut does NOT replace the key in the map, the old
                // key pointer stays. So free the new (unused) key and the
                // old value.
                gpa.free(owned_key);
                gpa.free(existing.value);
            }
        }

        try ipc.appendMessage(gpa, &client.write_buf, .Ack, "");
        client.has_pending_output = true;
    }

    fn handleLabelClear(self: *Daemon, gpa: std.mem.Allocator, client: *Client) !void {
        var it = self.labels.iterator();
        while (it.next()) |entry| {
            gpa.free(entry.key_ptr.*);
            gpa.free(entry.value_ptr.*);
        }
        self.labels.clearRetainingCapacity();
        try ipc.appendMessage(gpa, &client.write_buf, .Ack, "");
        client.has_pending_output = true;
    }
};

test "client loop restores prior signal handlers after the server connection closes" {
    const signals = [_]lib_posix.SIG{ .WINCH, .TERM, .HUP, .INT };
    var previous: [signals.len]lib_posix.Sigaction = undefined;
    const ignored: lib_posix.Sigaction = .{
        .handler = .{ .handler = lib_posix.SIG.IGN },
        .mask = lib_posix.sigemptyset(),
        .flags = 0,
    };
    for (signals, &previous) |sig, *action| {
        lib_posix.sigaction(sig, &ignored, action);
    }
    defer for (signals, &previous) |sig, *action| {
        lib_posix.sigaction(sig, action, null);
    };

    // Closing the peer makes the real client loop finish without a timer or
    // another process. It still installs and removes all its signal handlers.
    var sockets: [2]i32 = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &sockets));
    lib_posix.close(sockets[1]);
    const result = try clientLoop(sockets[0], "", 0);
    try std.testing.expectEqual(.detach, result.kind);
    try std.testing.expectEqual(@as(i32, -1), signal.sig_pipe[0]);
    try std.testing.expectEqual(@as(i32, -1), signal.sig_pipe[1]);
    for (signals) |sig| {
        var action: lib_posix.Sigaction = undefined;
        lib_posix.sigaction(sig, null, &action);
        try std.testing.expectEqual(lib_posix.SIG.IGN, action.handler.handler);
    }
}

test "daemon deinit leaves the caller-owned socket path intact" {
    var cfg = Cfg{ .socket_dir = "", .log_dir = "" };
    var socket_path = "/tmp/zmx-test/socket".*;
    var daemon = Daemon.init(std.testing.io, &cfg, "test", &socket_path);

    daemon.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("/tmp/zmx-test/socket", &socket_path);
}

test "terminal retains the configured scrollback without the default byte cap" {
    const alloc = std.testing.allocator;
    const cfg = Cfg{ .socket_dir = "", .log_dir = "" };
    var term = try initTerminal(alloc, std.testing.io, .{ .cols = 80, .rows = 24 }, &cfg);
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();

    stream.nextSlice("first line\r\n");
    for (1..cfg.max_scrollback_lines) |_| stream.nextSlice("more output\r\n");

    const history = util.serializeTerminal(alloc, &term, .plain) orelse return error.TestUnexpectedNull;
    defer alloc.free(history);
    try std.testing.expect(std.mem.startsWith(u8, history, "first line\n"));

    // Exceed the limit comfortably because Ghostty prunes whole pages.
    for (0..cfg.max_scrollback_lines) |_| stream.nextSlice("more output\r\n");
    stream.nextSlice("latest line\r\n");

    const pruned_history = util.serializeTerminal(alloc, &term, .plain) orelse return error.TestUnexpectedNull;
    defer alloc.free(pruned_history);
    try std.testing.expect(std.mem.indexOf(u8, pruned_history, "first line") == null);
    try std.testing.expect(std.mem.indexOf(u8, pruned_history, "latest line") != null);
}

fn testDaemon() Daemon {
    return .{
        .cfg = undefined,
        .clients = .empty,
        .leader_client_fd = null,
        .session_name = "test",
        .socket_path = "",
        .running = true,
        .pid = 0,
        .created_at = 0,
    };
}

fn testClient(alloc: std.mem.Allocator, fd: i32, is_terminal: bool) !*Client {
    const c = try alloc.create(Client);
    c.* = .{ .alloc = alloc, .socket_fd = fd, .read_buf = try ipc.SocketBuffer.init(alloc), .write_buf = .empty };
    c.is_terminal = is_terminal;
    return c;
}

test "hasTerminalClient follows attach, detach and detach-all" {
    const alloc = std.testing.allocator;
    var daemon = testDaemon();
    defer daemon.clients.deinit(alloc);
    defer daemon.pty_write_buf.deinit(alloc);

    // Real fds (pipes) so Client.deinit's close() is legal.
    const a = try lib_posix.pipe2(.{});
    const b = try lib_posix.pipe2(.{});

    try std.testing.expect(!daemon.hasTerminalClient());

    // A run/send/tail client doesn't count.
    const tail_client = try testClient(alloc, a[0], false);
    try daemon.clients.append(alloc, tail_client);
    try std.testing.expect(!daemon.hasTerminalClient());

    // An attach client does, until it disconnects.
    const term_client = try testClient(alloc, a[1], true);
    try daemon.clients.append(alloc, term_client);
    try std.testing.expect(daemon.hasTerminalClient());
    _ = daemon.closeClient(alloc, tail_client, 0, false);
    try std.testing.expect(daemon.hasTerminalClient());
    _ = daemon.closeClient(alloc, term_client, 0, false);
    try std.testing.expect(!daemon.hasTerminalClient());

    try daemon.clients.append(alloc, try testClient(alloc, b[0], true));
    try daemon.clients.append(alloc, try testClient(alloc, b[1], true));
    daemon.handleDetachAll(alloc);
    try std.testing.expect(!daemon.hasTerminalClient());
    try std.testing.expectEqual(@as(?i32, null), daemon.leader_client_fd);
}

test "a terminal client far behind skips live output and resyncs once drained" {
    const alloc = std.testing.allocator;
    var daemon = testDaemon();
    defer daemon.pty_write_buf.deinit(alloc);
    const fds = try lib_posix.pipe2(.{});
    const viewer = try testClient(alloc, fds[0], true);
    defer {
        viewer.deinit(alloc);
        alloc.destroy(viewer);
    }
    const tail = try testClient(alloc, fds[1], false);
    defer {
        tail.deinit(alloc);
        alloc.destroy(tail);
    }

    const chunk: [64 * 1024]u8 = @splat('x');
    var sent: usize = 0;
    while (!viewer.resync_pending) : (sent += chunk.len) {
        try viewer.queueLiveOutput(alloc, &chunk);
        try tail.queueLiveOutput(alloc, &chunk);
        try std.testing.expect(sent < 2 * Daemon.CLIENT_BACKLOG_MAX);
    }
    const queued = viewer.write_buf.items.len;
    try std.testing.expect(queued <= Daemon.CLIENT_BACKLOG_MAX + 32 * @sizeOf(ipc.Header));

    // Output while skipping is counted, not queued; a non-terminal client keeps every byte.
    for (0..8) |_| {
        try viewer.queueLiveOutput(alloc, &chunk);
        try tail.queueLiveOutput(alloc, &chunk);
    }
    try std.testing.expectEqual(queued, viewer.write_buf.items.len);
    try std.testing.expectEqual(9 * chunk.len, viewer.skipped_bytes);
    try std.testing.expect(!tail.resync_pending);
    try std.testing.expect(tail.write_buf.items.len > Daemon.CLIENT_BACKLOG_MAX + 8 * chunk.len);

    // Drained: the client gets one snapshot of the daemon's terminal instead.
    const cfg = Cfg{ .socket_dir = "", .log_dir = "" };
    var term = try initTerminal(alloc, std.testing.io, .{ .cols = 40, .rows = 5 }, &cfg);
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();
    for (0..20) |i| {
        var line: [32]u8 = undefined;
        stream.nextSlice(try std.fmt.bufPrint(&line, "line {d}\r\n", .{i}));
    }
    daemon.has_pty_output = true;
    viewer.write_buf.clearRetainingCapacity();
    daemon.appendResync(alloc, viewer, &term);
    try std.testing.expect(!viewer.resync_pending);
    try std.testing.expectEqual(@as(usize, 0), viewer.skipped_bytes);
    try std.testing.expectEqual(viewer.write_buf.items.len, viewer.resync_bytes);
    try std.testing.expectEqual(@as(?usize, @sizeOf(ipc.Header)), std.mem.indexOf(u8, viewer.write_buf.items, terminal.resync_prefix));
    try std.testing.expect(std.mem.indexOf(u8, viewer.write_buf.items, "line 0") != null);

    // The queued snapshot is not backlog: the next output is queued normally.
    try viewer.queueLiveOutput(alloc, "after");
    try std.testing.expect(!viewer.resync_pending);
    try std.testing.expect(std.mem.endsWith(u8, viewer.write_buf.items, "after"));
}

test "a resync snapshot restores a client whose stream was cut mid-sequence" {
    const alloc = std.testing.allocator;
    const cfg = Cfg{ .socket_dir = "", .log_dir = "" };
    const size: ipc.Resize = .{ .cols = 40, .rows = 6 };

    var source = try initTerminal(alloc, std.testing.io, size, &cfg);
    defer source.deinit(alloc);
    var source_stream = source.vtStream();
    defer source_stream.deinit();
    for (0..30) |i| {
        var line: [48]u8 = undefined;
        source_stream.nextSlice(try std.fmt.bufPrint(&line, "\x1b[1mhistory {d}\x1b[0m\r\n", .{i}));
    }
    source_stream.nextSlice("prompt> ");

    // A viewer that saw part of an alternate-screen TUI with mouse reporting, cut inside an OSC.
    var viewer = try initTerminal(alloc, std.testing.io, size, &cfg);
    defer viewer.deinit(alloc);
    var viewer_stream = viewer.vtStream();
    defer viewer_stream.deinit();
    viewer_stream.nextSlice("stale output\r\n\x1b[?1049h\x1b[?1000hfullscreen\x1b]0;unterminated title");

    const resync = util.serializeResyncState(alloc, &source) orelse return error.TestUnexpectedNull;
    defer alloc.free(resync);
    viewer_stream.nextSlice(resync);

    try std.testing.expect(viewer.screens.active_key == .primary);
    try std.testing.expect(!viewer.modes.get(.mouse_event_normal));
    try std.testing.expect(!viewer.modes.get(.synchronized_output));
    const want = util.serializeTerminal(alloc, &source, .plain) orelse return error.TestUnexpectedNull;
    defer alloc.free(want);
    const got = util.serializeTerminal(alloc, &viewer, .plain) orelse return error.TestUnexpectedNull;
    defer alloc.free(got);
    try std.testing.expectEqualStrings(want, got);
}

test "send queues PTY input without changing leader" {
    const alloc = std.testing.allocator;
    var daemon = testDaemon();
    daemon.leader_client_fd = 42;
    defer daemon.pty_write_buf.deinit(alloc);

    daemon.handleSend(alloc, "hello");

    try std.testing.expectEqual(@as(?i32, 42), daemon.leader_client_fd);
    try std.testing.expectEqualStrings("hello", daemon.pty_write_buf.items);
}

test "handleEnvGet returns leader client's environment variables including unsets" {
    const alloc = std.testing.allocator;
    var cfg = Cfg{
        .socket_dir = "/tmp",
        .log_dir = "/tmp",
    };

    var daemon = Daemon{
        .cfg = &cfg,
        .clients = .empty,
        .session_name = "test",
        .socket_path = try alloc.dupe(u8, ""),
        .running = true,
        .pid = 0,
        .created_at = 0,
    };
    defer daemon.deinit(alloc);

    const fds1 = try lib_posix.pipe2(.{});
    defer lib_posix.close(fds1[1]);
    var client1 = Client{
        .alloc = alloc,
        .socket_fd = fds1[0],
        .read_buf = try ipc.SocketBuffer.init(alloc),
        .write_buf = std.ArrayList(u8).empty,
    };
    defer client1.deinit(alloc);
    try client1.setEnv(alloc, "DISPLAY=:1\nSSH_AUTH_SOCK=/tmp/ssh-1\nKITTY_LISTEN_ON=unix:/tmp/kitty-1\n-WINDOWID\n");

    const fds2 = try lib_posix.pipe2(.{});
    defer lib_posix.close(fds2[1]);
    var client2 = Client{
        .alloc = alloc,
        .socket_fd = fds2[0],
        .read_buf = try ipc.SocketBuffer.init(alloc),
        .write_buf = std.ArrayList(u8).empty,
    };
    defer client2.deinit(alloc);
    try client2.setEnv(alloc, "SSH_AUTH_SOCK=/tmp/ssh-2\nWINDOWID=12345\nKITTY_LISTEN_ON=unix:/tmp/kitty-2\n-DISPLAY\n");

    const fds_req = try lib_posix.pipe2(.{});
    defer lib_posix.close(fds_req[1]);
    var client_req = Client{
        .alloc = alloc,
        .socket_fd = fds_req[0],
        .read_buf = try ipc.SocketBuffer.init(alloc),
        .write_buf = std.ArrayList(u8).empty,
    };
    defer client_req.deinit(alloc);

    try daemon.clients.append(alloc, &client1);
    try daemon.clients.append(alloc, &client2);

    // No leader yet -> handleEnvGet returns empty string payload
    try daemon.handleEnvGet(alloc, &client_req);
    try std.testing.expect(client_req.write_buf.items.len > 0);
    client_req.write_buf.clearRetainingCapacity();

    // Set client1 as leader
    try daemon.setLeader(alloc, &client1);
    try std.testing.expectEqual(@as(?i32, fds1[0]), daemon.leader_client_fd);
    try daemon.handleEnvGet(alloc, &client_req);
    // Wire message: [Header][Payload]
    const pay1 = client_req.write_buf.items[@sizeOf(ipc.Header)..];
    try std.testing.expectEqualStrings("DISPLAY=:1\nSSH_AUTH_SOCK=/tmp/ssh-1\nKITTY_LISTEN_ON=unix:/tmp/kitty-1\n-WINDOWID\n", pay1);
    client_req.write_buf.clearRetainingCapacity();

    // Switch leader to client2
    try daemon.setLeader(alloc, &client2);
    try std.testing.expectEqual(@as(?i32, fds2[0]), daemon.leader_client_fd);
    try daemon.handleEnvGet(alloc, &client_req);
    const pay2 = client_req.write_buf.items[@sizeOf(ipc.Header)..];
    try std.testing.expectEqualStrings("SSH_AUTH_SOCK=/tmp/ssh-2\nWINDOWID=12345\nKITTY_LISTEN_ON=unix:/tmp/kitty-2\n-DISPLAY\n", pay2);
    client_req.write_buf.clearRetainingCapacity();

    // Client2 updates env
    try daemon.handleEnvSet(alloc, &client2, "DISPLAY=:99\n");
    try daemon.handleEnvGet(alloc, &client_req);
    const pay3 = client_req.write_buf.items[@sizeOf(ipc.Header)..];
    try std.testing.expectEqualStrings("DISPLAY=:99\n", pay3);
}
