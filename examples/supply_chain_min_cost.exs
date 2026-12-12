# Multi-Warehouse Capacitated Supply-Chain Dispatch (Min-Cost Max-Flow)
#
# Run with: mix run examples/supply_chain_min_cost.exs
#
# Demonstrates:
#   - `Grafi.min_cost_max_flow/4` with edge capacities (`:weight`) and unit shipping costs (`label: %{cost: ...}`)
#   - Comparing full capacity dispatch vs exact demand-capped dispatch
#   - Comparing against uncosted `Grafi.max_flow/4`

alias Grafi.Graph

# Super-source :supply -> Warehouses -> Regional Hubs -> Stores -> Super-sink :demand
# Edge `:weight` = pallet capacity; `label: %{cost: usd_per_pallet}` = transport cost.
network =
  Graph.new(type: :directed)
  |> Graph.add_edges([
    # Warehouse inventory limits
    {:supply, :wh_north, weight: 60.0, label: %{cost: 0.0}},
    {:supply, :wh_south, weight: 50.0, label: %{cost: 0.0}},
    # Rail (cheap, limited capacity) vs Express Trucking (expensive, higher capacity)
    {:wh_north, :hub_east, weight: 35.0, label: %{cost: 12.0}},
    {:wh_north, :hub_west, weight: 30.0, label: %{cost: 18.0}},
    {:wh_south, :hub_east, weight: 25.0, label: %{cost: 22.0}},
    {:wh_south, :hub_west, weight: 40.0, label: %{cost: 10.0}},
    # Inter-hub cross-docking lane
    {:hub_west, :hub_east, weight: 20.0, label: %{cost: 6.0}},
    # Last-mile delivery to stores
    {:hub_east, :store_nyc, weight: 45.0, label: %{cost: 5.0}},
    {:hub_east, :store_bos, weight: 30.0, label: %{cost: 8.0}},
    {:hub_west, :store_chi, weight: 40.0, label: %{cost: 4.0}},
    # Store demand caps
    {:store_nyc, :demand, weight: 40.0, label: %{cost: 0.0}},
    {:store_bos, :demand, weight: 25.0, label: %{cost: 0.0}},
    {:store_chi, :demand, weight: 35.0, label: %{cost: 0.0}}
  ])

{:ok, max_f} = Grafi.max_flow(network, :supply, :demand)
IO.puts("=== 1. Network Throughput Limit (Dinic Max-Flow) ===")
IO.puts("  Maximum possible pallets deliverable: #{max_f.flow}")

IO.puts("\n=== 2. Optimal Full-Demand Dispatch (100 pallets at Minimum Total Cost) ===")
{:ok, full} = Grafi.min_cost_max_flow(network, :supply, :demand)
IO.puts("  Delivered: #{full.flow} pallets | Total Shipping Cost: $#{Float.round(full.cost, 2)}")

for {{u, v}, qty} <- Enum.sort(full.flows), u != :supply and v != :demand do
  IO.puts("    #{u} -> #{v}: #{Float.round(qty, 1)} pallets")
end

IO.puts("\n=== 3. Partial-Demand Dispatch Curve (Cost per Pallet as Demand Scales) ===")

for target <- [40.0, 70.0, 100.0] do
  {:ok, %{flow: f, cost: c}} = Grafi.min_cost_max_flow(network, :supply, :demand, demand: target)
  avg = if f > 0, do: c / f, else: 0.0

  IO.puts(
    "  Demand #{trunc(target)} pallets => shipped #{trunc(f)}, total $#{Float.round(c, 2)} ($#{Float.round(avg, 2)}/pallet)"
  )
end
