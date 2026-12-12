defmodule Grafi.Algo.Dominators do
  @moduledoc """
  Immediate dominators and dominance frontiers via the iterative
  Cooper–Harvey–Kennedy (2001) algorithm.

  A vertex `d` **dominates** a vertex `v` from entry `start` if every directed
  path from `start` to `v` passes through `d`. The **immediate dominator**
  `idom(v)` is the unique strict dominator of `v` dominated by all other strict
  dominators of `v` (with `idom(start) == start`).

  Only vertices reachable from `start` are included in the returned maps.
  """

  alias Grafi.{Graph, NIF}

  @type vertex :: Graph.vertex_id()

  @doc """
  Computes the immediate dominator of every vertex reachable from `start`.

  ## Options

    * `:engine` — `:auto | :nif | :rust | :elixir` (default `:auto`).

  Returns `{:ok, %{vertex => idom_vertex}}` (with `start => start`) or
  `{:error, :no_such_vertex | :nif_not_available}`.

  ## Examples

      iex> g = Grafi.new() |> Grafi.add_edges([{:a, :b}, {:b, :c}, {:b, :d}, {:c, :e}, {:d, :e}])
      iex> {:ok, idom} = Grafi.Algo.Dominators.immediate_dominators(g, :a)
      iex> {idom[:a], idom[:b], idom[:e]}
      {:a, :a, :b}
  """
  @spec immediate_dominators(Graph.t(), vertex(), keyword()) ::
          {:ok, %{vertex() => vertex()}} | {:error, :no_such_vertex | :nif_not_available}
  def immediate_dominators(%Graph{} = g, start, opts \\ []) do
    opts = Keyword.validate!(opts, engine: :auto)

    if not Graph.has_vertex?(g, start) do
      {:error, :no_such_vertex}
    else
      case compute(g, start, opts) do
        {:ok, {idom_map, _df_map}} -> {:ok, idom_map}
        {:error, _} = err -> err
      end
    end
  end

  @doc """
  Computes the dominance frontier of every vertex reachable from `start`.

  The dominance frontier of `d` is the set of all vertices `w` such that `d`
  dominates a predecessor of `w`, but `d` does not strictly dominate `w`.

  ## Options

    * `:engine` — `:auto | :nif | :rust | :elixir` (default `:auto`).

  Returns `{:ok, %{vertex => MapSet.t()}}` or
  `{:error, :no_such_vertex | :nif_not_available}`.

  ## Examples

      iex> g = Grafi.new() |> Grafi.add_edges([{:a, :b}, {:b, :c}, {:b, :d}, {:c, :e}, {:d, :e}])
      iex> {:ok, df} = Grafi.Algo.Dominators.dominance_frontiers(g, :a)
      iex> {MapSet.to_list(df[:c]), MapSet.to_list(df[:d]), MapSet.to_list(df[:b])}
      {[:e], [:e], []}
  """
  @spec dominance_frontiers(Graph.t(), vertex(), keyword()) ::
          {:ok, %{vertex() => MapSet.t()}} | {:error, :no_such_vertex | :nif_not_available}
  def dominance_frontiers(%Graph{} = g, start, opts \\ []) do
    opts = Keyword.validate!(opts, engine: :auto)

    if not Graph.has_vertex?(g, start) do
      {:error, :no_such_vertex}
    else
      case compute(g, start, opts) do
        {:ok, {_idom_map, df_map}} -> {:ok, df_map}
        {:error, _} = err -> err
      end
    end
  end

  defp compute(g, start, opts) do
    case NIF.engine(g, opts, engines: [:rust]) do
      {:native, mod} ->
        compute_nif(mod, g, start)

      :elixir ->
        {:ok, compute_elixir(g, start)}

      {:error, :nif_not_available} = err ->
        err
    end
  end

  defp compute_nif(mod, g, start) do
    {v_to_idx, csr} = Graph.to_csr(g)
    idx_to_v = csr.vertices
    s_idx = Map.fetch!(v_to_idx, start)

    case mod.nif_dominators(csr, s_idx) do
      {:error, reason} ->
        raise Grafi.NIFError, reason: reason

      {idom_pairs, df_pairs} ->
        idom_map =
          Map.new(idom_pairs, fn {v, d} -> {elem(idx_to_v, v), elem(idx_to_v, d)} end)

        df_map =
          Map.new(df_pairs, fn {v, list} ->
            {elem(idx_to_v, v), MapSet.new(list, &elem(idx_to_v, &1))}
          end)

        {:ok, {idom_map, df_map}}
    end
  end

  defp compute_elixir(g, start) do
    # 1. Reverse postorder from start (`dfs_post/2` already prepends each
    # vertex on finish, so `start` is at the head).
    rpo = Grafi.Algo.Traversal.dfs_post(g, start)
    rank = rpo |> Enum.with_index() |> Map.new()

    preds =
      Enum.reduce(rpo, Map.new(rpo, &{&1, []}), fn u, acc ->
        u_rank = Map.fetch!(rank, u)

        g
        |> Graph.out_neighbors(u)
        |> Enum.uniq()
        |> Enum.reduce(acc, fn w, p_acc ->
          if Map.has_key?(rank, w) and Map.fetch!(rank, w) != u_rank do
            Map.update!(p_acc, w, &[u | &1])
          else
            p_acc
          end
        end)
      end)

    # 2. Cooper-Harvey-Kennedy fixed point
    rest = tl(rpo)
    idom = chk_loop(rest, preds, rank, %{start => start})

    # 3. Dominance frontiers
    df =
      Enum.reduce(rpo, Map.new(rpo, &{&1, MapSet.new()}), fn b, df_acc ->
        p_list = Map.fetch!(preds, b)

        if length(p_list) >= 2 do
          b_idom = Map.fetch!(idom, b)

          Enum.reduce(p_list, df_acc, fn p, acc ->
            add_frontier(p, b, b_idom, idom, acc)
          end)
        else
          df_acc
        end
      end)

    {idom, df}
  end

  defp chk_loop(nodes, preds, rank, idom) do
    {idom2, changed?} =
      Enum.reduce(nodes, {idom, false}, fn b, {acc, ch} ->
        processed_preds = Enum.filter(Map.fetch!(preds, b), &Map.has_key?(acc, &1))

        case processed_preds do
          [] ->
            {acc, ch}

          [first | more] ->
            new_idom = Enum.reduce(more, first, &intersect(&1, &2, acc, rank))

            if Map.get(acc, b) === new_idom do
              {acc, ch}
            else
              {Map.put(acc, b, new_idom), true}
            end
        end
      end)

    if changed?, do: chk_loop(nodes, preds, rank, idom2), else: idom2
  end

  defp intersect(b1, b2, _idom, _rank) when b1 === b2, do: b1

  defp intersect(b1, b2, idom, rank) do
    r1 = Map.fetch!(rank, b1)
    r2 = Map.fetch!(rank, b2)

    if r1 > r2 do
      intersect(Map.fetch!(idom, b1), b2, idom, rank)
    else
      intersect(b1, Map.fetch!(idom, b2), idom, rank)
    end
  end

  defp add_frontier(runner, _b, b_idom, _idom, df) when runner === b_idom, do: df

  defp add_frontier(runner, b, b_idom, idom, df) do
    df = Map.update!(df, runner, &MapSet.put(&1, b))
    next = Map.fetch!(idom, runner)
    if next === runner, do: df, else: add_frontier(next, b, b_idom, idom, df)
  end
end
