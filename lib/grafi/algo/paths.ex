defmodule Grafi.Algo.Paths do
  @moduledoc """
  Simple path enumeration algorithms.

  Complements `Grafi.Algo.ShortestPath` and `Grafi.Algo.KShortestPath` by
  enumerating all vertex-disjoint simple paths between a source and target up
  to an optional hop cutoff and result cap.
  """

  alias Grafi.{Graph, NIF}

  @type vertex :: Graph.vertex_id()

  @doc """
  Enumerates all simple paths from `source` to `target` (no repeated vertices).

  ## Options

    * `:cutoff` — maximum number of edges per path (positive integer, or `nil`
      for no bound beyond `V - 1`).
    * `:max_results` — maximum number of paths to return (positive integer, or
      `nil` for unbounded).
    * `:engine` — `:auto | :nif | :rust | :elixir` (default `:auto`).

  Returns `{:ok, [[vertex]]}` or `{:error, :no_such_vertex | :nif_not_available}`.

  ## Examples

      iex> g = Grafi.new() |> Grafi.add_edges([{:a, :b}, {:a, :c}, {:b, :c}, {:b, :d}, {:c, :d}])
      iex> {:ok, paths} = Grafi.Algo.Paths.all_simple_paths(g, :a, :d)
      iex> Enum.sort(paths)
      [[:a, :b, :c, :d], [:a, :b, :d], [:a, :c, :d]]

      iex> g = Grafi.new() |> Grafi.add_edges([{:a, :b}, {:a, :c}, {:b, :c}, {:b, :d}, {:c, :d}])
      iex> {:ok, paths} = Grafi.Algo.Paths.all_simple_paths(g, :a, :d, cutoff: 2)
      iex> Enum.sort(paths)
      [[:a, :b, :d], [:a, :c, :d]]
  """
  @spec all_simple_paths(Graph.t(), vertex(), vertex(), keyword()) ::
          {:ok, [[vertex()]]} | {:error, :no_such_vertex | :nif_not_available}
  def all_simple_paths(%Graph{} = g, source, target, opts \\ []) do
    opts = Keyword.validate!(opts, cutoff: nil, max_results: nil, engine: :auto)
    cutoff = validate_opt_pos_int!(opts[:cutoff], :cutoff)
    max_results = validate_opt_pos_int!(opts[:max_results], :max_results)

    cond do
      not Graph.has_vertex?(g, source) or not Graph.has_vertex?(g, target) ->
        {:error, :no_such_vertex}

      source === target ->
        {:ok, [[source]]}

      true ->
        case NIF.engine(g, opts, engines: [:rust]) do
          {:native, mod} ->
            all_simple_paths_nif(mod, g, source, target, cutoff, max_results)

          :elixir ->
            {:ok, all_simple_paths_elixir(g, source, target, cutoff, max_results)}

          {:error, :nif_not_available} = err ->
            err
        end
    end
  end

  defp all_simple_paths_nif(mod, g, source, target, cutoff, max_results) do
    {v_to_idx, csr} = Graph.to_csr(g)
    idx_to_v = csr.vertices
    s_idx = Map.fetch!(v_to_idx, source)
    t_idx = Map.fetch!(v_to_idx, target)

    case mod.nif_all_simple_paths(csr, s_idx, t_idx, cutoff || 0, max_results || 0) do
      {:error, reason} ->
        raise Grafi.NIFError, reason: reason

      paths ->
        {:ok, Enum.map(paths, fn p -> Enum.map(p, &elem(idx_to_v, &1)) end)}
    end
  end

  defp all_simple_paths_elixir(g, source, target, cutoff, max_results) do
    n = Graph.num_vertices(g)
    max_edges = if cutoff == nil, do: max(n - 1, 0), else: min(cutoff, max(n - 1, 0))
    cap = max_results || :infinity

    nbr_map =
      Map.new(Graph.vertices(g), fn v ->
        {v, g |> Graph.out_neighbors(v) |> Enum.uniq() |> Enum.sort()}
      end)

    dfs_paths(
      [{source, Map.get(nbr_map, source, [])}],
      [source],
      MapSet.new([source]),
      target,
      max_edges,
      cap,
      nbr_map,
      [],
      0
    )
    |> Enum.reverse()
  end

  defp dfs_paths([], _path, _on_path, _target, _max_edges, _cap, _nbrs, acc, _count), do: acc

  defp dfs_paths(_stack, _path, _on_path, _target, _max_edges, cap, _nbrs, acc, count)
       when is_integer(cap) and count >= cap,
       do: acc

  defp dfs_paths(
         [{v, []} | rest],
         [_ | path_tail],
         on_path,
         target,
         max_edges,
         cap,
         nbrs,
         acc,
         count
       ) do
    dfs_paths(rest, path_tail, MapSet.delete(on_path, v), target, max_edges, cap, nbrs, acc, count)
  end

  defp dfs_paths(
         [{v, [w | more]} | rest],
         path,
         on_path,
         target,
         max_edges,
         cap,
         nbrs,
         acc,
         count
       ) do
    cond do
      MapSet.member?(on_path, w) ->
        dfs_paths([{v, more} | rest], path, on_path, target, max_edges, cap, nbrs, acc, count)

      w === target ->
        found = Enum.reverse([target | path])

        dfs_paths(
          [{v, more} | rest],
          path,
          on_path,
          target,
          max_edges,
          cap,
          nbrs,
          [found | acc],
          count + 1
        )

      length(path) < max_edges ->
        next_nbrs = Map.get(nbrs, w, [])

        dfs_paths(
          [{w, next_nbrs}, {v, more} | rest],
          [w | path],
          MapSet.put(on_path, w),
          target,
          max_edges,
          cap,
          nbrs,
          acc,
          count
        )

      true ->
        dfs_paths([{v, more} | rest], path, on_path, target, max_edges, cap, nbrs, acc, count)
    end
  end

  defp validate_opt_pos_int!(nil, _name), do: nil
  defp validate_opt_pos_int!(v, _name) when is_integer(v) and v > 0, do: v

  defp validate_opt_pos_int!(v, name) do
    raise ArgumentError, "expected :#{name} to be a positive integer or nil, got: #{inspect(v)}"
  end
end
