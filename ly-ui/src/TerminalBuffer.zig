const std = @import("std");
const Allocator = std.mem.Allocator;
const Random = std.Random;

const ly_core = @import("ly-core");
const interop = ly_core.interop;
const LogFile = ly_core.LogFile;
const SharedError = ly_core.SharedError;
pub const termbox = @import("termbox2");

const Cell = @import("Cell.zig");
const keyboard = @import("keyboard.zig");
const Position = @import("Position.zig");
const Widget = @import("Widget.zig");

const TerminalBuffer = @This();

const replacement_character: u21 = 0xFFFD;

pub const KeybindCallbackFn = *const fn (*anyopaque) anyerror!bool;
pub const KeybindMap = std.AutoHashMap(keyboard.Key, struct {
    callback: KeybindCallbackFn,
    context: *anyopaque,
});

pub const InitOptions = struct {
    fg: u32,
    bg: u32,
    border_fg: u32,
    full_color: bool,
    is_tty: bool,
};

pub const Styling = struct {
    pub const BOLD = termbox.TB_BOLD;
    pub const UNDERLINE = termbox.TB_UNDERLINE;
    pub const REVERSE = termbox.TB_REVERSE;
    pub const ITALIC = termbox.TB_ITALIC;
    pub const BLINK = termbox.TB_BLINK;
    pub const HI_BLACK = termbox.TB_HI_BLACK;
    pub const BRIGHT = termbox.TB_BRIGHT;
    pub const DIM = termbox.TB_DIM;
};

pub const Color = struct {
    pub const DEFAULT = 0x00000000;
    pub const TRUE_BLACK = Styling.HI_BLACK;
    pub const TRUE_RED = 0x00FF0000;
    pub const TRUE_GREEN = 0x0000FF00;
    pub const TRUE_YELLOW = 0x00FFFF00;
    pub const TRUE_BLUE = 0x000000FF;
    pub const TRUE_MAGENTA = 0x00FF00FF;
    pub const TRUE_CYAN = 0x0000FFFF;
    pub const TRUE_WHITE = 0x00FFFFFF;
    pub const TRUE_DIM_RED = 0x00800000;
    pub const TRUE_DIM_GREEN = 0x00008000;
    pub const TRUE_DIM_YELLOW = 0x00808000;
    pub const TRUE_DIM_BLUE = 0x00000080;
    pub const TRUE_DIM_MAGENTA = 0x00800080;
    pub const TRUE_DIM_CYAN = 0x00008080;
    pub const TRUE_DIM_WHITE = 0x00C0C0C0;
    pub const ECOL_BLACK = 1;
    pub const ECOL_RED = 2;
    pub const ECOL_GREEN = 3;
    pub const ECOL_YELLOW = 4;
    pub const ECOL_BLUE = 5;
    pub const ECOL_MAGENTA = 6;
    pub const ECOL_CYAN = 7;
    pub const ECOL_WHITE = 8;
};

pub const START_POSITION = Position.init(0, 0);

log_file: *LogFile,
random: Random,
width: usize,
height: usize,
fg: u32,
bg: u32,
border_fg: u32,
box_chars: struct {
    left_up: u32,
    left_down: u32,
    right_up: u32,
    right_down: u32,
    top: u32,
    bottom: u32,
    left: u32,
    right: u32,
},
blank_cell: Cell,
full_color: bool,
termios: ?std.posix.termios,
keybinds: KeybindMap,
handlable_widgets: std.ArrayList(*Widget),
run: bool,
update: bool,
active_widget_index: usize,

pub fn init(
    allocator: Allocator,
    io: std.Io,
    options: InitOptions,
    log_file: *LogFile,
    random: Random,
) !TerminalBuffer {
    // Initialize termbox
    var err = termbox.tb_init();
    if (err != 0) {
        try log_file.err(
            io,
            "tui",
            "failed to initialise termbox2: {s}, term: {s}",
            .{ termbox.tb_strerror(err), std.c.getenv("TERM").? },
        );
        return error.TermboxInitFailed;
    }

    if (options.full_color) {
        err = termbox.tb_set_output_mode(termbox.TB_OUTPUT_TRUECOLOR);
        if (err != 0) {
            try log_file.err(
                io,
                "tui",
                "failed to set termbox2 output mode to 24-bit color: {s}",
                .{termbox.tb_strerror(err)},
            );
            return error.TermboxSetOutputModeFailed;
        }
        try log_file.info(
            io,
            "tui",
            "termbox2 set to 24-bit color output mode",
            .{},
        );
    } else {
        try log_file.info(
            io,
            "tui",
            "termbox2 set to eight-color output mode",
            .{},
        );
    }

    // Let's take some precautions here and clear the back buffer as well
    try clearScreen(true);

    const width = getWidth();
    const height = getHeight();

    try log_file.info(
        io,
        "tui",
        "screen resolution is {d}x{d}",
        .{ width, height },
    );

    return .{
        .log_file = log_file,
        .random = random,
        .width = width,
        .height = height,
        .fg = options.fg,
        .bg = options.bg,
        .border_fg = options.border_fg,
        .box_chars = if (interop.supportsUnicode()) .{
            .left_up = 0x250C,
            .left_down = 0x2514,
            .right_up = 0x2510,
            .right_down = 0x2518,
            .top = 0x2500,
            .bottom = 0x2500,
            .left = 0x2502,
            .right = 0x2502,
        } else .{
            .left_up = '+',
            .left_down = '+',
            .right_up = '+',
            .right_down = '+',
            .top = '-',
            .bottom = '-',
            .left = '|',
            .right = '|',
        },
        .blank_cell = Cell.init(' ', options.fg, options.bg),
        .full_color = options.full_color,
        // Needed to reclaim the TTY after giving up its control
        .termios = try std.posix.tcgetattr(std.posix.STDIN_FILENO),
        .keybinds = KeybindMap.init(allocator),
        .handlable_widgets = .empty,
        .run = true,
        .update = true,
        .active_widget_index = 0,
    };
}

pub fn deinit(self: *TerminalBuffer) void {
    self.keybinds.deinit();
    TerminalBuffer.shutdown() catch {};
}

pub fn runEventLoop(
    self: *TerminalBuffer,
    allocator: Allocator,
    io: std.Io,
    shared_error: SharedError,
    layers: [][]*Widget,
    active_widget: *Widget,
    inactivity_delay: u16,
    position_widgets_fn: *const fn (*anyopaque) anyerror!void,
    inactivity_event_fn: ?*const fn (*anyopaque) anyerror!void,
    context: *anyopaque,
) !void {
    try self.registerGlobalKeybind(io, "Ctrl+K", &moveCursorUp, self);
    try self.registerGlobalKeybind(io, "Up", &moveCursorUp, self);

    try self.registerGlobalKeybind(io, "Ctrl+J", &moveCursorDown, self);
    try self.registerGlobalKeybind(io, "Down", &moveCursorDown, self);

    try self.registerGlobalKeybind(io, "Tab", &wrapCursor, self);
    try self.registerGlobalKeybind(io, "Shift+Tab", &wrapCursorReverse, self);

    defer self.handlable_widgets.deinit(allocator);

    var i: usize = 0;
    for (layers) |layer| {
        for (layer) |widget| {
            try widget.update(context);

            if (widget.vtable.handle_fn != null) {
                try self.handlable_widgets.append(allocator, widget);

                if (widget.id == active_widget.id) self.active_widget_index = i;
                i += 1;
            }
        }
    }

    try @call(.auto, position_widgets_fn, .{context});

    var event: termbox.tb_event = undefined;
    var inactivity_cmd_ran = false;
    var inactivity_time_start = try interop.getTimeOfDay();

    while (self.run) {
        var maybe_timeout: ?usize = null;

        if (self.update) {
            try TerminalBuffer.clearScreen(false);

            // Reset cursor
            const current_widget = self.getActiveWidget();
            current_widget.handle(null) catch |err| {
                shared_error.writeError(error.SetCursorFailed);
                try self.log_file.err(
                    io,
                    "tui",
                    "failed to set cursor in active widget '{s}': {s}",
                    .{ current_widget.display_name, @errorName(err) },
                );
            };

            for (layers) |layer| {
                for (layer) |widget| {
                    try widget.update(context);
                    widget.draw();

                    if (try widget.calculateTimeout(context)) |widget_timeout| {
                        if (maybe_timeout == null or widget_timeout < maybe_timeout.?) maybe_timeout = widget_timeout;
                    }
                }
            }

            // We don't care about present errors here
            TerminalBuffer.presentBuffer() catch {};
        }

        var maybe_event_timeout = maybe_timeout;

        if (inactivity_event_fn) |inactivity_fn| {
            const time = try interop.getTimeOfDay();

            if (time.seconds < inactivity_time_start.seconds) {
                inactivity_time_start = time;
            }

            const inactive_seconds =
                time.seconds - inactivity_time_start.seconds;

            if (!inactivity_cmd_ran and inactive_seconds > inactivity_delay) {
                try @call(.auto, inactivity_fn, .{context});
                inactivity_cmd_ran = true;
                self.update = true;
                continue;
            }

            if (!inactivity_cmd_ran) {
                const remaining_seconds =
                    inactivity_delay - inactive_seconds + 1;
                const inactivity_timeout: usize = @intCast(
                    remaining_seconds * 1000 -
                        @divTrunc(time.microseconds, 1000) + 1,
                );

                if (maybe_event_timeout == null or
                    inactivity_timeout < maybe_event_timeout.?)
                {
                    maybe_event_timeout = inactivity_timeout;
                }
            }
        }

        const event_error = if (maybe_event_timeout) |timeout|
            termbox.tb_peek_event(&event, @intCast(timeout))
        else
            termbox.tb_poll_event(&event);

        self.update = maybe_timeout != null or event_error >= 0;

        if (event_error < 0) continue;

        // Input of some kind was detected, so reset the inactivity timer
        inactivity_time_start = try interop.getTimeOfDay();

        if (event.type == termbox.TB_EVENT_RESIZE) {
            self.width = TerminalBuffer.getWidth();
            self.height = TerminalBuffer.getHeight();

            try self.log_file.info(
                io,
                "tui",
                "screen resolution updated to {d}x{d}",
                .{ self.width, self.height },
            );

            for (layers) |layer| {
                for (layer) |widget| {
                    widget.realloc() catch |err| {
                        shared_error.writeError(error.WidgetReallocationFailed);
                        try self.log_file.err(
                            io,
                            "tui",
                            "failed to reallocate widget '{s}': {s}",
                            .{ widget.display_name, @errorName(err) },
                        );
                    };
                }
            }

            try @call(.auto, position_widgets_fn, .{context});

            self.update = true;
            continue;
        }

        var maybe_keys = try self.handleKeybind(allocator, event);
        if (maybe_keys) |*keys| {
            defer keys.deinit(allocator);

            const current_widget = self.getActiveWidget();
            for (keys.items) |key| {
                current_widget.handle(key) catch |err| {
                    shared_error.writeError(error.CurrentWidgetHandlingFailed);
                    try self.log_file.err(
                        io,
                        "tui",
                        "failed to handle active widget '{s}': {s}",
                        .{ current_widget.display_name, @errorName(err) },
                    );
                };
            }

            self.update = true;
        }
    }
}

pub fn stopEventLoop(self: *TerminalBuffer) void {
    self.run = false;
}

pub fn drawNextFrame(self: *TerminalBuffer, value: bool) void {
    self.update = value;
}

pub fn getActiveWidget(self: *TerminalBuffer) *Widget {
    return self.handlable_widgets.items[self.active_widget_index];
}

pub fn setActiveWidget(self: *TerminalBuffer, widget: *Widget) void {
    for (self.handlable_widgets.items, 0..) |widg, i| {
        if (widg.id == widget.id) self.active_widget_index = i;
    }
}

pub fn getWidth() usize {
    return @intCast(termbox.tb_width());
}

pub fn getHeight() usize {
    return @intCast(termbox.tb_height());
}

pub fn setCursor(x: usize, y: usize) !void {
    if (termbox.tb_set_cursor(@intCast(x), @intCast(y)) != 0) {
        return error.TermboxSetCursorFailed;
    }
}

pub fn clearScreen(clear_back_buffer: bool) !void {
    if (termbox.tb_clear() != 0) return error.TermboxClearFailed;
    if (clear_back_buffer) try clearBackBuffer();
}

pub fn shutdown() !void {
    if (termbox.tb_shutdown() != 0) return error.TermboxShutdownFailed;
}

pub fn presentBuffer() !void {
    if (termbox.tb_present() != 0) return error.TermboxPresentFailed;
}

pub fn getCell(x: usize, y: usize) ?Cell {
    var maybe_cell: ?*termbox.tb_cell = undefined;
    if (termbox.tb_get_cell(
        @intCast(x),
        @intCast(y),
        1,
        &maybe_cell,
    ) != 0) {
        return null;
    }

    if (maybe_cell) |cell| {
        return Cell.init(cell.ch, cell.fg, cell.bg);
    }

    return null;
}

pub fn setCell(x: usize, y: usize, cell: Cell) !void {
    if (termbox.tb_set_cell(
        @intCast(x),
        @intCast(y),
        cell.ch,
        cell.fg,
        cell.bg,
    ) != 0) {
        return error.TermboxSetCellFailed;
    }
}

pub fn setCellBoundsChecked(self: *TerminalBuffer, x: isize, y: isize, cell: Cell) !void {
    if (0 <= x and x < self.width and 0 <= y and y < self.height) {
        try cell.put(@intCast(x), @intCast(y));
    }
}

pub fn reclaim(self: TerminalBuffer) !void {
    if (self.termios) |termios| {
        // Take back control of the TTY
        const err = termbox.tb_init();
        if (err != 0 and err != termbox.TB_ERR_INIT_ALREADY) return error.TermboxReinitFailed;

        if (self.full_color and termbox.tb_set_output_mode(termbox.TB_OUTPUT_TRUECOLOR) != 0) {
            return error.TermboxSetOutputModeFailed;
        }

        try std.posix.tcsetattr(std.posix.STDIN_FILENO, .FLUSH, termios);
    }
}

pub fn registerKeybind(
    self: *TerminalBuffer,
    io: std.Io,
    keybinds: *KeybindMap,
    keybind: []const u8,
    callback: KeybindCallbackFn,
    context: *anyopaque,
) !void {
    const key = try self.parseKeybind(io, keybind);

    keybinds.put(key, .{
        .callback = callback,
        .context = context,
    }) catch |err| {
        try self.log_file.err(
            io,
            "tui",
            "failed to register keybind {s}: {s}",
            .{ keybind, @errorName(err) },
        );
    };
}

pub fn registerGlobalKeybind(
    self: *TerminalBuffer,
    io: std.Io,
    keybind: []const u8,
    callback: KeybindCallbackFn,
    context: *anyopaque,
) !void {
    try self.registerKeybind(io, &self.keybinds, keybind, callback, context);
}

pub fn simulateKeybind(self: *TerminalBuffer, io: std.Io, keybind: []const u8) !bool {
    const key = try self.parseKeybind(io, keybind);

    if (self.keybinds.get(key)) |binding| {
        return try @call(
            .auto,
            binding.callback,
            .{binding.context},
        );
    }

    const current_widget = self.getActiveWidget();
    if (current_widget.keybinds) |keybinds| {
        if (keybinds.get(key)) |binding| {
            return try @call(
                .auto,
                binding.callback,
                .{binding.context},
            );
        }
    }

    return true;
}

/// Decode the next UTF-8 codepoint from `text` starting at offset.
/// Returns the codepoint and its number of bytes (1, 2, 3, or 4).
/// On failure, returns the replacement character and 1.
fn decodeCodepoint(text: []const u8, offset: usize) struct { u21, u3 } {
    const byte = text[offset];
    // std.unicode.utf8ByteSequenceLength never returns 0 on success
    const cp_len: u3 = std.unicode.utf8ByteSequenceLength(byte) catch 0;

    // When the function call above fails or we detect an incomplete utf8 byte sequence,
    // fall back to replacement character.
    if (cp_len == 0 or offset + cp_len > text.len) {
        return .{ replacement_character, 1 };
    }

    const cp: u21 = switch (cp_len) {
        1 => byte,
        2 => std.unicode.utf8Decode2(text[offset..][0..2].*) catch replacement_character,
        3 => std.unicode.utf8Decode3(text[offset..][0..3].*) catch replacement_character,
        4 => std.unicode.utf8Decode4(text[offset..][0..4].*) catch replacement_character,
        else => unreachable,
    };

    return if (cp == replacement_character) .{ cp, 1 } else .{ cp, cp_len };
}

pub const Limit = enum(usize) {
    unlimited = std.math.maxInt(usize),
    _,

    /// `math.maxInt(usize)` is interpreted to mean `.unlimited`.
    pub fn limited(n: usize) Limit {
        return @fromBackingInt(n);
    }
};

/// Renders `text` as UTF-8 codepoints at position (x, y), confined to
/// `max_length` columns. Rendering stops when `max_length` is exhausted.
/// Invalid UTF-8 bytes and non-printable codepoints are rendered as U+FFFD
/// with width 1.
pub fn drawText(
    text: []const u8,
    x: usize,
    y: usize,
    max_length: Limit,
    fg: u32,
    bg: u32,
) !void {
    var i: usize = 0;
    var col: usize = x;

    while (i < text.len) {
        const cp, const len = decodeCodepoint(text, i);
        i += len;

        const w = termbox.tb_wcwidth(cp);
        const ch: u21 = if (w <= 0) replacement_character else cp;
        const cw: usize = if (w <= 0) 1 else @intCast(w);
        // When max_length is .unlimited, this check will always be false
        if (col - x + cw > @backingInt(max_length)) break;
        const cell = Cell.init(ch, fg, bg);
        try cell.put(col, y);
        col += cw;
    }
}

/// Counts how many display lines `text` occupies when wrapped to `width` columns.
/// Invalid UTF-8 bytes and non-printable codepoints are counted as U+FFFD with width 1.
/// Assumes no text wrapping when width is 0, so returns 1 in that case.
pub fn lineCount(text: []const u8, width: usize) usize {
    if (width == 0) return 1;

    var col: usize = 0; // current column we're iterating on; always <= width
    var lines: usize = 1;
    var i: usize = 0;

    while (i < text.len) {
        const cp, const len = decodeCodepoint(text, i);
        i += len;

        const w = termbox.tb_wcwidth(cp);
        var cw: usize = if (w <= 0) 1 else @intCast(w);

        // we print replacement_character when width is so small
        // that a single codepoint does not fit
        cw = if (cw > width) 1 else cw;
        // after this, cw <= width

        if (col + cw > width) {
            lines += 1;
            col = cw;
        } else {
            col += cw;
        }
    }

    return lines;
}

/// Renders `text` with line wrapping at `width` columns. Skips the first
/// `begin_height` display lines and draws at most `height` display lines.
/// Invalid UTF-8 bytes and non-printable codepoints are rendered as U+FFFD.
/// Does nothing when `width` is 0.
pub fn drawWrappedText(
    text: []const u8,
    x: usize,
    y: usize,
    width: usize,
    height: usize,
    begin_height: usize,
    fg: u32,
    bg: u32,
) !void {
    if (width == 0) return;

    var col: usize = 0; // current column we're iterating on; always <= width
    var line: usize = 0; // # of line we've iterated over
    var i: usize = 0; // current byte we're iterating on

    while (i < text.len) {
        const cp, const len = decodeCodepoint(text, i);
        i += len;

        // we print replacement_character when width is too small
        // that a single codepoint does not fit, or when w is <= 0
        var ch: u21 = replacement_character;
        var cw: usize = 1;

        const w = termbox.tb_wcwidth(cp);
        if (w > 0 and w <= width) {
            ch = cp;
            cw = @intCast(w);
        }
        // after this, cw <= width

        if (col + cw > width) {
            line += 1;
            col = 0;
        }
        // after this, col + cw <= width

        blk: {
            if (line < begin_height) break :blk;
            const row = line - begin_height;
            if (row >= height) break :blk;
            const cell = Cell.init(ch, fg, bg);
            try cell.put(x + col, y + row);
        }

        col += cw;
    }
}

pub fn drawCharMultiple(
    char: u32,
    x: usize,
    y: usize,
    length: usize,
    fg: u32,
    bg: u32,
) !void {
    const cell = Cell.init(char, fg, bg);
    for (0..length) |xx| try cell.put(x + xx, y);
}

// Every codepoint is assumed to have a width of 1.
// Since Ly is normally running in a TTY, this should be fine.
pub fn strWidth(str: []const u8) usize {
    const utf8view = std.unicode.Utf8View.init(str) catch return str.len;
    var utf8 = utf8view.iterator();
    var length: c_int = 0;

    while (utf8.nextCodepoint()) |codepoint| {
        length += termbox.tb_wcwidth(codepoint);
    }

    return @intCast(length);
}

fn clearBackBuffer() !void {
    if (termbox.global.initialized == 0) return;

    // Clear the TTY because termbox2 doesn't seem to do it properly
    const capability = termbox.global.caps[termbox.TB_CAP_CLEAR_SCREEN];
    const capability_slice = std.mem.span(capability);
    const result = std.posix.system.write(termbox.global.ttyfd, capability_slice.ptr, capability_slice.len);

    if (result != capability_slice.len) return error.PartialClearBackBuffer;
    if (result < 0) return error.ClearBackBufferFailed;
}

fn parseKeybind(self: *TerminalBuffer, io: std.Io, keybind: []const u8) !keyboard.Key {
    var key = std.mem.zeroes(keyboard.Key);
    var iterator = std.mem.splitScalar(u8, keybind, '+');

    while (iterator.next()) |item| {
        var found = false;

        inline for (comptime std.meta.fieldNames(keyboard.Key)) |name| {
            if (std.ascii.eqlIgnoreCase(name, item)) {
                @field(key, name) = true;
                found = true;
                break;
            }
        }

        if (!found) {
            try self.log_file.err(
                io,
                "tui",
                "failed to parse key {s} of keybind {s}",
                .{ item, keybind },
            );
        }
    }

    return key;
}

fn handleKeybind(
    self: *TerminalBuffer,
    allocator: Allocator,
    tb_event: termbox.tb_event,
) !?std.ArrayList(keyboard.Key) {
    var keys = try keyboard.getKeyList(allocator, tb_event);
    errdefer keys.deinit(allocator);

    for (keys.items) |key| {
        if (self.keybinds.get(key)) |binding| {
            const passthrough_event = try @call(
                .auto,
                binding.callback,
                .{binding.context},
            );

            if (!passthrough_event) {
                keys.deinit(allocator);
                return null;
            }

            return keys;
        }

        const current_widget = self.getActiveWidget();
        if (current_widget.keybinds) |keybinds| {
            if (keybinds.get(key)) |binding| {
                const passthrough_event = try @call(
                    .auto,
                    binding.callback,
                    .{binding.context},
                );

                if (!passthrough_event) {
                    keys.deinit(allocator);
                    return null;
                }

                return keys;
            }
        }
    }

    return keys;
}

fn moveCursorUp(ptr: *anyopaque) !bool {
    var state: *TerminalBuffer = @ptrCast(@alignCast(ptr));
    if (state.active_widget_index == 0) return false;

    state.active_widget_index -= 1;
    state.update = true;
    return false;
}

fn moveCursorDown(ptr: *anyopaque) !bool {
    var state: *TerminalBuffer = @ptrCast(@alignCast(ptr));
    if (state.active_widget_index == state.handlable_widgets.items.len - 1) return false;

    state.active_widget_index += 1;
    state.update = true;
    return false;
}

fn wrapCursor(ptr: *anyopaque) !bool {
    var state: *TerminalBuffer = @ptrCast(@alignCast(ptr));

    state.active_widget_index = (state.active_widget_index + 1) % state.handlable_widgets.items.len;
    state.update = true;
    return false;
}

fn wrapCursorReverse(ptr: *anyopaque) !bool {
    var state: *TerminalBuffer = @ptrCast(@alignCast(ptr));

    state.active_widget_index = if (state.active_widget_index == 0) state.handlable_widgets.items.len - 1 else state.active_widget_index - 1;
    state.update = true;
    return false;
}
