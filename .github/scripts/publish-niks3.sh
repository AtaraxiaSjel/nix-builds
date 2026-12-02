#!/usr/bin/env bash
# Backfill and verify niks3 for the selected package outputs.
#
# A no-op `niks3 push` of a closure already in niks3 calls the server's
# present/exists check, which touches the closure's updated_at. That refreshes
# the 45-day GC age without uploading anything. Pulls do not touch it.
set -euo pipefail

packages_json="${1:?usage: publish-niks3.sh <packages-json>}"
: "${NIKS3_SERVER_URL:?NIKS3_SERVER_URL is required}"
: "${CACHIX_PUBLIC_KEY:?CACHIX_PUBLIC_KEY is required}"

system="$(nix eval --raw --impure --expr 'builtins.currentSystem')"
mapfile -t packages < <(jq -r '.[]' <<<"$packages_json")

outs=()
for pkg in "${packages[@]}"; do
  outs+=("$(nix eval --raw ".#packages.${system}.${pkg}.outPath")")
done

if ((${#outs[@]} == 0)); then
  echo "::error::no output paths selected" >&2
  exit 1
fi

cfg="$(curl -fsS --max-time 30 "${NIKS3_SERVER_URL}/api/cache-config")"
substituter="$(jq -r '.substituter_url // empty' <<<"$cfg")"
public_keys="$(jq -r '(.public_keys // []) | join(" ")' <<<"$cfg")"
if [[ -z "$substituter" ]]; then
  echo "::error::niks3 does not expose a read path" >&2
  exit 1
fi
if [[ -z "$public_keys" ]]; then
  echo "::error::niks3 returned no public keys" >&2
  exit 1
fi

# `arkivist` (and potentially other wrappers) contains a reference to its own
# store path. Nix's `nix path-info --store <binary-cache>` and
# `nix store verify --store <binary-cache>` report such a path as invalid,
# even though the read proxy can serve it and `nix build` can substitute it.
# Use the consumer-facing operation as the fallback: substitute from niks3
# only (no Cachix/cache.nixos.org), with nothing built locally.
substitute_from_niks3() {
  local out="$1"
  nix build --no-link --max-jobs 0 \
    --option substituters "$substituter" \
    --option trusted-public-keys "$public_keys" \
    "$out"
}

present=()
missing=()
for out in "${outs[@]}"; do
  if nix path-info -r --store "$substituter" "$out" >/dev/null 2>&1; then
    present+=("$out")
  elif substitute_from_niks3 "$out"; then
    # Self-referential path that path-info cannot express; the successful
    # substitution from niks3 is the stronger check.
    present+=("$out")
  else
    missing+=("$out")
  fi
done

echo "niks3: ${#present[@]} closure(s) present, ${#missing[@]} missing (of ${#outs[@]})"

if ((${#present[@]})); then
  # `nix path-info --store <read-proxy>` only proves that narinfos are
  # readable. The niks3 client does its own present/closure check; a path can
  # have a narinfo in S3 but no live closure row (e.g. after a partial or
  # failed push). Such a path is then resolved from the local store, where it
  # does not exist, and the whole push aborts. Push one path at a time and
  # queue any rejected path for the normal substitution + --verify-s3-integrity
  # backfill instead.
  for out in "${present[@]}"; do
    if niks3 push --server-url "$NIKS3_SERVER_URL" "$out"; then
      continue
    fi
    echo "::warning::no-op niks3 push rejected $out; queuing it for backfill"
    missing+=("$out")
  done
fi

backfill() {
  local -a paths=("$@")
  ((${#paths[@]})) || return 0
  local attempt
  for attempt in 1 2 3; do
    # Do not use `nix copy --from Cachix`: that requires the *entire* closure
    # to exist in Cachix. Cachix deliberately does not store paths already in
    # cache.nixos.org (glibc, gcc-lib, ...), so copying a closure from it
    # fails. `nix build` falls back to the default substituters
    # (cache.nixos.org) while `--max-jobs 0` guarantees nothing is built
    # locally.
    if nix build --no-link --max-jobs 0 \
      --extra-substituters https://ataraxia-builds.cachix.org \
      --extra-trusted-public-keys "$CACHIX_PUBLIC_KEY" \
      "${paths[@]}"; then
      break
    fi
    if ((attempt == 3)); then
      echo "::error::substituting closures from Cachix/cache.nixos.org failed after $attempt attempts" >&2
      return 1
    fi
    echo "::warning::substitution failed (attempt $attempt/3), retrying"
    sleep $((attempt * 10))
  done
  niks3 push --server-url "$NIKS3_SERVER_URL" \
    --retry-timeout 30m \
    --max-concurrent-uploads 4 \
    --verify-s3-integrity \
    "${paths[@]}"
}

if ((${#missing[@]})); then
  backfill "${missing[@]}"
fi

# Verify every path of every closure exactly once. `nix path-info -r` only
# checks narinfo presence; the actual NAR hashes and signatures are checked by
# `nix store verify`. Passing the deduplicated closure paths via --stdin
# avoids re-downloading shared dependencies (glibc, Qt, JDK, ...) for each of
# the package roots. If the aggregate check fails, fall back to per-output
# `-r` checks to identify which closures need re-backfilling.
all_paths=()
failed=()
for out in "${outs[@]}"; do
  if ! closure="$(nix path-info -r --store "$substituter" "$out")"; then
    if substitute_from_niks3 "$out"; then
      # Self-referential path; the successful substitution from niks3
      # verifies the full closure without relying on the broken path-info.
      continue
    fi
    failed+=("$out")
    continue
  fi
  while IFS= read -r path; do
    [[ -n "$path" ]] && all_paths+=("$path")
  done <<<"$closure"
done

if ((${#all_paths[@]} == 0)); then
  echo "::error::no store paths found in any closure" >&2
  exit 1
fi

if ! printf '%s\n' "${all_paths[@]}" | sort -u | \
  nix store verify --stdin --store "$substituter" \
    --trusted-public-keys "$public_keys"; then
  echo "::warning::aggregate closure verification failed; locating affected outputs" >&2
  failed=()
  for out in "${outs[@]}"; do
    if nix path-info -r --store "$substituter" "$out" >/dev/null; then
      if ! nix store verify -r --store "$substituter" \
        --trusted-public-keys "$public_keys" "$out"; then
        failed+=("$out")
      fi
    elif ! substitute_from_niks3 "$out"; then
      failed+=("$out")
    fi
  done
fi

if ((${#failed[@]})); then
  echo "::warning::re-backfilling ${#failed[@]} closure(s) that failed verification"
  backfill "${failed[@]}"
  for out in "${failed[@]}"; do
    if nix path-info -r --store "$substituter" "$out" >/dev/null; then
      nix store verify -r --store "$substituter" \
        --trusted-public-keys "$public_keys" "$out"
    else
      substitute_from_niks3 "$out"
    fi
  done
fi

echo "niks3: all ${#outs[@]} package output(s) and their closures verified"
