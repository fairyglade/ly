const std = @import("std");

const ly_ui = @import("ly-ui");
const TerminalBuffer = ly_ui.TerminalBuffer;
const Widget = ly_ui.Widget;
const Position = ly_ui.Position;
const Box = ly_ui.Box;

const Logger = ly_ui.ly_core.Logger;

const LogConsole = @This();

instance: ?Widget = null,
box: Box,
logger: *Logger,

/// Initializes a log console with dimensions of 0
pub fn init(
    buffer: *TerminalBuffer,
    logger: *Logger,
    horizontal_margin: usize,
    vertical_margin: usize,
    show_borders: bool,
    blank_box: bool,
    top_title: ?[]const u8,
    bottom_title: ?[]const u8,
    border_fg: u32,
    title_fg: u32,
    bg: u32,
) LogConsole {
    return .{
        .box = Box.init(
            buffer,
            horizontal_margin,
            vertical_margin,
            0, // set during widget positioning
            0, // set during widget positioning
            show_borders,
            blank_box,
            top_title,
            bottom_title,
            border_fg,
            title_fg,
            bg,
            null,
        ),
        .logger = logger,
    };
}

pub fn widget(self: *LogConsole) *Widget {
    if (self.instance) |*instance| return instance;
    self.instance = Widget.init(
        "LogConsole",
        null,
        self,
        null,
        null,
        draw,
        null,
        null,
        null,
    );
    return &self.instance.?;
}

pub fn positionXY(self: *LogConsole, pos: Position) void {
    self.box.positionXY(pos);
}

fn draw(self: *LogConsole) void {
    self.box.draw();

    const component_pos = self.box.childrenPosition();
    // being defensive against badly set box dimensions here
    const width = self.box.width -| 2 * self.box.horizontal_margin;
    const height = self.box.height -| 2 * self.box.vertical_margin;

    var total_lines: usize = 0;
    for (0..self.logger.entries.len) |i| {
        // We could save the display line count for each log entry in a slice / array list to not
        // have to compute line count again, but we have to deal with allocation failure in that case.
        total_lines += TerminalBuffer.lineCount(self.logger.entries.at(i).text, width);
    }

    if (total_lines <= height) {
        // render top to bottom, no cutoff
        var y_pos: usize = 0;
        for (0..self.logger.entries.len) |i| {
            const entry = self.logger.entries.at(i);
            const color = Color.fromLevel(entry.level);
            const line_count = TerminalBuffer.lineCount(entry.text, width);
            TerminalBuffer.drawWrappedText(
                entry.text,
                component_pos.x,
                component_pos.y + y_pos,
                width,
                line_count,
                0,
                color.fg,
                color.bg,
            ) catch {};
            y_pos += line_count;
        }
    } else {
        // render bottom to top, cutoff happens at the last log entry
        var remaining_row_count = height;
        var entry_idx = self.logger.entries.len;
        while (remaining_row_count > 0) {
            entry_idx -= 1;

            const entry = self.logger.entries.at(entry_idx);
            const color = Color.fromLevel(entry.level);
            const line_count = TerminalBuffer.lineCount(entry.text, width);

            if (line_count <= remaining_row_count) {
                TerminalBuffer.drawWrappedText(
                    entry.text,
                    component_pos.x,
                    component_pos.y + remaining_row_count - line_count,
                    width,
                    line_count,
                    0,
                    color.fg,
                    color.bg,
                ) catch {};
                remaining_row_count -= line_count;
            } else {
                const skip = line_count - remaining_row_count;
                TerminalBuffer.drawWrappedText(
                    entry.text,
                    component_pos.x,
                    component_pos.y,
                    width,
                    remaining_row_count,
                    skip,
                    color.fg,
                    color.bg,
                ) catch {};
                remaining_row_count = 0;
            }
        }
    }
}

const Color = struct {
    bg: u32,
    fg: u32,

    fn fromLevel(level: std.log.Level) Color {
        return switch (level) {
            .debug => .{ .bg = TerminalBuffer.Color.DEFAULT, .fg = TerminalBuffer.Color.TRUE_DIM_WHITE },
            .info => .{ .bg = TerminalBuffer.Color.DEFAULT, .fg = TerminalBuffer.Color.TRUE_WHITE },
            .warn => .{ .bg = TerminalBuffer.Color.DEFAULT, .fg = TerminalBuffer.Color.TRUE_YELLOW },
            .err => .{ .bg = TerminalBuffer.Color.DEFAULT, .fg = TerminalBuffer.Color.TRUE_RED },
        };
    }
};
