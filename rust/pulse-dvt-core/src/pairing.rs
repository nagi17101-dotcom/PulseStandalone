use super::Result;
use plist::{Dictionary, Value};
use rustls::{
    ClientConfig, DigitallySignedStruct, RootCertStore, SignatureScheme,
    client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier},
    crypto::{ring::default_provider, verify_tls12_signature, verify_tls13_signature},
    pki_types::{CertificateDer, PrivateKeyDer, ServerName, UnixTime, pem::PemObject},
};
use std::{fs::File, io::{Cursor, Read}, sync::Arc};

pub struct Record {
    pub host: String,
    pub buid: String,
    pub udid: Option<String>,
    pub tls: Arc<ClientConfig>,
}

#[derive(Debug)]
struct Pin(CertificateDer<'static>);

impl ServerCertVerifier for Pin {
    fn verify_server_cert(
        &self, leaf: &CertificateDer<'_>, _: &[CertificateDer<'_>], _: &ServerName<'_>,
        _: &[u8], _: UnixTime,
    ) -> std::result::Result<ServerCertVerified, rustls::Error> {
        if leaf.as_ref() != self.0.as_ref() {
            return Err(rustls::Error::General("DeviceCertificate mismatch".into()));
        }
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(&self, msg: &[u8], cert: &CertificateDer<'_>,
        sig: &DigitallySignedStruct) -> std::result::Result<HandshakeSignatureValid, rustls::Error> {
        verify_tls12_signature(msg, cert, sig, &default_provider().signature_verification_algorithms)
    }

    fn verify_tls13_signature(&self, msg: &[u8], cert: &CertificateDer<'_>,
        sig: &DigitallySignedStruct) -> std::result::Result<HandshakeSignatureValid, rustls::Error> {
        verify_tls13_signature(msg, cert, sig, &default_provider().signature_verification_algorithms)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        default_provider().signature_verification_algorithms.supported_schemes()
    }
}

fn data<'a>(dict: &'a Dictionary, key: &str) -> Result<&'a [u8]> {
    dict.get(key).and_then(Value::as_data).filter(|b| !b.is_empty()).ok_or(105)
}

fn certificate(dict: &Dictionary, key: &str) -> Result<CertificateDer<'static>> {
    let bytes = data(dict, key)?;
    let cert = if bytes.starts_with(b"-----") {
        CertificateDer::from_pem_slice(bytes).map_err(|_| 105)?
    } else { CertificateDer::from(bytes.to_vec()) };
    RootCertStore::empty().add(cert.clone()).map_err(|_| 105)?;
    Ok(cert)
}

pub fn valid_udid(value: &str) -> bool {
    let hex = |s: &str| s.bytes().all(|c| c.is_ascii_hexdigit());
    (value.len() == 40 && hex(value)) ||
        value.split_once('-').is_some_and(|(a,b)| a.len() == 8 && b.len() == 16 && hex(a) && hex(b))
}

fn identifier(dict: &Dictionary, key: &str) -> Result<String> {
    let id = dict.get(key).and_then(Value::as_string).ok_or(103)?;
    // Windows pairing records can use identifiers outside the UUID format.
    if id.is_empty() || !id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-') {
        return Err(103);
    }
    Ok(id.to_owned())
}

pub fn read(path: String) -> Result<Record> {
    let mut bytes = Vec::new();
    File::open(path).map_err(|_| 100)?.take(1_048_577)
        .read_to_end(&mut bytes).map_err(|_| 100)?;
    if bytes.len() > 1_048_576 { return Err(101); }
    let dict = Value::from_reader(Cursor::new(bytes)).map_err(|_| 102)?
        .into_dictionary().ok_or(102)?;
    let host = identifier(&dict, "HostID")?;
    let buid = identifier(&dict, "SystemBUID")?;
    let udid = dict.get("UDID").or_else(|| dict.get("UniqueDeviceID"))
        .map(|v| v.as_string().filter(|id| valid_udid(id)).map(str::to_owned).ok_or(104))
        .transpose()?;
    let device = certificate(&dict, "DeviceCertificate")?;
    let host_cert = certificate(&dict, "HostCertificate")?;
    certificate(&dict, "RootCertificate")?;
    let bytes = data(&dict, "HostPrivateKey").map_err(|_| 106)?;
    let key = if bytes.starts_with(b"-----") {
        PrivateKeyDer::from_pem_slice(bytes).map_err(|_| 106)?
    } else { PrivateKeyDer::try_from(bytes.to_vec()).map_err(|_| 106)? };
    let mut tls = ClientConfig::builder_with_provider(Arc::new(default_provider()))
        .with_safe_default_protocol_versions().map_err(|_| 106)?
        .dangerous().with_custom_certificate_verifier(Arc::new(Pin(device)))
        .with_client_auth_cert(vec![host_cert], key).map_err(|_| 106)?;
    tls.enable_sni = false;
    tls.resumption = rustls::client::Resumption::disabled();
    Ok(Record { host, buid, udid, tls: Arc::new(tls) })
}

#[cfg(test)]
mod tests {
    use super::{Dictionary, Value, identifier};

    #[test]
    fn accepts_windows_pairing_identifiers() {
        let mut dict = Dictionary::new();
        for (host, buid) in [
            ("WinHost-17Pro", "A1B2C3D4-0123456789ABCDEF"),
            ("12345678-90AB-CDEF-1234-567890ABCDEF", "Windows0123456789ABCDEF01"),
        ] {
            dict.insert("HostID".into(), Value::String(host.into()));
            dict.insert("SystemBUID".into(), Value::String(buid.into()));
            assert_eq!(identifier(&dict, "HostID").unwrap(), host);
            assert_eq!(identifier(&dict, "SystemBUID").unwrap(), buid);
        }
    }

    #[test]
    fn rejects_missing_non_string_and_unsafe_identifiers() {
        for key in ["HostID", "SystemBUID"] {
            let mut dict = Dictionary::new();
            assert_eq!(identifier(&dict, key), Err(103));
            dict.insert(key.into(), Value::Boolean(true));
            assert_eq!(identifier(&dict, key), Err(103));
            for id in ["", " host", "abc\n", "a_b", "a/b", "a.b", "ü"] {
                dict.insert(key.into(), Value::String(id.into()));
                assert_eq!(identifier(&dict, key), Err(103), "{key}: {id:?}");
            }
        }
    }

    #[test]
    fn malformed_plist_fails_before_connect() {
        let path = std::env::temp_dir().join(format!("pulse-{}.plist", std::process::id()));
        std::fs::write(&path, b"invalid").unwrap();
        let outcome = super::read(path.to_string_lossy().into_owned());
        std::fs::remove_file(path).unwrap();
        assert!(matches!(outcome, Err(102)));
    }

    #[test]
    fn device_ids() {
        assert!(super::valid_udid("00008110-00123456789ABCDE"));
        assert!(super::valid_udid(&"a".repeat(40)));
        assert!(!super::valid_udid("00008110-INVALID"));
    }
}
