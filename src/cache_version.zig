//! 跨模块「内容版本号」—— 进程内长期缓存的失效开关。
//!
//! 为什么单独一个文件：语言包（`language.Store`）、菜单表（`menu_db` / `MenuController`）
//! 分属不同文件，但它们的写入都会让**同一份派生数据**（菜单树 `groups`）过期。
//! 让写入方各自 import 版本模块并 `bump()`（只加原子自增），读取方比较 `current()` 即可——
//! 避免 language ↔ menu_db 互相 import 造成循环依赖。
//!
//! 语义：**进程内全局单调递增**。任何一处 `bump()` 后，所有按旧版本建立的缓存一律视为过期
//! （多实例共享同一版本号只会导致多失效一次，不影响正确性）。

const std = @import("std");

var version: std.atomic.Value(u64) = .init(0);

/// 当前内容版本（读取方做缓存键用）。
pub fn current() u64 {
    return version.load(.acquire);
}

/// 内容变更后调用（幂等、无锁、极便宜）。
pub fn bump() void {
    _ = version.fetchAdd(1, .acq_rel);
}
