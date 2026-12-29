const std = @import("std");
const patch = @import("root.zig");
const Catalog = @import("catalog.zig");
const testing = std.testing;
const io = testing.io;
const Bytes = []const u8;

// A synthetic dictionary, not a copy of the third-party Ghost. The ID covers
// only the function, with LF separators and no trailing line terminator.
const demo = "Test.Walk{\n\twhile FILEEXIST(_dir){\n\t\tnext\n\t}\n}";
const rule: Catalog.Rule = .{
    .function = "Test.Walk",
    .sha256 = "5bba513c9aa38443780bedbdf99e631fceddce8672a106ad07285df332583c30",
    .patch = "--- Test.Walk\n+++ Test.Walk\n@@ -2 +2 @@\n-\twhile FILEEXIST(_dir){\n+\twhile IsFile(_dir){\n",
};
const walk_out = "Test.Walk{\n\twhile IsFile(_dir){\n\t\tnext\n\t}\n}";

test "Wine patch requires the Ghost name even with a valid UUID and rejects a conflicting identity" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (.{ "karikeiyaku.txt", "taromati2-git-root.diff" }) |file| {
        try tmp.dir.writeFile(io, .{ .sub_path = file, .data = @embedFile("data/" ++ file) });
    }
    const path = try tmp.dir.realPathFileAlloc(io, "karikeiyaku.txt", a);
    const official = "R5dVNluBvKjtQqjP0dAuoA==".*;
    try testing.expect(try Catalog.load(io, a, path, "Taromati2", official) != null);
    try testing.expect(try Catalog.load(io, a, path, "Taromati2", "wmsqJe9zhfqNux4euCyXSg==".*) != null);
    try testing.expect(try Catalog.load(io, a, path, "Taromati2", null) != null);
    try testing.expect(try Catalog.load(io, a, path, "Taromati2", "dw5Lb6PCUNEAxzFUgwjPvQ==".*) == null);
    try testing.expect(try Catalog.load(io, a, path, "橘花", official) == null);
    try testing.expect(try Catalog.load(io, a, path, "taromati2", official) == null);
}

test "Wine patch follows a paragraph across renamed files, edits around it, BOM and CRLF" {
    const crlf = "Test.Walk{\r\n\twhile FILEEXIST(_dir){\r\n\t\tnext\r\n\t}\r\n}";
    const source = "\xef\xbb\xbf" ++ crlf ++ "\r\nNewFunction{\r\n}\r\n";
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var edits = [_]Catalog.Edit{try rule.match(a, source) orelse return error.NotFound};
    const changed = try Catalog.apply(a, source, &edits);
    try testing.expectEqualStrings("\xef\xbb\xbfTest.Walk{\r\n\twhile IsFile(_dir){\r\n\t\tnext\r\n\t}\r\n}\r\nNewFunction{\r\n}\r\n", changed);
    try testing.expectError(error.ChangedParagraph, rule.match(a, changed));
    try testing.expect(try rule.match(a, "// Test.Walk{\n" ++ demo) != null);
    try testing.expect(try rule.match(a, demo ++ "\n// Test.Walk{\n") != null);
}

test "Wine patch ignores partial, commented, ambiguous and changed functions" {
    for ([_]Bytes{ "// " ++ demo, "Other." ++ demo, "/*\n" ++ demo ++ "\n*/" }) |input| {
        try testing.expect(try rule.match(testing.allocator, input) == null);
    }
    for ([_]Bytes{ demo ++ " // changed", demo[0 .. demo.len - 1], "Test.Walk{\n\twhile FILEEXIST(_dir){\n\t\treturn\n\t}\n}" }) |input| {
        try testing.expectError(error.ChangedParagraph, rule.match(testing.allocator, input));
    }
    try testing.expectError(error.AmbiguousParagraph, rule.match(testing.allocator, demo ++ "\n" ++ demo));
}

test "Wine diff cannot edit lines outside the verified function even if the context matches" {
    var stale = rule;
    stale.patch = "--- a\n+++ b\n@@ -7 +7 @@\n-\treturn 7\n+\treturn 8\n";
    try testing.expectError(error.InvalidPatch, stale.match(testing.allocator, demo ++ "\nAfter{\n\treturn 7\n}"));
}

test "Wine external catalog applies all functions together in source order, including across files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const stop = "Test.Stop{\n\treturn 7\n}";
    const config = "\xef\xbb\xbf// Two functions, in reverse order.\r\n\r\n" ++
        "Another\t\tTest.Stop\t03026cdf2665a24c3766d6110fa43b5d868a857e5d9c04d2b97218faba95e1b9\tstop.diff\tChange the result.\r\n" ++
        "Another\t\tTest.Walk\t" ++ rule.sha256 ++ "\twalk.diff";
    try tmp.dir.writeFile(io, .{ .sub_path = "rules.txt", .data = config });
    try tmp.dir.writeFile(io, .{ .sub_path = "walk.diff", .data = rule.patch });
    try tmp.dir.writeFile(io, .{ .sub_path = "stop.diff", .data = "--- old\n+++ new\n@@ -2 +2 @@\n-\treturn 7\n+\treturn 12\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "rules.txt", a);
    try testing.expect(try Catalog.load(io, a, path, "Taromati2", null) == null);
    try testing.expect(try Catalog.load(io, a, path, "Another", "R5dVNluBvKjtQqjP0dAuoA==".*) == null);
    const rules = try Catalog.load(io, a, path, "Another", null) orelse return error.NotFound;
    const dir = "Another/ghost/master";
    const first = dir ++ "/dic/a/one.dic";
    const second = dir ++ "/dic/b/two.dic";
    try tmp.dir.createDirPath(io, dir ++ "/dic/a");
    try tmp.dir.createDirPath(io, dir ++ "/dic/b");
    try tmp.dir.writeFile(io, .{ .sub_path = dir ++ "/test.dll", .data = "module" });
    const root = try tmp.dir.realPathFileAlloc(io, "Another", a);
    const master = try tmp.dir.realPathFileAlloc(io, dir, a);
    const dll = try tmp.dir.realPathFileAlloc(io, dir ++ "/test.dll", a);
    const stop_out = "Test.Stop{\n\treturn 12\n}";
    for ([_]bool{ false, true }) |split| {
        const source = if (split) demo else demo ++ "\n" ++ stop;
        try tmp.dir.writeFile(io, .{ .sub_path = first, .data = source });
        if (split) try tmp.dir.writeFile(io, .{ .sub_path = second, .data = stop });
        var view = try patch.project(io, a, root, master, dll, rules) orelse return error.NoView;
        defer view.close(io);
        const overlay = try std.Io.Dir.openDirAbsolute(io, view.path, .{});
        defer overlay.close(io);
        const expected = if (split) walk_out else walk_out ++ "\n" ++ stop_out;
        try testing.expectEqualStrings(expected, try overlay.readFileAlloc(io, "ghost/master/dic/a/one.dic", a, .limited(1024)));
        if (split) try testing.expectEqualStrings(stop_out, try overlay.readFileAlloc(io, "ghost/master/dic/b/two.dic", a, .limited(1024)));
        try view.loaded(io);
        try testing.expectEqualStrings(source, try tmp.dir.readFileAlloc(io, first, a, .limited(1024)));
        if (split) try testing.expectEqualStrings(stop, try tmp.dir.readFileAlloc(io, second, a, .limited(1024)));
    }
    try tmp.dir.deleteFile(io, second);
    try testing.expect(try patch.project(io, a, root, master, dll, rules) == null);
    try tmp.dir.writeFile(io, .{ .sub_path = second, .data = stop ++ " // changed" });
    try testing.expect(try patch.project(io, a, root, master, dll, rules) == null);
}

test "Wine view patches just the matching dictionary, shares saves, and disappears on close" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const master = "Renamed 雪/ghost/master/";
    const dic = "dic/changes/location.dic";
    try tmp.dir.createDirPath(io, master ++ "dic/changes");
    try tmp.dir.createDirPath(io, master ++ "shiori");
    try tmp.dir.createDirPath(io, master ++ "profile");
    try tmp.dir.writeFile(io, .{ .sub_path = master ++ "shiori/engine.dll", .data = "original module" });
    try tmp.dir.writeFile(io, .{ .sub_path = master ++ "dic/changes/other.dic", .data = "not a target" });
    try tmp.dir.writeFile(io, .{ .sub_path = master ++ dic, .data = "// before\n" ++ demo ++ "\n// after" });
    const root = try tmp.dir.realPathFileAlloc(io, "Renamed 雪", a);
    const actual = try tmp.dir.realPathFileAlloc(io, master, a);
    const dll = try tmp.dir.realPathFileAlloc(io, master ++ "shiori/engine.dll", a);
    var view = (try patch.project(io, a, root, actual, dll, &.{rule})) orelse return error.NoView;
    const alias = view.path;
    {
        defer view.close(io);
        const projected = try std.Io.Dir.openDirAbsolute(io, try a.print("{s}/ghost/master", .{alias}), .{});
        defer projected.close(io);
        const changed = try projected.readFileAlloc(io, dic, a, .limited(1024));
        try testing.expectEqualStrings("// before\n" ++ walk_out ++ "\n// after", changed);
        try testing.expectEqualStrings("not a target", try projected.readFileAlloc(io, "dic/changes/other.dic", a, .limited(100)));
        try testing.expectEqualStrings("original module", try std.Io.Dir.cwd().readFileAlloc(io, view.dll, a, .limited(100)));
        try projected.writeFile(io, .{ .sub_path = "profile/session", .data = "saved" });
        try testing.expectEqualStrings("// before\n" ++ demo ++ "\n// after", try tmp.dir.readFileAlloc(io, master ++ dic, a, .limited(1024)));
        try view.loaded(io);
        const live = try std.Io.Dir.openDirAbsolute(io, try a.print("{s}/ghost/master", .{alias}), .{});
        defer live.close(io);
        try testing.expectEqualStrings("// before\n" ++ demo ++ "\n// after", try live.readFileAlloc(io, dic, a, .limited(1024)));
        try live.writeFile(io, .{ .sub_path = "shiori/engine_variable.cfg", .data = "current" });
        try live.createDir(io, "shiori_backup", .default_dir);
        try live.writeFile(io, .{ .sub_path = "shiori_backup/test", .data = "retained" });
        try live.writeFile(io, .{ .sub_path = "session.tmp", .data = "fresh" });
        try live.rename("session.tmp", live, "session.dat", io);
    }
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, alias, .{}));
    try testing.expectEqualStrings("saved", try tmp.dir.readFileAlloc(io, master ++ "profile/session", a, .limited(100)));
    try testing.expectEqualStrings("current", try tmp.dir.readFileAlloc(io, master ++ "shiori/engine_variable.cfg", a, .limited(100)));
    try testing.expectEqualStrings("retained", try tmp.dir.readFileAlloc(io, master ++ "shiori_backup/test", a, .limited(100)));
    try testing.expectEqualStrings("fresh", try tmp.dir.readFileAlloc(io, master ++ "session.dat", a, .limited(100)));
    for ([_]Bytes{ demo, demo ++ "\n" ++ demo, "Test.Walk{\n\treturn\n}" }) |duplicate| {
        try tmp.dir.writeFile(io, .{ .sub_path = master ++ "dic/duplicate.dic", .data = duplicate });
        try testing.expect(try patch.project(io, a, root, actual, dll, &.{rule}) == null);
        try tmp.dir.deleteFile(io, master ++ "dic/duplicate.dic");
    }
    var failed = (try patch.project(io, a, root, actual, dll, &.{rule})) orelse return error.NoView;
    failed.close(io);
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, failed.path, .{}));
    try tmp.dir.deleteFile(io, master ++ dic);
    try tmp.dir.writeFile(io, .{ .sub_path = "external", .data = demo });
    try tmp.dir.symLink(io, "../../../../../external", master ++ dic, .{});
    try testing.expect(try patch.project(io, a, root, actual, dll, &.{rule}) == null);
}
