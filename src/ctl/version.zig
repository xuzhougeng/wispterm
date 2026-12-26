//! The version of `wisptermctl`. It is released on its own, apart from the
//! WispTerm app, whose version is in build.zig.zon. The release workflow
//! (.github/workflows/wisptermctl-release.yml) reads this line and refuses a
//! tag that does not match it.
pub const string = "1.0.0";
