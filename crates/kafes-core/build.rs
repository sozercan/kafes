fn main() {
    println!("cargo:rerun-if-changed=src/video.c");
    cc::Build::new().file("src/video.c").compile("kafes_video");
    println!("cargo:rerun-if-changed=src/camera.m");
    cc::Build::new()
        .file("src/camera.m")
        .flag("-fobjc-arc")
        .flag("-fblocks")
        .compile("kafes_camera");
    println!("cargo:rustc-link-lib=objc");
    for name in [
        "VideoToolbox",
        "CoreMedia",
        "CoreVideo",
        "CoreFoundation",
        "AVFoundation",
        "Foundation",
    ] {
        println!("cargo:rustc-link-lib=framework={name}");
    }
}
