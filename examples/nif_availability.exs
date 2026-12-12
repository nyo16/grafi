# nif_availability.exs — report native NIF status and which algos dispatch to it.
# With the default `engine: :auto`, heavy algorithms use the preferred loaded
# native engine (Rust by default, or igraph) above :nif_threshold (default 500),
# and pure Elixir otherwise. Pass `engine: :nif | :rust | :igraph | :elixir` to
# pin one.
# Run with: mix run examples/nif_availability.exs

available? = Grafi.NIF.available?()
rust? = Grafi.NIF.available?(:rust)
igraph? = Grafi.NIF.available?(:igraph)
threshold = Application.fetch_env!(:grafi, :nif_threshold)
preference = Application.fetch_env!(:grafi, :native_preference)

IO.puts("Grafi.NIF.available?          => #{available?}")
IO.puts("Grafi.NIF.available?(:rust)   => #{rust?}")
IO.puts("Grafi.NIF.available?(:igraph) => #{igraph?}")
IO.puts("native_preference             => #{inspect(preference)}")
IO.puts("nif_threshold                 => #{threshold} vertices")
IO.puts("")

if available? do
  IO.puts("At least one native NIF is loaded; heavy algorithms run on dirty CPU schedulers.")
else
  IO.puts("No native NIF loaded (or nif_enabled: false). All algorithms run in pure Elixir.")
  IO.puts("See README for precompiled Rust NIF or optional igraph NIF setup.")
end

IO.puts("")
IO.puts("Per-algorithm dispatch with engine: :auto (V = num_vertices):\n")

table = [
  {"Dijkstra (shortest_path)", "pure Elixir under :auto (pass engine: :rust | :igraph for native)"},
  {"PageRank", "native NIF if V > #{threshold} and available, else Elixir"},
  {"Betweenness / closeness", "native NIF if V > #{threshold} and available, else Elixir"},
  {"SCC / topological sort", "native NIF if V > #{threshold} and available, else Elixir"},
  {"Isomorphism (VF2)", "native NIF whenever available, else Elixir backtracking"},
  {"Louvain / Leiden / LPA", "native NIF only — {:error, :nif_not_available} without one"},
  {"BFS / DFS / cycle detection", "always pure Elixir"}
]

Enum.each(table, fn {algo, dispatch} ->
  IO.puts("  #{String.pad_trailing(algo, 28)} #{dispatch}")
end)

# Demonstrate a small graph: stays in Elixir regardless of NIF status.
small = Grafi.new() |> Grafi.add_edges([{"a", "b"}, {"b", "c"}, {"c", "a"}])
IO.puts("")
IO.puts("Sample run on a 3-vertex graph (always Elixir path):")
IO.inspect(Grafi.pagerank(small), label: "  pagerank")
IO.inspect(Grafi.dijkstra(small, "a", "c"), label: "  dijkstra")
