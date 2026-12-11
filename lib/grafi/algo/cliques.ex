defmodule Grafi.Algo.Cliques do
  @moduledoc """
  Maximal clique enumeration via Bron–Kerbosch with pivoting.

  A **clique** is a set of mutually adjacent vertices; a **maximal clique**
  cannot be extended by adding another vertex. The **maximum clique** is the
  largest maximal clique (NP-hard in general).

  > #### Warning {: .warning}
  >
  > Clique enumeration is worst-case exponential in the number of vertices
  > and is NP-hard. These algorithms are intended for small or sparse graphs;
  > avoid running them on large dense inputs.

  All algorithms operate on the **underlying undirected** graph. Self-loops
  are ignored (a vertex is never considered adjacent to itself for the
  purposes of clique-finding).
  """

  alias Grafi.Algo.Neighborhood
  alias Grafi.Args
  alias Grafi.Graph
  alias Grafi.NIF

  # Dialyzer reports MapSet's opaque type passed through the Bron–Kerbosch
  # recursion (`r`, `p`, `x`) as a mismatch; the calls are correct.
  @dialyzer {:no_opaque, bron_kerbosch: 6, do_bk: 6, choose_pivot: 3}

  @doc """
  Enumerates every maximal clique using Bron–Kerbosch with pivot selection.

  Returns a list of `MapSet`s. Order of the result is unspecified.

  ## Options
    * `:max_results` — stop after this many maximal cliques have been found
      and return them. Defaults to `:infinity` (enumerate all). Because
      enumeration is worst-case exponential, set this when running on
      untrusted or large dense graphs to bound the work.
    * `:engine` — `:auto | :nif | :rust | :igraph | :elixir`, see `Grafi.NIF`.
      With `:auto`, uses the Rust NIF whenever available, else pure Elixir.

  ## Examples

      iex> g = Grafi.Graph.new(type: :undirected)
      ...>     |> Grafi.Graph.add_edges([{:a, :b}, {:b, :c}, {:c, :a}])
      iex> cliques = Grafi.Algo.Cliques.maximal_cliques(g)
      iex> length(cliques)
      1
      iex> MapSet.equal?(hd(cliques), MapSet.new([:a, :b, :c]))
      true
  """
  @spec maximal_cliques(Graph.t(), keyword()) :: [MapSet.t()]
  def maximal_cliques(%Graph{} = g, opts \\ []) do
    opts = Keyword.validate!(opts, max_results: :infinity, engine: :auto)
    Args.engine!(opts)

    max =
      case Keyword.fetch!(opts, :max_results) do
        :infinity -> :infinity
        _ -> Args.pos_integer!(opts, :max_results, 1)
      end

    case NIF.engine(g, opts, engines: [:rust], prefer: :nif) do
      {:error, reason} ->
        raise Grafi.NIFError, reason: reason

      _ when map_size(g.vertices) == 0 ->
        []

      {:native, nif} ->
        {_idx, csr} = Graph.to_csr(g)
        limit = if max == :infinity, do: 0, else: min(max, 0x7FFF_FFFF_FFFF_FFFF)

        csr
        |> nif.nif_maximal_cliques(limit)
        |> NIF.call!()
        |> Enum.map(fn indices ->
          MapSet.new(indices, &elem(csr.vertices, &1))
        end)

      :elixir ->
        maximal_cliques_elixir(g, max)
    end
  end

  defp maximal_cliques_elixir(g, max) do
    vs = Graph.vertices(g)
    adj = Neighborhood.sets(g, self_loops: :drop)

    # bron_kerbosch throws once `max` cliques are collected; catch unwinds
    # the recursion and returns what we have. With the default :infinity
    # the count never matches, so every clique is enumerated.
    try do
      {_count, cliques} =
        bron_kerbosch(MapSet.new(), MapSet.new(vs), MapSet.new(), adj, {0, []}, max)

      cliques
    catch
      {:max_results, cliques} -> cliques
    end
  end

  @doc """
  Returns one of the largest maximal cliques.

  Returns `MapSet.new()` for an empty graph. If several cliques tie for
  largest, an arbitrary one is returned.

  ## Options
    * `:engine` — `:auto | :nif | :rust | :igraph | :elixir`, see `Grafi.NIF`
  """
  @spec maximum_clique(Graph.t(), keyword()) :: MapSet.t()
  def maximum_clique(%Graph{} = g, opts \\ []) do
    opts = Keyword.validate!(opts, engine: :auto)
    Args.engine!(opts)

    case NIF.engine(g, opts, engines: [:rust], prefer: :nif) do
      {:error, reason} ->
        raise Grafi.NIFError, reason: reason

      _ when map_size(g.vertices) == 0 ->
        MapSet.new()

      {:native, nif} ->
        {_idx, csr} = Graph.to_csr(g)
        {_count, indices} = NIF.call!(nif.nif_clique_stats(csr))
        MapSet.new(indices, &elem(csr.vertices, &1))

      :elixir ->
        case maximal_cliques_elixir(g, :infinity) do
          [] -> MapSet.new()
          cliques -> Enum.max_by(cliques, &MapSet.size/1)
        end
    end
  end

  @doc """
  Returns the **clique number** — the size of the maximum clique.

  Returns `0` for an empty graph.

  ## Options
    * `:engine` — `:auto | :nif | :rust | :igraph | :elixir`, see `Grafi.NIF`
  """
  @spec clique_number(Graph.t(), keyword()) :: non_neg_integer()
  def clique_number(%Graph{} = g, opts \\ []), do: g |> maximum_clique(opts) |> MapSet.size()

  @doc """
  Convenience: number of maximal cliques in the graph.

  ## Options
    * `:engine` — `:auto | :nif | :rust | :igraph | :elixir`, see `Grafi.NIF`
  """
  @spec count_cliques(Graph.t(), keyword()) :: non_neg_integer()
  def count_cliques(%Graph{} = g, opts \\ []) do
    opts = Keyword.validate!(opts, engine: :auto)
    Args.engine!(opts)

    case NIF.engine(g, opts, engines: [:rust], prefer: :nif) do
      {:error, reason} ->
        raise Grafi.NIFError, reason: reason

      _ when map_size(g.vertices) == 0 ->
        0

      {:native, nif} ->
        {_idx, csr} = Graph.to_csr(g)
        {count, _max_clique} = NIF.call!(nif.nif_clique_stats(csr))
        count

      :elixir ->
        g |> maximal_cliques_elixir(:infinity) |> length()
    end
  end

  # ── Internals ─────────────────────────────────────────────────────────

  # Bron–Kerbosch with pivot (Tomita-style choice: pivot maximizes
  # |P ∩ N(u)| to minimize the branching factor). `acc` is
  # `{count, cliques}`, so the `:max_results` check is O(1).
  defp bron_kerbosch(r, p, x, adj, {count, cliques} = acc, max) do
    if MapSet.size(p) == 0 and MapSet.size(x) == 0 do
      acc = {count + 1, [r | cliques]}
      if count + 1 == max, do: throw({:max_results, elem(acc, 1)})
      acc
    else
      do_bk(r, p, x, adj, acc, max)
    end
  end

  defp do_bk(r, p, x, adj, acc, max) do
    pivot = choose_pivot(p, x, adj)
    pivot_neighbors = Map.fetch!(adj, pivot)
    candidates = MapSet.difference(p, pivot_neighbors)

    {_, _, acc} =
      Enum.reduce(candidates, {p, x, acc}, fn v, {p_cur, x_cur, acc_cur} ->
        nv = Map.fetch!(adj, v)

        acc_cur =
          bron_kerbosch(
            MapSet.put(r, v),
            MapSet.intersection(p_cur, nv),
            MapSet.intersection(x_cur, nv),
            adj,
            acc_cur,
            max
          )

        {MapSet.delete(p_cur, v), MapSet.put(x_cur, v), acc_cur}
      end)

    acc
  end

  # Pick u in P ∪ X that maximizes |P ∩ N(u)|.
  defp choose_pivot(p, x, adj) do
    union = MapSet.union(p, x)

    Enum.max_by(union, fn u ->
      MapSet.size(MapSet.intersection(p, Map.fetch!(adj, u)))
    end)
  end
end
