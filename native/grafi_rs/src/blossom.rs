//! Edmonds' Blossom algorithm for maximum cardinality matching in general
//! (non-bipartite) undirected graphs.
//!
//! Iterative BFS-based implementation (Gabow/Tarjan style with explicit
//! blossom base array and LCA marking). Runs in O(V³) worst case and very
//! fast in practice with greedy initial matching.

use crate::csr::Graph;
use crate::fault::{At, Fault};
use std::collections::VecDeque;

const NONE: usize = usize::MAX;

/// Maximum cardinality matching on an undirected graph.
///
/// Returns `Vec<(u32, u32)>` of matched pairs with `u < v`.
/// Errors: `directed_unsupported` on a directed graph.
pub fn max_cardinality_matching(g: &Graph) -> Result<Vec<(u32, u32)>, Fault> {
    if g.is_directed() {
        return Err(Fault::DIRECTED_UNSUPPORTED);
    }
    let n = g.vertex_count();
    if n < 2 {
        return Ok(Vec::new());
    }

    let adj = g.outgoing()?.simple();
    let mut mate = vec![NONE; n];

    // Greedy warm start: immediately match obvious edges.
    for u in 0..n {
        if *mate.at(u)? != NONE {
            continue;
        }
        for &v_u32 in adj.neighbors(u) {
            let v = v_u32 as usize;
            if v != u && *mate.at(v)? == NONE {
                *mate.at_mut(u)? = v;
                *mate.at_mut(v)? = u;
                break;
            }
        }
    }

    // Reusable buffers for augmenting path searches.
    let mut parent = vec![NONE; n];
    let mut base = vec![0usize; n];
    let mut used = vec![false; n];
    let mut in_blossom = vec![false; n];
    let mut lca_mark = vec![0u32; n];
    let mut lca_stamp = 0u32;
    let mut queue: VecDeque<usize> = VecDeque::with_capacity(n);

    for root in 0..n {
        if *mate.at(root)? != NONE {
            continue;
        }
        if let Some(target) = find_augmenting_path(
            &adj,
            root,
            &mate,
            &mut parent,
            &mut base,
            &mut used,
            &mut in_blossom,
            &mut lca_mark,
            &mut lca_stamp,
            &mut queue,
        )? {
            // Flip matching edges along the augmenting path back to `root`.
            let mut v = target;
            while v != NONE {
                let pv = *parent.at(v)?;
                let ppv = if pv != NONE { *mate.at(pv)? } else { NONE };
                *mate.at_mut(v)? = pv;
                if pv != NONE {
                    *mate.at_mut(pv)? = v;
                }
                v = ppv;
            }
        }
    }

    let mut pairs = Vec::new();
    for (u, &m) in mate.iter().enumerate() {
        if m != NONE && u < m {
            pairs.push((u as u32, m as u32));
        }
    }
    Ok(pairs)
}

#[allow(clippy::too_many_arguments)]
fn find_augmenting_path(
    adj: &crate::csr::Adjacency,
    root: usize,
    mate: &[usize],
    parent: &mut [usize],
    base: &mut [usize],
    used: &mut [bool],
    in_blossom: &mut [bool],
    lca_mark: &mut [u32],
    lca_stamp: &mut u32,
    queue: &mut VecDeque<usize>,
) -> Result<Option<usize>, Fault> {
    let n = adj.vertex_count();
    used.fill(false);
    parent.fill(NONE);
    for (i, b) in base.iter_mut().enumerate() {
        *b = i;
    }
    queue.clear();

    *used.at_mut(root)? = true;
    queue.push_back(root);

    while let Some(v) = queue.pop_front() {
        for &to_u32 in adj.neighbors(v) {
            let to = to_u32 as usize;
            if to == v || *base.at(v)? == *base.at(to)? || *mate.at(v)? == to {
                continue;
            }
            if to == root || (*mate.at(to)? != NONE && *parent.at(*mate.at(to)?)? != NONE) {
                // Odd cycle (blossom) discovered: contract into LCA base.
                let cur_base = lca(v, to, mate, parent, base, lca_mark, lca_stamp)?;
                in_blossom.fill(false);
                mark_path(v, cur_base, to, mate, parent, base, in_blossom)?;
                mark_path(to, cur_base, v, mate, parent, base, in_blossom)?;
                for i in 0..n {
                    if *in_blossom.at(*base.at(i)?)? {
                        *base.at_mut(i)? = cur_base;
                        if !*used.at(i)? {
                            *used.at_mut(i)? = true;
                            queue.push_back(i);
                        }
                    }
                }
            } else if *parent.at(to)? == NONE {
                *parent.at_mut(to)? = v;
                let m = *mate.at(to)?;
                if m == NONE {
                    return Ok(Some(to));
                }
                *used.at_mut(m)? = true;
                queue.push_back(m);
            }
        }
    }

    Ok(None)
}

fn lca(
    mut a: usize,
    mut b: usize,
    mate: &[usize],
    parent: &[usize],
    base: &[usize],
    lca_mark: &mut [u32],
    lca_stamp: &mut u32,
) -> Result<usize, Fault> {
    *lca_stamp = lca_stamp.wrapping_add(1);
    if *lca_stamp == 0 {
        lca_mark.fill(0);
        *lca_stamp = 1;
    }
    let stamp = *lca_stamp;

    loop {
        a = *base.at(a)?;
        *lca_mark.at_mut(a)? = stamp;
        let ma = *mate.at(a)?;
        if ma == NONE {
            break;
        }
        a = *parent.at(ma)?;
        if a == NONE {
            break;
        }
    }

    loop {
        b = *base.at(b)?;
        if *lca_mark.at(b)? == stamp {
            return Ok(b);
        }
        let mb = *mate.at(b)?;
        if mb == NONE {
            return Err(Fault::INTERNAL);
        }
        b = *parent.at(mb)?;
        if b == NONE {
            return Err(Fault::INTERNAL);
        }
    }
}

fn mark_path(
    mut v: usize,
    b: usize,
    mut children: usize,
    mate: &[usize],
    parent: &mut [usize],
    base: &[usize],
    in_blossom: &mut [bool],
) -> Result<(), Fault> {
    while *base.at(v)? != b {
        let bv = *base.at(v)?;
        let mv = *mate.at(v)?;
        let bmv = *base.at(mv)?;
        *in_blossom.at_mut(bv)? = true;
        *in_blossom.at_mut(bmv)? = true;
        *parent.at_mut(v)? = children;
        children = mv;
        v = *parent.at(mv)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::csr::testing::graph;

    #[test]
    fn blossom_handles_odd_cycles_and_petersen_graph() {
        // Pentagon (C5) with one tail 0--5: greedy might fail, optimal is 3 edges!
        // 0-1-2-3-4-0 plus 0-5 (6 vertices, perfect matching of size 3: 0-5, 1-2, 3-4)
        let g = graph(
            6,
            false,
            &[
                (0, 1, 1.0),
                (1, 2, 1.0),
                (2, 3, 1.0),
                (3, 4, 1.0),
                (4, 0, 1.0),
                (0, 5, 1.0),
            ],
        );
        let m = max_cardinality_matching(&g).unwrap();
        assert_eq!(m.len(), 3);

        // Petersen graph (10 vertices, 3-regular, non-bipartite): perfect matching of size 5
        let petersen = graph(
            10,
            false,
            &[
                (0, 1, 1.0),
                (1, 2, 1.0),
                (2, 3, 1.0),
                (3, 4, 1.0),
                (4, 0, 1.0),
                (0, 5, 1.0),
                (1, 6, 1.0),
                (2, 7, 1.0),
                (3, 8, 1.0),
                (4, 9, 1.0),
                (5, 7, 1.0),
                (7, 9, 1.0),
                (9, 6, 1.0),
                (6, 8, 1.0),
                (8, 5, 1.0),
            ],
        );
        let mp = max_cardinality_matching(&petersen).unwrap();
        assert_eq!(mp.len(), 5);
    }
}
