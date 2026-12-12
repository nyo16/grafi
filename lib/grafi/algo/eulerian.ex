defmodule Grafi.Algo.Eulerian do
  @moduledoc """
  Eulerian circuits, Eulerian trails (paths), and graph Eulerization
  (Chinese Postman preprocessing) via Hierholzer's algorithm.
  """

  alias Grafi.Algo.{Cycles, ShortestPath}
  alias Grafi.Graph

  @type vertex :: Graph.vertex_id()
  @type edge_tuple :: {vertex(), vertex()}

  @doc """
  Returns `true` if `g` has an Eulerian circuit (a closed trail visiting every
  edge exactly once).

  A graph with edges is Eulerian iff all vertices of non-zero degree belong to
  a single connected component (weakly connected for directed graphs) and:

    * Undirected: every vertex has even degree.
    * Directed: every vertex has `in_degree == out_degree`.

  An edgeless graph is vacuously Eulerian (`true`).

  ## Examples

      iex> Grafi.cycle_graph(5, type: :undirected) |> Grafi.Algo.Eulerian.eulerian?()
      true
      iex> Grafi.path_graph(4, type: :undirected) |> Grafi.Algo.Eulerian.eulerian?()
      false
  """
  @spec eulerian?(Graph.t()) :: boolean()
  def eulerian?(%Graph{} = g) do
    if Graph.num_edges(g) == 0 do
      true
    else
      single_non_isolated_component?(g) and
        case g.type do
          :undirected ->
            Enum.all?(Graph.vertices(g), fn v -> rem(undirected_degree(g, v), 2) == 0 end)

          :directed ->
            Enum.all?(Graph.vertices(g), fn v ->
              directed_in_edge_count(g, v) == directed_out_edge_count(g, v)
            end)
        end
    end
  end

  @doc """
  Returns `true` if `g` has an Eulerian trail (either an Eulerian circuit or an
  open trail visiting every edge exactly once).

  ## Examples

      iex> Grafi.path_graph(4, type: :undirected) |> Grafi.Algo.Eulerian.semi_eulerian?()
      true
  """
  @spec semi_eulerian?(Graph.t()) :: boolean()
  def semi_eulerian?(%Graph{} = g) do
    cond do
      Graph.num_edges(g) == 0 ->
        true

      not single_non_isolated_component?(g) ->
        false

      g.type == :undirected ->
        odd_count =
          g |> Graph.vertices() |> Enum.count(fn v -> rem(undirected_degree(g, v), 2) == 1 end)

        odd_count in [0, 2]

      g.type == :directed ->
        diffs =
          for v <- Graph.vertices(g),
              d = directed_out_edge_count(g, v) - directed_in_edge_count(g, v),
              d != 0,
              do: d

        diffs == [] or Enum.sort(diffs) == [-1, 1]
    end
  end

  @doc """
  Finds an Eulerian circuit of `g` via Hierholzer's algorithm, returning
  `{:ok, [{u, v}, ...]}` where consecutive edges share endpoints and the last
  edge returns to the starting vertex.

  ## Options

    * `:source` — optional starting vertex (must be in `g` and have non-zero
      degree when `g` has edges).

  Returns `{:ok, [edge_tuple()]}` or `{:error, :not_eulerian | :no_such_vertex}`.

  ## Examples

      iex> g = Grafi.cycle_graph(4, type: :undirected)
      iex> {:ok, circuit} = Grafi.Algo.Eulerian.eulerian_circuit(g, source: 0)
      iex> {length(circuit), elem(hd(circuit), 0), elem(List.last(circuit), 1)}
      {4, 0, 0}
  """
  @spec eulerian_circuit(Graph.t(), keyword()) ::
          {:ok, [edge_tuple()]} | {:error, :not_eulerian | :no_such_vertex}
  def eulerian_circuit(%Graph{} = g, opts \\ []) do
    opts = Keyword.validate!(opts, source: nil)
    source = opts[:source]

    cond do
      source != nil and not Graph.has_vertex?(g, source) ->
        {:error, :no_such_vertex}

      Graph.num_edges(g) == 0 ->
        {:ok, []}

      not eulerian?(g) ->
        {:error, :not_eulerian}

      source != nil and total_incident_edges(g, source) == 0 ->
        {:error, :not_eulerian}

      true ->
        start = source || first_non_isolated(g)
        {:ok, hierholzer(g, start)}
    end
  end

  @doc """
  Finds an Eulerian path (trail) visiting every edge of `g` exactly once via
  Hierholzer's algorithm.

  ## Options

    * `:source` — optional starting vertex (must match the required start if
      the graph has odd-degree / imbalanced endpoints).

  Returns `{:ok, [edge_tuple()]}` or `{:error, :no_eulerian_path | :no_such_vertex}`.

  ## Examples

      iex> g = Grafi.path_graph(4, type: :directed)
      iex> Grafi.Algo.Eulerian.eulerian_path(g)
      {:ok, [{0, 1}, {1, 2}, {2, 3}]}
  """
  @spec eulerian_path(Graph.t(), keyword()) ::
          {:ok, [edge_tuple()]} | {:error, :no_eulerian_path | :no_such_vertex}
  def eulerian_path(%Graph{} = g, opts \\ []) do
    opts = Keyword.validate!(opts, source: nil)
    source = opts[:source]

    cond do
      source != nil and not Graph.has_vertex?(g, source) ->
        {:error, :no_such_vertex}

      Graph.num_edges(g) == 0 ->
        {:ok, []}

      not semi_eulerian?(g) ->
        {:error, :no_eulerian_path}

      true ->
        case pick_path_start(g, source) do
          {:ok, start} -> {:ok, hierholzer(g, start)}
          :error -> {:error, :no_eulerian_path}
        end
    end
  end

  @doc """
  Transforms a connected undirected graph into an Eulerian multigraph by
  duplicating the minimum-weight set of shortest paths pairing odd-degree
  vertices (Chinese Postman / Route Inspection preprocessing).

  Returns `{:ok, eulerized_graph}` or
  `{:error, :directed_unsupported | :disconnected | :negative_weight}`.

  ## Examples

      iex> g = Grafi.path_graph(4, type: :undirected)
      iex> {:ok, eg} = Grafi.Algo.Eulerian.eulerize(g)
      iex> {Grafi.Algo.Eulerian.eulerian?(eg), Grafi.num_edges(eg)}
      {true, 6}
  """
  @spec eulerize(Graph.t()) ::
          {:ok, Graph.t()} | {:error, :directed_unsupported | :disconnected | :negative_weight}
  def eulerize(%Graph{type: :directed}), do: {:error, :directed_unsupported}

  def eulerize(%Graph{type: :undirected} = g) do
    cond do
      Graph.num_edges(g) == 0 ->
        {:ok, g}

      Enum.any?(Graph.edges(g), &(&1.weight < 0)) ->
        {:error, :negative_weight}

      not single_non_isolated_component?(g) ->
        {:error, :disconnected}

      true ->
        odds =
          g
          |> Graph.vertices()
          |> Enum.filter(fn v -> rem(undirected_degree(g, v), 2) == 1 end)
          |> Enum.sort()

        if odds == [] do
          {:ok, g}
        else
          # Compute all-pairs shortest distances among odd vertices and find
          # a low-weight pairing via greedy / exact Hungarian relaxation.
          k = length(odds)
          pair_paths = shortest_paths_between(g, odds)
          pairs = pair_odd_vertices(odds, k, pair_paths)

          eulerized =
            Enum.reduce(pairs, g, fn {u, v}, acc ->
              {path, _dist} = Map.fetch!(pair_paths, {min(u, v), max(u, v)})

              path
              |> Enum.chunk_every(2, 1, :discard)
              |> Enum.reduce(acc, fn [a, b], g_acc ->
                best = g |> Graph.edges_between(a, b) |> Enum.min_by(& &1.weight)
                Graph.add_edge(g_acc, a, b, weight: best.weight)
              end)
            end)

          {:ok, eulerized}
        end
    end
  end

  # ── Hierholzer's iterative algorithm ──────────────────────────────────

  defp hierholzer(%Graph{type: :directed} = g, start) do
    {adj, _} =
      Enum.reduce(Graph.edges(g), {%{}, 0}, fn %{from: u, to: v}, {acc, id} ->
        {Map.update(acc, u, [{v, id}], &[{v, id} | &1]), id + 1}
      end)

    # Sort neighbor lists deterministically
    adj = Map.new(adj, fn {u, list} -> {u, Enum.sort(list)} end)
    verts = hierholzer_loop([start], adj, MapSet.new(), [])
    verts |> Enum.chunk_every(2, 1, :discard) |> Enum.map(fn [a, b] -> {a, b} end)
  end

  defp hierholzer(%Graph{type: :undirected} = g, start) do
    {adj, _} =
      Enum.reduce(Graph.edges(g), {%{}, 0}, fn %{from: u, to: v}, {acc, id} ->
        acc = Map.update(acc, u, [{v, id}], &[{v, id} | &1])
        acc = if u === v, do: acc, else: Map.update(acc, v, [{u, id}], &[{u, id} | &1])
        {acc, id + 1}
      end)

    adj = Map.new(adj, fn {u, list} -> {u, Enum.sort(list)} end)
    verts = hierholzer_loop([start], adj, MapSet.new(), [])
    verts |> Enum.chunk_every(2, 1, :discard) |> Enum.map(fn [a, b] -> {a, b} end)
  end

  defp hierholzer_loop([], _adj, _used, circuit), do: circuit

  defp hierholzer_loop([v | rest_stack] = stack, adj, used, circuit) do
    case pop_unused_edge(Map.get(adj, v, []), used) do
      {:ok, {next_v, eid}, remaining} ->
        adj = Map.put(adj, v, remaining)
        hierholzer_loop([next_v | stack], adj, MapSet.put(used, eid), circuit)

      :empty ->
        adj = Map.put(adj, v, [])
        hierholzer_loop(rest_stack, adj, used, [v | circuit])
    end
  end

  defp pop_unused_edge([], _used), do: :empty

  defp pop_unused_edge([{_to, eid} = edge | rest], used) do
    if MapSet.member?(used, eid), do: pop_unused_edge(rest, used), else: {:ok, edge, rest}
  end

  # ── Helpers ───────────────────────────────────────────────────────────

  defp pick_path_start(%Graph{type: :undirected} = g, source) do
    odds =
      g
      |> Graph.vertices()
      |> Enum.filter(fn v -> rem(undirected_degree(g, v), 2) == 1 end)
      |> Enum.sort()

    cond do
      odds == [] and source == nil -> {:ok, first_non_isolated(g)}
      odds == [] and total_incident_edges(g, source) > 0 -> {:ok, source}
      odds != [] and source == nil -> {:ok, hd(odds)}
      source in odds -> {:ok, source}
      true -> :error
    end
  end

  defp pick_path_start(%Graph{type: :directed} = g, source) do
    starts =
      for v <- Graph.vertices(g),
          directed_out_edge_count(g, v) - directed_in_edge_count(g, v) == 1,
          do: v

    cond do
      starts == [] and source == nil -> {:ok, first_non_isolated(g)}
      starts == [] and total_incident_edges(g, source) > 0 -> {:ok, source}
      starts != [] and source == nil -> {:ok, hd(starts)}
      starts == [source] -> {:ok, source}
      true -> :error
    end
  end

  defp single_non_isolated_component?(g) do
    non_iso =
      g
      |> Graph.vertices()
      |> Enum.filter(&(total_incident_edges(g, &1) > 0))
      |> MapSet.new()

    if MapSet.size(non_iso) <= 1 do
      true
    else
      comps =
        g
        |> Cycles.connected_components()
        |> Enum.count(fn comp -> Enum.any?(comp, &MapSet.member?(non_iso, &1)) end)

      comps == 1
    end
  end

  defp first_non_isolated(g) do
    g
    |> Graph.vertices()
    |> Enum.sort()
    |> Enum.find(&(total_incident_edges(g, &1) > 0))
  end

  # Multi-edge aware degrees (counts parallel edges individually, self-loop = 2 in undirected).
  defp undirected_degree(g, v) do
    g.out_edges
    |> Map.get(v, %{})
    |> Enum.reduce(0, fn {_to, el}, acc -> acc + length(el) end)
  end

  defp directed_out_edge_count(g, v) do
    g.out_edges
    |> Map.get(v, %{})
    |> Enum.reduce(0, fn {_to, el}, acc -> acc + length(el) end)
  end

  defp directed_in_edge_count(g, v) do
    g.in_edges
    |> Map.get(v, %{})
    |> Enum.reduce(0, fn {_from, el}, acc -> acc + length(el) end)
  end

  defp total_incident_edges(%Graph{type: :undirected} = g, v), do: undirected_degree(g, v)

  defp total_incident_edges(%Graph{type: :directed} = g, v),
    do: directed_out_edge_count(g, v) + directed_in_edge_count(g, v)

  defp shortest_paths_between(g, odds) do
    indexed = Enum.with_index(odds)

    for {u, i} <- indexed, {v, j} <- indexed, i < j, into: %{} do
      {:ok, {path, dist}} = ShortestPath.dijkstra(g, u, v)
      {{min(u, v), max(u, v)}, {path, dist}}
    end
  end

  defp pair_odd_vertices(odds, k, pair_paths) when k <= 16 do
    # Exact DP minimum-weight perfect matching over bitmask for <= 16 odd vertices
    # (covers almost all real route-inspection graphs with exact optimality).
    tuple = List.to_tuple(odds)
    full = Bitwise.bsl(1, k) - 1
    {_, pairs} = exact_pair_dp(full, tuple, pair_paths, %{0 => {0.0, []}})
    pairs
  end

  defp pair_odd_vertices(_odds, _k, pair_paths) do
    sorted_pairs =
      pair_paths
      |> Enum.map(fn {{u, v}, {_path, dist}} -> {dist, u, v} end)
      |> Enum.sort()

    {pairs, _used} =
      Enum.reduce(sorted_pairs, {[], MapSet.new()}, fn {_d, u, v}, {acc, used} ->
        if MapSet.member?(used, u) or MapSet.member?(used, v) do
          {acc, used}
        else
          {[{u, v} | acc], used |> MapSet.put(u) |> MapSet.put(v)}
        end
      end)

    pairs
  end

  defp exact_pair_dp(mask, tuple, pair_paths, memo) do
    case Map.fetch(memo, mask) do
      {:ok, res} ->
        res

      :error ->
        first = lowest_set_bit(mask, 0)
        rest_mask = Bitwise.bxor(mask, Bitwise.bsl(1, first))
        u = elem(tuple, first)

        {best, _memo} =
          try_partners(first + 1, tuple_size(tuple), rest_mask, u, tuple, pair_paths, memo, nil)

        best
    end
  end

  defp try_partners(j, k, _rest_mask, _u, _tuple, _paths, memo, best) when j >= k, do: {best, memo}

  defp try_partners(j, k, rest_mask, u, tuple, paths, memo, best) do
    bit = Bitwise.bsl(1, j)

    if Bitwise.band(rest_mask, bit) == 0 do
      try_partners(j + 1, k, rest_mask, u, tuple, paths, memo, best)
    else
      v = elem(tuple, j)
      {_p, d} = Map.fetch!(paths, {min(u, v), max(u, v)})
      sub_mask = Bitwise.bxor(rest_mask, bit)
      {sub_cost, sub_pairs} = exact_pair_dp(sub_mask, tuple, paths, memo)
      memo = Map.put(memo, sub_mask, {sub_cost, sub_pairs})
      cand = {d + sub_cost, [{u, v} | sub_pairs]}

      best =
        if best == nil or elem(cand, 0) < elem(best, 0), do: cand, else: best

      try_partners(j + 1, k, rest_mask, u, tuple, paths, memo, best)
    end
  end

  defp lowest_set_bit(mask, idx) do
    if Bitwise.band(mask, 1) == 1, do: idx, else: lowest_set_bit(Bitwise.bsr(mask, 1), idx + 1)
  end
end
