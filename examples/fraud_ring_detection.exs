# fraud_ring_detection.exs — detecting collusion rings & propagating risk scores.
#
# Builds a bipartite account <-> shared-entity (device / IP / payout bank) graph,
# projects it onto accounts, then applies:
#   1. Maximal cliques (`maximal_cliques/2`) to expose tightly-knit collusion rings
#   2. Personalized PageRank from known confirmed fraudsters (guilt-by-association risk)
#   3. Cosine distance (`top_k_nearest/4`) to surface accounts sharing the same infrastructure
#   4. Bridges & articulation points (`bridges/1`, `articulation_points/1`) for mule relays
#   5. 2-hop `ego_graph/3` around a flagged account for investigator triage
#
# Run with: mix run examples/fraud_ring_detection.exs

links = [
  # Ring A: 4 accounts sharing a burner device, VPN exit IP, and payout bank
  {{:acct, "acc_01"}, {:dev, "dev_burner_1"}},
  {{:acct, "acc_02"}, {:dev, "dev_burner_1"}},
  {{:acct, "acc_03"}, {:dev, "dev_burner_1"}},
  {{:acct, "acc_04"}, {:dev, "dev_burner_1"}},
  {{:acct, "acc_01"}, {:ip, "198.51.100.7"}},
  {{:acct, "acc_02"}, {:ip, "198.51.100.7"}},
  {{:acct, "acc_03"}, {:ip, "198.51.100.7"}},
  {{:acct, "acc_02"}, {:bank, "bank_offshore_9"}},
  {{:acct, "acc_04"}, {:bank, "bank_offshore_9"}},
  # Mule relay acc_04 also touches Ring B via a second shared bank
  {{:acct, "acc_04"}, {:bank, "bank_mule_2"}},
  {{:acct, "acc_05"}, {:bank, "bank_mule_2"}},
  {{:acct, "acc_05"}, {:dev, "dev_burner_2"}},
  {{:acct, "acc_06"}, {:dev, "dev_burner_2"}},
  {{:acct, "acc_07"}, {:dev, "dev_burner_2"}},
  # Legitimate isolated / small family accounts
  {{:acct, "legit_1"}, {:ip, "203.0.113.10"}},
  {{:acct, "legit_2"}, {:ip, "203.0.113.10"}},
  {{:acct, "legit_3"}, {:dev, "dev_home_3"}}
]

bipartite = Grafi.new(type: :undirected) |> Grafi.add_edges(links)
accounts = for {:acct, _} = a <- Grafi.vertices(bipartite), do: a
acct_graph = Grafi.bipartite_projection(bipartite, accounts)

IO.puts(
  "Entity graph: #{Grafi.num_vertices(bipartite)} nodes | Account projection: #{Grafi.num_vertices(acct_graph)} accounts, #{Grafi.num_edges(acct_graph)} shared-infra links\n"
)

# 1. Tightly-knit collusion rings via maximal cliques (size >= 3)
rings =
  acct_graph
  |> Grafi.maximal_cliques()
  |> Enum.filter(&(MapSet.size(&1) >= 3))
  |> Enum.sort_by(&(-MapSet.size(&1)))

IO.puts("1. Suspected collusion rings (maximal cliques of size >= 3):")

for {ring, idx} <- Enum.with_index(rings, 1) do
  names = for {:acct, id} <- Enum.sort(MapSet.to_list(ring)), do: id
  IO.puts("   Ring #{idx} (#{length(names)} accounts): #{Enum.join(names, ", ")}")
end

# 2. Guilt-by-association risk propagation (Personalized PageRank from confirmed fraudster acc_01)
flagged = {:acct, "acc_01"}

risk_scores =
  bipartite
  |> Grafi.personalized_pagerank(flagged, damping: 0.85)
  |> Enum.filter(fn {v, s} -> match?({:acct, _}, v) and v != flagged and s > 0.0 end)
  |> Enum.sort_by(fn {v, s} -> {-s, v} end)

IO.puts("\n2. Risk propagation from confirmed fraudster acc_01 (Personalized PageRank):")

for {{:acct, id}, score} <- risk_scores do
  IO.puts("   #{String.pad_trailing(id, 10)} risk=#{:io_lib.format("~.4f", [score])}")
end

# 3. Infrastructure-overlap nearest accounts via cosine distance on the bipartite graph
IO.puts("\n3. Accounts with closest shared infrastructure to acc_01 (cosine distance):")

for {{:acct, id}, dist} <- Grafi.top_k_nearest(bipartite, flagged, 5, weighted: false) do
  IO.puts("   #{String.pad_trailing(id, 10)} cos_dist=#{:io_lib.format("~.4f", [dist])}")
end

# 4. Mule relays (articulation points & bridges in the account projection)
mules = for {:acct, id} <- Enum.sort(MapSet.to_list(Grafi.articulation_points(acct_graph))), do: id
IO.puts("\n4. Key mule relay accounts (articulation points): #{Enum.join(mules, ", ")}")

# 5. Investigator 2-hop ego graph around acc_04 (the mule connecting Ring A and Ring B)
ego = Grafi.ego_graph(bipartite, {:acct, "acc_04"}, radius: 2)

IO.puts(
  "\n5. 2-hop investigator ego graph around acc_04: #{Grafi.num_vertices(ego)} nodes, #{Grafi.num_edges(ego)} links"
)
