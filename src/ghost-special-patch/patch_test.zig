const std = @import("std");
const patch = @import("root.zig");
const testing = std.testing;
const io = testing.io;
const Bytes = []const u8;

// A synthetic dictionary, not a copy of the third-party Ghost. The ID covers
// only the function, with LF separators and no trailing line terminator.
const demo = "Test.Walk{\n\twhile FILEEXIST(_dir){\n\t\tnext\n\t}\n}";
const rule: patch.Rule = .{
    .heading = "Test.Walk{",
    .sha256 = "5bba513c9aa38443780bedbdf99e631fceddce8672a106ad07285df332583c30",
    .insert = @import("taromati2.zig").guard,
};

test "Wine patch follows a paragraph across renamed files, edits around it, BOM and CRLF" {
    const crlf = "Test.Walk{\r\n\twhile FILEEXIST(_dir){\r\n\t\tnext\r\n\t}\r\n}";
    const source = "\xef\xbb\xbf" ++ crlf ++ "\r\nNewFunction{\r\n}\r\n";
    const at = try rule.find(source) orelse return error.NotFound;
    const changed = try rule.insert(testing.allocator, source, at, 3);
    defer testing.allocator.free(changed);
    try testing.expectEqualStrings("\xef\xbb\xbfTest.Walk{\r\n\twhile STRLEN(_dir)<=10 && FILEEXIST(_dir){\r\n\t\tnext\r\n\t}\r\n}\r\nNewFunction{\r\n}\r\n", changed);
    try testing.expectError(error.ChangedParagraph, rule.find(changed));
    try testing.expect(try rule.find("// Test.Walk{\n" ++ demo) != null);
    try testing.expect(try rule.find(demo ++ "\n// Test.Walk{\n") != null);
}

test "Wine patch ignores partial, commented, ambiguous and changed functions" {
    for ([_]Bytes{ "// " ++ demo, "Other." ++ demo, "/*\n" ++ demo ++ "\n*/" }) |input| {
        try testing.expect(try rule.find(input) == null);
    }
    for ([_]Bytes{ demo ++ " // changed", demo[0 .. demo.len - 1], "Test.Walk{\n\twhile FILEEXIST(_dir){\n\t\treturn\n\t}\n}" }) |input| {
        try testing.expectError(error.ChangedParagraph, rule.find(input));
    }
    try testing.expectError(error.AmbiguousParagraph, rule.find(demo ++ "\n" ++ demo));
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
        const bound = 1 + 3 * std.mem.countScalar(u8, actual, '/');
        const expected = try a.print("// before\nTest.Walk{{\n\twhile STRLEN(_dir)<={d} && FILEEXIST(_dir){{\n\t\tnext\n\t}}\n}}\n// after", .{bound});
        try testing.expectEqualStrings(expected, changed);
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
