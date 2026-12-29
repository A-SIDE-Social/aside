// High-level Signal Protocol client state.
//
// Owns the user's identity key and prekey inventory on this device.
// First-run generates a full set; rotation/replenishment keep them
// fresh. Private keys live in [KeyStorage] (Keychain / Keystore).
// Public halves are returned as a [PublicKeyBundle] for upload to
// the server key registry (Phase 1c wires the actual endpoint).

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import '../../src/rust/api/identity.dart';
import '../../src/rust/api/identity.dart' as rust_identity;
import '../../src/rust/api/prekeys.dart';
import '../../src/rust/api/session_1to1.dart';
import '../../src/rust/api/session_group.dart';
import '../../src/rust/frb_generated.dart';
import 'key_storage.dart';

/// Public halves only — safe to ship over the wire. The server stores
/// this per-device; peers fetch it before initiating an E2EE session.
class PublicKeyBundle {
  final Uint8List identityPublic;
  final PublicSignedPreKey signedPreKey;
  final List<PublicOneTimePreKey> oneTimePreKeys;
  final List<PublicKyberPreKey> kyberPreKeys;

  const PublicKeyBundle({
    required this.identityPublic,
    required this.signedPreKey,
    required this.oneTimePreKeys,
    required this.kyberPreKeys,
  });

  /// Wire format matches the server's expected `POST /v1/devices/keys/
  /// upload` body (snake_case, base64-encoded bytes).
  Map<String, dynamic> toJson() => {
        'identity_key_pub': base64.encode(identityPublic),
        'signed_prekey': signedPreKey.toJson(),
        'one_time_prekeys':
            oneTimePreKeys.map((e) => e.toJson()).toList(growable: false),
        'kyber_prekeys':
            kyberPreKeys.map((e) => e.toJson()).toList(growable: false),
      };
}

class PublicSignedPreKey {
  final int id;
  final Uint8List public;
  final Uint8List signature;

  const PublicSignedPreKey({
    required this.id,
    required this.public,
    required this.signature,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'public': base64.encode(public),
        'signature': base64.encode(signature),
      };
}

class PublicOneTimePreKey {
  final int id;
  final Uint8List public;

  const PublicOneTimePreKey({required this.id, required this.public});

  Map<String, dynamic> toJson() => {
        'id': id,
        'public': base64.encode(public),
      };
}

/// A peer's key bundle as returned by `GET /v1/users/:id/keybundle`.
/// Used as input to [SignalClient.startSessionWithPeer].
class PeerKeyBundle {
  final Uint8List identityPublic;
  final int signedPreKeyId;
  final Uint8List signedPreKeyPublic;
  final Uint8List signedPreKeySignature;
  final int? oneTimePreKeyId; // may be null when server pool is empty
  final Uint8List? oneTimePreKeyPublic;
  final int kyberPreKeyId;
  final Uint8List kyberPreKeyPublic;
  final Uint8List kyberPreKeySignature;

  const PeerKeyBundle({
    required this.identityPublic,
    required this.signedPreKeyId,
    required this.signedPreKeyPublic,
    required this.signedPreKeySignature,
    required this.oneTimePreKeyId,
    required this.oneTimePreKeyPublic,
    required this.kyberPreKeyId,
    required this.kyberPreKeyPublic,
    required this.kyberPreKeySignature,
  });

  /// Decodes the JSON shape returned by `/v1/users/:id/keybundle`
  /// into the typed struct the FFI wants.
  factory PeerKeyBundle.fromServerJson(Map<String, dynamic> json) {
    final spk = json['signed_prekey'] as Map<String, dynamic>;
    final kpk = json['kyber_prekey'] as Map<String, dynamic>;
    final otpk = json['one_time_prekey'] as Map<String, dynamic>?;
    return PeerKeyBundle(
      identityPublic: base64.decode(json['identity_key_pub'] as String),
      signedPreKeyId: spk['id'] as int,
      signedPreKeyPublic: base64.decode(spk['public'] as String),
      signedPreKeySignature: base64.decode(spk['signature'] as String),
      oneTimePreKeyId: otpk?['id'] as int?,
      oneTimePreKeyPublic:
          otpk == null ? null : base64.decode(otpk['public'] as String),
      kyberPreKeyId: kpk['id'] as int,
      kyberPreKeyPublic: base64.decode(kpk['public'] as String),
      kyberPreKeySignature: base64.decode(kpk['signature'] as String),
    );
  }
}

/// Result of [SignalClient.encryptMessage]. The `messageType` is
/// libsignal's CiphertextMessageType tag:
///   2 = PreKeySignalMessage (first message in a session; recipient
///       must decrypt via the "prekey" path)
///   3 = SignalMessage (subsequent messages on an established session)
/// Clients should stamp this on the wire so the recipient knows
/// which decrypt path to use.
class EncryptedMessage {
  final int messageType;
  final Uint8List ciphertext;

  const EncryptedMessage({required this.messageType, required this.ciphertext});
}

/// This person now uses a different key. Nothing was sent or read. Ask before
/// calling [SignalClient.acceptPeerIdentity].
class PeerIdentityChanged implements Exception {
  final String peerUserId;
  const PeerIdentityChanged(this.peerUserId);
  @override
  String toString() => 'The other person’s messaging setup changed';
}

/// We couldn't check a new contact's key. Nothing was used up; try again.
class PeerIdentityUnavailable implements Exception {
  const PeerIdentityUnavailable();
  @override
  String toString() => 'Couldn’t check the other person’s messaging setup';
}

/// The message was made with a key that isn't registered to its sender.
class PeerIdentityMismatch implements Exception {
  const PeerIdentityMismatch();
  @override
  String toString() => 'This message doesn’t match its sender’s setup';
}

/// Looks up the key a person has registered, as base64.
typedef FetchIdentity = Future<String> Function();

/// A Kyber prekey's public half + signature. The signature is the
/// identity's Ed25519 signature over the Kyber public-key bytes, so
/// recipients can verify bundle authenticity before using it in X3DH.
class PublicKyberPreKey {
  final int id;
  final Uint8List public;
  final Uint8List signature;

  const PublicKyberPreKey({
    required this.id,
    required this.public,
    required this.signature,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'public': base64.encode(public),
        'signature': base64.encode(signature),
      };
}

/// Top-level orchestrator for client-side key lifecycle.
///
/// Typical usage:
/// ```dart
/// final client = SignalClient(storage);
/// await client.initialize();
/// if (!(await client.hasKeys())) {
///   final bundle = await client.generateInitialKeys();
///   await api.uploadKeys(bundle);  // Phase 1c
/// }
/// // Weekly:
/// await client.rotateSignedPreKey();
/// // On app resume, if low:
/// await client.replenishOneTimePreKeys();
/// ```
class SignalClient {
  final KeyStorage _storage;
  bool _ffiReady = false;
  final Map<String, Future<void>> _sessionTails = {};

  SignalClient(this._storage);

  Future<List<int>> _uploadableOneTimeIds() async {
    final floor = (await _storage.loadPrekeyRecovery())?.oneTimeFloor ?? 0;
    return (await _storage.listOneTimePreKeyIds())
        .where((id) => id > floor)
        .toList();
  }

  Future<List<int>> _uploadableKyberIds() async {
    final floor = (await _storage.loadPrekeyRecovery())?.kyberFloor ?? 0;
    return (await _storage.listKyberPreKeyIds())
        .where((id) => id > floor)
        .toList();
  }

  static List<int> _newest(List<int> ids, int count) =>
      ids.length <= count ? ids : ids.sublist(ids.length - count);

  Future<bool> prekeyRecoveryPending() async =>
      (await _storage.loadPrekeyRecovery())?.pending ?? false;

  Future<void> preparePrekeyRecovery(int oneTimeFloor, int kyberFloor) async {
    if (oneTimeFloor < 0 ||
        kyberFloor < 0 ||
        oneTimeFloor > 2147483647 ||
        kyberFloor > 2147483647) {
      throw StateError('Invalid prekey allocation bounds');
    }
    final oneTime = await _storage.listOneTimePreKeyIds();
    final kyber = await _storage.listKyberPreKeyIds();
    final previous = await _storage.loadPrekeyRecovery();
    oneTimeFloor = [
      oneTimeFloor,
      await _storage.lastOneTimePreKeyId(),
      previous?.oneTimeFloor ?? 0,
      ...oneTime
    ].reduce(math.max);
    kyberFloor = [
      kyberFloor,
      await _storage.lastKyberPreKeyId(),
      previous?.kyberFloor ?? 0,
      ...kyber
    ].reduce(math.max);
    await _storage
        .savePrekeyRecovery(PrekeyRecoveryState(oneTimeFloor, kyberFloor));
  }

  Future<void> completePrekeyRecovery() async {
    final state = await _storage.loadPrekeyRecovery();
    if (state != null && state.pending) {
      await _storage.savePrekeyRecovery(PrekeyRecoveryState(
          state.oneTimeFloor, state.kyberFloor,
          pending: false));
    }
  }

  Future<String?> keyOwner() => _storage.loadOwner();
  Future<void> setKeyOwner(String userId) => _storage.saveOwner(userId);

  /// Complete an interrupted first-run write without replacing any saved key.
  /// Only provisioning recovery calls this; it is not a rotation operation.
  Future<PublicKeyBundle> resumeInitialKeys({
    int otpkCount = defaultOtpkBatch,
    int kyberCount = defaultKyberBatch,
  }) async {
    await initialize();
    var identity = await _storage.loadIdentityKeyPair();
    if (identity == null) {
      identity = generateIdentityKeypair();
      await _storage.saveIdentityKeyPair(identity);
    }
    if (await _storage.loadSignedPreKey() == null) {
      await _storage.saveSignedPreKey(generateSignedPrekey(
        identitySerialized: identity.serialized,
        keyId: 1,
      ));
    }
    final otpkIds = await _uploadableOneTimeIds();
    if (otpkIds.length < otpkCount) {
      final start = await _storage.reserveOneTimePreKeyIds(
          otpkCount - otpkIds.length,
          minimumLastId:
              (await _storage.loadPrekeyRecovery())?.oneTimeFloor ?? 0);
      for (final key in generatePrekeyBatch(
          startId: start, count: otpkCount - otpkIds.length)) {
        await _storage.saveOneTimePreKey(key);
      }
    }
    final kyberIds = await _uploadableKyberIds();
    if (kyberIds.length < kyberCount) {
      final start = await _storage.reserveKyberPreKeyIds(
          kyberCount - kyberIds.length,
          minimumLastId:
              (await _storage.loadPrekeyRecovery())?.kyberFloor ?? 0);
      for (final key in generateKyberPrekeyBatch(
        identitySerialized: identity.serialized,
        startId: start,
        count: kyberCount - kyberIds.length,
      )) {
        await _storage.saveKyberPreKey(key);
      }
    }
    return (await currentPublicBundle())!;
  }

  /// Default batch size for OTPK generation. Signal's reference spec
  /// uses 100 — enough to establish sessions with ~100 new peers
  /// before a replenishment round-trip is needed.
  static const defaultOtpkBatch = 100;

  /// Below this remaining count, [replenishOneTimePreKeys] will top
  /// up. Chosen so a user can set up sessions with a reasonable burst
  /// of peers between refreshes.
  static const defaultOtpkThreshold = 20;

  /// Default batch size for Kyber prekey generation. Smaller than
  /// classical OTPKs because Kyber records are ~3KB each (vs ~70
  /// bytes for X25519 OTPKs). 20 is enough to set up PQC-hybrid
  /// sessions with ~20 new peers before replenishment.
  static const defaultKyberBatch = 20;

  /// Threshold for Kyber replenishment.
  static const defaultKyberThreshold = 10;

  /// Loads the Rust dynamic library. Idempotent — flutter_rust_bridge
  /// 2.x throws if `RustLib.init()` is called twice, so we catch that
  /// specific error and treat it as "already loaded by someone else"
  /// (the app bootstrap, another SignalClient, a test setUp).
  Future<void> initialize() async {
    if (_ffiReady) return;
    try {
      await RustLib.init();
    } on StateError catch (e) {
      if (!e.message.contains('twice')) rethrow;
    }
    _ffiReady = true;
  }

  /// True iff an identity keypair is already persisted. Fast enough
  /// to call on every app start.
  Future<bool> hasKeys() async {
    final id = await _storage.loadIdentityKeyPair();
    return id != null;
  }

  /// First-run setup: generates identity + signed prekey + OTPK batch
  /// + Kyber prekey batch and persists them all. Returns the public
  /// halves as a [PublicKeyBundle] for immediate server upload.
  ///
  /// Throws [StateError] if keys already exist (caller should check
  /// [hasKeys] first, or call [wipeKeys] to start fresh).
  Future<PublicKeyBundle> generateInitialKeys({
    int otpkCount = defaultOtpkBatch,
    int kyberCount = defaultKyberBatch,
  }) async {
    await initialize();
    if (await hasKeys()) {
      throw StateError(
        'keys already exist on this device; call wipeKeys() to reset',
      );
    }

    // 1. Identity. One keypair per device, never rotated (rotation
    // means a new device == new identity key).
    final identity = generateIdentityKeypair();
    await _storage.saveIdentityKeyPair(identity);

    // 2. Signed prekey. IDs start at 1 and monotonically increase.
    // Rotation bumps to current+1, so the server can distinguish
    // generations for debugging / anomaly detection.
    const initialSpkId = 1;
    final spk = generateSignedPrekey(
      identitySerialized: identity.serialized,
      keyId: initialSpkId,
    );
    await _storage.saveSignedPreKey(spk);

    // 3. One-time prekeys. Batch generated and persisted individually.
    final otpks = generatePrekeyBatch(startId: 1, count: otpkCount);
    for (final otpk in otpks) {
      await _storage.saveOneTimePreKey(otpk);
    }

    // 4. Kyber prekeys (PQC). Same consumption semantics as OTPKs.
    final kpks = generateKyberPrekeyBatch(
      identitySerialized: identity.serialized,
      startId: 1,
      count: kyberCount,
    );
    for (final kpk in kpks) {
      await _storage.saveKyberPreKey(kpk);
    }

    return _buildPublicBundle(
      identity: identity,
      spk: spk,
      otpks: otpks,
      kpks: kpks,
    );
  }

  /// Rebuilds the public bundle from whatever is in storage — useful
  /// for re-uploading after a server-side reset. Does not generate
  /// any fresh material.
  Future<PublicKeyBundle?> currentPublicBundle() async {
    await initialize();
    final identity = await _storage.loadIdentityKeyPair();
    final spk = await _storage.loadSignedPreKey();
    if (identity == null || spk == null) return null;

    // Refills can leave more than one batch here. The newest covers anything
    // that was generated but never uploaded.
    final otpks = <OneTimePreKey>[];
    for (final id in _newest(await _uploadableOneTimeIds(), defaultOtpkBatch)) {
      final otpk = await _storage.loadOneTimePreKey(id);
      if (otpk != null) otpks.add(otpk);
    }

    final kpks = <KyberPreKey>[];
    for (final id in _newest(await _uploadableKyberIds(), defaultKyberBatch)) {
      final kpk = await _storage.loadKyberPreKey(id);
      if (kpk != null) kpks.add(kpk);
    }

    return _buildPublicBundle(
      identity: identity,
      spk: spk,
      otpks: otpks,
      kpks: kpks,
    );
  }

  /// Generates a fresh signed prekey, bumping the id past the previous
  /// generation. Persists and returns the public half for upload.
  /// Called weekly by a background task (Phase 2 wires the scheduler).
  Future<PublicSignedPreKey> rotateSignedPreKey() async {
    await initialize();
    final identity = await _storage.loadIdentityKeyPair();
    if (identity == null) {
      throw StateError(
        'no identity key; call generateInitialKeys() first',
      );
    }
    final current = await _storage.loadSignedPreKey();
    final nextId = (current?.id ?? 0) + 1;

    final spk = generateSignedPrekey(
      identitySerialized: identity.serialized,
      keyId: nextId,
    );
    await _storage.saveSignedPreKey(spk);

    return PublicSignedPreKey(
      id: spk.id,
      public: spk.publicKey,
      signature: spk.signature,
    );
  }

  /// Tops up the OTPK inventory when the remaining count drops below
  /// [threshold]. Returns the newly generated public halves for
  /// upload; returns an empty list if the inventory is already above
  /// threshold. Safe to call on every foreground — cheap no-op when
  /// not needed. [remaining] is how many the server can still hand out. Keys
  /// it gave to someone who never wrote are gone there but still saved here.
  Future<List<PublicOneTimePreKey>> replenishOneTimePreKeys({
    int? remaining,
    int threshold = defaultOtpkThreshold,
    int batchSize = defaultOtpkBatch,
  }) async {
    await initialize();
    remaining ??= (await _uploadableOneTimeIds()).length;
    if (remaining >= threshold) return const [];

    final startId = await _storage.reserveOneTimePreKeyIds(batchSize,
        minimumLastId:
            (await _storage.loadPrekeyRecovery())?.oneTimeFloor ?? 0);
    final newOtpks = generatePrekeyBatch(
      startId: startId,
      count: batchSize,
    );
    for (final otpk in newOtpks) {
      await _storage.saveOneTimePreKey(otpk);
    }

    return newOtpks
        .map((o) => PublicOneTimePreKey(id: o.id, public: o.publicKey))
        .toList(growable: false);
  }

  /// Called when the server consumed an OTPK for a peer's X3DH setup.
  /// Removes it locally so we don't try to use it again. (Phase 1e
  /// will call this after the first message is decrypted.)
  Future<void> consumeOneTimePreKey(int id) async {
    await _storage.deleteOneTimePreKey(id);
  }

  /// Tops up the Kyber prekey inventory. Mirrors the OTPK version —
  /// generate up to [batchSize] fresh keys when the unconsumed
  /// count falls below [threshold], persist locally, return the
  /// public halves for server upload.
  Future<List<PublicKyberPreKey>> replenishKyberPreKeys({
    int? remaining,
    int threshold = defaultKyberThreshold,
    int batchSize = defaultKyberBatch,
  }) async {
    await initialize();
    remaining ??= (await _uploadableKyberIds()).length;
    if (remaining >= threshold) return const [];

    final identity = await _storage.loadIdentityKeyPair();
    if (identity == null) {
      throw StateError(
        'no identity key; call generateInitialKeys() first',
      );
    }
    final startId = await _storage.reserveKyberPreKeyIds(batchSize,
        minimumLastId: (await _storage.loadPrekeyRecovery())?.kyberFloor ?? 0);
    final fresh = generateKyberPrekeyBatch(
      identitySerialized: identity.serialized,
      startId: startId,
      count: batchSize,
    );
    for (final kpk in fresh) {
      await _storage.saveKyberPreKey(kpk);
    }

    return fresh
        .map((k) => PublicKyberPreKey(
              id: k.id,
              public: k.publicKey,
              signature: k.signature,
            ))
        .toList(growable: false);
  }

  /// Removes a consumed Kyber prekey by id.
  Future<void> consumeKyberPreKey(int id) async {
    await _storage.deleteKyberPreKey(id);
  }

  /// Signs a server challenge with this device's identity key.
  Future<Uint8List> signDeviceClaim({
    required String userId,
    required String registrationId,
    required String challenge,
  }) async {
    await initialize();
    final identity = await _requireIdentity();
    return rust_identity.signDeviceClaim(
      identitySerialized: identity.serialized,
      userId: userId,
      registrationId: registrationId,
      challenge: challenge,
    );
  }

  Future<IdentityKeypair> _requireIdentity() async {
    final identity = await _storage.loadIdentityKeyPair();
    if (identity == null) {
      throw StateError('no identity key; call generateInitialKeys() first');
    }
    return identity;
  }

  /// Wipes all E2EE material on sign-out. Next sign-in generates a
  /// fresh identity — which is equivalent to "this is a new device"
  /// from the Signal Protocol's perspective.
  Future<void> wipeKeys() async {
    await _storage.wipe();
  }

  // ── Phase 1e: 1:1 sessions ──────────────────────────────────
  //
  // Session records are persisted per-peer (keyed by peer user_id).
  // Every encrypt or decrypt loads the current record, calls the
  // Rust FFI, and saves the updated state back. libsignal's Double
  // Ratchet bumps state on every message, so this must stay tight.

  /// True iff we have an established Double Ratchet session with
  /// this peer. When false, callers should fetch the peer's bundle
  /// from `/keybundle` and call [startSessionWithPeer] first.
  Future<bool> hasSessionWith(String peerUserId) async {
    await initialize();
    final s = await _storage.loadSession(peerUserId);
    return s != null;
  }

  /// Runs one action at a time per [key], after finishing any interrupted
  /// save it might otherwise build on.
  Future<T> _locked<T>(String key, Future<T> Function() action) {
    final previous = _sessionTails[key] ?? Future<void>.value();
    final run = previous.catchError((_) {}).then((_) async {
      await _storage.recover();
      return action();
    });
    final tail = run.then<void>((_) {}, onError: (_, __) {});
    _sessionTails[key] = tail;
    return run.whenComplete(() {
      if (identical(_sessionTails[key], tail)) _sessionTails.remove(key);
    });
  }

  static String _groupLock(String conversationId, String senderUserId) =>
      '$conversationId:$senderUserId';

  /// Derives our registration id from the stored identity public key.
  /// Deterministic — same algorithm in Rust — so peers can compute
  /// each other's registration id from identity_key_pub without it
  /// being on the wire.
  Future<int> ownRegistrationId() async {
    final identity = await _requireIdentity();
    return deriveRegistrationId(identityPublicKey: identity.publicKey);
  }

  /// Alice-side session setup: takes a peer's bundle (as returned by
  /// `GET /v1/users/:id/keybundle`), builds a Double Ratchet session
  /// via X3DH, and persists it. After this returns, the caller can
  /// [encryptMessageFor] this peer.
  Future<void> startSessionWithPeer(
    String ownUserId,
    String peerUserId,
    PeerKeyBundle bundle,
  ) async {
    await initialize();
    return _locked(peerUserId, () async {
      final known = await _storage.loadPeerIdentityInfo(peerUserId);
      if (known != null &&
          !_bytesEqual(known.identityPublic, bundle.identityPublic)) {
        throw PeerIdentityChanged(peerUserId);
      }
      await _startSession(ownUserId, peerUserId, bundle, known);
    });
  }

  /// Makes sure there is a session with this peer's registered key, fetching
  /// a bundle only when one is needed. The check and setup happen together,
  /// so two sends can't each use up a bundle.
  ///
  /// Throws [PeerIdentityChanged] if the peer registered a different key from
  /// the one we trust. Nothing saved changes until the person accepts it.
  Future<void> ensureSessionWithPeer(
    String ownUserId,
    String peerUserId,
    Future<PeerKeyBundle> Function() fetchBundle, {
    required FetchIdentity fetchIdentity,
  }) async {
    await initialize();
    return _locked(peerUserId, () async {
      final registered = _decodeIdentity(await fetchIdentity());
      final session = await _storage.loadSession(peerUserId);
      final sessionKey = session == null
          ? null
          : sessionRemoteIdentity(sessionSerialized: session);
      var known = await _storage.loadPeerIdentityInfo(peerUserId);

      // Older versions could save a session without recording whose it was.
      if (known == null && sessionKey != null) {
        known = PeerIdentityInfo(identityPublic: sessionKey);
        await _storage.savePeerIdentityInfo(peerUserId, known);
      }
      if (known != null && !_bytesEqual(known.identityPublic, registered)) {
        await _storage.savePeerIdentityInfo(
            peerUserId, known.withPending(registered));
        throw PeerIdentityChanged(peerUserId);
      }
      if (known != null && known.needsConfirmation) {
        known = known.withPending(null);
        await _storage.savePeerIdentityInfo(peerUserId, known);
      }
      if (sessionKey != null && _bytesEqual(sessionKey, registered)) return;

      final bundle = await fetchBundle();
      if (!_bytesEqual(bundle.identityPublic, registered)) {
        throw const PeerIdentityUnavailable();
      }
      await _startSession(ownUserId, peerUserId, bundle, known);
    });
  }

  Future<void> _startSession(
    String ownUserId,
    String peerUserId,
    PeerKeyBundle bundle,
    PeerIdentityInfo? known,
  ) async {
    final identity = await _requireIdentity();
    final sessionBytes = initiate1To1Session(
      ownUserId: ownUserId,
      remoteUserId: peerUserId,
      ownIdentitySerialized: identity.serialized,
      ownRegistrationId:
          deriveRegistrationId(identityPublicKey: identity.publicKey),
      peerRegistrationId:
          deriveRegistrationId(identityPublicKey: bundle.identityPublic),
      peerIdentityPub: bundle.identityPublic,
      peerSignedPrekeyId: bundle.signedPreKeyId,
      peerSignedPrekeyPub: bundle.signedPreKeyPublic,
      peerSignedPrekeySig: bundle.signedPreKeySignature,
      peerOneTimePrekeyId: bundle.oneTimePreKeyId,
      peerOneTimePrekeyPub: bundle.oneTimePreKeyPublic,
      peerKyberPrekeyId: bundle.kyberPreKeyId,
      peerKyberPrekeyPub: bundle.kyberPreKeyPublic,
      peerKyberPrekeySig: bundle.kyberPreKeySignature,
    );
    await _storage.apply(CryptoUpdate(
      peerUserId: peerUserId,
      session: sessionBytes,
      identity: known == null
          ? PeerIdentityInfo(identityPublic: bundle.identityPublic)
          : null,
    ));
  }

  /// Trusts the key this peer has registered now. Call only after the person
  /// agreed to it. A session made with the previous key is dropped.
  Future<void> acceptPeerIdentity(
    String peerUserId, {
    required FetchIdentity fetchIdentity,
  }) async {
    await initialize();
    return _locked(peerUserId, () async {
      final registered = _decodeIdentity(await fetchIdentity());
      final known = await _storage.loadPeerIdentityInfo(peerUserId);
      final session = await _storage.loadSession(peerUserId);
      final sessionKey = session == null
          ? null
          : sessionRemoteIdentity(sessionSerialized: session);
      final now = DateTime.now();
      await _storage.apply(CryptoUpdate(
        peerUserId: peerUserId,
        dropSession: session != null &&
            (sessionKey == null || !_bytesEqual(sessionKey, registered)),
        identity: known != null && _bytesEqual(known.identityPublic, registered)
            ? known.withPending(null)
            : PeerIdentityInfo(
                identityPublic: registered, changedAt: now, dismissedAt: now),
      ));
    });
  }

  static Uint8List _decodeIdentity(String value) {
    final bytes = base64.decode(value);
    if (bytes.length != 33) {
      throw const FormatException('Invalid public identity');
    }
    return bytes;
  }

  /// Checks the key a message or saved session [presents] against the one we
  /// trust. A first contact is checked with the server before it's trusted.
  /// With a [sessionKey] but no trusted key, a different key is a change.
  Future<({Uint8List identity, bool isNew})> _checkIdentity(
    String peerUserId,
    Uint8List presents,
    Uint8List? sessionKey,
    FetchIdentity fetchIdentity,
  ) async {
    final known = await _storage.loadPeerIdentityInfo(peerUserId);
    if (known != null && _bytesEqual(known.identityPublic, presents)) {
      return (identity: presents, isNew: false);
    }
    final Uint8List registered;
    try {
      registered = _decodeIdentity(await fetchIdentity());
    } catch (_) {
      throw const PeerIdentityUnavailable();
    }
    if (!_bytesEqual(registered, presents)) throw const PeerIdentityMismatch();
    // Older versions could save a session without recording whose it was.
    final previous = known ??
        (sessionKey == null || _bytesEqual(sessionKey, presents)
            ? null
            : PeerIdentityInfo(identityPublic: sessionKey));
    if (previous == null) return (identity: presents, isNew: true);
    await _storage.savePeerIdentityInfo(
        peerUserId, previous.withPending(presents));
    throw PeerIdentityChanged(peerUserId);
  }

  /// Marks the peer's most recent identity change as acknowledged so
  /// the UI banner hides until the next change.
  Future<void> dismissIdentityChange(String peerUserId) async {
    final prior = await _storage.loadPeerIdentityInfo(peerUserId);
    if (prior == null) return;
    await _storage.savePeerIdentityInfo(
      peerUserId,
      prior.copyWith(dismissedAt: DateTime.now()),
    );
  }

  /// Convenience for the UI: is there an unacknowledged identity
  /// change for this peer?
  Future<PeerIdentityInfo?> peerIdentityInfo(String peerUserId) async {
    return _storage.loadPeerIdentityInfo(peerUserId);
  }

  static bool _bytesEqual(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Encrypts `plaintext` for [peerUserId] using the stored session.
  /// Throws [StateError] if no session exists — caller should
  /// [ensureSessionWithPeer] first.
  ///
  /// The session record is updated (Double Ratchet advances on every
  /// message) and persisted before returning.
  Future<EncryptedMessage> encryptMessageFor(
    String ownUserId,
    String peerUserId,
    Uint8List plaintext,
  ) async {
    await initialize();
    return _locked(peerUserId, () async {
      final identity = await _requireIdentity();
      final session = await _storage.loadSession(peerUserId);
      final known = await _storage.loadPeerIdentityInfo(peerUserId);
      if (session == null || known == null) {
        throw StateError(
          'no session with $peerUserId; call ensureSessionWithPeer() first',
        );
      }
      final result = encrypt1To1(
        ownUserId: ownUserId,
        remoteUserId: peerUserId,
        ownIdentitySerialized: identity.serialized,
        ownRegistrationId:
            deriveRegistrationId(identityPublicKey: identity.publicKey),
        sessionSerialized: session,
        trustedIdentity: known.identityPublic,
        plaintext: plaintext,
      );
      await _storage.saveSession(peerUserId, result.updatedSessionSerialized);
      return EncryptedMessage(
        messageType: result.messageType,
        ciphertext: result.ciphertext,
      );
    });
  }

  /// Decrypts a message from [peerUserId]. Type 2 opens or re-opens a
  /// session; type 3 continues one that must already exist.
  ///
  /// The new session, a first contact's key, the used prekeys and the text
  /// (under [messageId]) are saved together. A message can only be decrypted
  /// once, so losing any of them would lose the message.
  ///
  /// Throws [PeerIdentityUnavailable], [PeerIdentityChanged] or
  /// [PeerIdentityMismatch] without using anything up.
  Future<Uint8List> decryptMessageFrom(
    String ownUserId,
    String peerUserId,
    int messageType,
    Uint8List ciphertext, {
    required FetchIdentity fetchIdentity,
    String? messageId,
  }) async {
    await initialize();
    return _locked(peerUserId, () async {
      final saved =
          messageId == null ? null : await _storage.loadPlaintext(messageId);
      if (saved != null) return Uint8List.fromList(utf8.encode(saved));

      final own = await _requireIdentity();
      final ownRegistrationId =
          deriveRegistrationId(identityPublicKey: own.publicKey);
      final session = await _storage.loadSession(peerUserId);
      final sessionKey = session == null
          ? null
          : sessionRemoteIdentity(sessionSerialized: session);

      final DecryptResult result;
      final ({Uint8List identity, bool isNew}) checked;
      if (messageType == 2) {
        final info = prekeyMessageInfo(ciphertext: ciphertext);
        checked = await _checkIdentity(
            peerUserId, info.identityKey, sessionKey, fetchIdentity);
        final spk = await _storage.loadSignedPreKey();
        if (spk == null) {
          throw StateError('no signed prekey; call generateInitialKeys()');
        }
        final oneTimeId = info.oneTimePrekeyId;
        final oneTime = oneTimeId == null
            ? null
            : await _storage.loadOneTimePreKey(oneTimeId);
        final kyberId = info.kyberPrekeyId;
        final kyber =
            kyberId == null ? null : await _storage.loadKyberPreKey(kyberId);
        result = decryptPrekey1To1(
          ownUserId: ownUserId,
          remoteUserId: peerUserId,
          ownIdentitySerialized: own.serialized,
          ownRegistrationId: ownRegistrationId,
          sessionSerialized:
              sessionKey != null && _bytesEqual(sessionKey, checked.identity)
                  ? session
                  : null,
          trustedIdentity: checked.identity,
          signedPrekeyRecordsSerialized: [spk.serialized],
          oneTimePrekeyRecordsSerialized: [
            if (oneTime != null) oneTime.serialized
          ],
          kyberPrekeyRecordsSerialized: [if (kyber != null) kyber.serialized],
          ciphertext: ciphertext,
        );
      } else {
        if (session == null || sessionKey == null) {
          throw StateError(
            'no session with $peerUserId for SignalMessage decrypt',
          );
        }
        checked = await _checkIdentity(
            peerUserId, sessionKey, sessionKey, fetchIdentity);
        result = decryptSignal1To1(
          ownUserId: ownUserId,
          remoteUserId: peerUserId,
          ownIdentitySerialized: own.serialized,
          ownRegistrationId: ownRegistrationId,
          sessionSerialized: session,
          trustedIdentity: checked.identity,
          ciphertext: ciphertext,
        );
      }
      await _storage.apply(CryptoUpdate(
        peerUserId: peerUserId,
        session: result.updatedSessionSerialized,
        identity: checked.isNew
            ? PeerIdentityInfo(identityPublic: checked.identity)
            : null,
        usedOneTimePreKey: result.consumedOneTimePrekeyId,
        usedKyberPreKey: result.consumedKyberPrekeyId,
        plaintext: messageId == null
            ? null
            : (id: messageId, text: utf8.decode(result.plaintext)),
      ));
      return result.plaintext;
    });
  }

  // ── Phase 1f: group sessions (Sender Keys) ─────────────────
  //
  // Each group conversation uses its conversation UUID as the
  // libsignal distribution_id. Every sender in the group maintains
  // their own chain keyed by (conversationId, ownUserId); receivers
  // collect the senders' records under (conversationId, peerId) as
  // SKDMs arrive.
  //
  // SKDM distribution (1:1-encrypting an SKDM, posting to each other
  // member, receiving SKDMs) is the caller's responsibility — this
  // client only owns the crypto. The conversation screen threads the
  // envelopes through the existing [encryptMessageFor] +
  // [decryptMessageFrom] 1:1 path.

  /// Our group key for [currentEpoch], and who has been sent it. Creates a
  /// new one on the first send and whenever membership changed, so a removed
  /// member's copy stops working.
  ///
  /// Send [GroupKeyDelivery.distribution] 1:1 to each member not in
  /// `delivered` before the group message, and record each one with
  /// [markGroupKeyDelivered]. Anyone missed gets the same key next time.
  ///
  /// [currentEpoch] should come from a freshly fetched Conversation.
  Future<GroupKeyDelivery> prepareGroupKey({
    required String ownUserId,
    required String conversationId,
    required int currentEpoch,
  }) async {
    await initialize();
    return _locked(_groupLock(conversationId, ownUserId), () async {
      final record = await _storage.loadSenderKey(conversationId, ownUserId);
      final delivery =
          await _storage.loadGroupKeyDelivery(conversationId, ownUserId);
      if (record != null &&
          delivery != null &&
          delivery.epoch >= currentEpoch) {
        return delivery;
      }
      final created = createGroupSenderKey(
        ownUserId: ownUserId,
        conversationId: conversationId,
        existingOwnRecord: null,
      );
      final fresh =
          GroupKeyDelivery(epoch: currentEpoch, distribution: created.skdm);
      await _storage.apply(CryptoUpdate(
        senderKey: (
          conversationId: conversationId,
          senderUserId: ownUserId,
          record: created.updatedRecord
        ),
        delivery: (
          conversationId: conversationId,
          ownUserId: ownUserId,
          value: fresh
        ),
      ));
      return fresh;
    });
  }

  Future<void> markGroupKeyDelivered({
    required String ownUserId,
    required String conversationId,
    required int epoch,
    required String memberId,
  }) =>
      _locked(_groupLock(conversationId, ownUserId), () async {
        final delivery =
            await _storage.loadGroupKeyDelivery(conversationId, ownUserId);
        if (delivery == null || delivery.epoch != epoch) return;
        await _storage.apply(CryptoUpdate(delivery: (
          conversationId: conversationId,
          ownUserId: ownUserId,
          value: delivery.withDelivered(memberId)
        )));
      });

  /// Asks everyone in our groups for new keys, once. Messages from before then
  /// still open with the keys this phone already had. Later ones need a new
  /// key.
  ///
  /// [askEveryone] returns when the server did it.
  Future<void> refreshGroupKeys(Future<DateTime> Function() askEveryone) =>
      _refreshing ??= () async {
        await initialize();
        if (await _storage.loadGroupKeysRefreshedAt() != null) return;
        await _storage.saveGroupKeysRefreshedAt(await askEveryone());
      }()
          .whenComplete(() => _refreshing = null);

  Future<void>? _refreshing;

  /// For a phone that has just made its keys, so nobody has sent it any yet.
  Future<void> skipGroupKeyRefresh() async {
    if (await _storage.loadGroupKeysRefreshedAt() != null) return;
    await _storage.saveGroupKeysRefreshedAt(DateTime.utc(1970));
  }

  static const _oldGroupKeysLast = Duration(days: 60);

  /// Whether something sent at [sentAt] goes with the keys sent since the
  /// refresh. Waits for one in progress, or a key arriving just after it could
  /// be saved with the old ones.
  Future<bool> _isAfterRefresh(DateTime sentAt) async {
    await _refreshing?.catchError((Object _) {});
    final refreshed = await _storage.loadGroupKeysRefreshedAt();
    if (refreshed == null) return false;
    if (!sentAt.isBefore(refreshed)) return true;
    if (DateTime.now().difference(refreshed) > _oldGroupKeysLast) {
      throw StateError('sent with a group key that is no longer accepted');
    }
    return false;
  }

  /// Processes a peer's SKDM after the caller has 1:1-decrypted it
  /// via [decryptMessageFrom]. Merges into our sender-key store so
  /// subsequent group messages from that sender decrypt cleanly. With a
  /// [messageId], the saved copy of the key is replaced by [handledText] in
  /// the same step, so it's never applied twice or left lying around.
  Future<void> processGroupSenderKeyFrom({
    required String senderUserId,
    required String conversationId,
    required Uint8List skdmBytes,
    required DateTime sentAt,
    String? messageId,
  }) async {
    await initialize();
    final afterRefresh = await _isAfterRefresh(sentAt);
    return _locked(_groupLock(conversationId, senderUserId), () async {
      final existing = await _storage.loadSenderKey(
          conversationId, senderUserId,
          afterRefresh: afterRefresh);
      final updated = processGroupSenderKey(
        senderUserId: senderUserId,
        conversationId: conversationId,
        skdmBytes: skdmBytes,
        existingSenderRecord: existing,
      );
      await _storage.apply(CryptoUpdate(
        senderKey: (
          conversationId: conversationId,
          senderUserId: senderUserId,
          record: updated
        ),
        afterRefresh: afterRefresh,
        plaintext:
            messageId == null ? null : (id: messageId, text: handledText),
      ));
    });
  }

  static const handledText = '{"v":1,"t":"handled"}';

  /// Encrypts `plaintext` for the group using our sender-key chain.
  /// Throws [StateError] unless [prepareGroupKey] was called first.
  Future<Uint8List> encryptGroupMessage({
    required String ownUserId,
    required String conversationId,
    required Uint8List plaintext,
  }) async {
    await initialize();
    return _locked(_groupLock(conversationId, ownUserId), () async {
      final ownRecord = await _storage.loadSenderKey(conversationId, ownUserId);
      if (ownRecord == null) {
        throw StateError(
          'no sender-key chain for conv=$conversationId; '
          'call prepareGroupKey() first',
        );
      }
      final result = encryptGroup(
        ownUserId: ownUserId,
        conversationId: conversationId,
        ownRecord: ownRecord,
        plaintext: plaintext,
      );
      await _storage.saveSenderKey(
        conversationId,
        ownUserId,
        result.updatedRecord,
      );
      return result.ciphertext;
    });
  }

  /// Decrypts a group message from `senderUserId`. Throws
  /// [StateError] if we haven't yet processed their SKDM. The text is saved
  /// under [messageId] together with the advanced key.
  Future<Uint8List> decryptGroupMessage({
    required String senderUserId,
    required String conversationId,
    required Uint8List ciphertext,
    required DateTime sentAt,
    String? messageId,
  }) async {
    await initialize();
    final afterRefresh = await _isAfterRefresh(sentAt);
    return _locked(_groupLock(conversationId, senderUserId), () async {
      final saved =
          messageId == null ? null : await _storage.loadPlaintext(messageId);
      if (saved != null) return Uint8List.fromList(utf8.encode(saved));
      final senderRecord = await _storage.loadSenderKey(
          conversationId, senderUserId,
          afterRefresh: afterRefresh);
      if (senderRecord == null) {
        throw StateError(
          'no sender-key record for sender=$senderUserId in '
          'conv=$conversationId (did their SKDM arrive?)',
        );
      }
      final result = decryptGroup(
        senderUserId: senderUserId,
        conversationId: conversationId,
        senderRecord: senderRecord,
        ciphertext: ciphertext,
      );
      await _storage.apply(CryptoUpdate(
        senderKey: (
          conversationId: conversationId,
          senderUserId: senderUserId,
          record: result.updatedRecord
        ),
        afterRefresh: afterRefresh,
        plaintext: messageId == null
            ? null
            : (id: messageId, text: utf8.decode(result.plaintext)),
      ));
      return result.plaintext;
    });
  }

  // ---- internals ----

  PublicKeyBundle _buildPublicBundle({
    required IdentityKeypair identity,
    required SignedPreKey spk,
    required List<OneTimePreKey> otpks,
    required List<KyberPreKey> kpks,
  }) {
    return PublicKeyBundle(
      identityPublic: identity.publicKey,
      signedPreKey: PublicSignedPreKey(
        id: spk.id,
        public: spk.publicKey,
        signature: spk.signature,
      ),
      oneTimePreKeys: otpks
          .map((o) => PublicOneTimePreKey(id: o.id, public: o.publicKey))
          .toList(growable: false),
      kyberPreKeys: kpks
          .map((k) => PublicKyberPreKey(
                id: k.id,
                public: k.publicKey,
                signature: k.signature,
              ))
          .toList(growable: false),
    );
  }
}
