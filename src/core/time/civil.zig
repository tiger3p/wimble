//! Pure proleptic Gregorian arithmetic. No timezone, parsing, or index dependency.
pub fn monthDays(y: i64, m: i64) i64 {
    const lengths = [_]i64{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    return lengths[@intCast(m - 1)] + @as(i64, if (m == 2 and @mod(y, 4) == 0 and (@mod(y, 100) != 0 or @mod(y, 400) == 0)) 1 else 0);
}
// Proleptic Gregorian 400-year eras; all division is floor, including pre-epoch dates.
pub fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
    const y = year - @as(i64, if (month <= 2) 1 else 0);
    const era = @divFloor(y, 400);
    const yo = y - era * 400;
    const mp = month + @as(i64, if (month > 2) -3 else 9);
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    return era * 146097 + yo * 365 + @divFloor(yo, 4) - @divFloor(yo, 100) + doy - 719468;
}
pub fn civil(days: i64) struct { year: i64, month: i64 } {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yo = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yo + @divFloor(yo, 4) - @divFloor(yo, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const month = mp + @as(i64, if (mp < 10) 3 else -9);
    return .{ .year = yo + era * 400 + @as(i64, if (month <= 2) 1 else 0), .month = month };
}
