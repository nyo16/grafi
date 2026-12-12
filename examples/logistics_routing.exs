# logistics_routing.exs — resilient routing, capacity bottlenecks & single points of failure.
#
# Models a regional freight/fiber network with edge weights representing either
# transit latency (routing) or link bandwidth/capacity (flow):
#   1. Yen's K-shortest loopless routes (`yen/5`) — primary + failover paths
#   2. Dinic max-flow & min s-t cut (`dinic/4`, `min_cut/4`) — throughput & bottleneck links
#   3. Bridges & articulation points (`bridges/1`, `articulation_points/1`) — single points of failure
#   4. Weighted betweenness (`betweenness/2`) — highest-traffic transit hubs
#
# Run with: mix run examples/logistics_routing.exs

# Latency graph (ms) for routing
latency_edges = [
  {:athens, :thessaloniki, weight: 12.0},
  {:athens, :patras, weight: 7.0},
  {:athens, :heraklion, weight: 15.0},
  {:patras, :ioannina, weight: 9.0},
  {:patras, :thessaloniki, weight: 14.0},
  {:ioannina, :thessaloniki, weight: 8.0},
  {:thessaloniki, :sofia, weight: 10.0},
  {:thessaloniki, :alexandroupoli, weight: 11.0},
  {:alexandroupoli, :sofia, weight: 13.0},
  {:sofia, :bucharest, weight: 9.0},
  {:bucharest, :vienna, weight: 18.0},
  {:sofia, :belgrade, weight: 11.0},
  {:belgrade, :vienna, weight: 14.0},
  {:heraklion, :rhodes, weight: 10.0}
]

net = Grafi.new(type: :undirected) |> Grafi.add_edges(latency_edges)

IO.puts("Regional network: #{Grafi.num_vertices(net)} hubs, #{Grafi.num_edges(net)} links\n")

# 1. Top-4 loopless routes Athens -> Vienna via Yen's algorithm
{:ok, routes} = Grafi.yen(net, :athens, :vienna, 4)
IO.puts("1. Top-4 alternative routes Athens -> Vienna (Yen's K-shortest paths):")

for {{path, cost}, idx} <- Enum.with_index(routes, 1) do
  IO.puts("   ##{idx} (#{:io_lib.format("~.1f", [cost])} ms): #{Enum.join(path, " -> ")}")
end

# 2. Capacity network (Gbps) — Dinic max-flow & min-cut bottlenecks
cap_edges = [
  {:athens, :thessaloniki, weight: 40},
  {:athens, :patras, weight: 25},
  {:patras, :thessaloniki, weight: 20},
  {:thessaloniki, :sofia, weight: 35},
  {:thessaloniki, :alexandroupoli, weight: 15},
  {:alexandroupoli, :sofia, weight: 15},
  {:sofia, :bucharest, weight: 25},
  {:sofia, :belgrade, weight: 25},
  {:bucharest, :vienna, weight: 20},
  {:belgrade, :vienna, weight: 25}
]

cap_net = Grafi.new(type: :directed) |> Grafi.add_edges(cap_edges)
{:ok, %{flow: max_gbps}} = Grafi.dinic(cap_net, :athens, :vienna)
{:ok, %{cut_value: cut_gbps, cut_edges: bottlenecks}} = Grafi.min_cut(cap_net, :athens, :vienna)

IO.puts("\n2. Throughput capacity Athens -> Vienna (Dinic max-flow & min-cut):")
IO.puts("   Max throughput: #{max_gbps} Gbps (min-cut = #{cut_gbps} Gbps)")

IO.puts(
  "   Saturated bottleneck links: #{Enum.map_join(bottlenecks, ", ", fn {u, v} -> "#{u}->#{v}" end)}"
)

# 3. Single points of failure (bridges & articulation points)
spof_links = Grafi.bridges(net)
spof_hubs = net |> Grafi.articulation_points() |> MapSet.to_list() |> Enum.sort()
IO.puts("\n3. Network resilience (single points of failure):")
IO.puts("   Bridge links:        #{Enum.map_join(spof_links, ", ", fn {u, v} -> "#{u}-#{v}" end)}")
IO.puts("   Articulation hubs:   #{Enum.join(spof_hubs, ", ")}")

# 4. Critical transit hubs by weighted betweenness centrality
top_hubs =
  net
  |> Grafi.betweenness(weighted: true)
  |> Enum.sort_by(fn {v, s} -> {-s, v} end)
  |> Enum.take(4)

IO.puts("\n4. Top transit hubs (weighted betweenness centrality):")

for {hub, score} <- top_hubs do
  IO.puts(
    "   #{String.pad_trailing(Atom.to_string(hub), 16)} betweenness=#{:io_lib.format("~.4f", [score])}"
  )
end
