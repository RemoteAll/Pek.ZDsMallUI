//! 内置角色的默认权限种子（给「管理员」这类角色补默认权限串）。
//!
//! 为什么需要：库内的 RBAC（`AdminArea.canAccess` / `canAction`）语义是**空权限 = 无权限**。
//! 默认库里 `Role` 有三行：超级管理员 `*`、管理员 `''`、普通用户 `''` ——
//! 后两者的 `Permission` 是空串，所以一旦页面启用 RBAC，非超管账号会**全部 403**。
//! 这里在启动时（菜单 seed 之后）做一次**只补空、不覆盖**的补种：
//!
//! - 角色名是「管理员」（或 `Administrator`）且 `Permission` 为空 → 填「全部后台页面 + 写动作」；
//! - 其它空权限角色（如「普通用户」）**不动**（空 = 无权限，符合直觉；要什么权限由管理员在
//!   「角色权限管理」页里勾）；
//! - `Permission` 非空（含 `*`）的角色一律不碰。
//!
//! 权限串从 `Menu` 表的 `Url` 推导（`{area}/article/index` → 控制器段 `article`），
//! 因为 RBAC 是按**路由的控制器段**匹配的（`site_settings` 菜单键对应 `config` 控制器，
//! 用菜单键当权限会永远不命中）。

const std = @import("std");
const zzig = @import("zzig");
const zcode = @import("zcode");

const log = @import("log_tag.zig");
const membership_tables = @import("membership_tables.zig");

/// 给「Permission 为空的内置管理员角色」补默认权限（幂等）。
///
/// 失败只记日志（不影响启动）：菜单表读不到、角色表不可写等都不阻断。
pub fn ensureAdminRolePermissions(
    allocator: std.mem.Allocator,
    dal: *zcode.Dal,
    session: *zcode.Session,
    tables: membership_tables.Tables,
) void {
    const perm = buildDefaultPermissions(allocator, dal, session, tables) catch |err| {
        log.warn("默认角色权限补种跳过（收集菜单失败）：{s}", .{@errorName(err)});
        return;
    };
    if (perm.len == 0) return;

    const role_ref = dal.table(tables.role) catch |err| {
        log.warn("默认角色权限补种跳过（角色表不可用）：{s}", .{@errorName(err)});
        return;
    };
    var q = zcode.Query.init(session.gpa);
    defer q.deinit();
    session.resetResults();
    const roles = role_ref.queryRows(session, &q) catch |err| {
        log.warn("默认角色权限补种跳过（读取角色失败）：{s}", .{@errorName(err)});
        return;
    };

    for (roles) |row| {
        const existing = std.mem.trim(u8, columnText(row, "Permission"), " \t\r\n");
        if (existing.len > 0) continue; // 已有权限（含 `*`）不碰
        const name = columnText(row, "Name");
        if (!isAdminRoleName(name)) continue;
        const id = columnInt(row, "ID");
        if (id == 0) continue;

        var w = zcode.Where.init(session.gpa);
        defer w.deinit();
        _ = w.eq("ID", .{ .int = id }) catch continue;
        session.resetResults();
        _ = role_ref.updateOne(session, &.{
            zcode.dbtable.field("Permission", .{ .text = perm }),
            zcode.dbtable.field("UpdateTime", .{ .datetime = zcode.DateTime.nowLocal() }),
        }, &w, 0) catch |err| {
            log.warn("默认角色权限补种失败（角色「{s}」id={d}）：{s}", .{ name, id, @errorName(err) });
            continue;
        };
        log.info("已为内置角色「{s}」补默认权限（原为空权限串）：{s}", .{ name, perm });
    }
}

/// 收集「全部后台控制器 + edit/save/delete」拼成的权限串。
fn buildDefaultPermissions(
    allocator: std.mem.Allocator,
    dal: *zcode.Dal,
    session: *zcode.Session,
    tables: membership_tables.Tables,
) ![]const u8 {
    const menu_ref = try dal.table(tables.menu);
    var q = zcode.Query.init(session.gpa);
    defer q.deinit();
    session.resetResults();
    const rows = try menu_ref.queryRows(session, &q);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var seen: std.ArrayList([]const u8) = .empty;
    defer seen.deinit(allocator);

    for (rows) |row| {
        const seg = controllerFromUrl(columnText(row, "Url")) orelse continue;
        // `home` / `login` 在 canAccess 里恒放行，写进权限串只会让串更长
        if (std.mem.eql(u8, seg, "home") or std.mem.eql(u8, seg, "login")) continue;
        if (containsSeg(seen.items, seg)) continue;
        try seen.append(allocator, seg);

        for ([_][]const u8{ "", ".edit", ".save", ".delete" }) |suffix| {
            if (out.items.len > 0) try out.append(allocator, ',');
            try out.appendSlice(allocator, seg);
            try out.appendSlice(allocator, suffix);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn containsSeg(list: []const []const u8, seg: []const u8) bool {
    for (list) |one| {
        if (std.ascii.eqlIgnoreCase(one, seg)) return true;
    }
    return false;
}

/// `{area}/article/index` → `article`（跳过空段；绝对路径 `/admin/x/y` 也取第二非空段）。
fn controllerFromUrl(url: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, std.mem.trim(u8, url, " \t\r\n"), '/');
    var idx: usize = 0;
    while (it.next()) |raw| {
        const seg = std.mem.trim(u8, raw, " \t");
        if (seg.len == 0) continue;
        idx += 1;
        if (idx == 2) return seg;
    }
    return null;
}

/// 内置「管理员」角色的名字（中文 / 英文两种常见写法）。
fn isAdminRoleName(name: []const u8) bool {
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    return std.mem.eql(u8, trimmed, "管理员") or std.ascii.eqlIgnoreCase(trimmed, "Administrator");
}

fn columnText(row: anytype, name: []const u8) []const u8 {
    for (row.names, 0..) |n, i| {
        if (std.ascii.eqlIgnoreCase(n, name)) {
            return switch (row.values[i]) {
                .text => |v| v,
                else => "",
            };
        }
    }
    return "";
}

fn columnInt(row: anytype, name: []const u8) i32 {
    for (row.names, 0..) |n, i| {
        if (std.ascii.eqlIgnoreCase(n, name)) {
            return switch (row.values[i]) {
                .int => |v| @intCast(v),
                .boolean => |v| if (v) 1 else 0,
                else => 0,
            };
        }
    }
    return 0;
}

const testing = std.testing;

test "角色种子：从菜单 Url 取控制器段（跳过空段）" {
    try testing.expectEqualStrings("article", controllerFromUrl("{area}/article/index").?);
    try testing.expectEqualStrings("config", controllerFromUrl("{area}/config/index").?);
    try testing.expectEqualStrings("article", controllerFromUrl("/admin/article/index").?);
    try testing.expect(controllerFromUrl("") == null);
    try testing.expect(controllerFromUrl("/") == null);
}

test "角色种子：只认内置「管理员」角色名" {
    try testing.expect(isAdminRoleName("管理员"));
    try testing.expect(isAdminRoleName("Administrator"));
    try testing.expect(!isAdminRoleName("超级管理员"));
    try testing.expect(!isAdminRoleName("普通用户"));
    try testing.expect(!isAdminRoleName(""));
}
