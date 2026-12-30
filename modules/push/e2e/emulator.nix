# The Android emulator the end to end test of the push module runs on: Google's
# image, which has Play services (no Google account is needed). x86_64 with KVM.
#   nix-shell emulator.nix --run '<command>'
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
    platformVersions = ["35"];
    buildToolsVersions = ["35.0.0"];
    includeEmulator = true;
    includeSystemImages = true;
    systemImageTypes = ["google_apis"];
    abiVersions = ["x86_64"];
  };
  sdk = "${android.androidsdk}/libexec/android-sdk";
in
  pkgs.mkShell {
    packages = [android.androidsdk pkgs.jdk17 pkgs.nodejs];
    ANDROID_HOME = sdk;
    ANDROID_SDK_ROOT = sdk;
  }
