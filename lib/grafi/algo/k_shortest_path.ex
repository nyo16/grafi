defmodule Grafi.Algo.KShortestPath do
  @moduledoc """
  K-shortest loopless paths via Yen's algorithm.

  Returns up to `k` simple (loopless) paths from `source` to `target`,
  sorted by total weight ascending. Dispatches to the Rust NIF when
  available, with a pure-Elixir fallback.

  ## Complexity

  Yen's algorithm runs at worst `O(K · V · (E + V log V))` — it invokes
  Dijkstra up to `K · V` times, once per spur node per candidate path.
  This is **not cheap**; for large graphs prefer a single Dijkstra unless
  you genuinely need alternatives.
  """

  alias Grafi.Algo.MinHeap
  alias Grafi.Algo.ShortestPath
  alias Grafi.Args
  alias Grafi.Graph
  alias Grafi.NIF

  @doc """
  Computes up to `k` loopless shortest paths from `source` to `target`,
  ordered by total weight ascending.

  Returns `{:ok, [{path, weight}, ...]}` on success — the list may be
  shorter than `k` if fewer loopless paths exist. Returns
  `{:error, :no_such_vertex}` if either endpoint is missing,
  `{:error, :no_path}` when no path exists at all, or
  `{:error, :negative_weight}` if any edge weight is negative.

  Undirected graphs are supported: an undirected edge is forbidden in both
  directions while a spur path is searched.

  ## Options
    - `:engine` — `:auto | :nif | :rust | :igraph | :elixir`, see `Grafi.NIF`.
      With `:auto`, uses the Rust NIF whenever available, else pure Elixir.

  Unknown options raise `ArgumentError`.

  ## Examples

      iex> g = Grafi.new() |> Grafi.add_edges([
      ...>   {:a, :b, weight: 1.0}, {:b, :d, weight: 1.0},
      ...>   {:a, :c, weight: 2.0}, {:c, :d, weight: 2.0}
      ...> ])
      iex> {:ok, [{p1, w1}, {_p2, w2}]} = Grafi.Algo.KShortestPath.yen(g, :a, :d, 2)
      iex> {p1, w1 <= w2}
      {[:a, :b, :d], true}
  """
  @spec yen(Graph.t(), any(), any(), pos_integer(), keyword()) ::
          {:ok, [{[any()], number()}]}
          | {:error, :no_such_vertex | :no_path | :negative_weight | :nif_not_available}
  def yen(%Graph{} = g, source, target, k, opts \\ []) when is_integer(k) and k > 0 do
    opts = Keyword.validate!(opts, engine: :auto)
    Args.engine!(opts)

    cond do
      not Graph.has_vertex?(g, source) ->
        {:error, :no_such_vertex}

      not Graph.has_vertex?(g, target) ->
        {:error, :no_such_vertex}

      Args.negative_weight?(g) ->
        {:error, :negative_weight}

      source === target ->
        {:ok, [{[source], 0.0}]}

      true ->
        case NIF.engine(g, opts, engines: [:rust], prefer: :nif) do
          {:native, nif} ->
            yen_native(nif, g, source, target, k)

          :elixir ->
            case ShortestPath.dijkstra(g, source, target, engine: :elixir) do
              {:ok, {path, _weight} = first} ->
                {:ok, yen_loop(g, target, k, [first], 1, MinHeap.new(), MapSet.new([path]))}

              {:error, _} = err ->
                err
            end

          {:error, _} = error ->
            error
        end
    end
  end

  defp yen_native(nif, g, source, target, k) do
    {idx, csr} = Graph.to_csr(g)
    s_idx = Map.fetch!(idx, source)
    t_idx = Map.fetch!(idx, target)

    case NIF.call(nif.nif_yen(csr, s_idx, t_idx, min(k, 0x7FFF_FFFF_FFFF_FFFF))) do
      {:ok, paths} ->
        mapped =
          Enum.map(paths, fn {indices, weight} ->
            {Enum.map(indices, &elem(csr.vertices, &1)), weight}
          end)

        {:ok, mapped}

      :no_path ->
        {:error, :no_path}

      {:error, _} = error ->
        error
    end
  end

  # ── Internal ──────────────────────────────────────────────────────────

  # `results` is newest-first and holds `count` paths.
  defp yen_loop(_g, _target, k, results, k, _candidates, _seen), do: Enum.reverse(results)

  defp yen_loop(g, target, k, [{prev_path, _} | _] = results, count, candidates, seen) do
    [source | after_source] = prev_path
    # Every yielded path starts at `source`, so each one's tail after the
    # one-vertex root is live.
    live = Enum.map(results, fn {[_source | tail], _weight} -> tail end)
    root = {[source], 0.0, %{}}
    candidates = spurs(g, target, after_source, root, live, candidates, seen)

    case pop_unseen(candidates, seen) do
      :empty ->
        Enum.reverse(results)

      {:ok, {weight, path}, rest} ->
        yen_loop(g, target, k, [{path, weight} | results], count + 1, rest, MapSet.put(seen, path))
    end
  end

  # Takes each vertex of the previous path but the last as the spur node in
  # turn. The root is `{root_rev, root_weight, forbidden_vertices}`: the root
  # path reversed and headed by the spur node, its weight, and its vertices
  # other than the spur, which are off limits so the spur path, and so the
  # full path, stays loopless. `live` holds, for every yielded path that
  # starts with the root path, its tail after the root, so its head is that
  # path's edge out of the spur. Advancing the root extends all three and
  # drops the tails that leave it, so no spur rescans a prefix.
  defp spurs(_g, _target, [], _root, _live, candidates, _seen), do: candidates

  defp spurs(g, target, [next | rest], root, live, cands, seen) do
    {[spur | _] = root_rev, root_weight, forbidden_vertices} = root
    forbidden_edges = forbidden_edges(g, live, spur)

    cands =
      case spur_dijkstra(g, spur, target, forbidden_vertices, forbidden_edges) do
        {:ok, {[_spur | spur_tail], spur_weight}} ->
          full_path = Enum.reverse(root_rev, spur_tail)

          if MapSet.member?(seen, full_path),
            do: cands,
            else: MinHeap.insert(cands, {root_weight + spur_weight, full_path})

        :error ->
          cands
      end

    step = g.out_edges |> Map.fetch!(spur) |> Map.fetch!(next) |> min_weight()
    root = {[next | root_rev], root_weight + step, Map.put(forbidden_vertices, spur, true)}
    live = for [^next | tail] <- live, do: tail
    spurs(g, target, rest, root, live, cands, seen)
  end

  # Yen forbids, for every previously yielded path that starts with the root
  # path, its edge out of the spur node. An undirected edge is forbidden in
  # both orientations, since `out_edges` stores it under both endpoints.
  # A yielded path is simple and ends at the target, which the root never
  # contains, so a live tail is never empty.
  defp forbidden_edges(%Graph{type: type}, live, spur) do
    Enum.reduce(live, MapSet.new(), fn [next | _], acc ->
      if type == :undirected,
        do: acc |> MapSet.put({spur, next}) |> MapSet.put({next, spur}),
        else: MapSet.put(acc, {spur, next})
    end)
  end

  # Dijkstra from `spur` to `target` on the graph minus the forbidden
  # vertices and edges, skipping them during relaxation instead of building
  # a reduced graph. Halts as soon as `target` is settled.
  defp spur_dijkstra(%Graph{out_edges: out}, spur, target, forbidden_vertices, forbidden_edges) do
    heap = MinHeap.insert(MinHeap.new(), {0.0, spur})
    forbidden = {forbidden_vertices, forbidden_edges}
    spur_settle(out, heap, %{spur => 0.0}, %{}, target, forbidden)
  end

  defp spur_settle(out, heap, dists, parents, target, forbidden) do
    case MinHeap.pop(heap) do
      :empty ->
        :error

      {:ok, {d, u}, rest} ->
        cond do
          # Stale entry: `u` was re-queued with a shorter distance.
          d > Map.fetch!(dists, u) ->
            spur_settle(out, rest, dists, parents, target, forbidden)

          u === target ->
            {:ok, {path_to(parents, u, [u]), d}}

          true ->
            {heap, dists, parents} =
              out
              |> Map.get(u, %{})
              |> Enum.reduce({rest, dists, parents}, &spur_relax(&1, &2, u, d, forbidden))

            spur_settle(out, heap, dists, parents, target, forbidden)
        end
    end
  end

  defp spur_relax({_v, []}, acc, _u, _d, _forbidden), do: acc

  defp spur_relax({v, edges}, {heap, dists, parents} = acc, u, d, {vertices, edge_set}) do
    alt = d + min_weight(edges)

    if is_map_key(vertices, v) or MapSet.member?(edge_set, {u, v}) or
         alt >= Map.get(dists, v, :infinity),
       do: acc,
       else: {MinHeap.insert(heap, {alt, v}), Map.put(dists, v, alt), Map.put(parents, v, u)}
  end

  defp path_to(parents, v, acc) do
    case Map.get(parents, v) do
      nil -> acc
      u -> path_to(parents, u, [u | acc])
    end
  end

  defp min_weight([e | es]), do: Enum.reduce(es, e.weight, &min(&1.weight, &2))

  defp pop_unseen(heap, seen) do
    case MinHeap.pop(heap) do
      :empty ->
        :empty

      {:ok, {_w, path} = elem, rest} ->
        if MapSet.member?(seen, path),
          do: pop_unseen(rest, seen),
          else: {:ok, elem, rest}
    end
  end
end
