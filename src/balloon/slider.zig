//! A fixed-height control row in unscaled balloon coordinates. The hit map
//! retains this exact track while the displayed balloon is frozen.
const std = @import("std");
const model = @import("model.zig");
const fill = @import("paint.zig").fill;
const Bitmap = @import("../surface/model.zig").Bitmap;
const Display = @import("../prompt_value.zig").Slider.Display;

pub const height = 28;
pub const min_width = 144;
const ink = model.Color{ .r = 32, .g = 36, .b = 43 };
const paper = model.Color{ .r = 255, .g = 254, .b = 248 };
const blue = model.Color{ .r = 20, .g = 73, .b = 156 };

pub const Track = struct {
    bounds: model.Rect,
    display: Display,

    // Leave room for the whole thumb at either endpoint. Widen before
    // subtraction: an SSP range can span all 2^32 signed values.
    fn length(self: Track) i64 {
        return self.bounds.width() - 13;
    }

    fn span(self: Track) i64 {
        return @as(i64, self.display.range.max) - self.display.range.min;
    }

    pub fn thumb(self: Track) i32 {
        const start = self.bounds.left + 6;
        if (self.span() == 0) return start;
        const n = @as(i64, self.display.value) - self.display.range.min;
        return @intCast(start + @divTrunc(n * self.length() + @divTrunc(self.span(), 2), self.span()));
    }

    pub fn grabOffset(self: Track, x: i32) i32 {
        const delta = x - self.thumb();
        return if (@abs(delta) <= 5) delta else 0;
    }

    pub fn valueAt(self: Track, x: i32) i32 {
        // A precise keyboard value need not be representable by a pixel.
        if (x == self.thumb()) return self.display.value;
        const offset = @as(i64, x) - self.bounds.left - 6;
        if (offset <= 0) return self.display.range.min;
        if (offset >= self.length()) return self.display.range.max;
        return @intCast(self.display.range.min + @divTrunc(offset * self.span() + @divTrunc(self.length(), 2), self.length()));
    }
};

fn rect(x: i32, y: i32, w: i32, h: i32) model.Rect {
    return .{ .left = x, .top = y, .right = x + w, .bottom = y + h };
}

/// Keep existing balloonc buttons; draw only missing actions on the row.
pub fn draw(dst: Bitmap, top: i32, display: Display, buttons: *@import("../balloon.zig").Buttons) void {
    const width: i32 = @intCast(dst.width);
    fill(dst, rect(0, top, width, height), ink);
    fill(dst, rect(1, top + 1, width - 2, height - 2), paper);
    var end = width - 4;
    inline for (.{ "cancel", "ok" }) |action| {
        const button = &@field(buttons, action);
        if (button.* == null) {
            const cancel = comptime std.mem.eql(u8, action, "cancel");
            const box = rect(end - 24, top + 3, 24, 22);
            button.* = box;
            fill(dst, box, if (cancel) ink else blue);
            for (0..11) |index| {
                const i: i32 = @intCast(index);
                const x = box.left + 6 + i;
                const y = box.top + 5;
                if (cancel) fill(dst, rect(x, y + i, 3, 3), paper);
                fill(dst, rect(x, y + (if (!cancel and i < 4) 2 + i else 10 - i), 3, 3), paper);
            }
            end -= 28;
        }
    }
    const track = Track{ .bounds = rect(4, top + 2, end - 4, height - 4), .display = display };
    const x = track.thumb();
    const left = track.bounds.left + 6;
    fill(dst, rect(left, top + 12, @intCast(track.length() + 1), 4), .{ .r = 142, .g = 149, .b = 160 });
    fill(dst, rect(left, top + 12, x - left, 4), blue);
    fill(dst, rect(x - 5, top + 5, 11, 18), blue);
    fill(dst, rect(x - 1, top + 9, 3, 10), paper);
    buttons.slider = track;
}
