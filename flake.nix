{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs?ref=nixpkgs-unstable";
    nix-cachyos-kernel = {
      url = "github:xddxdd/nix-cachyos-kernel/release";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    freesmlauncher = {
      url = "github:FreesmTeam/FreesmLauncher?ref=3.0.0";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    determinate-nix = {
      url = "github:DeterminateSystems/nix-src?ref=v3.25.0";
      inputs.nixpkgs-regression.url = "github:nix-systems/empty";
      inputs.nixpkgs-23-11.url = "github:nix-systems/empty";
      inputs.flake-parts.url = "github:nix-systems/empty";
      inputs.git-hooks-nix.url = "github:nix-systems/empty";
    };
    # Personal packages
    arkivist = {
      url = "git+https://git.ataraxiadev.com/ataraxiadev/arkivist?ref=refs/tags/v0.5.1";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    cadence = {
      url = "git+https://git.ataraxiadev.com/ataraxiadev/cadence?ref=refs/tags/v0.2.0";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    quadpin = {
      url = "git+https://git.ataraxiadev.com/ataraxiadev/quadpin?ref=refs/tags/v1.0.1";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };
  outputs =
    {
      self,
      nixpkgs,
      arkivist,
      cadence,
      determinate-nix,
      freesmlauncher,
      nix-cachyos-kernel,
      quadpin,
      ...
    }:
    let
      forAllSystems =
        f:
        builtins.foldl'
          (
            acc: system:
            acc // (nixpkgs.lib.mapAttrs (key: value: (acc.${key} or { }) // { ${system} = value; }) (f system))
          )
          { }
          [
            "x86_64-linux"
            "aarch64-linux"
          ];
    in
    forAllSystems (
      system:
      let
        pkgs = import nixpkgs { inherit system; };
        inherit (pkgs.lib) callPackageWith;

        # niks3's default retry window is only a few seconds. CI pushes can
        # hit a transient S3/nginx error, so give them a longer window and
        # keep the number of parallel part uploads modest.
        niks3Ci = pkgs.writeShellScriptBin "niks3" ''
          set -euo pipefail
          if [ "''${1:-}" = "push" ]; then
            shift
            exec ${pkgs.niks3}/bin/niks3 push \
              --retry-timeout 10m \
              --max-concurrent-uploads 8 \
              "$@"
          fi
          exec ${pkgs.niks3}/bin/niks3 "$@"
        '';

        # The module set for a CachyOS kernel, mirroring upstream's
        # kernel-cachyos/packages.nix: `linuxKernel.packagesFor` extended
        # with CachyOS's zfs fork, then wrapped by `kernelModuleLLVMOverride`
        # (inside the wrap, so the zfs module build also gets the Clang+LTO
        # fixes). This is what NixOS's `boot.zfs.package` consumes as
        # `config.boot.kernelPackages.zfs_cachyos`.
        kernelPackages =
          kernel:
          let
            helpers = pkgs.callPackage "${nix-cachyos-kernel.outPath}/helpers.nix" { };
            # Toolchain flags for out-of-tree module builds, in the same
            # shape nixpkgs' kernel packages sets use (pkgs/top-level/
            # linux-kernels.nix): kernel.commonMakeFlags plus KBUILD_OUTPUT.
            # zfs's genericBuild turns these into KERNEL_${f} configure
            # flags; without them its kernel tests and module build run
            # kbuild with the default CC (`gcc`), which does not exist in
            # the Clang+LTO stdenv, and configure fails with "checking
            # whether CONFIG_MODULES is defined... no".
            zfsModuleMakeFlags = kernel.commonMakeFlags ++ [
              "KBUILD_OUTPUT=${kernel.dev}/lib/modules/${kernel.modDirVersion}/build"
            ];
            # Same expression and pinned source CachyOS upstream uses
            # (zfs-cachyos/version.json: CachyOS/zfs fork, 2.4.4).
            # All latest-family kernels use zfsVariant = "linux-cachyos".
            # `callPackage` is scope-extended so that nixpkgs' zfs
            # genericBuild picks up `kernelModuleMakeFlags` from it (the
            # upstream wrapper file only forwards `kernel` itself).
            zfsCachyos = pkgs.callPackage "${nix-cachyos-kernel.outPath}/zfs-cachyos" {
              inputs = {
                nixpkgs = {
                  outPath = nixpkgs.outPath;
                };
              };
              variant = "linux-cachyos";
              callPackage = callPackageWith (pkgs // { kernelModuleMakeFlags = zfsModuleMakeFlags; });
            };
          in
          helpers.kernelModuleLLVMOverride (
            (pkgs.linuxKernel.packagesFor kernel).extend (
              _final: _prev: {
                zfs_cachyos = zfsCachyos.override { kernel = kernel; };
              }
            )
          );

        jdks = [
          pkgs.temurin-jre-bin-8
          pkgs.temurin-jre-bin-17
          pkgs.temurin-jre-bin-21
          pkgs.temurin-jre-bin-25
        ];

        built = {
          # Oldest CPU I care about: Ivy Bridge. Upstream has no ivybridge
          # processorOpt, so keep the x86-64-v2 Kconfig and append
          # -march=ivybridge last via KCFLAGS.
          cachyos-kernel-server = nix-cachyos-kernel.packages.${system}.linux-cachyos-server-lto.override {
            processorOpt = "x86_64-v2";
            extraMakeFlags = [ "KCFLAGS=-march=ivybridge" ];
            bbr3 = true;
          };
          cachyos-kernel-x86_64-v3 =
            nix-cachyos-kernel.packages.${system}.linux-cachyos-latest-lto-x86_64-v3.override
              {
                bbr3 = true;
              };
          cachyos-kernel-zen5 =
            nix-cachyos-kernel.packages.${system}.linux-cachyos-latest-lto-zen4.override
              {
                pname = "linux-cachyos-latest-lto-zen5";
                # Upstream lacks a zen5 variant. Keep the zen4 Kconfig and
                # append -march=znver5 last via KCFLAGS, overriding the
                # -march=znver4 added by arch/x86/Makefile.
                extraMakeFlags = [ "KCFLAGS=-march=znver5" ];
                bbr3 = true;
              };

          # The kernel together with its out-of-tree module set.
          # `kernelModuleLLVMOverride` fixes the compilation of some
          # out-of-tree modules with Clang+LTO kernels.
          kernelPackages-server = kernelPackages built.cachyos-kernel-server;
          kernelPackages-x86_64-v3 = kernelPackages built.cachyos-kernel-x86_64-v3;
          kernelPackages-zen5 = kernelPackages built.cachyos-kernel-zen5;

          # CachyOS's zfs fork built as a module against each kernel. These
          # are the derivations exposed by the module sets as
          # `zfs_cachyos` (see kernelPackages above), listed as standalone
          # packages so CI pre-builds them.
          zfs-cachyos-server = built.kernelPackages-server.zfs_cachyos;
          zfs-cachyos-x86_64-v3 = built.kernelPackages-x86_64-v3.zfs_cachyos;
          zfs-cachyos-zen5 = built.kernelPackages-zen5.zfs_cachyos;

          inherit (cadence.packages.${system}) cadence;
          quadpin = quadpin.packages.${system}.quadpin.overrideAttrs (oa: {
            nativeBuildInputs = oa.nativeBuildInputs or [ ] ++ [ pkgs.pkg-config ];
            buildInputs = oa.buildInputs or [ ] ++ [ pkgs.aws-lc ];
          });
          arkivist-unwrapped = arkivist.packages.${system}.arkivist-unwrapped.overrideAttrs (oa: {
            nativeBuildInputs = oa.nativeBuildInputs or [ ] ++ [ pkgs.pkg-config ];
            buildInputs = oa.buildInputs or [ ] ++ [
              pkgs.aws-lc
              pkgs.zstd
            ];
          });
          arkivist = arkivist.packages.${system}.arkivist.override {
            inherit (built) arkivist-unwrapped;
            inherit jdks;
          };

          # The package attribute name differs from the input name here.
          determinate-nix = determinate-nix.packages.${system}.nix;
          freesmlauncher = freesmlauncher.packages.${system}.freesmlauncher.override {
            inherit jdks;
          };

          # OBS without browser support to save some space.
          obs-studio = pkgs.obs-studio.override { browserSupport = false; };
        };

        # The package set exposed as flake `packages`. The raw kernelPackages
        # sets stay out of it: nix-fast-build traverses attrsets and would
        # try to evaluate/build every out-of-tree module in nixpkgs.
        packages = {
          inherit (built)
            arkivist
            cachyos-kernel-server
            cachyos-kernel-x86_64-v3
            cachyos-kernel-zen5
            cadence
            determinate-nix
            freesmlauncher
            obs-studio
            quadpin
            zfs-cachyos-server
            zfs-cachyos-x86_64-v3
            zfs-cachyos-zen5
            ;
        };

        # Everything the overlay exposes, per system: the packages plus the
        # kernel/module set.
        legacyPackages = packages // {
          cachyosKernels = {
            linux-cachyos-server-lto = built.cachyos-kernel-server;
            linux-cachyos-latest-lto-x86_64-v3 = built.cachyos-kernel-x86_64-v3;
            linux-cachyos-latest-lto-zen5 = built.cachyos-kernel-zen5;
            linuxPackages-cachyos-server-lto = built.kernelPackages-server;
            linuxPackages-cachyos-latest-lto-x86_64-v3 = built.kernelPackages-x86_64-v3;
            linuxPackages-cachyos-latest-lto-zen5 = built.kernelPackages-zen5;
          };
        };
      in
      {
        inherit packages legacyPackages;

        devShells.default = pkgs.mkShellNoCC {
          packages = [
            pkgs.jq
            pkgs.nix-fast-build
            niks3Ci
          ];
        };
      }
    )
    // {
      overlays = {
        # All packages are fixed derivations built by this repository, so
        # they are *not* re-derived against the consumer's nixpkgs.
        #
        # NOTE: the attributes are inherited explicitly on purpose. Simply
        # returning `self.legacyPackages.<system>` wholesale (or shuffling
        # it via mapAttrs/removeAttrs) makes the consumer's stdenv booter
        # recurse infinitely.
        default = final: prev: {
          inherit (self.legacyPackages.${prev.stdenv.hostPlatform.system})
            arkivist
            cachyosKernels
            cadence
            determinate-nix
            freesmlauncher
            obs-studio
            quadpin
            zfs-cachyos-server
            zfs-cachyos-x86_64-v3
            zfs-cachyos-zen5
            ;
        };
      };
      # Expose NixOS modules (from inputs and this repository).
      nixosModules = {
        cadence = cadence.nixosModules.default;
        podman-zfs-shim = ./nixos/podman-zfs-shim.nix;
      };
      homeManagerModules = {
        cadence = cadence.homeManagerModules.default;
      };
    };
}
