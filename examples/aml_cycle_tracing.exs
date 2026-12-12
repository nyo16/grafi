# Anti-Money Laundering (AML) Loop & Motif Detection
#
# Run with: mix run examples/aml_cycle_tracing.exs
#
# Demonstrates:
#   - `Grafi.simple_cycles/2` (Johnson's elementary cycles, bounded by hop length)
#   - `Grafi.all_simple_paths/4` (multi-hop fund tracing with hop cutoff)
#   - Attributed VF2 `Grafi.subgraph_isomorphism/3` (`:node_match` & `:edge_match`)
#   - `Grafi.strongly_connected_components/1` and `Grafi.ego_graph/3`

alias Grafi.Graph

# Directed wire-transfer ledger: vertices carry entity types (:customer, :shell, :exchange)
# and edges carry USD amounts + channel labels (:wire, :ach).
ledger =
  Graph.new(type: :directed)
  |> Graph.add_vertex("acct_alice", label: :customer)
  |> Graph.add_vertex("acct_bob", label: :customer)
  |> Graph.add_vertex("shell_cyprus", label: :shell)
  |> Graph.add_vertex("shell_panama", label: :shell)
  |> Graph.add_vertex("shell_cayman", label: :shell)
  |> Graph.add_vertex("exch_alpha", label: :exchange)
  |> Graph.add_vertex("merchant_retail", label: :merchant)
  |> Graph.add_edges([
    # Suspicious round-tripping loop 1: alice -> cyprus -> panama -> alice
    {"acct_alice", "shell_cyprus", weight: 95_000.0, label: :wire},
    {"shell_cyprus", "shell_panama", weight: 93_500.0, label: :wire},
    {"shell_panama", "acct_alice", weight: 91_000.0, label: :wire},
    # Secondary layering loop 2: panama -> cayman -> cyprus
    {"shell_panama", "shell_cayman", weight: 45_000.0, label: :wire},
    {"shell_cayman", "shell_cyprus", weight: 44_200.0, label: :wire},
    # Exit paths to exchange
    {"shell_cayman", "exch_alpha", weight: 40_000.0, label: :wire},
    {"acct_alice", "exch_alpha", weight: 12_000.0, label: :wire},
    # Normal retail traffic
    {"acct_bob", "merchant_retail", weight: 85.0, label: :ach},
    {"merchant_retail", "exch_alpha", weight: 1_200.0, label: :ach}
  ])

IO.puts("=== 1. Elementary Round-Tripping Loops (simple_cycles, max_length: 5) ===")
cycles = Grafi.simple_cycles(ledger, max_length: 5)

for cy <- cycles do
  IO.puts("  LOOP (#{length(cy)} hops): #{Enum.join(cy ++ [hd(cy)], " -> ")}")
end

IO.puts("\n=== 2. Strongly Connected Laundering Clusters ===")

ledger
|> Grafi.strongly_connected_components()
|> Enum.filter(&(length(&1) > 1))
|> Enum.each(fn scc ->
  IO.puts("  SCC (#{length(scc)} entities): #{inspect(scc)}")
end)

IO.puts("\n=== 3. Fund Tracing: All Simple Paths acct_alice -> exch_alpha (cutoff: 4) ===")
{:ok, paths} = Grafi.all_simple_paths(ledger, "acct_alice", "exch_alpha", cutoff: 4)

for p <- Enum.sort_by(paths, &length/1) do
  IO.puts("  PATH (#{length(p) - 1} hops): #{Enum.join(p, " -> ")}")
end

IO.puts(
  "\n=== 4. Typed Motif Search: Customer --(wire >= $50k)--> Shell --(wire >= $50k)--> Shell ==="
)

motif =
  Graph.new(type: :directed)
  |> Graph.add_vertex(:c, label: :customer)
  |> Graph.add_vertex(:s1, label: :shell)
  |> Graph.add_vertex(:s2, label: :shell)
  |> Graph.add_edges([
    {:c, :s1, weight: 50_000.0, label: :wire},
    {:s1, :s2, weight: 50_000.0, label: :wire}
  ])

edge_pred = fn host_edges, pat_edges ->
  min_amt = pat_edges |> Enum.map(& &1.weight) |> Enum.min()
  Enum.any?(host_edges, fn e -> e.label == :wire and e.weight >= min_amt end)
end

{:ok, match_count} =
  Grafi.count_subgraph_isomorphisms(ledger, motif, node_match: &==/2, edge_match: edge_pred)

{:ok, witness} =
  Grafi.subgraph_isomorphism(ledger, motif, node_match: &==/2, edge_match: edge_pred)

IO.puts("  Matched #{match_count} high-value shell-layering motif(s): #{inspect(witness)}")

IO.puts("\n=== 5. Investigator 2-Hop Ego Subgraph around shell_panama ===")
ego = Grafi.ego_graph(ledger, "shell_panama", radius: 2, direction: :both)
IO.puts("  Ego graph: V=#{Grafi.num_vertices(ego)}, E=#{Grafi.num_edges(ego)}")
