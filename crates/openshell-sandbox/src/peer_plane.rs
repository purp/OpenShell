// SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// SPDX-License-Identifier: Apache-2.0

//! Experimental peer plane for scheduler-launched training (brokered-openshell
//! prototype; not an upstream `OpenShell` feature).
//!
//! Training ranks exchange NCCL bootstrap, gloo and `PyTorch` `TCPStore` traffic
//! with ranks on other nodes. The ordinary broker confines every workload INET
//! socket to loopback and relays external connections through the supervisor,
//! which cannot accept peer connections and is too slow for bulk transfer.
//!
//! A trusted launcher may supply a peer-plane file before the workload starts.
//! TCP sockets that bind a listed local address, or connect to a listed peer
//! network on an allowed port, are replaced by unconfined native sockets. The
//! checks here are a second layer only: an external kernel fence attached to
//! the job's cgroup is the authoritative enforcement for peer reach.

use std::net::{IpAddr, Ipv4Addr, SocketAddr, SocketAddrV4};
use std::ops::RangeInclusive;
use std::sync::{Arc, OnceLock};

use ipnet::IpNet;
use serde::Deserialize;

/// Lowest port the peer range may start at; well-known services stay excluded.
const MINIMUM_PORT: u16 = 1024;
/// Shortest IPv4 and IPv6 prefixes accepted for a peer network.
const MINIMUM_V4_PREFIX: u8 = 8;
const MINIMUM_V6_PREFIX: u8 = 32;
/// The runtime's default DNS relay.
///
/// Resolvers cannot name a port, so every relay uses port 53; only the
/// loopback address can change.
pub const DEFAULT_DNS_RELAY: SocketAddr =
    SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::new(127, 0, 0, 53), 53));

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct PeerPlaneFile {
    version: u32,
    local_addresses: Vec<IpAddr>,
    peer_networks: Vec<String>,
    port_range: PortRangeFile,
    #[serde(default)]
    listen_ports: Vec<u16>,
    /// Per-runtime DNS relay address, so several runtimes can share one
    /// network namespace (one runtime per rank). Defaults to 127.0.0.53.
    #[serde(default)]
    dns_relay_address: Option<Ipv4Addr>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct PortRangeFile {
    start: u16,
    end: u16,
}

/// Validated peer-plane configuration.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PeerPlane {
    local_addresses: Vec<IpAddr>,
    peer_networks: Vec<IpNet>,
    ports: RangeInclusive<u16>,
    listen_ports: Vec<u16>,
    dns_relay: Option<SocketAddr>,
    digest: String,
}

impl PeerPlane {
    /// Parse and validate a version 1 peer-plane document.
    ///
    /// # Errors
    ///
    /// Returns a description of the first invalid field. Unknown fields,
    /// loopback, unspecified or multicast addresses, overly broad networks and
    /// ports below 1024 are rejected rather than ignored.
    pub fn from_bytes(bytes: &[u8]) -> Result<Self, String> {
        let file: PeerPlaneFile =
            serde_json::from_slice(bytes).map_err(|error| format!("parse peer plane: {error}"))?;
        if file.version != 1 {
            return Err(format!("unsupported peer plane version {}", file.version));
        }
        if file.local_addresses.is_empty() {
            return Err("peer plane needs at least one local address".into());
        }
        let local_addresses = file
            .local_addresses
            .into_iter()
            .map(|address| address.to_canonical())
            .collect::<Vec<_>>();
        for address in &local_addresses {
            if !is_routable_unicast(*address) {
                return Err(format!(
                    "peer plane local address {address} is not routable unicast"
                ));
            }
        }
        if file.peer_networks.is_empty() {
            return Err("peer plane needs at least one peer network".into());
        }
        let mut peer_networks = Vec::with_capacity(file.peer_networks.len());
        for value in &file.peer_networks {
            let network: IpNet = value
                .parse()
                .map_err(|error| format!("peer network {value}: {error}"))?;
            let network = network.trunc();
            let minimum = match network {
                IpNet::V4(_) => MINIMUM_V4_PREFIX,
                IpNet::V6(_) => MINIMUM_V6_PREFIX,
            };
            if network.prefix_len() < minimum {
                return Err(format!("peer network {network} is broader than /{minimum}"));
            }
            if !is_routable_unicast(network.network()) {
                return Err(format!("peer network {network} is not routable unicast"));
            }
            peer_networks.push(network);
        }
        let PortRangeFile { start, end } = file.port_range;
        if start < MINIMUM_PORT || start > end {
            return Err(format!(
                "peer port range {start}-{end} must start at {MINIMUM_PORT} or above and be ordered"
            ));
        }
        for port in &file.listen_ports {
            if *port < MINIMUM_PORT {
                return Err(format!("peer listen port {port} is below {MINIMUM_PORT}"));
            }
        }
        let dns_relay = match file.dns_relay_address {
            None => None,
            Some(address)
                if address.is_loopback()
                    && address.octets()[3] != 0
                    && address.octets()[3] != 255
                    && address != Ipv4Addr::LOCALHOST =>
            {
                Some(SocketAddr::V4(SocketAddrV4::new(address, 53)))
            }
            Some(address) => {
                return Err(format!(
                    "DNS relay address {address} must be a loopback address other than 127.0.0.1"
                ));
            }
        };
        let digest = openshell_crypto::sha256(bytes)
            .map(hex::encode)
            .map_err(|error| format!("digest peer plane: {error}"))?;
        Ok(Self {
            local_addresses,
            peer_networks,
            ports: start..=end,
            listen_ports: file.listen_ports,
            dns_relay,
            digest,
        })
    }

    /// Whether a TCP `bind` to `local` creates a peer socket.
    ///
    /// A listed local address may bind port 0 (kernel-chosen), a port in the
    /// peer range, or a listen port. The unspecified address may bind only a
    /// listen port, which covers a `TCPStore` listening on all interfaces.
    #[must_use]
    pub fn allows_bind(&self, local: SocketAddr) -> bool {
        let address = local.ip().to_canonical();
        let port = local.port();
        if self.local_addresses.contains(&address) {
            return port == 0 || self.allows_port(port);
        }
        address.is_unspecified() && self.listen_ports.contains(&port)
    }

    /// Whether a TCP `connect` to `destination` is peer traffic.
    #[must_use]
    pub fn allows_connect(&self, destination: SocketAddr) -> bool {
        let address = destination.ip().to_canonical();
        is_routable_unicast(address)
            && self.allows_port(destination.port())
            && self
                .peer_networks
                .iter()
                .any(|network| network.contains(&address))
    }

    /// Whether every port the kernel may pick for an ephemeral bind lies in
    /// the peer range. A listener bound to port 0 must be reachable by peers.
    #[must_use]
    pub fn covers_ephemeral_range(&self, low: u16, high: u16) -> bool {
        low <= high && self.ports.contains(&low) && self.ports.contains(&high)
    }

    /// The configured DNS relay, if this runtime must not use the default.
    #[must_use]
    pub fn dns_relay(&self) -> Option<SocketAddr> {
        self.dns_relay
    }

    /// SHA-256 of the exact configuration bytes, for evidence.
    #[must_use]
    pub fn digest(&self) -> &str {
        &self.digest
    }

    /// Human-readable summary for startup evidence.
    #[must_use]
    pub fn summary(&self) -> String {
        format!(
            "local={:?} peers={:?} ports={}-{} listen={:?} dns_relay={} sha256={}",
            self.local_addresses,
            self.peer_networks,
            self.ports.start(),
            self.ports.end(),
            self.listen_ports,
            self.dns_relay.unwrap_or(DEFAULT_DNS_RELAY),
            self.digest
        )
    }

    fn allows_port(&self, port: u16) -> bool {
        self.ports.contains(&port) || self.listen_ports.contains(&port)
    }
}

fn is_routable_unicast(address: IpAddr) -> bool {
    !(address.is_loopback()
        || address.is_unspecified()
        || address.is_multicast()
        || matches!(address, IpAddr::V4(v4) if v4.is_broadcast()))
}

/// Parse `/proc/sys/net/ipv4/ip_local_port_range` content.
///
/// # Errors
///
/// Returns an error for anything other than two ordered port numbers.
pub fn parse_local_port_range(text: &str) -> Result<(u16, u16), String> {
    let mut fields = text.split_whitespace();
    let (Some(low), Some(high), None) = (fields.next(), fields.next(), fields.next()) else {
        return Err(format!("unexpected ip_local_port_range content {text:?}"));
    };
    let low = low.parse::<u16>().map_err(|error| error.to_string())?;
    let high = high.parse::<u16>().map_err(|error| error.to_string())?;
    if low > high {
        return Err(format!("ip_local_port_range {low}-{high} is not ordered"));
    }
    Ok((low, high))
}

static INSTALLED: OnceLock<Arc<PeerPlane>> = OnceLock::new();

/// Install the process-wide peer plane before the broker starts.
///
/// # Errors
///
/// Fails if a peer plane was already installed.
pub fn install(plane: PeerPlane) -> Result<(), String> {
    INSTALLED
        .set(Arc::new(plane))
        .map_err(|_| "peer plane is already installed".to_string())
}

/// The installed peer plane, if the launcher supplied one.
#[must_use]
pub fn installed() -> Option<Arc<PeerPlane>> {
    INSTALLED.get().cloned()
}

/// The DNS relay this runtime binds and its startup probes use.
#[must_use]
pub fn effective_dns_relay() -> SocketAddr {
    installed()
        .and_then(|plane| plane.dns_relay())
        .unwrap_or(DEFAULT_DNS_RELAY)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn plane(json: &str) -> Result<PeerPlane, String> {
        PeerPlane::from_bytes(json.as_bytes())
    }

    const VALID: &str = r#"{
        "version": 1,
        "local_addresses": ["10.0.0.5"],
        "peer_networks": ["10.0.0.0/24", "fd00:1::/64"],
        "port_range": {"start": 40000, "end": 49999},
        "listen_ports": [29500]
    }"#;

    #[test]
    fn valid_plane_decides_bind_and_connect() {
        let plane = plane(VALID).unwrap();
        assert!(plane.allows_bind("10.0.0.5:0".parse().unwrap()));
        assert!(plane.allows_bind("10.0.0.5:41000".parse().unwrap()));
        assert!(plane.allows_bind("10.0.0.5:29500".parse().unwrap()));
        assert!(!plane.allows_bind("10.0.0.5:22".parse().unwrap()));
        assert!(plane.allows_bind("0.0.0.0:29500".parse().unwrap()));
        assert!(plane.allows_bind("[::]:29500".parse().unwrap()));
        assert!(!plane.allows_bind("0.0.0.0:41000".parse().unwrap()));
        assert!(!plane.allows_bind("10.0.0.6:41000".parse().unwrap()));
        assert!(!plane.allows_bind("127.0.0.1:29500".parse().unwrap()));

        assert!(plane.allows_connect("10.0.0.6:41000".parse().unwrap()));
        assert!(plane.allows_connect("10.0.0.6:29500".parse().unwrap()));
        assert!(plane.allows_connect("[::ffff:10.0.0.6]:41000".parse().unwrap()));
        assert!(plane.allows_connect("[fd00:1::7]:41000".parse().unwrap()));
        assert!(!plane.allows_connect("10.0.0.6:22".parse().unwrap()));
        assert!(!plane.allows_connect("10.0.1.6:41000".parse().unwrap()));
        assert!(!plane.allows_connect("127.0.0.1:41000".parse().unwrap()));
        assert!(plane.digest().len() == 64);
    }

    #[test]
    fn invalid_planes_are_rejected() {
        for (field, json) in [
            (
                "unknown field",
                VALID.replace("\"version\": 1,", "\"version\": 1, \"extra\": true,"),
            ),
            ("version", VALID.replace("\"version\": 1", "\"version\": 2")),
            (
                "loopback local",
                VALID.replace("10.0.0.5\"]", "127.0.0.1\"]"),
            ),
            ("broad network", VALID.replace("10.0.0.0/24", "0.0.0.0/0")),
            (
                "loopback network",
                VALID.replace("10.0.0.0/24", "127.0.0.0/8"),
            ),
            (
                "low port",
                VALID.replace("\"start\": 40000", "\"start\": 22"),
            ),
            (
                "reversed ports",
                VALID.replace("\"end\": 49999", "\"end\": 30000"),
            ),
            ("low listen port", VALID.replace("[29500]", "[80]")),
            (
                "no peers",
                VALID.replace("\"10.0.0.0/24\", \"fd00:1::/64\"", ""),
            ),
        ] {
            assert!(plane(&json).is_err(), "{field} was accepted");
        }
    }

    #[test]
    fn dns_relay_address_must_be_loopback() {
        let with_relay = VALID.replace(
            "\"listen_ports\": [29500]",
            "\"listen_ports\": [29500], \"dns_relay_address\": \"127.0.0.54\"",
        );
        assert_eq!(
            plane(&with_relay).unwrap().dns_relay(),
            Some("127.0.0.54:53".parse().unwrap())
        );
        assert_eq!(plane(VALID).unwrap().dns_relay(), None);
        for bad in ["10.0.0.5", "127.0.0.1", "127.0.0.0", "127.0.0.255"] {
            let json = VALID.replace(
                "\"listen_ports\": [29500]",
                &format!("\"listen_ports\": [29500], \"dns_relay_address\": \"{bad}\""),
            );
            assert!(plane(&json).is_err(), "{bad} was accepted");
        }
    }

    #[test]
    fn ephemeral_range_must_lie_inside_the_peer_range() {
        let plane = plane(VALID).unwrap();
        assert!(plane.covers_ephemeral_range(40000, 49999));
        assert!(plane.covers_ephemeral_range(41000, 42000));
        assert!(!plane.covers_ephemeral_range(32768, 60999));
        assert_eq!(
            parse_local_port_range("32768\t60999\n").unwrap(),
            (32768, 60999)
        );
        assert!(parse_local_port_range("1 2 3").is_err());
    }
}
