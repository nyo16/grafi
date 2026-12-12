# Conflict-Free CI Pipeline / Shift Scheduling & Peer Pairing
#
# Run with: mix run examples/conflict_free_scheduling.exs
#
# Demonstrates:
#   - `Grafi.greedy_color/2` comparing `:dsatur`, `:largest_first`, and `:smallest_last`
#   - `Grafi.valid_coloring?/2` verification
#   - `Grafi.k_core/2` to identify the most heavily contended resource cluster
#   - `Grafi.max_cardinality_matching/2` (Edmonds' Blossom) for non-bipartite pair-programming / on-call pairing

alias Grafi.Graph

# 1. Conflict graph: an edge (job_a, job_b) means both jobs share a locked resource
#    (database migration, GPU runner, staging cluster) and cannot run in the same time slot.
conflicts =
  Graph.new(type: :undirected)
  |> Graph.add_edges([
    {:db_migrate, :billing_e2e},
    {:db_migrate, :orders_e2e},
    {:db_migrate, :auth_e2e},
    {:billing_e2e, :orders_e2e},
    {:orders_e2e, :inventory_e2e},
    {:inventory_e2e, :warehouse_sync},
    {:auth_e2e, :sso_smoke},
    {:gpu_train, :gpu_eval},
    {:gpu_eval, :billing_e2e},
    {:search_reindex, :orders_e2e},
    {:search_reindex, :warehouse_sync}
  ])

IO.puts("=== 1. Comparing Coloring Strategies for Minimum Parallel Time Slots ===")

for strategy <- [:dsatur, :largest_first, :smallest_last] do
  %{colors: colors, num_colors: slots} = Grafi.greedy_color(conflicts, strategy: strategy)
  valid? = Grafi.valid_coloring?(conflicts, colors)
  IO.puts("  #{strategy}: #{slots} time slots (valid?=#{valid?})")
end

%{colors: schedule, num_colors: num_slots} = Grafi.greedy_color(conflicts, strategy: :dsatur)
IO.puts("\n=== 2. DSATUR Parallel Execution Schedule (#{num_slots} slots) ===")

schedule
|> Enum.group_by(&elem(&1, 1), &elem(&1, 0))
|> Enum.sort()
|> Enum.each(fn {slot, jobs} ->
  IO.puts("  Slot #{slot + 1}: #{inspect(Enum.sort(jobs))}")
end)

IO.puts("\n=== 3. Contention Bottleneck (Maximum k-Core) ===")
degen = Grafi.degeneracy(conflicts)
core = Grafi.k_core(conflicts, degen)

IO.puts(
  "  Degeneracy = #{degen} (chromatic lower-ish indicator); #{degen}-core jobs: #{inspect(Enum.sort(Grafi.vertices(core)))}"
)

# 2. Non-bipartite compatibility graph for pair-programming / buddy pairing (contains odd cycles!)
compat =
  Graph.new(type: :undirected)
  |> Graph.add_edges([
    # Odd 5-cycle of backend engineers
    {:alice, :bob},
    {:bob, :carol},
    {:carol, :dave},
    {:dave, :eve},
    {:eve, :alice},
    # Plus one engineer compatible with alice
    {:alice, :frank},
    # Triangle of ML engineers + bridge to carol
    {:grace, :heidi},
    {:heidi, :ivan},
    {:ivan, :grace},
    {:grace, :carol}
  ])

IO.puts("\n=== 4. Maximum Peer-Pairing on Non-Bipartite Graph (Edmonds' Blossom) ===")
{:ok, %{matching: pairs, size: size}} = Grafi.max_cardinality_matching(compat)
unique_pairs = for {u, v} <- pairs, u < v, do: {u, v}
IO.puts("  Matched #{size} pairs (out of #{div(Grafi.num_vertices(compat), 2)} max possible):")

for {u, v} <- Enum.sort(unique_pairs) do
  IO.puts("    #{u} <-> #{v}")
end
