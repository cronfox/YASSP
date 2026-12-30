const std = @import("std");
const protocol = @import("../protocol.zig");
const wire = @import("shiori_wire");
const Bytes = []const u8;

fn matches(value: Bytes, candidates: []const Bytes) bool {
    for (candidates) |candidate| if (std.mem.eql(u8, value, candidate)) return true;
    return false;
}

// UKADOC list/shiori-resource/ownerdraw-item-name and ownerdraw-item-display
// define the same menu item names for .caption and .visible.
const menu_items = std.StaticStringMap(void).initComptime(.{
    .{"activaterootbutton"},
    .{"addressbarbutton"},
    .{"alignrootbutton"},
    .{"alwaysstayontopbutton"},
    .{"alwaystrayiconvisiblebutton"},
    .{"balloonhistorybutton"},
    .{"balloonrootbutton"},
    .{"balloonscalerootbutton"},
    .{"communicatebutton"},
    .{"biffallbutton"},
    .{"biffbutton"},
    .{"calendarbutton"},
    .{"callghosthistorybutton"},
    .{"callghostrootbutton"},
    .{"callsstpsendboxbutton"},
    .{"charsetbutton"},
    .{"closeballoonbutton"},
    .{"closebutton"},
    .{"collisionvisiblebutton"},
    .{"configurationbutton"},
    .{"configurationrootbutton"},
    .{"debugballoonbutton"},
    .{"definedsurfaceonlybutton"},
    .{"dressuprootbutton"},
    .{"duibutton"},
    .{"enableballoonmovebutton"},
    .{"firststaffbutton"},
    .{"ghostconfigurationbutton"},
    .{"ghostexplorerbutton"},
    .{"ghosthistorybutton"},
    .{"ghostinstallbutton"},
    .{"ghostrootbutton"},
    .{"headlinesensehistorybutton"},
    .{"headlinesenserootbutton"},
    .{"helpbutton"},
    .{"hidebutton"},
    .{"historyrootbutton"},
    .{"inforootbutton"},
    .{"leavepassivebutton"},
    .{"messengerbutton"},
    .{"pluginhistorybutton"},
    .{"pluginrootbutton"},
    .{"portalrootbutton"},
    .{"purgeghostcachebutton"},
    .{"quitbutton"},
    .{"rateofuseballoonbutton"},
    .{"rateofusebutton"},
    .{"rateofuserootbutton"},
    .{"rateofusetotalbutton"},
    .{"readmebutton"},
    .{"termsbutton"},
    .{"recommendrootbutton"},
    .{"regionenabledbutton"},
    .{"reloadinfobutton"},
    .{"resetballoonpositionbutton"},
    .{"resettodefaultbutton"},
    .{"scriptlogbutton"},
    .{"shellrootbutton"},
    .{"shellscaleotherbutton"},
    .{"shellscalerootbutton"},
    .{"sntpbutton"},
    .{"switchactivatewhentalkbutton"},
    .{"switchactivatewhentalkexceptupdatebutton"},
    .{"switchautobiffbutton"},
    .{"switchautoheadlinesensebutton"},
    .{"switchblacklistingbutton"},
    .{"switchcompatiblemodebutton"},
    .{"switchconsolealwaysvisiblebutton"},
    .{"switchconsolevisiblebutton"},
    .{"switchdeactivatebutton"},
    .{"switchdontactivatebutton"},
    .{"switchdontforcealignbutton"},
    .{"switchduivisiblebutton"},
    .{"switchforcealignfreebutton"},
    .{"switchforcealignlimitbutton"},
    .{"switchignoreserikomovebutton"},
    .{"switchlocalsstpbutton"},
    .{"switchmovetodefaultpositionbutton"},
    .{"switchproxybutton"},
    .{"switchquietbutton"},
    .{"switchreloadbutton"},
    .{"switchreloadtempghostbutton"},
    .{"switchremotesstpbutton"},
    .{"switchrootbutton"},
    .{"switchtalkghostbutton"},
    .{"systeminfobutton"},
    .{"updatebutton"},
    .{"updatefmobutton"},
    .{"updateplatformbutton"},
    .{"utilityrootbutton"},
    .{"vanishbutton"},
    .{"aistatebutton"},
    .{"dictationbutton"},
    .{"texttospeechbutton"},
});

// UKADOC list/shiori-resource: these GETs return ordinary text, which can
// contain e.g. Windows paths. Lowercase custom event IDs are still events.
pub fn isResource(id: Bytes) bool {
    if (id.len == 0) return false;
    if (id[0] == '\\') return std.mem.eql(u8, id, "\\m") or std.meta.stringToEnum(@import("events.zig").Word, id[1..]) != null;
    if (!std.ascii.isLower(id[0])) return false;
    if (matches(id, &.{
        "version",             "craftman",            "craftmanw",             "name",                "log_path",   "homeurl",      "useorigin1",      "username",
        "updatebuttoncaption", "vanishbuttoncaption", "readmebuttoncaption",   "vanishbuttonvisible", "getaistate", "getaistateex", "legacyinterface", "other_homeurl_override",
        "tooltip",             "balloon_tooltip",     "inputbox.autocomplete", "property.get",
    })) return true;

    const dot = std.mem.findScalar(u8, id, '.') orelse return false;
    const scope = id[0..dot];
    const key = id[dot + 1 ..];
    if (matches(key, &.{ "caption", "visible" })) return menu_items.has(scope);
    if (std.mem.eql(u8, scope, "menu")) {
        if (matches(key, &.{ "sidebar.bitmap.filename", "background.bitmap.filename", "foreground.bitmap.filename" })) return true;
        const part = std.mem.findScalarLast(u8, key, '.') orelse return false;
        return matches(key[part + 1 ..], &.{ "r", "g", "b" }) and
            matches(key[0..part], &.{ "background.font.color", "foreground.font.color", "separator.color", "frame.color", "disable.font.color" });
    }
    if (matches(scope, &.{ "communicatebox", "scriptbox", "addressbar", "teachbox", "dateinput", "timeinput", "ipinput", "sliderinput", "passwordinput", "inputbox", "textareabox" }))
        return matches(key, &.{ "defaultleft", "defaulttop" });
    if (!matches(scope, &.{ "sakura", "kero" })) {
        if (!std.mem.startsWith(u8, scope, "char") or scope.len == 4) return false;
        for (scope[4..]) |byte| if (!std.ascii.isDigit(byte)) return false;
        if (matches(key, &.{ "recommendsites.caption", "recommendsites.visible" })) return true;
    }
    return matches(key, &.{
        "defaultx",               "defaulty",            "defaultleft",       "defaulttop",     "recommendsites",            "portalsites",
        "recommendbuttoncaption", "portalbuttoncaption", "popupmenu.visible", "popupmenu.type", "popupmenu.applybindtoself",
    });
}

pub const Request = struct {
    method: wire.Method,
    id: Bytes = "",

    /// Continuations are valid replies only for their corresponding requests.
    /// This classifies the payload; it does not initiate another interaction.
    pub fn continuation(self: Request, response: protocol.Message, status: u16) bool {
        return switch (status) {
            310 => switch (self.method) {
                .sentence, .communicate => true,
                .get => wire.legacy(response.version) and !isResource(self.id),
                else => false,
            },
            311, 312 => self.method == .teach or (self.method == .get and std.mem.eql(u8, self.id, "OnTeach")),
            else => false,
        };
    }

    /// Return the name of the header to parse, or null for data/notification
    /// replies, no content, and errors. No header is required to be present.
    pub fn scriptHeader(self: Request, response: protocol.Message, status: u16) ?Bytes {
        if (status == 204) return null;
        if (status >= 200 and status < 300) {
            switch (self.method) {
                .get => if (isResource(self.id)) return null,
                .sentence, .communicate, .teach => {},
                .notify, .version, .word, .status, .string, .owner_ghost, .other_ghost => return null,
            }
        } else if (!self.continuation(response, status)) return null;

        // A legacy request can receive a 3.0 status line but still use Sentence.
        if (wire.legacy(response.version) or (self.method != .get and response.get("Sentence") != null)) return "Sentence";
        return "Value";
    }
};
