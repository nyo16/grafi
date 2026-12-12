defmodule Grafi.Algo.Metrics do
  @moduledoc """
  Cheap graph metrics: triangle counts, clustering coefficients,
  transitivity, density, and the distance-based metrics — eccentricity,
  radius, diameter, center and periphery.

  Triangle-based metrics treat the underlying graph as undirected: an
  edge `(u, v)` is considered present whenever `v` is in the union of
  the in- and out-neighbors of `u`. Density honours the graph's
  declared `:type`.

  Diameter, radius and eccentricity default to unweighted shortest-path
  distances (BFS). Pass `weighted: true` to dispatch to Dijkstra, which
  raises `ArgumentError` on a negative edge weight. For
  disconnected graphs, the diameter and radius default to `:infinity`
  (matching NetworkX). With `connected: :ignore` only finite pairs are
  considered.
  """

  alias Grafi.Algo.Distances
  alias Grafi.Algo.Neighborhood
  alias Grafi.Args
  alias Grafi.Graph
  alias Grafi.NIF

  # ── Triangle counts ──────────────────────────────────────────────────

  @doc """
  Total number of triangles in the graph, treating it as undirected.

  Each triangle (unordered triple) is counted exactly once. Runs in
  O(E^1.5) (see `triangles_per_vertex/1`).

  ## Examples

      iex> g = Grafi.new(type: :undirected)
      ...>     |> Grafi.add_edges([{:a, :b}, {:b, :c}, {:c, :a}])
      iex> Grafi.Algo.Metrics.triangle_count(g)
      1
  """
  @spec triangle_count(Graph.t()) :: non_neg_integer()
  def triangle_count(%Graph{} = g) do
    triangles_per_vertex(g)
    |> Map.values()
    |> Enum.sum()
    |> div(3)
  end

  @doc """
  Returns a map `vertex => number_of_triangles_through_vertex` for the
  whole graph.

  Uses the degree-ordered forward algorithm: vertices are ranked by
  (degree, id), each edge is oriented towards the higher rank, and every
  triangle is found once, from its lowest-ranked corner, by intersecting
  two forward neighbourhoods. Each forward neighbourhood has at most
  `√(2E)` vertices, so the whole pass is O(E^1.5).

  ## Examples

      iex> g = Grafi.new(type: :undirected)
      ...>     |> Grafi.add_edges([{:a, :b}, {:b, :c}, {:c, :a}])
      iex> Grafi.Algo.Metrics.triangles_per_vertex(g)
      %{a: 1, b: 1, c: 1}
  """
  @spec triangles_per_vertex(Graph.t()) :: %{any() => non_neg_integer()}
  def triangles_per_vertex(%Graph{} = g), do: g |> triangle_pass() |> elem(1)

  # One pass shared by the triangle-based metrics. Returns the undirected
  # neighbour sets (self-loops dropped) and the per-vertex triangle counts.
  defp triangle_pass(g) do
    nbrs = Neighborhood.sets(g, self_loops: :drop)

    rank =
      nbrs
      |> Enum.sort_by(fn {v, ns} -> {MapSet.size(ns), v} end)
      |> Enum.with_index(fn {v, _ns}, i -> {v, i} end)
      |> Map.new()

    forward =
      Map.new(nbrs, fn {v, ns} ->
        r = Map.fetch!(rank, v)
        {v, MapSet.filter(ns, &(Map.fetch!(rank, &1) > r))}
      end)

    counts =
      Enum.reduce(forward, Map.new(nbrs, fn {v, _} -> {v, 0} end), fn {v, fv}, acc ->
        Enum.reduce(fv, acc, fn u, acc ->
          common = MapSet.intersection(fv, Map.fetch!(forward, u))

          case MapSet.size(common) do
            0 ->
              acc

            n ->
              acc = acc |> Map.update!(v, &(&1 + n)) |> Map.update!(u, &(&1 + n))
              Enum.reduce(common, acc, fn w, acc -> Map.update!(acc, w, &(&1 + 1)) end)
          end
        end)
      end)

    {nbrs, counts}
  end

  # ── Clustering coefficient ───────────────────────────────────────────

  @doc """
  Local clustering coefficient for `vertex`: the fraction of pairs of
  the vertex's neighbors that are themselves connected. Returns `0.0`
  for vertices with fewer than two neighbors. Raises `ArgumentError` if
  `vertex` is not in the graph.

  ## Examples

      iex> g = Grafi.new(type: :undirected)
      ...>     |> Grafi.add_edges([{:a, :b}, {:b, :c}, {:c, :a}])
      iex> Grafi.Algo.Metrics.clustering_coefficient(g, :a)
      1.0
  """
  @spec clustering_coefficient(Graph.t(), any()) :: float()
  def clustering_coefficient(%Graph{} = g, vertex) do
    ensure_vertex!(g, vertex)
    nbrs = MapSet.new(Neighborhood.neighbors(g, vertex, self_loops: :drop))
    k = MapSet.size(nbrs)

    if k < 2 do
      0.0
    else
      # Each neighbour-neighbour edge is seen from both ends.
      links =
        Enum.reduce(nbrs, 0, fn u, acc ->
          acc +
            Enum.count(Neighborhood.neighbors(g, u, self_loops: :drop), &MapSet.member?(nbrs, &1))
        end)

      links / (k * (k - 1))
    end
  end

  @doc """
  Average local clustering coefficient over all non-isolated vertices
  (vertices with at least two neighbors). Returns `0.0` if no such
  vertex exists.

  ## Examples

      iex> g = Grafi.new(type: :undirected)
      ...>     |> Grafi.add_edges([{:a, :b}, {:b, :c}, {:c, :a}])
      iex> Grafi.Algo.Metrics.clustering_coefficient(g)
      1.0
  """
  @spec clustering_coefficient(Graph.t()) :: float()
  def clustering_coefficient(%Graph{} = g) do
    {nbrs, tri} = triangle_pass(g)

    {sum, count} =
      Enum.reduce(nbrs, {0.0, 0}, fn {v, ns}, {sum, count} ->
        case MapSet.size(ns) do
          k when k >= 2 -> {sum + 2.0 * Map.fetch!(tri, v) / (k * (k - 1)), count + 1}
          _ -> {sum, count}
        end
      end)

    if count == 0, do: 0.0, else: sum / count
  end

  # ── Transitivity ─────────────────────────────────────────────────────

  @doc """
  Global transitivity: `3 × triangles / connected_triples`, where a
  connected triple is an ordered pair of edges sharing a common vertex.
  Returns `0.0` when no connected triple exists.

  ## Examples

      iex> g = Grafi.new(type: :undirected)
      ...>     |> Grafi.add_edges([{:a, :b}, {:b, :c}, {:c, :a}])
      iex> Grafi.Algo.Metrics.transitivity(g)
      1.0
  """
  @spec transitivity(Graph.t()) :: float()
  def transitivity(%Graph{} = g) do
    {nbrs, tri} = triangle_pass(g)

    {triples, corners} =
      Enum.reduce(nbrs, {0, 0}, fn {v, ns}, {triples, corners} ->
        k = MapSet.size(ns)
        {triples + div(k * (k - 1), 2), corners + Map.fetch!(tri, v)}
      end)

    # `corners` counts each triangle once per corner, i.e. 3 × triangles.
    if triples == 0, do: 0.0, else: corners / triples
  end

  # ── Density ──────────────────────────────────────────────────────────

  @doc """
  Edge density. For directed graphs `E / (V · (V - 1))`; for undirected
  graphs `2E / (V · (V - 1))`. Returns `0.0` if `V < 2`.

  ## Examples

      iex> g = Grafi.new(type: :undirected)
      ...>     |> Grafi.add_edges([{:a, :b}, {:b, :c}, {:c, :a}])
      iex> Grafi.Algo.Metrics.density(g)
      1.0
  """
  @spec density(Graph.t()) :: float()
  def density(%Graph{} = g) do
    n = Graph.num_vertices(g)

    if n < 2 do
      0.0
    else
      e = Graph.num_edges(g)
      max = n * (n - 1)
      if g.type == :undirected, do: 2.0 * e / max, else: e * 1.0 / max
    end
  end

  # ── Eccentricity, radius, diameter ──────────────────────────────────

  @doc """
  Eccentricity of `vertex`: the maximum shortest-path distance from
  `vertex` to any reachable vertex. Returns `:infinity` if the graph
  has unreachable vertices and `connected: :strict` is set; otherwise
  the maximum over finite distances. Returns `0` for an isolated
  vertex.

  Raises `ArgumentError` if `vertex` is not in the graph, an option is
  unknown or invalid, or `weighted: true` and an edge weight is negative.

  ## Options
    * `:weighted` — `true` to use Dijkstra (default `false`, BFS)
    * `:connected` — `:strict` to return `:infinity` when some other
      vertex is unreachable, or `:ignore` (default)

  ## Examples

      iex> g = Grafi.new(type: :undirected)
      ...>     |> Grafi.add_edges([{:a, :b}, {:b, :c}])
      iex> Grafi.Algo.Metrics.eccentricity(g, :b)
      1
  """
  @spec eccentricity(Graph.t(), any(), keyword()) :: number() | :infinity
  def eccentricity(%Graph{} = g, vertex, opts \\ []) do
    opts = Keyword.validate!(opts, weighted: false, connected: :ignore)
    {weighted?, strict?} = distance_opts!(g, opts)
    ensure_vertex!(g, vertex)
    vertex_eccentricity(g, vertex, weighted?, strict?)
  end

  defp vertex_eccentricity(g, vertex, weighted?, strict?) do
    dists = Distances.single_source(g, vertex, weighted: weighted?, source: :exclude)

    cond do
      # `dists` excludes the source itself, so a fully-connected graph
      # of size n yields map_size == n - 1.
      strict? and map_size(dists) < Graph.num_vertices(g) - 1 -> :infinity
      map_size(dists) == 0 -> 0
      true -> dists |> Map.values() |> Enum.max()
    end
  end

  @doc """
  Returns `%{vertex => eccentricity}` for every vertex of the graph.

  ## Options — same as `eccentricity/3`.

  ## Examples

      iex> g = Grafi.new(type: :undirected)
      ...>     |> Grafi.add_edges([{:a, :b}, {:b, :c}])
      iex> ecc = Grafi.Algo.Metrics.eccentricities(g)
      iex> {ecc[:a], ecc[:b], ecc[:c]}
      {2, 1, 2}
  """
  @spec eccentricities(Graph.t(), keyword()) :: %{any() => number() | :infinity}
  def eccentricities(%Graph{} = g, opts \\ []) do
    opts = Keyword.validate!(opts, weighted: false, connected: :ignore, engine: :auto)
    all_eccentricities(g, opts)
  end

  @doc """
  Diameter of the graph — maximum eccentricity over all vertices.
  Returns `:infinity` for disconnected graphs by default (matching
  NetworkX). Pass `connected: :ignore` to take the max over the
  finite values only.

  ## Options — same as `eccentricity/3`. Default `:connected` is
  `:strict`.

  ## Examples

      iex> g = Grafi.new(type: :undirected)
      ...>     |> Grafi.add_edges([{:a, :b}, {:b, :c}])
      iex> Grafi.Algo.Metrics.diameter(g)
      2
  """
  @spec diameter(Graph.t(), keyword()) :: number() | :infinity
  def diameter(%Graph{} = g, opts \\ []) do
    opts = Keyword.validate!(opts, weighted: false, connected: :strict, engine: :auto)
    g |> all_eccentricities(opts) |> aggregate_extrema(&Enum.max/1, :infinity)
  end

  @doc """
  Radius of the graph — minimum eccentricity over all vertices.
  Returns `:infinity` for disconnected graphs by default.

  ## Options — same as `diameter/2`.

  ## Examples

      iex> g = Grafi.new(type: :undirected)
      ...>     |> Grafi.add_edges([{:a, :b}, {:b, :c}])
      iex> Grafi.Algo.Metrics.radius(g)
      1
  """
  @spec radius(Graph.t(), keyword()) :: number() | :infinity
  def radius(%Graph{} = g, opts \\ []) do
    opts = Keyword.validate!(opts, weighted: false, connected: :strict, engine: :auto)
    g |> all_eccentricities(opts) |> aggregate_extrema(&Enum.min/1, :infinity)
  end

  @doc """
  Center of the graph — the list of vertices whose eccentricity equals
  the graph radius.

  ## Options — same as `radius/2`.

  ## Examples

      iex> g = Grafi.new(type: :undirected)
      ...>     |> Grafi.add_edges([{:a, :b}, {:b, :c}])
      iex> Grafi.Algo.Metrics.center(g)
      [:b]
  """
  @spec center(Graph.t(), keyword()) :: [any()]
  def center(%Graph{} = g, opts \\ []) do
    opts = Keyword.validate!(opts, weighted: false, connected: :strict, engine: :auto)
    ecc = all_eccentricities(g, opts)
    r = aggregate_extrema(ecc, &Enum.min/1, :infinity)
    for {v, e} <- ecc, e == r, do: v
  end

  @doc """
  Periphery — the list of vertices whose eccentricity equals the
  diameter.

  ## Options — same as `diameter/2`.

  ## Examples

      iex> g = Grafi.new(type: :undirected)
      ...>     |> Grafi.add_edges([{:a, :b}, {:b, :c}])
      iex> Enum.sort(Grafi.Algo.Metrics.periphery(g))
      [:a, :c]
  """
  @spec periphery(Graph.t(), keyword()) :: [any()]
  def periphery(%Graph{} = g, opts \\ []) do
    opts = Keyword.validate!(opts, weighted: false, connected: :strict, engine: :auto)
    ecc = all_eccentricities(g, opts)
    d = aggregate_extrema(ecc, &Enum.max/1, :infinity)
    for {v, e} <- ecc, e == d, do: v
  end

  # ── Internal helpers ─────────────────────────────────────────────────

  defp all_eccentricities(g, opts) do
    Args.engine!(opts)
    {weighted?, strict?} = distance_opts!(g, opts)

    if Graph.num_vertices(g) == 0 do
      %{}
    else
      case NIF.engine(g, opts, engines: [:rust]) do
        {:native, nif} ->
          {_idx, csr} = Graph.to_csr(g)
          NIF.by_vertex(csr, NIF.call!(nif.nif_eccentricities(csr, weighted?, strict?)))

        :elixir ->
          Map.new(Graph.vertices(g), &{&1, vertex_eccentricity(g, &1, weighted?, strict?)})

        {:error, reason} ->
          raise Grafi.NIFError, reason: reason
      end
    end
  end

  # Typed checks for the validated distance options. Weighted distances run
  # Dijkstra from every source, so the weights are checked here, once.
  defp distance_opts!(g, opts) do
    weighted? = Args.boolean!(opts, :weighted, false)

    case Keyword.fetch!(opts, :connected) do
      connected when connected in [:strict, :ignore] ->
        if weighted?, do: Args.non_negative_weights!(g)
        {weighted?, connected == :strict}

      other ->
        raise ArgumentError,
              "expected :connected to be :strict or :ignore, got: #{inspect(other)}"
    end
  end

  defp ensure_vertex!(g, v) do
    if not Graph.has_vertex?(g, v),
      do: raise(ArgumentError, "vertex #{inspect(v)} is not in the graph")
  end

  defp aggregate_extrema(ecc, fun, default) do
    case Map.values(ecc) do
      [] ->
        default

      vals ->
        if Enum.any?(vals, &(&1 == :infinity)),
          do: :infinity,
          else: fun.(vals)
    end
  end

  # ── Network Science Metrics ───────────────────────────────────────────

  @doc """
  Newman (2002) degree assortativity coefficient: Pearson correlation of
  endpoint degrees across all edges (`-1.0..1.0`, or `0.0` when variance is
  zero or the graph has no edges).

  Positive values indicate assortative mixing (hubs connect to hubs); negative
  values indicate disassortative mixing (hubs connect to low-degree leaves,
  e.g. star graphs).

  ## Examples

      iex> star = Enum.reduce(1..5, Grafi.new(type: :undirected), &Grafi.add_edge(&2, 0, &1))
      iex> Float.round(Grafi.Algo.Metrics.degree_assortativity(star), 4)
      -1.0
  """
  @spec degree_assortativity(Graph.t()) :: float()
  def degree_assortativity(%Graph{} = g) do
    pairs =
      case g.type do
        :undirected ->
          Enum.flat_map(Graph.edges(g), fn %{from: u, to: v} ->
            du = Graph.degree(g, u) * 1.0
            dv = Graph.degree(g, v) * 1.0
            [{du, dv}, {dv, du}]
          end)

        :directed ->
          Enum.map(Graph.edges(g), fn %{from: u, to: v} ->
            {Graph.out_degree(g, u) * 1.0, Graph.in_degree(g, v) * 1.0}
          end)
      end

    pearson_pairs(pairs)
  end

  @doc """
  Newman (2003) attribute assortativity coefficient over categorical vertex
  attributes: `r = (Tr(e) - ||e²||) / (1 - ||e²||)` (`-1.0..1.0`, or `0.0` when
  all vertices share one attribute or there are no edges).

  `attr_fn` maps a vertex ID to its category (defaults to `&Grafi.label(g, &1)`).

  ## Examples

      iex> g = Grafi.new(type: :undirected)
      ...>     |> Grafi.add_vertex(:a, label: :red) |> Grafi.add_vertex(:b, label: :red)
      ...>     |> Grafi.add_vertex(:c, label: :blue) |> Grafi.add_vertex(:d, label: :blue)
      ...>     |> Grafi.add_edges([{:a, :b}, {:c, :d}])
      iex> Float.round(Grafi.Algo.Metrics.attribute_assortativity(g), 6)
      1.0
  """
  @spec attribute_assortativity(Graph.t(), (any() -> any()) | nil) :: float()
  def attribute_assortativity(%Graph{} = g, attr_fn \\ nil) do
    getter = attr_fn || (&Graph.label(g, &1))

    unless is_function(getter, 1) do
      raise ArgumentError, "expected attribute function of arity 1 or nil"
    end

    attrs = Map.new(Graph.vertices(g), &{&1, getter.(&1)})

    directed_pairs =
      case g.type do
        :undirected ->
          Enum.flat_map(Graph.edges(g), fn %{from: u, to: v} ->
            au = Map.fetch!(attrs, u)
            av = Map.fetch!(attrs, v)
            [{au, av}, {av, au}]
          end)

        :directed ->
          Enum.map(Graph.edges(g), fn %{from: u, to: v} ->
            {Map.fetch!(attrs, u), Map.fetch!(attrs, v)}
          end)
      end

    total = length(directed_pairs)

    if total == 0 do
      0.0
    else
      inv_m = 1.0 / total
      counts = Enum.frequencies(directed_pairs)

      {tr, a_sum, b_sum} =
        Enum.reduce(counts, {0.0, %{}, %{}}, fn {{x, y}, c}, {t, a_map, b_map} ->
          p = c * inv_m
          t2 = if x === y, do: t + p, else: t
          {t2, Map.update(a_map, x, p, &(&1 + p)), Map.update(b_map, y, p, &(&1 + p))}
        end)

      ab =
        Enum.reduce(a_sum, 0.0, fn {k, ak}, acc ->
          acc + ak * Map.get(b_sum, k, 0.0)
        end)

      denom = 1.0 - ab
      if abs(denom) < 1.0e-12, do: 0.0, else: (tr - ab) / denom
    end
  end

  @doc """
  Reciprocity of `g`: fraction of directed edges `(u, v)` whose reverse
  `(v, u)` also exists in `g` (`0.0..1.0`, or `0.0` when `g` has no loopless
  edges). For undirected graphs with at least one loopless edge, returns `1.0`.

  ## Examples

      iex> g = Grafi.new() |> Grafi.add_edges([{:a, :b}, {:b, :a}, {:b, :c}])
      iex> Float.round(Grafi.Algo.Metrics.reciprocity(g), 4)
      0.6667
  """
  @spec reciprocity(Graph.t()) :: float()
  def reciprocity(%Graph{type: :undirected} = g) do
    has_edge? = Enum.any?(Graph.edges(g), fn %{from: u, to: v} -> u !== v end)
    if has_edge?, do: 1.0, else: 0.0
  end

  def reciprocity(%Graph{type: :directed} = g) do
    edge_set =
      for %{from: u, to: v} <- Graph.edges(g), u !== v, into: MapSet.new(), do: {u, v}

    total = MapSet.size(edge_set)

    if total == 0 do
      0.0
    else
      mutual = Enum.count(edge_set, fn {u, v} -> MapSet.member?(edge_set, {v, u}) end)
      mutual / total
    end
  end

  @doc """
  Average shortest path length over all distinct ordered pairs `(u, v)` in `g`.

  ## Options

    * `:weighted` — use edge weights as path lengths (default `false`; requires
      non-negative weights when `true`).
    * `:connected` — `:strict` (default; returns `{:error, :disconnected}` if
      any ordered pair is unreachable) or `:ignore` (averages over reachable
      distinct pairs only).

  Returns `{:ok, float()}` or `{:error, :too_few_vertices | :disconnected}`.

  ## Examples

      iex> g = Grafi.path_graph(4, type: :undirected)
      iex> {:ok, avg} = Grafi.Algo.Metrics.average_shortest_path_length(g)
      iex> Float.round(avg, 4)
      1.6667
  """
  @spec average_shortest_path_length(Graph.t(), keyword()) ::
          {:ok, float()} | {:error, :too_few_vertices | :disconnected}
  def average_shortest_path_length(%Graph{} = g, opts \\ []) do
    opts = Keyword.validate!(opts, weighted: false, connected: :strict)
    {weighted?, strict?} = distance_opts!(g, opts)
    n = Graph.num_vertices(g)

    if n < 2 do
      {:error, :too_few_vertices}
    else
      accumulate_aspl(g, Graph.vertices(g), n, weighted?, strict?)
    end
  end

  defp accumulate_aspl(g, vs, n, weighted?, strict?) do
    res =
      Enum.reduce_while(vs, {:ok, 0.0, 0}, fn s, {:ok, sum_d, count} ->
        dists = single_source_distances(g, s, weighted?)
        reachable_others = map_size(dists) - 1

        if strict? and reachable_others < n - 1 do
          {:halt, {:error, :disconnected}}
        else
          s_sum = Enum.reduce(dists, 0.0, fn {v, d}, acc -> if v === s, do: acc, else: acc + d end)
          {:cont, {:ok, sum_d + s_sum, count + reachable_others}}
        end
      end)

    case res do
      {:error, _} = err -> err
      {:ok, _sum, 0} -> {:error, :disconnected}
      {:ok, sum, count} -> {:ok, sum / count}
    end
  end

  @doc """
  Global efficiency (Latora & Marchiori, 2001): average inverse shortest path
  length over all distinct ordered pairs, `1 / (V * (V - 1)) * sum_{u != v} 1 / d(u, v)`.

  Works gracefully on disconnected graphs (unreachable pairs contribute `0.0`).
  Delegates to `Grafi.Algo.Centrality.harmonic/2` so it automatically uses the
  Rust NIF when available.

  ## Options

    * `:weighted` — use edge weights (default `false`).
    * `:engine` — `:auto | :nif | :rust | :elixir` (default `:auto`).

  ## Examples

      iex> Grafi.complete_graph(4, type: :undirected) |> Grafi.Algo.Metrics.global_efficiency()
      1.0
  """
  @spec global_efficiency(Graph.t(), keyword()) :: float()
  def global_efficiency(%Graph{} = g, opts \\ []) do
    opts = Keyword.validate!(opts, weighted: false, engine: :auto)
    n = Graph.num_vertices(g)

    if n < 2 do
      0.0
    else
      harm = Grafi.Algo.Centrality.harmonic(g, opts)
      total = Enum.reduce(harm, 0.0, fn {_v, h}, acc -> acc + h end)
      total / (n * (n - 1))
    end
  end

  @doc """
  Rich-club coefficient `phi(k)` for every degree `k` in `0..(max_deg - 1)`
  where at least two vertices have degree strictly greater than `k`:

      phi(k) = 2 * E_{>k} / (N_{>k} * (N_{>k} - 1))

  Operates on the underlying simple loopless undirected graph. Returns
  `%{k => float()}`.

  ## Examples

      iex> k4 = Grafi.complete_graph(4, type: :undirected)
      iex> Grafi.Algo.Metrics.rich_club_coefficient(k4)
      %{0 => 1.0, 1 => 1.0, 2 => 1.0}
  """
  @spec rich_club_coefficient(Graph.t()) :: %{non_neg_integer() => float()}
  def rich_club_coefficient(%Graph{} = g) do
    vs = Graph.vertices(g)

    simple_edges =
      for %{from: u, to: v} <- Graph.edges(g), u !== v, into: MapSet.new() do
        if u <= v, do: {u, v}, else: {v, u}
      end

    deg =
      Enum.reduce(simple_edges, Map.new(vs, &{&1, 0}), fn {u, v}, acc ->
        acc |> Map.update!(u, &(&1 + 1)) |> Map.update!(v, &(&1 + 1))
      end)

    max_deg = deg |> Map.values() |> Enum.max(fn -> 0 end)

    if max_deg == 0 do
      %{}
    else
      for k <- 0..(max_deg - 1),
          rich_vs = for({v, d} <- deg, d > k, into: MapSet.new(), do: v),
          n_k = MapSet.size(rich_vs),
          n_k >= 2,
          into: %{} do
        e_k =
          Enum.count(simple_edges, fn {u, v} ->
            MapSet.member?(rich_vs, u) and MapSet.member?(rich_vs, v)
          end)

        {k, 2.0 * e_k / (n_k * (n_k - 1))}
      end
    end
  end

  defp single_source_distances(g, s, true), do: Grafi.Algo.ShortestPath.dijkstra_all(g, s)

  defp single_source_distances(g, s, false) do
    bfs_dists(:queue.in({s, 0}, :queue.new()), %{s => 0}, g)
  end

  defp bfs_dists(q, dists, g) do
    case :queue.out(q) do
      {:empty, _} ->
        dists

      {{:value, {u, d}}, rest} ->
        {q2, dists2} =
          Enum.reduce(Graph.out_neighbors(g, u), {rest, dists}, fn v, {qq, dd} ->
            if Map.has_key?(dd, v) do
              {qq, dd}
            else
              {:queue.in({v, d + 1}, qq), Map.put(dd, v, d + 1)}
            end
          end)

        bfs_dists(q2, dists2, g)
    end
  end

  defp pearson_pairs([]), do: 0.0

  defp pearson_pairs(pairs) do
    m = length(pairs)
    {sx, sy} = Enum.reduce(pairs, {0.0, 0.0}, fn {x, y}, {ax, ay} -> {ax + x, ay + y} end)
    mx = sx / m
    my = sy / m

    {cov, vx, vy} =
      Enum.reduce(pairs, {0.0, 0.0, 0.0}, fn {x, y}, {c, x2, y2} ->
        dx = x - mx
        dy = y - my
        {c + dx * dy, x2 + dx * dx, y2 + dy * dy}
      end)

    denom = :math.sqrt(vx * vy)
    if denom < 1.0e-12, do: 0.0, else: cov / denom
  end
end
