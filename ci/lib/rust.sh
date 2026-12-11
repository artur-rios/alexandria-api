# shellcheck shell=bash
# Sourced by ci/lint-and-test.sh, not run on its own: the yggdrasil package cache for Rust (rust_cache, after
# mosaic-ui's ci/lib/rust.sh) and pinned release downloads (fetch_pinned). Everything here is optional: where
# yggdrasil gives no cache (your own machine, an agent without one) the check behaves as before.

# sccache, pinned: the release's x86_64 musl build, checked against the SHA-256 the release publishes.
SCCACHE_VERSION=0.21.0
SCCACHE_SHA256=178e37c0b0d48f8f95f72b6ea9e1f2c1327be93822dc98de36d25c851dc65c80 # sccache-v0.21.0-x86_64-unknown-linux-musl.tar.gz

# fetch_pinned <url> <sha256> <file name>: prints the path of the file at <url>, checked against <sha256>. With
# YGG_DOWNLOAD_CACHE set, it is kept there under <file name> (which carries its version) and checked again every
# time it is used; without it, it is downloaded into a temporary directory. A file that does not match fails.
fetch_pinned() {
  local url=$1 sha256=$2 name=$3 directory file
  if [ -n "${YGG_DOWNLOAD_CACHE:-}" ]; then
    directory=$YGG_DOWNLOAD_CACHE
    mkdir -p "$directory"
  else
    directory=$(mktemp -d)
  fi
  file=$directory/$name
  if [ ! -f "$file" ] || ! echo "$sha256  $file" | sha256sum --check --strict --status; then
    curl --fail --silent --show-error --location --retry 3 -o "$file.part" "$url"
    mv "$file.part" "$file"
  fi
  if ! echo "$sha256  $file" | sha256sum --check --strict --status; then
    echo "ci/lib/rust.sh: $name does not match its pinned checksum" >&2
    rm -f "$file"
    return 1
  fi
  echo "$file"
}

# rust_cache: uses the package cache yggdrasil gives a check (its docs/setup.md, "Package caches"):
#   YGG_CARGO_CACHE  $CARGO_HOME/registry and git become links into it: the crates Cargo downloads are kept.
#   SCCACHE_DIR      sccache (pinned) becomes Cargo's RUSTC_WRAPPER, keeping the dependencies' compiled crates there
#                    (CARGO_INCREMENTAL=0: sccache can't cache an incremental build). Its server stops when the
#                    script exits (rust_cache_stop, from the EXIT trap), writing its statistics to the log.
# Call it after CARGO_HOME is known (the Rust image sets it) and before the first cargo command. A script that sets
# its own EXIT trap afterwards calls rust_cache_stop from it.
rust_cache() {
  if [ -n "${YGG_CARGO_CACHE:-}" ]; then
    local cargo_home=${CARGO_HOME:-$HOME/.cargo} part
    mkdir -p "$cargo_home"
    for part in registry git; do
      mkdir -p "$YGG_CARGO_CACHE/$part"
      if [ ! -L "$cargo_home/$part" ]; then
        rm -rf "${cargo_home:?}/$part"
        ln -s "$YGG_CARGO_CACHE/$part" "$cargo_home/$part"
      fi
    done
  fi
  if [ -n "${SCCACHE_DIR:-}" ]; then
    local archive sccache_home
    archive=$(fetch_pinned \
      "https://github.com/mozilla/sccache/releases/download/v$SCCACHE_VERSION/sccache-v$SCCACHE_VERSION-x86_64-unknown-linux-musl.tar.gz" \
      "$SCCACHE_SHA256" "sccache-v$SCCACHE_VERSION-x86_64-unknown-linux-musl.tar.gz")
    sccache_home=$(mktemp -d)
    tar -xzf "$archive" -C "$sccache_home" --strip-components=1 \
      "sccache-v$SCCACHE_VERSION-x86_64-unknown-linux-musl/sccache"
    RUST_CACHE_SCCACHE=$sccache_home/sccache
    RUSTC_WRAPPER=$RUST_CACHE_SCCACHE
    CARGO_INCREMENTAL=0
    SCCACHE_IDLE_TIMEOUT=0
    export RUSTC_WRAPPER CARGO_INCREMENTAL SCCACHE_IDLE_TIMEOUT
    trap rust_cache_stop EXIT
  fi
}

# rust_cache_stop: stops the sccache server rust_cache started, if it started one.
rust_cache_stop() {
  if [ -n "${RUST_CACHE_SCCACHE:-}" ]; then
    "$RUST_CACHE_SCCACHE" --stop-server >&2 || true
  fi
}
