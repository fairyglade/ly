const std = @import("std");
const Allocator = std.mem.Allocator;
const GameOfLifeMode = @import("../enums.zig").GameOfLifeMode;

const ly_ui = @import("ly-ui");
const Cell = ly_ui.Cell;
const TerminalBuffer = ly_ui.TerminalBuffer;
const Widget = ly_ui.Widget;

const ly_core = ly_ui.ly_core;
const interop = ly_core.interop;
const TimeOfDay = interop.TimeOfDay;

const GameOfLife = @This();

const NEIGHBOR_DIRS = [_][2]i8{
    .{ -1, -1 }, .{ -1, 0 }, .{ -1, 1 },
    .{ 0, -1 },  .{ 0, 1 },  .{ 1, -1 },
    .{ 1, 0 },   .{ 1, 1 },
};

//                                     dead    ▀       ▄       █
const halfblock_mode_chars: [4]u21 = .{ ' ', 0x2580, 0x2584, 0x2588 };

instance: ?Widget = null,
start_time: TimeOfDay,
allocator: Allocator,
terminal_buffer: *TerminalBuffer,
game_mode: GameOfLifeMode,
current_grid: []bool,
next_grid: []bool,
frame_counter: usize,
generation: u64,
fg_color: u32,
entropy_interval: usize,
frame_delay: usize,
initial_density: f32,
animate: *bool,
timeout_sec: u12,
animation_frame_delay: u16,
width: usize,
height: usize,

// Where N is the amount of neighbors, determines if the cell can survive/be born
// by checking if the Nth bit (where if N == 0, it is the least significant bit,
// or 2 to the power of 0) is set to 1.
cell_survival: u9,
cell_birth: u9,

alive_cell: Cell,
dead_cell: Cell,

pub fn init(
    allocator: Allocator,
    terminal_buffer: *TerminalBuffer,
    fg_color: u32,
    entropy_interval: usize,
    frame_delay: usize,
    initial_density: f32,
    animate: *bool,
    timeout_sec: u12,
    animation_frame_delay: u16,
    string_cell_survival: []const u8,
    string_cell_birth: []const u8,
    gameoflife_mode: GameOfLifeMode,
) !GameOfLife {
    const grid_scale = gridScaleFromConfig(gameoflife_mode);
    const width = terminal_buffer.width * grid_scale.x;
    const height = terminal_buffer.height * grid_scale.y;
    const grid_size = width * height;

    const current_grid = try allocator.alloc(bool, grid_size);
    const next_grid = try allocator.alloc(bool, grid_size);

    var game = GameOfLife{
        .instance = null,
        .start_time = try interop.getTimeOfDay(),
        .allocator = allocator,
        .terminal_buffer = terminal_buffer,
        .current_grid = current_grid,
        .next_grid = next_grid,
        .frame_counter = 0,
        .generation = 0,
        .fg_color = fg_color,
        .entropy_interval = entropy_interval,
        .frame_delay = frame_delay,
        .initial_density = initial_density,
        .animate = animate,
        .timeout_sec = timeout_sec,
        .animation_frame_delay = animation_frame_delay,
        .width = width,
        .height = height,
        .cell_birth = 0,
        .cell_survival = 0,
        .game_mode = gameoflife_mode,
        .dead_cell = .{ .ch = ' ', .fg = fg_color, .bg = terminal_buffer.bg },
        .alive_cell = .{ .ch = 0x2588, .fg = fg_color, .bg = terminal_buffer.bg }, //0x2588 is █
    };

    for (string_cell_survival) |c| switch (c) {
        '0'...'8' => game.cell_survival |= (@as(u9, 1) << @truncate(@as(u9, c - '0'))),
        else => {},
    };
    for (string_cell_birth) |c| switch (c) {
        '0'...'8' => game.cell_birth |= (@as(u9, 1) << @truncate(@as(u9, c - '0'))),
        else => {},
    };

    // Initialize grid
    game.initializeGrid();

    return game;
}

pub fn widget(self: *GameOfLife) *Widget {
    if (self.instance) |*instance| return instance;
    self.instance = Widget.init(
        "GameOfLife",
        null,
        self,
        deinit,
        realloc,
        draw,
        update,
        null,
        calculateTimeout,
    );
    return &self.instance.?;
}

fn deinit(self: *GameOfLife) void {
    self.allocator.free(self.current_grid);
    self.allocator.free(self.next_grid);
}

fn realloc(self: *GameOfLife) !void {
    const scale = gridScaleFromConfig(self.game_mode);
    const new_width = self.terminal_buffer.width * scale.x;
    const new_height = self.terminal_buffer.height * scale.y;
    const new_size = new_width * new_height;

    const current_grid = try self.allocator.realloc(self.current_grid, new_size);
    const next_grid = try self.allocator.realloc(self.next_grid, new_size);

    self.current_grid = current_grid;
    self.next_grid = next_grid;
    self.width = new_width;
    self.height = new_height;

    self.initializeGrid();
    self.generation = 0;
}

fn gridScaleFromConfig(mode: GameOfLifeMode) struct { x: usize, y: usize } {
    return switch (mode) {
        .fullblock => .{ .x = 1, .y = 1 },
        .halfblock => .{ .x = 1, .y = 2 },
    };
}

fn draw(self: *GameOfLife) void {
    if (!self.animate.*) return;

    // Update game state at controlled frame rate
    self.frame_counter += 1;
    if (self.frame_counter >= self.frame_delay) {
        self.frame_counter = 0;
        self.updateGeneration();
        self.generation += 1;

        // Add entropy based on configuration (0 = disabled, >0 = interval)
        if (self.entropy_interval > 0 and self.generation % self.entropy_interval == 0) {
            self.addEntropy();
        }
    }

    // Render with the configured color
    switch (self.game_mode) {
        .fullblock => self.drawFullBlockMode(),
        .halfblock => self.drawHalfBlockMode(),
    }
}

fn drawFullBlockMode(self: *GameOfLife) void {
    for (0..self.height) |y| {
        const row_offset = y * self.width;
        for (0..self.width) |x| {
            const cell = if (self.current_grid[row_offset + x]) self.alive_cell else self.dead_cell;
            cell.put(x, y) catch {};
        }
    }
}

fn drawHalfBlockMode(self: *GameOfLife) void {
    var y: usize = 0;
    while (y < self.height) : (y += 2) {
        const upper_offset = y * self.width;
        const lower_offset = (y + 1) * self.width;
        for (0..self.width) |x| {
            var char: u8 = 0;
            char += if (self.current_grid[upper_offset + x]) 1 else 0;
            char += if (self.current_grid[lower_offset + x]) 2 else 0;
            const cell = Cell{ .ch = halfblock_mode_chars[char], .fg = self.fg_color, .bg = self.terminal_buffer.bg };
            //We divide by 2 here because we are incrementing by 2 in the loop, and for plecing the
            // char cell we need the y to be half of it's current value in the calculation.
            cell.put(x, y >> 1) catch {}; //'>> 1' is effectively dividing by 2 here
        }
    }
}

fn update(self: *GameOfLife, _: *anyopaque) !void {
    const time = try interop.getTimeOfDay();

    if (self.timeout_sec > 0 and time.seconds - self.start_time.seconds > self.timeout_sec) {
        self.animate.* = false;
    }
}

fn calculateTimeout(self: *GameOfLife, _: *anyopaque) !?usize {
    if (!self.animate.*) return null;
    return self.animation_frame_delay;
}

fn updateGeneration(self: *GameOfLife) void {
    // Conway's Game of Life rules with optimized neighbor counting
    for (0..self.height) |y| {
        const row_offset = y * self.width;
        for (0..self.width) |x| {
            const index = row_offset + x;
            const neighbors = self.countNeighborsOptimized(x, y);
            const is_alive = self.current_grid[index];

            // Optimized rule application
            self.next_grid[index] = if (is_alive)
                self.cell_survival & (@as(u9, 1) << @truncate(neighbors)) != 0
            else
                self.cell_birth & (@as(u9, 1) << @truncate(neighbors)) != 0;
        }
    }

    // Efficient grid swap
    std.mem.swap([]bool, &self.current_grid, &self.next_grid);
}

fn countNeighborsOptimized(self: *GameOfLife, x: usize, y: usize) u8 {
    var count: u8 = 0;

    for (NEIGHBOR_DIRS) |dir| {
        const neighbor_x = @as(i32, @intCast(x)) + dir[0];
        const neighbor_y = @as(i32, @intCast(y)) + dir[1];
        const width_i32: i32 = @intCast(self.width);
        const height_i32: i32 = @intCast(self.height);

        // Toroidal wrapping with modular arithmetic
        const wx: usize = @intCast(@mod(neighbor_x + width_i32, width_i32));
        const wy: usize = @intCast(@mod(neighbor_y + height_i32, height_i32));

        if (self.current_grid[wy * self.width + wx]) {
            count += 1;
        }
    }

    return count;
}

fn initializeGrid(self: *GameOfLife) void {
    const total_cells = self.width * self.height;

    // Clear grid
    @memset(self.current_grid, false);
    @memset(self.next_grid, false);

    // Random initialization with configurable density
    for (0..total_cells) |i| {
        self.current_grid[i] = self.terminal_buffer.random.float(f32) < self.initial_density;
    }
}

fn addEntropy(self: *GameOfLife) void {
    // Add fewer random cells but in clusters for more interesting patterns
    const clusters = 2;
    for (0..clusters) |_| {
        const cx = self.terminal_buffer.random.intRangeAtMost(usize, 1, self.width - 2);
        const cy = self.terminal_buffer.random.intRangeAtMost(usize, 1, self.height - 2);

        // Small cluster around center point
        for (0..3) |dy| {
            for (0..3) |dx| {
                if (self.terminal_buffer.random.float(f32) < 0.4) {
                    const x = (cx + dx) % self.width;
                    const y = (cy + dy) % self.height;
                    self.current_grid[y * self.width + x] = true;
                }
            }
        }
    }
}
