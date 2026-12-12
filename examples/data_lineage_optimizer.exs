# Data-Lineage Optimizer & Root-Cause LCA (dbt / Airflow DAG)
#
# Run with: mix run examples/data_lineage_optimizer.exs
#
# Demonstrates:
#   - `Grafi.DAG.transitive_reduction/1` (stripping redundant transitive dependencies)
#   - `Grafi.DAG.lowest_common_ancestor/3` & `all_lowest_common_ancestors/3` (shared root-cause upstream model)
#   - `Grafi.DAG.ancestors/2` & `descendants/2` (upstream provenance & downstream impact)
#   - `Grafi.difference/2` & `Grafi.compose/2` (diffing pipeline releases)

alias Grafi.DAG

# Analytics DAG where engineers added redundant direct dependencies alongside transitive ones
pipeline_v1 =
  DAG.new()
  |> DAG.add_edges([
    {:raw_events, :stg_clicks, weight: 2.0},
    {:raw_orders, :stg_orders, weight: 3.0},
    {:raw_users, :stg_users, weight: 1.5},
    {:stg_clicks, :int_sessions, weight: 4.0},
    {:stg_users, :int_sessions, weight: 4.0},
    {:stg_orders, :int_revenue, weight: 3.0},
    {:stg_users, :int_revenue, weight: 3.0},
    {:int_sessions, :mart_funnel, weight: 2.5},
    {:int_revenue, :mart_ltv, weight: 2.0},
    {:int_sessions, :mart_ltv, weight: 2.0},
    # Redundant shortcut dependencies (implied transitively):
    {:raw_events, :int_sessions, weight: 1.0},
    {:raw_events, :mart_funnel, weight: 1.0},
    {:raw_users, :mart_ltv, weight: 1.0},
    {:raw_orders, :mart_ltv, weight: 1.0}
  ])

g_v1 = DAG.to_graph(pipeline_v1)
reduced = DAG.transitive_reduction(pipeline_v1)
g_red = DAG.to_graph(reduced)

IO.puts("=== 1. Transitive Reduction (Stripping Redundant Dependencies) ===")

IO.puts(
  "  Original edges: #{Grafi.num_edges(g_v1)} -> Minimal equivalent edges: #{Grafi.num_edges(g_red)}"
)

removed = Grafi.difference(g_v1, g_red)
IO.puts("  Pruned redundant edges:")

for e <- Enum.sort_by(Grafi.edges(removed), &{&1.from, &1.to}) do
  IO.puts("    #{e.from} -> #{e.to}")
end

IO.puts("\n=== 2. Incident Root-Cause Analysis (Lowest Common Ancestor) ===")
{:ok, lcas} = DAG.all_lowest_common_ancestors(reduced, :mart_funnel, :mart_ltv)
{:ok, primary_lca} = DAG.lowest_common_ancestor(reduced, :mart_funnel, :mart_ltv)
IO.puts("  Both :mart_funnel and :mart_ltv failed!")
IO.puts("  All lowest common upstream causes: #{inspect(Enum.sort(lcas))}")
IO.puts("  Highest-rank LCA to inspect first: #{inspect(primary_lca)}")

IO.puts("\n=== 3. Upstream Provenance & Downstream Impact ===")

IO.puts(
  "  Full provenance of :mart_ltv (ancestors): #{inspect(reduced |> DAG.ancestors(:mart_ltv) |> Enum.sort())}"
)

IO.puts(
  "  Blast radius of :stg_users (descendants): #{inspect(reduced |> DAG.descendants(:stg_users) |> Enum.sort())}"
)

IO.puts("\n=== 4. Parallel Execution Layers & Critical Path ===")

for {layer, models} <- Enum.sort(DAG.layers(reduced)) do
  IO.puts("  Stage #{layer}: #{inspect(Enum.sort(models))}")
end

{crit_path, crit_mins} = DAG.critical_path(reduced)
IO.puts("  Critical path (#{crit_mins} min): #{Enum.join(crit_path, " -> ")}")
