# Contributing to Grafi

Thanks for your interest. Grafi aims to be a small, sharp, well-tested
graph library. Contributions are welcome — bug reports, performance
patches, new algorithms, and documentation are all fair game.

## Setup

Prerequisites:

- Elixir 1.18+ and Erlang/OTP 26+
- Rust toolchain >= 1.91 (optional; `native/grafi_rs/rust-toolchain.toml` pins
  the version used in CI) — only if you want to build the Rust NIF locally
- A C++17 toolchain (`clang++` or `g++`) and [igraph](https://igraph.org)
  >= 1.0 (optional) — only if you want to build the igraph NIF locally

```bash
# macOS
brew install igraph

# Linux: build the 1.0.1 release; distro packages are often 0.10
# (see README "Installation")
```

Clone and build:

```bash
git clone https://github.com/nyo16/grafi.git
cd grafi
mix deps.get
mix compile
```

In a git checkout both NIFs are built from source (never downloaded). Both
toolchains are optional: without `cargo`, the Rust NIF prints a notice and is
skipped (`GRAFI_REQUIRE_RUST_NIF=1` makes that an error); without igraph >=
1.0, the igraph NIF prints `grafi: igraph >= 1.0 not found; building without
NIF (pure Elixir)` and succeeds (`GRAFI_REQUIRE_NIF=1` makes that an error,
or set `IGRAPH_DIR=/prefix`).

## Running tests

```bash
mix test                                                     # default suite
GRAFI_NIF_THRESHOLD=0 GRAFI_NATIVE_PREFERENCE=rust mix test  # Rust NIF for every size
GRAFI_NIF_THRESHOLD=0 GRAFI_NATIVE_PREFERENCE=igraph mix test # igraph NIF for every size
GRAFI_NIF_ENABLED=false mix test                             # force pure-Elixir paths
```

`:rust_nif`, `:igraph_nif` and `:nif` tests run automatically when the
corresponding engine is loaded; `:no_nif` tests run only without any native
engine (e.g. under `GRAFI_NIF_ENABLED=false`). No `--include` flag is needed.

CI runs five engine modes (default, Rust, igraph, default preference with
threshold 0, and pure Elixir) and merges their coverage against a 90% floor.

For the Rust crate on its own:

```bash
cd native/grafi_rs
cargo fmt --check
cargo clippy --all-targets --locked -- -D warnings
cargo test --locked
cargo deny check
```

Property tests use `stream_data` and run as part of the default
suite. Please add tests for any new algorithm or bug fix — see
"Testing requirements" below.

## Benchmarks

```bash
mix bench                  # single-engine complexity scenarios (optional substring filters)
mix bench engines          # Benchee comparison across loaded native engines (Rust, igraph) and Elixir
```

Both modes run via `bench/run.exs`.

## Examples

Eight runnable scripts live under `examples/`:

```bash
mix run examples/shortest_path.exs
mix run examples/pagerank.exs
mix run examples/community_detection.exs
mix run examples/dag_critical_path.exs
mix run examples/cycle_detection.exs
mix run examples/graph_export.exs
mix run examples/nif_availability.exs
mix run examples/large_graph_benchmark.exs
```

## Code style

Run all three before sending a PR:

```bash
mix format
mix credo --strict
mix dialyzer
```

Public functions get `@spec` and a one-line `@doc`. Match the terse
existing style — no marketing copy in docs.

## NIF development

Grafi has two native engines sharing one term contract (same function names,
arities, return terms and error atoms):

- **Rust (`native/grafi_rs/`):** the default native engine (`Grafi.NIF.Rust`).
  Pure safe Rust (`#![forbid(unsafe_code)]`, clippy denies `unwrap_used`,
  `expect_used`, `indexing_slicing`), single-threaded, iterative (no
  recursion on the 320 KiB dirty-scheduler stack), deterministic. If
  `Cargo.lock` changes, regenerate `LICENSES/RUST-THIRD-PARTY.md` with
  `cargo about generate --frozen --fail about.hbs -o ../../LICENSES/RUST-THIRD-PARTY.md`.
- **C++ / igraph (`c_src/`):** the optional igraph bridge (`Grafi.NIF`).
  `c_src/grafi_nif.h` (declarations and `fine` bindings) and
  `c_src/grafi_nif.cpp` (implementations). Rebuild after a C++ change with
  `make clean && mix compile` (`make clean` leaves `priv/native/` untouched).

igraph reference: https://igraph.org/c/doc/

### Adding a new NIF

1. Implement the function in `native/grafi_rs/src/` (dirty CPU scheduler
   `#[rustler::nif(schedule = "DirtyCpu")]`) and add its stub to
   `lib/grafi/nif/rust.ex`.
2. Declare and implement the matching C++ function in `c_src/grafi_nif.{h,cpp}`
   (wrapped in `run_nif`, registered with `ERL_NIF_DIRTY_JOB_CPU_BOUND`) and
   add its stub to `lib/grafi/nif.ex`.
3. Add a pure-Elixir implementation in the appropriate `lib/grafi/algo/`
   module. Validate options with `lib/grafi/args.ex` before dispatch, pick
   the engine with `Grafi.NIF.engine/3`, and normalize the NIF result with
   `Grafi.NIF.call/1` (or `call!/1` for functions without an error return).
4. Add a parity test to `test/grafi/nif_parity_test.exs` comparing every
   loaded native engine against Elixir (including the undirected multigraph
   with self-loops fixture), and tag NIF-only tests `@tag :nif`.

### Pure-Elixir fallback policy

Every NIF must have a pure-Elixir fallback **except**:

- Louvain, Leiden, and fast label propagation (`label_propagation/2`) — they
  return `{:error, :nif_not_available}` if no native engine is available
  (`label_propagation_simple/2` is the separate pure-Elixir alternative).

For everything else, the Elixir path is the spec; the NIF is an
optimization for large graphs (default threshold: 500 vertices,
configurable via `:nif_threshold`).

## Pull requests

- Branch from `master`. Use `feature/<short-name>` or
  `fix/<short-name>`.
- One logical change per PR. Keep them small.
- Commit messages: short imperative subject line (under 72
  characters), no trailing period. Match the existing log style
  (e.g. "Replace sorted-list PQ with pairing heap in Dijkstra and
  A*").
- We squash on merge — feel free to keep your branch history messy
  while iterating.
- Reference the issue in the PR description if one exists.

## Testing requirements

New algorithms need:

- **Unit tests** in `test/grafi/algo_test.exs` (or a new file) with
  hand-built fixtures covering the obvious cases (empty graph, single
  vertex, disconnected, self-loops, etc.).
- **Property tests** in `test/grafi/property_test.exs` exercising the
  algorithm against generated graphs. `stream_data` is already a test
  dependency.
- **NIF-vs-Elixir cross-check** if both paths exist — both should
  produce equivalent results on the same input.

Bug fixes need a regression test that fails before the fix and
passes after.

## License

Grafi is Apache-2.0 licensed. By contributing you agree your
contribution is licensed under the same terms. No CLA required.

## Code of conduct

Be kind. Assume good faith. We follow the spirit of the
[Contributor Covenant](https://www.contributor-covenant.org/).
