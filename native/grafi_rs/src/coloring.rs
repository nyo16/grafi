//! Greedy graph coloring on the underlying simple undirected graph.
//!
//! Supported strategies:
//! - [`Strategy::Dsatur`] (Brélaz's degree-of-saturation heuristic)
//! - [`Strategy::LargestFirst`] (Welsh–Powell descending degree)
//! - [`Strategy::SmallestLast`] (degeneracy ordering)
//! - [`Strategy::Random`] (seeded Fisher–Yates vertex order)

use crate::csr::Graph;
use crate::fault::{At, Fault};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Strategy {
    Dsatur,
    LargestFirst,
    SmallestLast,
    Random,
}

/// Colors every vertex with a non-negative integer so that no two adjacent
/// distinct vertices share a color. Self-loops are ignored.
///
/// Returns `(colors, num_colors)`.
pub fn greedy_color(g: &Graph, strategy: Strategy, seed: u64) -> Result<(Vec<u32>, usize), Fault> {
    let n = g.vertex_count();
    if n == 0 {
        return Ok((Vec::new(), 0));
    }

    let adj = g.symmetric()?.simple();
    // Precompute loopless degrees once.
    let mut degrees = vec![0usize; n];
    for v in 0..n {
        let mut deg = 0usize;
        for &w in adj.neighbors(v) {
            if w as usize != v {
                deg += 1;
            }
        }
        *degrees.at_mut(v)? = deg;
    }

    match strategy {
        Strategy::Dsatur => dsatur(&adj, &degrees),
        Strategy::LargestFirst => {
            let mut order: Vec<usize> = (0..n).collect();
            order.sort_unstable_by(|&a, &b| {
                let da = degrees.get(a).copied().unwrap_or(0);
                let db = degrees.get(b).copied().unwrap_or(0);
                db.cmp(&da).then_with(|| a.cmp(&b))
            });
            color_in_order(&adj, &order)
        }
        Strategy::SmallestLast => {
            let order = smallest_last_order(&adj, &degrees)?;
            color_in_order(&adj, &order)
        }
        Strategy::Random => {
            let mut order: Vec<usize> = (0..n).collect();
            let mut rng = splitmix64_seed(seed);
            for i in (1..n).rev() {
                let j = (next_u64(&mut rng) as usize) % (i + 1);
                order.swap(i, j);
            }
            color_in_order(&adj, &order)
        }
    }
}

fn color_in_order(
    adj: &crate::csr::Adjacency,
    order: &[usize],
) -> Result<(Vec<u32>, usize), Fault> {
    const UNCOLORED: u32 = u32::MAX;
    let n = adj.vertex_count();
    let mut colors = vec![UNCOLORED; n];
    let mut used_stamp = vec![0u32; n + 1];
    let mut stamp = 0u32;
    let mut max_color = 0usize;

    for &v in order {
        stamp = stamp.wrapping_add(1);
        if stamp == 0 {
            used_stamp.fill(0);
            stamp = 1;
        }
        for &w in adj.neighbors(v) {
            let wi = w as usize;
            if wi != v {
                let c = *colors.at(wi)?;
                if c != UNCOLORED {
                    if let Some(slot) = used_stamp.get_mut(c as usize) {
                        *slot = stamp;
                    }
                }
            }
        }
        let mut chosen = 0usize;
        while chosen < used_stamp.len() && used_stamp.get(chosen).copied().unwrap_or(0) == stamp {
            chosen += 1;
        }
        *colors.at_mut(v)? = chosen as u32;
        if chosen + 1 > max_color {
            max_color = chosen + 1;
        }
    }

    Ok((colors, max_color))
}

/// Brélaz's DSATUR algorithm with binary max-heap over `(saturation, degree, Reverse(v))`.
fn dsatur(adj: &crate::csr::Adjacency, degrees: &[usize]) -> Result<(Vec<u32>, usize), Fault> {
    use std::cmp::Reverse;
    use std::collections::BinaryHeap;

    const UNCOLORED: u32 = u32::MAX;
    let n = adj.vertex_count();
    let mut colors = vec![UNCOLORED; n];
    let mut sat = vec![0usize; n];
    // For each uncolored vertex, track distinct neighbor colors via small sorted Vec.
    // (In practice color count is tiny; binary search keeps memory small and cache-friendly.)
    let mut nbr_colors: Vec<Vec<u32>> = vec![Vec::new(); n];
    let mut heap: BinaryHeap<(usize, usize, Reverse<usize>)> = BinaryHeap::with_capacity(n);

    for (v, &deg) in degrees.iter().enumerate() {
        heap.push((0, deg, Reverse(v)));
    }

    let mut used_stamp = vec![0u32; n + 1];
    let mut stamp = 0u32;
    let mut max_color = 0usize;

    while let Some((s_popped, _deg, Reverse(v))) = heap.pop() {
        if *colors.at(v)? != UNCOLORED {
            continue;
        }
        if s_popped != *sat.at(v)? {
            continue;
        }

        stamp = stamp.wrapping_add(1);
        if stamp == 0 {
            used_stamp.fill(0);
            stamp = 1;
        }
        for &w in adj.neighbors(v) {
            let wi = w as usize;
            if wi != v {
                let c = *colors.at(wi)?;
                if c != UNCOLORED {
                    if let Some(slot) = used_stamp.get_mut(c as usize) {
                        *slot = stamp;
                    }
                }
            }
        }
        let mut chosen = 0u32;
        while used_stamp.get(chosen as usize).copied().unwrap_or(0) == stamp {
            chosen += 1;
        }
        *colors.at_mut(v)? = chosen;
        nbr_colors.at_mut(v)?.clear();
        nbr_colors.at_mut(v)?.shrink_to_fit();
        if (chosen as usize) + 1 > max_color {
            max_color = (chosen as usize) + 1;
        }

        for &w in adj.neighbors(v) {
            let wi = w as usize;
            if wi != v && *colors.at(wi)? == UNCOLORED {
                let list = nbr_colors.at_mut(wi)?;
                if let Err(pos) = list.binary_search(&chosen) {
                    list.insert(pos, chosen);
                    let new_sat = list.len();
                    *sat.at_mut(wi)? = new_sat;
                    heap.push((new_sat, *degrees.at(wi)?, Reverse(wi)));
                }
            }
        }
    }

    Ok((colors, max_color))
}

/// Smallest-last (Batagelj–Zaveršnik bucket peel) ordering, reversed for coloring.
fn smallest_last_order(
    adj: &crate::csr::Adjacency,
    degrees: &[usize],
) -> Result<Vec<usize>, Fault> {
    let n = adj.vertex_count();
    let max_deg = degrees.iter().copied().max().unwrap_or(0);
    let mut cur_deg = degrees.to_vec();
    let mut removed = vec![false; n];
    let mut buckets: Vec<Vec<usize>> = vec![Vec::new(); max_deg + 1];
    for (v, &d) in degrees.iter().enumerate() {
        buckets.at_mut(d)?.push(v);
    }

    let mut order = Vec::with_capacity(n);
    let mut min_d = 0usize;
    while order.len() < n {
        while min_d <= max_deg && buckets.get(min_d).is_none_or(Vec::is_empty) {
            min_d += 1;
        }
        if min_d > max_deg {
            break;
        }
        if let Some(v) = buckets.at_mut(min_d)?.pop() {
            if *removed.at(v)? || *cur_deg.at(v)? != min_d {
                continue;
            }
            *removed.at_mut(v)? = true;
            order.push(v);
            for &w in adj.neighbors(v) {
                let wi = w as usize;
                if wi != v && !*removed.at(wi)? {
                    let d = cur_deg.at_mut(wi)?;
                    if *d > 0 {
                        *d -= 1;
                        let nd = *d;
                        buckets.at_mut(nd)?.push(wi);
                        if nd < min_d {
                            min_d = nd;
                        }
                    }
                }
            }
        }
    }

    order.reverse();
    Ok(order)
}

fn splitmix64_seed(seed: u64) -> u64 {
    seed ^ 0x9E37_79B9_7F4A_7C15
}

fn next_u64(state: &mut u64) -> u64 {
    *state = state.wrapping_add(0x9E37_79B9_7F4A_7C15);
    let mut z = *state;
    z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
    z ^ (z >> 31)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::csr::testing::graph;

    fn assert_valid(g: &Graph, colors: &[u32]) {
        let adj = g.symmetric().unwrap().simple();
        for u in 0..g.vertex_count() {
            for &v in adj.neighbors(u) {
                if v as usize != u {
                    assert_ne!(colors[u], colors[v as usize], "conflict on ({u}, {v})");
                }
            }
        }
    }

    #[test]
    fn dsatur_optimal_on_bipartite_and_k5() {
        // Complete graph K5 requires exactly 5 colors
        let mut edges = Vec::new();
        for u in 0u32..5 {
            for v in (u + 1)..5 {
                edges.push((u, v, 1.0));
            }
        }
        let k5 = graph(5, false, &edges);
        for strat in [
            Strategy::Dsatur,
            Strategy::LargestFirst,
            Strategy::SmallestLast,
            Strategy::Random,
        ] {
            let (colors, k) = greedy_color(&k5, strat, 42).unwrap();
            assert_eq!(k, 5);
            assert_valid(&k5, &colors);
        }

        // Crown / bipartite graph where DSATUR always finds 2 colors
        let bip = graph(
            6,
            false,
            &[
                (0, 3, 1.0),
                (0, 4, 1.0),
                (1, 3, 1.0),
                (1, 5, 1.0),
                (2, 4, 1.0),
                (2, 5, 1.0),
            ],
        );
        let (colors, k) = greedy_color(&bip, Strategy::Dsatur, 0).unwrap();
        assert_eq!(k, 2);
        assert_valid(&bip, &colors);
    }
}
