use crate::mcp::{Caller, JsonRpcRequest, McpReply, McpServer};
use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::Semaphore;

const MAX_HEADER_BYTES: usize = 64 * 1024;
const MAX_BODY_BYTES: usize = 10 * 1024 * 1024;
const MAX_CONNECTIONS: usize = 64;

/// Loopback-only HTTP/1.1 Streamable HTTP transport for MCP (`/mcp`).
pub struct LoopbackMcpHttp {
    listener: TcpListener,
    addr: SocketAddr,
    mcp: McpServer,
}

impl LoopbackMcpHttp {
    pub async fn bind(port: u16, mcp: McpServer) -> std::io::Result<Self> {
        let listener = TcpListener::bind(("127.0.0.1", port)).await?;
        let addr = listener.local_addr()?;
        Ok(Self { listener, addr, mcp })
    }

    pub fn port(&self) -> u16 {
        self.addr.port()
    }

    pub async fn serve(self) {
        let limit = Arc::new(Semaphore::new(MAX_CONNECTIONS));
        loop {
            let Ok((stream, _)) = self.listener.accept().await else {
                break;
            };
            let Ok(permit) = limit.clone().try_acquire_owned() else {
                drop(stream);
                continue;
            };
            let mcp = self.mcp.clone();
            tokio::spawn(async move {
                let _permit = permit;
                let _ = handle_connection(stream, mcp).await;
            });
        }
    }
}

async fn handle_connection(mut stream: TcpStream, mcp: McpServer) -> std::io::Result<()> {
    let parsed = match tokio::time::timeout(Duration::from_secs(10), read_http_request(&mut stream)).await {
        Ok(Ok(req)) => req,
        Ok(Err(status)) => {
            write_simple(&mut stream, status, &[], &[]).await?;
            return Ok(());
        }
        Err(_) => return Ok(()),
    };

    if parsed.headers.get("authorization").map(String::as_str) != Some(&format!("Bearer {}", mcp.local_token())) {
        return write_simple(&mut stream, 401, &[], &[]).await;
    }
    if !is_local_request(&parsed.headers) {
        return write_simple(&mut stream, 403, &[], &[]).await;
    }
    if parsed.path != "/mcp" {
        return write_simple(&mut stream, 404, &[], &[]).await;
    }

    let session = parsed.headers.get("mcp-session-id").cloned();
    match parsed.method.as_str() {
        "POST" => {
            let ct = parsed
                .headers
                .get("content-type")
                .map(|v| v.to_lowercase())
                .unwrap_or_default();
            if !ct.starts_with("application/json") {
                return write_simple(&mut stream, 415, &[], &[]).await;
            }
        }
        "DELETE" => {
            if let Some(sid) = session.as_deref() {
                mcp.end_session(sid, None);
            }
            return write_simple(&mut stream, 200, &[], &[]).await;
        }
        _ => {
            return write_simple(&mut stream, 405, &[("Allow", "POST, DELETE")], &[]).await;
        }
    }

    let req: JsonRpcRequest = match serde_json::from_slice(&parsed.body) {
        Ok(r) => r,
        Err(_) => {
            return write_simple(
                &mut stream,
                400,
                &[("Content-Type", "application/json")],
                &McpServer::parse_error(),
            )
            .await;
        }
    };

    let caller = Caller {
        session,
        node: None,
        user_agent: parsed.headers.get("user-agent").cloned(),
    };

    match mcp.receive(req, caller).await {
        McpReply::None => write_simple(&mut stream, 202, &[], &[]).await,
        McpReply::Message { body, session } => {
            let mut headers = vec![("Content-Type", "application/json".to_string())];
            if let Some(sid) = session {
                headers.push(("Mcp-Session-Id", sid));
            }
            let refs: Vec<(&str, &str)> = headers.iter().map(|(k, v)| (*k, v.as_str())).collect();
            write_simple(&mut stream, 200, &refs, &body).await
        }
        McpReply::Stream(mut rx) => {
            let accepts_sse = parsed
                .headers
                .get("accept")
                .map(|a| a.contains("text/event-stream"))
                .unwrap_or(false);
            if !accepts_sse {
                let mut last = Vec::new();
                while let Some(msg) = rx.recv().await {
                    last = msg;
                }
                return write_simple(&mut stream, 200, &[("Content-Type", "application/json")], &last).await;
            }
            let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n";
            stream.write_all(head.as_bytes()).await?;
            while let Some(msg) = rx.recv().await {
                stream.write_all(b"event: message\ndata: ").await?;
                stream.write_all(&msg).await?;
                stream.write_all(b"\n\n").await?;
                stream.flush().await?;
            }
            Ok(())
        }
    }
}

struct ParsedHttp {
    method: String,
    path: String,
    headers: HashMap<String, String>,
    body: Vec<u8>,
}

async fn read_http_request(stream: &mut TcpStream) -> Result<ParsedHttp, u16> {
    let mut buf = Vec::with_capacity(4096);
    let mut chunk = [0u8; 8192];
    let header_end = loop {
        let prev = buf.len();
        let n = stream.read(&mut chunk).await.map_err(|_| 400u16)?;
        if n == 0 {
            return Err(400);
        }
        buf.extend_from_slice(&chunk[..n]);
        let start = prev.saturating_sub(3);
        if let Some(pos) = buf[start..].windows(4).position(|w| w == b"\r\n\r\n") {
            break start + pos;
        }
        if buf.len() > MAX_HEADER_BYTES {
            return Err(431);
        }
    };

    let head = std::str::from_utf8(&buf[..header_end]).map_err(|_| 400u16)?;
    let mut lines = head.split("\r\n");
    let first = lines.next().ok_or(400u16)?;
    let mut parts = first.split_whitespace();
    let method = parts.next().ok_or(400u16)?.to_string();
    let target = parts.next().ok_or(400u16)?;
    if !target.starts_with('/') {
        return Err(400);
    }
    let path = target.split('?').next().unwrap_or(target).to_string();

    let mut headers = HashMap::new();
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            headers.insert(k.trim().to_lowercase(), v.trim().to_string());
        }
    }
    if headers.contains_key("transfer-encoding") {
        return Err(411);
    }
    let len_str = headers.get("content-length").map(String::as_str).unwrap_or("0");
    if len_str.is_empty() || !len_str.bytes().all(|b| b.is_ascii_digit()) {
        return Err(400);
    }
    let length: usize = len_str.parse().map_err(|_| 400u16)?;
    if length > MAX_BODY_BYTES {
        return Err(413);
    }

    let body_start = header_end + 4;
    while buf.len() - body_start < length {
        let n = stream.read(&mut chunk).await.map_err(|_| 400u16)?;
        if n == 0 {
            return Err(400);
        }
        buf.extend_from_slice(&chunk[..n]);
    }

    Ok(ParsedHttp {
        method,
        path,
        headers,
        body: buf[body_start..body_start + length].to_vec(),
    })
}

fn is_local_request(headers: &HashMap<String, String>) -> bool {
    const LOCAL: &[&str] = &["127.0.0.1", "localhost", "[::1]"];
    let host = headers.get("host").map(String::as_str).unwrap_or("");
    let host_name = if host.starts_with('[') {
        host.find(']').map(|i| &host[..=i]).unwrap_or("")
    } else {
        host.split(':').next().unwrap_or("")
    };
    if !LOCAL.contains(&host_name) {
        return false;
    }
    if let Some(origin) = headers.get("origin") {
        let stripped = origin
            .strip_prefix("http://")
            .or_else(|| origin.strip_prefix("https://"))
            .unwrap_or("");
        let authority = stripped.split('/').next().unwrap_or("");
        let origin_host = if authority.starts_with('[') {
            authority.find(']').map(|i| &authority[..=i]).unwrap_or("")
        } else {
            authority.split(':').next().unwrap_or("")
        };
        return LOCAL.contains(&origin_host);
    }
    true
}

async fn write_simple(
    stream: &mut TcpStream,
    status: u16,
    headers: &[(&str, &str)],
    body: &[u8],
) -> std::io::Result<()> {
    let reason = match status {
        200 => "OK",
        202 => "Accepted",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        411 => "Length Required",
        413 => "Payload Too Large",
        415 => "Unsupported Media Type",
        429 => "Too Many Requests",
        431 => "Request Header Fields Too Large",
        _ => "Status",
    };
    let mut head = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Length: {}\r\nConnection: close\r\n",
        body.len()
    );
    for (k, v) in headers {
        head.push_str(&format!("{k}: {v}\r\n"));
    }
    head.push_str("\r\n");
    stream.write_all(head.as_bytes()).await?;
    stream.write_all(body).await?;
    stream.flush().await
}
