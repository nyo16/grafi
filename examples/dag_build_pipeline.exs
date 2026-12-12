# dag_build_pipeline.exs — CI/CD & ETL data pipeline DAG.
#
# Shows how `Grafi.DAG` models a real multi-stage data / build pipeline:
#   1. Runtime cycle prevention (`Grafi.CycleError`)
#   2. Parallel execution stages (`DAG.layers/1`) & deterministic `topological_sort/1`
#   3. Critical path duration (`DAG.critical_path/1`)
#   4. Downstream blast-radius impact analysis (`transitive_closure/1`, `ego_graph/3`)
#   5. Layered layout (`Layout.sugiyama/1`) and Mermaid diagram export (`to_mermaid/2`)
#
# Run with: mix run examples/dag_build_pipeline.exs

alias Grafi.DAG

# Edge weight = duration in seconds of the upstream step feeding into the downstream step.
pipeline =
  DAG.new()
  |> DAG.add_edges([
    {:ingest_orders, :clean_orders, weight: 12.0},
    {:ingest_users, :clean_users, weight: 8.0},
    {:ingest_events, :clean_events, weight: 25.0},
    {:clean_orders, :join_sales, weight: 15.0},
    {:clean_users, :join_sales, weight: 10.0},
    {:clean_events, :sessionize, weight: 30.0},
    {:join_sales, :build_features, weight: 20.0},
    {:sessionize, :build_features, weight: 18.0},
    {:join_sales, :finance_report, weight: 9.0},
    {:build_features, :train_recommender, weight: 45.0},
    {:train_recommender, :publish_models, weight: 10.0},
    {:finance_report, :publish_dashboards, weight: 5.0},
    {:build_features, :publish_dashboards, weight: 6.0}
  ])

g = DAG.to_graph(pipeline)

IO.puts("Pipeline DAG: #{Grafi.num_vertices(g)} jobs, #{Grafi.num_edges(g)} dependencies")
IO.puts("  Sources (entry jobs): #{Enum.join(Enum.sort(DAG.sources(pipeline)), ", ")}")
IO.puts("  Sinks   (outputs):    #{Enum.join(Enum.sort(DAG.sinks(pipeline)), ", ")}\n")

# 1. Cycle prevention
IO.puts("1. Cycle prevention check:")

try do
  DAG.add_edge(pipeline, :publish_models, :ingest_events)
rescue
  e in Grafi.CycleError ->
    IO.puts("   Blocked circular dependency: #{e.message}")
end

# 2. Parallel execution stages
IO.puts("\n2. Parallel execution stages (DAG.layers/1):")

pipeline
|> DAG.layers()
|> Enum.sort_by(&elem(&1, 0))
|> Enum.each(fn {stage, jobs} ->
  IO.puts("   Stage #{stage}: #{Enum.join(Enum.sort(jobs), ", ")}")
end)

# 3. Critical path
{crit_path, total_sec} = DAG.critical_path(pipeline)
IO.puts("\n3. Critical path (#{total_sec}s): #{Enum.join(crit_path, " -> ")}")

# 4. Impact analysis: if :clean_orders fails, which downstream jobs are affected?
tc = Grafi.transitive_closure(g)
impacted = tc[:clean_orders] |> MapSet.delete(:clean_orders) |> MapSet.to_list() |> Enum.sort()
IO.puts("\n4. Blast radius if :clean_orders fails (#{length(impacted)} downstream jobs):")
IO.puts("   #{Enum.join(impacted, ", ")}")

local_ego = Grafi.ego_graph(g, :join_sales, radius: 1, direction: :both)

IO.puts(
  "   Immediate neighborhood of :join_sales: #{Enum.join(Enum.sort(Grafi.vertices(local_ego)), ", ")}"
)

# 5. Sugiyama layout + Mermaid export
{:ok, coords} = Grafi.Layout.sugiyama(g)
IO.puts("\n5. Sugiyama layout computed #{map_size(coords)} 2D coordinates; Mermaid preview:")
IO.puts(Grafi.to_mermaid(g, direction: :lr))
