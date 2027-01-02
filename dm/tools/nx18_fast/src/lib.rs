#![allow(unknown_lints)]
#![deny(let_underscore_drop_guard)]

pub mod arm64_tools;
#[cfg(target_vendor = "apple")]
pub mod c_abi;
#[cfg(all(target_vendor = "apple", not(target_os = "ios")))]
pub mod cache_check;
#[cfg(target_vendor = "apple")]
pub mod cartridge_macho;
#[cfg(target_vendor = "apple")]
pub mod cms_sign;
pub mod ffi;
pub mod io_at;
pub mod mesh_tools;
pub mod mii_model;
pub mod nro_collect_rs;
pub mod nso_rewrite;
pub mod nso_scan;
pub mod nup_dump;
pub mod nx_archive;
pub mod nx_format;
#[cfg(target_vendor = "apple")]
pub mod on_device_build;
#[cfg(target_vendor = "apple")]
pub mod pack_ipa;
pub mod par;
#[cfg(all(target_vendor = "apple", not(target_os = "ios")))]
pub mod pso_prep;
pub mod pso_seed;
pub mod romfs_img;
#[cfg(not(target_os = "ios"))]
pub mod romfs_subset;
#[cfg(all(target_vendor = "apple", not(target_os = "ios")))]
pub mod shader_pack;
pub mod shader_split_rs;
#[cfg(not(target_os = "ios"))]
pub mod shader_tables;
pub mod spv_tools;

pub const SOURCE_SHA: &str = env!("NX18_FAST_SOURCE_SHA");
