//! Forward termination signals to spawned children before jake exits.
//!
//! Without this, Ctrl-C orphans process trees: jake installs no handler, dies
//! on the default disposition, and never touches its children. The terminal's
//! own group-wide SIGINT papers over it for plain recipes, but children that
//! jake deliberately puts in their own process group (`@timeout`, `--web`,
//! anything with a cancellation flag set `child.pgid = 0`) never see it and
//! keep running, reparented to init.
//!
//! jake forwards the signal it received and then re-raises it on itself; it does
//! not escalate to SIGKILL. A child that traps or ignores the signal (`trap ''
//! INT`, `docker run`, `ssh`) therefore survives and is orphaned anyway. That is
//! deliberate — such a child usually traps the signal so it can shut down
//! gracefully, which can take seconds, so killing it outright would strand the
//! cleanup it was doing. The upgrade path, if this ever needs to change, is the
//! double-tap that docker-compose and friends use: forward on the first signal
//! and stay alive, SIGKILL the group on a second one. That needs the main thread
//! to notice a flag while blocked in `child.wait()` (which retries on EINTR, so
//! it wants the CancellationMonitor treatment in executor.zig), and the
//! interrupted path must tear down via `deinitWithoutSavingCache` so an
//! interrupted build is not recorded as fresh.

const std = @import("std");
const builtin = @import("builtin");

const enabled = builtin.os.tag != .windows and builtin.os.tag != .wasi;

/// Live child PIDs. Fixed-size so the signal handler only touches atomics —
/// allocation and locks are not async-signal-safe.
///
/// The bound is on *concurrent* children, which is roughly `-j` plus hooks, so
/// 256 clears a high-core-count box at default `-j` and the `-j 100` test.
/// ponytail: past the limit a child is simply not tracked (the behaviour before
/// this module existed); sizing from `jobs` would mean allocating, and
/// `install()` deliberately runs before args are parsed so an early Ctrl-C is
/// already covered.
var tracked: [256]std.atomic.Value(i32) = @splat(std.atomic.Value(i32).init(0));

/// Set to the received signal number once a handler has begun forwarding.
/// A child spawned after `forward()` already scanned past its slot would
/// otherwise be missed entirely, so `track` consults this and kills its own
/// child instead of relying on a scan that has already gone by.
var terminating: std.atomic.Value(u8) = .init(0);

/// Slot index meaning "not tracked"; passing it to `untrack` is a no-op.
pub const no_slot: usize = std.math.maxInt(usize);

/// Record a freshly spawned child so a signal can reach it. Returns a handle
/// to hand back to `untrack`, or `no_slot` if the child was not tracked.
///
/// The handle is a slot index, not a pid: a pid is recycled the moment it is
/// reaped, so clearing by value can wipe another thread's live child that the
/// kernel handed the same number.
pub fn track(pid: i32) usize {
    if (!enabled or pid <= 0) return no_slot;
    for (&tracked, 0..) |*slot, i| {
        if (slot.cmpxchgStrong(0, pid, .acq_rel, .acquire) == null) {
            // A handler may have run between spawn and here, or scanned past
            // this slot while it was still empty. Either way the signal never
            // reached this child, so deliver it now.
            const sig = terminating.load(.acquire);
            if (sig != 0) {
                killTree(pid, sig);
                slot.store(0, .release);
                return no_slot;
            }
            return i;
        }
    }
    return no_slot;
}

/// Drop a child that has been reaped, by the handle `track` returned, and
/// disarm the handle.
///
/// The handle is consumed rather than copied so a second call cannot clear the
/// slot again: slots are reused, so a stale repeat would wipe whichever child
/// landed there next. Callers therefore pair an eager `untrack` at the reap
/// with a `defer` for the early-return paths, and only one of them does work.
pub fn untrack(handle: *usize) void {
    const slot = handle.*;
    if (!enabled or slot >= tracked.len) return;
    handle.* = no_slot;
    tracked[slot].store(0, .release);
}

/// Signal one child and everything it spawned: its process group first
/// (negative pid) so shell wrappers take their own children down with them,
/// then the child itself in case it never became a group leader.
///
/// Anything <= 1 is rejected. `kill(-1, ...)` means "every process we may
/// signal" and `kill(-0, ...)` means "jake's own process group", so a stray 0
/// or 1 reaching here would take down the session or jake itself. Every kill
/// path in jake routes through this for that guard.
pub fn killTree(pid: i32, sig: u8) void {
    if (!enabled or !signalable(pid)) return;
    std.posix.kill(-pid, sig) catch {};
    std.posix.kill(pid, sig) catch {};
}

/// The "die now, no cleanup" signal, or 0 on platforms with no POSIX signals.
/// Exposed so callers can name it without reaching into `std.posix.SIG`, which
/// does not exist on Windows and would fail analysis there even inside a branch
/// `killTree` ignores.
pub const sigkill: u8 = if (enabled) std.posix.SIG.KILL else 0;

/// Whether `pid` is safe to use as a kill target. Split out so the guard can be
/// tested directly: a test that actually called `killTree(1, SIGKILL)` would
/// take down the developer's session the moment the guard regressed.
fn signalable(pid: i32) bool {
    return pid > 1;
}

/// Wait and reap one child while honoring a run's cancellation flag. The child
/// must have its own process group on POSIX when cancellation is enabled.
/// Consume the signal-table handle at reap and join the monitor before return.
pub fn waitForChild(child: *std.process.Child, signal_slot: *usize, running: ?*std.atomic.Value(bool)) !std.process.Child.Term {
    defer untrack(signal_slot);
    const flag = running orelse return child.wait();
    const Monitor = struct {
        running: *std.atomic.Value(bool),
        id: std.process.Child.Id,
        done: std.atomic.Value(bool) = .init(false),
        wake_event: std.Thread.ResetEvent = .{},

        fn run(monitor: *@This()) void {
            while (!monitor.done.load(.acquire)) {
                if (!monitor.running.load(.acquire)) {
                    if (monitor.done.load(.acquire)) return;
                    if (builtin.os.tag == .windows) {
                        std.os.windows.TerminateProcess(monitor.id, 1) catch {};
                    } else if (enabled) {
                        killTree(monitor.id, sigkill);
                    }
                    return;
                }
                monitor.wake_event.timedWait(10 * std.time.ns_per_ms) catch {};
            }
        }
    };
    var monitor = Monitor{ .running = flag, .id = child.id };
    if (builtin.os.tag == .windows) {
        const windows = std.os.windows;
        const process = windows.GetCurrentProcess();
        if (windows.kernel32.DuplicateHandle(process, child.id, process, &monitor.id, 0, windows.FALSE, windows.DUPLICATE_SAME_ACCESS) == 0) {
            _ = child.kill() catch {};
            return error.SystemResources;
        }
    }
    defer if (builtin.os.tag == .windows) std.os.windows.CloseHandle(monitor.id);
    const thread = std.Thread.spawn(.{}, Monitor.run, .{&monitor}) catch |err| {
        if (enabled) killTree(child.id, sigkill);
        _ = child.kill() catch {};
        return err;
    };
    defer {
        monitor.done.store(true, .release);
        monitor.wake_event.set();
        thread.join();
    }
    const term = try child.wait();
    monitor.done.store(true, .release);
    monitor.wake_event.set();
    untrack(signal_slot);
    return term;
}

/// Forward `sig` to every live child.
fn forward(sig: u8) void {
    for (&tracked) |*slot| {
        const pid = slot.load(.acquire);
        if (pid <= 0) continue;
        killTree(pid, sig);
    }
}

fn handler(sig: i32) callconv(.c) void {
    const signo: u8 = @intCast(sig);
    // Publish before scanning, so a child tracked concurrently with the scan
    // gets signalled by its own thread rather than silently missed.
    terminating.store(signo, .release);
    forward(signo);

    // Restore the default disposition and re-raise, so jake's own exit status
    // reports the signal the way every other well-behaved program does.
    const restore = std.posix.Sigaction{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(signo, &restore, null);
    std.posix.raise(signo) catch {};
}

/// Install handlers for the signals that mean "stop now". Safe to call twice.
pub fn install() void {
    if (!enabled) return;
    const signos = [_]u8{ std.posix.SIG.INT, std.posix.SIG.TERM, std.posix.SIG.HUP };

    // Block the siblings while a handler runs. Without this a SIGTERM landing
    // mid-SIGINT nests a second handler, whose re-raise kills jake before the
    // outer one restores its own default disposition.
    var mask = std.posix.sigemptyset();
    for (signos) |sig| std.posix.sigaddset(&mask, sig);

    const act = std.posix.Sigaction{
        .handler = .{ .handler = handler },
        .mask = mask,
        .flags = 0,
    };
    for (signos) |sig| std.posix.sigaction(sig, &act, null);
}

test "killTree refuses pids that would widen the blast radius" {
    // 0 means jake's own process group and 1 means every process we may
    // signal, so neither may ever reach kill(2). Garbage pids reaching
    // killTree is the whole reason it exists.
    try std.testing.expect(!signalable(0));
    try std.testing.expect(!signalable(1));
    try std.testing.expect(!signalable(-1));
    try std.testing.expect(!signalable(std.math.minInt(i32)));

    try std.testing.expect(signalable(2));
    try std.testing.expect(signalable(4242));
    try std.testing.expect(signalable(std.math.maxInt(i32)));
}

test "track returns distinct slots and untrack frees them" {
    if (!enabled) return error.SkipZigTest;
    for (&tracked) |*slot| slot.store(0, .release);
    defer for (&tracked) |*slot| slot.store(0, .release);

    var a = track(111);
    const b = track(222);
    try std.testing.expectEqual(@as(usize, 0), a);
    try std.testing.expectEqual(@as(usize, 1), b);
    try std.testing.expectEqual(@as(i32, 111), tracked[0].load(.acquire));
    try std.testing.expectEqual(@as(i32, 222), tracked[1].load(.acquire));

    untrack(&a);
    try std.testing.expectEqual(@as(i32, 0), tracked[0].load(.acquire));
    try std.testing.expectEqual(@as(i32, 222), tracked[1].load(.acquire));

    // The freed slot is reused by the next child.
    try std.testing.expectEqual(@as(usize, 0), track(333));
    try std.testing.expectEqual(@as(i32, 333), tracked[0].load(.acquire));

    // Invalid pids are ignored rather than occupying a slot.
    try std.testing.expectEqual(no_slot, track(0));
    try std.testing.expectEqual(no_slot, track(-5));
    try std.testing.expectEqual(@as(i32, 0), tracked[2].load(.acquire));
}

test "a repeated untrack cannot clear the child that reused the slot" {
    if (!enabled) return error.SkipZigTest;
    for (&tracked) |*slot| slot.store(0, .release);
    defer for (&tracked) |*slot| slot.store(0, .release);

    // Thread A tracks pid 4242, reaps it, and frees its slot.
    var a = track(4242);
    untrack(&a);
    try std.testing.expectEqual(no_slot, a);

    // Thread B spawns a child that lands in the slot A just freed - and that
    // the kernel may even have handed the same recycled pid.
    var b = track(4242);
    try std.testing.expectEqual(@as(usize, 0), b);

    // A's deferred second untrack must be inert, not clear B's live child.
    untrack(&a);
    try std.testing.expectEqual(@as(i32, 4242), tracked[b].load(.acquire));

    untrack(&b);
    try std.testing.expectEqual(@as(i32, 0), tracked[0].load(.acquire));
}

test "track is a no-op once every slot is full" {
    if (!enabled) return error.SkipZigTest;
    for (&tracked, 0..) |*slot, i| slot.store(@intCast(i + 2), .release);
    defer for (&tracked) |*slot| slot.store(0, .release);

    try std.testing.expectEqual(no_slot, track(9999)); // must not overwrite
    for (&tracked, 0..) |*slot, i| {
        try std.testing.expectEqual(@as(i32, @intCast(i + 2)), slot.load(.acquire));
    }
}

test "a child tracked after the handler fired is not left in the table" {
    if (!enabled) return error.SkipZigTest;
    for (&tracked) |*slot| slot.store(0, .release);
    terminating.store(std.posix.SIG.INT, .release);
    defer {
        terminating.store(0, .release);
        for (&tracked) |*slot| slot.store(0, .release);
    }

    // pid 1 is rejected by kill(), so this exercises the bookkeeping without
    // signalling anything real: the slot is claimed, then released again.
    try std.testing.expectEqual(no_slot, track(1));
    try std.testing.expectEqual(@as(i32, 0), tracked[0].load(.acquire));
}
