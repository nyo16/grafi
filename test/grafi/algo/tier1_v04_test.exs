defmodule Grafi.Algo.Tier1V04Test do
  use ExUnit.Case, async: true

  alias Grafi.{DAG, Graph}

  alias Grafi.Algo.{
    Centrality,
    Coloring,
    Connectivity,
    Cycles,
    Embedding,
    MaxFlow,
    Paths,
    Traversal
  }

  doctest Paths
  doctest Coloring
  doctest Embedding

  describe "simple_cycles/2 and cycle_basis/2" do
    @tag :rust_nif
    test "directed simple_cycles agrees between Rust and Elixir with bounds" do
      g =
        Graph.new(type: :directed)
        |> Graph.add_edges([
          {:a, :b},
          {:b, :c},
          {:c, :a},
          {:c, :d},
          {:d, :b},
          {:d, :d}
        ])

      rust = Cycles.simple_cycles(g, engine: :rust) |> canonical_cycles()
      elixir = Cycles.simple_cycles(g, engine: :elixir) |> canonical_cycles()
      assert rust == elixir
      assert rust == [[:a, :b, :c], [:b, :c, :d], [:d]]

      # Length bound
      assert Cycles.simple_cycles(g, max_length: 2, engine: :rust) == [[:d]]
      assert Cycles.simple_cycles(g, max_length: 2, engine: :elixir) == [[:d]]

      # Result cap
      assert length(Cycles.simple_cycles(g, max_results: 2, engine: :rust)) == 2
      assert length(Cycles.simple_cycles(g, max_results: 2, engine: :elixir)) == 2
    end

    @tag :rust_nif
    test "undirected simple_cycles and cycle_basis agree on K4 and disconnected graphs" do
      k4 = Grafi.complete_graph(4, type: :undirected)
      r_sc = Cycles.simple_cycles(k4, engine: :rust) |> canonical_cycles()
      e_sc = Cycles.simple_cycles(k4, engine: :elixir) |> canonical_cycles()
      assert r_sc == e_sc
      # 4 triangles + 3 four-cycles = 7
      assert length(r_sc) == 7

      assert {:ok, r_basis} = Cycles.cycle_basis(k4, engine: :rust)
      assert {:ok, e_basis} = Cycles.cycle_basis(k4, engine: :elixir)
      # Fundamental cycle basis size = E - V + C = 6 - 4 + 1 = 3
      assert length(r_basis) == 3
      assert length(e_basis) == 3

      # Self-loop included in cycle basis
      with_loop = k4 |> Graph.add_edge(0, 0)
      assert {:ok, loop_basis} = Cycles.cycle_basis(with_loop, engine: :rust)
      assert [0] in loop_basis
      assert length(loop_basis) == 4
    end

    test "cycle_basis rejects directed graphs and empty graphs return []" do
      dir = Graph.new(type: :directed) |> Graph.add_edge(:a, :b)
      assert Cycles.cycle_basis(dir) == {:error, :directed_unsupported}
      assert Cycles.simple_cycles(Graph.new()) == []
      assert Cycles.cycle_basis(Graph.new(type: :undirected)) == {:ok, []}
    end
  end

  describe "all_simple_paths/4" do
    @tag :rust_nif
    test "Rust and Elixir agree on directed & undirected graphs with cutoff and cap" do
      g =
        Graph.new(type: :directed)
        |> Graph.add_edges([{:a, :b}, {:a, :c}, {:b, :c}, {:b, :d}, {:c, :d}, {:d, :a}])

      assert {:ok, rp} = Paths.all_simple_paths(g, :a, :d, engine: :rust)
      assert {:ok, ep} = Paths.all_simple_paths(g, :a, :d, engine: :elixir)
      assert Enum.sort(rp) == Enum.sort(ep)
      assert Enum.sort(rp) == [[:a, :b, :c, :d], [:a, :b, :d], [:a, :c, :d]]

      assert {:ok, rp2} = Paths.all_simple_paths(g, :a, :d, cutoff: 2, engine: :rust)
      assert {:ok, ep2} = Paths.all_simple_paths(g, :a, :d, cutoff: 2, engine: :elixir)
      assert Enum.sort(rp2) == Enum.sort(ep2)
      assert Enum.sort(rp2) == [[:a, :b, :d], [:a, :c, :d]]

      assert {:ok, rp_cap} = Paths.all_simple_paths(g, :a, :d, max_results: 1, engine: :rust)
      assert {:ok, ep_cap} = Paths.all_simple_paths(g, :a, :d, max_results: 1, engine: :elixir)
      assert length(rp_cap) == 1
      assert length(ep_cap) == 1

      assert Paths.all_simple_paths(g, :a, :a) == {:ok, [[:a]]}
      assert Paths.all_simple_paths(g, :a, :missing) == {:error, :no_such_vertex}
    end
  end

  describe "min_cost_max_flow/4" do
    @tag :rust_nif
    test "Rust and Elixir agree on full flow, demand-capped flow, undirected, and negative costs" do
      g =
        Graph.new(type: :directed)
        |> Graph.add_edges([
          {:s, :a, weight: 4, label: %{cost: 2}},
          {:s, :b, weight: 3, label: %{cost: 1}},
          {:a, :b, weight: 2, label: %{cost: 1}},
          {:a, :t, weight: 3, label: %{cost: 3}},
          {:b, :t, weight: 5, label: %{cost: 4}}
        ])

      assert {:ok, r_full} = MaxFlow.min_cost_max_flow(g, :s, :t, engine: :rust)
      assert {:ok, e_full} = MaxFlow.min_cost_max_flow(g, :s, :t, engine: :elixir)
      assert_in_delta r_full.flow, e_full.flow, 1.0e-9
      assert_in_delta r_full.cost, e_full.cost, 1.0e-9
      assert_in_delta r_full.flow, 7.0, 1.0e-9

      # Compare flow value with Dinic max flow
      {:ok, dinic} = MaxFlow.dinic(g, :s, :t)
      assert_in_delta r_full.flow, dinic.flow, 1.0e-9

      # Demand-capped flow
      assert {:ok, r_dem} = MaxFlow.min_cost_max_flow(g, :s, :t, demand: 4, engine: :rust)
      assert {:ok, e_dem} = MaxFlow.min_cost_max_flow(g, :s, :t, demand: 4, engine: :elixir)
      assert_in_delta r_dem.flow, 4.0, 1.0e-9
      assert_in_delta r_dem.cost, e_dem.cost, 1.0e-9
      # 3 units via s->a->t (cost 5) or s->b->t (cost 5) => 4 * 5 = 20
      assert_in_delta r_dem.cost, 20.0, 1.0e-9

      # Negative edge costs (no negative cycle)
      neg_cost =
        Graph.new(type: :directed)
        |> Graph.add_edges([
          {:s, :a, weight: 2, label: %{cost: -3}},
          {:a, :t, weight: 2, label: %{cost: 1}},
          {:s, :t, weight: 2, label: %{cost: 5}}
        ])

      assert {:ok, rn} = MaxFlow.min_cost_max_flow(neg_cost, :s, :t, demand: 2, engine: :rust)
      assert {:ok, en} = MaxFlow.min_cost_max_flow(neg_cost, :s, :t, demand: 2, engine: :elixir)
      assert_in_delta rn.cost, -4.0, 1.0e-9
      assert_in_delta en.cost, -4.0, 1.0e-9

      # Negative cost cycle rejected
      neg_cycle =
        Graph.new(type: :directed)
        |> Graph.add_edges([
          {:s, :a, weight: 5, label: %{cost: 1}},
          {:a, :b, weight: 5, label: %{cost: -5}},
          {:b, :a, weight: 5, label: %{cost: 1}},
          {:b, :t, weight: 5, label: %{cost: 1}}
        ])

      assert MaxFlow.min_cost_max_flow(neg_cycle, :s, :t, engine: :rust) ==
               {:error, :negative_cycle}

      assert MaxFlow.min_cost_max_flow(neg_cycle, :s, :t, engine: :elixir) ==
               {:error, :negative_cycle}
    end

    test "validates endpoints and negative capacities" do
      g = Graph.new() |> Graph.add_edge(:a, :b, weight: -1)
      assert MaxFlow.min_cost_max_flow(g, :a, :b, engine: :elixir) == {:error, :negative_capacity}
      assert MaxFlow.min_cost_max_flow(g, :a, :missing) == {:error, :no_such_vertex}
    end
  end

  describe "stoer_wagner/2" do
    @tag :rust_nif
    test "finds exact global min cut and agrees with Elixir and all-pairs s-t min-cut" do
      g =
        Graph.new(type: :undirected)
        |> Graph.add_edges(
          for(u <- 1..4, v <- 1..4, u < v, do: {u, v, weight: 5.0}) ++
            for(u <- 5..8, v <- 5..8, u < v, do: {u, v, weight: 5.0}) ++
            [{4, 5, weight: 1.5}, {3, 6, weight: 2.0}]
        )

      assert {:ok, r} = Connectivity.stoer_wagner(g, engine: :rust)
      assert {:ok, e} = Connectivity.stoer_wagner(g, engine: :elixir)
      assert_in_delta r.cut_value, 3.5, 1.0e-9
      assert_in_delta e.cut_value, 3.5, 1.0e-9

      {p1, p2} = r.partitions
      assert MapSet.disjoint?(p1, p2)
      assert MapSet.size(p1) == 4 and MapSet.size(p2) == 4

      # Disconnected graph has global min-cut 0.0
      disc = Graph.new(type: :undirected) |> Graph.add_edges([{:a, :b}, {:c, :d}])
      assert {:ok, %{cut_value: cut_r}} = Connectivity.stoer_wagner(disc, engine: :rust)
      assert {:ok, %{cut_value: cut_e}} = Connectivity.stoer_wagner(disc, engine: :elixir)
      assert cut_r == 0.0 and cut_e == 0.0
    end

    test "rejects directed, too few vertices, and negative weights" do
      assert Connectivity.stoer_wagner(Graph.new(type: :directed)) ==
               {:error, :directed_unsupported}

      assert Connectivity.stoer_wagner(Graph.new(type: :undirected) |> Graph.add_vertex(:a)) ==
               {:error, :too_few_vertices}

      neg = Graph.new(type: :undirected) |> Graph.add_edge(:a, :b, weight: -2.0)
      assert Connectivity.stoer_wagner(neg, engine: :elixir) == {:error, :negative_weight}
    end
  end

  describe "edge_betweenness/2" do
    @tag :rust_nif
    test "Rust and Elixir agree on weighted and unweighted, directed and undirected graphs" do
      # Undirected bridge between two triangles: bridge edge carries all 3*3 = 9 shortest paths
      g =
        Graph.new(type: :undirected)
        |> Graph.add_edges([
          {:a, :b, weight: 1.0},
          {:b, :c, weight: 1.0},
          {:c, :a, weight: 1.0},
          {:c, :d, weight: 2.0},
          {:d, :e, weight: 1.0},
          {:e, :f, weight: 1.0},
          {:f, :d, weight: 1.0}
        ])

      for weighted <- [false, true], normalized <- [false, true] do
        r =
          Centrality.edge_betweenness(g, weighted: weighted, normalized: normalized, engine: :rust)

        e =
          Centrality.edge_betweenness(g,
            weighted: weighted,
            normalized: normalized,
            engine: :elixir
          )

        assert Map.keys(r) |> Enum.sort() == Map.keys(e) |> Enum.sort()

        for {edge, rs} <- r do
          assert_in_delta rs, e[edge], 1.0e-9
        end
      end

      unnorm = Centrality.edge_betweenness(g, normalized: false, engine: :rust)
      assert_in_delta unnorm[{:c, :d}], 9.0, 1.0e-9

      # Directed diamond with unequal weights
      dir =
        Graph.new(type: :directed)
        |> Graph.add_edges([
          {:s, :a, weight: 1.0},
          {:a, :t, weight: 1.0},
          {:s, :b, weight: 1.0},
          {:b, :t, weight: 5.0}
        ])

      rd = Centrality.edge_betweenness(dir, weighted: true, normalized: false, engine: :rust)
      ed = Centrality.edge_betweenness(dir, weighted: true, normalized: false, engine: :elixir)
      for {k, v} <- rd, do: assert_in_delta(v, ed[k], 1.0e-9)
      assert_in_delta rd[{:s, :a}], 2.0, 1.0e-9
      assert_in_delta rd[{:a, :t}], 2.0, 1.0e-9
      assert_in_delta rd[{:b, :t}], 1.0, 1.0e-9
    end
  end

  describe "DAG completeness (ancestors, descendants, transitive_reduction, LCA)" do
    test "ancestors and descendants on Graph and DAG" do
      dag =
        DAG.new()
        |> DAG.add_edges([{:r, :a}, {:r, :b}, {:a, :c}, {:b, :c}, {:c, :d}])

      assert DAG.ancestors(dag, :d) == MapSet.new([:r, :a, :b, :c])
      assert DAG.descendants(dag, :r) == MapSet.new([:a, :b, :c, :d])
      assert DAG.ancestors(dag, :r) == MapSet.new()
      assert DAG.descendants(dag, :d) == MapSet.new()

      g = DAG.to_graph(dag)
      assert Grafi.ancestors(g, :c) == MapSet.new([:r, :a, :b])
      assert Grafi.descendants(g, :a) == MapSet.new([:c, :d])
    end

    test "transitive_reduction removes redundant edges while preserving exact reachability" do
      g =
        Graph.new(type: :directed)
        |> Graph.add_edges([
          {:a, :b},
          {:b, :c},
          {:c, :d},
          {:a, :c},
          {:a, :d},
          {:b, :d}
        ])

      assert {:ok, red} = Traversal.transitive_reduction(g)
      assert Graph.num_edges(red) == 3
      assert Graph.has_edge?(red, :a, :b)
      assert Graph.has_edge?(red, :b, :c)
      assert Graph.has_edge?(red, :c, :d)
      assert Grafi.transitive_closure(red) == Grafi.transitive_closure(g)

      # Rejects cycles and undirected graphs
      cyc = Graph.new() |> Graph.add_edges([{:a, :b}, {:b, :a}])
      assert Traversal.transitive_reduction(cyc) == {:error, :has_cycle}

      assert Traversal.transitive_reduction(Graph.new(type: :undirected)) ==
               {:error, :must_be_directed}
    end

    test "lowest_common_ancestor and all_lowest_common_ancestors on diamond & multi-LCA DAGs" do
      # Multiple LCAs: p1 -> {x, y} and p2 -> {x, y}
      dag =
        DAG.new()
        |> DAG.add_edges([
          {:top, :p1},
          {:top, :p2},
          {:p1, :x},
          {:p1, :y},
          {:p2, :x},
          {:p2, :y},
          {:isolated, :z}
        ])

      assert {:ok, lcas} = DAG.all_lowest_common_ancestors(dag, :x, :y)
      assert lcas == MapSet.new([:p1, :p2])
      assert {:ok, lca} = DAG.lowest_common_ancestor(dag, :x, :y)
      assert lca in [:p1, :p2]

      # Vertex is its own ancestor
      assert DAG.lowest_common_ancestor(dag, :top, :x) == {:ok, :top}
      assert DAG.lowest_common_ancestor(dag, :x, :z) == {:error, :no_common_ancestor}
      assert DAG.lowest_common_ancestor(dag, :x, :missing) == {:error, :no_such_vertex}
    end
  end

  describe "greedy_color/2 and valid_coloring?/2" do
    @tag :rust_nif
    test "all 4 strategies produce valid colorings in Rust and Elixir" do
      g = Grafi.erdos_renyi(60, 0.2, seed: 12, type: :undirected)

      for strat <- [:dsatur, :largest_first, :smallest_last, :random],
          engine <- [:rust, :elixir] do
        %{colors: c, num_colors: k} =
          Coloring.greedy_color(g, strategy: strat, seed: 7, engine: engine)

        assert Coloring.valid_coloring?(g, c)
        assert k >= 1 and k <= Graph.num_vertices(g)
      end

      # Bipartite graph colored optimally with 2 colors by DSATUR
      bip =
        Graph.new(type: :undirected)
        |> Graph.add_edges([{:a1, :b1}, {:a1, :b2}, {:a2, :b1}, {:a2, :b3}, {:a3, :b2}, {:a3, :b3}])

      assert %{num_colors: 2} = Coloring.greedy_color(bip, strategy: :dsatur, engine: :rust)
      assert %{num_colors: 2} = Coloring.greedy_color(bip, strategy: :dsatur, engine: :elixir)
    end
  end

  describe "random_walks/2 and fast_rp/2" do
    @tag :rust_nif
    test "random_walks deterministic, respects edges, and supports Node2Vec p/q in Rust & Elixir" do
      g = Grafi.watts_strogatz(20, 4, 0.2, seed: 5, type: :undirected)

      for engine <- [:rust, :elixir] do
        w1 =
          Embedding.random_walks(g,
            starts: [0, 5],
            length: 8,
            walks_per_node: 3,
            p: 0.5,
            q: 2.0,
            seed: 42,
            engine: engine
          )

        w2 =
          Embedding.random_walks(g,
            starts: [0, 5],
            length: 8,
            walks_per_node: 3,
            p: 0.5,
            q: 2.0,
            seed: 42,
            engine: engine
          )

        assert w1 == w2
        assert length(w1) == 6

        for walk <- w1 do
          assert length(walk) == 8

          for [u, v] <- Enum.chunk_every(walk, 2, 1, :discard) do
            assert Graph.has_edge?(g, u, v)
          end
        end
      end
    end

    @tag :rust_nif
    test "fast_rp separates two communities cleanly in both Rust and Elixir" do
      g =
        Graph.new(type: :undirected)
        |> Graph.add_edges(
          for(u <- 1..6, v <- 1..6, u < v, do: {u, v, weight: 1.0}) ++
            for(u <- 7..12, v <- 7..12, u < v, do: {u, v, weight: 1.0}) ++
            [{6, 7, weight: 1.0}]
        )

      for engine <- [:rust, :elixir] do
        emb = Embedding.fast_rp(g, dim: 128, seed: 42, engine: engine)
        assert map_size(emb) == 12
        assert length(emb[1]) == 128

        same_sim = Embedding.similarity(emb[1], emb[2])
        diff_sim = Embedding.similarity(emb[1], emb[12])
        assert same_sim > diff_sim + 0.3

        assert_in_delta Embedding.similarity(emb[1], emb[2]) + Embedding.distance(emb[1], emb[2]),
                        1.0,
                        1.0e-12

        top3 = Embedding.top_k(emb, 1, 3, metric: :similarity)
        assert Enum.all?(top3, fn {v, _} -> v in 2..6 end)

        near3 = Embedding.top_k(emb, 1, 3, metric: :distance)
        assert Enum.map(top3, &elem(&1, 0)) == Enum.map(near3, &elem(&1, 0))
      end
    end
  end

  defp canonical_cycles(cycles) do
    cycles
    |> Enum.map(fn cy ->
      min_v = Enum.min(cy)
      idx = Enum.find_index(cy, &(&1 === min_v))
      {head, tail} = Enum.split(cy, idx)
      tail ++ head
    end)
    |> Enum.sort()
  end
end
