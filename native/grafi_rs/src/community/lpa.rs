//! Fast label propagation (Raghavan et al., 2007; queue-based `IGRAPH_LPA_FAST`
//! in `IGRAPH_ALL` mode).
//!
//! Edge direction is ignored during propagation, zero-weight edges carry no
//! vote, and ties among dominant labels are broken uniformly at random via the
//! fixed-seed PRNG. Reported modularity uses the directed formula when the
//! input graph is directed (matching `c_src/grafi_nif.cpp`).

use super::{
    canonicalize, max_edge_weight, modularity_directed, modularity_undirected, CommunityResult,
    Rng, SparseWeights,
};
use crate::csr::Graph;
use crate::fault::{At, Fault};
use std::collections::VecDeque;

const TIE_TOL: f64 = 1e-12;

/// Label propagation community detection on directed or undirected graphs.
pub fn label_propagation(g: &Graph) -> Result<CommunityResult, Fault> {
    g.require_non_negative_weights()?;

    let n = g.vertex_count();
    if n == 0 {
        return Ok((Vec::new(), 0.0, 0));
    }

    let max_edge_w = max_edge_weight(g);
    if max_edge_w == 0.0 {
        let labels: Vec<u32> = (0..n as u32).collect();
        return Ok((labels, 0.0, n));
    }

    // `IGRAPH_ALL`: ignore edge direction when propagating labels.
    let sym = g.symmetric()?;

    let mut labels: Vec<u32> = (0..n as u32).collect();
    let mut rng = Rng::new(Rng::DEFAULT_SEED);

    let mut order: Vec<usize> = (0..n).collect();
    rng.shuffle(&mut order);
    let mut queue: VecDeque<usize> = order.into_iter().collect();
    let mut in_queue = vec![true; n];

    let mut acc = SparseWeights::new(n);
    let mut best_labels: Vec<u32> = Vec::new();
    // Bounded pops prevent oscillation on bipartite/adversarial inputs.
    let max_pops = n.saturating_mul(200).max(10_000);
    let mut pops = 0usize;

    while let Some(v) = queue.pop_front() {
        *in_queue.at_mut(v)? = false;
        pops += 1;
        if pops > max_pops {
            break;
        }

        acc.clear();
        for (u, raw_w) in sym.arcs(v) {
            if raw_w > 0.0 {
                acc.add(*labels.at(u)?, raw_w / max_edge_w)?;
            }
        }

        if acc.touched().is_empty() {
            continue;
        }

        let mut max_w = 0.0f64;
        for &lbl in acc.touched() {
            let w = acc.get(lbl)?;
            if w > max_w {
                max_w = w;
            }
        }

        let current = *labels.at(v)?;
        let threshold = max_w * (1.0 - TIE_TOL);
        // Keep the current label when it is already tied for dominant: this
        // prevents endless ping-pong on stars and bipartite graphs.
        if acc.get(current)? >= threshold {
            continue;
        }

        best_labels.clear();
        for &lbl in acc.touched() {
            if acc.get(lbl)? >= threshold {
                best_labels.push(lbl);
            }
        }

        if best_labels.is_empty() {
            continue;
        }
        let chosen = *best_labels.at(rng.next_usize(best_labels.len()))?;
        if chosen != current {
            *labels.at_mut(v)? = chosen;
            for (u, w) in sym.arcs(v) {
                if w > 0.0 && u != v && *labels.at(u)? != chosen && !*in_queue.at(u)? {
                    *in_queue.at_mut(u)? = true;
                    queue.push_back(u);
                }
            }
        }
    }

    let n_comm = canonicalize(&mut labels, n)?;
    let modularity = if g.is_directed() {
        modularity_directed(g, &labels, n_comm)?
    } else {
        modularity_undirected(g, &labels, n_comm)?
    };
    Ok((labels, modularity, n_comm))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::community::test_helpers::{nmi, ring_of_cliques};
    use crate::csr::testing::graph;

    #[test]
    fn empty_and_single_vertex() {
        assert_eq!(
            label_propagation(&graph(0, false, &[])),
            Ok((vec![], 0.0, 0))
        );
        assert_eq!(
            label_propagation(&graph(1, true, &[])),
            Ok((vec![0], 0.0, 1))
        );
    }

    #[test]
    fn rejects_negative_weights() {
        assert_eq!(
            label_propagation(&graph(2, false, &[(0, 1, -1.0)])),
            Err(Fault::NEGATIVE_WEIGHT)
        );
    }

    #[test]
    fn zero_weight_edges_carry_no_vote() {
        let g = graph(3, false, &[(0, 1, 0.0), (1, 2, 0.0)]);
        assert_eq!(label_propagation(&g), Ok((vec![0, 1, 2], 0.0, 3)));
    }

    #[test]
    fn directed_disjoint_cycles_stay_separate() {
        let g = graph(
            8,
            true,
            &[
                (0, 1, 1.0),
                (1, 2, 1.0),
                (2, 3, 1.0),
                (3, 0, 1.0),
                (4, 5, 1.0),
                (5, 6, 1.0),
                (6, 7, 1.0),
                (7, 4, 1.0),
            ],
        );
        let (m, q, k) = label_propagation(&g).unwrap();
        assert!(k >= 2);
        assert!(q.is_finite());
        for i in 0..4 {
            for j in 4..8 {
                assert_ne!(m[i], m[j]);
            }
        }
    }

    #[test]
    fn ring_of_cliques_high_nmi_and_deterministic() {
        let (g, truth) = ring_of_cliques(8, 6);
        let (m1, q1, k1) = label_propagation(&g).unwrap();
        let (m2, q2, k2) = label_propagation(&g).unwrap();
        assert_eq!(m1, m2);
        assert_eq!(q1, q2);
        assert_eq!(k1, k2);
        assert!(nmi(&m1, &truth) >= 0.95, "nmi was {}", nmi(&m1, &truth));
    }

    #[test]
    fn star_with_100k_leaves_terminates_fast() {
        let leaves = 100_000u32;
        let edges: Vec<(u32, u32, f64)> = (1..=leaves).map(|i| (0, i, 1.0)).collect();
        let g = graph(leaves as usize + 1, false, &edges);
        let (m, q, k) = label_propagation(&g).unwrap();
        assert_eq!(m.len(), leaves as usize + 1);
        assert_eq!(k, 1);
        assert!((q - 0.0).abs() < 1e-12);
    }
}
