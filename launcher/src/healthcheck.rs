use std::io::{Read, Write};
use std::net::{IpAddr, SocketAddr, TcpStream, ToSocketAddrs};
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};

#[derive(Debug, Clone)]
pub struct HealthcheckParams {
    pub host: String,
    pub port: u16,
    pub path: String,
    pub timeout_ms: u64,
}

pub fn run(params: &HealthcheckParams) -> Result<u16, String> {
    if params.host.trim().is_empty() || params.host.contains(['\r', '\n', ' ']) {
        return Err(format!("invalid healthcheck host: {:?}", params.host));
    }
    if params.port == 0 {
        return Err("healthcheck port must be in 1..=65535".to_string());
    }
    if !params.path.starts_with('/') || params.path.contains(['\r', '\n', ' ']) {
        return Err(format!(
            "healthcheck path must start with '/' and contain no whitespace: {:?}",
            params.path
        ));
    }
    if params.timeout_ms == 0 {
        return Err("healthcheck timeout_ms must be > 0".to_string());
    }

    let deadline = Instant::now() + Duration::from_millis(params.timeout_ms);
    let addr_str = format!("{}:{}", params.host, params.port);

    let addrs = resolve_addrs_bounded(&params.host, params.port, deadline, params.timeout_ms)?;

    if addrs.is_empty() {
        return Err(format!("no socket addresses resolved for {}", addr_str));
    }

    let mut last_err: Option<String> = None;
    let mut stream_opt: Option<TcpStream> = None;

    for addr in addrs {
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return Err(format!(
                "healthcheck timed out after {}ms connecting to {}",
                params.timeout_ms, addr_str
            ));
        }

        match TcpStream::connect_timeout(&addr, remaining) {
            Ok(stream) => {
                stream_opt = Some(stream);
                break;
            }
            Err(err) => {
                last_err = Some(format!("connect {} failed: {}", addr, err));
            }
        }
    }

    let mut stream = stream_opt.ok_or_else(|| {
        last_err.unwrap_or_else(|| format!("failed to connect to {}", addr_str))
    })?;

    let remaining = remaining_or_timeout(deadline, params.timeout_ms)?;
    stream
        .set_write_timeout(Some(remaining))
        .map_err(|err| format!("failed to set write timeout: {}", err))?;

    let host_header = if params.host.contains(':') {
        format!("[{}]:{}", params.host, params.port)
    } else {
        format!("{}:{}", params.host, params.port)
    };

    let request = format!(
        "GET {} HTTP/1.1\r\nHost: {}\r\nUser-Agent: hako-healthcheck\r\nConnection: close\r\n\r\n",
        params.path, host_header
    );

    stream
        .write_all(request.as_bytes())
        .map_err(|err| format!("failed to write HTTP request: {}", err))?;
    stream
        .flush()
        .map_err(|err| format!("failed to flush HTTP request: {}", err))?;

    // Read until we have the first status line (\r\n or \n) or hit EOF/limit.
    let mut response = Vec::with_capacity(256);
    let mut chunk = [0u8; 256];

    loop {
        let remaining = remaining_or_timeout(deadline, params.timeout_ms)?;
        stream
            .set_read_timeout(Some(remaining))
            .map_err(|err| format!("failed to set read timeout: {}", err))?;

        match stream.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => {
                response.extend_from_slice(&chunk[..n]);
                if response.contains(&b'\n') || response.len() >= 4096 {
                    break;
                }
            }
            Err(err) if err.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(err) => return Err(format!("failed to read HTTP response: {}", err)),
        }
    }

    let status_code = parse_http_status(&response)?;

    if (200..=399).contains(&status_code) {
        Ok(status_code)
    } else {
        Err(format!(
            "unhealthy HTTP status {} from http://{}{}",
            status_code, host_header, params.path
        ))
    }
}

fn resolve_addrs_bounded(
    host: &str,
    port: u16,
    deadline: Instant,
    timeout_ms: u64,
) -> Result<Vec<SocketAddr>, String> {
    if let Ok(ip) = host.parse::<IpAddr>() {
        return Ok(vec![SocketAddr::new(ip, port)]);
    }

    let addr_str = format!("{}:{}", host, port);
    let remaining = remaining_or_timeout(deadline, timeout_ms)?;
    resolve_with_timeout(remaining, timeout_ms, addr_str.clone(), move || {
        addr_str
            .to_socket_addrs()
            .map(|iter| iter.collect())
            .map_err(|err| format!("failed to resolve {}: {}", addr_str, err))
    })
}

fn resolve_with_timeout<F>(
    remaining: Duration,
    timeout_ms: u64,
    target: String,
    resolver: F,
) -> Result<Vec<SocketAddr>, String>
where
    F: FnOnce() -> Result<Vec<SocketAddr>, String> + Send + 'static,
{
    let (tx, rx) = mpsc::channel();
    thread::spawn(move || {
        let _ = tx.send(resolver());
    });

    match rx.recv_timeout(remaining) {
        Ok(res) => res,
        Err(mpsc::RecvTimeoutError::Timeout) => Err(format!(
            "healthcheck timed out after {}ms resolving {}",
            timeout_ms, target
        )),
        Err(mpsc::RecvTimeoutError::Disconnected) => {
            Err(format!("DNS resolver thread exited unexpectedly for {}", target))
        }
    }
}

fn remaining_or_timeout(deadline: Instant, timeout_ms: u64) -> Result<Duration, String> {
    let remaining = deadline.saturating_duration_since(Instant::now());
    if remaining.is_zero() {
        Err(format!("healthcheck timed out after {}ms", timeout_ms))
    } else {
        Ok(remaining)
    }
}

fn parse_http_status(bytes: &[u8]) -> Result<u16, String> {
    let line_end = bytes
        .iter()
        .position(|&b| b == b'\n')
        .unwrap_or(bytes.len());
    let line = std::str::from_utf8(&bytes[..line_end])
        .map_err(|_| "non-UTF8 HTTP status line".to_string())?
        .trim_end_matches('\r');

    let mut parts = line.split_whitespace();
    let version = parts
        .next()
        .ok_or_else(|| "empty HTTP response".to_string())?;
    if !version.starts_with("HTTP/1.") {
        return Err(format!("unexpected HTTP response line: {:?}", line));
    }

    let code_str = parts
        .next()
        .ok_or_else(|| format!("missing HTTP status code in line: {:?}", line))?;

    code_str
        .parse::<u16>()
        .map_err(|_| format!("invalid HTTP status code {:?} in line: {:?}", code_str, line))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;
    use std::thread;

    fn spawn_mock_http(response: &'static str, delay_ms: u64) -> u16 {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind mock server");
        let port = listener.local_addr().unwrap().port();
        thread::spawn(move || {
            if let Ok((mut stream, _)) = listener.accept() {
                let mut buf = [0u8; 512];
                let _ = stream.read(&mut buf);
                if delay_ms > 0 {
                    thread::sleep(Duration::from_millis(delay_ms));
                }
                let _ = stream.write_all(response.as_bytes());
                let _ = stream.flush();
            }
        });
        port
    }

    #[test]
    fn returns_ok_on_http_200_and_302() {
        let port_200 = spawn_mock_http("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok", 0);
        let code = run(&HealthcheckParams {
            host: "127.0.0.1".to_string(),
            port: port_200,
            path: "/health".to_string(),
            timeout_ms: 1000,
        })
        .expect("200 should pass");
        assert_eq!(code, 200);

        let port_302 = spawn_mock_http("HTTP/1.1 302 Found\r\nLocation: /ok\r\n\r\n", 0);
        let code = run(&HealthcheckParams {
            host: "127.0.0.1".to_string(),
            port: port_302,
            path: "/".to_string(),
            timeout_ms: 1000,
        })
        .expect("302 should pass");
        assert_eq!(code, 302);
    }

    #[test]
    fn fails_on_http_500() {
        let port = spawn_mock_http("HTTP/1.1 500 Internal Server Error\r\n\r\n", 0);
        let err = run(&HealthcheckParams {
            host: "127.0.0.1".to_string(),
            port,
            path: "/health".to_string(),
            timeout_ms: 1000,
        })
        .unwrap_err();
        assert!(err.contains("500"), "unexpected error: {}", err);
    }

    #[test]
    fn fails_on_timeout() {
        let port = spawn_mock_http("HTTP/1.1 200 OK\r\n\r\n", 500);
        let start = Instant::now();
        let err = run(&HealthcheckParams {
            host: "127.0.0.1".to_string(),
            port,
            path: "/".to_string(),
            timeout_ms: 100,
        })
        .unwrap_err();
        assert!(start.elapsed() < Duration::from_millis(450));
        assert!(
            err.contains("timed out") || err.contains("Resource temporarily unavailable") || err.contains("read"),
            "unexpected timeout err: {}",
            err
        );
    }

    #[test]
    fn fails_on_connection_refused() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        drop(listener);

        let err = run(&HealthcheckParams {
            host: "127.0.0.1".to_string(),
            port,
            path: "/".to_string(),
            timeout_ms: 500,
        })
        .unwrap_err();
        assert!(!err.is_empty());
    }

    #[test]
    fn fails_within_timeout_on_stalled_dns_resolution() {
        let start = Instant::now();
        let err = resolve_with_timeout(
            Duration::from_millis(80),
            80,
            "stalled.invalid:4000".to_string(),
            || {
                thread::sleep(Duration::from_millis(500));
                Ok(vec![])
            },
        )
        .unwrap_err();
        assert!(start.elapsed() < Duration::from_millis(350));
        assert!(err.contains("timed out"), "unexpected dns timeout err: {}", err);
    }
}
