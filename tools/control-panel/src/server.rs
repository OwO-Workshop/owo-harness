//! The HTTP side: a std `TcpListener` on 127.0.0.1, one thread per connection, one request per connection.
//! It reads only the request line and three headers, asks `guard::route` what to do, then does it.

use std::fs;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{Shutdown, TcpListener, TcpStream};
use std::path::PathBuf;
use std::sync::Arc;
use std::thread;
use std::time::Duration;

use crate::guard::{self, Denial, Method, Request, Route};
use crate::log_error;
use crate::store::{self, State};

/// The most bytes of request line and headers read. A browser's fetch sends well under 2 KB.
const MAX_HEAD_BYTES: u64 = 16 * 1024;

/// How long a connection may sit idle before its thread gives up, so a stalled client can't hold one forever.
const SOCKET_TIMEOUT: Duration = Duration::from_secs(10);

/// The most unread request bytes drained after a response, so a refused large POST still sees its status.
const MAX_DRAIN_BYTES: u64 = 1024 * 1024;

/// The file `GET /` serves.
const INDEX_FILE: &str = "index.html";

pub struct Context {
    pub token: String,
    pub port: u16,
    /// Canonicalized once at start, so the symlink check compares against the real folder.
    pub web_root: PathBuf,
    pub state: State,
}

/// Accepts connections forever, one thread each.
// ponytail: unbounded threads; add a connection cap if anything but one local page ever talks to this.
pub fn run(listener: TcpListener, context: Arc<Context>) {
    for connection in listener.incoming() {
        match connection {
            Ok(stream) => {
                let context = Arc::clone(&context);
                thread::spawn(move || {
                    if let Err(error) = handle(stream, &context) {
                        log_error("connection failed", &error);
                    }
                });
            }
            Err(error) => log_error("accept failed", &error),
        }
    }
}

struct Response {
    status: u16,
    content_type: &'static str,
    body: Vec<u8>,
}

fn json_response(status: u16, body: String) -> Response {
    Response {
        status,
        content_type: "application/json",
        body: body.into_bytes(),
    }
}

fn denial_response(denial: Denial, message: &str) -> Response {
    json_response(
        denial.status(),
        format!(
            "{{\"error\":\"{}\",\"message\":{}}}",
            denial.code(),
            crate::json_string(message)
        ),
    )
}

fn handle(stream: TcpStream, context: &Context) -> io::Result<()> {
    stream.set_read_timeout(Some(SOCKET_TIMEOUT))?;
    stream.set_write_timeout(Some(SOCKET_TIMEOUT))?;
    let mut reader = BufReader::new(stream.try_clone()?);
    let response = respond(&mut reader, context).unwrap_or_else(|error| {
        log_error("request failed", &error);
        json_response(
            500,
            r#"{"error":"internal","message":"server I/O failed"}"#.to_string(),
        )
    });
    write_response(&stream, &response)?;
    // Closing with unread body bytes (a refused POST) makes the OS send a reset that can beat the response
    // to the client. Finish writing, then read what's left until the client closes.
    stream.shutdown(Shutdown::Write)?;
    io::copy(&mut reader.take(MAX_DRAIN_BYTES), &mut io::sink()).map(drop)
}

fn respond(reader: &mut BufReader<TcpStream>, context: &Context) -> io::Result<Response> {
    let head = match read_head(reader)? {
        Some(head) => head,
        None => {
            return Ok(denial_response(
                Denial::BadRequest,
                "malformed or oversized request head",
            ));
        }
    };
    let request = match head.request() {
        Some(request) => request,
        None => return Ok(denial_response(Denial::BadRequest, "malformed request")),
    };
    let server = guard::Server {
        token: &context.token,
        port: context.port,
    };
    match guard::route(&request, &server) {
        Err(denial) => Ok(denial_response(denial, "request refused")),
        Ok(route) => perform(route, reader, context),
    }
}

fn perform(
    route: Route,
    reader: &mut BufReader<TcpStream>,
    context: &Context,
) -> io::Result<Response> {
    match route {
        Route::Index => static_file(INDEX_FILE, context),
        Route::Static(relative) => static_file(&relative, context),
        Route::Events { after } => {
            let lines = context.state.read_events()?;
            let next = lines.len();
            let events = lines.get(after..).unwrap_or_default().join(",");
            Ok(json_response(
                200,
                format!("{{\"events\":[{events}],\"next\":{next}}}"),
            ))
        }
        Route::Answer { id, body_length } => {
            let body = match read_event_body(reader, body_length)? {
                Ok(body) => body,
                Err(response) => return Ok(response),
            };
            let seq = context.state.append_event(&body)?;
            store::write_atomically(&context.state.answer(&id), body.as_bytes())?;
            Ok(json_response(200, format!("{{\"ok\":true,\"seq\":{seq}}}")))
        }
        Route::Instruction { body_length } => {
            let body = match read_event_body(reader, body_length)? {
                Ok(body) => body,
                Err(response) => return Ok(response),
            };
            let seq = context.state.append_event(&body)?;
            let inbox_file = context.state.inbox().join(format!("{seq:012}.json"));
            store::write_atomically(&inbox_file, body.as_bytes())?;
            Ok(json_response(200, format!("{{\"ok\":true,\"seq\":{seq}}}")))
        }
    }
}

/// Reads exactly the announced body and checks it is one JSON object on one line. The outer error is I/O;
/// the inner one is a 400 for the client.
fn read_event_body(
    reader: &mut BufReader<TcpStream>,
    length: usize,
) -> io::Result<Result<String, Response>> {
    let mut bytes = vec![0; length];
    reader.read_exact(&mut bytes)?;
    let Ok(text) = String::from_utf8(bytes) else {
        return Ok(Err(denial_response(
            Denial::BadRequest,
            "body is not UTF-8",
        )));
    };
    Ok(match guard::check_event_line(&text) {
        Ok(line) => Ok(line.to_string()),
        Err(error) => Err(denial_response(Denial::BadRequest, error.message())),
    })
}

fn static_file(relative: &str, context: &Context) -> io::Result<Response> {
    let not_found = || denial_response(Denial::NotFound, "no such file");
    let Ok(canonical) = fs::canonicalize(context.web_root.join(relative)) else {
        return Ok(not_found());
    };
    if !guard::is_inside(&context.web_root, &canonical) {
        return Ok(denial_response(Denial::Forbidden, "outside the web folder"));
    }
    if !fs::metadata(&canonical).is_ok_and(|metadata| metadata.is_file()) {
        return Ok(not_found());
    }
    let body = fs::read(&canonical)?;
    Ok(Response {
        status: 200,
        content_type: content_type(relative),
        body,
    })
}

fn content_type(path: &str) -> &'static str {
    match path.rsplit_once('.').map(|(_, extension)| extension) {
        Some("html") => "text/html; charset=utf-8",
        Some("js") => "text/javascript; charset=utf-8",
        Some("css") => "text/css; charset=utf-8",
        Some("svg") => "image/svg+xml",
        Some("png") => "image/png",
        Some("json") => "application/json",
        _ => "application/octet-stream",
    }
}

/// The request line and the headers `guard` reads. `None` from `read_head` means malformed or too big.
struct Head {
    method: String,
    target: String,
    token: Option<String>,
    origin: Option<String>,
    content_length: Option<String>,
    has_transfer_encoding: bool,
    duplicate_header: bool,
}

impl Head {
    fn request(&self) -> Option<Request<'_>> {
        if self.duplicate_header {
            return None;
        }
        let method = match self.method.as_str() {
            "GET" => Method::Get,
            "POST" => Method::Post,
            _ => Method::Other,
        };
        Some(Request {
            method,
            target: &self.target,
            token_header: self.token.as_deref(),
            origin_header: self.origin.as_deref(),
            content_length_header: self.content_length.as_deref(),
            has_transfer_encoding: self.has_transfer_encoding,
        })
    }
}

fn read_head(reader: &mut BufReader<TcpStream>) -> io::Result<Option<Head>> {
    let mut budget = MAX_HEAD_BYTES;
    let mut lines = Vec::new();
    loop {
        let mut line = String::new();
        let read = reader.by_ref().take(budget).read_line(&mut line)?;
        if read == 0 || !line.ends_with('\n') {
            return Ok(None);
        }
        budget -= read as u64;
        let line = line.trim_end_matches(['\r', '\n']).to_string();
        if line.is_empty() {
            break;
        }
        lines.push(line);
    }
    let Some((request_line, header_lines)) = lines.split_first() else {
        return Ok(None);
    };
    let mut parts = request_line.split(' ');
    let (Some(method), Some(target), Some(_version), None) =
        (parts.next(), parts.next(), parts.next(), parts.next())
    else {
        return Ok(None);
    };
    let mut head = Head {
        method: method.to_string(),
        target: target.to_string(),
        token: None,
        origin: None,
        content_length: None,
        has_transfer_encoding: false,
        duplicate_header: false,
    };
    for header in header_lines {
        let Some((name, value)) = header.split_once(':') else {
            return Ok(None);
        };
        let value = Some(value.trim().to_string());
        let slot = match name.trim().to_ascii_lowercase().as_str() {
            "x-control-panel-token" => &mut head.token,
            "origin" => &mut head.origin,
            "content-length" => &mut head.content_length,
            "transfer-encoding" => {
                head.has_transfer_encoding = true;
                continue;
            }
            _ => continue,
        };
        if slot.is_some() {
            head.duplicate_header = true;
        }
        *slot = value;
    }
    Ok(Some(head))
}

fn write_response(mut stream: &TcpStream, response: &Response) -> io::Result<()> {
    let head = format!(
        "HTTP/1.1 {} {}\r\nContent-Type: {}\r\nContent-Length: {}\r\nConnection: close\r\n\
         Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\n\
         X-Frame-Options: DENY\r\n\r\n",
        response.status,
        reason(response.status),
        response.content_type,
        response.body.len()
    );
    stream.write_all(head.as_bytes())?;
    stream.write_all(&response.body)?;
    stream.flush()
}

fn reason(status: u16) -> &'static str {
    match status {
        200 => "OK",
        400 => "Bad Request",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        411 => "Length Required",
        413 => "Payload Too Large",
        _ => "Internal Server Error",
    }
}
