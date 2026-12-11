//! Multi-level Louvain modularity optimization (undirected graphs).

use super::{
    canonicalize, compose_membership, max_edge_weight, modularity_undirected, CoarseGraph,
    CommunityResult, Rng, SparseWeights,
};
use crate::csr::Graph;
use crate::fault::{At, Fault};

const MAX_LEVELS: usize = 100;
const MAX_PASSES: usize = 100;
const GAIN_EPS: f64 = 1e-12;

/// Louvain community detection at resolution 1.
///
/// Undirected graphs with non-negative weights only. Deterministic via the
/// crate's fixed-seed PRNG; community ids are `0..k-1` in first-occurrence
/// order.
pub fn louvain(g: &Graph) -> Result<CommunityResult, Fault> {
    g.require_undirected()?;
    g.require_non_negative_weights()?;

    let n = g.vertex_count();
    if n == 0 {
        return Ok((Vec::new(), 0.0, 0));
    }

    let max_w = max_edge_weight(g);
    if max_w == 0.0 {
        let membership: Vec<u32> = (0..n as u32).collect();
        return Ok((membership, 0.0, n));
    }

    let mut graph = CoarseGraph::from_graph(g, false, max_w)?;
    if graph.two_m() == 0.0 {
        let membership: Vec<u32> = (0..n as u32).collect();
        return Ok((membership, 0.0, n));
    }

    // `CoarseGraph` normalized `two_m` to 1.0, so `gamma_eff = 1.0` and
    // `GAIN_EPS` is in normalized modularity units regardless of input scale.
    let gamma_eff = 1.0 / graph.two_m();
    let mut rng = Rng::new(Rng::DEFAULT_SEED);
    let mut global_membership: Vec<u32> = (0..n as u32).collect();

    for _ in 0..MAX_LEVELS {
        let cur_n = graph.vertex_count();
        let (mut comm, moved) = local_move(&graph, gamma_eff, &mut rng)?;
        if !moved {
            break;
        }
        let n_comm = canonicalize(&mut comm, cur_n)?;
        compose_membership(&mut global_membership, &comm)?;
        if n_comm >= cur_n || n_comm <= 1 {
            break;
        }
        graph = graph.aggregate(&comm, n_comm)?;
    }

    let n_comm = canonicalize(&mut global_membership, n)?;
    let modularity = modularity_undirected(g, &global_membership, n_comm)?;
    Ok((global_membership, modularity, n_comm))
}

/// Phase 1 of Louvain: sweeps vertices in random order and greedily moves each
/// vertex to the community giving the largest strict modularity gain.
fn local_move(
    graph: &CoarseGraph,
    gamma_eff: f64,
    rng: &mut Rng,
) -> Result<(Vec<u32>, bool), Fault> {
    let n = graph.vertex_count();
    let mut comm: Vec<u32> = (0..n as u32).collect();
    let mut comm_weight = vec![0.0; n];
    let mut comm_size = vec![1usize; n];
    let mut empty_comms: Vec<u32> = Vec::new();
    for u in 0..n {
        *comm_weight.at_mut(u)? = graph.node_weight(u)?;
    }

    let mut order: Vec<usize> = (0..n).collect();
    let mut acc = SparseWeights::new(n);
    let mut any_moved = false;

    for _ in 0..MAX_PASSES {
        rng.shuffle(&mut order);
        let mut pass_moved = false;

        for &u in &order {
            let old_c = *comm.at(u)?;
            let k_u = graph.node_weight(u)?;
            let old_c_idx = old_c as usize;

            acc.clear();
            for (v, w) in graph.arcs(u) {
                acc.add(*comm.at(v)?, w)?;
            }

            let w_old = acc.get(old_c)?;
            let old_size = *comm_size.at(old_c_idx)?;
            let comm_w_old_without = if old_size <= 1 {
                0.0
            } else {
                (*comm_weight.at(old_c_idx)? - k_u).max(0.0)
            };
            let base = w_old - gamma_eff * k_u * comm_w_old_without;

            let mut best_c = old_c;
            let mut best_gain = 0.0;
            let mut to_empty = false;

            // Moving to an empty community is beneficial if staying has
            // negative contribution (e.g., all neighbors left `old_c`).
            if old_size > 1 && -base > best_gain + GAIN_EPS {
                best_gain = -base;
                to_empty = true;
            }

            for &c in acc.touched() {
                if c == old_c {
                    continue;
                }
                let w_c = acc.get(c)?;
                let gain = (w_c - gamma_eff * k_u * *comm_weight.at(c as usize)?) - base;
                if gain > best_gain + GAIN_EPS {
                    best_gain = gain;
                    best_c = c;
                    to_empty = false;
                }
            }

            if to_empty {
                if let Some(fresh) = empty_comms.pop() {
                    best_c = fresh;
                } else {
                    continue;
                }
            }

            if best_c != old_c {
                let best_idx = best_c as usize;
                *comm.at_mut(u)? = best_c;
                *comm_weight.at_mut(old_c_idx)? -= k_u;
                *comm_weight.at_mut(best_idx)? += k_u;
                let old_sz = comm_size.at_mut(old_c_idx)?;
                *old_sz -= 1;
                if *old_sz == 0 {
                    *comm_weight.at_mut(old_c_idx)? = 0.0;
                    empty_comms.push(old_c);
                }
                *comm_size.at_mut(best_idx)? += 1;
                pass_moved = true;
                any_moved = true;
            }
        }

        if !pass_moved {
            break;
        }
    }

    Ok((comm, any_moved))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::community::test_helpers::{nmi, ring_of_cliques};
    use crate::csr::testing::graph;

    #[test]
    fn empty_and_single_vertex() {
        assert_eq!(louvain(&graph(0, false, &[])), Ok((vec![], 0.0, 0)));
        assert_eq!(louvain(&graph(1, false, &[])), Ok((vec![0], 0.0, 1)));
    }

    #[test]
    fn rejects_directed_and_negative() {
        assert_eq!(
            louvain(&graph(2, true, &[(0, 1, 1.0)])),
            Err(Fault::DIRECTED_UNSUPPORTED)
        );
        assert_eq!(
            louvain(&graph(2, false, &[(0, 1, -1.0)])),
            Err(Fault::NEGATIVE_WEIGHT)
        );
    }

    #[test]
    fn zero_weight_graph_keeps_singletons() {
        let g = graph(4, false, &[(0, 1, 0.0), (1, 2, 0.0), (2, 3, 0.0)]);
        assert_eq!(louvain(&g), Ok((vec![0, 1, 2, 3], 0.0, 4)));
    }

    #[test]
    fn ring_of_cliques_high_nmi_and_deterministic() {
        let (g, truth) = ring_of_cliques(8, 6);
        let (m1, q1, k1) = louvain(&g).unwrap();
        let (m2, q2, k2) = louvain(&g).unwrap();
        assert_eq!(m1, m2);
        assert_eq!(q1, q2);
        assert_eq!(k1, k2);
        assert!(nmi(&m1, &truth) >= 0.95, "nmi was {}", nmi(&m1, &truth));
        assert!(q1 > 0.75, "modularity was {q1}");
    }

    #[test]
    fn star_with_100k_leaves_terminates_fast() {
        let leaves = 100_000u32;
        let edges: Vec<(u32, u32, f64)> = (1..=leaves).map(|i| (0, i, 1.0)).collect();
        let g = graph(leaves as usize + 1, false, &edges);
        let (m, q, k) = louvain(&g).unwrap();
        assert_eq!(m.len(), leaves as usize + 1);
        assert!(k >= 1);
        assert!(q.is_finite());
    }
}
