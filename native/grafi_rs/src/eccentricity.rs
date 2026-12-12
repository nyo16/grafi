//! All-pairs eccentricities on the CSR (powers `diameter`, `radius`, `center`,
//! `periphery`, and `eccentricities` in `Grafi.Algo.Metrics`).

use crate::csr::{Adjacency, Graph};
use crate::dijkstra::{extend, SingleSource};
use crate::fault::{At, Fault};
use std::collections::VecDeque;

/// Eccentricity of one vertex, preserving exact integer vs float vs `:infinity`
/// representation of `Grafi.Algo.Metrics`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Eccentricity {
    Infinity,
    Int(u64),
    Float(f64),
}

/// Computes eccentricities for every vertex `0..n`.
///
/// - When `strict` is `true` and a vertex cannot reach all `n - 1` other
///   vertices, its eccentricity is [`Eccentricity::Infinity`].
/// - Isolated vertices (0 other reachable vertices, `strict == false`) have
///   eccentricity `Int(0)`.
/// - Unweighted graphs return `Int(max_hops)`; weighted graphs return
///   `Float(max_dist)` (or `Int(0)` when nothing else is reachable).
pub fn eccentricities(g: &Graph, weighted: bool, strict: bool) -> Result<Vec<Eccentricity>, Fault> {
    if weighted {
        g.require_non_negative_weights()?;
    }

    let n = g.vertex_count();
    if n == 0 {
        return Ok(Vec::new());
    }

    let outgoing = g.outgoing()?;
    let adj = outgoing.simple();

    if weighted {
        eccentricities_weighted(&adj, strict)
    } else {
        eccentricities_unweighted(&adj, strict)
    }
}

fn eccentricities_unweighted(adj: &Adjacency, strict: bool) -> Result<Vec<Eccentricity>, Fault> {
    let n = adj.vertex_count();
    let target_others = n - 1;
    let mut out = vec![Eccentricity::Int(0); n];
    let mut dist = vec![0u32; n];
    let mut visited = vec![0u32; n];
    let mut stamp = 0u32;
    let mut queue: VecDeque<usize> = VecDeque::with_capacity(n);

    for s in 0..n {
        stamp = stamp.wrapping_add(1);
        if stamp == 0 {
            visited.fill(0);
            stamp = 1;
        }
        queue.clear();
        *visited.at_mut(s)? = stamp;
        *dist.at_mut(s)? = 0;
        queue.push_back(s);

        let mut reached = 0usize;
        let mut max_d = 0u32;

        while let Some(u) = queue.pop_front() {
            let next_d = *dist.at(u)? + 1;
            for &v32 in adj.neighbors(u) {
                let v = v32 as usize;
                let seen = visited.at_mut(v)?;
                if *seen != stamp {
                    *seen = stamp;
                    *dist.at_mut(v)? = next_d;
                    reached += 1;
                    if next_d > max_d {
                        max_d = next_d;
                    }
                    queue.push_back(v);
                }
            }
        }

        *out.at_mut(s)? = if strict && reached < target_others {
            Eccentricity::Infinity
        } else {
            Eccentricity::Int(u64::from(max_d))
        };
    }

    Ok(out)
}

fn eccentricities_weighted(adj: &Adjacency, strict: bool) -> Result<Vec<Eccentricity>, Fault> {
    let n = adj.vertex_count();
    let target_others = n - 1;
    let mut out = vec![Eccentricity::Int(0); n];
    let mut search = SingleSource::new(n);

    for s in 0..n {
        let mut reached = 0usize;
        let mut max_d = 0.0f64;

        search.start(s)?;
        while let Some((u, d)) = search.settle_next()? {
            if u != s {
                reached += 1;
                if d > max_d {
                    max_d = d;
                }
            }
            for (v, w) in adj.arcs(u) {
                search.relax(v, extend(d, w))?;
            }
        }

        *out.at_mut(s)? = if strict && reached < target_others {
            Eccentricity::Infinity
        } else if reached == 0 {
            Eccentricity::Int(0)
        } else {
            Eccentricity::Float(max_d)
        };
    }

    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::csr::testing::graph;

    #[test]
    fn path_and_disconnected_strict_vs_ignore() {
        let p3 = graph(3, false, &[(0, 1, 1.0), (1, 2, 1.0)]);
        assert_eq!(
            eccentricities(&p3, false, true),
            Ok(vec![
                Eccentricity::Int(2),
                Eccentricity::Int(1),
                Eccentricity::Int(2),
            ])
        );

        // Add isolated vertex 3.
        let disc = graph(4, false, &[(0, 1, 2.5), (1, 2, 1.5)]);
        assert_eq!(
            eccentricities(&disc, true, true),
            Ok(vec![Eccentricity::Infinity; 4])
        );
        assert_eq!(
            eccentricities(&disc, true, false),
            Ok(vec![
                Eccentricity::Float(4.0),
                Eccentricity::Float(2.5),
                Eccentricity::Float(4.0),
                Eccentricity::Int(0),
            ])
        );
    }
}
