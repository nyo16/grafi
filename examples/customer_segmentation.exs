# customer_segmentation.exs — audience segmentation & look-alike targeting.
#
# Shows how to segment customers from a behavioral similarity / interaction graph:
#   1. Multi-resolution Leiden sweep evaluated with `modularity/2` & `conductance/2`
#   2. Overlapping segment discovery with `slpa/2` (cross-segment bridge accounts)
#   3. Loyal core identification with `core_numbers/1` & `k_core/2`
#   4. Look-alike audience expansion via weighted `cosine_distance/3` & `top_k_nearest/4`
#
# Run with: mix run examples/customer_segmentation.exs

# Weighted co-activity network among 14 accounts across 3 natural segments:
#   - Enterprise SaaS (e1..e5)
#   - Indie Builders (i1..i4)
#   - Agency Partners (a1..a4)
#   - Bridge power-user "bridge_pro" active in both Enterprise and Indie
edges = [
  # Enterprise clique (strong weights)
  {"e1", "e2", weight: 5.0},
  {"e1", "e3", weight: 4.5},
  {"e1", "e4", weight: 4.0},
  {"e1", "e5", weight: 4.0},
  {"e2", "e3", weight: 5.0},
  {"e2", "e4", weight: 4.5},
  {"e2", "e5", weight: 4.0},
  {"e3", "e4", weight: 4.5},
  {"e3", "e5", weight: 4.5},
  {"e4", "e5", weight: 5.0},
  # Indie clique
  {"i1", "i2", weight: 4.0},
  {"i1", "i3", weight: 4.5},
  {"i1", "i4", weight: 4.0},
  {"i2", "i3", weight: 4.5},
  {"i2", "i4", weight: 4.0},
  {"i3", "i4", weight: 5.0},
  # Agency clique
  {"a1", "a2", weight: 5.0},
  {"a1", "a3", weight: 4.5},
  {"a1", "a4", weight: 4.0},
  {"a2", "a3", weight: 4.5},
  {"a2", "a4", weight: 4.5},
  {"a3", "a4", weight: 5.0},
  # Cross-segment bridges
  {"bridge_pro", "e1", weight: 3.5},
  {"bridge_pro", "e2", weight: 3.5},
  {"bridge_pro", "e3", weight: 3.5},
  {"bridge_pro", "i1", weight: 3.5},
  {"bridge_pro", "i2", weight: 3.5},
  {"bridge_pro", "i3", weight: 3.5},
  {"i4", "a1", weight: 1.0}
]

g = Grafi.new(type: :undirected) |> Grafi.add_edges(edges)

IO.puts(
  "Customer network: #{Grafi.num_vertices(g)} accounts, #{Grafi.num_edges(g)} weighted links\n"
)

# 1. Multi-resolution Leiden sweep — pick resolution maximizing modularity Q
IO.puts("1. Multi-resolution Leiden sweep (selecting best granularity via modularity):")

if Grafi.NIF.available?() do
  candidates =
    for res <- [0.5, 1.0, 1.5, 2.0] do
      {:ok, r} = Grafi.leiden(g, resolution: res)
      q = Grafi.modularity(g, r.membership)

      IO.puts(
        "   resolution=#{res} -> #{r.n_communities} segments, modularity Q=#{:io_lib.format("~.4f", [q])}"
      )

      {res, q, r}
    end

  {best_res, _q, best} = Enum.max_by(candidates, &elem(&1, 1))
  IO.puts("\n   Selected resolution=#{best_res} segment breakdown (conductance: lower = tighter):")

  for {cid, members} <- Enum.sort_by(best.communities, &elem(&1, 0)) do
    phi = Grafi.conductance(g, members)

    IO.puts(
      "     Segment #{cid} (phi=#{:io_lib.format("~.4f", [phi])}): #{Enum.join(Enum.sort(members), ", ")}"
    )
  end
else
  IO.puts("   (Leiden requires a native NIF; skipped)")
end

# 2. Overlapping segmentation via SLPA — spots cross-segment accounts
IO.puts("\n2. Overlapping segments (SLPA):")
{:ok, slpa} = Grafi.slpa(g, iterations: 50, threshold: 0.15, seed: 42)

for {cid, members} <- Enum.sort_by(slpa.communities, &elem(&1, 0)) do
  IO.puts("   Cluster #{cid}: #{Enum.join(Enum.sort(members), ", ")}")
end

IO.puts("   Cross-segment bridge accounts: #{Enum.join(slpa.overlapping_vertices, ", ")}")

# 3. Core loyalists via k-core decomposition
degen = Grafi.degeneracy(g)
core = Grafi.k_core(g, degen)

IO.puts(
  "\n3. Core loyalist ring (degeneracy k=#{degen}): #{Enum.join(Enum.sort(Grafi.vertices(core)), ", ")}"
)

# 4. Look-alike targeting using weighted cosine distance
seed_customer = "e4"

IO.puts(
  "\n4. Closest look-alikes to \"#{seed_customer}\" (cosine distance, including direct neighbors):"
)

for {other, dist} <-
      Grafi.top_k_nearest(g, seed_customer, 5, weighted: true, exclude_neighbors: false) do
  IO.puts("   #{String.pad_trailing(other, 12)} cos_dist=#{:io_lib.format("~.4f", [dist])}")
end
