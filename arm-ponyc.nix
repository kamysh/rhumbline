# The Nixpkgs 0.68.0 build fails linking libponyc.tests on ARM Linux.
# Use the upstream compiler and its matching runtime for native ARM builds.
{ stdenv, lib, fetchurl, autoPatchelfHook, zlib }:
let
  linux = stdenv.hostPlatform.isLinux;
  target = if linux then "unknown-linux-ubuntu24.04" else "apple-darwin";
in stdenv.mkDerivation rec {
  pname = "ponyc-bin";
  version = "0.68.0";
  src = fetchurl {
    url = "https://github.com/ponylang/ponyc/releases/download/${version}/ponyc-arm64-${target}.tar.gz";
    sha256 = if linux then
      "112893ed387fa55837f06a9bb2f8880e743e7106a79ba4f56bc4c2af2b98fb7c"
    else
      "22c00adffe842acf651268e388534eb6398e6aafe14267185e268f18d4a2ef5b";
  };
  nativeBuildInputs = lib.optional linux autoPatchelfHook;
  buildInputs = lib.optionals linux [ stdenv.cc.cc.lib zlib ];
  dontStrip = true;
  dontBuild = true;
  dontConfigure = true;
  installPhase = ''
    mkdir -p "$out/bin" "$out/lib/armv8-a"
    cp bin/ponyc "$out/bin/"
    cp -R packages "$out/"
    cp lib/armv8-a/libponyrt.a "$out/lib/armv8-a/"
  '';
  doInstallCheck = true;
  installCheckPhase = ''
    "$out/bin/ponyc" --version
  '';
}
