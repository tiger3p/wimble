use std::ops::Bound;
use std::time::Instant;
use std::{env, fs::File, io::{BufReader, Read}};
use tantivy::aggregation::agg_req::Aggregations;
use tantivy::aggregation::agg_result::{AggregationResult, BucketEntries, MetricResult};
use tantivy::aggregation::AggregationCollector;
use tantivy::collector::{Count, TopDocs};
use tantivy::query::{AllQuery, BooleanQuery, FuzzyTermQuery, Occur, PhraseQuery, Query, RangeQuery, RegexQuery, TermQuery};
use tantivy::schema::*;
use tantivy::tokenizer::{Token, TokenStream, Tokenizer};
use tantivy::{Index, Order, ReloadPolicy, Searcher, Term};

#[derive(Clone, Default)]
struct AsciiWhitespaceLower;

struct AsciiStream<'a> {
    text: &'a str,
    bytes: &'a [u8],
    offset: usize,
    token: Token,
}

impl Tokenizer for AsciiWhitespaceLower {
    type TokenStream<'a> = AsciiStream<'a>;
    fn token_stream<'a>(&'a mut self, text: &'a str) -> Self::TokenStream<'a> {
        let mut token = Token::default();
        token.position = usize::MAX;
        AsciiStream { text, bytes: text.as_bytes(), offset: 0, token }
    }
}

impl TokenStream for AsciiStream<'_> {
    fn advance(&mut self) -> bool {
        while self.offset < self.bytes.len() && matches!(self.bytes[self.offset], 9..=13 | 32) {
            self.offset += 1;
        }
        if self.offset == self.bytes.len() { return false; }
        let start = self.offset;
        while self.offset < self.bytes.len() && !matches!(self.bytes[self.offset], 9..=13 | 32) {
            self.offset += 1;
        }
        self.token.offset_from = start;
        self.token.offset_to = self.offset;
        self.token.position = self.token.position.wrapping_add(1);
        self.token.text.clear();
        self.token.text.push_str(&self.text[start..self.offset]);
        self.token.text.make_ascii_lowercase();
        true
    }
    fn token(&self) -> &Token { &self.token }
    fn token_mut(&mut self) -> &mut Token { &mut self.token }
}

struct QueryMetrics {
    total_hits: u64,
    hits: usize,
    top1_doc_id: i64,
    top1_score: f64,
    extra: u64,
    cold_us: u64,
    p50_us: f64,
    p95_us: f64,
    p99_us: f64,
    mean_us: f64,
    top10_ids: Vec<i64>,
    agg_json: Option<String>,
}

fn bench_q<F: FnMut(&mut QueryMetrics) -> tantivy::Result<()>>(warmup: usize, iters: usize, mut f: F) -> tantivy::Result<QueryMetrics> {
    let mut m = QueryMetrics {
        total_hits: 0, hits: 0, top1_doc_id: -1, top1_score: 0.0, extra: 0,
        cold_us: 0, p50_us: 0.0, p95_us: 0.0, p99_us: 0.0, mean_us: 0.0,
        top10_ids: Vec::new(), agg_json: None,
    };
    let c0 = Instant::now();
    f(&mut m)?;
    m.cold_us = c0.elapsed().as_micros() as u64;
    for _ in 0..warmup { f(&mut m)?; }
    let mut times = Vec::with_capacity(iters);
    let mut sum_ns: u128 = 0;
    for _ in 0..iters {
        let t0 = Instant::now();
        f(&mut m)?;
        let ns = t0.elapsed().as_nanos() as u64;
        times.push(ns);
        sum_ns += ns as u128;
    }
    times.sort_unstable();
    m.p50_us = times[iters / 2] as f64 / 1000.0;
    let p95_idx = ((iters as f64 * 0.95).ceil() as usize).saturating_sub(1).min(iters - 1);
    let p99_idx = ((iters as f64 * 0.99).ceil() as usize).saturating_sub(1).min(iters - 1);
    m.p95_us = times[p95_idx] as f64 / 1000.0;
    m.p99_us = times[p99_idx] as f64 / 1000.0;
    m.mean_us = (sum_ns as f64 / iters as f64) / 1000.0;
    Ok(m)
}

fn run_topk(
    s: &Searcher,
    q: &dyn Query,
    k: usize,
    exact: bool,
    fetch_source: bool,
    doc_id_f: Field,
    title_f: Field,
    body_f: Field,
    out: &mut QueryMetrics,
) -> tantivy::Result<()> {
    let (hits, total) = if exact {
        let (h, c) = s.search(q, &(TopDocs::with_limit(k).order_by_score(), Count))?;
        (h, c as u64)
    } else {
        let h = s.search(q, &TopDocs::with_limit(k).order_by_score())?;
        let n = h.len() as u64;
        (h, n)
    };
    out.total_hits = total;
    out.hits = hits.len();
    if let Some(&(score, addr)) = hits.first() {
        out.top1_score = score as f64;
        let doc: TantivyDocument = s.doc(addr)?;
        out.top1_doc_id = doc.get_first(doc_id_f).and_then(|v| v.as_u64()).map(|v| v as i64).unwrap_or(-1);
        if fetch_source {
            let mut bytes: u64 = 0;
            for &(_, a) in &hits {
                let d: TantivyDocument = s.doc(a)?;
                if let Some(t) = d.get_first(title_f).and_then(|v| v.as_str()) { bytes += t.len() as u64; }
                if let Some(b) = d.get_first(body_f).and_then(|v| v.as_str()) { bytes += b.len() as u64; }
            }
            out.extra = bytes;
        }
    }
    Ok(())
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<_> = env::args().collect();
    if args.len() < 7 {
        return Err("Usage: tantivy-p1-bench ARTICLES_BIN INDEX_DIR DOC_COUNT WORKERS RAM_MB SEARCH_ITERS".into());
    }
    let bin_path = &args[1];
    let idx_path = &args[2];
    let doc_count: usize = args[3].parse()?;
    let workers: usize = args[4].parse()?;
    let ram_mb: usize = args[5].parse()?;
    let iters: usize = args[6].parse()?;

    let mut sb = Schema::builder();
    let doc_key_f = sb.add_text_field("doc_key", STRING | STORED);
    let doc_id_f = sb.add_u64_field("doc_id", STORED | FAST);
    let text_opts = TextOptions::default().set_stored().set_indexing_options(
        TextFieldIndexing::default()
            .set_tokenizer("shared")
            .set_fieldnorms(true)
            .set_index_option(IndexRecordOption::WithFreqsAndPositions),
    );
    let title_f = sb.add_text_field("title", text_opts.clone());
    let body_f = sb.add_text_field("body", text_opts);
    let tb_f = sb.add_i64_field("text_bytes", INDEXED | FAST);
    let ua_f = sb.add_i64_field("updated_at", INDEXED | FAST);

    let start = Instant::now();
    let index = Index::create_in_dir(idx_path, sb.build())?;
    index.tokenizers().register("shared", AsciiWhitespaceLower);
    let mut writer = index.writer_with_num_threads::<TantivyDocument>(workers, ram_mb << 20)?;

    let mut input = BufReader::with_capacity(1 << 20, File::open(bin_path)?);
    let mut hdr = [0u8; 32];
    let mut payload = Vec::with_capacity(1 << 20);
    for _ in 0..doc_count {
        input.read_exact(&mut hdr)?;
        let doc_id = u64::from_le_bytes(hdr[0..8].try_into()?);
        let tb = i64::from_le_bytes(hdr[8..16].try_into()?);
        let ua = i64::from_le_bytes(hdr[16..24].try_into()?);
        let t_len = u32::from_le_bytes(hdr[24..28].try_into()?) as usize;
        let b_len = u32::from_le_bytes(hdr[28..32].try_into()?) as usize;
        payload.resize(t_len + b_len, 0);
        input.read_exact(&mut payload)?;
        let mut doc = TantivyDocument::default();
        doc.add_text(doc_key_f, &doc_id.to_string());
        doc.add_u64(doc_id_f, doc_id);
        doc.add_text(title_f, std::str::from_utf8(&payload[..t_len])?);
        doc.add_text(body_f, std::str::from_utf8(&payload[t_len..])?);
        doc.add_i64(tb_f, tb);
        doc.add_i64(ua_f, ua);
        writer.add_document(doc)?;
    }
    let feed_ms = start.elapsed().as_millis();
    writer.commit()?;
    let commit_ms = start.elapsed().as_millis();
    writer.wait_merging_threads()?;
    let drained_ms = start.elapsed().as_millis();

    let reader = index.reader_builder().reload_policy(ReloadPolicy::Manual).try_into()?;
    let searcher = reader.searcher();
    let segs_initial = searcher.segment_readers().len();

    if iters == 0 {
        println!(r#"{{"engine":"tantivy_0270","workers":{},"ram_mb":{},"feed_ms":{},"commit_ms":{},"drained_ms":{},"segs_initial":{}}}"#,
            workers, ram_mb, feed_ms, commit_ms, drained_ms, segs_initial);
        return Ok(());
    }

    let tq = |t: &str| -> Box<dyn Query> {
        Box::new(TermQuery::new(Term::from_field_text(body_f, t), IndexRecordOption::WithFreqs))
    };
    let pq = |terms: &[&str], slop: u32| -> Box<dyn Query> {
        let mut p = PhraseQuery::new(terms.iter().map(|t| Term::from_field_text(body_f, t)).collect());
        p.set_slop(slop);
        Box::new(p)
    };

    let warmup = 15;
    let mut out = format!(
        r#"{{"engine":"tantivy_0270","workers":{},"ram_mb":{},"feed_ms":{},"commit_ms":{},"drained_ms":{},"segs_initial":{},"segs_final":{},"queries":{{"#,
        workers, ram_mb, feed_ms, commit_ms, drained_ms, segs_initial, segs_initial
    );
    let mut first = true;
    let mut emit = |name: &str, m: QueryMetrics| {
        if !first { out.push(','); }
        first = false;
        out.push_str(&format!(
            r#""{}":{{"total_hits":{},"hits":{},"top1_doc_id":{},"top1_score":{:.6},"extra":{},"cold_us":{},"p50_us":{:.1},"p95_us":{:.1},"p99_us":{:.1},"mean_us":{:.1}"#,
            name, m.total_hits, m.hits, m.top1_doc_id, m.top1_score, m.extra, m.cold_us, m.p50_us, m.p95_us, m.p99_us, m.mean_us
        ));
        if !m.top10_ids.is_empty() {
            out.push_str(&format!(r#","top10_ids":{:?}"#, m.top10_ids));
        }
        if let Some(aj) = m.agg_json {
            out.push_str(&format!(r#","agg":{}"#, aj));
        }
        out.push('}');
    };

    // 1-9: Terms + WAND + Top-K
    for (name, term, k, exact) in [
        ("term_low_quantum", "quantum", 10usize, true),
        ("term_low_anarchism", "anarchism", 10, true),
        ("term_low_cryptography", "cryptography", 10, true),
        ("term_med_science", "science", 10, true),
        ("term_med_university", "university", 10, true),
        ("term_high_history_exact", "history", 10, true),
        ("term_high_history_wand", "history", 10, false),
        ("term_high_history_top100", "history", 100, false),
        ("term_high_history_top1000", "history", 1000, false),
    ] {
        let q = tq(term);
        emit(name, bench_q(warmup, iters, |m| run_topk(&searcher, q.as_ref(), k, exact, false, doc_id_f, title_f, body_f, m))?);
    }

    // 10-16: Boolean AND / OR / NOT
    {
        let q_us = BooleanQuery::new(vec![(Occur::Must, tq("united")), (Occur::Must, tq("states"))]);
        emit("and_united_states", bench_q(warmup, iters, |m| run_topk(&searcher, &q_us, 10, true, false, doc_id_f, title_f, body_f, m))?);

        let q_wwc = BooleanQuery::new(vec![(Occur::Must, tq("world")), (Occur::Must, tq("war")), (Occur::Must, tq("century"))]);
        emit("and_world_war_century", bench_q(warmup, iters, |m| run_topk(&searcher, &q_wwc, 10, true, false, doc_id_f, title_f, body_f, m))?);

        let q_4 = BooleanQuery::new(vec![(Occur::Must, tq("united")), (Occur::Must, tq("states")), (Occur::Must, tq("military")), (Occur::Must, tq("history"))]);
        emit("and_us_mil_hist", bench_q(warmup, iters, |m| run_topk(&searcher, &q_4, 10, true, false, doc_id_f, title_f, body_f, m))?);

        let q_or2 = BooleanQuery::new(vec![(Occur::Should, tq("quantum")), (Occur::Should, tq("physics"))]);
        emit("or_quantum_physics_exact", bench_q(warmup, iters, |m| run_topk(&searcher, &q_or2, 10, true, false, doc_id_f, title_f, body_f, m))?);

        let q_or4 = BooleanQuery::new(vec![(Occur::Should, tq("science")), (Occur::Should, tq("history")), (Occur::Should, tq("philosophy")), (Occur::Should, tq("economy"))]);
        emit("or_4term_exact", bench_q(warmup, iters, |m| run_topk(&searcher, &q_or4, 10, true, false, doc_id_f, title_f, body_f, m))?);
        emit("or_4term_wand", bench_q(warmup, iters, |m| run_topk(&searcher, &q_or4, 10, false, false, doc_id_f, title_f, body_f, m))?);

        let q_not = BooleanQuery::new(vec![(Occur::Must, tq("united")), (Occur::Must, tq("states")), (Occur::MustNot, tq("football"))]);
        emit("and_not_us_football", bench_q(warmup, iters, |m| run_topk(&searcher, &q_not, 10, true, false, doc_id_f, title_f, body_f, m))?);
    }

    // 17-20: Phrase
    for (name, terms, slop) in [
        ("phrase0_united_states", vec!["united", "states"], 0u32),
        ("phrase0_world_war", vec!["world", "war"], 0),
        ("phrase0_history_of", vec!["history", "of"], 0),
        ("phrase2_united_states", vec!["united", "states"], 2),
    ] {
        let q = pq(&terms, slop);
        emit(name, bench_q(warmup, iters, |m| run_topk(&searcher, q.as_ref(), 10, true, false, doc_id_f, title_f, body_f, m))?);
    }

    // 21-22: Prefix (RegexQuery "scien.*") & Fuzzy
    {
        let q_pre = RegexQuery::from_pattern("scien.*", body_f)?;
        emit("prefix_scien", bench_q(warmup, iters, |m| run_topk(&searcher, &q_pre, 10, true, false, doc_id_f, title_f, body_f, m))?);

        let q_fuz = FuzzyTermQuery::new(Term::from_field_text(body_f, "histry"), 1, false);
        emit("fuzzy1_histry", bench_q(warmup, iters, |m| run_topk(&searcher, &q_fuz, 10, true, false, doc_id_f, title_f, body_f, m))?);
    }

    // 23-25: Range+Term, Sort desc, Stored fetch
    {
        let q_rng = BooleanQuery::new(vec![
            (Occur::Must, tq("history")),
            (Occur::Must, Box::new(RangeQuery::new(Bound::Included(Term::from_field_i64(tb_f, 20000)), Bound::Unbounded))),
        ]);
        emit("range_and_term", bench_q(warmup, iters, |m| run_topk(&searcher, &q_rng, 10, true, false, doc_id_f, title_f, body_f, m))?);

        let q_hist = tq("history");
        emit("sort_tb_desc", bench_q(warmup, iters, |m| {
            let (hits, total) = searcher.search(q_hist.as_ref(), &(TopDocs::with_limit(10).order_by_fast_field::<i64>("text_bytes", Order::Desc), Count))?;
            m.total_hits = total as u64;
            m.hits = hits.len();
            m.top10_ids.clear();
            for &(_, addr) in &hits {
                let d: TantivyDocument = searcher.doc(addr)?;
                let id = d.get_first(doc_id_f).and_then(|v| v.as_u64()).map(|v| v as i64).unwrap_or(-1);
                m.top10_ids.push(id);
            }
            if let Some(&id) = m.top10_ids.first() { m.top1_doc_id = id; }
            Ok(())
        })?);

        emit("fetch_top10_source", bench_q(warmup, iters, |m| run_topk(&searcher, q_hist.as_ref(), 10, true, true, doc_id_f, title_f, body_f, m))?);

        // 26-27: Aggregations (stats & histogram)
        let stats_req: Aggregations = serde_json::from_str(r#"{"tb_stats":{"stats":{"field":"text_bytes"}}}"#)?;
        emit("agg_stats_history", bench_q(warmup, iters, |m| {
            let agg_res = searcher.search(q_hist.as_ref(), &AggregationCollector::from_aggs(stats_req.clone(), Default::default()))?;
            if let Some(AggregationResult::MetricResult(MetricResult::Stats(st))) = agg_res.0.get("tb_stats") {
                m.total_hits = st.count;
                m.agg_json = Some(format!(r#"{{"count":{},"sum":{:.0},"min":{:.0},"max":{:.0}}}"#, st.count, st.sum, st.min.unwrap_or(0.0), st.max.unwrap_or(0.0)));
            }
            Ok(())
        })?);

        let hist_req: Aggregations = serde_json::from_str(r#"{"tb_hist":{"histogram":{"field":"text_bytes","interval":10000.0,"min_doc_count":1}}}"#)?;
        emit("agg_hist_history", bench_q(warmup, iters, |m| {
            let agg_res = searcher.search(q_hist.as_ref(), &AggregationCollector::from_aggs(hist_req.clone(), Default::default()))?;
            if let Some(AggregationResult::BucketResult(tantivy::aggregation::agg_result::BucketResult::Histogram { buckets })) = agg_res.0.get("tb_hist") {
                let (cnt, bkts) = match buckets {
                    BucketEntries::Vec(v) => (v.iter().map(|b| b.doc_count).sum::<u64>(), v.len()),
                    BucketEntries::HashMap(hm) => (hm.values().map(|b| b.doc_count).sum::<u64>(), hm.len()),
                };
                m.total_hits = cnt;
                m.agg_json = Some(format!(r#"{{"count":{},"buckets":{}}}"#, cnt, bkts));
            }
            Ok(())
        })?);
    }

    // Phase C: Live Delete 1000 + Add 500 + Commit + Reload + Count
    let mut0 = Instant::now();
    let mut w2 = index.writer_with_num_threads::<TantivyDocument>(1, ram_mb << 20)?;
    for d in 0..1000u64 {
        w2.delete_term(Term::from_field_text(doc_key_f, &d.to_string()));
    }
    for d in 0..500u64 {
        let mut doc = TantivyDocument::default();
        doc.add_text(doc_key_f, &(200000 + d).to_string());
        doc.add_u64(doc_id_f, 200000 + d);
        doc.add_text(title_f, &format!("updated title {}", d));
        doc.add_text(body_f, &format!("updated history science quantum article {}", d));
        doc.add_i64(tb_f, 5000 + d as i64);
        doc.add_i64(ua_f, 1700000000);
        w2.add_document(doc)?;
    }
    w2.commit()?;
    reader.reload()?;
    let after_docs = reader.searcher().search(&AllQuery, &Count)?;
    let mut_ms = mut0.elapsed().as_millis();

    out.push_str(&format!(r#"}},"dynamic_update":{{"elapsed_ms":{},"docs_after":{}}}}}"#, mut_ms, after_docs));
    println!("{}", out);
    Ok(())
}
