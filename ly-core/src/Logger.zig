const std = @import("std");
const Allocator = std.mem.Allocator;

const Logger = @This();

const LogEntry = struct {
    text: []const u8,
    level: std.log.Level,
};

/// all of the log entries and leftover are allocated by this.
allocator: Allocator,
/// for using the mutex.
io: std.Io,
/// locks the whole logger for exclusive access.
mutex: std.Io.Mutex,
/// the writer to ingest logs (from `std.log` or `LogFile`)
writer: std.Io.Writer,
/// deque of log entries. one logical line each.
entries: std.Deque(LogEntry),
/// current level of the log being ingested. Set by the caller.
/// default is info.
level: std.log.Level = .info,
/// current line being accumulated by the Writer.
leftover: []const u8 = &.{},
/// total bytes held by entries in the deque + leftover.
/// not meant to be changed from the outside.
total_bytes: usize = 0,
/// soft cap on total bytes in log texts + leftover. evict oldest entries when exceeded.
max_bytes: usize = 1024 * 1024,

pub fn init(allocator: Allocator, io: std.Io, buffer: []u8) Logger {
    return .{
        .allocator = allocator,
        .io = io,
        .entries = .empty,
        .mutex = .init,
        .writer = .{
            .buffer = buffer,
            .vtable = &.{ .drain = drain },
        },
    };
}

pub fn deinit(self: *Logger) void {
    while (self.entries.popFront()) |entry| {
        self.allocator.free(entry.text);
    }
    self.entries.deinit(self.allocator);
    self.allocator.free(self.leftover);
}

pub fn terminal(self: *Logger) std.Io.Terminal {
    return .{ .writer = &self.writer, .mode = .no_color };
}

pub fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    const self: *Logger = @fieldParentPtr("writer", w);

    try self.processBytes(w.buffered());
    w.end = 0; // buffered data is done processed

    var data_bytes: usize = 0;
    for (data[0 .. data.len - 1]) |bytes| {
        try self.processBytes(bytes);
        data_bytes += bytes.len;
    }

    const pattern = data[data.len - 1];
    for (0..splat) |_| {
        try self.processBytes(pattern);
        data_bytes += pattern.len;
    }

    return data_bytes;
}

fn processBytes(self: *Logger, bytes: []const u8) std.Io.Writer.Error!void {
    var remaining = bytes;
    while (remaining.len > 0) {
        const newline_idx = std.mem.findScalar(u8, remaining, '\n');
        if (newline_idx) |idx| {
            try self.processBytesWithoutNewline(remaining[0..idx], true);
            remaining = remaining[idx + 1 .. remaining.len];
        } else {
            try self.processBytesWithoutNewline(remaining, false);
            break;
        }
    }
}

/// call this when `bytes` doesn't have any newlines
fn processBytesWithoutNewline(self: *Logger, bytes: []const u8, newline_after: bool) std.Io.Writer.Error!void {
    if (bytes.len == 0) {
        if (newline_after) try self.commitLeftover();
        return;
    }

    const old_len = self.leftover.len;
    if (bytes.len + old_len > self.max_bytes) {
        // if we accumulate bytes to self.leftover, it will overshoot self.max_bytes,
        // so let's evict self.leftover to prevent big log line from evicting the whole deque.
        self.allocator.free(self.leftover);
        self.total_bytes -= old_len;
        self.leftover = &.{};
        return error.WriteFailed;
    }

    var total_bytes = self.total_bytes;
    while (total_bytes + bytes.len > self.max_bytes) {
        // self.entries cannot be empty while in this loop,
        // because otherwise total_bytes == old_len <=> old_len + bytes.len > self.max_bytes,
        // which cannot happen due to our guard above.
        const oldest_entry = self.entries.popFront().?;
        self.allocator.free(oldest_entry.text);
        total_bytes -= oldest_entry.text.len;
    }

    // leftover can now append the new bytes
    const new_len = old_len + bytes.len;
    // save the total bytes after eviction before allocation
    self.total_bytes = total_bytes;
    const new_buf = self.allocator.alloc(u8, new_len) catch return error.WriteFailed;
    @memcpy(new_buf[0..old_len], self.leftover);
    @memcpy(new_buf[old_len..new_len], bytes);
    self.allocator.free(self.leftover);
    self.leftover = new_buf;
    // update self.total_bytes when new leftover allocation succeeds
    self.total_bytes += bytes.len;

    if (newline_after) try self.commitLeftover();
}

/// commit the leftover buffer as a new log entry and clear it
fn commitLeftover(self: *Logger) std.Io.Writer.Error!void {
    if (self.leftover.len == 0) return;

    // self.total_bytes stays the same
    self.entries.pushBack(self.allocator, .{
        .level = self.level,
        .text = self.leftover,
    }) catch return error.WriteFailed;
    self.leftover = &.{};
}
