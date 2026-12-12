defmodule Grafi.Algo.Embedding do
  @moduledoc """
  Graph random walks (unbiased and Node2Vec biased `(p, q)`) and **FastRP**
  (Fast Random Projection) node embeddings, plus cosine similarity / distance
  and top-k search helpers over embedding vectors.

  ## FastRP (Chen et al., CIKM 2019)

  FastRP produces dense `dim`-dimensional vector embeddings per vertex purely
  through sparse Achlioptas random projection and multi-hop normalized
  adjacency propagation — no neural network training or GPU required. Nodes in
  the same community or with similar multi-hop neighborhoods receive vectors
  with high cosine similarity (low cosine distance), making FastRP ideal for
  downstream ML (e.g. `Nx` / `Scholar`), recommendation, and anomaly detection.
  """

  alias Grafi.{Graph, NIF}

  @type vertex :: Graph.vertex_id()
  @type embedding :: [float()]
  @type embeddings :: %{vertex() => embedding()}

  @doc """
  Generates random walks (unbiased or Node2Vec `(p, q)` biased) starting from
  `starts` (or all vertices when `:starts` is `nil`).

  ## Options

    * `:starts` — list of start vertices, or `nil` to walk from every vertex
      (default `nil`).
    * `:length` — number of vertices per walk (positive integer, default `10`).
    * `:walks_per_node` — number of walks per start vertex (positive integer,
      default `1`).
    * `:p` — Node2Vec return parameter `> 0.0` (default `1.0`). Smaller values
      increase backtracking to the previous vertex.
    * `:q` — Node2Vec in-out parameter `> 0.0` (default `1.0`). Smaller values
      bias walks outward (DFS-like); larger values keep walks local (BFS-like).
    * `:weighted` — sample transitions proportional to edge weights (default `false`).
    * `:seed` — non-negative integer RNG seed (default `0`).
    * `:engine` — `:auto | :nif | :rust | :elixir` (default `:auto`).

  Returns `[[vertex]]`. Raises `ArgumentError` for invalid options or unknown
  start vertices.

  ## Examples

      iex> g = Grafi.path_graph(4, type: :undirected)
      iex> walks = Grafi.Algo.Embedding.random_walks(g, starts: [0], length: 5, walks_per_node: 2, seed: 42)
      iex> {length(walks), Enum.all?(walks, &(length(&1) == 5 and hd(&1) == 0))}
      {2, true}
  """
  @spec random_walks(Graph.t(), keyword()) :: [[vertex()]]
  def random_walks(%Graph{} = g, opts \\ []) do
    opts =
      Keyword.validate!(opts,
        starts: nil,
        length: 10,
        walks_per_node: 1,
        p: 1.0,
        q: 1.0,
        weighted: false,
        seed: 0,
        engine: :auto
      )

    starts = opts[:starts]
    walk_len = opts[:length]
    walks_per = opts[:walks_per_node]
    p = to_pos_float!(opts[:p], :p)
    q = to_pos_float!(opts[:q], :q)
    weighted = opts[:weighted]
    seed = opts[:seed]

    validate_pos_int!(walk_len, :length)
    validate_pos_int!(walks_per, :walks_per_node)
    validate_bool!(weighted, :weighted)
    validate_non_neg_int!(seed, :seed)

    if starts != nil do
      unless is_list(starts) do
        raise ArgumentError, "expected :starts to be a list or nil, got: #{inspect(starts)}"
      end

      Enum.each(starts, fn s ->
        unless Graph.has_vertex?(g, s) do
          raise ArgumentError, "start vertex #{inspect(s)} is not in the graph"
        end
      end)
    end

    if Graph.empty?(g) or starts == [] do
      []
    else
      case NIF.engine(g, opts, engines: [:rust]) do
        {:native, mod} ->
          random_walks_nif(mod, g, starts, walk_len, walks_per, p, q, weighted, seed)

        :elixir ->
          random_walks_elixir(g, starts, walk_len, walks_per, p, q, weighted, seed)

        {:error, :nif_not_available} ->
          raise Grafi.NIFError, reason: :nif_not_available
      end
    end
  end

  @doc """
  Computes FastRP (Fast Random Projection) node embeddings for all vertices in `g`.

  ## Options

    * `:dim` — embedding dimension `1..4096` (default `64`).
    * `:iteration_weights` — non-empty list of numeric weights for each
      propagation hop `[w_1, w_2, ...]` (default `[0.0, 1.0, 1.0]`).
    * `:normalization_strength` — degree normalization exponent `beta`
      (default `-0.5`).
    * `:weighted` — weight neighbor propagation by edge weights (default `false`).
    * `:seed` — non-negative integer RNG seed (default `0`).
    * `:engine` — `:auto | :nif | :rust | :elixir` (default `:auto`).

  Returns `%{vertex => [float()]}`.

  ## Examples

      iex> g = Grafi.complete_graph(5, type: :undirected)
      iex> emb = Grafi.Algo.Embedding.fast_rp(g, dim: 16, seed: 42)
      iex> {map_size(emb), length(emb[0])}
      {5, 16}
  """
  @spec fast_rp(Graph.t(), keyword()) :: embeddings()
  def fast_rp(%Graph{} = g, opts \\ []) do
    opts =
      Keyword.validate!(opts,
        dim: 64,
        iteration_weights: [0.0, 1.0, 1.0],
        normalization_strength: -0.5,
        weighted: false,
        seed: 0,
        engine: :auto
      )

    dim = opts[:dim]
    iter_weights = opts[:iteration_weights]
    norm = opts[:normalization_strength]
    weighted = opts[:weighted]
    seed = opts[:seed]

    unless is_integer(dim) and dim >= 1 and dim <= 4096 do
      raise ArgumentError, "expected :dim to be an integer in 1..4096, got: #{inspect(dim)}"
    end

    unless is_list(iter_weights) and iter_weights != [] and
             Enum.all?(iter_weights, &is_number/1) do
      raise ArgumentError,
            "expected :iteration_weights to be a non-empty list of numbers, got: #{inspect(iter_weights)}"
    end

    unless is_number(norm) do
      raise ArgumentError,
            "expected :normalization_strength to be a number, got: #{inspect(norm)}"
    end

    validate_bool!(weighted, :weighted)
    validate_non_neg_int!(seed, :seed)

    iter_weights_f = Enum.map(iter_weights, &(&1 * 1.0))
    norm_f = norm * 1.0

    if Graph.empty?(g) do
      %{}
    else
      case NIF.engine(g, opts, engines: [:rust]) do
        {:native, mod} ->
          fast_rp_nif(mod, g, dim, iter_weights_f, norm_f, weighted, seed)

        :elixir ->
          fast_rp_elixir(g, dim, iter_weights_f, norm_f, weighted, seed)

        {:error, :nif_not_available} ->
          raise Grafi.NIFError, reason: :nif_not_available
      end
    end
  end

  @doc """
  Cosine similarity between two dense embedding vectors (`-1.0..1.0`, or `0.0`
  if either vector has zero norm).

  ## Examples

      iex> Float.round(Grafi.Algo.Embedding.similarity([1.0, 0.0], [1.0, 0.0]), 6)
      1.0
      iex> Float.round(Grafi.Algo.Embedding.similarity([1.0, 0.0], [0.0, 1.0]), 6)
      0.0
  """
  @spec similarity(embedding(), embedding()) :: float()
  def similarity(vec_a, vec_b) when is_list(vec_a) and is_list(vec_b) do
    {dot, na, nb} = dot_and_norms(vec_a, vec_b, 0.0, 0.0, 0.0)
    if na == 0.0 or nb == 0.0, do: 0.0, else: dot / :math.sqrt(na * nb)
  end

  @doc """
  Cosine distance (`1.0 - similarity(vec_a, vec_b)`) between two dense
  embedding vectors (`0.0..2.0`).

  ## Examples

      iex> Float.round(Grafi.Algo.Embedding.distance([1.0, 0.0], [1.0, 0.0]), 6)
      0.0
      iex> Float.round(Grafi.Algo.Embedding.distance([1.0, 0.0], [0.0, 1.0]), 6)
      1.0
  """
  @spec distance(embedding(), embedding()) :: float()
  def distance(vec_a, vec_b), do: 1.0 - similarity(vec_a, vec_b)

  @doc """
  Returns the top `k` vertices in `embeddings` closest to `vertex` by cosine
  similarity (default `metric: :similarity`, descending) or cosine distance
  (`metric: :distance`, ascending).

  ## Options

    * `:metric` — `:similarity` (default, descending) or `:distance` (ascending).
    * `:exclude` — enumerable of vertices to skip (default `[vertex]`).
  """
  @spec top_k(embeddings(), vertex(), non_neg_integer(), keyword()) :: [{vertex(), float()}]
  def top_k(embeddings, vertex, k, opts \\ [])
      when is_map(embeddings) and is_integer(k) and k >= 0 do
    opts = Keyword.validate!(opts, metric: :similarity, exclude: [vertex])
    metric = opts[:metric]

    unless metric in [:similarity, :distance] do
      raise ArgumentError,
            "expected :metric to be :similarity or :distance, got: #{inspect(metric)}"
    end

    target =
      case Map.fetch(embeddings, vertex) do
        {:ok, v} -> v
        :error -> raise ArgumentError, "vertex #{inspect(vertex)} not found in embeddings"
      end

    if k == 0 do
      []
    else
      excluded = MapSet.new(opts[:exclude])

      scored =
        for {u, vec} <- embeddings, not MapSet.member?(excluded, u) do
          sim = similarity(target, vec)
          score = if metric == :similarity, do: sim, else: 1.0 - sim
          {u, score}
        end

      sorter =
        if metric == :similarity do
          fn {u1, s1}, {u2, s2} -> if s1 == s2, do: u1 <= u2, else: s1 >= s2 end
        else
          fn {u1, d1}, {u2, d2} -> if d1 == d2, do: u1 <= u2, else: d1 <= d2 end
        end

      scored |> Enum.sort(sorter) |> Enum.take(k)
    end
  end

  # ── NIF paths ─────────────────────────────────────────────────────────

  defp random_walks_nif(mod, g, starts, walk_len, walks_per, p, q, weighted, seed) do
    {v_to_idx, csr} = Graph.to_csr(g)
    idx_to_v = csr.vertices

    start_indices =
      if starts == nil do
        []
      else
        Enum.map(starts, &Map.fetch!(v_to_idx, &1))
      end

    case mod.nif_random_walks(csr, start_indices, walk_len, walks_per, p, q, weighted, seed) do
      {:error, :negative_weight} ->
        raise ArgumentError, "weighted random walks require non-negative edge weights"

      {:error, reason} ->
        raise Grafi.NIFError, reason: reason

      walks ->
        Enum.map(walks, fn w -> Enum.map(w, &elem(idx_to_v, &1)) end)
    end
  end

  defp fast_rp_nif(mod, g, dim, iter_weights, norm, weighted, seed) do
    {_idx, csr} = Graph.to_csr(g)
    idx_to_v = csr.vertices

    case mod.nif_fast_rp(csr, dim, iter_weights, norm, weighted, seed) do
      {:error, :negative_weight} ->
        raise ArgumentError, "weighted fast_rp requires non-negative edge weights"

      {:error, reason} ->
        raise Grafi.NIFError, reason: reason

      bin when is_binary(bin) ->
        row_bytes = dim * 8
        n = tuple_size(idx_to_v)

        for idx <- 0..(n - 1), into: %{} do
          row_bin = binary_part(bin, idx * row_bytes, row_bytes)
          vec = for <<f::float-native-64 <- row_bin>>, do: f
          {elem(idx_to_v, idx), vec}
        end
    end
  end

  # ── Pure Elixir fallbacks ─────────────────────────────────────────────

  defp random_walks_elixir(g, starts, walk_len, walks_per, p, q, weighted, seed) do
    if weighted do
      Enum.each(Graph.edges(g), fn e ->
        if e.weight < 0 do
          raise ArgumentError, "weighted random walks require non-negative edge weights"
        end
      end)
    end

    vs = Graph.vertices(g) |> Enum.sort()
    start_list = starts || vs

    adj =
      Map.new(vs, fn v ->
        entries =
          for {to, el} <- Map.get(g.out_edges, v, %{}),
              e <- el do
            {to, if(weighted, do: e.weight * 1.0, else: 1.0)}
          end
          |> Enum.sort_by(&elem(&1, 0))

        {v, entries}
      end)

    nbr_sets = Map.new(adj, fn {v, entries} -> {v, MapSet.new(entries, &elem(&1, 0))} end)
    rng = :rand.seed_s(:exsss, {seed, seed + 17, seed + 31})
    unbiased? = abs(p - 1.0) < 1.0e-12 and abs(q - 1.0) < 1.0e-12

    {walks, _rng} =
      Enum.reduce(1..walks_per, {[], rng}, fn _, {acc, r} ->
        Enum.reduce(start_list, {acc, r}, fn s, {w_acc, r2} ->
          {walk, r3} =
            do_walk(s, nil, walk_len - 1, [s], adj, nbr_sets, p, q, unbiased?, weighted, r2)

          {[Enum.reverse(walk) | w_acc], r3}
        end)
      end)

    Enum.reverse(walks)
  end

  defp do_walk(_curr, _prev, 0, acc, _adj, _sets, _p, _q, _unb, _w, rng), do: {acc, rng}

  defp do_walk(curr, prev, rem, acc, adj, sets, p, q, unbiased?, weighted, rng) do
    case Map.get(adj, curr, []) do
      [] ->
        {acc, rng}

      entries ->
        {next_v, rng} =
          if unbiased? and not weighted do
            {u, rng} = :rand.uniform_s(length(entries), rng)
            {elem(Enum.at(entries, u - 1), 0), rng}
          else
            prev_set = if prev != nil and not unbiased?, do: Map.get(sets, prev, MapSet.new())

            {cum, total} =
              Enum.map_reduce(entries, 0.0, fn {x, ew}, tot ->
                bias =
                  cond do
                    unbiased? or prev == nil -> 1.0
                    x === prev -> 1.0 / p
                    MapSet.member?(prev_set, x) -> 1.0
                    true -> 1.0 / q
                  end

                nt = tot + ew * bias
                {{x, nt}, nt}
              end)

            if total <= 0.0 do
              {:stop, rng}
            else
              {u, rng} = :rand.uniform_s(rng)
              target = u * total

              {chosen, _} =
                Enum.find(cum, List.last(cum), fn {_x, c} -> c >= target end)

              {chosen, rng}
            end
          end

        case next_v do
          :stop -> {acc, rng}
          v -> do_walk(v, curr, rem - 1, [v | acc], adj, sets, p, q, unbiased?, weighted, rng)
        end
    end
  end

  defp fast_rp_elixir(g, dim, iter_weights, norm, weighted, seed) do
    if weighted do
      Enum.each(Graph.edges(g), fn e ->
        if e.weight < 0 do
          raise ArgumentError, "weighted fast_rp requires non-negative edge weights"
        end
      end)
    end

    vs = Graph.vertices(g) |> Enum.sort()
    zero_vec = List.duplicate(0.0, dim)

    adj =
      Map.new(vs, fn v ->
        entries =
          for {to, el} <- Map.get(g.out_edges, v, %{}),
              e <- el do
            {to, if(weighted, do: e.weight * 1.0, else: 1.0)}
          end

        {v, entries}
      end)

    deg =
      Map.new(adj, fn {v, entries} ->
        {v, Enum.reduce(entries, 0.0, fn {_, w}, acc -> acc + w end)}
      end)

    base_scale = :math.sqrt(3.0 / dim)
    rng = :rand.seed_s(:exsss, {seed, seed + 13, seed + 29})

    {curr, _rng} =
      Enum.reduce(vs, {%{}, rng}, fn v, {acc, r} ->
        dv = Map.fetch!(deg, v)

        if dv <= 0.0 do
          {Map.put(acc, v, zero_vec), r}
        else
          scale = base_scale * :math.pow(dv, norm)

          {vec, r2} =
            Enum.map_reduce(1..dim, r, fn _, r_in ->
              {d, r_out} = :rand.uniform_s(6, r_in)

              val =
                case d do
                  1 -> scale
                  2 -> -scale
                  _ -> 0.0
                end

              {val, r_out}
            end)

          {Map.put(acc, v, vec), r2}
        end
      end)

    init_emb = Map.new(vs, &{&1, zero_vec})

    {_final_curr, emb} =
      Enum.reduce(iter_weights, {curr, init_emb}, fn iter_w, {cur_map, emb_map} ->
        next_map =
          Map.new(vs, fn v ->
            dv = Map.fetch!(deg, v)

            if dv <= 0.0 do
              {v, zero_vec}
            else
              inv_d = 1.0 / dv

              summed =
                adj
                |> Map.fetch!(v)
                |> Enum.reduce(zero_vec, fn {u, ew}, acc ->
                  factor = ew * inv_d
                  add_scaled(acc, Map.fetch!(cur_map, u), factor)
                end)

              {v, l2_normalize(summed)}
            end
          end)

        emb_map =
          if iter_w == 0.0 do
            emb_map
          else
            Map.new(vs, fn v ->
              {v, add_scaled(Map.fetch!(emb_map, v), Map.fetch!(next_map, v), iter_w)}
            end)
          end

        {next_map, emb_map}
      end)

    emb
  end

  defp add_scaled(a, b, s), do: Enum.zip_with(a, b, fn x, y -> x + s * y end)

  defp l2_normalize(vec) do
    norm_sq = Enum.reduce(vec, 0.0, fn x, acc -> acc + x * x end)

    if norm_sq > 0.0 do
      inv = 1.0 / :math.sqrt(norm_sq)
      Enum.map(vec, &(&1 * inv))
    else
      vec
    end
  end

  defp dot_and_norms([], [], dot, na, nb), do: {dot, na, nb}

  defp dot_and_norms([a | ra], [b | rb], dot, na, nb) do
    dot_and_norms(ra, rb, dot + a * b, na + a * a, nb + b * b)
  end

  defp dot_and_norms(_, _, _, _, _) do
    raise ArgumentError, "embedding vectors must have the same dimension"
  end

  defp validate_pos_int!(v, _name) when is_integer(v) and v > 0, do: :ok

  defp validate_pos_int!(v, name),
    do: raise(ArgumentError, "expected :#{name} to be a positive integer, got: #{inspect(v)}")

  defp validate_non_neg_int!(v, _name) when is_integer(v) and v >= 0, do: :ok

  defp validate_non_neg_int!(v, name),
    do: raise(ArgumentError, "expected :#{name} to be a non-negative integer, got: #{inspect(v)}")

  defp validate_bool!(v, _name) when is_boolean(v), do: :ok

  defp validate_bool!(v, name),
    do: raise(ArgumentError, "expected :#{name} to be a boolean, got: #{inspect(v)}")

  defp to_pos_float!(v, _name) when is_number(v) and v > 0, do: v * 1.0

  defp to_pos_float!(v, name),
    do: raise(ArgumentError, "expected :#{name} to be a positive number, got: #{inspect(v)}")
end
