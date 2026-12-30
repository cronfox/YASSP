//! Syntax vocabulary from UKADOC project:
//! https://ukatech.shillest.net/ukadoc-spec/list/sakura-script/index.md
const std = @import("std");
const Bytes = []const u8;

pub const Category = enum {
    scope,
    surface,
    balloon_text,
    font,
    wait,
    choice,
    choice_marker,
    event,
    sound,
    gamepad,
    open,
    property,
    misc,
    environment,
};

const variables = std.StaticStringMap(void).initComptime(.{
    .{"month"},         .{"day"},            .{"hour"},         .{"minute"},
    .{"second"},        .{"username"},       .{"selfname"},     .{"selfname2"},
    .{"keroname"},      .{"screenwidth"},    .{"screenheight"}, .{"exh"},
    .{"et"},            .{"wronghour"},      .{"ms"},           .{"mz"},
    .{"ml"},            .{"mc"},             .{"mh"},           .{"mt"},
    .{"me"},            .{"mp"},             .{"m?"},           .{"dms"},
    .{"lastghostname"}, .{"lastobjectname"}, .{"*"},            .{"property"},
    .{"friendname"},
});

/// Input starts immediately after '%'. Brackets and trailing text are left
/// for the parser; in particular, selfname2 takes priority over selfname.
pub fn variablePrefix(input: Bytes) ?Bytes {
    const match = variables.getLongestPrefix(input) orelse return null;
    return input[0..match.key.len];
}

// Each level matches one complete field. A leaf ends the command name;
// remaining fields are data, even if they look like another command.
const Rule = union(enum) {
    leaf: Category,
    children: *const Table,
    update_targets,
};
const Table = std.StaticStringMap(Rule);
const Entry = struct { Bytes, Rule };

fn names(comptime category: Category, comptime keys: []const Bytes) [keys.len]Entry {
    var entries: [keys.len]Entry = undefined;
    for (keys, &entries) |key, *entry| entry.* = .{ key, .{ .leaf = category } };
    return entries;
}

fn branch(comptime key: Bytes, comptime children: []const Entry) [1]Entry {
    const table = Table.initComptime(children);
    return .{.{ key, .{ .children = &table } }};
}

const fonts = names(.font, &.{
    "align",   "valign",            "name",    "height", "color",  "shadowcolor", "shadowstyle",
    "outline", "anchor.font.color", "bold",    "italic", "strike", "underline",   "sub",
    "sup",     "default",           "disable",
}) ++ names(.choice_marker, &.{
    "cursorstyle",          "cursorcolor",          "cursorbrushcolor",          "cursorpencolor",          "cursorfontcolor",          "cursormethod",
    "cursornotselectstyle", "cursornotselectcolor", "cursornotselectbrushcolor", "cursornotselectpencolor", "cursornotselectfontcolor", "cursornotselectmethod",
    "anchorstyle",          "anchorcolor",          "anchorbrushcolor",          "anchorpencolor",          "anchorfontcolor",          "anchormethod",
    "anchornotselectstyle", "anchornotselectcolor", "anchornotselectbrushcolor", "anchornotselectpencolor", "anchornotselectfontcolor", "anchornotselectmethod",
    "anchorvisitedstyle",   "anchorvisitedcolor",   "anchorvisitedbrushcolor",   "anchorvisitedpencolor",   "anchorvisitedfontcolor",   "anchorvisitedmethod",
});

const settings = names(.surface, &.{
    "alignmentondesktop", "alignmenttodesktop", "scaling", "alpha", "position", "zorder", "sticky-window",
}) ++ names(.balloon_text, &.{
    "autoscroll",     "balloonoffset", "balloonalign", "balloonmarker", "balloonnum",
    "balloontimeout", "balloonwait",   "serikotalk",
}) ++ names(.event, &.{
    "windowstate", "wallpaper", "tasktrayicon", "trayicon", "trayballoon", "otherghosttalk", "othersurfacechange",
}) ++ names(.wait, &.{"syncobject"}) ++ names(.choice, &.{"choicetimeout"}) ++
    names(.property, &.{"property"}) ++ names(.misc, &.{"shioridebugmode"});

const execute = names(.surface, &.{"resetwindowpos"}) ++
    names(.balloon_text, &.{"resetballoonpos"}) ++
    names(.event, &.{ "headline", "calendarplugin" }) ++
    names(.misc, &.{
        "http-get",        "http-post",    "http-head", "http-put",       "http-delete",      "http-patch",      "http-options",
        "rss-get",         "rss-post",     "ical-get",  "ical-post",      "whois-get",        "rdap-get",        "schedule-add",
        "schedule-delete", "schedule-get", "websocket", "extractarchive", "compressarchive",  "dumpsurface",     "dumpballoon",
        "ping",            "nslookup",     "filewatch", "createnar",      "createupdatedata", "emptyrecyclebin",
    }) ++
    branch("install", &names(.misc, &.{ "path", "url" })) ++
    branch("dropdefault", &names(.misc, &.{ "file", "url" })) ++
    branch("network", &names(.misc, &.{ "connect", "disconnect" }));

const open = names(.open, &.{
    "browser",                "mailer",          "addressbar",            "editor",              "explorer",               "teachbox",       "communicatebox",
    "inputbox",               "passwordinput",   "dateinput",             "sliderinput",         "timeinput",              "ipinput",        "textareabox",
    "configurationdialog",    "ghostexplorer",   "shellexplorer",         "balloonexplorer",     "headlinesensorexplorer", "pluginexplorer", "calendarskinexplorer",
    "calendarpluginexplorer", "rateofusegraph",  "rateofusegraphballoon", "rateofusegraphtotal", "calendar",               "help",           "messenger",
    "readme",                 "terms",           "file",                  "surfacetest",         "aigraph",                "developer",      "shiorirequest",
    "errorlog",               "dressupexplorer", "pictureviewer",         "archiveviewer",       "backlogviewer",
}) ++ branch("dialog", &names(.open, &.{ "open", "save", "folder", "color" }));

const locks = names(.surface, &.{"repaint"}) ++ names(.balloon_text, &.{ "balloonrepaint", "balloonmove" });
const modes = names(.balloon_text, &.{ "onlinemode", "nouserbreakmode" }) ++
    names(.misc, &.{ "passivemode", "inductionmode", "selectmode", "selectrect", "collisionmode" });
const modules = names(.misc, &.{ "shiori", "makoto" });

const bang = blk: {
    @setEvalBranchQuota(100_000);
    break :blk names(.surface, &.{ "bind", "bind-noevent", "effect", "effect2", "filter", "move", "moveasync" }) ++
        names(.balloon_text, &.{"*"}) ++ names(.wait, &.{ "quicksection", "quicksession" }) ++
        names(.event, &.{
            "updatebymyself", "updateother",  "executesntp", "biff",             "vanishbymyself",    "embed",            "embedrestart",
            "raise",          "raiseother",   "raiseplugin", "timerraise",       "timerraiseother",   "timerraiseplugin", "notify",
            "notifyother",    "notifyplugin", "timernotify", "timernotifyother", "timernotifyplugin",
        }) ++ names(.misc, &.{"reloadsurface"}) ++
        [_]Entry{.{ "update", .update_targets }} ++
        branch("anim", &(names(.surface, &.{ "clear", "pause", "resume", "offset", "stop" }) ++
            branch("add", &names(.surface, &.{ "overlay", "overlayfast", "base", "move", "text" })))) ++
        branch("set", &settings) ++
        branch("get", &names(.property, &.{"property"})) ++
        branch("reset", &(names(.surface, &.{ "position", "zorder", "sticky-window" }) ++ names(.wait, &.{"syncobject"}))) ++
        branch("wait", &names(.wait, &.{"syncobject"})) ++
        branch("lock", &locks) ++ branch("unlock", &locks) ++
        branch("enter", &modes) ++ branch("leave", &modes) ++
        branch("change", &names(.event, &.{ "ghost", "shell", "balloon", "calendarskin" })) ++
        branch("call", &names(.event, &.{"ghost"})) ++
        branch("save", &names(.event, &.{"wallpaper"})) ++ branch("restore", &names(.event, &.{"wallpaper"})) ++
        branch("sound", &names(.sound, &.{ "play", "load", "cdplay", "loop", "wait", "pause", "resume", "stop", "option" })) ++
        branch("gamepad", &names(.gamepad, &.{ "keyassign", "keyunassign", "keyclear" })) ++
        branch("open", &open) ++
        branch("close", &(names(.open, &.{ "teachbox", "communicatebox", "inputbox", "textareabox", "dialog" }) ++
            names(.misc, &.{"websocket"}))) ++
        branch("execute", &execute) ++
        branch("send", &names(.misc, &.{ "websocket", "websocket-binary" })) ++
        branch("cancel", &names(.misc, &.{ "websocket", "http", "ical", "whois-get", "rdap-get", "filewatch" })) ++
        branch("load", &modules) ++ branch("unload", &modules) ++
        branch("reload", &(modules ++ names(.misc, &.{ "descript", "shell", "balloon", "ghost", "aigraph" }))) ++
        branch("create", &names(.misc, &.{"shortcut"})) ++
        branch("timemachine", &names(.misc, &.{ "set", "reset" }));
};

const commands = blk: {
    @setEvalBranchQuota(100_000);
    break :blk Table.initComptime(names(.scope, &.{ "0", "h", "1", "u", "p" }) ++
        names(.surface, &.{ "s", "i", "4", "5" }) ++
        names(.balloon_text, &.{ "b", "_b", "n", "_n", "c", "_l", "C", "_!", "_?", "__v" }) ++
        names(.wait, &.{ "w", "_w", "__w", "x", "t", "_q", "_s" }) ++
        names(.choice, &.{ "q", "q*", "z", "__q", "*", "_a" }) ++
        names(.event, &.{ "e", "-", "a", "6", "7", "+", "_+", "v" }) ++
        names(.sound, &.{ "8", "_v", "_V" }) ++
        names(.open, &.{ "j", "__t", "__c" }) ++
        names(.misc, &.{ "_u", "_m", "&", "m" }) ++
        branch("f", &fonts) ++ branch("!", &bang));
};

fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

fn updateTarget(target: Bytes) bool {
    if (eq(target, "platform") or eq(target, "all")) return true;
    var parts = std.mem.splitScalar(u8, target, '+');
    while (parts.next()) |part| {
        if (!eq(part, "ghost") and !eq(part, "shell") and !eq(part, "balloon")) return false;
    }
    return true;
}

/// Classify the command without its leading backslash. Only command selectors
/// are matched; this does not evaluate options or validate parameter arity.
pub fn classify(name: Bytes, args: []const Bytes) ?Category {
    if (name.len > 1 and name[0] == 'q' and std.ascii.isDigit(name[1])) {
        for (name[2..]) |ch| if (!std.ascii.isDigit(ch)) return null;
        return .choice;
    }
    if (args.len != 0) {
        const first = args[0];
        if (eq(name, "__w") and eq(first, "animation")) return .surface;
        if (eq(name, "c") and !eq(first, "char") and !eq(first, "line")) return null;
        if (eq(name, "x") and !eq(first, "noclear")) return null;
        if (eq(name, "__v") and !eq(first, "alternate") and !eq(first, "disable")) return null;
    }
    var rule = commands.get(name) orelse return null;
    for (args) |arg| {
        switch (rule) {
            .leaf => |category| return category,
            .children => |table| rule = table.get(arg) orelse return null,
            .update_targets => return if (updateTarget(arg)) .event else null,
        }
    }
    return if (rule == .leaf) rule.leaf else null;
}

test "longest variable prefix stops before adjacent text or a property argument" {
    try std.testing.expectEqualStrings("selfname2", variablePrefix("selfname2さん").?);
    try std.testing.expectEqualStrings("selfname", variablePrefix("selfnameX").?);
    try std.testing.expectEqualStrings("property", variablePrefix("property[system.year]").?);
    try std.testing.expectEqualStrings("m?", variablePrefix("m?%mt").?);
    try std.testing.expectEqualStrings("*", variablePrefix("*more").?);
    try std.testing.expect(variablePrefix("selfnam") == null);
    try std.testing.expect(variablePrefix("") == null);
}

test "scope aliases, serial choices, and distinct commands with similar names" {
    const expect = std.testing.expect;
    try expect(classify("h", &.{}) == .scope);
    try expect(classify("1", &.{}) == .scope);
    try expect(classify("q23", &.{ "id", "label" }) == .choice);
    try expect(classify("q23suffix", &.{}) == null);
    try expect(classify("_q", &.{}) == .wait);
    try expect(classify("__q", &.{}) == .choice);
    try expect(classify("__w", &.{ "animation", "42" }) == .surface);
    try expect(classify("__w", &.{"1000"}) == .wait);
    try expect(classify("__w", &.{"clear"}) == .wait);
    try expect(classify("_V", &.{}) == .sound);
    try expect(classify("__v", &.{ "alternate", "text" }) == .balloon_text);
    try expect(classify("__V", &.{}) == null);
    try expect(classify("c", &.{ "line", "2" }) == .balloon_text);
    try expect(classify("c", &.{ "column", "2" }) == null);
}

test "font text and choice marker properties are distinct, including brush aliases" {
    const expect = std.testing.expect;
    try expect(classify("f", &.{ "anchor.font.color", "red" }) == .font);
    try expect(classify("f", &.{ "anchorfontcolor", "red" }) == .choice_marker);
    try expect(classify("f", &.{ "cursorcolor", "#abc" }) == .choice_marker);
    try expect(classify("f", &.{ "cursorbrushcolor", "#abc" }) == .choice_marker);
    try expect(classify("f", &.{ "anchorvisitedbrushcolor", "default" }) == .choice_marker);
    try expect(classify("f", &.{ "cursorvisitedbrushcolor", "blue" }) == null);
    try expect(classify("f", &.{}) == null);
}

test "shared bang verbs dispatch on the entire command path, not data" {
    const expect = std.testing.expect;
    try expect(classify("!", &.{ "raise", "OnCustom", "unknown" }) == .event);
    try expect(classify("!", &.{ "set", "property", "custom.key", "value" }) == .property);
    try expect(classify("!", &.{ "set", "syncobject", "x" }) == .wait);
    try expect(classify("!", &.{ "quicksession", "1" }) == .wait);
    try expect(classify("!", &.{ "set", "choicetimeout", "10" }) == .choice);
    try expect(classify("!", &.{ "lock", "balloonmove" }) == .balloon_text);
    try expect(classify("!", &.{ "execute", "resetwindowpos" }) == .surface);
    try expect(classify("!", &.{ "execute", "network", "disconnect", "name" }) == .misc);
    try expect(classify("!", &.{ "execute", "network", "other" }) == null);
    try expect(classify("!", &.{ "open", "dialog", "folder" }) == .open);
    try expect(classify("!", &.{ "open", "dialog", "invalid" }) == null);
    try expect(classify("!", &.{ "close", "dialog", "user-id" }) == .open);
    try expect(classify("!", &.{ "close", "websocket", "url" }) == .misc);
    try expect(classify("!", &.{ "anim", "add", "overlayfast", "4" }) == .surface);
    try expect(classify("!", &.{ "anim", "add", "other" }) == null);
    try expect(classify("!", &.{ "gamepad", "keyclear" }) == .gamepad);
    try expect(classify("!", &.{ "sound", "option", "a.wav" }) == .sound);
    try expect(classify("!", &.{ "sound", "playback" }) == null);
    try expect(classify("!", &.{"execute"}) == null);
    try expect(classify("!", &.{"undefined"}) == null);
    try expect(classify("!", &.{}) == null);
}

test "compound update target names do not admit unknown subcommands" {
    const expect = std.testing.expect;
    try expect(classify("!", &.{ "update", "platform" }) == .event);
    try expect(classify("!", &.{ "update", "ghost+shell+balloon" }) == .event);
    try expect(classify("!", &.{ "update", "ghost+bogus" }) == null);
    try expect(classify("!", &.{ "update", "ghost+" }) == null);
}
