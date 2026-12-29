#![allow(unknown_lints)]
#![deny(let_underscore_drop_guard)]

#[cfg(unix)]
pub mod c_abi;
#[cfg(all(unix, not(target_os = "ios")))]
pub mod cache_check;
#[cfg(unix)]
pub mod cartridge_macho;
#[cfg(unix)]
pub mod cms_sign;
pub mod ffi;
pub mod io_at;
pub mod nro_collect_rs;
pub mod nso_rewrite;
pub mod nso_scan;
pub mod nup_dump;
pub mod nx_archive;
pub mod nx_format;
#[cfg(unix)]
pub mod on_device_build;
#[cfg(unix)]
pub mod pack_ipa;
pub mod par;
#[cfg(all(unix, not(target_os = "ios")))]
pub mod pso_prep;
pub mod romfs_img;
#[cfg(not(target_os = "ios"))]
pub mod romfs_subset;
#[cfg(all(unix, not(target_os = "ios")))]
pub mod shader_pack;
pub mod shader_split_rs;
#[cfg(not(target_os = "ios"))]
pub mod shader_tables;

pub const SOURCE_SHA: &str = env!("NX18_FAST_SOURCE_SHA");
