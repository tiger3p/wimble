//! Immutable term locations borrowed from one prepared-query snapshot.
//! The first populated segment is inline; later locations stay in segment order.
pub const Source = struct { segment: usize, offset: u64, doc_freq: u32 };
pub const View = struct {
    first: ?Source = null,
    more: []const Source = &.{},
    pub fn find(self: View, segment: usize) ?Source {
        if (self.first) |first| if (first.segment == segment) return first;
        var low: usize = 0;
        var high = self.more.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.more[middle].segment < segment) low = middle + 1 else high = middle;
        }
        return if (low < self.more.len and self.more[low].segment == segment) self.more[low] else null;
    }
};
