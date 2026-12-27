{
  description = "Rhumbline local Claude Code bridge";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/1fbe61b5b2777efca71359c92e61e1a638760997";

  # Last NixOS release with Intel macOS packages.
  inputs.intel-darwin.url = "github:NixOS/nixpkgs/90465a9eff07498f9617c2a97f2a048a421ea0e7";

  outputs = { self, nixpkgs, intel-darwin, ... }:
    let
      eachSystem = nixpkgs.lib.genAttrs [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
        "x86_64-darwin"
      ];
      forAll = f: eachSystem (system:
        let source = if system == "x86_64-darwin" then intel-darwin else nixpkgs;
        in f source.legacyPackages.${system});
      binaryPackage = pkgs:
        let
          system = pkgs.stdenv.hostPlatform.system;
          release = builtins.fromJSON (builtins.readFile ./release.json);
          hash = release.hashes.${system} or
            (throw "Rhumbline v${release.version} has no precompiled binary for ${system}");
        in pkgs.stdenvNoCC.mkDerivation {
          pname = "rhumbline";
          inherit (release) version;
          src = pkgs.fetchurl {
            url = "https://github.com/kamysh/rhumbline/releases/download/v${release.version}/rhumbline-${system}.tar.gz";
            inherit hash;
          };
          sourceRoot = ".";
          dontBuild = true;
          dontFixup = true;
          installPhase = ''
            install -Dm755 rhumbline "$out/bin/rhumbline"
          '';
          meta.mainProgram = "rhumbline";
          meta.license = pkgs.lib.licenses.mit;
        };
      package = pkgs: static:
        let
          inherit (pkgs) lib stdenv;
          # Upstream Apple Silicon binaries require macOS 26. Keep the
          # source compiler for normal macOS builds on earlier systems.
          binaryCompiler = stdenv.hostPlatform.isAarch64 && (static || stdenv.hostPlatform.isLinux);
          ponyc = if binaryCompiler then pkgs.callPackage ./arm-ponyc.nix { } else pkgs.ponyc;
          ponyRoot = if binaryCompiler then "${ponyc}" else "${ponyc}/lib/pony/${ponyc.version}";
          runtime = if binaryCompiler then "armv8-a" else "native";
          toml = "${pkgs.tomlc17.src}/src";
          tls = pkgs.openssl.override { static = true; };
          linuxStatic = static && stdenv.hostPlatform.isLinux;
          cpu = if stdenv.hostPlatform.isx86_64 then "x86-64" else "generic";
        in stdenv.mkDerivation {
          pname = "rhumbline";
          version = "0.1.4";
          src = ./src;
          nativeBuildInputs = [ ponyc ];
          buildInputs = [ tls ] ++ lib.optional linuxStatic pkgs.glibc.static;
          dontPatchELF = linuxStatic;
          # Pony 0.64 used string() for JSON serialization.
          postPatch = ''
            # In both pinned Pony releases ProcessMonitor waits for all three
            # pipes, including the parent's open input pipe, after child exit.
            # For duplex workers, initiate waitpid once both output pipes close.
            cp -R ${ponyRoot}/packages/process duplex
            chmod -R u+w duplex
            substituteInPlace duplex/process_monitor.pony \
              --replace-fail 'if _stdin.is_closed() and' 'if'
          '' + lib.optionalString (lib.versionOlder ponyc.version "0.68") ''
            substituteInPlace messages.pony --replace-fail "value.print()" "value.string()"
          '';
          buildPhase = ''
            "$CC" -fPIC -c ${./native/socket.c} -o socket.o
            "$CC" -fPIC -c ${./native/tls.c} -o tls.o
            "$CC" -std=c17 -fPIC -c ${toml}/tomlc17.c -o tomlc17.o
            "$CC" -fPIC -I${toml} -c ${./native/settings.c} -o settings.o
            "$AR" rcs librhumbunix.a socket.o tomlc17.o settings.o
            "$AR" rcs librhumbssl.a tls.o
            ln -s ${lib.getLib tls}/lib/libcrypto.a librhumbcrypto.a
            ln -s ${lib.getLib tls}/lib/libssl.a librhumbopenssl.a
          '' + (if linuxStatic || binaryCompiler then ''
            # Use the native linker for glibc and the upstream ARM runtimes.
            ponyc --cpu=${cpu} --features="" --pass=obj --bin-name rhumbline .
            "$CC" ${lib.optionalString linuxStatic "-static"} -o rhumbline rhumbline.o librhumbunix.a \
              librhumbssl.a librhumbopenssl.a librhumbcrypto.a \
              ${ponyRoot}/lib/${runtime}/libponyrt.a \
              ${if stdenv.hostPlatform.isLinux then "-latomic -lpthread -ldl -lm -lrt" else "-framework Security -framework CoreFoundation"}
          '' else ''
            ponyc -p "$PWD" ${lib.optionalString static "--cpu=${cpu} --features=''"} --bin-name rhumbline .
          '');
          doInstallCheck = static;
          installCheckPhase = if !static then "" else if linuxStatic then ''
            readelf -l -d "$out/bin/rhumbline" > linkage
            if grep -E 'INTERP|NEEDED' linkage; then exit 1; fi
          '' else ''
            # macOS executables use the system dynamic loader and libSystem.
            ${pkgs.llvmPackages.llvm}/bin/llvm-objdump --macho --dylibs-used "$out/bin/rhumbline" > linkage
            grep -q '/usr/lib/libSystem' linkage
            if tail -n +2 linkage | grep -Ev '^[[:space:]]*(/usr/lib/|/System/Library/)'; then
              exit 1
            fi
          '';
          installPhase = ''
            install -Dm755 rhumbline "$out/bin/rhumbline"
          '';
          meta.mainProgram = "rhumbline";
          meta.license = pkgs.lib.licenses.mit;
        };
    in {
      homeModules.default = import ./home-module.nix self;
      packages = forAll (pkgs: {
        default = binaryPackage pkgs;
        binary = binaryPackage pkgs;
        source = package pkgs false;
        static = package pkgs true;
      });
      devShells = forAll (pkgs: {
        default = pkgs.mkShell {
          packages = with pkgs; [ ponyc agda curl openssl jq python3 ];
        };
      });
      checks = forAll (pkgs: {
        static = package pkgs true;
        unix = pkgs.runCommand "check-unix" { nativeBuildInputs = [ pkgs.curl pkgs.jq ]; } ''
          bash ${./tests/bridge.sh} ${package pkgs false}/bin/rhumbline unix
          touch "$out"
        '';
        spec = pkgs.runCommand "check-rhumbline" { nativeBuildInputs = [ pkgs.agda pkgs.python3 ]; } ''
          export HOME=$TMPDIR
          cp ${./spec}/*.agda .
          agda --no-libraries --safe Rhumbline.agda
          python3 ${./tests/conformance.py} ${package pkgs false}/bin/rhumbline Rhumbline.agda
          touch "$out"
        '';
        startup = pkgs.runCommand "check-startup" { } ''
          status=0
          ${package pkgs false}/bin/rhumbline "$SHELL" 3456 2>err || status=$?
          test "$status" -eq 2
          grep -q RHUMBLINE_TOKEN err
          touch "$out"
        '';
      });
    };
}
