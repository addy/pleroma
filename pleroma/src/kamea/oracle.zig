//! The oracle: Engineering Oblique Strategies, an unbiased lot over caller
//! options, and seeds. Pure: entropy comes in through types.Entropy.
//!
//! The 81 strategies are original prompts for software work, one per value
//! 1..81 of the largest square, so an n-square reads strategies 1..n².
//! See docs/superpowers/specs/2026-11-27-quantum-kamea-design.md.

const std = @import("std");
const types = @import("types.zig");

/// Engineering Oblique Strategies: strategies[v - 1] belongs to value v.
pub const strategies = [81][]const u8{
    "Delete the cleverest line.",
    "Write the test that would have caught the last bug.",
    "Name the thing you keep calling 'it'.",
    "Read the error message again, slowly.",
    "Shrink the diff until it fits in your head.",
    "Ask what the caller actually needs.",
    "Print the value you are sure about.",
    "Remove one dependency today.",
    "Replace the boolean flag with two functions.",
    "Draw the data flow on paper.",
    "Find the oldest TODO and settle it.",
    "Run it on the slowest machine you have.",
    "Turn the comment into a test.",
    "Time it before you speed it up.",
    "Write the error message the user will read first.",
    "Undo your last three changes and compare.",
    "Explain it to someone outside the team.",
    "Let the compiler find the call sites.",
    "Give the bad case its own type.",
    "Split the function where you paused to think.",
    "Pick the boring library.",
    "Cut the scope in half and ship that.",
    "Log less, but log the cause.",
    "Read the code you are about to call.",
    "Check what happens with zero items.",
    "Try an input twice as large.",
    "Write down what you assumed.",
    "Rename the file to say what it does.",
    "Follow one request from end to end.",
    "Stop and commit what works.",
    "Throw the prototype away.",
    "Look for the second copy of this code.",
    "Ask who gets paged when this breaks.",
    "Make the slow path visible.",
    "Pin the version and note why.",
    "Ship it behind a switch.",
    "Count the states and draw each one.",
    "Unplug the network and watch.",
    "Write the release note first.",
    "Doubt the test that has never failed.",
    "Return early and flatten the nesting.",
    "Move the constant to where it is used.",
    "Choose the name a newcomer would search for.",
    "Read the diff as a stranger would.",
    "Fix the flaky test before the feature.",
    "Trust the type and delete the check.",
    "Check the clock, the locale and the time zone.",
    "Hold the lock for less time.",
    "Make the default the safe choice.",
    "Remove the option nobody sets.",
    "Reproduce it before you fix it.",
    "Ask what this looks like in a year.",
    "Write the smallest program that fails.",
    "Move the I/O to the edge.",
    "Keep allocation out of the hot path.",
    "Find out who else reads this file.",
    "Check the return value you ignored.",
    "Run the old path and the new side by side.",
    "Write the migration and the way back.",
    "Bound every queue and every retry.",
    "Give each error a code, not a story.",
    "Test the failure, not only the success.",
    "Read the notes from the last outage.",
    "Sketch the design tonight; decide tomorrow.",
    "Do the manual step once, then script it.",
    "Mark the boundary between yours and theirs.",
    "Make the build say what it did.",
    "Inline the abstraction that has one user.",
    "Document the function you fear.",
    "Watch it in the debugger, not in your head.",
    "Pair with the person who wrote it.",
    "Fuzz the parser for ten minutes.",
    "Keep the secret out of the log line.",
    "Check the seam where two systems meet.",
    "Profile the startup, not only the loop.",
    "List what you would cut with a week left.",
    "Merge the two structs that look alike.",
    "Sort the output so the test is stable.",
    "Tidy one thing next to the change.",
    "Write the invariant as an assert.",
    "Ship the small version today.",
};

/// The strategy of a square value 1..81. Values outside wrap: 0 reads 81, 82 reads 1.
pub fn strategyFor(value: u8) []const u8 {
    return strategies[(@as(usize, value) + strategies.len - 1) % strategies.len];
}

/// The caller option a square value reads: (value − 1) mod n_options, with 0 reading the last. n_options ≥ 1.
pub fn optionFor(value: u8, n_options: usize) usize {
    std.debug.assert(n_options > 0);
    return (@as(usize, value) % n_options + n_options - 1) % n_options;
}

pub const Lot = struct { index: usize, provenance: types.Provenance };

/// After this many rejected draws in a row a lot takes the next value mod
/// n_options. Real entropy rejects less than half of its draws, so this only
/// stops a constant test source from looping forever.
const max_rejections = 64;

/// An unbiased index in 0..n_options: draws the fewest big-endian bytes that
/// cover n_options and rejects values at or above the largest multiple of
/// n_options, drawing again. The provenance is that of the accepted draw.
/// n_options 0 draws nothing and gives index 0, os_fallback.
pub fn lot(n_options: usize, e: types.Entropy) Lot {
    if (n_options == 0) return .{ .index = 0, .provenance = .os_fallback };
    const n: u128 = n_options;
    var k: usize = 1;
    while (k < 8 and (@as(u128, 1) << @intCast(8 * k)) < n) k += 1;
    const range: u128 = @as(u128, 1) << @intCast(8 * k);
    const limit = range / n * n;
    var buf: [8]u8 = undefined;
    var rejected: u32 = 0;
    while (true) : (rejected += 1) {
        const provenance = e.draw(buf[0..k]);
        var x: u128 = 0;
        for (buf[0..k]) |b| x = (x << 8) | b;
        if (x < limit or rejected >= max_rejections) return .{ .index = @intCast(x % n), .provenance = provenance };
    }
}

/// The balanced parameter matrix of a square: out[i] = cells[i] / n², in (0, 1],
/// so every row, column and diagonal sums to magic(n) / n². cells and out hold n² entries.
pub fn balancedMatrix(cells: []const u8, n: u8, out: []f64) void {
    const count = @as(usize, n) * n;
    std.debug.assert(cells.len >= count and out.len >= count);
    const scale: f64 = @floatFromInt(count);
    for (cells[0..count], out[0..count]) |v, *o| o.* = @as(f64, @floatFromInt(v)) / scale;
}

/// A 32-byte seed from one draw, as 64 lowercase hex characters.
pub fn seedHex(e: types.Entropy) struct { hex: [64]u8, provenance: types.Provenance } {
    var bytes: [32]u8 = undefined;
    const provenance = e.draw(&bytes);
    const hex = std.fmt.bytesToHex(bytes, .lower);
    std.crypto.secureZero(u8, &bytes);
    return .{ .hex = hex, .provenance = provenance };
}
