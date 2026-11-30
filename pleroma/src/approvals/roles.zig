//! The GitHub lines appended to archon.md and familiar.md while approvals is on (spec
//! section 8), as billing's API section is: which actions go through Pleroma, and that
//! the result comes by mail. The gate-only texts stand in while requests are off: the
//! user does those actions by hand.

pub const archon_approvals: []const u8 = @embedFile("archon-approvals.md");
pub const familiar_approvals: []const u8 = @embedFile("familiar-approvals.md");
pub const archon_gate_only: []const u8 = @embedFile("archon-gate-only.md");
pub const familiar_gate_only: []const u8 = @embedFile("familiar-gate-only.md");
