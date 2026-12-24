use crate::{hand_over, Result, Shared, metrics::Frames, update};
use idevice::{ReadWrite, dvt::message::{Aux, AuxValue, Message, MessageHeader, PayloadHeader}};
use plist::Value;
use tokio::{io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt}, time::{Duration, Instant, timeout}};

const LIMIT: usize = 8 * 1024 * 1024;

pub struct Packet {
    pub id: u32,
    pub conversation: u32,
    pub channel: i32,
    pub kind: u8,
    pub aux: Vec<u8>,
    pub body: Vec<u8>,
}

fn word(buf: &[u8], at: usize) -> u32 {
    u32::from_le_bytes(buf[at..at + 4].try_into().unwrap())
}

// CoreProfile emits unarchived type-1 data. Parse the DTX envelope before
// deciding whether the payload is an archive or a batch of kd_buf64 records.
pub async fn packet(io: &mut (impl AsyncRead + Unpin)) -> Result<Packet> {
    let mut bytes = Vec::new();
    let mut h = [0u8; 32];
    let mut expected = 0;
    let mut identity = None;
    loop {
        io.read_exact(&mut h).await.map_err(|_| 511)?;
        let fragment = word(&h, 8) & 0xffff;
        let count = word(&h, 8) >> 16;
        let n = word(&h, 12) as usize;
        let key = (word(&h,16), word(&h,20), word(&h,24), count);
        if word(&h,0) != 0x1f3d5b79 || word(&h,4) != 32 || fragment != expected
            || count == 0 || count > 4096 || n > LIMIT - bytes.len()
            || identity.is_some_and(|other| key != other) { return Err(512); }
        identity = Some(key);
        expected += 1;
        if count > 1 && fragment == 0 { continue; }
        let start = bytes.len();
        bytes.resize(start + n, 0);
        io.read_exact(&mut bytes[start..]).await.map_err(|_| 511)?;
        if expected == count { break; }
    }
    if bytes.len() < 16 { return Err(512); }
    let offset = 16 + word(&bytes,4) as usize;
    let end = 16 + word(&bytes,8) as usize;
    if offset > end || end > bytes.len() { return Err(512); }
    Ok(Packet {
        id: word(&h,16), conversation: word(&h,20),
        channel: word(&h,24) as i32, kind: bytes[0],
        aux: bytes[16..offset].to_vec(),
        body: bytes[offset..end].to_vec(),
    })
}

pub async fn send(io: &mut (impl AsyncWrite + Unpin), id: u32, channel: i32, selector: &str,
                  args: Vec<AuxValue>, reply: bool) -> Result<()> {
    let msg = Message::new(
        MessageHeader::new(0, 1, id, 0, channel, reply),
        PayloadHeader::method_invocation(),
        (!args.is_empty()).then(|| Aux::from_values(args)),
        Some(Value::String(selector.into())),
    );
    io.write_all(&msg.serialize()).await.map_err(|_| 511)?;
    io.flush().await.map_err(|_| 511)
}

// Send a request and return the payload of its reply.
pub async fn ask(io: &mut impl ReadWrite, id: u32, channel: i32, selector: &str,
                 args: Vec<AuxValue>) -> Result<Vec<u8>> {
    send(io, id, channel, selector, args, true).await?;
    loop {
        let p = packet(io).await?;
        if p.conversation == 1 && p.id == id {
            if p.kind == 4 || (channel == 0 && !p.body.is_empty()) { return Err(513); }
            return Ok(p.body);
        }
    }
}

pub async fn open(io: &mut impl ReadWrite, id: u32, code: u32, service: &str) -> Result<()> {
    ask(io, id, 0, "_requestChannelWithCode:identifier:", vec![
        AuxValue::U32(code),
        AuxValue::archived_value(Value::String(service.into())),
    ]).await.map(drop)
}

async fn batch(io: &mut impl ReadWrite, frames: &mut Frames, scale: f64) -> Result<()> {
    loop {
        let p = packet(io).await?;
        if p.channel.unsigned_abs() != 1 { continue; }
        if p.kind == 4 { return Err(513); }
        if p.kind == 1 && frames.ingest(&p.body, scale) { return Ok(()); }
    }
}

pub async fn trace(mut io: impl ReadWrite, state: &Shared, archive: Vec<u8>, scale: f64) -> Result<()> {
    let mut frames = Frames::default();
    timeout(Duration::from_secs(8), async {
        open(&mut io, 1, 1, "com.apple.instruments.server.services.coreprofilesessiontap").await?;
        send(&mut io, 2, 1, "setConfig:", vec![AuxValue::Array(archive)], false).await?;
        send(&mut io, 3, 1, "start", vec![], false).await?;
        batch(&mut io, &mut frames, scale).await
    }).await.map_err(|_| 514)??;
    let mut last = Instant::now() - Duration::from_secs(1);
    // Returns when the user turns single frames off, or the game reports its own.
    while crate::single_frames() && !crate::game_live(state) {
        if last.elapsed() >= Duration::from_millis(320) {
            update(state, |s| {
                s.stage = 7;
                s.source = 1;
                s.warning = 0;
                frames.apply(s);
            });
            hand_over(state, &mut frames.fresh);
            last = Instant::now();
        }
        timeout(Duration::from_secs(10), batch(&mut io, &mut frames, scale))
            .await.map_err(|_| 514)??;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn bad_envelope_is_rejected() {
        let (mut writer, mut data) = tokio::io::duplex(64);
        writer.write_all(&[0u8; 32]).await.unwrap();
        assert!(matches!(packet(&mut data).await, Err(512)));
    }
    #[tokio::test]
    async fn fragmented_frame_batch() {
        let (mut writer, mut reader) = tokio::io::duplex(1024);
        let mut body = vec![0u8; 16 + 128];
        body[0] = 1;
        body[8..12].copy_from_slice(&128u32.to_le_bytes());
        for (i, entry) in body[16..].chunks_exact_mut(64).enumerate() {
            entry[0..8].copy_from_slice(&(10_000_000u64 * i as u64).to_le_bytes());
            entry[48..52].copy_from_slice(&0x31800318u32.to_le_bytes());
        }
        for (index, block) in [&body[..0], &body[..80], &body[80..]].iter().enumerate() {
            let length = if index == 0 { body.len() } else { block.len() };
            for word in [0x1f3d5b79u32, 32, (3 << 16) | index as u32,
                         length as u32, 7, 0, u32::MAX, 0] {
                writer.write_u32_le(word).await.unwrap();
            }
            writer.write_all(block).await.unwrap();
        }
        drop(writer);
        let mut frames = Frames::default();
        batch(&mut reader, &mut frames, 1.0).await.unwrap();
        let mut snapshot = crate::PulseSnapshot::default();
        frames.apply(&mut snapshot);
        assert_eq!(snapshot.fps, 100.0);
        assert!(snapshot.low1.is_nan());
    }

    #[tokio::test]
    async fn method_roundtrip() {
        let (mut a, mut b) = tokio::io::duplex(4096);
        send(&mut a, 4, 1, "start", vec![], false).await.unwrap();
        let p = packet(&mut b).await.unwrap();
        assert_eq!((p.channel, p.kind, p.id), (1, 2, 4));
        assert!(p.body.starts_with(b"bplist"));
    }
}
