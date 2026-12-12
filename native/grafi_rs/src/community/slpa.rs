//! Overlapping community detection via SLPA (Speaker-Listener Label
//! Propagation Algorithm, Xie, Szymanski & Liu 2011).
//!
//! Operates on the undirected symmetric view of the graph (edge direction is
//! ignored, matching `label_propagation`). Each vertex keeps a memory of
//! received labels across `iterations` rounds; at the end, labels whose
//! relative frequency meets `threshold` survive, allowing bridge vertices to
//! belong to multiple communities.

use crate::community::Rng;
use crate::csr::Graph;
use crate::fault::{At, Fault};

/// Overlapping community result: `(per_vertex_communities, n_communities)`.
/// Communities are canonically numbered `0..n_communities-1` in order of first
/// appearance by vertex index, and each vertex's community list is sorted.
pub type SlpaResult = (Vec<Vec<u32>>, usize);

/// Runs deterministic SLPA on `g`.
pub fn slpa(g: &Graph, iterations: usize, threshold: f64, seed: u64) -> Result<SlpaResult, Fault> {
    g.require_non_negative_weights()?;
    if iterations == 0 {
        return Err(Fault("invalid_iterations"));
    }
    if !threshold.is_finite() || threshold <= 0.0 || threshold > 1.0 {
        return Err(Fault("invalid_threshold"));
    }

    let n = g.vertex_count();
    if n == 0 {
        return Ok((Vec::new(), 0));
    }

    let adj = g.symmetric()?;
    let mut rng = Rng::new(seed);

    let mut memory: Vec<Vec<u32>> = (0..n)
        .map(|u| {
            let mut m = Vec::with_capacity(iterations.saturating_add(1).min(1024));
            m.push(u as u32);
            m
        })
        .collect();

    let mut order: Vec<usize> = (0..n).collect();
    // Stamp-based scratch table avoids allocating a HashMap per vertex per round.
    let mut weight_by_label = vec![0.0_f64; n];
    let mut stamp = vec![0u32; n];
    let mut cur_stamp = 0u32;
    let mut touched: Vec<u32> = Vec::new();

    for _ in 0..iterations {
        rng.shuffle(&mut order);

        for &u in &order {
            cur_stamp = cur_stamp.wrapping_add(1);
            if cur_stamp == 0 {
                stamp.fill(0);
                cur_stamp = 1;
            }
            touched.clear();

            for (w, edge_w) in adj.arcs(u) {
                if w == u || edge_w <= 0.0 {
                    continue;
                }
                let speaker_mem = memory.at(w)?;
                let pick = rng.next_usize(speaker_mem.len());
                let label = *speaker_mem.at(pick)?;
                let l_idx = label as usize;
                let s = stamp.at_mut(l_idx)?;
                if *s != cur_stamp {
                    *s = cur_stamp;
                    *weight_by_label.at_mut(l_idx)? = edge_w;
                    touched.push(label);
                } else {
                    *weight_by_label.at_mut(l_idx)? += edge_w;
                }
            }

            if touched.is_empty() {
                continue;
            }

            // Break ties randomly with our seeded RNG so the smallest initial
            // label does not flood across bridges in early rounds (Xie et al. 2011).
            let mut best_label = *touched.at(0)?;
            let mut best_weight = *weight_by_label.at(best_label as usize)?;
            let mut ties = 1usize;
            for &label in touched.iter().skip(1) {
                let w = *weight_by_label.at(label as usize)?;
                if w > best_weight {
                    best_weight = w;
                    best_label = label;
                    ties = 1;
                } else if w == best_weight {
                    ties += 1;
                    if rng.next_usize(ties) == 0 {
                        best_label = label;
                    }
                }
            }

            memory.at_mut(u)?.push(best_label);
        }
    }

    // Post-process memories with threshold `r`: build raw communities, prune
    // any community that is a duplicate or strict subset of a larger one
    // (Xie, Szymanski & Liu 2011), then canonicalize IDs by first vertex.
    let mut raw_comms: Vec<Vec<u32>> = vec![Vec::new(); n];
    for (u, mem) in memory.iter_mut().enumerate() {
        mem.sort_unstable();
        let total = mem.len() as f64;
        let mut kept: Vec<u32> = Vec::new();
        let mut best_label = *mem.first().ok_or(Fault::INTERNAL)?;
        let mut best_count = 0usize;

        let mut i = 0;
        while i < mem.len() {
            let label = *mem.at(i)?;
            let start = i;
            while i < mem.len() && *mem.at(i)? == label {
                i += 1;
            }
            let count = i - start;
            if count > best_count || (count == best_count && label < best_label) {
                best_count = count;
                best_label = label;
            }
            if (count as f64) / total >= threshold {
                kept.push(label);
            }
        }

        if kept.is_empty() {
            kept.push(best_label);
        }

        for label in kept {
            raw_comms.at_mut(label as usize)?.push(u as u32);
        }
    }

    let mut non_empty: Vec<Vec<u32>> = raw_comms.into_iter().filter(|c| !c.is_empty()).collect();
    // Largest communities first so subset checks only ever test against kept supersets.
    non_empty.sort_by(|a, b| b.len().cmp(&a.len()).then_with(|| a.cmp(b)));

    let mut kept_comms: Vec<Vec<u32>> = Vec::new();
    let mut vertex_to_kept: Vec<Vec<usize>> = vec![Vec::new(); n];
    for cand in non_empty {
        // Pick the member belonging to the fewest kept communities to minimize checks.
        let mut pivot_u = *cand.first().ok_or(Fault::INTERNAL)? as usize;
        let mut min_occ = vertex_to_kept.at(pivot_u)?.len();
        for &u in cand.iter().skip(1) {
            let occ = vertex_to_kept.at(u as usize)?.len();
            if occ < min_occ {
                min_occ = occ;
                pivot_u = u as usize;
                if min_occ == 0 {
                    break;
                }
            }
        }

        let mut is_sub = false;
        for &cid in vertex_to_kept.at(pivot_u)? {
            if is_sorted_subset(&cand, kept_comms.at(cid)?) {
                is_sub = true;
                break;
            }
        }
        if !is_sub {
            let cid = kept_comms.len();
            for &u in &cand {
                vertex_to_kept.at_mut(u as usize)?.push(cid);
            }
            kept_comms.push(cand);
        }
    }

    // Canonicalize community IDs 0..k-1 in order of first appearance by vertex index.
    let mut remap = vec![u32::MAX; kept_comms.len()];
    let mut next_comm = 0u32;
    let mut memberships: Vec<Vec<u32>> = Vec::with_capacity(n);
    for cids in &vertex_to_kept {
        let mut canonical = Vec::with_capacity(cids.len());
        for &cid in cids {
            let slot = remap.at_mut(cid)?;
            if *slot == u32::MAX {
                *slot = next_comm;
                next_comm += 1;
            }
            canonical.push(*slot);
        }
        canonical.sort_unstable();
        canonical.dedup();
        memberships.push(canonical);
    }

    Ok((memberships, next_comm as usize))
}

/// Returns true iff every element of sorted slice `sub` appears in sorted slice `sup`.
fn is_sorted_subset(sub: &[u32], sup: &[u32]) -> bool {
    if sub.len() > sup.len() {
        return false;
    }
    let mut j = 0usize;
    for &x in sub {
        while let Some(&y) = sup.get(j) {
            if y < x {
                j += 1;
            } else {
                break;
            }
        }
        match sup.get(j) {
            Some(&y) if y == x => j += 1,
            _ => return false,
        }
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::csr::testing::graph;

    #[test]
    fn two_cliques_sharing_a_bridge_vertex_produce_overlap() {
        // K5 on {0,1,2,3,4} and K5 on {4,5,6,7,8} sharing vertex 4.
        let mut edges = Vec::new();
        for i in 0..5u32 {
            for j in (i + 1)..5u32 {
                edges.push((i, j, 1.0));
            }
        }
        for i in 4..9u32 {
            for j in (i + 1)..9u32 {
                edges.push((i, j, 1.0));
            }
        }
        let g = graph(9, false, &edges);
        let (memberships, n_comms) = slpa(&g, 50, 0.1, 42).unwrap();
        assert_eq!(memberships.len(), 9);
        assert!(n_comms >= 2);
        // Core vertices of clique 1 share a community; core of clique 2 share another.
        assert_eq!(memberships[0], memberships[1]);
        assert_eq!(memberships[5], memberships[6]);
        assert_ne!(memberships[0], memberships[5]);
        // Bridge vertex 4 should belong to both cliques, and no community may
        // be a subset of another after post-processing.
        assert!(
            memberships[4].len() >= 2,
            "expected bridge vertex 4 to overlap, got {:?} (all: {:?})",
            memberships[4],
            memberships
        );
        assert_eq!(n_comms, 2);
        assert!(is_sorted_subset(&[1, 3], &[0, 1, 2, 3, 4]));
        assert!(!is_sorted_subset(&[1, 5], &[0, 1, 2, 3, 4]));
    }

    #[test]
    fn validates_inputs_and_empty_graph() {
        let empty = graph(0, false, &[]);
        assert_eq!(slpa(&empty, 20, 0.1, 42), Ok((vec![], 0)));
        assert!(slpa(&empty, 0, 0.1, 42).is_err());
        assert!(slpa(&empty, 10, 0.0, 42).is_err());
        assert!(slpa(&empty, 10, 1.5, 42).is_err());
        let neg = graph(2, false, &[(0, 1, -1.0)]);
        assert_eq!(slpa(&neg, 10, 0.1, 42), Err(Fault::NEGATIVE_WEIGHT));
    }
}
