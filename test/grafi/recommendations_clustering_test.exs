defmodule Grafi.RecommendationsClusteringTest do
  use ExUnit.Case, async: true

  alias Grafi.Algo.{Centrality, Community, LinkPrediction}
  alias Grafi.{Generators, Graph}

  doctest Grafi.Algo.Centrality, only: [personalized_pagerank: 3]

  doctest Grafi.Algo.LinkPrediction,
    only: [cosine_similarity: 3, cosine_distance: 3, top_k_similar: 4, top_k_nearest: 4]

  doctest Grafi.Algo.Community, only: [slpa: 2, modularity: 2, conductance: 2]
  doctest Grafi.Graph, only: [k_hop_neighbors: 4, ego_graph: 3]

  # ── Personalized PageRank ────────────────────────────────────────────

  describe "personalized_pagerank/3 and pagerank :personalization" do
    test "uniform personalization matches standard pagerank" do
      g = Generators.erdos_renyi(25, 0.15, seed: 10, type: :directed)
      std = Centrality.pagerank(g, tol: 1.0e-12, max_iter: 1_000, engine: :elixir)
      pers = Map.new(Graph.vertices(g), &{&1, 1.0})

      ppr_ex =
        Centrality.pagerank(g,
          personalization: pers,
          tol: 1.0e-12,
          max_iter: 1_000,
          engine: :elixir
        )

      for {v, expected} <- std do
        assert_in_delta ppr_ex[v], expected, 1.0e-7
      end
    end

    test "single seed localizes rank and keeps disconnected components at 0" do
      g =
        Graph.new(type: :undirected)
        |> Graph.add_edges([
          {:alice, :book1, weight: 5.0},
          {:alice, :book2, weight: 1.0},
          {:bob, :book1, weight: 5.0},
          {:bob, :book3, weight: 5.0},
          {:isolated1, :isolated2, weight: 1.0}
        ])

      scores = Grafi.personalized_pagerank(g, :alice, engine: :elixir, tol: 1.0e-12, max_iter: 500)
      assert_in_delta Enum.sum(Map.values(scores)), 1.0, 1.0e-9
      assert scores[:book1] > scores[:book2]
      assert scores[:book3] > 0.0
      assert scores[:isolated1] == 0.0
      assert scores[:isolated2] == 0.0
    end

    test "dangling seed keeps rank localized at the seed" do
      g = Graph.new() |> Graph.add_edges([{:a, :b}, {:c, :d}])
      scores = Centrality.personalized_pagerank(g, :b, engine: :elixir, tol: 1.0e-12)
      assert_in_delta scores[:b], 1.0, 1.0e-9
      assert scores[:a] == 0.0
      assert scores[:c] == 0.0
    end

    test "validates invalid personalization inputs" do
      g = Graph.new() |> Graph.add_edge(:a, :b)

      assert_raise ArgumentError, fn -> Centrality.personalized_pagerank(g, :missing) end
      assert_raise ArgumentError, fn -> Centrality.pagerank(g, personalization: %{}) end
      assert_raise ArgumentError, fn -> Centrality.pagerank(g, personalization: %{missing: 1.0}) end
      assert_raise ArgumentError, fn -> Centrality.pagerank(g, personalization: %{a: -1.0}) end
      assert_raise ArgumentError, fn -> Centrality.pagerank(g, personalization: %{a: 0.0}) end
    end

    @tag :rust_nif
    test "Rust NIF matches Elixir engine on directed, undirected, C001, and strict 1/1.0 IDs" do
      for type <- [:directed, :undirected] do
        g = Generators.erdos_renyi(60, 0.08, seed: 21, type: type)
        seeds = %{0 => 3.0, 5 => 1.0}

        ex =
          Centrality.personalized_pagerank(g, seeds,
            tol: 1.0e-12,
            max_iter: 1_000,
            engine: :elixir
          )

        rs = Centrality.personalized_pagerank(g, seeds, engine: :rust)

        for {v, ev} <- ex do
          assert_in_delta rs[v], ev, 1.0e-7
        end
      end

      # C001 undirected multigraph with differently weighted self-loops + strict 1 / 1.0 IDs
      g_strict =
        Graph.new(type: :undirected)
        |> Graph.add_edges([
          {1, 1.0, weight: 2.0},
          {1, 1.0, weight: 4.0},
          {1.0, :c, weight: 3.0},
          {1, 1, weight: 2.0},
          {1, 1, weight: 5.0}
        ])

      ex_s =
        Centrality.personalized_pagerank(g_strict, 1,
          tol: 1.0e-12,
          max_iter: 1_000,
          engine: :elixir
        )

      rs_s = Centrality.personalized_pagerank(g_strict, 1, engine: :rust)
      assert Map.has_key?(rs_s, 1) and Map.has_key?(rs_s, 1.0)
      assert_in_delta rs_s[1], ex_s[1], 1.0e-7
      assert_in_delta rs_s[1.0], ex_s[1.0], 1.0e-7
      assert_in_delta rs_s[:c], ex_s[:c], 1.0e-7

      assert_raise Grafi.NIFError, fn ->
        Centrality.personalized_pagerank(g_strict, 1, engine: :igraph)
      end
    end
  end

  # ── Weighted Cosine Similarity & 2-hop top_k_similar ─────────────────

  describe "cosine_similarity/3 and top_k_similar/4" do
    test "weighted cosine distinguishes rating preferences" do
      g =
        Graph.new(type: :undirected)
        |> Graph.add_edges([
          {:alice, :b1, weight: 5.0},
          {:alice, :b2, weight: 1.0},
          {:bob, :b1, weight: 5.0},
          {:bob, :b2, weight: 1.0},
          {:carol, :b1, weight: 1.0},
          {:carol, :b2, weight: 5.0}
        ])

      scores = Grafi.cosine_similarity(g, [{:alice, :bob}, {:alice, :carol}])
      assert_in_delta scores[{:alice, :bob}], 1.0, 1.0e-9
      assert_in_delta scores[{:alice, :carol}], 10.0 / 26.0, 1.0e-9

      # Unweighted treats both as identical neighbor sets -> 1.0
      unw = LinkPrediction.cosine_similarity(g, [{:alice, :carol}], weighted: false)
      assert_in_delta unw[{:alice, :carol}], 1.0, 1.0e-9

      # Default nil candidates scores all non-adjacent pairs
      all = LinkPrediction.cosine_similarity(g)
      assert Map.has_key?(all, {:alice, :bob})

      # cosine_distance == 1.0 - cosine_similarity
      dists = Grafi.cosine_distance(g, [{:alice, :bob}, {:alice, :carol}])
      assert_in_delta dists[{:alice, :bob}], 0.0, 1.0e-9
      assert_in_delta dists[{:alice, :carol}], 16.0 / 26.0, 1.0e-9

      # top_k_nearest orders by ascending cosine distance
      nearest = Grafi.top_k_nearest(g, :alice, 5, weighted: true)
      assert [{:bob, d_bob}, {:carol, d_carol}] = nearest
      assert_in_delta d_bob, 0.0, 1.0e-9
      assert_in_delta d_carol, 16.0 / 26.0, 1.0e-9
      assert d_bob < d_carol
    end

    test "top_k_similar matches full-pair scorers across all four metrics" do
      g =
        Graph.new(type: :undirected)
        |> Graph.add_edges([
          {:u1, :i1, weight: 5.0},
          {:u1, :i2, weight: 3.0},
          {:u2, :i1, weight: 5.0},
          {:u2, :i2, weight: 3.0},
          {:u3, :i1, weight: 1.0},
          {:u3, :i3, weight: 4.0},
          {:u4, :i2, weight: 2.0},
          {:u4, :i3, weight: 2.0}
        ])

      for {metric, full_fn} <- [
            {:cosine, &LinkPrediction.cosine_similarity(&1, &2, weighted: true)},
            {:jaccard, &LinkPrediction.jaccard/2},
            {:adamic_adar, &LinkPrediction.adamic_adar/2},
            {:resource_allocation, &LinkPrediction.resource_allocation/2}
          ] do
        fast = Grafi.top_k_similar(g, :u1, 10, metric: metric)
        candidates = for v <- [:u2, :u3, :u4], do: {:u1, v}

        expected =
          g
          |> full_fn.(candidates)
          |> Enum.filter(fn {_pair, s} -> s > 0.0 end)
          |> Enum.map(fn {{:u1, v}, s} -> {v, s} end)
          |> Enum.sort_by(fn {v, s} -> {-s, v} end)

        assert length(fast) == length(expected)

        for {{fv, fs}, {ev, es}} <- Enum.zip(fast, expected) do
          assert fv === ev
          assert_in_delta fs, es, 1.0e-12
        end
      end

      # exclude_neighbors: false allows direct neighbors sharing a common neighbor
      tri = Graph.new(type: :undirected) |> Graph.add_edges([{:a, :b}, {:b, :c}, {:c, :a}])
      assert LinkPrediction.top_k_similar(tri, :a, 5, exclude_neighbors: true) == []
      assert length(LinkPrediction.top_k_similar(tri, :a, 5, exclude_neighbors: false)) == 2
      assert LinkPrediction.top_k_similar(tri, :a, 0) == []
    end

    test "directed graph weighted cosine & validation errors" do
      g =
        Graph.new(type: :directed)
        |> Graph.add_edges([{:a, :x, weight: 2.0}, {:x, :a, weight: 1.0}, {:b, :x, weight: 3.0}])
        |> Graph.add_vertex(:iso)

      scores = LinkPrediction.cosine_similarity(g, [{:a, :b}, {:a, :iso}])
      assert_in_delta scores[{:a, :b}], 1.0, 1.0e-9
      assert scores[{:a, :iso}] == 0.0
      assert LinkPrediction.top_k_similar(g, :iso, 5) == []

      assert_raise ArgumentError, fn -> LinkPrediction.top_k_similar(g, :ghost, 5) end
      assert_raise ArgumentError, fn -> LinkPrediction.top_k_similar(g, :a, 5, metric: :bogus) end
      neg = Graph.new() |> Graph.add_edge(:a, :b, weight: -1.0)
      assert_raise ArgumentError, fn -> LinkPrediction.cosine_similarity(neg) end
    end
  end

  # ── Modularity, Conductance, and SLPA ────────────────────────────────

  describe "modularity/2 and conductance/2" do
    test "undirected modularity matches theoretical values and Louvain output" do
      # Two disjoint K4s => Q = 0.5
      k4_edges = fn verts ->
        for u <- verts, v <- verts, u < v, do: {u, v}
      end

      g =
        Graph.new(type: :undirected)
        |> Graph.add_edges(k4_edges.([:a, :b, :c, :d]) ++ k4_edges.([:e, :f, :g, :h]))

      assert_in_delta Grafi.modularity(g, [[:a, :b, :c, :d], [:e, :f, :g, :h]]), 0.5, 1.0e-12
      assert_in_delta Community.modularity(g, [[:a, :b, :c, :d, :e, :f, :g, :h]]), 0.0, 1.0e-12

      # Edgeless graph => 0.0
      edgeless = Graph.new(type: :undirected) |> Graph.add_vertices([:a, :b])
      assert Community.modularity(edgeless, %{a: 0, b: 1}) == 0.0
    end

    @tag :rust_nif
    test "modularity agrees with Rust Louvain and directed LPA" do
      g_und = Generators.erdos_renyi(40, 0.12, seed: 31, type: :undirected)
      {:ok, %{membership: m, modularity: q_rust}} = Community.louvain(g_und, engine: :rust)
      assert_in_delta Community.modularity(g_und, m), q_rust, 1.0e-9

      g_dir = Generators.erdos_renyi(40, 0.12, seed: 32, type: :directed)

      {:ok, %{membership: md, modularity: qd_rust}} =
        Community.label_propagation(g_dir, engine: :rust)

      assert_in_delta Community.modularity(g_dir, md), qd_rust, 1.0e-9
    end

    test "conductance measures cut-to-volume accurately" do
      # Two triangles joined by one edge c-d: vol({a,b,c}) = 2+2+3 = 7, cut = 1 => 1/7
      g =
        Graph.new(type: :undirected)
        |> Graph.add_edges([
          {:a, :b},
          {:b, :c},
          {:c, :a},
          {:d, :e},
          {:e, :f},
          {:f, :d},
          {:c, :d}
        ])

      assert_in_delta Grafi.conductance(g, [:a, :b, :c]), 1.0 / 7.0, 1.0e-12
      assert Community.conductance(g, []) == 0.0
      assert Community.conductance(g, Graph.vertices(g)) == 0.0

      # Directed graph uses undirected view symmetrically
      gd = Graph.new(type: :directed) |> Graph.add_edges([{:a, :b}, {:b, :c}, {:c, :d}])
      assert_in_delta Community.conductance(gd, [:a, :b]), 1.0 / 3.0, 1.0e-12
    end

    test "modularity and conductance validate bad inputs" do
      g = Graph.new(type: :undirected) |> Graph.add_edge(:a, :b)
      assert_raise ArgumentError, fn -> Community.modularity(g, %{a: 0}) end
      assert_raise ArgumentError, fn -> Community.modularity(g, [[:a], [:a, :b]]) end
      assert_raise ArgumentError, fn -> Community.modularity(g, [[:a, :ghost]]) end
      assert_raise ArgumentError, fn -> apply(Community, :modularity, [g, :not_a_partition]) end
      assert_raise ArgumentError, fn -> Community.conductance(g, [:ghost]) end
    end
  end

  describe "slpa/2 overlapping communities" do
    defp overlapping_cliques do
      # Two K6 cliques ({0..5} and {5..10}) sharing bridge vertex 5.
      e1 = for i <- 0..4, j <- (i + 1)..5, do: {i, j}
      e2 = for i <- 5..9, j <- (i + 1)..10, do: {i, j}
      Graph.new(type: :undirected) |> Graph.add_edges(e1 ++ e2)
    end

    test "pure Elixir finds overlapping bridge vertex and is deterministic with seed" do
      g = overlapping_cliques()
      {:ok, r1} = Community.slpa(g, iterations: 40, threshold: 0.1, seed: 1, engine: :elixir)
      {:ok, r2} = Community.slpa(g, iterations: 40, threshold: 0.1, seed: 1, engine: :elixir)
      assert r1 == r2
      assert r1.n_communities == 2
      assert r1.overlapping_vertices == [5]
      assert_no_subset_communities(r1.communities)

      # Directed & empty & negative weight
      gd = Graph.new(type: :directed) |> Graph.add_edges([{:a, :b}, {:b, :c}, {:c, :a}])
      assert {:ok, %{n_communities: k}} = Community.slpa(gd, engine: :elixir)
      assert k >= 1

      assert {:ok, %{n_communities: 0, memberships: %{}}} =
               Community.slpa(Graph.new(), engine: :elixir)

      neg = Graph.new() |> Graph.add_edge(:a, :b, weight: -1.0)
      assert Community.slpa(neg, engine: :elixir) == {:error, :negative_weight}
    end

    @tag :rust_nif
    test "Rust NIF finds overlapping bridge vertex, handles strict 1/1.0 IDs, and rejects :igraph" do
      g = overlapping_cliques()
      {:ok, r} = Grafi.slpa(g, iterations: 50, threshold: 0.1, seed: 42, engine: :rust)
      assert r.n_communities >= 2
      assert 5 in r.overlapping_vertices
      assert r.memberships[0] == r.memberships[1]
      assert r.memberships[6] == r.memberships[7]
      assert r.memberships[0] != r.memberships[6]
      assert_no_subset_communities(r.communities)

      # Strict 1 and 1.0 vertex IDs
      gs = Graph.new(type: :undirected) |> Graph.add_edges([{1, 1.0}, {1.0, :z}, {:z, 1}])
      {:ok, rs} = Community.slpa(gs, engine: :rust)
      assert Map.has_key?(rs.memberships, 1) and Map.has_key?(rs.memberships, 1.0)

      assert Community.slpa(g, engine: :igraph) == {:error, :nif_not_available}
    end
  end

  # ── k_hop_neighbors & ego_graph ──────────────────────────────────────

  describe "k_hop_neighbors/4 and ego_graph/3" do
    test "directed directions (:out, :in, :both) and center/include_self options" do
      g =
        Graph.new(type: :directed)
        |> Graph.add_vertex(:b, label: :hub)
        |> Graph.add_edges([
          {:a, :b, weight: 2.0, label: :ab},
          {:b, :c, weight: 3.0, label: :bc},
          {:c, :d, weight: 4.0},
          {:a, :c, weight: 5.0}
        ])

      assert Grafi.k_hop_neighbors(g, :b, 1, direction: :out) == MapSet.new([:b, :c])
      assert Graph.k_hop_neighbors(g, :b, 1, direction: :in) == MapSet.new([:a, :b])
      assert Graph.k_hop_neighbors(g, :b, 1, direction: :both) == MapSet.new([:a, :b, :c])

      assert Graph.k_hop_neighbors(g, :b, 1, direction: :both, include_self: false) ==
               MapSet.new([:a, :c])

      assert Graph.k_hop_neighbors(g, :b, 0) == MapSet.new([:b])

      ego = Grafi.ego_graph(g, :b, radius: 1, direction: :both)
      assert Enum.sort(Graph.vertices(ego)) == [:a, :b, :c]
      assert Graph.label(ego, :b) == :hub
      # Edge :a -> :c is induced between two neighbors of :b
      assert Graph.has_edge?(ego, :a, :c)
      refute Graph.has_vertex?(ego, :d)

      ego_no_center = Graph.ego_graph(g, :b, radius: 1, direction: :both, center: false)
      assert Enum.sort(Graph.vertices(ego_no_center)) == [:a, :c]
      assert Graph.has_edge?(ego_no_center, :a, :c)
    end

    test "undirected ego_graph and argument validation" do
      g = Graph.new(type: :undirected) |> Graph.add_edges([{1, 1.0}, {1.0, :x}, {:x, :y}])
      ego = Graph.ego_graph(g, 1, radius: 1)
      assert Graph.has_vertex?(ego, 1) and Graph.has_vertex?(ego, 1.0)
      refute Graph.has_vertex?(ego, :x)

      assert_raise ArgumentError, fn -> Graph.k_hop_neighbors(g, :missing, 1) end
      assert_raise ArgumentError, fn -> Graph.k_hop_neighbors(g, 1, -1) end
      assert_raise ArgumentError, fn -> Graph.k_hop_neighbors(g, 1, 1, direction: :sideways) end
      assert_raise ArgumentError, fn -> Graph.ego_graph(g, 1, radius: -1) end
    end
  end

  defp assert_no_subset_communities(comms) do
    sets = Enum.map(comms, fn {cid, members} -> {cid, MapSet.new(members)} end)

    for {c1, s1} <- sets, {c2, s2} <- sets, c1 != c2 do
      refute MapSet.subset?(s1, s2),
             "community #{c1} (#{inspect(MapSet.to_list(s1))}) is a subset of #{c2} (#{inspect(MapSet.to_list(s2))})"
    end
  end
end
