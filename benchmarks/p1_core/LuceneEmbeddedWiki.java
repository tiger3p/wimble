import java.io.*;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.nio.file.Path;
import org.apache.lucene.analysis.Analyzer;
import org.apache.lucene.analysis.TokenFilter;
import org.apache.lucene.analysis.TokenStream;
import org.apache.lucene.analysis.Tokenizer;
import org.apache.lucene.analysis.tokenattributes.CharTermAttribute;
import org.apache.lucene.analysis.util.CharTokenizer;
import org.apache.lucene.document.Document;
import org.apache.lucene.document.Field;
import org.apache.lucene.document.FieldType;
import org.apache.lucene.index.*;
import org.apache.lucene.search.*;
import org.apache.lucene.store.FSDirectory;
import org.apache.lucene.store.MMapDirectory;

/**
 * Pure Apache Lucene 10.5.2 direct embedded benchmark matching tools/performance/embedded-wiki
 * (ASCII whitespace [\x09-\x0d ] + ASCII A-Z lowercase, stored=true, freqs+positions+norms, 64 MiB RAM buffer).
 */
public final class LuceneEmbeddedWiki {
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

    private static void readFully(InputStream in, byte[] dst, int len) throws IOException {
        int off = 0;
        while (off < len) {
            int n = in.read(dst, off, len - off);
            if (n < 0) throw new EOFException("Unexpected EOF");
            off += n;
        }
    }

    public static void main(String[] args) throws Exception {
        if (args.length < 3) {
            System.err.println("Usage: LuceneEmbeddedWiki FIXTURE INDEX_DIR DOC_COUNT [RAM_MB=64] [SYNC_MERGE=0]");
            System.exit(2);
        }
        String fixturePath = args[0];
        Path indexPath = Path.of(args[1]);
        int docCount = Integer.parseInt(args[2]);
        double ramMb = args.length >= 4 ? Double.parseDouble(args[3]) : 64.0;
        boolean syncMerge = args.length >= 5 && "1".equals(args[4]);

        FieldType textType = new FieldType();
        textType.setStored(true);
        textType.setTokenized(true);
        textType.setOmitNorms(false);
        textType.setIndexOptions(IndexOptions.DOCS_AND_FREQS_AND_POSITIONS);
        textType.freeze();

        byte[] header = new byte[8];
        byte[] payload = new byte[1 << 20];
        ByteBuffer hbuf = ByteBuffer.wrap(header).order(ByteOrder.LITTLE_ENDIAN);

        long start = System.nanoTime();
        try (Analyzer analyzer = new AsciiWhitespaceLowerAnalyzer();
             FSDirectory dir = new MMapDirectory(indexPath);
             BufferedInputStream in = new BufferedInputStream(new FileInputStream(fixturePath), 1 << 20)) {
            IndexWriterConfig cfg = new IndexWriterConfig(analyzer);
            cfg.setOpenMode(IndexWriterConfig.OpenMode.CREATE);
            cfg.setRAMBufferSizeMB(ramMb);
            if (syncMerge) {
                cfg.setMergeScheduler(new SerialMergeScheduler());
            } else {
                cfg.setMergeScheduler(new ConcurrentMergeScheduler());
            }
            try (IndexWriter writer = new IndexWriter(dir, cfg)) {
                for (int i = 0; i < docCount; i++) {
                    readFully(in, header, 8);
                    int titleLen = hbuf.getInt(0);
                    int bodyLen = hbuf.getInt(4);
                    int total = titleLen + bodyLen;
                    if (payload.length < total) payload = new byte[Math.max(total, payload.length * 2)];
                    readFully(in, payload, total);
                    String title = new String(payload, 0, titleLen, StandardCharsets.UTF_8);
                    String body = new String(payload, titleLen, bodyLen, StandardCharsets.UTF_8);
                    Document doc = new Document();
                    doc.add(new Field("title", title, textType));
                    doc.add(new Field("body", body, textType));
                    writer.addDocument(doc);
                }
                long feedNs = System.nanoTime();
                writer.commit();
                long commitNs = System.nanoTime();

                int docs;
                int titleHistory;
                int bodyHistory;
                int segsAtSearch;
                try (DirectoryReader reader = DirectoryReader.open(dir)) {
                    IndexSearcher searcher = new IndexSearcher(reader);
                    docs = searcher.count(new MatchAllDocsQuery());
                    titleHistory = searcher.count(new TermQuery(new Term("title", "history")));
                    bodyHistory = searcher.count(new TermQuery(new Term("body", "history")));
                    segsAtSearch = reader.leaves().size();
                }
                long searchNs = System.nanoTime();

                // Drain all pending background merges + commit final merged state
                if (writer.getConfig().getMergeScheduler() instanceof ConcurrentMergeScheduler cms) {
                    cms.sync();
                }
                writer.commit();
                int segsAfterDrain;
                try (DirectoryReader reader2 = DirectoryReader.open(dir)) {
                    segsAfterDrain = reader2.leaves().size();
                }
                long drainedNs = System.nanoTime();

                System.out.printf(
                    "feed_ms=%d commit_done_ms=%d search_done_ms=%d drained_ms=%d docs=%d title_history=%d body_history=%d segments=%d drained_segments=%d%n",
                    (feedNs - start) / 1_000_000L,
                    (commitNs - start) / 1_000_000L,
                    (searchNs - start) / 1_000_000L,
                    (drainedNs - start) / 1_000_000L,
                    docs, titleHistory, bodyHistory, segsAtSearch, segsAfterDrain
                );
            }
        }
    }
}
