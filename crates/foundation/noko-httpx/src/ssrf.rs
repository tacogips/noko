//! Connect-time IP address validation.
use crate::HttpxError;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
pub trait IpGuard: Send + Sync {
    fn validate_ip(&self, ip: IpAddr) -> Result<(), HttpxError>;
    fn validate_endpoint_ip(
        &self,
        _url: &url::Url,
        ip: IpAddr,
        _port: u16,
    ) -> Result<(), HttpxError> {
        self.validate_ip(ip)
    }
}
#[derive(Debug, Clone, Copy, Default)]
pub struct PublicIpGuard;
fn public_v4(ip: Ipv4Addr) -> bool {
    let [a, b, c, d] = ip.octets();
    !(a == 0
        || a == 10
        || a == 127
        || a >= 224
        || (a == 100 && (64..=127).contains(&b))
        || (a == 169 && b == 254)
        || (a == 172 && (16..=31).contains(&b))
        || (a == 192
            && (b == 168
                || (b == 0 && c == 0 && d != 9 && d != 10)
                || (b == 0 && c == 2)
                || (b == 88 && c == 99)))
        || (a == 198 && (b == 18 || b == 19 || (b == 51 && c == 100)))
        || (a == 203 && b == 0 && c == 113))
}
fn public_v6(ip: Ipv6Addr) -> bool {
    if let Some(v4) = ip.to_ipv4_mapped() {
        return public_v4(v4);
    }
    let s = ip.segments();
    (0x2000..0x4000).contains(&s[0])
        && !(s[0] == 0x2001 && s[1] < 0x0200)
        && !(s[0] == 0x2001 && s[1] == 0x0db8)
        && s[0] != 0x2002
        && !(0x3ff0..0x4000).contains(&s[0])
}
impl IpGuard for PublicIpGuard {
    fn validate_ip(&self, ip: IpAddr) -> Result<(), HttpxError> {
        let ok = match ip {
            IpAddr::V4(v) => public_v4(v),
            IpAddr::V6(v) => public_v6(v),
        };
        if ok {
            Ok(())
        } else {
            Err(HttpxError::SsrfBlocked { ip })
        }
    }
}
