mod archive;
mod context;
mod daemon;
mod images;
mod live;
mod names;
mod pairing;
mod peers;
mod pi;
mod protocol;
mod recall;
mod server;
mod sidecar;
mod store;
mod stt;
mod tailnet;

use std::net::SocketAddrV4;
use std::path::PathBuf;
use std::sync::Arc;

use anyhow::{Context, Result};
use clap::{Parser, Subcommand};
use tokio::net::TcpListener;

use crate::daemon::Daemon;
use crate::stt::Stt;
use crate::tailnet::Tailnet;

#[derive(Parser)]
#[command(
    version,
    about = "Drives Pi sessions for the Pigeon app over Tailscale"
)]
struct Args {
    #[command(subcommand)]
    command: Option<Command>,
    #[arg(long, global = true, env = "PIGEON_PORT", default_value_t = 8780)]
    port: u16,
    #[arg(long, env = "PIGEON_PI", default_value = "pi")]
    pi: PathBuf,
    #[arg(
        long,
        global = true,
        env = "PIGEON_TAILSCALE",
        default_value = "tailscale"
    )]
    tailscale: PathBuf,
    #[arg(long, env = "PIGEON_SOCKET")]
    socket: Option<PathBuf>,
    #[arg(long, env = "PIGEON_TRASH", default_value = "trash")]
    trash: PathBuf,
    #[arg(long, env = "PI_CODING_AGENT_SESSION_DIR")]
    session_dir: Option<PathBuf>,
    #[arg(long, env = "PIGEON_STT_URL")]
    stt_url: Option<String>,
    #[arg(long, env = "PIGEON_STT_MODEL", default_value = "whisper-1")]
    stt_model: String,
    #[arg(long, env = "PIGEON_STT_API_KEY_FILE", requires = "stt_url")]
    stt_api_key_file: Option<PathBuf>,
    #[arg(long, env = "PIGEON_STT_FIELDS", requires = "stt_url")]
    stt_fields: Option<String>,
}

#[derive(Subcommand)]
enum Command {
    #[command(about = "Shows the QR code that pairs the Pigeon app with this computer")]
    Pair,
}

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "info,whisper_rs=warn".into()),
        )
        .init();
    let args = Args::parse();
    if let Some(Command::Pair) = args.command {
        let (tailnet, address) = Tailnet::local(args.tailscale).await?;
        let link = pairing::link(&tailnet.name, SocketAddrV4::new(address, args.port));
        print!("{}", pairing::code(&link)?);
        return Ok(());
    }
    whisper_rs::install_logging_hooks();
    let socket = args
        .socket
        .or_else(|| dirs::runtime_dir().map(|dir| dir.join("pigeon.sock")))
        .context("no XDG_RUNTIME_DIR for the terminal socket; set --socket")?;
    let daemon = Daemon::new(
        args.pi,
        args.session_dir,
        socket.clone(),
        args.trash,
        Stt::new(
            args.stt_url,
            args.stt_model,
            args.stt_api_key_file,
            args.stt_fields,
        )?,
    )?;
    let (tailnet, address) = Tailnet::local(args.tailscale).await?;
    let listener = TcpListener::bind((address, args.port))
        .await
        .with_context(|| format!("listening on {address}:{}", args.port))?;
    tracing::info!("listening on ws://{address}:{}", args.port);
    let terminals = server::listen_for_terminals(&socket)?;
    tracing::info!("listening for terminals on {}", socket.display());
    let daemon = Arc::new(daemon);
    tokio::join!(
        server::serve(listener, Arc::new(tailnet), daemon.clone()),
        server::bridge(terminals, daemon),
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pair_takes_the_port_and_tailscale_after_the_subcommand() {
        let args = Args::try_parse_from(["pigeond", "pair", "--port", "9000", "--tailscale", "ts"])
            .unwrap();

        assert!(matches!(args.command, Some(Command::Pair)));
        assert_eq!(args.port, 9000);
        assert_eq!(args.tailscale, PathBuf::from("ts"));
    }

    #[test]
    fn a_transcription_key_or_fields_without_a_transcription_url_are_refused() {
        let key = Args::try_parse_from(["pigeond", "--stt-api-key-file", "key"]);
        let fields = Args::try_parse_from(["pigeond", "--stt-fields", "language=en"]);

        assert!(key.is_err());
        assert!(fields.is_err());
    }
}
