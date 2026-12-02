//! Text analysis. The generic tokenizer seam permits a future dictionary adapter.
use tantivy::tokenizer::{
    LowerCaser, SimpleTokenizer, TextAnalyzer, Token, TokenFilter, TokenStream, Tokenizer,
};

/// CJK bigrams for runs of Han, Hiragana, Katakana and Hangul.
#[derive(Clone)]
pub struct CjkBigramFilter;

impl TokenFilter for CjkBigramFilter {
    type Tokenizer<T: Tokenizer> = CjkTokenizer<T>;
    fn transform<T: Tokenizer>(self, tokenizer: T) -> Self::Tokenizer<T> {
        CjkTokenizer { tokenizer }
    }
}

/// Tokenizer wrapper independent of the upstream tokenizer implementation.
#[derive(Clone)]
pub struct CjkTokenizer<T> {
    tokenizer: T,
}
impl<T: Tokenizer> Tokenizer for CjkTokenizer<T> {
    type TokenStream<'a> = CjkStream<T::TokenStream<'a>>;
    fn token_stream<'a>(&'a mut self, text: &'a str) -> Self::TokenStream<'a> {
        CjkStream {
            tail: self.tokenizer.token_stream(text),
            pending: Vec::new().into_iter(),
            token: Token::default(),
            position: 0,
        }
    }
}
/// Stream of filtered tokens.
pub struct CjkStream<T> {
    tail: T,
    pending: std::vec::IntoIter<Token>,
    token: Token,
    position: usize,
}
fn is_cjk(c: char) -> bool {
    matches!(c as u32, 0x3400..=0x4dbf | 0x4e00..=0x9fff | 0xf900..=0xfaff | 0x20000..=0x3134f | 0x3040..=0x30ff | 0x31f0..=0x31ff | 0x1100..=0x11ff | 0x3130..=0x318f | 0xac00..=0xd7af)
}
impl<T: TokenStream> TokenStream for CjkStream<T> {
    fn advance(&mut self) -> bool {
        loop {
            if let Some(mut token) = self.pending.next() {
                token.position = self.position;
                self.position += 1;
                self.token = token;
                return true;
            }
            if !self.tail.advance() {
                return false;
            }
            let original = self.tail.token();
            let chars: Vec<(usize, char)> = original.text.char_indices().collect();
            let mut output = Vec::new();
            let mut start = 0;
            while start < chars.len() {
                let cjk = is_cjk(chars[start].1);
                let mut end = start + 1;
                while end < chars.len() && is_cjk(chars[end].1) == cjk {
                    end += 1;
                }
                let runs: Vec<(usize, usize)> = if cjk && end - start > 1 {
                    (start..end - 1).map(|i| (i, i + 2)).collect()
                } else {
                    vec![(start, end)]
                };
                for (a, b) in runs {
                    let from = chars[a].0;
                    let to = chars.get(b).map_or(original.text.len(), |c| c.0);
                    let mut token = original.clone();
                    token.text = original.text[from..to].to_owned();
                    token.offset_from = original.offset_from + from;
                    token.offset_to = original.offset_from + to;
                    output.push(token);
                }
                start = end;
            }
            self.pending = output.into_iter();
        }
    }
    fn token(&self) -> &Token {
        &self.token
    }
    fn token_mut(&mut self) -> &mut Token {
        &mut self.token
    }
}
/// Build the default analyzer.
pub fn analyzer() -> TextAnalyzer {
    TextAnalyzer::builder(SimpleTokenizer::default())
        .filter(LowerCaser)
        .filter(CjkBigramFilter)
        .build()
}

/// Supplies the analyzer used by both indexing and querying.
pub trait AnalyzerProvider {
    /// Stable identity of the tokenization behavior. Change it when behavior changes.
    fn identity(&self) -> &str;
    fn analyzer(&self) -> TextAnalyzer;
}

/// Default CJK bigram analyzer provider.
pub struct DefaultAnalyzerProvider;
impl AnalyzerProvider for DefaultAnalyzerProvider {
    fn identity(&self) -> &str {
        "noko-cjk-bigram-v1"
    }
    fn analyzer(&self) -> TextAnalyzer {
        analyzer()
    }
}
