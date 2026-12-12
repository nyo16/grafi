defmodule Grafi.Algo.Coloring do
  @moduledoc """
  Greedy graph vertex coloring algorithms.

  Operates on the underlying simple undirected graph (edge direction and
  self-loops are ignored): assigns a non-negative integer color `0, 1, ...` to
  every vertex such that no two adjacent distinct vertices share a color.

  ## Strategies

    * `:dsatur` (default) — Brélaz's degree-of-saturation heuristic: at each
      step colors the uncolored vertex with the most distinct colors already
      assigned to its neighbors (ties broken by degree). Optimal on bipartite
      graphs and tight in practice.
    * `:largest_first` — Welsh–Powell ordering (descending degree).
    * `:smallest_last` — degeneracy ordering (peel smallest-degree vertices,
      then color in reverse order).
    * `:random` — deterministic seeded random permutation (`:seed` option).
  """

  alias Grafi.{Graph, NIF}

  @type vertex :: Graph.vertex_id()
  @type strategy :: :dsatur | :largest_first | :smallest_last | :random
  @type result :: %{colors: %{vertex() => non_neg_integer()}, num_colors: non_neg_integer()}

  @strategies [:dsatur, :largest_first, :smallest_last, :random]

  @doc """
  Computes a valid vertex coloring of `g`.

  ## Options

    * `:strategy` — `:dsatur | :largest_first | :smallest_last | :random`
      (default `:dsatur`).
    * `:seed` — non-negative integer RNG seed for `:random` strategy (default `0`).
    * `:engine` — `:auto | :nif | :rust | :elixir` (default `:auto`).

  Returns `%{colors: %{vertex => color}, num_colors: non_neg_integer()}`.

  ## Examples

      iex> g = Grafi.complete_graph(4, type: :undirected)
      iex> %{colors: colors, num_colors: k} = Grafi.Algo.Coloring.greedy_color(g)
      iex> {k, Grafi.Algo.Coloring.valid_coloring?(g, colors)}
      {4, true}
  """
  @spec greedy_color(Graph.t(), keyword()) :: result()
  def greedy_color(%Graph{} = g, opts \\ []) do
    opts = Keyword.validate!(opts, strategy: :dsatur, seed: 0, engine: :auto)
    strategy = opts[:strategy]
    seed = opts[:seed]

    unless strategy in @strategies do
      raise ArgumentError,
            "expected :strategy to be one of #{inspect(@strategies)}, got: #{inspect(strategy)}"
    end

    unless is_integer(seed) and seed >= 0 do
      raise ArgumentError, "expected :seed to be a non-negative integer, got: #{inspect(seed)}"
    end

    if Graph.empty?(g) do
      %{colors: %{}, num_colors: 0}
    else
      case NIF.engine(g, opts, engines: [:rust]) do
        {:native, mod} ->
          greedy_color_nif(mod, g, strategy, seed)

        :elixir ->
          greedy_color_elixir(g, strategy, seed)

        {:error, :nif_not_available} ->
          raise Grafi.NIFError, reason: :nif_not_available
      end
    end
  end

  @doc """
  Returns `true` if `coloring` maps every vertex in `g` to a color and no two
  adjacent distinct vertices share the same color.

  ## Examples

      iex> g = Grafi.new(type: :undirected) |> Grafi.add_edges([{:a, :b}, {:b, :c}])
      iex> Grafi.Algo.Coloring.valid_coloring?(g, %{a: 0, b: 1, c: 0})
      true
      iex> Grafi.Algo.Coloring.valid_coloring?(g, %{a: 0, b: 0, c: 1})
      false
  """
  @spec valid_coloring?(Graph.t(), %{vertex() => any()}) :: boolean()
  def valid_coloring?(%Graph{} = g, coloring) when is_map(coloring) do
    vs = Graph.vertices(g)

    Enum.all?(vs, &Map.has_key?(coloring, &1)) and
      Enum.all?(Graph.edges(g), fn %{from: u, to: v} ->
        u === v or Map.get(coloring, u) !== Map.get(coloring, v)
      end)
  end

  defp greedy_color_nif(mod, g, strategy, seed) do
    {_idx, csr} = Graph.to_csr(g)
    idx_to_v = csr.vertices

    case mod.nif_greedy_color(csr, strategy, seed) do
      {:error, reason} ->
        raise Grafi.NIFError, reason: reason

      {color_list, num_colors} ->
        colors =
          color_list
          |> Enum.with_index()
          |> Map.new(fn {c, idx} -> {elem(idx_to_v, idx), c} end)

        %{colors: colors, num_colors: num_colors}
    end
  end

  defp greedy_color_elixir(g, strategy, seed) do
    vs = Graph.vertices(g) |> Enum.sort()

    adj =
      Map.new(vs, fn v ->
        nbrs =
          (Graph.out_neighbors(g, v) ++ Graph.in_neighbors(g, v))
          |> Enum.reject(&(&1 === v))
          |> MapSet.new()

        {v, nbrs}
      end)

    degrees = Map.new(adj, fn {v, set} -> {v, MapSet.size(set)} end)

    colors =
      case strategy do
        :dsatur ->
          dsatur_elixir(vs, adj, degrees)

        :largest_first ->
          order = Enum.sort_by(vs, fn v -> {-Map.fetch!(degrees, v), v} end)
          color_in_order(order, adj)

        :smallest_last ->
          order = smallest_last_order(vs, adj, degrees)
          color_in_order(order, adj)

        :random ->
          state = :rand.seed_s(:exsss, {seed, seed + 1, seed + 2})
          {order, _} = shuffle(vs, state)
          color_in_order(order, adj)
      end

    num_colors =
      if map_size(colors) == 0, do: 0, else: (colors |> Map.values() |> Enum.max()) + 1

    %{colors: colors, num_colors: num_colors}
  end

  defp color_in_order(order, adj) do
    Enum.reduce(order, %{}, fn v, colors ->
      used =
        adj
        |> Map.fetch!(v)
        |> Enum.reduce(MapSet.new(), fn u, acc ->
          case Map.fetch(colors, u) do
            {:ok, c} -> MapSet.put(acc, c)
            :error -> acc
          end
        end)

      Map.put(colors, v, first_free_color(used, 0))
    end)
  end

  defp dsatur_elixir(vs, adj, degrees) do
    uncolored = MapSet.new(vs)
    nbr_colors = Map.new(vs, &{&1, MapSet.new()})
    dsatur_loop(uncolored, nbr_colors, adj, degrees, %{})
  end

  defp dsatur_loop(uncolored, nbr_colors, adj, degrees, colors) do
    if MapSet.size(uncolored) == 0 do
      colors
    else
      v =
        Enum.min_by(uncolored, fn u ->
          {-MapSet.size(Map.fetch!(nbr_colors, u)), -Map.fetch!(degrees, u), u}
        end)

      c = first_free_color(Map.fetch!(nbr_colors, v), 0)
      colors = Map.put(colors, v, c)
      uncolored = MapSet.delete(uncolored, v)

      nbr_colors =
        adj
        |> Map.fetch!(v)
        |> Enum.reduce(nbr_colors, fn u, acc ->
          if MapSet.member?(uncolored, u) do
            Map.update!(acc, u, &MapSet.put(&1, c))
          else
            acc
          end
        end)

      dsatur_loop(uncolored, nbr_colors, adj, degrees, colors)
    end
  end

  defp smallest_last_order(vs, adj, degrees) do
    remaining = MapSet.new(vs)
    peel_loop(remaining, degrees, adj, [])
  end

  defp peel_loop(remaining, degrees, adj, acc) do
    if MapSet.size(remaining) == 0 do
      acc
    else
      v = Enum.min_by(remaining, fn u -> {Map.fetch!(degrees, u), u} end)
      remaining = MapSet.delete(remaining, v)

      degrees =
        adj
        |> Map.fetch!(v)
        |> Enum.reduce(degrees, fn u, d ->
          if MapSet.member?(remaining, u), do: Map.update!(d, u, &(&1 - 1)), else: d
        end)

      peel_loop(remaining, degrees, adj, [v | acc])
    end
  end

  defp first_free_color(used, c) do
    if MapSet.member?(used, c), do: first_free_color(used, c + 1), else: c
  end

  defp shuffle(list, rng) do
    {keyed, rng} =
      Enum.map_reduce(list, rng, fn x, r ->
        {u, r} = :rand.uniform_s(r)
        {{u, x}, r}
      end)

    {keyed |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)), rng}
  end
end
