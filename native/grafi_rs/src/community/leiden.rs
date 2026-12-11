//! Leiden community detection (Traag, Waltman & van Eck, 2019).
//!
//! Mirrors `igraph_community_leiden_simple`: Modularity and Constant Potts
//! Model (CPM) objectives, `beta = 0.01`, iterating until stable. Every
//! returned community is guaranteed to induce a connected subgraph.

use super::{
    canonicalize, compose_membership, group_by_community, max_edge_weight, modularity_undirected,
    CoarseGraph, CommunityResult, Rng, SparseWeights,
};
use crate::csr::Graph;
use crate::fault::{At, Fault};
use std::collections::VecDeque;

const BETA: f64 = 0.01;
const MAX_OUTER_ITERS: usize = 50;
const MAX_LEVELS: usize = 100;
const GAIN_EPS: f64 = 1e-12;
const REFINE_TOL: f64 = 1e-12;

/// Quality objective for [`leiden`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Objective {
    /// Modularity at resolution `gamma` (`node_weight = strength`, `gamma_eff = gamma / (2m)`).
    Modularity,
    /// Constant Potts Model at resolution `gamma` (`node_weight = 1`, `gamma_eff = gamma`).
    Cpm,
}

/// Leiden community detection on an undirected graph.
///
/// The reported modularity is always the undirected modularity at resolution 1,
/// regardless of `objective` and `resolution`, matching `Grafi.Algo.Community.leiden/2`.
pub fn leiden(g: &Graph, resolution: f64, objective: Objective) -> Result<CommunityResult, Fault> {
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

    let unit_weights = matches!(objective, Objective::Cpm);
    // For Modularity, `CoarseGraph` normalizes `two_m` to 1.0 (completely
    // scale-invariant). For CPM, scale both edge weights and `resolution` by
    // `max_w.max(resolution)` so neither overflows `f64::MAX` nor underflows
    // the tolerance floor.
    let cpm_divisor = max_w.max(resolution);
    let weight_divisor = if unit_weights { cpm_divisor } else { max_w };
    let base_graph = CoarseGraph::from_graph(g, unit_weights, weight_divisor)?;

    if base_graph.two_m() == 0.0 {
        let membership: Vec<u32> = (0..n as u32).collect();
        return Ok((membership, 0.0, n));
    }

    let gamma_eff = match objective {
        Objective::Modularity => resolution / base_graph.two_m(),
        Objective::Cpm => resolution / cpm_divisor,
    };
    let eps_scale = if unit_weights {
        base_graph.two_m().max(gamma_eff).max(1.0)
    } else {
        1.0
    };
    let gain_eps = GAIN_EPS * eps_scale;
    let refine_tol = REFINE_TOL * eps_scale;

    let mut rng = Rng::new(Rng::DEFAULT_SEED);
    let mut global_membership: Vec<u32> = (0..n as u32).collect();
    let mut best_quality = base_graph.quality(&global_membership, n, gamma_eff)?;

    for _ in 0..MAX_OUTER_ITERS {
        let candidate = leiden_iteration(
            &base_graph,
            &global_membership,
            gamma_eff,
            gain_eps,
            refine_tol,
            &mut rng,
        )?;
        let mut canon = candidate;
        let k = canonicalize(&mut canon, n)?;
        let quality = base_graph.quality(&canon, k, gamma_eff)?;

        if quality > best_quality + gain_eps {
            best_quality = quality;
            global_membership = canon;
        } else {
            break;
        }
    }

    let n_comm = canonicalize(&mut global_membership, n)?;
    let modularity = modularity_undirected(g, &global_membership, n_comm)?;
    Ok((global_membership, modularity, n_comm))
}

/// One full multi-level Leiden pass starting from `initial_partition` on
/// `base_graph`.
fn leiden_iteration(
    base_graph: &CoarseGraph,
    initial_partition: &[u32],
    gamma_eff: f64,
    gain_eps: f64,
    refine_tol: f64,
    rng: &mut Rng,
) -> Result<Vec<u32>, Fault> {
    let n = base_graph.vertex_count();
    let mut current_graph = base_graph.clone();
    let mut partition = initial_partition.to_vec();
    let mut level_map: Vec<u32> = (0..n as u32).collect();

    for _ in 0..MAX_LEVELS {
        let cur_n = current_graph.vertex_count();
        move_nodes_fast(&current_graph, &mut partition, gamma_eff, gain_eps, rng)?;
        let n_part = canonicalize(&mut partition, cur_n)?;

        // Done when every node at this level is its own community: every
        // super-node was formed by refinement and is already connected.
        if n_part >= cur_n {
            break;
        }

        let (refined, n_refined, agg_init_partition) = refine_partition(
            &current_graph,
            &partition,
            n_part,
            gamma_eff,
            refine_tol,
            rng,
        )?;

        // Termination guard: if refinement could not merge any nodes, stop at
        // the current connected super-nodes rather than aggregating a no-op.
        if n_refined >= cur_n {
            break;
        }

        compose_membership(&mut level_map, &refined)?;
        current_graph = current_graph.aggregate(&refined, n_refined)?;
        partition = agg_init_partition;
    }

    Ok(level_map)
}

/// Queue-based fast local moving (Traag et al., Algorithm 2).
///
/// Only revisits vertices whose neighborhood changed, and allows moving a
/// vertex into an empty community when leaving its current community strictly
/// improves quality.
fn move_nodes_fast(
    graph: &CoarseGraph,
    partition: &mut [u32],
    gamma_eff: f64,
    gain_eps: f64,
    rng: &mut Rng,
) -> Result<(), Fault> {
    let n = graph.vertex_count();
    // Ensure ids are within `0..n` so we can index directly.
    let n_init = canonicalize(partition, n)?;

    let mut comm_weight = vec![0.0; n];
    let mut comm_size = vec![0usize; n];
    for u in 0..n {
        let c = *partition.at(u)? as usize;
        *comm_weight.at_mut(c)? += graph.node_weight(u)?;
        *comm_size.at_mut(c)? += 1;
    }

    let mut empty_comms: Vec<u32> = ((n_init as u32)..(n as u32)).rev().collect();

    let mut order: Vec<usize> = (0..n).collect();
    rng.shuffle(&mut order);
    let mut queue: VecDeque<usize> = order.into_iter().collect();
    let mut in_queue = vec![true; n];

    let mut acc = SparseWeights::new(n);
    // Hard bound on queue pops (Project rule 2: terminate on any input).
    let max_pops = n.saturating_mul(200).max(10_000);
    let mut pops = 0usize;

    while let Some(v) = queue.pop_front() {
        *in_queue.at_mut(v)? = false;
        pops += 1;
        if pops > max_pops {
            break;
        }

        let old_c = *partition.at(v)?;
        let old_c_idx = old_c as usize;
        let nw_v = graph.node_weight(v)?;

        acc.clear();
        for (u, w) in graph.arcs(v) {
            acc.add(*partition.at(u)?, w)?;
        }

        let w_old = acc.get(old_c)?;
        let old_size = *comm_size.at(old_c_idx)?;
        let comm_w_old_without = if old_size <= 1 {
            0.0
        } else {
            (*comm_weight.at(old_c_idx)? - nw_v).max(0.0)
        };
        let remove_val = w_old - gamma_eff * nw_v * comm_w_old_without;

        let mut best_c = old_c;
        let mut best_gain = 0.0;
        let mut to_empty = false;

        if old_size > 1 && -remove_val > best_gain + gain_eps {
            best_gain = -remove_val;
            to_empty = true;
        }

        for &c in acc.touched() {
            if c == old_c {
                continue;
            }
            let w_c = acc.get(c)?;
            let gain = (w_c - gamma_eff * nw_v * *comm_weight.at(c as usize)?) - remove_val;
            if gain > best_gain + gain_eps {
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
            *partition.at_mut(v)? = best_c;
            *comm_weight.at_mut(old_c_idx)? -= nw_v;
            *comm_weight.at_mut(best_idx)? += nw_v;
            let old_sz = comm_size.at_mut(old_c_idx)?;
            *old_sz -= 1;
            if *old_sz == 0 {
                *comm_weight.at_mut(old_c_idx)? = 0.0;
                empty_comms.push(old_c);
            }
            *comm_size.at_mut(best_idx)? += 1;

            for (u, _) in graph.arcs(v) {
                if *partition.at(u)? != best_c && !*in_queue.at(u)? {
                    *in_queue.at_mut(u)? = true;
                    queue.push_back(u);
                }
            }
        }
    }

    Ok(())
}

/// Leiden refinement phase (Traag et al., Algorithm 3).
///
/// Within each coarse community `S` of `partition`, starts from singletons and
/// greedily/probabilistically merges well-connected nodes along positive edges
/// inside `S`. Every resulting refined community is strictly a connected
/// subset of a single coarse community `S`.
///
/// Returns `(refined_membership, n_refined, agg_init_partition)` where
/// `agg_init_partition[r]` is the coarse community of refined cluster `r`.
fn refine_partition(
    graph: &CoarseGraph,
    partition: &[u32],
    n_part: usize,
    gamma_eff: f64,
    refine_tol: f64,
    rng: &mut Rng,
) -> Result<(Vec<u32>, usize, Vec<u32>), Fault> {
    let n = graph.vertex_count();
    let (comm_offsets, comm_members) = group_by_community(partition, n_part)?;

    // Total node_weight of each coarse community S.
    let mut coarse_weight = vec![0.0; n_part];
    // Total edge weight from node v to other nodes inside its coarse community S.
    let mut node_in_s_weight = vec![0.0; n];
    for v in 0..n {
        let s = *partition.at(v)? as usize;
        *coarse_weight.at_mut(s)? += graph.node_weight(v)?;
        let mut w_in = 0.0;
        for (u, w) in graph.arcs(v) {
            if *partition.at(u)? as usize == s {
                w_in += w;
            }
        }
        *node_in_s_weight.at_mut(v)? = w_in;
    }

    let mut refined: Vec<u32> = (0..n as u32).collect();
    let mut ref_weight = vec![0.0; n];
    let mut ref_size = vec![1usize; n];
    let mut ref_ext_weight = node_in_s_weight.clone();
    for v in 0..n {
        *ref_weight.at_mut(v)? = graph.node_weight(v)?;
    }

    let mut acc = SparseWeights::new(n);
    let mut members_buf: Vec<u32> = Vec::new();
    let mut candidates: Vec<(u32, f64)> = Vec::new();

    for s in 0..n_part {
        let start = *comm_offsets.at(s)?;
        let end = *comm_offsets.at(s + 1)?;
        let group = comm_members.get(start..end).ok_or(Fault::INTERNAL)?;
        if group.len() <= 1 {
            continue;
        }

        let s_weight = *coarse_weight.at(s)?;
        members_buf.clear();
        members_buf.extend_from_slice(group);
        rng.shuffle(&mut members_buf);

        for &v32 in &members_buf {
            let v = v32 as usize;
            let r_v = *refined.at(v)?;
            // Only merge nodes that are still singletons in the refined partition.
            if *ref_size.at(r_v as usize)? != 1 {
                continue;
            }

            let nw_v = graph.node_weight(v)?;
            let w_v_in_s = *node_in_s_weight.at(v)?;
            // Node v must be well-connected to the rest of its coarse community S.
            if w_v_in_s + refine_tol < gamma_eff * nw_v * (s_weight - nw_v) {
                continue;
            }

            acc.clear();
            for (u, w) in graph.arcs(v) {
                if *partition.at(u)? as usize == s {
                    let r_u = *refined.at(u)?;
                    if r_u != r_v {
                        acc.add(r_u, w)?;
                    }
                }
            }

            candidates.clear();
            let mut max_delta = f64::NEG_INFINITY;

            for &r in acc.touched() {
                let r_idx = r as usize;
                let rw = *ref_weight.at(r_idx)?;
                let ext = *ref_ext_weight.at(r_idx)?;
                // Candidate sub-community r must be well-connected inside S.
                if ext + refine_tol < gamma_eff * rw * (s_weight - rw) {
                    continue;
                }
                let w_vr = acc.get(r)?;
                let delta = w_vr - gamma_eff * nw_v * rw;
                if delta >= -refine_tol {
                    if delta > max_delta {
                        max_delta = delta;
                    }
                    candidates.push((r, delta));
                }
            }

            if candidates.is_empty() {
                continue;
            }

            // Softmax selection proportional to exp(delta / BETA), shifted by
            // `max_delta` so the exponent is always <= 0 (never overflows).
            let mut total_prob = 0.0;
            for &(_, delta) in &candidates {
                total_prob += ((delta - max_delta) / BETA).exp();
            }

            let target = rng.next_f64() * total_prob;
            let mut chosen = candidates.at(0)?.0;
            let mut cumulative = 0.0;
            for &(r, delta) in &candidates {
                cumulative += ((delta - max_delta) / BETA).exp();
                if cumulative >= target {
                    chosen = r;
                    break;
                }
            }

            let chosen_idx = chosen as usize;
            let r_v_idx = r_v as usize;
            let w_v_chosen = acc.get(chosen)?;

            *refined.at_mut(v)? = chosen;
            *ref_size.at_mut(r_v_idx)? = 0;
            *ref_size.at_mut(chosen_idx)? += 1;
            *ref_weight.at_mut(r_v_idx)? = 0.0;
            *ref_weight.at_mut(chosen_idx)? += nw_v;
            // Edges between v and `chosen` become internal to `chosen`.
            let ext_slot = ref_ext_weight.at_mut(chosen_idx)?;
            *ext_slot = (*ext_slot + w_v_in_s - 2.0 * w_v_chosen).max(0.0);
        }
    }

    let n_refined = canonicalize(&mut refined, n)?;
    let mut agg_init_partition = vec![0u32; n_refined];
    for v in 0..n {
        let r = *refined.at(v)? as usize;
        *agg_init_partition.at_mut(r)? = *partition.at(v)?;
    }

    Ok((refined, n_refined, agg_init_partition))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::community::test_helpers::{all_communities_connected, nmi, ring_of_cliques};
    use crate::csr::testing::{graph, random_edges};

    #[test]
    fn empty_and_single_vertex() {
        assert_eq!(
            leiden(&graph(0, false, &[]), 1.0, Objective::Modularity),
            Ok((vec![], 0.0, 0))
        );
        assert_eq!(
            leiden(&graph(1, false, &[]), 1.0, Objective::Cpm),
            Ok((vec![0], 0.0, 1))
        );
    }

    #[test]
    fn rejects_directed_and_negative() {
        assert_eq!(
            leiden(&graph(2, true, &[(0, 1, 1.0)]), 1.0, Objective::Modularity),
            Err(Fault::DIRECTED_UNSUPPORTED)
        );
        assert_eq!(
            leiden(&graph(2, false, &[(0, 1, -0.5)]), 1.0, Objective::Cpm),
            Err(Fault::NEGATIVE_WEIGHT)
        );
    }

    #[test]
    fn zero_weight_graph_keeps_singletons() {
        let g = graph(4, false, &[(0, 1, 0.0), (1, 2, 0.0)]);
        assert_eq!(
            leiden(&g, 1.0, Objective::Modularity),
            Ok((vec![0, 1, 2, 3], 0.0, 4))
        );
        assert_eq!(
            leiden(&g, 0.5, Objective::Cpm),
            Ok((vec![0, 1, 2, 3], 0.0, 4))
        );
    }

    #[test]
    fn ring_of_cliques_modularity_and_cpm_high_nmi() {
        let (g, truth) = ring_of_cliques(8, 6);

        let (m1, q1, k1) = leiden(&g, 1.0, Objective::Modularity).unwrap();
        let (m2, q2, k2) = leiden(&g, 1.0, Objective::Modularity).unwrap();
        assert_eq!(m1, m2);
        assert_eq!(q1, q2);
        assert_eq!(k1, k2);
        assert!(
            nmi(&m1, &truth) >= 0.95,
            "modularity nmi {}",
            nmi(&m1, &truth)
        );
        assert!(all_communities_connected(&g, &m1, k1));

        let (mc, qc, kc) = leiden(&g, 0.5, Objective::Cpm).unwrap();
        assert!(nmi(&mc, &truth) >= 0.95, "cpm nmi {}", nmi(&mc, &truth));
        assert!(all_communities_connected(&g, &mc, kc));
        assert!(qc > 0.75);
    }

    #[test]
    fn communities_are_always_connected_on_random_graphs() {
        for seed in 1..=10 {
            let g = graph(80, false, &random_edges(80, 220, seed));
            for (obj, res) in [
                (Objective::Modularity, 0.5),
                (Objective::Modularity, 1.0),
                (Objective::Modularity, 2.0),
                (Objective::Cpm, 0.2),
                (Objective::Cpm, 0.8),
            ] {
                let (m, q, k) = leiden(&g, res, obj).unwrap();
                assert_eq!(m.len(), 80);
                assert!(q.is_finite());
                assert!(
                    all_communities_connected(&g, &m, k),
                    "disconnected community for seed={seed}, obj={obj:?}, res={res}"
                );
            }
        }
    }

    #[test]
    fn star_with_100k_leaves_terminates_fast() {
        let leaves = 100_000u32;
        let edges: Vec<(u32, u32, f64)> = (1..=leaves).map(|i| (0, i, 1.0)).collect();
        let g = graph(leaves as usize + 1, false, &edges);
        let (m, q, k) = leiden(&g, 1.0, Objective::Modularity).unwrap();
        assert_eq!(m.len(), leaves as usize + 1);
        assert!(all_communities_connected(&g, &m, k));
        assert!(q.is_finite());
    }
}
