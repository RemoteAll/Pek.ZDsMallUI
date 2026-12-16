//! 后台表单 / 内容校验的通用小工具（跨项目复用）。
//!
//! 口径：
//! - `isOn`：复选框 / 单选开关（`"1"` / `"on"` / `"true"`）统一口径；
//! - `collectInts`：同名多选字段（如多个 `modelIds` checkbox）转成去重正整数列表；
//! - `isSafePathOrUrl` / `linesAllSafe`：站内路径、http(s)、`mailto:`、`tel:` 与锚点 `#` 放行；
//! - `containsIgnoreCase`：委托 `zzig.Strings.containsIgnoreCase`，不再各写一份。
//!
//! 项目侧控制器直接 `@import("pek_zdsmallui").form.isOn(...)`，不要在业务控制器里重复定义。

const std = @import("std");
const zzig = @import("zzig");

/// 读取同名多选字段并转成去重后的正整数列表。
pub fn collectInts(c: *zzig.web.Ctx, name: []const u8, arena: std.mem.Allocator) ![]i32 {
    var out: std.ArrayList(i32) = .empty;
    errdefer out.deinit(arena);
    for (c.form) |item| {
        if (!std.mem.eql(u8, item.name, name)) continue;
        const raw = std.mem.trim(u8, item.value, " \t\r\n");
        if (raw.len == 0) continue;
        const id = std.fmt.parseInt(i32, raw, 10) catch continue;
        if (id <= 0) continue;
        var dup = false;
        for (out.items) |prev| {
            if (prev == id) {
                dup = true;
                break;
            }
        }
        if (!dup) try out.append(arena, id);
    }
    return out.toOwnedSlice(arena);
}

/// 站内路径 `/...`、`http(s)://...`、`mailto:` / `tel:` 与锚点 `#` 放行；空串放行（可选字段）。
pub fn isSafePathOrUrl(raw: []const u8) bool {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return true;
    if (s[0] == '/' or s[0] == '#') return true;
    return std.mem.startsWith(u8, s, "http://") or
        std.mem.startsWith(u8, s, "https://") or
        std.mem.startsWith(u8, s, "mailto:") or
        std.mem.startsWith(u8, s, "tel:");
}

/// 逐行检查（多图字段每行一条地址）。
pub fn linesAllSafe(raw: []const u8) bool {
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line| {
        if (!isSafePathOrUrl(line)) return false;
    }
    return true;
}

/// 大小写不敏感包含 —— 统一委托 `zzig.Strings.containsIgnoreCase`。
pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return zzig.Strings.containsIgnoreCase(haystack, needle);
}

pub fn isOn(raw: ?[]const u8) bool {
    const v = raw orelse return false;
    return std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "on") or std.mem.eql(u8, v, "true");
}

const testing = std.testing;

test "form：开关 / 安全链接 / 大小写不敏感包含" {
    try testing.expect(isOn("1") and isOn("on") and isOn("true"));
    try testing.expect(!isOn("0") and !isOn("false") and !isOn(null));
    try testing.expect(isSafePathOrUrl(""));
    try testing.expect(isSafePathOrUrl("/products.html"));
    try testing.expect(isSafePathOrUrl("https://shop.example.com/1"));
    try testing.expect(isSafePathOrUrl("tel:400-000-0000"));
    try testing.expect(!isSafePathOrUrl("javascript:alert(1)"));
    try testing.expect(linesAllSafe("/a.png\n/b.png\n"));
    try testing.expect(!linesAllSafe("/a.png\njavascript:x"));
    try testing.expect(containsIgnoreCase("Hello <SCRIPT>", "<script"));
}
