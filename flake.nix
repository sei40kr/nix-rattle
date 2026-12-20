{
  description = "Rattle, a research language whose compiler bootstraps from the AnTT proof checker";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    crane.url = "github:ipetkov/crane";
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    rattle-src = {
      url = "github:anthropics/rattle";
      flake = false;
    };
  };

  nixConfig = {
    extra-substituters = [ "https://nix-rattle.cachix.org" ];
    extra-trusted-public-keys = [
      "nix-rattle.cachix.org-1:DLpG0L2o4KSKXXYTeS3gtrqdlobe1C5M1LgXzyFCzrc="
    ];
  };

  outputs =
    {
      nixpkgs,
      crane,
      rust-overlay,
      rattle-src,
      ...
    }:
    let
      # Upstream builds only on x86-64 Linux, for musl.
      system = "x86_64-linux";
      pkgs = import nixpkgs {
        inherit system;
        overlays = [ rust-overlay.overlays.default ];
      };
      inherit (pkgs) lib;
      musl = "x86_64-unknown-linux-musl";
      # A version from the revision would rebuild everything on every upstream commit.
      version = "unstable";

      rustToolchain = (lib.importTOML "${rattle-src}/antt/rust-toolchain.toml").toolchain;
      toolchain = pkgs.rust-bin.fromRustupToolchain {
        inherit (rustToolchain) channel profile;
        targets = [ musl ];
      };
      craneLib = (crane.mkLib pkgs).overrideToolchain (_: toolchain);

      # steps.sh's `grep -o -- '-C[^"]*' bazel/rust.bzl | xargs`.
      rustflags = lib.concatStringsSep " " (
        lib.flatten (
          lib.filter lib.isList (
            builtins.split ''(-C[^"]*)'' (builtins.readFile "${rattle-src}/rattle/bazel/rust.bzl")
          )
        )
      );
      # Written out, since crane's dummy source has only Cargo's files.
      forMusl = pkgs.writeShellScript "for-musl.sh" (
        builtins.readFile "${rattle-src}/rattle/bootstrap/for-musl.sh"
      );

      # Each source holds only what its builds read, so an upstream change elsewhere keeps them cached.
      sourceWith =
        name: keep:
        lib.cleanSourceWith {
          inherit name;
          src = rattle-src;
          filter = path: _: keep (lib.removePrefix "${rattle-src}/" path);
        };
      under = dirs: rel: lib.any (dir: rel == dir || lib.hasPrefix "${dir}/" rel) dirs;
      # The folders that lead to one of `dirs` are kept too, with only that inside.
      only = dirs: rel: under dirs rel || lib.any (dir: lib.hasPrefix "${rel}/" dir) dirs;

      anttSrc = sourceWith "antt-source" (only [
        "antt/Cargo.toml"
        "antt/Cargo.lock"
        "antt/crates"
        "antt/kernels"
        "antt/tools/agda2antt"
        # Where the crates' links to third-party files lead.
        "antt/third_party"
        "rattle/bootstrap/image/for-antt"
        "rattle/bootstrap/image/allocator.rs"
        "rattle/bootstrap/image/memory.rs"
        "rattle/third_party/llvm-libc/bootstrap/image/memory.rs"
      ]);
      # The bootstrap reads none of these, and mounts/generate.sh skips */tests/*.
      stageSrc = sourceWith "rattle-source" (
        rel:
        !under [
          "antt/mathlib"
          "antt/fixtures"
          "antt/bench"
          "rattle/tests"
          "rattle/examples"
          "skills"
        ] rel
      );
      skillsSrc = sourceWith "rattle-skills" (under [ "skills" ]);

      # build_image builds antt's crates again, from the same lock file.
      cargoVendorDir = craneLib.vendorCargoDeps { cargoLock = "${anttSrc}/antt/Cargo.lock"; };

      # build_antt, with its options in a form that crane's dummy source keeps.
      anttArgs = {
        inherit version cargoVendorDir;
        src = anttSrc;
        cargoToml = "${anttSrc}/antt/crates/antt/Cargo.toml";
        postUnpack = ''
          cd $sourceRoot/antt
          sourceRoot=.
          mkdir .cargo
          echo "patch.crates-io.mimalloc.path = '../rattle/bootstrap/image/for-antt'" > .cargo/config.toml
        '';
        # Not --locked, since the patch changes Cargo.lock.
        cargoExtraArgs = "--package antt --target ${musl}";
        RUSTFLAGS = rustflags;
        RUSTC_WRAPPER = forMusl;
        doCheck = false;
      };
      antt = craneLib.buildPackage (anttArgs // { cargoArtifacts = craneLib.buildDepsOnly anttArgs; });

      # The end of bootstrap.sh's stage 0, with the antt above.
      prepareStage = ''
        set -euo pipefail
        cd rattle
        source bootstrap/steps.sh
        install -D ${antt}/bin/antt build/cargo/release/antt
        export ANTT_CACHE_DIR=$PWD/build/stage1/antt-cache
        mkdir -p build/stage{1..5}
        generate_sources
        bootstrap/mounts/generate.sh
      '';

      rattle-stage1 = pkgs.stdenvNoCC.mkDerivation {
        pname = "rattle-stage1";
        inherit version;
        src = stageSrc;
        postPatch = "patchShebangs .";
        buildPhase = prepareStage + ''
          compile_with_antt build/stage1/bootstrap
        '';
        installPhase = "install -D build/stage1/bootstrap $out/bin/bootstrap";
        # Static executables that later stages compare byte for byte.
        dontStrip = true;
        dontPatchELF = true;
      };

      rattle-unwrapped = pkgs.stdenvNoCC.mkDerivation {
        pname = "rattle-unwrapped";
        inherit version;
        src = stageSrc;
        nativeBuildInputs = [ toolchain ];
        postPatch = "patchShebangs .";
        buildPhase = prepareStage + ''
          install -D ${rattle-stage1}/bin/bootstrap build/stage1/bootstrap
          # build_image passes CARGO_HOME on to an offline cargo.
          export CARGO_HOME=$NIX_BUILD_TOP/cargo-home
          install -D -m 644 ${cargoVendorDir}/config.toml $CARGO_HOME/config.toml

          echo "Stage 2"
          compile_with_prover build/stage1/bootstrap build/stage2
          build_image
          link build/stage1/bootstrap build/stage2 rattle --image $image

          echo "Stage 3"
          optimize build/stage2/rattle build/stage3
          link build/stage2/rattle build/stage3 rattle --image $image

          echo "Stage 4"
          optimize build/stage3/rattle build/stage4 -O3 --profile compiler/cli/rattle/profile.txt
          link build/stage3/rattle build/stage4 rattle --image $image
        '';
        # Stdenv skips checkPhase unless this is set.
        doCheck = true;
        checkPhase = ''
          runHook preCheck
          echo "Stage 5"
          optimize build/stage4/rattle build/stage5 -O3 --profile compiler/cli/rattle/profile.txt
          link build/stage4/rattle build/stage5 rattle --image $image
          diff --recursive --brief build/stage4 build/stage5
          runHook postCheck
        '';
        installPhase = "install -D build/stage4/rattle $out/bin/rattle";
        dontStrip = true;
        dontPatchELF = true;
      };

      rattle = pkgs.symlinkJoin {
        name = "rattle-${version}";
        paths = [ rattle-unwrapped ];
        passthru.unwrapped = rattle-unwrapped;
        postBuild = ''
          mkdir -p $out/share/rattle
          cp -r ${skillsSrc}/skills $out/share/rattle/skills
        '';
      };
    in
    {
      packages.${system} = {
        inherit antt rattle-stage1 rattle;
        default = rattle;
      };
    };
}
