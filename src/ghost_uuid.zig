const std = @import("std");
const testing = std.testing;
const Bytes = []const u8;

pub const Metadata = struct {
    name: Bytes,
    metainfo: ?Bytes = null,
    githubrepo: ?Bytes = null,
    homeurl: ?Bytes = null,
    uuid_base: ?Bytes = null,
};

// Only accept a project URL, not a branch or a page inside a repository.
fn repository(value: ?Bytes) ?Bytes {
    const url = value orelse return null;
    const path = for ([_]Bytes{ "https://github.com/", "http://github.com/" }) |prefix| {
        if (std.ascii.startsWithIgnoreCase(url, prefix)) break url[prefix.len..];
    } else return null;
    const project = if (std.mem.endsWith(u8, path, "/")) path[0 .. path.len - 1] else path;
    const slash = std.mem.findScalar(u8, project, '/') orelse return null;
    if (slash == 0 or slash + 1 == project.len or
        std.mem.findScalar(u8, project[slash + 1 ..], '/') != null or
        std.mem.findAny(u8, project, "?# \t\\") != null) return null;
    return project;
}

/// SSP's offline package UUID, excluding name-only IDs: those cannot
/// distinguish two packages already matched by display name.
pub fn compute(meta: Metadata) ?[24]u8 {
    if (meta.metainfo == null and meta.githubrepo == null and meta.homeurl == null and meta.uuid_base == null) return null;

    var md5 = std.crypto.hash.Md5.init(.{});
    if (meta.metainfo) |url| {
        md5.update(url);
    } else if (repository(meta.githubrepo)) |project| {
        md5.update("https://raw.githubusercontent.com/");
        md5.update(project);
        md5.update("/master/.ukagaka/");
    } else if (meta.homeurl) |url| {
        md5.update(url);
    } else {
        // A malformed repository URL cannot supply a metainfo address.
        // Keep the name-derived UUID in this case so the guard fails closed.
        md5.update(meta.name);
    }
    if (meta.uuid_base) |base| md5.update(base);
    var result: [24]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&result, &md5.finalResult());
    return result;
}

test "ghost UUID: SSP Taromati2 vector and descriptor precedence" {
    const github = "https://github.com/Taromati2/Taromati2";
    const home = "https://example.org/ghost/tree/main/";
    const repo = compute(.{ .name = "Taromati2", .githubrepo = github, .homeurl = home });
    try testing.expectEqualStrings("R5dVNluBvKjtQqjP0dAuoA==", &repo.?);
    const explicit = compute(.{ .name = "Taromati2", .metainfo = home, .githubrepo = github });
    try testing.expectEqualStrings("hSzfhPpfqXTMQSijWGoR7w==", &explicit.?);
    const based = compute(.{ .name = "Taromati2", .githubrepo = github ++ "/", .uuid_base = "サンプル" });
    try testing.expectEqualStrings("DLM13e9w05Cig82EpHD8VQ==", &based.?);
}

test "ghost UUID: use homeurl verbatim or a name with an independent uuid_base" {
    const home = compute(.{ .name = "幽霊", .homeurl = "https://example.org/ghost/tree/main/", .uuid_base = "サンプル" });
    try testing.expectEqualStrings("6IIoKHO7KUC4huqrm7s3Bw==", &home.?);
    const based = compute(.{ .name = "幽霊", .uuid_base = "サンプル" });
    try testing.expectEqualStrings("ikehiz+4j4cdZVUUNZMAww==", &based.?);
    try testing.expect(compute(.{ .name = "幽霊" }) == null);
}

test "ghost UUID: malformed githubrepo cannot disable the guard or impersonate metainfo" {
    const home = compute(.{ .name = "Taromati2", .githubrepo = "https://github.com/Taromati2", .homeurl = "https://example.org/ghost/tree/main/" });
    try testing.expectEqualStrings("hSzfhPpfqXTMQSijWGoR7w==", &home.?);
    const malformed = compute(.{ .name = "Taromati2", .githubrepo = "https://raw.githubusercontent.com/Taromati2/Taromati2/master/.ukagaka/" });
    try testing.expect(malformed != null);
    try testing.expect(!std.mem.eql(u8, &malformed.?, "R5dVNluBvKjtQqjP0dAuoA=="));
}
