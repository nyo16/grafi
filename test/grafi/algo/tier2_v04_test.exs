defmodule Grafi.Algo.Tier2V04Test do
  use ExUnit.Case, async: true

  alias Grafi.Algo.{Approximation, Dominators, Eulerian, Isomorphism, Matching, Metrics, Ops}
  alias Grafi.Graph

  doctest Ops
  doctest Dominators
  doctest Eulerian
  doctest Approximation

  describe "Graph operations (Grafi.Algo.Ops)" do
    test "union, disjoint_union, compose, intersection, difference" do
      g1 = Graph.new() |> Graph.add_edges([{:a, :b, weight: 2.0}, {:b, :c, weight: 3.0}])
      g2 = Graph.new() |> Graph.add_edges([{:b, :c, weight: 5.0}, {:c, :d, weight: 4.0}])
      g3 = Graph.new() |> Graph.add_edge(:x, :y)

      u = Ops.union(g1, g3)
      assert Graph.num_vertices(u) == 5 and Graph.num_edges(u) == 3

      assert_raise ArgumentError, fn -> Ops.union(g1, g2) end
      assert_raise ArgumentError, fn -> Ops.union(g1, Graph.new(type: :undirected)) end

      du = Ops.disjoint_union(g1, g1)
      assert Graph.num_vertices(du) == 6 and Graph.num_edges(du) == 4
      assert Graph.has_edge?(du, {0, :a}, {0, :b})
      assert Graph.has_edge?(du, {1, :a}, {1, :b})

      comp = Ops.compose(g1, g2)
      assert Graph.num_vertices(comp) == 4 and Graph.num_edges(comp) == 3

      inter = Ops.intersection(g1, g2)
      assert Enum.sort(Graph.vertices(inter)) == [:b, :c]
      assert Graph.has_edge?(inter, :b, :c) and Graph.num_edges(inter) == 1

      diff = Ops.difference(g1, g2)
      assert Graph.has_edge?(diff, :a, :b) and not Graph.has_edge?(diff, :b, :c)
    end

    test "complement, contract_vertices, and line_graph" do
      p4 = Grafi.path_graph(4, type: :undirected)
      c = Ops.complement(p4)
      # K4 has 6 edges, P4 has 3 => complement has 3 edges
      assert Graph.num_edges(c) == 3
      assert Graph.has_edge?(c, 0, 2) and Graph.has_edge?(c, 0, 3) and Graph.has_edge?(c, 1, 3)

      dir = Graph.new(type: :directed) |> Graph.add_edges([{:a, :b}, {:b, :c}])
      dc = Ops.complement(dir)
      # 3*2 = 6 possible directed edges - 2 existing = 4
      assert Graph.num_edges(dc) == 4

      contracted = Ops.contract_vertices(p4, 0, 1)
      assert not Graph.has_vertex?(contracted, 1)
      assert Graph.has_edge?(contracted, 0, 2)
      assert not Graph.has_edge?(contracted, 0, 0)

      with_loop = Ops.contract_vertices(p4, 0, 1, self_loops: true)
      assert Graph.has_edge?(with_loop, 0, 0)

      # Line graph of K1,3 star is K3 triangle
      star = Enum.reduce(1..3, Graph.new(type: :undirected), &Graph.add_edge(&2, 0, &1))
      lg = Ops.line_graph(star)
      assert Graph.num_vertices(lg) == 3 and Graph.num_edges(lg) == 3

      # Directed line graph of a->b->c has 1 edge {a,b} -> {b,c}
      dlg = Ops.line_graph(dir)
      assert Graph.num_vertices(dlg) == 2 and Graph.num_edges(dlg) == 1
      assert Graph.has_edge?(dlg, {:a, :b}, {:b, :c})
    end
  end

  describe "Dominators (immediate_dominators & dominance_frontiers)" do
    @tag :rust_nif
    test "Rust and Elixir agree on classic CFG with loop and diamond" do
      # Classic Cooper-Harvey-Kennedy CFG: 0->1, 1->2, 1->3, 2->4, 3->4, 4->1, plus unreachable 5
      g =
        Graph.new(type: :directed)
        |> Graph.add_edges([
          {:entry, :loop},
          {:loop, :then},
          {:loop, :else},
          {:then, :join},
          {:else, :join},
          {:join, :loop}
        ])
        |> Graph.add_vertex(:unreachable)

      assert {:ok, r_idom} = Dominators.immediate_dominators(g, :entry, engine: :rust)
      assert {:ok, e_idom} = Dominators.immediate_dominators(g, :entry, engine: :elixir)
      assert r_idom == e_idom
      assert r_idom == %{entry: :entry, loop: :entry, then: :loop, else: :loop, join: :loop}
      assert not Map.has_key?(r_idom, :unreachable)

      assert {:ok, r_df} = Dominators.dominance_frontiers(g, :entry, engine: :rust)
      assert {:ok, e_df} = Dominators.dominance_frontiers(g, :entry, engine: :elixir)
      assert r_df == e_df
      assert r_df[:then] == MapSet.new([:join])
      assert r_df[:else] == MapSet.new([:join])
      assert r_df[:join] == MapSet.new([:loop])
      assert r_df[:loop] == MapSet.new([:loop])
    end

    test "dominators Elixir fallback and missing start vertex" do
      g = Graph.new() |> Graph.add_edges([{:a, :b}, {:b, :c}])
      assert {:ok, %{a: :a, b: :a, c: :b}} = Dominators.immediate_dominators(g, :a, engine: :elixir)
      assert Dominators.immediate_dominators(g, :missing) == {:error, :no_such_vertex}
      assert Dominators.dominance_frontiers(g, :missing) == {:error, :no_such_vertex}
    end
  end

  describe "Attributed VF2 isomorphism (:node_match and :edge_match)" do
    test "node_match and edge_match filter isomorphic and subgraph matches" do
      # Host: typed fraud-style motif Account -> Shell -> Account + normal Account -> Merchant -> Account
      host =
        Graph.new(type: :directed)
        |> Graph.add_vertex(:a1, label: :account)
        |> Graph.add_vertex(:s1, label: :shell)
        |> Graph.add_vertex(:a2, label: :account)
        |> Graph.add_vertex(:m1, label: :merchant)
        |> Graph.add_edges([
          {:a1, :s1, weight: 50_000.0, label: :wire},
          {:s1, :a2, weight: 49_000.0, label: :wire},
          {:a1, :m1, weight: 20.0, label: :card},
          {:m1, :a2, weight: 20.0, label: :card}
        ])

      pat =
        Graph.new(type: :directed)
        |> Graph.add_vertex(:p1, label: :account)
        |> Graph.add_vertex(:p2, label: :shell)
        |> Graph.add_vertex(:p3, label: :account)
        |> Graph.add_edges([
          {:p1, :p2, weight: 10_000.0, label: :wire},
          {:p2, :p3, weight: 10_000.0, label: :wire}
        ])

      # Structurally there are 2 matches (via :s1 and via :m1)
      assert {:ok, 2} = Isomorphism.count_subgraph_isomorphisms(host, pat)

      # With node_match: &==/2 only the :shell path matches!
      assert Isomorphism.subgraph_isomorphic?(host, pat, node_match: &==/2)
      assert {:ok, 1} = Isomorphism.count_subgraph_isomorphisms(host, pat, node_match: &==/2)
      assert {:ok, mapping} = Isomorphism.subgraph_isomorphism(host, pat, node_match: &==/2)
      assert mapping == %{p1: :a1, p2: :s1, p3: :a2}

      # With edge_match requiring host wire amount >= pattern threshold
      edge_ok? = fn host_edges, pat_edges ->
        min_w = pat_edges |> Enum.map(& &1.weight) |> Enum.min()
        Enum.any?(host_edges, fn e -> e.label == :wire and e.weight >= min_w end)
      end

      assert {:ok, 1} = Isomorphism.count_subgraph_isomorphisms(host, pat, edge_match: edge_ok?)

      # Rejects when threshold is too high
      high_pat =
        Graph.new(type: :directed)
        |> Graph.add_edges([{:p1, :p2, weight: 100_000.0}, {:p2, :p3, weight: 100_000.0}])

      assert not Isomorphism.subgraph_isomorphic?(host, high_pat, edge_match: edge_ok?)

      # Full isomorphism with 4-arity node_match
      g1 =
        Graph.new(type: :undirected)
        |> Graph.add_vertex(:x, label: :red)
        |> Graph.add_vertex(:y, label: :blue)
        |> Graph.add_edge(:x, :y)

      g2 =
        Graph.new(type: :undirected)
        |> Graph.add_vertex(1, label: :blue)
        |> Graph.add_vertex(2, label: :red)
        |> Graph.add_edge(1, 2)

      assert {:ok, %{x: 2, y: 1}} =
               Isomorphism.isomorphism(g1, g2, node_match: fn _u, l1, _v, l2 -> l1 == l2 end)

      # Native engine pin with predicate raises ArgumentError
      assert_raise ArgumentError, fn ->
        Isomorphism.isomorphic?(g1, g2, engine: :rust, node_match: &==/2)
      end
    end
  end

  describe "Network science metrics (Grafi.Algo.Metrics)" do
    test "degree_assortativity, attribute_assortativity, reciprocity, ASPL, global_efficiency, rich_club" do
      # Star is maximally disassortative (-1.0)
      star = Enum.reduce(1..6, Graph.new(type: :undirected), &Graph.add_edge(&2, 0, &1))
      assert_in_delta Metrics.degree_assortativity(star), -1.0, 1.0e-9

      # Attribute assortativity: perfectly homophilous vs perfectly heterophilous
      homo =
        Graph.new(type: :undirected)
        |> Graph.add_vertex(:a, label: :x)
        |> Graph.add_vertex(:b, label: :x)
        |> Graph.add_vertex(:c, label: :y)
        |> Graph.add_vertex(:d, label: :y)
        |> Graph.add_edges([{:a, :b}, {:c, :d}])

      assert_in_delta Metrics.attribute_assortativity(homo), 1.0, 1.0e-9

      hetero =
        Graph.new(type: :undirected)
        |> Graph.add_vertex(:a, label: :x)
        |> Graph.add_vertex(:b, label: :y)
        |> Graph.add_edge(:a, :b)

      assert_in_delta Metrics.attribute_assortativity(hetero), -1.0, 1.0e-9

      # Reciprocity
      dir = Graph.new() |> Graph.add_edges([{:a, :b}, {:b, :a}, {:b, :c}, {:c, :d}])
      assert_in_delta Metrics.reciprocity(dir), 0.5, 1.0e-9
      assert Metrics.reciprocity(star) == 1.0

      # Average shortest path length & global efficiency
      p4 = Grafi.path_graph(4, type: :undirected)
      assert {:ok, avg} = Metrics.average_shortest_path_length(p4)
      assert_in_delta avg, 10.0 / 6.0, 1.0e-9

      disc = Graph.new(type: :undirected) |> Graph.add_edges([{:a, :b}, {:c, :d}])
      assert Metrics.average_shortest_path_length(disc) == {:error, :disconnected}
      assert {:ok, 1.0} = Metrics.average_shortest_path_length(disc, connected: :ignore)

      # Global efficiency on K4 is 1.0, on 2 disjoint edges (4 vertices) is (4*1)/(4*3) = 1/3
      assert_in_delta Metrics.global_efficiency(Grafi.complete_graph(4, type: :undirected)),
                      1.0,
                      1.0e-9

      assert_in_delta Metrics.global_efficiency(disc), 1.0 / 3.0, 1.0e-9

      # Rich-club coefficient on K4 is 1.0 for k = 0, 1, 2
      assert Metrics.rich_club_coefficient(Grafi.complete_graph(4, type: :undirected)) == %{
               0 => 1.0,
               1 => 1.0,
               2 => 1.0
             }
    end
  end

  describe "Eulerian circuits, paths, and Eulerization" do
    test "directed and undirected Eulerian circuits and paths" do
      c5 = Grafi.cycle_graph(5, type: :undirected)
      assert Eulerian.eulerian?(c5)
      assert {:ok, circuit} = Eulerian.eulerian_circuit(c5, source: 0)
      assert length(circuit) == 5
      assert elem(hd(circuit), 0) == 0 and elem(List.last(circuit), 1) == 0

      # Directed figure-8 (two triangles sharing vertex :b)
      fig8 =
        Graph.new(type: :directed)
        |> Graph.add_edges([{:a, :b}, {:b, :c}, {:c, :a}, {:b, :d}, {:d, :e}, {:e, :b}])

      assert Eulerian.eulerian?(fig8)
      assert {:ok, d_circ} = Eulerian.eulerian_circuit(fig8, source: :a)
      assert length(d_circ) == 6
      assert elem(hd(d_circ), 0) == :a and elem(List.last(d_circ), 1) == :a

      # Semi-Eulerian path (undirected & directed)
      p4 = Grafi.path_graph(4, type: :undirected)
      assert not Eulerian.eulerian?(p4)
      assert Eulerian.semi_eulerian?(p4)
      assert {:ok, trail} = Eulerian.eulerian_path(p4)
      assert length(trail) == 3

      # Eulerization makes P4 Eulerian by duplicating the shortest path (3 edges -> 6 edges)
      assert {:ok, e_p4} = Eulerian.eulerize(p4)
      assert Eulerian.eulerian?(e_p4)
      assert {:ok, e_circ} = Eulerian.eulerian_circuit(e_p4)
      assert length(e_circ) == 6
    end
  end

  describe "General matching (Edmonds' Blossom) & Approximations (Steiner Tree, TSP)" do
    @tag :rust_nif
    test "Blossom finds perfect matching on odd-cycle tail and Petersen graph in Rust & Elixir" do
      petersen =
        Graph.new(type: :undirected)
        |> Graph.add_edges([
          {0, 1},
          {1, 2},
          {2, 3},
          {3, 4},
          {4, 0},
          {0, 5},
          {1, 6},
          {2, 7},
          {3, 8},
          {4, 9},
          {5, 7},
          {7, 9},
          {9, 6},
          {6, 8},
          {8, 5}
        ])

      assert {:ok, rm} = Matching.max_cardinality_matching(petersen, engine: :rust)
      assert {:ok, em} = Matching.max_cardinality_matching(petersen, engine: :elixir)
      assert rm.size == 5 and em.size == 5
      assert_valid_matching(petersen, rm.matching)
      assert_valid_matching(petersen, em.matching)

      assert Matching.max_cardinality_matching(Graph.new(type: :directed)) ==
               {:error, :directed_unsupported}
    end

    test "Steiner tree 2-approximation picks shared Steiner hub and prunes useless branches" do
      g =
        Graph.new(type: :undirected)
        |> Graph.add_edges([
          {:a, :hub, weight: 1.0},
          {:b, :hub, weight: 1.0},
          {:c, :hub, weight: 1.0},
          {:hub, :dead_end, weight: 10.0},
          {:a, :b, weight: 5.0},
          {:b, :c, weight: 5.0},
          {:a, :c, weight: 5.0}
        ])

      assert {:ok, %{tree: t, weight: w}} = Approximation.steiner_tree(g, [:a, :b, :c])
      assert_in_delta w, 3.0, 1.0e-9
      assert Graph.has_vertex?(t, :hub)
      assert not Graph.has_vertex?(t, :dead_end)

      assert Approximation.steiner_tree(Graph.new(type: :directed), []) ==
               {:error, :directed_unsupported}
    end

    @tag :rust_nif
    test "TSP 2-opt finds optimal tour on Euclidean square and agrees between Rust & Elixir" do
      # Unit square + diagonals (complete Euclidean graph on 4 corners)
      diag = :math.sqrt(2.0)

      sq =
        Graph.new(type: :undirected)
        |> Graph.add_edges([
          {:a, :b, weight: 1.0},
          {:b, :c, weight: 1.0},
          {:c, :d, weight: 1.0},
          {:d, :a, weight: 1.0},
          {:a, :c, weight: diag},
          {:b, :d, weight: diag}
        ])

      assert {:ok, rt} = Approximation.tsp(sq, start: :a, engine: :rust)
      assert {:ok, et} = Approximation.tsp(sq, start: :a, engine: :elixir)
      assert hd(rt.tour) == :a and List.last(rt.tour) == :a and length(rt.tour) == 5
      assert_in_delta rt.cost, 4.0, 1.0e-9
      assert_in_delta et.cost, 4.0, 1.0e-9
    end

    test "TSP and Blossom Elixir fallbacks run without Rust NIF" do
      c5 = Grafi.cycle_graph(5, type: :undirected)
      assert {:ok, %{cost: c}} = Approximation.tsp(c5, start: 0, engine: :elixir)
      assert_in_delta c, 5.0, 1.0e-9

      g = c5 |> Graph.add_edge(0, 5)
      assert {:ok, %{size: 3}} = Matching.max_cardinality_matching(g, engine: :elixir)
    end
  end

  defp assert_valid_matching(g, matching) do
    for {u, v} <- matching do
      assert matching[v] === u
      assert Graph.has_edge?(g, u, v)
    end
  end
end
