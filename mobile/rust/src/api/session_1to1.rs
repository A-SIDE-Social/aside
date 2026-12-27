// Phase 1e: 1:1 E2EE sessions via libsignal.
//
// Four sync FFI entry points, one per phase of a conversation:
//
//   initiate_1to1_session — Alice (initiator) turns a fetched peer
//       bundle into a fresh SessionRecord. Pairs with encrypt_1to1
//       for the first message, which will be a PreKeySignalMessage.
//
//   encrypt_1to1 — given a SessionRecord, encrypt a plaintext message.
//       Returns the updated SessionRecord + the ciphertext + the
//       CiphertextMessageType (2 = PreKeySignalMessage, 3 = regular
//       SignalMessage).
//
//   decrypt_prekey_1to1 — Bob (responder) turns an incoming
//       PreKeySignalMessage into plaintext, creating a SessionRecord
//       in the process. Consumes an OTPK + a Kyber prekey by id
//       (caller must load them into the stores before this call,
//       and delete them locally after).
//
//   decrypt_signal_1to1 — subsequent messages on an established
//       session. Plain SessionRecord + ciphertext → plaintext +
//       updated SessionRecord.
//
// Design: each call constructs fresh libsignal InMem*Stores from the
// Dart-supplied state, runs the async libsignal function via
// futures::executor::block_on (InMem stores don't do real I/O, so
// this can't deadlock), then extracts the mutated state back out to
// return to Dart. Session state lives in Dart-side storage (Keychain/
// Keystore), keyed by peer user id.

use std::time::SystemTime;

use libsignal_protocol::{
    kem,
    message_decrypt_prekey,
    message_decrypt_signal,
    message_encrypt,
    process_prekey_bundle,
    CiphertextMessageType,
    DeviceId,
    GenericSignedPreKey,
    IdentityKey,
    IdentityKeyPair,
    IdentityKeyStore,
    InMemIdentityKeyStore,
    InMemKyberPreKeyStore,
    InMemPreKeyStore,
    InMemSessionStore,
    InMemSignedPreKeyStore,
    KyberPreKeyId,
    KyberPreKeyRecord,
    // Storage trait impls — needed to call load_session, store_session,
    // save_pre_key, etc. on the InMem stores.
    KyberPreKeyStore,
    PreKeyBundle,
    PreKeyId,
    PreKeyRecord,
    PreKeySignalMessage,
    PreKeyStore,
    ProtocolAddress,
    SessionRecord,
    SessionStore,
    SignalMessage,
    SignedPreKeyId,
    SignedPreKeyRecord,
    SignedPreKeyStore,
};

use futures::executor::block_on;

/// Dart-facing result of encrypt_1to1.
pub struct EncryptResult {
    /// Updated session, to be persisted and used for the next encrypt.
    pub updated_session_serialized: Vec<u8>,
    /// Serialized CiphertextMessage bytes — this is what goes on the
    /// wire (base64-encoded into the message envelope).
    pub ciphertext: Vec<u8>,
    /// CiphertextMessageType tag: 2 for PreKeySignalMessage (first
    /// message in a session), 3 for a regular SignalMessage.
    pub message_type: i32,
}

/// Dart-facing result of decrypt_*.
pub struct DecryptResult {
    /// Updated session, to persist.
    pub updated_session_serialized: Vec<u8>,
    /// Recovered plaintext bytes.
    pub plaintext: Vec<u8>,
    /// One-time PreKey id referenced by a decrypted PreKeySignalMessage,
    /// if the sender used one. Dart deletes this local private key after
    /// a successful decrypt so local inventory tracks server consumption.
    pub consumed_one_time_prekey_id: Option<u32>,
    /// Kyber PreKey id referenced by a decrypted PreKeySignalMessage.
    /// Dart deletes this local private key after a successful decrypt.
    pub consumed_kyber_prekey_id: Option<u32>,
}

/// Common addressing convention: each peer is keyed by their user id
/// and hard-coded DeviceId(1) since v1 is single-device per user.
/// Phase 2 multi-device would thread the device id through every
/// call from Dart.
fn protocol_address_for(user_id: &str) -> anyhow::Result<ProtocolAddress> {
    Ok(ProtocolAddress::new(
        user_id.to_string(),
        DeviceId::new(1).map_err(|e| anyhow::anyhow!("invalid device id: {e}"))?,
    ))
}

/// Loads what we already know about a peer: the saved session, if any, and
/// the identity key we trust. libsignal rejects any other identity.
fn seed_peer(
    address: &ProtocolAddress,
    session_store: &mut InMemSessionStore,
    identity_store: &mut InMemIdentityKeyStore,
    session_serialized: Option<&[u8]>,
    trusted_identity: &[u8],
) -> anyhow::Result<()> {
    let identity = IdentityKey::decode(trusted_identity)
        .map_err(|e| anyhow::anyhow!("trusted identity decode: {e}"))?;
    block_on(identity_store.save_identity(address, &identity))
        .map_err(|e| anyhow::anyhow!("save_identity: {e}"))?;
    if let Some(bytes) = session_serialized {
        let record = SessionRecord::deserialize(bytes)
            .map_err(|e| anyhow::anyhow!("session deserialize: {e}"))?;
        block_on(session_store.store_session(address, &record))
            .map_err(|e| anyhow::anyhow!("store_session: {e}"))?;
    }
    Ok(())
}

/// The parts of an opening message that can be read before decrypting it.
pub struct PrekeyMessageInfo {
    pub identity_key: Vec<u8>,
    pub signed_prekey_id: u32,
    pub one_time_prekey_id: Option<u32>,
    pub kyber_prekey_id: Option<u32>,
}

#[flutter_rust_bridge::frb(sync)]
pub fn prekey_message_info(ciphertext: Vec<u8>) -> anyhow::Result<PrekeyMessageInfo> {
    let message = PreKeySignalMessage::try_from(ciphertext.as_slice())
        .map_err(|e| anyhow::anyhow!("PreKeySignalMessage parse: {e}"))?;
    Ok(PrekeyMessageInfo {
        identity_key: message.identity_key().serialize().to_vec(),
        signed_prekey_id: message.signed_pre_key_id().into(),
        one_time_prekey_id: message.pre_key_id().map(Into::into),
        kyber_prekey_id: message.kyber_pre_key_id().map(Into::into),
    })
}

/// The identity key a saved session was built with, or None if the record
/// holds no current session.
#[flutter_rust_bridge::frb(sync)]
pub fn session_remote_identity(session_serialized: Vec<u8>) -> anyhow::Result<Option<Vec<u8>>> {
    let record = SessionRecord::deserialize(&session_serialized)
        .map_err(|e| anyhow::anyhow!("session deserialize: {e}"))?;
    if record.session_version().is_err() {
        return Ok(None);
    }
    record
        .remote_identity_key_bytes()
        .map_err(|e| anyhow::anyhow!("remote identity: {e}"))
}

/// Constructs an empty InMemSessionStore + InMemIdentityKeyStore
/// populated with our identity. Used by every call.
fn base_stores(
    identity_serialized: &[u8],
    registration_id: u32,
) -> anyhow::Result<(InMemSessionStore, InMemIdentityKeyStore)> {
    let identity = IdentityKeyPair::try_from(identity_serialized)
        .map_err(|e| anyhow::anyhow!("identity deserialize: {e}"))?;
    Ok((
        InMemSessionStore::new(),
        InMemIdentityKeyStore::new(identity, registration_id),
    ))
}

/// Alice-side session setup: consumes a peer's bundle, produces a
/// SessionRecord. Call this once per peer when you first establish
/// a session (before sending the first message).
///
/// Registration ID is the caller's own id (u32) used by libsignal as
/// a device identifier. Single-device v1 picks a fixed value at
/// identity creation time — we'll derive it from the identity key
/// bytes on the Dart side and pass here.
#[flutter_rust_bridge::frb(sync)]
#[allow(clippy::too_many_arguments)]
pub fn initiate_1to1_session(
    own_user_id: String,
    remote_user_id: String,
    own_identity_serialized: Vec<u8>,
    own_registration_id: u32,
    peer_registration_id: u32,
    peer_identity_pub: Vec<u8>,
    peer_signed_prekey_id: u32,
    peer_signed_prekey_pub: Vec<u8>,
    peer_signed_prekey_sig: Vec<u8>,
    peer_one_time_prekey_id: Option<u32>,
    peer_one_time_prekey_pub: Option<Vec<u8>>,
    peer_kyber_prekey_id: u32,
    peer_kyber_prekey_pub: Vec<u8>,
    peer_kyber_prekey_sig: Vec<u8>,
) -> anyhow::Result<Vec<u8>> {
    let _local_address = protocol_address_for(&own_user_id)?;
    let address = protocol_address_for(&remote_user_id)?;
    let (mut session_store, mut identity_store) =
        base_stores(&own_identity_serialized, own_registration_id)?;

    let peer_identity = IdentityKey::decode(&peer_identity_pub)
        .map_err(|e| anyhow::anyhow!("peer identity decode: {e}"))?;
    let peer_spk_pub = libsignal_protocol::PublicKey::deserialize(&peer_signed_prekey_pub)
        .map_err(|e| anyhow::anyhow!("peer signed prekey pub decode: {e}"))?;
    let peer_kyber_pub = kem::PublicKey::deserialize(&peer_kyber_prekey_pub)
        .map_err(|e| anyhow::anyhow!("peer kyber prekey pub decode: {e}"))?;

    let otpk_pair = match (peer_one_time_prekey_id, peer_one_time_prekey_pub) {
        (Some(id), Some(pub_bytes)) => {
            let pub_key = libsignal_protocol::PublicKey::deserialize(&pub_bytes)
                .map_err(|e| anyhow::anyhow!("peer otpk decode: {e}"))?;
            Some((PreKeyId::from(id), pub_key))
        }
        _ => None,
    };

    let bundle = PreKeyBundle::new(
        peer_registration_id,
        DeviceId::new(1).map_err(|e| anyhow::anyhow!("device id: {e}"))?,
        otpk_pair,
        SignedPreKeyId::from(peer_signed_prekey_id),
        peer_spk_pub,
        peer_signed_prekey_sig,
        KyberPreKeyId::from(peer_kyber_prekey_id),
        peer_kyber_pub,
        peer_kyber_prekey_sig,
        peer_identity,
    )
    .map_err(|e| anyhow::anyhow!("PreKeyBundle::new: {e}"))?;

    let mut rng = rand::rng();
    block_on(process_prekey_bundle(
        &address,
        &mut session_store,
        &mut identity_store,
        &bundle,
        SystemTime::now(),
        &mut rng,
    ))
    .map_err(|e| anyhow::anyhow!("process_prekey_bundle: {e}"))?;

    let record = block_on(session_store.load_session(&address))
        .map_err(|e| anyhow::anyhow!("load_session: {e}"))?
        .ok_or_else(|| anyhow::anyhow!("session was not created"))?;
    record
        .serialize()
        .map_err(|e| anyhow::anyhow!("session serialize: {e}"))
}

/// Encrypts `plaintext` against the session stored at `session_
/// serialized`. Returns the new session state (to persist) + the
/// ciphertext bytes (to send) + the message type tag.
#[flutter_rust_bridge::frb(sync)]
pub fn encrypt_1to1(
    own_user_id: String,
    remote_user_id: String,
    own_identity_serialized: Vec<u8>,
    own_registration_id: u32,
    session_serialized: Vec<u8>,
    trusted_identity: Vec<u8>,
    plaintext: Vec<u8>,
) -> anyhow::Result<EncryptResult> {
    let remote_address = protocol_address_for(&remote_user_id)?;
    let local_address = protocol_address_for(&own_user_id)?;
    let (mut session_store, mut identity_store) =
        base_stores(&own_identity_serialized, own_registration_id)?;

    seed_peer(
        &remote_address,
        &mut session_store,
        &mut identity_store,
        Some(&session_serialized),
        &trusted_identity,
    )?;

    let mut rng = rand::rng();
    let ciphertext = block_on(message_encrypt(
        &plaintext,
        &remote_address,
        &local_address,
        &mut session_store,
        &mut identity_store,
        SystemTime::now(),
        &mut rng,
    ))
    .map_err(|e| anyhow::anyhow!("message_encrypt: {e}"))?;

    let message_type = match ciphertext.message_type() {
        CiphertextMessageType::PreKey => 2,
        CiphertextMessageType::Whisper => 3,
        other => other as i32,
    };
    let ciphertext_bytes = ciphertext.serialize().to_vec();

    let updated = block_on(session_store.load_session(&remote_address))
        .map_err(|e| anyhow::anyhow!("load_session after encrypt: {e}"))?
        .ok_or_else(|| anyhow::anyhow!("session missing after encrypt"))?;
    let updated_bytes = updated
        .serialize()
        .map_err(|e| anyhow::anyhow!("session serialize: {e}"))?;

    Ok(EncryptResult {
        updated_session_serialized: updated_bytes,
        ciphertext: ciphertext_bytes,
        message_type,
    })
}

/// Responder-side first-message decrypt. Ciphertext must be a serialized
/// PreKeySignalMessage. Caller supplies the records it references, found
/// with prekey_message_info, and any session it already has with this peer.
/// libsignal keeps that session's earlier state, so messages still in
/// flight on it stay readable.
#[flutter_rust_bridge::frb(sync)]
#[allow(clippy::too_many_arguments)]
pub fn decrypt_prekey_1to1(
    own_user_id: String,
    remote_user_id: String,
    own_identity_serialized: Vec<u8>,
    own_registration_id: u32,
    session_serialized: Option<Vec<u8>>,
    trusted_identity: Vec<u8>,
    signed_prekey_records_serialized: Vec<Vec<u8>>,
    one_time_prekey_records_serialized: Vec<Vec<u8>>,
    kyber_prekey_records_serialized: Vec<Vec<u8>>,
    ciphertext: Vec<u8>,
) -> anyhow::Result<DecryptResult> {
    let remote_address = protocol_address_for(&remote_user_id)?;
    let local_address = protocol_address_for(&own_user_id)?;
    let (mut session_store, mut identity_store) =
        base_stores(&own_identity_serialized, own_registration_id)?;
    seed_peer(
        &remote_address,
        &mut session_store,
        &mut identity_store,
        session_serialized.as_deref(),
        &trusted_identity,
    )?;

    let mut spk_store = InMemSignedPreKeyStore::new();
    for bytes in signed_prekey_records_serialized {
        let record = SignedPreKeyRecord::deserialize(&bytes)
            .map_err(|e| anyhow::anyhow!("SPK deserialize: {e}"))?;
        let id = record.id().map_err(|e| anyhow::anyhow!("SPK id: {e}"))?;
        block_on(spk_store.save_signed_pre_key(id, &record))
            .map_err(|e| anyhow::anyhow!("SPK save: {e}"))?;
    }

    let mut otpk_store = InMemPreKeyStore::new();
    for bytes in one_time_prekey_records_serialized {
        let record = PreKeyRecord::deserialize(&bytes)
            .map_err(|e| anyhow::anyhow!("OTPK deserialize: {e}"))?;
        let id = record.id().map_err(|e| anyhow::anyhow!("OTPK id: {e}"))?;
        block_on(otpk_store.save_pre_key(id, &record))
            .map_err(|e| anyhow::anyhow!("OTPK save: {e}"))?;
    }

    let mut kyber_store = InMemKyberPreKeyStore::new();
    for bytes in kyber_prekey_records_serialized {
        let record = KyberPreKeyRecord::deserialize(&bytes)
            .map_err(|e| anyhow::anyhow!("Kyber deserialize: {e}"))?;
        let id = record.id().map_err(|e| anyhow::anyhow!("Kyber id: {e}"))?;
        block_on(kyber_store.save_kyber_pre_key(id, &record))
            .map_err(|e| anyhow::anyhow!("Kyber save: {e}"))?;
    }

    let pkm = PreKeySignalMessage::try_from(ciphertext.as_slice())
        .map_err(|e| anyhow::anyhow!("PreKeySignalMessage parse: {e}"))?;
    let consumed_one_time_prekey_id = pkm.pre_key_id().map(Into::<u32>::into);
    let consumed_kyber_prekey_id = pkm.kyber_pre_key_id().map(Into::<u32>::into);

    let mut rng = rand::rng();
    let plaintext = block_on(message_decrypt_prekey(
        &pkm,
        &remote_address,
        &local_address,
        &mut session_store,
        &mut identity_store,
        &mut otpk_store,
        &spk_store,
        &mut kyber_store,
        &mut rng,
    ))
    .map_err(|e| anyhow::anyhow!("message_decrypt_prekey: {e}"))?;

    let updated = block_on(session_store.load_session(&remote_address))
        .map_err(|e| anyhow::anyhow!("load_session after decrypt: {e}"))?
        .ok_or_else(|| anyhow::anyhow!("session missing after decrypt"))?;
    let updated_bytes = updated
        .serialize()
        .map_err(|e| anyhow::anyhow!("session serialize: {e}"))?;

    Ok(DecryptResult {
        updated_session_serialized: updated_bytes,
        plaintext,
        consumed_one_time_prekey_id,
        consumed_kyber_prekey_id,
    })
}

/// Subsequent-message decrypt on an established session. Ciphertext
/// must be a serialized SignalMessage (not PKM).
#[flutter_rust_bridge::frb(sync)]
pub fn decrypt_signal_1to1(
    own_user_id: String,
    remote_user_id: String,
    own_identity_serialized: Vec<u8>,
    own_registration_id: u32,
    session_serialized: Vec<u8>,
    trusted_identity: Vec<u8>,
    ciphertext: Vec<u8>,
) -> anyhow::Result<DecryptResult> {
    let remote_address = protocol_address_for(&remote_user_id)?;
    let local_address = protocol_address_for(&own_user_id)?;
    let (mut session_store, mut identity_store) =
        base_stores(&own_identity_serialized, own_registration_id)?;

    seed_peer(
        &remote_address,
        &mut session_store,
        &mut identity_store,
        Some(&session_serialized),
        &trusted_identity,
    )?;

    let msg = SignalMessage::try_from(ciphertext.as_slice())
        .map_err(|e| anyhow::anyhow!("SignalMessage parse: {e}"))?;

    let _unused_local_address = local_address; // future-proofing
    let mut rng = rand::rng();
    let plaintext = block_on(message_decrypt_signal(
        &msg,
        &remote_address,
        &mut session_store,
        &mut identity_store,
        &mut rng,
    ))
    .map_err(|e| anyhow::anyhow!("message_decrypt_signal: {e}"))?;

    let updated = block_on(session_store.load_session(&remote_address))
        .map_err(|e| anyhow::anyhow!("load_session after decrypt: {e}"))?
        .ok_or_else(|| anyhow::anyhow!("session missing after decrypt"))?;
    let updated_bytes = updated
        .serialize()
        .map_err(|e| anyhow::anyhow!("session serialize: {e}"))?;

    Ok(DecryptResult {
        updated_session_serialized: updated_bytes,
        plaintext,
        consumed_one_time_prekey_id: None,
        consumed_kyber_prekey_id: None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use libsignal_protocol::{KeyPair, Timestamp};

    struct Person {
        name: &'static str,
        identity: IdentityKeyPair,
        signed: (KeyPair, Vec<u8>),
        one_time: Vec<PreKeyRecord>,
        kyber: Vec<KyberPreKeyRecord>,
    }

    impl Person {
        fn new(name: &'static str) -> Self {
            let mut rng = rand::rng();
            let identity = IdentityKeyPair::generate(&mut rng);
            let pair = KeyPair::generate(&mut rng);
            let signature = identity
                .private_key()
                .calculate_signature(&pair.public_key.serialize(), &mut rng)
                .unwrap()
                .to_vec();
            let one_time = (1..=4u32)
                .map(|id| PreKeyRecord::new(PreKeyId::from(id), &KeyPair::generate(&mut rng)))
                .collect();
            let kyber = (1..=4u32)
                .map(|id| {
                    KyberPreKeyRecord::generate(
                        kem::KeyType::Kyber1024,
                        KyberPreKeyId::from(id),
                        identity.private_key(),
                    )
                    .unwrap()
                })
                .collect();
            Self {
                name,
                identity,
                signed: (pair, signature),
                one_time,
                kyber,
            }
        }

        fn public(&self) -> Vec<u8> {
            self.identity.identity_key().serialize().to_vec()
        }

        fn start(&self, peer: &Person, key: usize) -> Vec<u8> {
            initiate_1to1_session(
                self.name.into(),
                peer.name.into(),
                self.identity.serialize().to_vec(),
                1,
                2,
                peer.public(),
                1,
                peer.signed.0.public_key.serialize().to_vec(),
                peer.signed.1.clone(),
                Some(key as u32 + 1),
                Some(peer.one_time[key].public_key().unwrap().serialize().to_vec()),
                key as u32 + 1,
                peer.kyber[key].public_key().unwrap().serialize().to_vec(),
                peer.kyber[key].signature().unwrap(),
            )
            .unwrap()
        }

        fn send(&self, peer: &Person, session: &mut Vec<u8>, text: &str) -> (i32, Vec<u8>) {
            let out = encrypt_1to1(
                self.name.into(),
                peer.name.into(),
                self.identity.serialize().to_vec(),
                1,
                session.clone(),
                peer.public(),
                text.as_bytes().to_vec(),
            )
            .unwrap();
            *session = out.updated_session_serialized;
            (out.message_type, out.ciphertext)
        }

        fn receive(
            &self,
            peer: &Person,
            trusted: Vec<u8>,
            session: &mut Option<Vec<u8>>,
            message: &(i32, Vec<u8>),
        ) -> anyhow::Result<String> {
            let out = if message.0 == 2 {
                let spk = SignedPreKeyRecord::new(
                    SignedPreKeyId::from(1),
                    Timestamp::from_epoch_millis(0),
                    &self.signed.0,
                    &self.signed.1,
                );
                decrypt_prekey_1to1(
                    self.name.into(),
                    peer.name.into(),
                    self.identity.serialize().to_vec(),
                    1,
                    session.clone(),
                    trusted,
                    vec![spk.serialize().unwrap()],
                    self.one_time.iter().map(|k| k.serialize().unwrap()).collect(),
                    self.kyber.iter().map(|k| k.serialize().unwrap()).collect(),
                    message.1.clone(),
                )?
            } else {
                decrypt_signal_1to1(
                    self.name.into(),
                    peer.name.into(),
                    self.identity.serialize().to_vec(),
                    1,
                    session.clone().unwrap(),
                    trusted,
                    message.1.clone(),
                )?
            };
            *session = Some(out.updated_session_serialized);
            Ok(String::from_utf8(out.plaintext).unwrap())
        }
    }

    #[test]
    fn first_message_round_trip() {
        let (alice, bob) = (Person::new("alice"), Person::new("bob"));
        let mut a = alice.start(&bob, 0);
        let hello = alice.send(&bob, &mut a, "hello bob!");
        assert_eq!(hello.0, 2);

        let info = prekey_message_info(hello.1.clone()).unwrap();
        assert_eq!(info.identity_key, alice.public());
        assert_eq!(info.signed_prekey_id, 1);
        assert_eq!(info.one_time_prekey_id, Some(1));
        assert_eq!(info.kyber_prekey_id, Some(1));

        let mut b = None;
        assert_eq!(bob.receive(&alice, alice.public(), &mut b, &hello).unwrap(), "hello bob!");
        assert_eq!(session_remote_identity(b.unwrap()).unwrap(), Some(alice.public()));
        assert_eq!(session_remote_identity(a).unwrap(), Some(bob.public()));
    }

    #[test]
    fn a_new_opening_message_keeps_the_saved_session() {
        let (alice, bob) = (Person::new("alice"), Person::new("bob"));
        let mut a = alice.start(&bob, 0);
        let first = alice.send(&bob, &mut a, "one");
        let delayed = alice.send(&bob, &mut a, "two");
        let mut b = None;
        bob.receive(&alice, alice.public(), &mut b, &first).unwrap();

        // Alice starts over with fresh keys while "two" is still in flight.
        let mut again = alice.start(&bob, 1);
        let third = alice.send(&bob, &mut again, "three");
        assert_eq!(bob.receive(&alice, alice.public(), &mut b, &third).unwrap(), "three");
        assert_eq!(bob.receive(&alice, alice.public(), &mut b, &delayed).unwrap(), "two");
    }

    #[test]
    fn both_people_can_open_at_the_same_time() {
        let (alice, bob) = (Person::new("alice"), Person::new("bob"));
        let (mut a, mut b) = (alice.start(&bob, 0), bob.start(&alice, 0));
        let from_a = alice.send(&bob, &mut a, "from alice");
        let from_b = bob.send(&alice, &mut b, "from bob");
        let (mut a, mut b) = (Some(a), Some(b));
        assert_eq!(bob.receive(&alice, alice.public(), &mut b, &from_a).unwrap(), "from alice");
        assert_eq!(alice.receive(&bob, bob.public(), &mut a, &from_b).unwrap(), "from bob");
        let (mut a, mut b) = (a.unwrap(), b.unwrap());
        let reply = alice.send(&bob, &mut a, "still here");
        let mut b_open = Some(b.clone());
        assert_eq!(bob.receive(&alice, alice.public(), &mut b_open, &reply).unwrap(), "still here");
        b = b_open.unwrap();
        let back = bob.send(&alice, &mut b, "me too");
        assert_eq!(alice.receive(&bob, bob.public(), &mut Some(a), &back).unwrap(), "me too");
    }

    #[test]
    fn another_identity_is_refused_and_changes_nothing() {
        let (alice, bob, mallory) = (Person::new("alice"), Person::new("bob"), Person::new("alice"));
        let mut a = alice.start(&bob, 0);
        let first = alice.send(&bob, &mut a, "one");
        let mut b = None;
        bob.receive(&alice, alice.public(), &mut b, &first).unwrap();
        let saved = b.clone();

        let mut m = mallory.start(&bob, 1);
        let forged = mallory.send(&bob, &mut m, "it's me, alice");
        assert!(bob.receive(&alice, alice.public(), &mut b, &forged).is_err());
        assert_eq!(b, saved);

        // A session made by someone else is refused for sending and receiving.
        assert!(encrypt_1to1("bob".into(), "alice".into(), bob.identity.serialize().to_vec(), 1,
            b.clone().unwrap(), mallory.public(), b"hi".to_vec()).is_err());
        let next = alice.send(&bob, &mut a, "two");
        assert!(bob.receive(&alice, mallory.public(), &mut b, &next).is_err());
        assert_eq!(bob.receive(&alice, alice.public(), &mut b, &next).unwrap(), "two");
    }
}
