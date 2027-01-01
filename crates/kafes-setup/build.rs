//! Packs the other programs for the PC and the Windows manifest into the program.

use std::path::PathBuf;
use std::{env, fs};

use embed_manifest::manifest::ExecutionLevel;
use embed_manifest::{embed_manifest, new_manifest};

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-env-changed=KAFES_VERSION");
    if env::var_os("CARGO_CFG_WINDOWS").is_none() {
        return;
    }
    // scripts/build-setup.sh provides them. Without them, the program still compiles for checks.
    let out = PathBuf::from(env::var_os("OUT_DIR").expect("set by Cargo"));
    for (variable, name) in [
        ("KAFES_TAILCAT_SERVER", "tailcat.exe.gz"),
        ("KAFES_HELPER", "KafesHelper.exe"),
    ] {
        println!("cargo:rerun-if-env-changed={variable}");
        match env::var_os(variable).map(PathBuf::from) {
            Some(path) => {
                println!("cargo:rerun-if-changed={}", path.display());
                fs::copy(&path, out.join(name)).expect("copy a program for the PC");
            }
            None => fs::write(out.join(name), []).expect("write an empty program"),
        }
    }
    // The window asks for administrator rights itself. If the manifest did, the account of the
    // service could not start the program.
    embed_manifest(
        new_manifest("dev.kafes.Setup").requested_execution_level(ExecutionLevel::AsInvoker),
    )
    .expect("embed the manifest");
}
