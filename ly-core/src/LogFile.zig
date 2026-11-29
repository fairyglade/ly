const std = @import("std");
const interop = @import("interop.zig");
const Logger = @import("Logger.zig");

const LogFile = @This();

const Interface = struct {
    /// log file path, used to open/re-open if needed
    path: []const u8,
    /// either the log file if open/create successful, otherwise /dev/null
    file: std.Io.File = undefined,
    /// buffer used by the file writer (passed from outside)
    buffer: []u8,
    writer: std.Io.File.Writer = undefined,
};

/// null when provided path is null. When null, logs are written to std.posix.system
pub_interface: ?Interface,
/// whether log file is opened successfully.
/// Opening syslog is always considered successful. Having to open /dev/null is not.
could_open_log_file: bool,
/// optional logger to also write formatted log lines to
logger: ?*Logger = null,

pub fn init(io: std.Io, path: ?[]const u8, buffer: []u8, logger: ?*Logger) !LogFile {
    const interface, const could_open_log_file = if (path) |p| try openLogFile(io, p, buffer) else blk: {
        std.posix.system.openlog("ly", 0, 0);
        break :blk .{ null, true };
    };
    return .{
        .pub_interface = interface,
        .could_open_log_file = could_open_log_file,
        .logger = logger,
    };
}

pub fn reinit(self: *LogFile, io: std.Io) !void {
    if (self.pub_interface) |interface| {
        const new_interface, const could_open_log_file = try openLogFile(io, interface.path, interface.buffer);
        self.pub_interface = new_interface;
        self.could_open_log_file = could_open_log_file;
    } else {
        std.posix.system.openlog("ly", 0, 0);
        self.could_open_log_file = true;
    }
}

pub fn deinit(self: *LogFile, io: std.Io) void {
    if (self.pub_interface) |interface| {
        interface.file.close(io);
    } else {
        std.posix.system.closelog();
    }
}

pub fn info(self: *LogFile, io: std.Io, category: []const u8, comptime message: []const u8, args: anytype) !void {
    try self.log(io, .info, category, message, args);
}

pub fn warn(self: *LogFile, io: std.Io, category: []const u8, comptime message: []const u8, args: anytype) !void {
    try self.log(io, .warn, category, message, args);
}

pub fn err(self: *LogFile, io: std.Io, category: []const u8, comptime message: []const u8, args: anytype) !void {
    try self.log(io, .err, category, message, args);
}

fn log(self: *LogFile, io: std.Io, comptime level: std.log.Level, category: []const u8, comptime message: []const u8, args: anytype) !void {
    if (self.pub_interface) |*interface| {
        const writer = &interface.writer.interface;
        try writeLog(writer, io, level, category, message, args);
        try writer.writeByte('\n');
        try writer.flush();
    } else {
        var buffer: [1024]u8 = undefined;
        const slice = try std.fmt.bufPrint(&buffer, message, args);
        const msg = try std.fmt.bufPrintSentinel(buffer[slice.len..], "[" ++ level.asText() ++ "/{s}] {s}", .{ category, slice }, 0);

        std.posix.system.syslog(switch (level) {
            .debug => std.posix.LOG.DEBUG,
            .err => std.posix.LOG.ERR,
            .info => std.posix.LOG.INFO,
            .warn => std.posix.LOG.WARNING,
        }, msg.ptr);
    }
    if (self.logger) |logger| {
        logger.mutex.lockUncancelable(io);
        defer logger.mutex.unlock(io);

        logger.level = level;
        try writeLog(&logger.writer, io, level, category, message, args);
        try logger.writer.writeByte('\n');
        try logger.writer.flush();
    }
}

fn writeLog(writer: *std.Io.Writer, io: std.Io, comptime level: std.log.Level, category: []const u8, comptime message: []const u8, args: anytype) !void {
    var buffer: [128:0]u8 = undefined;
    const time = interop.timeAsString(io, &buffer, "%Y-%m-%d %H:%M:%S");
    try writer.print("{s} [{s}/{s}] ", .{ time, level.asText(), category });
    try writer.print(message, args);
}

/// open the file at the given path and the file writer with the given buffer
fn openLogFile(io: std.Io, path: []const u8, buffer: []u8) !struct { Interface, bool } {
    var interface: Interface = .{ .path = path, .buffer = buffer };
    var could_open_log_file = true;

    interface.file = std.Io.Dir.cwd().openFile(io, path, .{ .mode = .write_only }) catch std.Io.Dir.cwd().createFile(io, path, .{ .permissions = .fromMode(0o666) }) catch open_log_file: {
        // If we could neither open an existing log file nor create a new
        // one, try /dev/null
        could_open_log_file = false;
        break :open_log_file try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    };

    interface.writer = interface.file.writer(io, interface.buffer);

    // Seek to the end of the log file (or end of /dev/null, stat and seek work fine)
    const stat = try interface.file.stat(io);
    try interface.writer.seekTo(stat.size);

    return .{ interface, could_open_log_file };
}
