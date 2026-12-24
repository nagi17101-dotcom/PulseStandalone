use super::Result;
use idevice::remote_pairing::RpPairingFile;
use plist::Value;
use std::{fs::File, io::{Cursor, Read}};

const LIMIT: u64 = 1_048_576;

pub fn read(path: String) -> Result<RpPairingFile> {
    let mut bytes = Vec::new();
    File::open(path).map_err(|_| 100)?.take(LIMIT + 1)
        .read_to_end(&mut bytes).map_err(|_| 100)?;
    if bytes.len() as u64 > LIMIT { return Err(101); }
    parse(&bytes)
}

fn parse(bytes: &[u8]) -> Result<RpPairingFile> {
    let dict = Value::from_reader(Cursor::new(bytes)).map_err(|_| 102)?
        .into_dictionary().ok_or(102)?;
    if !dict.contains_key("private_key") {
        // A lockdown record has a HostID. It can't open a Remote Pairing session.
        return Err(if dict.contains_key("HostID") { 103 } else { 102 });
    }
    let record = RpPairingFile::from_bytes(bytes).map_err(|_| 106)?;
    if record.identifier.is_empty() || record.e_private_key.verifying_key() != record.e_public_key {
        return Err(106);
    }
    Ok(record)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn plist(edit: impl FnOnce(&mut plist::Dictionary)) -> Vec<u8> {
        let bytes = RpPairingFile::generate("Pulse").to_bytes();
        let mut dict = Value::from_reader(Cursor::new(bytes)).unwrap().into_dictionary().unwrap();
        edit(&mut dict);
        let mut out = Vec::new();
        Value::Dictionary(dict).to_writer_xml(&mut out).unwrap();
        out
    }

    #[test]
    fn accepts_remote_pairing_record() {
        assert!(!parse(&plist(|_| {})).unwrap().identifier.is_empty());
    }

    #[test]
    fn lockdown_record_has_its_own_code() {
        let old = plist(|d| {
            d.clear();
            d.insert("HostID".into(), Value::String("WinHost".into()));
        });
        assert_eq!(parse(&old).err(), Some(103));
        assert_eq!(parse(&plist(|d| d.clear())).err(), Some(102));
        assert_eq!(parse(b"invalid").err(), Some(102));
    }

    #[test]
    fn rejects_damaged_or_mismatched_keys() {
        let short = plist(|d| { d.insert("private_key".into(), Value::Data(vec![1; 31])); });
        let other = plist(|d| { d.insert("private_key".into(), Value::Data(vec![1; 32])); });
        let unnamed = plist(|d| { d.remove("identifier"); });
        for bytes in [short, other, unnamed] { assert_eq!(parse(&bytes).err(), Some(106)); }
    }

    #[test]
    fn missing_file() {
        assert_eq!(read("/nonexistent/pulse.plist".into()).err(), Some(100));
    }
}
