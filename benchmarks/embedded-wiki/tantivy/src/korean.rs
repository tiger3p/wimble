//! The dictionary is immutable. Each field owns its cursor and private analysis arena.
use std::{ffi::c_void, marker::PhantomData, mem::MaybeUninit, ptr::NonNull, sync::Arc};
use tantivy::tokenizer::{Token, TokenStream, Tokenizer};

#[repr(C)]
struct RawToken {
    text: *const u8,
    len: usize,
    start: u32,
    end: u32,
    increment: u32,
    length: u32,
}

#[link(name = "wiki_ko")]
extern "C" {
    fn ko_open(path: *const u8, len: usize) -> *mut c_void;
    fn ko_close(owner: *mut c_void);
    fn ko_stream(owner: *mut c_void, input: *const u8, len: usize) -> *mut c_void;
    fn ko_next(cursor: *mut c_void, token: *mut RawToken) -> i32;
    fn ko_drop(cursor: *mut c_void);
}

struct Dictionary(NonNull<c_void>);
// The provider shares only immutable dictionary data across indexing threads.
unsafe impl Sync for Dictionary {}
unsafe impl Send for Dictionary {}
impl Drop for Dictionary {
    fn drop(&mut self) {
        unsafe { ko_close(self.0.as_ptr()) }
    }
}
#[derive(Clone)]
pub struct Korean(Arc<Dictionary>);
impl Korean {
    pub fn open(path: &str) -> Result<Self, &'static str> {
        NonNull::new(unsafe { ko_open(path.as_ptr(), path.len()) })
            .map(|p| Self(Arc::new(Dictionary(p))))
            .ok_or("cannot open Korean dictionary")
    }
}
pub struct Stream<'a> {
    cursor: NonNull<c_void>,
    token: Token,
    _borrow: PhantomData<(&'a str, &'a Korean)>,
}
impl Tokenizer for Korean {
    type TokenStream<'a> = Stream<'a>;
    fn token_stream<'a>(&'a mut self, text: &'a str) -> Stream<'a> {
        let cursor = unsafe { ko_stream(self.0 .0.as_ptr(), text.as_ptr(), text.len()) };
        Stream {
            cursor: NonNull::new(cursor).expect("Korean analysis failed"),
            token: Token::default(),
            _borrow: PhantomData,
        }
    }
}
impl Drop for Stream<'_> {
    fn drop(&mut self) {
        unsafe { ko_drop(self.cursor.as_ptr()) }
    }
}
impl TokenStream for Stream<'_> {
    fn advance(&mut self) -> bool {
        let mut raw = MaybeUninit::uninit();
        match unsafe { ko_next(self.cursor.as_ptr(), raw.as_mut_ptr()) } {
            0 => return false,
            1 => (),
            _ => panic!("Korean token stream failed"),
        }
        let raw = unsafe { raw.assume_init() };
        // The analyzer emits UTF-8. Its borrowed slice lives until the cursor is dropped.
        let text =
            unsafe { std::str::from_utf8_unchecked(std::slice::from_raw_parts(raw.text, raw.len)) };
        self.token.position = self.token.position.wrapping_add(raw.increment as usize);
        self.token.position_length = raw.length as usize;
        self.token.offset_from = raw.start as usize;
        self.token.offset_to = raw.end as usize;
        self.token.text.clear();
        self.token.text.push_str(text);
        true
    }
    fn token(&self) -> &Token {
        &self.token
    }
    fn token_mut(&mut self) -> &mut Token {
        &mut self.token
    }
}
