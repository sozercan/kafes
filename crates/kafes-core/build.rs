fn main() {
    println!("cargo:rerun-if-changed=src/video.c");
    cc::Build::new().file("src/video.c").compile("kafes_video");
    for file in ["src/camera.h", "src/camera.m", "src/screen.m"] {
        println!("cargo:rerun-if-changed={file}");
    }
    let mut camera = cc::Build::new();
    camera.file("src/camera.m");
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("ios") {
        camera.file("src/screen.m");
    }
    camera
        .flag("-fobjc-arc")
        .flag("-fblocks")
        .compile("kafes_camera");
    println!("cargo:rustc-link-lib=objc");
    for name in [
        "VideoToolbox",
        "CoreGraphics",
        "CoreMedia",
        "CoreText",
        "QuartzCore",
        "CoreVideo",
        "CoreFoundation",
        "AVFoundation",
        "Foundation",
    ] {
        println!("cargo:rustc-link-lib=framework={name}");
    }
    // Only for the Mac: iOS has it from version 27 on, and shares the screen in another way.
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos") {
        println!("cargo:rustc-link-lib=framework=ScreenCaptureKit");
    }
}
