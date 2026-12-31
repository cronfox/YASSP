const std = @import("std");
const builtin = @import("builtin");
const fold = @import("filename.zig").fold;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const testing = std.testing;

pub const Key = enum {
    name,
    menu_shell_size,
    menu_other_scale,
    menu_reset_display,
    confirm_reset_display,
    menu_balloon_size,
    menu_talk,
    menu_voice_synthesis,
    menu_voice_recognition,
    voice_synthesis_consent,
    voice_recognition_consent,
    voice_synthesis_failed,
    voice_recognition_failed,
    voice_busy,
    menu_messenger,
    messenger_title,
    messenger_to,
    messenger_body,
    messenger_send,
    messenger_reply,
    messenger_waiting,
    messenger_silent,
    messenger_invalid,
    messenger_encoding,
    messenger_gone,
    messenger_failed,
    messenger_unavailable,
    menu_hide,
    menu_topmost,
    menu_talk_ghost,
    menu_compatible_mode,
    menu_movement,
    menu_movement_ghost,
    menu_movement_free,
    menu_movement_limited,
    menu_balloon_correction,
    menu_quiet,
    menu_minimize,
    menu_ignore_seriko_move,
    menu_defined_only,
    menu_foreground,
    menu_raise_talk,
    menu_raise_except_updates,
    menu_raise_never,
    menu_lower_after_talk,
    menu_manager_proxy,
    menu_reset,
    menu_settings,
    menu_functions,
    menu_explorer,
    menu_calendar,
    menu_sntp,
    menu_preferences,
    menu_ghost_preferences,
    menu_charset,
    menu_install,
    menu_portal,
    menu_recommend,
    menu_update,
    menu_update_platform,
    menu_readme,
    menu_balloon_readme,
    balloon_mismatch,
    balloon_recommended_for,
    balloon_remove_offer,
    menu_vanish,
    menu_reset_balloon,
    menu_reload,
    menu_address_bar,
    menu_purge_ghost_cache,
    menu_reload_info,
    menu_update_fmo,
    address_prompt,
    address_invalid,
    menu_biff,
    menu_biff_all,
    menu_switch,
    menu_call,
    menu_call_temporary,
    menu_keep_temporary,
    menu_temporary_status,
    menu_shell,
    menu_dress,
    menu_balloon,
    menu_recent,
    menu_close,
    menu_quit,
    menu_leave_dialogue,
    menu_force_quit,
    vanish_question,
    vanish_next,
    vanish_accept,
    menu_information,
    system_info,
    system_info_privacy,
    system_info_export,
    system_info_failed,
    inspector_scripts,
    inspector_scripts_hint,
    inspector_scripts_clear,
    runtime_log,
    log_time,
    log_level,
    log_category,
    log_flow,
    log_event,
    log_timing,
    log_summary,
    log_ghosts,
    log_categories,
    log_levels,
    log_errors,
    log_related,
    log_reset,
    log_verbose,
    log_capture,
    log_privacy,
    log_pause,
    log_copy,
    log_save_csv,
    log_save_json,
    log_save_hint,
    log_save_failed,
    log_visible,
    log_dropped,
    log_detail,
    log_hint,
    log_inspect,
    log_hex,
    log_request,
    log_response,
    log_off,
    log_private,
    log_oversized,
    log_expired,
    settings_title,
    general,
    playback,
    display,
    dialogue,
    developer,
    about,
    general_heading,
    playback_heading,
    display_heading,
    dialogue_heading,
    developer_heading,
    about_heading,
    interface_group,
    menu_group,
    program_group,
    program_mode,
    program_ghost_path,
    program_ssp,
    program_restricted,
    program_help,
    program_ssp_warning,
    map_windows_programs,
    program_mapping_help,
    media_group,
    audio_cd_group,
    privacy_group,
    window_group,
    scale_group,
    switcher_group,
    speed_group,
    timeouts_group,
    diagnostics_group,
    developer_group,
    version_group,
    links_group,
    topmost,
    shell_scale,
    balloon_scale,
    scale_help,
    show_taskbar,
    text_speed,
    balloon_timeout,
    choice_timeout,
    timeout_help,
    help,
    project_home,
    latest_release,
    baseware_title,
    baseware_ready,
    baseware_browse,
    baseware_open,
    baseware_not_newer,
    baseware_quit,
    third_party,
    copy_info,
    copied_info,
    copy_failed,
    link_failed,
    developer_three,
    developer_two,
    developer_one,
    developer_enabled,
    developer_already,
    developer_disabled,
    trace_shiori,
    trace_help,
    disable_developer,
    inspector_open,
    inspector_title,
    inspector_engine,
    inspector_version,
    inspector_scope,
    inspector_surface_id,
    inspector_elements,
    inspector_collision,
    inspector_animation,
    inspector_event_id,
    inspector_get,
    inspector_notify,
    inspector_log,
    inspector_debug,
    inspector_open_log,
    inspector_log_help,
    inspector_surface,
    inspector_preview,
    inspector_request,
    inspector_request_help,
    language,
    balloon_encoding,
    readme_encoding,
    automatic,
    ghost_menu,
    choose_ghost,
    language_help,
    import_language,
    import_title,
    import_filter,
    import_ok,
    import_invalid,
    import_failed,
    import_exists,
    import_unavailable,
    music,
    video,
    audio_cd,
    media_help,
    media_privacy,
    ok,
    cancel,
    apply,
    settings_failed,
    settings_open_failed,
    graph_ai,
    graph_ghost,
    graph_balloon,
    graph_value,
    graph_added,
    graph_total,
    graph_max,
    graph_boots,
    graph_selections,
    graph_time,
    graph_ratio,
    graph_empty,
    ghost_options_title,
    ghost_display_group,
    ghost_use_defaults,
    ghost_override_help,
    ghost_restore,
    ghost_pending,
    user_info_group,
    user_info_help,
    user_info_share,
    user_info_nickname,
    user_info_full_name,
    user_info_birthday,
    user_info_gender,
    user_info_undef,
    user_info_male,
    user_info_female,
    user_info_invalid,
    user_info_failed,
    ghost_busy,
    wine_settings,
    wine_global_title,
    wine_global_label,
    wine_inherit,
    wine_automatic,
    wine_browse,
    wine_current,
    wine_restart,
    wine_missing,
    wine_invalid,
    wine_save_failed,
    wine_env_override,
    wine_title,
    wine_heading,
    wine_required,
    ghost_terms_title,
    ghost_terms_accept,
    ssp,
    ssp_heading,
    ssp_note,
    ssp_online,
    ssp_ghost,
    ssp_ghost2,
    ssp_folder,
    ssp_dictation,
    ssp_network,
    ssp_network2,
    ssp_biff,
    ssp_application,
    ssp_messenger,
    ssp_ipmessenger,
    ssp_international,
    guide_setup,
    guide_ghost,
    guide_folder,
    guide_display,
    guide_dictation,
    guide_talk,
    guide_network,
    guide_biff,
    guide_application,
    guide_messenger,
    guide_international,
    guide_developer,
    wallpaper_title,
    wallpaper_set,
    wallpaper_drop,
    wallpaper_reset,
    wallpaper_apply,
    wallpaper_failed,
    terms_title,
    terms_heading,
    install_inspect,
    install_download,
    install_review,
    decline,
    accept,
    missing_font,
    missing_font_title,
    surface_title,
    archive_title,
    archive_filter,
    archive_help,
    input,
    password,
    communicate,
    teach,
    input_help,
    textarea_help,
    send_box,
    installed,
    ghost_running,
    install_failed,
    no_ghost,
    ghost_path,
    balloon_path,
    startup_failed,

    ex_title,
    ex_start,
    ex_file,
    ex_edit,
    ex_type,
    ex_functions,
    ex_settings,
    ex_stay,
    ex_favorites_only,
    ex_search,
    ex_select_all,
    ex_copy,
    ex_close,
    ex_back,
    ex_columns,
    ex_status,
    ex_favorite_column,
    ex_name,
    ex_author,
    ex_path,
    ex_group,
    ex_sakura,
    ex_kero,
    ex_installed,
    ex_updated,
    ex_result,
    ex_ghost,
    ex_shell,
    ex_balloon,
    ex_dress,
    ex_language,
    ex_headline,
    ex_plugin,
    ex_calendar_skin,
    ex_calendar_plugin,
    ex_switch,
    ex_run,
    ex_read,
    ex_execute,
    ex_toggle,
    ex_refresh,
    ex_install,
    ex_favorite,
    ex_call,
    ex_shells,
    ex_folder,
    ex_site,
    ex_website,
    ex_readme,
    ex_trash,
    ex_move,
    ex_default,
    ex_priority,
    ex_enable,
    ex_logging,
    ex_update,
    ex_check,
    ex_clear_results,
    ex_manifests,
    ex_nar,
    ex_both,
    ex_zip,
    ex_shortcut,
    ex_startup,
    ex_calendar,
    ex_export,
    ex_preferences,
    ex_import_language,
    ex_active,
    ex_enabled,
    ex_disabled,
    ex_preferred,
    ex_default_mark,
    ex_ready,
    ex_available,
    ex_done,
    ex_failed,
    ex_stale,
    ex_busy,
    ex_protected,
    ex_language_pack,
    ex_base_group,
    ex_choose_group,
    ex_confirm_trash,
    ex_confirm_network,
    web_trust_origin,
    web_allow_origin,
    sntp_query,
    sntp_correct_linux,
    sntp_correct_windows,
    ex_confirm_update,
    ex_confirm_update_test,
    ex_confirm_script_update,
    ex_update_recovery,
    ex_confirm_launch,
    desktop_web,
    desktop_mail,
    desktop_folder,
    desktop_document,
    ex_confirm_startup,
    ex_confirm_publish,
    ex_confirm_many,
    ex_confirm_plugin,
    ex_confirm_associated,
    ex_unavailable,
    ex_no_schedule,
    ex_post_provider,
    ex_post_inbox,
    ex_post_title,
    ex_post_time,
    ex_post_allow,
    ex_post_submit,
    ex_post_sent,
    ex_no_results,
    ex_no_items,
    ex_count,
    ex_selected,
    ex_unknown_date,
    ex_favorites,
    ex_offline,
    ex_cancel,
    ex_group_hint,
    ex_refresh_required,
    bin_confirm,
    bin_warning,
    bin_continue,
};

pub const Code = struct {
    buf: [32]u8 = @splat(0),

    /// The empty code means automatic and is never a filename.
    pub fn parse(str: Bytes) ?Code {
        var code: Code = .{};
        if (str.len >= code.buf.len) return null;
        for (str) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return null;
        @memcpy(code.buf[0..str.len], str);
        return code;
    }

    pub fn slice(self: *const Code) Bytes {
        return std.mem.sliceTo(&self.buf, 0);
    }
};

pub const Choice = struct {
    code: Code,
    name: [:0]const u8,
};

pub const ImportResult = union(enum) { success: Code, invalid, failed, exists, unavailable };

// Sort the enum names once, not once per line of each embedded catalog.
const field_names = std.StaticStringMap(Key).initEnum();
const Fields = std.enums.EnumArray(Key, ?Bytes);
const Labels = std.enums.EnumArray(Key, [:0]const u8);
const Profile = enum { none, startup, imported };
const Translation = struct {
    labels: Labels,
    path: Bytes = "",
    profile: Profile = .none,

    fn directory(self: *const Translation) Bytes {
        return std.fs.path.dirname(self.path) orelse "";
    }

    // A rescan must neither leak a fresh catalog on every F5 nor make an
    // unchanged language look like a switch to the settings controller.
    fn overlay(a: Allocator, prior: ?*const Translation, old: ?*const Translation, code: Code, fields: *const Fields, path: Bytes, profile: Profile) !*const Translation {
        var labels = if (prior) |p| p.labels else Labels.initFill("");
        var changed = old == null or !std.mem.eql(u8, old.?.path, path) or old.?.profile != profile;
        for (std.enums.values(Key), fields.values, &labels.values) |key, field, *slot| {
            const value = field orelse if (prior == null and key == .name) code.slice() else slot.*;
            if (old) |previous| {
                const saved = previous.labels.get(key);
                if (std.mem.eql(u8, saved, value)) {
                    slot.* = saved;
                    continue;
                }
                changed = true;
            }
            if (!std.mem.eql(u8, slot.*, value)) slot.* = try a.dupeSentinel(u8, value, 0);
        }
        if (!changed) return old.?;
        const out = try a.create(Translation);
        out.* = .{ .labels = labels, .path = try a.dupe(u8, path), .profile = profile };
        return out;
    }
};

const bundled = [_]Translation{
    embedded(@embedFile("en.lang")),
    embedded(@embedFile("zh-CN.lang")),
    embedded(@embedFile("ja.lang")),
};
const bundled_list = blk: {
    var list: [bundled.len]Choice = undefined;
    for (.{ "en", "zh-CN", "ja" }, 0..) |code, i| {
        list[i] = .{ .code = Code.parse(code).?, .name = bundled[i].labels.get(.name) };
    }
    break :blk list;
};

fn embedded(comptime data: Bytes) Translation {
    @setEvalBranchQuota(500_000);
    var fields = Fields.initFill(null);
    _ = parseInto(&fields, data);
    var labels = Labels.initUndefined();
    for (std.enums.values(Key)) |key| {
        const value = fields.get(key) orelse @compileError("Missing or invalid embedded label: " ++ @tagName(key));
        labels.set(key, value ++ "");
    }
    return .{ .labels = labels };
}

pub const max_label_bytes = 4096;

fn validLabel(value: Bytes) bool {
    if (value.len == 0 or value.len > max_label_bytes) return false;
    const view = std.unicode.Utf8View.init(value) catch return false;
    var iter = view.iterator();
    while (iter.nextCodepoint()) |c| switch (c) {
        0...31, 127...159, 0x2028, 0x2029 => return false,
        else => {},
    };
    return true;
}

/// Fields borrow the input. Last valid line wins; malformed or unknown lines
/// never erase an earlier value. No escapes, substitutions or inline comments.
fn parseInto(fields: *Fields, data: Bytes) bool {
    const body = std.mem.cutPrefix(u8, data, "\xef\xbb\xbf") orelse data;
    var lines = std.mem.splitScalar(u8, body, '\n');
    var found = false;
    while (lines.next()) |raw| {
        const line = std.mem.trimStart(u8, std.mem.cutSuffix(u8, raw, "\r") orelse raw, " \t");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        const left, const right = std.mem.cutScalar(u8, line, '=') orelse continue;
        const key = field_names.get(std.mem.trimEnd(u8, left, " \t")) orelse continue;
        const value = std.mem.trim(u8, right, " \t");
        if (!validLabel(value)) continue;
        fields.set(key, value);
        found = true;
    }
    return found;
}

const max_external = 64;
pub const max_choices = bundled.len + max_external;
const max_file_size = 256 * 1024;

const extension = ".lang";
const Filename = [32 + extension.len]u8;

fn fileCode(name: Bytes) ?Code {
    if (name.len <= extension.len or !std.ascii.endsWithIgnoreCase(name, extension)) return null;
    const stem = name[0 .. name.len - extension.len];
    if (builtin.os.tag == .windows) {
        for ([_]Bytes{ "con", "prn", "aux", "nul" }) |device| if (std.ascii.eqlIgnoreCase(stem, device)) return null;
        if (stem.len == 4 and std.ascii.isDigit(stem[3]) and
            (std.ascii.startsWithIgnoreCase(stem, "com") or std.ascii.startsWithIgnoreCase(stem, "lpt"))) return null;
    }
    return Code.parse(stem);
}

// Keep the same first 64 custom codes regardless of directory enumeration order.
// Remember each source's actual spelling, even on case-sensitive filesystems.
const Candidates = struct {
    const Entry = struct {
        code: Code,
        names: [3]Filename = @splat(@splat(0)),
        package: [Io.Dir.max_name_bytes]u8 = @splat(0),
    };

    items: [bundled.len + max_external]Entry = undefined,
    len: usize = bundled.len,

    fn discoverPackages(self: *Candidates, io: Io, tmp: Allocator, root: Io.Dir) !void {
        // Count all spellings (even files and links) before opening any package.
        var names: std.StringHashMapUnmanaged(?Bytes) = .empty;
        var iter = root.iterate();
        while (try iter.next(io)) |entry| {
            if (!@import("nar/types.zig").component(entry.name)) continue;
            var buf: [Io.Dir.max_name_bytes]u16 = undefined;
            const key = std.mem.sliceAsBytes(try fold(entry.name, &buf));
            const slot = try names.getOrPut(tmp, key);
            if (slot.found_existing) {
                slot.value_ptr.* = null;
                continue;
            }
            slot.key_ptr.* = try tmp.dupe(u8, key);
            slot.value_ptr.* = if (entry.kind == .directory or entry.kind == .unknown) try tmp.dupe(u8, entry.name) else null;
        }
        var it = names.valueIterator();
        while (it.next()) |value| {
            const package = value.* orelse continue;
            const dir = Source.openDir(io, root, package, true) orelse continue;
            defer dir.close(io);
            self.discover(io, dir, .package, package, &.{});
        }
    }

    fn discover(self: *Candidates, io: Io, dir: Io.Dir, layer: Layer, package: Bytes, deferred: []const Code) void {
        const source = @backingInt(layer);
        var iter = dir.iterate();
        while (iter.next(io) catch null) |entry| {
            if (entry.kind != .file and entry.kind != .unknown) continue;
            const code = fileCode(entry.name) orelse continue;
            if (layer == .user and excluded(code, deferred)) continue;
            var i: usize = 0;
            while (i < self.len) : (i += 1) {
                const order = std.ascii.orderIgnoreCase(code.slice(), self.items[i].code.slice());
                if (order == .eq or (order == .lt and i >= bundled.len)) break;
            }
            if (i == self.items.len) continue;
            if (i == self.len or !std.ascii.eqlIgnoreCase(code.slice(), self.items[i].code.slice())) {
                self.len = @min(self.len + 1, self.items.len);
                @memmove(self.items[i + 1 .. self.len], self.items[i .. self.len - 1]);
                self.items[i] = .{ .code = code };
            }
            const item = &self.items[i];
            const name = &item.names[source];
            if (name[0] != 0) {
                // Duplicate packages resolve by folder name, not iteration order.
                switch (std.mem.order(u8, package, std.mem.sliceTo(&item.package, 0))) {
                    .gt => continue,
                    .eq => if (std.mem.order(u8, entry.name, std.mem.sliceTo(name, 0)) != .lt) continue,
                    .lt => {},
                }
            }
            if (layer == .package) {
                @memcpy(item.package[0..package.len], package);
                if (package.len < item.package.len) item.package[package.len] = 0;
            }
            @memcpy(name[0..entry.name.len], entry.name);
            if (i >= bundled.len and (source == 0 or item.names[0][0] == 0)) item.code = code;
        }
    }
};

fn excluded(code: Code, deferred: []const Code) bool {
    for (deferred) |other| if (std.ascii.eqlIgnoreCase(code.slice(), other.slice())) return true;
    return false;
}

const Layer = enum { program, package, user };

const Source = struct {
    dir: Io.Dir,
    path: Bytes,

    fn openDir(io: Io, parent: Io.Dir, path: Bytes, iterate: bool) ?Io.Dir {
        const dir = parent.openDir(io, path, .{ .iterate = iterate, .follow_symlinks = false }) catch return null;
        // On Windows no-follow opens the reparse point itself.
        if (builtin.os.tag == .windows) {
            if (dir.stat(io)) |stat| {
                if (stat.kind == .directory) return dir;
            } else |_| {}
            dir.close(io);
            return null;
        }
        return dir;
    }

    // Resolve each installed component using the same ordinal comparison as
    // the installer. Even an exact match must be unique under case folding.
    fn packageDir(io: Io, parent: Io.Dir, name: Bytes) ?Io.Dir {
        var key_buf: [Io.Dir.max_name_bytes]u16 = undefined;
        const key = fold(name, &key_buf) catch unreachable;
        var spelling: [Io.Dir.max_name_bytes]u8 = undefined;
        var len: usize = 0;
        var iter = parent.iterate();
        while (iter.next(io) catch return null) |entry| {
            var buf: [Io.Dir.max_name_bytes]u16 = undefined;
            if (!std.mem.eql(u16, key, fold(entry.name, &buf) catch continue)) continue;
            if (len != 0 or (entry.kind != .directory and entry.kind != .unknown)) return null;
            len = entry.name.len;
            @memcpy(spelling[0..len], entry.name);
        }
        if (len == 0) return null;
        return openDir(io, parent, spelling[0..len], true);
    }

    fn open(io: Io, a: Allocator, parent: Bytes, layer: Layer) !?Source {
        if (parent.len == 0) return null;
        const root = openDir(io, .cwd(), parent, layer == .package) orelse return null;
        defer root.close(io);
        const dir = if (layer == .package) blk: {
            const data = packageDir(io, root, "data") orelse return null;
            defer data.close(io);
            break :blk packageDir(io, data, "language") orelse return null;
        } else openDir(io, root, "i18n", true) orelse return null;
        errdefer dir.close(io);
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const n = dir.realPath(io, &buf) catch {
            dir.close(io);
            return null;
        };
        return .{ .dir = dir, .path = try a.dupe(u8, buf[0..n]) };
    }

    fn read(io: Io, dir: Io.Dir, scratch: Allocator, filename: Bytes, layer: ?Layer) !Bytes {
        // Never open a device or FIFO. Also use O_NONBLOCK on Linux in case
        // the file is exchanged for a pipe between stat and open.
        if (builtin.os.tag != .windows) {
            const entry = try dir.statFile(io, filename, .{ .follow_symlinks = false });
            if (entry.kind != .file) return error.InvalidLanguage;
        }
        const file: Io.File = if (builtin.os.tag == .linux) .{
            .handle = try std.posix.openat(dir.handle, filename, .{ .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true, .NOCTTY = true }, 0),
            .flags = .{ .nonblocking = true },
        } else try dir.openFile(io, filename, .{ .follow_symlinks = false });
        defer file.close(io);
        const stat = try file.stat(io);
        if (stat.kind != .file or stat.size == 0 or stat.size > max_file_size) return error.InvalidLanguage;
        if (layer == .package and stat.nlink > 1) return error.InvalidLanguage;
        const buf = try scratch.alloc(u8, @intCast(stat.size));
        errdefer scratch.free(buf);
        const n = try file.readPositionalAll(io, buf, 0);
        if (n != stat.size or (try file.stat(io)).size != stat.size) return error.InvalidLanguage;
        return buf;
    }
};

const Catalog = struct {
    list: []const Choice = &bundled_list,
    translations: []const *const Translation = &.{ &bundled[0], &bundled[1], &bundled[2] },
    locale: Bytes = "",
    automatic: usize = 0,
    selected: std.atomic.Value(usize) = .init(0),

    exe: Bytes = "",
    rescanned: bool = false,

    fn load(io: Io, a: Allocator, exe: Bytes, base: Bytes, locale: Bytes, deferred: []const Code) !Catalog {
        return (try scan(io, a, exe, base, locale, deferred, null)).?;
    }

    fn scan(io: Io, a: Allocator, exe: Bytes, base: Bytes, locale: Bytes, deferred: []const Code, old: ?*const Catalog) !?Catalog {
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const tmp = scratch.allocator();
        const parent = std.fs.path.dirname(exe) orelse "";
        var candidates: Candidates = .{};
        for (bundled_list, 0..) |choice, i| candidates.items[i] = .{ .code = choice.code };
        var sources: [3]?Source = @splat(null);
        defer for (sources) |source| if (source) |s| s.dir.close(io);
        for (std.enums.values(Layer), &sources) |layer, *source| {
            if (layer == .program and std.mem.eql(u8, parent, base)) continue;
            source.* = try Source.open(io, tmp, if (layer == .program) parent else base, layer);
            const s = source.* orelse continue;
            if (layer == .package) {
                try candidates.discoverPackages(io, tmp, s.dir);
            } else {
                candidates.discover(io, s.dir, layer, "", deferred);
            }
        }

        var list: [max_choices]Choice = undefined;
        var translations: [max_choices]*const Translation = undefined;
        var files = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer files.deinit();
        var n: usize = 0;
        for (candidates.items[0..candidates.len], 0..) |*item, i| {
            defer _ = files.reset(.retain_capacity);
            var fields = Fields.initFill(null);
            var path: Bytes = "";
            var profile: Profile = .none;
            const previous = if (old) |catalog| if (catalog.find(item.code)) |j| catalog.translations[j] else null else null;
            for (sources, &item.names, std.enums.values(Layer)) |source, *name, layer| {
                const s = source orelse continue;
                if (name[0] == 0) continue;
                const filename = std.mem.sliceTo(name, 0);
                const package = if (layer == .package) std.mem.sliceTo(&item.package, 0) else "";
                const dir = if (layer == .package) Source.openDir(io, s.dir, package, false) orelse continue else s.dir;
                defer if (layer == .package) dir.close(io);
                const data = Source.read(io, dir, files.allocator(), filename, layer) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => continue,
                };
                if (parseInto(&fields, data)) {
                    path = try std.fs.path.join(files.allocator(), &.{ s.path, package, filename });
                    if (layer == .user) profile = if (old == null or (previous != null and previous.?.profile == .startup)) .startup else .imported;
                }
            }
            if (path.len == 0) {
                if (i >= bundled.len) continue;
                translations[n] = &bundled[i];
            } else {
                const prior = if (i < bundled.len) &bundled[i] else null;
                translations[n] = try Translation.overlay(a, prior, previous, item.code, &fields, path, profile);
            }
            list[n] = .{ .code = item.code, .name = translations[n].labels.get(.name) };
            n += 1;
        }
        const automatic = localeIndex(list[0..n], locale);
        if (old) |catalog| {
            if (catalog.automatic == automatic and std.mem.eql(*const Translation, catalog.translations, translations[0..n]) and
                std.mem.eql(u8, catalog.exe, exe)) return null;
        }
        return .{
            .list = try a.dupe(Choice, list[0..n]),
            .translations = try a.dupe(*const Translation, translations[0..n]),
            .locale = if (old) |catalog| catalog.locale else try a.dupe(u8, locale),
            .automatic = automatic,
            .exe = if (old != null and std.mem.eql(u8, old.?.exe, exe)) old.?.exe else try a.dupe(u8, exe),
            .rescanned = old != null,
        };
    }

    fn find(self: *const Catalog, language: Code) ?usize {
        for (self.list, 0..) |*choice, i| if (std.ascii.eqlIgnoreCase(choice.code.slice(), language.slice())) return i;
        return null;
    }

    fn index(self: *const Catalog, language: Code) usize {
        if (language.buf[0] == 0) return self.automatic;
        return self.find(language) orelse 0;
    }

    // Copy the choice index, not the translations it points to. Old snapshots
    // (including borrowed menu strings) live in the process arena until exit.
    fn withProfile(self: *const Catalog, io: Io, a: Allocator, dir: Io.Dir, filename: Bytes, code: Code, fields: *const Fields) !*Catalog {
        const old = self.find(code);
        var i = old orelse bundled.len;
        if (old == null) {
            if (self.list.len == bundled.len + max_external) return error.TooManyLanguages;
            while (i < self.list.len and std.ascii.orderIgnoreCase(self.list[i].code.slice(), code.slice()) == .lt) i += 1;
        }
        const tail = if (old != null) i + 1 else i;
        const n = self.list.len + @intFromBool(old == null);
        const list = try a.alloc(Choice, n);
        const translations = try a.alloc(*const Translation, n);
        @memcpy(list[0..i], self.list[0..i]);
        @memcpy(list[i + 1 ..], self.list[tail..]);
        @memcpy(translations[0..i], self.translations[0..i]);
        @memcpy(translations[i + 1 ..], self.translations[tail..]);
        list[i].code = code;
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const len = try dir.realPath(io, &buf);
        const suffix = try std.fmt.bufPrint(buf[len..], "{c}{s}", .{ std.fs.path.sep, filename });
        const path = buf[0 .. len + suffix.len];
        const prior = if (old) |j| self.translations[j] else null;
        translations[i] = try Translation.overlay(a, prior, null, code, fields, path, .imported);
        list[i].name = translations[i].labels.get(.name);
        const out = try a.create(Catalog);
        out.* = .{
            .list = list,
            .translations = translations,
            .locale = self.locale,
            .automatic = localeIndex(list, self.locale),
            .exe = self.exe,
            .rescanned = self.rescanned,
        };
        return out;
    }

    fn select(self: *Catalog, language: Code) void {
        self.selected.store(self.index(language), .release);
    }

    fn label(self: *const Catalog, key: Key) [:0]const u8 {
        return self.lookup(self.selected.load(.acquire), key);
    }

    fn lookup(self: *const Catalog, i: usize, key: Key) [:0]const u8 {
        // Resolve inherited fields against this snapshot's English overlay.
        const value = self.translations[i].labels.get(key);
        return if (value.len == 0) self.translations[0].labels.get(key) else value;
    }
};

fn preferredLocale(all: Bytes, messages: Bytes, lang: Bytes) Bytes {
    if (all.len != 0) return all;
    if (messages.len != 0) return messages;
    return lang;
}

fn sameTag(left: Bytes, right: Bytes) bool {
    if (left.len != right.len) return false;
    for (left, right) |a, b| {
        if (std.ascii.toLower(a) == std.ascii.toLower(b)) continue;
        if ((a == '-' and b == '_') or (a == '_' and b == '-')) continue;
        return false;
    }
    return true;
}

fn localeIndex(list: anytype, locale: Bytes) usize {
    var tag = locale[0 .. std.mem.findAny(u8, locale, ".@") orelse locale.len];
    if (std.ascii.eqlIgnoreCase(tag, "C") or std.ascii.eqlIgnoreCase(tag, "POSIX")) return 0;
    while (tag.len != 0) {
        for (list, 0..) |*choice, i| if (sameTag(tag, choice.code.slice())) return i;
        if (std.ascii.eqlIgnoreCase(tag, "zh")) return 1;
        const end = std.mem.findLastAny(u8, tag, "-_") orelse break;
        tag = tag[0..end];
    }
    return 0;
}

extern "kernel32" fn GetUserDefaultUILanguage() callconv(.winapi) u16;
extern "kernel32" fn LCIDToLocaleName(u32, [*]u16, i32, u32) callconv(.winapi) i32;

fn env(name: [*:0]const u8) Bytes {
    return std.mem.span(std.c.getenv(name) orelse return "");
}

pub fn systemLocale(buf: *[85]u8) Bytes {
    if (builtin.os.tag == .windows) {
        var wide: [85]u16 = undefined;
        const n = LCIDToLocaleName(GetUserDefaultUILanguage(), &wide, wide.len, 0);
        if (n <= 1) return "";
        const len: usize = @intCast(n - 1);
        for (wide[0..len], 0..) |c, i| buf[i] = std.math.cast(u8, c) orelse return "";
        return buf[0..len];
    }
    return preferredLocale(env("LC_ALL"), env("LC_MESSAGES"), env("LANG"));
}

// The settings owner publishes new choices immediately. Only Apply promotes
// them to current: even an overlay of the active code can still be cancelled.
var initial: Catalog = .{};
var available = std.atomic.Value(*Catalog).init(&initial);
var current = std.atomic.Value(*Catalog).init(&initial);

/// Call once at startup with a process-lifetime arena. Publish only a complete
/// catalog; subsequent switches never allocate, mutate or invalidate labels.
pub fn init(io: Io, a: Allocator, exe: Bytes, base: Bytes, language: Code, deferred: []const Code) !void {
    const catalog = try a.create(Catalog);
    var buf: [85]u8 = undefined;
    catalog.* = try Catalog.load(io, a, exe, base, systemLocale(&buf), deferred);
    catalog.select(language);
    available.store(catalog, .release);
    current.store(catalog, .release);
}

pub fn choices() []const Choice {
    return available.load(.acquire).list;
}

/// Refresh the choice list without invalidating borrowed labels or committing
/// a language change. Only Apply promotes the new snapshot to the live UI.
pub fn rescan(io: Io, lifetime: Allocator, exe: Bytes, base: Bytes) !void {
    const old = available.load(.acquire);
    const next = try Catalog.scan(io, lifetime, exe, base, old.locale, &.{}, old) orelse return;
    const catalog = try lifetime.create(Catalog);
    catalog.* = next;
    available.store(catalog, .release);
}

/// A popup borrows unchanged entries and owns the rest until its frame is
/// retired. Discovery must not accidentally apply a pending language import.
pub fn menuChoices(io: Io, arena: Allocator, base: Bytes) ![]const Choice {
    const old = available.load(.acquire);
    const scanned = try Catalog.scan(io, arena, old.exe, base, old.locale, &.{}, old);
    const list = if (scanned) |catalog| catalog.list else old.list;
    var named: ?[]Choice = null;
    for (list, 0..) |*entry, i| {
        for (list, 0..) |*other, j| {
            if (i == j or !std.mem.eql(u8, entry.name, other.name)) continue;
            if (named == null) named = try arena.dupe(Choice, list);
            const code = entry.code.slice();
            const label = try arena.allocSentinel(u8, entry.name.len + code.len + 3, 0);
            _ = std.fmt.bufPrint(label, "{s} ({s})", .{ entry.name, code }) catch unreachable;
            named.?[i].name = label;
            break;
        }
    }
    return named orelse list;
}

/// Revalidate in the profile owner. A delayed native action carries a code,
/// never a filename, a translated label or an index into a different scan.
pub fn menuSelection(io: Io, lifetime: Allocator, exe: Bytes, base: Bytes, target: Bytes) !?Code {
    const code = Code.parse(target) orelse return null;
    try rescan(io, lifetime, exe, base);
    if (target.len == 0) return code;
    const catalog = available.load(.acquire);
    const i = catalog.find(code) orelse return null;
    return catalog.list[i].code;
}

/// The highest-priority file that supplied a label, with its original spelling.
pub fn choicePath(code: Code) Bytes {
    const catalog = available.load(.acquire);
    const i = if (code.buf[0] == 0) catalog.automatic else catalog.find(code) orelse return "";
    return catalog.translations[i].path;
}

/// A package can be replaced or removed before the user applies a rescan.
/// Excluding filenames cannot reconstruct the committed labels in that case.
pub const Snapshot = struct {
    code: Code,
    path: Bytes,
    labels: []const [:0]const u8,
};

pub fn snapshot(a: Allocator, language: Code) !?Snapshot {
    const latest = available.load(.acquire);
    const active = current.load(.acquire);
    if (!latest.rescanned or latest == active or !needsApply(language)) return null;
    const i = active.selected.load(.acquire);
    const translation = active.translations[i];
    var labels: []const [:0]const u8 = &translation.labels.values;
    if (i >= bundled.len) {
        // Freeze the English fallback as well as the custom language's fields.
        const resolved = try a.dupe([:0]const u8, labels);
        for (resolved, active.translations[0].labels.values) |*label, fallback| {
            if (label.len == 0) label.* = fallback;
        }
        labels = resolved;
    }
    return .{ .code = active.list[i].code, .path = translation.path, .labels = labels };
}

/// Resident startup only. The decoded config outlives both resident threads.
/// Keep both views on the committed labels until the next supervisor reload;
/// unrelated settings changes must not implicitly apply a staged language.
pub fn restore(a: Allocator, exe: Bytes, committed: Snapshot) !void {
    if (committed.labels.len != std.enums.values(Key).len) return error.InvalidLanguage;
    const catalog = try a.create(Catalog);
    var buf: [85]u8 = undefined;
    catalog.* = .{ .exe = exe, .locale = try a.dupe(u8, systemLocale(&buf)) };
    const i = catalog.find(committed.code) orelse bundled.len;
    const n = @max(bundled.len, i + 1);
    const list = try a.alloc(Choice, n);
    const translations = try a.alloc(*const Translation, n);
    @memcpy(list[0..bundled.len], catalog.list);
    @memcpy(translations[0..bundled.len], catalog.translations);
    const translation = try a.create(Translation);
    translation.* = .{ .path = committed.path, .labels = Labels.initUndefined() };
    @memcpy(&translation.labels.values, committed.labels);
    list[i] = .{ .code = committed.code, .name = translation.labels.get(.name) };
    translations[i] = translation;
    catalog.list = list;
    catalog.translations = translations;
    catalog.automatic = i;
    catalog.select(committed.code);
    available.store(catalog, .release);
    current.store(catalog, .release);
}

/// A newly started resident must not discover a file the supervisor has
/// installed but not yet applied, even if it matches the system locale.
pub fn deferredLanguages(a: Allocator) ![]const Code {
    const active = current.load(.acquire);
    const latest = available.load(.acquire);
    if (latest == active) return &.{};
    var result: std.ArrayList(Code) = .empty;
    errdefer result.deinit(a);
    for (latest.list, latest.translations) |choice, translation| {
        if (translation.profile != .imported) continue;
        if (active.find(choice.code)) |i| if (active.translations[i] == translation) continue;
        try result.append(a, choice.code);
    }
    return result.items;
}

/// Profiles added since startup may be missing from an already running resident.
pub fn imported(code: Code) bool {
    const catalog = available.load(.acquire);
    // After a changed scan, residents can have stale files even for built-in
    // codes (a removed overlay) and for automatic language selection.
    if (catalog.rescanned) return true;
    const i = if (code.buf[0] == 0) catalog.automatic else catalog.find(code) orelse return false;
    return catalog.translations[i].profile == .imported or
        (i >= bundled.len and catalog.translations[0].profile == .imported);
}

pub fn needsApply(language: Code) bool {
    const old = current.load(.acquire);
    const latest = available.load(.acquire);
    const i = latest.index(language);
    return old.translations[old.selected.load(.acquire)] != latest.translations[i] or
        (i >= bundled.len and old.translations[0] != latest.translations[0]);
}

pub fn apply(language: Code) void {
    const catalog = available.load(.acquire);
    catalog.select(language);
    current.store(catalog, .release);
}

pub fn currentCode() Code {
    const catalog = current.load(.acquire);
    return catalog.list[catalog.selected.load(.acquire)].code;
}

fn isJapanese(code: Bytes) bool {
    return std.ascii.eqlIgnoreCase(code[0 .. std.mem.findAny(u8, code, "-_") orelse code.len], "ja");
}

pub fn japanese() bool {
    const code = currentCode();
    return isJapanese(code.slice());
}

/// Highest-priority directory contributing a valid label for the selected
/// language, or the empty string if it is exclusively embedded.
pub fn currentDirectory() Bytes {
    const catalog = current.load(.acquire);
    return catalog.translations[catalog.selected.load(.acquire)].directory();
}

/// A language pack must not be able to exchange the meaning of buttons
/// on an irreversible system confirmation.
pub fn bundledText(key: Key) [:0]const u8 {
    const language = currentCode();
    for (bundled_list, 0..) |choice, i| {
        if (std.ascii.eqlIgnoreCase(choice.code.slice(), language.slice())) return bundled[i].labels.get(key);
    }
    return bundled[0].labels.get(key);
}

pub fn text(key: Key) [:0]const u8 {
    return current.load(.acquire).label(key);
}

pub fn inLanguage(language: Code, key: Key) [:0]const u8 {
    const catalog = available.load(.acquire);
    return catalog.lookup(catalog.index(language), key);
}

fn profileDir(io: Io, base: Bytes) !Io.Dir {
    if (base.len == 0) return error.MissingProfile;
    try Io.Dir.cwd().createDirPath(io, base);
    const root = Source.openDir(io, .cwd(), base, false) orelse return error.MissingProfile;
    defer root.close(io);
    root.createDir(io, "i18n", .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    return Source.openDir(io, root, "i18n", true) orelse error.MissingProfile;
}

// Compare every spelling, even on case-sensitive volumes. Never follow an
// existing link or treat an unreadable destination as available for writing.
fn profileName(io: Io, dir: Io.Dir, code: Code, expected: Bytes) !?Filename {
    var found: ?Filename = null;
    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        const other = fileCode(entry.name) orelse continue;
        if (!std.ascii.eqlIgnoreCase(code.slice(), other.slice())) continue;
        if (entry.kind != .file and entry.kind != .unknown) return error.PathAlreadyExists;
        const copy = Source.read(io, dir, std.heap.page_allocator, entry.name, .user) catch return error.PathAlreadyExists;
        defer std.heap.page_allocator.free(copy);
        if (!std.mem.eql(u8, expected, copy)) return error.PathAlreadyExists;
        if (found) |*name| {
            if (std.mem.order(u8, entry.name, std.mem.sliceTo(name, 0)) != .lt) continue;
        }
        found = @as(Filename, @splat(0));
        @memcpy(found.?[0..entry.name.len], entry.name);
    }
    return found;
}

fn importFields(data: Bytes) !Fields {
    var fields = Fields.initFill(null);
    if (!std.unicode.utf8ValidateSlice(data) or !parseInto(&fields, data)) return error.InvalidLanguage;
    return fields;
}

fn install(io: Io, lifetime: Allocator, base: Bytes, path: Bytes) !Code {
    if (!std.fs.path.isAbsolute(path) or std.mem.findScalar(u8, path, 0) != null or
        !std.ascii.endsWithIgnoreCase(path, extension)) return error.InvalidLanguage;
    if (builtin.os.tag == .windows and (std.fs.path.parsePathWindows(u8, path).kind != .drive_absolute or
        std.mem.findScalar(u8, path[2..], ':') != null)) return error.InvalidLanguage;
    const requested = fileCode(std.fs.path.basename(path)) orelse return error.InvalidLanguage;
    const data = try Source.read(io, .cwd(), std.heap.page_allocator, path, null);
    defer std.heap.page_allocator.free(data);
    const fields = try importFields(data);

    const dir = try profileDir(io, base);
    defer dir.close(io);
    const existing = try profileName(io, dir, requested, data);
    const catalog = available.load(.acquire);
    const code = if (catalog.find(requested)) |i| blk: {
        if (existing != null and catalog.translations[i].profile != .none) return catalog.list[i].code;
        break :blk catalog.list[i].code;
    } else if (existing) |*name| fileCode(std.mem.sliceTo(name, 0)).? else requested;

    var buf: Filename = undefined;
    var pending: ?Io.File.Atomic = null;
    defer if (pending) |*file| file.deinit(io);
    const dest = if (existing) |*name| std.mem.sliceTo(name, 0) else std.fmt.bufPrint(&buf, "{s}.lang", .{code.slice()}) catch unreachable;
    if (existing == null) {
        pending = try dir.createFileAtomic(io, dest, .{});
        try pending.?.file.writeStreamingAll(io, data);
    }
    const updated = try catalog.withProfile(io, lifetime, dir, dest, code, &fields);
    if (pending) |*file| try file.link(io);
    available.store(updated, .release);
    return code;
}

/// Import an explicitly chosen local file. The copy is durable independently
/// of the draft settings and never replaces another language file.
pub fn importFile(io: Io, lifetime: Allocator, base: Bytes, path: Bytes) ImportResult {
    const code = install(io, lifetime, base, path) catch |err| return switch (err) {
        error.InvalidLanguage, error.IsDir, error.SymLinkLoop => .invalid,
        error.PathAlreadyExists => .exists,
        else => .failed,
    };
    return .{ .success = code };
}

/// Resident side of a language change. Rebuild from the same roots so a
/// package replacement, removal or automatic locale match is also reflected.
pub fn refresh(io: Io, lifetime: Allocator, base: Bytes, _: Code) !void {
    try rescan(io, lifetime, available.load(.acquire).exe, base);
}

test "language codes cannot address a path, truncate, or shadow automatic" {
    for ([_]Bytes{ "../ja", "..\\en", "a.b", "x:y", "foo\x00ja", "日", " ", "01234567890123456789012345678901" }) |bad|
        try testing.expect(Code.parse(bad) == null);
    try testing.expectEqual(Code{}, Code.parse("").?);
    const code = Code.parse("01234567890123456789012345678-A").?;
    try testing.expectEqualStrings("01234567890123456789012345678-A", code.slice());
}

test "embedded English works before startup, including unknown language fallback" {
    try testing.expectEqualStrings("English", text(.name));
    try testing.expectEqualStrings("en", currentCode().slice());
    try testing.expectEqualStrings("", currentDirectory());
    try testing.expectEqualStrings("English", inLanguage(Code.parse("xx").?, .name));
    try testing.expectEqualStrings("日本語", inLanguage(Code.parse("ja").?, .name));
    try testing.expectEqualStrings("English", text(.name));
    try testing.expectEqualStrings("en", choices()[0].code.slice());
    try testing.expectEqualStrings("zh-CN", choices()[1].code.slice());
    try testing.expectEqualStrings("ja", choices()[2].code.slice());
}

test "switching bundled languages preserves the settings keyboard shortcuts" {
    for (bundled_list) |choice| {
        for ([_]Key{ .menu_settings, .menu_preferences, .menu_ghost_preferences, .wine_settings }, "NPGW") |key, shortcut| {
            const label = inLanguage(choice.code, key);
            const marker = std.mem.findScalar(u8, label, '&') orelse return error.MissingMnemonic;
            try testing.expect(marker + 1 < label.len);
            try testing.expectEqual(shortcut, std.ascii.toUpper(label[marker + 1]));
        }
    }
}

test "system locale priority respects explicit C and falls back by language, not prefix" {
    try testing.expectEqualStrings("ja_JP", preferredLocale("ja_JP", "zh", "en"));
    try testing.expectEqualStrings("zh", preferredLocale("", "zh", "ja"));
    try testing.expectEqualStrings("ja", preferredLocale("", "", "ja"));
    try testing.expectEqual(0, localeIndex(choices(), preferredLocale("C.UTF-8", "ja", "zh")));
    try testing.expectEqual(1, localeIndex(choices(), "ZH_cn.utf8"));
    try testing.expectEqual(1, localeIndex(choices(), "zh-Hans-CN"));
    try testing.expectEqual(2, localeIndex(choices(), "ja_JP.UTF-8@variant"));
    try testing.expectEqual(0, localeIndex(choices(), "jargon"));
    try testing.expect(isJapanese("JA_jp"));
    try testing.expect(isJapanese("ja-JP"));
    try testing.expect(!isJapanese("jargon"));
}

test "literal labels retain equals and punctuation; bad overrides leave the last valid value" {
    var fields = Fields.initFill(null);
    _ = parseInto(&fields, "\xef\xbb\xbf ok \t= 先\r\n  #ok=no\n;ok=no\n" ++
        "ok=  ${name}=100% # ; \\n\t\r\ninvalid\nwrong=value\n" ++
        "ok=\xff\nok=\xc0\x80\nok=\x00\nok=\x7f\nok=\xc2\x85\nok=x\ry\nok=x\ty\nok=x\u{2028}y\nok=\x1b[1m\nok=   \n");
    try testing.expectEqualStrings("${name}=100% # ; \\n", fields.get(.ok).?);
    var value: [4098 + 5]u8 = @splat('A');
    @memcpy(value[0..5], "name=");
    _ = parseInto(&fields, value[0 .. 5 + 4096]);
    _ = parseInto(&fields, value[0 .. 5 + 4097]);
    try testing.expectEqual(4096, fields.get(.name).?.len);
}

test "user fields override executable fields individually and stay valid across selection and deletion" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(io, "bin/i18n");
    try tmp.dir.createDirPath(io, "i18n");
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/i18n/ja.lang", .data = "ok=app\napply=適用\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "i18n/ja.lang", .data = "\xef\xbb\xbfok=home\r\napply=\xff\nname=\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/i18n/fr.lang", .data = "name=Français\nok=Oui" });
    try tmp.dir.writeFile(io, .{ .sub_path = "i18n/fr.lang", .data = "ok=D’accord\nname=\x00" });
    try tmp.dir.writeFile(io, .{ .sub_path = "i18n/en.lang", .data = "cancel=English override" });
    try tmp.dir.writeFile(io, .{ .sub_path = "i18n/de.lang", .data = "ok=Ja" });
    try tmp.dir.writeFile(io, .{ .sub_path = "i18n/no.lang", .data = "unknown=test\nname=\xff\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "i18n/.lang", .data = "name=bad" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const exe = try std.fs.path.join(a, &.{ base, "bin", "yassp" });
    var catalog = try Catalog.load(io, a, exe, base, "fr_CA.utf8", &.{});
    const home = try tmp.dir.realPathFileAlloc(io, "i18n", a);
    try testing.expectEqualStrings(home, catalog.translations[2].directory());
    try testing.expectEqualStrings("", catalog.translations[1].directory());
    try tmp.dir.deleteTree(io, "i18n");
    try tmp.dir.deleteTree(io, "bin");
    try testing.expectEqual(5, catalog.list.len);
    try testing.expectEqualStrings("de", catalog.list[3].name);
    try testing.expectEqualStrings("Français", catalog.list[4].name);
    catalog.select(.{});
    const saved = catalog.label(.ok);
    try testing.expectEqualStrings("English override", catalog.label(.cancel));
    catalog.select(Code.parse("ja").?);
    try testing.expectEqualStrings("home", catalog.label(.ok));
    try testing.expectEqualStrings("適用", catalog.label(.apply));
    try testing.expectEqualStrings("日本語", catalog.label(.name));
    try testing.expectEqualStrings("D’accord", saved);
    try testing.expectEqual(0, saved.ptr[saved.len]);
    catalog.select(Code.parse("unknown").?);
    try testing.expectEqualStrings("English override", catalog.label(.cancel));
}

test "locale menu rediscovers duplicate display names and refuses deleted language files and paths" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const exe = try std.fs.path.join(a, &.{ base, "bin", "yassp" });
    const saved = current.load(.acquire);
    const saved_available = available.load(.acquire);
    defer current.store(saved, .release);
    defer available.store(saved_available, .release);
    try init(io, a, exe, base, Code.parse("en").?, &.{});
    try tmp.dir.createDirPath(io, "i18n");
    try tmp.dir.writeFile(io, .{ .sub_path = "i18n/fr.lang", .data = "name=Local\nok=Oui" });
    try tmp.dir.writeFile(io, .{ .sub_path = "i18n/de.lang", .data = "name=Local\nok=Ja" });
    try tmp.dir.writeFile(io, .{ .sub_path = "i18n/it.lang", .data = "name=\xff" });
    const list = try menuChoices(io, a, base);
    try testing.expectEqual(5, list.len);
    try testing.expectEqualStrings("de", list[3].code.slice());
    try testing.expectEqualStrings("fr", list[4].code.slice());
    try testing.expect(!std.mem.eql(u8, list[3].name, list[4].name));
    try tmp.dir.deleteFile(io, "i18n/de.lang");
    try testing.expect(try menuSelection(io, a, exe, base, "../fr") == null);
    try testing.expect(try menuSelection(io, a, exe, base, list[3].code.slice()) == null);
    const code = (try menuSelection(io, a, exe, base, list[4].code.slice())).?;
    try testing.expectEqualStrings("English", text(.name));
    apply(code);
    try testing.expectEqualStrings("Oui", text(.ok));
    const profile = @import("settings.zig"){ .language = code };
    try profile.save(io, a, base);
    const reopened = try @import("settings.zig").load(io, a, base);
    try testing.expectEqualStrings("fr", reopened.language.slice());
    try testing.expectEqual(4, (try menuChoices(io, a, base)).len);
}

test "language package rescans stage source changes and keep live translations until Apply" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const exe = try std.fs.path.join(a, &.{ base, "bin", "yassp" });
    const saved = current.load(.acquire);
    const saved_available = available.load(.acquire);
    defer current.store(saved, .release);
    defer available.store(saved_available, .release);
    const ja = Code.parse("ja").?;
    const fr = Code.parse("fr").?;
    try tmp.dir.createDirPath(io, "bin/i18n");
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/i18n/ja.lang", .data = "ok=Program\napply=Apply" });
    try init(io, a, exe, base, ja, &.{});
    const resident = available.load(.acquire);
    const program = try tmp.dir.realPathFileAlloc(io, "bin/i18n/ja.lang", a);
    try testing.expectEqualStrings(program, choicePath(ja));
    try testing.expectEqualStrings("", choicePath(Code.parse("en").?));

    try tmp.dir.createDirPath(io, "data/language/pack");
    try tmp.dir.writeFile(io, .{ .sub_path = "data/language/pack/JA.Lang", .data = "ok=Package" });
    try tmp.dir.writeFile(io, .{ .sub_path = "data/language/pack/fr.lang", .data = "ok=Oui" });
    try rescan(io, a, exe, base);
    const package = try tmp.dir.realPathFileAlloc(io, "data/language/pack/JA.Lang", a);
    try testing.expectEqualStrings(package, choicePath(ja));
    try testing.expectEqualStrings("Package", inLanguage(ja, .ok));
    try testing.expectEqualStrings("Apply", inLanguage(ja, .apply));
    try testing.expectEqualStrings("Oui", inLanguage(fr, .ok));
    try testing.expectEqualStrings("Program", text(.ok));
    try testing.expect(needsApply(ja));
    apply(ja);
    try testing.expect(imported(ja));
    try testing.expectEqualStrings("Package", text(.ok));
    try rescan(io, a, exe, base);
    try testing.expect(!needsApply(ja));

    available.store(resident, .release);
    current.store(resident, .release);
    try refresh(io, a, base, ja);
    apply(ja);
    try testing.expectEqualStrings("Package", text(.ok));
    try tmp.dir.createDirPath(io, "i18n");
    try tmp.dir.writeFile(io, .{ .sub_path = "i18n/ja.LANG", .data = "cancel=Home" });
    try rescan(io, a, exe, base);
    try testing.expectEqualStrings(try tmp.dir.realPathFileAlloc(io, "i18n/ja.LANG", a), choicePath(ja));
    try testing.expectEqualStrings("Home", inLanguage(ja, .cancel));
    try testing.expectEqualStrings("Package", inLanguage(ja, .ok));
    try tmp.dir.deleteTree(io, "i18n");
    try tmp.dir.deleteTree(io, "data");
    try rescan(io, a, exe, base);
    try testing.expectEqualStrings("", choicePath(fr));
    try testing.expectEqualStrings(program, choicePath(ja));
    try testing.expectEqualStrings("Package", text(.ok));
    apply(ja);
    try testing.expectEqualStrings("Program", text(.ok));
}

test "mixed-case package roots resolve uniquely and reject aliases or links" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "Data/Language/Pack");
    try tmp.dir.writeFile(io, .{ .sub_path = "Data/Language/Pack/en.lang", .data = "name=Mixed" });
    const catalog = try Catalog.load(io, a, "", base, "en", &.{});
    try testing.expectEqualStrings("Mixed", catalog.label(.name));
    try testing.expectEqualStrings(try tmp.dir.realPathFileAlloc(io, "Data/Language/Pack/en.lang", a), catalog.translations[0].path);
    if (builtin.os.tag != .linux) return;
    try tmp.dir.createDirPath(io, "Data/Language/pack");
    try testing.expectEqualStrings("English", (try Catalog.load(io, a, "", base, "en", &.{})).label(.name));
    try tmp.dir.deleteDir(io, "Data/Language/pack");
    try tmp.dir.createDirPath(io, "Data/language");
    try testing.expectEqualStrings("English", (try Catalog.load(io, a, "", base, "en", &.{})).label(.name));
    try tmp.dir.deleteDir(io, "Data/language");
    try tmp.dir.symLink(io, "Data", "DATA", .{ .is_directory = true });
    try testing.expectEqualStrings("English", (try Catalog.load(io, a, "", base, "en", &.{})).label(.name));
    try tmp.dir.deleteFile(io, "DATA");
    try tmp.dir.rename("Data/Language", tmp.dir, "elsewhere", io);
    try tmp.dir.symLink(io, "../elsewhere", "Data/LANGUAGE", .{ .is_directory = true });
    try testing.expectEqualStrings("English", (try Catalog.load(io, a, "", base, "en", &.{})).label(.name));
}

test "resident startup freezes active labels and fallback across package additions, replacement and removal" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const exe = try std.fs.path.join(a, &.{ base, "bin", "yassp" });
    const saved = current.load(.acquire);
    const saved_available = available.load(.acquire);
    defer current.store(saved, .release);
    defer available.store(saved_available, .release);
    try tmp.dir.createDirPath(io, "Data/Language/French");
    try tmp.dir.writeFile(io, .{ .sub_path = "Data/Language/French/en.lang", .data = "cancel=Back" });
    var supervisor = try Catalog.load(io, a, exe, base, "fr", &.{});
    supervisor.select(.{});
    current.store(&supervisor, .release);
    available.store(&supervisor, .release);
    const fr = Code.parse("fr").?;
    const en = Code.parse("en").?;
    try testing.expect(try snapshot(a, .{}) == null);
    try tmp.dir.writeFile(io, .{ .sub_path = "Data/Language/French/fr.lang", .data = "ok=Oui" });
    try rescan(io, a, exe, base);
    const added = (try snapshot(a, .{})).?;
    try testing.expect(try snapshot(a, en) == null);
    try restore(a, exe, added);
    try testing.expectEqual(en, currentCode());
    try testing.expect(!needsApply(.{}));
    try testing.expectEqualStrings("Back", text(.cancel));

    try init(io, a, exe, base, fr, &.{});
    const dir = currentDirectory();
    try tmp.dir.writeFile(io, .{ .sub_path = "Data/Language/French/fr.lang", .data = "ok=D’accord" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Data/Language/French/en.lang", .data = "cancel=Return" });
    try rescan(io, a, exe, base);
    const wire = try std.json.Stringify.valueAlloc(a, (try snapshot(a, fr)).?, .{});
    try restore(a, exe, try std.json.parseFromSliceLeaky(Snapshot, a, wire, .{}));
    try testing.expect(!needsApply(fr));
    try testing.expectEqualStrings("Oui", text(.ok));
    try testing.expectEqualStrings("Back", text(.cancel));
    try testing.expectEqualStrings(dir, currentDirectory());
    try refresh(io, a, base, fr);
    try testing.expect(needsApply(fr));
    apply(fr);
    try testing.expectEqualStrings("D’accord", text(.ok));
    try testing.expectEqualStrings("Return", text(.cancel));
    try testing.expect(try snapshot(a, fr) == null);

    try tmp.dir.deleteTree(io, "Data");
    try rescan(io, a, exe, base);
    try restore(a, exe, (try snapshot(a, fr)).?);
    try testing.expectEqual(fr, currentCode());
    try testing.expectEqualStrings("D’accord", text(.ok));
    try testing.expectEqualStrings("Return", text(.cancel));
    try refresh(io, a, base, fr);
    apply(fr);
    try testing.expectEqual(en, currentCode());
}

test "language discovery does not follow a linked directory or file" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(io, "bin/i18n");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/en.lang", .data = "name=outside" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/fr.lang", .data = "name=outside" });
    try tmp.dir.symLink(io, "outside", "i18n", .{ .is_directory = true });
    try tmp.dir.symLink(io, "../../outside/en.lang", "bin/i18n/en.lang", .{});
    try tmp.dir.symLink(io, "../../outside/fr.lang", "bin/i18n/es.lang", .{});
    try tmp.dir.createDirPath(io, "data/language/pack");
    try tmp.dir.symLink(io, "../../outside", "data/language/link", .{ .is_directory = true });
    try tmp.dir.symLink(io, "../../../outside/fr.lang", "data/language/pack/fr.lang", .{});
    try tmp.dir.hardLink("outside/en.lang", tmp.dir, "data/language/pack/en.lang", io, .{});
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const exe = try std.fs.path.join(a, &.{ base, "bin", "yassp" });
    const catalog = try Catalog.load(io, a, exe, base, "en", &.{});
    try testing.expectEqual(3, catalog.list.len);
    try testing.expectEqualStrings("English", catalog.label(.name));
}

test "oversized file cannot apply even its first label; additional languages are bounded and sorted" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(io, "i18n");
    const data = try a.alloc(u8, 256 * 1024 + 1);
    @memset(data, '#');
    @memcpy(data[0..7], "name=A\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "i18n/en.lang", .data = data });
    try tmp.dir.writeFile(io, .{ .sub_path = "i18n/ja.lang", .data = data[0 .. data.len - 1] });
    for (0..65) |i| {
        var buf: [32]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "i18n/xx{d}.lang", .{164 - i});
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "ok=custom" });
    }
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const exe = try std.fs.path.join(a, &.{ base, "missing", "yassp" });
    const catalog = try Catalog.load(io, a, exe, base, "en", &.{});
    try testing.expectEqualStrings("English", catalog.list[0].name);
    try testing.expectEqualStrings("A", catalog.list[2].name);
    try testing.expectEqual(67, catalog.list.len);
    try testing.expectEqualStrings("xx100", catalog.list[3].code.slice());
    try testing.expectEqualStrings("xx163", catalog.list[66].code.slice());
}

test "imports reject unsafe paths, non-files, oversized or invalid content before installation" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try testing.expect(importFile(io, a, base, "fr.lang") == .invalid);
    for ([_]Bytes{ ".lang", "fr.lang.txt", "fr.foo.lang", "es ES.lang", "fr\x00x.lang", "01234567890123456789012345678901.lang" }) |bad| {
        const path = try std.fs.path.join(a, &.{ base, bad });
        try testing.expect(importFile(io, a, base, path) == .invalid);
    }
    const path = try std.fs.path.join(a, &.{ base, "fr.lang" });
    const large = try a.alloc(u8, max_file_size + 1);
    @memset(large, '#');
    @memcpy(large[0..7], "name=A\n");
    for ([_]Bytes{ "", "unknown=ok\nok=\x01", "ok=Oui\n#\xff", large }) |bad| {
        try tmp.dir.writeFile(io, .{ .sub_path = "fr.lang", .data = bad });
        try testing.expect(importFile(io, a, base, path) == .invalid);
    }
    try tmp.dir.deleteFile(io, "fr.lang");
    try tmp.dir.createDirPath(io, "fr.lang");
    try testing.expect(importFile(io, a, base, path) == .invalid);
    if (builtin.os.tag == .linux) {
        try tmp.dir.deleteDir(io, "fr.lang");
        try tmp.dir.writeFile(io, .{ .sub_path = "real", .data = "ok=Oui" });
        try tmp.dir.symLink(io, "real", "fr.lang", .{});
        try testing.expect(importFile(io, a, base, path) == .invalid);
        try tmp.dir.deleteFile(io, "fr.lang");
        const linux = std.os.linux;
        try testing.expectEqual(0, linux.mknodat(tmp.dir.handle, "fr.lang", linux.S.IFIFO | 0o600, 0));
        try testing.expect(importFile(io, a, base, path) == .invalid);
        try tmp.dir.deleteFile(io, "fr.lang");
        try tmp.dir.writeFile(io, .{ .sub_path = "fr.lang", .data = "ok=Oui" });
        try tmp.dir.createDirPath(io, "outside");
        try tmp.dir.symLink(io, "outside", "i18n", .{ .is_directory = true });
        try testing.expect(importFile(io, a, base, path) == .failed);
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "outside/fr.lang", .{}));
        try tmp.dir.deleteFile(io, "i18n");
    }
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "i18n/fr.lang", .{}));
}

test "imported choices and profile overlays remain drafts until applied, including the active code" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const exe = try std.fs.path.join(a, &.{ base, "bin", "yassp" });
    try tmp.dir.createDirPath(io, "bin/i18n");
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/i18n/en.lang", .data = "ok=Program\ncancel=Back" });
    const en = Code.parse("en").?;
    const fr = Code.parse("fr").?;
    const saved = current.load(.acquire);
    const saved_available = available.load(.acquire);
    defer current.store(saved, .release);
    defer available.store(saved_available, .release);
    var resident = try Catalog.load(io, a, exe, base, "fr_CA", &.{});
    try init(io, a, exe, base, en, &.{});
    const old_label = text(.ok);
    const old_list = choices();
    try testing.expect(!imported(en));
    try tmp.dir.writeFile(io, .{ .sub_path = "fr.LANG", .data = "\xef\xbb\xbfname=Français\r\napply=Oui" });
    const path = try std.fs.path.join(a, &.{ base, "fr.LANG" });
    try testing.expectEqual(fr, importFile(io, a, base, path).success);
    try testing.expect(imported(fr));
    try testing.expectEqualStrings("Français", choices()[3].name);
    try testing.expectEqualStrings("Program", inLanguage(fr, .ok));
    try testing.expect(!needsApply(en));
    try tmp.dir.writeFile(io, .{ .sub_path = "EN.LaNg", .data = "name=Profile\nok=Home" });
    const overlay = try std.fs.path.join(a, &.{ base, "EN.LaNg" });
    try testing.expectEqual(en, importFile(io, a, base, overlay).success);
    try testing.expectEqualStrings(try tmp.dir.realPathFileAlloc(io, "i18n/en.lang", a), choicePath(en));
    try rescan(io, a, exe, base);
    try testing.expect(imported(en));
    try testing.expect(imported(fr));
    try testing.expect(!imported(Code.parse("xx").?));
    try testing.expect(needsApply(en));
    try testing.expectEqualStrings("Program", text(.ok));
    try testing.expectEqualStrings("English", old_list[0].name);
    try testing.expectEqualStrings("Profile", choices()[0].name);
    var child = try Catalog.load(io, a, exe, base, "fr_CA", try deferredLanguages(a));
    child.select(.{});
    try testing.expectEqualStrings("English", child.label(.name));
    try testing.expectEqualStrings("Program", child.label(.ok));
    apply(en);
    try testing.expectEqualStrings("Home", text(.ok));
    try testing.expectEqualStrings("Back", text(.cancel));
    try testing.expectEqualStrings("Program", old_label);
    try testing.expect(!needsApply(en));
    apply(fr);
    try testing.expectEqualStrings("Oui", text(.apply));
    try testing.expectEqualStrings("Home", text(.ok));
    try testing.expectEqualStrings(try tmp.dir.realPathFileAlloc(io, "i18n", a), currentDirectory());

    // Simulate another process still holding the initial snapshot.
    current.store(&resident, .release);
    available.store(&resident, .release);
    try refresh(io, a, base, en);
    try testing.expectEqualStrings("Program", text(.ok));
    apply(en);
    try testing.expectEqualStrings("Home", text(.ok));
    try refresh(io, a, base, .{});
    apply(.{});
    try testing.expectEqual(fr, currentCode());
    try testing.expect(imported(.{}));
    try testing.expectEqualStrings("Oui", text(.apply));
    try testing.expectEqualStrings("Home", text(.ok));
    var empty = std.heap.FixedBufferAllocator.init(&.{});
    try refresh(io, empty.allocator(), base, fr);
    try testing.expect(!needsApply(fr));
}

test "case variants of a profile language are idempotent only for byte-identical files" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const saved = available.load(.acquire);
    defer available.store(saved, .release);
    try tmp.dir.createDirPath(io, "i18n");
    try tmp.dir.writeFile(io, .{ .sub_path = "i18n/FR.Lang", .data = "ok=Oui" });
    try tmp.dir.writeFile(io, .{ .sub_path = "fr.lang", .data = "ok=Non" });
    const path = try std.fs.path.join(a, &.{ base, "fr.lang" });
    try testing.expect(importFile(io, a, base, path) == .exists);
    try tmp.dir.writeFile(io, .{ .sub_path = "fr.lang", .data = "ok=Oui" });
    const code = importFile(io, a, base, path).success;
    try testing.expectEqualStrings(try tmp.dir.realPathFileAlloc(io, "i18n/FR.Lang", a), choicePath(code));
    try testing.expectEqualStrings("Oui", inLanguage(code, .ok));
    try testing.expectEqual(code, importFile(io, a, base, path).success);
    var reloaded = try Catalog.load(io, a, "", base, "fr_CA", &.{});
    reloaded.select(.{});
    try testing.expectEqualStrings("Oui", reloaded.label(.ok));
    try testing.expectEqual(4, reloaded.list.len);
    if (builtin.os.tag == .linux) {
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "i18n/fr.lang", .{}));
        try tmp.dir.symLink(io, "../fr.lang", "i18n/de.lang", .{});
        try tmp.dir.writeFile(io, .{ .sub_path = "de.lang", .data = "ok=Oui" });
        try testing.expect(importFile(io, a, base, try std.fs.path.join(a, &.{ base, "de.lang" })) == .exists);
    }
}
