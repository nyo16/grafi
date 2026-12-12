defmodule Grafi.Algo.LinkPrediction do
  @moduledoc """
  Local-similarity link-prediction scores: Jaccard, Adamic-Adar,
  resource allocation, and preferential attachment.

  Each scorer takes a graph and an optional list of candidate vertex
  pairs `[{u, v}, ...]`. With `candidates = nil` (the default), all
  unordered pairs of distinct non-adjacent vertices are scored — this
  is `O(V²)`. Pass an explicit candidate list when the graph is large.

  All scorers operate on an *undirected view* of the graph: the
  neighborhood `N(v)` is taken via `Graph.neighbors/2`, which unions
  in- and out-neighbors. The returned map is keyed by `{u, v}` in the
  same order the pair was supplied; for default-generated candidates
  the canonical order matches `Enum.sort([u, v])`.

  Every scorer raises `ArgumentError` if a candidate pair names a vertex
  that is not in the graph.
  """

  alias Grafi.Algo.Neighborhood
  alias Grafi.Args
  alias Grafi.Graph

  @type pair :: {any(), any()}
  @type scores :: %{pair() => float()}

  # ── Jaccard ───────────────────────────────────────────────────────────

  @doc """
  Jaccard coefficient: `|N(u) ∩ N(v)| / |N(u) ∪ N(v)|`. Returns `0.0`
  for pairs with no neighbors on either side. Scores live in `[0, 1]`.

  See the module doc for how default candidates are generated.
  """
  @spec jaccard(Graph.t(), [pair()] | nil) :: scores()
  def jaccard(%Graph{} = g, candidates \\ nil) do
    score_pairs(g, candidates, :endpoints, fn n_u, n_v, _sets ->
      union = MapSet.union(n_u, n_v) |> MapSet.size()

      if union == 0,
        do: 0.0,
        else: MapSet.intersection(n_u, n_v) |> MapSet.size() |> Kernel./(union)
    end)
  end

  # ── Adamic-Adar ───────────────────────────────────────────────────────

  @doc """
  Adamic-Adar index:
  `Σ_{z ∈ N(u) ∩ N(v)} 1 / log(degree(z))`.

  Common neighbors with degree `≤ 1` are skipped (the logarithm is
  zero or undefined there). Returns `0.0` when no common neighbor
  qualifies.
  """
  @spec adamic_adar(Graph.t(), [pair()] | nil) :: scores()
  def adamic_adar(%Graph{} = g, candidates \\ nil) do
    score_pairs(g, candidates, :with_neighbors, fn n_u, n_v, sets ->
      MapSet.intersection(n_u, n_v)
      |> Enum.reduce(0.0, fn z, acc ->
        d = degree(sets, z)
        if d > 1, do: acc + 1.0 / :math.log(d), else: acc
      end)
    end)
  end

  # ── Resource allocation ──────────────────────────────────────────────

  @doc """
  Resource-allocation index:
  `Σ_{z ∈ N(u) ∩ N(v)} 1 / degree(z)`.

  Common neighbors with degree `0` are skipped (shouldn't happen for
  genuine common neighbors, but defended for safety).
  """
  @spec resource_allocation(Graph.t(), [pair()] | nil) :: scores()
  def resource_allocation(%Graph{} = g, candidates \\ nil) do
    score_pairs(g, candidates, :with_neighbors, fn n_u, n_v, sets ->
      MapSet.intersection(n_u, n_v)
      |> Enum.reduce(0.0, fn z, acc ->
        d = degree(sets, z)
        if d > 0, do: acc + 1.0 / d, else: acc
      end)
    end)
  end

  # ── Preferential attachment ──────────────────────────────────────────

  @doc """
  Preferential-attachment score: `degree(u) × degree(v)` (using the
  undirected neighborhood-size as the degree).
  """
  @spec preferential_attachment(Graph.t(), [pair()] | nil) :: scores()
  def preferential_attachment(%Graph{} = g, candidates \\ nil) do
    score_pairs(g, candidates, :endpoints, fn n_u, n_v, _sets ->
      MapSet.size(n_u) * MapSet.size(n_v) * 1.0
    end)
  end

  # ── Cosine similarity ────────────────────────────────────────────────

  @doc """
  Cosine similarity between undirected neighborhood vectors:
  `(Σ_{w ∈ N(u) ∩ N(v)} w_u(w) · w_v(w)) / (‖u‖₂ · ‖v‖₂)`.

  With `weighted: true` (the default), edge weights between parallel edges
  (and opposite directions on directed graphs) are summed; with
  `weighted: false`, every distinct neighbor contributes `1.0`. Self-loops
  are ignored. Returns `0.0` if either vertex has zero norm.

  ## Options
    * `:weighted` — use edge weights (default `true`). Raises `ArgumentError`
      if `true` and any edge weight is negative.

  ## Examples

      iex> g = Grafi.new(type: :undirected) |> Grafi.add_edges([
      ...>   {:alice, :book1, weight: 5.0}, {:alice, :book2, weight: 3.0},
      ...>   {:bob, :book1, weight: 5.0}, {:bob, :book2, weight: 3.0}
      ...> ])
      iex> scores = Grafi.Algo.LinkPrediction.cosine_similarity(g, [{:alice, :bob}])
      iex> Float.round(scores[{:alice, :bob}], 6)
      1.0
  """
  @spec cosine_similarity(Graph.t(), [pair()] | nil, keyword()) :: scores()
  def cosine_similarity(%Graph{} = g, candidates \\ nil, opts \\ []) do
    opts = Keyword.validate!(opts, weighted: true)
    weighted? = Args.boolean!(opts, :weighted, true)
    if weighted?, do: Args.non_negative_weights!(g)

    {pairs, vecs} =
      case candidates do
        nil ->
          all_vecs = Map.new(Graph.vertices(g), &{&1, neighbor_vector(g, &1, weighted?)})
          sets = Map.new(all_vecs, fn {v, vec} -> {v, MapSet.new(Map.keys(vec))} end)
          {default_candidates(sets), all_vecs}

        list when is_list(list) ->
          endpoints = Enum.flat_map(list, fn {u, v} -> [u, v] end)
          ensure_vertices!(g, endpoints)
          vs = Enum.uniq(endpoints)
          {list, Map.new(vs, &{&1, neighbor_vector(g, &1, weighted?)})}
      end

    norms = Map.new(vecs, fn {v, vec} -> {v, l2_norm(vec)} end)

    Map.new(pairs, fn {u, v} ->
      nu = Map.fetch!(norms, u)
      nv = Map.fetch!(norms, v)

      score =
        if nu == 0.0 or nv == 0.0 do
          0.0
        else
          dot_product(Map.fetch!(vecs, u), Map.fetch!(vecs, v)) / (nu * nv)
        end

      {{u, v}, score}
    end)
  end

  @doc """
  Cosine distance between undirected neighborhood vectors:
  `1.0 - cosine_similarity(u, v)`, in `[0.0, 1.0]` for non-negative edge
  weights.

  A distance of `0.0` means identical neighborhood weight directions; `1.0`
  means orthogonal neighborhoods (no shared neighbors) or a zero-degree
  vertex. Accepts the same `candidates` and `:weighted` option as
  `cosine_similarity/3`.

  ## Options
    * `:weighted` — use edge weights (default `true`). Raises `ArgumentError`
      if `true` and any edge weight is negative.

  ## Examples

      iex> g = Grafi.new(type: :undirected) |> Grafi.add_edges([
      ...>   {:alice, :book1, weight: 5.0}, {:alice, :book2, weight: 3.0},
      ...>   {:bob, :book1, weight: 5.0}, {:bob, :book2, weight: 3.0}
      ...> ])
      iex> dists = Grafi.Algo.LinkPrediction.cosine_distance(g, [{:alice, :bob}])
      iex> Float.round(dists[{:alice, :bob}], 6)
      0.0
  """
  @spec cosine_distance(Graph.t(), [pair()] | nil, keyword()) :: scores()
  def cosine_distance(%Graph{} = g, candidates \\ nil, opts \\ []) do
    g
    |> cosine_similarity(candidates, opts)
    |> Map.new(fn {pair, sim} -> {pair, max(0.0, 1.0 - sim)} end)
  end

  # ── 2-hop top-k similarity (recommendations) ─────────────────────────

  @doc """
  Finds up to `k` vertices most similar to `vertex` by scanning only its
  2-hop neighborhood (vertices sharing at least one neighbor with `vertex`),
  avoiding the `O(V²)` cost of scoring all pairs.

  Ideal for user–user or item–item collaborative filtering on bipartite
  interaction graphs and link recommendation on large sparse graphs.

  Returns `[{other_vertex, score}]` with strictly positive scores, sorted by
  score descending (ties broken by vertex term order).

  ## Options
    * `:metric` — `:cosine` (default), `:jaccard`, `:adamic_adar`, or
      `:resource_allocation`.
    * `:weighted` — use edge weights when `metric: :cosine` (default `true`).
    * `:exclude_neighbors` — skip direct 1-hop neighbors of `vertex`
      (default `true`). Set to `false` to include direct neighbors (e.g.
      finding similar items in a co-purchase graph).

  ## Examples

      iex> g = Grafi.new(type: :undirected) |> Grafi.add_edges([
      ...>   {:alice, :elixir, weight: 5.0}, {:alice, :rust, weight: 4.0},
      ...>   {:bob, :elixir, weight: 5.0}, {:bob, :rust, weight: 4.0},
      ...>   {:carol, :elixir, weight: 1.0}, {:carol, :python, weight: 5.0}
      ...> ])
      iex> [{top, score} | _] = Grafi.Algo.LinkPrediction.top_k_similar(g, :alice, 2)
      iex> {top, Float.round(score, 4)}
      {:bob, 1.0}
  """
  @spec top_k_similar(Graph.t(), any(), non_neg_integer(), keyword()) :: [{any(), float()}]
  def top_k_similar(%Graph{} = g, vertex, k, opts \\ [])
      when is_integer(k) and k >= 0 do
    opts = Keyword.validate!(opts, metric: :cosine, weighted: true, exclude_neighbors: true)
    metric = similarity_metric!(opts)
    weighted? = Args.boolean!(opts, :weighted, true)
    exclude_nbrs? = Args.boolean!(opts, :exclude_neighbors, true)

    unless Graph.has_vertex?(g, vertex) do
      raise ArgumentError, "vertex #{inspect(vertex)} is not in the graph"
    end

    if metric == :cosine and weighted?, do: Args.non_negative_weights!(g)

    if k == 0 do
      []
    else
      compute_top_k_similar(g, vertex, k, metric, weighted?, exclude_nbrs?)
    end
  end

  @doc """
  Finds up to `k` nearest vertices to `vertex` by **cosine distance**
  (`1.0 - cosine_similarity`, ascending), scanning only the 2-hop
  neighborhood (`distance < 1.0`).

  Returns `[{other_vertex, distance}]` sorted by distance ascending (ties
  broken by vertex term order).

  ## Options
    * `:weighted` — use edge weights (default `true`).
    * `:exclude_neighbors` — skip direct 1-hop neighbors of `vertex`
      (default `true`). Set to `false` to include direct neighbors.

  ## Examples

      iex> g = Grafi.new(type: :undirected) |> Grafi.add_edges([
      ...>   {:alice, :elixir, weight: 5.0}, {:alice, :rust, weight: 4.0},
      ...>   {:bob, :elixir, weight: 5.0}, {:bob, :rust, weight: 4.0},
      ...>   {:carol, :elixir, weight: 1.0}, {:carol, :python, weight: 5.0}
      ...> ])
      iex> [{nearest, dist} | _] = Grafi.Algo.LinkPrediction.top_k_nearest(g, :alice, 2)
      iex> {nearest, Float.round(dist, 4)}
      {:bob, 0.0}
  """
  @spec top_k_nearest(Graph.t(), any(), non_neg_integer(), keyword()) :: [{any(), float()}]
  def top_k_nearest(%Graph{} = g, vertex, k, opts \\ []) when is_integer(k) and k >= 0 do
    opts = Keyword.validate!(opts, weighted: true, exclude_neighbors: true)

    g
    |> top_k_similar(vertex, k,
      metric: :cosine,
      weighted: Keyword.fetch!(opts, :weighted),
      exclude_neighbors: Keyword.fetch!(opts, :exclude_neighbors)
    )
    |> Enum.map(fn {v, sim} -> {v, max(0.0, 1.0 - sim)} end)
  end

  defp similarity_metric!(opts) do
    case Keyword.fetch!(opts, :metric) do
      m when m in [:cosine, :jaccard, :adamic_adar, :resource_allocation] ->
        m

      other ->
        raise ArgumentError,
              "expected :metric to be :cosine, :jaccard, :adamic_adar or :resource_allocation, " <>
                "got: #{inspect(other)}"
    end
  end

  defp compute_top_k_similar(g, vertex, k, :cosine, weighted?, exclude_nbrs?) do
    u_vec = neighbor_vector(g, vertex, weighted?)
    u_norm = l2_norm(u_vec)

    if u_norm == 0.0 do
      []
    else
      dots =
        Enum.reduce(u_vec, %{}, fn {w, wu}, acc ->
          w_vec = neighbor_vector(g, w, weighted?)

          Enum.reduce(w_vec, acc, fn {v, wv}, acc2 ->
            if skip_candidate?(v, vertex, u_vec, exclude_nbrs?) do
              acc2
            else
              Map.update(acc2, v, wu * wv, &(&1 + wu * wv))
            end
          end)
        end)

      dots
      |> Enum.reduce([], fn {v, dot}, acc ->
        v_norm = g |> neighbor_vector(v, weighted?) |> l2_norm()

        if dot > 0.0 and v_norm > 0.0 do
          [{v, dot / (u_norm * v_norm)} | acc]
        else
          acc
        end
      end)
      |> take_top_k(k)
    end
  end

  defp compute_top_k_similar(g, vertex, k, :jaccard, _weighted?, exclude_nbrs?) do
    u_nbrs = Neighborhood.neighbors(g, vertex, self_loops: :drop)
    u_set = MapSet.new(u_nbrs)
    u_deg = MapSet.size(u_set)

    if u_deg == 0 do
      []
    else
      inter_counts =
        Enum.reduce(u_nbrs, %{}, fn w, acc ->
          w_nbrs = Neighborhood.neighbors(g, w, self_loops: :drop)

          Enum.reduce(w_nbrs, acc, fn v, acc2 ->
            if skip_candidate_set?(v, vertex, u_set, exclude_nbrs?) do
              acc2
            else
              Map.update(acc2, v, 1, &(&1 + 1))
            end
          end)
        end)

      inter_counts
      |> Enum.map(fn {v, inter} ->
        v_deg = g |> Neighborhood.neighbors(v, self_loops: :drop) |> length()
        {v, inter / (u_deg + v_deg - inter)}
      end)
      |> take_top_k(k)
    end
  end

  defp compute_top_k_similar(g, vertex, k, metric, _weighted?, exclude_nbrs?)
       when metric in [:adamic_adar, :resource_allocation] do
    u_nbrs = Neighborhood.neighbors(g, vertex, self_loops: :drop)
    u_set = MapSet.new(u_nbrs)

    scores =
      Enum.reduce(u_nbrs, %{}, fn w, acc ->
        w_nbrs = Neighborhood.neighbors(g, w, self_loops: :drop)
        dw = length(w_nbrs)
        contrib = shared_neighbor_contrib(metric, dw)

        if contrib > 0.0 do
          Enum.reduce(w_nbrs, acc, fn v, acc2 ->
            if skip_candidate_set?(v, vertex, u_set, exclude_nbrs?) do
              acc2
            else
              Map.update(acc2, v, contrib, &(&1 + contrib))
            end
          end)
        else
          acc
        end
      end)

    scores |> Enum.to_list() |> take_top_k(k)
  end

  defp shared_neighbor_contrib(:adamic_adar, dw) when dw > 1, do: 1.0 / :math.log(dw)
  defp shared_neighbor_contrib(:adamic_adar, _dw), do: 0.0
  defp shared_neighbor_contrib(:resource_allocation, dw) when dw > 0, do: 1.0 / dw
  defp shared_neighbor_contrib(:resource_allocation, _dw), do: 0.0

  defp skip_candidate?(v, vertex, u_vec, exclude_nbrs?) do
    v === vertex or (exclude_nbrs? and Map.has_key?(u_vec, v))
  end

  defp skip_candidate_set?(v, vertex, u_set, exclude_nbrs?) do
    v === vertex or (exclude_nbrs? and MapSet.member?(u_set, v))
  end

  defp take_top_k(list, k) do
    list
    |> Enum.sort_by(fn {v, score} -> {-score, v} end)
    |> Enum.take(k)
  end

  # ── Top-k convenience ─────────────────────────────────────────────────

  @doc """
  Returns the top-`k` highest-scoring pairs from a `%{{u, v} => score}`
  map, sorted descending by score. Ties broken by the natural ordering
  of the pair tuples.
  """
  @spec top_k(scores(), non_neg_integer()) :: [{pair(), float()}]
  def top_k(scores, k) when is_map(scores) and is_integer(k) and k >= 0 do
    scores
    |> Enum.sort_by(fn {pair, score} -> {-score, pair} end)
    |> Enum.take(k)
  end

  # ── Internals ─────────────────────────────────────────────────────────

  # Neighbour sets (self-loops dropped) are built once per call, so each
  # pair costs one set operation instead of two neighbourhood rebuilds plus
  # one per common neighbour. Without candidates every vertex is scored, so
  # every set is built; with candidates only the endpoints' sets are, plus
  # their neighbours' when the score needs common-neighbour degrees
  # (`:with_neighbors`).
  defp score_pairs(g, nil, _scope, score_fun) do
    sets = Neighborhood.sets(g, self_loops: :drop)
    score_with(sets, default_candidates(sets), score_fun)
  end

  defp score_pairs(g, candidates, scope, score_fun) do
    endpoints = Enum.flat_map(candidates, fn {u, v} -> [u, v] end)
    ensure_vertices!(g, endpoints)

    sets = add_sets(%{}, g, endpoints)

    sets =
      case scope do
        :endpoints -> sets
        :with_neighbors -> add_sets(sets, g, Enum.flat_map(sets, fn {_v, ns} -> ns end))
      end

    score_with(sets, candidates, score_fun)
  end

  defp score_with(sets, pairs, score_fun) do
    Map.new(pairs, fn {u, v} ->
      {{u, v}, score_fun.(neighbors(sets, u), neighbors(sets, v), sets)}
    end)
  end

  defp add_sets(sets, g, vertices) do
    Enum.reduce(vertices, sets, fn v, acc ->
      if Map.has_key?(acc, v),
        do: acc,
        else: Map.put(acc, v, MapSet.new(Neighborhood.neighbors(g, v, self_loops: :drop)))
    end)
  end

  # Unordered pairs by position in the sorted vertex list, not by `<`,
  # which would drop a pair of distinct but equal-comparing ids (`1`, `1.0`).
  defp default_candidates(sets) do
    indexed = sets |> Map.keys() |> Enum.sort() |> Enum.with_index()

    for {u, i} <- indexed,
        n_u = Map.fetch!(sets, u),
        {v, j} <- indexed,
        i < j,
        not MapSet.member?(n_u, v),
        do: {u, v}
  end

  defp ensure_vertices!(g, vertices) do
    case Enum.reject(vertices, &Graph.has_vertex?(g, &1)) do
      [] -> :ok
      [v | _] -> raise ArgumentError, "vertex #{inspect(v)} is not in the graph"
    end
  end

  # Undirected neighbor weight map `%{nbr => weight}` (self-loops dropped).
  defp neighbor_vector(g, u, false) do
    g
    |> Neighborhood.neighbors(u, self_loops: :drop)
    |> Map.new(&{&1, 1.0})
  end

  defp neighbor_vector(%Graph{type: :undirected, out_edges: out}, u, true) do
    out
    |> Map.get(u, %{})
    |> Enum.reduce(%{}, fn {v, edges}, acc ->
      if v === u or edges == [] do
        acc
      else
        w = Enum.reduce(edges, 0.0, &(&1.weight + &2))
        if w > 0.0, do: Map.put(acc, v, w), else: acc
      end
    end)
  end

  defp neighbor_vector(%Graph{type: :directed, out_edges: out, in_edges: incoming}, u, true) do
    acc =
      out
      |> Map.get(u, %{})
      |> Enum.reduce(%{}, fn {v, edges}, m ->
        if v === u or edges == [] do
          m
        else
          w = Enum.reduce(edges, 0.0, &(&1.weight + &2))
          if w > 0.0, do: Map.put(m, v, w), else: m
        end
      end)

    incoming
    |> Map.get(u, %{})
    |> Enum.reduce(acc, fn {v, edges}, m ->
      if v === u or edges == [] do
        m
      else
        w = Enum.reduce(edges, 0.0, &(&1.weight + &2))
        if w > 0.0, do: Map.update(m, v, w, &(&1 + w)), else: m
      end
    end)
  end

  defp l2_norm(vec) do
    vec
    |> Map.values()
    |> Enum.reduce(0.0, fn w, acc -> acc + w * w end)
    |> :math.sqrt()
  end

  defp dot_product(a, b) when map_size(a) > map_size(b), do: dot_product(b, a)

  defp dot_product(small, large) do
    Enum.reduce(small, 0.0, fn {k, wa}, acc ->
      case Map.fetch(large, k) do
        {:ok, wb} -> acc + wa * wb
        :error -> acc
      end
    end)
  end

  defp neighbors(sets, v), do: Map.get(sets, v, MapSet.new())

  defp degree(sets, v), do: sets |> neighbors(v) |> MapSet.size()
end
