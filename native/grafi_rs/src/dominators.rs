//! Immediate dominators and dominance frontiers via the iterative
//! Cooper–Harvey–Kennedy (2001) algorithm.
//!
//! Operates on the vertices reachable from `start` along outgoing edges.

use crate::csr::Graph;
use crate::fault::{At, Fault};

/// `(immediate_dominators, dominance_frontiers)` over reachable vertices.
///
/// - `immediate_dominators`: `Vec<(vertex_idx, idom_idx)>`, with `(start, start)`.
/// - `dominance_frontiers`: `Vec<(vertex_idx, Vec<frontier_idx>)>`.
pub type DominatorResult = (Vec<(u32, u32)>, Vec<(u32, Vec<u32>)>);

/// Computes immediate dominators and dominance frontiers from `start`.
pub fn dominators(g: &Graph, start: usize) -> Result<DominatorResult, Fault> {
    let n = g.vertex_count();
    if start >= n {
        return Err(Fault::OUT_OF_BOUNDS);
    }

    let out = g.outgoing()?.simple();

    // 1. Iterative DFS postorder from `start` to obtain reverse postorder (RPO).
    const UNSEEN: usize = usize::MAX;
    let mut visited = vec![false; n];
    let mut postorder: Vec<usize> = Vec::new();
    let mut dfs_stack: Vec<(usize, usize)> = Vec::new();

    *visited.at_mut(start)? = true;
    dfs_stack.push((start, 0));

    while let Some((v, next_i)) = dfs_stack.last_mut() {
        let v_curr = *v;
        let nbrs = out.neighbors(v_curr);
        if let Some(&w_u32) = nbrs.get(*next_i) {
            *next_i += 1;
            let w = w_u32 as usize;
            if !*visited.at(w)? {
                *visited.at_mut(w)? = true;
                dfs_stack.push((w, 0));
            }
        } else {
            dfs_stack.pop();
            postorder.push(v_curr);
        }
    }

    // Reverse postorder: rpo[0] == start; rpo_rank[v] in 0..r_count (smaller = earlier).
    postorder.reverse();
    let r_count = postorder.len();
    let mut rpo_rank = vec![UNSEEN; n];
    for (rank, &v) in postorder.iter().enumerate() {
        *rpo_rank.at_mut(v)? = rank;
    }

    // Build reachable predecessor lists indexed by RPO rank.
    let mut preds: Vec<Vec<usize>> = vec![Vec::new(); r_count];
    for (u_rank, &u) in postorder.iter().enumerate() {
        for &w_u32 in out.neighbors(u) {
            let w_rank = *rpo_rank.at(w_u32 as usize)?;
            if w_rank != UNSEEN && w_rank != u_rank {
                preds.at_mut(w_rank)?.push(u_rank);
            }
        }
    }

    // 2. Cooper–Harvey–Kennedy iterative fixed point on RPO ranks.
    let mut idom = vec![UNSEEN; r_count];
    *idom.at_mut(0)? = 0;

    let mut changed = true;
    while changed {
        changed = false;
        for b in 1..r_count {
            let mut new_idom = UNSEEN;
            for &p in preds.at(b)? {
                if *idom.at(p)? != UNSEEN {
                    new_idom = if new_idom == UNSEEN {
                        p
                    } else {
                        intersect(&idom, p, new_idom)?
                    };
                }
            }
            if new_idom != UNSEEN && *idom.at(b)? != new_idom {
                *idom.at_mut(b)? = new_idom;
                changed = true;
            }
        }
    }

    // 3. Dominance frontiers (Cytron et al. / Cooper–Harvey–Kennedy).
    let mut df: Vec<Vec<u32>> = vec![Vec::new(); r_count];
    for b in 0..r_count {
        let p_list = preds.at(b)?;
        if p_list.len() >= 2 {
            let b_idom = *idom.at(b)?;
            let b_orig = *postorder.at(b)? as u32;
            for &p in p_list {
                let mut runner = p;
                while runner != b_idom && runner != UNSEEN {
                    let row = df.at_mut(runner)?;
                    if !row.contains(&b_orig) {
                        row.push(b_orig);
                    }
                    let next = *idom.at(runner)?;
                    if next == runner {
                        break;
                    }
                    runner = next;
                }
            }
        }
    }

    let mut idom_out = Vec::with_capacity(r_count);
    let mut df_out = Vec::with_capacity(r_count);
    for r in 0..r_count {
        let v = *postorder.at(r)? as u32;
        let dom_r = *idom.at(r)?;
        let dom_v = *postorder.at(dom_r)? as u32;
        idom_out.push((v, dom_v));
        let mut f = std::mem::take(df.at_mut(r)?);
        f.sort_unstable();
        df_out.push((v, f));
    }

    Ok((idom_out, df_out))
}

fn intersect(idom: &[usize], mut b1: usize, mut b2: usize) -> Result<usize, Fault> {
    while b1 != b2 {
        while b1 > b2 {
            b1 = *idom.at(b1)?;
        }
        while b2 > b1 {
            b2 = *idom.at(b2)?;
        }
    }
    Ok(b1)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::csr::testing::graph;
    use std::collections::HashMap;

    #[test]
    fn classic_cfg_dominators_and_frontiers() {
        // Classic CFG: 0 -> 1, 1 -> 2, 1 -> 3, 2 -> 4, 3 -> 4, 4 -> 1 (loop)
        let g = graph(
            5,
            true,
            &[
                (0, 1, 1.0),
                (1, 2, 1.0),
                (1, 3, 1.0),
                (2, 4, 1.0),
                (3, 4, 1.0),
                (4, 1, 1.0),
            ],
        );
        let (idoms, dfs) = dominators(&g, 0).unwrap();
        let idom_map: HashMap<u32, u32> = idoms.into_iter().collect();
        let df_map: HashMap<u32, Vec<u32>> = dfs.into_iter().collect();

        assert_eq!(idom_map[&0], 0);
        assert_eq!(idom_map[&1], 0);
        assert_eq!(idom_map[&2], 1);
        assert_eq!(idom_map[&3], 1);
        assert_eq!(idom_map[&4], 1);

        assert_eq!(df_map[&0], Vec::<u32>::new());
        assert_eq!(df_map[&1], vec![1]);
        assert_eq!(df_map[&2], vec![4]);
        assert_eq!(df_map[&3], vec![4]);
        assert_eq!(df_map[&4], vec![1]);
    }
}
