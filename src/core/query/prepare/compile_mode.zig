//! Compile-time score demand and child execution policy. No query state is owned here.
pub const Mode = enum {
    scored,
    membership,
    child_scored,
    child_membership,
    field_membership,
    retained_scored,
    retained_membership,
    pub fn needsScores(comptime mode: Mode) bool {
        return mode == .scored or mode == .child_scored or mode == .retained_scored;
    }
    pub fn isRetained(comptime mode: Mode) bool {
        return mode == .retained_scored or mode == .retained_membership;
    }
    pub fn buffersScores(comptime mode: Mode) bool {
        // Membership streams and field windows share score-free fill.
        // Retained replay keeps its existing scalar/window score policy.
        return mode.needsScores() or mode.isRetained();
    }
    pub fn forMembership(comptime mode: Mode) Mode {
        if (mode == .field_membership) return mode;
        return if (isRetained(mode)) .retained_membership else .child_membership;
    }
    pub fn forChild(comptime mode: Mode) Mode {
        if (mode == .field_membership) return mode;
        if (isRetained(mode)) return mode;
        return if (needsScores(mode)) .child_scored else .child_membership;
    }

    pub fn allowsCompetition(comptime mode: Mode) bool {
        // Field collection owns numeric competition. Its generic union uses
        // borrowed windows, whose buffered children must not enter a score pivot.
        return mode == .scored;
    }
    pub fn allowsStreaming(comptime mode: Mode) bool {
        // Generic field unions reuse the lazy, segment-owned borrowed window.
        // Native term transports are selected earlier by lowerUnion.
        return !isRetained(mode) and mode != .child_scored and mode != .field_membership;
    }
};
