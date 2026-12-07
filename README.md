# nix-builds

A repository for building custom NixOS derivations and caching them to Cachix and personal niks3 caches for use in my home configuration.

This streamlines the process of maintaining pre-built packages that can be quickly deployed across systems without rebuilding from source.

## Branches

- `dev` (default): main development branch. It is not protected; commits that do not change `flake.*` (workflow/docs PRs) do not trigger the build. It can therefore contain commits that have not yet been verified by the full package build.
- `release`: updated only by CI, **if and only if all packages built successfully and their full closures were verified in niks3**. If a build or verification fails, `release` retains the last known-good lock. Manual runs (`workflow_dispatch`) on `dev` without a `packages` input act the same way: full package set, release gate applies. Runs with a `packages` subset are for retries only and never touch `release`.

Pipeline (GitHub Actions):

1. `update-flake.yml` — once a week: bumps `flake.lock`, pushes the update branch, and opens the PR.
2. `build.yml` — on every push that changes `flake.*`: builds `packages.*`, one package per runner (matrix), pushing to Cachix (and best-effort to niks3 as each build finishes). Kernel packages build first; `zfs-cachyos-*` wait for that stage and substitute the cached kernel `dev` output instead of compiling the same kernel again, after which a single `publish-niks3` job backfills anything missing from Cachix, verifies every selected output's full closure and signature in niks3, and no-op-pushes existing closures to refresh their GC age. On success it force-updates the `release` branch on `dev`; on failure it sends a Telegram notification instead. Manual runs (`workflow_dispatch`) can restrict the build to a comma-separated `packages` subset (retries; no release update) — leaving it empty gives a full build that can also update `release` when run on `dev`. Selecting a `zfs-cachyos-*` package also adds its kernel to the kernel stage.
3. `merge-update.yml` — after the build of the update branch succeeds, merges the PR with the GitHub App token (so the push to `dev` triggers `build.yml`) and dispatches the `dev` run if that push event did not arrive. The `dev` run re-verifies caches/niks3 for the merged commit and is what advances `release`.

## Caching and retention

- **Cachix (`ataraxia-builds`)** is the read/write build cache used by the runners. **niks3** (`https://nix-cache.ataraxiadev.com`) is the self-hosted S3 cache and the release gate.
- niks3 garbage-collects closures older than **45 days**. A `niks3 push` of a closure that already exists still calls `/api/closures/exists`, which updates the closure's `updated_at` (debounced to once per 10 minutes). This is what refreshes the 45-day clock; **pulls do not**.
- `publish-niks3` runs on every build and no-op-pushes all selected outputs, so the weekly build refreshes the retention window without re-uploading data. If a `flake.lock` does not change for more than 45 days, its closures can expire; use `niks3 pins create` / `niks3 push --pin` for permanent retention.
- The `release` branch is the stable ref for consumers; `dev` is the integration branch and may move ahead of the last verified lock.

## Release-pinned inputs

Inputs that should track a published *release* instead of a moving branch are pinned with a `?ref=<tag>` URL:

```nix
freesmlauncher = {
  url = "github:FreesmTeam/FreesmLauncher?ref=2.3.1";
  inputs.nixpkgs.follows = "nixpkgs";
};
```

The weekly workflow discovers them automatically (`.github/scripts/bump-input-pins.py` reads `nix flake metadata`) and bumps each pin: `github:` inputs to the repo's latest GitHub release, `git+https` inputs to the repo's newest tag — `flake.lock` alone cannot do this, because the ref lives in `flake.nix`.

Only refs that exist as a git **tag** are treated as release pins; branch pins such as `nix-cachyos-kernel`'s `?ref=release` are left untouched.

All inputs follow this repo's `nixpkgs`, so the whole repository is built against a single nixpkgs revision.

## Overlay

Everything this repo builds is exposed through a nixpkgs overlay:

```nix
# flake.nix of the consumer
inputs.nix-builds.url = "github:ataraxiasjel/nix-builds?ref=release";
```

```nix
# configuration.nix
{
  nixpkgs.overlays = [ inputs.nix-builds.overlays.default ];

  # CachyOS kernel (LTO) with its out-of-tree module set; the sets include
  # the CachyOS zfs fork as `zfs_cachyos`.
  boot.kernelPackages = pkgs.cachyosKernels.linuxPackages-cachyos-latest-lto-zen4;
  boot.zfs.package = config.boot.kernelPackages.zfs_cachyos;

  environment.systemPackages = [ pkgs.determinate-nix ];
  home.packages = [ pkgs.freesmlauncher ];
}
```

## NixOS modules

- `nixosModules.podman-zfs-shim` — keeps `virtualisation.podman` on the podman
  derivation served by cache.nixos.org. The upstream module bakes
  `config.boot.zfs.package` into `podman.override`, so with zfs from this repo
  every kernel or zfs bump would rebuild podman from source; the shim diverts
  those PATH entries into a trivial wrapper instead. It fails evaluation if
  the podman module contract changes (`override` arguments, `extraPackages`,
  zfs injection), rather than silently dropping PATH entries. Hosts with zfs
  from nixpkgs are left on the stock behaviour, where the podman variant is
  already cached.

  ```nix
  {
    imports = [ inputs.nix-builds.nixosModules.podman-zfs-shim ];
  }
  ```

## nixpkgs pinning

`nixpkgs` points at `nixpkgs-unstable`. `determinate-nix` (nix-src) is the one exception: it keeps its own nixpkgs, because nix only builds against its own nixpkgs
