defmodule Grafi.Algo.Traversal do
  @moduledoc """
  BFS, DFS, reachability and topological sorting.

  `bfs/2`, `dfs/2` and `weak_bfs/2` are lazy (`Stream`). Every function that
  takes a start, source or target vertex raises `ArgumentError` if that
  vertex is not in the graph.
  """

  alias Grafi.Graph

  @doc """
  Returns a lazy `Stream` of vertices in breadth-first order starting from
  `start`. The start vertex is emitted first; unreachable vertices are
  never emitted.

  Raises `ArgumentError` if `start` is not in the graph.
  """
  @spec bfs(Graph.t(), any()) :: Enumerable.t()
  def bfs(%Graph{} = g, start) do
    vertex!(g, start)
    bfs_stream(start, &Graph.out_neighbors(g, &1))
  end

  @doc """
  Like `bfs/2`, but follows edges in both directions (out ∪ in), so it
  enumerates the weakly connected component of `start` in a directed
  graph. On an undirected graph it is the same as `bfs/2`.

  Raises `ArgumentError` if `start` is not in the graph.
  """
  @spec weak_bfs(Graph.t(), any()) :: Enumerable.t()
  def weak_bfs(%Graph{type: :undirected} = g, start), do: bfs(g, start)

  def weak_bfs(%Graph{} = g, start) do
    vertex!(g, start)
    bfs_stream(start, &(Graph.out_neighbors(g, &1) ++ Graph.in_neighbors(g, &1)))
  end

  defp bfs_stream(start, next) do
    Stream.resource(
      fn -> {:queue.from_list([start]), MapSet.new([start])} end,
      fn
        {q, vis} ->
          case :queue.out(q) do
            {:empty, _} ->
              {:halt, nil}

            {{:value, v}, q2} ->
              {q3, vis} =
                Enum.reduce(next.(v), {q2, vis}, fn n, {q, vis} ->
                  if MapSet.member?(vis, n),
                    do: {q, vis},
                    else: {:queue.in(n, q), MapSet.put(vis, n)}
                end)

              {[v], {q3, vis}}
          end
      end,
      fn _ -> :ok end
    )
  end

  @doc """
  Returns a lazy `Stream` of vertices in depth-first pre-order from `start`.
  Each vertex is emitted at most once.

  Raises `ArgumentError` if `start` is not in the graph.
  """
  @spec dfs(Graph.t(), any()) :: Enumerable.t()
  def dfs(%Graph{} = g, start) do
    vertex!(g, start)

    Stream.resource(
      fn -> {[start], MapSet.new()} end,
      fn
        {[], _} ->
          {:halt, nil}

        {[v | rest], vis} ->
          if MapSet.member?(vis, v) do
            {[], {rest, vis}}
          else
            vis = MapSet.put(vis, v)
            {[v], {Graph.out_neighbors(g, v) ++ rest, vis}}
          end
      end,
      fn _ -> :ok end
    )
  end

  @doc """
  Returns the vertices reachable from `start` in DFS **reverse post-order**:
  a vertex always precedes its descendants, so for a DAG the result is a
  topological ordering of the vertices reachable from `start`.

  For example, `a -> b -> c -> d` yields `[:a, :b, :c, :d]`.

  Raises `ArgumentError` if `start` is not in the graph.
  """
  @spec dfs_post(Graph.t(), any()) :: [any()]
  def dfs_post(%Graph{} = g, start) do
    vertex!(g, start)
    {r, _} = do_post(g, start, MapSet.new(), [])
    r
  end

  @doc """
  Returns `true` if there is a directed path from `source` to `target`,
  `false` otherwise. Implemented as a lazy BFS that halts on the first hit.

  Raises `ArgumentError` if `source` or `target` is not in the graph.
  """
  @spec reachable?(Graph.t(), any(), any()) :: boolean()
  def reachable?(%Graph{} = g, source, target) do
    vertex!(g, target)
    g |> bfs(source) |> Enum.any?(&(&1 === target))
  end

  @doc """
  Returns the `MapSet` of every vertex reachable from `source` (including
  `source` itself).

  Raises `ArgumentError` if `source` is not in the graph.
  """
  @spec reachable_from(Graph.t(), any()) :: MapSet.t()
  def reachable_from(%Graph{} = g, source),
    do: bfs(g, source) |> Enum.into(MapSet.new())

  @doc """
  Returns the `MapSet` of all proper descendants of `vertex` (every vertex
  reachable from `vertex`, excluding `vertex` itself).

  Raises `ArgumentError` if `vertex` is not in the graph.

  ## Examples

      iex> g = Grafi.new() |> Grafi.add_edges([{:a, :b}, {:b, :c}, {:a, :d}])
      iex> Grafi.Algo.Traversal.descendants(g, :a) |> Enum.sort()
      [:b, :c, :d]
  """
  @spec descendants(Graph.t(), any()) :: MapSet.t()
  def descendants(%Graph{} = g, vertex) do
    g |> reachable_from(vertex) |> MapSet.delete(vertex)
  end

  @doc """
  Returns the `MapSet` of all proper ancestors of `vertex` (every vertex from
  which `vertex` is reachable, excluding `vertex` itself).

  Raises `ArgumentError` if `vertex` is not in the graph.

  ## Examples

      iex> g = Grafi.new() |> Grafi.add_edges([{:a, :b}, {:b, :c}, {:d, :b}])
      iex> Grafi.Algo.Traversal.ancestors(g, :c) |> Enum.sort()
      [:a, :b, :d]
  """
  @spec ancestors(Graph.t(), any()) :: MapSet.t()
  def ancestors(%Graph{} = g, vertex) do
    vertex!(g, vertex)
    reverse_bfs(:queue.in(vertex, :queue.new()), MapSet.new([vertex]), g) |> MapSet.delete(vertex)
  end

  defp reverse_bfs(queue, visited, g) do
    case :queue.out(queue) do
      {:empty, _} ->
        visited

      {{:value, v}, rest} ->
        {queue2, visited2} =
          Enum.reduce(Graph.in_neighbors(g, v), {rest, visited}, fn p, {q, vis} ->
            if MapSet.member?(vis, p) do
              {q, vis}
            else
              {:queue.in(p, q), MapSet.put(vis, p)}
            end
          end)

        reverse_bfs(queue2, visited2, g)
    end
  end

  @doc """
  Transitive reduction of a directed acyclic graph: returns `{:ok, reduced}`
  containing the minimum subset of edges with the exact same reachability
  relation as `g`.

  An edge `(u, v)` is redundant if `v` is reachable from `u` via a path of
  length 2 or more. Preserves all vertices (and their labels) and surviving
  edge weights/labels (for parallel edges between the same endpoints, keeps the
  single lightest edge).

  Returns `{:error, :must_be_directed}` for an undirected graph or
  `{:error, :has_cycle}` if `g` contains a cycle.

  ## Examples

      iex> g = Grafi.new() |> Grafi.add_edges([{:a, :b}, {:b, :c}, {:a, :c}])
      iex> {:ok, red} = Grafi.Algo.Traversal.transitive_reduction(g)
      iex> {Grafi.has_edge?(red, :a, :c), Grafi.num_edges(red)}
      {false, 2}
  """
  @spec transitive_reduction(Graph.t()) ::
          {:ok, Graph.t()} | {:error, :must_be_directed | :has_cycle}
  def transitive_reduction(%Graph{type: :undirected}), do: {:error, :must_be_directed}

  def transitive_reduction(%Graph{type: :directed} = g) do
    case topological_sort(g) do
      {:error, :has_cycle} ->
        {:error, :has_cycle}

      {:ok, topo} ->
        # Compute descendants bottom-up in reverse topological order:
        # desc[u] = union over out-neighbors w of ({w} U desc[w]).
        desc =
          topo
          |> Enum.reverse()
          |> Enum.reduce(%{}, fn u, acc ->
            d_u =
              g
              |> Graph.out_neighbors(u)
              |> Enum.reduce(MapSet.new(), fn w, set ->
                set
                |> MapSet.put(w)
                |> MapSet.union(Map.get(acc, w, MapSet.new()))
              end)

            Map.put(acc, u, d_u)
          end)

        base =
          Enum.reduce(Graph.vertices(g), Graph.new(type: :directed), fn v, acc ->
            label = Graph.label(g, v)

            if label == nil,
              do: Graph.add_vertex(acc, v),
              else: Graph.add_vertex(acc, v, label: label)
          end)

        reduced = Enum.reduce(topo, base, &add_reduced_edges(&1, &2, g, desc))
        {:ok, reduced}
    end
  end

  defp add_reduced_edges(u, acc, g, desc) do
    out_nbrs = Graph.out_neighbors(g, u)

    indirect =
      Enum.reduce(out_nbrs, MapSet.new(), fn w, set ->
        MapSet.union(set, Map.get(desc, w, MapSet.new()))
      end)

    Enum.reduce(out_nbrs, acc, fn v, g_acc ->
      if MapSet.member?(indirect, v) do
        g_acc
      else
        best = g |> Graph.edges_between(u, v) |> Enum.min_by(& &1.weight)

        opts =
          if best.label == nil,
            do: [weight: best.weight],
            else: [weight: best.weight, label: best.label]

        Graph.add_edge(g_acc, u, v, opts)
      end
    end)
  end

  @doc """
  Finds all lowest common ancestors (LCAs) of `u` and `v` in a directed acyclic
  graph.

  A vertex `c` is a lowest common ancestor of `u` and `v` if `c` is an ancestor
  of both `u` and `v` (counting a vertex as its own ancestor) and no proper
  descendant of `c` is also a common ancestor of `u` and `v`.

  Returns `{:ok, MapSet.t()}` or `{:error, :no_such_vertex | :must_be_directed | :has_cycle}`.

  ## Examples

      iex> g = Grafi.new() |> Grafi.add_edges([{:root, :a}, {:root, :b}, {:a, :c}, {:b, :c}])
      iex> {:ok, lcas} = Grafi.Algo.Traversal.all_lowest_common_ancestors(g, :a, :b)
      iex> Enum.sort(lcas)
      [:root]
  """
  @spec all_lowest_common_ancestors(Graph.t(), any(), any()) ::
          {:ok, MapSet.t()} | {:error, :no_such_vertex | :must_be_directed | :has_cycle}
  def all_lowest_common_ancestors(%Graph{type: :undirected}, _u, _v),
    do: {:error, :must_be_directed}

  def all_lowest_common_ancestors(%Graph{type: :directed} = g, u, v) do
    if not Graph.has_vertex?(g, u) or not Graph.has_vertex?(g, v) do
      {:error, :no_such_vertex}
    else
      case topological_sort(g) do
        {:error, :has_cycle} ->
          {:error, :has_cycle}

        {:ok, _topo} ->
          {:ok, dag_lca_set(g, u, v)}
      end
    end
  end

  defp dag_lca_set(g, u, v) do
    anc_u = g |> ancestors(u) |> MapSet.put(u)
    anc_v = g |> ancestors(v) |> MapSet.put(v)
    common = MapSet.intersection(anc_u, anc_v)

    # A vertex c in `common` is an LCA iff none of its out-neighbors
    # (equivalently none of its descendants, since any path inside an
    # ancestor-closed set stays inside `common`) is in `common`.
    common
    |> Enum.filter(fn c ->
      not Enum.any?(Graph.out_neighbors(g, c), &MapSet.member?(common, &1))
    end)
    |> MapSet.new()
  end

  @doc """
  Finds a single lowest common ancestor (LCA) of `u` and `v` in a directed
  acyclic graph.

  When multiple LCAs exist (in a non-tree DAG), returns the one with the highest
  topological rank (ties broken by vertex term order).

  Returns `{:ok, lca}` or
  `{:error, :no_common_ancestor | :no_such_vertex | :must_be_directed | :has_cycle}`.

  ## Examples

      iex> g = Grafi.new() |> Grafi.add_edges([{:root, :a}, {:root, :b}, {:a, :x}, {:b, :y}])
      iex> Grafi.Algo.Traversal.lowest_common_ancestor(g, :x, :y)
      {:ok, :root}
  """
  @spec lowest_common_ancestor(Graph.t(), any(), any()) ::
          {:ok, any()}
          | {:error, :no_common_ancestor | :no_such_vertex | :must_be_directed | :has_cycle}
  def lowest_common_ancestor(%Graph{type: :undirected}, _u, _v),
    do: {:error, :must_be_directed}

  def lowest_common_ancestor(%Graph{type: :directed} = g, u, v) do
    if not Graph.has_vertex?(g, u) or not Graph.has_vertex?(g, v) do
      {:error, :no_such_vertex}
    else
      case topological_sort(g) do
        {:error, :has_cycle} ->
          {:error, :has_cycle}

        {:ok, topo} ->
          case MapSet.to_list(dag_lca_set(g, u, v)) do
            [] ->
              {:error, :no_common_ancestor}

            list ->
              rank = topo |> Enum.with_index() |> Map.new()
              {:ok, Enum.max_by(list, fn c -> {Map.fetch!(rank, c), c} end)}
          end
      end
    end
  end

  @doc """
  Topological order of all vertices via Kahn's algorithm.

  The order is deterministic: sources start in vertex term order, and each
  vertex releases its successors in term order (first in, first out). This
  is exactly igraph's `igraph_topological_sorting` order on the CSR built by
  `Grafi.Graph.to_csr/1`.

  Returns `{:error, :has_cycle}` if the graph has a cycle. An undirected
  graph with at least one edge counts as cyclic here.

  ## Examples

      iex> Grafi.new()
      ...> |> Grafi.add_edges([{:c, :d}, {:a, :d}, {:b, :c}])
      ...> |> Grafi.Algo.Traversal.topological_sort()
      {:ok, [:a, :b, :c, :d]}
  """
  @spec topological_sort(Graph.t()) :: {:ok, [any()]} | {:error, :has_cycle}
  def topological_sort(%Graph{} = g) do
    vs = g |> Graph.vertices() |> Enum.sort()
    in_deg = Map.new(vs, &{&1, Graph.in_degree(g, &1)})
    sources = Enum.filter(vs, &(in_deg[&1] == 0))
    do_kahn(g, :queue.from_list(sources), in_deg, [], length(vs))
  end

  # Degrees count distinct neighbours, matching one decrement per distinct
  # successor.
  defp do_kahn(g, q, in_deg, acc, remaining) do
    case :queue.out(q) do
      {:empty, _} when remaining == 0 ->
        {:ok, Enum.reverse(acc)}

      {:empty, _} ->
        {:error, :has_cycle}

      {{:value, v}, q} ->
        {q, in_deg} =
          g
          |> Graph.out_neighbors(v)
          |> Enum.sort()
          |> Enum.reduce({q, in_deg}, fn n, {q, d} ->
            d = Map.update!(d, n, &(&1 - 1))
            if d[n] == 0, do: {:queue.in(n, q), d}, else: {q, d}
          end)

        do_kahn(g, q, in_deg, [v | acc], remaining - 1)
    end
  end

  defp do_post(g, v, vis, acc) do
    if MapSet.member?(vis, v) do
      {acc, vis}
    else
      vis = MapSet.put(vis, v)

      {acc, vis} =
        Enum.reduce(Graph.out_neighbors(g, v), {acc, vis}, fn n, {a, v2} ->
          do_post(g, n, v2, a)
        end)

      {[v | acc], vis}
    end
  end

  defp vertex!(g, v) do
    if not Graph.has_vertex?(g, v),
      do: raise(ArgumentError, "vertex #{inspect(v)} is not in the graph")
  end
end
