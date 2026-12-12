use std::{env::var, fs, path::PathBuf};

pub fn main() {
    println!("cargo:rerun-if-changed=src/");
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-changed=Cargo.toml");
    println!("cargo:rerun-if-changed=cbindgen.toml");

    // 获取 crate 根路径
    let crate_dir = var("CARGO_MANIFEST_DIR").unwrap();
    let include_dir = PathBuf::from(&crate_dir).join("include");
    if !include_dir.exists() {
        fs::create_dir_all(&include_dir).expect("Failed to create include directory");
    }

    let header_path = include_dir.join("syncdaq.h");

    // 注意：cbindgen.toml 里的 [parse] only_target_dependencies = true 不能删。
    // 少了它，cbindgen 内部跑的 `cargo metadata --all-features` 会解析全平台依赖，
    // 为 Linux 构建去下载 Windows-only 的 winapi-i686/x86_64-pc-windows-gnu；
    // 包拉不到时 build script 无限挂起，表现为 cargo build 卡死、CPU 空闲、无输出。
    cbindgen::Builder::new()
        .with_crate(crate_dir)
        .with_config(cbindgen::Config::from_file("cbindgen.toml").unwrap())
        .generate()
        .unwrap()
        .write_to_file(header_path);
}
