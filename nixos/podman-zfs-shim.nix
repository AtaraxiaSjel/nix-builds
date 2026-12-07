# Keeps podman on the derivation that cache.nixos.org serves.
#
# nixos/modules/virtualisation/podman/default.nix runs
# `pkg.override { extraPackages = ... config.boot.zfs.package; }`, and podman
# bakes extraPackages into its own installPhase via passthru.binPath. With zfs
# coming from this repository that store path changes on every kernel bump, so
# podman is rebuilt from source each time even though it only needs the `zfs`
# CLI on PATH at runtime. This module diverts extraPackages into a trivial
# wrapper instead.
#
# The nixpkgs module contract is checked at evaluation time: changing the
# arguments passed to `override`, dropping `extraPackages`, or no longer
# calling `override` at all fails the build instead of silently losing PATH
# entries. Hosts whose zfs is nixpkgs' own are left untouched: the stock
# module already resolves to a cached derivation there.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  # Arguments the podman NixOS module currently forwards to `podman.override`.
  # Anything else means the shim has to be reviewed.
  expectedArgs = [
    "extraPackages"
    "extraRuntimes"
  ];

  # The podman derivation only changes with `config.boot.zfs.package`. When that
  # is nixpkgs' own zfs, the stock module already resolves to the variant Hydra
  # builds (nixos/tests/podman covers both), so the shim would only add a local
  # wrapper and an extra failure surface. Keep the stock behaviour there.
  shimNeeded =
    (config.boot.supportedFilesystems.zfs or false)
    && (toString config.boot.zfs.package) != (toString pkgs.zfs);

  wrapPodman =
    args:
    let
      unknownArgs = lib.subtractLists expectedArgs (builtins.attrNames args);
      base = pkgs.podman.override (removeAttrs args [ "extraPackages" ]);
      extraPackages = args.extraPackages or [ ];
      extraBinPath = lib.makeBinPath extraPackages;
    in
    if unknownArgs != [ ] then
      throw ''
        podman-zfs-shim: virtualisation.podman.package received unknown override
        arguments: ${lib.concatStringsSep ", " unknownArgs}.
        Re-read nixos/modules/virtualisation/podman/default.nix and update
        expectedArgs, otherwise PATH entries may be dropped silently.
      ''
    else if !(args ? extraPackages) then
      throw ''
        podman-zfs-shim: virtualisation.podman.package no longer passes
        extraPackages to podman.override. The shim is inert; update or remove it.
      ''
    else if
      (config.boot.supportedFilesystems.zfs or false)
      && !(builtins.elem config.boot.zfs.package extraPackages)
    then
      throw ''
        podman-zfs-shim: zfs is enabled but config.boot.zfs.package is no longer
        part of extraPackages. Either nixpkgs fixed this upstream (remove the
        shim) or the module changed; re-check it before disabling the shim.
      ''
    else
      pkgs.symlinkJoin {
        inherit (base) pname version meta;
        paths = [ base ];
        nativeBuildInputs = [ pkgs.makeWrapper ];
        postBuild = ''
          wrapProgram $out/bin/podman --prefix PATH : ${extraBinPath}
        '';
        passthru = base.passthru // {
          # Mirrors what the podman derivation itself would expose.
          binPath = lib.concatStringsSep ":" (
            builtins.filter (s: s != "") [
              extraBinPath
              base.passthru.binPath
            ]
          );
          podmanZfsShim = true;
        };
      }
      // {
        man = base.man;
      };
in
{
  config = lib.mkIf (config.virtualisation.podman.enable && shimNeeded) {
    virtualisation.podman.package = pkgs.podman // {
      override = wrapPodman;
    };

    assertions = [
      {
        assertion = config.virtualisation.podman.package.passthru.podmanZfsShim or false;
        message = ''
          podman-zfs-shim: virtualisation.podman.package is not produced by the
          shim: the option no longer goes through `.override`, or another module
          replaced the package. Re-check
          nixos/modules/virtualisation/podman/default.nix and the podman
          configuration on this host, then update or remove the shim.
        '';
      }
    ];
  };
}
