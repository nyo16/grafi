//! Harmonic centrality on the CSR (unweighted BFS and weighted Dijkstra).
//!
//! For each vertex `v`: `sum_{u != v, reachable, d(v, u) > 0} 1.0 / d(v, u)`.
//! Matches `Grafi.Algo.Centrality.harmonic/2` (not normalized by `n - 1`;
//! isolated vertices score `0.0`; zero-weight edges are legal and zero-distance
//! pairs contribute `0.0`).

use crate::csr::{Adjacency, Graph};
use crate::dijkstra::{extend, SingleSource};
use crate::fault::{At, Fault};
use std::collections::VecDeque;

/// Harmonic centrality for every vertex `0..n`.
pub fn harmonic(g: &Graph, weighted: bool) -> Result<Vec<f64>, Fault> {
    if weighted {
        g.require_non_negative_weights()?;
    }

    let n = g.vertex_count();
    if n == 0 {
        return Ok(Vec::new());
    }

    let outgoing = g.outgoing()?;
    // Collapse parallel edges (lightest weight when weighted; single adjacency
    // when unweighted) so each neighbor is visited once per expansion.
    let adj = outgoing.simple();

    if weighted {
        harmonic_weighted(&adj)
    } else {
        harmonic_unweighted(&adj)
    }
}

fn harmonic_unweighted(adj: &Adjacency) -> Result<Vec<f64>, Fault> {
    let n = adj.vertex_count();
    let mut scores = vec![0.0; n];
    let mut dist = vec![0u32; n];
    let mut visited = vec![0u32; n];
    let mut stamp = 0u32;
    let mut queue: VecDeque<usize> = VecDeque::with_capacity(n);

    for s in 0..n {
        stamp = stamp.wrapping_add(1);
        if stamp == 0 {
            visited.fill(0);
            stamp = 1;
        }
        queue.clear();
        *visited.at_mut(s)? = stamp;
        *dist.at_mut(s)? = 0;
        queue.push_back(s);

        let mut score = 0.0;
        while let Some(u) = queue.pop_front() {
            let next_d = *dist.at(u)? + 1;
            let inv = 1.0 / f64::from(next_d);
            for &v32 in adj.neighbors(u) {
                let v = v32 as usize;
                let seen = visited.at_mut(v)?;
                if *seen != stamp {
                    *seen = stamp;
                    *dist.at_mut(v)? = next_d;
                    score += inv;
                    queue.push_back(v);
                }
            }
        }
        *scores.at_mut(s)? = score;
    }

    Ok(scores)
}

fn harmonic_weighted(adj: &Adjacency) -> Result<Vec<f64>, Fault> {
    let n = adj.vertex_count();
    let mut scores = vec![0.0; n];
    let mut search = SingleSource::new(n);

    for s in 0..n {
        let mut score = 0.0;
        search.start(s)?;
        while let Some((u, d)) = search.settle_next()? {
            if u != s && d > 0.0 {
                score += 1.0 / d;
            }
            for (v, w) in adj.arcs(u) {
                search.relax(v, extend(d, w))?;
            }
        }
        *scores.at_mut(s)? = score;
    }

    Ok(scores)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::csr::testing::graph;

    #[test]
    fn empty_and_isolated_vertices() {
        assert_eq!(harmonic(&graph(0, true, &[]), false), Ok(vec![]));
        assert_eq!(harmonic(&graph(3, false, &[]), false), Ok(vec![0.0; 3]));
        assert_eq!(harmonic(&graph(3, true, &[]), true), Ok(vec![0.0; 3]));
    }

    #[test]
    fn rejects_negative_weight_only_when_weighted() {
        let g = graph(2, true, &[(0, 1, -1.0)]);
        assert_eq!(harmonic(&g, true), Err(Fault::NEGATIVE_WEIGHT));
        assert_eq!(harmonic(&g, false), Ok(vec![1.0, 0.0]));
    }

    #[test]
    fn directed_path_unweighted_and_weighted_with_zero_edge() {
        // 0 -> 1 (w=2), 1 -> 2 (w=3), 0 -> 2 (w=10)
        let g = graph(3, true, &[(0, 1, 2.0), (1, 2, 3.0), (0, 2, 10.0)]);
        // Unweighted: 0 reaches 1 (1) and 2 (1) => 2.0; 1 reaches 2 (1) => 1.0; 2 => 0.0.
        let unw = harmonic(&g, false).unwrap();
        assert!((unw[0] - 2.0).abs() < 1e-12);
        assert!((unw[1] - 1.0).abs() < 1e-12);
        assert_eq!(unw[2], 0.0);

        // Weighted: 0 reaches 1 (2.0) and 2 (5.0) => 0.5 + 0.2 = 0.7; 1 reaches 2 (3.0) => 1/3.
        let w = harmonic(&g, true).unwrap();
        assert!((w[0] - 0.7).abs() < 1e-12);
        assert!((w[1] - 1.0 / 3.0).abs() < 1e-12);
        assert_eq!(w[2], 0.0);

        // Zero-weight edge contributes 0.0.
        let gz = graph(2, true, &[(0, 1, 0.0)]);
        assert_eq!(harmonic(&gz, true).unwrap(), vec![0.0, 0.0]);
    }
}
