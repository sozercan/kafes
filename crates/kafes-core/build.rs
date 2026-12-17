fn main() {
    println!("cargo:rerun-if-changed=src/video.c");
    cc::Build::new().file("src/video.c").compile("kafes_video");
    for name in ["VideoToolbox", "CoreMedia", "CoreVideo", "CoreFoundation"] {
        println!("cargo:rustc-link-lib=framework={name}");
    }
}
