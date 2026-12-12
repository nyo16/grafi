//! Grafi's Rust NIF: graph algorithms on the CSR arrays that
//! `Grafi.Graph.to_csr/1` produces.
//!
//! All 15 igraph-parity NIFs share the name, arity, return terms and error
//! atoms of their counterparts in `c_src/grafi_nif.cpp`, so a call site only
//! swaps the module. Additional Rust-only NIFs accelerate harmonic, HITS,
//! Katz, eigenvector centrality, eccentricities, Yen's K-shortest paths,
//! Bron–Kerbosch cliques, Dinic max-flow / min-cut, and all-pairs shortest
//! paths (Floyd–Warshall, Johnson, transitive closure). Everything except the
//! O(1) load probe runs on a dirty CPU scheduler.
//!
//! The algorithms are single-threaded and iterative: a dirty scheduler's
//! stack is 320 KB by default, and a stack overflow is not a panic that
//! rustler could catch. Every loop has a bound that does not depend on valid
//! input.

#![cfg_attr(
    test,
    allow(
        dead_code,
        unused_imports,
        clippy::unwrap_used,
        clippy::expect_used,
        clippy::indexing_slicing
    )
)]
// All 15 NIFs are wired; no dead-code allowance needed.

mod apsp;
mod betweenness;
mod blossom;
mod cliques;
mod closeness;
mod coloring;
mod community;
mod csr;
mod dijkstra;
mod dominators;
mod eccentricity;
mod embedding;
mod fault;
mod flow_cut;
mod harmonic;
mod max_flow;
mod pagerank;
mod paths_cycles;
mod scc;
mod spectral;
mod topo;
mod tsp;
mod vf2;
mod yen;

// The NIF glue references Erlang's `enif_*` symbols, which are only resolved
// when the BEAM loads the cdylib. Keeping it out of `cfg(test)` lets
// `cargo test` link cleanly on platforms (such as Linux with rust-lld) that
// reject undefined symbols in test binaries.
#[cfg(not(test))]
mod nif {
    use crate::csr::Graph;
    use crate::fault::Fault;
    use crate::{
        apsp, betweenness, blossom, cliques, closeness, coloring, community, dijkstra, dominators,
        eccentricity, embedding, flow_cut, harmonic, max_flow, pagerank, paths_cycles, scc,
        spectral, topo, tsp, vf2, yen,
    };
    use rustler::{Atom, Binary, Encoder, Env, Error, NifResult, OwnedBinary, Term};

    mod atoms {
        rustler::atoms! {
            ok,
            unknown_nif_error,
            no_path,
            infinity,
            modularity,
            cpm,
            dsatur,
            largest_first,
            smallest_last,
            random,
            row_offsets,
            col_indices,
            weights,
            n_vertices,
            directed,
        }
    }

    // ── Term helpers ────────────────────────────────────────────────────────
    //
    // Arguments arrive as raw terms and are decoded by hand: rustler's own
    // argument decoding raises `ArgumentError`, where the contract is an
    // `{:error, atom}` tuple. Checks run in the igraph NIF's order, so an input
    // with several problems reports the same one on both engines.

    impl Encoder for Fault {
        fn encode<'a>(&self, env: Env<'a>) -> Term<'a> {
            Atom::from_str(env, self.0)
                .unwrap_or_else(|_| atoms::unknown_nif_error())
                .encode(env)
        }
    }

    /// `?` on a `Fault` makes the NIF return `{:error, atom}`.
    impl From<Fault> for Error {
        fn from(fault: Fault) -> Self {
            Error::Term(Box::new(fault))
        }
    }

    /// Decodes one argument, or fails with the atom `bad`.
    fn arg<'a, T: rustler::Decoder<'a>>(term: Term<'a>, bad: &'static str) -> Result<T, Fault> {
        term.decode().map_err(|_| Fault(bad))
    }

    /// A float argument. An integer is refused, as the igraph NIF's
    /// `enif_get_double` refuses it; rustler's `f64` decoder would convert it.
    fn float(term: Term<'_>, bad: &'static str) -> Result<f64, Fault> {
        if term.is_float() {
            arg(term, bad)
        } else {
            Err(Fault(bad))
        }
    }

    /// One CSR array: the 8-byte elements of the binary under `key`. Borrowed
    /// from the VM (`enif_inspect_binary`), not copied.
    fn csr_array<'a>(
        map: Term<'a>,
        key: Atom,
        missing: &'static str,
        bad: &'static str,
    ) -> Result<&'a [[u8; 8]], Fault> {
        let term = map.map_get(key).map_err(|_| Fault(missing))?;
        let binary = Binary::from_term(term).map_err(|_| Fault(bad))?;
        match binary.as_slice().as_chunks::<8>() {
            (words, []) => Ok(words),
            _ => Err(Fault(bad)),
        }
    }

    /// Decodes and validates a CSR map.
    fn graph(map: Term<'_>) -> Result<Graph, Fault> {
        if !map.is_map() {
            return Err(Fault("badarg_not_a_map"));
        }
        let row_offsets = csr_array(
            map,
            atoms::row_offsets(),
            "missing_row_offsets",
            "badarg_row_offsets",
        )?;
        let col_indices = csr_array(
            map,
            atoms::col_indices(),
            "missing_col_indices",
            "badarg_col_indices",
        )?;
        let weights = csr_array(map, atoms::weights(), "missing_weights", "badarg_weights")?;
        let n_vertices_term = map
            .map_get(atoms::n_vertices())
            .map_err(|_| Fault("missing_n_vertices"))?;
        let n_vertices: i64 = arg(n_vertices_term, "badarg_n_vertices")?;
        let directed_term = map
            .map_get(atoms::directed())
            .map_err(|_| Fault("missing_directed"))?;
        let directed: bool = arg(directed_term, "badarg_directed")?;

        Graph::from_parts(n_vertices, directed, row_offsets, col_indices, weights)
    }

    /// `enif_make_double` raises on NaN and infinity. No algorithm returns them;
    /// this keeps a future slip a wrong number rather than an exception.
    fn finite(x: f64) -> f64 {
        if x.is_finite() {
            x
        } else {
            0.0
        }
    }

    fn scores(mut values: Vec<f64>) -> Vec<f64> {
        for value in &mut values {
            *value = finite(*value);
        }
        values
    }

    // ── NIFs ────────────────────────────────────────────────────────────────

    /// Load probe. O(1), so it stays on a normal scheduler.
    #[rustler::nif]
    fn nif_loaded() -> Atom {
        atoms::ok()
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_pagerank<'a>(
        csr: Term<'a>,
        damping: Term<'a>,
        max_iter: Term<'a>,
    ) -> NifResult<Vec<f64>> {
        let g = graph(csr)?;
        g.require_non_negative_weights()?;
        let damping = float(damping, "badarg_damping")?;
        if !damping.is_finite() || !(0.0..1.0).contains(&damping) {
            return Err(Fault("invalid_damping").into());
        }
        // Validated for the shared contract, then unused: like igraph's solver,
        // the iteration runs to its own convergence.
        if arg::<i32>(max_iter, "badarg_max_iter")? <= 0 {
            return Err(Fault("invalid_max_iter").into());
        }
        Ok(scores(pagerank::pagerank(&g, damping)?))
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_dijkstra<'a>(
        env: Env<'a>,
        csr: Term<'a>,
        source: Term<'a>,
        target: Term<'a>,
    ) -> NifResult<Term<'a>> {
        let g = graph(csr)?;
        let source: i64 = arg(source, "badarg_source")?;
        let target: i64 = arg(target, "badarg_target")?;
        // A negative index is out of bounds like one past the end.
        let index = |i: i64| usize::try_from(i).map_err(|_| Fault::OUT_OF_BOUNDS);
        Ok(
            match dijkstra::shortest_path(&g, index(source)?, index(target)?)? {
                Some((path, distance)) => (atoms::ok(), path, finite(distance)).encode(env),
                None => atoms::no_path().encode(env),
            },
        )
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_betweenness<'a>(
        csr: Term<'a>,
        weighted: Term<'a>,
        normalized: Term<'a>,
    ) -> NifResult<Vec<f64>> {
        let g = graph(csr)?;
        let weighted = arg(weighted, "badarg_weighted")?;
        let normalized = arg(normalized, "badarg_normalized")?;
        Ok(scores(betweenness::betweenness(&g, weighted, normalized)?))
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_closeness(csr: Term<'_>) -> NifResult<Vec<f64>> {
        Ok(scores(closeness::closeness(&graph(csr)?)?))
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_louvain(csr: Term<'_>) -> NifResult<(Vec<u32>, f64, usize)> {
        let (membership, q, n) = community::louvain(&graph(csr)?)?;
        Ok((membership, finite(q), n))
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_label_propagation(csr: Term<'_>) -> NifResult<(Vec<u32>, f64, usize)> {
        let (membership, q, n) = community::label_propagation(&graph(csr)?)?;
        Ok((membership, finite(q), n))
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_leiden<'a>(
        csr: Term<'a>,
        resolution: Term<'a>,
        objective: Term<'a>,
    ) -> NifResult<(Vec<u32>, f64, usize)> {
        let g = graph(csr)?;
        g.require_undirected()?;
        g.require_non_negative_weights()?;

        let resolution = float(resolution, "badarg_resolution")?;
        if !resolution.is_finite() || resolution <= 0.0 {
            return Err(Fault("invalid_resolution").into());
        }

        let obj = if objective == atoms::modularity().to_term(objective.get_env()) {
            community::Objective::Modularity
        } else if objective == atoms::cpm().to_term(objective.get_env()) {
            community::Objective::Cpm
        } else {
            return Err(Fault("badarg_objective").into());
        };

        let (membership, q, n) = community::leiden(&g, resolution, obj)?;
        Ok((membership, finite(q), n))
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_scc(csr: Term<'_>) -> NifResult<(Vec<u32>, usize)> {
        Ok(scc::components(&graph(csr)?)?)
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_is_acyclic(csr: Term<'_>) -> NifResult<bool> {
        Ok(topo::is_acyclic(&graph(csr)?)?)
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_topological_sort(csr: Term<'_>) -> NifResult<(Atom, Vec<u32>)> {
        Ok((atoms::ok(), topo::topological_sort(&graph(csr)?)?))
    }

    fn decode_vf2_args(
        csr1: Term<'_>,
        csr2: Term<'_>,
        timeout: Term<'_>,
    ) -> Result<(Graph, Graph, i64), Fault> {
        let g1 = graph(csr1)?;
        let g2 = graph(csr2)?;
        let timeout_ms: i64 = arg(timeout, "badarg_timeout")?;
        if timeout_ms < 0 {
            return Err(Fault("badarg_timeout"));
        }
        if g1.is_directed() != g2.is_directed() {
            return Err(Fault::MIXED_DIRECTEDNESS);
        }
        Ok((g1, g2, timeout_ms))
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_isomorphic_vf2<'a>(
        csr1: Term<'a>,
        csr2: Term<'a>,
        timeout_ms: Term<'a>,
    ) -> NifResult<(Atom, bool)> {
        let (g1, g2, t) = decode_vf2_args(csr1, csr2, timeout_ms)?;
        Ok((atoms::ok(), vf2::is_isomorphic(&g1, &g2, t)?))
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_subisomorphic_vf2<'a>(
        csr1: Term<'a>,
        csr2: Term<'a>,
        timeout_ms: Term<'a>,
    ) -> NifResult<(Atom, bool)> {
        let (host, pattern, t) = decode_vf2_args(csr1, csr2, timeout_ms)?;
        Ok((atoms::ok(), vf2::is_subisomorphic(&host, &pattern, t)?))
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_isomorphism_vf2<'a>(
        csr1: Term<'a>,
        csr2: Term<'a>,
        timeout_ms: Term<'a>,
    ) -> NifResult<(Atom, Vec<u32>)> {
        let (g1, g2, t) = decode_vf2_args(csr1, csr2, timeout_ms)?;
        Ok((atoms::ok(), vf2::isomorphism(&g1, &g2, t)?))
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_subgraph_isomorphism_vf2<'a>(
        csr1: Term<'a>,
        csr2: Term<'a>,
        timeout_ms: Term<'a>,
    ) -> NifResult<(Atom, Vec<i64>)> {
        let (host, pattern, t) = decode_vf2_args(csr1, csr2, timeout_ms)?;
        Ok((atoms::ok(), vf2::subgraph_isomorphism(&host, &pattern, t)?))
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_count_subisomorphisms_vf2<'a>(
        csr1: Term<'a>,
        csr2: Term<'a>,
        timeout_ms: Term<'a>,
    ) -> NifResult<(Atom, u64)> {
        let (host, pattern, t) = decode_vf2_args(csr1, csr2, timeout_ms)?;
        Ok((atoms::ok(), vf2::count_subisomorphisms(&host, &pattern, t)?))
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_harmonic<'a>(csr: Term<'a>, weighted: Term<'a>) -> NifResult<Vec<f64>> {
        let g = graph(csr)?;
        let weighted = arg(weighted, "badarg_weighted")?;
        Ok(scores(harmonic::harmonic(&g, weighted)?))
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_eccentricities<'a>(
        env: Env<'a>,
        csr: Term<'a>,
        weighted: Term<'a>,
        strict: Term<'a>,
    ) -> NifResult<Vec<Term<'a>>> {
        let g = graph(csr)?;
        let weighted = arg(weighted, "badarg_weighted")?;
        let strict = arg(strict, "badarg_strict")?;
        let values = eccentricity::eccentricities(&g, weighted, strict)?;
        Ok(values
            .into_iter()
            .map(|e| match e {
                eccentricity::Eccentricity::Infinity => atoms::infinity().encode(env),
                eccentricity::Eccentricity::Int(d) => d.encode(env),
                eccentricity::Eccentricity::Float(d) => finite(d).encode(env),
            })
            .collect())
    }

    fn decode_iter_opts(max_iter: Term<'_>, tol: Term<'_>) -> Result<(usize, f64), Fault> {
        let max_iter = arg::<i64>(max_iter, "badarg_max_iter")?;
        if max_iter <= 0 {
            return Err(Fault("invalid_max_iter"));
        }
        let tol = float(tol, "badarg_tol")?;
        if !tol.is_finite() || tol <= 0.0 {
            return Err(Fault("invalid_tol"));
        }
        Ok((usize::try_from(max_iter).unwrap_or(usize::MAX), tol))
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_hits<'a>(
        csr: Term<'a>,
        max_iter: Term<'a>,
        tol: Term<'a>,
    ) -> NifResult<(Vec<f64>, Vec<f64>)> {
        let g = graph(csr)?;
        let (max_iter, tol) = decode_iter_opts(max_iter, tol)?;
        let (h, a) = spectral::hits(&g, max_iter, tol)?;
        Ok((scores(h), scores(a)))
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_katz<'a>(
        csr: Term<'a>,
        alpha: Term<'a>,
        beta: Term<'a>,
        max_iter: Term<'a>,
        tol: Term<'a>,
    ) -> NifResult<Vec<f64>> {
        let g = graph(csr)?;
        let alpha = float(alpha, "badarg_alpha")?;
        if !alpha.is_finite() {
            return Err(Fault("invalid_alpha").into());
        }
        let beta = float(beta, "badarg_beta")?;
        if !beta.is_finite() {
            return Err(Fault("invalid_beta").into());
        }
        let (max_iter, tol) = decode_iter_opts(max_iter, tol)?;
        Ok(scores(spectral::katz(&g, alpha, beta, max_iter, tol)?))
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_eigenvector<'a>(
        csr: Term<'a>,
        weighted: Term<'a>,
        max_iter: Term<'a>,
        tol: Term<'a>,
    ) -> NifResult<Vec<f64>> {
        let g = graph(csr)?;
        let weighted = arg(weighted, "badarg_weighted")?;
        let (max_iter, tol) = decode_iter_opts(max_iter, tol)?;
        Ok(scores(spectral::eigenvector(&g, weighted, max_iter, tol)?))
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_yen<'a>(
        env: Env<'a>,
        csr: Term<'a>,
        source: Term<'a>,
        target: Term<'a>,
        k: Term<'a>,
    ) -> NifResult<Term<'a>> {
        let g = graph(csr)?;
        let source: i64 = arg(source, "badarg_source")?;
        let target: i64 = arg(target, "badarg_target")?;
        let k: i64 = arg(k, "badarg_k")?;
        if k <= 0 {
            return Err(Fault("invalid_k").into());
        }
        let index = |i: i64| usize::try_from(i).map_err(|_| Fault::OUT_OF_BOUNDS);
        let k_usize = usize::try_from(k).unwrap_or(usize::MAX);
        Ok(
            match yen::yen(&g, index(source)?, index(target)?, k_usize)? {
                Some(paths) => {
                    let encoded: Vec<(Vec<u32>, f64)> =
                        paths.into_iter().map(|(p, w)| (p, finite(w))).collect();
                    (atoms::ok(), encoded).encode(env)
                }
                None => atoms::no_path().encode(env),
            },
        )
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_maximal_cliques<'a>(csr: Term<'a>, max_results: Term<'a>) -> NifResult<Vec<Vec<u32>>> {
        let g = graph(csr)?;
        let max_results: i64 = arg(max_results, "badarg_max_results")?;
        if max_results < 0 {
            return Err(Fault("invalid_max_results").into());
        }
        let limit = if max_results == 0 {
            None
        } else {
            Some(usize::try_from(max_results).unwrap_or(usize::MAX))
        };
        Ok(cliques::maximal_cliques(&g, limit)?)
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_clique_stats(csr: Term<'_>) -> NifResult<(u64, Vec<u32>)> {
        Ok(cliques::clique_stats(&graph(csr)?)?)
    }

    type DinicTerm = (f64, Vec<(u32, u32, f64)>, Vec<u32>, Vec<(u32, u32)>);

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_dinic<'a>(
        csr: Term<'a>,
        source: Term<'a>,
        sink: Term<'a>,
        want_cut: Term<'a>,
    ) -> NifResult<DinicTerm> {
        let g = graph(csr)?;
        let source: i64 = arg(source, "badarg_source")?;
        let sink: i64 = arg(sink, "badarg_target")?;
        let want_cut: bool = arg(want_cut, "badarg_want_cut")?;
        let index = |i: i64| usize::try_from(i).map_err(|_| Fault::OUT_OF_BOUNDS);
        let res = max_flow::dinic(&g, index(source)?, index(sink)?, want_cut)?;
        let flows = res
            .flows
            .into_iter()
            .map(|(u, v, f)| (u, v, finite(f)))
            .collect();
        Ok((finite(res.flow), flows, res.source_side, res.cut_edges))
    }

    fn finite_dist_rows(rows: Vec<apsp::DistRow>) -> Vec<apsp::DistRow> {
        rows.into_iter()
            .map(|row| row.into_iter().map(|(j, d)| (j, finite(d))).collect())
            .collect()
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_floyd_warshall<'a>(
        env: Env<'a>,
        csr: Term<'a>,
        record_preds: Term<'a>,
    ) -> NifResult<Term<'a>> {
        let g = graph(csr)?;
        let record_preds: bool = arg(record_preds, "badarg_record_preds")?;
        let (dists, preds) = apsp::floyd_warshall(&g, record_preds)?;
        let dists = finite_dist_rows(dists);
        Ok(match preds {
            Some(p) => (atoms::ok(), dists, p).encode(env),
            None => (atoms::ok(), dists).encode(env),
        })
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_johnson(csr: Term<'_>) -> NifResult<(Atom, Vec<apsp::DistRow>)> {
        let g = graph(csr)?;
        Ok((atoms::ok(), finite_dist_rows(apsp::johnson(&g)?)))
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_transitive_closure(csr: Term<'_>) -> NifResult<Vec<Vec<u32>>> {
        Ok(apsp::transitive_closure(&graph(csr)?)?)
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_personalized_pagerank<'a>(
        csr: Term<'a>,
        seeds: Term<'a>,
        damping: Term<'a>,
        max_iter: Term<'a>,
    ) -> NifResult<Vec<f64>> {
        let g = graph(csr)?;
        g.require_non_negative_weights()?;
        let seeds: Vec<(u32, f64)> = arg(seeds, "badarg_personalization")?;
        let damping = float(damping, "badarg_damping")?;
        if !damping.is_finite() || !(0.0..1.0).contains(&damping) {
            return Err(Fault("invalid_damping").into());
        }
        if arg::<i32>(max_iter, "badarg_max_iter")? <= 0 {
            return Err(Fault("invalid_max_iter").into());
        }
        Ok(scores(pagerank::personalized_pagerank(
            &g, &seeds, damping,
        )?))
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_slpa<'a>(
        csr: Term<'a>,
        iterations: Term<'a>,
        threshold: Term<'a>,
        seed: Term<'a>,
    ) -> NifResult<(Vec<Vec<u32>>, usize)> {
        let g = graph(csr)?;
        let iterations: i64 = arg(iterations, "badarg_iterations")?;
        if iterations <= 0 {
            return Err(Fault("invalid_iterations").into());
        }
        let threshold = float(threshold, "badarg_threshold")?;
        if !threshold.is_finite() || threshold <= 0.0 || threshold > 1.0 {
            return Err(Fault("invalid_threshold").into());
        }
        let seed: u64 = arg(seed, "badarg_seed")?;
        let iters = usize::try_from(iterations).unwrap_or(usize::MAX);
        Ok(community::slpa(&g, iters, threshold, seed)?)
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_simple_cycles<'a>(
        csr: Term<'a>,
        max_length: Term<'a>,
        max_results: Term<'a>,
    ) -> NifResult<Vec<Vec<u32>>> {
        let g = graph(csr)?;
        let max_len_i: i64 = arg(max_length, "badarg_max_length")?;
        if max_len_i < 0 {
            return Err(Fault("invalid_max_length").into());
        }
        let max_res_i: i64 = arg(max_results, "badarg_max_results")?;
        if max_res_i < 0 {
            return Err(Fault("invalid_max_results").into());
        }
        let max_len = usize::try_from(max_len_i).unwrap_or(usize::MAX);
        let max_res = usize::try_from(max_res_i).unwrap_or(usize::MAX);
        Ok(paths_cycles::simple_cycles(&g, max_len, max_res)?)
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_cycle_basis(csr: Term<'_>) -> NifResult<Vec<Vec<u32>>> {
        Ok(paths_cycles::cycle_basis(&graph(csr)?)?)
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_all_simple_paths<'a>(
        csr: Term<'a>,
        source: Term<'a>,
        target: Term<'a>,
        cutoff: Term<'a>,
        max_results: Term<'a>,
    ) -> NifResult<Vec<Vec<u32>>> {
        let g = graph(csr)?;
        let src_i: i64 = arg(source, "badarg_source")?;
        let dst_i: i64 = arg(target, "badarg_target")?;
        let cut_i: i64 = arg(cutoff, "badarg_cutoff")?;
        let cap_i: i64 = arg(max_results, "badarg_max_results")?;
        if cut_i < 0 {
            return Err(Fault("invalid_cutoff").into());
        }
        if cap_i < 0 {
            return Err(Fault("invalid_max_results").into());
        }
        let src = usize::try_from(src_i).map_err(|_| Fault::OUT_OF_BOUNDS)?;
        let dst = usize::try_from(dst_i).map_err(|_| Fault::OUT_OF_BOUNDS)?;
        let cut = usize::try_from(cut_i).unwrap_or(usize::MAX);
        let cap = usize::try_from(cap_i).unwrap_or(usize::MAX);
        Ok(paths_cycles::all_simple_paths(&g, src, dst, cut, cap)?)
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_min_cost_max_flow<'a>(
        n_vertices: Term<'a>,
        directed: Term<'a>,
        edges: Term<'a>,
        source: Term<'a>,
        sink: Term<'a>,
        demand: Term<'a>,
    ) -> NifResult<flow_cut::MinCostFlowResult> {
        let n_i: i64 = arg(n_vertices, "badarg_n_vertices")?;
        let n = usize::try_from(n_i).map_err(|_| Fault::INVALID_CSR)?;
        let dir: bool = arg(directed, "badarg_directed")?;
        let edge_list: Vec<(u32, u32, f64, f64)> = arg(edges, "badarg_edges")?;
        let src_i: i64 = arg(source, "badarg_source")?;
        let dst_i: i64 = arg(sink, "badarg_sink")?;
        let src = usize::try_from(src_i).map_err(|_| Fault::OUT_OF_BOUNDS)?;
        let dst = usize::try_from(dst_i).map_err(|_| Fault::OUT_OF_BOUNDS)?;
        let max_flow_limit = if demand
            .decode::<Atom>()
            .is_ok_and(|a| a == atoms::infinity())
        {
            f64::INFINITY
        } else {
            float(demand, "badarg_demand")?
        };
        let (flow, cost, flows) =
            flow_cut::min_cost_max_flow(n, dir, &edge_list, src, dst, max_flow_limit)?;
        let clean_flows = flows
            .into_iter()
            .map(|(u, v, f)| (u, v, finite(f)))
            .collect();
        Ok((finite(flow), finite(cost), clean_flows))
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_stoer_wagner(csr: Term<'_>) -> NifResult<(f64, Vec<u32>)> {
        let (cut, side) = flow_cut::stoer_wagner(&graph(csr)?)?;
        Ok((finite(cut), side))
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_edge_betweenness<'a>(
        csr: Term<'a>,
        weighted: Term<'a>,
        normalized: Term<'a>,
    ) -> NifResult<Vec<(u32, u32, f64)>> {
        let g = graph(csr)?;
        let weighted: bool = arg(weighted, "badarg_weighted")?;
        let normalized: bool = arg(normalized, "badarg_normalized")?;
        let rows = betweenness::edge_betweenness(&g, weighted, normalized)?;
        Ok(rows
            .into_iter()
            .map(|(u, v, s)| (u, v, finite(s)))
            .collect())
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_greedy_color<'a>(
        csr: Term<'a>,
        strategy: Term<'a>,
        seed: Term<'a>,
    ) -> NifResult<(Vec<u32>, usize)> {
        let g = graph(csr)?;
        let strat_atom: Atom = arg(strategy, "badarg_strategy")?;
        let strat = if strat_atom == atoms::dsatur() {
            coloring::Strategy::Dsatur
        } else if strat_atom == atoms::largest_first() {
            coloring::Strategy::LargestFirst
        } else if strat_atom == atoms::smallest_last() {
            coloring::Strategy::SmallestLast
        } else if strat_atom == atoms::random() {
            coloring::Strategy::Random
        } else {
            return Err(Fault("badarg_strategy").into());
        };
        let seed: u64 = arg(seed, "badarg_seed")?;
        Ok(coloring::greedy_color(&g, strat, seed)?)
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    #[allow(clippy::too_many_arguments)]
    fn nif_random_walks<'a>(
        csr: Term<'a>,
        starts: Term<'a>,
        walk_length: Term<'a>,
        walks_per_node: Term<'a>,
        p: Term<'a>,
        q: Term<'a>,
        weighted: Term<'a>,
        seed: Term<'a>,
    ) -> NifResult<Vec<Vec<u32>>> {
        let g = graph(csr)?;
        let starts_u32: Vec<u32> = arg(starts, "badarg_starts")?;
        let starts_usize: Vec<usize> = starts_u32.into_iter().map(|s| s as usize).collect();
        let len_i: i64 = arg(walk_length, "badarg_walk_length")?;
        let cnt_i: i64 = arg(walks_per_node, "badarg_walks_per_node")?;
        if len_i <= 0 {
            return Err(Fault("invalid_walk_length").into());
        }
        if cnt_i <= 0 {
            return Err(Fault("invalid_walks_per_node").into());
        }
        let p_val = float(p, "badarg_p")?;
        let q_val = float(q, "badarg_q")?;
        let weighted: bool = arg(weighted, "badarg_weighted")?;
        let seed: u64 = arg(seed, "badarg_seed")?;
        let walk_len = usize::try_from(len_i).unwrap_or(usize::MAX);
        let walks_per = usize::try_from(cnt_i).unwrap_or(usize::MAX);
        Ok(embedding::random_walks(
            &g,
            &starts_usize,
            walk_len,
            walks_per,
            p_val,
            q_val,
            weighted,
            seed,
        )?)
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_fast_rp<'a>(
        env: Env<'a>,
        csr: Term<'a>,
        dim: Term<'a>,
        iteration_weights: Term<'a>,
        normalization_strength: Term<'a>,
        weighted: Term<'a>,
        seed: Term<'a>,
    ) -> NifResult<Binary<'a>> {
        let g = graph(csr)?;
        let dim_i: i64 = arg(dim, "badarg_dim")?;
        if dim_i <= 0 {
            return Err(Fault("invalid_dim").into());
        }
        let dim_u = usize::try_from(dim_i).unwrap_or(usize::MAX);
        let weights: Vec<f64> = arg(iteration_weights, "badarg_iteration_weights")?;
        let norm = float(normalization_strength, "badarg_normalization_strength")?;
        let weighted: bool = arg(weighted, "badarg_weighted")?;
        let seed: u64 = arg(seed, "badarg_seed")?;

        let emb = embedding::fast_rp(&g, dim_u, &weights, norm, weighted, seed)?;
        let byte_len = emb.len().checked_mul(8).ok_or(Fault::INTERNAL)?;
        let mut owned = OwnedBinary::new(byte_len);
        for (dst, &val) in owned.as_mut_slice().chunks_exact_mut(8).zip(emb.iter()) {
            dst.copy_from_slice(&finite(val).to_ne_bytes());
        }
        Ok(owned.release(env))
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_dominators<'a>(
        csr: Term<'a>,
        start: Term<'a>,
    ) -> NifResult<dominators::DominatorResult> {
        let g = graph(csr)?;
        let s_i: i64 = arg(start, "badarg_start")?;
        let s = usize::try_from(s_i).map_err(|_| Fault::OUT_OF_BOUNDS)?;
        Ok(dominators::dominators(&g, s)?)
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_blossom(csr: Term<'_>) -> NifResult<Vec<(u32, u32)>> {
        Ok(blossom::max_cardinality_matching(&graph(csr)?)?)
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn nif_tsp_2opt<'a>(
        n_vertices: Term<'a>,
        dists_bin: Term<'a>,
        initial_tour: Term<'a>,
        max_passes: Term<'a>,
    ) -> NifResult<(Vec<u32>, f64)> {
        let n_i: i64 = arg(n_vertices, "badarg_n_vertices")?;
        let n = usize::try_from(n_i).map_err(|_| Fault("invalid_matrix"))?;
        let bin = Binary::from_term(dists_bin).map_err(|_| Fault("badarg_dists"))?;
        let words = match bin.as_slice().as_chunks::<8>() {
            (w, []) => w,
            _ => return Err(Fault("badarg_dists").into()),
        };
        let mut dists = Vec::with_capacity(words.len());
        for &word in words {
            let v = f64::from_ne_bytes(word);
            if !v.is_finite() || v < 0.0 {
                return Err(Fault("invalid_matrix").into());
            }
            dists.push(v);
        }
        let tour: Vec<u32> = arg(initial_tour, "badarg_tour")?;
        let passes_i: i64 = arg(max_passes, "badarg_max_passes")?;
        if passes_i < 0 {
            return Err(Fault("invalid_max_passes").into());
        }
        let passes = usize::try_from(passes_i).unwrap_or(usize::MAX);
        let (best_tour, cost) = tsp::two_opt(n, &dists, &tour, passes)?;
        Ok((best_tour, finite(cost)))
    }

    rustler::init!("Elixir.Grafi.NIF.Rust");
}
