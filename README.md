# Grafi — γραφή

[![Hex.pm](https://img.shields.io/hexpm/v/grafi.svg)](https://hex.pm/packages/grafi)
[![Docs](https://img.shields.io/badge/docs-hexdocs-blue.svg)](https://hexdocs.pm/grafi)

A high-performance graph library for Elixir with a precompiled Rust NIF and optional igraph acceleration.

The name comes from ancient Greek **γραφή** (*graphē*) — "to write, to draw, to describe" —
the etymological ancestor of the English word "graph." Returning the word to its origin.

## Features

- **Immutable, pipeable API** — build graphs in a single pipeline
- **Directed & undirected** graphs with weighted, labelled, multi-edges
- **DAG enforcement** — `Grafi.DAG` prevents cycles at insertion time
- **Rust NIF (precompiled, on by default)** — PageRank, Dijkstra,
  betweenness, closeness, harmonic, HITS, Katz, eigenvector, eccentricities /
  diameter / radius, Louvain, Leiden, label propagation, SCC, topological
  sort, VF2 (sub)isomorphism with timeouts, Yen's K-shortest paths,
  Bron–Kerbosch cliques, Dinic max-flow / min-cut, and APSP (Floyd–Warshall,
  Johnson, transitive closure), written in Apache-2.0 Rust on dirty CPU
  schedulers; no Rust toolchain or C library needed by consumers
- **Optional igraph C++ NIF** — bridges to the [igraph](https://igraph.org)
  C library via [fine](https://github.com/elixir-nx/fine) when installed or
  opted into (GPL-3.0-or-later for precompiled artefacts)
- **Graceful fallback** — without a native engine (or if download/load
  fails), every algorithm except community detection (Louvain, Leiden, fast
  label propagation) runs in pure Elixir; those three return
  `{:error, :nif_not_available}` (with `label_propagation_simple/2` in pure
  Elixir)
- **Serialization** — DOT, JSON, GraphML, GEXF, Pajek, edge-list,
  adjacency-list, Matrix Market, and Mermaid; with the optional `kino`
  dependency, a graph renders as a Mermaid diagram in Livebook
- **Layout & viz** — Sugiyama DAG layout and a Graphviz shelling
  helper for direct SVG/PNG/PDF rendering

## Algorithms

| Category | Algorithm | Elixir | Rust NIF (default) | igraph NIF (optional) |
|---|---|---|---|---|
| **Traversal** | BFS, DFS (lazy streams), `k_hop_neighbors`, `ego_graph`, `ancestors`, `descendants` | ✅ | — | — |
| **Graph algebra** | `union`, `disjoint_union`, `compose`, `intersection`, `difference`, `complement`, `contract_vertices`, `line_graph` | ✅ | — | — |
| **Shortest path** | Dijkstra, Bellman-Ford, A*, `all_simple_paths` | ✅ | ✅ (Dijkstra, simple paths) | ✅ (Dijkstra) |
| **Centrality** | PageRank, Personalized PageRank | ✅ | ✅ | ✅ (PageRank) |
| | Betweenness & edge betweenness (Brandes) | ✅ | ✅ | ✅ (vertex) |
| | Closeness | ✅ | ✅ | ✅ |
| | Degree centrality | ✅ | — | — |
| **Community** | Louvain (multi-level) | — | ✅ | ✅ |
| | Leiden (modularity & CPM) | — | ✅ | ✅ |
| | Label propagation | ✅ (simple) | ✅ | ✅ |
| | SLPA (overlapping communities) | ✅ | ✅ | — |
| | Modularity & conductance metrics | ✅ | — | — |
| **Cycles** | Cycle detection & finding | ✅ | — | — |
| | `simple_cycles` (Johnson), `cycle_basis` (Paton) | ✅ | ✅ | — |
| | SCC (Tarjan), connected components, condensation | ✅ | ✅ (SCC) | ✅ (SCC) |
| **DAG** | Topological sort (Kahn) | ✅ | ✅ | ✅ |
| | Layer assignment, critical path, cycle prevention | ✅ | — | — |
| | `transitive_reduction`, `lowest_common_ancestor` (LCA) | ✅ | — | — |
| **Dominators** | `immediate_dominators`, `dominance_frontiers` (Cooper–Harvey–Kennedy) | ✅ | ✅ | — |
| **Metrics** | Triangle count, clustering coefficient, transitivity, density | ✅ | — | — |
| | Diameter, radius, eccentricity, center, periphery | ✅ | ✅ | — |
| | Assortativity (degree & attribute), reciprocity, ASPL, global efficiency, rich-club | ✅ | ✅ (efficiency) | — |
| **Connectivity** | Bridges, articulation points, biconnected components | ✅ | — | — |
| | Global min-cut (Stoer–Wagner) | ✅ | ✅ | — |
| | Bipartite detection, 2-coloring, bipartite projection | ✅ | — | — |
| | k-core decomposition, degeneracy | ✅ | — | — |
| | Maximal cliques (Bron–Kerbosch with Tomita pivot) | ✅ | ✅ | — |
| **Coloring** | `greedy_color` (`:dsatur`, `:largest_first`, `:smallest_last`, `:random`), `valid_coloring?` | ✅ | ✅ | — |
| **Embeddings & walks** | `fast_rp` (Fast Random Projection), Node2Vec biased `random_walks`, embedding cosine search | ✅ | ✅ | — |
| **Eulerian** | `eulerian?`, `semi_eulerian?`, `eulerian_circuit`, `eulerian_path`, `eulerize` | ✅ | — | — |
| **MST & Approx.** | Kruskal, Prim (`Grafi.UnionFind`), `steiner_tree` (2-approx), `tsp` (2-opt) | ✅ | ✅ (TSP 2-opt) | — |
| **All-pairs SP** | Floyd–Warshall, Johnson, transitive closure | ✅ | ✅ | — |
| **K-shortest** | Yen's algorithm, bidirectional Dijkstra | ✅ | ✅ (Yen) | — |
| **Centrality extras** | HITS, Katz, eigenvector, harmonic | ✅ | ✅ | — |
| **Link prediction** | Jaccard, Adamic–Adar, resource allocation, preferential attachment, weighted Cosine similarity & distance, 2-hop `top_k_similar` & `top_k_nearest` | ✅ | — | — |
| **Flows & matching** | Max-flow (Edmonds–Karp, Dinic), min s–t cut, `min_cost_max_flow` | ✅ | ✅ (Dinic, min-cut, min-cost) | — |
| | General graph `max_cardinality_matching` (Edmonds' Blossom) | ✅ | ✅ | — |
| | Hopcroft–Karp bipartite matching & Hungarian assignment | ✅ | — | — |
| **Isomorphism** | VF2 / sub-isomorphism, count subisomorphisms, attributed `:node_match` / `:edge_match` | ✅ (backtracking + predicates) | ✅ (VF2) | ✅ (igraph VF2) |
| **Generators** | Erdős–Rényi, Barabási–Albert, Watts–Strogatz, random-regular, complete, cycle, path, grid | ✅ | — | — |
| **Layout** | Sugiyama (layered DAG, barycenter crossing reduction) | ✅ | — | — |
| **Viz** | Graphviz `dot`/`neato`/`circo`/`twopi`/`fdp`/`sfdp` shelling | ✅ (System.cmd) | — | — |

## Installation

Add `grafi` to your `mix.exs`:

```elixir
def deps do
  [
    {:grafi, "~> 0.4.0"}
  ]
end
```

### Native engines: Rust (default) and igraph (optional)

Grafi has two native engines plus pure Elixir — the Rust NIF covers all 15
igraph-parity operations plus 26 additional Rust-only algorithms (**41 Rust NIFs total**):

1. **Rust NIF (precompiled, on by default).** On a released version from Hex,
   `mix compile` downloads the precompiled Rust library for your target from
   the GitHub release and verifies it against
   `checksum-Elixir.Grafi.NIF.Rust.exs`. No Rust toolchain, C compiler or
   igraph install is needed. Supported targets: x86_64/aarch64 Linux (glibc
   >= 2.28 and musl/Alpine) and macOS (11+ Apple Silicon, 10.15+ Intel) on
   Elixir >= 1.19 / OTP 28–29.

   A missing target, offline build or broken library never fails compilation
   or release boot: Grafi logs a warning and continues on its other engines.
   The outcome is sticky until Grafi is recompiled
   (`mix deps.compile grafi --force`). To disable the Rust NIF at compile
   time (e.g. air-gapped builds without a cache):

   ```elixir
   # config/config.exs
   config :grafi, rust_nif: false
   ```

   For air-gapped builds that *do* want the precompiled library, place the
   tarball in `RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH`. To force building the
   crate from source (requires Rust >= 1.91 and adding `{:rustler, "~> 0.38"}`
   to your deps), set `GRAFI_RUST_BUILD=1`.

2. **igraph C++ NIF (optional).** Built from source if igraph >= 1.0 is
   installed on your machine (dynamic link; requires `make` and a C++17
   compiler). Without igraph, `make` prints a notice and skips it. You can
   also opt in to precompiled static-igraph artefacts (x86_64/aarch64 glibc
   Linux and macOS, OTP 26–29), which are **GPL-3.0-or-later** (see
   [Third-party licenses](#third-party-licenses)):

   ```elixir
   # config/config.exs
   config :grafi, precompiled_nif: true
   ```

   Recompile Grafi after changing either compile-time setting
   (`mix deps.compile grafi --force`).

Without `precompiled_nif: true`, Grafi ships **no GPL code**: the Hex package
and precompiled Rust NIF are Apache-2.0 (with permissively licensed Rust
dependencies; see `LICENSES/RUST-THIRD-PARTY.md`).

Windows is not supported: there is no precompiled artefact, and elixir_make
runs `nmake /F Makefile.win`, which Grafi doesn't ship, so `mix compile`
fails rather than falling back to pure Elixir.

Installing igraph >= 1.0 (only needed if you want to build the optional C++ NIF from source):

```bash
# macOS
brew install igraph

# Linux: build the 1.0.1 release (distro packages such as Ubuntu's
# libigraph-dev are often 0.10, which is not supported)
curl -LO https://github.com/igraph/igraph/releases/download/1.0.1/igraph-1.0.1.tar.gz
tar xzf igraph-1.0.1.tar.gz && cd igraph-1.0.1
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=ON
cmake --build build --parallel && sudo cmake --install build
```

Build knobs (environment variables at `mix compile` time):

| Variable | Effect |
|---|---|
| `GRAFI_RUST_BUILD=1` | Build the Rust NIF from source with `cargo` (needs `:rustler`) |
| `GRAFI_REQUIRE_RUST_NIF=1` | Fail the build if the Rust NIF is unavailable |
| `RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH` | Directory of cached Rust NIF tarballs for offline builds |
| `IGRAPH_DIR=/prefix` | Use only this igraph install (`include/`, `lib/`) |
| `GRAFI_REQUIRE_NIF=1` | Fail the build instead of skipping the igraph NIF |

## Quick start

```elixir
# Build a graph of Greek cities
g = Grafi.new(type: :undirected)
  |> Grafi.add_edges([
    {:athens, :sparta, weight: 210.0},
    {:athens, :corinth, weight: 80.0},
    {:corinth, :sparta, weight: 130.0},
    {:corinth, :olympia, weight: 150.0},
    {:sparta, :olympia, weight: 100.0}
  ])

# Shortest path
Grafi.dijkstra(g, :athens, :olympia)
#=> {:ok, {[:athens, :corinth, :olympia], 230.0}}

# PageRank — exact values depend on damping factor and iteration count
Grafi.pagerank(g)
#=> %{athens: _, corinth: _, sparta: _, olympia: _}

# Cycle detection
Grafi.has_cycle?(g)
#=> true

# Community detection (uses a native engine; Rust NIF by default)
Grafi.louvain(g)
#=> {:ok, %{membership: %{...}, communities: %{...}, modularity: 0.033, n_communities: 2}}

# Export to Graphviz
Grafi.to_dot(g) |> File.write!("cities.dot")
```

See [examples/README.md](examples/README.md) for 23 runnable end-to-end scripts covering recommendations, e-commerce cart scoring, customer segmentation, fraud rings, AML cycle & motif tracing, microservice resilience, supply-chain min-cost dispatch, conflict-free scheduling, data-lineage optimization, FastRP graph ML embeddings, social network analysis, fleet route inspection/TSP, and DAG pipelines.

## DAG (Directed Acyclic Graph)

```elixir
alias Grafi.DAG

dag = DAG.new()
  |> DAG.add_edges([
    {:parse, :compile, weight: 2.0},
    {:compile, :link, weight: 3.0},
    {:compile, :optimize, weight: 5.0},
    {:optimize, :link, weight: 1.0}
  ])

DAG.topological_sort(dag)
#=> {:ok, [:parse, :compile, :optimize, :link]}

DAG.critical_path(dag)
#=> {[:parse, :compile, :optimize, :link], 8.0}

DAG.layers(dag)
#=> %{0 => [:parse], 1 => [:compile], 2 => [:optimize], 3 => [:link]}

# Cycle prevention
DAG.add_edge(dag, :link, :parse)
#=> ** (Grafi.CycleError) :link -> :parse would create a cycle
```

## Architecture

```
┌──────────────────────────────────────────────────────────┐
│               Grafi — Elixir public API                  │
│     Grafi.Graph · Grafi.DAG · Grafi.Algo · Grafi.NIF     │
└──────────────┬────────────────────────┬──────────────────┘
               │                        │
         simple ops / small       heavy compute (CSR)
               │                        │
      ┌────────▼────────┐    ┌──────────▼──────────────────┐
      │   Elixir core   │    │  Rust NIF (default, precomp)│
      │   Maps-based    │    │  Optional C++ NIF (igraph)  │
      │   graph struct  │    │  dirty CPU schedulers       │
      └─────────────────┘    └─────────────────────────────┘
```

Heavy compute paths (PageRank, betweenness, closeness, harmonic, HITS, Katz,
eigenvector, eccentricities / diameter / radius, Louvain, Leiden, label
propagation, SCC, topological sort, VF2 isomorphism, Yen's K-shortest paths,
Bron–Kerbosch cliques, Dinic max-flow / min-cut, and all-pairs shortest
paths) dispatch to a native engine through `Grafi.NIF`; single-pair
`dijkstra/4` stays in Elixir under `:auto` because converting the whole
graph to CSR costs more than the early-exit search (pass `engine: :rust` or
`:igraph` to force native).

The default NIF threshold is **500 vertices** — below that, pure Elixir
runs even when a native engine is loaded (except community detection,
isomorphism, Yen, cliques, and APSP, which always prefer a native engine).
Above that, the graph is converted to **CSR (Compressed Sparse Row)**
(`row_offsets`, `col_indices`, `weights`) and handed to the preferred loaded
engine (`[:rust, :igraph]` by default; Rust-only algorithms always route
`:auto` / `:nif` to `:rust`).

Runtime settings live in the `:grafi` application environment:

```elixir
# config/config.exs or config/runtime.exs of your application
config :grafi,
  nif_threshold: 1_000,                  # :auto uses a NIF above this many vertices
  nif_enabled: true,                     # false forces pure Elixir everywhere
  native_preference: [:rust, :igraph],   # order :auto and :nif try engines in
  vf2_timeout: :infinity                 # isomorphism budget in ms; set finite for untrusted input
```

Every NIF-capable function also takes
`engine: :auto | :nif | :rust | :igraph | :elixir` per call. Isomorphism
searches are unbounded by default: `vf2_timeout` caps every VF2 search that
has no explicit `:timeout`.

Every NIF except the O(1) load probes runs on a dirty CPU scheduler
(`DirtyCpu` / `ERL_NIF_DIRTY_JOB_CPU_BOUND`), so multi-second runs never
stall the BEAM's normal schedulers.

## Benchmarks

`mix bench engines` times every algorithm that has native and Elixir engines,
with Benchee, on seeded random directed graphs (average out-degree 5, random
weights). Native times include converting the graph to CSR and mapping the
result back. Medians on an Apple M1 Max with Elixir 1.21 / OTP 29, rustc
1.91.1 (release LTO) and igraph 1.0.1:

| Algorithm | Graph size | Elixir | Rust NIF | igraph NIF | Rust speedup vs Elixir |
|---|---|---|---|---|---|
| Dijkstra single-pair | 1k / 5k | 0.70 ms | 1.15 ms | 1.46 ms | 0.6x (`:auto` stays Elixir) |
| Dijkstra single-pair | 10k / 50k | 6.80 ms | 15.95 ms | 18.76 ms | 0.4x (`:auto` stays Elixir) |
| PageRank | 1k / 5k | 5.15 ms | 1.83 ms | 2.46 ms | 2.8x |
| PageRank | 10k / 50k | 45.15 ms | 23.79 ms | 30.07 ms | 1.9x |
| SCC | 1k / 5k | 1.44 ms | 1.11 ms | 1.32 ms | 1.3x |
| SCC | 10k / 50k | 18.35 ms | 16.87 ms | 19.42 ms | 1.1x |
| Betweenness | 1k / 5k | 1.31 s | 31.6 ms | 51.2 ms | 41x |
| Betweenness | 10k / 50k | 208 s | 3.56 s | 5.51 s | 58x |
| Closeness | 1k / 5k | 0.92 s | 92.8 ms | 91.2 ms | 9.9x |
| Closeness | 10k / 50k | 172 s | 11.5 s | 12.0 s | 15x |

Additional algorithms accelerated by the Rust NIF (Elixir vs Rust NIF, same
Apple M1 Max, including `to_csr` and result mapping):

| Algorithm | Graph | Elixir | Rust NIF | Speedup |
|---|---|---|---|---|
| Yen (`k=10`) | 40×40 grid | 783.9 ms | 18.0 ms | 43.6x |
| Floyd–Warshall | 300 V / 1.8k E | 750.1 ms | 25.0 ms | 30.1x |
| Eigenvector (weighted) | 10k / 30k undir | 661.9 ms | 26.3 ms | 25.1x |
| Diameter (unweighted) | 2k / 6k undir | 1.69 s | 74.6 ms | 22.7x |
| Harmonic (unweighted) | 1k / 5k dir | 371.7 ms | 17.7 ms | 21.0x |
| HITS | 10k / 50k dir | 433.7 ms | 28.2 ms | 15.4x |
| Harmonic (weighted) | 1k / 5k dir | 856.3 ms | 91.0 ms | 9.4x |
| Count cliques | ER(200, 0.35) | 163.0 ms | 18.5 ms | 8.8x |
| Johnson (negative edges) | 200 V / 1.2k E | 59.1 ms | 8.4 ms | 7.1x |
| Katz | 10k / 50k dir | 143.3 ms | 21.6 ms | 6.6x |
| Maximal cliques | ER(150, 0.35) | 52.4 ms | 9.3 ms | 5.6x |
| Dinic max-flow | 1k / 8.5k bipartite | 14.8 ms | 2.7 ms | 5.5x |
| Min s–t cut (Dinic) | 602 V / 2.9k layered | 4.5 ms | 1.0 ms | 4.6x |
| Transitive closure | 200 V / 1.2k E | 19.4 ms | 4.3 ms | 4.5x |

The native engines pay off most on the all-pairs algorithms (betweenness,
closeness) and PageRank. Single-pair Dijkstra stays in Elixir under `:auto`
because converting the whole graph to CSR costs more than the search itself.
Elixir 10k betweenness and closeness are single runs from the v0.1.0 baseline
on the same machine. Results vary with graph topology, edge count and
hardware.

Plain `mix bench` runs a separate set of single-engine complexity scenarios
(see `bench/run.exs`).

## Comparison with libgraph

| | libgraph | Grafi |
|---|---|---|
| Data structure | Elixir maps | Elixir maps + CSR for NIF |
| ETS usage | k-core only | None |
| PageRank | ❌ | ✅ (Elixir, Rust NIF, igraph) |
| Community detection | ❌ | ✅ (Louvain, Leiden, LP via Rust NIF / igraph) |
| Betweenness centrality | ❌ | ✅ (Brandes: Elixir, Rust NIF, igraph) |
| DAG type | ❌ | ✅ with cycle prevention |
| Cycle enumeration | ❌ | ✅ |
| Extensible traversals | Partial | ✅ (lazy streams) |
| Serialization | DOT only | DOT, JSON, GraphML, GEXF, Pajek, edge list, adjacency list, Matrix Market, Mermaid |
| Large graph perf | Pure Elixir | Precompiled Rust NIF (Apache-2.0) + optional igraph |

## When to use Grafi

- **Use Grafi** if you need PageRank, betweenness, closeness, community
  detection (Louvain / Leiden / label propagation), DAG cycle prevention,
  VF2 isomorphism, or native-speed performance on large graphs without a
  C/GPL dependency.
- **Use Erlang's [`:digraph`](https://www.erlang.org/doc/man/digraph.html)**
  if you need a *mutable* graph stored in ETS and only basic traversal,
  reachability, or topological sort — and you don't want a NIF dependency.
- **Use [libgraph](https://hex.pm/packages/libgraph)** if you need a stable,
  battle-tested, pure-Elixir map-based graph with the basic algorithms
  (shortest path, MST, components) and you specifically *don't* want any
  native code in your build.

## Troubleshooting

- **Check native engine availability** from IEx:

  ```elixir
  iex> Grafi.NIF.available?()
  true
  iex> {Grafi.NIF.available?(:rust), Grafi.NIF.available?(:igraph)}
  {true, false}
  ```

- **Force pure-Elixir mode** (skip NIF dispatch on every algorithm) in your
  app's config:

  ```elixir
  config :grafi, nif_enabled: false
  ```

  To skip downloading the Rust NIF at compile time, set
  `config :grafi, rust_nif: false`. When working on grafi itself, its
  `config/runtime.exs` also reads `GRAFI_NIF_ENABLED`, `GRAFI_NIF_THRESHOLD`,
  and `GRAFI_NATIVE_PREFERENCE` (`rust`, `igraph`, or `rust,igraph`).

- **`Grafi Rust NIF not available: ...`** — the download failed (e.g. offline
  build), the target has no artefact, or a `-dev` checkout lacked `cargo` /
  `:rustler`. Grafi continues on its other engines. The result is sticky
  until you recompile Grafi with `mix deps.compile grafi --force`.

- **`grafi: igraph >= 1.0 not found; building without NIF`** — normal when
  igraph is not installed; the Rust NIF still runs by default. If you
  specifically want the optional igraph engine, install igraph >= 1.0 (see
  [Installation](#native-engines-rust-default-and-igraph-optional)) or point
  the build at it with `IGRAPH_DIR=/prefix`, then rebuild with
  `mix deps.compile grafi --force`.

- **Linker can't find `libigraph` at runtime** — source builds embed an
  rpath to the igraph `lib/` directory they were linked against, so this
  usually means igraph was moved or uninstalled after the build. Reinstall
  it, or rebuild with `mix deps.compile grafi --force`.

## License

Grafi's source code (Elixir, Rust, and C++ bridge) is licensed under
[Apache 2.0](LICENSE).

### Third-party licenses

- **Precompiled Rust NIF** (downloaded by default): Grafi's Apache-2.0 Rust
  crate statically linked with Rustler and its transitive Rust dependencies,
  all under permissive licences (MIT, Apache-2.0, ISC, Unicode-3.0). Full
  notices ship in [LICENSES/RUST-THIRD-PARTY.md](LICENSES/RUST-THIRD-PARTY.md).
- **Optional igraph NIF**: bridges to [igraph](https://igraph.org)
  (GPL-2.0-or-later, not included in the Hex package). Built from source, it
  links your local igraph dynamically. The opt-in precompiled artefacts
  (`config :grafi, precompiled_nif: true`) statically link igraph 1.0.1 and
  are distributed under **GPL-3.0-or-later**.

[NOTICE](NOTICE) has the full details and corresponding-source pointers.
