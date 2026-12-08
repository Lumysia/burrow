use super::PersonId;

pub const FRIEND_CODE_BYTES: usize = 10;
const ALPHABET: &[u8; 32] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";

pub type FriendCode = [u8; FRIEND_CODE_BYTES];

impl PersonId {
    pub fn code(&self) -> FriendCode {
        self.0.bytes[..FRIEND_CODE_BYTES].try_into().expect("ten bytes")
    }

    pub fn friend_code(&self) -> String {
        show(&self.code())
    }
}

pub fn show(code: &FriendCode) -> String {
    let bits = code.iter().fold(0u128, |all, byte| (all << 8) | u128::from(*byte));
    let letters: Vec<u8> = (0..16).rev().map(|i| ALPHABET[((bits >> (i * 5)) & 31) as usize]).collect();
    letters.chunks(4).map(|group| String::from_utf8(group.to_vec()).expect("ascii")).collect::<Vec<_>>().join("-")
}

pub fn read_code(text: &str) -> Option<FriendCode> {
    let mut bits = 0u128;
    let mut count = 0;
    for c in text.chars().filter(|c| !c.is_whitespace() && *c != '-') {
        let c = match c.to_ascii_uppercase() {
            'I' | 'L' => '1',
            'O' => '0',
            c => c,
        };
        let value = ALPHABET.iter().position(|a| char::from(*a) == c)?;
        bits = (bits << 5) | value as u128;
        count += 1;
        if count > 16 {
            return None;
        }
    }
    (count == 16).then(|| bits.to_be_bytes()[6..].try_into().expect("ten bytes"))
}
