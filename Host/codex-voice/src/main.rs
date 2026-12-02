use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context, Result, bail, ensure};
use codex_api::{
    AuthError, AuthProvider, Provider, RealtimeCallClient, RealtimeContextAppendChannel,
    RealtimeEventParser, RealtimeOutputModality, RealtimeSessionConfig, RealtimeSessionMode,
    RealtimeTranscriptState, RealtimeWebsocketClient, ReqwestTransport, RetryConfig,
    build_realtime_thread_headers,
};
use codex_http_client::{
    ClientRouteClass, HttpClientBuilder, HttpClientFactory, OutboundProxyPolicy,
};
use codex_protocol::protocol::{RealtimeEvent, RealtimeVoice};
use http::{HeaderMap, HeaderValue, header::AUTHORIZATION};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::io::{self, AsyncBufRead, AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::time::timeout;
use uuid::Uuid;

const BACKEND: &str = "https://chatgpt.com/backend-api/codex";
const MAX_FRAME: usize = 128 * 1024;

#[derive(Deserialize)]
struct Start {
    offer: String,
    chat: String,
    voice: Option<RealtimeVoice>,
    access: String,
    account: String,
}

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum Command {
    Speak { text: String },
    Close,
}

struct Subscription {
    authorization: HeaderValue,
    account: HeaderValue,
}

impl AuthProvider for Subscription {
    fn add_auth_headers(&self, headers: &mut HeaderMap) -> Result<(), AuthError> {
        headers.insert(AUTHORIZATION, self.authorization.clone());
        headers.insert("chatgpt-account-id", self.account.clone());
        Ok(())
    }
}

async fn read_frame<T: serde::de::DeserializeOwned>(
    input: &mut (impl AsyncBufRead + Unpin),
) -> Result<Option<T>> {
    let mut frame = Vec::new();
    loop {
        let available = input.fill_buf().await?;
        if available.is_empty() {
            ensure!(frame.is_empty(), "truncated frame");
            return Ok(None);
        }
        let newline = available.iter().position(|byte| *byte == b'\n');
        let size = newline.map_or(available.len(), |index| index + 1);
        ensure!(frame.len() + size <= MAX_FRAME, "frame too large");
        frame.extend_from_slice(&available[..size]);
        input.consume(size);
        if newline.is_some() {
            return Ok(Some(serde_json::from_slice(&frame)?));
        }
    }
}

async fn send(value: Value) -> Result<()> {
    let mut stdout = io::stdout();
    let mut frame = serde_json::to_vec(&value)?;
    frame.push(b'\n');
    stdout.write_all(&frame).await?;
    stdout.flush().await?;
    Ok(())
}

async fn run() -> Result<()> {
    let mut stdin = BufReader::new(io::stdin());
    let start: Start = read_frame(&mut stdin)
        .await?
        .context("start frame required")?;
    ensure!(
        start.offer.starts_with("v=0") && start.offer.len() <= 65536,
        "invalid offer"
    );
    ensure!(
        !start.chat.is_empty() && start.chat.len() <= 256,
        "invalid chat"
    );

    let mut authorization = HeaderValue::from_str(&format!("Bearer {}", start.access))?;
    authorization.set_sensitive(true);
    let mut account = HeaderValue::from_str(&start.account)?;
    account.set_sensitive(true);
    let auth = Arc::new(Subscription {
        authorization,
        account,
    });

    let provider = Provider {
        name: "OpenAI".into(),
        base_url: BACKEND.into(),
        query_params: None,
        headers: HeaderMap::new(),
        retry: RetryConfig {
            max_attempts: 0,
            base_delay: Duration::from_millis(250),
            retry_429: false,
            retry_5xx: false,
            retry_transport: false,
        },
        stream_idle_timeout: Duration::from_secs(300),
    };
    let factory = HttpClientFactory::new(OutboundProxyPolicy::ReqwestDefault)
        .with_sensitive_header_protection();
    let client = HttpClientBuilder::new()
        .without_redirects()
        .without_request_logging()
        .build_respecting_outbound_proxy_policy(
            &factory,
            &provider.url_for_path("realtime/calls"),
            ClientRouteClass::Api,
        )?;
    let thread = Uuid::new_v5(
        &Uuid::NAMESPACE_URL,
        format!("riptide:hermes:{}", start.chat).as_bytes(),
    )
    .to_string();
    let mut headers = build_realtime_thread_headers(thread.clone(), thread.clone(), None);
    headers.insert("openai-alpha", HeaderValue::from_static("quicksilver=v2"));
    headers.insert("x-session-id", HeaderValue::from_str(&thread)?);
    headers.insert(
        "voice-session-id",
        HeaderValue::from_str(&Uuid::new_v4().to_string())?,
    );
    headers.insert("originator", HeaderValue::from_static("riptide"));

    let mut instructions = codex_prompts::BACKEND_PROMPT
        .trim_end()
        .replace("{{ user_first_name }}", "there");
    instructions.push_str(concat!(
        "\n\nThis call belongs to the Hermes chat the user already has open. The agent handling the chat is Hermes. ",
        "Use the client handoff for questions about that chat, actions, and follow-ups about ongoing work. ",
        "Wait for Hermes's reply before speaking about those requests. Hermes owns tool and clarification approvals.",
    ));
    let setup = RealtimeSessionConfig {
        instructions,
        initial_items: Vec::new(),
        delegation_ack_filler: None,
        model: Some("gpt-live-1.1-codex".into()),
        voice: start.voice,
        session_id: Some(thread),
        event_parser: RealtimeEventParser::FramelessBidi,
        session_mode: RealtimeSessionMode::Conversational,
        output_modality: RealtimeOutputModality::Audio,
    };

    let call = timeout(
        Duration::from_secs(30),
        RealtimeCallClient::new(
            ReqwestTransport::from_http_client(client),
            provider.clone(),
            auth.clone(),
        )
        .create_with_session_and_headers(start.offer, setup.clone(), headers.clone()),
    )
    .await?
    .context("create call")?;
    ensure!(
        !call.sdp.contains(&start.access) && !call.sdp.contains(&start.account),
        "invalid answer"
    );
    send(json!({"type": "started", "sdp": call.sdp, "id": call.call_id})).await?;

    let connection = timeout(
        Duration::from_secs(20),
        RealtimeWebsocketClient::new(provider, factory)
            .with_auth(auth)
            .connect_existing_call_sideband(
                setup,
                &call.call_id,
                headers,
                HeaderMap::new(),
                RealtimeTranscriptState::default(),
            ),
    )
    .await?
    .context("attach sideband")?;
    let writer = connection
        .writer()
        .with_context_append_channel(RealtimeContextAppendChannel::Speakable);
    let events = connection.events();
    // Frame reads keep their buffer when the event side of select wakes first.
    let mut commands = stdin.lines();
    loop {
        tokio::select! {
            line = commands.next_line() => {
                let Some(line) = line? else { break };
                ensure!(line.len() <= MAX_FRAME, "command too large");
                match serde_json::from_str::<Command>(&line)? {
                    Command::Speak { text } if !text.is_empty() && text.len() <= 3960 => {
                        writer.send_standalone_handoff("codex".into(), text).await?;
                    }
                    Command::Close => break,
                    _ => bail!("invalid speech"),
                }
            }
            event = events.next_event() => {
                match event? {
                    Some(RealtimeEvent::InputTranscriptDone(turn)) => {
                        send(json!({"type": "utterance", "text": turn.text})).await?;
                    }
                    Some(RealtimeEvent::OutputTranscriptDone(turn)) => {
                        send(json!({"type": "reply", "text": turn.text})).await?;
                    }
                    Some(RealtimeEvent::Error(_)) => bail!("sideband rejected command"),
                    None => break,
                    _ => {}
                }
            }
        }
    }
    let _ = timeout(Duration::from_secs(2), writer.close()).await;
    Ok(())
}

#[tokio::main(flavor = "current_thread")]
async fn main() {
    if std::env::args().nth(1).as_deref() == Some("--version") {
        println!("riptide-codex-voice 0.1.0");
        return;
    }
    if run().await.is_err() {
        // Provider and parser errors can contain credentials or transcript text.
        let _ = send(json!({"type": "error"})).await;
        std::process::exit(1);
    }
}
