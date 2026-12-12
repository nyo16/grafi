//! Iterative Bron–Kerbosch maximal clique enumeration with Tomita pivoting.
//!
//! Operates on the underlying simple undirected graph with self-loops dropped,
//! matching `Grafi.Algo.Cliques`. Uses an explicit stack (zero recursion, safe
//! on the 320 KB dirty-scheduler stack) and an optional packed bitset adjacency
//! matrix for O(1) neighbor tests when `n <= 2048`.

use crate::csr::Graph;
use crate::fault::{At, Fault};

/// Above this vertex count we fall back to binary search on sorted rows
/// instead of allocating an `n * n` bitset (~512 KiB at 2048).
const BITMATRIX_LIMIT: usize = 2048;

struct SimpleUndirected {
    n: usize,
    offsets: Vec<usize>,
    targets: Vec<u32>,
    words_per_row: usize,
    bits: Option<Vec<u64>>,
}

impl SimpleUndirected {
    fn from_graph(g: &Graph) -> Result<Self, Fault> {
        let n = g.vertex_count();
        let sym = g.symmetric()?.simple();

        let mut offsets = Vec::with_capacity(n + 1);
        let mut targets = Vec::with_capacity(sym.arc_count());
        offsets.push(0);

        for u in 0..n {
            for &v in sym.neighbors(u) {
                if v as usize != u {
                    targets.push(v);
                }
            }
            offsets.push(targets.len());
        }

        let (words_per_row, bits) = if n > 0 && n <= BITMATRIX_LIMIT {
            let wpr = n.div_ceil(64);
            let mut b = vec![0u64; n * wpr];
            for u in 0..n {
                let s = *offsets.at(u)?;
                let e = *offsets.at(u + 1)?;
                let row = targets.get(s..e).ok_or(Fault::INTERNAL)?;
                let base = u * wpr;
                for &v in row {
                    let vi = v as usize;
                    *b.at_mut(base + (vi >> 6))? |= 1u64 << (vi & 63);
                }
            }
            (wpr, Some(b))
        } else {
            (0, None)
        };

        Ok(Self {
            n,
            offsets,
            targets,
            words_per_row,
            bits,
        })
    }

    #[inline]
    fn neighbors(&self, u: usize) -> &[u32] {
        match (self.offsets.get(u), self.offsets.get(u + 1)) {
            (Some(&s), Some(&e)) => self.targets.get(s..e).unwrap_or(&[]),
            _ => &[],
        }
    }

    #[inline]
    fn has_edge(&self, u: usize, v: u32) -> bool {
        if let Some(ref bits) = self.bits {
            let vi = v as usize;
            let idx = u * self.words_per_row + (vi >> 6);
            bits.get(idx)
                .is_some_and(|&word| (word & (1u64 << (vi & 63))) != 0)
        } else {
            self.neighbors(u).binary_search(&v).is_ok()
        }
    }

    /// Counts `|set ∩ N(u)|`.
    #[inline]
    fn count_common(&self, set: &[u32], u: usize) -> usize {
        if self.bits.is_some() {
            set.iter().filter(|&&w| self.has_edge(u, w)).count()
        } else {
            count_sorted_intersection(set, self.neighbors(u))
        }
    }

    /// Writes `set ∩ N(u)` into a new sorted `Vec<u32>`.
    fn intersect_neighbors(&self, set: &[u32], u: usize) -> Vec<u32> {
        if self.bits.is_some() {
            set.iter()
                .copied()
                .filter(|&w| self.has_edge(u, w))
                .collect()
        } else {
            sorted_intersection(set, self.neighbors(u))
        }
    }
}

fn count_sorted_intersection(a: &[u32], b: &[u32]) -> usize {
    let (mut i, mut j, mut count) = (0, 0, 0);
    while let (Some(&x), Some(&y)) = (a.get(i), b.get(j)) {
        match x.cmp(&y) {
            std::cmp::Ordering::Less => i += 1,
            std::cmp::Ordering::Greater => j += 1,
            std::cmp::Ordering::Equal => {
                count += 1;
                i += 1;
                j += 1;
            }
        }
    }
    count
}

fn sorted_intersection(a: &[u32], b: &[u32]) -> Vec<u32> {
    let mut out = Vec::with_capacity(a.len().min(b.len()));
    let (mut i, mut j) = (0, 0);
    while let (Some(&x), Some(&y)) = (a.get(i), b.get(j)) {
        match x.cmp(&y) {
            std::cmp::Ordering::Less => i += 1,
            std::cmp::Ordering::Greater => j += 1,
            std::cmp::Ordering::Equal => {
                out.push(x);
                i += 1;
                j += 1;
            }
        }
    }
    out
}

/// Inserts `v` into a sorted slice, maintaining sorted uniqueness.
fn insert_sorted(vec: &mut Vec<u32>, v: u32) {
    if let Err(pos) = vec.binary_search(&v) {
        vec.insert(pos, v);
    }
}

/// Removes `v` from a sorted slice if present.
fn remove_sorted(vec: &mut Vec<u32>, v: u32) {
    if let Ok(pos) = vec.binary_search(&v) {
        vec.remove(pos);
    }
}

/// Explicit stack frame for iterative Tomita-pivoted Bron–Kerbosch.
struct Frame {
    p: Vec<u32>,
    x: Vec<u32>,
    /// Branching candidates `P \ N(pivot)`.
    candidates: Vec<u32>,
    cand_idx: usize,
    /// Whether this frame pushed a vertex onto `r` that must be popped on exit.
    pushed_r: bool,
}

fn make_frame(adj: &SimpleUndirected, p: Vec<u32>, x: Vec<u32>, pushed_r: bool) -> Frame {
    // Choose pivot u in P ∪ X maximizing |P ∩ N(u)|.
    let mut best_u = None;
    let mut best_deg = 0usize;
    for &u in p.iter().chain(x.iter()) {
        let d = adj.count_common(&p, u as usize);
        if best_u.is_none() || d > best_deg {
            best_deg = d;
            best_u = Some(u as usize);
            if best_deg == p.len() {
                break;
            }
        }
    }

    let candidates = match best_u {
        Some(pivot) => p
            .iter()
            .copied()
            .filter(|&v| !adj.has_edge(pivot, v))
            .collect(),
        None => Vec::new(),
    };

    Frame {
        p,
        x,
        candidates,
        cand_idx: 0,
        pushed_r,
    }
}

/// Computes a degeneracy ordering `(order, rank)` in O(V + E) via
/// Batagelj–Zaveršnik bucket peeling. Every vertex `v` has at most `d`
/// later neighbours (`rank[w] > rank[v]`), where `d` is the graph degeneracy.
fn degeneracy_order(adj: &SimpleUndirected) -> Result<(Vec<u32>, Vec<u32>), Fault> {
    let n = adj.n;
    let mut deg = vec![0usize; n];
    let mut max_deg = 0usize;
    for u in 0..n {
        let d = adj.neighbors(u).len();
        *deg.at_mut(u)? = d;
        if d > max_deg {
            max_deg = d;
        }
    }

    let mut bin = vec![0usize; max_deg + 1];
    for &d in &deg {
        *bin.at_mut(d)? += 1;
    }
    let mut start = 0usize;
    for b in &mut bin {
        let count = *b;
        *b = start;
        start += count;
    }

    let mut pos = vec![0usize; n];
    let mut vert = vec![0u32; n];
    for u in 0..n {
        let d = *deg.at(u)?;
        let slot = bin.at_mut(d)?;
        let p = *slot;
        *slot += 1;
        *pos.at_mut(u)? = p;
        *vert.at_mut(p)? = u as u32;
    }
    for d in (1..=max_deg).rev() {
        *bin.at_mut(d)? = *bin.at(d - 1)?;
    }
    if let Some(first) = bin.first_mut() {
        *first = 0;
    }

    let mut rank = vec![0u32; n];
    for i in 0..n {
        let v = *vert.at(i)? as usize;
        *rank.at_mut(v)? = i as u32;
        let dv = *deg.at(v)?;
        for &w_u32 in adj.neighbors(v) {
            let w = w_u32 as usize;
            let dw = *deg.at(w)?;
            if dw > dv {
                let pw = *pos.at(w)?;
                let first_in_bin = *bin.at(dw)?;
                let u = *vert.at(first_in_bin)? as usize;
                if u != w {
                    *pos.at_mut(w)? = first_in_bin;
                    *pos.at_mut(u)? = pw;
                    *vert.at_mut(pw)? = u as u32;
                    *vert.at_mut(first_in_bin)? = w as u32;
                }
                *bin.at_mut(dw)? += 1;
                *deg.at_mut(w)? = dw - 1;
            }
        }
    }

    Ok((vert, rank))
}

/// Runs iterative Bron–Kerbosch with Eppstein–Löffler–Strash degeneracy
/// ordering at the top level and Tomita pivoting inside each subproblem.
/// Returning `false` from `on_clique` stops enumeration immediately.
fn run_bk(adj: &SimpleUndirected, mut on_clique: impl FnMut(&[u32]) -> bool) -> Result<(), Fault> {
    if adj.n == 0 {
        return Ok(());
    }

    let (order, rank) = degeneracy_order(adj)?;
    let mut r: Vec<u32> = Vec::new();
    let mut stack: Vec<Frame> = Vec::new();

    for &root in &order {
        let root_idx = root as usize;
        let nbrs = adj.neighbors(root_idx);
        if nbrs.is_empty() {
            if !on_clique(&[root]) {
                return Ok(());
            }
            continue;
        }

        let r_root = *rank.at(root_idx)?;
        let mut p = Vec::new();
        let mut x = Vec::new();
        for &w in nbrs {
            if *rank.at(w as usize)? > r_root {
                p.push(w);
            } else {
                x.push(w);
            }
        }

        if p.is_empty() {
            if x.is_empty() && !on_clique(&[root]) {
                return Ok(());
            }
            continue;
        }

        r.clear();
        r.push(root);
        stack.clear();
        stack.push(make_frame(adj, p, x, false));

        while let Some(frame) = stack.last_mut() {
            if frame.cand_idx >= frame.candidates.len() {
                let popped = stack.pop();
                if popped.is_some_and(|f| f.pushed_r) {
                    r.pop();
                }
                continue;
            }

            let v = *frame.candidates.at(frame.cand_idx)?;
            frame.cand_idx += 1;
            let v_idx = v as usize;

            let next_p = adj.intersect_neighbors(&frame.p, v_idx);
            let next_x = adj.intersect_neighbors(&frame.x, v_idx);

            // Move v from P to X in the current frame for subsequent siblings.
            remove_sorted(&mut frame.p, v);
            insert_sorted(&mut frame.x, v);

            if next_p.is_empty() && next_x.is_empty() {
                r.push(v);
                let keep_going = on_clique(&r);
                r.pop();
                if !keep_going {
                    return Ok(());
                }
            } else if !next_p.is_empty() {
                r.push(v);
                stack.push(make_frame(adj, next_p, next_x, true));
            }
        }
    }

    Ok(())
}

/// Enumerates up to `max_results` maximal cliques (`None` = enumerate all).
pub fn maximal_cliques(g: &Graph, max_results: Option<usize>) -> Result<Vec<Vec<u32>>, Fault> {
    let adj = SimpleUndirected::from_graph(g)?;
    let mut cliques: Vec<Vec<u32>> = Vec::new();
    run_bk(&adj, |clique| {
        cliques.push(clique.to_vec());
        match max_results {
            Some(limit) => cliques.len() < limit,
            None => true,
        }
    })?;
    Ok(cliques)
}

/// Returns `(total_maximal_cliques, one_maximum_clique)` without storing all
/// cliques in memory.
pub fn clique_stats(g: &Graph) -> Result<(u64, Vec<u32>), Fault> {
    let adj = SimpleUndirected::from_graph(g)?;
    let mut count = 0u64;
    let mut best: Vec<u32> = Vec::new();
    run_bk(&adj, |clique| {
        count = count.saturating_add(1);
        if clique.len() > best.len() {
            best.clear();
            best.extend_from_slice(clique);
        }
        true
    })?;
    Ok((count, best))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::csr::testing::graph;

    #[test]
    fn empty_triangle_and_two_triangles_sharing_edge() {
        let empty = graph(0, false, &[]);
        assert_eq!(maximal_cliques(&empty, None), Ok(vec![]));
        assert_eq!(clique_stats(&empty), Ok((0, vec![])));

        let k3 = graph(
            3,
            false,
            &[(0, 1, 1.0), (1, 2, 1.0), (2, 0, 1.0), (0, 0, 1.0)],
        );
        assert_eq!(maximal_cliques(&k3, None), Ok(vec![vec![0, 1, 2]]));
        assert_eq!(clique_stats(&k3), Ok((1, vec![0, 1, 2])));

        // Diamond: two triangles {0,1,2} and {1,2,3}
        let d = graph(
            4,
            false,
            &[
                (0, 1, 1.0),
                (1, 2, 1.0),
                (2, 0, 1.0),
                (1, 3, 1.0),
                (2, 3, 1.0),
            ],
        );
        let (cnt, max_c) = clique_stats(&d).unwrap();
        assert_eq!(cnt, 2);
        assert_eq!(max_c.len(), 3);
        assert_eq!(maximal_cliques(&d, Some(1)).unwrap().len(), 1);
    }
}
