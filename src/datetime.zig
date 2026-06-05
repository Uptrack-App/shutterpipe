//! datetime — format a Unix epoch as the basic-ISO8601 stamp SigV4 needs.
//!
//! R2/S3 require `x-amz-date: YYYYMMDDTHHMMSSZ` within ~15 min of server time,
//! so the stamp is computed from the system clock at PUT time (not passed in
//! the request, which may be stale by the time the upload runs).

const std = @import("std");
const epoch = std.time.epoch;

/// "YYYYMMDDTHHMMSSZ" (16 bytes) for `epoch_secs` (Unix UTC).
pub fn amzStamp(epoch_secs: u64) [16]u8 {
    const es = epoch.EpochSeconds{ .secs = epoch_secs };
    const year_day = es.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const ds = es.getDaySeconds();

    var buf: [16]u8 = undefined;
    _ = std.fmt.bufPrint(&buf, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z", .{
        year_day.year,
        @intFromEnum(month_day.month),
        @as(u16, month_day.day_index) + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    }) catch unreachable;
    return buf;
}

/// "YYYYMMDD" — the scope-date portion of `amzStamp`.
pub fn scopeDate(stamp: [16]u8) [8]u8 {
    return stamp[0..8].*;
}

test "amzStamp matches known epochs" {
    try std.testing.expectEqualStrings("19700101T000000Z", amzStamp(0)[0..]);
    try std.testing.expectEqualStrings("20150830T123600Z", amzStamp(1440938160)[0..]);
    try std.testing.expectEqualStrings("20260606T010203Z", amzStamp(1780707723)[0..]);
}

test "scopeDate takes the date prefix" {
    try std.testing.expectEqualStrings("20150830", scopeDate(amzStamp(1440938160))[0..]);
}
