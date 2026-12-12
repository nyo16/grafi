defmodule Grafi.NIFParityTest do
  # Every native engine must return the same values as the Elixir engine
  # (within float tolerance) for every algorithm both implement. Graphs are
  # fixed-seed G(n, p) above the default NIF threshold, plus small fixtures
  # for the edge cases each contract defines.
  #
  # Each test compares every native engine that is loaded, pinned by name, so
  # one run covers Rust and igraph whatever `native_preference` says.
  use ExUnit.Case, async: true

  @moduletag :nif

  alias Grafi.Algo.{
    APSP,
    Centrality,
    Cliques,
    Cycles,
    Isomorphism,
    KShortestPath,
    MaxFlow,
    Metrics,
    ShortestPath
  }

  alias Grafi.{DAG, Generators, Graph}
  alias Grafi.Test.Engines

  @n 600

  defp er(n, p, seed, opts \\ []),
    do: Generators.erdos_renyi(n, p, Keyword.merge([seed: seed, type: :undirected], opts))

  # Copies `g` with small integer weights derived from the endpoints. Integer
  # weights produce many equal-length paths, which exercises tie handling.
  defp with_weights(g) do
    base = Graph.new(type: g.type) |> Graph.add_vertices(Graph.vertices(g))

    Enum.reduce(Graph.edges(g), base, fn e, acc ->
      Graph.add_edge(acc, e.from, e.to, weight: 1.0 + rem(e.from * 31 + e.to * 17, 5))
    end)
  end

  # Runs `fun` with the Elixir engine and with each loaded native engine.
  # Returns `[{engine, native_result, elixir_result}]`.
  defp parity(fun) do
    elixir = fun.(:elixir)
    [_ | _] = engines = Engines.native()
    for engine <- engines, do: {engine, fun.(engine), elixir}
  end

  defp assert_valid_mapping(pat, host, mapping, exact?) do
    pat_vs = Graph.vertices(pat)
    host_vs = Graph.vertices(host)
    assert MapSet.new(Map.keys(mapping)) == MapSet.new(pat_vs)

    values = Map.values(mapping)
    assert length(Enum.uniq(values)) == map_size(mapping), "mapping is not injective"
    assert MapSet.subset?(MapSet.new(values), MapSet.new(host_vs))

    for e <- Graph.edges(pat) do
      assert Graph.has_edge?(host, mapping[e.from], mapping[e.to])
    end

    if exact? do
      assert map_size(mapping) == length(host_vs)
      inv = Map.new(mapping, fn {k, v} -> {v, k} end)

      for e <- Graph.edges(host) do
        assert Graph.has_edge?(pat, inv[e.from], inv[e.to])
      end
    end
  end

  defp assert_close({engine, native, elixir}, tol) do
    assert Map.keys(native) |> Enum.sort() == Map.keys(elixir) |> Enum.sort()

    for {k, x} <- native do
      y = Map.fetch!(elixir, k)

      assert abs(x - y) <= tol * max(1.0, abs(x)),
             "#{inspect(k)}: #{engine} #{x} vs elixir #{y} (tolerance #{tol})"
    end
  end

  defp assert_same({engine, native, elixir}, expected) do
    assert native == expected, "#{engine}: #{inspect(native)}"
    assert elixir == expected, "elixir: #{inspect(elixir)}"
  end

  defp assert_sums_to_one(ranks),
    do: assert(abs(Enum.sum(Map.values(ranks)) - 1.0) < 1.0e-9)

  describe "pagerank" do
    test "weighted undirected graph: engines agree and ranks sum to 1" do
      g = er(@n, 0.01, 1) |> with_weights()

      for {_, native, elixir} = pair <-
            parity(&Centrality.pagerank(g, engine: &1, tol: 1.0e-12, max_iter: 1_000)) do
        assert_close(pair, 1.0e-6)
        assert_sums_to_one(native)
        assert_sums_to_one(elixir)
      end
    end

    test "directed graph with dangling vertices: engines agree and ranks sum to 1" do
      g = er(@n, 0.003, 2, type: :directed)
      assert Enum.any?(Graph.vertices(g), &(Graph.out_degree(g, &1) == 0))

      for {_, native, elixir} = pair <-
            parity(&Centrality.pagerank(g, engine: &1, tol: 1.0e-12, max_iter: 1_000)) do
        assert_close(pair, 1.0e-6)
        assert_sums_to_one(native)
        assert_sums_to_one(elixir)
      end
    end
  end

  describe "betweenness" do
    setup do
      %{g: er(@n, 0.01, 3) |> with_weights()}
    end

    for weighted <- [false, true], normalized <- [false, true] do
      @opts [weighted: weighted, normalized: normalized]

      test "undirected, weighted: #{weighted}, normalized: #{normalized}", %{g: g} do
        for pair <- parity(&Centrality.betweenness(g, [engine: &1] ++ @opts)) do
          assert_close(pair, 1.0e-9)
        end
      end
    end

    test "directed, unweighted, normalized" do
      g = er(@n, 0.005, 4, type: :directed)

      for pair <- parity(&Centrality.betweenness(g, engine: &1)) do
        assert_close(pair, 1.0e-9)
      end
    end
  end

  describe "closeness" do
    test "sink and isolated vertices score 0.0 on every engine" do
      g =
        Graph.new(type: :directed)
        |> Graph.add_edges([{:a, :b}, {:b, :c}])
        |> Graph.add_vertex(:z)

      # a reaches b (1) and c (2): (2 reachable) / (1 + 2) = 2/3.
      expected = %{a: 2 / 3, b: 1.0, c: 0.0, z: 0.0}

      for pair <- parity(&Centrality.closeness(g, engine: &1)) do
        assert_same(pair, expected)
      end
    end

    test "weighted directed graph: engines agree" do
      g = er(@n, 0.005, 5, type: :directed) |> with_weights()

      for pair <- parity(&Centrality.closeness(g, engine: &1)) do
        assert_close(pair, 1.0e-12)
      end
    end
  end

  describe "dijkstra" do
    test "parallel edges: every engine takes the lighter edge" do
      g =
        Graph.new(type: :directed)
        |> Graph.add_edge(:a, :b, weight: 5.0)
        |> Graph.add_edge(:a, :b, weight: 1.0)

      for pair <- parity(&ShortestPath.dijkstra(g, :a, :b, engine: &1)) do
        assert_same(pair, {:ok, {[:a, :b], 1.0}})
      end
    end

    test "weighted undirected graph: distances agree for every reachable pair sampled" do
      g = er(@n, 0.01, 6) |> with_weights()

      for s <- [0, 17, 211],
          t <- [5, 99, 433, 599],
          {engine, native, elixir} <-
            parity(&ShortestPath.dijkstra(g, s, t, engine: &1)) do
        case {native, elixir} do
          {{:ok, {_, d_native}}, {:ok, {_, d_elixir}}} ->
            assert_in_delta d_native, d_elixir, 1.0e-9, "#{engine}, #{s} -> #{t}"

          _ ->
            assert native == elixir, "#{engine}, #{s} -> #{t}"
        end
      end
    end
  end

  describe "strongly connected components" do
    test "canonical output is identical" do
      g = er(@n, 0.003, 7, type: :directed)

      for {engine, native, elixir} <-
            parity(&Cycles.strongly_connected_components(g, engine: &1)) do
        assert native == elixir, "#{engine}"
        assert Enum.sort(List.flatten(native)) == Enum.sort(Graph.vertices(g))
      end
    end

    test "exact canonical order: sorted members, components by smallest vertex" do
      g =
        Graph.new(type: :directed)
        |> Graph.add_edges([{:c, :d}, {:d, :c}, {:a, :b}, {:b, :a}, {:b, :c}])

      for pair <- parity(&Cycles.strongly_connected_components(g, engine: &1)) do
        assert_same(pair, [[:a, :b], [:c, :d]])
      end
    end
  end

  describe "topological sort" do
    test "the deterministic Kahn order is identical" do
      g = er(@n, 0.01, 8, type: :directed)
      base = Graph.new(type: :directed) |> Graph.add_vertices(Graph.vertices(g))

      dag =
        Enum.reduce(Graph.edges(g), base, fn e, acc ->
          if e.from < e.to, do: Graph.add_edge(acc, e.from, e.to), else: acc
        end)

      {:ok, dag} = DAG.from_graph(dag)

      for {engine, {:ok, native}, {:ok, elixir}} <-
            parity(&DAG.topological_sort(dag, engine: &1)) do
        assert native == elixir, "#{engine}"

        index = native |> Enum.with_index() |> Map.new()
        assert Enum.all?(Graph.edges(DAG.to_graph(dag)), &(index[&1.from] < index[&1.to]))
      end
    end

    test "exact Kahn order on a diamond with a parallel edge" do
      g =
        Graph.new(type: :directed)
        |> Graph.add_edges([{:a, :b}, {:a, :c}, {:b, :d}, {:c, :d}, {:c, :d}])

      {:ok, dag} = DAG.from_graph(g)

      for pair <- parity(&DAG.topological_sort(dag, engine: &1)) do
        assert_same(pair, {:ok, [:a, :b, :c, :d]})
      end
    end
  end

  describe "isomorphism on undirected graphs" do
    # Undirected CSR lists each edge once (N3.1); a doubled edge list would
    # make igraph match a multigraph instead of the graph itself.
    test "a relabelled random graph is isomorphic to the original on every engine" do
      g = er(30, 0.15, 9)
      relabel = Map.new(Graph.vertices(g), &{&1, "v#{29 - &1}"})

      h =
        Enum.reduce(
          Graph.edges(g),
          Graph.new(type: :undirected) |> Graph.add_vertices(Map.values(relabel)),
          fn e, acc -> Graph.add_edge(acc, relabel[e.from], relabel[e.to]) end
        )

      for pair <-
            parity(&Isomorphism.isomorphic?(g, h, engine: &1, timeout: 5_000)) do
        assert_same(pair, true)
      end

      for engine <- Engines.native() do
        assert {:ok, mapping} = Isomorphism.isomorphism(g, h, engine: engine)
        assert_valid_mapping(g, h, mapping, true)
      end
    end

    test "sub-isomorphism counts agree" do
      host = er(12, 0.5, 10)
      pattern = Graph.new(type: :undirected) |> Graph.add_edges([{1, 2}, {2, 3}, {3, 1}])

      for {engine, native, elixir} <-
            parity(&Isomorphism.count_subgraph_isomorphisms(host, pattern, engine: &1)) do
        assert native == elixir, "#{engine}"
        assert {:ok, count} = native
        assert count > 0
      end
    end
  end

  # Convention C001: `to_csr/1` stores each undirected edge once and each
  # self-loop once, where the graph itself stores them twice. A wrong halving
  # (or, in an engine that rebuilds both directions, a wrong doubling)
  # corrupts weights while every simple-graph parity test still passes. Two
  # loops of different weights on one vertex catch a halving that keeps one
  # loop twice.
  #
  # PageRank is the loop-sensitive check; closeness, weighted betweenness
  # and Dijkstra guard the parallel-edge rows. SCC ignores weights and only
  # detects lost connectivity, so its row adds a bridge made of parallel
  # edges. Not applicable here: topological sort (directed only), community
  # detection (no Elixir engine) and isomorphism (documented multigraph
  # caveat in `Grafi.Algo.Isomorphism` "Caveats").
  describe "undirected multigraph with self-loops (C001)" do
    setup do
      g =
        Graph.new(type: :undirected)
        |> Graph.add_edges([
          {:a, :b, weight: 1.0},
          {:a, :b, weight: 5.0},
          {:b, :b, weight: 2.0},
          {:b, :b, weight: 4.0},
          {:b, :c, weight: 3.0},
          {:c, :d, weight: 1.0},
          {:d, :a, weight: 2.0}
        ])

      %{g: g}
    end

    test "pagerank agrees", %{g: g} do
      for pair <-
            parity(&Centrality.pagerank(g, engine: &1, tol: 1.0e-12, max_iter: 1_000)) do
        assert_close(pair, 1.0e-9)
      end
    end

    test "closeness agrees", %{g: g} do
      for pair <- parity(&Centrality.closeness(g, engine: &1)) do
        assert_close(pair, 1.0e-12)
      end
    end

    # Unweighted betweenness is excluded for igraph: igraph counts the parallel
    # a–b edges as distinct shortest paths (documented in `betweenness/2`).
    # Rust follows the Elixir engine and agrees here too.
    @tag :rust_nif
    test "unweighted betweenness agrees on Rust", %{g: g} do
      elixir = Centrality.betweenness(g, engine: :elixir, weighted: false)
      rust = Centrality.betweenness(g, engine: :rust, weighted: false)
      assert_close({:rust, rust, elixir}, 1.0e-12)
    end

    test "weighted betweenness agrees", %{g: g} do
      for pair <- parity(&Centrality.betweenness(g, engine: &1, weighted: true)) do
        assert_close(pair, 1.0e-12)
      end
    end

    test "dijkstra agrees", %{g: g} do
      # a–b has parallel edges of weight 1.0 and 5.0; the lighter one wins.
      for pair <- parity(&ShortestPath.dijkstra(g, :a, :b, engine: &1)) do
        assert_same(pair, {:ok, {[:a, :b], 1.0}})
      end

      for pair <- parity(&ShortestPath.dijkstra(g, :a, :d, engine: &1)) do
        assert_same(pair, {:ok, {[:a, :d], 2.0}})
      end
    end

    # d–e is a bridge of two parallel edges: a halving that drops both
    # copies splits off :e.
    test "scc agrees", %{g: g} do
      g = Graph.add_edges(g, [{:d, :e, weight: 1.0}, {:d, :e, weight: 2.0}, {:e, :e, weight: 3.0}])

      for pair <- parity(&Cycles.strongly_connected_components(g, engine: &1)) do
        assert_same(pair, [[:a, :b, :c, :d, :e]])
      end
    end

    test "pagerank on a triangle with a self-loop of weight 3 counts the loop twice" do
      g =
        Graph.new(type: :undirected)
        |> Graph.add_edges([{:a, :b}, {:b, :c}, {:c, :a}, {:a, :a, weight: 3.0}])

      # Hand power iteration with the loop adding 2 × 3 to a's outgoing
      # weight gives a = 38/63, b = c = 25/126. The Elixir half lives in
      # `Grafi.Algo.CentralityTest`.
      expected = %{a: 38 / 63, b: 25 / 126, c: 25 / 126}

      for engine <- Engines.native() do
        native = Centrality.pagerank(g, engine: engine, tol: 1.0e-12, max_iter: 1_000)
        assert_close({engine, native, expected}, 1.0e-9)
      end
    end
  end

  describe "Rust VF2 parity on multigraphs, self-loops, and directed graphs (R4.3)" do
    @describetag :rust_nif

    test "random multigraphs with self-loops match the Elixir engine on all five functions" do
      for type <- [:undirected, :directed], seed <- 1..6 do
        host = er(8, 0.35, seed, type: type)
        # Add parallel edges and self-loops.
        host =
          host
          |> Graph.add_edge(0, 0)
          |> Graph.add_edge(0, 1)
          |> Graph.add_edge(0, 1)

        pat =
          Graph.new(type: type)
          |> Graph.add_edges([{0, 0}, {0, 1}, {1, 2}])

        assert Isomorphism.subgraph_isomorphic?(host, pat, engine: :rust) ==
                 Isomorphism.subgraph_isomorphic?(host, pat, engine: :elixir)

        assert Isomorphism.count_subgraph_isomorphisms(host, pat, engine: :rust) ==
                 Isomorphism.count_subgraph_isomorphisms(host, pat, engine: :elixir)

        case Isomorphism.subgraph_isomorphism(host, pat, engine: :rust) do
          {:ok, mapping} ->
            assert_valid_mapping(pat, host, mapping, false)

          {:error, :no_isomorphism} ->
            assert Isomorphism.subgraph_isomorphism(host, pat, engine: :elixir) ==
                     {:error, :no_isomorphism}
        end

        relabel = Map.new(Graph.vertices(host), &{&1, "v#{&1}"})

        iso_copy =
          Enum.reduce(
            Graph.edges(host),
            Graph.new(type: type) |> Graph.add_vertices(Map.values(relabel)),
            fn e, acc -> Graph.add_edge(acc, relabel[e.from], relabel[e.to]) end
          )

        assert Isomorphism.isomorphic?(host, iso_copy, engine: :rust) == true
        assert {:ok, iso_map} = Isomorphism.isomorphism(host, iso_copy, engine: :rust)
        assert_valid_mapping(host, iso_copy, iso_map, true)
      end
    end

    test "strict vertex ids (1 and 1.0) pass through every Rust NIF without conflation" do
      g =
        Graph.new(type: :directed)
        |> Graph.add_edges([
          {1, 1.0, weight: 2.0},
          {1.0, :end, weight: 3.0},
          {1, :end, weight: 10.0}
        ])

      assert {:ok, {path1, dist1}} = ShortestPath.dijkstra(g, 1, :end, engine: :rust)
      assert path1 === [1, 1.0, :end] and dist1 == 5.0
      assert {:ok, {path2, dist2}} = ShortestPath.dijkstra(g, 1.0, :end, engine: :rust)
      assert path2 === [1.0, :end] and dist2 == 3.0

      pr = Centrality.pagerank(g, engine: :rust)
      assert Map.has_key?(pr, 1) and Map.has_key?(pr, 1.0)

      bt = Centrality.betweenness(g, weighted: true, engine: :rust)
      assert Map.has_key?(bt, 1) and Map.has_key?(bt, 1.0)

      cl = Centrality.closeness(g, engine: :rust)
      assert Map.has_key?(cl, 1) and Map.has_key?(cl, 1.0)

      sccs = Cycles.strongly_connected_components(g, engine: :rust)
      assert Enum.any?(sccs, &(&1 === [1]))
      assert Enum.any?(sccs, &(&1 === [1.0]))
      assert Enum.any?(sccs, &(&1 === [:end]))

      {:ok, dag} = DAG.from_graph(g)
      assert {:ok, order} = DAG.topological_sort(dag, engine: :rust)
      assert order === [1, 1.0, :end]

      {_, csr} = Graph.to_csr(g)
      assert Grafi.NIF.Rust.nif_is_acyclic(csr) == true

      assert Isomorphism.isomorphic?(g, g, engine: :rust) == true
      assert {:ok, iso} = Isomorphism.isomorphism(g, g, engine: :rust)
      assert iso[1] === 1 and iso[1.0] === 1.0 and iso[:end] === :end
      assert Isomorphism.subgraph_isomorphic?(g, g, engine: :rust) == true
      assert {:ok, sub} = Isomorphism.subgraph_isomorphism(g, g, engine: :rust)
      assert sub[1] === 1 and sub[1.0] === 1.0 and sub[:end] === :end
      assert {:ok, 1} == Isomorphism.count_subgraph_isomorphisms(g, g, engine: :rust)

      # Undirected edge between 1 and 1.0 exercises the CSR undirected tie-break path.
      ug = Graph.new(type: :undirected) |> Graph.add_edge(1, 1.0, weight: 2.0)
      assert {:ok, {upath, udist}} = ShortestPath.dijkstra(ug, 1, 1.0, engine: :rust)
      assert upath === [1, 1.0] and udist == 2.0
      assert {:ok, {rpath, rdist}} = ShortestPath.dijkstra(ug, 1.0, 1, engine: :rust)
      assert rpath === [1.0, 1] and rdist == 2.0
    end
  end

  describe "Rust-only algorithms parity (Batches A, B, C)" do
    @describetag :rust_nif

    defp c001_multigraph do
      Graph.new(type: :undirected)
      |> Graph.add_edges([
        {:a, :b, weight: 1.0},
        {:a, :b, weight: 5.0},
        {:b, :c, weight: 2.0},
        {:c, :d, weight: 3.0},
        {:a, :d, weight: 2.0},
        {:a, :a, weight: 2.0},
        {:a, :a, weight: 7.0}
      ])
    end

    test "Batch A: harmonic centrality parity (weighted/unweighted, directed/undirected, C001)" do
      for type <- [:directed, :undirected], weighted <- [false, true] do
        g = er(60, 0.08, 41, type: type) |> with_weights()
        ex = Centrality.harmonic(g, weighted: weighted, engine: :elixir)
        rs = Centrality.harmonic(g, weighted: weighted, engine: :rust)
        assert_close({:rust, rs, ex}, 1.0e-12)
      end

      # Zero-weight edge + C001 multigraph with two differently-weighted self-loops
      g0 = Graph.add_edge(c001_multigraph(), :b, :d, weight: 0.0)

      for weighted <- [false, true] do
        ex = Centrality.harmonic(g0, weighted: weighted, engine: :elixir)
        rs = Centrality.harmonic(g0, weighted: weighted, engine: :rust)
        assert_close({:rust, rs, ex}, 1.0e-12)
      end
    end

    test "Batch A: eccentricities, diameter, radius, center, periphery parity" do
      for type <- [:directed, :undirected],
          weighted <- [false, true],
          connected <- [:strict, :ignore] do
        g = er(50, 0.08, 42, type: type) |> with_weights()
        opts_ex = [weighted: weighted, connected: connected, engine: :elixir]
        opts_rs = [weighted: weighted, connected: connected, engine: :rust]

        ex_ecc = Metrics.eccentricities(g, opts_ex)
        rs_ecc = Metrics.eccentricities(g, opts_rs)
        assert Map.keys(ex_ecc) |> Enum.sort() == Map.keys(rs_ecc) |> Enum.sort()

        for {k, ev} <- ex_ecc do
          rv = Map.fetch!(rs_ecc, k)

          if ev == :infinity do
            assert rv == :infinity
          else
            assert_in_delta rv, ev, 1.0e-12
          end
        end

        assert Metrics.diameter(g, opts_rs) == Metrics.diameter(g, opts_ex)
        assert Metrics.radius(g, opts_rs) == Metrics.radius(g, opts_ex)
        assert Enum.sort(Metrics.center(g, opts_rs)) == Enum.sort(Metrics.center(g, opts_ex))

        assert Enum.sort(Metrics.periphery(g, opts_rs)) ==
                 Enum.sort(Metrics.periphery(g, opts_ex))
      end

      # C001 multigraph with self-loops
      g_c001 = c001_multigraph()
      ex_c = Metrics.eccentricities(g_c001, weighted: true, engine: :elixir)
      rs_c = Metrics.eccentricities(g_c001, weighted: true, engine: :rust)
      assert_close({:rust, rs_c, ex_c}, 1.0e-12)
    end

    test "Batch A: HITS, Katz, eigenvector centrality parity (directed/undirected, C001)" do
      for type <- [:directed, :undirected] do
        g = er(80, 0.08, 43, type: type) |> with_weights()

        ex_hits = Centrality.hits(g, max_iter: 200, tol: 1.0e-10, engine: :elixir)
        rs_hits = Centrality.hits(g, max_iter: 200, tol: 1.0e-10, engine: :rust)
        assert_close({:rust, rs_hits.hubs, ex_hits.hubs}, 1.0e-7)
        assert_close({:rust, rs_hits.authorities, ex_hits.authorities}, 1.0e-7)

        ex_katz =
          Centrality.katz(g, alpha: 0.05, beta: 1.0, max_iter: 200, tol: 1.0e-10, engine: :elixir)

        rs_katz =
          Centrality.katz(g, alpha: 0.05, beta: 1.0, max_iter: 200, tol: 1.0e-10, engine: :rust)

        assert_close({:rust, rs_katz, ex_katz}, 1.0e-7)

        for weighted <- [false, true] do
          ex_ev =
            Centrality.eigenvector(g,
              weighted: weighted,
              max_iter: 200,
              tol: 1.0e-10,
              engine: :elixir
            )

          rs_ev =
            Centrality.eigenvector(g,
              weighted: weighted,
              max_iter: 200,
              tol: 1.0e-10,
              engine: :rust
            )

          assert_close({:rust, rs_ev, ex_ev}, 1.0e-7)
        end
      end

      # C001 multigraph with two differently-weighted self-loops
      g_c001 = c001_multigraph()
      ex_ev = Centrality.eigenvector(g_c001, weighted: true, tol: 1.0e-10, engine: :elixir)
      rs_ev = Centrality.eigenvector(g_c001, weighted: true, tol: 1.0e-10, engine: :rust)
      assert_close({:rust, rs_ev, ex_ev}, 1.0e-7)

      ex_k = Centrality.katz(g_c001, alpha: 0.05, tol: 1.0e-10, engine: :elixir)
      rs_k = Centrality.katz(g_c001, alpha: 0.05, tol: 1.0e-10, engine: :rust)
      assert_close({:rust, rs_k, ex_k}, 1.0e-7)
    end

    test "Batch B: Yen k-shortest paths parity (directed/undirected, C001, edge cases)" do
      for type <- [:directed, :undirected] do
        g = er(25, 0.2, 44, type: type) |> with_weights()
        {:ok, ex_paths} = KShortestPath.yen(g, 0, 24, 6, engine: :elixir)
        {:ok, rs_paths} = KShortestPath.yen(g, 0, 24, 6, engine: :rust)
        assert length(rs_paths) == length(ex_paths)

        for {{_ep, ew}, {rp, rw}} <- Enum.zip(ex_paths, rs_paths) do
          assert_in_delta rw, ew, 1.0e-12
          assert hd(rp) == 0 and List.last(rp) == 24
          assert length(Enum.uniq(rp)) == length(rp)
        end
      end

      # C001 parallel edges + self-loops
      g_c001 = c001_multigraph()
      {:ok, ex_c} = KShortestPath.yen(g_c001, :a, :c, 5, engine: :elixir)
      {:ok, rs_c} = KShortestPath.yen(g_c001, :a, :c, 5, engine: :rust)
      assert Enum.map(rs_c, &elem(&1, 1)) == Enum.map(ex_c, &elem(&1, 1))

      # Unreachable & source === target & negative weight
      disc = Graph.new() |> Graph.add_vertices([:a, :b])
      assert KShortestPath.yen(disc, :a, :b, 3, engine: :rust) == {:error, :no_path}
      assert KShortestPath.yen(disc, :a, :a, 3, engine: :rust) == {:ok, [{[:a], 0.0}]}
      neg = Graph.new() |> Graph.add_edge(:a, :b, weight: -1.0)
      assert KShortestPath.yen(neg, :a, :b, 2, engine: :rust) == {:error, :negative_weight}
    end

    test "Batch B: cliques parity (maximal_cliques, max_results, maximum_clique, clique_number, count_cliques)" do
      for type <- [:undirected, :directed] do
        g = er(35, 0.35, 45, type: type) |> Graph.add_edge(0, 0) |> Graph.add_edge(1, 2)
        ex_all = Cliques.maximal_cliques(g, engine: :elixir) |> MapSet.new()
        rs_all = Cliques.maximal_cliques(g, engine: :rust) |> MapSet.new()
        assert rs_all == ex_all

        rs_lim = Cliques.maximal_cliques(g, max_results: 5, engine: :rust)
        assert length(rs_lim) == min(5, MapSet.size(ex_all))
        assert Enum.all?(rs_lim, &MapSet.member?(ex_all, &1))

        assert Cliques.count_cliques(g, engine: :rust) == Cliques.count_cliques(g, engine: :elixir)
        assert Cliques.clique_number(g, engine: :rust) == Cliques.clique_number(g, engine: :elixir)

        max_c = Cliques.maximum_clique(g, engine: :rust)
        assert MapSet.member?(ex_all, max_c)
        assert MapSet.size(max_c) == Cliques.clique_number(g, engine: :elixir)
      end

      empty = Graph.new()
      assert Cliques.maximal_cliques(empty, engine: :rust) == []
      assert Cliques.maximum_clique(empty, engine: :rust) == MapSet.new()
      assert Cliques.clique_number(empty, engine: :rust) == 0
      assert Cliques.count_cliques(empty, engine: :rust) == 0
    end

    test "Batch C: Dinic max_flow and min_cut parity (directed/undirected, C001, edge cases)" do
      for type <- [:directed, :undirected] do
        g = er(40, 0.15, 46, type: type) |> with_weights()
        {:ok, ex} = MaxFlow.dinic(g, 0, 39, engine: :elixir)
        {:ok, rs} = MaxFlow.dinic(g, 0, 39, engine: :rust)
        assert_in_delta rs.flow, ex.flow, 1.0e-9

        # Verify flow conservation at every vertex
        for v <- Graph.vertices(g), v not in [0, 39] do
          out_f = rs.flows |> Enum.filter(fn {{u, _}, _} -> u == v end) |> Enum.map(&elem(&1, 1))
          in_f = rs.flows |> Enum.filter(fn {{_, w}, _} -> w == v end) |> Enum.map(&elem(&1, 1))
          assert_in_delta Enum.sum(out_f), Enum.sum(in_f), 1.0e-9
        end

        {:ok, rs_cut} = MaxFlow.min_cut(g, 0, 39, engine: :rust)
        {:ok, ex_cut} = MaxFlow.min_cut(g, 0, 39, engine: :elixir)
        assert_in_delta rs_cut.cut_value, ex_cut.cut_value, 1.0e-9
        assert_in_delta rs_cut.cut_value, rs.flow, 1.0e-9
        assert MapSet.member?(rs_cut.source_side, 0)
        assert MapSet.member?(rs_cut.sink_side, 39)
        assert MapSet.disjoint?(rs_cut.source_side, rs_cut.sink_side)
      end

      # C001 multigraph with parallel edges (summed) & self-loops (ignored)
      g_c001 = c001_multigraph()
      {:ok, ex_c} = MaxFlow.dinic(g_c001, :a, :c, engine: :elixir)
      {:ok, rs_c} = MaxFlow.dinic(g_c001, :a, :c, engine: :rust)
      assert_in_delta rs_c.flow, ex_c.flow, 1.0e-9

      # Edge cases: source === sink, negative capacity, edmonds_karp rejects :rust
      assert {:ok, %{flow: zero_f, flows: %{}}} = MaxFlow.dinic(g_c001, :a, :a, engine: :rust)
      assert zero_f == 0.0

      assert {:ok, %{cut_value: zero_c, cut_edges: []}} =
               MaxFlow.min_cut(g_c001, :a, :a, engine: :rust)

      assert zero_c == 0.0
      neg = Graph.new() |> Graph.add_edge(:s, :t, weight: -2.0)
      assert MaxFlow.dinic(neg, :s, :t, engine: :rust) == {:error, :negative_capacity}
      assert MaxFlow.min_cut(neg, :s, :t, engine: :rust) == {:error, :negative_capacity}

      assert MaxFlow.max_flow(g_c001, :a, :c, algo: :edmonds_karp, engine: :rust) ==
               {:error, :nif_not_available}
    end

    test "Batch C: APSP parity (floyd_warshall, with_paths, johnson, transitive_closure)" do
      # Positive + negative edges without negative cycles
      g_neg =
        Graph.new(type: :directed)
        |> Graph.add_edges([
          {:a, :b, weight: 4.0},
          {:a, :c, weight: 5.0},
          {:b, :c, weight: -3.0},
          {:c, :d, weight: 2.0},
          {:b, :d, weight: 6.0},
          {:b, :b, weight: 3.0},
          {:a, :b, weight: 10.0}
        ])
        |> Graph.add_vertex(:iso)

      {:ok, fw_ex} = APSP.floyd_warshall(g_neg, engine: :elixir)
      {:ok, fw_rs} = APSP.floyd_warshall(g_neg, engine: :rust)
      {:ok, jo_ex} = APSP.johnson(g_neg, engine: :elixir)
      {:ok, jo_rs} = APSP.johnson(g_neg, engine: :rust)

      for u <- Graph.vertices(g_neg) do
        assert_close({:rust, fw_rs[u], fw_ex[u]}, 1.0e-12)
        assert_close({:rust, jo_rs[u], jo_ex[u]}, 1.0e-12)
        assert_close({:rust, jo_rs[u], fw_rs[u]}, 1.0e-12)
      end

      {:ok, d_rs, p_rs} = APSP.floyd_warshall_with_paths(g_neg, engine: :rust)
      {:ok, d_ex, _p_ex} = APSP.floyd_warshall_with_paths(g_neg, engine: :elixir)

      for u <- Graph.vertices(g_neg) do
        assert_close({:rust, d_rs[u], d_ex[u]}, 1.0e-12)
      end

      assert APSP.reconstruct_path(p_rs, :a, :d) == {:ok, [:a, :b, :c, :d]}
      assert APSP.reconstruct_path(p_rs, :a, :iso) == {:error, :no_path}

      # Negative cycle detection
      g_cyc =
        Graph.new()
        |> Graph.add_edges([{:a, :b, weight: -1.0}, {:b, :c, weight: -1.0}, {:c, :a, weight: -1.0}])

      assert APSP.floyd_warshall(g_cyc, engine: :rust) == {:error, :negative_cycle}
      assert APSP.floyd_warshall_with_paths(g_cyc, engine: :rust) == {:error, :negative_cycle}
      assert APSP.johnson(g_cyc, engine: :rust) == {:error, :negative_cycle}

      # Transitive closure (directed & undirected)
      for type <- [:directed, :undirected] do
        g = er(40, 0.08, 47, type: type)

        assert APSP.transitive_closure(g, engine: :rust) ==
                 APSP.transitive_closure(g, engine: :elixir)
      end

      # Empty graph
      empty = Graph.new()
      assert APSP.floyd_warshall(empty, engine: :rust) == {:ok, %{}}
      assert APSP.floyd_warshall_with_paths(empty, engine: :rust) == {:ok, %{}, %{}}
      assert APSP.johnson(empty, engine: :rust) == {:ok, %{}}
      assert APSP.transitive_closure(empty, engine: :rust) == %{}
    end

    test "strict vertex ids (1 and 1.0) pass through all Batch A/B/C Rust NIFs without conflation" do
      g =
        Graph.new(type: :directed)
        |> Graph.add_edges([
          {1, 1.0, weight: 2.0},
          {1.0, :end, weight: 3.0},
          {1, :end, weight: 10.0}
        ])

      assert Map.has_key?(Centrality.harmonic(g, engine: :rust), 1)
      assert Map.has_key?(Centrality.harmonic(g, engine: :rust), 1.0)
      assert Map.has_key?(Metrics.eccentricities(g, engine: :rust), 1)
      assert Map.has_key?(Metrics.eccentricities(g, engine: :rust), 1.0)
      assert Map.has_key?(Centrality.hits(g, engine: :rust).hubs, 1)
      assert Map.has_key?(Centrality.hits(g, engine: :rust).hubs, 1.0)
      assert Map.has_key?(Centrality.katz(g, engine: :rust), 1)
      assert Map.has_key?(Centrality.katz(g, engine: :rust), 1.0)
      assert Map.has_key?(Centrality.eigenvector(g, engine: :rust), 1)
      assert Map.has_key?(Centrality.eigenvector(g, engine: :rust), 1.0)

      assert {:ok, [{[1, 1.0, :end], 5.0}, {[1, :end], 10.0}]} =
               KShortestPath.yen(g, 1, :end, 2, engine: :rust)

      assert Cliques.clique_number(g, engine: :rust) == 3

      assert {:ok, %{flow: flow}} = MaxFlow.dinic(g, 1, :end, engine: :rust)
      assert_in_delta flow, 12.0, 1.0e-9

      assert {:ok, fw, preds} = APSP.floyd_warshall_with_paths(g, engine: :rust)
      assert fw[1][1.0] == 2.0
      assert APSP.reconstruct_path(preds, 1, :end) == {:ok, [1, 1.0, :end]}
      assert {:ok, jo} = APSP.johnson(g, engine: :rust)
      assert jo[1][1.0] == 2.0
      tc = APSP.transitive_closure(g, engine: :rust)
      assert MapSet.member?(tc[1], 1.0) and not MapSet.member?(tc[1.0], 1)
    end

    test "engine: :igraph is rejected for every Rust-only algorithm" do
      g = Graph.new() |> Graph.add_edges([{:a, :b, weight: 1.0}, {:b, :c, weight: 2.0}])

      assert_raise Grafi.NIFError, fn -> Centrality.harmonic(g, engine: :igraph) end
      assert_raise Grafi.NIFError, fn -> Metrics.eccentricities(g, engine: :igraph) end
      assert_raise Grafi.NIFError, fn -> Centrality.hits(g, engine: :igraph) end
      assert_raise Grafi.NIFError, fn -> Centrality.katz(g, engine: :igraph) end
      assert_raise Grafi.NIFError, fn -> Centrality.eigenvector(g, engine: :igraph) end
      assert_raise Grafi.NIFError, fn -> Cliques.maximal_cliques(g, engine: :igraph) end
      assert_raise Grafi.NIFError, fn -> Cliques.maximum_clique(g, engine: :igraph) end
      assert_raise Grafi.NIFError, fn -> Cliques.count_cliques(g, engine: :igraph) end
      assert_raise Grafi.NIFError, fn -> APSP.transitive_closure(g, engine: :igraph) end

      assert KShortestPath.yen(g, :a, :c, 2, engine: :igraph) == {:error, :nif_not_available}
      assert MaxFlow.dinic(g, :a, :c, engine: :igraph) == {:error, :nif_not_available}
      assert MaxFlow.max_flow(g, :a, :c, engine: :igraph) == {:error, :nif_not_available}
      assert MaxFlow.min_cut(g, :a, :c, engine: :igraph) == {:error, :nif_not_available}
      assert APSP.floyd_warshall(g, engine: :igraph) == {:error, :nif_not_available}
      assert APSP.floyd_warshall_with_paths(g, engine: :igraph) == {:error, :nif_not_available}
      assert APSP.johnson(g, engine: :igraph) == {:error, :nif_not_available}
    end
  end
end
