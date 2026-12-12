# Fleet Delivery, Street Inspection (Chinese Postman) & Fiber Backbone (Steiner Tree)
#
# Run with: mix run examples/fleet_route_inspection.exs
#
# Demonstrates:
#   - `Grafi.eulerian?/1`, `Grafi.eulerize/1`, and `Grafi.eulerian_circuit/2` (route inspection)
#   - `Grafi.steiner_tree/3` (2-approx minimum fiber backbone connecting required towers)
#   - `Grafi.tsp/2` (2-opt shortest closed delivery tour visiting all depots/stops)

alias Grafi.Graph

# City road grid with travel times (minutes)
city =
  Graph.new(type: :undirected)
  |> Graph.add_edges([
    {:depot, :n1, weight: 4.0},
    {:depot, :n2, weight: 6.0},
    {:n1, :n2, weight: 3.0},
    {:n1, :n3, weight: 5.0},
    {:n2, :n4, weight: 4.0},
    {:n3, :n4, weight: 2.0},
    {:n3, :n5, weight: 7.0},
    {:n4, :n5, weight: 3.0},
    {:n4, :n6, weight: 6.0},
    {:n5, :n6, weight: 4.0}
  ])

base_road_len = city |> Grafi.edges() |> Enum.reduce(0.0, &(&1.weight + &2))

IO.puts("=== 1. Street / Utility Inspection Route (Chinese Postman via Eulerize) ===")

IO.puts(
  "  Original road network Eulerian? #{Grafi.eulerian?(city)} (total road length: #{base_road_len} min)"
)

{:ok, eulerized} = Grafi.eulerize(city)
{:ok, inspection_circuit} = Grafi.eulerian_circuit(eulerized, source: :depot)
total_inspect = eulerized |> Grafi.edges() |> Enum.reduce(0.0, &(&1.weight + &2))

IO.puts(
  "  Eulerized network Eulerian? #{Grafi.eulerian?(eulerized)} (total traversal: #{total_inspect} min, deadhead: #{Float.round(total_inspect - base_road_len, 1)} min)"
)

IO.puts(
  "  Circuit (#{length(inspection_circuit)} segments): " <>
    Enum.map_join(inspection_circuit, " -> ", fn {u, _v} -> to_string(u) end) <> " -> depot"
)

IO.puts("\n=== 2. Minimum Fiber Backbone Connecting Priority Sites (Steiner Tree) ===")
priority_sites = [:depot, :n3, :n6]
{:ok, %{tree: backbone, weight: fiber_cost}} = Grafi.steiner_tree(city, priority_sites)
relay_nodes = MapSet.difference(MapSet.new(Grafi.vertices(backbone)), MapSet.new(priority_sites))
IO.puts("  Priority sites: #{inspect(priority_sites)}")
IO.puts("  Steiner relays chosen: #{inspect(Enum.sort(relay_nodes))}")

IO.puts(
  "  Total fiber length: #{Float.round(fiber_cost, 1)} min (#{Grafi.num_edges(backbone)} links)"
)

IO.puts("\n=== 3. Optimal Delivery Van Tour Visiting Every Stop (TSP 2-opt) ===")
{:ok, %{tour: tour, cost: tour_cost}} = Grafi.tsp(city, start: :depot)
IO.puts("  Closed tour (#{Float.round(tour_cost, 1)} min): #{Enum.join(tour, " -> ")}")
