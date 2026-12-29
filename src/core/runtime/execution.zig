//! Synchronous thread-local request scope. No reader state is mutated. Nested
//! calls charge both scopes. Joined workers may borrow a parent scope; async
//! tasks must install owned scopes instead. Borrowed parents must outlive join.
const std = @import("std");
pub const Error = error{ SearchCancelled, QueryTooComplex };
threadlocal var active: ?*Scope = null;
pub const Scope = struct {
    parent: ?*Scope = null,
    previous: ?*Scope = null,
    cancelled: ?*const std.atomic.Value(bool),
    max_work: usize,
    work: std.atomic.Value(usize) = .init(0),
    /// Only the owning thread may charge until current() publishes this scope.
    /// Public/manual scopes default to shared for compatibility with callers
    /// that hand their own Scope pointers directly to joined workers.
    local_only: bool = false,
    pub fn enter(self: *Scope) void {
        self.enterWithParent(active);
    }
    pub fn enterWithParent(self: *Scope, parent: ?*Scope) void {
        // Parent links/limits are immutable until all borrowers have joined.
        // TLS restoration uses the local predecessor, never the remote parent.
        self.previous = active;
        self.parent = parent;
        active = self;
    }
    pub fn leave(self: *Scope) void {
        std.debug.assert(active == self);
        active = self.previous;
    }
};
pub fn current() ?*Scope {
    // Publishing a pointer may enable remote joined workers. Promote the full
    // ancestor chain on the owner thread before any such worker can start.
    var cursor = active;
    while (cursor) |scope| : (cursor = scope.parent) {
        // Once shared, readers on joined threads must not write this flag again.
        if (scope.local_only) scope.local_only = false;
    }
    return active;
}

/// Same-thread, callback-free loop only. Never publish the returned pointer.
pub fn borrowCurrent() ?*Scope {
    return active;
}

/// One active work owner during an internal callback-free span. The borrowed
/// root is unshared and unpublished; its stored work is inactive until finish.
/// Do not nest spans, charge Scope in parallel, call out, or publish/enter/leave scopes.
pub const LocalWork = struct {
    scope: *Scope,
    used: usize,
    limit: usize,
    cancelled: ?*const std.atomic.Value(bool),

    pub inline fn charge(self: *LocalWork, amount: usize) Error!void {
        if (self.cancelled) |flag| if (flag.load(.acquire)) return error.SearchCancelled;
        if (amount > self.limit -| self.used) return error.QueryTooComplex;
        self.used += amount;
    }

    /// Flush accumulated local work into every `local_only` scope in the chain
    /// while remaining usable for subsequent charges in the same borrow span.
    pub fn flush(self: *LocalWork) void {
        if (self.used == 0) return;
        const delta = self.used;
        var cursor: ?*Scope = self.scope;
        while (cursor) |sc| : (cursor = sc.parent) {
            sc.work.store(sc.work.load(.monotonic) + delta, .monotonic);
        }
        self.limit -|= delta;
        self.used = 0;
    }

    /// Re-synchronize cached `limit` with the underlying `local_only` scope chain
    /// after direct `charge()` calls occurred while `used == 0` (e.g. after `flush()`).
    pub fn refresh(self: *LocalWork) void {
        std.debug.assert(self.used == 0);
        var min_rem: usize = std.math.maxInt(usize);
        var cursor: ?*Scope = self.scope;
        while (cursor) |sc| : (cursor = sc.parent) {
            const rem = sc.max_work -| sc.work.load(.monotonic);
            if (rem < min_rem) min_rem = rem;
        }
        self.limit = min_rem;
    }

    /// Must run on every normal/error exit, before returning or calling out.
    pub fn finish(self: *LocalWork) void {
        self.flush();
    }
};

/// Borrow a fast local work accumulator for any `local_only` scope whose entire
/// ancestor chain is also `local_only` and shares at most one cancellation flag.
/// Parent/shared scopes keep ordered per-unit atomic charging.
pub fn borrowLocalWork(start: ?*Scope) ?LocalWork {
    const scope = start orelse return null;
    var cursor: ?*Scope = scope;
    var min_rem: usize = std.math.maxInt(usize);
    var shared_cancel: ?*const std.atomic.Value(bool) = null;
    while (cursor) |sc| : (cursor = sc.parent) {
        if (!sc.local_only) return null;
        if (sc.cancelled) |flag| {
            if (shared_cancel) |prev| {
                if (prev != flag) return null;
            } else {
                shared_cancel = flag;
            }
        }
        const rem = sc.max_work -| sc.work.load(.monotonic);
        if (rem < min_rem) min_rem = rem;
    }
    return .{ .scope = scope, .used = 0, .limit = min_rem, .cancelled = shared_cancel };
}
pub fn charge(amount: usize) Error!void {
    return chargeScope(active, amount);
}

/// Charge a borrowed scope inside a synchronous loop that cannot enter/leave
/// scopes or invoke callbacks. Reborrow after allocations/callbacks with borrowCurrent().
/// The scope and its parents must outlive the loop; cancellation remains live.
pub fn chargeScope(start: ?*Scope, amount: usize) Error!void {
    var cursor = start;
    while (cursor) |scope| : (cursor = scope.parent) {
        if (scope.cancelled) |flag| if (flag.load(.acquire)) return error.SearchCancelled;
        var used = scope.work.load(.monotonic);
        if (scope.local_only) {
            if (amount > scope.max_work -| used) return error.QueryTooComplex;
            scope.work.store(used + amount, .monotonic);
            continue;
        }
        while (true) {
            if (amount > scope.max_work -| used) return error.QueryTooComplex;
            if (scope.work.cmpxchgWeak(used, used + amount, .monotonic, .monotonic)) |observed| {
                used = observed;
            } else break;
        }
    }
}

test "execution local work publishes exact ordinary failure and cancellation prefixes" {
    const amounts = [_]usize{ 1, 0, 3, 1, 256, 1 };
    for (0..4) |initial| for (0..265) |limit| {
        var ordinary = Scope{ .cancelled = null, .max_work = limit, .local_only = true, .work = .init(initial) };
        var local = Scope{ .cancelled = null, .max_work = limit, .local_only = true, .work = .init(initial) };
        var work = borrowLocalWork(&local).?;
        var failure: ?Error = null;
        var expected_failure: ?Error = null;
        for (amounts) |amount| chargeScope(&ordinary, amount) catch |err| {
            expected_failure = err;
            break;
        };
        for (amounts) |amount| work.charge(amount) catch |err| {
            failure = err;
            break;
        };
        // The stored count is inactive until this exclusive borrow ends.
        try std.testing.expectEqual(initial, local.work.load(.monotonic));
        work.finish();
        try std.testing.expectEqual(expected_failure, failure);
        try std.testing.expectEqual(ordinary.work.load(.monotonic), local.work.load(.monotonic));
    };
    var cancelled = std.atomic.Value(bool).init(false);
    var root = Scope{ .cancelled = &cancelled, .max_work = 20, .local_only = true };
    var work = borrowLocalWork(&root).?;
    try work.charge(3);
    cancelled.store(true, .release);
    try std.testing.expectError(error.SearchCancelled, work.charge(0));
    work.finish();
    try std.testing.expectEqual(@as(usize, 3), root.work.load(.monotonic));
    // Nested `local_only` parent/child scopes share a `LocalWork` borrow and
    // publish exact cumulative counts to both scopes while honoring tightest limit.
    cancelled.store(false, .release);
    var parent = Scope{ .cancelled = &cancelled, .max_work = 10, .local_only = true, .work = .init(4) };
    root.parent = &parent;
    var nested = borrowLocalWork(&root).?;
    try std.testing.expectEqual(@as(usize, 6), nested.limit);
    try nested.charge(4);
    nested.flush();
    try std.testing.expectEqual(@as(usize, 8), parent.work.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 7), root.work.load(.monotonic));
    try nested.charge(2);
    try std.testing.expectError(error.QueryTooComplex, nested.charge(1));
    nested.finish();
    try std.testing.expectEqual(@as(usize, 10), parent.work.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 9), root.work.load(.monotonic));
    // Shared (`local_only = false`) or differently-cancelled parents still refuse `LocalWork`.
    parent.local_only = false;
    try std.testing.expect(borrowLocalWork(&root) == null);
    var other_cancel = std.atomic.Value(bool).init(false);
    parent.local_only = true;
    parent.cancelled = &other_cancel;
    try std.testing.expect(borrowLocalWork(&root) == null);
    root.parent = null;
    root.enter();
    defer root.leave();
    _ = current();
    try std.testing.expect(borrowLocalWork(&root) == null);
    try std.testing.expect(borrowLocalWork(null) == null);
}

test "execution local scope retains exact work and promotes before publication" {
    var cancelled = std.atomic.Value(bool).init(false);
    var parent = Scope{ .cancelled = &cancelled, .max_work = 8, .local_only = true };
    parent.enter();
    defer parent.leave();
    try charge(3);
    try std.testing.expectEqual(@as(usize, 3), parent.work.load(.monotonic));
    try std.testing.expect(borrowCurrent().?.local_only);
    var child = Scope{ .cancelled = null, .max_work = 4, .local_only = true };
    child.enter();
    defer child.leave();
    try charge(2);
    try std.testing.expectEqual(@as(usize, 5), parent.work.load(.monotonic));
    try std.testing.expect(current() == &child);
    try std.testing.expect(!child.local_only and !parent.local_only);
    try charge(2);
    try std.testing.expectEqual(@as(usize, 7), parent.work.load(.monotonic));
    try std.testing.expectError(error.QueryTooComplex, charge(1));
    try std.testing.expectEqual(@as(usize, 7), parent.work.load(.monotonic));
    cancelled.store(true, .release);
    try std.testing.expectError(error.SearchCancelled, charge(0));
}

test "execution scopes restore parent and isolate nested work limits" {
    var outer = Scope{ .cancelled = null, .max_work = 5 };
    outer.enter();
    defer outer.leave();
    try charge(2);
    {
        var inner = Scope{ .cancelled = null, .max_work = 1 };
        inner.enter();
        defer inner.leave();
        try charge(1);
        try std.testing.expectError(error.QueryTooComplex, charge(1));
    }
    try charge(1);
    try std.testing.expectEqual(@as(usize, 4), outer.work.load(.monotonic));
    try charge(1);
    try std.testing.expectError(error.QueryTooComplex, charge(1));
}

const ScopeJob = struct {
    parent: *Scope,
    ready: *std.atomic.Value(usize),
    start: *std.atomic.Value(bool),
    accepted: usize = 0,
    failure: ?Error = null,
    restored: bool = false,
    fn run(self: *ScopeJob) void {
        var previous = Scope{ .cancelled = null, .max_work = 1 };
        previous.enter();
        defer previous.leave();
        var child = Scope{ .cancelled = null, .max_work = std.math.maxInt(usize) };
        child.enterWithParent(self.parent);
        _ = self.ready.fetchAdd(1, .release);
        while (!self.start.load(.acquire)) std.atomic.spinLoopHint();
        const scope = current();
        while (true) {
            chargeScope(scope, 1) catch |err| {
                self.failure = err;
                break;
            };
            self.accepted += 1;
        }
        child.leave();
        self.restored = current() == &previous;
        charge(1) catch {
            self.restored = false;
        };
    }
};

test "execution joined workers share bounded work and inherit live cancellation" {
    var cancelled = std.atomic.Value(bool).init(false);
    var parent = Scope{ .cancelled = &cancelled, .max_work = 4096, .local_only = true };
    parent.enter();
    defer parent.leave();
    const published = current().?;
    try std.testing.expect(!published.local_only);
    var ready = std.atomic.Value(usize).init(0);
    var start = std.atomic.Value(bool).init(false);
    var jobs = [_]ScopeJob{
        .{ .parent = published, .ready = &ready, .start = &start },
        .{ .parent = published, .ready = &ready, .start = &start },
    };
    var threads: [2]std.Thread = undefined;
    var started: usize = 0;
    defer {
        start.store(true, .release);
        for (threads[0..started]) |thread| thread.join();
    }
    for (&jobs, 0..) |*job, i| {
        threads[i] = try std.Thread.spawn(.{}, ScopeJob.run, .{job});
        started += 1;
    }
    while (ready.load(.acquire) != 2) std.atomic.spinLoopHint();
    start.store(true, .release);
    for (threads[0..started]) |thread| thread.join();
    started = 0;
    try std.testing.expectEqual(@as(usize, 4096), jobs[0].accepted + jobs[1].accepted);
    try std.testing.expectEqual(@as(usize, 4096), parent.work.load(.monotonic));
    for (jobs) |job| {
        try std.testing.expectEqual(error.QueryTooComplex, job.failure.?);
        try std.testing.expect(job.restored);
    }
    try std.testing.expect(current() == &parent);
    // Cancel after the remote child is installed, before its first checkpoint.
    parent.work.store(0, .monotonic);
    ready.store(0, .monotonic);
    start.store(false, .monotonic);
    jobs[0] = .{ .parent = &parent, .ready = &ready, .start = &start };
    threads[0] = try std.Thread.spawn(.{}, ScopeJob.run, .{&jobs[0]});
    started = 1;
    while (ready.load(.acquire) != 1) std.atomic.spinLoopHint();
    cancelled.store(true, .release);
    start.store(true, .release);
    threads[0].join();
    started = 0;
    try std.testing.expectEqual(error.SearchCancelled, jobs[0].failure.?);
    try std.testing.expectEqual(@as(usize, 0), jobs[0].accepted);
    try std.testing.expectEqual(@as(usize, 0), parent.work.load(.monotonic));
    try std.testing.expect(jobs[0].restored);
}

test "execution borrowed scope retains live parent cancellation and exact work limits" {
    var cancelled = std.atomic.Value(bool).init(false);
    var parent = Scope{ .cancelled = &cancelled, .max_work = 6 };
    parent.enter();
    defer parent.leave();
    var child = Scope{ .cancelled = null, .max_work = 20 };
    child.enter();
    defer child.leave();
    const scope = current();
    try chargeScope(scope, 2);
    try chargeScope(scope, 2);
    try std.testing.expectEqual(@as(usize, 4), parent.work.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 4), child.work.load(.monotonic));
    cancelled.store(true, .release);
    try std.testing.expectError(error.SearchCancelled, chargeScope(scope, 2));
    try std.testing.expectEqual(@as(usize, 4), parent.work.load(.monotonic));
    cancelled.store(false, .release);
    try chargeScope(scope, 2);
    try std.testing.expectError(error.QueryTooComplex, chargeScope(scope, 1));
    try std.testing.expectEqual(@as(usize, 6), parent.work.load(.monotonic));
}

test "LocalWork flush and refresh enforce exact budget across direct scope charges" {
    var parent = Scope{ .cancelled = null, .max_work = 10, .local_only = true };
    parent.enter();
    defer parent.leave();
    var child = Scope{ .cancelled = null, .max_work = 20, .local_only = true };
    child.enter();
    defer child.leave();

    var lw = borrowLocalWork(borrowCurrent()).?;
    defer lw.finish();
    try lw.charge(1);
    lw.flush();
    // Simulate direct charge() during tie-key comparison (8 units).
    try charge(8);
    lw.refresh();
    try std.testing.expectEqual(@as(usize, 1), lw.limit);
    try lw.charge(1);
    try std.testing.expectError(error.QueryTooComplex, lw.charge(1));
    lw.finish();
    try std.testing.expectEqual(@as(usize, 10), parent.work.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 10), child.work.load(.monotonic));
}
