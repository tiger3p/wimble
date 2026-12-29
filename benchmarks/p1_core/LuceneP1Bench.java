import java.io.*;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.nio.file.Path;
import java.util.*;
import org.apache.lucene.analysis.*;
import org.apache.lucene.analysis.tokenattributes.CharTermAttribute;
import org.apache.lucene.analysis.util.CharTokenizer;
import org.apache.lucene.document.*;
import org.apache.lucene.index.*;
import org.apache.lucene.search.*;
import org.apache.lucene.store.*;
import org.apache.lucene.util.BytesRef;

/**
 * P1-2 / P1-3 Pure Apache Lucene 10.5.2 Embedded Core Benchmark.
 * Matches Wimble and Tantivy on 127,284 real Wikipedia articles with identical ASCII whitespace+lowercase analyzer.
 */
public final class LuceneP1Bench {
    static final class AsciiWhitespaceLowerAnalyzer extends Analyzer {
        @Override
        protected TokenStreamComponents createComponents(String fieldName) {
            Tokenizer tok = new CharTokenizer() {
                @Override
                protected boolean isTokenChar(int c) {
                    return !(c == ' ' || (c >= 9 && c <= 13));
                }
            };
            TokenFilter lower = new TokenFilter(tok) {
                private final CharTermAttribute termAtt = addAttribute(CharTermAttribute.class);
                @Override
                public boolean incrementToken() throws IOException {
                    if (!input.incrementToken()) return false;
                    char[] buf = termAtt.buffer();
                    int len = termAtt.length();
                    for (int i = 0; i < len; i++) {
                        char ch = buf[i];
                        if (ch >= 'A' && ch <= 'Z') buf[i] = (char) (ch + 32);
                    }
                    return true;
                }
            };
            return new TokenStreamComponents(tok, lower);
        }
    }

    static final class RawDoc {
        final long docId;
        final long textBytes;
        final long updatedAt;
        final String title;
        final String body;
        RawDoc(long docId, long textBytes, long updatedAt, String title, String body) {
            this.docId = docId; this.textBytes = textBytes; this.updatedAt = updatedAt;
            this.title = title; this.body = body;
        }
    }

    private static void readFully(InputStream in, byte[] dst, int len) throws IOException {
        int off = 0;
        while (off < len) {
            int n = in.read(dst, off, len - off);
            if (n < 0) throw new EOFException("EOF");
            off += n;
        }
    }

    private static Document toLuceneDoc(RawDoc d, FieldType textType) {
        Document doc = new Document();
        doc.add(new StringField("doc_key", Long.toString(d.docId), Field.Store.YES));
        doc.add(new NumericDocValuesField("doc_id", d.docId));
        doc.add(new StoredField("doc_id", d.docId));
        doc.add(new Field("title", d.title, textType));
        doc.add(new Field("body", d.body, textType));
        doc.add(new LongPoint("text_bytes", d.textBytes));
        doc.add(new NumericDocValuesField("text_bytes", d.textBytes));
        doc.add(new LongPoint("updated_at", d.updatedAt));
        doc.add(new NumericDocValuesField("updated_at", d.updatedAt));
        return doc;
    }

    private static Query termQ(String f, String t) { return new TermQuery(new Term(f, t)); }

    private static Query boolAnd(String f, String... terms) {
        BooleanQuery.Builder b = new BooleanQuery.Builder();
        for (String t : terms) b.add(termQ(f, t), BooleanClause.Occur.MUST);
        return b.build();
    }

    private static Query boolOr(String f, String... terms) {
        BooleanQuery.Builder b = new BooleanQuery.Builder();
        for (String t : terms) b.add(termQ(f, t), BooleanClause.Occur.SHOULD);
        return b.build();
    }

    private static Query boolAndNot(String f, String[] musts, String notTerm) {
        BooleanQuery.Builder b = new BooleanQuery.Builder();
        for (String t : musts) b.add(termQ(f, t), BooleanClause.Occur.MUST);
        b.add(termQ(f, notTerm), BooleanClause.Occur.MUST_NOT);
        return b.build();
    }

    private static Query phraseQ(String f, int slop, String... terms) {
        PhraseQuery.Builder b = new PhraseQuery.Builder();
        b.setSlop(slop);
        for (String t : terms) b.add(new Term(f, t));
        return b.build();
    }

    static final class QueryResult {
        long totalHits;
        int hitCount;
        long top1DocId = -1;
        double top1Score = 0;
        long extraMetric = 0;
        long coldUs = 0;
        double p50Us, p95Us, p99Us, meanUs;
        long[] extraTop10 = null;
        String extraJson = null;
    }

    @FunctionalInterface
    interface QueryRunner {
        void run(IndexSearcher s, DirectoryReader r, QueryResult out) throws IOException;
    }

    private static QueryResult benchQuery(IndexSearcher s, DirectoryReader r, int warmup, int iters, QueryRunner fn) throws IOException {
        QueryResult res = new QueryResult();
        // Cold pass (first execution)
        long c0 = System.nanoTime();
        fn.run(s, r, res);
        res.coldUs = (System.nanoTime() - c0) / 1000L;
        for (int i = 0; i < warmup; i++) fn.run(s, r, res);
        long[] times = new long[iters];
        for (int i = 0; i < iters; i++) {
            long t0 = System.nanoTime();
            fn.run(s, r, res);
            times[i] = System.nanoTime() - t0;
        }
        Arrays.sort(times);
        res.p50Us = times[iters / 2] / 1000.0;
        res.p95Us = times[Math.min(iters - 1, (int) Math.ceil(iters * 0.95) - 1)] / 1000.0;
        res.p99Us = times[Math.min(iters - 1, (int) Math.ceil(iters * 0.99) - 1)] / 1000.0;
        double sum = 0;
        for (long t : times) sum += t;
        res.meanUs = (sum / iters) / 1000.0;
        return res;
    }

    private static void runTopK(IndexSearcher s, Query q, int k, int totalHitsThreshold, boolean fetchSource, QueryResult out) throws IOException {
        TopScoreDocCollectorManager mgr = new TopScoreDocCollectorManager(k, totalHitsThreshold);
        TopDocs td = s.search(q, mgr);
        out.totalHits = td.totalHits.value();
        out.hitCount = td.scoreDocs.length;
        if (td.scoreDocs.length > 0) {
            out.top1Score = td.scoreDocs[0].score;
            StoredFields sf = s.storedFields();
            out.top1DocId = sf.document(td.scoreDocs[0].doc, Set.of("doc_id")).getField("doc_id").numericValue().longValue();
            if (fetchSource) {
                long fetchedBytes = 0;
                for (ScoreDoc sd : td.scoreDocs) {
                    Document d = sf.document(sd.doc, Set.of("title", "body"));
                    fetchedBytes += d.get("title").getBytes(StandardCharsets.UTF_8).length;
                    fetchedBytes += d.get("body").getBytes(StandardCharsets.UTF_8).length;
                }
                out.extraMetric = fetchedBytes;
            }
        }
    }

    private static void runSortDesc(IndexSearcher s, Query q, int k, QueryResult out) throws IOException {
        Sort sort = new Sort(new SortField("text_bytes", SortField.Type.LONG, true), new SortField("doc_id", SortField.Type.LONG, false));
        TopFieldCollectorManager mgr = new TopFieldCollectorManager(sort, k, Integer.MAX_VALUE);
        TopFieldDocs td = s.search(q, mgr);
        out.totalHits = td.totalHits.value();
        out.hitCount = td.scoreDocs.length;
        StoredFields sf = s.storedFields();
        long[] ids = new long[td.scoreDocs.length];
        for (int i = 0; i < td.scoreDocs.length; i++) {
            ids[i] = sf.document(td.scoreDocs[i].doc, Set.of("doc_id")).getField("doc_id").numericValue().longValue();
        }
        out.extraTop10 = ids;
        if (ids.length > 0) out.top1DocId = ids[0];
    }

    private static void runAggStatsAndHist(IndexSearcher s, Query q, boolean hist, QueryResult out) throws IOException {
        final long[] count = {0};
        final long[] sum = {0};
        final long[] min = {Long.MAX_VALUE};
        final long[] max = {Long.MIN_VALUE};
        final HashMap<Long, Long> buckets = hist ? new HashMap<>() : null;
        s.search(q, new SimpleCollector() {
            private NumericDocValues ndv;
            @Override protected void doSetNextReader(LeafReaderContext ctx) throws IOException {
                ndv = DocValues.getNumeric(ctx.reader(), "text_bytes");
            }
            @Override public void collect(int doc) throws IOException {
                if (ndv.advanceExact(doc)) {
                    long v = ndv.longValue();
                    count[0]++; sum[0] += v;
                    if (v < min[0]) min[0] = v;
                    if (v > max[0]) max[0] = v;
                    if (buckets != null) {
                        long bk = (v / 10000L) * 10000L;
                        buckets.merge(bk, 1L, Long::sum);
                    }
                }
            }
            @Override public ScoreMode scoreMode() { return ScoreMode.COMPLETE_NO_SCORES; }
        });
        out.totalHits = count[0];
        out.extraMetric = sum[0];
        if (hist) {
            out.extraJson = String.format("{\"count\":%d,\"buckets\":%d,\"sum\":%d}", count[0], buckets.size(), sum[0]);
        } else {
            out.extraJson = String.format("{\"count\":%d,\"sum\":%d,\"min\":%d,\"max\":%d}", count[0], sum[0], min[0], max[0]);
        }
    }

    public static void main(String[] args) throws Exception {
        if (args.length < 6) {
            System.err.println("Usage: LuceneP1Bench ARTICLES_BIN INDEX_DIR DOC_COUNT WORKERS RAM_MB SEARCH_ITERS [FORCE_MERGE=0]");
            System.exit(2);
        }
        String binPath = args[0];
        Path indexPath = Path.of(args[1]);
        int docCount = Integer.parseInt(args[2]);
        int workers = Integer.parseInt(args[3]);
        double ramMb = Double.parseDouble(args[4]);
        int iters = Integer.parseInt(args[5]);
        boolean forceMerge = args.length >= 7 && "1".equals(args[6]);

        FieldType textType = new FieldType();
        textType.setStored(true);
        textType.setTokenized(true);
        textType.setOmitNorms(false);
        textType.setIndexOptions(IndexOptions.DOCS_AND_FREQS_AND_POSITIONS);
        textType.freeze();

        long startNs = System.nanoTime();
        long feedMs, commitMs, drainedMs, forceMergeMs = 0;
        int segsInitial, segsFinal;

        try (Analyzer analyzer = new AsciiWhitespaceLowerAnalyzer();
             FSDirectory dir = new MMapDirectory(indexPath)) {
            IndexWriterConfig cfg = new IndexWriterConfig(analyzer);
            cfg.setOpenMode(IndexWriterConfig.OpenMode.CREATE);
            cfg.setRAMBufferSizeMB(ramMb);
            cfg.setMergeScheduler(new ConcurrentMergeScheduler());
            try (IndexWriter writer = new IndexWriter(dir, cfg)) {
                if (workers <= 1) {
                    byte[] hdr = new byte[32];
                    ByteBuffer hbuf = ByteBuffer.wrap(hdr).order(ByteOrder.LITTLE_ENDIAN);
                    byte[] payload = new byte[1 << 20];
                    try (BufferedInputStream in = new BufferedInputStream(new FileInputStream(binPath), 1 << 20)) {
                        for (int i = 0; i < docCount; i++) {
                            readFully(in, hdr, 32);
                            long docId = hbuf.getLong(0);
                            long tb = hbuf.getLong(8);
                            long ua = hbuf.getLong(16);
                            int tLen = hbuf.getInt(24);
                            int bLen = hbuf.getInt(28);
                            int tot = tLen + bLen;
                            if (payload.length < tot) payload = new byte[Math.max(tot, payload.length * 2)];
                            readFully(in, payload, tot);
                            RawDoc rd = new RawDoc(docId, tb, ua,
                                new String(payload, 0, tLen, StandardCharsets.UTF_8),
                                new String(payload, tLen, bLen, StandardCharsets.UTF_8));
                            writer.addDocument(toLuceneDoc(rd, textType));
                        }
                    }
                } else {
                    // Streaming bounded queue parallel ingest (matches streaming chunked parallelism, no full-corpus RAM preload)
                    final java.util.concurrent.ArrayBlockingQueue<RawDoc> q = new java.util.concurrent.ArrayBlockingQueue<>(1024);
                    final RawDoc POISON = new RawDoc(-1, 0, 0, "", "");
                    final java.util.concurrent.atomic.AtomicReference<Throwable> err = new java.util.concurrent.atomic.AtomicReference<>();
                    Thread[] threads = new Thread[workers];
                    for (int w = 0; w < workers; w++) {
                        threads[w] = new Thread(() -> {
                            try {
                                while (true) {
                                    RawDoc rd = q.take();
                                    if (rd == POISON) break;
                                    writer.addDocument(toLuceneDoc(rd, textType));
                                }
                            } catch (Throwable t) { err.compareAndSet(null, t); }
                        });
                        threads[w].start();
                    }
                    byte[] hdr = new byte[32];
                    ByteBuffer hbuf = ByteBuffer.wrap(hdr).order(ByteOrder.LITTLE_ENDIAN);
                    byte[] payload = new byte[1 << 20];
                    try (BufferedInputStream in = new BufferedInputStream(new FileInputStream(binPath), 1 << 20)) {
                        for (int i = 0; i < docCount; i++) {
                            readFully(in, hdr, 32);
                            long docId = hbuf.getLong(0);
                            long tb = hbuf.getLong(8);
                            long ua = hbuf.getLong(16);
                            int tLen = hbuf.getInt(24);
                            int bLen = hbuf.getInt(28);
                            int tot = tLen + bLen;
                            if (payload.length < tot) payload = new byte[Math.max(tot, payload.length * 2)];
                            readFully(in, payload, tot);
                            q.put(new RawDoc(docId, tb, ua,
                                new String(payload, 0, tLen, StandardCharsets.UTF_8),
                                new String(payload, tLen, bLen, StandardCharsets.UTF_8)));
                        }
                    }
                    for (int w = 0; w < workers; w++) q.put(POISON);
                    for (Thread th : threads) th.join();
                    if (err.get() != null) throw new RuntimeException(err.get());
                }
                feedMs = (System.nanoTime() - startNs) / 1_000_000L;
                writer.commit();
                commitMs = (System.nanoTime() - startNs) / 1_000_000L;
                if (writer.getConfig().getMergeScheduler() instanceof ConcurrentMergeScheduler cms) cms.sync();
                writer.commit();
                drainedMs = (System.nanoTime() - startNs) / 1_000_000L;
                try (DirectoryReader r0 = DirectoryReader.open(dir)) { segsInitial = r0.leaves().size(); }

                // Optional force-merge to 1 segment for single-segment vs multi-segment P1-3 comparison
                if (forceMerge) {
                    long fm0 = System.nanoTime();
                    writer.forceMerge(1);
                    writer.commit();
                    forceMergeMs = (System.nanoTime() - fm0) / 1_000_000L;
                }
            }

            if (iters > 0) {
                try (DirectoryReader reader = DirectoryReader.open(dir)) {
                    segsFinal = reader.leaves().size();
                    IndexSearcher searcher = new IndexSearcher(reader);
                    // Disable Lucene cross-query LRU query cache so every query executes cleanly!
                    searcher.setQueryCache(null);
                    int warmup = 15;
                    LinkedHashMap<String, QueryRunner> suite = new LinkedHashMap<>();
                    suite.put("term_low_quantum", (s, r, o) -> runTopK(s, termQ("body", "quantum"), 10, Integer.MAX_VALUE, false, o));
                    suite.put("term_low_anarchism", (s, r, o) -> runTopK(s, termQ("body", "anarchism"), 10, Integer.MAX_VALUE, false, o));
                    suite.put("term_low_cryptography", (s, r, o) -> runTopK(s, termQ("body", "cryptography"), 10, Integer.MAX_VALUE, false, o));
                    suite.put("term_med_science", (s, r, o) -> runTopK(s, termQ("body", "science"), 10, Integer.MAX_VALUE, false, o));
                    suite.put("term_med_university", (s, r, o) -> runTopK(s, termQ("body", "university"), 10, Integer.MAX_VALUE, false, o));
                    suite.put("term_high_history_exact", (s, r, o) -> runTopK(s, termQ("body", "history"), 10, Integer.MAX_VALUE, false, o));
                    suite.put("term_high_history_wand", (s, r, o) -> runTopK(s, termQ("body", "history"), 10, 10, false, o));
                    suite.put("term_high_history_top100", (s, r, o) -> runTopK(s, termQ("body", "history"), 100, 100, false, o));
                    suite.put("term_high_history_top1000", (s, r, o) -> runTopK(s, termQ("body", "history"), 1000, 1000, false, o));
                    suite.put("and_united_states", (s, r, o) -> runTopK(s, boolAnd("body", "united", "states"), 10, Integer.MAX_VALUE, false, o));
                    suite.put("and_world_war_century", (s, r, o) -> runTopK(s, boolAnd("body", "world", "war", "century"), 10, Integer.MAX_VALUE, false, o));
                    suite.put("and_us_mil_hist", (s, r, o) -> runTopK(s, boolAnd("body", "united", "states", "military", "history"), 10, Integer.MAX_VALUE, false, o));
                    suite.put("or_quantum_physics_exact", (s, r, o) -> runTopK(s, boolOr("body", "quantum", "physics"), 10, Integer.MAX_VALUE, false, o));
                    suite.put("or_4term_exact", (s, r, o) -> runTopK(s, boolOr("body", "science", "history", "philosophy", "economy"), 10, Integer.MAX_VALUE, false, o));
                    suite.put("or_4term_wand", (s, r, o) -> runTopK(s, boolOr("body", "science", "history", "philosophy", "economy"), 10, 10, false, o));
                    suite.put("and_not_us_football", (s, r, o) -> runTopK(s, boolAndNot("body", new String[]{"united", "states"}, "football"), 10, Integer.MAX_VALUE, false, o));
                    suite.put("phrase0_united_states", (s, r, o) -> runTopK(s, phraseQ("body", 0, "united", "states"), 10, Integer.MAX_VALUE, false, o));
                    suite.put("phrase0_world_war", (s, r, o) -> runTopK(s, phraseQ("body", 0, "world", "war"), 10, Integer.MAX_VALUE, false, o));
                    suite.put("phrase0_history_of", (s, r, o) -> runTopK(s, phraseQ("body", 0, "history", "of"), 10, Integer.MAX_VALUE, false, o));
                    suite.put("phrase2_united_states", (s, r, o) -> runTopK(s, phraseQ("body", 2, "united", "states"), 10, Integer.MAX_VALUE, false, o));
                    suite.put("prefix_scien", (s, r, o) -> runTopK(s, new PrefixQuery(new Term("body", "scien")), 10, Integer.MAX_VALUE, false, o));
                    suite.put("fuzzy1_histry", (s, r, o) -> runTopK(s, new FuzzyQuery(new Term("body", "histry"), 1, 0, 1024, false), 10, Integer.MAX_VALUE, false, o));
                    Query rangeHist = new BooleanQuery.Builder()
                        .add(termQ("body", "history"), BooleanClause.Occur.MUST)
                        .add(LongPoint.newRangeQuery("text_bytes", 20000L, Long.MAX_VALUE), BooleanClause.Occur.FILTER)
                        .build();
                    suite.put("range_and_term", (s, r, o) -> runTopK(s, rangeHist, 10, Integer.MAX_VALUE, false, o));
                    suite.put("sort_tb_desc", (s, r, o) -> runSortDesc(s, termQ("body", "history"), 10, o));
                    suite.put("fetch_top10_source", (s, r, o) -> runTopK(s, termQ("body", "history"), 10, Integer.MAX_VALUE, true, o));
                    suite.put("agg_stats_history", (s, r, o) -> runAggStatsAndHist(s, termQ("body", "history"), false, o));
                    suite.put("agg_hist_history", (s, r, o) -> runAggStatsAndHist(s, termQ("body", "history"), true, o));

                    StringBuilder sb = new StringBuilder();
                    sb.append(String.format("{\"engine\":\"lucene_1052\",\"workers\":%d,\"ram_mb\":%.0f,\"force_merge\":%s,\"feed_ms\":%d,\"commit_ms\":%d,\"drained_ms\":%d,\"force_merge_ms\":%d,\"segs_initial\":%d,\"segs_final\":%d,\"queries\":{",
                        workers, ramMb, forceMerge ? "true" : "false", feedMs, commitMs, drainedMs, forceMergeMs, segsInitial, segsFinal));
                    boolean first = true;
                    for (var entry : suite.entrySet()) {
                        QueryResult qr = benchQuery(searcher, reader, warmup, iters, entry.getValue());
                        if (!first) sb.append(",");
                        first = false;
                        sb.append(String.format("\"%s\":{\"total_hits\":%d,\"hits\":%d,\"top1_doc_id\":%d,\"top1_score\":%.6f,\"extra\":%d,\"cold_us\":%d,\"p50_us\":%.1f,\"p95_us\":%.1f,\"p99_us\":%.1f,\"mean_us\":%.1f",
                            entry.getKey(), qr.totalHits, qr.hitCount, qr.top1DocId, qr.top1Score, qr.extraMetric, qr.coldUs, qr.p50Us, qr.p95Us, qr.p99Us, qr.meanUs));
                        if (qr.extraTop10 != null) {
                            sb.append(",\"top10_ids\":").append(Arrays.toString(qr.extraTop10));
                        }
                        if (qr.extraJson != null) {
                            sb.append(",\"agg\":").append(qr.extraJson);
                        }
                        sb.append("}");
                    }
                    // Phase C: Live Delete 1000 + Add 500 + Commit + Reopen + Search
                    long mut0 = System.nanoTime();
                    int afterMutDocs;
                    try (IndexWriter w2 = new IndexWriter(dir, new IndexWriterConfig(analyzer).setOpenMode(IndexWriterConfig.OpenMode.APPEND).setRAMBufferSizeMB(ramMb))) {
                        for (int d = 0; d < 1000; d++) w2.deleteDocuments(new Term("doc_key", Integer.toString(d)));
                        for (int d = 0; d < 500; d++) {
                            w2.addDocument(toLuceneDoc(new RawDoc(200000 + d, 5000 + d, 1700000000L, "updated title " + d, "updated history science quantum article " + d), textType));
                        }
                        w2.commit();
                        try (DirectoryReader r2 = DirectoryReader.openIfChanged(reader)) {
                            DirectoryReader active = r2 != null ? r2 : reader;
                            IndexSearcher s2 = new IndexSearcher(active);
                            s2.setQueryCache(null);
                            afterMutDocs = s2.count(new MatchAllDocsQuery());
                        }
                    }
                    long mutMs = (System.nanoTime() - mut0) / 1_000_000L;
                    sb.append(String.format("},\"dynamic_update\":{\"elapsed_ms\":%d,\"docs_after\":%d}}", mutMs, afterMutDocs));
                    System.out.println(sb.toString());
                }
            } else {
                System.out.printf("{\"engine\":\"lucene_1052\",\"workers\":%d,\"ram_mb\":%.0f,\"feed_ms\":%d,\"commit_ms\":%d,\"drained_ms\":%d,\"segs_initial\":%d}%n",
                    workers, ramMb, feedMs, commitMs, drainedMs, segsInitial);
            }
        }
    }
}
