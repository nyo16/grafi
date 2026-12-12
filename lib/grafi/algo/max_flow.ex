defmodule Grafi.Algo.MaxFlow do
  @moduledoc """
  Maximum s-t flow and minimum s-t cut algorithms — Edmonds-Karp,
  Dinic's algorithm, and minimum cut extraction via Max-Flow Min-Cut.

  Edge `:weight` is interpreted as a non-negative **capacity**. Both
  algorithms operate on a residual graph represented as a nested map
  `%{u => %{v => residual_cap}}`. For each forward edge `(u, v)` with
  capacity `c`, the residual graph starts with capacity `c` on `(u, v)`
  and `0` on the reverse `(v, u)` (unless an explicit reverse edge is
  given, in which case the two capacities add independently).

  Parallel edges between the same `(u, v)` pair are **summed** — every
  parallel edge contributes its capacity. Self-loops are ignored — they
  can never carry s-t flow.

  ## Directed vs undirected

  * **Directed** graphs (default): each edge contributes capacity in its
    declared direction only.
  * **Undirected** graphs: each edge is treated as bidirectional, with
    its full capacity available in *each* direction independently.

  ## Return shape

  `edmonds_karp/4`, `dinic/4` and `max_flow/4` (which dispatches to one
  of the two by its `:algo` option) return
  `{:ok, %{flow: total_flow, flows: %{{u, v} => flow}}}` on success.
  `flows` records the net flow pushed along each original directed edge
  (omitting edges that carry zero flow). For undirected graphs the flow
  is reported in the direction it was actually pushed.

  `min_cut/4` returns
  `{:ok, %{cut_value: number(), source_side: MapSet.t(), sink_side: MapSet.t(), cut_edges: [{u, v}]}}`.
  By the Max-Flow Min-Cut theorem, `cut_value` equals the maximum flow.

  ## Errors

  * `{:error, :no_such_vertex}` — `source` or `sink` is not in the graph.
  * `{:error, :negative_capacity}` — any edge weight is negative.
  """

  alias Grafi.{Args, Graph, NIF}

  @type flow_map :: %{{any(), any()} => number()}
  @type result :: %{flow: number(), flows: flow_map()}

  @doc """
  Maximum s-t flow via the Edmonds-Karp algorithm — Ford-Fulkerson with
  BFS-based augmenting path selection. Runs in O(V·E²).

  Returns `{:ok, %{flow: total, flows: %{{u, v} => flow}}}`, or
  `{:error, :no_such_vertex}` / `{:error, :negative_capacity}`.

  ## Examples

      iex> g = Grafi.new() |> Grafi.add_edges([
      ...>   {:s, :a, weight: 3}, {:s, :b, weight: 2},
      ...>   {:a, :b, weight: 2}, {:a, :t, weight: 2}, {:b, :t, weight: 3}
      ...> ])
      iex> {:ok, %{flow: f}} = Grafi.Algo.MaxFlow.edmonds_karp(g, :s, :t)
      iex> f
      5
  """
  @spec edmonds_karp(Graph.t(), any(), any(), keyword()) ::
          {:ok, result()} | {:error, :no_such_vertex | :negative_capacity}
  def edmonds_karp(%Graph{} = g, source, sink, opts \\ []) do
    _ = Keyword.validate!(opts, [])

    with :ok <- validate(g, source, sink) do
      run(g, source, sink, &edmonds_karp_loop/3)
    end
  end

  @doc """
  Maximum s-t flow via Dinic's algorithm — BFS-built level graph plus
  DFS-found blocking flows. Runs in O(V²·E).

  ## Options

    * `:engine` — `:auto | :nif | :rust | :igraph | :elixir`, see `Grafi.NIF`.
      With `:auto`, graphs above `:nif_threshold` use the Rust NIF when
      available, else pure Elixir.

  Returns `{:ok, %{flow: total, flows: %{{u, v} => flow}}}`, or
  `{:error, :no_such_vertex}` / `{:error, :negative_capacity}` /
  `{:error, :nif_not_available}`.

  ## Examples

      iex> g = Grafi.new() |> Grafi.add_edges([
      ...>   {:s, :a, weight: 3}, {:s, :b, weight: 2},
      ...>   {:a, :b, weight: 2}, {:a, :t, weight: 2}, {:b, :t, weight: 3}
      ...> ])
      iex> {:ok, %{flow: f}} = Grafi.Algo.MaxFlow.dinic(g, :s, :t)
      iex> f
      5
  """
  @spec dinic(Graph.t(), any(), any(), keyword()) ::
          {:ok, result()} | {:error, :no_such_vertex | :negative_capacity | :nif_not_available}
  def dinic(%Graph{} = g, source, sink, opts \\ []) do
    opts = Keyword.validate!(opts, engine: :auto)
    Args.engine!(opts)

    with :ok <- validate(g, source, sink) do
      case NIF.engine(g, opts, engines: [:rust]) do
        {:native, nif} -> dinic_native(nif, g, source, sink)
        :elixir -> run(g, source, sink, &dinic_loop/3)
        {:error, _} = error -> error
      end
    end
  end

  @doc """
  Maximum s-t flow with the algorithm chosen by `:algo`.

  ## Options

    * `:algo` — `:dinic` (the default, `dinic/4`) or `:edmonds_karp`
      (`edmonds_karp/4`). Any other value raises `ArgumentError`.
    * `:engine` — `:auto | :nif | :rust | :igraph | :elixir`, see `Grafi.NIF`.
      Applies when `algo: :dinic` (uses the Rust NIF above `:nif_threshold`);
      `:edmonds_karp` is pure Elixir.

  Returns the same shapes as `dinic/4`.

  ## Examples

      iex> g = Grafi.new() |> Grafi.add_edges([
      ...>   {:s, :a, weight: 3}, {:s, :b, weight: 2},
      ...>   {:a, :b, weight: 2}, {:a, :t, weight: 2}, {:b, :t, weight: 3}
      ...> ])
      iex> {:ok, %{flow: f}} = Grafi.Algo.MaxFlow.max_flow(g, :s, :t, algo: :edmonds_karp)
      iex> f
      5
  """
  @spec max_flow(Graph.t(), any(), any(), keyword()) ::
          {:ok, result()} | {:error, :no_such_vertex | :negative_capacity | :nif_not_available}
  def max_flow(%Graph{} = g, source, sink, opts \\ []) do
    opts = Keyword.validate!(opts, algo: :dinic, engine: :auto)
    algo = algo_name!(opts)
    Args.engine!(opts)

    case algo do
      :dinic ->
        dinic(g, source, sink, engine: Keyword.fetch!(opts, :engine))

      :edmonds_karp ->
        with :ok <- validate(g, source, sink) do
          case NIF.engine(g, opts, engines: []) do
            :elixir -> run(g, source, sink, &edmonds_karp_loop/3)
            {:error, _} = error -> error
          end
        end
    end
  end

  @doc """
  Minimum s-t cut via the Max-Flow Min-Cut theorem.

  Computes a maximum flow (using `:dinic` by default, switchable via
  the `:algo` option to `:edmonds_karp`, as in `max_flow/4`), then BFS-walks the residual
  graph from `source` along edges with strictly positive residual
  capacity. Vertices reached form the `source_side`; the remaining
  vertices form the `sink_side`. Original edges crossing from source
  side to sink side are the cut edges, and their capacities sum to
  the max-flow value.

  ## Options

    * `:algo` — `:dinic` (default) or `:edmonds_karp`.
    * `:engine` — `:auto | :nif | :rust | :igraph | :elixir`, see `Grafi.NIF`.
      Applies when `algo: :dinic`.

  Returns
  `{:ok, %{cut_value: number(), source_side: MapSet.t(), sink_side: MapSet.t(), cut_edges: [{u, v}]}}`,
  or `{:error, :no_such_vertex}` / `{:error, :negative_capacity}` /
  `{:error, :nif_not_available}`.

  ## Examples

      iex> g = Grafi.new() |> Grafi.add_edges([
      ...>   {:s, :a, weight: 3}, {:s, :b, weight: 2},
      ...>   {:a, :b, weight: 2}, {:a, :t, weight: 2}, {:b, :t, weight: 3}
      ...> ])
      iex> {:ok, %{cut_value: v}} = Grafi.Algo.MaxFlow.min_cut(g, :s, :t)
      iex> v
      5
  """
  @spec min_cut(Graph.t(), any(), any(), keyword()) ::
          {:ok,
           %{
             cut_value: number(),
             source_side: MapSet.t(),
             sink_side: MapSet.t(),
             cut_edges: [{any(), any()}]
           }}
          | {:error, :no_such_vertex | :negative_capacity | :nif_not_available}
  def min_cut(%Graph{} = g, source, sink, opts \\ []) do
    opts = Keyword.validate!(opts, algo: :dinic, engine: :auto)
    algo = algo_name!(opts)
    Args.engine!(opts)

    with :ok <- validate(g, source, sink) do
      engines = if algo == :dinic, do: [:rust], else: []

      case NIF.engine(g, opts, engines: engines) do
        {:native, nif} ->
          min_cut_native(nif, g, source, sink)

        :elixir ->
          run_fn = if algo == :dinic, do: &dinic_loop/3, else: &edmonds_karp_loop/3
          min_cut_elixir(g, source, sink, run_fn)

        {:error, _} = error ->
          error
      end
    end
  end

  defp min_cut_elixir(g, source, sink, run_fn) do
    all_v = MapSet.new(Graph.vertices(g))

    if source === sink do
      {:ok,
       %{
         cut_value: 0,
         source_side: MapSet.new([source]),
         sink_side: MapSet.delete(all_v, source),
         cut_edges: []
       }}
    else
      caps = build_capacities(g)
      {residual, total} = run_full(caps, source, sink, run_fn)
      source_side = reachable(residual, source)
      sink_side = MapSet.difference(all_v, source_side)
      cut_edges = collect_cut_edges(caps, source_side, sink_side)

      {:ok,
       %{
         cut_value: total,
         source_side: source_side,
         sink_side: sink_side,
         cut_edges: cut_edges
       }}
    end
  end

  defp dinic_native(nif, g, source, sink) do
    if source === sink do
      {:ok, %{flow: 0, flows: %{}}}
    else
      int? = integer_capacities?(g)
      {idx, csr} = Graph.to_csr(g)
      s_idx = Map.fetch!(idx, source)
      t_idx = Map.fetch!(idx, sink)

      case NIF.call(nif.nif_dinic(csr, s_idx, t_idx, false)) do
        {total, raw_flows, _source_side, _cut_edges} ->
          verts = csr.vertices

          flows =
            Map.new(raw_flows, fn {u, v, f} ->
              {{elem(verts, u), elem(verts, v)}, normalize_num(f, int?)}
            end)

          {:ok, %{flow: normalize_num(total, int?), flows: flows}}

        {:error, :negative_weight} ->
          {:error, :negative_capacity}

        {:error, reason} ->
          raise Grafi.NIFError, reason: reason
      end
    end
  end

  defp min_cut_native(nif, g, source, sink) do
    all_v = MapSet.new(Graph.vertices(g))

    if source === sink do
      {:ok,
       %{
         cut_value: 0,
         source_side: MapSet.new([source]),
         sink_side: MapSet.delete(all_v, source),
         cut_edges: []
       }}
    else
      int? = integer_capacities?(g)
      {idx, csr} = Graph.to_csr(g)
      s_idx = Map.fetch!(idx, source)
      t_idx = Map.fetch!(idx, sink)

      case NIF.call(nif.nif_dinic(csr, s_idx, t_idx, true)) do
        {total, _flows, raw_source_side, raw_cut_edges} ->
          verts = csr.vertices
          source_side = MapSet.new(raw_source_side, &elem(verts, &1))
          sink_side = MapSet.difference(all_v, source_side)
          cut_edges = Enum.map(raw_cut_edges, fn {u, v} -> {elem(verts, u), elem(verts, v)} end)

          {:ok,
           %{
             cut_value: normalize_num(total, int?),
             source_side: source_side,
             sink_side: sink_side,
             cut_edges: cut_edges
           }}

        {:error, :negative_weight} ->
          {:error, :negative_capacity}

        {:error, reason} ->
          raise Grafi.NIFError, reason: reason
      end
    end
  end

  defp integer_capacities?(%Graph{out_edges: out}) do
    Enum.all?(out, fn {_u, targets} ->
      Enum.all?(targets, fn {_v, edges} ->
        Enum.all?(edges, &is_integer(&1.weight))
      end)
    end)
  end

  defp normalize_num(x, _int?) when x == 0.0, do: 0

  defp normalize_num(x, true) do
    t = trunc(x)
    if t == x, do: t, else: x
  end

  defp normalize_num(x, false), do: x

  # ── Validation ────────────────────────────────────────────────────────

  defp algo_name!(opts) do
    case Keyword.fetch!(opts, :algo) do
      :dinic ->
        :dinic

      :edmonds_karp ->
        :edmonds_karp

      other ->
        raise ArgumentError,
              "expected :algo to be :dinic or :edmonds_karp, got: #{inspect(other)}"
    end
  end

  defp validate(g, source, sink) do
    cond do
      not Graph.has_vertex?(g, source) -> {:error, :no_such_vertex}
      not Graph.has_vertex?(g, sink) -> {:error, :no_such_vertex}
      Args.negative_weight?(g) -> {:error, :negative_capacity}
      true -> :ok
    end
  end

  # ── Top-level orchestration ───────────────────────────────────────────

  defp run(_g, source, sink, _algo_fn) when source === sink do
    {:ok, %{flow: 0, flows: %{}}}
  end

  defp run(g, source, sink, algo_fn) do
    caps = build_capacities(g)
    {residual, total} = run_full(caps, source, sink, algo_fn)
    flows = derive_flows(caps, residual)
    {:ok, %{flow: total, flows: flows}}
  end

  defp run_full(caps, source, sink, algo_fn) do
    residual = build_residual(caps)
    algo_fn.(residual, source, sink)
  end

  # ── Capacity construction ─────────────────────────────────────────────

  # Build the *original* directed capacity map `%{u => %{v => cap}}`.
  # Parallel edges sum. Self-loops are dropped. For undirected graphs
  # each edge contributes capacity in both directions independently.
  defp build_capacities(%Graph{out_edges: out, type: type}) do
    Enum.reduce(out, %{}, fn {from, targets}, acc ->
      Enum.reduce(targets, acc, fn {to, edges}, acc2 ->
        if from === to do
          acc2
        else
          cap = Enum.reduce(edges, 0, fn e, s -> s + e.weight end)
          add_cap(acc2, from, to, cap, type)
        end
      end)
    end)
  end

  defp add_cap(map, from, to, cap, :directed) do
    bump(map, from, to, cap)
  end

  defp add_cap(map, from, to, cap, :undirected) do
    # `Graph.add_edge/4` on an undirected graph stores both directions
    # already (see Graph.add_edge), so we'd double-count if we manually
    # added the reverse here. The undirected semantics are therefore
    # automatically expressed: each undirected edge contributes `cap`
    # in each direction.
    bump(map, from, to, cap)
  end

  defp bump(map, from, to, cap) do
    Map.update(map, from, %{to => cap}, fn inner ->
      Map.update(inner, to, cap, &(&1 + cap))
    end)
  end

  # Build the residual capacity map: forward edges get their original
  # capacity, reverse edges get 0 (unless an explicit reverse forward
  # edge exists, in which case its capacity stands and the two pair up).
  defp build_residual(caps) do
    # Start with all forward capacities
    residual = caps

    # For every (u, v) in caps, ensure (v, u) has at least a 0 entry
    Enum.reduce(caps, residual, fn {u, inner}, acc ->
      Enum.reduce(inner, acc, fn {v, _cap}, acc2 ->
        Map.update(acc2, v, %{u => 0}, fn r ->
          Map.update(r, u, 0, & &1)
        end)
      end)
    end)
  end

  # ── Edmonds-Karp ──────────────────────────────────────────────────────

  defp edmonds_karp_loop(residual, source, sink) do
    do_ek(residual, source, sink, 0)
  end

  defp do_ek(residual, source, sink, total) do
    case bfs_augmenting_path(residual, source, sink) do
      nil ->
        {residual, total}

      path ->
        bottleneck = path_bottleneck(residual, path)
        residual = push_flow(residual, path, bottleneck)
        do_ek(residual, source, sink, total + bottleneck)
    end
  end

  # Standard BFS that follows edges with strictly positive residual.
  # Returns a list of vertices [source, ..., sink], or nil.
  defp bfs_augmenting_path(residual, source, sink) do
    queue = :queue.in(source, :queue.new())
    parents = %{source => :__root__}
    bfs_loop(residual, queue, parents, sink)
  end

  defp bfs_loop(residual, queue, parents, sink) do
    case :queue.out(queue) do
      {:empty, _} ->
        nil

      {{:value, u}, rest} ->
        if u === sink do
          rebuild_path(parents, sink)
        else
          {queue2, parents2} =
            residual
            |> Map.get(u, %{})
            |> Enum.reduce({rest, parents}, fn {v, cap}, {q, ps} ->
              if cap > 0 and not Map.has_key?(ps, v) do
                {:queue.in(v, q), Map.put(ps, v, u)}
              else
                {q, ps}
              end
            end)

          bfs_loop(residual, queue2, parents2, sink)
        end
    end
  end

  defp rebuild_path(parents, v), do: rebuild_path(parents, v, [])

  defp rebuild_path(_parents, :__root__, acc), do: acc

  defp rebuild_path(parents, v, acc) do
    case Map.fetch(parents, v) do
      :error -> acc
      {:ok, :__root__} -> [v | acc]
      {:ok, p} -> rebuild_path(parents, p, [v | acc])
    end
  end

  defp path_bottleneck(residual, [u, v | rest]) do
    cap = residual |> Map.fetch!(u) |> Map.fetch!(v)
    path_bottleneck_step(residual, v, rest, cap)
  end

  defp path_bottleneck_step(_residual, _u, [], min), do: min

  defp path_bottleneck_step(residual, u, [v | rest], min) do
    cap = residual |> Map.fetch!(u) |> Map.fetch!(v)
    path_bottleneck_step(residual, v, rest, Kernel.min(min, cap))
  end

  defp push_flow(residual, [_], _b), do: residual

  defp push_flow(residual, [u, v | rest], b) do
    residual
    |> update_in([u, v], &(&1 - b))
    |> update_in([v, u], &(&1 + b))
    |> push_flow([v | rest], b)
  end

  # ── Dinic's algorithm ─────────────────────────────────────────────────

  defp dinic_loop(residual, source, sink) do
    do_dinic(residual, source, sink, 0)
  end

  defp do_dinic(residual, source, sink, total) do
    case build_levels(residual, source, sink) do
      nil ->
        {residual, total}

      levels ->
        {residual, pushed} = blocking_flow(residual, source, sink, levels)
        do_dinic(residual, source, sink, total + pushed)
    end
  end

  # BFS from source, recording the distance (level) of every reachable
  # vertex along edges with positive residual. Returns the level map if
  # the sink is reachable, else nil.
  defp build_levels(residual, source, sink) do
    queue = :queue.in(source, :queue.new())
    levels = %{source => 0}
    levels = bfs_levels(residual, queue, levels, sink)

    if Map.has_key?(levels, sink), do: levels, else: nil
  end

  defp bfs_levels(residual, queue, levels, sink) do
    case :queue.out(queue) do
      {:empty, _} ->
        levels

      {{:value, u}, rest} ->
        # Early termination once sink discovered: we still need to drain
        # entries at the same level, but stopping here keeps the level
        # graph small without affecting correctness.
        if Map.has_key?(levels, sink) and Map.fetch!(levels, u) >= Map.fetch!(levels, sink) do
          levels
        else
          {queue2, levels2} =
            residual
            |> Map.get(u, %{})
            |> Enum.reduce({rest, levels}, fn {v, cap}, {q, ls} ->
              if cap > 0 and not Map.has_key?(ls, v) do
                {:queue.in(v, q), Map.put(ls, v, Map.fetch!(ls, u) + 1)}
              else
                {q, ls}
              end
            end)

          bfs_levels(residual, queue2, levels2, sink)
        end
    end
  end

  # Repeatedly DFS-push flow along level-respecting edges until no
  # source→sink augmenting path remains in the level graph. We track an
  # `iter` map of "next-neighbour-cursor lists" per vertex, which is
  # Dinic's classic trick for amortizing the DFS work.
  defp blocking_flow(residual, source, sink, levels) do
    # iter maps each vertex to the list of neighbours it has yet to try.
    iter =
      residual
      |> Map.new(fn {u, inner} -> {u, Map.keys(inner)} end)

    do_blocking(residual, source, sink, levels, iter, 0)
  end

  defp do_blocking(residual, source, sink, levels, iter, pushed) do
    case dfs_push(residual, source, sink, levels, iter, :infinity) do
      {:no_path, residual, iter} ->
        _ = iter
        {residual, pushed}

      {:pushed, delta, residual, iter} ->
        do_blocking(residual, source, sink, levels, iter, pushed + delta)
    end
  end

  # DFS from `u` toward `sink`, only following neighbours `v` such that
  # `levels[v] == levels[u] + 1` AND residual[u][v] > 0. Pushes the
  # bottleneck flow on the first path found. Returns either
  #   {:pushed, delta, residual', iter'}
  # or
  #   {:no_path, residual, iter'}
  # The iter map is *advanced* past dead-end neighbours so future DFS
  # calls don't retry them — this is what gives Dinic its O(V·E) per
  # blocking-flow bound.
  defp dfs_push(residual, u, sink, _levels, iter, flow_in) when u === sink do
    {:pushed, flow_in, residual, iter}
  end

  defp dfs_push(residual, u, sink, levels, iter, flow_in) do
    u_level = Map.fetch!(levels, u)
    neighbours = Map.get(iter, u, [])
    try_neighbours(residual, u, u_level, sink, levels, iter, flow_in, neighbours)
  end

  defp try_neighbours(residual, u, _u_level, _sink, _levels, iter, _flow_in, []) do
    {:no_path, residual, Map.put(iter, u, [])}
  end

  defp try_neighbours(residual, u, u_level, sink, levels, iter, flow_in, [v | rest]) do
    cap = residual |> Map.fetch!(u) |> Map.fetch!(v)
    v_level = Map.get(levels, v)

    if cap > 0 and v_level == u_level + 1 do
      bottleneck = Kernel.min(flow_in, cap)

      case dfs_push(residual, v, sink, levels, iter, bottleneck) do
        {:pushed, delta, residual2, iter2} ->
          residual3 =
            residual2
            |> update_in([u, v], &(&1 - delta))
            |> update_in([v, u], &(&1 + delta))

          # If this edge is now saturated drop it from u's iter list.
          iter3 =
            if get_in(residual3, [u, v]) == 0 do
              Map.put(iter2, u, rest)
            else
              # Keep `v` at the head so we may push more through it later.
              Map.put(iter2, u, [v | rest])
            end

          {:pushed, delta, residual3, iter3}

        {:no_path, residual2, iter2} ->
          # v led to a dead end at this level — skip it forever.
          iter3 = Map.put(iter2, u, rest)
          try_neighbours(residual2, u, u_level, sink, levels, iter3, flow_in, rest)
      end
    else
      # Wrong level or no residual capacity — skip.
      iter2 = Map.put(iter, u, rest)
      try_neighbours(residual, u, u_level, sink, levels, iter2, flow_in, rest)
    end
  end

  # ── Flow extraction ───────────────────────────────────────────────────

  # Net flow on original edge (u, v) = original_cap(u,v) - residual(u,v),
  # but clamped at the actual pushed amount on that direction. With paired
  # forward/reverse capacities the residual increase on the reverse edge
  # captures back-pushed flow. We report only positive net flows on edges
  # that exist in the original graph.
  defp derive_flows(caps, residual) do
    for {u, inner} <- caps,
        {v, cap} <- inner,
        flow = cap - Map.fetch!(Map.fetch!(residual, u), v),
        flow > 0,
        into: %{} do
      {{u, v}, flow}
    end
  end

  # ── Min-cut helpers ───────────────────────────────────────────────────

  defp reachable(residual, source) do
    queue = :queue.in(source, :queue.new())
    do_reachable(residual, queue, MapSet.new([source]))
  end

  defp do_reachable(residual, queue, visited) do
    case :queue.out(queue) do
      {:empty, _} ->
        visited

      {{:value, u}, rest} ->
        {queue2, visited2} =
          residual
          |> Map.get(u, %{})
          |> Enum.reduce({rest, visited}, fn {v, cap}, {q, vs} ->
            if cap > 0 and not MapSet.member?(vs, v) do
              {:queue.in(v, q), MapSet.put(vs, v)}
            else
              {q, vs}
            end
          end)

        do_reachable(residual, queue2, visited2)
    end
  end

  defp collect_cut_edges(caps, source_side, sink_side) do
    for {u, inner} <- caps,
        MapSet.member?(source_side, u),
        {v, cap} <- inner,
        cap > 0,
        MapSet.member?(sink_side, v) do
      {u, v}
    end
  end

  # ── Minimum-Cost Maximum Flow ─────────────────────────────────────────

  @doc """
  Minimum-cost maximum s–t flow via Successive Shortest Augmenting Path with
  Johnson potentials.

  Each edge supplies a non-negative capacity (default `edge.weight`, or
  `:capacity_fn`) and a finite unit cost (default: `edge.label[:cost]` when
  `label` is a map/keyword containing `:cost`, else `1.0`, or `:cost_fn`).

  ## Options

    * `:capacity_fn` — `(Grafi.Edge.t() -> number())` (default `& &1.weight`).
    * `:cost_fn` — `(Grafi.Edge.t() -> number())` (default extracts `:cost`
      from map/keyword `edge.label`, or `1.0`).
    * `:demand` — optional non-negative flow target cap (number or `:infinity`,
      default `:infinity` for maximum flow).
    * `:engine` — `:auto | :nif | :rust | :elixir` (default `:auto`).

  Returns `{:ok, %{flow: float(), cost: float(), flows: %{{u, v} => float()}}}`
  or `{:error, :no_such_vertex | :negative_capacity | :negative_cycle | :nif_not_available}`.

  ## Examples

      iex> g = Grafi.new() |> Grafi.add_edges([
      ...>   {:s, :a, weight: 3, label: %{cost: 1}},
      ...>   {:a, :t, weight: 3, label: %{cost: 1}},
      ...>   {:s, :b, weight: 2, label: %{cost: 5}},
      ...>   {:b, :t, weight: 2, label: %{cost: 5}}
      ...> ])
      iex> {:ok, %{flow: f, cost: c}} = Grafi.Algo.MaxFlow.min_cost_max_flow(g, :s, :t, demand: 4)
      iex> {f, c}
      {4.0, 16.0}
  """
  @spec min_cost_max_flow(Graph.t(), any(), any(), keyword()) ::
          {:ok, %{flow: float(), cost: float(), flows: flow_map()}}
          | {:error, :no_such_vertex | :negative_capacity | :negative_cycle | :nif_not_available}
  def min_cost_max_flow(%Graph{} = g, source, sink, opts \\ []) do
    opts =
      Keyword.validate!(opts,
        capacity_fn: & &1.weight,
        cost_fn: &default_edge_cost/1,
        demand: :infinity,
        engine: :auto
      )

    cap_fn = opts[:capacity_fn]
    cost_fn = opts[:cost_fn]
    demand = normalize_demand!(opts[:demand])

    unless is_function(cap_fn, 1) do
      raise ArgumentError, "expected :capacity_fn to be a 1-arity function"
    end

    unless is_function(cost_fn, 1) do
      raise ArgumentError, "expected :cost_fn to be a 1-arity function"
    end

    cond do
      not Graph.has_vertex?(g, source) or not Graph.has_vertex?(g, sink) ->
        {:error, :no_such_vertex}

      source === sink or demand == 0.0 ->
        case validate_edge_capacities(g, cap_fn) do
          :ok -> {:ok, %{flow: 0.0, cost: 0.0, flows: %{}}}
          err -> err
        end

      true ->
        with :ok <- validate_edge_capacities(g, cap_fn) do
          case NIF.engine(g, opts, engines: [:rust]) do
            {:native, mod} ->
              min_cost_max_flow_nif(mod, g, source, sink, cap_fn, cost_fn, demand)

            :elixir ->
              min_cost_max_flow_elixir(g, source, sink, cap_fn, cost_fn, demand)

            {:error, :nif_not_available} = err ->
              err
          end
        end
    end
  end

  defp default_edge_cost(%{label: %{cost: c}}) when is_number(c), do: c * 1.0

  defp default_edge_cost(%{label: kw}) when is_list(kw) do
    case Keyword.fetch(kw, :cost) do
      {:ok, c} when is_number(c) -> c * 1.0
      _ -> 1.0
    end
  end

  defp default_edge_cost(_), do: 1.0

  defp normalize_demand!(:infinity), do: :infinity
  defp normalize_demand!(d) when is_number(d) and d >= 0, do: d * 1.0

  defp normalize_demand!(d) do
    raise ArgumentError,
          "expected :demand to be a non-negative number or :infinity, got: #{inspect(d)}"
  end

  defp validate_edge_capacities(g, cap_fn) do
    Enum.reduce_while(Graph.edges(g), :ok, fn e, :ok ->
      c = cap_fn.(e)
      if is_number(c) and c >= 0, do: {:cont, :ok}, else: {:halt, {:error, :negative_capacity}}
    end)
  end

  defp min_cost_max_flow_nif(mod, g, source, sink, cap_fn, cost_fn, demand) do
    vs = Graph.vertices(g)
    idx_to_v = List.to_tuple(vs)
    v_to_idx = vs |> Enum.with_index() |> Map.new()
    n = tuple_size(idx_to_v)
    s_idx = Map.fetch!(v_to_idx, source)
    t_idx = Map.fetch!(v_to_idx, sink)

    edges =
      for e <- Graph.edges(g) do
        {Map.fetch!(v_to_idx, e.from), Map.fetch!(v_to_idx, e.to), cap_fn.(e) * 1.0,
         cost_fn.(e) * 1.0}
      end

    case mod.nif_min_cost_max_flow(n, g.type == :directed, edges, s_idx, t_idx, demand) do
      {:error, :negative_capacity} ->
        {:error, :negative_capacity}

      {:error, :negative_cycle} ->
        {:error, :negative_cycle}

      {:error, reason} ->
        raise Grafi.NIFError, reason: reason

      {flow, cost, raw_flows} ->
        flows =
          Map.new(raw_flows, fn {u, v, f} ->
            {{elem(idx_to_v, u), elem(idx_to_v, v)}, f}
          end)

        {:ok, %{flow: flow, cost: cost, flows: flows}}
    end
  end

  defp min_cost_max_flow_elixir(g, source, sink, cap_fn, cost_fn, demand) do
    # Build indexed residual edge list: %{id => %{from, to, rev, cap, cost, orig_cap, fwd?}}
    # and adjacency %{u => [edge_id]}
    vs = Graph.vertices(g)
    init_adj = Map.new(vs, &{&1, []})

    {edges_map, adj, _next_id} =
      Enum.reduce(Graph.edges(g), {%{}, init_adj, 0}, fn e, {em, ad, nid} ->
        cap = cap_fn.(e) * 1.0
        cost = cost_fn.(e) * 1.0

        if e.from === e.to or cap == 0.0 do
          {em, ad, nid}
        else
          {em, ad, nid} = add_mcmf_pair(em, ad, nid, e.from, e.to, cap, cost)

          if g.type == :undirected do
            add_mcmf_pair(em, ad, nid, e.to, e.from, cap, cost)
          else
            {em, ad, nid}
          end
        end
      end)

    n = length(vs)
    mcmf_loop(edges_map, adj, source, sink, demand, n, 0.0, 0.0, g.type == :directed)
  end

  defp add_mcmf_pair(em, ad, id, u, v, cap, cost) do
    rev_id = id + 1

    em =
      em
      |> Map.put(id, %{from: u, to: v, rev: rev_id, cap: cap, cost: cost, orig_cap: cap, fwd?: true})
      |> Map.put(rev_id, %{
        from: v,
        to: u,
        rev: id,
        cap: 0.0,
        cost: -cost,
        orig_cap: 0.0,
        fwd?: false
      })

    ad =
      ad
      |> Map.update!(u, &[id | &1])
      |> Map.update!(v, &[rev_id | &1])

    {em, ad, id + 2}
  end

  defp mcmf_loop(em, adj, source, sink, demand, n, total_flow, total_cost, directed?) do
    eps = 1.0e-12

    if demand != :infinity and total_flow + eps >= demand do
      {:ok, %{flow: total_flow, cost: total_cost, flows: extract_mcmf_flows(em, directed?, eps)}}
    else
      case spfa_path(em, adj, source, sink, n, eps) do
        {:error, :negative_cycle} = err ->
          err

        :no_path ->
          {:ok,
           %{flow: total_flow, cost: total_cost, flows: extract_mcmf_flows(em, directed?, eps)}}

        {:ok, path_eids, path_cost} ->
          bottleneck =
            Enum.reduce(path_eids, :infinity, fn eid, acc ->
              cap = Map.fetch!(em, eid).cap
              if acc == :infinity or cap < acc, do: cap, else: acc
            end)

          push =
            if demand == :infinity do
              bottleneck
            else
              min(bottleneck, max(demand - total_flow, 0.0))
            end

          if push <= eps do
            {:ok,
             %{flow: total_flow, cost: total_cost, flows: extract_mcmf_flows(em, directed?, eps)}}
          else
            em =
              Enum.reduce(path_eids, em, fn eid, acc ->
                e = Map.fetch!(acc, eid)
                rev = Map.fetch!(acc, e.rev)

                acc
                |> Map.put(eid, %{e | cap: e.cap - push})
                |> Map.put(e.rev, %{rev | cap: rev.cap + push})
              end)

            mcmf_loop(
              em,
              adj,
              source,
              sink,
              demand,
              n,
              total_flow + push,
              total_cost + push * path_cost,
              directed?
            )
          end
      end
    end
  end

  defp spfa_path(em, adj, source, sink, n, eps) do
    q = :queue.in(source, :queue.new())
    dist = %{source => 0.0}
    in_q = MapSet.new([source])
    parent_e = %{}
    counts = %{}

    case spfa_loop(q, dist, in_q, parent_e, counts, em, adj, n, eps) do
      {:error, :negative_cycle} = err ->
        err

      {:ok, dist, parent_e} ->
        case Map.fetch(dist, sink) do
          :error ->
            :no_path

          {:ok, d_sink} ->
            eids = unwind_eids(sink, source, parent_e, em, [])
            {:ok, eids, d_sink}
        end
    end
  end

  defp spfa_loop(q, dist, in_q, parent_e, counts, em, adj, n, eps) do
    case :queue.out(q) do
      {:empty, _} ->
        {:ok, dist, parent_e}

      {{:value, u}, q} ->
        in_q = MapSet.delete(in_q, u)
        du = Map.fetch!(dist, u)
        state = {q, dist, in_q, parent_e, counts}

        case Enum.reduce_while(
               Map.get(adj, u, []),
               state,
               &spfa_relax_edge(&1, &2, du, em, n, eps)
             ) do
          {:error, :negative_cycle} = err -> err
          {q2, dist2, in_q2, pe2, cnt2} -> spfa_loop(q2, dist2, in_q2, pe2, cnt2, em, adj, n, eps)
        end
    end
  end

  defp spfa_relax_edge(eid, {q, dist, in_q, pe, cnt} = state, du, em, n, eps) do
    e = Map.fetch!(em, eid)
    cand = du + e.cost
    prev_d = Map.get(dist, e.to, :infinity)

    if e.cap > eps and (prev_d == :infinity or cand + eps < prev_d) do
      dist = Map.put(dist, e.to, cand)
      pe = Map.put(pe, e.to, eid)
      spfa_enqueue(e.to, {q, dist, in_q, pe, cnt}, n)
    else
      {:cont, state}
    end
  end

  defp spfa_enqueue(v, {q, dist, in_q, pe, cnt}, n) do
    if MapSet.member?(in_q, v) do
      {:cont, {q, dist, in_q, pe, cnt}}
    else
      c = Map.get(cnt, v, 0) + 1

      if c > n do
        {:halt, {:error, :negative_cycle}}
      else
        {:cont, {:queue.in(v, q), dist, MapSet.put(in_q, v), pe, Map.put(cnt, v, c)}}
      end
    end
  end

  defp unwind_eids(v, source, _pe, _em, acc) when v === source, do: acc

  defp unwind_eids(v, source, pe, em, acc) do
    eid = Map.fetch!(pe, v)
    u = Map.fetch!(em, eid).from
    unwind_eids(u, source, pe, em, [eid | acc])
  end

  defp extract_mcmf_flows(em, directed?, eps) do
    agg =
      Enum.reduce(em, %{}, fn {_id, e}, acc ->
        if e.fwd? do
          used = e.orig_cap - e.cap
          if used > eps, do: Map.update(acc, {e.from, e.to}, used, &(&1 + used)), else: acc
        else
          acc
        end
      end)

    if directed? do
      agg
    else
      agg
      |> Enum.reduce(%{}, fn {{u, v}, f}, acc ->
        {a, b, signed} = if u < v, do: {u, v, f}, else: {v, u, -f}
        Map.update(acc, {a, b}, signed, &(&1 + signed))
      end)
      |> Enum.reduce(%{}, fn {{a, b}, net}, acc ->
        cond do
          net > eps -> Map.put(acc, {a, b}, net)
          net < -eps -> Map.put(acc, {b, a}, -net)
          true -> acc
        end
      end)
    end
  end
end
