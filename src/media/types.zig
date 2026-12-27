//! A snapshot borrows its strings from the caller's per-sample arena, never
//! from the player, a D-Bus message, or a WinRT object.
const Bytes = []const u8;

pub const max_sessions = 16;
pub const max_field = 4096;

pub const Track = struct {
    source: Bytes,
    title: Bytes,
    artist: Bytes = "",
    album: Bytes = "",
    albumartist: Bytes = "",
    subtitle: Bytes = "",
    genre: Bytes = "",
    duration: ?u64 = null,
    track_id: Bytes = "",
    video: bool = false,
    // A temporary read failure is not a stop. A confirmed stop is represented
    // by absence from the snapshot, not by a fabricated track.
    playing: ?bool = true,

    pub fn unavailable(source: Bytes) Track {
        return .{ .source = source, .title = "", .playing = null };
    }
};
