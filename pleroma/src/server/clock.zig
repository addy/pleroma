//! The server's clock: wall time for the Hub, and the machine's UTC offset for
//! Codex files (call 19).

const std = @import("std");
const builtin = @import("builtin");
const rt = @import("../rt.zig");
const hub = @import("hub.zig");

const Map = std.process.Environ.Map;

pub const TIME_ZONE_ID_INVALID: u32 = 0xFFFF_FFFF;
pub const TIME_ZONE_ID_UNKNOWN: u32 = 0;
pub const TIME_ZONE_ID_STANDARD: u32 = 1;
pub const TIME_ZONE_ID_DAYLIGHT: u32 = 2;

/// The widest offset accepted from PLEROMA_TZ_OFFSET, in minutes (UTC-12:00 to UTC+14:00 fit).
const max_offset_min = 18 * 60;

/// Wall clock, Unix ms, through std.Io's clock.
pub fn nowMs() i64 {
    return std.Io.Clock.real.now(rt.io()).toMilliseconds();
}

/// A Hub clock that reads nowMs.
pub fn clock() hub.Clock {
    return .{ .ctx = null, .nowFn = read };
}

fn read(ctx: ?*anyopaque) i64 {
    _ = ctx;
    return nowMs();
}

/// PLEROMA_TZ_OFFSET (minutes east of UTC) when it is a whole number within
/// ±18 h, else the machine's current offset.
pub fn utcOffsetMinutes(env: *const Map) i16 {
    if (env.get("PLEROMA_TZ_OFFSET")) |text| {
        if (std.fmt.parseInt(i16, std.mem.trim(u8, text, " "), 10)) |v| {
            if (@abs(v) <= max_offset_min) return v;
        } else |_| {}
    }
    return machineOffset();
}

/// A fixed offset (tests) or, when null, the machine's current one, read now.
pub fn resolveOffset(fixed: ?i16) i16 {
    return fixed orelse utcOffsetMinutes(rt.env());
}

/// The UTC offset from GetTimeZoneInformation's fields: -(Bias + DaylightBias)
/// in daylight time, -(Bias + StandardBias) otherwise, and 0 when the call failed.
pub fn offsetFrom(bias: i32, standard_bias: i32, daylight_bias: i32, zone_id: u32) i16 {
    if (zone_id == TIME_ZONE_ID_INVALID) return 0;
    const extra: i64 = if (zone_id == TIME_ZONE_ID_DAYLIGHT) daylight_bias else standard_bias;
    return std.math.cast(i16, -(@as(i64, bias) + extra)) orelse 0;
}

fn machineOffset() i16 {
    if (builtin.os.tag == .windows) {
        var info: TIME_ZONE_INFORMATION = undefined;
        const zone_id = win32.GetTimeZoneInformation(&info);
        return offsetFrom(info.Bias, info.StandardBias, info.DaylightBias, zone_id);
    } else {
        const now_sec: std.c.time_t = @intCast(@divFloor(nowMs(), 1000));
        var local: PosixTm = undefined;
        if (posix.localtime_r(&now_sec, &local) == null) return 0;
        return std.math.cast(i16, @divTrunc(local.tm_gmtoff, 60)) orelse 0;
    }
}

const PosixTm = extern struct {
    tm_sec: c_int,
    tm_min: c_int,
    tm_hour: c_int,
    tm_mday: c_int,
    tm_mon: c_int,
    tm_year: c_int,
    tm_wday: c_int,
    tm_yday: c_int,
    tm_isdst: c_int,
    tm_gmtoff: c_long,
    tm_zone: ?[*:0]const u8,
};

const posix = struct {
    extern "c" fn localtime_r(timep: *const std.c.time_t, result: *PosixTm) ?*PosixTm;
};

const SYSTEMTIME = extern struct {
    wYear: u16,
    wMonth: u16,
    wDayOfWeek: u16,
    wDay: u16,
    wHour: u16,
    wMinute: u16,
    wSecond: u16,
    wMilliseconds: u16,
};

const TIME_ZONE_INFORMATION = extern struct {
    Bias: i32,
    StandardName: [32]u16,
    StandardDate: SYSTEMTIME,
    StandardBias: i32,
    DaylightName: [32]u16,
    DaylightDate: SYSTEMTIME,
    DaylightBias: i32,
};

comptime {
    // The Win32 layout; a wrong one would read the biases from the wrong offsets.
    std.debug.assert(@sizeOf(TIME_ZONE_INFORMATION) == 172);
}

const win32 = struct {
    extern "kernel32" fn GetTimeZoneInformation(info: *TIME_ZONE_INFORMATION) callconv(.winapi) u32;
};
