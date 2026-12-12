defmodule Grafi.Algo.Cycles do
  @moduledoc """
  Cycle detection, strongly connected components (Tarjan), connected
  components, and graph condensation.

  > For DAGs with build-time cycle prevention, use `Grafi.DAG` — it raises
  > `Grafi.CycleError` on any edge that would close a cycle.
  """

  alias Grafi.Algo.Traversal
  alias Grafi.Args
  alias Grafi.Graph
  alias Grafi.NIF

  @doc """
  Returns true if the graph contains at least one cycle.

  Directed graphs: a directed cycle (a self-loop counts). Undirected graphs:
  a DFS that skips the tree edge to the parent once, so a single edge is not
  a cycle but a self-loop, a parallel pair or a triangle is. Same DFS as
  `find_cycle/1`.
  """
  @spec has_cycle?(Graph.t()) :: boolean()
  def has_cycle?(%Graph{} = g), do: match?({:ok, _}, find_cycle(g))

  @doc """
  Finds one cycle, as a closed walk `[v0, v1, ..., v0]` along real edges, or
  returns `{:error, :no_cycle}`. See `has_cycle?/1` for the undirected rules.

  ## Examples

      iex> Grafi.new(type: :undirected)
      ...> |> Grafi.add_edge(:a, :b)
      ...> |> Grafi.Algo.Cycles.find_cycle()
      {:error, :no_cycle}

      iex> Grafi.new()
      ...> |> Grafi.add_edges([{:a, :b}, {:b, :a}])
      ...> |> Grafi.Algo.Cycles.find_cycle()
      {:ok, [:a, :b, :a]}
  """
  @spec find_cycle(Graph.t()) :: {:ok, [any()]} | {:error, :no_cycle}
  def find_cycle(%Graph{} = g) do
    undirected? = g.type == :undirected

    Enum.reduce_while(g |> Graph.vertices() |> Enum.sort(), %{}, fn v, c ->
      if Map.has_key?(c, v) do
        {:cont, c}
      else
        case dfs_find(g, undirected?, v, :root, c, []) do
          {:cycle, path} -> {:halt, {:ok, path}}
          c2 -> {:cont, c2}
        end
      end
    end)
    |> case do
      {:ok, _} = found -> found
      _colors -> {:error, :no_cycle}
    end
  end

  @doc """
  Returns all strongly connected components.

  The output is canonical: each component's vertices are sorted by term
  order, and components are ordered by their smallest vertex. All engines
  return exactly this list.

  ## Options
    - `:engine` — `:auto | :nif | :rust | :igraph | :elixir`, see `Grafi.NIF`. The Elixir
      engine uses Tarjan's algorithm. Raises `Grafi.NIFError` if a native NIF
      fails or a requested native engine (`:nif`, `:rust`, `:igraph`) is
      unavailable.
  """
  @spec strongly_connected_components(Graph.t(), keyword()) :: [[any()]]
  def strongly_connected_components(%Graph{} = g, opts \\ []) do
    opts = Keyword.validate!(opts, engine: :auto)
    Args.engine!(opts)

    case NIF.engine(g, opts) do
      {:native, nif} -> scc_native(nif, g)
      :elixir -> g |> tarjan_sccs() |> Enum.map(&Enum.sort/1) |> Enum.sort_by(&hd/1)
      {:error, reason} -> raise Grafi.NIFError, reason: reason
    end
  end

  # A native engine reports a component id per vertex index. Indices follow
  # term order, so collecting members in index order yields sorted components,
  # already ordered by their smallest vertex: the canonical form in O(V), no
  # sort.
  defp scc_native(nif, g) do
    {_idx, csr} = Graph.to_csr(g)
    {membership, _n_components} = NIF.call!(nif.nif_scc(csr))

    {members, order} =
      membership
      |> Enum.with_index()
      |> Enum.reduce({%{}, []}, fn {c, i}, {members, order} ->
        v = elem(csr.vertices, i)

        case members do
          %{^c => vs} -> {%{members | c => [v | vs]}, order}
          _ -> {Map.put(members, c, [v]), [c | order]}
        end
      end)

    order |> Enum.reverse() |> Enum.map(&Enum.reverse(members[&1]))
  end

  defp tarjan_sccs(g) do
    state = %{idx: 0, stack: [], on_stack: MapSet.new(), indices: %{}, lowlinks: %{}, sccs: []}

    state =
      Enum.reduce(Graph.vertices(g), state, fn v, st ->
        if Map.has_key?(st.indices, v), do: st, else: tarjan(g, v, st)
      end)

    state.sccs
  end

  @doc """
  Returns the connected components, ignoring edge direction: for a directed
  graph these are the weakly connected components.

  The output is canonical: each component is sorted by term order, and
  components are ordered by their smallest vertex.

  ## Examples

      iex> Grafi.new()
      ...> |> Grafi.add_edges([{:b, :a}, {:c, :a}])
      ...> |> Grafi.Algo.Cycles.connected_components()
      [[:a, :b, :c]]
  """
  @spec connected_components(Graph.t()) :: [[any()]]
  def connected_components(%Graph{} = g) do
    {comps, _} =
      Enum.reduce(Graph.vertices(g), {[], %{}}, fn v, {cs, vis} ->
        if is_map_key(vis, v) do
          {cs, vis}
        else
          comp = g |> Traversal.weak_bfs(v) |> Enum.to_list()
          {[Enum.sort(comp) | cs], Enum.reduce(comp, vis, &Map.put(&2, &1, true))}
        end
      end)

    Enum.sort_by(comps, &hd/1)
  end

  @doc """
  Returns the condensation DAG, where each SCC is collapsed into a single
  vertex.

  Vertex ids are the integers `0..k-1`, the SCC's index in the canonical
  `strongly_connected_components/1` order, and each vertex's label is its
  sorted member list. There is one edge `i -> j` whenever some edge leads
  from SCC `i` to SCC `j` (`i != j`).

  ## Examples

      iex> c = Grafi.new()
      ...>     |> Grafi.add_edges([{:a, :b}, {:b, :a}, {:b, :c}])
      ...>     |> Grafi.Algo.Cycles.condensation()
      iex> {Grafi.Graph.label(c, 0), Grafi.Graph.label(c, 1), Grafi.Graph.has_edge?(c, 0, 1)}
      {[:a, :b], [:c], true}
  """
  @spec condensation(Graph.t()) :: Graph.t()
  def condensation(%Graph{} = g) do
    indexed = g |> strongly_connected_components() |> Enum.with_index()

    v2scc =
      Enum.reduce(indexed, %{}, fn {scc, i}, acc ->
        Enum.reduce(scc, acc, &Map.put(&2, &1, i))
      end)

    sg =
      Enum.reduce(indexed, Graph.new(type: :directed), fn {scc, i}, s ->
        Graph.add_vertex(s, i, label: scc)
      end)

    Graph.edges(g)
    |> Enum.reduce(sg, fn e, s ->
      f = v2scc[e.from]
      t = v2scc[e.to]
      if f != t and not Graph.has_edge?(s, f, t), do: Graph.add_edge(s, f, t), else: s
    end)
  end

  @doc """
  Enumerates elementary (simple) cycles in `g` — cycles with no repeated
  vertices, returned as `[v0, v1, ..., vk]` (without repeating `v0` at the end).

  Uses Johnson's algorithm for directed graphs (and canonical-orientation DFS
  for undirected graphs). Self-loops are returned as `[v]`.

  ## Options

    * `:max_length` — maximum cycle length in vertices (positive integer or
      `nil`, default `nil`).
    * `:max_results` — maximum number of cycles to return (positive integer or
      `nil`, default `nil`).
    * `:engine` — `:auto | :nif | :rust | :elixir` (default `:auto`).

  ## Examples

      iex> g = Grafi.new() |> Grafi.add_edges([{:a, :b}, {:b, :c}, {:c, :a}, {:b, :a}])
      iex> Grafi.Algo.Cycles.simple_cycles(g) |> Enum.map(&Enum.sort/1) |> Enum.sort()
      [[:a, :b], [:a, :b, :c]]
  """
  @spec simple_cycles(Graph.t(), keyword()) :: [[any()]]
  def simple_cycles(%Graph{} = g, opts \\ []) do
    opts = Keyword.validate!(opts, max_length: nil, max_results: nil, engine: :auto)
    max_len = validate_opt_pos_int!(opts[:max_length], :max_length)
    max_res = validate_opt_pos_int!(opts[:max_results], :max_results)

    if Graph.empty?(g) do
      []
    else
      case NIF.engine(g, opts, engines: [:rust]) do
        {:native, mod} ->
          simple_cycles_nif(mod, g, max_len, max_res)

        :elixir ->
          simple_cycles_elixir(g, max_len, max_res)

        {:error, :nif_not_available} ->
          raise Grafi.NIFError, reason: :nif_not_available
      end
    end
  end

  @doc """
  Returns a fundamental cycle basis of an undirected graph via Paton's
  algorithm. Every cycle in the graph can be formed as the symmetric difference
  of cycles in the basis (size `E_simple - V + C` plus any self-loops).

  ## Options

    * `:engine` — `:auto | :nif | :rust | :elixir` (default `:auto`).

  Returns `{:ok, [[vertex]]}` or `{:error, :directed_unsupported | :nif_not_available}`.

  ## Examples

      iex> g = Grafi.complete_graph(4, type: :undirected)
      iex> {:ok, basis} = Grafi.Algo.Cycles.cycle_basis(g)
      iex> length(basis)
      3
  """
  @spec cycle_basis(Graph.t(), keyword()) ::
          {:ok, [[any()]]} | {:error, :directed_unsupported | :nif_not_available}
  def cycle_basis(g, opts \\ [])

  def cycle_basis(%Graph{type: :directed}, opts) do
    _ = Keyword.validate!(opts, engine: :auto)
    {:error, :directed_unsupported}
  end

  def cycle_basis(%Graph{type: :undirected} = g, opts) do
    opts = Keyword.validate!(opts, engine: :auto)

    if Graph.empty?(g) do
      {:ok, []}
    else
      case NIF.engine(g, opts, engines: [:rust]) do
        {:native, mod} ->
          cycle_basis_nif(mod, g)

        :elixir ->
          {:ok, cycle_basis_elixir(g)}

        {:error, :nif_not_available} = err ->
          err
      end
    end
  end

  defp simple_cycles_nif(mod, g, max_len, max_res) do
    {_idx, csr} = Graph.to_csr(g)
    idx_to_v = csr.vertices

    case mod.nif_simple_cycles(csr, max_len || 0, max_res || 0) do
      {:error, reason} ->
        raise Grafi.NIFError, reason: reason

      cycles ->
        Enum.map(cycles, fn cy -> Enum.map(cy, &elem(idx_to_v, &1)) end)
    end
  end

  defp cycle_basis_nif(mod, g) do
    {_idx, csr} = Graph.to_csr(g)
    idx_to_v = csr.vertices

    case mod.nif_cycle_basis(csr) do
      {:error, :directed_unsupported} ->
        {:error, :directed_unsupported}

      {:error, reason} ->
        raise Grafi.NIFError, reason: reason

      cycles ->
        {:ok, Enum.map(cycles, fn cy -> Enum.map(cy, &elem(idx_to_v, &1)) end)}
    end
  end

  defp simple_cycles_elixir(g, max_len, max_res) do
    vs = Graph.vertices(g) |> Enum.sort()
    v_to_idx = vs |> Enum.with_index() |> Map.new()
    n = length(vs)
    len_limit = if max_len == nil, do: n, else: min(max_len, n)
    cap = max_res || :infinity

    adj =
      Map.new(vs, fn v ->
        nbrs = g |> Graph.out_neighbors(v) |> Enum.uniq() |> Enum.sort()
        {v, nbrs}
      end)

    # Self-loops first (length 1)
    {loops, count} =
      if len_limit >= 1 do
        Enum.reduce_while(vs, {[], 0}, fn v, {acc, cnt} ->
          if is_integer(cap) and cnt >= cap do
            {:halt, {acc, cnt}}
          else
            if v in Map.fetch!(adj, v) do
              {:cont, {[[v] | acc], cnt + 1}}
            else
              {:cont, {acc, cnt}}
            end
          end
        end)
      else
        {[], 0}
      end

    min_len = if g.type == :directed, do: 2, else: 3

    if len_limit < min_len or (is_integer(cap) and count >= cap) do
      Enum.reverse(loops)
    else
      undirected? = g.type == :undirected

      {all, _} =
        Enum.reduce_while(vs, {loops, count}, fn s, {acc, cnt} ->
          if is_integer(cap) and cnt >= cap do
            {:halt, {acc, cnt}}
          else
            ctx = %{
              s: s,
              s_idx: Map.fetch!(v_to_idx, s),
              v2i: v_to_idx,
              adj: adj,
              undir: undirected?,
              minl: min_len,
              maxl: len_limit,
              cap: cap
            }

            {acc2, cnt2} =
              dfs_simple_cycles([{s, Map.fetch!(adj, s)}], [s], MapSet.new([s]), ctx, acc, cnt)

            {:cont, {acc2, cnt2}}
          end
        end)

      Enum.reverse(all)
    end
  end

  defp dfs_simple_cycles([], _path, _on, _ctx, acc, cnt), do: {acc, cnt}

  defp dfs_simple_cycles(_st, _path, _on, %{cap: cap}, acc, cnt)
       when is_integer(cap) and cnt >= cap,
       do: {acc, cnt}

  defp dfs_simple_cycles([{v, []} | rest], [_ | pt], on, ctx, acc, cnt) do
    dfs_simple_cycles(rest, pt, MapSet.delete(on, v), ctx, acc, cnt)
  end

  defp dfs_simple_cycles([{v, [w | more]} | rest], path, on, ctx, acc, cnt) do
    w_idx = Map.fetch!(ctx.v2i, w)

    cond do
      w === v or w_idx < ctx.s_idx ->
        dfs_simple_cycles([{v, more} | rest], path, on, ctx, acc, cnt)

      w === ctx.s ->
        {acc, cnt} = maybe_emit_cycle(path, ctx, acc, cnt)
        dfs_simple_cycles([{v, more} | rest], path, on, ctx, acc, cnt)

      length(path) < ctx.maxl and not MapSet.member?(on, w) ->
        dfs_simple_cycles(
          [{w, Map.fetch!(ctx.adj, w)}, {v, more} | rest],
          [w | path],
          MapSet.put(on, w),
          ctx,
          acc,
          cnt
        )

      true ->
        dfs_simple_cycles([{v, more} | rest], path, on, ctx, acc, cnt)
    end
  end

  defp maybe_emit_cycle(path, ctx, acc, cnt) do
    plen = length(path)

    if plen >= ctx.minl and plen <= ctx.maxl do
      ordered = Enum.reverse(path)

      emit? =
        if ctx.undir do
          [_, second | _] = ordered
          last = hd(path)
          Map.fetch!(ctx.v2i, second) < Map.fetch!(ctx.v2i, last)
        else
          true
        end

      if emit?, do: {[ordered | acc], cnt + 1}, else: {acc, cnt}
    else
      {acc, cnt}
    end
  end

  defp cycle_basis_elixir(g) do
    vs = Graph.vertices(g) |> Enum.sort()
    adj = Map.new(vs, fn v -> {v, g |> Graph.out_neighbors(v) |> Enum.uniq() |> Enum.sort()} end)

    loops = for v <- vs, v in Map.fetch!(adj, v), do: [v]

    {_visited, _parent, _depth, _used, basis} =
      Enum.reduce(vs, {MapSet.new(), %{}, %{}, %{}, Enum.reverse(loops)}, fn root,
                                                                             {vis, par, dep, used,
                                                                              acc} ->
        if MapSet.member?(vis, root) do
          {vis, par, dep, used, acc}
        else
          paton_dfs(
            [root],
            adj,
            MapSet.put(vis, root),
            Map.put(par, root, root),
            Map.put(dep, root, 0),
            used,
            acc
          )
        end
      end)

    Enum.reverse(basis)
  end

  defp paton_dfs([], _adj, vis, par, dep, used, acc), do: {vis, par, dep, used, acc}

  defp paton_dfs([z | stack], adj, vis, par, dep, used, acc) do
    {stack, vis, par, dep, used, acc} =
      adj
      |> Map.fetch!(z)
      |> Enum.reduce({stack, vis, par, dep, used, acc}, fn w, {st, vi, pa, de, us, ac} ->
        cond do
          w === z ->
            {st, vi, pa, de, us, ac}

          not MapSet.member?(vi, w) ->
            us = Map.update(us, w, MapSet.new([z]), &MapSet.put(&1, z))

            {
              [w | st],
              MapSet.put(vi, w),
              Map.put(pa, w, z),
              Map.put(de, w, Map.fetch!(de, z) + 1),
              us,
              ac
            }

          not MapSet.member?(Map.get(us, z, MapSet.new()), w) ->
            cycle = build_paton_cycle(z, w, pa, de)
            us = Map.update(us, w, MapSet.new([z]), &MapSet.put(&1, z))
            {st, vi, pa, de, us, [cycle | ac]}

          true ->
            {st, vi, pa, de, us, ac}
        end
      end)

    paton_dfs(stack, adj, vis, par, dep, used, acc)
  end

  defp build_paton_cycle(u, v, par, dep) do
    {u, left} = climb_to_depth(u, Map.fetch!(dep, u), Map.fetch!(dep, v), par, [])
    {v, right} = climb_to_depth(v, Map.fetch!(dep, v), Map.fetch!(dep, u), par, [])
    {lca, left, right} = climb_together(u, v, par, left, right)
    Enum.reverse([lca | left]) ++ right
  end

  defp climb_to_depth(u, du, target_d, par, acc) when du > target_d do
    climb_to_depth(Map.fetch!(par, u), du - 1, target_d, par, [u | acc])
  end

  defp climb_to_depth(u, _du, _target_d, _par, acc), do: {u, acc}

  defp climb_together(u, u, _par, left, right), do: {u, left, right}

  defp climb_together(u, v, par, left, right) do
    climb_together(Map.fetch!(par, u), Map.fetch!(par, v), par, [u | left], [v | right])
  end

  defp validate_opt_pos_int!(nil, _name), do: nil
  defp validate_opt_pos_int!(v, _name) when is_integer(v) and v > 0, do: v

  defp validate_opt_pos_int!(v, name) do
    raise ArgumentError, "expected :#{name} to be a positive integer or nil, got: #{inspect(v)}"
  end

  # ── Internal ──────────────────────────────────────────────────────────

  # Colour-marking DFS shared by has_cycle?/1 and find_cycle/1. `parent` is
  # the vertex we arrived from (`:root` at a tree root); undirected graphs
  # skip that tree edge once, so only a second (parallel) edge to the parent
  # closes a cycle. A gray neighbour closes a cycle; black ones are finished.
  # Returns the updated colours, or `{:cycle, closed_walk}`.
  defp dfs_find(g, undirected?, v, parent, c, path) do
    c = Map.put(c, v, :gray)
    path = [v | path]

    g.out_edges
    |> Map.get(v, %{})
    |> Enum.reduce_while(c, fn
      {_n, []}, c2 ->
        {:cont, c2}

      {n, [_single]}, c2 when undirected? and parent === {:parent, n} ->
        {:cont, c2}

      {n, _el}, c2 ->
        case c2 do
          %{^n => :gray} ->
            {:halt, {:cycle, close_cycle(path, n)}}

          %{^n => :black} ->
            {:cont, c2}

          _white ->
            case dfs_find(g, undirected?, n, {:parent, v}, c2, path) do
              {:cycle, _} = cy -> {:halt, cy}
              c3 -> {:cont, c3}
            end
        end
    end)
    |> case do
      {:cycle, _} = cy -> cy
      c2 -> Map.put(c2, v, :black)
    end
  end

  # `path` is the DFS stack, newest first; `n` is on it. The cycle is the
  # stack from `n` up to the current vertex, closed back at `n`.
  defp close_cycle(path, n) do
    {up_to_n, [^n | _]} = Enum.split_while(path, &(&1 !== n))
    [n | Enum.reverse(up_to_n)] ++ [n]
  end

  defp tarjan(g, v, st) do
    st = %{
      st
      | indices: Map.put(st.indices, v, st.idx),
        lowlinks: Map.put(st.lowlinks, v, st.idx),
        idx: st.idx + 1,
        stack: [v | st.stack],
        on_stack: MapSet.put(st.on_stack, v)
    }

    st =
      Enum.reduce(Graph.out_neighbors(g, v), st, fn w, s ->
        cond do
          not Map.has_key?(s.indices, w) ->
            s = tarjan(g, w, s)
            %{s | lowlinks: Map.put(s.lowlinks, v, min(s.lowlinks[v], s.lowlinks[w]))}

          MapSet.member?(s.on_stack, w) ->
            %{s | lowlinks: Map.put(s.lowlinks, v, min(s.lowlinks[v], s.indices[w]))}

          true ->
            s
        end
      end)

    if st.lowlinks[v] == st.indices[v] do
      {scc, stack, on_stack} = pop_scc(st.stack, st.on_stack, v, [])
      %{st | stack: stack, on_stack: on_stack, sccs: [scc | st.sccs]}
    else
      st
    end
  end

  defp pop_scc([w | r], os, v, scc) do
    os = MapSet.delete(os, w)
    scc = [w | scc]
    if w === v, do: {Enum.reverse(scc), r, os}, else: pop_scc(r, os, v, scc)
  end
end
