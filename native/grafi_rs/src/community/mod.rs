//! Community detection on the CSR: Louvain, Leiden, and label propagation.
//!
//! All three algorithms are single-threaded, iterative, bounded by explicit
//! pass caps, and deterministic via a fixed-seed xoshiro256** PRNG.
//! Communities are canonically numbered `0..k-1` in order of first appearance
//! by vertex index.

mod leiden;
mod louvain;
mod lpa;
mod slpa;

use crate::csr::Graph;
use crate::fault::{At, Fault};

pub use leiden::{leiden, Objective};
pub use louvain::louvain;
pub use lpa::label_propagation;
pub use slpa::slpa;

/// Result triple shared by all three community NIFs:
/// `(membership, modularity, n_communities)`.
pub type CommunityResult = (Vec<u32>, f64, usize);

/// Deterministic xoshiro256** PRNG seeded via SplitMix64.
pub(crate) struct Rng {
    s: [u64; 4],
}

impl Rng {
    /// Fixed seed (`"grafi_rs"` in ASCII) for reproducible partitions.
    pub(crate) const DEFAULT_SEED: u64 = 0x6772_6166_695F_7273;

    pub(crate) fn new(mut seed: u64) -> Self {
        let mut next = || {
            seed = seed.wrapping_add(0x9E37_79B9_7F4A_7C15);
            let mut z = seed;
            z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
            z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
            z ^ (z >> 31)
        };
        Self {
            s: [next(), next(), next(), next()],
        }
    }

    #[inline]
    pub(crate) fn next_u64(&mut self) -> u64 {
        let result = self.s[1].wrapping_mul(5).rotate_left(7).wrapping_mul(9);
        let t = self.s[1] << 17;

        self.s[2] ^= self.s[0];
        self.s[3] ^= self.s[1];
        self.s[1] ^= self.s[2];
        self.s[0] ^= self.s[3];

        self.s[2] ^= t;
        self.s[3] = self.s[3].rotate_left(45);

        result
    }

    /// Unbiased uniform integer in `0..bound`. Returns `0` if `bound <= 1`.
    #[inline]
    pub(crate) fn next_usize(&mut self, bound: usize) -> usize {
        if bound <= 1 {
            return 0;
        }
        let b = bound as u64;
        // Rejection sampling eliminates modulo bias.
        let threshold = b.wrapping_neg() % b;
        loop {
            let r = self.next_u64();
            if r >= threshold {
                return (r % b) as usize;
            }
        }
    }

    /// Uniform `f64` in `[0.0, 1.0)`.
    #[inline]
    pub(crate) fn next_f64(&mut self) -> f64 {
        const SCALE: f64 = 1.0 / ((1u64 << 53) as f64);
        ((self.next_u64() >> 11) as f64) * SCALE
    }

    /// Fisher–Yates shuffle.
    pub(crate) fn shuffle<T>(&mut self, slice: &mut [T]) {
        let len = slice.len();
        for i in (1..len).rev() {
            let j = self.next_usize(i + 1);
            slice.swap(i, j);
        }
    }
}

/// Reusable O(degree) sparse accumulator keyed by community / label id.
///
/// Clearing is O(1) via a monotonically increasing generation stamp (falling
/// back to a zero-fill only on `u32::MAX` wraparound).
pub(crate) struct SparseWeights {
    weights: Vec<f64>,
    stamps: Vec<u32>,
    generation: u32,
    touched: Vec<u32>,
}

impl SparseWeights {
    pub(crate) fn new(capacity: usize) -> Self {
        Self {
            weights: vec![0.0; capacity],
            stamps: vec![0; capacity],
            generation: 0,
            touched: Vec::new(),
        }
    }

    pub(crate) fn clear(&mut self) {
        self.touched.clear();
        if self.generation == u32::MAX {
            self.stamps.fill(0);
            self.generation = 1;
        } else {
            self.generation += 1;
        }
    }

    #[inline]
    pub(crate) fn add(&mut self, key: u32, weight: f64) -> Result<(), Fault> {
        let idx = key as usize;
        let stamp = self.stamps.at_mut(idx)?;
        if *stamp != self.generation {
            *stamp = self.generation;
            *self.weights.at_mut(idx)? = weight;
            self.touched.push(key);
        } else {
            *self.weights.at_mut(idx)? += weight;
        }
        Ok(())
    }

    #[inline]
    pub(crate) fn get(&self, key: u32) -> Result<f64, Fault> {
        let idx = key as usize;
        if *self.stamps.at(idx)? == self.generation {
            Ok(*self.weights.at(idx)?)
        } else {
            Ok(0.0)
        }
    }

    #[inline]
    pub(crate) fn touched(&self) -> &[u32] {
        &self.touched
    }
}

/// Weighted undirected graph used by multi-level Louvain and Leiden.
///
/// Off-diagonal parallel edges are summed into a single entry per `(u, v)`
/// pair, and zero-weight edges are omitted. Self-loops are stored separately
/// in `self_weight` using the symmetric double-counted convention (`2 * w`),
/// so for every node `u`:
///
/// `strength(u) = self_weight[u] + sum_{(v, w) in arcs(u)} w`
///
/// and `two_m = sum_u strength(u) = 2 * sum_{e in E} w_e`.
#[derive(Debug, Clone)]
pub(crate) struct CoarseGraph {
    offsets: Vec<usize>,
    neighbors: Vec<u32>,
    weights: Vec<f64>,
    self_weight: Vec<f64>,
    node_weight: Vec<f64>,
    two_m: f64,
}

/// Maximum finite positive weight in `g.stored()`, or `0.0` if none.
pub(crate) fn max_edge_weight(g: &Graph) -> f64 {
    let mut max_w = 0.0f64;
    for u in 0..g.vertex_count() {
        for &w in g.stored().weights(u) {
            if w > max_w {
                max_w = w;
            }
        }
    }
    max_w
}

impl CoarseGraph {
    /// Builds the level-0 coarse graph from an undirected CSR [`Graph`].
    ///
    /// Edge weights are scaled by `1.0 / weight_divisor` before accumulation so
    /// sums cannot overflow `f64::MAX` or underflow tolerance floors.
    ///
    /// - When `unit_node_weight` is `false` (Modularity), all weights and
    ///   `node_weight`s are further normalized by `1.0 / two_m` so that
    ///   `self.two_m() == 1.0`, making gains and Leiden's `BETA` scale-invariant.
    /// - When `unit_node_weight` is `true` (CPM), `node_weight[u]` is `1.0` and
    ///   the caller scales `resolution` by the same `1.0 / weight_divisor`.
    pub(crate) fn from_graph(
        g: &Graph,
        unit_node_weight: bool,
        weight_divisor: f64,
    ) -> Result<Self, Fault> {
        let n = g.vertex_count();
        let sym = g.symmetric()?;
        let mut offsets = Vec::with_capacity(n + 1);
        let mut neighbors: Vec<u32> = Vec::with_capacity(sym.arc_count());
        let mut weights: Vec<f64> = Vec::with_capacity(sym.arc_count());
        let mut self_weight = vec![0.0; n];
        let mut node_weight = vec![0.0; n];
        let mut two_m = 0.0;
        offsets.push(0);

        for u in 0..n {
            let row_start = neighbors.len();
            let mut sw = 0.0;
            let mut off_sum = 0.0;

            for (v, raw_w) in sym.arcs(u) {
                if raw_w == 0.0 {
                    continue;
                }
                let w = if weight_divisor > 0.0 {
                    raw_w / weight_divisor
                } else {
                    0.0
                };
                if w == 0.0 {
                    continue;
                }
                if v == u {
                    // `sym` lists each undirected self-loop twice, so summing
                    // here accumulates `2 * w_loop` directly.
                    sw += w;
                } else {
                    off_sum += w;
                    let v32 = v as u32;
                    if neighbors.len() > row_start && neighbors.last() == Some(&v32) {
                        if let Some(last_w) = weights.last_mut() {
                            *last_w += w;
                        }
                    } else {
                        neighbors.push(v32);
                        weights.push(w);
                    }
                }
            }

            let strength = sw + off_sum;
            *self_weight.at_mut(u)? = sw;
            *node_weight.at_mut(u)? = if unit_node_weight { 1.0 } else { strength };
            two_m += strength;
            offsets.push(neighbors.len());
        }

        if !unit_node_weight && two_m > 0.0 {
            let inv = 1.0 / two_m;
            for w in &mut weights {
                *w *= inv;
            }
            for sw in &mut self_weight {
                *sw *= inv;
            }
            for nw in &mut node_weight {
                *nw *= inv;
            }
            two_m = 1.0;
        }

        Ok(Self {
            offsets,
            neighbors,
            weights,
            self_weight,
            node_weight,
            two_m,
        })
    }

    #[inline]
    pub(crate) fn vertex_count(&self) -> usize {
        self.node_weight.len()
    }

    #[inline]
    pub(crate) fn two_m(&self) -> f64 {
        self.two_m
    }

    #[inline]
    pub(crate) fn node_weight(&self, u: usize) -> Result<f64, Fault> {
        self.node_weight.at(u).copied()
    }

    #[inline]
    pub(crate) fn arcs(&self, u: usize) -> impl Iterator<Item = (usize, f64)> + '_ {
        let range = match (self.offsets.get(u), self.offsets.get(u + 1)) {
            (Some(&s), Some(&e)) => s..e,
            _ => 0..0,
        };
        let ns = self.neighbors.get(range.clone()).unwrap_or(&[]);
        let ws = self.weights.get(range).unwrap_or(&[]);
        ns.iter().zip(ws).map(|(&v, &w)| (v as usize, w))
    }

    /// Contracts communities `0..n_comm` into a coarser graph in O(n + m).
    ///
    /// Preserves `two_m`, `sum(node_weight)`, and quality scores identically.
    pub(crate) fn aggregate(&self, membership: &[u32], n_comm: usize) -> Result<Self, Fault> {
        let n = self.vertex_count();
        let (comm_offsets, comm_members) = group_by_community(membership, n_comm)?;

        let mut offsets = Vec::with_capacity(n_comm + 1);
        let mut neighbors = Vec::new();
        let mut weights = Vec::new();
        let mut self_weight = vec![0.0; n_comm];
        let mut node_weight = vec![0.0; n_comm];
        offsets.push(0);

        let mut acc = SparseWeights::new(n_comm);
        let mut touched_sorted: Vec<u32> = Vec::new();

        for c in 0..n_comm {
            acc.clear();
            let mut sw = 0.0;
            let mut nw = 0.0;

            let start = *comm_offsets.at(c)?;
            let end = *comm_offsets.at(c + 1)?;
            let members = comm_members.get(start..end).ok_or(Fault::INTERNAL)?;

            for &u32_id in members {
                let u = u32_id as usize;
                sw += *self.self_weight.at(u)?;
                nw += *self.node_weight.at(u)?;
                for (v, w) in self.arcs(u) {
                    let d = *membership.at(v)?;
                    if d as usize == c {
                        // Both (u, v) and (v, u) are visited, adding 2*w.
                        sw += w;
                    } else {
                        acc.add(d, w)?;
                    }
                }
            }

            touched_sorted.clear();
            touched_sorted.extend_from_slice(acc.touched());
            touched_sorted.sort_unstable();

            for &d in &touched_sorted {
                let w = acc.get(d)?;
                if w > 0.0 {
                    neighbors.push(d);
                    weights.push(w);
                }
            }

            *self_weight.at_mut(c)? = sw;
            *node_weight.at_mut(c)? = nw;
            offsets.push(neighbors.len());
        }

        debug_assert_eq!(membership.len(), n);
        Ok(Self {
            offsets,
            neighbors,
            weights,
            self_weight,
            node_weight,
            two_m: self.two_m,
        })
    }

    /// Evaluates the unnormalized quality `sum_c (e_in(c) - gamma_eff * N_c^2)`
    /// (twice the standard CPM/modularity numerator) for `membership`.
    pub(crate) fn quality(
        &self,
        membership: &[u32],
        n_comm: usize,
        gamma_eff: f64,
    ) -> Result<f64, Fault> {
        let mut internal = vec![0.0; n_comm];
        let mut comm_w = vec![0.0; n_comm];

        for (u, &c_u32) in membership.iter().enumerate() {
            let c = c_u32 as usize;
            *internal.at_mut(c)? += *self.self_weight.at(u)?;
            *comm_w.at_mut(c)? += *self.node_weight.at(u)?;
            for (v, w) in self.arcs(u) {
                if *membership.at(v)? == c_u32 {
                    *internal.at_mut(c)? += w;
                }
            }
        }

        let mut total = 0.0;
        for c in 0..n_comm {
            let e_in = *internal.at(c)?;
            let nw = *comm_w.at(c)?;
            total += e_in - gamma_eff * nw * nw;
        }
        Ok(total)
    }
}

/// Groups vertex indices `0..membership.len()` by community `0..n_comm` into a
/// CSR-style `(offsets, members)` pair in O(n + n_comm).
pub(crate) fn group_by_community(
    membership: &[u32],
    n_comm: usize,
) -> Result<(Vec<usize>, Vec<u32>), Fault> {
    let mut offsets = vec![0usize; n_comm + 1];
    for &c in membership {
        *offsets.at_mut(c as usize + 1)? += 1;
    }
    let mut total = 0;
    for slot in &mut offsets {
        total += *slot;
        *slot = total;
    }
    let mut cursor = offsets.clone();
    let mut members = vec![0u32; membership.len()];
    for (u, &c) in membership.iter().enumerate() {
        let pos = cursor.at_mut(c as usize)?;
        let i = *pos;
        *pos += 1;
        *members.at_mut(i)? = u as u32;
    }
    Ok((offsets, members))
}

/// Renumbers `membership` in place to `0..k-1` in order of first appearance by
/// vertex index. All existing ids must be `< max_id`. Returns `k`.
pub(crate) fn canonicalize(membership: &mut [u32], max_id: usize) -> Result<usize, Fault> {
    const UNMAPPED: u32 = u32::MAX;
    let mut remap = vec![UNMAPPED; max_id];
    let mut next_id = 0u32;
    for entry in membership.iter_mut() {
        let slot = remap.at_mut(*entry as usize)?;
        if *slot == UNMAPPED {
            *slot = next_id;
            next_id += 1;
        }
        *entry = *slot;
    }
    Ok(next_id as usize)
}

/// Composes `fine[u] = coarse[fine[u]]` in place.
pub(crate) fn compose_membership(fine: &mut [u32], coarse: &[u32]) -> Result<(), Fault> {
    for entry in fine.iter_mut() {
        *entry = *coarse.at(*entry as usize)?;
    }
    Ok(())
}

/// Undirected modularity at resolution 1 (igraph convention: self-loops count
/// twice in vertex strength and internal weight). Returns `0.0` when total
/// edge weight is `0.0`.
pub(crate) fn modularity_undirected(
    g: &Graph,
    membership: &[u32],
    n_comm: usize,
) -> Result<f64, Fault> {
    let n = g.vertex_count();
    if n == 0 || n_comm == 0 {
        return Ok(0.0);
    }
    let max_w = max_edge_weight(g);
    if max_w == 0.0 {
        return Ok(0.0);
    }

    let sym = g.symmetric()?;
    let mut two_m = 0.0;
    let mut sigma_in = vec![0.0; n_comm];
    let mut sigma_tot = vec![0.0; n_comm];

    for u in 0..n {
        let cu = *membership.at(u)? as usize;
        let mut deg = 0.0;
        let mut in_w = 0.0;
        for (v, raw_w) in sym.arcs(u) {
            let w = raw_w / max_w;
            deg += w;
            if *membership.at(v)? as usize == cu {
                in_w += w;
            }
        }
        two_m += deg;
        *sigma_tot.at_mut(cu)? += deg;
        *sigma_in.at_mut(cu)? += in_w;
    }

    if two_m == 0.0 {
        return Ok(0.0);
    }

    let inv = 1.0 / two_m;
    let mut q = 0.0;
    for c in 0..n_comm {
        let s_in = *sigma_in.at(c)?;
        let s_tot = *sigma_tot.at(c)?;
        q += s_in * inv - (s_tot * inv).powi(2);
    }
    Ok(q)
}

/// Directed modularity at resolution 1 (matches `igraph_modularity(..., directed = true)`).
/// Returns `0.0` when total edge weight is `0.0`.
pub(crate) fn modularity_directed(
    g: &Graph,
    membership: &[u32],
    n_comm: usize,
) -> Result<f64, Fault> {
    let n = g.vertex_count();
    if n == 0 || n_comm == 0 {
        return Ok(0.0);
    }
    let max_w = max_edge_weight(g);
    if max_w == 0.0 {
        return Ok(0.0);
    }

    let stored = g.stored();
    let mut m = 0.0;
    let mut e_in = vec![0.0; n_comm];
    let mut k_out = vec![0.0; n_comm];
    let mut k_in = vec![0.0; n_comm];

    for u in 0..n {
        let cu = *membership.at(u)? as usize;
        for (v, raw_w) in stored.arcs(u) {
            let w = raw_w / max_w;
            let cv = *membership.at(v)? as usize;
            m += w;
            *k_out.at_mut(cu)? += w;
            *k_in.at_mut(cv)? += w;
            if cu == cv {
                *e_in.at_mut(cu)? += w;
            }
        }
    }

    if m == 0.0 {
        return Ok(0.0);
    }

    let inv = 1.0 / m;
    let mut q = 0.0;
    for c in 0..n_comm {
        let e = *e_in.at(c)?;
        let ko = *k_out.at(c)?;
        let ki = *k_in.at(c)?;
        q += e * inv - (ko * inv) * (ki * inv);
    }
    Ok(q)
}

#[cfg(test)]
pub(crate) mod test_helpers {
    use super::*;
    use crate::csr::testing::graph;
    use std::collections::VecDeque;

    /// Ring of `num_cliques` cliques of size `clique_size`, joined by a single
    /// bridge edge between consecutive cliques.
    pub(crate) fn ring_of_cliques(num_cliques: usize, clique_size: usize) -> (Graph, Vec<u32>) {
        let n = num_cliques * clique_size;
        let mut edges = Vec::new();
        let mut truth = Vec::with_capacity(n);

        for c in 0..num_cliques {
            let base = (c * clique_size) as u32;
            for i in 0..clique_size {
                truth.push(c as u32);
                for j in (i + 1)..clique_size {
                    edges.push((base + i as u32, base + j as u32, 1.0));
                }
            }
            let next_base = (((c + 1) % num_cliques) * clique_size) as u32;
            edges.push((base + (clique_size as u32 - 1), next_base, 1.0));
        }

        (graph(n, false, &edges), truth)
    }

    /// Normalized Mutual Information between two partitions of `0..n`.
    pub(crate) fn nmi(a: &[u32], b: &[u32]) -> f64 {
        let n = a.len();
        assert_eq!(n, b.len());
        if n == 0 {
            return 1.0;
        }
        let ka = (*a.iter().max().unwrap() as usize) + 1;
        let kb = (*b.iter().max().unwrap() as usize) + 1;

        let mut ca = vec![0usize; ka];
        let mut cb = vec![0usize; kb];
        let mut joint = vec![0usize; ka * kb];
        for (&x, &y) in a.iter().zip(b.iter()) {
            ca[x as usize] += 1;
            cb[y as usize] += 1;
            joint[x as usize * kb + y as usize] += 1;
        }

        let nf = n as f64;
        let entropy = |counts: &[usize]| -> f64 {
            counts
                .iter()
                .filter(|&&c| c > 0)
                .map(|&c| {
                    let p = c as f64 / nf;
                    -p * p.ln()
                })
                .sum()
        };
        let ha = entropy(&ca);
        let hb = entropy(&cb);
        if ha + hb == 0.0 {
            return 1.0;
        }

        let mut mi = 0.0;
        for i in 0..ka {
            if ca[i] == 0 {
                continue;
            }
            for j in 0..kb {
                let nij = joint[i * kb + j];
                if nij == 0 {
                    continue;
                }
                let pij = nij as f64 / nf;
                let pi = ca[i] as f64 / nf;
                let pj = cb[j] as f64 / nf;
                mi += pij * (pij / (pi * pj)).ln();
            }
        }
        2.0 * mi / (ha + hb)
    }

    /// Verifies that every community induces a connected subgraph over
    /// positive-weight edges.
    pub(crate) fn all_communities_connected(g: &Graph, membership: &[u32], n_comm: usize) -> bool {
        let sym = g.symmetric().unwrap();
        let (offsets, members) = group_by_community(membership, n_comm).unwrap();
        let mut visited = vec![false; g.vertex_count()];
        let mut queue = VecDeque::new();

        for c in 0..n_comm {
            let group = &members[offsets[c]..offsets[c + 1]];
            if group.len() <= 1 {
                continue;
            }
            let start = group[0] as usize;
            visited[start] = true;
            queue.push_back(start);
            let mut count = 0;

            while let Some(u) = queue.pop_front() {
                count += 1;
                for (v, w) in sym.arcs(u) {
                    if w > 0.0 && membership[v] as usize == c && !visited[v] {
                        visited[v] = true;
                        queue.push_back(v);
                    }
                }
            }

            for &u in group {
                visited[u as usize] = false;
            }
            if count != group.len() {
                return false;
            }
        }
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::csr::testing::graph;

    #[test]
    fn canonicalize_numbers_by_first_appearance() {
        let mut m = vec![7, 3, 7, 1, 3, 9];
        let k = canonicalize(&mut m, 10).unwrap();
        assert_eq!(k, 4);
        assert_eq!(m, vec![0, 1, 0, 2, 1, 3]);
    }

    #[test]
    fn modularity_of_two_disjoint_k4s_is_half() {
        let mut edges = Vec::new();
        for off in [0u32, 4u32] {
            for i in 0..4u32 {
                for j in (i + 1)..4u32 {
                    edges.push((off + i, off + j, 1.0));
                }
            }
        }
        let g = graph(8, false, &edges);
        let q = modularity_undirected(&g, &[0, 0, 0, 0, 1, 1, 1, 1], 2).unwrap();
        assert!((q - 0.5).abs() < 1e-12);
    }

    #[test]
    fn coarse_graph_aggregation_preserves_two_m_and_quality() {
        let g = graph(
            6,
            false,
            &[
                (0, 1, 2.0),
                (0, 1, 1.0),
                (1, 2, 3.0),
                (2, 0, 1.5),
                (2, 3, 0.5),
                (3, 4, 4.0),
                (4, 5, 2.0),
                (5, 3, 3.0),
                (0, 0, 2.5),
            ],
        );
        let cg = CoarseGraph::from_graph(&g, false, max_edge_weight(&g)).unwrap();
        let mem = [0, 0, 0, 1, 1, 1];
        let gamma_eff = 1.0 / cg.two_m();
        let q_fine = cg.quality(&mem, 2, gamma_eff).unwrap();
        let agg = cg.aggregate(&mem, 2).unwrap();
        assert!((agg.two_m() - cg.two_m()).abs() < 1e-12);
        let q_coarse = agg.quality(&[0, 1], 2, gamma_eff).unwrap();
        assert!((q_fine - q_coarse).abs() < 1e-12);

        let q_mod = modularity_undirected(&g, &mem, 2).unwrap();
        assert!((q_fine / cg.two_m() - q_mod).abs() < 1e-12);
    }

    #[test]
    fn tiny_and_huge_weights_stay_scale_invariant_without_overflow() {
        for scale in [1.0e-13, 1.0, 1.0e308] {
            let mut edges = Vec::new();
            for off in [0u32, 4u32] {
                for i in 0..4u32 {
                    for j in (i + 1)..4u32 {
                        edges.push((off + i, off + j, scale));
                    }
                }
            }
            let g = graph(8, false, &edges);

            let (ml, ql, kl) = louvain(&g).unwrap();
            assert_eq!(kl, 2, "louvain scale={scale} mem={ml:?}");
            assert!((ql - 0.5).abs() < 1e-12, "louvain q={ql} scale={scale}");

            let (md, qd, kd) = leiden(&g, 1.0, Objective::Modularity).unwrap();
            assert_eq!(kd, 2, "leiden mod scale={scale} mem={md:?}");
            assert!((qd - 0.5).abs() < 1e-12, "leiden mod q={qd} scale={scale}");

            let (mc, qc, kc) = leiden(&g, 0.5 * scale, Objective::Cpm).unwrap();
            assert_eq!(kc, 2, "leiden cpm scale={scale} mem={mc:?}");
            assert!((qc - 0.5).abs() < 1e-12, "leiden cpm q={qc} scale={scale}");

            let (mp, qp, kp) = label_propagation(&g).unwrap();
            assert_eq!(kp, 2, "lpa scale={scale} mem={mp:?}");
            assert!((qp - 0.5).abs() < 1e-12, "lpa q={qp} scale={scale}");
        }
    }
}
