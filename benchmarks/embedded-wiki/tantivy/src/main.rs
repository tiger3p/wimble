#[cfg(feature = "korean-bench")]
mod korean;
#[cfg(not(feature = "korean-bench"))]
mod shared;
use std::{
    env,
    fs::File,
    io::{BufReader, Read},
    time::Instant,
};
use tantivy::{
    collector::Count,
    query::{AllQuery, TermQuery},
    schema::*,
    Index, ReloadPolicy, Term,
};
fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<_> = env::args().collect();
    let required = if cfg!(feature = "korean-bench") { 5 } else { 4 };
    let workers = if args.len() == required {
        1
    } else if args.len() == required + 2 && args[required] == "--workers" {
        let count: std::num::NonZeroUsize = args[required + 1].parse()?;
        count.get()
    } else {
        return Err("expected fixture, index, count, optional Korean dictionary and optional --workers COUNT".into());
    };
    let mut input = BufReader::with_capacity(1 << 20, File::open(&args[1])?);
    let document_count: usize = args[3].parse()?;
    let mut schema = Schema::builder();
    let opts = TextOptions::default().set_stored().set_indexing_options(
        TextFieldIndexing::default()
            .set_tokenizer("shared")
            .set_fieldnorms(true)
            .set_index_option(IndexRecordOption::WithFreqsAndPositions),
    );
    let title = schema.add_text_field("title", opts.clone());
    let body = schema.add_text_field("body", opts);
    #[cfg(feature = "korean-bench")]
    let tokenizer = korean::Korean::open(&args[4])?;
    #[cfg(not(feature = "korean-bench"))]
    let tokenizer = shared::Shared::default();
    let start = Instant::now();
    let index = Index::create_in_dir(&args[2], schema.build())?;
    index.tokenizers().register("shared", tokenizer);
    let mut writer = index.writer_with_num_threads::<TantivyDocument>(workers, 64 << 20)?;
    let mut payload = Vec::new();
    for _ in 0..document_count {
        let mut header = [0u8; 8];
        input.read_exact(&mut header)?;
        let title_len = u32::from_le_bytes(header[..4].try_into()?) as usize;
        let body_len = u32::from_le_bytes(header[4..].try_into()?) as usize;
        payload.resize(title_len + body_len, 0);
        input.read_exact(&mut payload)?;
        let mut document = TantivyDocument::default();
        document.add_text(title, std::str::from_utf8(&payload[..title_len])?);
        document.add_text(body, std::str::from_utf8(&payload[title_len..])?);
        writer.add_document(document)?;
    }
    let feed = start.elapsed();
    writer.commit()?;
    let committed = start.elapsed();
    let opened = Index::open_in_dir(&args[2])?;
    let reader = opened
        .reader_builder()
        .reload_policy(ReloadPolicy::Manual)
        .try_into()?;
    let s = reader.searcher();
    let all = s.search(&AllQuery, &Count)?;
    let hits = |f| {
        s.search(
            &TermQuery::new(
                Term::from_field_text(
                    f,
                    if cfg!(feature = "korean-bench") {
                        "한국"
                    } else {
                        "history"
                    },
                ),
                IndexRecordOption::Basic,
            ),
            &Count,
        )
    };
    let title_hits = hits(title)?;
    let body_hits = hits(body)?;
    #[cfg(feature = "korean-bench")]
    let phrase = s.search(
        &tantivy::query::PhraseQuery::new(
            ["세계", "대전"]
                .into_iter()
                .map(|t| Term::from_field_text(body, t))
                .collect(),
        ),
        &Count,
    )?;
    let ready = start.elapsed();
    writer.wait_merging_threads()?;
    #[cfg(feature = "korean-bench")]
    println!("title_term={} body_term={} body_phrase={} feed_ms={} commit_done_ms={} search_done_ms={} drained_ms={} docs={}", title_hits,body_hits,phrase,feed.as_millis(),committed.as_millis(),ready.as_millis(),start.elapsed().as_millis(),all);
    #[cfg(not(feature = "korean-bench"))]
    println!("feed_ms={} commit_done_ms={} search_done_ms={} drained_ms={} docs={} title_history={} body_history={} segments={}",feed.as_millis(),committed.as_millis(),ready.as_millis(),start.elapsed().as_millis(),all,title_hits,body_hits,s.segment_readers().len());
    Ok(())
}
