//! 后台 Area 的**共享上下文**（对齐 C# `Areas/Admin` 的区域级状态）。
//!
//! 「一个控制器一个文件」（与 C# 一致）：
//! - [`@import("home.zig")`] → `HomeController`（`/{area}/home/index`）
//! - [`@import("config.zig")`] → `ConfigController`（`/{area}/config/index`、`updatebase`）
//! - [`@import("login.zig")`] → `LoginController`（`/{area}/login/index`、`login`）
//! - [`@import("upload.zig")`] → `UploadController`（`/fileuploader`、`/Upload/downloads/*`）
//!
//! 本文件只放**跨控制器共享**的东西：区域名/首页/上传前缀、数据源与视图渲染器、
//! 统一渲染与 Ajax 判定，以及把三个控制器挂到路由器上的 [`AdminArea.mount`]。
//!
//! **区域名可配置**（对齐 C# `DHSetting.Current.AdminArea` / `AdminArea.AreaName`）：
//! 默认 `Admin`，消费方在装配时改成自己的区域名（如 `Biz`）即可。

const std = @import("std");
const log = @import("../../../src/log_tag.zig");
const zzig = @import("zzig");
const zcode = @import("zcode");

const area_mod = @import("../../../src/deps.zig").area;
const auth_mod = @import("../../../src/deps.zig").auth;
const backend_mod = @import("../../../src/deps.zig").backend;
const zcode_mod = zcode;
const captcha_mod = @import("../../../src/deps.zig").captcha;
const views_mod = @import("../../../src/deps.zig").views;
const language_controllers = @import("LanguageControllers.zig");

const config_controller = @import("ConfigController.zig");
const home_controller = @import("HomeController.zig");
const login_controller = @import("LoginController.zig");
const role_controller = @import("RoleController.zig");
const menu_controller = @import("MenuController.zig");
const adminuser_controller = @import("AdminUserController.zig");

const menu_db_mod = @import("../../../src/deps.zig").menu_db;
const menu_mod = @import("../../../src/deps.zig").menu;

const router = zzig.web.router;
const controller_mod = zzig.web.controller;
const ActionResult = zzig.web.controller.ActionResult;
const cache_version = @import("../../../src/cache_version.zig");

/// 默认后台区域名（与 C# 默认 `Admin` 一致）。
pub const DEFAULT_ADMIN_AREA = area_mod.DEFAULT_AREA;

/// 「本次请求已持有后台会话锁」的 Ctx 状态键（见 [`AdminArea.guarded`] / [`renderView`]）。
///
/// 为什么需要这个标记：仓库只有一条共享长连接（`AdminArea.session`），`zcode.Session`
/// 的 `arena` + 预处理语句缓存都是**单线程语义**，两个请求同时查表会互相 `resetResults`
/// （实测 10 并发直接 `panic: @memcpy arguments alias`）。所以请求级加锁，
/// 并用请求状态标记避免「守卫已加锁 → `renderView` 再加一次」的自死锁。
pub const SESSION_LOCK_STATE = "admin_session_lock";

/// 指定区域的默认首页路由：`Biz` → `/biz/home/index`。
pub fn homeRoute(allocator: std.mem.Allocator, area_name: []const u8) ![]u8 {
    const prefix = try area_mod.routePrefix(allocator, area_name);
    defer allocator.free(prefix);
    return std.fmt.allocPrint(allocator, "{s}/home/index", .{prefix});
}

/// 区域快照（区域名 + 首页路径）；切换时原子换指针，旧快照留到 `deinit`（读线程零锁且安全）。
pub const AreaState = struct {
    area: []const u8,
    home: []const u8,
};

/// 菜单树缓存条目（见 [`AdminArea.menu_cache`]）。
///
/// `prefix` 与 `value` 的内存都在 `arena` 里，所以释放 arena 就把整条释放干净。
pub const MenuCacheEntry = struct {
    prefix: []const u8,
    culture_id: i32,
    version: u64,
    arena: *std.heap.ArenaAllocator,
    value: zzig.web.Value,
};

/// 后台 Area（区域级状态 + 控制器挂载）。
pub const AdminArea = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// 数据源（站点设置 / 登录）
    backend: backend_mod.AdminBackend,
    /// 视图渲染器（与门面共用一份，避免每个控制器各建缓存）
    views: *views_mod.Views,
    /// 当前区域快照（不可变；`setAreaName` 原子换新指针）
    state: std.atomic.Value(*const AreaState),
    /// 上传 URL 前缀（首页展示用）
    upload_prefix: []const u8,
    /// 登录鉴权（JWT 签发 / 校验 / 登出吊销）；`null` = 未启用（不签令牌）
    auth: ?*auth_mod.Auth = null,
    /// 登录防爆破守卫（可选；由门面在 `build()` 时注入）
    login_guard: ?*@import("../../../src/deps.zig").login_guard.Guard = null,
    /// 图形验证码存储（可选；注入后「失败达阈值」的登录会要求验证码）
    captcha: ?*captcha_mod.Store = null,
    /// 多语言仓储（由门面注入；后台文案按用户语言取）
    languages: ?*@import("../../../src/deps.zig").language.Store = null,
    /// 菜单注册表（由门面注入；框架页顶部/左侧菜单从这里生成）
    menus: ?*@import("../../../src/deps.zig").menu.Registry = null,
    /// `Menu` 表连接（注入后菜单渲染以表为准；未注入则用内存注册表）
    menu_store: ?@import("../../../src/deps.zig").menu_db.Store = null,
    /// 数据访问（SQLite 后端注入）：角色 / 管理员 / 菜单页直接用 ORM（不手写 SQL）。
    /// `null` = 没启用数据库（内存后端），那几页会提示不可用。
    dal: ?*@import("zcode").Dal = null,
    /// 与 `dal` 配套的**长连接**（不能每请求 `openSession`：实测单条 INSERT ~1.1s）。
    session: ?*@import("zcode").Session = null,
    /// 后台请求的**串行化锁**：共享长连接不可并发使用（`zcode.Session` 单线程语义）。
    /// 后台流量极低，用一把锁把「同一时刻只处理一个后台请求」钉死，
    /// 既能消除 `@memcpy arguments alias` 类并发崩溃，又不改变任何业务逻辑。
    /// 与后端内部的 `mutex` 是两把锁（后者只在单次 DB 操作内持有），不会嵌套死锁。
    ///
    /// ★ 必须是 `std.Io.Mutex`（而不是 `compat.Mutex` 那种自旋锁）：服务器跑在 zio
    ///   协程上，自旋锁在拿不到锁时会阻塞工作线程，持有方又在该线程上等 IO → 死锁
    ///   （2026-11-27 实测：40 并发后登录页一直不返回）。`std.Io.Mutex` 会把协程挂起。
    session_mutex: std.Io.Mutex = .init,
    /// 项目自定义设置项（由门面 `Builder.extraSettings` 注入；站点设置页会额外渲染这些字段）
    extra_settings: []const @import("../../../src/deps.zig").backend.SettingsEntry = &.{},
    /// 成员域三表的**表名映射**（`User` / `Role` / `Menu`）。默认与 C# `Member.xml` 一致；
    /// 业务想用自己命名的表（如 `SysUser`）就 `setTables`，不必改框架源码。
    /// 详见 `src/membership_tables.zig`（为何只开放这三张、换表时列名仍要兼容）。
    tables: @import("../../../src/membership_tables.zig").Tables = .{},
    /// **业务应用**的版本号（后台底部展示用）。
    ///
    /// 不填时回退到本库的 `version.VERSION`（`0.1.0` 之类）—— 那只是**框架库**的版本，
    /// 运维看到的「这个站是哪个版本」应当是**应用自己的**版本，故业务项目启动时用
    /// [`setAppVersion`] 覆盖它（例：`ui.admin().setAppVersion(opts.version)`）。
    app_version: ?[]const u8 = null,
    /// 实例启动记录文件（`Instance.toml`）路径；`null` = 没配，仪表盘就不显示安装时间/启动次数。
    /// 应用启动时调 [`setInstancePath`] 传入（由应用自己决定放哪：一般与配置文件同目录）。
    instance_path: ?[]const u8 = null,
    /// 未命中区域名时的兜底处理器（可选）：站点注入自己的 404 页，避免访客看到 JSON。
    not_found: ?zzig.web.Handler = null,
    /// 应用静态资源服务（`mount` 时注入）：`/{area}` 动态单段路由会匹配所有单段路径，
    /// 非区域名请求先尝试下发 `wwwroot/` 根级真实文件（如 `WW_verify_*.txt` / `favicon.ico`），
    /// 未命中再走站点 404 —— 否则根目录静态文件永远被区域路由吃掉。
    static_files: ?*zzig.web.StaticFiles = null,
    /// 已挂载的控制器（生命周期由本对象持有）
    controllers: std.ArrayList(*controller_mod.Controller) = .empty,
    /// 退役的旧快照（读线程可能还在用，延迟到 `deinit` 释放）
    retired_states: std.ArrayList(*AreaState) = .empty,
    /// 菜单树缓存（`menuGroups`）：每个后台页都要菜单，而菜单改动极少。
    ///
    /// 键 = `(area_prefix, culture_id, 内容版本)`；值存在独立的 `ArenaAllocator` 里
    /// （整棵树只读，命中时**零分配**直接返回）。版本来自 `cache_version.current()`：
    /// 菜单表写入（`menu_db.seedFromRegistry` / `MenuController.save|delete`）与
    /// 语言包刷新（`clearLangPairsLocked`）都会 `bump()` → 下个请求自然重建。
    menu_cache: std.ArrayListUnmanaged(MenuCacheEntry) = .empty,
    /// 已失效但可能仍被并发请求引用的旧缓存 arena（延迟释放，上限 16 份）
    menu_cache_retired: std.ArrayListUnmanaged(*std.heap.ArenaAllocator) = .empty,
    /// 站点设置保存成功后的回调（业务侧用来把库值回写配置文件、刷缓存等）。
    ///
    /// 为什么放在这里：`ConfigController` 只负责「校验 → 写库」，
    /// 「库值如何落到业务配置文件」是业务知识（文件名/格式/热加载），库不该写死。
    settings_saved_ctx: ?*anyopaque = null,
    settings_saved_hook: ?*const fn (ctx: ?*anyopaque, arena: std.mem.Allocator) void = null,
    /// WAF 实例（可选；门面 `build()` 装配时注入）。
    ///
    /// 「搜索引擎 / AI 抓取」是**配置项**，就该在设置页改，而不是塞在体检页里；
    /// 设置页控制器靠它读写 `Config/Waf.toml`（`Waf.applyConfig` = 落盘 + 立即生效）。
    waf: ?*@import("pek_zwaf").Waf = null,
    /// 站点信息按语言分 Tab 的数据源（项目侧用 `entities` 实现，库不碰业务表）
    language_tabs_ctx: ?*anyopaque = null,
    language_tabs_hook: ?*const fn (ctx: ?*anyopaque, arena: std.mem.Allocator) zzig.web.Value = null,
    /// 保存多语言 Tab 字段的钩子
    save_language_rows_ctx: ?*anyopaque = null,
    save_language_rows_hook: ?*const fn (ctx: ?*anyopaque, arena: std.mem.Allocator, form: []const router.Param) void = null,

    /// 注册「站点设置保存成功」回调（幂等：后注册的覆盖先注册的）。
    pub fn onSettingsSaved(
        self: *AdminArea,
        ctx: ?*anyopaque,
        hook: *const fn (ctx: ?*anyopaque, arena: std.mem.Allocator) void,
    ) void {
        self.settings_saved_ctx = ctx;
        self.settings_saved_hook = hook;
    }

    /// 站点设置保存成功后的统一入口（控制器调用；无钩子时什么都不做）。
    pub fn notifySettingsSaved(self: *AdminArea, arena: std.mem.Allocator) void {
        const hook = self.settings_saved_hook orelse return;
        hook(self.settings_saved_ctx, arena);
    }

    /// 站点信息「按语言分 Tab」的**数据源钩子**（项目侧用 `entities` 实现；库不碰业务表）。
    ///
    /// 为什么用钩子：`SiteInfoLan` 属项目表，库的 `ConfigController` 只负责 UI，
    /// 直接 `dal.table("SiteInfoLan")` 会把业务表知识塞进库（用户 2026-11-23 指出「表数据和控制器混在一个文件」）。
    /// 项目在装配时 `ui.admin_area.onLanguageTabs(&store, store.languageTabsValue);` 即可。
    pub fn onLanguageTabs(
        self: *AdminArea,
        ctx: ?*anyopaque,
        hook: *const fn (ctx: ?*anyopaque, arena: std.mem.Allocator) zzig.web.Value,
    ) void {
        self.language_tabs_ctx = ctx;
        self.language_tabs_hook = hook;
    }

    /// 站点信息 Tab 数据（`[{id,name,langCode,siteName,seoTitle,...}]`）；未注册钩子返回空列表。
    pub fn languageTabs(self: *const AdminArea, arena: std.mem.Allocator) zzig.web.Value {
        const hook = self.language_tabs_hook orelse return .{ .list = &.{} };
        return hook(self.language_tabs_ctx, arena);
    }

    /// 保存**多语言 Tab 字段**（`{langId}.SiteName` 这类表单名）的钩子。
    pub fn onSaveLanguageRows(
        self: *AdminArea,
        ctx: ?*anyopaque,
        hook: *const fn (ctx: ?*anyopaque, arena: std.mem.Allocator, form: []const router.Param) void,
    ) void {
        self.save_language_rows_ctx = ctx;
        self.save_language_rows_hook = hook;
    }

    /// 通知项目侧保存多语言 Tab 字段（无钩子时忽略）。
    pub fn notifySaveLanguageRows(self: *AdminArea, arena: std.mem.Allocator, form: []const router.Param) void {
        const hook = self.save_language_rows_hook orelse return;
        hook(self.save_language_rows_ctx, arena, form);
    }

    /// 指定数据源与视图根（默认区域 `Admin`，首页 `/{area}/home/index`）。
    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        admin_backend: backend_mod.AdminBackend,
        views: *views_mod.Views,
    ) !*AdminArea {
        const self = try allocator.create(AdminArea);
        errdefer allocator.destroy(self);

        const default_area = try allocator.dupe(u8, area_mod.DEFAULT_AREA);
        errdefer allocator.free(default_area);
        const home = try homeRoute(allocator, default_area);
        errdefer allocator.free(home);
        const prefix = try allocator.dupe(u8, "/upload");
        errdefer allocator.free(prefix);

        const state = try allocator.create(AreaState);
        errdefer allocator.destroy(state);
        state.* = .{ .area = default_area, .home = home };

        self.* = .{
            .allocator = allocator,
            .io = io,
            .backend = admin_backend,
            .views = views,
            .state = .init(state),
            .upload_prefix = prefix,
        };
        return self;
    }

    /// 释放控制器与自有字符串。
    pub fn deinit(self: *AdminArea) void {
        for (self.menu_cache.items) |entry| {
            entry.arena.deinit();
            self.allocator.destroy(entry.arena);
        }
        self.menu_cache.deinit(self.allocator);
        for (self.menu_cache_retired.items) |arena| {
            arena.deinit();
            self.allocator.destroy(arena);
        }
        self.menu_cache_retired.deinit(self.allocator);
        for (self.controllers.items) |ctrl| {
            ctrl.deinit();
            self.allocator.destroy(ctrl);
        }
        self.controllers.deinit(self.allocator);
        for (self.retired_states.items) |state| {
            self.allocator.free(state.area);
            self.allocator.free(state.home);
            self.allocator.destroy(state);
        }
        self.retired_states.deinit(self.allocator);
        const current = self.state.load(.acquire);
        self.allocator.free(current.area);
        self.allocator.free(current.home);
        self.allocator.destroy(@constCast(current));
        if (self.auth) |auth| auth.deinit();
        self.allocator.free(self.upload_prefix);
        self.allocator.destroy(self);
    }

    /// 接管登录鉴权器（生命周期转归本对象；登出时一并释放）。
    pub fn setAuth(self: *AdminArea, auth: *auth_mod.Auth) void {
        if (self.auth) |existing| existing.deinit();
        self.auth = auth;
    }

    /// 注入登录防爆破守卫（不注入则不做失败计数）。
    pub fn setLoginGuard(self: *AdminArea, guard: *@import("../../../src/deps.zig").login_guard.Guard) void {
        self.login_guard = guard;
    }

    /// 注入验证码存储（不注入则不启用验证码）。
    pub fn setCaptcha(self: *AdminArea, store: *captcha_mod.Store) void {
        self.captcha = store;
    }

    /// 注入多语言仓储（不注入则后台文案为控制器硬编码文本）。
    pub fn setLanguages(self: *AdminArea, store: *@import("../../../src/deps.zig").language.Store) void {
        self.languages = store;
    }

    /// 注入菜单注册表（不注入则视图拿不到 `groups`）。
    pub fn setMenus(self: *AdminArea, registry: *@import("../../../src/deps.zig").menu.Registry) void {
        self.menus = registry;
    }

    /// 注入 `Menu` 表的连接：注入后菜单**以表为准**（后台「菜单管理」改完立刻生效）。
    ///
    /// 不注入（或表里没数据）时回退到内存注册表，所以库自测 / 未接 DB 的项目照常能跑。
    pub fn setMenuStore(self: *AdminArea, store: menu_db_mod.Store) void {
        self.menu_store = store;
    }

    /// 注入 Dal + 长连接（角色 / 管理员 / 菜单页用；`null` = 那几页只显示「数据库未启用」提示，不崩）。
    pub fn setDal(self: *AdminArea, dal: ?*@import("zcode").Dal, session: ?*@import("zcode").Session) void {
        self.dal = dal;
        self.session = session;
    }

    /// 换成业务自己的 `User` / `Role` / `Menu` 表名（默认与 C# `Member.xml` 一致）。
    ///
    /// ```zig
    /// // 项目 main.zig：Deps 建好之后
    /// deps.ui.admin_area.setTables(.{ .user = "SysUser", .role = "SysRole" });
    /// ```
    /// 约束见 `src/membership_tables.zig`：**列名仍要兼容**（登录、权限、数据范围都按列名读写）。
    pub fn setTables(self: *AdminArea, tables: @import("../../../src/membership_tables.zig").Tables) void {
        self.tables = tables;
    }

    /// 设置**业务应用**版本号（后台底部展示；不设则回退框架库版本）。
    ///
    /// ```zig
    /// ui.admin().setAppVersion(app_version);
    /// ```
    pub fn setAppVersion(self: *AdminArea, version: []const u8) void {
        self.app_version = version;
    }

    /// 设置实例启动记录文件路径（仪表盘的「安装时间 / 累计启动」读它）。
    ///
    /// 典型用法：应用启动时先 `sysinfo.recordStartup(alloc, io, path)` 落盘，再把这个路径交给后台。
    pub fn setInstancePath(self: *AdminArea, path: []const u8) void {
        self.instance_path = path;
    }

    /// 设置「区域名不匹配」时的兜底处理器（站点调它挂自己的页面 404）。
    pub fn setNotFoundHandler(self: *AdminArea, handler: zzig.web.Handler) void {
        self.not_found = handler;
    }

    /// 当前用户的后台界面语言：用户偏好 → 默认语言 → 0。
    ///
    /// **只管后台**：前台语言由站点自己的 Cookie 决定（两者互不影响）。
    pub fn languageIdFor(self: *const AdminArea, user_name: []const u8) i32 {
        const store = self.languages orelse return 0;
        const preferred = self.backend.languageId(user_name);
        if (preferred != 0) {
            for (store.all()) |row| {
                if (row.id == preferred) return preferred;
            }
        }
        return if (store.defaultLanguage()) |row| row.id else 0;
    }

    /// 后台语言下拉选项（右上角「语言」子菜单用）：`[{name, code, url}]`。
    pub fn languageOptions(self: *const AdminArea, arena: std.mem.Allocator, current_id: i32) !zzig.web.Value {
        const store = self.languages orelse return .{ .list = &.{} };
        const prefix = try area_mod.routePrefix(arena, self.areaName());
        const back = try std.fmt.allocPrint(arena, "{s}/home/index", .{prefix});

        var list: std.ArrayList(zzig.web.Value) = .empty;
        for (store.all()) |row| {
            if (!row.status) continue;
            var builder = zzig.web.ObjectBuilder.init(arena);
            try builder.int("id", row.id);
            try builder.str("name", row.name);
            try builder.str("displayName", row.display_name);
            try builder.str("code", row.code);
            try builder.str("url", try std.fmt.allocPrint(arena, "{s}/home/setlanguage?culture={s}&returnUrl={s}", .{ prefix, row.code, back }));
            try builder.boolean("current", row.id == current_id);
            try list.append(arena, builder.finish());
        }
        return .{ .list = try list.toOwnedSlice(arena) };
    }

    /// 当前用户应看到的菜单树（`groups[]`，已是该用户语言）。
    ///
    /// **优先读 `Menu` 表**（后台「菜单管理」改完刷新即生效）；表里没有菜单（或库未接 DB）时
    /// 回退内存注册表（代码 `addMenu` 注册的那份，等价 C# 的 `[DHMenu]` 扫描结果）。
    pub fn menuGroups(
        self: *const AdminArea,
        arena: std.mem.Allocator,
        user_name: []const u8,
    ) !zzig.web.Value {
        const registry = self.menus orelse return .{ .list = &.{} };
        const store = self.languages orelse return .{ .list = &.{} };
        const prefix = try area_mod.routePrefix(arena, self.areaName());
        const culture_id = self.languageIdFor(user_name);

        if (self.menu_store) |db| {
            // 缓存命中：零分配直接返回（菜单树改动极少，每页却都要）——
            // 2026-12-20 实测：缓存前 `groups` 段 139~144 µs（列索引优化后）。
            const me: *AdminArea = @constCast(self);
            const version = cache_version.current();
            if (me.menuCacheLookup(prefix, culture_id, version)) |cached| return cached;

            const arena_ptr = me.allocator.create(std.heap.ArenaAllocator) catch null;
            if (arena_ptr) |ap| {
                ap.* = std.heap.ArenaAllocator.init(me.allocator);
                const cache_arena = ap.allocator();
                const from_db = menu_db_mod.buildValue(db, cache_arena, prefix, store, culture_id) catch |err| blk: {
                    log.warn("从 Menu 表构建菜单失败，回退内存注册表：{s}", .{@errorName(err)});
                    break :blk null;
                };
                if (from_db) |groups| {
                    me.menuCacheStore(cache_arena, prefix, culture_id, version, ap, groups);
                    return groups;
                }
                // 表里没菜单（回退注册表）：不缓存，直接释放
                ap.deinit();
                me.allocator.destroy(ap);
            }
        }
        return registry.build(arena, prefix, store, culture_id);
    }

    fn menuCacheLookup(self: *AdminArea, prefix: []const u8, culture_id: i32, version: u64) ?zzig.web.Value {
        for (self.menu_cache.items) |entry| {
            if (entry.version != version) continue;
            if (entry.culture_id != culture_id) continue;
            if (!std.mem.eql(u8, entry.prefix, prefix)) continue;
            return entry.value;
        }
        return null;
    }

    fn menuCacheStore(
        self: *AdminArea,
        cache_arena: std.mem.Allocator,
        prefix: []const u8,
        culture_id: i32,
        version: u64,
        arena: *std.heap.ArenaAllocator,
        groups: zzig.web.Value,
    ) void {
        const owned_prefix = cache_arena.dupe(u8, prefix) catch {
            self.retireMenuArena(arena);
            return;
        };
        // 同 key 替换 + 过期版本淘汰
        var i: usize = self.menu_cache.items.len;
        while (i > 0) {
            i -= 1;
            const entry = self.menu_cache.items[i];
            const same_key = entry.culture_id == culture_id and std.mem.eql(u8, entry.prefix, owned_prefix);
            if (entry.version != version or same_key) {
                self.retireMenuArena(entry.arena);
                _ = self.menu_cache.orderedRemove(i);
            }
        }
        // 上限 8 条（超出淘汰最旧的）
        while (self.menu_cache.items.len >= 8) {
            const old = self.menu_cache.orderedRemove(0);
            self.retireMenuArena(old.arena);
        }
        self.menu_cache.append(self.allocator, .{
            .prefix = owned_prefix,
            .culture_id = culture_id,
            .version = version,
            .arena = arena,
            .value = groups,
        }) catch {
            self.retireMenuArena(arena);
        };
    }

    /// 旧缓存 arena 延迟释放：并发请求的并发读可能还在用它（后台已串行化，但不多花钱买保险）。
    fn retireMenuArena(self: *AdminArea, arena: *std.heap.ArenaAllocator) void {
        if (self.menu_cache_retired.items.len >= 16) {
            const old = self.menu_cache_retired.orderedRemove(0);
            old.deinit();
            self.allocator.destroy(old);
        }
        self.menu_cache_retired.append(self.allocator, arena) catch {
            arena.deinit();
            self.allocator.destroy(arena);
        };
    }

    /// 登录页路径（`/{area}/login/index`）。
    pub fn loginPath(self: *const AdminArea, allocator: std.mem.Allocator) ![]u8 {
        const prefix = try area_mod.routePrefix(allocator, self.areaName());
        defer allocator.free(prefix);
        return std.fmt.allocPrint(allocator, "{s}/login/index", .{prefix});
    }

    /// 更换区域名（`Biz` / `biz` 等价；非法字符直接报错）。首页路由随区域名重算。
    ///
    /// 路由是动态段 `/{area}/...`，换名后旧地址立即 404；旧快照延迟到 `deinit` 释放，
    /// 读线程（`areaName` / `homePath`）无锁且不会读到悬垂切片。
    pub fn setAreaName(self: *AdminArea, name: []const u8) !void {
        const normalized = try area_mod.normalize(self.allocator, name);
        errdefer self.allocator.free(normalized);
        const home = try homeRoute(self.allocator, normalized);
        errdefer self.allocator.free(home);

        const next = try self.allocator.create(AreaState);
        errdefer self.allocator.destroy(next);
        next.* = .{ .area = normalized, .home = home };

        const old = self.state.swap(next, .acq_rel);
        self.retired_states.append(self.allocator, @constCast(old)) catch {};

        // 内置视图不落盘：换名后把内置源按新区域名重新注册即可立即生效
        // （渲染候选里仍保留 `Admin` 回退，所以注册成哪个名字都不会丢视图）。
        views_mod.registerDefaults(&self.views.renderer, normalized) catch |err| blk: {
            log.warn(
                "区域 {s} 内置视图注册失败（{s}）：该区域首个请求可能回退到 Admin 视图",
                .{ normalized, @errorName(err) },
            );
            break :blk {};
        };
        // 顺手清掉老版本落到该区域目录的副本（只删带生成标记的，用户改过的保留）
        _ = views_mod.cleanupGeneratedCopies(
            self.allocator,
            self.io,
            self.views.root,
            self.views.areas_root,
            normalized,
        );
    }

    /// 覆盖登录成功后的落地页（默认 `/{area}/home/index`）。
    pub fn setHome(self: *AdminArea, home: []const u8) !void {
        const current = self.state.load(.acquire);
        const area_copy = try self.allocator.dupe(u8, current.area);
        errdefer self.allocator.free(area_copy);
        const home_copy = try self.allocator.dupe(u8, home);
        errdefer self.allocator.free(home_copy);

        const next = try self.allocator.create(AreaState);
        errdefer self.allocator.destroy(next);
        next.* = .{ .area = area_copy, .home = home_copy };

        const old = self.state.swap(next, .acq_rel);
        self.retired_states.append(self.allocator, @constCast(old)) catch {};
    }

    /// 上传 URL 前缀（首页展示用；与 `Builder.uploadPath` 保持一致）。
    pub fn setUploadPrefix(self: *AdminArea, prefix: []const u8) !void {
        const trimmed = std.mem.trim(u8, prefix, " \t");
        const without_tail = std.mem.trimEnd(u8, trimmed, "/");
        const normalized = if (without_tail.len == 0)
            try self.allocator.alloc(u8, 0)
        else if (without_tail[0] == '/')
            try self.allocator.dupe(u8, without_tail)
        else
            try std.fmt.allocPrint(self.allocator, "/{s}", .{without_tail});
        self.allocator.free(self.upload_prefix);
        self.upload_prefix = normalized;
    }

    /// 区域名（Pascal，如 `Biz`）。
    pub fn areaName(self: *const AdminArea) []const u8 {
        return self.state.load(.acquire).area;
    }

    /// 路由前缀（小写，如 `/biz`）。
    pub fn routePrefix(self: *const AdminArea, allocator: std.mem.Allocator) ![]u8 {
        return area_mod.routePrefix(allocator, self.areaName());
    }

    /// 登录成功后的落地页。
    pub fn homePath(self: *const AdminArea) []const u8 {
        return self.state.load(.acquire).home;
    }

    /// 挂载 Area 的全部控制器（一控制器一个文件，与 C# 目录结构一致）。
    ///
    /// | 路由 | 控制器 |
    /// |---|---|
    /// | `GET /{area}/home/index` | [`home_controller.HomeController`] |
    /// | `GET /{area}/config/index`、`POST /{area}/config/updatebase` | [`config_controller.ConfigController`] |
    /// | `GET /{area}/login/index`、`POST /{area}/login/login` | [`login_controller.LoginController`] |
    /// | `POST|GET /{area}/login/logout`、`GET /{area}/login/status` | [`login_controller.LoginController`] |
    pub fn mount(self: *AdminArea, app: *zzig.web.App) !void {
        // 动态段 `{area}`：区域名可在运行期改（配合配置热加载），旧地址由 `guarded` 拦截为 404
        const segment = "{area}";
        // 记住应用静态资源：`/{area}` 单段兜底前先尝试 `wwwroot` 根级文件（见 areaRootCall）
        self.static_files = &app.statics;

        // 鉴权中间件先于控制器生效：解析 Cookie / Bearer 写入链路状态（`auth.uid` / `user`）
        if (self.auth) |auth| try app.useMiddleware(auth.middleware());

        // 区域根：`/{area}` 与 `/{area}/` 直接 302 到后台首页（C# 同样行为；否则用户手输 `/admin/` 会看到 404）
        try app.router.any("/{area}", .{ .ctx = @ptrCast(self), .call = areaRootCall });
        try app.router.any("/{area}/", .{ .ctx = @ptrCast(self), .call = areaRootCall });

        // 验证码图片（URL 对齐 C# `DHSetting.CaptChaUrl = "/CaptCha/GetCheckCode"`）：返回 SVG + 下发 id Cookie
        if (self.captcha != null) {
            try app.router.any("/CaptCha/GetCheckCode", .{ .ctx = @ptrCast(self), .call = captchaImageCall });
        }

        {
            const prefix = try std.fmt.allocPrint(self.allocator, "{s}/home", .{segment});
            defer self.allocator.free(prefix);
            const ctrl = try self.newController(prefix);
            try ctrl.mapWithContext("GET", "index", @ptrCast(self), guarded(home_controller.HomeController.index));
            // 框架内欢迎页（C# `Main/Index` 的位置）
            try ctrl.mapWithContext("GET", "dashboard", @ptrCast(self), guarded(home_controller.HomeController.dashboard));
            // 右上角「清除缓存」（C# `Home/ClearCache`）
            try ctrl.mapWithContext("GET", "clearcache", @ptrCast(self), guarded(home_controller.HomeController.clearCache));
            // 右上角「语言」切换（只改当前用户的后台语言，与前台语言隔离）
            try ctrl.mapWithContext("GET", "setlanguage", @ptrCast(self), guarded(home_controller.HomeController.setLanguage));
            try ctrl.mapWithContext("GET", "modifypw", @ptrCast(self), guarded(home_controller.HomeController.modifyPw));
            try ctrl.mapWithContext("POST", "modifypwsubmit", @ptrCast(self), guarded(home_controller.HomeController.modifyPwSubmit));
            try ctrl.mount(&app.router);
        }
        {
            const prefix = try std.fmt.allocPrint(self.allocator, "{s}/config", .{segment});
            defer self.allocator.free(prefix);
            const ctrl = try self.newController(prefix);
            try ctrl.mapWithContext("GET", "index", @ptrCast(self), guarded(config_controller.ConfigController.index));
            try ctrl.mapWithContext("POST", "updatebase", @ptrCast(self), guarded(config_controller.ConfigController.updateBase));
            // 抓取开关（配置项 → 设置页）：写回 `Config/Waf.toml` 并立即生效
            try ctrl.mapWithContext("POST", "savecrawl", @ptrCast(self), guarded(config_controller.ConfigController.saveCrawl));
            try ctrl.mount(&app.router);
        }
        {
            // 多语言（对齐 C# `Culture`）：列表 / 设默认 / 启停 / 新增
            const prefix = try std.fmt.allocPrint(self.allocator, "{s}/culture", .{segment});
            defer self.allocator.free(prefix);
            const ctrl = try self.newController(prefix);
            try ctrl.mapWithContext("GET", "index", @ptrCast(self), guarded(language_controllers.CultureController.index));
            try ctrl.mapWithContext("GET", "setdefault", @ptrCast(self), guarded(language_controllers.CultureController.setDefault));
            try ctrl.mapWithContext("GET", "togglestatus", @ptrCast(self), guarded(language_controllers.CultureController.toggleStatus));
            try ctrl.mapWithContext("POST", "add", @ptrCast(self), guarded(language_controllers.CultureController.add));
            try ctrl.mapWithContext("GET", "delete", @ptrCast(self), guarded(language_controllers.CultureController.delete));
            try ctrl.mapWithContext("GET", "addculture", @ptrCast(self), guarded(language_controllers.CultureController.addCulture));
            try ctrl.mapWithContext("GET", "editculture", @ptrCast(self), guarded(language_controllers.CultureController.editCulture));
            try ctrl.mapWithContext("POST", "saveculture", @ptrCast(self), guarded(language_controllers.CultureController.saveCulture));
            try ctrl.mount(&app.router);
        }
        {
            // 语言包（对齐 C# `Languages`）：按语言列出键值并保存
            const prefix = try std.fmt.allocPrint(self.allocator, "{s}/languages", .{segment});
            defer self.allocator.free(prefix);
            const ctrl = try self.newController(prefix);
            try ctrl.mapWithContext("GET", "index", @ptrCast(self), guarded(language_controllers.LanguagesController.index));
            try ctrl.mapWithContext("POST", "save", @ptrCast(self), guarded(language_controllers.LanguagesController.save));
            // 行内编辑保存（对齐 C# `EditLanValue`）：返回 JSON
            try ctrl.mapWithContext("POST", "editlanvalue", @ptrCast(self), guarded(language_controllers.LanguagesController.editLanValueCall));
            // 导出 / 导入（对齐 C# `Export` / `Import`）：CSV，导入正文是纯文本
            try ctrl.mapWithContext("GET", "export", @ptrCast(self), guarded(language_controllers.LanguagesController.exportResourcesCall));
            try ctrl.mapWithContext("POST", "import", @ptrCast(self), guarded(language_controllers.LanguagesController.importResourcesCall));
            try ctrl.mapWithContext("GET", "delete", @ptrCast(self), guarded(language_controllers.LanguagesController.deleteResourceCall));
            try ctrl.mapWithContext("GET", "addlanguages", @ptrCast(self), guarded(language_controllers.LanguagesController.addLanguagesCall));
            try ctrl.mapWithContext("GET", "editlanguages", @ptrCast(self), guarded(language_controllers.LanguagesController.editLanguagesCall));
            try ctrl.mapWithContext("POST", "savelanguages", @ptrCast(self), guarded(language_controllers.LanguagesController.saveLanguagesCall));
            try ctrl.mount(&app.router);
        }
        {
            // 角色权限管理（对齐 C# `RoleController`）：列表 / 新增 / 编辑 / 删除
            const prefix = try std.fmt.allocPrint(self.allocator, "{s}/role", .{segment});
            defer self.allocator.free(prefix);
            const ctrl = try self.newController(prefix);
            try ctrl.mapWithContext("GET", "index", @ptrCast(self), guarded(role_controller.RoleController.index));
            try ctrl.mapWithContext("GET", "edit", @ptrCast(self), guarded(role_controller.RoleController.edit));
            try ctrl.mapWithContext("POST", "save", @ptrCast(self), guarded(role_controller.RoleController.save));
            try ctrl.mapWithContext("GET", "delete", @ptrCast(self), guarded(role_controller.RoleController.delete));
            try ctrl.mount(&app.router);
        }
        {
            // 菜单管理（对齐 C# `MenuController`）：列表 / 新增 / 编辑 / 删除
            const prefix = try std.fmt.allocPrint(self.allocator, "{s}/menu", .{segment});
            defer self.allocator.free(prefix);
            const ctrl = try self.newController(prefix);
            try ctrl.mapWithContext("GET", "index", @ptrCast(self), guarded(menu_controller.MenuController.index));
            try ctrl.mapWithContext("GET", "edit", @ptrCast(self), guarded(menu_controller.MenuController.edit));
            try ctrl.mapWithContext("POST", "save", @ptrCast(self), guarded(menu_controller.MenuController.save));
            try ctrl.mapWithContext("GET", "delete", @ptrCast(self), guarded(menu_controller.MenuController.delete));
            try ctrl.mount(&app.router);
        }
        {
            // 管理员管理（对齐 C# `AdminUserController`）：只列后台账号，口令走 password.hash
            const prefix = try std.fmt.allocPrint(self.allocator, "{s}/adminuser", .{segment});
            defer self.allocator.free(prefix);
            const ctrl = try self.newController(prefix);
            try ctrl.mapWithContext("GET", "index", @ptrCast(self), guarded(adminuser_controller.AdminUserController.index));
            try ctrl.mapWithContext("GET", "edit", @ptrCast(self), guarded(adminuser_controller.AdminUserController.edit));
            try ctrl.mapWithContext("POST", "save", @ptrCast(self), guarded(adminuser_controller.AdminUserController.save));
            try ctrl.mapWithContext("GET", "delete", @ptrCast(self), guarded(adminuser_controller.AdminUserController.delete));
            try ctrl.mount(&app.router);
        }
        {
            const prefix = try std.fmt.allocPrint(self.allocator, "{s}/login", .{segment});
            defer self.allocator.free(prefix);
            const ctrl = try self.newController(prefix);
            try ctrl.mapWithContext("GET", "index", @ptrCast(self), guarded(login_controller.LoginController.index));
            try ctrl.mapWithContext("POST", "login", @ptrCast(self), guarded(login_controller.LoginController.login));
            // 登出同时开 POST（表单/接口）与 GET（页面上的退出链接）
            try ctrl.mapWithContext("POST", "logout", @ptrCast(self), guarded(login_controller.LoginController.logout));
            try ctrl.mapWithContext("GET", "logout", @ptrCast(self), guarded(login_controller.LoginController.logout));
            try ctrl.mapWithContext("GET", "status", @ptrCast(self), guarded(login_controller.LoginController.status));
            try ctrl.mount(&app.router);
        }

        // 控制器自带的菜单声明（`pub const menu: menu.MenuDecl = .{...}`）→ 自动注册。
        // 对齐 C# 扫描控制器上的 `[DHMenu(...)]`：菜单写在控制器文件里，不得到 main.zig 里集中维护。
        try self.registerControllerMenus(&.{
            home_controller.HomeController.menu,
            config_controller.ConfigController.menu,
            language_controllers.CultureController.menu,
            language_controllers.LanguagesController.menu,
            role_controller.RoleController.menu,
            menu_controller.MenuController.menu,
            adminuser_controller.AdminUserController.menu,
        });
    }

    /// 把控制器声明的菜单写进注册表（**同名 upsert**，重复调用无副作用），并同步落库。
    fn registerControllerMenus(self: *AdminArea, decls: []const menu_mod.Item) !void {
        const registry = self.menus orelse return;
        for (decls) |decl| {
            registry.addItem(decl) catch |err| {
                log.warn("注册控制器菜单失败（{s}）：{s}", .{ decl.name, @errorName(err) });
                continue;
            };
            if (self.menu_store) |st| {
                _ = menu_db_mod.seedFromRegistry(st, self.allocator, &.{}, &.{decl}) catch 0;
            }
        }
    }

    /// 区域段校验（大小写不敏感）：`/biz/...` 只在该区域当前为 `Biz` 时生效。
    pub fn areaMatches(c: *router.Ctx, area: []const u8) bool {
        const segment = c.param("area") orelse return false;
        return std.ascii.eqlIgnoreCase(segment, area);
    }

    /// RBAC 判定：当前登录用户能否访问这个请求对应的页面。
    ///
    /// 规则（简化 RBAC，不比 C# 复杂但**真实生效**）：
    /// - 管理员（`isAdmin`）→ 全放行；
    /// - 没接数据库 / 取不到用户 → 放行（不因基建缺失把后台锁死）；
    /// - `home`、`login` 恒放行（框架页 / 登出 / 改密 / 切语言不该被菜单权限卡住）；
    /// - 其余按「用户 → `User.RoleID` → `Role.Permission`」判定：权限串是逗号分隔的**菜单键**，
    ///   命中当前路径的控制器段（`/{area}/role/index` → `role`）即放行。
    pub fn canAccess(self: *AdminArea, c: *router.Ctx) bool {
        if (c.stateValue(auth_mod.STATE_IS_ADMIN)) |flag| {
            if (std.mem.eql(u8, flag, "1")) return true;
        }
        const controller_segment = controllerSegment(c.req.path) orelse return true;
        if (std.mem.eql(u8, controller_segment, "home") or std.mem.eql(u8, controller_segment, "login")) return true;

        const user_name = currentUser(c);
        if (user_name.len == 0) return true; // 未登录由中间件负责跳登录页，这里不重复拦
        const permissions = self.permissionsOf(user_name) orelse return true; // 查不到 → 放行（避免锁死）

        var it = std.mem.splitScalar(u8, permissions, ',');
        while (it.next()) |raw| {
            const one = std.mem.trim(u8, raw, " \t\r\n");
            if (one.len == 0) continue;
            // `*` = 全部权限（超级管理员）
            if (std.mem.eql(u8, one, "*")) return true;
            // `role`（页面级）或 `role.edit`（动作级）都算「能进这个页面」
            const dot = std.mem.indexOfScalar(u8, one, '.') orelse one.len;
            if (std.ascii.eqlIgnoreCase(one[0..dot], controller_segment)) return true;
        }
        return false;
    }

    /// 动作级判定（**写操作必须过这一关**）：`role.save` 这类「控制器.动作」权限。
    ///
    /// 规则：
    /// - `*` → 全允许；
    /// - `{控制器}.{动作}` 命中 → 允许；
    /// - 只有页面级 `{控制器}` → 仅允许 `index`（查看），写操作一律拒（**权限要细，别默认放开**）。
    pub fn canAction(self: *AdminArea, c: *router.Ctx, controller: []const u8, action: []const u8) bool {
        if (c.stateValue(auth_mod.STATE_IS_ADMIN)) |flag| {
            if (std.mem.eql(u8, flag, "1")) return true;
        }
        const user_name = currentUser(c);
        if (user_name.len == 0) return true; // 未登录由中间件负责
        const permissions = self.permissionsOf(user_name) orelse return true; // 查不到 → 放行（避免锁死）
        return permissionAllows(permissions, controller, action);
    }

    /// 纯函数版（便于单测）：权限串是否允许 `controller.action`。
    pub fn permissionAllows(permissions: []const u8, controller: []const u8, action: []const u8) bool {
        var it = std.mem.splitScalar(u8, permissions, ',');
        while (it.next()) |raw| {
            const one = std.mem.trim(u8, raw, " \t\r\n");
            if (one.len == 0) continue;
            if (std.mem.eql(u8, one, "*")) return true;
            const dot = std.mem.indexOfScalar(u8, one, '.');
            if (dot) |d| {
                if (std.ascii.eqlIgnoreCase(one[0..d], controller) and
                    std.ascii.eqlIgnoreCase(one[d + 1 ..], action)) return true;
            } else {
                // 页面级条目 = 只能看
                if (std.ascii.eqlIgnoreCase(one, controller) and std.ascii.eqlIgnoreCase(action, "index")) return true;
            }
        }
        return false;
    }

    /// 从请求路径推断「动作名」（`/{area}/role/save` → `save`），供动作级 RBAC 使用。
    ///
    /// 这样不必在每个控制器调用点上手写动作名：写类别名（`updatebase` / `togglestatus` / `add` …）
    /// 统一归到 `save`，删除类归 `delete`，其余按末段；识别不出时 GET 视为「查看」。
    pub fn actionOfPath(path: []const u8) []const u8 {
        const seg = lastSegment(path);
        const saves = [_][]const u8{
            "save",    "update",     "updatebase", "add",          "create",   "submit",
            "adduser", "addculture", "setdefault", "togglestatus", "saverows",
        };
        for (saves) |s| {
            if (std.ascii.eqlIgnoreCase(seg, s)) return "save";
        }
        const deletes = [_][]const u8{ "delete", "remove", "del", "drop" };
        for (deletes) |s| {
            if (std.ascii.eqlIgnoreCase(seg, s)) return "delete";
        }
        const edits = [_][]const u8{ "edit", "modify", "updateform", "addform" };
        for (edits) |s| {
            if (std.ascii.eqlIgnoreCase(seg, s)) return "edit";
        }
        return "index";
    }

    /// 动作级校验（按请求路径推断动作）。`guarded` 已内置调用，业务控制器也可直接用。
    pub fn canAccessAction(self: *AdminArea, c: *router.Ctx) bool {
        const seg = controllerSegment(c.req.path) orelse return true;
        if (std.mem.eql(u8, seg, "home") or std.mem.eql(u8, seg, "login")) return true;
        return self.canAction(c, seg, actionOfPath(c.req.path));
    }

    /// 数据范围（对齐 XCode.Membership `Role.DataScope`），供**业务查询**加 where 用。
    ///
    /// `null` = 查不到用户/角色/未接库 → 调用方按「不过滤」处理（避免锁死）。
    /// 返回的 `dept_ids` 是 `Role.DataDepartmentIds`（自定义范围时的部门编号，逗号分隔）。
    pub fn dataScopeOf(self: *AdminArea, user_name: []const u8) ?DataScope {
        const dal = self.dal orelse return null;
        const s = self.session orelse return null;
        if (user_name.len == 0) return null;

        // User.RoleID → Role.DataScope / DataDepartmentIds
        const uref = dal.table(self.tables.user) catch return null;
        var uw = zcode.Where.init(s.gpa);
        defer uw.deinit();
        _ = uw.eq("Name", .{ .text = user_name }) catch return null;
        var uq = zcode.Query.init(s.gpa);
        defer uq.deinit();
        _ = uq.filterWhere(&uw);
        _ = uq.take(1);
        s.resetResults();
        const users = uref.queryRows(s, &uq) catch return null;
        if (users.len == 0) return null;
        const role_id = columnInt(users[0], "RoleID");

        const rref = dal.table(self.tables.role) catch return null;
        var rw = zcode.Where.init(s.gpa);
        defer rw.deinit();
        _ = rw.eq("ID", .{ .int = role_id }) catch return null;
        var rq = zcode.Query.init(s.gpa);
        defer rq.deinit();
        _ = rq.filterWhere(&rw);
        _ = rq.take(1);
        s.resetResults();
        const roles = rref.queryRows(s, &rq) catch return null;
        if (roles.len == 0) return null;

        // 超级管理员（权限串含 `*`）固定「全部数据」：角色上即便被误配了 DataScope / Ex4 也一概忽略。
        // 否则把超管的范围改成「仅本人」一次，全站业务列表就只剩自己那几条（2026-11-23 用户指出：
        // 「超级管理员应该是默认有全部的权限吧」——功能权限与数据权限都应该是全的）。
        return resolveScope(
            columnText(roles[0], "Permission"),
            columnInt(roles[0], "DataScope"),
            columnText(roles[0], "DataDepartmentIds"),
            columnText(roles[0], "Ex4"),
        );
    }

    /// 把角色行上的三列（`Permission` / `DataScope` / `DataDepartmentIds` / `Ex4`）折算成有效数据范围。
    ///
    /// **超管短路就在这里**：权限串含 `*` → 一律 `全部数据`、清空自定义部门与按资源覆盖。
    /// 抽成纯函数是为了能脱库单测（`dataScopeOf` 本身要查 User / Role 两张表）。
    pub fn resolveScope(permission: []const u8, data_scope: i32, dept_ids: []const u8, scope_map: []const u8) DataScope {
        if (hasAllPermission(permission)) return .{ .scope = DataScope.ALL, .dept_ids = "", .scope_map = "" };
        return .{ .scope = data_scope, .dept_ids = dept_ids, .scope_map = scope_map };
    }

    /// 权限串里是否有通配 `*`（= 超级管理员，拥有一切功能权限与数据权限）。
    pub fn hasAllPermission(permissions: []const u8) bool {
        var it = std.mem.splitScalar(u8, permissions, ',');
        while (it.next()) |raw| {
            const one = std.mem.trim(u8, raw, " \t\r\n");
            if (one.len == 0) continue;
            if (std.mem.eql(u8, one, "*")) return true;
        }
        return false;
    }

    /// **指定资源**的数据范围：优先取 `Role.Ex4` 里按资源的覆盖，没有就回落角色级 `DataScope`。
    ///
    /// 用法（业务列表）：
    /// ```zig
    /// const scope = ui.admin_area.dataScopeFor(user, "article") orelse DataScope{};
    /// // scope.effective("article") → 0..4，据此加 where
    /// ```
    pub fn dataScopeFor(self: *AdminArea, user_name: []const u8, resource: []const u8) ?DataScope {
        const base = self.dataScopeOf(user_name) orelse return null;
        var out = base;
        out.scope = base.effective(resource);
        return out;
    }

    /// 取用户的角色权限串（`Role.Permission`）；查不到返回 `null`（= 放行）。
    fn permissionsOf(self: *AdminArea, user_name: []const u8) ?[]const u8 {
        const dal = self.dal orelse return null;
        const s = self.session orelse return null;

        const users = dal.table(self.tables.user) catch return null;
        var wu = zcode_mod.Where.init(s.gpa);
        defer wu.deinit();
        _ = wu.eq("Name", .{ .text = user_name }) catch return null;
        var qu = zcode_mod.Query.init(s.gpa);
        defer qu.deinit();
        _ = qu.filterWhere(&wu);
        _ = qu.take(1);
        s.resetResults();
        const user_rows = users.queryRows(s, &qu) catch return null;
        if (user_rows.len == 0) return null;
        const role_id = rowInt(user_rows[0], "RoleID");
        if (role_id == 0) return "";

        const roles = dal.table(self.tables.role) catch return null;
        var wr = zcode_mod.Where.init(s.gpa);
        defer wr.deinit();
        _ = wr.eq("ID", .{ .int = role_id }) catch return null;
        var qr = zcode_mod.Query.init(s.gpa);
        defer qr.deinit();
        _ = qr.filterWhere(&wr);
        _ = qr.take(1);
        s.resetResults();
        const role_rows = roles.queryRows(s, &qr) catch return null;
        if (role_rows.len == 0) return "";
        return rowText(role_rows[0], "Permission");
    }

    /// 区域根（`/{area}` / `/{area}/`）→ 302 到 `/{area}/home/index`；区域不匹配则 404。
    fn areaRootCall(raw: ?*anyopaque, c: *router.Ctx) anyerror!zzig.web.Response {
        const self: *AdminArea = @ptrCast(@alignCast(raw orelse return router.Response.notFound()));
        const segment = c.param("area") orelse return router.Response.notFound();
        // 区域名不匹配 = 这只是个「没对上的单段路径」。
        // `/{area}` 路由会吃掉所有单段路径，如果这里直接回 `router.notFound()`（JSON），
        // 访客输错网址就只能看到一屏 `{"code":404}`。站点可以注入自己的 404 页处理器
        // （`setNotFoundHandler`）把页面请求交给前端渲染。
        if (!std.ascii.eqlIgnoreCase(segment, self.areaName())) {
            // 单段路径也可能是 `wwwroot/` 根级真实文件（域名校验 txt / favicon 等）：
            // 静态资源命中优先于「未知区域」的 404，否则这类文件永远打不开。
            if (self.static_files) |files| {
                if (try files.serveRequest(c.arena, c.req)) |response| return response;
            }
            if (self.not_found) |handler| return handler.call(handler.ctx, c);
            return router.Response.notFound();
        }
        const location = try std.fmt.allocPrint(c.arena, "/{s}/home/index", .{segment});
        return router.Response.redirectAlloc(c.arena, location);
    }

    /// 验证码 cookie 名（按区域区分，避免同域多实例串号）。
    pub fn captchaCookieName(self: *AdminArea, arena: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(arena, "{s}_captcha", .{self.areaName()});
    }

    /// `GET /CaptCha/GetCheckCode`：签发一份验证码，返回 SVG 并把 id 写进 HttpOnly Cookie。
    fn captchaImageCall(raw: ?*anyopaque, c: *router.Ctx) anyerror!zzig.web.Response {
        const self: *AdminArea = @ptrCast(@alignCast(raw orelse return router.Response.notFound()));
        const store = self.captcha orelse return router.Response.notFound();

        const now_ms = zzig.compat.milliTimestamp();
        const issue = try store.issue(c.arena, now_ms);
        const svg = try captcha_mod.renderSvg(c.arena, issue.code);

        const cookie_name = try self.captchaCookieName(c.arena);
        const cookie = try std.fmt.allocPrint(
            c.arena,
            "{s}={s}; Path=/; HttpOnly; SameSite=Lax; Max-Age={d}",
            .{ cookie_name, issue.id, store.opts.ttl_seconds },
        );

        const headers = try c.arena.alloc(std.http.Header, 2);
        headers[0] = .{ .name = "set-cookie", .value = cookie };
        headers[1] = .{ .name = "cache-control", .value = "no-store" };
        return .{
            .content_type = "image/svg+xml; charset=utf-8",
            .body = svg,
            .headers = headers,
        };
    }

    /// 给控制器动作包一层区域校验：区域不匹配直接 404（改区域名后旧地址立即失效）。
    fn guarded(
        comptime action: fn (?*anyopaque, *router.Ctx) anyerror!controller_mod.ActionResult,
    ) fn (?*anyopaque, *router.Ctx) anyerror!controller_mod.ActionResult {
        return struct {
            fn call(raw: ?*anyopaque, c: *router.Ctx) anyerror!controller_mod.ActionResult {
                // 后台页「计算」耗时的起点：守卫一进来就开始计时（含区域校验 / RBAC / 取数）
                markRequestStart(c);
                const self = castSelf(raw);
                // ★ 请求级串行化：共享长连接（`session`）不可并发使用 —— 控制器动作、
                //   菜单构建（`menuGroups`）都复用它，两个请求同时查表会互相 `resetResults`，
                //   实测 10 并发 `panic: @memcpy arguments alias`。后台流量低，串行化最稳。
                self.session_mutex.lockUncancelable(self.io);
                defer self.session_mutex.unlock(self.io);
                // 标记本次请求已持锁：`renderView` 见到就不再重复加锁（否则自死锁）
                c.setState(SESSION_LOCK_STATE, "1") catch {};
                if (!areaMatches(c, self.areaName())) return .{ .response = router.Response.notFound() };
                // RBAC：管理员放行；其他人按「角色权限串」校验当前页面
                if (!self.canAccess(c)) return .{ .response = forbiddenPage() };
                // 动作级 RBAC：`role.save` / `article.delete` 这类写权限
                if (!self.canAccessAction(c)) return .{ .response = forbiddenPage() };
                return action(raw, c);
            }
        }.call;
    }

    fn newController(self: *AdminArea, prefix: []const u8) !*controller_mod.Controller {
        const ctrl = try self.allocator.create(controller_mod.Controller);
        errdefer self.allocator.destroy(ctrl);
        ctrl.* = try controller_mod.Controller.init(self.allocator, self.io, prefix);
        try self.controllers.append(self.allocator, ctrl);
        return ctrl;
    }
};

// ————— 控制器共用的小工具 —————

/// 控制器动作的上下文指针 → `*AdminArea`。
pub fn castSelf(raw: ?*anyopaque) *AdminArea {
    return @ptrCast(@alignCast(raw orelse @panic("AdminArea：缺少控制器上下文")));
}

/// 当前登录用户（由宿主鉴权中间件写入 `Ctx.setState("user", ...)`）。
pub fn currentUser(c: *router.Ctx) []const u8 {
    return c.stateValue("user") orelse "";
}

/// 渲染 Area 视图；失败返回 JSON 500（含具体路径，便于定位）。
pub fn renderView(
    self: *AdminArea,
    c: *router.Ctx,
    controller: []const u8,
    view: []const u8,
    model: zzig.web.Value,
) !ActionResult {
    // 业务项目自己的控制器（不在 `guarded` 后面）也会调这里渲染：菜单要读共享长连接，
    // 所以没持锁时在这里补一把（已持锁的库内页面靠 `SESSION_LOCK_STATE` 跳过，避免死锁）。
    const already_locked = c.stateValue(SESSION_LOCK_STATE) != null;
    if (!already_locked) self.session_mutex.lockUncancelable(self.io);
    defer if (!already_locked) self.session_mutex.unlock(self.io);

    // 页面底部「服务端耗时」：分**三段**量，三段在**同一请求内严格串行、首尾相接，不存在并行**。
    //
    //   ── 总计 = 计算 + 渲染 ──
    //   计算：控制器入口（`guarded` / `markRequestStart`）→ 模板开始渲染前，
    //         含守卫鉴权（RBAC）、读库取数、模型装配、语言包与构建信息注入、等会话锁的时间；
    //   渲染：`views.render` 纯模板渲染（不取数、不装配）；
    //   总计：控制器入口 → HTML 生成完毕。
    //
    // 为什么不把「总计」直接省略成「两者相加」：相加是**推导值**，单独量出来才能发现
    // 「两个分项都对、但总耗时明显更大」的隐性开销（例如锁等待跨到两段之外）。
    //
    // ★ HTTP 报文解析与响应写回不在这三段里（那部分在框架层）。要全链路耗时需框架打点，
    //   这里刻意不为此侵入框架：后台关心的是「控制器慢」还是「模板慢」。
    //
    // ★ 2026-12-09 改**微秒**精度 —— 毫秒精度下登录页这种简单页永远是「计算 0 ms · 渲染 1 ms」，
    //   看起来像没测（用户质疑过）。现在 <1ms 显示 µs，≥1ms 显示一位小数的 ms。
    //
    // ★ 2026-12-09 二次修正：`withLanguage` / `withBuildInfo` 原本在 `render_started` **之后**，
    //   于是「语言包装配」（后台页主要开销之一，`buildLangObject`）被算进了「渲染」——
    //   用户问「渲染为什么这么久」时会指错方向。现在它们属于计算段，渲染段只剩模板本身。
    // 与用户语言相关的装配统一放这里：所有后台页面的 `@Model.lang.*` 都能用
    const localized = withLanguage(self, c.arena, currentUser(c), model) catch model;
    // 构建信息（程序版本 / Zig 版本）无条件注入：后台底部要展示，且与是否启用多语言无关
    const decorated = withBuildInfo(self, c.arena, localized) catch localized;
    const render_started = nowMicros();
    return switch (self.views.render(c.arena, self.areaName(), controller, view, decorated)) {
        .html => |html| blk: {
            const finished = nowMicros();
            // 起点必须真实属于本次请求：>0、不晚于渲染开始、且不超过 60 秒。
            // 否则（业务控制器没打点）宁可不报，也不要报一个假的「计算 N 毫秒」。
            const started_us = requestStartUs(c);
            const total_raw = finished - started_us;
            const valid = started_us > 0 and total_raw >= 0 and total_raw <= 60_000_000;
            const total_us: i64 = if (valid) total_raw else -1;
            const calc_us: i64 = if (valid) render_started - started_us else -1;
            const render_us: i64 = @max(finished - render_started, 0);
            break :blk .{ .response = adminHtml(c.arena, try injectTimings(c.arena, html, total_us, calc_us, render_us)) };
        },
        .fail => |message| blk: {
            log.err("{s}", .{message});
            const envelope = try controller_mod.jsonResult(c.arena, 500, message, null);
            break :blk .{ .response = envelope };
        },
    };
}

/// 后台页统一加 `Cache-Control: no-store`。
///
/// 2026-11-23 踩过：后台页原来**没有任何缓存头**，浏览器（尤其是 iframe 里的
/// `/{area}/home/index` 框架）会拿启发式缓存，服务端数据已经变了却仍显示旧列表 ——
/// 用户看到「语言包的键怎么还是没有变」，实际接口返回的已经是新内容。
/// 后台页是**按登录用户与实时数据渲染**的，正确语义就是「永不缓存」。
fn adminHtml(arena: std.mem.Allocator, html: []const u8) router.Response {
    const headers = arena.alloc(std.http.Header, 1) catch return router.Response.html(html);
    headers[0] = .{ .name = "cache-control", .value = "no-store, max-age=0" };
    var resp = router.Response.html(html);
    resp.headers = headers;
    return resp;
}

/// 当前时刻（微秒）。Zig 0.17 把 `std.time.*Timestamp` 都移除了，统一走 zzig 的兼容层。
fn nowMicros() i64 {
    return @intCast(@divTrunc(zzig.compat.nanoTimestamp(), 1_000));
}

/// 本次请求的起点存放在**请求级** `ctx.state`（键见 [`STATE_REQ_START`]）。
///
/// ★ 2026-12-09 踩过：原来用 threadlocal 存，实测 dashbord 页恒显示「总计 — · 计算 —」。
/// 原因：zio 的协程在 `await`（数据库/文件 IO）后**可能换到另一个工作线程继续执行**，
/// threadlocal 不跟着走 → `renderView` 读到的是新线程上的 0。改用请求级 state 后稳定。
const STATE_REQ_START = "admin_req_start_us";

/// **业务控制器请务必在守卫第一行调用它**（与库内 `guarded` 同口径）。
///
/// 2026-12-09 踩过：项目自己的控制器（`Areas/{Area}/Controllers/*`）有一套本地 `guard`，
/// 不走库的 `guarded` → 没打点，页面底部只能显示「—」。
pub fn markRequestStart(c: *router.Ctx) void {
    const text = std.fmt.allocPrint(c.arena, "{d}", .{nowMicros()}) catch return;
    c.setState(STATE_REQ_START, text) catch {};
}

/// 业务控制器（项目自己的 `Areas/{Area}/Controllers/*.zig`）用的页面守卫 —— **与库内 `guarded` 同口径**。
///
/// 库内 `guarded` 绑定库自己的控制器（参数是 `*AdminArea`、返回 `ActionResult`）；
/// 项目控制器是独立结构（`ArticleController` / `CategoryController` …），
/// 所以用 comptime 参数接「控制器类型 + 怎么从它拿 `*AdminArea` + 动作函数」。
///
/// 做的事（对应库内 `guarded`）：
/// 1. `markRequestStart`：页面底部「总计/计算/渲染」的计时起点；
/// 2. 区域名校验：改区域名后旧地址立即 404；
/// 3. **请求级串行锁 `session_mutex`**：共享长连接 `zcode.Session` 单线程语义，
///    两个请求同时查表会互相 `resetResults`；
/// 4. 未登录 → 302 到登录页（带 `returnUrl`）；
/// 5. `with_rbac = true` 时校页面级 + 动作级权限（`canAccess` / `canAccessAction`）。
///
/// `with_rbac` 做成开关的原因：项目现有控制器没有 RBAC，一旦打开，
/// `Role.Permission` 为空串的非超管账号会被 403（空权限 = 无权限）；
/// 要先确认/补齐角色权限再开。
///
/// 用法（项目侧）：
/// ```zig
/// fn guard(comptime action: fn (*ArticleController, *router.Ctx) anyerror!Response) fn (?*anyopaque, *router.Ctx) anyerror!Response {
///     return admin_area.pageGuard(ArticleController, adminOf, action, false);
/// }
/// fn adminOf(controller: *ArticleController) *admin_area.AdminArea { return controller.ui.admin(); }
/// ```
pub fn pageGuard(
    comptime Ctl: type,
    comptime adminOf: fn (*Ctl) *AdminArea,
    comptime action: fn (*Ctl, *router.Ctx) anyerror!zzig.web.Response,
    comptime with_rbac: bool,
) fn (?*anyopaque, *router.Ctx) anyerror!zzig.web.Response {
    return struct {
        // comptime 参数需要在这里显式引用一次，否则报 `unused function parameter`
        const act = action;
        const rbac = with_rbac;
        const admin_of = adminOf;

        fn call(raw: ?*anyopaque, c: *router.Ctx) anyerror!zzig.web.Response {
            markRequestStart(c);
            const controller: *Ctl = @ptrCast(@alignCast(raw orelse return error.MissingContext));
            const area = admin_of(controller);
            if (!AdminArea.areaMatches(c, area.areaName())) return zzig.web.Response.notFound();

            // 请求级串行化（与库内 `guarded` 一致）：先拿锁再校验（RBAC 也要查库）
            area.session_mutex.lockUncancelable(area.io);
            defer area.session_mutex.unlock(area.io);
            // 标记已持锁：`renderView` 见到就不再重复加锁（否则自死锁）
            c.setState(SESSION_LOCK_STATE, "1") catch {};

            if (currentUser(c).len == 0) {
                const login = try area.loginPath(c.arena);
                const target = try std.fmt.allocPrint(c.arena, "{s}?returnUrl={s}", .{ login, c.req.path });
                return zzig.web.Response.redirectAlloc(c.arena, target);
            }
            if (rbac) {
                if (!area.canAccess(c)) return forbiddenPage();
                if (!area.canAccessAction(c)) return forbiddenPage();
            }
            return act(controller, c);
        }
    }.call;
}

/// 读本次请求的起点（微秒）；没有打点或值非法时返回 0。
fn requestStartUs(c: *const router.Ctx) i64 {
    const text = c.stateValue(STATE_REQ_START) orelse return 0;
    return std.fmt.parseInt(i64, text, 10) catch 0;
}

/// layout 里的耗时占位（单占位：一次扫描 + 一次拷贝就能填完三段）。
const TIMING_SLOT = "<!--timing-->";

/// 页面底部「服务端耗时」角标：把 layout 里的 `<!--timing-->` 换成「总计 X · 计算 Y · 渲染 Z」。
///
/// ★ 性能（2026-12-09，用户问「这些统计本身会不会影响性能」）—— 实测（ReleaseFast，100 KB 页面，2000 次均）：
///   | 实现 | 每次开销 |
///   |---|---|
///   | 最初：3 个占位各做一次 `replaceOnce`（3 遍扫描 + 3 份全量副本 + 3 次 `allocPrint`） | ≈ 2144 µs |
///   | 中间：3 个占位单次拼接（3 遍扫描 + 1 份副本） | ≈ 72 µs |
///   | 现在：**1 个占位 + 尾部窗口命中**（扫 8 KB + 1 份副本，格式化走栈缓冲零堆分配） | ≈ 4.6 µs |
/// 开销与**页面大小成正比**，所以占位个数、扫描范围和堆分配次数都要压到最低 ——
/// 对 0.1 ms 量级的后台页，2 ms 的统计开销是不可接受的。
/// 数字复现：`zig build test -Doptimize=ReleaseFast`（用例「bench：耗时占位替换」）。
/// 真正的「零成本」开关：不想要这个角标就把 layout 里的 `<!--timing-->` 删掉，
/// 注入器扫不到占位就直接返回原串（不分配、不拷贝）。
fn injectTimings(arena: std.mem.Allocator, html: []const u8, total_us: i64, calc_us: i64, render_us: i64) ![]const u8 {
    var b_total: [32]u8 = undefined;
    var b_calc: [32]u8 = undefined;
    var b_render: [32]u8 = undefined;
    const total_text = formatDuration(&b_total, total_us);
    const calc_text = formatDuration(&b_calc, calc_us);
    const render_text = formatDuration(&b_render, render_us);

    // 新版 layout：单占位 → 一次扫描 + 一次拼接。
    // 占位在 layout 尾部，所以先只扫**尾部 8 KB**；没命中再退回全页扫描
    // （自定义 layout 把占位放别处也不会坏，只是慢一点）。
    const tail_window: usize = 8 * 1024;
    const tail_from: usize = if (html.len > tail_window) html.len - tail_window else 0;
    const slot_pos = std.mem.indexOfPos(u8, html, tail_from, TIMING_SLOT) orelse
        (std.mem.indexOf(u8, html, TIMING_SLOT) orelse return injectTimingsLegacy(arena, html, total_text, calc_text, render_text));
    var buf: [128]u8 = undefined;
    const text = std.fmt.bufPrint(
        &buf,
        "总计 {s} · 计算 {s} · 渲染 {s}",
        .{ total_text, calc_text, render_text },
    ) catch return html;
    return spliceOnce(arena, html, slot_pos, TIMING_SLOT.len, text);
}

/// 旧版 layout（三个占位）兼容路径：都没命中就原样返回（不套 layout 的页面零开销）。
fn injectTimingsLegacy(arena: std.mem.Allocator, html: []const u8, total_text: []const u8, calc_text: []const u8, render_text: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, html, "<!--calc-ms-->") == null and
        std.mem.indexOf(u8, html, "<!--total-ms-->") == null and
        std.mem.indexOf(u8, html, "<!--render-ms-->") == null) return html;
    var out = html;
    out = try replaceOnce(arena, out, "<!--total-ms-->", total_text);
    out = try replaceOnce(arena, out, "<!--calc-ms-->", calc_text);
    out = try replaceOnce(arena, out, "<!--render-ms-->", render_text);
    return out;
}

/// 用 `text` 替掉 `html[pos..pos+len]`：**单次分配 + 三段 memcpy**（不重复整页扫描）。
fn spliceOnce(arena: std.mem.Allocator, html: []const u8, pos: usize, len: usize, text: []const u8) ![]const u8 {
    const out = try arena.alloc(u8, html.len - len + text.len);
    @memcpy(out[0..pos], html[0..pos]);
    @memcpy(out[pos..][0..text.len], text);
    @memcpy(out[pos + text.len ..], html[pos + len ..]);
    return out;
}

/// 耗时文案：负数（起点不可信）→「—」；<1ms → `N µs`；否则一位小数的 `X.Y ms`。
///
/// **不分配**：结果写进调用方给的栈缓冲（这个函数每个后台页调 3 次，不值得为几十个字节走堆）。
fn formatDuration(buf: []u8, us: i64) []const u8 {
    if (us < 0) return "—";
    if (us < 1000) return std.fmt.bufPrint(buf, "{d} µs", .{us}) catch "—";
    return std.fmt.bufPrint(buf, "{d}.{d} ms", .{ @divTrunc(us, 1000), @divTrunc(@mod(us, 1000), 100) }) catch "—";
}

/// 替换一次占位（没有占位就原样返回，避免为不套 layout 的页面多做分配）。
fn replaceOnce(arena: std.mem.Allocator, html: []const u8, needle: []const u8, replacement: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, html, needle) == null) return html;
    const size = std.mem.replacementSize(u8, html, needle, replacement);
    const out = try arena.alloc(u8, size);
    _ = std.mem.replace(u8, html, needle, replacement, out);
    return out;
}

/// 给模型补 `lang` / `groups`（后台页面通用）。
///
/// - `lang`：当前用户语言的语言包对象（`@Model.lang.menu_settings`）；
/// - `groups`：当前用户菜单树（顶部导航 + 左侧菜单）。
///
/// 视图里引用 `lang.<标识符>` 是编译期已知集合（[`language.BUILTIN_STRINGS`]），
/// 所以缺键只会回退内置文案，不会出现「属性不存在」。
///
/// 取「当前后台语言」的文案对象（`@Model.lang.*`），给**不套 `_Layout`** 的独立页面用
/// （登录页）：它没有 `withLanguage` 的上下文，但同样要按后台语言显示（未登录时用默认语言）。
pub fn langObject(self: *AdminArea, arena: std.mem.Allocator, user_name: []const u8) !zzig.web.Value {
    const store = self.languages orelse return .{ .object = &.{} };
    return store.buildLangObject(arena, self.languageIdFor(user_name));
}

/// 注入**构建信息**（`version` / `zigVersion`）—— 后台底部展示用。
///
/// 与 `withLanguage` 分开：多语言库没启用时 `withLanguage` 会原样返回 model，
/// 而版本号任何情况下都该显示。
fn withBuildInfo(self: *AdminArea, arena: std.mem.Allocator, model: zzig.web.Value) !zzig.web.Value {
    var builder = zzig.web.ObjectBuilder.init(arena);
    switch (model) {
        .object => |fields| {
            for (fields) |field| try builder.put(field.name, field.value);
        },
        else => {},
    }
    // 业务应用版本优先（见 `app_version`）；没设时才是框架库自己的版本
    const app_version = self.app_version orelse @import("../../../src/version.zig").VERSION;
    try builder.put("version", .{ .string = app_version });
    try builder.put("zigVersion", .{ .string = @import("../../../src/version.zig").ZIG_VERSION });
    return builder.finish();
}

fn withLanguage(
    self: *AdminArea,
    arena: std.mem.Allocator,
    user_name: []const u8,
    model: zzig.web.Value,
) !zzig.web.Value {
    const store = self.languages orelse return model;
    const culture_id = self.languageIdFor(user_name);

    var builder = zzig.web.ObjectBuilder.init(arena);
    switch (model) {
        .object => |fields| {
            for (fields) |field| {
                try builder.put(field.name, field.value);
            }
        },
        else => {},
    }
    try builder.put("lang", try store.buildLangObject(arena, culture_id));
    try builder.put("groups", try self.menuGroups(arena, user_name));
    const options = try self.languageOptions(arena, culture_id);
    try builder.put("languages", options);
    try builder.put("hasLanguages", .{ .boolean = switch (options) {
        .list => |items| items.len > 1,
        else => false,
    } });
    return builder.finish();
}

/// 渲染共享提示页（对应 C# `Prompt(new PromptModel{...})`）。
pub fn renderPrompt(
    self: *AdminArea,
    c: *router.Ctx,
    message: []const u8,
    is_ok: bool,
    back_url: ?[]const u8,
) !ActionResult {
    var builder = zzig.web.ObjectBuilder.init(c.arena);
    try builder.str("title", if (is_ok) "操作成功" else "操作提示");
    try builder.str("message", message);
    try builder.boolean("isOk", is_ok);
    try builder.boolean("hasBackUrl", back_url != null);
    try builder.str("backUrl", back_url orelse "");
    try builder.boolean("autoBack", is_ok and back_url != null);

    return switch (self.views.renderShared(c.arena, "Prompt", builder.finish())) {
        .html => |html| .{ .response = router.Response.html(html) },
        .fail => |detail| blk: {
            log.err("{s}", .{detail});
            const envelope = try controller_mod.jsonResult(c.arena, 500, detail, null);
            break :blk .{ .response = envelope };
        },
    };
}

/// 是否 Ajax 请求（转发 `zzig.web.router.isAjax`，与 C# `Request.IsAjaxRequest()` 同口径）。
pub fn isAjax(c: *router.Ctx) bool {
    return router.isAjax(c.req);
}

/// 站内跳转目标校验（转发 `zzig.web.router.safeLocalPath`，防开放重定向）。
pub fn safeRedirect(target: []const u8) ?[]const u8 {
    return router.safeLocalPath(target);
}

// ————— RBAC 小工具 —————

/// `/{area}/{controller}/…` 里的控制器段；路径太短返回 `null`。
fn controllerSegment(path: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, path, '/');
    _ = it.next(); // 前导空段
    _ = it.next(); // {area}
    const seg = it.next() orelse return null;
    if (seg.len == 0) return null;
    return seg;
}

/// 路径最后一段（`/{area}/role/save` → `save`）；忽略查询串与尾斜杠。
fn lastSegment(path: []const u8) []const u8 {
    const no_query = if (std.mem.indexOfScalar(u8, path, '?')) |q| path[0..q] else path;
    const trimmed = std.mem.trimEnd(u8, no_query, "/");
    const idx = std.mem.lastIndexOfScalar(u8, trimmed, '/') orelse return trimmed;
    return trimmed[idx + 1 ..];
}

/// 403 提示页（受保护页面无权限时）。
fn forbiddenPage() zzig.web.Response {
    const html =
        \\<!DOCTYPE html><html lang="zh-CN"><head><meta charset="utf-8"><title>没有访问权限</title></head>
        \\<body style="font-family:'Microsoft Yahei',Arial,sans-serif;background:#fff;">
        \\<div style="margin:100px auto;width:420px;border:1px solid #d4d4d4;border-radius:5px;overflow:hidden;">
        \\<h1 style="margin:0;padding:10px 16px;font-size:16px;font-weight:normal;background:#ff9933;color:#fff;">没有访问权限</h1>
        \\<div style="padding:24px 16px;text-align:center;">
        \\<p>当前账号所属角色没有这个页面的权限，请联系管理员在「角色权限管理」里勾选。</p>
        \\<p><a href="javascript:history.back()" style="color:#1677ff;">返回上一页</a></p>
        \\</div></div></body></html>
    ;
    return router.Response.bytes(.forbidden, "text/html; charset=utf-8", html);
}

fn rowIndex(row: anytype, name: []const u8) ?usize {
    for (row.names, 0..) |n, i| {
        if (std.ascii.eqlIgnoreCase(n, name)) return i;
    }
    return null;
}

fn rowInt(row: anytype, name: []const u8) i32 {
    const idx = rowIndex(row, name) orelse return 0;
    return switch (row.values[idx]) {
        .int => |v| @intCast(v),
        .boolean => |v| if (v) 1 else 0,
        else => 0,
    };
}

fn rowText(row: anytype, name: []const u8) []const u8 {
    const idx = rowIndex(row, name) orelse return "";
    return switch (row.values[idx]) {
        .text => |v| v,
        else => "",
    };
}

// ————— 测试 —————

const testing = std.testing;

test "耗时文案：负数显示「—」，不足 1ms 用 µs，达到 1ms 用一位小数 ms" {
    var buf: [32]u8 = undefined;

    try testing.expectEqualStrings("—", formatDuration(&buf, -1));
    try testing.expectEqualStrings("0 µs", formatDuration(&buf, 0));
    try testing.expectEqualStrings("999 µs", formatDuration(&buf, 999));
    try testing.expectEqualStrings("1.0 ms", formatDuration(&buf, 1000));
    try testing.expectEqualStrings("12.3 ms", formatDuration(&buf, 12_345));
}

test "耗时占位：单占位一次填完三段文案" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const html = "<span><!--timing--></span>尾";
    const out = try injectTimings(arena, html, 1500, 1200, 300);
    try testing.expectEqualStrings("<span>总计 1.5 ms · 计算 1.2 ms · 渲染 300 µs</span>尾", out);
    try testing.expect(std.mem.indexOf(u8, out, "<!--") == null);
}

test "耗时占位：没有占位（不套 layout 的页面）原样返回，零分配" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plain = "<html><body>无 layout</body></html>";
    const out = try injectTimings(arena, plain, 1500, 1200, 300);
    try testing.expectEqualStrings(plain, out);
    // 指针不变 = 走了零分配快路径（没扫描出占位就不会拷贝整页）
    try testing.expectEqual(plain.ptr, out.ptr);
}

// 微基准（只打印不断言，避免因机器差异变成 flaky）：单占位 vs 旧版三次全量替换。
// 输出在 `zig build test` 的 stderr 里；生产口径跑 `zig build test -Doptimize=ReleaseFast`。
test "bench：耗时占位替换在 100 KB 页面上的开销" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const filler = try testing.allocator.alloc(u8, 100 * 1024);
    defer testing.allocator.free(filler);
    @memset(filler, 'x');

    const html_new = try std.mem.concat(testing.allocator, u8, &.{ filler, "<span><!--timing--></span>" });
    defer testing.allocator.free(html_new);
    const html_old = try std.mem.concat(testing.allocator, u8, &.{ filler, "总计 <!--total-ms--> · 计算 <!--calc-ms--> · 渲染 <!--render-ms-->" });
    defer testing.allocator.free(html_old);

    const rounds: usize = 2000;
    var sink: usize = 0;

    var t0: i128 = zzig.compat.nanoTimestamp();
    var i: usize = 0;
    while (i < rounds) : (i += 1) {
        const out = try injectTimings(arena, html_new, 1500, 1200, 300);
        sink +%= out.len;
        _ = arena_state.reset(.retain_capacity);
    }
    const new_ns = @divTrunc(zzig.compat.nanoTimestamp() - t0, rounds);

    t0 = zzig.compat.nanoTimestamp();
    i = 0;
    while (i < rounds) : (i += 1) {
        const out = try injectTimings(arena, html_old, 1500, 1200, 300);
        sink +%= out.len;
        _ = arena_state.reset(.retain_capacity);
    }
    const old_ns = @divTrunc(zzig.compat.nanoTimestamp() - t0, rounds);

    std.debug.print(
        "\n[bench] 100KB 页面耗时占位替换：单占位 {d} ns/次，旧三占位 {d} ns/次（sink={d}）\n",
        .{ new_ns, old_ns, sink },
    );

    // 正确性兼底：单占位填出的文案与旧版一致
    const a = try injectTimings(arena, html_new, 1500, 1200, 300);
    try testing.expect(std.mem.endsWith(u8, a, "<span>总计 1.5 ms · 计算 1.2 ms · 渲染 300 µs</span>"));
}

test "耗时占位：旧 layout（计算/渲染两段）仍能正确替换" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const out = try injectTimings(arena, "计算 <!--calc-ms--> · 渲染 <!--render-ms-->", 900, 700, 200);
    try testing.expectEqualStrings("计算 700 µs · 渲染 200 µs", out);

    const full = try injectTimings(arena, "总计 <!--total-ms--> · 计算 <!--calc-ms--> · 渲染 <!--render-ms-->", 900, 700, 200);
    try testing.expectEqualStrings("总计 900 µs · 计算 700 µs · 渲染 200 µs", full);
}

test "区域：首页路由随区域名变化" {
    const route = try homeRoute(testing.allocator, "Biz");
    defer testing.allocator.free(route);
    try testing.expectEqualStrings("/biz/home/index", route);
}

test "区域：站内跳转只允许单斜杠相对路径" {
    try testing.expectEqualStrings("/biz/config/index", safeRedirect("/biz/config/index").?);
    try testing.expectEqualStrings("/", safeRedirect(" / ").?);
    try testing.expect(safeRedirect("") == null);
    try testing.expect(safeRedirect("http://evil.example") == null);
    try testing.expect(safeRedirect("//evil.example") == null);
    try testing.expect(safeRedirect("/a\\b") == null);
}

test "超级管理员：权限串含 `*` 即拥有全部功能与数据权限" {
    try testing.expect(AdminArea.hasAllPermission("*"));
    try testing.expect(AdminArea.hasAllPermission(" article.index , * "));
    try testing.expect(!AdminArea.hasAllPermission("article.index,article.export"));
    try testing.expect(!AdminArea.hasAllPermission(""));
    // `**` / `*x` 都不是通配（避免前缀误判成超管）
    try testing.expect(!AdminArea.hasAllPermission("**"));
    try testing.expect(!AdminArea.hasAllPermission("*x"));
}

test "超管的数据范围恒为「全部」，误配一律忽略" {
    const sup = AdminArea.resolveScope("*", 3, "1,2", "article=3");
    try testing.expectEqual(DataScope.ALL, sup.scope);
    try testing.expectEqualStrings("", sup.dept_ids);
    try testing.expectEqualStrings("", sup.scope_map);
    try testing.expectEqual(DataScope.ALL, sup.effective("article"));

    // 普通角色原样透传（角色级 + 按资源覆盖）
    const normal = AdminArea.resolveScope("article.index", 1, "", "article=3");
    try testing.expectEqual(DataScope.DEPT_AND_CHILD, normal.scope);
    try testing.expectEqual(DataScope.SELF, normal.effective("article"));
    try testing.expectEqual(DataScope.DEPT_AND_CHILD, normal.effective("config"));
}

/// 数据范围（`Role.DataScope`）：0 全部 / 1 本部门及下级 / 2 本部门 / 3 仅本人 / 4 自定义部门。
pub const DataScope = struct {
    scope: i32 = 0,
    /// 自定义范围时的部门编号（逗号分隔）
    dept_ids: []const u8 = "",
    /// 按资源的覆盖（`Role.Ex4`：`article=3;order=1`）
    scope_map: []const u8 = "",

    pub const ALL: i32 = 0;
    pub const DEPT_AND_CHILD: i32 = 1;
    pub const DEPT: i32 = 2;
    pub const SELF: i32 = 3;
    pub const CUSTOM: i32 = 4;

    /// 某个资源的生效范围：有覆盖用覆盖，否则用角色级。
    pub fn effective(self: DataScope, resource: []const u8) i32 {
        var it = std.mem.splitScalar(u8, self.scope_map, ';');
        while (it.next()) |raw| {
            const one = std.mem.trim(u8, raw, " \t\r\n");
            if (one.len == 0) continue;
            const eq = std.mem.indexOfScalar(u8, one, '=') orelse continue;
            const k = std.mem.trim(u8, one[0..eq], " \t\r\n");
            if (!std.ascii.eqlIgnoreCase(k, resource)) continue;
            return std.fmt.parseInt(i32, std.mem.trim(u8, one[eq + 1 ..], " \t\r\n"), 10) catch self.scope;
        }
        return self.scope;
    }
};

/// 从查询结果行里按列名取整数（找不到列返回 0）。
fn columnInt(row: zcode.sqlite.Row, name: []const u8) i32 {
    for (row.names, 0..) |n, i| {
        if (!std.mem.eql(u8, n, name)) continue;
        if (i >= row.values.len) return 0;
        return switch (row.values[i]) {
            .int => |v| @intCast(v),
            .float => |v| @intFromFloat(v),
            .text => |t| std.fmt.parseInt(i32, t, 10) catch 0,
            .boolean => |b| if (b) 1 else 0,
            else => 0,
        };
    }
    return 0;
}

/// 从查询结果行里按列名取文本（找不到列返回空串）。
fn columnText(row: zcode.sqlite.Row, name: []const u8) []const u8 {
    for (row.names, 0..) |n, i| {
        if (!std.mem.eql(u8, n, name)) continue;
        if (i >= row.values.len) return "";
        return switch (row.values[i]) {
            .text => |t| t,
            else => "",
        };
    }
    return "";
}
