# Graph-to-ML Feature Pipeline: FastRP Embeddings & Node2Vec Random Walks
#
# Run with: mix run examples/graph_ml_fastrp.exs
#
# Demonstrates:
#   - `Grafi.fast_rp/2` (Fast Random Projection dense node embeddings in Rust)
#   - `Grafi.embedding_similarity/2`, `Grafi.embedding_distance/2`, `Grafi.embedding_top_k/4`
#   - `Grafi.random_walks/2` comparing BFS-biased (q > 1) vs DFS-biased (q < 1) Node2Vec walks

alias Grafi.Graph

# Build a 3-cluster product co-view graph (Electronics, Outdoor, Kitchen) with weak cross-links
cluster_edges = fn prefix, count ->
  nodes = for i <- 1..count, do: "#{prefix}_#{i}"
  for u <- nodes, v <- nodes, u < v, do: {u, v, weight: 1.0}
end

g =
  Graph.new(type: :undirected)
  |> Graph.add_edges(cluster_edges.("elec", 8))
  |> Graph.add_edges(cluster_edges.("out", 8))
  |> Graph.add_edges(cluster_edges.("kit", 8))
  # Weak bridges between categories (e.g. solar powerbank bridges Electronics <-> Outdoor)
  |> Graph.add_edges([
    {"elec_8", "out_1", weight: 1.0},
    {"out_8", "kit_1", weight: 1.0},
    {"kit_8", "elec_1", weight: 1.0}
  ])

IO.puts("=== 1. FastRP Dense Node Embeddings (dim: 64) ===")
{us, emb} = :timer.tc(fn -> Grafi.fast_rp(g, dim: 64, seed: 42) end)

IO.puts(
  "  Embedded #{map_size(emb)} nodes into #{length(emb["elec_1"])}D vectors in #{Float.round(us / 1000, 2)} ms"
)

same_sim = Grafi.embedding_similarity(emb["elec_2"], emb["elec_3"])
cross_sim = Grafi.embedding_similarity(emb["elec_2"], emb["kit_4"])
same_dist = Grafi.embedding_distance(emb["elec_2"], emb["elec_3"])

IO.puts(
  "  Intra-cluster cosine sim(elec_2, elec_3) = #{Float.round(same_sim, 4)} (distance = #{Float.round(same_dist, 4)})"
)

IO.puts("  Cross-cluster cosine sim(elec_2, kit_4)  = #{Float.round(cross_sim, 4)}")

IO.puts("\n=== 2. Top-5 Nearest Neighbors in Embedding Space for elec_2 ===")

for {item, dist} <- Grafi.embedding_top_k(emb, "elec_2", 5, metric: :distance) do
  IO.puts("  #{String.pad_trailing(item, 10)} cosine_distance = #{Float.round(dist, 4)}")
end

IO.puts("\n=== 3. Node2Vec Biased Random Walks from bridge node elec_8 ===")
# High q=4.0 keeps walks local (BFS-like); low q=0.25 pushes walks outward (DFS-like)
bfs_walks =
  Grafi.random_walks(g, starts: ["elec_8"], length: 8, walks_per_node: 20, p: 1.0, q: 4.0, seed: 7)

dfs_walks =
  Grafi.random_walks(g, starts: ["elec_8"], length: 8, walks_per_node: 20, p: 1.0, q: 0.25, seed: 7)

cross_rate = fn walks ->
  crossed = Enum.count(walks, fn w -> Enum.any?(w, &String.starts_with?(&1, "out_")) end)
  Float.round(100.0 * crossed / length(walks), 1)
end

IO.puts("  BFS-biased walks (q=4.0)  reaching Outdoor cluster: #{cross_rate.(bfs_walks)}%")
IO.puts("  DFS-biased walks (q=0.25) reaching Outdoor cluster: #{cross_rate.(dfs_walks)}%")
IO.puts("  Sample DFS walk: #{Enum.join(hd(dfs_walks), " -> ")}")
