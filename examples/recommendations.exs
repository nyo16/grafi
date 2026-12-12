# recommendations.exs — graph-based recommendations & overlapping clustering.
#
# Shows four complementary techniques on a weighted user–item bipartite graph:
#   1. Personalized PageRank  — multi-hop recommendations for a user
#   2. Weighted Cosine top-k  — "similar users" and "similar items" (2-hop, O(deg))
#   3. Leiden + modularity/conductance — hard interest clusters & quality metrics
#   4. SLPA overlapping communities    — spotting multi-interest bridge users
#   5. Ego graph                       — inspecting a user's local neighborhood
#
# Run with: mix run examples/recommendations.exs

# Weighted user -> book ratings (1.0 .. 5.0) across three reading tastes:
# Elixir/BEAM, Systems/Rust, and ML/Data, plus a bridge reader ("Dana").
interactions = [
  # Elixir / BEAM readers
  {{:user, "Alice"}, {:book, "Elixir in Action"}, weight: 5.0},
  {{:user, "Alice"}, {:book, "Designing Elixir Systems"}, weight: 5.0},
  {{:user, "Alice"}, {:book, "Programming Phoenix LiveView"}, weight: 4.0},
  {{:user, "Bob"}, {:book, "Elixir in Action"}, weight: 5.0},
  {{:user, "Bob"}, {:book, "Designing Elixir Systems"}, weight: 4.5},
  {{:user, "Bob"}, {:book, "Programming Phoenix LiveView"}, weight: 4.0},
  {{:user, "Bob"}, {:book, "Concurrent Data Processing"}, weight: 5.0},
  {{:user, "Carol"}, {:book, "Elixir in Action"}, weight: 4.5},
  {{:user, "Carol"}, {:book, "Concurrent Data Processing"}, weight: 4.5},
  {{:user, "Carol"}, {:book, "Metaprogramming Elixir"}, weight: 5.0},
  # Bridge reader (Elixir + Rust)
  {{:user, "Dana"}, {:book, "Elixir in Action"}, weight: 5.0},
  {{:user, "Dana"}, {:book, "Concurrent Data Processing"}, weight: 4.0},
  {{:user, "Dana"}, {:book, "The Rust Programming Language"}, weight: 5.0},
  {{:user, "Dana"}, {:book, "Programming Rust"}, weight: 5.0},
  # Systems / Rust readers
  {{:user, "Eve"}, {:book, "The Rust Programming Language"}, weight: 5.0},
  {{:user, "Eve"}, {:book, "Programming Rust"}, weight: 5.0},
  {{:user, "Eve"}, {:book, "Rust Atomics and Locks"}, weight: 5.0},
  {{:user, "Frank"}, {:book, "The Rust Programming Language"}, weight: 4.5},
  {{:user, "Frank"}, {:book, "Programming Rust"}, weight: 4.5},
  {{:user, "Frank"}, {:book, "Rust Atomics and Locks"}, weight: 4.5},
  {{:user, "Frank"}, {:book, "Zero To Production in Rust"}, weight: 5.0},
  {{:user, "Ivan"}, {:book, "The Rust Programming Language"}, weight: 5.0},
  {{:user, "Ivan"}, {:book, "Programming Rust"}, weight: 5.0},
  {{:user, "Ivan"}, {:book, "Zero To Production in Rust"}, weight: 4.5},
  # ML / Data readers
  {{:user, "Grace"}, {:book, "Deep Learning"}, weight: 5.0},
  {{:user, "Grace"}, {:book, "Designing ML Systems"}, weight: 5.0},
  {{:user, "Grace"}, {:book, "Hands-On Machine Learning"}, weight: 4.5},
  {{:user, "Henry"}, {:book, "Deep Learning"}, weight: 4.5},
  {{:user, "Henry"}, {:book, "Designing ML Systems"}, weight: 5.0},
  {{:user, "Henry"}, {:book, "Hands-On Machine Learning"}, weight: 5.0},
  {{:user, "Henry"}, {:book, "Practical MLOps"}, weight: 4.0},
  {{:user, "Judy"}, {:book, "Deep Learning"}, weight: 5.0},
  {{:user, "Judy"}, {:book, "Designing ML Systems"}, weight: 4.5},
  {{:user, "Judy"}, {:book, "Practical MLOps"}, weight: 5.0}
]

g =
  Grafi.new(type: :undirected)
  |> Grafi.add_edges(interactions)

IO.puts(
  "Bipartite graph: #{Grafi.num_vertices(g)} nodes, #{Grafi.num_edges(g)} weighted ratings\n"
)

# 1. Personalized PageRank recommendations for Alice
alice = {:user, "Alice"}
already_read = g |> Grafi.neighbors(alice) |> MapSet.new()

ppr_recs =
  g
  |> Grafi.personalized_pagerank(alice, damping: 0.85)
  |> Enum.filter(fn {v, _score} ->
    match?({:book, _}, v) and not MapSet.member?(already_read, v)
  end)
  |> Enum.sort_by(fn {v, score} -> {-score, v} end)
  |> Enum.take(4)

IO.puts("1. Personalized PageRank — Top book recommendations for Alice:")

for {{:book, title}, score} <- ppr_recs do
  IO.puts("   #{String.pad_trailing(title, 32)} score=#{:io_lib.format("~.4f", [score])}")
end

# 2. Weighted Cosine similarity & Cosine distance (2-hop, O(deg))
IO.puts("\n2. Weighted Cosine similarity & distance (2-hop, O(deg)):")
IO.puts("   Nearest users to Alice (cosine distance, 0.0 = identical):")

for {{:user, name}, dist} <- Grafi.top_k_nearest(g, alice, 3, weighted: true) do
  IO.puts(
    "     #{String.pad_trailing(name, 10)} cos_dist=#{:io_lib.format("~.4f", [dist])}  (cos_sim=#{:io_lib.format("~.4f", [1.0 - dist])})"
  )
end

target_book = {:book, "Elixir in Action"}
IO.puts("   Nearest books to \"Elixir in Action\" (cosine distance):")

for {{:book, title}, dist} <- Grafi.top_k_nearest(g, target_book, 3, weighted: true) do
  IO.puts(
    "     #{String.pad_trailing(title, 32)} cos_dist=#{:io_lib.format("~.4f", [dist])}"
  )
end

# 3. Hard clustering (Leiden) + modularity & conductance quality metrics
IO.puts("\n3. Cluster detection (Leiden) & quality metrics:")

case Grafi.leiden(g) do
  {:ok, %{membership: membership, communities: comms}} ->
    q = Grafi.modularity(g, membership)
    IO.puts("   Communities: #{map_size(comms)}, modularity Q = #{:io_lib.format("~.4f", [q])}")

    for {cid, members} <- Enum.sort_by(comms, &elem(&1, 0)) do
      phi = Grafi.conductance(g, members)
      users = for {:user, u} <- Enum.sort(members), do: u

      IO.puts(
        "   Cluster #{cid} (conductance=#{:io_lib.format("~.4f", [phi])}): users=#{Enum.join(users, ", ")}"
      )
    end

  {:error, :nif_not_available} ->
    IO.puts("   (Leiden requires a native NIF; skipped)")
end

# 4. Overlapping communities (SLPA) on the user co-reading projection —
#    projects users who share books, so bridge readers like Dana span both clusters.
IO.puts("\n4. Overlapping user communities (bipartite projection + SLPA):")
users = for {:user, _} = u <- Grafi.vertices(g), do: u
user_graph = Grafi.bipartite_projection(g, users)
{:ok, slpa} = Grafi.slpa(user_graph, iterations: 50, threshold: 0.15, seed: 42)
IO.puts("   User communities found: #{slpa.n_communities}")

for {cid, members} <- Enum.sort_by(slpa.communities, &elem(&1, 0)) do
  names = for {:user, u} <- Enum.sort(members), do: u
  IO.puts("   Cluster #{cid}: #{Enum.join(names, ", ")}")
end

overlap_names = for {:user, u} <- slpa.overlapping_vertices, do: u
IO.puts("   Overlapping bridge users: #{Enum.join(overlap_names, ", ")}")

# 5. Ego graph — Alice's 2-hop neighborhood (her books + readers of those books)
ego = Grafi.ego_graph(g, alice, radius: 2)

IO.puts(
  "\n5. Alice's 2-hop ego graph: #{Grafi.num_vertices(ego)} nodes, #{Grafi.num_edges(ego)} edges"
)
