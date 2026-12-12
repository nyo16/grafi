defmodule Grafi.Algo.CommunityTest do
  use ExUnit.Case, async: true

  alias Grafi.Algo.Community
  alias Grafi.Graph

  doctest Grafi.Algo.Community

  # `label_propagation_simple/2` is pure Elixir; the native-backed functions
  # have no Elixir engine.
  describe "label_propagation_simple/2" do
    test "empty graph yields no communities" do
      result = Community.label_propagation_simple(Graph.new(type: :undirected))

      assert result.membership == %{}
      assert result.communities == %{}
      assert result.n_communities == 0
    end

    test "single vertex yields exactly one community containing it" do
      g = Graph.new(type: :undirected) |> Graph.add_vertex(:a)
      result = Community.label_propagation_simple(g)

      assert result.n_communities == 1
      assert Map.keys(result.membership) == [:a]
    end

    test "membership covers exactly the vertex set" do
      g =
        Graph.new(type: :undirected)
        |> Graph.add_edges([{:a, :b}, {:b, :c}, {:x, :y}])

      result = Community.label_propagation_simple(g)

      assert MapSet.new(Map.keys(result.membership)) ==
               MapSet.new(Graph.vertices(g))
    end

    test "communities partition the vertex set" do
      g =
        Graph.new(type: :undirected)
        |> Graph.add_edges([{:a, :b}, {:b, :c}, {:c, :a}, {:x, :y}, {:y, :z}, {:z, :x}])

      result = Community.label_propagation_simple(g)

      members = result.communities |> Map.values() |> List.flatten()
      # Every vertex appears exactly once across all communities.
      assert Enum.sort(members) == Enum.sort(Graph.vertices(g))
      assert length(members) == length(Enum.uniq(members))
      assert result.n_communities == map_size(result.communities)
    end

    test "two disjoint cliques resolve to (at least) two communities" do
      # Disconnected components can never share a label, so the count is
      # deterministic despite the internal Enum.shuffle.
      g =
        Graph.new(type: :undirected)
        |> Graph.add_edges([{:a, :b}, {:b, :c}, {:c, :a}, {:x, :y}, {:y, :z}, {:z, :x}])

      result = Community.label_propagation_simple(g)

      assert result.n_communities >= 2
      # a/b/c must not share a community with x/y/z.
      abc_labels = Enum.map([:a, :b, :c], &result.membership[&1]) |> MapSet.new()
      xyz_labels = Enum.map([:x, :y, :z], &result.membership[&1]) |> MapSet.new()
      assert MapSet.disjoint?(abc_labels, xyz_labels)
    end

    # A sweep that changes nothing ends propagation. Without that early exit
    # this call would run all 1e8 sweeps and hit the 10 s test timeout.
    @tag timeout: 10_000
    test "stops at the first sweep with no change, however large :max_iter is" do
      g =
        Graph.new(type: :undirected)
        |> Graph.add_edges([{:a, :b}, {:b, :c}, {:c, :a}, {:c, :d}, {:x, :y}, {:y, :z}, {:z, :x}])
        |> Graph.add_vertex(:lonely)

      result = Community.label_propagation_simple(g, max_iter: 100_000_000)

      # The result is a fixpoint: every vertex with neighbours holds a label
      # that is most common among them, which forces each triangle to agree.
      for v <- Graph.vertices(g), ns = Graph.neighbors(g, v), ns != [] do
        freqs = Enum.frequencies_by(ns, &result.membership[&1])
        assert freqs[result.membership[v]] == Enum.max(Map.values(freqs))
      end

      assert result.n_communities == 3
      assert result.membership[:a] == result.membership[:b]
      assert result.membership[:x] == result.membership[:z]
    end

    test ":max_iter replaces :iterations and must be a positive integer" do
      g = Graph.new(type: :undirected) |> Graph.add_edge(:a, :b)

      assert_raise ArgumentError, ~r/unknown keys \[:iterations\]/, fn ->
        Community.label_propagation_simple(g, iterations: 5)
      end

      assert_raise ArgumentError, ~r/:max_iter/, fn ->
        Community.label_propagation_simple(g, max_iter: 0)
      end
    end
  end

  describe "options" do
    test "every function with options rejects an unknown key" do
      g = Graph.new(type: :undirected) |> Graph.add_edge(:a, :b)

      for fun <- [
            &Community.louvain/2,
            &Community.leiden/2,
            &Community.label_propagation/2,
            &Community.label_propagation_simple/2
          ] do
        assert_raise ArgumentError, ~r/unknown keys \[:bogus\]/, fn -> fun.(g, bogus: 1) end
      end
    end
  end

  describe "NIF-backed functions without the NIF engine" do
    test "engine: :elixir returns {:error, :nif_not_available}" do
      g = Graph.new(type: :undirected) |> Graph.add_edges([{:a, :b}, {:b, :c}])

      assert Community.louvain(g, engine: :elixir) == {:error, :nif_not_available}
      assert Community.leiden(g, engine: :elixir) == {:error, :nif_not_available}
      assert Community.label_propagation(g, engine: :elixir) == {:error, :nif_not_available}
    end
  end

  describe "NIF-backed functions on two disjoint K4s" do
    @describetag :nif

    setup do
      k4 = fn off -> for i <- 0..2, j <- (i + 1)..3, do: {i + off, j + off} end
      %{g: Graph.new(type: :undirected) |> Graph.add_edges(k4.(0) ++ k4.(10))}
    end

    # Two equal disjoint cliques, each with half of the 12 edges and half of
    # the total degree: Q = 2 · (6/12 − (12/24)²) = 0.5.
    @expected_modularity 0.5
    @expected_partition MapSet.new([MapSet.new(0..3), MapSet.new(10..13)])

    defp partition(%{communities: communities}),
      do: communities |> Map.values() |> MapSet.new(&MapSet.new/1)

    test "louvain finds the two cliques", %{g: g} do
      assert {:ok, result} = Community.louvain(g)
      assert result.n_communities == 2
      assert partition(result) == @expected_partition
      assert_in_delta result.modularity, @expected_modularity, 1.0e-12
    end

    test "leiden (modularity) finds the two cliques", %{g: g} do
      assert {:ok, result} = Community.leiden(g)
      assert result.n_communities == 2
      assert partition(result) == @expected_partition
      assert_in_delta result.modularity, @expected_modularity, 1.0e-12
    end

    test "leiden (cpm) finds the two cliques and reports modularity", %{g: g} do
      assert {:ok, result} = Community.leiden(g, objective: :cpm, resolution: 0.5)
      assert partition(result) == @expected_partition
      assert_in_delta result.modularity, @expected_modularity, 1.0e-12
    end

    test "label propagation never merges disconnected cliques", %{g: g} do
      assert {:ok, result} = Community.label_propagation(g)

      for community <- partition(result) do
        assert MapSet.subset?(community, MapSet.new(0..3)) or
                 MapSet.subset?(community, MapSet.new(10..13))
      end
    end

    test "label propagation runs on a directed graph without merging the cliques" do
      k4 = fn off -> for i <- 0..3, j <- 0..3, i != j, do: {i + off, j + off} end
      g = Graph.new(type: :directed) |> Graph.add_edges(k4.(0) ++ k4.(10))

      assert {:ok, %{membership: m} = result} = Community.label_propagation(g)
      assert Enum.sort(Map.keys(m)) == Enum.to_list(0..3) ++ Enum.to_list(10..13)

      for community <- partition(result) do
        assert MapSet.subset?(community, MapSet.new(0..3)) or
                 MapSet.subset?(community, MapSet.new(10..13))
      end
    end

    test "label propagation on one-directional directed cycles keeps the components apart" do
      cycle = fn off -> for i <- 0..3, do: {i + off, rem(i + 1, 4) + off} end
      g = Graph.new(type: :directed) |> Graph.add_edges(cycle.(0) ++ cycle.(10))

      assert {:ok, %{membership: m} = result} = Community.label_propagation(g)
      assert Enum.sort(Map.keys(m)) == Enum.to_list(0..3) ++ Enum.to_list(10..13)

      for community <- partition(result) do
        assert MapSet.subset?(community, MapSet.new(0..3)) or
                 MapSet.subset?(community, MapSet.new(10..13))
      end
    end
  end

  describe "Rust engine quality and invariants (R3.5)" do
    @describetag :rust_nif

    defp ring_of_cliques(num_cliques, clique_size) do
      edges =
        for c <- 0..(num_cliques - 1), reduce: [] do
          acc ->
            base = c * clique_size

            clique_edges =
              for i <- 0..(clique_size - 2), j <- (i + 1)..(clique_size - 1) do
                {base + i, base + j}
              end

            next_base = rem(c + 1, num_cliques) * clique_size
            [{base + clique_size - 1, next_base} | clique_edges] ++ acc
        end

      truth =
        for c <- 0..(num_cliques - 1), i <- 0..(clique_size - 1), into: %{} do
          {c * clique_size + i, c}
        end

      {Graph.new(type: :undirected) |> Graph.add_edges(edges), truth}
    end

    defp nmi(a, b) do
      vs = Map.keys(a)
      n = length(vs)

      if n == 0 do
        1.0
      else
        ca = Enum.frequencies_by(vs, &a[&1])
        cb = Enum.frequencies_by(vs, &b[&1])
        joint = Enum.frequencies_by(vs, &{a[&1], b[&1]})

        entropy = fn counts ->
          counts
          |> Map.values()
          |> Enum.reduce(0.0, fn c, acc ->
            p = c / n
            acc - p * :math.log(p)
          end)
        end

        ha = entropy.(ca)
        hb = entropy.(cb)

        if ha + hb == 0.0 do
          1.0
        else
          mi =
            Enum.reduce(joint, 0.0, fn {{i, j}, nij}, acc ->
              pij = nij / n
              pi = ca[i] / n
              pj = cb[j] / n
              acc + pij * :math.log(pij / (pi * pj))
            end)

          2.0 * mi / (ha + hb)
        end
      end
    end

    defp expected_undirected_modularity(g, membership) do
      # Undirected modularity at resolution 1 (self-loop counted twice in degree).
      edges = Graph.edges(g)
      two_m = Enum.reduce(edges, 0.0, fn e, acc -> acc + 2.0 * e.weight end)

      if two_m == 0.0 do
        0.0
      else
        {sigma_in, sigma_tot} =
          Enum.reduce(edges, {%{}, %{}}, fn %{from: u, to: v, weight: w}, {sin, stot} ->
            cu = membership[u]
            cv = membership[v]
            stot = stot |> Map.update(cu, w, &(&1 + w)) |> Map.update(cv, w, &(&1 + w))
            sin = if cu == cv, do: Map.update(sin, cu, 2.0 * w, &(&1 + 2.0 * w)), else: sin
            {sin, stot}
          end)

        Enum.reduce(Map.keys(sigma_tot), 0.0, fn c, acc ->
          s_in = Map.get(sigma_in, c, 0.0)
          s_tot = Map.fetch!(sigma_tot, c)
          acc + s_in / two_m - :math.pow(s_tot / two_m, 2)
        end)
      end
    end

    defp assert_valid_partition(g, result) do
      vs = Graph.vertices(g)
      assert MapSet.new(Map.keys(result.membership)) == MapSet.new(vs)
      assert result.n_communities == map_size(result.communities)
      members = result.communities |> Map.values() |> List.flatten()
      assert length(members) == length(vs)
      assert MapSet.new(members) == MapSet.new(vs)

      if g.type == :undirected do
        expected_q = expected_undirected_modularity(g, result.membership)
        assert_in_delta result.modularity, expected_q, 1.0e-9
      end
    end

    defp communities_connected?(g, %{communities: communities}) do
      Enum.all?(Map.values(communities), fn members ->
        if length(members) <= 1 do
          true
        else
          sub = Graph.subgraph(g, members)
          Enum.count(Grafi.Algo.Traversal.bfs(sub, hd(members))) == length(members)
        end
      end)
    end

    test "planted ring of cliques: NMI >= 0.95, consistent modularity, connected Leiden, deterministic" do
      {g, truth} = ring_of_cliques(8, 6)

      for {label, fun} <- [
            {"louvain", &Community.louvain(&1, engine: :rust)},
            {"leiden_mod", &Community.leiden(&1, engine: :rust)},
            {"leiden_cpm", &Community.leiden(&1, objective: :cpm, resolution: 0.5, engine: :rust)},
            {"lpa", &Community.label_propagation(&1, engine: :rust)}
          ] do
        assert {:ok, r1} = fun.(g)
        assert {:ok, r2} = fun.(g)
        assert r1 == r2, "#{label} is not deterministic"
        assert_valid_partition(g, r1)
        score = nmi(r1.membership, truth)
        assert score >= 0.95, "#{label} NMI was #{score}"

        if String.starts_with?(label, "leiden") do
          assert communities_connected?(g, r1), "#{label} produced a disconnected community"
        end
      end
    end

    test "Leiden communities are connected across random graphs and resolutions" do
      for seed <- 1..5 do
        g = Grafi.Generators.erdos_renyi(60, 0.08, seed: seed, type: :undirected)

        for opts <- [
              [objective: :modularity, resolution: 0.5],
              [objective: :modularity, resolution: 1.0],
              [objective: :modularity, resolution: 2.0],
              [objective: :cpm, resolution: 0.2],
              [objective: :cpm, resolution: 0.7]
            ] do
          assert {:ok, res} = Community.leiden(g, Keyword.put(opts, :engine, :rust))
          assert_valid_partition(g, res)
          assert communities_connected?(g, res)
        end
      end
    end

    test "strict vertex ids: 1 and 1.0 stay distinct vertices" do
      g =
        Graph.new(type: :undirected)
        |> Graph.add_edges([{1, 2}, {2, 3}, {3, 1}, {1.0, 2.0}, {2.0, 3.0}, {3.0, 1.0}])

      for fun <- [
            &Community.louvain(&1, engine: :rust),
            &Community.leiden(&1, engine: :rust),
            &Community.label_propagation(&1, engine: :rust)
          ] do
        assert {:ok, res} = fun.(g)
        assert_valid_partition(g, res)
        assert Map.has_key?(res.membership, 1)
        assert Map.has_key?(res.membership, 1.0)
        assert res.membership[1] != res.membership[1.0]
      end
    end

    @tag :igraph_nif
    test "modularity agrees within 0.02 of igraph on fixture graphs" do
      {ring, _} = ring_of_cliques(8, 6)
      er1 = Grafi.Generators.erdos_renyi(100, 0.08, seed: 11, type: :undirected)
      er2 = Grafi.Generators.erdos_renyi(120, 0.06, seed: 22, type: :undirected)

      for {name, g} <- [{"ring", ring}, {"er1", er1}, {"er2", er2}] do
        assert {:ok, r_louv} = Community.louvain(g, engine: :rust)
        assert {:ok, i_louv} = Community.louvain(g, engine: :igraph)

        assert abs(r_louv.modularity - i_louv.modularity) <= 0.02,
               "louvain #{name}: rust=#{r_louv.modularity} igraph=#{i_louv.modularity}"

        assert {:ok, r_leid} = Community.leiden(g, engine: :rust)
        assert {:ok, i_leid} = Community.leiden(g, engine: :igraph)

        assert abs(r_leid.modularity - i_leid.modularity) <= 0.02,
               "leiden #{name}: rust=#{r_leid.modularity} igraph=#{i_leid.modularity}"

        assert {:ok, r_cpm} =
                 Community.leiden(g, objective: :cpm, resolution: 0.3, engine: :rust)

        assert {:ok, i_cpm} =
                 Community.leiden(g, objective: :cpm, resolution: 0.3, engine: :igraph)

        # igraph's unseeded Leiden CPM varies by ~0.025 on random ER graphs
        # (and Rust's deterministic pass often finds a slightly higher quality
        # partition), so allow Rust to exceed igraph by up to 0.05 while still
        # ensuring it never trails igraph by more than 0.02.
        assert r_cpm.modularity >= i_cpm.modularity - 0.02 and
                 abs(r_cpm.modularity - i_cpm.modularity) <= 0.05,
               "leiden cpm #{name}: rust=#{r_cpm.modularity} igraph=#{i_cpm.modularity}"
      end
    end

    test "must not hang on zero-weight graph, single vertex, or large star" do
      zero =
        Graph.new(type: :undirected)
        |> Graph.add_edges([{:a, :b, weight: 0.0}, {:b, :c, weight: 0.0}])

      single = Graph.new(type: :undirected) |> Graph.add_vertex(:only)

      # 100k-leaf star is covered in Rust unit tests; here we exercise the full
      # Elixir -> CSR -> Rust NIF round trip on a 5k-leaf star inside a Task.
      star =
        Enum.reduce(1..5_000, Graph.new(type: :undirected), &Graph.add_edge(&2, 0, &1))

      for g <- [zero, single, star],
          fun <- [
            &Community.louvain(&1, engine: :rust),
            &Community.leiden(&1, engine: :rust),
            &Community.leiden(&1, objective: :cpm, resolution: 0.5, engine: :rust),
            &Community.label_propagation(&1, engine: :rust)
          ] do
        task = Task.async(fn -> fun.(g) end)
        assert {:ok, {:ok, res}} = Task.yield(task, 5_000) || Task.shutdown(task, :brutal_kill)
        assert res.n_communities >= 1
      end
    end
  end
end
