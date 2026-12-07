//! Internationalization helpers built on top of the asset manager.
/// Translation catalog parser.
pub const Catalog = @import("i18n/Catalog.zig");
/// Locale tag helpers.
pub const Locale = @import("i18n/Locale.zig");
/// Catalog loader and message translator.
pub const Translator = @import("i18n/Translator.zig");
