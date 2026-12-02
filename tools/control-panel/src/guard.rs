//! The critical path (PROG-099): every check that decides whether a request or an event reaches the agent.
//!
//! Pure functions only. No I/O, clock or logging - `tests/guard_isolation.rs` fails the build's tests if
//! this file imports anything beyond `std::path::Path` or names an I/O call. The server parses a request
//! into a [`Request`], calls [`route`], and acts only on the [`Route`] it gets back.

use std::path::Path;

/// The most bytes a POST body or a `say`/`ask` event may hold. Events are small; 64 KB is room for a big panel.
pub const MAX_BODY_BYTES: usize = 64 * 1024;

/// The longest question id, from the contract's `[A-Za-z0-9_-]{1,64}`.
pub const MAX_ID_LENGTH: usize = 64;

/// The longest static path served. Web file names are short; this stops a long path being walked.
const MAX_STATIC_PATH_LENGTH: usize = 256;

/// The deepest nesting an event's JSON may have, so a hostile `[[[[...` can't overflow the stack.
const MAX_JSON_DEPTH: usize = 64;

/// The only origin a browser may send, before the port: the page is always served from here.
const ALLOWED_ORIGIN_PREFIX: &str = "http://127.0.0.1:";

/// The query parameter that carries the token on `GET /`, the one request a page can't add a header to.
const TOKEN_QUERY_PARAMETER: &str = "t";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Method {
    Get,
    Post,
    Other,
}

/// What the server read from one request, before it acts on any of it.
#[derive(Debug, Clone, Copy)]
pub struct Request<'a> {
    pub method: Method,
    /// The request target as sent: path and query, never percent-decoded.
    pub target: &'a str,
    pub token_header: Option<&'a str>,
    pub origin_header: Option<&'a str>,
    pub content_length_header: Option<&'a str>,
    pub has_transfer_encoding: bool,
}

/// What a request is checked against: the running server's token and port.
#[derive(Debug, Clone, Copy)]
pub struct Server<'a> {
    pub token: &'a str,
    pub port: u16,
}

/// A request that passed every check, and what the server should do with it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Route {
    Index,
    /// A file in the web folder, as a relative path the server joins onto the canonical web root.
    Static(String),
    Events {
        after: usize,
    },
    Answer {
        id: String,
        body_length: usize,
    },
    Instruction {
        body_length: usize,
    },
}

/// Why a request was turned away. Each maps to one HTTP status.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Denial {
    BadRequest,
    Forbidden,
    NotFound,
    MethodNotAllowed,
    LengthRequired,
    PayloadTooLarge,
}

impl Denial {
    pub fn status(self) -> u16 {
        match self {
            Denial::BadRequest => 400,
            Denial::Forbidden => 403,
            Denial::NotFound => 404,
            Denial::MethodNotAllowed => 405,
            Denial::LengthRequired => 411,
            Denial::PayloadTooLarge => 413,
        }
    }

    /// The machine-readable name the JSON error body carries.
    pub fn code(self) -> &'static str {
        match self {
            Denial::BadRequest => "bad_request",
            Denial::Forbidden => "forbidden",
            Denial::NotFound => "not_found",
            Denial::MethodNotAllowed => "method_not_allowed",
            Denial::LengthRequired => "length_required",
            Denial::PayloadTooLarge => "payload_too_large",
        }
    }
}

/// Why an event line was refused, by `say`, `ask` or a POST body.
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

/// The one entry point for HTTP: checks a request and says what to do with it, or why it's refused.
pub fn route(request: &Request, server: &Server) -> Result<Route, Denial> {
    let (path, query) = split_target(request.target);
    match (request.method, path) {
        (Method::Get, "/") => {
            let token = query_value(query, TOKEN_QUERY_PARAMETER);
            check_access(token, request.origin_header, server)?;
            Ok(Route::Index)
        }
        (Method::Get, "/events") => {
            check_access(request.token_header, request.origin_header, server)?;
            let after = match query_value(query, "after") {
                None => 0,
                Some(text) => parse_decimal(text).ok_or(Denial::BadRequest)?,
            };
            Ok(Route::Events { after })
        }
        (Method::Post, "/answer") => {
            check_access(request.token_header, request.origin_header, server)?;
            let id = query_value(query, "id")
                .filter(|id| is_valid_id(id))
                .ok_or(Denial::BadRequest)?;
            let body_length = check_body_length(request)?;
            Ok(Route::Answer {
                id: id.to_string(),
                body_length,
            })
        }
        (Method::Post, "/instruction") => {
            check_access(request.token_header, request.origin_header, server)?;
            let body_length = check_body_length(request)?;
            Ok(Route::Instruction { body_length })
        }
        (Method::Get, _) => static_path(path).map(Route::Static).ok_or(Denial::NotFound),
        (Method::Post, _) => Err(Denial::NotFound),
        (Method::Other, _) => Err(Denial::MethodNotAllowed),
    }
}

/// Both checks a token-checked request must pass. Either failing is a 403, with no hint which.
fn check_access(token: Option<&str>, origin: Option<&str>, server: &Server) -> Result<(), Denial> {
    let token_ok = token.is_some_and(|given| tokens_match(given, server.token));
    let origin_ok = origin_allowed(origin, server.port);
    if token_ok && origin_ok {
        Ok(())
    } else {
        Err(Denial::Forbidden)
    }
}

/// Compares a given token to the server's in time that depends only on the length, never the content.
/// The length is public (always 32 hex characters), so an early return on it leaks nothing.
pub fn tokens_match(given: &str, expected: &str) -> bool {
    if expected.is_empty() || given.len() != expected.len() {
        return false;
    }
    let difference = given
        .bytes()
        .zip(expected.bytes())
        .fold(0u8, |accumulated, (left, right)| {
            accumulated | (left ^ right)
        });
    difference == 0
}

/// No `Origin` passes (curl, the agent, a same-origin GET). A present one must be this server exactly.
pub fn origin_allowed(origin: Option<&str>, port: u16) -> bool {
    match origin {
        None => true,
        Some(origin) => origin
            .strip_prefix(ALLOWED_ORIGIN_PREFIX)
            .is_some_and(|rest| rest == port.to_string()),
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

/// Turns a request path into a relative path under the web folder, or `None`.
/// Each segment is `[A-Za-z0-9._-]` and can't start with `.`, which rules out `..`, `.`, hidden files,
/// empty segments (so no `//` absolute path) and percent-encoding. Symlinks are checked by [`is_inside`].
pub fn static_path(path: &str) -> Option<String> {
    let relative = path.strip_prefix('/')?;
    let valid = !relative.is_empty()
        && relative.len() <= MAX_STATIC_PATH_LENGTH
        && relative.split('/').all(is_valid_file_name);
    valid.then(|| relative.to_string())
}

fn is_valid_file_name(segment: &str) -> bool {
    !segment.is_empty()
        && !segment.starts_with('.')
        && segment.bytes().all(|byte| {
            byte.is_ascii_alphanumeric() || byte == b'.' || byte == b'_' || byte == b'-'
        })
}

/// Whether a canonical file path sits inside the canonical web root - false for a symlink out.
/// The caller resolves both paths first, symlinks followed; this only compares components.
pub fn is_inside(canonical_root: &Path, canonical_file: &Path) -> bool {
    canonical_file != canonical_root && canonical_file.starts_with(canonical_root)
}

/// A POST must say how long its body is, and that must be at most [`MAX_BODY_BYTES`].
fn check_body_length(request: &Request) -> Result<usize, Denial> {
    if request.has_transfer_encoding {
        return Err(Denial::LengthRequired);
    }
    let text = request
        .content_length_header
        .ok_or(Denial::LengthRequired)?;
    let length = parse_decimal(text).ok_or(Denial::BadRequest)?;
    if length > MAX_BODY_BYTES {
        Err(Denial::PayloadTooLarge)
    } else {
        Ok(length)
    }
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

fn split_target(target: &str) -> (&str, &str) {
    target.split_once('?').unwrap_or((target, ""))
}

/// A query parameter's raw value. A name given twice counts as absent, so there's no first-or-last ambiguity.
fn query_value<'a>(query: &'a str, name: &str) -> Option<&'a str> {
    let mut values = query.split('&').filter_map(|pair| {
        pair.split_once('=')
            .filter(|(key, _)| *key == name)
            .map(|(_, value)| value)
    });
    let first = values.next()?;
    values.next().is_none().then_some(first)
}

/// Plain ASCII digits only - `str::parse` alone would also take a leading `+`.
fn parse_decimal(text: &str) -> Option<usize> {
    if text.is_empty() || !text.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    text.parse().ok()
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

    const TOKEN: &str = "0123456789abcdef0123456789abcdef";
    const PORT: u16 = 4321;
    const SERVER: Server = Server {
        token: TOKEN,
        port: PORT,
    };

    fn get(target: &str) -> Request<'_> {
        Request {
            method: Method::Get,
            target,
            token_header: None,
            origin_header: None,
            content_length_header: None,
            has_transfer_encoding: false,
        }
    }

    fn with_token<'a>(request: Request<'a>, token: &'a str) -> Request<'a> {
        Request {
            token_header: Some(token),
            ..request
        }
    }

    fn post<'a>(target: &'a str, length: &'a str) -> Request<'a> {
        Request {
            method: Method::Post,
            content_length_header: Some(length),
            token_header: Some(TOKEN),
            ..get(target)
        }
    }

    #[test]
    fn tokens_match_only_on_equal_tokens() {
        assert!(tokens_match(TOKEN, TOKEN));
        assert!(!tokens_match("0123456789abcdef0123456789abcdee", TOKEN));
        assert!(!tokens_match("1123456789abcdef0123456789abcdef", TOKEN));
        assert!(!tokens_match(&TOKEN[..31], TOKEN));
        assert!(!tokens_match(&format!("{TOKEN}0"), TOKEN));
        assert!(!tokens_match("", TOKEN));
        assert!(!tokens_match("", ""));
    }

    #[test]
    fn origin_must_be_this_server_when_present() {
        assert!(origin_allowed(None, PORT));
        assert!(origin_allowed(Some("http://127.0.0.1:4321"), PORT));
        assert!(!origin_allowed(Some("http://127.0.0.1:4322"), PORT));
        assert!(!origin_allowed(Some("http://127.0.0.1:43210"), PORT));
        assert!(!origin_allowed(Some("http://localhost:4321"), PORT));
        assert!(!origin_allowed(Some("https://127.0.0.1:4321"), PORT));
        assert!(!origin_allowed(Some("http://127.0.0.1:4321/"), PORT));
        assert!(!origin_allowed(Some("http://evil.example"), PORT));
        assert!(!origin_allowed(Some("null"), PORT));
        assert!(!origin_allowed(Some(""), PORT));
    }

    #[test]
    fn id_boundaries() {
        assert!(is_valid_id("q1"));
        assert!(is_valid_id("install-card_2"));
        assert!(is_valid_id(&"a".repeat(MAX_ID_LENGTH)));
        assert!(!is_valid_id(&"a".repeat(MAX_ID_LENGTH + 1)));
        assert!(!is_valid_id(""));
        assert!(!is_valid_id("../x"));
        assert!(!is_valid_id("a.b"));
        assert!(!is_valid_id("a/b"));
        assert!(!is_valid_id("a b"));
        assert!(!is_valid_id("é"));
    }

    #[test]
    fn static_path_takes_plain_names_only() {
        assert_eq!(static_path("/panel.js"), Some("panel.js".to_string()));
        assert_eq!(
            static_path("/img/logo.svg"),
            Some("img/logo.svg".to_string())
        );
        assert_eq!(static_path("/"), None);
        assert_eq!(static_path("/../etc/passwd"), None);
        assert_eq!(static_path("/img/../../x"), None);
        assert_eq!(static_path("/./panel.js"), None);
        assert_eq!(static_path("//etc/passwd"), None);
        assert_eq!(static_path("/img//x"), None);
        assert_eq!(static_path("/.git/config"), None);
        assert_eq!(static_path("/%2e%2e/etc/passwd"), None);
        assert_eq!(static_path("/a\\b"), None);
        assert_eq!(static_path("panel.js"), None);
        assert_eq!(
            static_path(&format!("/{}", "a".repeat(MAX_STATIC_PATH_LENGTH))),
            Some("a".repeat(MAX_STATIC_PATH_LENGTH))
        );
        assert_eq!(
            static_path(&format!("/{}", "a".repeat(MAX_STATIC_PATH_LENGTH + 1))),
            None
        );
    }

    #[test]
    fn is_inside_rejects_escapes_and_the_root_itself() {
        let root = Path::new("/home/me/web");
        assert!(is_inside(root, Path::new("/home/me/web/index.html")));
        assert!(is_inside(root, Path::new("/home/me/web/img/a.png")));
        assert!(!is_inside(root, Path::new("/home/me/web")));
        assert!(!is_inside(root, Path::new("/home/me/webby/index.html")));
        assert!(!is_inside(root, Path::new("/etc/passwd")));
    }

    #[test]
    fn index_needs_the_token_in_the_query() {
        assert_eq!(
            route(&get(&format!("/?t={TOKEN}")), &SERVER),
            Ok(Route::Index)
        );
        assert_eq!(route(&get("/"), &SERVER), Err(Denial::Forbidden));
        assert_eq!(route(&get("/?t=wrong"), &SERVER), Err(Denial::Forbidden));
        assert_eq!(
            route(&get(&format!("/?t={TOKEN}&t={TOKEN}")), &SERVER),
            Err(Denial::Forbidden)
        );
        let index_target = format!("/?t={TOKEN}");
        let foreign = Request {
            origin_header: Some("http://evil.example"),
            ..get(&index_target)
        };
        assert_eq!(route(&foreign, &SERVER), Err(Denial::Forbidden));
    }

    #[test]
    fn events_need_token_header_and_own_origin() {
        assert_eq!(
            route(&with_token(get("/events?after=3"), TOKEN), &SERVER),
            Ok(Route::Events { after: 3 })
        );
        assert_eq!(
            route(&with_token(get("/events"), TOKEN), &SERVER),
            Ok(Route::Events { after: 0 })
        );
        assert_eq!(route(&get("/events"), &SERVER), Err(Denial::Forbidden));
        assert_eq!(
            route(&get(&format!("/events?t={TOKEN}")), &SERVER),
            Err(Denial::Forbidden)
        );
        assert_eq!(
            route(&with_token(get("/events"), "nope"), &SERVER),
            Err(Denial::Forbidden)
        );
        let foreign = Request {
            origin_header: Some("http://evil.example"),
            ..with_token(get("/events"), TOKEN)
        };
        assert_eq!(route(&foreign, &SERVER), Err(Denial::Forbidden));
        let own = Request {
            origin_header: Some("http://127.0.0.1:4321"),
            ..with_token(get("/events"), TOKEN)
        };
        assert_eq!(route(&own, &SERVER), Ok(Route::Events { after: 0 }));
        assert_eq!(
            route(&with_token(get("/events?after=-1"), TOKEN), &SERVER),
            Err(Denial::BadRequest)
        );
        assert_eq!(
            route(&with_token(get("/events?after=+1"), TOKEN), &SERVER),
            Err(Denial::BadRequest)
        );
        assert_eq!(
            route(&with_token(get("/events?after="), TOKEN), &SERVER),
            Err(Denial::BadRequest)
        );
    }

    #[test]
    fn answer_checks_token_id_and_length() {
        assert_eq!(
            route(&post("/answer?id=q1", "10"), &SERVER),
            Ok(Route::Answer {
                id: "q1".to_string(),
                body_length: 10
            })
        );
        assert_eq!(
            route(&post("/answer?id=../q1", "10"), &SERVER),
            Err(Denial::BadRequest)
        );
        assert_eq!(
            route(&post("/answer", "10"), &SERVER),
            Err(Denial::BadRequest)
        );
        assert_eq!(
            route(
                &Request {
                    token_header: None,
                    ..post("/answer?id=q1", "10")
                },
                &SERVER
            ),
            Err(Denial::Forbidden)
        );
        assert_eq!(
            route(&post("/answer?id=q1", "x"), &SERVER),
            Err(Denial::BadRequest)
        );
        assert_eq!(
            route(
                &Request {
                    content_length_header: None,
                    ..post("/answer?id=q1", "1")
                },
                &SERVER
            ),
            Err(Denial::LengthRequired)
        );
        assert_eq!(
            route(
                &Request {
                    has_transfer_encoding: true,
                    ..post("/answer?id=q1", "1")
                },
                &SERVER
            ),
            Err(Denial::LengthRequired)
        );
    }

    #[test]
    fn body_length_boundary() {
        let at_limit = MAX_BODY_BYTES.to_string();
        let over_limit = (MAX_BODY_BYTES + 1).to_string();
        assert_eq!(
            route(&post("/instruction", &at_limit), &SERVER),
            Ok(Route::Instruction {
                body_length: MAX_BODY_BYTES
            })
        );
        assert_eq!(
            route(&post("/instruction", &over_limit), &SERVER),
            Err(Denial::PayloadTooLarge)
        );
        assert_eq!(
            route(&post("/instruction", "99999999999999999999999"), &SERVER),
            Err(Denial::BadRequest)
        );
    }

    #[test]
    fn other_requests() {
        assert_eq!(
            route(&get("/panel.js"), &SERVER),
            Ok(Route::Static("panel.js".to_string()))
        );
        assert_eq!(
            route(&get("/../etc/passwd"), &SERVER),
            Err(Denial::NotFound)
        );
        assert_eq!(
            route(&post("/panel.js", "1"), &SERVER),
            Err(Denial::NotFound)
        );
        assert_eq!(
            route(
                &Request {
                    method: Method::Other,
                    ..get("/")
                },
                &SERVER
            ),
            Err(Denial::MethodNotAllowed)
        );
    }

    #[test]
    fn event_line_shape() {
        assert_eq!(
            check_event_line(r#"{"type":"log","text":"hi"}"#),
            Ok(r#"{"type":"log","text":"hi"}"#)
        );
        assert_eq!(check_event_line("{\"a\":1}\n"), Ok("{\"a\":1}"));
        assert_eq!(check_event_line("{\"a\":1}\r\n"), Ok("{\"a\":1}"));
        assert_eq!(check_event_line("{}"), Ok("{}"));
        assert_eq!(check_event_line("{\"a\":\n1}"), Err(EventError::NotOneLine));
        assert_eq!(
            check_event_line("{\"a\":1}\n\n"),
            Err(EventError::NotOneLine)
        );
        assert_eq!(check_event_line(" {\"a\":1}"), Err(EventError::NotAnObject));
        assert_eq!(check_event_line("[1]"), Err(EventError::NotAnObject));
        assert_eq!(check_event_line(""), Err(EventError::NotAnObject));
        assert_eq!(
            check_event_line("{\"a\":1},{\"b\":2}"),
            Err(EventError::InvalidJson)
        );
        assert_eq!(
            check_event_line("{\"a\":1} {\"b\":2}"),
            Err(EventError::InvalidJson)
        );
        assert_eq!(check_event_line("{bad}"), Err(EventError::InvalidJson));
        assert_eq!(
            check_event_line("{\"a\":\"\u{1}\"}"),
            Err(EventError::InvalidJson)
        );
    }

    #[test]
    fn event_line_size_boundary() {
        let filler = |length: usize| format!("{{\"a\":\"{}\"}}", "x".repeat(length - 8));
        assert_eq!(
            check_event_line(&filler(MAX_BODY_BYTES)).map(str::len),
            Ok(MAX_BODY_BYTES)
        );
        assert_eq!(
            check_event_line(&filler(MAX_BODY_BYTES + 1)),
            Err(EventError::TooLarge)
        );
    }

    #[test]
    fn json_syntax() {
        let valid = [
            r#"{"a":[1,-2.5e+3,0,true,false,null,{"b":"c\"\\\/\b\f\n\r\tüé"}],"d":{}}"#,
            r#"{ "a" : [ ] , "b" : 1E5 }"#,
        ];
        let invalid = [
            r#"{"a":01}"#,
            r#"{"a":1.}"#,
            r#"{"a":.5}"#,
            r#"{"a":-}"#,
            r#"{"a":1e}"#,
            r#"{"a":tru}"#,
            r#"{"a":"\x"}"#,
            r#"{"a":"\u12g4"}"#,
            r#"{"a":"open}"#,
            r#"{"a":1,}"#,
            r#"{a:1}"#,
            r#"{"a" 1}"#,
            r#"{"a":[1,]}"#,
            r#"{"a":[1 2]}"#,
            r#"{"a":1"#,
        ];
        for text in valid {
            assert!(is_one_json_value(text.as_bytes()), "should pass: {text}");
        }
        for text in invalid {
            assert!(!is_one_json_value(text.as_bytes()), "should fail: {text}");
        }
    }

    #[test]
    fn question_must_carry_its_id() {
        assert!(question_has_id(
            r#"{"type":"question","id":"q1","prompt":"Go?"}"#,
            "q1"
        ));
        assert!(!question_has_id(r#"{"type":"question","id":"q12"}"#, "q1"));
        assert!(!question_has_id(r#"{"type":"question","id":"q2"}"#, "q1"));
        assert!(!question_has_id(r#"{"type":"question"}"#, "q1"));
        assert!(!question_has_id(r#"{"id":""}"#, ""));
    }

    #[test]
    fn json_depth_boundary() {
        let nested = |depth: usize| format!("{{\"a\":{}{}}}", "[".repeat(depth), "]".repeat(depth));
        assert!(is_one_json_value(nested(MAX_JSON_DEPTH).as_bytes()));
        assert!(!is_one_json_value(nested(MAX_JSON_DEPTH + 1).as_bytes()));
        assert!(!is_one_json_value(nested(100_000).as_bytes()));
    }
}
