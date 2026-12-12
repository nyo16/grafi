//! Closeness centrality.
//!
//! Contract (`nif_closeness/1`, `closeness_elixir` in
//! `lib/grafi/algo/centrality.ex`): edge weights are path lengths and must be
//! positive. A vertex scores the number of other vertices it reaches divided
//! by the sum of its distances to them (Wasserman-Faust: normalised by the
//! reachable set, not by `n - 1`), and `0.0` when it reaches none. Distances
//! follow the edges outwards; an undirected graph is walked both ways.

use crate::csr::Graph;
use crate::dijkstra::{extend, SingleSource};
use crate::fault::Fault;

/// Closeness per vertex index.
///
/// A zero or negative weight is `non_positive_weight`.
pub fn closeness(g: &Graph) -> Result<Vec<f64>, Fault> {
    g.require_positive_weights()?;
    let n = g.vertex_count();
    let adj = g.outgoing()?;
    let mut search = SingleSource::new(n);
    let mut scores = Vec::with_capacity(n);

    for source in 0..n {
        let mut others = 0usize;
        let mut total = 0.0;
        search.start(source)?;
        while let Some((v, distance)) = search.settle_next()? {
            if v != source {
                others += 1;
                total += distance;
            }
            for (w, weight) in adj.arcs(v) {
                search.relax(w, extend(distance, weight))?;
            }
        }
        // A total that overflowed to infinity divides to 0.0, so the score
        // is finite either way.
        scores.push(if total > 0.0 {
            others as f64 / total
        } else {
            0.0
        });
    }
    Ok(scores)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::csr::testing::{graph, random_edges};

    type Edges = [(u32, u32, f64)];

    #[test]
    fn scores_count_the_reachable_set_only() {
        let g = graph(4, true, &[(0, 1, 1.0), (1, 2, 1.0)]);
        // 0 reaches 1 and 2 at distances 1 and 2; 1 reaches 2; 2 and the
        // isolated 3 reach nothing.
        assert_eq!(closeness(&g), Ok(vec![2.0 / 3.0, 1.0, 0.0, 0.0]));
    }

    #[test]
    fn undirected_graphs_are_walked_both_ways() {
        let g = graph(3, false, &[(0, 1, 2.0), (1, 2, 2.0)]);
        assert_eq!(closeness(&g), Ok(vec![2.0 / 6.0, 2.0 / 4.0, 2.0 / 6.0]));
    }

    #[test]
    fn parallel_edges_and_self_loops_do_not_shorten_or_lengthen_paths() {
        let g = graph(
            2,
            true,
            &[(0, 1, 4.0), (0, 1, 0.5), (0, 0, 0.25), (1, 1, 3.0)],
        );
        assert_eq!(closeness(&g), Ok(vec![2.0, 0.0]));
    }

    #[test]
    fn empty_and_single_vertex_graphs() {
        assert_eq!(closeness(&graph(0, false, &[])), Ok(vec![]));
        assert_eq!(closeness(&graph(1, true, &[])), Ok(vec![0.0]));
        assert_eq!(closeness(&graph(1, false, &[(0, 0, 1.0)])), Ok(vec![0.0]));
    }

    #[test]
    fn weights_must_be_positive() {
        let zero = graph(3, true, &[(0, 1, 1.0), (1, 2, 0.0)]);
        let negative = graph(3, false, &[(0, 1, 1.0), (1, 2, -2.0)]);
        assert_eq!(closeness(&zero), Err(Fault::NON_POSITIVE_WEIGHT));
        assert_eq!(closeness(&negative), Err(Fault::NON_POSITIVE_WEIGHT));
    }

    #[test]
    fn distances_past_the_largest_float_give_a_finite_score() {
        let g = graph(3, true, &[(0, 1, 1.0e308), (1, 2, 1.0e308)]);
        // 0's distances sum to infinity.
        assert_eq!(closeness(&g), Ok(vec![0.0, 1.0 / 1.0e308, 0.0]));
    }

    /// All-pairs distances by relaxing through every vertex in turn.
    fn floyd_warshall(n: usize, directed: bool, edges: &Edges) -> Vec<Vec<f64>> {
        let mut d = vec![vec![f64::INFINITY; n]; n];
        for &(u, v, w) in edges {
            let (u, v) = (u as usize, v as usize);
            d[u][v] = d[u][v].min(w);
            if !directed {
                d[v][u] = d[v][u].min(w);
            }
        }
        for (v, row) in d.iter_mut().enumerate() {
            row[v] = 0.0;
        }
        for k in 0..n {
            for i in 0..n {
                for j in 0..n {
                    let through = d[i][k] + d[k][j];
                    if through < d[i][j] {
                        d[i][j] = through;
                    }
                }
            }
        }
        d
    }

    fn reference(n: usize, directed: bool, edges: &Edges) -> Vec<f64> {
        floyd_warshall(n, directed, edges)
            .iter()
            .enumerate()
            .map(|(s, row)| {
                let others: Vec<f64> = row
                    .iter()
                    .enumerate()
                    .filter(|&(t, d)| t != s && d.is_finite())
                    .map(|(_, &d)| d)
                    .collect();
                let total: f64 = others.iter().sum();
                if total > 0.0 {
                    others.len() as f64 / total
                } else {
                    0.0
                }
            })
            .collect()
    }

    #[test]
    fn random_multigraphs_agree_with_floyd_warshall() {
        for seed in 0..150 {
            for directed in [true, false] {
                for (n, m) in [(5, 4), (10, 12), (16, 60)] {
                    let edges = random_edges(n, m, seed);
                    let found = closeness(&graph(n as usize, directed, &edges)).unwrap();
                    let expected = reference(n as usize, directed, &edges);

                    assert_eq!(found.len(), expected.len());
                    for (v, (a, b)) in found.iter().zip(&expected).enumerate() {
                        assert!(
                            (a - b).abs() <= 1e-12 * b.abs(),
                            "directed {directed}, n {n}, m {m}, seed {seed}, vertex {v}: {a} vs {b}"
                        );
                    }
                }
            }
        }
    }

    /// Distances from `source` by relaxing every edge until nothing changes.
    fn bellman_ford(n: usize, edges: &Edges, source: usize) -> Vec<f64> {
        let mut d = vec![f64::INFINITY; n];
        d[source] = 0.0;
        for _ in 0..n {
            let mut changed = false;
            for &(u, v, w) in edges {
                for (a, b) in [(u as usize, v as usize), (v as usize, u as usize)] {
                    if d[a] + w < d[b] {
                        d[b] = d[a] + w;
                        changed = true;
                    }
                }
            }
            if !changed {
                break;
            }
        }
        d
    }

    #[test]
    fn two_thousand_vertices() {
        let (n, m) = (2_000u32, 10_000usize);
        let edges = random_edges(n, m, 42);
        let g = graph(n as usize, false, &edges);

        let start = std::time::Instant::now();
        let scores = closeness(&g).unwrap();
        println!("closeness, n {n}, m {m}: {:?}", start.elapsed());

        assert_eq!(scores.len(), n as usize);
        for source in (0..n as usize).step_by(40) {
            let d = bellman_ford(n as usize, &edges, source);
            let others = d.iter().filter(|x| x.is_finite()).count() - 1;
            let total: f64 = d.iter().filter(|x| x.is_finite()).sum();
            let expected = if total > 0.0 {
                others as f64 / total
            } else {
                0.0
            };
            assert!(
                (scores[source] - expected).abs() <= 1e-12 * expected,
                "vertex {source}: {} vs {expected}",
                scores[source]
            );
        }
    }
}
