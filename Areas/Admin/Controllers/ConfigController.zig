//! 站点设置控制器（对应 C# `Areas/Admin/Controllers/ConfigController.cs`）。
//!
//! | 路由（`{area}` 由配置决定） | 说明 |
//! |---|---|
//! | `GET /{area}/config/index` | 站点设置页（渲染 `Views/{Area}/Config/Index.cshtml`） |
//! | `POST /{area}/config/updatebase` | 保存设置（字段名与 C# `ConfigController.UpdateBase` 一致） |

const std = @import("std");
const zzig = @import("zzig");

const area_mod = @import("../../../src/deps.zig").area;
const admin_area = @import("AdminArea.zig");

const router = zzig.web.router;
const controller_mod = zzig.web.controller;
const ActionResult = zzig.web.controller.ActionResult;

/// 站点设置控制器。
pub const ConfigController = struct {
    /// 菜单声明（对齐 C# `[DHMenu]`）
    pub const menu: @import("../../../src/deps.zig").menu.MenuDecl = .{
        .group = "settings",
        .name = "site_settings",
        .title_key = "站点设置",
        .url = "{area}/config/index",
        .icon = "&#xe6e0;",
        .order = 20,
        .actions = &.{ .{ .name = "index" }, .{ .name = "save" } },
    };
    /// `GET /{area}/config/index`：渲染设置页。
    pub fn index(raw: ?*anyopaque, c: *router.Ctx) anyerror!ActionResult {
        const self = admin_area.castSelf(raw);
        const model = try buildModel(self, c.arena, false, admin_area.currentUser(c));
        return admin_area.renderView(self, c, "Config", "Index", model);
    }

    /// `POST /{area}/config/updatebase`：保存设置（字段名与 C# `UpdateBase` 参数一致）。
    ///
    /// Ajax 请求返回 JSON 信封；普通表单提交后渲染提示页并自动回跳设置页（与 C# 一致）。
    pub fn updateBase(raw: ?*anyopaque, c: *router.Ctx) anyerror!ActionResult {
        const self = admin_area.castSelf(raw);

        const site_name = std.mem.trim(u8, c.formValue("SiteName") orelse "", " \t\r\n");
        if (site_name.len == 0) {
            if (admin_area.isAjax(c)) {
                return .{ .response = try controller_mod.jsonResult(c.arena, 400, "网站名称不可为空", null) };
            }
            return admin_area.renderPrompt(self, c, "网站名称不可为空", false, null);
        }

        switch (try self.backend.saveSettings(c.arena, c.form)) {
            .err => |message| {
                zzig.Logger.warn("[ZDsMallUI] 保存站点设置失败：{s}", .{message});
                if (admin_area.isAjax(c)) {
                    return .{ .response = try controller_mod.jsonResult(c.arena, 500, message, null) };
                }
                return admin_area.renderPrompt(self, c, message, false, null);
            },
            .ok => {},
        }

        // 站点信息的**多语言 Tab**（`{langId}.SiteName` 之类的表单字段）→ 项目侧钩子写 `SiteInfoLan`
        self.notifySaveLanguageRows(c.arena, c.form);

        // 库已改：通知业务侧把「库值」同步到自己的配置文件（文件名/格式/热加载属业务知识）。
        // 放在响应之前：保存接口返回成功时，磁盘上的配置文件已经是新值。
        self.notifySettingsSaved(c.arena);

        if (admin_area.isAjax(c)) {
            return .{ .response = try controller_mod.jsonResult(c.arena, 0, "保存成功", null) };
        }
        const route = try area_mod.routePrefix(c.arena, self.areaName());
        const back_url = try std.fmt.allocPrint(c.arena, "{s}/config/index", .{route});
        return admin_area.renderPrompt(self, c, "保存成功", true, back_url);
    }

    /// `POST /{area}/config/savecrawl`：在线保存「搜索引擎抓取 / AI 抓取（GEO）」两个开关。
    ///
    /// 这两个开关属于**配置项**，所以放在设置页（不是体检页）；体检页只负责提醒「去哪里调」。
    /// 写回 `Config/Waf.toml` 并立即生效（`Waf.applyConfig` = 落盘 + 重编译规则 + 清限速计数）。
    ///
    /// **不预设应该开还是关** —— 由运营根据站点性质决定，这里只如实保存。
    pub fn saveCrawl(raw: ?*anyopaque, c: *router.Ctx) anyerror!ActionResult {
        const self = admin_area.castSelf(raw);
        const route = try area_mod.routePrefix(c.arena, self.areaName());
        const back = try std.fmt.allocPrint(c.arena, "{s}/config/index", .{route});

        const waf = self.waf orelse {
            return admin_area.renderPrompt(self, c, "未启用 WAF，无法保存抓取开关", false, null);
        };

        var cfg = waf.currentConfig();
        cfg.allowSearchBots = formOn(c, "allowSearchBots");
        cfg.allowAiBots = formOn(c, "allowAiBots");
        // 跨站来源校验（CSRF）总开关：与抓取开关同属安全策略（同一表单，带 `wafSecurity=1` 标记）。
        // **只在带标记时更新**：旧版「只含抓取开关」的提交（脚本 / 书签）不会把 CSRF 静默关掉。
        // 注意：`/api` 等机器接口由项目侧 `csrfSkipPrefixes` / `setForcedSkipCsrfPrefixes` 单独豁免，
        // 不受本开关影响 —— 这个开关管的是后台表单与页面表单。
        if (c.formValue("wafSecurity") != null) cfg.csrfGuard = formOn(c, "csrfGuard");

        waf.applyConfig(cfg) catch |err| {
            zzig.Logger.err("[ZDsMallUI] 保存安全开关失败（searchBots={} aiBots={} csrf={}）：{s}", .{ cfg.allowSearchBots, cfg.allowAiBots, cfg.csrfGuard, @errorName(err) });
            const message = try std.fmt.allocPrint(c.arena, "保存失败：{s}（详见日志）", .{@errorName(err)});
            return admin_area.renderPrompt(self, c, message, false, null);
        };
        zzig.Logger.info("[ZDsMallUI] 安全开关已更新：allowSearchBots={} allowAiBots={} csrfGuard={}（用户 {s}）", .{ cfg.allowSearchBots, cfg.allowAiBots, cfg.csrfGuard, admin_area.currentUser(c) });

        if (admin_area.isAjax(c)) {
            return .{ .response = try controller_mod.jsonResult(c.arena, 0, "保存成功", null) };
        }
        return admin_area.renderPrompt(self, c, "保存成功", true, back);
    }

    /// 组装设置页模型（控制器与测试共用）：数据源设置 + 模板必备键。
    pub fn buildModel(
        self: *admin_area.AdminArea,
        arena: std.mem.Allocator,
        saved: bool,
        user: []const u8,
    ) !zzig.web.Value {
        const display_name = try self.backend.displayName(arena);
        const settings = try self.backend.settings(arena);
        const route = try area_mod.routePrefix(arena, self.areaName());

        if (settings != .object) return error.BackendSettingsNotObject;

        var builder = zzig.web.ObjectBuilder.init(arena);
        // 数据源设置优先（缺失的键由 views.withTemplateDefaults 补默认值）
        for (settings.object) |field| try builder.put(field.name, field.value);

        // 项目自定义设置项（`Builder.extraSettings`）：库不认识具体字段，只把「声明 + 当前值」交给视图统一渲染。
        // 这样工具站的 IPv4/IPv6 探测入口不再硬编码进库，门户站也不会看到它们（用户 2026-12-11 要求）。
        var extras: std.ArrayList(zzig.web.Value) = .empty;
        for (self.extra_settings) |entry| {
            var current: []const u8 = entry.default;
            for (settings.object) |field| {
                if (std.ascii.eqlIgnoreCase(field.name, entry.key)) {
                    if (field.value == .string) current = field.value.string;
                    break;
                }
            }
            var item = zzig.web.ObjectBuilder.init(arena);
            try item.str("formKey", entry.store_key);
            try item.str("label", if (entry.label.len > 0) entry.label else entry.store_key);
            try item.str("hint", entry.hint);
            try item.str("value", current);
            try extras.append(arena, item.finish());
        }
        try builder.boolean("hasExtraSettings", extras.items.len > 0);
        try builder.list("extraSettings", extras.items);

        try builder.put("title", .{ .string = try std.fmt.allocPrint(arena, "站点设置 - {s}", .{display_name}) });
        try builder.put("displayName", .{ .string = display_name });
        try builder.put("userName", .{ .string = user });
        try builder.put("saved", .{ .boolean = saved });
        try builder.put("areaName", .{ .string = self.areaName() });
        try builder.put("areaRoute", .{ .string = route });

        // 多语言列表（C# 从 Language.FindByStatus() 取；Zig 侧由数据源提供，缺省为空）
        const languages = settings.get("languages") orelse zzig.web.Value{ .list = &.{} };
        const has_languages = languages == .list and languages.list.len > 0;
        try builder.put("languages", languages);
        try builder.put("hasLanguages", .{ .boolean = has_languages });

        // 站点信息**按语言**分 Tab：数据由项目侧钩子提供（`SiteInfoLan` 是项目表，库不碰）
        try builder.put("languageTabs", self.languageTabs(arena));

        // 抓取开关（配置项 → 设置页）：有 WAF 才渲染该区块，如实展示当前值
        const waf_cfg = if (self.waf) |w| w.currentConfig() else null;
        try builder.put("hasWaf", .{ .boolean = waf_cfg != null });
        try builder.put("searchBotsAllowed", .{ .boolean = if (waf_cfg) |cfg| cfg.allowSearchBots else true });
        try builder.put("aiBotsAllowed", .{ .boolean = if (waf_cfg) |cfg| cfg.allowAiBots else false });
        try builder.put("csrfEnabled", .{ .boolean = if (waf_cfg) |cfg| cfg.csrfGuard else true });

        // 后台登录密钥：**只回显状态与末 4 位**（不明文回显；输入框留空 = 不改）
        const jwt = if (settings == .object) blk: {
            for (settings.object) |field| {
                if (std.mem.eql(u8, field.name, "jwtSecret")) {
                    if (field.value == .string) break :blk field.value.string;
                }
            }
            break :blk "";
        } else "";
        const jwt_trimmed = std.mem.trim(u8, jwt, " \t\r\n");
        try builder.put("jwtSecretSet", .{ .boolean = jwt_trimmed.len > 0 });
        try builder.put("jwtSecretTail", .{ .string = if (jwt_trimmed.len >= 4) jwt_trimmed[jwt_trimmed.len - 4 ..] else "" });
        return builder.finish();
    }

    /// 表单里的开关值（`1` / `on` / `true` 都算开；字段不存在算关 —— checkbox 未勾选不发字段）
    fn formOn(c: *router.Ctx, name: []const u8) bool {
        const v = c.formValue(name) orelse "";
        return std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "on") or std.mem.eql(u8, v, "true");
    }

    /// 兼容入口（对齐 Rust 版 `AdminArea::page_model`）。
    pub fn pageModel(
        self: *admin_area.AdminArea,
        arena: std.mem.Allocator,
        saved: bool,
        user: []const u8,
    ) !zzig.web.Value {
        return buildModel(self, arena, saved, user);
    }
};
