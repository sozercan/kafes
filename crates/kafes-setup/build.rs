//! Packs the Tailcat server and the Windows manifest into the program.

use std::path::PathBuf;
use std::{env, fs};

use embed_manifest::manifest::ExecutionLevel;
use embed_manifest::{embed_manifest, new_manifest};

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-env-changed=KAFES_TAILCAT_SERVER");
    println!("cargo:rerun-if-env-changed=KAFES_VERSION");
    if env::var_os("CARGO_CFG_WINDOWS").is_none() {
        return;
    }
    // scripts/build-setup.sh provides it. Without one, the program still compiles for checks.
    let packed = env::var_os("KAFES_TAILCAT_SERVER").map(PathBuf::from);
    let out = PathBuf::from(env::var_os("OUT_DIR").expect("set by Cargo")).join("tailcat.exe.gz");
    match packed {
        Some(path) => {
            println!("cargo:rerun-if-changed={}", path.display());
            fs::copy(&path, out).expect("copy the Tailcat server");
        }
        None => fs::write(out, []).expect("write an empty Tailcat server"),
    }
    // The window asks for administrator rights itself. If the manifest did, the account of the
    // service could not start the program.
    embed_manifest(
        new_manifest("dev.kafes.Setup").requested_execution_level(ExecutionLevel::AsInvoker),
    )
    .expect("embed the manifest");
}
