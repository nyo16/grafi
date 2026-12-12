# dag_task_scheduler.exs — PERT/CPM earliest start, latest start & slack analysis on a DAG.
#
# Demonstrates computing a full project schedule from a `Grafi.DAG`:
#   - Earliest Start (ES) and Earliest Finish (EF) via forward topological pass
#   - Latest Start (LS), Latest Finish (LF), and Slack (LS - ES) via reverse pass
#   - Critical tasks (slack == 0) vs tasks with scheduling float
#   - Upstream dependency lookup via `Grafi.transpose/1` + `Grafi.reachable_from/2`
#
# Run with: mix run examples/dag_task_scheduler.exs

alias Grafi.DAG

durations = %{
  spec: 2,
  schema: 3,
  api_backend: 6,
  rust_nif: 8,
  web_ui: 5,
  integration_tests: 4,
  docs: 2,
  release: 1
}

deps = [
  {:spec, :schema},
  {:spec, :rust_nif},
  {:spec, :web_ui},
  {:schema, :api_backend},
  {:rust_nif, :api_backend},
  {:api_backend, :integration_tests},
  {:web_ui, :integration_tests},
  {:api_backend, :docs},
  {:integration_tests, :release},
  {:docs, :release}
]

dag =
  Enum.reduce(deps, DAG.new(), fn {from, to}, acc ->
    DAG.add_edge(acc, from, to, weight: durations[from] * 1.0)
  end)

g = DAG.to_graph(dag)
{:ok, topo} = DAG.topological_sort(dag)

# Forward pass: Earliest Start (ES) and Earliest Finish (EF)
{es, ef} =
  Enum.reduce(topo, {%{}, %{}}, fn task, {es_acc, ef_acc} ->
    start =
      g
      |> Grafi.in_neighbors(task)
      |> Enum.map(&Map.fetch!(ef_acc, &1))
      |> Enum.max(fn -> 0 end)

    finish = start + Map.fetch!(durations, task)
    {Map.put(es_acc, task, start), Map.put(ef_acc, task, finish)}
  end)

project_duration = ef |> Map.values() |> Enum.max()

# Backward pass: Latest Finish (LF) and Latest Start (LS)
{ls, lf} =
  topo
  |> Enum.reverse()
  |> Enum.reduce({%{}, %{}}, fn task, {ls_acc, lf_acc} ->
    finish =
      g
      |> Grafi.out_neighbors(task)
      |> Enum.map(&Map.fetch!(ls_acc, &1))
      |> Enum.min(fn -> project_duration end)

    start = finish - Map.fetch!(durations, task)
    {Map.put(ls_acc, task, start), Map.put(lf_acc, task, finish)}
  end)

IO.puts("Project schedule (total makespan = #{project_duration} days):\n")
IO.puts("  Task                Dur   ES   EF   LS   LF  Slack  Status")
IO.puts("  ------------------------------------------------------------")

for task <- topo do
  slack = ls[task] - es[task]
  status = if slack == 0, do: "CRITICAL", else: "float (+#{slack}d)"

  IO.puts(
    "  #{String.pad_trailing(Atom.to_string(task), 18)}  " <>
      "#{String.pad_leading("#{durations[task]}", 3)}  " <>
      "#{String.pad_leading("#{es[task]}", 3)}  " <>
      "#{String.pad_leading("#{ef[task]}", 3)}  " <>
      "#{String.pad_leading("#{ls[task]}", 3)}  " <>
      "#{String.pad_leading("#{lf[task]}", 3)}  " <>
      "#{String.pad_leading("#{slack}", 5)}  #{status}"
  )
end

# Upstream prerequisites of :integration_tests via transpose + reachable_from
rev = Grafi.transpose(g)
prereqs = rev |> Grafi.reachable_from(:integration_tests) |> MapSet.delete(:integration_tests)

IO.puts(
  "\nAll upstream prerequisites of :integration_tests: #{Enum.join(Enum.sort(MapSet.to_list(prereqs)), ", ")}"
)
