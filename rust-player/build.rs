use std::collections::HashSet;
use std::env;
use std::path::{Path, PathBuf};

fn discover_libs(dir: &Path, search_paths: &mut HashSet<PathBuf>, libs: &mut Vec<String>) {
    if let Ok(entries) = std::fs::read_dir(dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_dir() {
                discover_libs(&path, search_paths, libs);
            } else if path.is_file() {
                if let Some(ext) = path.extension() {
                    if ext == "a" {
                        if let Some(parent) = path.parent() {
                            search_paths.insert(parent.to_path_buf());
                        }
                        if let Some(file_stem) = path.file_stem() {
                            let stem = file_stem.to_string_lossy();
                            if let Some(lib_name) = stem.strip_prefix("lib") {
                                // We will link magentart_core manually first, so skip it here
                                if lib_name != "magentart_core" && !libs.contains(&lib_name.to_string()) {
                                    libs.push(lib_name.to_string());
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

fn main() {
    // Determine the path to the shared mrt2-build folder
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
    
    // Allow overriding via environment variable, otherwise default to relative path from crate root
    let build_dir_env = env::var("MRT2_BUILD_DIR").ok().map(PathBuf::from);
    let build_dir = build_dir_env.unwrap_or_else(|| manifest_dir.parent().unwrap().join("mrt2-build"));

    let include_dir = build_dir.join("include");
    let key_header = include_dir.join("magentart/realtime_runner.h");
    
    // Check if the build directory and headers are ready.
    // If not, we print a helpful error message and panic.
    if !build_dir.exists() {
        panic!(
            "\n\n[ERROR] Shared MRT2 build directory not found at: {:?}\n\
             Please build the MRT2 C++ library first using the root or swift-player Makefile:\n\
               make build-mrt2\n\n",
            build_dir
        );
    }

    if !key_header.exists() {
        panic!(
            "\n\n[ERROR] MRT2 headers (e.g. realtime_runner.h) not found at: {:?}\n\
             Please run the C++ build step first to compile the MRT2 core and populate headers:\n\
               make build-mrt2\n\n",
            key_header
        );
    }

    // Build the C++ bridge using cxx-build
    cxx_build::bridge("src/ffi.rs")
        .include(&include_dir)
        .flag_if_supported("-std=c++17")
        .compile("magenta_rust_bridge");

    // 1. Link our primary shared MRT2 library.
    // Prefer the merged fat archive `libmagentart_all.a` (built by `make build-mrt2`)
    // for deterministic linking; fall back to `libmagentart_core.a` plus discovered
    // static deps under `magenta-realtime/build` if the merged archive is absent.
    println!("cargo:rustc-link-search=native={}", build_dir.display());
    let merged_archive = build_dir.join("libmagentart_all.a");
    let core_archive = build_dir.join("libmagentart_core.a");
    if merged_archive.exists() {
        println!("cargo:rustc-link-lib=static=magentart_all");
        println!("cargo:rerun-if-changed={}", merged_archive.display());
    } else {
        println!("cargo:rustc-link-lib=static=magentart_core");
        if core_archive.exists() {
            println!("cargo:rerun-if-changed={}", core_archive.display());
        }

        // Recursively discover and link all static dependencies compiled under magenta-realtime/build
        let cpp_build_dir = build_dir.join("magenta-realtime/build");
        if cpp_build_dir.exists() {
            let mut search_paths = HashSet::new();
            let mut libs = Vec::new();

            discover_libs(&cpp_build_dir, &mut search_paths, &mut libs);

            let mut sorted_paths: Vec<PathBuf> = search_paths.into_iter().collect();
            sorted_paths.sort();
            for path in sorted_paths {
                println!("cargo:rustc-link-search=native={}", path.display());
            }

            libs.sort();
            for lib in libs {
                println!("cargo:rustc-link-lib=static={}", lib);
            }
        }
    }

    // 2. Link required macOS system frameworks (only on macOS targets)
    if env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos") {
        for framework in [
            "Foundation",
            "Metal",
            "MetalPerformanceShaders",
            "QuartzCore",
            "Accelerate",
            "AudioToolbox",
            "AVFoundation",
            "CoreAudio",
            "CoreMIDI",
            "AppKit",
        ] {
            println!("cargo:rustc-link-lib=framework={}", framework);
        }
    }

    // Rebuild if our source files, env override, key header, or this build script change
    println!("cargo:rerun-if-env-changed=MRT2_BUILD_DIR");
    println!("cargo:rerun-if-changed={}", key_header.display());
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-changed=src/ffi.rs");
    println!("cargo:rerun-if-changed=src/bridge.h");
}
