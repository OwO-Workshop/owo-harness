//! The critical path (PROG-099): pure validation of every event and question ID before it reaches the agent.
//!
//! Pure functions only. No I/O, clock or logging - `tests/guard_isolation.rs` fails the build's tests if
//! this file imports anything beyond the allowlist or names an I/O call.

/// The most bytes a `say`/`ask` event may hold. Events are small; 64 KB is room for a big panel.
pub const MAX_BODY_BYTES: usize = 64 * 1024;

/// The longest question id, from the contract's `[A-Za-z0-9_-]{1,64}`.
pub const MAX_ID_LENGTH: usize = 64;

/// The deepest nesting an event's JSON may have, so a hostile `[[[[...` can't overflow the stack.
const MAX_JSON_DEPTH: usize = 64;

/// Why an event line was refused, by `say` or `ask`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EventError {
    TooLarge,
    NotOneLine,
    NotAnObject,
    InvalidJson,
}

impl EventError {
    pub fn message(self) -> &'static str {
        match self {
            EventError::TooLarge => "event is over 64 KB",
            EventError::NotOneLine => "event must be one line",
            EventError::NotAnObject => "event must start with { and end with }",
            EventError::InvalidJson => "event is not valid JSON",
        }
    }
}

/// A question id: `[A-Za-z0-9_-]{1,64}`. It names a file, so nothing else gets through.
pub fn is_valid_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= MAX_ID_LENGTH
        && id
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'-')
}

/// Checks one event: at most 64 KB, one line, a single JSON object. Returns it without a trailing newline.
/// Every line in `events.jsonl` passes this, so joining them always makes a valid JSON array.
pub fn check_event_line(text: &str) -> Result<&str, EventError> {
    let line = text.strip_suffix('\n').unwrap_or(text);
    let line = line.strip_suffix('\r').unwrap_or(line);
    if line.len() > MAX_BODY_BYTES {
        return Err(EventError::TooLarge);
    }
    if line.contains(['\n', '\r']) {
        return Err(EventError::NotOneLine);
    }
    if !(line.starts_with('{') && line.ends_with('}')) {
        return Err(EventError::NotAnObject);
    }
    if is_one_json_value(line.as_bytes()) {
        Ok(line)
    } else {
        Err(EventError::InvalidJson)
    }
}

/// Whether a question event names this id, as the exact text `"id":"<id>"`. One substring check, no parse:
/// `ask` writes the caller's JSON unchanged and only needs to know it waits on the right answer file.
pub fn question_has_id(question: &str, id: &str) -> bool {
    is_valid_id(id) && question.contains(&format!("\"id\":\"{id}\""))
}

/// A JSON syntax check that builds nothing: true when `bytes` is exactly one JSON value.
fn is_one_json_value(bytes: &[u8]) -> bool {
    let mut cursor = Cursor { bytes, at: 0 };
    cursor.skip_whitespace();
    cursor.value(0).is_some() && {
        cursor.skip_whitespace();
        cursor.at == bytes.len()
    }
}

struct Cursor<'a> {
    bytes: &'a [u8],
    at: usize,
}

impl Cursor<'_> {
    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.at).copied()
    }

    fn next_byte(&mut self) -> Option<u8> {
        let byte = self.peek()?;
        self.at += 1;
        Some(byte)
    }

    fn expect(&mut self, wanted: u8) -> Option<()> {
        (self.next_byte()? == wanted).then_some(())
    }

    fn skip_whitespace(&mut self) {
        while matches!(self.peek(), Some(b' ' | b'\t' | b'\n' | b'\r')) {
            self.at += 1;
        }
    }

    fn value(&mut self, depth: usize) -> Option<()> {
        if depth > MAX_JSON_DEPTH {
            return None;
        }
        match self.peek()? {
            b'{' => self.object(depth),
            b'[' => self.array(depth),
            b'"' => self.string(),
            b't' => self.literal(b"true"),
            b'f' => self.literal(b"false"),
            b'n' => self.literal(b"null"),
            _ => self.number(),
        }
    }

    fn object(&mut self, depth: usize) -> Option<()> {
        self.expect(b'{')?;
        self.skip_whitespace();
        if self.peek()? == b'}' {
            self.at += 1;
            return Some(());
        }
        loop {
            self.skip_whitespace();
            self.string()?;
            self.skip_whitespace();
            self.expect(b':')?;
            self.skip_whitespace();
            self.value(depth + 1)?;
            self.skip_whitespace();
            match self.next_byte()? {
                b',' => continue,
                b'}' => return Some(()),
                _ => return None,
            }
        }
    }

    fn array(&mut self, depth: usize) -> Option<()> {
        self.expect(b'[')?;
        self.skip_whitespace();
        if self.peek()? == b']' {
            self.at += 1;
            return Some(());
        }
        loop {
            self.skip_whitespace();
            self.value(depth + 1)?;
            self.skip_whitespace();
            match self.next_byte()? {
                b',' => continue,
                b']' => return Some(()),
                _ => return None,
            }
        }
    }

    fn string(&mut self) -> Option<()> {
        self.expect(b'"')?;
        loop {
            match self.next_byte()? {
                b'"' => return Some(()),
                b'\\' => match self.next_byte()? {
                    b'"' | b'\\' | b'/' | b'b' | b'f' | b'n' | b'r' | b't' => {}
                    b'u' => {
                        for _ in 0..4 {
                            self.next_byte().filter(u8::is_ascii_hexdigit)?;
                        }
                    }
                    _ => return None,
                },
                byte if byte < 0x20 => return None,
                _ => {}
            }
        }
    }

    fn literal(&mut self, word: &[u8]) -> Option<()> {
        let end = self.at.checked_add(word.len())?;
        (self.bytes.get(self.at..end)? == word).then(|| self.at = end)
    }

    fn number(&mut self) -> Option<()> {
        if self.peek() == Some(b'-') {
            self.at += 1;
        }
        match self.next_byte()? {
            b'0' => {}
            b'1'..=b'9' => self.digits(),
            _ => return None,
        }
        if self.peek() == Some(b'.') {
            self.at += 1;
            self.one_or_more_digits()?;
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            self.at += 1;
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.at += 1;
            }
            self.one_or_more_digits()?;
        }
        Some(())
    }

    fn digits(&mut self) {
        while matches!(self.peek(), Some(b'0'..=b'9')) {
            self.at += 1;
        }
    }

    fn one_or_more_digits(&mut self) -> Option<()> {
        self.next_byte().filter(u8::is_ascii_digit)?;
        self.digits();
        Some(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn id_boundaries() {
        assert!(is_valid_id("q1"));
        assert!(is_valid_id("a_b-C9"));
        assert!(is_valid_id(&"a".repeat(MAX_ID_LENGTH)));
        assert!(!is_valid_id(""));
        assert!(!is_valid_id(&"a".repeat(MAX_ID_LENGTH + 1)));
        assert!(!is_valid_id("../etc"));
        assert!(!is_valid_id("q 1"));
    }

    #[test]
    fn check_event_line_accepts_single_json_object_and_rejects_bad_shapes() {
        assert_eq!(check_event_line("{\"a\":1}\n"), Ok("{\"a\":1}"));
        assert_eq!(check_event_line("{\"a\":1}\r\n"), Ok("{\"a\":1}"));
        assert_eq!(check_event_line("[1,2]"), Err(EventError::NotAnObject));
        assert_eq!(check_event_line("{}\n{}"), Err(EventError::NotOneLine));
        assert_eq!(check_event_line("{bad}"), Err(EventError::InvalidJson));
        let huge = format!("{{\"x\":\"{}\"}}", "a".repeat(MAX_BODY_BYTES));
        assert_eq!(check_event_line(&huge), Err(EventError::TooLarge));
        let deep = format!("{}{}", "{\"a\":".repeat(MAX_JSON_DEPTH + 2), "1".to_string() + &"}".repeat(MAX_JSON_DEPTH + 2));
        assert_eq!(check_event_line(&deep), Err(EventError::InvalidJson));
    }

    #[test]
    fn question_has_id_matches_exact_id_pair() {
        assert!(question_has_id("{\"type\":\"question\",\"id\":\"q1\"}", "q1"));
        assert!(!question_has_id("{\"type\":\"question\",\"id\":\"q2\"}", "q1"));
        assert!(!question_has_id("{\"type\":\"question\",\"id\":\"../x\"}", "../x"));
    }
}
