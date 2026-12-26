use std::net::{IpAddr, Ipv4Addr};
use std::path::PathBuf;

use anyhow::{Context, Result, bail};
use serde::Deserialize;
use serde::de::DeserializeOwned;
use tokio::process::Command;

pub struct Tailnet {
    pub(crate) binary: PathBuf,
    pub(crate) user: u64,
    pub(crate) name: String,
}

#[derive(Deserialize)]
struct Status {
    #[serde(rename = "Self")]
    me: Node,
}

#[derive(Deserialize)]
struct Node {
    #[serde(rename = "UserID")]
    user: u64,
    #[serde(rename = "HostName")]
    name: String,
    #[serde(rename = "TailscaleIPs")]
    addresses: Vec<IpAddr>,
}

#[derive(Deserialize)]
struct Whois {
    #[serde(rename = "Node")]
    node: Peer,
    #[serde(rename = "UserProfile")]
    profile: Profile,
}

#[derive(Deserialize)]
struct Peer {
    #[serde(rename = "Tags", default)]
    tags: Vec<String>,
}

#[derive(Deserialize)]
struct Profile {
    #[serde(rename = "ID")]
    id: u64,
}

impl Tailnet {
    pub async fn local(binary: PathBuf) -> Result<(Self, Ipv4Addr)> {
        let status: Status = ask(&binary, &["status", "--json", "--peers=false"]).await?;
        let address = status
            .me
            .addresses
            .iter()
            .find_map(|address| match address {
                IpAddr::V4(v4) => Some(*v4),
                IpAddr::V6(_) => None,
            })
            .context("this machine has no Tailscale IPv4 address")?;
        let tailnet = Self {
            binary,
            user: status.me.user,
            name: status.me.name,
        };
        Ok((tailnet, address))
    }

    pub async fn admits(&self, peer: IpAddr) -> bool {
        let peer = peer.to_canonical().to_string();
        match ask::<Whois>(&self.binary, &["whois", "--json", &peer]).await {
            Ok(whois) if !whois.node.tags.is_empty() => {
                tracing::warn!("{peer} is a tagged device: {}", whois.node.tags.join(", "));
                false
            }
            Ok(whois) if whois.profile.id == self.user => true,
            Ok(whois) => {
                tracing::warn!("{peer} belongs to Tailscale user {}", whois.profile.id);
                false
            }
            Err(error) => {
                tracing::warn!("whois {peer}: {error:#}");
                false
            }
        }
    }
}

async fn ask<T: DeserializeOwned>(binary: &PathBuf, args: &[&str]) -> Result<T> {
    let output = Command::new(binary)
        .args(args)
        .output()
        .await
        .with_context(|| format!("running {}", binary.display()))?;
    if !output.status.success() {
        bail!(
            "{} {}: {}",
            binary.display(),
            args.join(" "),
            String::from_utf8_lossy(&output.stderr).trim()
        );
    }
    serde_json::from_slice(&output.stdout).context("reading tailscale's answer")
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    pub fn stand_in() -> PathBuf {
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("stand-in/tailscale")
    }

    #[tokio::test]
    async fn reads_the_owner_name_and_ipv4_address_of_this_machine() {
        let (tailnet, address) = Tailnet::local(stand_in()).await.unwrap();

        assert_eq!(tailnet.user, 1);
        assert_eq!(tailnet.name, "desktop");
        assert_eq!(address, Ipv4Addr::LOCALHOST);
    }

    #[tokio::test]
    async fn admits_a_device_of_its_own_user() {
        let (tailnet, _) = Tailnet::local(stand_in()).await.unwrap();

        assert!(tailnet.admits("127.0.0.1".parse().unwrap()).await);
    }

    #[tokio::test]
    async fn refuses_a_device_of_another_user() {
        let (tailnet, _) = Tailnet::local(stand_in()).await.unwrap();

        assert!(!tailnet.admits("127.0.0.2".parse().unwrap()).await);
    }

    #[tokio::test]
    async fn refuses_a_tagged_device_even_when_its_user_matches() {
        let (tailnet, _) = Tailnet::local(stand_in()).await.unwrap();

        assert!(!tailnet.admits("127.0.0.3".parse().unwrap()).await);
    }

    #[tokio::test]
    async fn refuses_an_address_outside_the_tailnet() {
        let (tailnet, _) = Tailnet::local(stand_in()).await.unwrap();

        assert!(!tailnet.admits("8.8.8.8".parse().unwrap()).await);
    }

    #[tokio::test]
    async fn sees_an_ipv4_peer_behind_a_mapped_address() {
        let (tailnet, _) = Tailnet::local(stand_in()).await.unwrap();

        assert!(tailnet.admits("::ffff:127.0.0.1".parse().unwrap()).await);
    }
}
