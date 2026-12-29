use tantivy::tokenizer::*;
#[derive(Clone, Default)]
pub struct Shared {
    token: Token,
}
pub struct Stream<'a> {
    text: &'a str,
    cursor: usize,
    token: &'a mut Token,
}
impl Tokenizer for Shared {
    type TokenStream<'a> = Stream<'a>;
    fn token_stream<'a>(&'a mut self, text: &'a str) -> Stream<'a> {
        self.token.reset();
        Stream {
            text,
            cursor: 0,
            token: &mut self.token,
        }
    }
}
fn space(b: u8) -> bool {
    b == b' ' || (9..=13).contains(&b)
}
impl TokenStream for Stream<'_> {
    fn advance(&mut self) -> bool {
        let bytes = self.text.as_bytes();
        while self.cursor < bytes.len() && space(bytes[self.cursor]) {
            self.cursor += 1;
        }
        if self.cursor == bytes.len() {
            return false;
        }
        let start = self.cursor;
        while self.cursor < bytes.len() && !space(bytes[self.cursor]) {
            self.cursor += 1;
        }
        self.token.position = self.token.position.wrapping_add(1);
        self.token.offset_from = start;
        self.token.offset_to = self.cursor;
        self.token.text = self.text[start..self.cursor].to_ascii_lowercase();
        true
    }
    fn token(&self) -> &Token {
        self.token
    }
    fn token_mut(&mut self) -> &mut Token {
        self.token
    }
}
