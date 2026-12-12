//! PageRank by weighted power iteration.
//!
//! Contract (`nif_pagerank/3`, and `pagerank_elixir` in
//! `lib/grafi/algo/centrality.ex`): start from the uniform vector; a vertex
//! passes its rank to its out-neighbours in proportion to edge weight; a
//! vertex of zero out-strength (no out-edges, or only zero-weight ones) is
//! dangling and spreads its rank uniformly over all vertices. On an
//! undirected graph the walk follows the symmetric view, so a self-loop of
//! weight `w` counts `2w` towards its vertex's strength.

use crate::csr::{Adjacency, Graph};
use crate::fault::{At, Fault};

/// The iteration stops once a pass changes the ranks by less than this in
/// L1 norm.
const TOLERANCE: f64 = 1e-12;

/// Termination bound. Convergence is geometric in the damping factor, so
/// only a damping within about 1e-3 of 1 gets here.
const MAX_PASSES: usize = 10_000;

/// PageRank per vertex index; the ranks sum to 1.
pub fn pagerank(g: &Graph, damping: f64) -> Result<Vec<f64>, Fault> {
    let n = g.vertex_count();
    if n == 0 {
        return Ok(Vec::new());
    }
    let out = g.outgoing()?;
    let (probability, dangling) = transitions(&out);

    let uniform = 1.0 / n as f64;
    let mut rank = vec![uniform; n];
    let mut next = vec![0.0; n];

    for _ in 0..MAX_PASSES {
        next.fill(0.0);
        let mut row_start = 0;
        for (u, &r) in rank.iter().enumerate() {
            let targets = out.neighbors(u);
            let row_end = row_start + targets.len();
            let row = probability.get(row_start..row_end).ok_or(Fault::INTERNAL)?;
            row_start = row_end;
            let flow = damping * r;
            for (&t, &p) in targets.iter().zip(row) {
                *next.at_mut(t as usize)? += flow * p;
            }
        }

        let mut dangling_mass = 0.0;
        for &v in &dangling {
            dangling_mass += *rank.at(v as usize)?;
        }
        let base = (1.0 - damping) * uniform + damping * dangling_mass * uniform;

        let mut change = 0.0;
        for (new, &old) in next.iter_mut().zip(&rank) {
            *new += base;
            change += (*new - old).abs();
        }
        std::mem::swap(&mut rank, &mut next);
        if change < TOLERANCE {
            break;
        }
    }
    Ok(rank)
}

/// Personalized PageRank per vertex index with a sparse non-negative
/// teleportation vector `seeds` (`(vertex_index, weight)` pairs with positive
/// total weight). Dangling mass also teleports according to `seeds`, so ranks
/// stay localized around the seeds and sum to 1.
pub fn personalized_pagerank(
    g: &Graph,
    seeds: &[(u32, f64)],
    damping: f64,
) -> Result<Vec<f64>, Fault> {
    let n = g.vertex_count();
    if n == 0 || seeds.is_empty() {
        return Err(Fault("invalid_personalization"));
    }

    let mut p = vec![0.0_f64; n];
    let mut total = 0.0_f64;
    for &(idx, w) in seeds {
        let u = idx as usize;
        if u >= n {
            return Err(Fault::OUT_OF_BOUNDS);
        }
        if !w.is_finite() || w < 0.0 {
            return Err(Fault("invalid_personalization"));
        }
        *p.at_mut(u)? += w;
        total += w;
    }
    if !total.is_finite() || total <= 0.0 {
        return Err(Fault("invalid_personalization"));
    }

    let mut nz_seeds: Vec<(usize, f64)> = Vec::new();
    for (u, weight) in p.iter_mut().enumerate() {
        if *weight > 0.0 {
            *weight /= total;
            nz_seeds.push((u, *weight));
        }
    }

    let out = g.outgoing()?;
    let (probability, dangling) = transitions(&out);

    let mut rank = p;
    let mut next = vec![0.0_f64; n];

    for _ in 0..MAX_PASSES {
        next.fill(0.0);
        let mut row_start = 0;
        for (u, &r) in rank.iter().enumerate() {
            let targets = out.neighbors(u);
            let row_end = row_start + targets.len();
            let row = probability.get(row_start..row_end).ok_or(Fault::INTERNAL)?;
            row_start = row_end;
            if r == 0.0 {
                continue;
            }
            let flow = damping * r;
            for (&t, &prob) in targets.iter().zip(row) {
                *next.at_mut(t as usize)? += flow * prob;
            }
        }

        let mut dangling_mass = 0.0;
        for &v in &dangling {
            dangling_mass += *rank.at(v as usize)?;
        }
        let teleport = (1.0 - damping) + damping * dangling_mass;
        for &(s, ps) in &nz_seeds {
            *next.at_mut(s)? += teleport * ps;
        }

        let mut change = 0.0;
        for (new, &old) in next.iter_mut().zip(&rank) {
            change += (*new - old).abs();
        }
        std::mem::swap(&mut rank, &mut next);
        if change < TOLERANCE {
            break;
        }
    }
    Ok(rank)
}

/// The transition probability of every arc, in row order, and the dangling
/// vertices. A dangling vertex's arcs get probability 0.
///
/// The weights are normalised once, up front, rather than dividing a
/// vertex's rank by its strength in each pass: `w / strength` is at most 1,
/// while `rank / strength` overflows for a subnormal strength and would turn
/// a zero-weight arc into NaN.
fn transitions(out: &Adjacency) -> (Vec<f64>, Vec<u32>) {
    let mut probability = Vec::with_capacity(out.arc_count());
    let mut dangling = Vec::new();
    for u in 0..out.vertex_count() {
        let weights = out.weights(u);
        let strength: f64 = weights.iter().sum();
        if strength.is_finite() && strength > 0.0 {
            probability.extend(weights.iter().map(|&w| w / strength));
        } else if !strength.is_finite() {
            let max_w = weights.iter().copied().fold(0.0f64, f64::max);
            let scaled_sum: f64 = weights.iter().map(|&w| w / max_w).sum();
            probability.extend(weights.iter().map(|&w| (w / max_w) / scaled_sum));
        } else {
            probability.extend(weights.iter().map(|_| 0.0));
            dangling.push(u as u32);
        }
    }
    (probability, dangling)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::csr::testing::{graph, random_edges};

    const DAMPING: f64 = 0.85;

    fn assert_close(actual: &[f64], expected: &[f64], tolerance: f64) {
        assert_eq!(actual.len(), expected.len());
        for (v, (a, e)) in actual.iter().zip(expected).enumerate() {
            assert!(
                (a - e).abs() <= tolerance,
                "vertex {v}: {a} vs {e}\n{actual:?}\n{expected:?}"
            );
        }
    }

    /// Pull-style iteration on a dense transition matrix, run far past
    /// convergence.
    fn dense_reference(n: usize, directed: bool, edges: &[(u32, u32, f64)], d: f64) -> Vec<f64> {
        let mut weight = vec![vec![0.0; n]; n];
        for &(u, v, w) in edges {
            weight[u as usize][v as usize] += w;
            if !directed {
                weight[v as usize][u as usize] += w;
            }
        }
        let strength: Vec<f64> = weight.iter().map(|row| row.iter().sum()).collect();

        let mut rank = vec![1.0 / n as f64; n];
        for _ in 0..3000 {
            let dangling: f64 = (0..n)
                .filter(|&u| strength[u] == 0.0)
                .map(|u| rank[u])
                .sum();
            let next: Vec<f64> = (0..n)
                .map(|v| {
                    let inflow: f64 = (0..n)
                        .filter(|&u| strength[u] > 0.0)
                        .map(|u| rank[u] * weight[u][v] / strength[u])
                        .sum();
                    (1.0 - d) / n as f64 + d * dangling / n as f64 + d * inflow
                })
                .collect();
            rank = next;
        }
        rank
    }

    #[test]
    fn empty_graph_has_no_ranks() {
        assert_eq!(pagerank(&graph(0, true, &[]), DAMPING), Ok(vec![]));
        assert_eq!(pagerank(&graph(0, false, &[]), DAMPING), Ok(vec![]));
    }

    #[test]
    fn single_directed_arc() {
        let ranks = pagerank(&graph(2, true, &[(0, 1, 1.0)]), DAMPING).unwrap();
        assert_close(&ranks, &[0.5 / 1.425, 1.0 - 0.5 / 1.425], 1e-10);
    }

    #[test]
    fn undirected_self_loop_counts_twice() {
        let edges = [(0, 1, 1.0), (1, 2, 1.0), (2, 0, 1.0), (0, 0, 3.0)];
        let ranks = pagerank(&graph(3, false, &edges), DAMPING).unwrap();
        assert_close(&ranks, &[38.0 / 63.0, 25.0 / 126.0, 25.0 / 126.0], 1e-9);
    }

    #[test]
    fn personalized_uniform_matches_standard_and_localizes_around_seed() {
        let g = graph(
            5,
            true,
            &[(0, 1, 1.0), (1, 2, 1.0), (2, 0, 1.0), (3, 4, 1.0)],
        );
        let std_pr = pagerank(&g, DAMPING).unwrap();
        let uni_seeds: Vec<(u32, f64)> = (0..5).map(|i| (i, 1.0)).collect();
        let ppr_uni = personalized_pagerank(&g, &uni_seeds, DAMPING).unwrap();
        assert_close(&ppr_uni, &std_pr, 1e-10);

        // Seed only vertex 0: disconnected component {3, 4} gets 0 rank.
        let ppr_0 = personalized_pagerank(&g, &[(0, 1.0)], DAMPING).unwrap();
        assert!(ppr_0[0] > ppr_0[1] && ppr_0[1] > ppr_0[2]);
        assert!((ppr_0[3]).abs() < 1e-12 && (ppr_0[4]).abs() < 1e-12);
        assert!((ppr_0.iter().sum::<f64>() - 1.0).abs() < 1e-10);
    }

    #[test]
    fn weights_split_the_rank() {
        // 0 sends 3/4 to 1 and 1/4 to 2; 1 and 2 are dangling. With
        // dangling mass D = r1 + r2 and b = (0.15 + 0.85 D) / 3:
        // r0 = b, r1 = b + 0.85 * 0.75 * r0, r2 = b + 0.85 * 0.25 * r0.
        let edges = [(0, 1, 3.0), (0, 2, 1.0)];
        let ranks = pagerank(&graph(3, true, &edges), DAMPING).unwrap();
        let r0 = 1.0 / 3.85;
        assert_close(
            &ranks,
            &[r0, r0 * (1.0 + 0.85 * 0.75), r0 * (1.0 + 0.85 * 0.25)],
            1e-10,
        );
    }

    #[test]
    fn zero_damping_is_uniform() {
        let edges = [(0, 1, 2.0), (1, 2, 1.0), (2, 2, 4.0), (3, 0, 1.0)];
        let ranks = pagerank(&graph(4, true, &edges), 0.0).unwrap();
        assert_close(&ranks, &[0.25; 4], 1e-15);
    }

    #[test]
    fn edgeless_graph_is_uniform() {
        for directed in [true, false] {
            let ranks = pagerank(&graph(5, directed, &[]), DAMPING).unwrap();
            assert_close(&ranks, &[0.2; 5], 1e-12);
        }
        assert_eq!(pagerank(&graph(1, true, &[]), DAMPING), Ok(vec![1.0]));
    }

    #[test]
    fn zero_weight_edges_make_their_source_dangling() {
        // 0's only edge weighs nothing, so 0 behaves as if it had none: the
        // graph ranks like the single arc 1->0.
        let edges = [(0, 1, 0.0), (1, 0, 1.0)];
        let ranks = pagerank(&graph(2, true, &edges), DAMPING).unwrap();
        assert_close(&ranks, &[1.0 - 0.5 / 1.425, 0.5 / 1.425], 1e-10);

        // Only zero-weight edges anywhere: everything is dangling.
        let edges = [(0, 1, 0.0), (1, 2, 0.0), (2, 2, 0.0)];
        for directed in [true, false] {
            let ranks = pagerank(&graph(3, directed, &edges), DAMPING).unwrap();
            assert_close(&ranks, &[1.0 / 3.0; 3], 1e-12);
        }

        // A zero-weight edge next to a weighted one carries nothing, and
        // its source is not dangling.
        let edges = [(0, 1, 0.0), (0, 2, 1.0), (1, 0, 1.0), (2, 0, 1.0)];
        let with_zero = pagerank(&graph(3, true, &edges), DAMPING).unwrap();
        let without = pagerank(&graph(3, true, &edges[1..]), DAMPING).unwrap();
        assert_close(&with_zero, &without, 1e-12);
        assert!(with_zero[2] > with_zero[1] + 0.1);
    }

    #[test]
    fn tiny_strengths_stay_finite() {
        let edges = [(0, 1, 0.0), (0, 2, 1e-320), (2, 0, 5e-324)];
        let ranks = pagerank(&graph(3, true, &edges), DAMPING).unwrap();
        assert!(ranks.iter().all(|r| r.is_finite()));
        let same_shape = [(0, 2, 1.0), (2, 0, 1.0)];
        let expected = pagerank(&graph(3, true, &same_shape), DAMPING).unwrap();
        assert_close(&ranks, &expected, 1e-12);
    }

    #[test]
    fn random_multigraphs_match_the_dense_reference() {
        for seed in 0..300u64 {
            let n = 1 + (seed % 12) as u32;
            let m = (seed % 29) as usize;
            let directed = seed % 2 == 0;
            let mut edges = random_edges(n, m, seed + 31);
            // Some weightless edges, so that some vertices are dangling
            // despite having out-edges.
            for edge in edges.iter_mut().step_by(4) {
                edge.2 = 0.0;
            }
            let damping = [0.85, 0.5, 0.95][(seed % 3) as usize];

            let ranks = pagerank(&graph(n as usize, directed, &edges), damping).unwrap();
            let expected = dense_reference(n as usize, directed, &edges, damping);
            assert_close(&ranks, &expected, 1e-9);
            assert!(
                (ranks.iter().sum::<f64>() - 1.0).abs() < 1e-9,
                "seed {seed}"
            );
        }
    }

    #[test]
    fn ranks_of_a_larger_graph_sum_to_one() {
        let n = 2000;
        let edges = random_edges(n, 6000, 99);
        for directed in [true, false] {
            let ranks = pagerank(&graph(n as usize, directed, &edges), DAMPING).unwrap();
            assert!((ranks.iter().sum::<f64>() - 1.0).abs() < 1e-9);
            assert!(ranks.iter().all(|&r| r > 0.0 && r.is_finite()));
        }
    }

    #[test]
    fn huge_strengths_do_not_overflow_to_lost_rank() {
        // A single undirected self-loop of 1e308 sums to +inf in `symmetric()`.
        let single = graph(1, false, &[(0, 0, 1.0e308)]);
        assert_close(&pagerank(&single, DAMPING).unwrap(), &[1.0], 1e-12);

        let pair = graph(2, false, &[(0, 1, 1.0e308), (0, 1, 1.0e308)]);
        assert_close(&pagerank(&pair, DAMPING).unwrap(), &[0.5, 0.5], 1e-12);
    }
}
