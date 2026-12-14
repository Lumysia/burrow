use uniffi::deps::anyhow::anyhow;
use uniffi::{FfiConverter, MetadataBuffer, RustBuffer, TypeId};

pub struct Bytes(pub Vec<u8>);

unsafe impl<UT> FfiConverter<UT> for Bytes {
    type FfiType = RustBuffer;

    fn lower(obj: Self) -> RustBuffer {
        let mut buf = Vec::with_capacity(4 + obj.0.len());
        <Self as FfiConverter<UT>>::write(obj, &mut buf);
        RustBuffer::from_vec(buf)
    }

    fn try_lift(v: RustBuffer) -> uniffi::Result<Self> {
        let vec = v.destroy_into_vec();
        let mut buf = vec.as_slice();
        let value = <Self as FfiConverter<UT>>::try_read(&mut buf)?;
        if buf.is_empty() { Ok(value) } else { Err(anyhow!("{} bytes left after the byte string", buf.len())) }
    }

    fn write(obj: Self, buf: &mut Vec<u8>) {
        let length = i32::try_from(obj.0.len()).expect("byte strings fit an i32 length");
        buf.extend_from_slice(&length.to_be_bytes());
        buf.extend_from_slice(&obj.0);
    }

    fn try_read(buf: &mut &[u8]) -> uniffi::Result<Self> {
        let (length, rest) = buf.split_first_chunk::<4>().ok_or_else(|| anyhow!("byte string without a length"))?;
        let length = usize::try_from(i32::from_be_bytes(*length))?;
        let (bytes, rest) = rest.split_at_checked(length).ok_or_else(|| anyhow!("byte string shorter than its length"))?;
        *buf = rest;
        Ok(Bytes(bytes.to_vec()))
    }

    const TYPE_ID_META: MetadataBuffer = <Vec<u8> as TypeId<UT>>::TYPE_ID_META;
}

uniffi::derive_ffi_traits!(blanket Bytes);
