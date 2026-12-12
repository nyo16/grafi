defmodule Grafi.Algo.Ops do
  @moduledoc """
  Graph algebra and structural transformation operations: set-theoretic
  combinators (`union/2`, `disjoint_union/2`, `compose/2`, `intersection/2`,
  `difference/2`), `complement/1`, `contract_vertices/4`, and `line_graph/1`.

  Binary operations require both graphs to share the same directedness
  (`:directed` or `:undirected`), raising `ArgumentError` on a mismatch.
  """

  alias Grafi.Graph

  @type vertex :: Graph.vertex_id()

  @doc """
  Combines two graphs whose vertex sets are disjoint. Raises `ArgumentError`
  if the graphs differ in directedness or share any vertex (use `compose/2`
  to merge overlapping graphs or `disjoint_union/2` to re-tag vertices).

  ## Examples

      iex> g1 = Grafi.new() |> Grafi.add_edge(:a, :b)
      iex> g2 = Grafi.new() |> Grafi.add_edge(:c, :d)
      iex> u = Grafi.Algo.Ops.union(g1, g2)
      iex> {Grafi.num_vertices(u), Grafi.num_edges(u)}
      {4, 2}
  """
  @spec union(Graph.t(), Graph.t()) :: Graph.t()
  def union(%Graph{} = g1, %Graph{} = g2) do
    same_type!(g1, g2)
    overlap = MapSet.intersection(MapSet.new(Graph.vertices(g1)), MapSet.new(Graph.vertices(g2)))

    if MapSet.size(overlap) > 0 do
      raise ArgumentError,
            "graphs share vertices #{inspect(Enum.take(overlap, 5))}; use compose/2 or disjoint_union/2"
    end

    compose(g1, g2)
  end

  @doc """
  Disjoint union of `g1` and `g2`: tags vertices from `g1` as `{0, v}` and
  vertices from `g2` as `{1, v}` so overlapping IDs never collide.

  ## Examples

      iex> g = Grafi.new() |> Grafi.add_edge(:a, :b)
      iex> du = Grafi.Algo.Ops.disjoint_union(g, g)
      iex> {Grafi.num_vertices(du), Grafi.num_edges(du)}
      {4, 2}
  """
  @spec disjoint_union(Graph.t(), Graph.t()) :: Graph.t()
  def disjoint_union(%Graph{} = g1, %Graph{} = g2) do
    same_type!(g1, g2)
    base = Graph.new(type: g1.type)
    base = add_tagged_graph(base, g1, 0)
    add_tagged_graph(base, g2, 1)
  end

  @doc """
  Returns the union of vertex and edge sets of `g1` and `g2`, allowing
  overlapping vertices (labels from `g2` overwrite `g1` on shared vertices;
  edges from `g2` whose `{from, to}` pair is not already present are added).

  ## Examples

      iex> g1 = Grafi.new() |> Grafi.add_edge(:a, :b)
      iex> g2 = Grafi.new() |> Grafi.add_edge(:b, :c)
      iex> c = Grafi.Algo.Ops.compose(g1, g2)
      iex> {Grafi.num_vertices(c), Grafi.num_edges(c)}
      {3, 2}
  """
  @spec compose(Graph.t(), Graph.t()) :: Graph.t()
  def compose(%Graph{} = g1, %Graph{} = g2) do
    same_type!(g1, g2)

    g =
      Enum.reduce(Graph.vertices(g2), g1, fn v, acc ->
        label = Graph.label(g2, v)
        if label == nil, do: Graph.add_vertex(acc, v), else: Graph.add_vertex(acc, v, label: label)
      end)

    Enum.reduce(Graph.edges(g2), g, fn e, acc ->
      if Graph.has_edge?(acc, e.from, e.to) do
        acc
      else
        add_edge_preserving(acc, e.from, e.to, e)
      end
    end)
  end

  @doc """
  Returns a new graph containing only vertices present in **both** `g1` and
  `g2` and edges `(u, v)` present in both (keeping edge weights/labels from `g1`).

  ## Examples

      iex> g1 = Grafi.new() |> Grafi.add_edges([{:a, :b}, {:b, :c}])
      iex> g2 = Grafi.new() |> Grafi.add_edges([{:b, :c}, {:c, :d}])
      iex> inter = Grafi.Algo.Ops.intersection(g1, g2)
      iex> {Enum.sort(Grafi.vertices(inter)), Grafi.num_edges(inter)}
      {[:b, :c], 1}
  """
  @spec intersection(Graph.t(), Graph.t()) :: Graph.t()
  def intersection(%Graph{} = g1, %Graph{} = g2) do
    same_type!(g1, g2)
    common_vs = MapSet.intersection(MapSet.new(Graph.vertices(g1)), MapSet.new(Graph.vertices(g2)))

    base =
      Enum.reduce(common_vs, Graph.new(type: g1.type), fn v, acc ->
        label = Graph.label(g1, v)
        if label == nil, do: Graph.add_vertex(acc, v), else: Graph.add_vertex(acc, v, label: label)
      end)

    Enum.reduce(Graph.edges(g1), base, fn e, acc ->
      if MapSet.member?(common_vs, e.from) and MapSet.member?(common_vs, e.to) and
           Graph.has_edge?(g2, e.from, e.to) and not Graph.has_edge?(acc, e.from, e.to) do
        add_edge_preserving(acc, e.from, e.to, e)
      else
        acc
      end
    end)
  end

  @doc """
  Returns a new graph with the vertices of `g1` and all edges of `g1` that are
  **not** present in `g2`.

  ## Examples

      iex> g1 = Grafi.new() |> Grafi.add_edges([{:a, :b}, {:b, :c}])
      iex> g2 = Grafi.new() |> Grafi.add_edge(:b, :c)
      iex> diff = Grafi.Algo.Ops.difference(g1, g2)
      iex> {Grafi.has_edge?(diff, :a, :b), Grafi.has_edge?(diff, :b, :c)}
      {true, false}
  """
  @spec difference(Graph.t(), Graph.t()) :: Graph.t()
  def difference(%Graph{} = g1, %Graph{} = g2) do
    same_type!(g1, g2)

    base =
      Enum.reduce(Graph.vertices(g1), Graph.new(type: g1.type), fn v, acc ->
        label = Graph.label(g1, v)
        if label == nil, do: Graph.add_vertex(acc, v), else: Graph.add_vertex(acc, v, label: label)
      end)

    Enum.reduce(Graph.edges(g1), base, fn e, acc ->
      if Graph.has_edge?(g2, e.from, e.to) do
        acc
      else
        add_edge_preserving(acc, e.from, e.to, e)
      end
    end)
  end

  @doc """
  Returns the simple complement of `g`: same vertices (and labels), with an
  edge `(u, v)` (`u != v`) iff `(u, v)` is **not** an edge of `g`.

  ## Examples

      iex> g = Grafi.path_graph(3, type: :undirected)
      iex> c = Grafi.Algo.Ops.complement(g)
      iex> {Grafi.num_edges(c), Grafi.has_edge?(c, 0, 2)}
      {1, true}
  """
  @spec complement(Graph.t()) :: Graph.t()
  def complement(%Graph{} = g) do
    vs = Graph.vertices(g) |> Enum.sort()

    base =
      Enum.reduce(vs, Graph.new(type: g.type), fn v, acc ->
        label = Graph.label(g, v)
        if label == nil, do: Graph.add_vertex(acc, v), else: Graph.add_vertex(acc, v, label: label)
      end)

    if g.type == :directed do
      for u <- vs, v <- vs, u !== v, not Graph.has_edge?(g, u, v), reduce: base do
        acc -> Graph.add_edge(acc, u, v)
      end
    else
      indexed = Enum.with_index(vs)

      for {u, i} <- indexed,
          {v, j} <- indexed,
          i < j,
          not Graph.has_edge?(g, u, v),
          reduce: base do
        acc -> Graph.add_edge(acc, u, v)
      end
    end
  end

  @doc """
  Contracts vertex `v` into vertex `u`, redirecting all edges incident to `v`
  onto `u` and removing `v`.

  ## Options

    * `:self_loops` — whether edges between `u` and `v` (or self-loops on `v`)
      become self-loops on `u` (default `false`).

  Raises `ArgumentError` if `u` or `v` is not in `g`.

  ## Examples

      iex> g = Grafi.new(type: :undirected) |> Grafi.add_edges([{:a, :b}, {:b, :c}])
      iex> c = Grafi.Algo.Ops.contract_vertices(g, :a, :b)
      iex> {Enum.sort(Grafi.vertices(c)), Grafi.has_edge?(c, :a, :c)}
      {[:a, :c], true}
  """
  @spec contract_vertices(Graph.t(), vertex(), vertex(), keyword()) :: Graph.t()
  def contract_vertices(%Graph{} = g, u, v, opts \\ []) do
    opts = Keyword.validate!(opts, self_loops: false)
    self_loops? = opts[:self_loops]

    unless is_boolean(self_loops?) do
      raise ArgumentError, "expected :self_loops to be a boolean, got: #{inspect(self_loops?)}"
    end

    unless Graph.has_vertex?(g, u) and Graph.has_vertex?(g, v) do
      raise ArgumentError, "both vertices #{inspect(u)} and #{inspect(v)} must exist in the graph"
    end

    if u === v do
      g
    else
      base =
        Enum.reduce(Graph.vertices(g), Graph.new(type: g.type), fn x, acc ->
          if x === v do
            acc
          else
            label = Graph.label(g, x)

            if label == nil,
              do: Graph.add_vertex(acc, x),
              else: Graph.add_vertex(acc, x, label: label)
          end
        end)

      Enum.reduce(Graph.edges(g), base, fn e, acc ->
        f = if e.from === v, do: u, else: e.from
        t = if e.to === v, do: u, else: e.to

        if f === t and not self_loops? do
          acc
        else
          add_edge_preserving(acc, f, t, e)
        end
      end)
    end
  end

  @doc """
  Constructs the line graph `L(G)`: each simple edge of `g` becomes a vertex
  `{u, v}` (for undirected graphs `u <= v`), and two edge-vertices are adjacent
  if they share an endpoint (undirected) or if `e1.to == e2.from` (directed).

  ## Examples

      iex> g = Grafi.path_graph(4, type: :undirected)
      iex> lg = Grafi.Algo.Ops.line_graph(g)
      iex> {Grafi.num_vertices(lg), Grafi.num_edges(lg)}
      {3, 2}
  """
  @spec line_graph(Graph.t()) :: Graph.t()
  def line_graph(%Graph{type: :directed} = g) do
    edge_nodes =
      g
      |> Graph.edges()
      |> Enum.map(fn %{from: u, to: v} -> {u, v} end)
      |> Enum.uniq()

    base = Enum.reduce(edge_nodes, Graph.new(type: :directed), &Graph.add_vertex(&2, &1))
    by_from = Enum.group_by(edge_nodes, &elem(&1, 0))

    Enum.reduce(edge_nodes, base, fn {_u, v} = e1, acc ->
      Enum.reduce(Map.get(by_from, v, []), acc, fn e2, g_acc ->
        if e1 !== e2, do: Graph.add_edge(g_acc, e1, e2), else: g_acc
      end)
    end)
  end

  def line_graph(%Graph{type: :undirected} = g) do
    edge_nodes =
      g
      |> Graph.edges()
      |> Enum.map(fn %{from: u, to: v} -> if u <= v, do: {u, v}, else: {v, u} end)
      |> Enum.uniq()

    base = Enum.reduce(edge_nodes, Graph.new(type: :undirected), &Graph.add_vertex(&2, &1))

    incident =
      Enum.reduce(edge_nodes, %{}, fn {u, v} = e, acc ->
        acc = Map.update(acc, u, [e], &[e | &1])
        if u === v, do: acc, else: Map.update(acc, v, [e], &[e | &1])
      end)

    Enum.reduce(incident, base, fn {_v, inc_edges}, acc ->
      indexed = Enum.with_index(inc_edges)

      for {e1, i} <- indexed,
          {e2, j} <- indexed,
          i < j,
          not Graph.has_edge?(acc, e1, e2),
          reduce: acc do
        g_acc -> Graph.add_edge(g_acc, e1, e2)
      end
    end)
  end

  defp add_tagged_graph(base, g, tag) do
    base =
      Enum.reduce(Graph.vertices(g), base, fn v, acc ->
        label = Graph.label(g, v)
        tv = {tag, v}

        if label == nil,
          do: Graph.add_vertex(acc, tv),
          else: Graph.add_vertex(acc, tv, label: label)
      end)

    Enum.reduce(Graph.edges(g), base, fn e, acc ->
      add_edge_preserving(acc, {tag, e.from}, {tag, e.to}, e)
    end)
  end

  defp add_edge_preserving(g, from, to, e) do
    opts = if e.label == nil, do: [weight: e.weight], else: [weight: e.weight, label: e.label]
    Graph.add_edge(g, from, to, opts)
  end

  defp same_type!(%Graph{type: t}, %Graph{type: t}), do: :ok

  defp same_type!(%Graph{type: t1}, %Graph{type: t2}) do
    raise ArgumentError, "cannot combine #{t1} and #{t2} graphs"
  end
end
