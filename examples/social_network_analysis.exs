# Social Network Analysis: Homophily, Reciprocity, Efficiency & Rich-Club
#
# Run with: mix run examples/social_network_analysis.exs
#
# Demonstrates:
#   - `Grafi.degree_assortativity/1` & `Grafi.attribute_assortativity/2` (homophily)
#   - `Grafi.reciprocity/1` (mutual follow rate)
#   - `Grafi.average_shortest_path_length/2` & `Grafi.global_efficiency/2`
#   - `Grafi.rich_club_coefficient/1` (elite hub interconnectedness)
#   - `Grafi.hits/2`, `Grafi.harmonic_centrality/2`, and `Grafi.k_core/2`

alias Grafi.Graph

# Directed social follow graph with topic labels (:elixir, :rust, :ml)
social =
  Graph.new(type: :directed)
  |> Graph.add_vertex(:ada, label: :elixir)
  |> Graph.add_vertex(:ben, label: :elixir)
  |> Graph.add_vertex(:claire, label: :elixir)
  |> Graph.add_vertex(:dan, label: :rust)
  |> Graph.add_vertex(:eva, label: :rust)
  |> Graph.add_vertex(:finn, label: :rust)
  |> Graph.add_vertex(:gina, label: :ml)
  |> Graph.add_vertex(:hugo, label: :ml)
  |> Graph.add_edges([
    # Mutual Elixir core
    {:ada, :ben},
    {:ben, :ada},
    {:ben, :claire},
    {:claire, :ben},
    {:ada, :claire},
    {:claire, :ada},
    # Mutual Rust core
    {:dan, :eva},
    {:eva, :dan},
    {:eva, :finn},
    {:finn, :eva},
    {:dan, :finn},
    {:finn, :dan},
    # ML pair + one-way follows into hubs
    {:gina, :hugo},
    {:hugo, :gina},
    {:gina, :ada},
    {:hugo, :dan},
    # Cross-community bridge between hubs (:ada <-> :dan)
    {:ada, :dan},
    {:dan, :ada}
  ])

IO.puts("=== 1. Network-Level Structural Metrics ===")
IO.puts("  Reciprocity (mutual follows): #{Float.round(Grafi.reciprocity(social), 4)}")

IO.puts(
  "  Topic homophily (attribute assortativity): #{Float.round(Grafi.attribute_assortativity(social), 4)}"
)

IO.puts("  Degree assortativity: #{Float.round(Grafi.degree_assortativity(social), 4)}")
{:ok, aspl} = Grafi.average_shortest_path_length(social, connected: :ignore)
IO.puts("  Average shortest path length (reachable pairs): #{Float.round(aspl, 4)}")
IO.puts("  Global efficiency: #{Float.round(Grafi.global_efficiency(social), 4)}")

IO.puts("\n=== 2. Rich-Club Coefficient (Underlying Undirected Network) ===")

undir =
  Enum.reduce(
    Grafi.edges(social),
    Graph.new(type: :undirected),
    &Graph.add_edge(&2, &1.from, &1.to)
  )

for {k, phi} <- Enum.sort(Grafi.rich_club_coefficient(undir)) do
  IO.puts("  k > #{k}: phi(#{k}) = #{Float.round(phi, 4)}")
end

IO.puts("\n=== 3. Top Authorities (HITS) & Harmonic Centrality ===")
%{authorities: auths} = Grafi.hits(social)
harm = Grafi.harmonic_centrality(social)

auths
|> Enum.sort_by(&elem(&1, 1), :desc)
|> Enum.take(4)
|> Enum.each(fn {user, score} ->
  IO.puts(
    "  #{String.pad_trailing(to_string(user), 8)} authority=#{Float.round(score, 4)}  harmonic=#{Float.round(harm[user], 3)}"
  )
end)

IO.puts("\n=== 4. Core Community Onion Layer (2-Core) ===")
core2 = Grafi.k_core(undir, 2)
IO.puts("  2-core members: #{inspect(Enum.sort(Grafi.vertices(core2)))}")
