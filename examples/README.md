# Grafi Examples

Every script here is self-contained and runnable with `mix run examples/<file>.exs`.

## Recommendations & Similarity

| Example | What it demonstrates |
|---|---|
| [recommendations.exs](recommendations.exs) | Bipartite user–book graph: Personalized PageRank, weighted cosine distance (`top_k_nearest/4`), Leiden + `modularity`/`conductance`, bipartite projection + SLPA overlapping communities, and 2-hop `ego_graph/3` |
| [ecommerce_recommendations.exs](ecommerce_recommendations.exs) | Multi-item cart Personalized PageRank, item–item weighted `cosine_distance/3` & `top_k_nearest/4`, and Adamic–Adar cross-sell pairs on a co-purchase projection |

## Clustering, Segmentation & Security

| Example | What it demonstrates |
|---|---|
| [customer_segmentation.exs](customer_segmentation.exs) | Multi-resolution Leiden sweep tuned with `modularity/2` & `conductance/2`, SLPA cross-segment bridge accounts, `k_core/2` loyalist core, and cosine-distance look-alike targeting |
| [fraud_ring_detection.exs](fraud_ring_detection.exs) | Account–infrastructure bipartite projection, `maximal_cliques/2` collusion rings, Personalized PageRank risk propagation, `articulation_points/1` mule relays, cosine distance overlap, and 2-hop investigator `ego_graph/3` |
| [community_detection.exs](community_detection.exs) | Louvain community detection with pure-Elixir label propagation fallback |

## DAGs & Scheduling

| Example | What it demonstrates |
|---|---|
| [dag_build_pipeline.exs](dag_build_pipeline.exs) | CI/CD & ETL DAG: cycle prevention (`Grafi.CycleError`), parallel `DAG.layers/1`, `DAG.critical_path/1`, downstream blast radius (`transitive_closure/1`, `ego_graph/3`), `Layout.sugiyama/1`, and Mermaid export |
| [dag_task_scheduler.exs](dag_task_scheduler.exs) | PERT/CPM scheduling on a weighted DAG: earliest/latest start times, slack analysis, critical vs float tasks, and upstream prerequisites via `transpose/1` + `reachable_from/2` |
| [dag_critical_path.exs](dag_critical_path.exs) | Minimal build-DAG critical path & cycle rejection |

## Routing, Flow & Core Algorithms

| Example | What it demonstrates |
|---|---|
| [logistics_routing.exs](logistics_routing.exs) | Yen's K-shortest failover routes, Dinic max-flow & min s–t cut capacity bottlenecks, `bridges/1` & `articulation_points/1` single points of failure, and weighted `betweenness/2` |
| [shortest_path.exs](shortest_path.exs) | Weighted Dijkstra and A* shortest path |
| [pagerank.exs](pagerank.exs) | PageRank ranking on a directed link graph |
| [cycle_detection.exs](cycle_detection.exs) | Cycle detection, cycle finding, and strongly connected components |

## Export, Engines & Benchmarks

| Example | What it demonstrates |
|---|---|
| [graph_export.exs](graph_export.exs) | Exporting to DOT, JSON, GraphML, GEXF, and Mermaid |
| [nif_availability.exs](nif_availability.exs) | Checking loaded native engines (`:rust` / `:igraph`) and per-call `:engine` selection |
| [large_graph_benchmark.exs](large_graph_benchmark.exs) | Comparing Elixir vs native NIF performance on larger random graphs |
