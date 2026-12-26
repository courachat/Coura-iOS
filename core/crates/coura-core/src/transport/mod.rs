// Network transport abstractions that the PLATFORM implements and the CORE can call when a protocol
// module needs to make network requests itself.
//
// Current state
//
// No core module makes HTTP requests today; the platform does everything in the app:
//   - WebSocket to Nostr relays → OkHttp/kotlinx.coroutines
//   - Blossom upload/download → OkHttp
//   - Bootstrap fetch (Tor) → OkHttp through Tor SOCKS
//
// The core provides the protocol building blocks:
//   - Event serialization and signing (nostr:: module)
//   - Blossom authorization building (files::blossom module)
//   - SSRF validation before a call (files::url_safety module)
//   - Signed bootstrap parsing (nostr::relay module)
//
// The app orchestrates: it calls the core to prepare the bytes to send, sends them with OkHttp, and
// passes the response to the core for parsing.
//
// Why this trait then?
//
//   1. Some future flows could benefit from HTTP in the core (retry with backoff, redirects with an
//      SSRF re-check at each hop, parallel multi-server Blossom fetch). Having the trait ready
//      avoids a redesign when that need comes.
//
//   2. Testing those helpers requires injecting an HTTP mock; the trait is the standard injection
//      point.
//
// The trait is NOT exposed through UniFFI yet: no callback interface until a concrete helper uses
// it.

use std::fmt;

// HTTP method
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HttpMethod {
    Get,
    Post,
    Put,
    Delete,
    Head,
}

impl HttpMethod {
    pub fn as_str(&self) -> &'static str {
        match self {
            HttpMethod::Get => "GET",
            HttpMethod::Post => "POST",
            HttpMethod::Put => "PUT",
            HttpMethod::Delete => "DELETE",
            HttpMethod::Head => "HEAD",
        }
    }
}

impl fmt::Display for HttpMethod {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

// Request
// Body as Vec<u8>, a deliberate limit: for a large file upload (> ~10 MB), the app streams the
// upload directly with its native HTTP client, without going through this trait. The streaming
// encryption of the files:: module stays usable independently.
#[derive(Debug, Clone)]
pub struct HttpRequest {
    pub method: HttpMethod,
    pub url: String,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
    // Overall request timeout (connect + send + receive). 0 = no timeout (not recommended).
    pub timeout_ms: u32,
}

impl HttpRequest {
    pub fn get(url: impl Into<String>) -> Self {
        Self {
            method: HttpMethod::Get,
            url: url.into(),
            headers: Vec::new(),
            body: Vec::new(),
            timeout_ms: 30_000,
        }
    }

    pub fn header(mut self, name: impl Into<String>, value: impl Into<String>) -> Self {
        self.headers.push((name.into(), value.into()));
        self
    }

    pub fn body(mut self, body: Vec<u8>) -> Self {
        self.body = body;
        self
    }

    pub fn timeout_ms(mut self, timeout_ms: u32) -> Self {
        self.timeout_ms = timeout_ms;
        self
    }
}

// Response
#[derive(Debug, Clone)]
pub struct HttpResponse {
    pub status: u16,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

impl HttpResponse {
    // Returns the first header with this name (case-insensitive), None if missing. HTTP allows
    // repeated headers: this method only returns the first match; the app iterates `self.headers`
    // to get all of them.
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case(name))
            .map(|(_, v)| v.as_str())
    }

    pub fn is_success(&self) -> bool {
        (200..300).contains(&self.status)
    }
}

// Errors
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HttpError {
    // Timeout exceeded (connect, send or receive).
    Timeout,
    // Connection failure: DNS does not resolve, port closed, invalid TLS certificate, etc. The
    // string holds a readable detail.
    Network(String),
    // The response arrived but cannot be parsed (invalid HTTP, truncation, invalid encoding). Rare
    // with a decent client.
    InvalidResponse(String),
    // The request was cancelled by the app before completion.
    Cancelled,
}

impl fmt::Display for HttpError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            HttpError::Timeout => f.write_str("HTTP timeout"),
            HttpError::Network(msg) => write!(f, "HTTP network error: {msg}"),
            HttpError::InvalidResponse(msg) => write!(f, "HTTP invalid response: {msg}"),
            HttpError::Cancelled => f.write_str("HTTP request cancelled"),
        }
    }
}

impl std::error::Error for HttpError {}

// HTTP client trait
// The platform provides an implementation (typically wrapping OkHttp on Android or URLSession on
// iOS). The core will need it as soon as a protocol helper makes requests itself.
//
// Contract:
//   - execute is blocking on the core side. The app calls it from a suitable thread (IO dispatcher
//     in Kotlin, background queue on iOS).
//   - Send + Sync: the core can share one instance between threads.
//   - Every network error is captured in HttpError (no panic).
pub trait HttpClient: Send + Sync {
    fn execute(&self, request: HttpRequest) -> Result<HttpResponse, HttpError>;
}

#[cfg(test)]
mod tests {
    use super::*;

    // Simple mock to check that the trait is usable and testable.
    struct EchoClient {
        canned_status: u16,
    }

    impl HttpClient for EchoClient {
        fn execute(&self, request: HttpRequest) -> Result<HttpResponse, HttpError> {
            // Returns the request as the response body, for checking
            let body_repr = format!("{} {}", request.method, request.url);
            Ok(HttpResponse {
                status: self.canned_status,
                headers: vec![("X-Echo".into(), "true".into())],
                body: body_repr.into_bytes(),
            })
        }
    }

    #[test]
    fn builder_produces_valid_request() {
        let req = HttpRequest::get("https://example.com/blob/abc")
            .header("Authorization", "Nostr xxx")
            .header("Accept", "application/json")
            .timeout_ms(15_000);
        assert_eq!(req.method, HttpMethod::Get);
        assert_eq!(req.url, "https://example.com/blob/abc");
        assert_eq!(req.headers.len(), 2);
        assert_eq!(req.timeout_ms, 15_000);
        assert!(req.body.is_empty());
    }

    #[test]
    fn response_header_is_case_insensitive() {
        let resp = HttpResponse {
            status: 200,
            headers: vec![
                ("Content-Type".into(), "application/json".into()),
                ("X-Custom".into(), "value".into()),
            ],
            body: Vec::new(),
        };
        assert_eq!(resp.header("content-type"), Some("application/json"));
        assert_eq!(resp.header("CONTENT-TYPE"), Some("application/json"));
        assert_eq!(resp.header("Content-Type"), Some("application/json"));
        assert_eq!(resp.header("x-custom"), Some("value"));
        assert_eq!(resp.header("missing"), None);
    }

    #[test]
    fn is_success_range_correct() {
        for status in [200, 201, 204, 299] {
            let r = HttpResponse {
                status,
                headers: vec![],
                body: vec![],
            };
            assert!(r.is_success(), "status {status} should be success");
        }
        for status in [199, 300, 301, 400, 500] {
            let r = HttpResponse {
                status,
                headers: vec![],
                body: vec![],
            };
            assert!(!r.is_success(), "status {status} should not be success");
        }
    }

    #[test]
    fn http_method_display_matches_wire() {
        assert_eq!(HttpMethod::Get.to_string(), "GET");
        assert_eq!(HttpMethod::Post.to_string(), "POST");
        assert_eq!(HttpMethod::Put.to_string(), "PUT");
        assert_eq!(HttpMethod::Delete.to_string(), "DELETE");
        assert_eq!(HttpMethod::Head.to_string(), "HEAD");
    }

    #[test]
    fn trait_is_object_safe_and_usable() {
        let client: Box<dyn HttpClient> = Box::new(EchoClient { canned_status: 200 });
        let req = HttpRequest::get("https://example.com/x");
        let resp = client.execute(req).unwrap();
        assert!(resp.is_success());
        assert_eq!(resp.header("X-Echo"), Some("true"));
        assert_eq!(std::str::from_utf8(&resp.body).unwrap(), "GET https://example.com/x");
    }

    #[test]
    fn http_error_display() {
        assert_eq!(HttpError::Timeout.to_string(), "HTTP timeout");
        assert_eq!(
            HttpError::Network("DNS failure".into()).to_string(),
            "HTTP network error: DNS failure"
        );
        assert_eq!(HttpError::Cancelled.to_string(), "HTTP request cancelled");
    }
}
