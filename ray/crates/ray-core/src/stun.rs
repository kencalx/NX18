//! Pure-Rust RFC 8489 STUN Binding client & response parser (IPv4 + IPv6).
//! Packet prefix (`(buf[0] & 0xC0) == 0 && magic cookie 0x2112A442`) is disjoint from `NX1S`.

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, ToSocketAddrs, UdpSocket};
use std::time::Duration;

pub const STUN_HDR_LEN: usize = 20;
pub const STUN_MAGIC_COOKIE: u32 = 0x2112_A442;
pub const STUN_BINDING_REQ: u16 = 0x0001;
pub const STUN_BINDING_RESP: u16 = 0x0101;
pub const STUN_ATTR_MAPPED: u16 = 0x0001;
pub const STUN_ATTR_XMAPPED: u16 = 0x0020;

pub fn is_stun_packet(buf: &[u8]) -> bool {
    buf.len() >= STUN_HDR_LEN
        && (buf[0] & 0xC0) == 0
        && u32::from_be_bytes([buf[4], buf[5], buf[6], buf[7]]) == STUN_MAGIC_COOKIE
}

pub fn build_binding_request(txid: [u8; 12]) -> [u8; STUN_HDR_LEN] {
    let mut out = [0u8; STUN_HDR_LEN];
    out[0..2].copy_from_slice(&STUN_BINDING_REQ.to_be_bytes());
    out[2..4].copy_from_slice(&0u16.to_be_bytes());
    out[4..8].copy_from_slice(&STUN_MAGIC_COOKIE.to_be_bytes());
    out[8..20].copy_from_slice(&txid);
    out
}

pub fn parse_binding_response(buf: &[u8], expected_txid: Option<[u8; 12]>) -> Option<SocketAddr> {
    if !is_stun_packet(buf) {
        return None;
    }
    let msg_type = u16::from_be_bytes([buf[0], buf[1]]);
    let msg_len = u16::from_be_bytes([buf[2], buf[3]]) as usize;
    if msg_type != STUN_BINDING_RESP || STUN_HDR_LEN + msg_len > buf.len() {
        return None;
    }
    let txid: [u8; 12] = buf[8..20].try_into().ok()?;
    if let Some(exp) = expected_txid {
        if txid != exp {
            return None;
        }
    }

    let cookie = STUN_MAGIC_COOKIE.to_be_bytes();
    let mut fallback: Option<SocketAddr> = None;
    let mut pos = STUN_HDR_LEN;
    let end = STUN_HDR_LEN + msg_len;

    while pos + 4 <= end {
        let atype = u16::from_be_bytes([buf[pos], buf[pos + 1]]);
        let alen = u16::from_be_bytes([buf[pos + 2], buf[pos + 3]]) as usize;
        pos += 4;
        if pos + alen > end {
            return None;
        }
        let val = &buf[pos..pos + alen];

        if atype == STUN_ATTR_XMAPPED && alen >= 8 {
            let fam = val[1];
            let port = u16::from_be_bytes([val[2], val[3]]) ^ ((STUN_MAGIC_COOKIE >> 16) as u16);
            if fam == 0x01 && alen >= 8 {
                let ip = Ipv4Addr::new(
                    val[4] ^ cookie[0],
                    val[5] ^ cookie[1],
                    val[6] ^ cookie[2],
                    val[7] ^ cookie[3],
                );
                return Some(SocketAddr::new(IpAddr::V4(ip), port));
            } else if fam == 0x02 && alen >= 20 {
                let mut b = [0u8; 16];
                for i in 0..4 {
                    b[i] = val[4 + i] ^ cookie[i];
                }
                for i in 0..12 {
                    b[4 + i] = val[8 + i] ^ txid[i];
                }
                return Some(SocketAddr::new(IpAddr::V6(Ipv6Addr::from(b)), port));
            }
        } else if atype == STUN_ATTR_MAPPED && alen >= 8 && fallback.is_none() {
            let fam = val[1];
            let port = u16::from_be_bytes([val[2], val[3]]);
            if fam == 0x01 && alen >= 8 {
                let ip = Ipv4Addr::new(val[4], val[5], val[6], val[7]);
                fallback = Some(SocketAddr::new(IpAddr::V4(ip), port));
            } else if fam == 0x02 && alen >= 20 {
                let b: [u8; 16] = val[4..20].try_into().ok()?;
                fallback = Some(SocketAddr::new(IpAddr::V6(Ipv6Addr::from(b)), port));
            }
        }

        let pad = (4 - (alen & 3)) & 3;
        pos += alen + pad;
    }

    fallback
}

fn normalize_target_for_socket(sock: &UdpSocket, addr: SocketAddr) -> SocketAddr {
    let is_v6_sock = sock.local_addr().map(|a| a.is_ipv6()).unwrap_or(false);
    if is_v6_sock {
        if let SocketAddr::V4(v4) = addr {
            return SocketAddr::V6(std::net::SocketAddrV6::new(
                v4.ip().to_ipv6_mapped(),
                v4.port(),
                0,
                0,
            ));
        }
    }
    addr
}

pub fn probe_socket(sock: &UdpSocket, timeout: Duration) -> Option<SocketAddr> {
    let mut txid = [0u8; 12];
    getrandom::getrandom(&mut txid).ok()?;
    let req = build_binding_request(txid);
    let old_timeout = sock.read_timeout().ok().flatten();
    let _ = sock.set_read_timeout(Some(timeout));
    let mut rx = [0u8; 256];
    let servers = [("stun.cloudflare.com", 3478), ("stun.l.google.com", 19302)];
    let mut found = None;
    for (host, port) in servers {
        if let Ok(addrs) = (host, port).to_socket_addrs() {
            let mut sent = false;
            for addr in addrs {
                let target = normalize_target_for_socket(sock, addr);
                if sock.send_to(&req, target).is_ok() {
                    sent = true;
                    break;
                }
            }
            if !sent {
                continue;
            }
            if let Ok((n, _)) = sock.recv_from(&mut rx) {
                if let Some(ep) = parse_binding_response(&rx[..n], Some(txid)) {
                    found = Some(ep);
                    break;
                }
            }
        }
    }
    let _ = sock.set_read_timeout(old_timeout);
    found
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rfc8489_xor_mapped_ipv4_and_ipv6() {
        let txid: [u8; 12] = [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C];
        let mut pkt = [0u8; 32];
        pkt[0..2].copy_from_slice(&STUN_BINDING_RESP.to_be_bytes());
        pkt[2..4].copy_from_slice(&12u16.to_be_bytes());
        pkt[4..8].copy_from_slice(&STUN_MAGIC_COOKIE.to_be_bytes());
        pkt[8..20].copy_from_slice(&txid);
        // XOR-MAPPED-ADDRESS IPv4 198.51.100.42:49152
        pkt[20..22].copy_from_slice(&STUN_ATTR_XMAPPED.to_be_bytes());
        pkt[22..24].copy_from_slice(&8u16.to_be_bytes());
        pkt[24] = 0;
        pkt[25] = 0x01;
        let xport = 49152u16 ^ ((STUN_MAGIC_COOKIE >> 16) as u16);
        pkt[26..28].copy_from_slice(&xport.to_be_bytes());
        let cookie = STUN_MAGIC_COOKIE.to_be_bytes();
        let ip = [198u8, 51, 100, 42];
        for i in 0..4 {
            pkt[28 + i] = ip[i] ^ cookie[i];
        }
        assert!(is_stun_packet(&pkt));
        assert!(!is_stun_packet(b"NX1S\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00"));
        let addr = parse_binding_response(&pkt, Some(txid)).expect("v4 parse");
        assert_eq!(addr.to_string(), "198.51.100.42:49152");
        assert!(parse_binding_response(&pkt, Some([0u8; 12])).is_none());

        // IPv6 2001:db8::1:50000
        let mut pkt6 = [0u8; 44];
        pkt6[0..2].copy_from_slice(&STUN_BINDING_RESP.to_be_bytes());
        pkt6[2..4].copy_from_slice(&24u16.to_be_bytes());
        pkt6[4..8].copy_from_slice(&STUN_MAGIC_COOKIE.to_be_bytes());
        pkt6[8..20].copy_from_slice(&txid);
        pkt6[20..22].copy_from_slice(&STUN_ATTR_XMAPPED.to_be_bytes());
        pkt6[22..24].copy_from_slice(&20u16.to_be_bytes());
        pkt6[24] = 0;
        pkt6[25] = 0x02;
        let xport6 = 50000u16 ^ ((STUN_MAGIC_COOKIE >> 16) as u16);
        pkt6[26..28].copy_from_slice(&xport6.to_be_bytes());
        let ip6 = Ipv6Addr::new(0x2001, 0x0db8, 0, 0, 0, 0, 0, 1).octets();
        for i in 0..4 {
            pkt6[28 + i] = ip6[i] ^ cookie[i];
        }
        for i in 0..12 {
            pkt6[32 + i] = ip6[4 + i] ^ txid[i];
        }
        let addr6 = parse_binding_response(&pkt6, Some(txid)).expect("v6 parse");
        assert_eq!(addr6.to_string(), "[2001:db8::1]:50000");
    }

    #[test]
    fn stun_target_maps_ipv4_for_ipv6_socket() {
        let v4_target: SocketAddr = "1.1.1.1:3478".parse().unwrap();
        let v6_target: SocketAddr = "[2606:4700:4700::1111]:3478".parse().unwrap();
        let v4_sock = UdpSocket::bind("127.0.0.1:0").expect("bind v4");
        assert_eq!(normalize_target_for_socket(&v4_sock, v4_target), v4_target);

        if let Ok(v6_sock) = UdpSocket::bind("[::1]:0") {
            let mapped = normalize_target_for_socket(&v6_sock, v4_target);
            assert_eq!(
                mapped,
                "[::ffff:1.1.1.1]:3478".parse::<SocketAddr>().unwrap()
            );
            assert_eq!(normalize_target_for_socket(&v6_sock, v6_target), v6_target);
        }
    }
}
