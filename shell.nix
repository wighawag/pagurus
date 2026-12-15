# The pagurus toolchain on NixOS, no system change (the same pinned nixpkgs as
# web-ai-exploration's and conquest spike 11's shells): Flutter, JDK 17, the
# Android SDK and NDK, and what a Linux desktop build needs (clang, cmake,
# ninja, GTK 3, WebKitGTK 4.1 for the WebView), plus Xvfb to run an app
# headless. Rust is NOT here: modules with Rust code use the cargo on PATH
# (rustup, with the `aarch64-linux-android` target for Android builds).
#   nix-shell shell.nix --run '<command>'
let
  nixpkgs = builtins.fetchTarball {
    url = "https://github.com/NixOS/nixpkgs/archive/2786a2a72088ecf32aea5b3ec52099e6a7cff78f.tar.gz";
    sha256 = "sha256-f/VVvxf5RsQgWVhUtefoca5ktVg0DA2bnkMOcmSnozo=";
  };
  pkgs = import nixpkgs {
    config = {
      allowUnfree = true;
      android_sdk.accept_license = true;
    };
  };
  android = pkgs.androidenv.composeAndroidPackages {
    platformVersions = ["34" "35" "36"];
    buildToolsVersions = ["35.0.0" "36.0.0"];
    includeNDK = true;
    ndkVersions = ["28.2.13676358"];
    cmakeVersions = ["3.22.1"];
    includeEmulator = false;
    includeSystemImages = false;
  };
  sdk = "${android.androidsdk}/libexec/android-sdk";
in
  pkgs.mkShell {
    packages = with pkgs; [
      flutter jdk17 android.androidsdk zip
      clang cmake ninja pkg-config gtk3 webkitgtk_4_1 libsoup_3 xvfb-run xvfb
    ];
    ANDROID_HOME = sdk;
    ANDROID_SDK_ROOT = sdk;
    ANDROID_NDK_ROOT = "${sdk}/ndk-bundle";
    ANDROID_NDK_HOME = "${sdk}/ndk/28.2.13676358";
    JAVA_HOME = pkgs.jdk17.home;
    GRADLE_OPTS = "-Dorg.gradle.project.android.aapt2FromMavenOverride=${sdk}/build-tools/36.0.0/aapt2";
  }
