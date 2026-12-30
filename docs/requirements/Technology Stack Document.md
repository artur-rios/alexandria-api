# Technology Stack Document — Alexandria

## 1. Purpose

This document is the **single source of truth for the technologies used to build
Alexandria** — the runtime platform, language, libraries, data storage,
cross-cutting concerns, and testing tools, together with the version each is
pinned to and the role it plays.

Every other document in this folder **references this document** for technical
choices instead of restating them, so that:

- The domain documents ([Vision](Vision%20Document.md),
  [System Requirements](System%20Requirements%20Document.md),
  [Use Case Specification](Use%20Case%20Specification%20Document.md)) stay focused
  on *what* the system does.
- The [Operations & Infrastructure Document](Operations%20%26%20Infrastructure%20Document.md)
  stays focused on the platform's structure and operations.
- The [Testing Specification Document](Testing%20Specification%20Document.md)
  stays focused on *how* to test.
- Technology versions and roles are maintained in exactly **one** place.

> **Rule:** when a technology choice changes, it changes here first. Other
> documents link to this one rather than duplicating the detail.

> **Version policy:** a crate's version is the requirement declared once in
> `[workspace.dependencies]` of the root `Cargo.toml`, which both crates inherit
> (`<crate>.workspace = true`), and that requirement is what the Version columns
> below record (`1` reads as "any 1.x"). The exact version built is the one
> `Cargo.lock` resolves, and CI builds with `--locked`. A tool that no file in
> this repository pins is recorded as **"not pinned"**.

---

## 2. Platform & Language

| Concern | Choice | Notes |
| --- | --- | --- |
| Runtime | **tokio** multi-thread async runtime | `tokio` `1`, feature `full`. `alexandria-ffi` builds one runtime the first time a call needs it; the C calls that reach the core block on it, and index and re-index runs are spawned on it. Nothing listens on a port: the HTTP server went in 0.7.0, and the core is only called in process. |
| Language | **Rust (edition 2021)** | minimum `rust-version` `1.94`, the floor set by sqlx 0.9. CI's `lint-and-test` check runs in the `rust:1.101.0-bookworm` image (`yggdrasil.yml`, pinned by digest). There is no `rust-toolchain` file. |
| Language features | `#![deny(unsafe_code)]` at the top of both crates | `alexandria-core` has no exception. `alexandria-ffi` allows it item by item (`#[allow(unsafe_code)]`), on each `#[no_mangle]` export and on the functions that dereference a caller's pointer. |
| Workspace | **Cargo workspace** (resolver 2), two library crates (the core and its C ABI) + tests | `alexandria-ffi` builds as `cdylib`, `staticlib` and `rlib`. See the [Operations & Infrastructure Document](Operations%20%26%20Infrastructure%20Document.md) §2.3 for layout |
| Release profile | `lto = true`, `codegen-units = 1` | set once, in the root `Cargo.toml` |

---

## 3. Libraries

| Package | Version | Used by | Role |
| --- | --- | --- | --- |
| **tokio** | `1` (`full`) | both crates | the runtime `alexandria-ffi` owns (§2); in the core, the blocking pool, async file I/O and the pause between retries of a busy write |
| **sqlx** | `0.9` (no default features; `runtime-tokio`, `sqlite`, `migrate`, `macros`, `chrono`, `uuid`) | both crates | async SQLite driver and connection pool; migrations. `alexandria-ffi` runs the few counts and listings it reads itself. |
| **uuid** | `1` (`v4`, `serde`) | both crates | public UUID identifiers for entities (`Uuid` v4); the FFI parses the ones a caller passes |
| **chrono** | `0.4` (`serde`) | alexandria-core | UTC timestamps (`DateTime<Utc>`) on catalog records and behind the `Clock` port; stored through sqlx's `chrono` feature |
| **serde** | `1` (`derive`) | alexandria-core | `Serialize` / `Deserialize` on the models the FFI answers with and on the settings read from `config.toml` |
| **serde_json** | `1` | both crates | JSON across the FFI boundary: `alexandria-ffi` parses the JSON arguments and writes every JSON answer. The core has it as a dev-dependency: its tests assert the JSON shape of the catalog types. |
| **base64** | `0.23` | alexandria-ffi | encodes a comic page's and a thumbnail's bytes into their JSON answer (`alexandria_comic_page`, `alexandria_file_thumbnail`) |
| **image** | `0.25` (no default features; `jpeg`, `png`, `webp`, `gif`, `bmp`, `tiff`) | alexandria-core | thumbnails (UC-40): decodes a still, a cover, a comic page or a video frame, downscales it and encodes the JPEG. The formats are the raster extensions the indexer classifies as images; SVG is refused. |
| **tracing** | `0.1` | both crates | structured log events (`error!`, `warn!`, `info!`, `debug!`); see §6 |
| **tracing-subscriber** | `0.3` (`env-filter`) | alexandria-ffi | writes those events to standard error at `logging.level`, installed by `alexandria_index_init`; see §6 |
| **thiserror** | `2` | alexandria-core | the typed domain error enum, `DomainError` |
| **toml** | `1` | alexandria-core | `config.toml` parsing; the `ALEXANDRIA_*` overrides are read by hand beside it |
| **cbindgen** | `0.29` | alexandria-ffi (build) | generates the C header consumed by Flutter FFI (`build.rs` writes `src/header.h`) |
| **sha2** | `0.11` | alexandria-core | SHA-256 of the bytes a text edit wrote back (FR-TX-03). Not on the scan path: indexing and re-index compute no hash (FR-FC-09, FR-FC-10). |
| **walkdir** | `3` | alexandria-core | recursive tree walk performed by the indexer (UC-01) |
| **futures-util** | `0.3` (no default features; `std`, `async-await`) | alexandria-core | `buffer_unordered`, the bounded-concurrency combinator the index and re-index walks are built on (FR-FC-08) |

The crates only the tests use (`tempfile`, `little_exif`) are in §7, with the
tests' own use of `tracing-subscriber`.

Blocking filesystem work — the tree walk, each entry's `stat`, and every
metadata parse in §3.1 — is dispatched to Tokio's blocking pool via
`spawn_blocking` rather than run on a runtime worker. That is both what keeps
reads answerable during a scan (FR-FC-08) and what makes the concurrency bound
buy real parallelism instead of interleaved waiting.

Input validation is **hand-written** per command handler (a `validate_*`
function beside the handler it guards, unit-tested against its own table of
rejected inputs) rather than derived from a validation crate. The rules are
invariants of the stored value — no leading/trailing whitespace, no NUL that
would truncate at the FFI boundary, byte-length caps — and keeping them as plain
functions is what lets every handler that stores the value call the same code.

The FFI contract is defined by §5 of the
[System Requirements Document](System%20Requirements%20Document.md) and the
doc comment on each `extern "C"` function, which cbindgen carries into the C
header.

### 3.1 Metadata extraction (FR-FC-25)

Prefilling a file's subtype metadata at first index needs one reader per family
of formats. Each is best-effort: a parse failure leaves the fields empty and
never fails the file's indexing. All of them are used by `alexandria-core`.

| Package | Version | Used for | Notes |
| --- | --- | --- | --- |
| **lofty** | `0.26` | audio tags (title, artist, album, year, genre, track, albumArtist), duration, and the embedded front cover served as the thumbnail | pure Rust, no system dependency |
| **kamadak-exif** | `0.6` | image EXIF (title, pixel dimensions) | raw EXIF dimensions; `Orientation` is not applied |
| **lopdf** | `0.48` | PDF metadata and page count | pure Rust |
| **epub** | `2.1.6` | EPUB metadata (title, author) | EPUB is reflowable, so it never yields a page count |
| **zip** | `9` | comic archive metadata and page count (CBZ) | finds `ComicInfo.xml` when present and counts the image entries; also reads a page's bytes for UC-39 |
| **quick-xml** | `0.43` | parsing a comic archive's `ComicInfo.xml` (title, series, issue number) | — |
| **ffmpeg-next** | `9` | video duration, resolution, container metadata; also the frame a video's thumbnail is made from (UC-40) | **the one system dependency in the graph** — needs the ffmpeg C dev libraries, `pkg-config`, and `clang` present at build time. See [CONTRIBUTING.md](../../CONTRIBUTING.md#prerequisites) for the per-platform install. |

---

## 4. Data Storage

| Concern | Choice |
| --- | --- |
| Catalog database | **SQLite** — embedded, file-based, ships with the desktop bundle; stores catalog metadata, collections, bookmarks, watchlists, reading lists, and deletion state. No credential: the core has no login (migration 30 deleted what older catalogs stored). |
| Connection configuration | path from `config.toml` / env override; a single connection pool sized for a single-user workload (at most 8 connections). **WAL journal mode**, so reads proceed against a snapshot while an indexing run writes (FR-FC-08); sqlx leaves the journal mode alone by default, so this is set explicitly at pool construction. Every explicit transaction begins `IMMEDIATE`: they all write, and a deferred transaction that reads first gets an un-retryable `SQLITE_BUSY` when it tries to upgrade under contention. |
| Foreign keys | enforced — sqlx sets `PRAGMA foreign_keys = ON` per connection. The subtype tables cascade from `files`; `watch_progress`, `reading_progress`, and the two `collection_id` columns declare no foreign key (SQLite cannot add one via `ALTER TABLE`), so their cleanup is explicit in the repositories. |
| Migrations | **sqlx migrate**; migrations live in `crates/alexandria-core/migrations` and run when the core is initialized (`alexandria_index_init`). |
| Same engine in tests | yes — every environment including tests uses an on-disk or in-memory SQLite database; see the [Testing Specification Document](Testing%20Specification%20Document.md). |

The core stores **only metadata and a reference to the file on disk** — its
path, size, and modification time — never file bytes. Markdown and text file
content is edited in place on disk.

---

## 5. Data Access

| Concern | Choice | Version |
| --- | --- | --- |
| Database access | **sqlx** — async; queries are SQL strings bound at run time (`sqlx::query`, `query_as`, `query_scalar`), not the compile-time-checked macros | `0.9` |
| Migrations | **sqlx migrate** — `sqlx::migrate!` embeds the migration files in the library at build time | `0.9` |
| Naming convention | snake_case tables/columns; repository methods named after the Command/Query they back | — |

Access pattern: a **repository module per aggregate** in `alexandria-core`,
exposing async methods invoked by Command/Query handlers. The repository boundary
is what makes the domain testable — handlers depend on repository *traits*, so
unit tests substitute in-memory fakes (see the
[Testing Specification Document](Testing%20Specification%20Document.md) §6.2).

---

## 6. Cross-Cutting Technologies

| Concern | Technology | Version | How it is used |
| --- | --- | --- | --- |
| Input validation | hand-written `validate_*` functions in alexandria-core | — | one function per validated value, called by the handler (see §3) |
| Logging | **tracing** | `0.1` | both crates emit structured events, and `alexandria_index_init` installs the **tracing-subscriber** (`0.3`) that writes them to standard error at `logging.level`. See the [Operations & Infrastructure Document](Operations%20%26%20Infrastructure%20Document.md) §4 |
| Error / result model | typed domain errors via **thiserror**; `Result<T, E>` everywhere | `2` | commands/queries return `Result<T, DomainError>`; the FFI layer maps `DomainError` to each call family's status codes |
| API documentation | System Requirements Document §5 + rustdoc on each `extern "C"` function | — | the FFI calls table is the contract; cbindgen carries the doc comments into the C header (see §3). |
| Configuration | **toml** + env overrides | `1` | `config.toml` read when the core is initialized; the `ALEXANDRIA_*` env namespace overrides keys |
| Content hashing | **sha2** (SHA-256) | `0.11` | verifying and recording the bytes a text edit wrote back (FR-TX-03); indexing and re-index detect change from size and modification time instead (FR-FC-09, FR-FC-10) |

---

## 7. Testing Technologies

These are the technologies mandated for tests. **How** they are applied (naming,
structure, coverage, the per-unit workflow) is defined in the
[Testing Specification Document](Testing%20Specification%20Document.md); this
section is the canonical list of the tools and versions.

| Concern | Technology | Version | How it is used |
| --- | --- | --- | --- |
| Test framework | Rust built-in `#[test]`; `#[tokio::test]` for async tests | — (std); tokio `1` | unit and integration tests in the standard cargo layout |
| Test runner / SDK | **cargo test** | the toolchain's (§2) | runs the full suite; CI runs `cargo test --locked --workspace` |
| Formatting and lints | **rustfmt**, **clippy** | the toolchain's (§2) | CI's `lint-and-test` check (`ci/lint-and-test.sh`) runs `cargo fmt --all -- --check` and `cargo clippy --locked --workspace --all-targets -- -D warnings` before the tests, with `RUSTFLAGS="-D warnings"` |
| Coverage | **cargo-tarpaulin** | not pinned | optional line/branch coverage reporting, run by hand; CI neither installs nor runs it |
| Mocking / test doubles | hand-written trait fakes | — | repository traits faked in unit tests (`crates/alexandria-core/tests/common/mod.rs`). No mocking crate is in the manifests; the Testing Specification §6.2 says which one may be added. |
| Test data generation | factory and builder helpers in `crates/alexandria-core/tests/common/mod.rs` | — | builders for entities and commands |
| Integration dependencies | on-disk or in-memory SQLite; temp-dir filesystem fakes through **tempfile** | `3` | see the Testing Specification §7.2 |
| Fixture files | **little_exif** | `0.6` | writes EXIF into the JPEGs the image-metadata tests read. The readers in §3 and §3.1 (`image`, `lofty`, `lopdf`, `zip`, `ffmpeg-next`) also build the fixtures of the tests. |
| Log capture | **tracing-subscriber** | `0.3` (`env-filter`) | also a dev-dependency of `alexandria-core`: shows the indexer's warnings in `tests/throughput.rs` and counts queries in `tests/browse_batching.rs` |
| CI system packages | ffmpeg's C development libraries, `pkg-config`, `clang` | the image's (Debian bookworm) | installed with apt by `ci/apt-packages.sh` when the image lacks them |
| Performance measurement | GitHub Actions, on the mirror (`.github/workflows/ci.yml`) | `ubuntu-latest`, Rust `stable` | non-gating; runs `tests/throughput.rs` after a merge to `develop` or `main` |

---

## 8. Version Summary

| Category | Package / Tool | Version |
| --- | --- | --- |
| Platform | tokio | `1` |
| Language | Rust (edition 2021) | minimum `1.94`; CI image `rust:1.101.0-bookworm` |
| Database driver | sqlx | `0.9` |
| UUIDs | uuid | `1` |
| Timestamps | chrono | `0.4` |
| Serialization | serde / serde_json | `1` / `1` |
| Binary in JSON | base64 | `0.23` |
| Thumbnails | image | `0.25` |
| Logging | tracing | `0.1` |
| Domain errors | thiserror | `2` |
| Configuration | toml | `1` |
| FFI headers | cbindgen | `0.29` |
| Content hashing | sha2 | `0.11` |
| Tree walk | walkdir | `3` |
| Bounded concurrency | futures-util | `0.3` |
| Audio metadata | lofty | `0.26` |
| Image metadata | kamadak-exif | `0.6` |
| PDF metadata | lopdf | `0.48` |
| EPUB metadata | epub | `2.1.6` |
| Comic archives | zip / quick-xml | `9` / `0.43` |
| Video metadata | ffmpeg-next | `9` |
| Test temp directories | tempfile | `3` |
| Test fixtures | little_exif | `0.6` |
| Test log capture | tracing-subscriber | `0.3` |
| Coverage | cargo-tarpaulin | not pinned |
