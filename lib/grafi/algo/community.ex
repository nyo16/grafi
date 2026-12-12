defmodule Grafi.Algo.Community do
  @moduledoc """
  Community detection algorithms.

  ## Function map

    * `louvain/2`               — **native engine** (Rust or igraph)
    * `leiden/2`                — **native engine** (Rust or igraph)
    * `label_propagation/2`     — **native engine** (Rust or igraph)
    * `slpa/2`                  — overlapping communities (Rust NIF or pure Elixir)
    * `label_propagation_simple/2` — **pure Elixir**, always available; less
      accurate but useful for small graphs or when no native engine is loaded.
    * `modularity/2`            — Newman–Girvan modularity score of a partition
    * `conductance/2`           — cut-to-volume conductance of a cluster

  NIF-backed functions accept `engine: :auto | :nif | :rust | :igraph | :elixir` (see
  `Grafi.NIF`) and return `{:ok, result}` on success, or `{:error, reason}`:

    * `:nif_not_available` — no native engine is loaded or NIF dispatch is
      disabled, or `engine: :elixir` was requested (there is no Elixir
      implementation)
    * `:directed_unsupported` — Louvain and Leiden need an undirected graph
    * `:negative_weight` — an edge weight is negative
    * `{:igraph, message}` — an unexpected igraph failure

  The Rust engine is deterministic (fixed seed) and ships precompiled by
  default; the pure-Elixir fallback returns the result map directly.
  """

  alias Grafi.Algo.Neighborhood
  alias Grafi.Args
  alias Grafi.Graph
  alias Grafi.NIF

  @type community_result :: %{
          membership: %{any() => non_neg_integer()},
          modularity: float(),
          n_communities: non_neg_integer(),
          communities: %{non_neg_integer() => [any()]}
        }

  @type overlapping_result :: %{
          memberships: %{any() => [non_neg_integer()]},
          communities: %{non_neg_integer() => [any()]},
          n_communities: non_neg_integer(),
          overlapping_vertices: [any()]
        }

  @type error :: {:error, atom() | {:igraph, String.t()}}

  @doc """
  Louvain method (multi-level modularity optimization).
  Fast, widely used. Undirected graphs only.

  ## Options
    - `:engine` — `:auto | :nif | :rust | :igraph | :elixir`, see `Grafi.NIF`
  """
  @spec louvain(Graph.t(), keyword()) :: {:ok, community_result()} | error()
  def louvain(%Graph{} = g, opts \\ []) do
    opts = Keyword.validate!(opts, engine: :auto)
    Args.engine!(opts)
    run(g, opts, & &1.nif_louvain(&2))
  end

  @doc """
  Leiden algorithm — improved Louvain with guaranteed connected communities.
  Undirected graphs only.

  ## Options
    - `:objective` — `:modularity` (default) or `:cpm` (Constant Potts
      Model). With `:modularity` the partition optimises the same quality
      function as Louvain.
    - `:resolution` — positive resolution parameter (default `1.0`; integers
      are accepted). Higher values produce more, smaller communities.
    - `:engine` — `:auto | :nif | :rust | :igraph | :elixir`, see `Grafi.NIF`

  The returned `:modularity` is the partition's modularity at resolution 1,
  whatever the objective, so it is comparable to `louvain/2`'s.

  Raises `ArgumentError` for a non-positive `:resolution`, an unknown
  `:objective` or an unknown option.
  """
  @spec leiden(Graph.t(), keyword()) :: {:ok, community_result()} | error()
  def leiden(%Graph{} = g, opts \\ []) do
    opts = Keyword.validate!(opts, objective: :modularity, resolution: 1.0, engine: :auto)
    Args.engine!(opts)
    resolution = Args.float!(opts, :resolution, 1.0, &(&1 > 0), "a positive number")

    objective =
      case Keyword.fetch!(opts, :objective) do
        obj when obj in [:modularity, :cpm] ->
          obj

        other ->
          raise ArgumentError,
                "expected :objective to be :modularity or :cpm, got: #{inspect(other)}"
      end

    run(g, opts, & &1.nif_leiden(&2, resolution, objective))
  end

  @doc """
  Label propagation — near-linear time. Very fast on large graphs; deterministic
  on the Rust engine, non-deterministic on igraph.

  ## Options
    - `:engine` — `:auto | :nif | :rust | :igraph | :elixir`, see `Grafi.NIF`
  """
  @spec label_propagation(Graph.t(), keyword()) :: {:ok, community_result()} | error()
  def label_propagation(%Graph{} = g, opts \\ []) do
    opts = Keyword.validate!(opts, engine: :auto)
    Args.engine!(opts)
    run(g, opts, & &1.nif_label_propagation(&2))
  end

  # ── Pure Elixir: simple label propagation fallback ────────────────────

  @doc """
  Simple label propagation in pure Elixir. Less accurate than the
  native version but works without a NIF.

  Every vertex starts in its own community. Each sweep visits the
  vertices in random order and moves each one to the label most common
  among its neighbours, keeping its current label when that is tied for
  most common. Propagation stops after the first sweep that changes no
  label, or after `:max_iter` sweeps.

  ## Options
    - `:max_iter` — maximum number of sweeps (positive integer), default `100`
  """
  @spec label_propagation_simple(Graph.t(), keyword()) :: community_result()
  def label_propagation_simple(%Graph{} = g, opts \\ []) do
    opts = Keyword.validate!(opts, max_iter: 100)
    max_iter = Args.pos_integer!(opts, :max_iter, 100)
    vs = Graph.vertices(g)

    # Isolated vertices never change label, so they are left out of sweeps.
    adjacency =
      for v <- vs, ns = Neighborhood.neighbors(g, v, self_loops: :keep), ns != [], do: {v, ns}

    labels = propagate(adjacency, vs |> Enum.with_index() |> Map.new(), max_iter)

    communities = Enum.group_by(vs, &labels[&1])
    n = map_size(communities)

    %{
      membership: labels,
      modularity: 0.0,
      n_communities: n,
      communities: communities
    }
  end

  defp propagate(_adjacency, labels, 0), do: labels

  defp propagate(adjacency, labels, sweeps_left) do
    {labels, changed?} =
      adjacency
      |> Enum.shuffle()
      |> Enum.reduce({labels, false}, fn {v, ns}, {labels, changed?} ->
        freqs = Enum.frequencies_by(ns, &Map.fetch!(labels, &1))
        {best, count} = Enum.max_by(freqs, &elem(&1, 1))

        if Map.get(freqs, Map.fetch!(labels, v)) == count,
          do: {labels, changed?},
          else: {Map.put(labels, v, best), true}
      end)

    if changed?, do: propagate(adjacency, labels, sweeps_left - 1), else: labels
  end

  # ── Overlapping communities: SLPA ────────────────────────────────────

  @default_slpa_seed 0x6772_6166_695F_7273

  @doc """
  Overlapping community detection via **SLPA** (Speaker-Listener Label
  Propagation Algorithm).

  Unlike `louvain/2` and `leiden/2`, which assign every vertex to a single
  community, SLPA allows bridge vertices to belong to **multiple**
  communities simultaneously. Operates on the undirected view of the graph
  (edge direction is ignored; non-negative edge weights scale speaker votes).

  Returns `{:ok, result}` where `result` has:

    * `:memberships` — `%{vertex => [community_id, ...]}` (sorted list, at
      least one community per vertex)
    * `:communities` — `%{community_id => [vertex, ...]}`
    * `:n_communities` — number of distinct communities
    * `:overlapping_vertices` — vertices belonging to two or more communities

  Returns `{:error, :negative_weight}` if any edge weight is negative, or
  `{:error, :nif_not_available}` if an unsupported engine (e.g. `:igraph`)
  is explicitly requested.

  ## Options
    * `:iterations` — number of propagation rounds (positive integer), default `20`
    * `:threshold` — minimum label frequency in `(0, 1]` to keep a community,
      default `0.1` (lower values yield more overlap; `0.5` yields mostly disjoint)
    * `:seed` — non-negative integer PRNG seed for reproducibility
    * `:engine` — `:auto | :nif | :rust | :igraph | :elixir`, see `Grafi.NIF`
      (Rust NIF above `:nif_threshold`, or pure Elixir)

  ## Examples

      iex> g = Grafi.new(type: :undirected) |> Grafi.add_edges([
      ...>   {:a, :b}, {:b, :c}, {:c, :a},
      ...>   {:c, :d}, {:d, :e}, {:e, :c}
      ...> ])
      iex> {:ok, %{memberships: m, n_communities: k}} = Grafi.Algo.Community.slpa(g)
      iex> map_size(m) == 5 and k >= 1
      true
  """
  @spec slpa(Graph.t(), keyword()) :: {:ok, overlapping_result()} | error()
  def slpa(%Graph{} = g, opts \\ []) do
    opts =
      Keyword.validate!(opts,
        iterations: 20,
        threshold: 0.1,
        seed: @default_slpa_seed,
        engine: :auto
      )

    Args.engine!(opts)
    iterations = Args.pos_integer!(opts, :iterations, 20)

    threshold =
      Args.float!(
        opts,
        :threshold,
        0.1,
        &(&1 > 0.0 and &1 <= 1.0),
        "a number in (0, 1]"
      )

    seed = slpa_seed!(opts)

    if Args.negative_weight?(g) do
      {:error, :negative_weight}
    else
      case NIF.engine(g, opts, engines: [:rust]) do
        {:native, nif} ->
          slpa_native(nif, g, iterations, threshold, seed)

        :elixir ->
          {:ok, slpa_elixir(g, iterations, threshold, seed)}

        {:error, _} = error ->
          error
      end
    end
  end

  defp slpa_seed!(opts) do
    case Keyword.fetch!(opts, :seed) do
      s when is_integer(s) and s >= 0 and s <= 0xFFFF_FFFF_FFFF_FFFF ->
        s

      other ->
        raise ArgumentError,
              "expected :seed to be an integer in 0..#{0xFFFF_FFFF_FFFF_FFFF}, got: #{inspect(other)}"
    end
  end

  defp slpa_native(nif, g, iterations, threshold, seed) do
    if Graph.num_vertices(g) == 0 do
      {:ok, %{memberships: %{}, communities: %{}, n_communities: 0, overlapping_vertices: []}}
    else
      {_idx, csr} = Graph.to_csr(g)

      case NIF.call(nif.nif_slpa(csr, min(iterations, 0x7FFF_FFFF), threshold, seed)) do
        {:error, _} = error ->
          error

        {per_vertex, n_comms} when is_list(per_vertex) ->
          memberships = NIF.by_vertex(csr, per_vertex)
          {:ok, build_overlapping_result(memberships, n_comms)}
      end
    end
  end

  defp slpa_elixir(g, iterations, threshold, seed) do
    vs = g |> Graph.vertices() |> Enum.sort()

    if vs == [] do
      %{memberships: %{}, communities: %{}, n_communities: 0, overlapping_vertices: []}
    else
      idx_map = vs |> Enum.with_index() |> Map.new()
      adj = symmetric_weighted_adj(g, idx_map)
      init_mem = Map.new(vs, fn v -> {v, [Map.fetch!(idx_map, v)]} end)
      rng = :rand.seed_s(:exsss, {seed, seed + 1, seed + 2})

      {final_mem, _rng} =
        Enum.reduce(1..iterations, {init_mem, rng}, fn _, {mem, r} ->
          {order, r} = shuffle_with_rng(vs, r)
          slpa_round(order, adj, mem, r)
        end)

      {memberships, n_comms} = canonicalize_slpa_memories(vs, final_mem, threshold)
      build_overlapping_result(memberships, n_comms)
    end
  end

  defp slpa_round(order, adj, mem, rng) do
    Enum.reduce(order, {mem, rng}, fn u, {m, r} ->
      case Map.get(adj, u, []) do
        [] ->
          {m, r}

        nbrs ->
          {votes, r2} =
            Enum.reduce(nbrs, {%{}, r}, fn {w, edge_w}, {acc, r_acc} ->
              speaker_mem = Map.fetch!(m, w)
              {pos, r_next} = :rand.uniform_s(length(speaker_mem), r_acc)
              label = Enum.at(speaker_mem, pos - 1)
              {Map.update(acc, label, edge_w, &(&1 + edge_w)), r_next}
            end)

          {best_label, r3} = pick_max_label(votes, r2)
          {Map.update!(m, u, &[best_label | &1]), r3}
      end
    end)
  end

  # Break ties uniformly at random using the seeded RNG so the smallest initial
  # label does not flood across bridges in early rounds.
  defp pick_max_label(votes, rng) do
    max_w = votes |> Map.values() |> Enum.max()
    tied = for {label, w} <- votes, w == max_w, do: label

    case tied do
      [only] ->
        {only, rng}

      many ->
        {pos, rng2} = :rand.uniform_s(length(many), rng)
        {Enum.at(many, pos - 1), rng2}
    end
  end

  defp canonicalize_slpa_memories(vs, final_mem, threshold) do
    raw_comms =
      Enum.reduce(vs, %{}, fn v, acc ->
        mem = Map.fetch!(final_mem, v)
        total = length(mem)
        freqs = Enum.frequencies(mem)

        kept =
          case for({label, count} <- freqs, count / total >= threshold, do: label) do
            [] ->
              {best, _} = Enum.min_by(freqs, fn {label, count} -> {-count, label} end)
              [best]

            list ->
              list
          end

        Enum.reduce(kept, acc, fn label, m ->
          Map.update(m, label, MapSet.new([v]), &MapSet.put(&1, v))
        end)
      end)

    # Prune duplicate and strict-subset communities (Xie, Szymanski & Liu 2011)
    # using an inverted vertex->kept_comms index so disjoint clusters stay O(V).
    sorted_comms =
      raw_comms
      |> Map.values()
      |> Enum.sort_by(fn set -> {-MapSet.size(set), MapSet.to_list(set)} end)

    {kept_comms, v_to_kept} = prune_subset_communities(sorted_comms)

    {memberships, _remap, next_comm} =
      Enum.reduce(vs, {%{}, %{}, 0}, fn v, {ms, remap, next_c} ->
        cids = Map.get(v_to_kept, v, [])

        {canon, remap, next_c} =
          Enum.reduce(cids, {[], remap, next_c}, fn cid, {acc, rm, nc} ->
            case Map.fetch(rm, cid) do
              {:ok, id} -> {[id | acc], rm, nc}
              :error -> {[nc | acc], Map.put(rm, cid, nc), nc + 1}
            end
          end)

        {Map.put(ms, v, Enum.sort(canon)), remap, next_c}
      end)

    _ = kept_comms
    {memberships, next_comm}
  end

  defp prune_subset_communities(sorted_comms) do
    {kept_map, v_to_kept, _next_id} =
      Enum.reduce(sorted_comms, {%{}, %{}, 0}, fn cand, {kept, v_idx, next_id} ->
        pivot_cids =
          cand
          |> Enum.map(&Map.get(v_idx, &1, []))
          |> Enum.min_by(&length/1)

        if Enum.any?(pivot_cids, &MapSet.subset?(cand, Map.fetch!(kept, &1))) do
          {kept, v_idx, next_id}
        else
          kept2 = Map.put(kept, next_id, cand)

          v_idx2 =
            Enum.reduce(cand, v_idx, fn u, m -> Map.update(m, u, [next_id], &[next_id | &1]) end)

          {kept2, v_idx2, next_id + 1}
        end
      end)

    {kept_map, v_to_kept}
  end

  defp build_overlapping_result(memberships, n_comms) do
    communities =
      Enum.reduce(memberships, %{}, fn {v, cids}, acc ->
        Enum.reduce(cids, acc, fn cid, acc2 ->
          Map.update(acc2, cid, [v], &[v | &1])
        end)
      end)

    overlapping =
      memberships
      |> Enum.filter(fn {_v, cids} -> length(cids) >= 2 end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.sort()

    %{
      memberships: memberships,
      communities: communities,
      n_communities: n_comms,
      overlapping_vertices: overlapping
    }
  end

  defp symmetric_weighted_adj(%Graph{type: :undirected, out_edges: out}, _idx) do
    Map.new(out, fn {u, targets} ->
      nbrs =
        for {v, edges} <- targets,
            v !== u,
            w = Enum.reduce(edges, 0.0, &(&1.weight + &2)),
            w > 0.0 do
          {v, w}
        end

      {u, nbrs}
    end)
  end

  defp symmetric_weighted_adj(%Graph{type: :directed, out_edges: out, in_edges: incoming}, _idx) do
    vs = Map.keys(out)

    Map.new(vs, fn u ->
      combined =
        out
        |> Map.get(u, %{})
        |> Enum.reduce(%{}, fn {v, edges}, acc ->
          if v === u do
            acc
          else
            w = Enum.reduce(edges, 0.0, &(&1.weight + &2))
            if w > 0.0, do: Map.put(acc, v, w), else: acc
          end
        end)

      combined =
        incoming
        |> Map.get(u, %{})
        |> Enum.reduce(combined, fn {v, edges}, acc ->
          if v === u do
            acc
          else
            w = Enum.reduce(edges, 0.0, &(&1.weight + &2))
            if w > 0.0, do: Map.update(acc, v, w, &(&1 + w)), else: acc
          end
        end)

      {u, Map.to_list(combined)}
    end)
  end

  defp shuffle_with_rng(list, rng) do
    {tagged, rng2} =
      Enum.map_reduce(list, rng, fn x, r ->
        {k, r2} = :rand.uniform_s(r)
        {{k, x}, r2}
      end)

    {tagged |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)), rng2}
  end

  # ── Cluster quality metrics: modularity & conductance ────────────────

  @doc """
  Computes the Newman–Girvan **modularity** `Q ∈ [-0.5, 1.0]` of a vertex
  partition on `g`.

  `partition` may be either:
    * a membership map `%{vertex => community_id}` (such as `result.membership`
      from `louvain/2`, `leiden/2`, or `label_propagation/2`), or
    * a list of communities `[[v1, v2], ...]` (or `[MapSet.t(), ...]`)
      covering every vertex of `g` exactly once.

  Uses the undirected formula on undirected graphs (with self-loops counting
  twice toward degree, matching `louvain/2` and `leiden/2`) and the directed
  Leicht–Newman modularity on directed graphs. Returns `0.0` for edgeless or
  empty graphs.

  Raises `ArgumentError` if any edge weight is negative or if `partition`
  does not assign a community to every vertex of `g`.

  ## Examples

      iex> g = Grafi.new(type: :undirected) |> Grafi.add_edges([
      ...>   {:a, :b}, {:b, :c}, {:c, :a},
      ...>   {:d, :e}, {:e, :f}, {:f, :d}
      ...> ])
      iex> Grafi.Algo.Community.modularity(g, [[:a, :b, :c], [:d, :e, :f]])
      0.5
  """
  @spec modularity(Graph.t(), %{any() => any()} | [Enumerable.t()]) :: float()
  def modularity(%Graph{} = g, partition) do
    Args.non_negative_weights!(g)
    membership = normalize_partition!(g, partition)

    case g.type do
      :undirected -> undirected_modularity(g, membership)
      :directed -> directed_modularity(g, membership)
    end
  end

  defp normalize_partition!(g, partition) when is_map(partition) do
    vs = Graph.vertices(g)

    if map_size(partition) != length(vs) or
         Enum.any?(vs, &(not Map.has_key?(partition, &1))) do
      raise ArgumentError, "partition must assign a community to every vertex in the graph"
    end

    partition
  end

  defp normalize_partition!(g, communities) when is_list(communities) do
    vs = Graph.vertices(g)

    membership =
      communities
      |> Enum.with_index()
      |> Enum.reduce(%{}, fn {members, cid}, acc ->
        Enum.reduce(members, acc, fn v, acc2 ->
          unless Graph.has_vertex?(g, v) do
            raise ArgumentError, "vertex #{inspect(v)} in partition is not in the graph"
          end

          if Map.has_key?(acc2, v) do
            raise ArgumentError, "vertex #{inspect(v)} appears in multiple communities"
          end

          Map.put(acc2, v, cid)
        end)
      end)

    if map_size(membership) != length(vs) do
      raise ArgumentError, "partition must cover every vertex in the graph"
    end

    membership
  end

  defp normalize_partition!(_g, other) do
    raise ArgumentError,
          "expected partition to be a membership map or list of communities, got: #{inspect(other)}"
  end

  defp undirected_modularity(%Graph{out_edges: out}, membership) do
    {two_m, in_c, tot_c} =
      Enum.reduce(out, {0.0, %{}, %{}}, fn {u, targets}, acc ->
        cu = Map.fetch!(membership, u)

        Enum.reduce(targets, acc, fn {v, edges}, {tm, ic, tc} ->
          cv = Map.fetch!(membership, v)
          raw = Enum.reduce(edges, 0.0, &(&1.weight + &2))
          w = if u === v, do: 2.0 * raw, else: raw

          ic2 = if cu === cv, do: Map.update(ic, cu, w, &(&1 + w)), else: ic
          tc2 = Map.update(tc, cu, w, &(&1 + w))
          {tm + w, ic2, tc2}
        end)
      end)

    if two_m == 0.0 do
      0.0
    else
      Enum.reduce(tot_c, 0.0, fn {c, tot}, q ->
        internal = Map.get(in_c, c, 0.0)
        q + internal / two_m - :math.pow(tot / two_m, 2)
      end)
    end
  end

  defp directed_modularity(%Graph{out_edges: out}, membership) do
    {m, e_c, k_out, k_in} =
      Enum.reduce(out, {0.0, %{}, %{}, %{}}, fn {u, targets}, acc ->
        cu = Map.fetch!(membership, u)

        Enum.reduce(targets, acc, fn {v, edges}, {total, ec, ko, ki} ->
          cv = Map.fetch!(membership, v)
          w = Enum.reduce(edges, 0.0, &(&1.weight + &2))

          ec2 = if cu === cv, do: Map.update(ec, cu, w, &(&1 + w)), else: ec
          ko2 = Map.update(ko, cu, w, &(&1 + w))
          ki2 = Map.update(ki, cv, w, &(&1 + w))
          {total + w, ec2, ko2, ki2}
        end)
      end)

    if m == 0.0 do
      0.0
    else
      comms = MapSet.union(MapSet.new(Map.keys(k_out)), MapSet.new(Map.keys(k_in)))

      Enum.reduce(comms, 0.0, fn c, q ->
        internal = Map.get(e_c, c, 0.0)
        ko = Map.get(k_out, c, 0.0)
        ki = Map.get(k_in, c, 0.0)
        q + internal / m - ko * ki / (m * m)
      end)
    end
  end

  @doc """
  Computes the **conductance** `φ(S) ∈ [0.0, 1.0]` of a vertex cluster `S`:

      φ(S) = cut(S, V \\ S) / min(vol(S), vol(V \\ S))

  where `cut(S, V \\ S)` is the total weight of edges crossing the boundary
  of `S` and `vol(S)` is the sum of weighted degrees in `S` (undirected view).
  Lower conductance indicates a tighter, more well-separated cluster (`0.0`
  for a completely disconnected cluster or when the denominator is `0.0`).

  Raises `ArgumentError` if any vertex in `cluster` is not in `g` or if any
  edge weight is negative.

  ## Examples

      iex> g = Grafi.new(type: :undirected) |> Grafi.add_edges([
      ...>   {:a, :b}, {:b, :c}, {:c, :a},
      ...>   {:d, :e}, {:e, :f}, {:f, :d},
      ...>   {:c, :d}
      ...> ])
      iex> Float.round(Grafi.Algo.Community.conductance(g, [:a, :b, :c]), 4)
      0.1429
  """
  @spec conductance(Graph.t(), Enumerable.t()) :: float()
  def conductance(%Graph{} = g, cluster) do
    Args.non_negative_weights!(g)
    s_set = MapSet.new(cluster)

    Enum.each(s_set, fn v ->
      unless Graph.has_vertex?(g, v) do
        raise ArgumentError, "vertex #{inspect(v)} is not in the graph"
      end
    end)

    {cut, vol_s, vol_bar} = cut_and_volumes(g, s_set)
    denom = min(vol_s, vol_bar)
    if denom == 0.0, do: 0.0, else: cut / denom
  end

  defp cut_and_volumes(%Graph{type: :undirected, out_edges: out}, s_set) do
    Enum.reduce(out, {0.0, 0.0, 0.0}, fn {u, targets}, acc ->
      u_in = MapSet.member?(s_set, u)

      Enum.reduce(targets, acc, fn {v, edges}, {cut, vs, vb} ->
        raw = Enum.reduce(edges, 0.0, &(&1.weight + &2))
        deg_w = if u === v, do: 2.0 * raw, else: raw
        cut2 = if u_in and not MapSet.member?(s_set, v), do: cut + raw, else: cut
        if u_in, do: {cut2, vs + deg_w, vb}, else: {cut2, vs, vb + deg_w}
      end)
    end)
  end

  defp cut_and_volumes(%Graph{type: :directed, out_edges: out}, s_set) do
    Enum.reduce(out, {0.0, 0.0, 0.0}, fn {u, targets}, acc ->
      u_in = MapSet.member?(s_set, u)

      Enum.reduce(targets, acc, fn {v, edges}, {cut, vs, vb} ->
        w = Enum.reduce(edges, 0.0, &(&1.weight + &2))
        v_in = MapSet.member?(s_set, v)
        cut2 = if u_in != v_in, do: cut + w, else: cut
        {vs2, vb2} = if u_in, do: {vs + w, vb}, else: {vs, vb + w}
        {vs3, vb3} = if v_in, do: {vs2 + w, vb2}, else: {vs2, vb2 + w}
        {cut2, vs3, vb3}
      end)
    end)
  end

  # ── Internal ──────────────────────────────────────────────────────────

  # Community detection has no Elixir engine, so `:auto` goes native at any
  # graph size and `:elixir` reports :nif_not_available.
  defp run(g, opts, native_fun) do
    with {:native, nif} <- NIF.engine(g, opts, prefer: :nif),
         {_idx, csr} = Graph.to_csr(g),
         {membership, modularity, n} <- NIF.call(native_fun.(nif, csr)) do
      {:ok, build_result(csr, membership, modularity, n)}
    else
      :elixir -> {:error, :nif_not_available}
      {:error, _} = error -> error
    end
  end

  defp build_result(csr, membership_list, modularity, n) do
    membership = NIF.by_vertex(csr, membership_list)
    communities = Enum.group_by(Map.keys(membership), &membership[&1])

    %{
      membership: membership,
      modularity: modularity,
      n_communities: n,
      communities: communities
    }
  end
end
