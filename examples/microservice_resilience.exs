# Microservice Blast-Radius & Infrastructure Resilience Analysis
#
# Run with: mix run examples/microservice_resilience.exs
#
# Demonstrates:
#   - `Grafi.immediate_dominators/3` & `Grafi.dominance_frontiers/3` (mandatory chokepoints)
#   - `Grafi.stoer_wagner/2` (global minimum bandwidth cut on physical network)
#   - `Grafi.edge_betweenness/2` (most congested / critical links)
#   - `Grafi.bridges/1`, `Grafi.articulation_points/1`, `Grafi.ancestors/2`, `Grafi.descendants/2`

alias Grafi.Graph

# 1. Directed RPC call graph rooted at :api_gateway
rpc =
  Graph.new(type: :directed)
  |> Graph.add_edges([
    {:api_gateway, :auth},
    {:api_gateway, :orders},
    {:api_gateway, :catalog},
    {:auth, :session_db},
    {:orders, :auth},
    {:orders, :payments},
    {:orders, :inventory},
    {:catalog, :inventory},
    {:payments, :ledger_db},
    {:inventory, :warehouse_db},
    {:payments, :fraud_engine},
    {:fraud_engine, :ledger_db}
  ])

IO.puts("=== 1. Mandatory Chokepoints (Immediate Dominators from :api_gateway) ===")
{:ok, idom} = Grafi.immediate_dominators(rpc, :api_gateway)

# Services that dominate at least one other service are single points of failure for those downstreams.
dominated_by =
  idom
  |> Enum.reject(fn {v, d} -> v == d end)
  |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))

for {dom, subs} <- Enum.sort(dominated_by) do
  IO.puts("  #{dom} directly dominates: #{inspect(Enum.sort(subs))}")
end

IO.puts("\n=== 2. Blast Radius if :orders or :inventory Fails ===")

IO.puts(
  "  Downstream of :orders (descendants): #{inspect(rpc |> Grafi.descendants(:orders) |> Enum.sort())}"
)

IO.puts(
  "  Upstream callers of :ledger_db (ancestors): #{inspect(rpc |> Grafi.ancestors(:ledger_db) |> Enum.sort())}"
)

# 2. Undirected physical datacenter interconnect weighted by link capacity (Gbps)
dc_net =
  Graph.new(type: :undirected)
  |> Graph.add_edges([
    # Region US-East ring
    {:us_e1, :us_e2, weight: 100.0},
    {:us_e2, :us_e3, weight: 100.0},
    {:us_e3, :us_e1, weight: 100.0},
    # Region EU-West ring
    {:eu_w1, :eu_w2, weight: 100.0},
    {:eu_w2, :eu_w3, weight: 100.0},
    {:eu_w3, :eu_w1, weight: 100.0},
    # Transatlantic subsea cables (fragile cut!)
    {:us_e2, :eu_w1, weight: 20.0},
    {:us_e3, :eu_w2, weight: 25.0},
    # Edge POP hanging off a single bridge
    {:eu_w3, :edge_pop, weight: 10.0}
  ])

IO.puts("\n=== 3. Global Minimum Bandwidth Cut (Stoer–Wagner) ===")
{:ok, %{cut_value: cut, partitions: {p1, p2}}} = Grafi.stoer_wagner(dc_net)

IO.puts(
  "  Weakest global cut: #{cut} Gbps separating #{inspect(Enum.sort(p1))} | #{inspect(Enum.sort(p2))}"
)

IO.puts("\n=== 4. Single Points of Failure & Top Congested Links (Edge Betweenness) ===")
IO.puts("  Bridges: #{inspect(Grafi.bridges(dc_net))}")
IO.puts("  Articulation points: #{inspect(dc_net |> Grafi.articulation_points() |> Enum.sort())}")

dc_net
|> Grafi.edge_betweenness(normalized: true)
|> Enum.sort_by(&elem(&1, 1), :desc)
|> Enum.take(4)
|> Enum.each(fn {{u, v}, score} ->
  IO.puts("  Link #{u} <-> #{v}: edge betweenness = #{Float.round(score, 4)}")
end)
