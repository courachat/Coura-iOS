// SSRF (Server-Side Request Forgery) protection for Blossom URLs.
//
// Without this validation, an attacker could provide a URL pointing to a service inside the user's
// network (127.0.0.1:redis, a LAN admin panel, the AWS metadata service 169.254.169.254) and use
// the app as a proxy to attack or exfiltrate.
//
// Two-step defense
//
//   1. `check_blossom_url_safe(url)`: format and scheme validation, plus an IP check if the URL
//      holds a literal IP. Rejects obviously malicious URLs immediately.
//
//   2. `is_ip_allowed_for_public_use(ip)`: to call AFTER DNS resolution on the platform side, to
//      block DNS rebinding (a domain that first answers a legitimate public IP, then a private IP
//      on a second resolution). The platform must:
//        - Call check_blossom_url_safe(url) → OK
//        - Resolve the hostname itself
//        - Call is_ip_allowed_for_public_use(resolved_ip) → OK
//        - Make the HTTP request PINNED to the resolved IP (not through the hostname, otherwise the
//          system resolver may return something else when the TCP connection opens)
//
// What is refused (exhaustive list)
//
// IPv4:
//   0.0.0.0/8       "this network"
//   10.0.0.0/8      RFC1918 private
//   100.64.0.0/10   CGNAT
//   127.0.0.0/8     loopback
//   169.254.0.0/16  link-local (INCLUDES 169.254.169.254 AWS metadata!)
//   172.16.0.0/12   RFC1918 private
//   192.0.0.0/24    IETF assignments
//   192.0.2.0/24    TEST-NET-1 (documentation)
//   192.168.0.0/16  RFC1918 private
//   198.18.0.0/15   network testing
//   198.51.100.0/24 TEST-NET-2
//   203.0.113.0/24  TEST-NET-3
//   224.0.0.0/4     multicast
//   240.0.0.0/4     reserved
//   255.255.255.255 broadcast
//
// IPv6:
//   ::/128          unspecified
//   ::1             loopback
//   fc00::/7        unique local
//   fe80::/10       link-local
//   ff00::/8        multicast
//   2001:db8::/32   documentation
//   ::ffff:x.x.x.x  IPv4-mapped → is_ipv4_public applied recursively (prevents bypassing through
//   the IPv6 encoding of a private IPv4)

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

// URL validation errors
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UrlSafetyError {
    // The URL cannot be parsed (too short, no scheme, empty host).
    Malformed,
    // Scheme other than http:// or https://.
    UnsupportedScheme,
    // Host too long, holds forbidden characters, or empty.
    InvalidHost,
    // Port outside 1-65535.
    InvalidPort,
    // The host is a literal IP in a private / loopback / link-local / reserved range.
    IpNotPublic,
}

impl std::fmt::Display for UrlSafetyError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let s = match self {
            UrlSafetyError::Malformed => "malformed URL",
            UrlSafetyError::UnsupportedScheme => "unsupported scheme (http/https only)",
            UrlSafetyError::InvalidHost => "invalid host",
            UrlSafetyError::InvalidPort => "invalid port",
            UrlSafetyError::IpNotPublic => "private, loopback or reserved IP refused",
        };
        f.write_str(s)
    }
}

impl std::error::Error for UrlSafetyError {}

// Parse result: hostname/IP + port
// What the platform gets for the next step (DNS resolution, or direct connection if it already was
// a literal IP).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SafeBlossomUrl {
    pub scheme: String, // "http" or "https"
    pub host: String, // domain or literal IP (without IPv6 brackets)
    pub port: u16, // explicit or default port (80/443)
    pub is_ip_literal: bool, // true if the host is a direct IP, already validated
}

// Checks that a Blossom URL is acceptable
// Checks performed:
//   - format: scheme + "://" + host [+ port] [+ path/query/fragment]
//   - http or https scheme only (no file://, gopher://, etc.)
//   - reasonable host length and allowed characters
//   - valid port if present
//   - if the host is a literal IP: rejected if private/loopback/etc.
//
// Does NOT resolve DNS. For hostnames, the platform must resolve, then call
// is_ip_allowed_for_public_use().
pub fn check_blossom_url_safe(url: &str) -> Result<SafeBlossomUrl, UrlSafetyError> {
    // Length: avoids parsing DoS on very long URLs.
    if url.len() < 8 || url.len() > 2048 {
        return Err(UrlSafetyError::Malformed);
    }
    // No control characters or spaces anywhere.
    for c in url.chars() {
        if c.is_control() || c == ' ' {
            return Err(UrlSafetyError::Malformed);
        }
    }

    // Extract the scheme.
    let (scheme_raw, rest) = url.split_once("://").ok_or(UrlSafetyError::Malformed)?;
    let scheme = scheme_raw.to_ascii_lowercase();
    if scheme != "http" && scheme != "https" {
        return Err(UrlSafetyError::UnsupportedScheme);
    }

    // Find the end of the authority (host [":" port]), cutting at the first '/', '?' or '#'.
    let authority_end = rest
        .find(|c: char| c == '/' || c == '?' || c == '#')
        .unwrap_or(rest.len());
    let authority = &rest[..authority_end];
    if authority.is_empty() {
        return Err(UrlSafetyError::InvalidHost);
    }

    // Authorities with userinfo ("user@host") are not supported: no legitimate Blossom use case,
    // and a classic attack vector (the user sees `https://legit.com@evil.com` and thinks they go to
    // legit).
    if authority.contains('@') {
        return Err(UrlSafetyError::InvalidHost);
    }

    // Parse host and port. Watch out for bracketed literal IPv6: https://[2001:db8::1]:8080/path
    let (host_raw, port_str_opt) = if let Some(rest_after_bracket) = authority.strip_prefix('[') {
        // Literal IPv6
        let (host_v6, tail) = rest_after_bracket
            .split_once(']')
            .ok_or(UrlSafetyError::InvalidHost)?;
        let port_str_opt = if tail.is_empty() {
            None
        } else if let Some(p) = tail.strip_prefix(':') {
            Some(p)
        } else {
            return Err(UrlSafetyError::InvalidHost);
        };
        (host_v6.to_string(), port_str_opt.map(|s| s.to_string()))
    } else {
        // IPv4 or hostname
        match authority.rsplit_once(':') {
            Some((h, p)) => (h.to_string(), Some(p.to_string())),
            None => (authority.to_string(), None),
        }
    };

    // The host must not be empty.
    if host_raw.is_empty() {
        return Err(UrlSafetyError::InvalidHost);
    }
    if host_raw.len() > 253 {
        return Err(UrlSafetyError::InvalidHost);
    }

    // Resolve the default port.
    let port = match port_str_opt {
        None => {
            if scheme == "https" {
                443
            } else {
                80
            }
        }
        Some(p) => {
            let n: u32 = p.parse().map_err(|_| UrlSafetyError::InvalidPort)?;
            if !(1..=65535).contains(&n) {
                return Err(UrlSafetyError::InvalidPort);
            }
            n as u16
        }
    };

    // Detect whether the host is a literal IP.
    let host_lower = host_raw.to_ascii_lowercase();
    if let Ok(ip) = host_lower.parse::<IpAddr>() {
        // Direct IP: it can be validated RIGHT AWAY.
        if !is_ip_allowed_for_public_use(ip) {
            return Err(UrlSafetyError::IpNotPublic);
        }
        return Ok(SafeBlossomUrl {
            scheme,
            host: host_lower,
            port,
            is_ip_literal: true,
        });
    }

    // Otherwise it is a hostname: basic character validation. No IDN support: Blossom has no use
    // case for Unicode domains, and it avoids homograph issues.
    for c in host_lower.chars() {
        let ok = c.is_ascii_alphanumeric() || c == '-' || c == '.';
        if !ok {
            return Err(UrlSafetyError::InvalidHost);
        }
    }
    // No empty labels, no '-' at the start/end of a label.
    for label in host_lower.split('.') {
        if label.is_empty() || label.len() > 63 {
            return Err(UrlSafetyError::InvalidHost);
        }
        if label.starts_with('-') || label.ends_with('-') {
            return Err(UrlSafetyError::InvalidHost);
        }
    }
    // At least one dot (no single-label host like "localhost"). Blossom in production always has an
    // FQDN.
    if !host_lower.contains('.') {
        return Err(UrlSafetyError::InvalidHost);
    }

    Ok(SafeBlossomUrl {
        scheme,
        host: host_lower,
        port,
        is_ip_literal: false,
    })
}

// Checks that an IP can be used for a public connection
// Called by the platform AFTER DNS resolution of a hostname that passed check_blossom_url_safe.
// Returns true ONLY for actually public IPs (routable on the Internet). Any private, loopback,
// link-local, multicast, reserved or documentation IP → false.
pub fn is_ip_allowed_for_public_use(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => is_ipv4_public(v4),
        IpAddr::V6(v6) => is_ipv6_public(v6),
    }
}

fn is_ipv4_public(ip: Ipv4Addr) -> bool {
    let o = ip.octets();
    // 0.0.0.0/8
    if o[0] == 0 {
        return false;
    }
    // 10.0.0.0/8
    if o[0] == 10 {
        return false;
    }
    // 100.64.0.0/10 CGNAT
    if o[0] == 100 && (o[1] & 0xC0) == 0x40 {
        return false;
    }
    // 127.0.0.0/8 loopback
    if o[0] == 127 {
        return false;
    }
    // 169.254.0.0/16 link-local (includes AWS metadata 169.254.169.254)
    if o[0] == 169 && o[1] == 254 {
        return false;
    }
    // 172.16.0.0/12 private
    if o[0] == 172 && (o[1] & 0xF0) == 0x10 {
        return false;
    }
    // 192.0.0.0/24 IETF
    if o[0] == 192 && o[1] == 0 && o[2] == 0 {
        return false;
    }
    // 192.0.2.0/24 TEST-NET-1 (documentation)
    if o[0] == 192 && o[1] == 0 && o[2] == 2 {
        return false;
    }
    // 192.168.0.0/16 private
    if o[0] == 192 && o[1] == 168 {
        return false;
    }
    // 198.18.0.0/15 network testing
    if o[0] == 198 && (o[1] == 18 || o[1] == 19) {
        return false;
    }
    // 198.51.100.0/24 TEST-NET-2
    if o[0] == 198 && o[1] == 51 && o[2] == 100 {
        return false;
    }
    // 203.0.113.0/24 TEST-NET-3
    if o[0] == 203 && o[1] == 0 && o[2] == 113 {
        return false;
    }
    // 224.0.0.0/4 multicast + 240.0.0.0/4 reserved (so everything >= 224)
    if o[0] >= 224 {
        return false;
    }
    true
}

fn is_ipv6_public(ip: Ipv6Addr) -> bool {
    // ::/128 unspecified
    if ip.is_unspecified() {
        return false;
    }
    // ::1 loopback
    if ip.is_loopback() {
        return false;
    }
    // ff00::/8 multicast
    if ip.is_multicast() {
        return false;
    }
    let segs = ip.segments();
    // fe80::/10 link-local
    if (segs[0] & 0xffc0) == 0xfe80 {
        return false;
    }
    // fc00::/7 unique local
    if (segs[0] & 0xfe00) == 0xfc00 {
        return false;
    }
    // 2001:db8::/32 documentation
    if segs[0] == 0x2001 && segs[1] == 0x0db8 {
        return false;
    }
    // ::ffff:0:0/96 IPv4-mapped → recursive check on the embedded IPv4. An attacker could try
    // ::ffff:127.0.0.1 to bypass the IPv4 check; here the IPv4 is extracted and validated.
    if segs[0..5] == [0, 0, 0, 0, 0] && segs[5] == 0xffff {
        let v4 = Ipv4Addr::new(
            (segs[6] >> 8) as u8,
            (segs[6] & 0xff) as u8,
            (segs[7] >> 8) as u8,
            (segs[7] & 0xff) as u8,
        );
        return is_ipv4_public(v4);
    }
    // 64:ff9b::/96 (NAT64) → if used, the encoded IPv4 must be public. Same recursive check.
    if segs[0..4] == [0x0064, 0xff9b, 0, 0] && segs[4] == 0 && segs[5] == 0 {
        let v4 = Ipv4Addr::new(
            (segs[6] >> 8) as u8,
            (segs[6] & 0xff) as u8,
            (segs[7] >> 8) as u8,
            (segs[7] & 0xff) as u8,
        );
        return is_ipv4_public(v4);
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    // check_blossom_url_safe: acceptable URLs
    #[test]
    fn accepts_normal_https_urls() {
        for url in [
            "https://cdn.example.com",
            "https://cdn.example.com/",
            "https://cdn.example.com/upload",
            "https://cdn.example.com:8443/upload",
            "https://cdn.example.com/upload?foo=bar",
            "https://sub.deep.domain.example",
        ] {
            let r = check_blossom_url_safe(url);
            assert!(r.is_ok(), "URL wrongly rejected: {url} → {r:?}");
        }
    }

    #[test]
    fn accepts_http_for_dev() {
        // http:// stays allowed: the private IP validation still blocks 127.0.0.1. A local dev on
        // `https://localhost` would have a certificate problem anyway.
        let r = check_blossom_url_safe("http://blossom.public.example.org");
        assert!(r.is_ok());
        let parsed = r.unwrap();
        assert_eq!(parsed.scheme, "http");
        assert_eq!(parsed.port, 80);
    }

    #[test]
    fn default_ports_are_applied() {
        assert_eq!(
            check_blossom_url_safe("https://x.example.com").unwrap().port,
            443
        );
        assert_eq!(
            check_blossom_url_safe("http://x.example.com").unwrap().port,
            80
        );
        assert_eq!(
            check_blossom_url_safe("https://x.example.com:9999")
                .unwrap()
                .port,
            9999
        );
    }

    // check_blossom_url_safe: rejected URLs (format)
    #[test]
    fn rejects_bad_scheme() {
        for url in [
            "ftp://cdn.example.com",
            "file:///etc/passwd",
            "gopher://cdn.example.com",
            "javascript:alert(1)",
            "data:text/html,foo",
        ] {
            assert!(
                matches!(
                    check_blossom_url_safe(url),
                    Err(UrlSafetyError::UnsupportedScheme) | Err(UrlSafetyError::Malformed)
                ),
                "URL with a dangerous scheme accepted: {url}"
            );
        }
    }

    #[test]
    fn rejects_userinfo_in_authority() {
        // Classic attack: https://legit.com@evil.com makes the user think they go to legit.com, but
        // host = evil.com.
        assert!(matches!(
            check_blossom_url_safe("https://legit.example.com@evil.example.com/x"),
            Err(UrlSafetyError::InvalidHost)
        ));
    }

    #[test]
    fn rejects_control_chars_and_spaces() {
        for url in [
            "https://cdn.example.com/pa th",
            "https://cdn.example.com\n",
            "https://cdn\x01example.com",
        ] {
            assert!(check_blossom_url_safe(url).is_err(), "accepted: {url:?}");
        }
    }

    #[test]
    fn rejects_empty_or_tiny() {
        assert!(check_blossom_url_safe("").is_err());
        assert!(check_blossom_url_safe("h").is_err());
        assert!(check_blossom_url_safe("http://").is_err());
    }

    #[test]
    fn rejects_bad_port() {
        assert!(matches!(
            check_blossom_url_safe("https://cdn.example.com:0"),
            Err(UrlSafetyError::InvalidPort)
        ));
        assert!(matches!(
            check_blossom_url_safe("https://cdn.example.com:99999"),
            Err(UrlSafetyError::InvalidPort)
        ));
        assert!(matches!(
            check_blossom_url_safe("https://cdn.example.com:abc"),
            Err(UrlSafetyError::InvalidPort)
        ));
    }

    #[test]
    fn rejects_single_label_hostnames() {
        // "localhost", "server" alone without a dot → not an FQDN. Blossom in production always has
        // a full domain.
        assert!(check_blossom_url_safe("https://localhost/x").is_err());
        assert!(check_blossom_url_safe("https://server/x").is_err());
    }

    #[test]
    fn rejects_bad_host_characters() {
        assert!(check_blossom_url_safe("https://exam_ple.com").is_err());
        assert!(check_blossom_url_safe("https://éxample.com").is_err());
        assert!(check_blossom_url_safe("https://-bad.com").is_err());
        assert!(check_blossom_url_safe("https://bad-.com").is_err());
    }

    // Private IPs through a direct URL
    #[test]
    fn rejects_private_ipv4_in_url() {
        for url in [
            "https://127.0.0.1/upload",
            "https://127.1.2.3/upload",
            "https://10.0.0.5/upload",
            "https://192.168.1.1/upload",
            "https://172.16.0.5/upload",
            "https://172.31.255.255/upload",
            "https://169.254.169.254/latest/meta-data/", // AWS metadata!
            "https://100.64.0.1/upload",                  // CGNAT
            "https://0.0.0.0/upload",
            "https://255.255.255.255/upload",
            "https://224.0.0.1/upload",                   // multicast
            "https://192.0.2.1/upload",                   // TEST-NET-1
            "https://198.51.100.5/upload",                // TEST-NET-2
            "https://203.0.113.7/upload",                 // TEST-NET-3
            "https://198.18.0.1/upload",                  // network testing
        ] {
            assert!(
                matches!(
                    check_blossom_url_safe(url),
                    Err(UrlSafetyError::IpNotPublic)
                ),
                "private IP accepted: {url}"
            );
        }
    }

    #[test]
    fn accepts_public_ipv4_in_url() {
        for url in [
            "https://8.8.8.8/upload",       // Google DNS
            "https://1.1.1.1/upload",       // Cloudflare DNS
            "https://140.82.112.4/upload",  // GitHub
        ] {
            assert!(
                check_blossom_url_safe(url).is_ok(),
                "public IP rejected: {url}"
            );
        }
    }

    // Private IPs through a direct URL (IPv6)
    #[test]
    fn rejects_private_ipv6_in_url() {
        for url in [
            "https://[::1]/upload",                    // loopback
            "https://[::]/upload",                     // unspecified
            "https://[fe80::1]/upload",                // link-local
            "https://[fc00::1]/upload",                // unique local
            "https://[ff02::1]/upload",                // multicast
            "https://[2001:db8::1]/upload",            // documentation
            "https://[::ffff:127.0.0.1]/upload", // IPv4-mapped loopback!
            "https://[::ffff:10.0.0.1]/upload", // private IPv4-mapped
            "https://[::ffff:169.254.169.254]/upload", // AWS metadata via IPv4-mapped
        ] {
            assert!(
                matches!(
                    check_blossom_url_safe(url),
                    Err(UrlSafetyError::IpNotPublic)
                ),
                "non-public IPv6 accepted: {url}"
            );
        }
    }

    #[test]
    fn accepts_public_ipv6_in_url() {
        assert!(check_blossom_url_safe("https://[2606:4700:4700::1111]/upload").is_ok());
        // With an explicit port
        assert!(
            check_blossom_url_safe("https://[2606:4700:4700::1111]:8443/upload").is_ok()
        );
    }

    // is_ip_allowed_for_public_use: coverage
    #[test]
    fn public_ipv4_addresses_accepted() {
        for ip in [
            "8.8.8.8",
            "1.1.1.1",
            "140.82.112.4",
            "34.107.234.209",
            "185.199.108.153",
            "223.255.255.255", // last before multicast
            "128.0.0.1", // start of the upper half
        ] {
            let addr: IpAddr = ip.parse().unwrap();
            assert!(
                is_ip_allowed_for_public_use(addr),
                "public IP rejected: {ip}"
            );
        }
    }

    #[test]
    fn private_ipv4_ranges_all_rejected() {
        let cases: &[&str] = &[
            "0.0.0.0",
            "0.1.2.3",
            "10.0.0.0",
            "10.255.255.255",
            "100.64.0.0",
            "100.127.255.255",
            "127.0.0.0",
            "127.255.255.255",
            "169.254.0.0",
            "169.254.169.254", // AWS metadata
            "169.254.255.255",
            "172.16.0.0",
            "172.31.255.255",
            "192.0.0.0",
            "192.0.0.255",
            "192.0.2.0",
            "192.0.2.255",
            "192.168.0.0",
            "192.168.255.255",
            "198.18.0.0",
            "198.19.255.255",
            "198.51.100.0",
            "198.51.100.255",
            "203.0.113.0",
            "203.0.113.255",
            "224.0.0.0",
            "239.255.255.255",
            "240.0.0.0",
            "255.255.255.254",
            "255.255.255.255",
        ];
        for ip in cases {
            let addr: IpAddr = ip.parse().unwrap();
            assert!(
                !is_ip_allowed_for_public_use(addr),
                "private IPv4 wrongly accepted: {ip}"
            );
        }
    }

    #[test]
    fn cgnat_boundary_correctness() {
        // 100.64.0.0/10 = 100.64 to 100.127. 100.63 and 100.128 must be public.
        assert!(is_ip_allowed_for_public_use("100.63.255.255".parse().unwrap()));
        assert!(!is_ip_allowed_for_public_use("100.64.0.0".parse().unwrap()));
        assert!(!is_ip_allowed_for_public_use("100.127.255.255".parse().unwrap()));
        assert!(is_ip_allowed_for_public_use("100.128.0.0".parse().unwrap()));
    }

    #[test]
    fn class_b_private_boundary_correctness() {
        // 172.16.0.0/12 = 172.16 to 172.31.
        assert!(is_ip_allowed_for_public_use("172.15.255.255".parse().unwrap()));
        assert!(!is_ip_allowed_for_public_use("172.16.0.0".parse().unwrap()));
        assert!(!is_ip_allowed_for_public_use("172.31.255.255".parse().unwrap()));
        assert!(is_ip_allowed_for_public_use("172.32.0.0".parse().unwrap()));
    }

    #[test]
    fn ipv6_loopback_and_variants_rejected() {
        let cases: &[&str] = &[
            "::",
            "::1",
            "fe80::1",
            "fe80::abcd:1234",
            "fc00::1",
            "fd00::1",
            "ff00::1",
            "ff02::1",
            "2001:db8::1",
            "2001:db8:1234::1",
            "::ffff:127.0.0.1",
            "::ffff:10.0.0.1",
            "::ffff:192.168.1.1",
            "::ffff:169.254.169.254",
            "64:ff9b::127.0.0.1", // NAT64 with a private IPv4 inside
        ];
        for ip in cases {
            let addr: IpAddr = ip.parse().unwrap();
            assert!(
                !is_ip_allowed_for_public_use(addr),
                "non-public IPv6 wrongly accepted: {ip}"
            );
        }
    }

    #[test]
    fn ipv6_public_and_ipv4_mapped_public_accepted() {
        for ip in [
            "2606:4700:4700::1111", // Cloudflare
            "2001:4860:4860::8888", // Google
            "::ffff:8.8.8.8", // IPv4-mapped public IP
            "64:ff9b::8.8.8.8", // NAT64 with a public IPv4 inside
        ] {
            let addr: IpAddr = ip.parse().unwrap();
            assert!(
                is_ip_allowed_for_public_use(addr),
                "public IPv6 wrongly rejected: {ip}"
            );
        }
    }

    // Parse: port + host + variants
    #[test]
    fn ipv6_literal_with_explicit_port_parsed() {
        let parsed =
            check_blossom_url_safe("https://[2606:4700:4700::1111]:9000/upload").unwrap();
        assert_eq!(parsed.host, "2606:4700:4700::1111");
        assert_eq!(parsed.port, 9000);
        assert!(parsed.is_ip_literal);
    }

    #[test]
    fn hostname_parsed_as_domain_not_ip() {
        let parsed = check_blossom_url_safe("https://cdn.example.com").unwrap();
        assert_eq!(parsed.host, "cdn.example.com");
        assert!(!parsed.is_ip_literal);
    }

    #[test]
    fn host_case_normalized_to_lowercase() {
        let parsed = check_blossom_url_safe("https://CDN.Example.COM/upload").unwrap();
        assert_eq!(parsed.host, "cdn.example.com");
    }
}
