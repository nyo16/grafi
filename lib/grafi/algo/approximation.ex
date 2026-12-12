defmodule Grafi.Algo.Approximation do
  @moduledoc """
  NP-hard graph optimization approximations:

    * `steiner_tree/3` — Kou–Markowsky–Berman (1981) 2-approximation for the
      minimum-weight Steiner tree spanning a required set of terminal vertices.
    * `tsp/2` — Travelling Salesperson Problem approximation (MST-preorder /
      nearest-neighbor tour construction followed by 2-opt local search
      accelerated via Rust NIF `nif_tsp_2opt/4`).
  """

  alias Grafi.Algo.{MST, ShortestPath}
  alias Grafi.{Graph, NIF}

  @type vertex :: Graph.vertex_id()

  @doc """
  Computes a 2-approximation minimum-weight Steiner tree spanning `terminals`
  in an undirected graph with non-negative edge weights (Kou–Markowsky–Berman
  algorithm).

  Returns `{:ok, %{tree: Graph.t(), weight: float()}}` or
  `{:error, :directed_unsupported | :no_such_vertex | :disconnected | :negative_weight}`.

  ## Examples

      iex> g = Grafi.new(type: :undirected) |> Grafi.add_edges([
      ...>   {:a, :hub, weight: 1}, {:b, :hub, weight: 1}, {:c, :hub, weight: 1},
      ...>   {:a, :b, weight: 5}, {:b, :c, weight: 5}, {:a, :c, weight: 5}
      ...> ])
      iex> {:ok, %{tree: t, weight: w}} = Grafi.Algo.Approximation.steiner_tree(g, [:a, :b, :c])
      iex> {w, Grafi.has_vertex?(t, :hub)}
      {3.0, true}
  """
  @spec steiner_tree(Graph.t(), [vertex()] | MapSet.t(), keyword()) ::
          {:ok, %{tree: Graph.t(), weight: float()}}
          | {:error, :directed_unsupported | :no_such_vertex | :disconnected | :negative_weight}
  def steiner_tree(g, terminals, opts \\ [])

  def steiner_tree(%Graph{type: :directed}, _terminals, opts) do
    _ = Keyword.validate!(opts, [])
    {:error, :directed_unsupported}
  end

  def steiner_tree(%Graph{type: :undirected} = g, terminals, opts) do
    _ = Keyword.validate!(opts, [])
    term_list = terminals |> Enum.uniq()
    term_set = MapSet.new(term_list)

    cond do
      not Enum.all?(term_list, &Graph.has_vertex?(g, &1)) ->
        {:error, :no_such_vertex}

      Enum.any?(Graph.edges(g), &(&1.weight < 0)) ->
        {:error, :negative_weight}

      term_list == [] ->
        {:ok, %{tree: Graph.new(type: :undirected), weight: 0.0}}

      length(term_list) == 1 ->
        t = hd(term_list)
        {:ok, %{tree: Graph.new(type: :undirected) |> Graph.add_vertex(t), weight: 0.0}}

      true ->
        build_steiner(g, term_list, term_set)
    end
  end

  defp build_steiner(g, term_list, term_set) do
    # 1. Build metric closure on terminals using pairwise shortest paths.
    indexed = Enum.with_index(term_list)
    pairs = for {u, i} <- indexed, {v, j} <- indexed, i < j, do: {u, v}

    closure_res =
      Enum.reduce_while(pairs, {:ok, Graph.new(type: :undirected), %{}}, fn {u, v},
                                                                            {:ok, cg, paths} ->
        case ShortestPath.dijkstra(g, u, v) do
          {:ok, {path, dist}} ->
            cg2 = Graph.add_edge(cg, u, v, weight: dist)
            p2 = Map.put(paths, {min(u, v), max(u, v)}, path)
            {:cont, {:ok, cg2, p2}}

          {:error, :no_path} ->
            {:halt, {:error, :disconnected}}
        end
      end)

    case closure_res do
      {:error, _} = err ->
        err

      {:ok, metric_closure, pair_paths} ->
        # 2. MST of the metric closure
        {mst_edges, _} = MST.kruskal(metric_closure)

        # 3. Expand each metric-closure edge into its shortest path in g
        expanded =
          Enum.reduce(mst_edges, Graph.new(type: :undirected), fn %{from: u, to: v}, acc ->
            path = Map.fetch!(pair_paths, {min(u, v), max(u, v)})

            path
            |> Enum.chunk_every(2, 1, :discard)
            |> Enum.reduce(acc, fn [a, b], g_acc ->
              if Graph.has_edge?(g_acc, a, b) do
                g_acc
              else
                best = g |> Graph.edges_between(a, b) |> Enum.min_by(& &1.weight)
                Graph.add_edge(g_acc, a, b, weight: best.weight)
              end
            end)
          end)

        # 4. Take MST of expanded subgraph
        {sub_edges, _} = MST.kruskal(expanded)

        tree =
          Enum.reduce(sub_edges, Graph.new(type: :undirected), fn e, acc ->
            Graph.add_edge(acc, e.from, e.to, weight: e.weight)
          end)

        # 5. Iteratively prune non-terminal leaves
        pruned = prune_non_terminal_leaves(tree, term_set)
        total_w = pruned |> Graph.edges() |> Enum.reduce(0.0, &(&1.weight + &2))
        {:ok, %{tree: pruned, weight: total_w}}
    end
  end

  defp prune_non_terminal_leaves(tree, term_set) do
    leaves =
      tree
      |> Graph.vertices()
      |> Enum.filter(fn v ->
        not MapSet.member?(term_set, v) and Graph.degree(tree, v) <= 1
      end)

    case leaves do
      [] ->
        tree

      to_drop ->
        tree2 = Enum.reduce(to_drop, tree, &Graph.delete_vertex(&2, &1))
        prune_non_terminal_leaves(tree2, term_set)
    end
  end

  @doc """
  Computes an approximate shortest Travelling Salesperson tour (closed cycle
  visiting every vertex in `g` and returning to the start) on a connected
  undirected graph with non-negative edge weights.

  Builds the metric shortest-path distance matrix, constructs an initial
  2-approximation tour via MST preorder traversal, and refines it with 2-opt
  local search (accelerated in Rust when available).

  ## Options

    * `:start` — starting vertex of the returned tour (defaults to the smallest
      vertex in term order).
    * `:max_passes` — maximum 2-opt passes (`nil` for convergence, default `nil`).
    * `:engine` — `:auto | :nif | :rust | :elixir` (default `:auto`).

  Returns `{:ok, %{tour: [v0, ..., v0], cost: float()}}` or
  `{:error, :directed_unsupported | :too_few_vertices | :disconnected | :no_such_vertex | :negative_weight | :nif_not_available}`.

  ## Examples

      iex> g = Grafi.cycle_graph(5, type: :undirected)
      iex> {:ok, %{tour: tour, cost: cost}} = Grafi.Algo.Approximation.tsp(g, start: 0)
      iex> {hd(tour), List.last(tour), length(tour), cost}
      {0, 0, 6, 5.0}
  """
  @spec tsp(Graph.t(), keyword()) ::
          {:ok, %{tour: [vertex()], cost: float()}}
          | {:error,
             :directed_unsupported
             | :too_few_vertices
             | :disconnected
             | :no_such_vertex
             | :negative_weight
             | :nif_not_available}
  def tsp(g, opts \\ [])

  def tsp(%Graph{type: :directed}, opts) do
    _ = Keyword.validate!(opts, start: nil, max_passes: nil, engine: :auto)
    {:error, :directed_unsupported}
  end

  def tsp(%Graph{type: :undirected} = g, opts) do
    opts = Keyword.validate!(opts, start: nil, max_passes: nil, engine: :auto)
    start = opts[:start]
    max_passes = opts[:max_passes]

    if max_passes != nil and (not is_integer(max_passes) or max_passes <= 0) do
      raise ArgumentError,
            "expected :max_passes to be a positive integer or nil, got: #{inspect(max_passes)}"
    end

    cond do
      Graph.num_vertices(g) < 2 ->
        {:error, :too_few_vertices}

      start != nil and not Graph.has_vertex?(g, start) ->
        {:error, :no_such_vertex}

      Enum.any?(Graph.edges(g), &(&1.weight < 0)) ->
        {:error, :negative_weight}

      true ->
        run_tsp(g, start, max_passes, opts)
    end
  end

  defp run_tsp(g, start, max_passes, opts) do
    vs = Graph.vertices(g) |> Enum.sort()
    n = length(vs)
    idx_to_v = List.to_tuple(vs)
    v_to_idx = vs |> Enum.with_index() |> Map.new()
    start_v = start || hd(vs)

    # All-pairs shortest distances (metric closure via Johnson's APSP so large
    # graphs accelerate both APSP and 2-opt in Rust).
    case Grafi.Algo.APSP.johnson(g, engine: opts[:engine]) do
      {:error, :nif_not_available} = err ->
        err

      {:ok, dists_by_v} ->
        solve_tsp_from_dists(g, vs, n, idx_to_v, v_to_idx, start_v, dists_by_v, max_passes, opts)
    end
  end

  defp solve_tsp_from_dists(g, vs, n, idx_to_v, v_to_idx, start_v, dists_by_v, max_passes, opts) do
    if Enum.any?(vs, fn v -> map_size(Map.fetch!(dists_by_v, v)) < n end) do
      {:error, :disconnected}
    else
      # Initial MST preorder tour starting at start_v
      {mst_edges, _} = MST.kruskal(g)
      mst_adj = build_mst_adj(vs, mst_edges)
      init_vertices = preorder_dfs(mst_adj, start_v)
      init_indices = Enum.map(init_vertices, &Map.fetch!(v_to_idx, &1))

      case NIF.engine(g, opts, engines: [:rust]) do
        {:native, mod} ->
          dists_bin = pack_dist_matrix(vs, dists_by_v)

          case mod.nif_tsp_2opt(n, dists_bin, init_indices, max_passes || 0) do
            {:error, reason} ->
              raise Grafi.NIFError, reason: reason

            {best_indices, cost} ->
              open = Enum.map(best_indices, &elem(idx_to_v, &1))
              tour = rotate_to_start(open, start_v)
              {:ok, %{tour: tour ++ [start_v], cost: cost}}
          end

        :elixir ->
          {best_open, cost} = two_opt_elixir(init_vertices, dists_by_v, max_passes)
          tour = rotate_to_start(best_open, start_v)
          {:ok, %{tour: tour ++ [start_v], cost: cost}}

        {:error, :nif_not_available} = err ->
          err
      end
    end
  end

  defp pack_dist_matrix(vs, dists_by_v) do
    vs
    |> Enum.map(fn u ->
      row = Map.fetch!(dists_by_v, u)
      Enum.map(vs, fn v -> <<Map.fetch!(row, v) * 1.0::float-native-64>> end)
    end)
    |> IO.iodata_to_binary()
  end

  defp build_mst_adj(vs, edges) do
    base = Map.new(vs, &{&1, []})

    Enum.reduce(edges, base, fn %{from: u, to: v}, acc ->
      acc
      |> Map.update!(u, &[v | &1])
      |> Map.update!(v, &[u | &1])
    end)
    |> Map.new(fn {u, list} -> {u, Enum.sort(list)} end)
  end

  defp preorder_dfs(adj, start) do
    do_preorder([start], adj, MapSet.new(), []) |> Enum.reverse()
  end

  defp do_preorder([], _adj, _vis, acc), do: acc

  defp do_preorder([v | rest], adj, vis, acc) do
    if MapSet.member?(vis, v) do
      do_preorder(rest, adj, vis, acc)
    else
      nbrs = Map.get(adj, v, [])
      do_preorder(nbrs ++ rest, adj, MapSet.put(vis, v), [v | acc])
    end
  end

  defp rotate_to_start(open, start_v) do
    idx = Enum.find_index(open, &(&1 === start_v)) || 0
    {head, tail} = Enum.split(open, idx)
    tail ++ head
  end

  defp two_opt_elixir(tour, dists, max_passes) do
    n = length(tour)

    if n <= 3 do
      {tour, tour_cost_elixir(tour, dists)}
    else
      cap = max_passes || :infinity
      final = two_opt_pass(List.to_tuple(tour), n, dists, 0, cap)
      list = Tuple.to_list(final)
      {list, tour_cost_elixir(list, dists)}
    end
  end

  defp two_opt_pass(t, _n, _dists, pass, cap) when is_integer(cap) and pass >= cap, do: t

  defp two_opt_pass(t, n, dists, pass, cap) do
    case find_two_opt_swap(0, n, t, dists) do
      nil ->
        t

      {i, j} ->
        list = Tuple.to_list(t)
        {prefix, rest} = Enum.split(list, i + 1)
        {mid, suffix} = Enum.split(rest, j - i)
        t2 = List.to_tuple(prefix ++ Enum.reverse(mid) ++ suffix)
        two_opt_pass(t2, n, dists, pass + 1, cap)
    end
  end

  defp find_two_opt_swap(i, n, _t, _dists) when i >= n - 2, do: nil

  defp find_two_opt_swap(i, n, t, dists) do
    a = elem(t, i)
    b = elem(t, i + 1)
    dab = Map.fetch!(Map.fetch!(dists, a), b)
    j_end = if i == 0, do: n - 1, else: n

    case find_two_opt_j(i + 2, j_end, i, a, b, dab, n, t, dists) do
      nil -> find_two_opt_swap(i + 1, n, t, dists)
      swap -> swap
    end
  end

  defp find_two_opt_j(j, j_end, _i, _a, _b, _dab, _n, _t, _dists) when j >= j_end, do: nil

  defp find_two_opt_j(j, j_end, i, a, b, dab, n, t, dists) do
    c = elem(t, j)
    d = elem(t, rem(j + 1, n))
    old_c = dab + Map.fetch!(Map.fetch!(dists, c), d)
    new_c = Map.fetch!(Map.fetch!(dists, a), c) + Map.fetch!(Map.fetch!(dists, b), d)

    if new_c + 1.0e-12 < old_c do
      {i, j}
    else
      find_two_opt_j(j + 1, j_end, i, a, b, dab, n, t, dists)
    end
  end

  defp tour_cost_elixir(open, dists) do
    closed = open ++ [hd(open)]

    closed
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.reduce(0.0, fn [u, v], acc -> acc + Map.fetch!(Map.fetch!(dists, u), v) end)
  end
end
