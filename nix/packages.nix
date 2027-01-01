# SPDX-License-Identifier: Apache-2.0

{
  pkgs,
  rustToolchain,
  version,
  desktopSrc,
  sandboxToolchain,
}:

let
  lib = pkgs.lib;
  # Keep docs and Nix-only edits out of the Rust build inputs.
  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../.cargo
      ../Cargo.lock
      ../Cargo.toml
      ../crates
      ../docs/how-it-works/gateways/configuration.mdx
      ../proto
      ../rust-toolchain.toml
      ../sdk/conformance/oidc-token-bundle.json
      ../tests/policy-conformance
      ../tests/support/environment.rs
    ];
  };

  rustPlatform = pkgs.makeRustPlatform {
    cargo = rustToolchain;
    rustc = rustToolchain;
  };

  patchVersion = ''
    substituteInPlace Cargo.toml \
      --replace-fail 'version = "0.0.0"' 'version = "${version}"'
  '';

  # Cargo 1.95 rejects a member overriding default-features for a workspace
  # dependency that leaves it unset. Desktop's own toolchain is newer; make the
  # inherited value explicit so the pinned core toolchain can build the drivers.
  desktopPatch = patchVersion + ''
    substituteInPlace Cargo.toml \
      --replace-fail 'openshell-driver-vm = { path = "crates/openshell-driver-vm" }' \
        'openshell-driver-vm = { path = "crates/openshell-driver-vm", default-features = false }'

    # The vendored git dependency build-script reads ../../proto from the
    # OpenShell repository root, which cargo vendor splits per crate.
    vendor="''${cargoDepsCopy:-}"
    if [ -z "$vendor" ]; then
      vendor="$(echo openshell-drivers-*-vendor)"
    fi
    test -d "$vendor/source-git-0/openshell-core-0.0.0"
    mkdir -p "$vendor/proto"
    cp -r ${src}/proto/. "$vendor/proto/"
  '';

  # All core binaries build from the same workspace and lockfile, so they
  # share one cargo vendor derivation.
  cargoDeps = rustPlatform.fetchCargoVendor {
    pname = "openshell";
    inherit version src;
    hash = "sha256-B6wKFS9YjPAgHMaVJF73U6GSy20kBpMRoGScoevxThE=";
  };

  # The Docker and Podman drivers live in ai-openshell/desktop. The flake input
  # pins the source; refresh this vendor hash with the input when desktop's
  # Cargo.lock changes.
  desktopCargoDeps = rustPlatform.fetchCargoVendor {
    pname = "openshell-drivers";
    inherit version;
    src = desktopSrc;
    hash = "sha256-9vMLUJ37L/qR+bog0vkARw9wac5cOnfSNFCKLQrFDlM=";
  };

  metaBase = {
    homepage = "https://github.com/ai-openshell/openshell";
    license = lib.licenses.asl20;
    platforms = lib.platforms.linux ++ lib.platforms.darwin;
  };

  mkOpenShell =
    {
      pname,
      cargoPackage,
      binary,
      description,
      buildInputs ? [ ],
      env ? { },
    }:
    rustPlatform.buildRustPackage {
      inherit
        pname
        version
        src
        cargoDeps
        ;

      postPatch = patchVersion;

      nativeBuildInputs = [
        pkgs.pkg-config
        rustPlatform.bindgenHook
      ];

      inherit buildInputs;

      cargoBuildFlags = [
        "--package"
        cargoPackage
        "--bin"
        binary
      ];

      env = {
        # Snapshot builds default to the rolling development images, matching
        # release-dev.yml. Pin OPENSHELL_SUPERVISOR_IMAGE and
        # OPENSHELL_SANDBOX_RUNTIME_IMAGE in the gateway environment to override.
        OPENSHELL_IMAGE_TAG = "dev";
      }
      // env;

      doCheck = false;

      meta = metaBase // {
        inherit description;
        mainProgram = binary;
      };
    };

  # The sandbox runtime runs inside workload containers, so it must be a static
  # Linux binary. The cross toolchain supplies the musl linker and AWS-LC.
  openshell-sandbox = pkgs.stdenv.mkDerivation {
    pname = "openshell-sandbox";
    inherit version src cargoDeps;

    postPatch = patchVersion;

    nativeBuildInputs = [
      rustPlatform.cargoSetupHook
      rustToolchain
      pkgs.pkg-config
      rustPlatform.bindgenHook
    ];

    env = sandboxToolchain.env // {
      CXXSTDLIB = "static:-bundle=stdc++";
    };

    buildPhase = ''
      runHook preBuild
      cargo build --release --offline --target ${sandboxToolchain.target} \
        --package openshell-sandbox --bin openshell-sandbox
      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall
      install -Dm0755 target/${sandboxToolchain.target}/release/openshell-sandbox \
        $out/bin/openshell-sandbox
      runHook postInstall
    '';

    doCheck = false;

    meta = metaBase // {
      description = "Static sandbox runtime for OpenShell";
      mainProgram = "openshell-sandbox";
      platforms = lib.platforms.linux;
    };
  };

  # The gateway launches local compute drivers as subprocesses. Bundle the
  # Docker and Podman drivers together so the NixOS module can point
  # `[openshell.gateway].driver_dir` at one directory and let auto-detection
  # choose whichever runtime is running.
  openshell-drivers = rustPlatform.buildRustPackage {
    pname = "openshell-drivers";
    inherit version;
    src = desktopSrc;
    cargoDeps = desktopCargoDeps;

    postPatch = desktopPatch;

    nativeBuildInputs = [
      pkgs.pkg-config
      rustPlatform.bindgenHook
    ];

    cargoBuildFlags = [
      "--package"
      "openshell-driver-docker"
      "--package"
      "openshell-driver-podman"
    ];

    env = {
      OPENSHELL_IMAGE_TAG = "dev";
    };

    doCheck = false;

    meta = metaBase // {
      description = "Docker and Podman compute drivers for OpenShell";
      mainProgram = "openshell-driver-podman";
      platforms = lib.platforms.linux;
    };
  };
in
{
  openshell = mkOpenShell {
    pname = "openshell";
    cargoPackage = "openshell-cli";
    binary = "openshell";
    description = "Command-line interface for OpenShell";
  };

  openshell-gateway = mkOpenShell {
    pname = "openshell-gateway";
    cargoPackage = "openshell-gateway";
    binary = "openshell-gateway";
    description = "Gateway server for OpenShell";
    # z3-sys links the policy prover through pkg-config.
    buildInputs = [ pkgs.z3 ];
  };

  openshell-prover = mkOpenShell {
    pname = "openshell-prover";
    cargoPackage = "openshell-prover-cli";
    binary = "openshell-prover";
    description = "Standalone policy boundary prover for OpenShell";
    # z3-sys links the policy prover through pkg-config.
    buildInputs = [ pkgs.z3 ];
  };
}
// lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
  inherit openshell-sandbox openshell-drivers;
}
