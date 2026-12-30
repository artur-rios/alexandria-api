#!/usr/bin/env bash
# The `lint-and-test` check: the steps of ci.yml's `check` job ("fmt, clippy, test"), in the same order.
# yggdrasil.yml runs it in the pinned stable Rust image from the repository's root.
#
# The workflow installed the ffmpeg development libraries with apt and the toolchain (with rustfmt and clippy)
# with dtolnay/rust-toolchain; here the image is the toolchain (pinned in yggdrasil.yml; `stable` was 1.99.1
# then), the libraries come from ci/apt-packages.sh (as root, which is how the agents run checks), and the two
# components are added with rustup. Swatinem/rust-cache's counterpart is yggdrasil's package cache
# (ci/lib/rust.sh's rust_cache): Cargo's downloads and, through sccache, the dependencies' compiled crates are
# kept between runs when the agent has one.
#
# The dependencies are compiled twice per run, and that is Cargo, not a difference of flags: clippy's pass only checks
# (rustc --emit=metadata, no code), and Cargo never reuses those for the test build, which needs the code too. Both
# passes run with the same RUSTFLAGS and profile settings, so the build scripts and proc-macros they share are built
# once. With the package cache, sccache serves the dependencies of both passes from the cache instead.
set -euo pipefail

# The repository's root, wherever this is run from.
cd "$(dirname "${BASH_SOURCE[0]}")/.."

# shellcheck source=ci/apt-packages.sh
. ci/apt-packages.sh
# shellcheck source=ci/lib/rust.sh
. ci/lib/rust.sh

# Fail the build on any warning rather than letting drift accumulate: the tree is warning-free, so a new warning
# is a new regression.
export CARGO_TERM_COLOR=always
export RUSTFLAGS="-D warnings"

# Every run builds its target directory from scratch (see above), so incremental compilation only costs here: it
# writes a cache of every workspace crate's query results that no later run reads back. (sccache needs it off too.)
export CARGO_INCREMENTAL=0

# The dev profile (which `cargo test`'s test profile inherits) emits full debuginfo, which nothing here reads: a
# failing test's backtrace needs only file and line, and line tables keep those. Full debuginfo is most of the
# bytes of every test binary, each of which carries the whole dependency graph, so it is what their links spend
# their time on. Set here rather than in Cargo.toml so a debugger on a developer's machine keeps its variables;
# clippy's pass does no code generation, so only the test build is affected.
export CARGO_PROFILE_DEV_DEBUG=line-tables-only

# ffmpeg-next's underlying ffmpeg-sys-next crate needs the ffmpeg C development libraries at build time (and clang
# for bindgen): the first system dependency this workspace has needed.
ensure_packages \
  libavformat-dev libavcodec-dev libavutil-dev \
  libavfilter-dev libavdevice-dev libswscale-dev \
  libswresample-dev pkg-config clang

rustup component add clippy rustfmt

# The yggdrasil package cache, when there is one: Cargo's downloads and sccache's compiled crates.
rust_cache

# Formatting first: it is the cheapest gate and its failures are the least interesting to read past.
cargo fmt --all -- --check

# `--locked` on every step that resolves dependencies: build with Cargo.lock as committed and fail if it does not
# match Cargo.toml, rather than quietly resolving a new one. Otherwise a pull request that changes only the manifest
# passes here and leaves the lock stale on develop.
#
# `--all-targets` so the lint pass covers tests and benches, not just the libraries: most of the workspace's
# code lives in its tests.
cargo clippy --locked --workspace --all-targets -- -D warnings

cargo test --locked --workspace
