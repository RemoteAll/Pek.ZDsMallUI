//! 后台 UI 库的日志前缀门面（**前缀的唯一真相源**）。
//!
//! 2026-12-20 下沉：之前 17 个文件 99 处写死 `zzig.Logger.warn("[ZDsMallUI] ...")`，
//! 换前缀得全仓扫；现在只在 `TAG` 写一次，各文件 `const log = @import(".../log_tag.zig");`
//! 后直接 `log.warn("...", .{...})`。前缀拼接走 `zzig.log_tag.Tagged`（编译期校验 `"[name]"` 形状）。

const zzig = @import("zzig");

pub const TAG = "[ZDsMallUI]";

const Inner = zzig.log_tag.Tagged(TAG);

pub const debug = Inner.debug;
pub const info = Inner.info;
pub const warn = Inner.warn;
pub const err = Inner.err;
pub const fatal = Inner.fatal;
