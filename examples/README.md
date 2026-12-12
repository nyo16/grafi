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
| [aml_cycle_tracing.exs](aml_cycle_tracing.exs) | Anti-money-laundering round-tripping loops (`simple_cycles/2`), hop-bounded fund tracing (`all_simple_paths/4`), attributed VF2 shell-layering motifs (`:node_match` & `:edge_match`), SCCs, and investigator `ego_graph/3` |
| [social_network_analysis.exs](social_network_analysis.exs) | Homophily (`attribute_assortativity/2`, `degree_assortativity/1`), `reciprocity/1`, `average_shortest_path_length/2`, `global_efficiency/2`, `rich_club_coefficient/1`, HITS, harmonic centrality, and `k_core/2` |
| [community_detection.exs](community_detection.exs) | Louvain community detection with pure-Elixir label propagation fallback |

## DAGs, Lineage & Scheduling

| Example | What it demonstrates |
|---|---|
| [dag_build_pipeline.exs](dag_build_pipeline.exs) | CI/CD & ETL DAG: cycle prevention (`Grafi.CycleError`), parallel `DAG.layers/1`, `DAG.critical_path/1`, downstream blast radius (`transitive_closure/1`, `ego_graph/3`), `Layout.sugiyama/1`, and Mermaid export |
| [data_lineage_optimizer.exs](data_lineage_optimizer.exs) | dbt/Airflow lineage optimization: pruning redundant edges with `DAG.transitive_reduction/1`, pipeline diffing (`difference/2`), incident root-cause `lowest_common_ancestor/3`, and `ancestors/2` / `descendants/2` |
| [conflict_free_scheduling.exs](conflict_free_scheduling.exs) | Conflict-free CI/shift timetabling with `greedy_color/2` (`:dsatur`, `:largest_first`, `:smallest_last`), `valid_coloring?/2`, `k_core/2` contention clusters, and non-bipartite peer pairing via `max_cardinality_matching/2` (Edmonds' Blossom) |
| [dag_task_scheduler.exs](dag_task_scheduler.exs) | PERT/CPM scheduling on a weighted DAG: earliest/latest start times, slack analysis, critical vs float tasks, and upstream prerequisites via `transpose/1` + `reachable_from/2` |
| [dag_critical_path.exs](dag_critical_path.exs) | Minimal build-DAG critical path & cycle rejection |

## Infrastructure, Flow & Routing

| Example | What it demonstrates |
|---|---|
| [microservice_resilience.exs](microservice_resilience.exs) | Mandatory SPOF chokepoints (`immediate_dominators/3`), blast radius (`ancestors/2`, `descendants/2`), global minimum bandwidth cut (`stoer_wagner/2`), `edge_betweenness/2`, `bridges/1`, and `articulation_points/1` |
| [supply_chain_min_cost.exs](supply_chain_min_cost.exs) | Multi-warehouse capacitated dispatch at minimum total cost (`min_cost_max_flow/4`), demand-scaling cost curves, and comparison with Dinic `max_flow/4` |
| [fleet_route_inspection.exs](fleet_route_inspection.exs) | Street/utility inspection via `eulerize/1` + `eulerian_circuit/2` (Chinese Postman), minimum fiber backbone (`steiner_tree/3`), and 2-opt optimal delivery tour (`tsp/2`) |
| [logistics_routing.exs](logistics_routing.exs) | Yen's K-shortest failover routes, Dinic max-flow & min s–t cut capacity bottlenecks, `bridges/1` & `articulation_points/1` single points of failure, and weighted `betweenness/2` |
| [shortest_path.exs](shortest_path.exs) | Weighted Dijkstra and A* shortest path |
| [pagerank.exs](pagerank.exs) | PageRank ranking on a directed link graph |
| [cycle_detection.exs](cycle_detection.exs) | Cycle detection, cycle finding, and strongly connected components |

## Graph ML & Embeddings

| Example | What it demonstrates |
|---|---|
| [graph_ml_fastrp.exs](graph_ml_fastrp.exs) | Rust-accelerated `fast_rp/2` dense node embeddings, `embedding_similarity/2`, `embedding_distance/2`, `embedding_top_k/4`, and Node2Vec BFS- vs DFS-biased `random_walks/2` |

## Export, Engines & Benchmarks

| Example | What it demonstrates |
|---|---|
| [graph_export.exs](graph_export.exs) | Exporting to DOT, JSON, GraphML, GEXF, and Mermaid |
| [nif_availability.exs](nif_availability.exs) | Checking loaded native engines (`:rust` / `:igraph`) and per-call `:engine` selection |
| [large_graph_benchmark.exs](large_graph_benchmark.exs) | Comparing Elixir vs native NIF performance on larger random graphs |
