defmodule Grafi.NIF.Rust do
  @moduledoc """
  Bridge to the Rust NIF (`native/grafi_rs`), Grafi's permissively licensed
  native engine. `Grafi.NIF` decides per call whether it runs; see "Engine
  selection" there.

  ## Where the library comes from

  Decided once, when this module is compiled:

    * A released version downloads the precompiled library for the build
      target from the GitHub release and checks it against
      `checksum-Elixir.Grafi.NIF.Rust.exs`. No Rust toolchain is needed.
    * A `-dev` version (a git checkout or git dependency), or
      `GRAFI_RUST_BUILD=1`, builds the crate with `cargo`. That needs the
      optional `:rustler` dependency and a Rust toolchain.
    * `config :grafi, rust_nif: false` skips both.

  Nothing here can fail a build or a boot: without a library for the target,
  without network, without a toolchain, or with a library that does not
  load, `available?/0` is `false` and Grafi runs on its other engines. The
  outcome is fixed until the module is recompiled
  (`mix deps.compile grafi --force`). Set `GRAFI_REQUIRE_RUST_NIF=1` to turn
  a missing library into a compile error instead.

  All NIFs except the O(1) load probe run on dirty CPU schedulers.
  """

  require Logger

  @available_key {__MODULE__, :available}

  # ── Compile time: find or build the library ───────────────────────────
  #
  # This deliberately is not `use RustlerPrecompiled`. The macro raises when
  # there is no artefact for the target, the download fails or the checksum
  # differs, which would fail the consumer's build; and its `@on_load`
  # returns the `load_nif` error, which stops a release at boot.
  # `RustlerPrecompiled.__using__/2` is the function behind the macro: it
  # downloads, verifies and unpacks, and reports failure as a value. It is
  # `@doc false`, hence the `~> 0.10.1` pin in mix.exs.

  project = Mix.Project.config()
  crate = "grafi_rs"
  version = Keyword.fetch!(project, :version)
  enabled? = Application.compile_env(:grafi, :rust_nif, true)
  truthy = ["1", "true"]
  extension = if match?({:win32, _}, :os.type()), do: "dll", else: "so"
  checksum_resource = "checksum-#{__MODULE__}.exs"

  force_build? =
    Application.compile_env(:rustler_precompiled, [:force_build, :grafi], false) == true or
      Application.compile_env(:rustler_precompiled, :force_build_all, false) == true or
      System.get_env("RUSTLER_PRECOMPILED_FORCE_BUILD_ALL") in truthy

  source_build? =
    "dev" in Version.parse!(version).pre or
      System.get_env("GRAFI_RUST_BUILD") in truthy or
      force_build?

  resolved =
    cond do
      not enabled? ->
        :disabled

      source_build? and not Code.ensure_loaded?(Rustler) ->
        {:skipped, "building it from source needs the optional :rustler dependency"}

      source_build? and System.find_executable("cargo") == nil ->
        {:skipped, "building it from source needs a Rust toolchain (cargo is not in PATH)"}

      source_build? ->
        # Through a variable: Rustler is an optional dependency, so the
        # module does not exist when a consumer compiles a release.
        compiler = Rustler.Compiler
        config = compiler.compile_crate(:grafi, [], otp_app: :grafi, crate: crate)

        # The library is a resource too: a build directory restored without
        # it (a CI cache, a cleaned priv/) must rebuild, not load nothing.
        library = Path.join("priv/native", "#{crate}.#{extension}")
        {:ok, config.load_from, [library | config.external_resources]}

      true ->
        @external_resource checksum_resource

        precompiled =
          RustlerPrecompiled.__using__(__MODULE__,
            otp_app: :grafi,
            crate: crate,
            version: version,
            base_url: "#{Keyword.fetch!(project, :source_url)}/releases/download/v#{version}",
            # One artefact per target, built by release.yml.
            targets: ~w(
              aarch64-apple-darwin x86_64-apple-darwin
              aarch64-unknown-linux-gnu x86_64-unknown-linux-gnu
              aarch64-unknown-linux-musl x86_64-unknown-linux-musl
            ),
            nif_versions: ["2.17"],
            # The failure is soft, so do not spend long on retries.
            max_retries: 1,
            force_build: false
          )

        case precompiled do
          {:ok, %{load_from: {app, path} = load_from}} ->
            library = Path.join(Application.app_dir(app), "#{path}.#{extension}")
            {:ok, load_from, [library]}

          {:error, message} ->
            {:skipped, String.trim(message)}
        end
    end

  case resolved do
    {:ok, load_from, resources} ->
      for resource <- resources, do: @external_resource(resource)
      @load_from load_from

      defp load do
        # A reloaded module cannot take over the library from the old code.
        :code.purge(__MODULE__)
        {app, path} = @load_from

        with dir when is_list(dir) <- :code.lib_dir(app),
             :ok <- :erlang.load_nif(:filename.join(dir, String.to_charlist(path)), 0) do
          nif_loaded() == :ok
        else
          {:error, reason} ->
            Logger.warning(
              "Grafi Rust NIF not loaded: #{inspect(reason)}. Using the other engines."
            )

            false
        end
      end

    not_built ->
      if System.get_env("GRAFI_REQUIRE_RUST_NIF") in truthy do
        raise "GRAFI_REQUIRE_RUST_NIF is set and the Rust NIF is not available: " <>
                inspect(not_built)
      end

      with {:skipped, reason} <- not_built do
        Logger.warning("""
        Grafi Rust NIF not available: #{reason}
        Grafi works without it, on its other engines. This result is kept \
        until grafi is recompiled: `mix deps.compile grafi --force`.\
        """)
      end

      defp load, do: false
  end

  # ── Load time ─────────────────────────────────────────────────────────

  @on_load :load_nif

  @doc false
  # Always `:ok`: a failing `@on_load` makes the module unloadable and stops
  # a release at boot.
  @spec load_nif() :: :ok
  def load_nif do
    :persistent_term.put(@available_key, load())
    :ok
  end

  @doc """
  Returns `true` if the Rust library is loaded. `Grafi.NIF.available?/1` also
  takes `config :grafi, nif_enabled` into account.
  """
  @spec available?() :: boolean()
  def available?, do: :persistent_term.get(@available_key, false)

  # ── NIF stubs ─────────────────────────────────────────────────────────
  # Replaced by the native implementations in load_nif/0. Callers go through
  # Grafi.NIF.engine/3, so a stub only runs if a raw nif_* function is called
  # directly while the library is not loaded.
  #
  # Names, arities, results and error atoms are those of the igraph NIF's
  # functions in Grafi.NIF. Every function takes the CSR map of
  # `Grafi.Graph.to_csr/1` and returns `{:error, atom}` for bad input:
  # `:badarg_*` or `:missing_*` for a malformed map field, `:invalid_csr` for
  # an inconsistent one, and the atoms listed below. Never a message string.

  @doc false
  # :ok
  def nif_loaded, do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # [rank] per vertex index, summing to 1. Weighted power iteration with
  # uniform redistribution of dangling rank. Like igraph's, the result does
  # not depend on `max_iter`: iteration runs until the L1 change is below
  # 1e-12 (at most 10_000 passes).
  # Errors: :negative_weight, :badarg_damping, :invalid_damping,
  # :badarg_max_iter, :invalid_max_iter.
  def nif_pagerank(_csr_map, _damping, _max_iter),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # {:ok, [index], distance} | :no_path
  # Errors: :badarg_source, :badarg_target, :out_of_bounds, :negative_weight.
  def nif_dijkstra(_csr_map, _source, _target),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # [score] per vertex index. Brandes; each unordered pair once when
  # undirected; normalized by the pair count when n > 2. Parallel edges count
  # as one neighbour (the lightest when weighted), as in the Elixir engine.
  # Errors: :badarg_weighted, :badarg_normalized, :non_positive_weight
  # (weighted only).
  def nif_betweenness(_csr_map, _weighted?, _normalized?),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # [score] per vertex index: (reachable - 1) / sum of distances over the
  # vertices reachable along out-edges, 0.0 when nothing is reachable.
  # Errors: :non_positive_weight.
  def nif_closeness(_csr_map),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # {[community] per vertex index, modularity, n_communities}. Communities
  # are numbered from 0 in order of first appearance. Deterministic.
  # Errors: :directed_unsupported, :negative_weight.
  def nif_louvain(_csr_map),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # Same triple as nif_louvain/1. Edge direction is ignored; the reported
  # modularity is the directed one for a directed graph.
  # Errors: :negative_weight.
  def nif_label_propagation(_csr_map),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # Same triple as nif_louvain/1; `objective` is :modularity or :cpm. The
  # reported modularity is always at resolution 1.
  # Errors: :directed_unsupported, :negative_weight, :badarg_resolution,
  # :invalid_resolution, :badarg_objective.
  def nif_leiden(_csr_map, _resolution, _objective),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # {[component] per vertex index, n_components}; connected components for
  # an undirected graph.
  def nif_scc(_csr_map),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # true | false. An undirected graph is never acyclic here (igraph_is_dag).
  # credo:disable-for-next-line Credo.Check.Readability.PredicateFunctionNames
  def nif_is_acyclic(_csr_map),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # {:ok, [index]} in the Kahn order of Grafi.Algo.Traversal.topological_sort/1.
  # Errors: :has_cycle (also for any undirected graph).
  def nif_topological_sort(_csr_map),
    do: :erlang.nif_error(:nif_not_loaded)

  # The five VF2 functions follow the Elixir engine, not igraph: parallel
  # edges are one adjacency, a self-loop maps only onto a self-loop, and
  # sub-isomorphism is not induced. `timeout_ms` of 0, or above 0xFFFF_FFFF,
  # means no deadline. For the sub-isomorphism functions the first graph is
  # the host and the second the pattern.
  # Errors: :badarg_timeout, :mixed_directedness, :timeout.

  @doc false
  # {:ok, boolean}
  def nif_isomorphic_vf2(_csr1, _csr2, _timeout_ms),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # {:ok, boolean}
  def nif_subisomorphic_vf2(_csr1, _csr2, _timeout_ms),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # {:ok, map12}: entry i is the csr2 index of csr1's vertex i.
  # Errors: also :no_isomorphism.
  def nif_isomorphism_vf2(_csr1, _csr2, _timeout_ms),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # {:ok, map12} of the host's length: entry i is the pattern index mapped
  # onto host vertex i, or -1. Errors: also :no_isomorphism.
  def nif_subgraph_isomorphism_vf2(_csr1, _csr2, _timeout_ms),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # {:ok, count} of the mappings, so pattern automorphisms count separately.
  def nif_count_subisomorphisms_vf2(_csr1, _csr2, _timeout_ms),
    do: :erlang.nif_error(:nif_not_loaded)

  # ── Rust-only NIFs (beyond igraph parity) ─────────────────────────────

  @doc false
  # [score] per vertex index: sum_{u != v, reachable, d > 0} 1/d(v, u).
  # Errors: :badarg_weighted, :negative_weight (weighted only).
  def nif_harmonic(_csr_map, _weighted?),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # [eccentricity] per vertex index (non_neg_integer | float | :infinity).
  # Errors: :badarg_weighted, :badarg_strict, :negative_weight (weighted only).
  def nif_eccentricities(_csr_map, _weighted?, _strict?),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # {[hub], [authority]} per vertex index.
  # Errors: :badarg_max_iter, :invalid_max_iter, :badarg_tol, :invalid_tol.
  def nif_hits(_csr_map, _max_iter, _tol),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # [score] per vertex index.
  # Errors: :badarg_alpha, :invalid_alpha, :badarg_beta, :invalid_beta,
  # :badarg_max_iter, :invalid_max_iter, :badarg_tol, :invalid_tol.
  def nif_katz(_csr_map, _alpha, _beta, _max_iter, _tol),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # [score] per vertex index.
  # Errors: :badarg_weighted, :badarg_max_iter, :invalid_max_iter,
  # :badarg_tol, :invalid_tol, :negative_weight (weighted only).
  def nif_eigenvector(_csr_map, _weighted?, _max_iter, _tol),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # {:ok, [{[index], distance}]} | :no_path
  # Errors: :badarg_source, :badarg_target, :badarg_k, :invalid_k,
  # :out_of_bounds, :negative_weight.
  def nif_yen(_csr_map, _source, _target, _k),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # [[index]] maximal cliques (max_results == 0 enumerates all).
  # Errors: :badarg_max_results, :invalid_max_results.
  def nif_maximal_cliques(_csr_map, _max_results),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # {count, [index]}: total maximal cliques and one maximum clique.
  def nif_clique_stats(_csr_map),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # {flow, [{u, v, net_flow}], source_side_indices, [{u, v}]}
  # Errors: :badarg_source, :badarg_target, :badarg_want_cut, :out_of_bounds,
  # :negative_weight.
  def nif_dinic(_csr_map, _source, _sink, _want_cut?),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # {:ok, [[{target_idx, dist}]]} | {:ok, [[{target_idx, dist}]], [[{target_idx, pred_idx}]]}
  # Errors: :badarg_record_preds, :negative_cycle.
  def nif_floyd_warshall(_csr_map, _record_preds?),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # {:ok, [[{target_idx, dist}]]}
  # Errors: :negative_cycle.
  def nif_johnson(_csr_map),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # [[reachable_idx]] per vertex index (always includes self).
  def nif_transitive_closure(_csr_map),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # [rank] per vertex index, summing to 1, with sparse seed teleportation
  # `[{idx, weight}]`.
  # Errors: :negative_weight, :badarg_personalization, :invalid_personalization,
  # :out_of_bounds, :badarg_damping, :invalid_damping, :badarg_max_iter,
  # :invalid_max_iter.
  def nif_personalized_pagerank(_csr_map, _seeds, _damping, _max_iter),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # {[[community_id]], n_communities}: overlapping SLPA memberships per vertex.
  # Errors: :negative_weight, :badarg_iterations, :invalid_iterations,
  # :badarg_threshold, :invalid_threshold, :badarg_seed.
  def nif_slpa(_csr_map, _iterations, _threshold, _seed),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # [[index]]: elementary cycles up to max_length (0 = unbounded) and
  # max_results (0 = unbounded).
  def nif_simple_cycles(_csr_map, _max_length, _max_results),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # [[index]]: fundamental cycle basis of an undirected graph (Paton).
  # Errors: :directed_unsupported.
  def nif_cycle_basis(_csr_map),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # [[index]]: all simple paths from source to target up to cutoff edges
  # (0 = n - 1) and max_results paths (0 = unbounded).
  def nif_all_simple_paths(_csr_map, _source, _target, _cutoff, _max_results),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # {total_flow, total_cost, [{u, v, net_flow}]}.
  # `edges` is [{u, v, cap, cost}]; `demand` is float or :infinity.
  def nif_min_cost_max_flow(_n_vertices, _directed?, _edges, _source, _sink, _demand),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # {cut_value, [side_a_indices]} global minimum cut (Stoer-Wagner).
  # Errors: :directed_unsupported, :too_few_vertices, :negative_weight.
  def nif_stoer_wagner(_csr_map),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # [{u, v, score}] edge betweenness centrality per simple loopless edge.
  def nif_edge_betweenness(_csr_map, _weighted?, _normalized?),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # {[color], num_colors} greedy coloring with :dsatur | :largest_first |
  # :smallest_last | :random.
  def nif_greedy_color(_csr_map, _strategy, _seed),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # [[index]] unbiased or Node2Vec (p, q) biased random walks.
  def nif_random_walks(
        _csr_map,
        _starts,
        _walk_length,
        _walks_per_node,
        _p,
        _q,
        _weighted?,
        _seed
      ),
      do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # Packed native-endian f64 binary of length n_vertices * dim * 8 (FastRP).
  def nif_fast_rp(_csr_map, _dim, _iteration_weights, _normalization_strength, _weighted?, _seed),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # {[{v, idom}], [{v, [frontier]}]} immediate dominators & dominance frontiers.
  def nif_dominators(_csr_map, _start),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # [{u, v}] maximum cardinality matching on a general undirected graph (Edmonds' Blossom).
  def nif_blossom(_csr_map),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  # {[idx], cost} 2-opt local search over a packed native-endian f64 n*n distance matrix.
  def nif_tsp_2opt(_n_vertices, _dists_bin, _initial_tour, _max_passes),
    do: :erlang.nif_error(:nif_not_loaded)
end
