//! Opaque-byte Iroh transport spike for Apple clients.
//!
//! This crate intentionally knows nothing about RepoPrompt's application protocol. Swift owns
//! persistence and supplies the 32-byte endpoint secret only when an endpoint starts.

use std::{
    future::Future,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};

use iroh::{Endpoint, EndpointAddr, SecretKey, TransportAddr, endpoint::presets};
use once_cell::sync::Lazy;
use thiserror::Error;
use tokio::{
    runtime::Runtime,
    sync::{OwnedSemaphorePermit, Semaphore, mpsc},
    task::JoinHandle,
};
use zeroize::Zeroizing;

pub const MAX_FRAME_BYTES: usize = 1_048_576;
pub const MAX_RESPONSE_FRAME_BYTES: usize = 8_388_608;
pub const MAX_CONCURRENT_STREAMS: usize = 8;
pub const MAX_ACCEPTED_CONNECTIONS: usize = 16;
pub const REPOPROMPT_ALPN: &[u8] = b"repoprompt-remote/1";

const STREAM_IDLE_TIMEOUT: Duration = Duration::from_secs(15);
const RESPONSE_START_TIMEOUT: Duration = Duration::from_secs(30);
const MIN_FRAME_TRANSFER_SECS: u64 = 90;
const MAX_FRAME_TRANSFER_SECS: u64 = 300;
const TRANSFER_BUDGET_BYTES_PER_SECOND: usize = 16 * 1024;
const CONNECTION_IDLE_TIMEOUT: Duration = Duration::from_secs(120);
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(15);
const MAX_PENDING_HANDSHAKES: usize = MAX_ACCEPTED_CONNECTIONS * 2;
const STREAM_ACQUIRE_TIMEOUT: Duration = Duration::from_secs(5);
const FRAME_READ_CHUNK_BYTES: usize = 16 * 1024;

static RUNTIME: Lazy<Runtime> = Lazy::new(|| {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .thread_name("repoprompt-iroh")
        .build()
        .expect("failed to create the RepoPrompt Iroh runtime")
});

#[derive(Debug, Error, uniffi::Error)]
pub enum TransportError {
    #[error("{0}")]
    Failure(String),
}

impl TransportError {
    fn from_display(context: &str, error: impl std::fmt::Display) -> Self {
        Self::Failure(format!("{context}: {error}"))
    }

    fn message(message: impl Into<String>) -> Self {
        Self::Failure(message.into())
    }
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct EndpointSnapshot {
    pub endpoint_id: String,
    pub address_json: String,
    pub generation: u64,
    pub relay_enabled: bool,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct IncomingConnection {
    pub peer_endpoint_id: String,
    pub generation: u64,
    pub path_summary: String,
}

#[derive(uniffi::Object)]
pub struct IncomingRequest {
    peer_endpoint_id: String,
    generation: u64,
    path_summary: String,
    payload: Vec<u8>,
    response_state: Mutex<Option<(iroh::endpoint::SendStream, OwnedSemaphorePermit)>>,
}

impl IncomingRequest {
    fn take_response_state(&self) -> Option<(iroh::endpoint::SendStream, OwnedSemaphorePermit)> {
        self.response_state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .take()
    }
}

impl Drop for IncomingRequest {
    fn drop(&mut self) {
        self.close();
    }
}

#[uniffi::export]
impl IncomingRequest {
    pub fn peer_endpoint_id(&self) -> String {
        self.peer_endpoint_id.clone()
    }

    pub fn generation(&self) -> u64 {
        self.generation
    }

    pub fn path_summary(&self) -> String {
        self.path_summary.clone()
    }

    pub fn payload(&self) -> Vec<u8> {
        self.payload.clone()
    }

    pub async fn respond(self: Arc<Self>, payload: Vec<u8>) -> Result<(), TransportError> {
        if payload.len() > MAX_RESPONSE_FRAME_BYTES {
            return Err(TransportError::message(format!(
                "response frame length {} exceeds {MAX_RESPONSE_FRAME_BYTES}",
                payload.len()
            )));
        }
        let request = self.clone();
        on_runtime(async move {
            let (mut send, permit) = request
                .take_response_state()
                .ok_or_else(|| TransportError::message("request already completed"))?;
            let result = write_frame_with_limit(&mut send, &payload, MAX_RESPONSE_FRAME_BYTES)
                .await
                .and_then(|deadline| {
                    send.finish().map_err(|error| {
                        TransportError::from_display("finish response stream", error)
                    })?;
                    Ok(deadline)
                });
            match result {
                Ok(deadline) => {
                    // A queued response can still be draining over a constrained path.
                    // Count it as active until the peer acknowledges it or its budget expires.
                    tokio::spawn(async move {
                        let _permit = permit;
                        if tokio::time::timeout_at(deadline, send.stopped())
                            .await
                            .is_err()
                        {
                            let _ = send.reset(3_u32.into());
                        }
                    });
                    Ok(())
                }
                Err(error) => {
                    let _ = send.reset(3_u32.into());
                    drop(permit);
                    Err(error)
                }
            }
        })
        .await?
    }

    pub fn close(&self) {
        if let Some((mut send, permit)) = self.take_response_state() {
            let _ = send.reset(3_u32.into());
            drop(permit);
        }
    }
}

struct AbortOnDrop<T>(Option<JoinHandle<T>>);

impl<T> AbortOnDrop<T> {
    fn new(handle: JoinHandle<T>) -> Self {
        Self(Some(handle))
    }

    async fn join(mut self) -> Result<T, TransportError> {
        let result = self
            .0
            .as_mut()
            .expect("join handle must exist")
            .await
            .map_err(|error| TransportError::from_display("runtime task failed", error))?;
        self.0.take();
        Ok(result)
    }
}

impl<T> Drop for AbortOnDrop<T> {
    fn drop(&mut self) {
        if let Some(handle) = self.0.take() {
            handle.abort();
        }
    }
}

async fn on_runtime<F, T>(future: F) -> Result<T, TransportError>
where
    F: Future<Output = T> + Send + 'static,
    T: Send + 'static,
{
    AbortOnDrop::new(RUNTIME.spawn(future)).join().await
}

fn secret_key_from_swift(secret_key: Vec<u8>) -> Result<SecretKey, TransportError> {
    let secret_key = Zeroizing::new(secret_key);
    if secret_key.len() != 32 {
        return Err(TransportError::message(
            "endpoint secret must contain exactly 32 bytes",
        ));
    }

    let mut bytes = Zeroizing::new([0_u8; 32]);
    bytes.copy_from_slice(secret_key.as_slice());
    Ok(SecretKey::from_bytes(&bytes))
}

#[uniffi::export]
pub fn endpoint_id_for_secret(secret_key: Vec<u8>) -> Result<String, TransportError> {
    Ok(secret_key_from_swift(secret_key)?.public().to_string())
}

#[derive(uniffi::Object)]
pub struct TransportEndpoint {
    endpoint: Endpoint,
    alpn: Vec<u8>,
    generation: u64,
    relay_enabled: bool,
    incoming: tokio::sync::Mutex<mpsc::Receiver<IncomingConnection>>,
    requests: tokio::sync::Mutex<mpsc::Receiver<Arc<IncomingRequest>>>,
    accept_task: Mutex<Option<JoinHandle<()>>>,
    shutdown_tx: tokio::sync::watch::Sender<bool>,
    stopped: AtomicBool,
}

#[uniffi::export]
pub async fn start_endpoint(
    secret_key: Vec<u8>,
    alpn: Vec<u8>,
    relay_enabled: bool,
    generation: u64,
) -> Result<Arc<TransportEndpoint>, TransportError> {
    start_endpoint_internal(secret_key, alpn, relay_enabled, generation, true).await
}

#[uniffi::export]
pub async fn start_application_endpoint(
    secret_key: Vec<u8>,
    alpn: Vec<u8>,
    relay_enabled: bool,
    generation: u64,
) -> Result<Arc<TransportEndpoint>, TransportError> {
    start_endpoint_internal(secret_key, alpn, relay_enabled, generation, false).await
}

async fn start_endpoint_internal(
    secret_key: Vec<u8>,
    alpn: Vec<u8>,
    relay_enabled: bool,
    generation: u64,
    echo_mode: bool,
) -> Result<Arc<TransportEndpoint>, TransportError> {
    if alpn.is_empty() || alpn.len() > 255 {
        return Err(TransportError::message(
            "ALPN must contain between 1 and 255 bytes",
        ));
    }

    let secret_key = secret_key_from_swift(secret_key)?;
    on_runtime(async move {
        let mut builder = Endpoint::builder(presets::N0)
            .secret_key(secret_key)
            .alpns(vec![alpn.clone()]);
        if !relay_enabled {
            builder = builder.relay_mode(iroh::RelayMode::Disabled);
        }
        let endpoint = builder
            .bind()
            .await
            .map_err(|error| TransportError::from_display("bind endpoint", error))?;
        let (incoming_tx, incoming_rx) = mpsc::channel(MAX_ACCEPTED_CONNECTIONS);
        let (request_tx, request_rx) =
            mpsc::channel(MAX_ACCEPTED_CONNECTIONS * MAX_CONCURRENT_STREAMS);
        let accept_endpoint = endpoint.clone();
        let connection_limit = Arc::new(Semaphore::new(MAX_ACCEPTED_CONNECTIONS));
        let (shutdown_tx, shutdown_rx) = tokio::sync::watch::channel(false);
        let accept_task = tokio::spawn(async move {
            run_accept_loop(
                accept_endpoint,
                generation,
                incoming_tx,
                request_tx,
                connection_limit,
                echo_mode,
                shutdown_rx,
            )
            .await;
        });

        Ok(Arc::new(TransportEndpoint {
            endpoint,
            alpn,
            generation,
            relay_enabled,
            incoming: tokio::sync::Mutex::new(incoming_rx),
            requests: tokio::sync::Mutex::new(request_rx),
            accept_task: Mutex::new(Some(accept_task)),
            shutdown_tx,
            stopped: AtomicBool::new(false),
        }))
    })
    .await?
}

async fn run_accept_loop(
    endpoint: Endpoint,
    generation: u64,
    incoming_tx: mpsc::Sender<IncomingConnection>,
    request_tx: mpsc::Sender<Arc<IncomingRequest>>,
    connection_limit: Arc<Semaphore>,
    echo_mode: bool,
    mut shutdown_rx: tokio::sync::watch::Receiver<bool>,
) {
    let mut handshakes = tokio::task::JoinSet::new();
    let handshake_limit = Arc::new(Semaphore::new(MAX_PENDING_HANDSHAKES));
    loop {
        while handshakes.try_join_next().is_some() {}

        if *shutdown_rx.borrow() {
            break;
        }

        let incoming = tokio::select! {
            biased;
            _ = shutdown_rx.wait_for(|&stopped| stopped) => break,
            incoming = endpoint.accept() => match incoming {
                Some(incoming) => incoming,
                None => break,
            },
            Some(_) = handshakes.join_next(), if !handshakes.is_empty() => continue,
        };

        let Ok(handshake_permit) = handshake_limit.clone().try_acquire_owned() else {
            drop(incoming);
            continue;
        };

        let incoming_tx = incoming_tx.clone();
        let request_tx = request_tx.clone();
        let connection_limit = connection_limit.clone();
        let mut task_shutdown_rx = shutdown_rx.clone();
        handshakes.spawn(async move {
            let _handshake_permit = handshake_permit;
            let connection = tokio::select! {
                biased;
                _ = task_shutdown_rx.wait_for(|&stopped| stopped) => return,
                result = tokio::time::timeout(HANDSHAKE_TIMEOUT, async move { incoming.await }) => {
                    match result {
                        Ok(Ok(connection)) => connection,
                        _ => return,
                    }
                }
            };
            if *task_shutdown_rx.borrow() {
                connection.close(0_u32.into(), b"endpoint stopped");
                return;
            }
            connection.set_max_concurrent_bi_streams((MAX_CONCURRENT_STREAMS as u32).into());
            let Ok(connection_permit) = connection_limit.try_acquire_owned() else {
                connection.close(2_u32.into(), b"too many accepted connections");
                return;
            };
            let info = IncomingConnection {
                peer_endpoint_id: connection.remote_id().to_string(),
                generation,
                path_summary: selected_path(&connection).into(),
            };
            if echo_mode {
                let sent = tokio::select! {
                    biased;
                    _ = task_shutdown_rx.wait_for(|&stopped| stopped) => false,
                    result = incoming_tx.send(info) => result.is_ok(),
                };
                if !sent {
                    connection.close(0_u32.into(), b"endpoint stopped");
                    return;
                }
                tokio::spawn(run_echo_connection(connection, connection_permit));
            } else {
                if request_tx.is_closed() {
                    connection.close(0_u32.into(), b"endpoint stopped");
                    return;
                }
                tokio::spawn(run_application_connection(
                    connection,
                    connection_permit,
                    generation,
                    request_tx,
                ));
            }
        });
    }
    handshakes.shutdown().await;
}

async fn run_echo_connection(
    connection: iroh::endpoint::Connection,
    _connection_permit: OwnedSemaphorePermit,
) {
    let stream_limit = Arc::new(Semaphore::new(MAX_CONCURRENT_STREAMS));
    loop {
        let stream = tokio::time::timeout(CONNECTION_IDLE_TIMEOUT, connection.accept_bi()).await;
        let Ok(Ok((mut send, mut recv))) = stream else {
            connection.close(3_u32.into(), b"connection idle or closed");
            break;
        };
        let permit = tokio::select! {
            biased;
            _ = connection.closed() => break,
            permit = tokio::time::timeout(
                STREAM_ACQUIRE_TIMEOUT,
                stream_limit.clone().acquire_owned(),
            ) => match permit {
                Ok(Ok(permit)) => permit,
                _ => {
                    let _ = send.reset(2_u32.into());
                    let _ = recv.stop(2_u32.into());
                    continue;
                }
            }
        };
        tokio::spawn(async move {
            let _permit = permit;
            if echo_one_frame(&mut send, &mut recv).await.is_err() {
                let _ = send.reset(3_u32.into());
                let _ = recv.stop(3_u32.into());
            }
        });
    }
}

async fn run_application_connection(
    connection: iroh::endpoint::Connection,
    _connection_permit: OwnedSemaphorePermit,
    generation: u64,
    request_tx: mpsc::Sender<Arc<IncomingRequest>>,
) {
    let stream_limit = Arc::new(Semaphore::new(MAX_CONCURRENT_STREAMS));
    loop {
        let stream = tokio::time::timeout(CONNECTION_IDLE_TIMEOUT, connection.accept_bi()).await;
        let (mut send, mut recv) = match stream {
            Ok(Ok(stream)) => stream,
            Err(_) if stream_limit.available_permits() < MAX_CONCURRENT_STREAMS => continue,
            _ => {
                connection.close(3_u32.into(), b"connection idle or closed");
                break;
            }
        };
        let permit = tokio::select! {
            biased;
            _ = connection.closed() => break,
            permit = tokio::time::timeout(
                STREAM_ACQUIRE_TIMEOUT,
                stream_limit.clone().acquire_owned(),
            ) => match permit {
                Ok(Ok(permit)) => permit,
                _ => {
                    let _ = send.reset(2_u32.into());
                    let _ = recv.stop(2_u32.into());
                    continue;
                }
            }
        };
        let stream_connection = connection.clone();
        let stream_requests = request_tx.clone();
        tokio::spawn(async move {
            let payload =
                read_frame_with_limit(&mut recv, MAX_FRAME_BYTES, STREAM_IDLE_TIMEOUT).await;
            let Ok(payload) = payload else {
                let _ = send.reset(3_u32.into());
                let _ = recv.stop(3_u32.into());
                return;
            };
            let request = Arc::new(IncomingRequest {
                peer_endpoint_id: stream_connection.remote_id().to_string(),
                generation,
                path_summary: selected_path(&stream_connection).into(),
                payload,
                response_state: Mutex::new(Some((send, permit))),
            });
            if stream_requests.send(request).await.is_err() {
                stream_connection.close(0_u32.into(), b"endpoint stopped");
            }
        });
    }
}

async fn echo_one_frame(
    send: &mut iroh::endpoint::SendStream,
    recv: &mut iroh::endpoint::RecvStream,
) -> Result<(), TransportError> {
    let payload = read_frame(recv).await?;
    write_frame(send, &payload).await?;
    send.finish()
        .map_err(|error| TransportError::from_display("finish echo stream", error))?;
    Ok(())
}

#[uniffi::export]
impl TransportEndpoint {
    pub fn snapshot(&self) -> Result<EndpointSnapshot, TransportError> {
        let address_json = serde_json::to_string(&self.endpoint.addr())
            .map_err(|error| TransportError::from_display("encode endpoint address", error))?;
        Ok(EndpointSnapshot {
            endpoint_id: self.endpoint.id().to_string(),
            address_json,
            generation: self.generation,
            relay_enabled: self.relay_enabled,
        })
    }

    pub async fn wait_until_online(
        self: Arc<Self>,
        timeout_millis: u64,
    ) -> Result<EndpointSnapshot, TransportError> {
        let endpoint = self.endpoint.clone();
        let relay_enabled = self.relay_enabled;
        on_runtime(async move {
            if relay_enabled {
                tokio::time::timeout(Duration::from_millis(timeout_millis), endpoint.online())
                    .await
                    .map_err(|_| {
                        TransportError::message("timed out waiting for relay registration")
                    })?;
            }
            Ok(())
        })
        .await??;
        self.snapshot()
    }

    pub async fn connect(
        self: Arc<Self>,
        address_json: String,
        alpn: Vec<u8>,
    ) -> Result<Arc<TransportConnection>, TransportError> {
        self.connect_with_policy(address_json, alpn, true, false, 30_000)
            .await
    }

    pub async fn connect_with_policy(
        self: Arc<Self>,
        address_json: String,
        alpn: Vec<u8>,
        allow_relay: bool,
        local_only: bool,
        timeout_millis: u64,
    ) -> Result<Arc<TransportConnection>, TransportError> {
        if self.stopped.load(Ordering::Acquire) {
            return Err(TransportError::message("endpoint is stopped"));
        }
        let mut address: EndpointAddr = serde_json::from_str(&address_json)
            .map_err(|error| TransportError::from_display("decode endpoint address", error))?;
        if !allow_relay {
            address.addrs.retain(|address| !address.is_relay());
        }
        if local_only {
            address.addrs.retain(|address| match address {
                iroh::TransportAddr::Ip(address) => is_local_ip(address.ip()),
                _ => false,
            });
        }
        if address.is_empty() {
            return Err(TransportError::message(
                "no endpoint addresses satisfy the connection policy",
            ));
        }
        let timeout = Duration::from_millis(timeout_millis.clamp(250, 30_000));
        let endpoint = self.endpoint.clone();
        let generation = self.generation;
        on_runtime(async move {
            let connection = tokio::time::timeout(timeout, endpoint.connect(address, &alpn))
                .await
                .map_err(|_| TransportError::message("timed out connecting endpoint"))?
                .map_err(|error| TransportError::from_display("connect endpoint", error))?;
            connection.set_max_concurrent_bi_streams((MAX_CONCURRENT_STREAMS as u32).into());
            Ok(Arc::new(TransportConnection {
                peer_endpoint_id: connection.remote_id().to_string(),
                connection,
                generation,
                stream_limit: Arc::new(Semaphore::new(MAX_CONCURRENT_STREAMS)),
                closed: AtomicBool::new(false),
            }))
        })
        .await?
    }

    pub async fn accept_request(self: Arc<Self>) -> Result<Arc<IncomingRequest>, TransportError> {
        if self.stopped.load(Ordering::Acquire) {
            return Err(TransportError::message("endpoint is stopped"));
        }
        let endpoint = self.clone();
        on_runtime(async move {
            endpoint
                .requests
                .lock()
                .await
                .recv()
                .await
                .ok_or_else(|| TransportError::message("endpoint request loop stopped"))
        })
        .await?
    }

    pub async fn accept(self: Arc<Self>) -> Result<IncomingConnection, TransportError> {
        if self.stopped.load(Ordering::Acquire) {
            return Err(TransportError::message("endpoint is stopped"));
        }
        let endpoint = self.clone();
        on_runtime(async move {
            endpoint
                .incoming
                .lock()
                .await
                .recv()
                .await
                .ok_or_else(|| TransportError::message("endpoint accept loop stopped"))
        })
        .await?
    }

    pub async fn shutdown(self: Arc<Self>) -> Result<(), TransportError> {
        if self.stopped.swap(true, Ordering::AcqRel) {
            return Ok(());
        }
        let _ = self.shutdown_tx.send(true);
        let task = self
            .accept_task
            .lock()
            .map_err(|_| TransportError::message("accept task lock was poisoned"))?
            .take();
        let endpoint = self.endpoint.clone();
        on_runtime(async move {
            if let Some(task) = task {
                let _ = task.await;
            }
            endpoint.close().await;
        })
        .await
    }

    pub fn configured_alpn(&self) -> Vec<u8> {
        self.alpn.clone()
    }
}

fn is_local_ipv4(address: std::net::Ipv4Addr) -> bool {
    address.is_private() || address.is_link_local() || address.is_loopback()
}

fn is_local_ip(address: std::net::IpAddr) -> bool {
    match address {
        std::net::IpAddr::V4(address) => is_local_ipv4(address),
        std::net::IpAddr::V6(address) => {
            if let Some(ipv4) = address.to_ipv4_mapped() {
                is_local_ipv4(ipv4)
            } else {
                address.is_unique_local()
                    || address.is_unicast_link_local()
                    || address.is_loopback()
            }
        }
    }
}

impl Drop for TransportEndpoint {
    fn drop(&mut self) {
        self.stopped.store(true, Ordering::Release);
        let _ = self.shutdown_tx.send(true);
        if let Ok(task) = self.accept_task.get_mut()
            && let Some(task) = task.take()
        {
            task.abort();
        }
        let endpoint = self.endpoint.clone();
        RUNTIME.spawn(async move {
            endpoint.close().await;
        });
    }
}

fn selected_path(connection: &iroh::endpoint::Connection) -> &'static str {
    let paths = connection.paths();
    let Some(path) = paths.iter().find(|path| path.is_selected()) else {
        return "unknown";
    };
    match path.remote_addr() {
        TransportAddr::Relay(_) => "relay",
        TransportAddr::Ip(address) if is_local_ip(address.ip()) => "local_direct",
        TransportAddr::Ip(_) => "internet_direct",
        _ => "unknown",
    }
}

#[derive(uniffi::Object)]
pub struct TransportConnection {
    connection: iroh::endpoint::Connection,
    peer_endpoint_id: String,
    generation: u64,
    stream_limit: Arc<Semaphore>,
    closed: AtomicBool,
}

#[uniffi::export]
impl TransportConnection {
    pub fn peer_endpoint_id(&self) -> String {
        self.peer_endpoint_id.clone()
    }

    pub fn generation(&self) -> u64 {
        self.generation
    }

    pub fn path_summary(&self) -> String {
        selected_path(&self.connection).into()
    }

    pub async fn send_frame(self: Arc<Self>, payload: Vec<u8>) -> Result<Vec<u8>, TransportError> {
        self.send_frame_with_response_timeout(payload, RESPONSE_START_TIMEOUT)
            .await
    }

    pub fn close(&self) {
        if !self.closed.swap(true, Ordering::AcqRel) {
            self.stream_limit.close();
            self.connection.close(0_u32.into(), b"closed by Swift");
        }
    }
}

impl TransportConnection {
    async fn send_frame_with_response_timeout(
        self: Arc<Self>,
        payload: Vec<u8>,
        response_timeout: Duration,
    ) -> Result<Vec<u8>, TransportError> {
        self.send_frame_with_timeouts(payload, response_timeout, STREAM_ACQUIRE_TIMEOUT)
            .await
    }

    async fn send_frame_with_timeouts(
        self: Arc<Self>,
        payload: Vec<u8>,
        response_timeout: Duration,
        stream_acquire_timeout: Duration,
    ) -> Result<Vec<u8>, TransportError> {
        if payload.len() > MAX_FRAME_BYTES {
            return Err(TransportError::message(format!(
                "frame length {} exceeds {MAX_FRAME_BYTES}",
                payload.len()
            )));
        }
        if self.closed.load(Ordering::Acquire) {
            return Err(TransportError::message("connection is closed"));
        }
        let this = self.clone();
        on_runtime(async move {
            let permit = tokio::time::timeout(
                stream_acquire_timeout,
                this.stream_limit.clone().acquire_owned(),
            )
            .await
            .map_err(|_| TransportError::message("timed out waiting for an available stream slot"))?
            .map_err(|_| TransportError::message("connection is closed"))?;
            if this.closed.load(Ordering::Acquire) {
                return Err(TransportError::message("connection is closed"));
            }
            let _permit = permit;
            let (mut send, mut recv) =
                tokio::time::timeout(STREAM_IDLE_TIMEOUT, this.connection.open_bi())
                    .await
                    .map_err(|_| TransportError::message("frame I/O timed out opening stream"))?
                    .map_err(|error| TransportError::from_display("open stream", error))?;
            let result = async {
                write_frame(&mut send, &payload).await?;
                send.finish().map_err(|error| {
                    TransportError::from_display("finish request stream", error)
                })?;
                read_frame_with_limit(&mut recv, MAX_RESPONSE_FRAME_BYTES, response_timeout).await
            }
            .await;
            if result.is_err() {
                let _ = send.reset(3_u32.into());
                let _ = recv.stop(3_u32.into());
            }
            result
        })
        .await?
    }
}

async fn write_frame(
    send: &mut iroh::endpoint::SendStream,
    payload: &[u8],
) -> Result<(), TransportError> {
    write_frame_with_limit(send, payload, MAX_FRAME_BYTES)
        .await
        .map(|_| ())
}

async fn write_frame_with_limit(
    send: &mut iroh::endpoint::SendStream,
    payload: &[u8],
    maximum: usize,
) -> Result<tokio::time::Instant, TransportError> {
    if payload.len() > maximum {
        return Err(TransportError::message(format!(
            "frame length {} exceeds {maximum}",
            payload.len()
        )));
    }
    let length = u32::try_from(payload.len())
        .map_err(|_| TransportError::message("frame length does not fit in four bytes"))?;
    let prefix = length.to_be_bytes();
    let deadline = frame_transfer_deadline(payload.len());
    for (stage, mut remaining) in [
        ("write frame length", prefix.as_slice()),
        ("write frame body", payload),
    ] {
        while !remaining.is_empty() {
            let next = deadline.min(tokio::time::Instant::now() + STREAM_IDLE_TIMEOUT);
            let written = tokio::time::timeout_at(next, send.write(remaining))
                .await
                .map_err(|_| TransportError::message(format!("frame I/O timed out at {stage}")))?
                .map_err(|error| TransportError::from_display(stage, error))?;
            if written == 0 {
                return Err(TransportError::message(format!("no progress at {stage}")));
            }
            remaining = &remaining[written..];
        }
    }
    Ok(deadline)
}

async fn read_frame(recv: &mut iroh::endpoint::RecvStream) -> Result<Vec<u8>, TransportError> {
    read_frame_with_limit(recv, MAX_FRAME_BYTES, STREAM_IDLE_TIMEOUT).await
}

async fn read_frame_with_limit(
    recv: &mut iroh::endpoint::RecvStream,
    maximum: usize,
    start_timeout: Duration,
) -> Result<Vec<u8>, TransportError> {
    read_frame_from_reader(recv, maximum, start_timeout).await
}

async fn read_frame_from_reader<R: tokio::io::AsyncRead + Unpin>(
    recv: &mut R,
    maximum: usize,
    start_timeout: Duration,
) -> Result<Vec<u8>, TransportError> {
    use tokio::io::AsyncReadExt;

    let mut prefix = [0_u8; 4];
    tokio::time::timeout(start_timeout, recv.read_exact(&mut prefix))
        .await
        .map_err(|_| TransportError::message("frame I/O timed out waiting for frame length"))?
        .map_err(|error| TransportError::from_display("read frame length", error))?;
    let length = u32::from_be_bytes(prefix) as usize;
    if length > maximum {
        return Err(TransportError::message(format!(
            "declared frame length {length} exceeds {maximum}"
        )));
    }
    if length == 0 {
        return Ok(Vec::new());
    }
    let mut payload = Vec::new();
    let mut chunk = vec![0_u8; length.min(FRAME_READ_CHUNK_BYTES)];
    let deadline = frame_transfer_deadline(length);
    while payload.len() < length {
        let remaining = length - payload.len();
        let to_read = remaining.min(chunk.len());
        let next = deadline.min(tokio::time::Instant::now() + STREAM_IDLE_TIMEOUT);
        let received = tokio::time::timeout_at(next, recv.read(&mut chunk[..to_read]))
            .await
            .map_err(|_| TransportError::message("frame I/O timed out reading frame body"))?
            .map_err(|error| TransportError::from_display("read frame body", error))?;
        if received == 0 {
            return Err(TransportError::message(
                "stream ended before complete frame body",
            ));
        }
        let needed = payload.len() + received;
        if payload.capacity() < needed {
            let target_capacity = payload.capacity().saturating_mul(2).max(needed).min(length);
            payload.reserve_exact(target_capacity - payload.len());
        }
        payload.extend_from_slice(&chunk[..received]);
    }
    Ok(payload)
}

fn frame_transfer_deadline(bytes: usize) -> tokio::time::Instant {
    let seconds = bytes.div_ceil(TRANSFER_BUDGET_BYTES_PER_SECOND) as u64;
    let budget =
        Duration::from_secs(seconds.clamp(MIN_FRAME_TRANSFER_SECS, MAX_FRAME_TRANSFER_SECS));
    tokio::time::Instant::now() + budget
}

uniffi::setup_scaffolding!();

#[cfg(test)]
mod tests {
    use super::*;

    fn secret(byte: u8) -> Vec<u8> {
        vec![byte; 32]
    }

    #[test]
    fn stable_endpoint_id_comes_only_from_supplied_secret() {
        let first = endpoint_id_for_secret(secret(7)).unwrap();
        let second = endpoint_id_for_secret(secret(7)).unwrap();
        let different = endpoint_id_for_secret(secret(8)).unwrap();
        assert_eq!(first, second);
        assert_ne!(first, different);
    }

    #[test]
    fn rejects_invalid_secret_lengths() {
        assert!(endpoint_id_for_secret(vec![0; 31]).is_err());
        assert!(endpoint_id_for_secret(vec![0; 33]).is_err());
    }

    #[tokio::test]
    async fn loopback_echo_and_limits() {
        let server = start_endpoint(secret(1), REPOPROMPT_ALPN.to_vec(), false, 10)
            .await
            .unwrap();
        let client = start_endpoint(secret(2), REPOPROMPT_ALPN.to_vec(), false, 11)
            .await
            .unwrap();
        // Dropping a cancelled UniFFI-style accept future must abort its runtime task and release
        // the receiver lock so the next accept can proceed.
        assert!(
            tokio::time::timeout(Duration::from_millis(10), server.clone().accept())
                .await
                .is_err()
        );

        let address_json = server.snapshot().unwrap().address_json;
        assert!(
            client
                .clone()
                .connect(address_json.clone(), b"wrong-alpn".to_vec())
                .await
                .is_err()
        );
        let connection = client
            .clone()
            .connect(address_json, REPOPROMPT_ALPN.to_vec())
            .await
            .unwrap();
        let incoming = server.clone().accept().await.unwrap();
        assert_eq!(
            incoming.peer_endpoint_id,
            client.snapshot().unwrap().endpoint_id
        );
        assert_eq!(connection.generation(), 11);

        let payload = b"opaque echo".to_vec();
        assert_eq!(
            connection
                .clone()
                .send_frame(payload.clone())
                .await
                .unwrap(),
            payload
        );
        assert!(
            connection
                .clone()
                .send_frame(vec![0; MAX_FRAME_BYTES + 1])
                .await
                .is_err()
        );

        server.shutdown().await.unwrap();
        let peer_shutdown = tokio::time::timeout(
            Duration::from_secs(2),
            connection.clone().send_frame(b"after shutdown".to_vec()),
        )
        .await
        .expect("peer shutdown error must be bounded");
        assert!(peer_shutdown.is_err());
        connection.close();
        client.shutdown().await.unwrap();
    }

    #[tokio::test]
    async fn application_endpoint_surfaces_authenticated_request_and_response() {
        let server = start_application_endpoint(secret(9), REPOPROMPT_ALPN.to_vec(), false, 40)
            .await
            .unwrap();
        let client = start_endpoint(secret(10), REPOPROMPT_ALPN.to_vec(), false, 41)
            .await
            .unwrap();
        let connection = client
            .clone()
            .connect(
                server.snapshot().unwrap().address_json,
                REPOPROMPT_ALPN.to_vec(),
            )
            .await
            .unwrap();
        let payload = b"application request".to_vec();
        let send_task = tokio::spawn({
            let connection = connection.clone();
            let payload = payload.clone();
            async move { connection.send_frame(payload).await }
        });
        let request = server.clone().accept_request().await.unwrap();
        assert_eq!(
            request.peer_endpoint_id(),
            client.snapshot().unwrap().endpoint_id
        );
        assert_eq!(request.payload(), payload);
        request
            .respond(b"application response".to_vec())
            .await
            .unwrap();
        assert_eq!(
            send_task.await.unwrap().unwrap(),
            b"application response".to_vec()
        );
        connection.close();
        client.shutdown().await.unwrap();
        server.shutdown().await.unwrap();
    }

    #[tokio::test]
    async fn stalled_response_does_not_close_authenticated_connection() {
        let server = start_application_endpoint(secret(18), REPOPROMPT_ALPN.to_vec(), false, 50)
            .await
            .unwrap();
        let client = start_application_endpoint(secret(19), REPOPROMPT_ALPN.to_vec(), false, 51)
            .await
            .unwrap();
        let connection = client
            .clone()
            .connect(
                server.snapshot().unwrap().address_json,
                REPOPROMPT_ALPN.to_vec(),
            )
            .await
            .unwrap();
        let first = tokio::spawn(connection.clone().send_frame_with_response_timeout(
            b"stalled request".to_vec(),
            Duration::from_millis(150),
        ));
        let stalled = server.clone().accept_request().await.unwrap();
        let error = first.await.unwrap().unwrap_err();
        assert!(error.to_string().contains("waiting for frame length"));
        stalled.close();

        let second = tokio::spawn(connection.clone().send_frame(b"next request".to_vec()));
        let request = server.clone().accept_request().await.unwrap();
        assert_eq!(request.peer_endpoint_id(), stalled.peer_endpoint_id());
        request.respond(b"next response".to_vec()).await.unwrap();
        assert_eq!(second.await.unwrap().unwrap(), b"next response".to_vec());
        connection.close();
        client.shutdown().await.unwrap();
        server.shutdown().await.unwrap();
    }

    #[tokio::test]
    async fn response_body_can_continue_past_the_first_byte_deadline() {
        let server = start_application_endpoint(secret(28), REPOPROMPT_ALPN.to_vec(), false, 60)
            .await
            .unwrap();
        let client = start_application_endpoint(secret(29), REPOPROMPT_ALPN.to_vec(), false, 61)
            .await
            .unwrap();
        let connection = client
            .clone()
            .connect(
                server.snapshot().unwrap().address_json,
                REPOPROMPT_ALPN.to_vec(),
            )
            .await
            .unwrap();
        let response_start_budget = Duration::from_millis(500);
        let response = tokio::spawn(
            connection
                .clone()
                .send_frame_with_response_timeout(b"request".to_vec(), response_start_budget),
        );
        let request = server.clone().accept_request().await.unwrap();
        let (mut send, _permit) = request.take_response_state().unwrap();
        send.write_all(&6_u32.to_be_bytes()).await.unwrap();
        send.write_all(b"slow").await.unwrap();
        tokio::time::sleep(response_start_budget + Duration::from_millis(50)).await;
        send.write_all(b"ly").await.unwrap();
        send.finish().unwrap();
        assert_eq!(response.await.unwrap().unwrap(), b"slowly".to_vec());
        assert!(matches!(
            connection.path_summary().as_str(),
            "local_direct" | "internet_direct"
        ));
        connection.close();
        client.shutdown().await.unwrap();
        server.shutdown().await.unwrap();
    }

    #[tokio::test]
    async fn ten_thousand_framed_messages_do_not_corrupt() {
        let server = start_endpoint(secret(3), REPOPROMPT_ALPN.to_vec(), false, 20)
            .await
            .unwrap();
        let client = start_endpoint(secret(4), REPOPROMPT_ALPN.to_vec(), false, 21)
            .await
            .unwrap();
        let connection = client
            .clone()
            .connect(
                server.snapshot().unwrap().address_json,
                REPOPROMPT_ALPN.to_vec(),
            )
            .await
            .unwrap();
        let _ = server.clone().accept().await.unwrap();

        for sequence in 0_u32..10_000 {
            let payload = sequence.to_be_bytes().repeat(8);
            let echoed = connection
                .clone()
                .send_frame(payload.clone())
                .await
                .unwrap();
            assert_eq!(echoed, payload);
        }

        connection.close();
        client.shutdown().await.unwrap();
        server.shutdown().await.unwrap();
    }

    #[tokio::test]
    async fn invalid_addresses_are_bounded_errors() {
        let endpoint = start_endpoint(secret(5), REPOPROMPT_ALPN.to_vec(), false, 30)
            .await
            .unwrap();
        assert!(
            endpoint
                .clone()
                .connect("not-json".to_owned(), REPOPROMPT_ALPN.to_vec())
                .await
                .is_err()
        );
        endpoint.shutdown().await.unwrap();
    }

    #[test]
    fn is_local_ip_handles_ipv4_mapped_ipv6_addresses() {
        let local_addrs = [
            "127.0.0.1",
            "10.0.0.1",
            "172.16.0.1",
            "192.168.1.5",
            "169.254.1.1",
            "::1",
            "fc00::1",
            "fd12:3456:789a::1",
            "fe80::1",
            "::ffff:127.0.0.1",
            "::ffff:10.0.0.1",
            "::ffff:172.16.0.1",
            "::ffff:192.168.1.5",
            "::ffff:169.254.1.1",
        ];
        for raw in local_addrs {
            let addr: std::net::IpAddr = raw.parse().unwrap();
            assert!(
                is_local_ip(addr),
                "expected {raw} to be classified as local"
            );
        }

        let public_addrs = [
            "8.8.8.8",
            "1.1.1.1",
            "93.184.216.34",
            "2001:4860:4860::8888",
            "::ffff:8.8.8.8",
            "::ffff:1.1.1.1",
            "::ffff:93.184.216.34",
        ];
        for raw in public_addrs {
            let addr: std::net::IpAddr = raw.parse().unwrap();
            assert!(
                !is_local_ip(addr),
                "expected {raw} to be classified as non-local"
            );
        }
    }

    #[tokio::test]
    async fn incremental_frame_reader_handles_valid_truncated_and_oversized_frames() {
        use tokio::io::AsyncWriteExt;

        // 1. Empty frame.
        let mut empty_slice: &[u8] = &0_u32.to_be_bytes();
        let empty = read_frame_from_reader(&mut empty_slice, MAX_FRAME_BYTES, STREAM_IDLE_TIMEOUT)
            .await
            .unwrap();
        assert!(empty.is_empty());

        // 2. Valid small frame delivered in tiny chunks.
        let small_payload = b"incremental-small-frame".to_vec();
        let (mut writer, mut reader) = tokio::io::duplex(64);
        let writer_task = tokio::spawn({
            let small_payload = small_payload.clone();
            async move {
                writer
                    .write_all(&(small_payload.len() as u32).to_be_bytes())
                    .await
                    .unwrap();
                for chunk in small_payload.chunks(3) {
                    writer.write_all(chunk).await.unwrap();
                }
                writer.shutdown().await.unwrap();
            }
        });
        let read_small = read_frame_from_reader(&mut reader, MAX_FRAME_BYTES, STREAM_IDLE_TIMEOUT)
            .await
            .unwrap();
        writer_task.await.unwrap();
        assert_eq!(read_small, small_payload);

        // 3. Valid large frame spanning multiple read chunks.
        let large_len = FRAME_READ_CHUNK_BYTES * 12 + 333;
        let large_payload: Vec<u8> = (0..large_len).map(|i| (i % 251) as u8).collect();
        let (mut writer, mut reader) = tokio::io::duplex(8 * 1024);
        let writer_task = tokio::spawn({
            let large_payload = large_payload.clone();
            async move {
                writer
                    .write_all(&(large_payload.len() as u32).to_be_bytes())
                    .await
                    .unwrap();
                writer.write_all(&large_payload).await.unwrap();
                writer.shutdown().await.unwrap();
            }
        });
        let read_large =
            read_frame_from_reader(&mut reader, MAX_RESPONSE_FRAME_BYTES, STREAM_IDLE_TIMEOUT)
                .await
                .unwrap();
        writer_task.await.unwrap();
        assert_eq!(read_large, large_payload);
        assert_eq!(read_large.capacity(), large_len);

        // 4. Truncated EOF claiming 8 MiB with 0 body bytes fails cleanly without OOM.
        let claimed_8mib = (MAX_RESPONSE_FRAME_BYTES as u32).to_be_bytes();
        let mut truncated_8mib: &[u8] = &claimed_8mib;
        let err = read_frame_from_reader(
            &mut truncated_8mib,
            MAX_RESPONSE_FRAME_BYTES,
            STREAM_IDLE_TIMEOUT,
        )
        .await
        .unwrap_err();
        assert!(
            err.to_string()
                .contains("stream ended before complete frame body")
        );

        // 5. Truncated EOF claiming 4 GiB with a 16-byte partial body must not pre-allocate 4 GiB.
        let mut huge_truncated = Vec::from(u32::MAX.to_be_bytes());
        huge_truncated.extend_from_slice(&[0xAB; 16]);
        let mut huge_slice: &[u8] = &huge_truncated;
        let err = read_frame_from_reader(&mut huge_slice, u32::MAX as usize, STREAM_IDLE_TIMEOUT)
            .await
            .unwrap_err();
        assert!(
            err.to_string()
                .contains("stream ended before complete frame body")
        );

        // 6. Oversized frame rejection before reading body.
        let oversized = ((MAX_FRAME_BYTES + 1) as u32).to_be_bytes();
        let mut oversized_slice: &[u8] = &oversized;
        let err =
            read_frame_from_reader(&mut oversized_slice, MAX_FRAME_BYTES, STREAM_IDLE_TIMEOUT)
                .await
                .unwrap_err();
        assert!(err.to_string().contains("exceeds"));
    }

    #[tokio::test]
    async fn stream_saturation_backpressure_waits_for_permit_and_times_out_when_saturated() {
        let server = start_application_endpoint(secret(31), REPOPROMPT_ALPN.to_vec(), false, 70)
            .await
            .unwrap();
        let client = start_application_endpoint(secret(32), REPOPROMPT_ALPN.to_vec(), false, 71)
            .await
            .unwrap();
        let connection = client
            .clone()
            .connect(
                server.snapshot().unwrap().address_json,
                REPOPROMPT_ALPN.to_vec(),
            )
            .await
            .unwrap();

        // Saturate all MAX_CONCURRENT_STREAMS (8) permits.
        let mut active_sends = Vec::with_capacity(MAX_CONCURRENT_STREAMS);
        for index in 0..MAX_CONCURRENT_STREAMS {
            let conn = connection.clone();
            active_sends.push(tokio::spawn(async move {
                conn.send_frame(format!("req-{index}").into_bytes()).await
            }));
        }
        let mut active_requests = Vec::with_capacity(MAX_CONCURRENT_STREAMS);
        for _ in 0..MAX_CONCURRENT_STREAMS {
            active_requests.push(server.clone().accept_request().await.unwrap());
        }

        // 9th concurrent request waits for a permit instead of failing immediately.
        let ninth_ok = tokio::spawn(connection.clone().send_frame_with_timeouts(
            b"req-9-ok".to_vec(),
            RESPONSE_START_TIMEOUT,
            Duration::from_secs(2),
        ));
        tokio::time::sleep(Duration::from_millis(60)).await;
        assert!(
            !ninth_ok.is_finished(),
            "9th concurrent request should wait for backpressure rather than fail immediately"
        );

        // Free one permit by responding to the first active request.
        let first_req = active_requests.remove(0);
        let first_reply = first_req.payload();
        first_req.respond(first_reply).await.unwrap();

        // 9th request should now be accepted and succeed.
        let ninth_req =
            tokio::time::timeout(Duration::from_secs(2), server.clone().accept_request())
                .await
                .expect("9th request should reach server once a permit frees")
                .unwrap();
        assert_eq!(ninth_req.payload(), b"req-9-ok".to_vec());
        ninth_req.respond(b"resp-9-ok".to_vec()).await.unwrap();
        assert_eq!(ninth_ok.await.unwrap().unwrap(), b"resp-9-ok".to_vec());

        // Re-saturate to 8 active streams and verify a 9th request times out when saturated.
        let eighth_send = tokio::spawn(connection.clone().send_frame(b"req-refill".to_vec()));
        let eighth_req = server.clone().accept_request().await.unwrap();
        active_requests.push(eighth_req);
        active_sends.push(eighth_send);

        let timeout_err = connection
            .clone()
            .send_frame_with_timeouts(
                b"req-9-timeout".to_vec(),
                RESPONSE_START_TIMEOUT,
                Duration::from_millis(150),
            )
            .await
            .unwrap_err();
        assert!(
            timeout_err
                .to_string()
                .contains("timed out waiting for an available stream slot"),
            "unexpected error: {timeout_err}"
        );

        // Clean up all active requests and verify every send completed cleanly.
        for req in active_requests {
            let reply = req.payload();
            req.respond(reply).await.unwrap();
        }
        for send_task in active_sends {
            send_task.await.unwrap().unwrap();
        }

        connection.close();
        client.shutdown().await.unwrap();
        server.shutdown().await.unwrap();
    }

    #[tokio::test]
    async fn incoming_request_releases_permit_on_drop_close_and_shutdown() {
        let server = start_application_endpoint(secret(41), REPOPROMPT_ALPN.to_vec(), false, 80)
            .await
            .unwrap();
        let client = start_application_endpoint(secret(42), REPOPROMPT_ALPN.to_vec(), false, 81)
            .await
            .unwrap();
        let connection = client
            .clone()
            .connect(
                server.snapshot().unwrap().address_json,
                REPOPROMPT_ALPN.to_vec(),
            )
            .await
            .unwrap();

        // Saturate all 8 concurrent streams on the server.
        let mut send_tasks = Vec::with_capacity(MAX_CONCURRENT_STREAMS);
        for index in 0..MAX_CONCURRENT_STREAMS {
            let conn = connection.clone();
            send_tasks.push(tokio::spawn(async move {
                conn.send_frame(format!("drop-{index}").into_bytes()).await
            }));
        }
        let mut requests = Vec::with_capacity(MAX_CONCURRENT_STREAMS);
        for _ in 0..MAX_CONCURRENT_STREAMS {
            requests.push(server.clone().accept_request().await.unwrap());
        }

        // Explicitly close the first request and confirm duplicate respond fails.
        let closed_request = requests.remove(0);
        closed_request.close();
        let already_completed = closed_request
            .respond(b"too-late".to_vec())
            .await
            .unwrap_err();
        assert!(
            already_completed
                .to_string()
                .contains("request already completed")
        );

        // Drop the remaining 7 requests without calling respond() or close().
        drop(requests);

        // Every client send_frame must observe stream reset promptly rather than waiting 30s.
        for task in send_tasks {
            let outcome = tokio::time::timeout(Duration::from_secs(2), task)
                .await
                .expect("dropping IncomingRequest must reset the stream promptly")
                .unwrap();
            assert!(outcome.is_err());
        }

        // All 8 permits must be available again: 8 fresh concurrent RPCs must succeed.
        let mut fresh_sends = Vec::with_capacity(MAX_CONCURRENT_STREAMS);
        for index in 0..MAX_CONCURRENT_STREAMS {
            let conn = connection.clone();
            fresh_sends.push(tokio::spawn(async move {
                conn.send_frame(format!("fresh-{index}").into_bytes()).await
            }));
        }
        let mut fresh_requests = Vec::with_capacity(MAX_CONCURRENT_STREAMS);
        for _ in 0..MAX_CONCURRENT_STREAMS {
            fresh_requests.push(
                tokio::time::timeout(Duration::from_secs(2), server.clone().accept_request())
                    .await
                    .expect("all server stream permits should be released after drop/close")
                    .unwrap(),
            );
        }
        for req in fresh_requests {
            let reply = req.payload();
            req.respond(reply).await.unwrap();
        }
        for task in fresh_sends {
            assert!(task.await.unwrap().is_ok());
        }

        // Hold an open request across endpoint shutdown and confirm shutdown is bounded and clean.
        let pending_send = tokio::spawn(connection.clone().send_frame(b"during-shutdown".to_vec()));
        let pending_request = server.clone().accept_request().await.unwrap();
        tokio::time::timeout(Duration::from_secs(2), server.shutdown())
            .await
            .expect("endpoint shutdown must complete cleanly")
            .unwrap();
        drop(pending_request);
        let pending_result = tokio::time::timeout(Duration::from_secs(2), pending_send)
            .await
            .expect("client send must terminate promptly after server shutdown")
            .unwrap();
        assert!(pending_result.is_err());

        connection.close();
        client.shutdown().await.unwrap();
    }
}
