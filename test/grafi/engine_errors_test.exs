defmodule Grafi.EngineErrorsTest do
  # The error policy shared by every engine (see Grafi.NIF): invalid options
  # raise ArgumentError before dispatch, data errors return the same error on
  # any engine, and igraph failures never take the VM down.
  use ExUnit.Case, async: true

  alias Grafi.Algo.{Centrality, Community, Cycles, Isomorphism, ShortestPath}
  alias Grafi.{DAG, Generators, Graph, NIF}
  alias Grafi.Test.Engines

  @engines [:nif, :elixir]

  defp undirected(edges), do: Graph.new(type: :undirected) |> Graph.add_edges(edges)

  defp two_k4s do
    k4 = fn off -> for i <- 0..2, j <- (i + 1)..3, do: {i + off, j + off} end
    undirected(k4.(0) ++ k4.(10))
  end

  defp negative_graph(type) do
    Graph.new(type: type) |> Graph.add_edges([{:a, :b, weight: -1.0}, {:b, :c, weight: 2.0}])
  end

  # A non-isomorphic pair whose search takes seconds on the given engine;
  # see the "VF2 timeout" tests.
  defp hard_isomorphism_pair(:igraph) do
    {Generators.random_regular(200, 3, seed: 1, type: :undirected),
     Generators.random_regular(200, 3, seed: 2, type: :undirected)}
  end

  defp hard_isomorphism_pair(:elixir) do
    {srg_union([:shrikhande, :shrikhande, :shrikhande]),
     srg_union([:shrikhande, :shrikhande, :rook])}
  end

  defp hard_isomorphism_pair(:rust) do
    {srg_union([:shrikhande, :shrikhande, :shrikhande, :shrikhande]),
     srg_union([:shrikhande, :shrikhande, :shrikhande, :rook])}
  end

  # Disjoint copies of the Shrikhande graph and the 4x4 rook's graph, both
  # on Z4 x Z4.
  defp srg_union(kinds) do
    cells = for a <- 0..3, b <- 0..3, do: {a, b}

    edges =
      for {kind, copy} <- Enum.with_index(kinds),
          {a, b} = u <- cells,
          {c, d} = v <- cells,
          u < v,
          srg_adjacent?(kind, {Integer.mod(c - a, 4), Integer.mod(d - b, 4)}, a == c, b == d),
          do: {{copy, a, b}, {copy, c, d}}

    undirected(edges)
  end

  defp srg_adjacent?(:shrikhande, diff, _same_row, _same_col),
    do: diff in [{0, 1}, {0, 3}, {1, 0}, {3, 0}, {1, 1}, {3, 3}]

  defp srg_adjacent?(:rook, _diff, same_row, same_col), do: same_row != same_col

  describe "invalid options raise ArgumentError on native and Elixir engines" do
    for engine <- @engines do
      @engine engine

      test "pagerank damping: 1.5 (#{engine})" do
        assert_raise ArgumentError, ~r/:damping/, fn ->
          Centrality.pagerank(two_k4s(), damping: 1.5, engine: @engine)
        end
      end

      test "pagerank max_iter: 0 (#{engine})" do
        assert_raise ArgumentError, ~r/:max_iter/, fn ->
          Centrality.pagerank(two_k4s(), max_iter: 0, engine: @engine)
        end
      end

      test "leiden resolution: 0.0 (#{engine})" do
        assert_raise ArgumentError, ~r/:resolution/, fn ->
          Community.leiden(two_k4s(), resolution: 0.0, engine: @engine)
        end
      end

      test "leiden overflowing integer resolution (#{engine})" do
        assert_raise ArgumentError, ~r/:resolution/, fn ->
          Community.leiden(two_k4s(), resolution: 10 ** 400, engine: @engine)
        end
      end

      test "leiden unknown objective (#{engine})" do
        assert_raise ArgumentError, ~r/:objective/, fn ->
          Community.leiden(two_k4s(), objective: :surprise, engine: @engine)
        end
      end

      test "betweenness weighted: \"yes\" (#{engine})" do
        assert_raise ArgumentError, ~r/:weighted/, fn ->
          Centrality.betweenness(two_k4s(), weighted: "yes", engine: @engine)
        end
      end

      test "isomorphism timeout: 0 (#{engine})" do
        assert_raise ArgumentError, ~r/:timeout/, fn ->
          Isomorphism.isomorphic?(two_k4s(), two_k4s(), timeout: 0, engine: @engine)
        end
      end

      test "isomorphism timeout above 0xFFFFFFFF ms (#{engine})" do
        for t <- [2 ** 63, 0x1_0000_0000] do
          assert_raise ArgumentError, ~r/:timeout/, fn ->
            Isomorphism.isomorphic?(two_k4s(), two_k4s(), timeout: t, engine: @engine)
          end
        end
      end
    end

    test "unknown :engine" do
      assert_raise ArgumentError, ~r/:engine/, fn ->
        Centrality.pagerank(two_k4s(), engine: :gpu)
      end

      assert_raise ArgumentError, ~r/:engine/, fn ->
        ShortestPath.dijkstra(two_k4s(), 0, 1, engine: :gpu)
      end
    end

    # Each call below hits an early return that skips engine dispatch.
    test "unknown :engine raises even on early-return paths" do
      single = Graph.new() |> Graph.add_vertex(:a)
      empty = Graph.new(type: :undirected)

      calls = [
        fn -> Centrality.closeness(single, engine: :gpu) end,
        fn -> ShortestPath.dijkstra(two_k4s(), 0, :missing, engine: :gpu) end,
        fn -> Isomorphism.isomorphic?(two_k4s(), undirected([{:a, :b}]), engine: :gpu) end,
        fn -> Isomorphism.isomorphism(two_k4s(), undirected([{:a, :b}]), engine: :gpu) end,
        fn -> Isomorphism.subgraph_isomorphic?(two_k4s(), empty, engine: :gpu) end,
        fn -> Isomorphism.subgraph_isomorphism(two_k4s(), empty, engine: :gpu) end,
        fn -> Isomorphism.count_subgraph_isomorphisms(two_k4s(), empty, engine: :gpu) end
      ]

      for call <- calls, do: assert_raise(ArgumentError, ~r/:engine/, call)
    end
  end

  describe "negative edge weights" do
    for engine <- @engines do
      @engine engine

      test "weighted centralities raise ArgumentError (#{engine})" do
        g = negative_graph(:directed)

        assert_raise ArgumentError, fn -> Centrality.pagerank(g, engine: @engine) end
        assert_raise ArgumentError, fn -> Centrality.closeness(g, engine: @engine) end

        assert_raise ArgumentError, fn ->
          Centrality.betweenness(g, weighted: true, engine: @engine)
        end
      end

      test "dijkstra returns {:error, :negative_weight} (#{engine})" do
        assert ShortestPath.dijkstra(negative_graph(:directed), :a, :c, engine: @engine) ==
                 {:error, :negative_weight}
      end
    end

    @tag :nif
    test "unweighted betweenness ignores weights, so negative weights are fine" do
      g = negative_graph(:directed)

      # Directed path a -> b -> c: b lies on the only a->c path.
      # Normalized by 1 / ((n - 1)(n - 2)) = 1/2.
      expected = %{a: 0.0, b: 0.5, c: 0.0}
      assert Centrality.betweenness(g, engine: :nif) == expected
      assert Centrality.betweenness(g, engine: :elixir) == expected
    end

    @tag :nif
    test "community detection returns {:error, :negative_weight}" do
      g = negative_graph(:undirected)

      assert Community.louvain(g) == {:error, :negative_weight}
      assert Community.leiden(g) == {:error, :negative_weight}
      assert Community.label_propagation(g) == {:error, :negative_weight}
    end

    # The native guards also protect callers of the raw NIF functions; igraph
    # itself silently accepts negative PageRank and Leiden weights.
    for {nif, tag} <- Engines.raw() do
      @nif nif
      @tag tag
      test "raw NIF calls reject negative weights (#{inspect(nif)})" do
        {_, csr} = Graph.to_csr(negative_graph(:directed))

        assert @nif.nif_pagerank(csr, 0.85, 100) == {:error, :negative_weight}
        assert @nif.nif_closeness(csr) == {:error, :non_positive_weight}
        assert @nif.nif_betweenness(csr, true, true) == {:error, :non_positive_weight}
        assert @nif.nif_dijkstra(csr, 0, 2) == {:error, :negative_weight}

        {_, undirected_csr} = Graph.to_csr(negative_graph(:undirected))
        assert @nif.nif_leiden(undirected_csr, 1.0, :modularity) == {:error, :negative_weight}
      end
    end
  end

  describe "zero edge weights" do
    # Closeness and weighted betweenness need positive weights; PageRank and
    # Dijkstra stay well-defined at zero.
    defp zero_graph do
      Graph.new(type: :directed) |> Graph.add_edges([{:a, :b, weight: 0.0}, {:b, :c, weight: 2.0}])
    end

    test "closeness and weighted betweenness reject a zero weight before dispatch" do
      for engine <- @engines do
        assert_raise ArgumentError, ~r/positive edge weights/, fn ->
          Centrality.closeness(zero_graph(), engine: engine)
        end

        assert_raise ArgumentError, ~r/positive edge weights/, fn ->
          Centrality.betweenness(zero_graph(), weighted: true, engine: engine)
        end
      end
    end

    @tag :nif
    test "unweighted betweenness, PageRank and Dijkstra accept a zero weight on native and Elixir engines" do
      g = zero_graph()

      for engine <- @engines do
        # Directed path a -> b -> c, normalized by 1/2 as above.
        assert Centrality.betweenness(g, engine: engine) == %{a: 0.0, b: 0.5, c: 0.0}
        assert abs(Enum.sum(Map.values(Centrality.pagerank(g, engine: engine))) - 1.0) < 1.0e-9
        assert ShortestPath.dijkstra(g, :a, :c, engine: engine) == {:ok, {[:a, :b, :c], 2.0}}
      end
    end

    for {nif, tag} <- Engines.raw() do
      @nif nif
      @tag tag
      test "raw NIF calls reject a zero weight only where it is undefined (#{inspect(nif)})" do
        {_, csr} = Graph.to_csr(zero_graph())

        assert @nif.nif_closeness(csr) == {:error, :non_positive_weight}
        assert @nif.nif_betweenness(csr, true, true) == {:error, :non_positive_weight}
        assert @nif.nif_betweenness(csr, false, true) == [0.0, 0.5, 0.0]
        assert @nif.nif_dijkstra(csr, 0, 2) == {:ok, [0, 1, 2], 2.0}
      end
    end

    @tag :nif
    test "pagerank accepts huge max_iter on native engines without i32 overflow" do
      ranks = Centrality.pagerank(two_k4s(), max_iter: 10 ** 12, engine: :nif)
      assert abs(Enum.sum(Map.values(ranks)) - 1.0) < 1.0e-9
    end

    for {nif, tag} <- Engines.raw() do
      @nif nif
      @tag tag
      test "raw nif_is_acyclic/1 handles DAGs (with 1 and 1.0), cycles, and undirected graphs (#{inspect(nif)})" do
        dag = Graph.new(type: :directed) |> Graph.add_edges([{1, 1.0}, {1.0, :z}])
        {_, dag_csr} = Graph.to_csr(dag)
        assert @nif.nif_is_acyclic(dag_csr) == true

        cyc = Graph.new(type: :directed) |> Graph.add_edges([{:a, :b}, {:b, :a}])
        {_, cyc_csr} = Graph.to_csr(cyc)
        assert @nif.nif_is_acyclic(cyc_csr) == false

        undir = Graph.new(type: :undirected) |> Graph.add_edge(:a, :b)
        {_, undir_csr} = Graph.to_csr(undir)
        assert @nif.nif_is_acyclic(undir_csr) == false
      end
    end
  end

  describe "community detection" do
    # V1: directed Louvain used to abort the whole VM (exit 134).
    @tag :nif
    test "directed graphs return {:error, :directed_unsupported}" do
      g = Graph.new(type: :directed) |> Graph.add_edges([{:a, :b}, {:b, :c}])

      assert Community.louvain(g) == {:error, :directed_unsupported}
      assert Community.leiden(g) == {:error, :directed_unsupported}
    end

    @tag :nif
    test "integer resolution is accepted" do
      assert {:ok, %{n_communities: 2}} = Community.leiden(two_k4s(), resolution: 2)
    end
  end

  describe "VF2 timeout" do
    # A dense host and a K14 pattern take seconds to refute exhaustively on
    # every engine (ER(55, 0.65) has max clique ~10, so K14 has millions of
    # partial embeddings).
    setup do
      %{
        host: Generators.erdos_renyi(55, 0.65, seed: 42, type: :undirected),
        pattern: Generators.complete(14, type: :undirected)
      }
    end

    for engine <- @engines do
      @engine engine
      if engine == :nif, do: @tag(:nif)

      test "times out on every function (#{engine})", %{host: host, pattern: pattern} do
        opts = [timeout: 20, engine: @engine]

        task =
          Task.async(fn ->
            {try do
               Isomorphism.subgraph_isomorphic?(host, pattern, opts)
             rescue
               e in Grafi.TimeoutError -> {:raised, e}
             end, Isomorphism.subgraph_isomorphism(host, pattern, opts),
             Isomorphism.count_subgraph_isomorphisms(host, pattern, opts)}
          end)

        assert {:ok, {{:raised, %Grafi.TimeoutError{}}, {:error, :timeout}, {:error, :timeout}}} =
                 Task.yield(task, 5_000) || Task.shutdown(task, :brutal_kill)
      end
    end

    # igraph: two random 3-regular graphs share vertex count, edge count and
    # degree sequence, so no invariant short-circuits the search. VF2
    # refutation time on such pairs is heavy-tailed: in a 2026-11 probe
    # (igraph 1.0.1, OTP 28) seeds 1/2 ran for more than 3 s on both
    # engines, while n = 80 was refuted by igraph in 1 ms. If an igraph,
    # OTP or generator change makes this instance easy, try a larger n or
    # other seeds.
    #
    # Elixir: colour refinement refutes such pairs at once, so it gets
    # three Shrikhande graphs against two plus the 4x4 rook's graph. Both
    # are srg(16, 6, 2, 2), which refinement cannot tell apart, and the
    # search retries every embedding of the earlier components before it
    # gives up (more than 20 s in a 2026-11 probe; one Shrikhande graph
    # against the rook's graph takes about 0.3 s).
    for {engine, tag} <- [rust: :rust_nif, igraph: :igraph_nif, elixir: nil] do
      @engine engine
      if tag, do: @tag(tag)

      test "isomorphic?/3 and isomorphism/3 time out (#{engine})" do
        {a, b} = hard_isomorphism_pair(@engine)
        opts = [timeout: 20, engine: @engine]

        task =
          Task.async(fn ->
            {Isomorphism.isomorphism(a, b, opts),
             try do
               Isomorphism.isomorphic?(a, b, opts)
             rescue
               e in Grafi.TimeoutError -> {:raised, e}
             end}
          end)

        assert {:ok, {{:error, :timeout}, {:raised, %Grafi.TimeoutError{}}}} =
                 Task.yield(task, 5_000) || Task.shutdown(task, :brutal_kill)
      end
    end

    # Raw-NIF backstop: a timeout too large for a steady-clock deadline means
    # no deadline instead of an overflowed (already passed) one. 0xFFFFFFFF ms
    # is the largest value that still sets a deadline. The deadline is only
    # checked every 1024 search steps, and mapping each vertex costs at least
    # one, so more than 1024 vertices is the deterministic stand-in for
    # "the check actually runs" (no wall-clock assertion).
    for {nif, tag} <- Engines.raw() do
      @nif nif
      @tag tag
      test "raw VF2 NIF honours the largest deadline and treats anything above it as none " <>
             "(#{inspect(nif)})" do
        g = Generators.erdos_renyi(1500, 4 / 1500, seed: 1, type: :undirected)
        assert Graph.num_vertices(g) > 1024
        {_, csr} = Graph.to_csr(g)

        for t <- [0xFFFF_FFFF, 0x1_0000_0000, 2 ** 63 - 1] do
          assert @nif.nif_isomorphic_vf2(csr, csr, t) == {:ok, true}
        end
      end
    end
  end

  test "NIF.call/1 tags unexpected igraph messages" do
    assert NIF.call({:error, "igraph error in x: boom"}) ==
             {:error, {:igraph, "igraph error in x: boom"}}

    assert NIF.call({:error, :negative_weight}) == {:error, :negative_weight}
  end

  # Passed via the context: with a literal argument the type checker proves
  # `call!/1` always raises and warns.
  @tag result: {:error, "boom"}
  test "NIF.call!/1 raises Grafi.NIFError carrying the tagged igraph message", %{result: result} do
    assert_raise Grafi.NIFError, ~r/\{:igraph, "boom"\}/, fn -> NIF.call!(result) end
  end

  # Run only without a native engine (GRAFI_NIF_ENABLED=false, or neither
  # library built).
  describe "a native engine is requested and none is available" do
    @describetag :no_nif

    for engine <- [:nif, :rust, :igraph] do
      @engine engine

      test "functions without an error return raise Grafi.NIFError (#{engine})" do
        g = two_k4s()

        assert_raise Grafi.NIFError, ~r/nif_not_available/, fn ->
          Centrality.pagerank(g, engine: @engine)
        end

        assert_raise Grafi.NIFError, ~r/nif_not_available/, fn ->
          Cycles.strongly_connected_components(g, engine: @engine)
        end

        assert_raise Grafi.NIFError, ~r/nif_not_available/, fn ->
          Isomorphism.isomorphic?(g, g, engine: @engine)
        end

        assert_raise Grafi.NIFError, ~r/nif_not_available/, fn ->
          Isomorphism.subgraph_isomorphic?(g, g, engine: @engine)
        end
      end

      test "functions with an error return report {:error, :nif_not_available} (#{engine})" do
        g = two_k4s()
        dag = DAG.from_graph!(Graph.new() |> Graph.add_edges([{:a, :b}, {:b, :c}]))

        assert ShortestPath.dijkstra(g, 0, 1, engine: @engine) == {:error, :nif_not_available}
        assert Isomorphism.isomorphism(g, g, engine: @engine) == {:error, :nif_not_available}
        assert DAG.topological_sort(dag, engine: @engine) == {:error, :nif_not_available}
        assert Community.louvain(g, engine: @engine) == {:error, :nif_not_available}
      end
    end
  end

  # Each engine's structural validator, reached through the raw NIF so the
  # Elixir side cannot pre-empt it. The base map is a valid directed edge
  # 0 -> 1.
  defp i64(list), do: for(x <- list, into: <<>>, do: <<x::signed-native-64>>)

  defp raw_csr(overrides) do
    Map.merge(
      %{
        row_offsets: i64([0, 1, 1]),
        col_indices: i64([1]),
        weights: <<1.0::float-native-64>>,
        n_vertices: 2,
        directed: true
      },
      Map.new(overrides)
    )
  end

  for {nif, tag} <- Engines.raw() do
    describe "CSR validator (raw #{inspect(nif)})" do
      @describetag tag
      @nif nif

      test "the base map is valid: two singleton components" do
        assert @nif.nif_scc(raw_csr([])) == {[0, 1], 2}
      end

      test "a term that is not a map, or lacks a field, names the problem in contract order" do
        assert @nif.nif_scc([]) == {:error, :badarg_not_a_map}
        assert @nif.nif_scc(Map.delete(raw_csr([]), :weights)) == {:error, :missing_weights}
        assert @nif.nif_scc(raw_csr(n_vertices: 2.0)) == {:error, :badarg_n_vertices}
        assert @nif.nif_scc(raw_csr(directed: 1)) == {:error, :badarg_directed}

        assert @nif.nif_scc(Map.delete(raw_csr(n_vertices: :bad), :directed)) ==
                 {:error, :badarg_n_vertices}
      end

      test "an array that is not a whole number of 8-byte elements is a badarg" do
        assert @nif.nif_scc(raw_csr(row_offsets: <<0::56>>)) == {:error, :badarg_row_offsets}
        assert @nif.nif_scc(raw_csr(row_offsets: [0, 1, 1])) == {:error, :badarg_row_offsets}
        assert @nif.nif_scc(raw_csr(col_indices: <<0::72>>)) == {:error, :badarg_col_indices}
        assert @nif.nif_scc(raw_csr(weights: <<0::8>>)) == {:error, :badarg_weights}
      end

      test "structurally inconsistent maps are :invalid_csr" do
        nan = <<0x7FF8000000000001::unsigned-native-64>>

        for overrides <- [
              [n_vertices: 3],
              [n_vertices: -1],
              [row_offsets: i64([1, 1, 1])],
              [row_offsets: i64([0, 2, 1])],
              [col_indices: i64([5])],
              [col_indices: i64([-1])],
              [weights: nan],
              [n_vertices: 2 ** 62, row_offsets: i64([0]), col_indices: <<>>, weights: <<>>],
              [row_offsets: i64([0, 1, 2])],
              [weights: <<>>]
            ] do
          assert @nif.nif_scc(raw_csr(overrides)) == {:error, :invalid_csr}, inspect(overrides)
        end
      end
    end
  end
end
