// Composes the local [SignalClient] (key storage + generation) with
// the remote [ApiService] (server key registry). Calling code —
// sign-in flow, background OTPK topper-upper, sign-out wipe —
// interacts with this class rather than hitting both sides itself.
//
// Local key presence is not an upload receipt. Reconcile saved public halves
// on sign-in and retain private material after every ambiguous failure.

import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import '../network/api_service.dart';
import 'signal_client.dart';

class KeyRecoveryRequired implements Exception {
  final String message;
  const KeyRecoveryRequired(this.message);
  @override
  String toString() => message;
}

class _KeyWork {
  Future<bool>? initialization;
  String? owner;
  Future<void>? reset;
  Future<void>? recovery;
  int recoveryEpoch = 0;
  ({String owner, Map<String, dynamic> bundle, String ticket})? confirmation;
  Future<({int otpks, int kyber})>? replenishment;
  ({List<PublicOneTimePreKey> otpks, List<PublicKyberPreKey>? kyber})? pending;
}

class KeyRegistrySync {
  static final _workBySignal = Expando<_KeyWork>();
  final SignalClient _signal;
  final ApiService _api;
  final _KeyWork _work;

  KeyRegistrySync(SignalClient signal, ApiService api)
      : _signal = signal,
        _api = api,
        _work = _workBySignal[signal] ??= _KeyWork();

  /// Bootstrap or reconcile this account's saved key material. Returns true
  /// only if a new local identity was needed. Conflicts require manual recovery;
  /// this method never revokes or wipes keys.
  Future<bool> ensureKeysInitialized({
    required String ownerUserId,
    int otpkCount = SignalClient.defaultOtpkBatch,
  }) {
    if (_work.reset != null ||
        _work.recovery != null ||
        _work.confirmation != null) {
      return Future.error(StateError('Encryption setup is stopping'));
    }
    final pending = _work.initialization;
    if (pending != null) {
      if (_work.owner != ownerUserId) {
        return Future.error(const KeyRecoveryRequired(
            'Encryption keys require account recovery'));
      }
      return pending;
    }
    _work.owner = ownerUserId;
    late final Future<bool> operation;
    operation = _initialize(ownerUserId, otpkCount).whenComplete(() {
      if (identical(_work.initialization, operation)) {
        _work.initialization = null;
        _work.owner = null;
      }
    });
    _work.initialization = operation;
    return operation;
  }

  Future<bool> _initialize(String ownerUserId, int otpkCount) async {
    final replenishment = _work.replenishment;
    if (replenishment != null) {
      try {
        await replenishment;
      } catch (_) {/* Reconcile the retained material below. */}
    }
    final owner = await _signal.keyOwner();
    if (owner != null && owner != ownerUserId) {
      throw const KeyRecoveryRequired(
          'Encryption keys belong to another account; manual recovery is required');
    }
    final existed = await _signal.hasKeys();
    final legacy = existed && owner == null;
    if (!legacy) await _signal.setKeyOwner(ownerUserId);
    var bundle = existed ? await _signal.currentPublicBundle() : null;
    if (!legacy && await _signal.prekeyRecoveryPending()) {
      bundle = await _signal.resumeInitialKeys(otpkCount: otpkCount);
    }
    if (bundle == null) {
      if (legacy) {
        throw const KeyRecoveryRequired(
            'Incomplete legacy encryption keys require manual recovery');
      }
      bundle = await _signal.resumeInitialKeys(otpkCount: otpkCount);
    }
    Future<Map<String, dynamic>> upload(PublicKeyBundle value) =>
        _api.uploadDeviceKeys({
          ...value.toJson(),
          'owner_user_id': ownerUserId,
          'existing_only': legacy,
        });
    if (!existed) await _signal.skipGroupKeyRefresh();
    Map<String, dynamic> uploaded;
    try {
      uploaded = await upload(bundle);
    } on DioException catch (error) {
      final data = error.response?.data;
      if (!legacy &&
          error.response?.statusCode == 409 &&
          data is Map &&
          data['code'] == 'key_prekey_conflict') {
        final bounds = await _api.prekeyAllocation({
          'owner_user_id': ownerUserId,
          'identity_key_pub': bundle.toJson()['identity_key_pub'],
          'signed_prekey': bundle.toJson()['signed_prekey'],
        });
        await _signal.preparePrekeyRecovery(
            bounds.oneTimeFloor, bounds.kyberFloor);
        _work.pending = null; // Private records remain in secure storage.
        bundle = await _signal.resumeInitialKeys(otpkCount: otpkCount);
        uploaded = await upload(bundle);
      } else if (!legacy &&
          error.response?.statusCode == 400 &&
          data is Map &&
          data['code'] == 'key_bundle_incomplete') {
        bundle = await _signal.resumeInitialKeys(otpkCount: otpkCount);
        uploaded = await upload(bundle);
      } else if (error.response?.statusCode == 409 &&
          data is Map &&
          data['code'] == 'key_bundle_conflict' &&
          await _claim(ownerUserId, bundle)) {
        // Same keys, new sign-in. The signature moved the registration here.
        uploaded = await upload(bundle);
      } else {
        rethrow;
      }
    }
    if (uploaded['identity_verified'] == false) {
      await _claim(ownerUserId, bundle);
    }
    await _signal.setKeyOwner(ownerUserId);
    await _signal.completePrekeyRecovery();
    _work.pending = null; // The full saved bundle was reconciled.
    try {
      await _signal.refreshGroupKeys(
          () => _api.refreshGroupKeys(ownerUserId: ownerUserId));
    } catch (_) {
      debugPrint('Group keys not refreshed yet; the next launch tries again');
    }
    return !existed;
  }

  /// Signs a server challenge so the registration belongs to this sign-in.
  /// False if the server holds a different key or can't be asked right now;
  /// the next launch tries again.
  Future<bool> _claim(String ownerUserId, PublicKeyBundle bundle) async {
    try {
      final claim = await _api.requestDeviceClaim(
          ownerUserId: ownerUserId,
          identityKey: base64.encode(bundle.identityPublic));
      final signature = await _signal.signDeviceClaim(
        userId: ownerUserId,
        registrationId: claim.registrationId,
        challenge: claim.challenge,
      );
      await _api.confirmDeviceClaim(
          ownerUserId: ownerUserId,
          challenge: claim.challenge,
          signature: base64.encode(signature));
      return true;
    } catch (_) {
      debugPrint('Encryption keys could not be claimed for this sign-in');
      return false;
    }
  }

  /// Only called after the person accepts the device-change warning. The
  /// saved owner and private identity must already belong to this account.
  Future<void> requestMessagingRecovery({required String ownerUserId}) =>
      _withRecovery(() async {
        final epoch = _work.recoveryEpoch;
        try {
          await _work.initialization;
        } catch (_) {}
        try {
          await _work.replenishment;
        } catch (_) {}
        if (await _signal.keyOwner() != ownerUserId) {
          throw const KeyRecoveryRequired(
              'Saved keys must belong to this account before moving messaging');
        }
        var bundle = await _signal.currentPublicBundle();
        if (bundle == null) {
          throw const KeyRecoveryRequired('Saved keys are incomplete');
        }
        if (bundle.kyberPreKeys.isEmpty) {
          bundle = await _signal.resumeInitialKeys();
        }
        if (epoch != _work.recoveryEpoch) return;
        final body = {...bundle.toJson(), 'owner_user_id': ownerUserId};
        final ticket = await _api.requestMessagingRecovery(body);
        if (epoch != _work.recoveryEpoch) return;
        _work.confirmation = (owner: ownerUserId, bundle: body, ticket: ticket);
      });

  Future<void> confirmMessagingRecovery(
          {required String ownerUserId, required String code}) =>
      _withRecovery(() async {
        final pending = _work.confirmation;
        if (pending == null ||
            pending.owner != ownerUserId ||
            await _signal.keyOwner() != ownerUserId) {
          throw const KeyRecoveryRequired('Request a new confirmation code');
        }
        await _api.confirmMessagingRecovery(pending.bundle,
            ticket: pending.ticket, code: code);
        // No regeneration or wipe, even after an interrupted response. Leave
        // the ticket available on failure so an exact retry is idempotent.
        await _signal.completePrekeyRecovery();
        _work.pending = null;
        _work.confirmation = null;
        final bundle = await _signal.currentPublicBundle();
        if (bundle != null) await _claim(ownerUserId, bundle);
      });

  void cancelMessagingRecovery() {
    _work.recoveryEpoch++;
    _work.confirmation = null;
  }

  Future<void> _withRecovery(Future<void> Function() action) {
    if (_work.reset != null || _work.recovery != null) {
      return Future.error(StateError('Messaging setup is busy'));
    }
    late final Future<void> operation;
    operation = action().whenComplete(() {
      if (identical(_work.recovery, operation)) _work.recovery = null;
    });
    _work.recovery = operation;
    return operation;
  }

  /// Tops up the OTPK and Kyber prekey pools if either has dropped
  /// below its threshold on the server. Uploads the combined batch in a
  /// single request so a partial replenishment is still transactional on
  /// the server. Returns (otpks_added, kyber_added).
  Future<({int otpks, int kyber})> replenishIfNeeded({
    int otpkThreshold = SignalClient.defaultOtpkThreshold,
    int otpkBatchSize = SignalClient.defaultOtpkBatch,
    int kyberThreshold = SignalClient.defaultKyberThreshold,
    int kyberBatchSize = SignalClient.defaultKyberBatch,
  }) {
    if (_work.reset != null ||
        _work.recovery != null ||
        _work.confirmation != null) {
      return Future.error(StateError('Encryption setup is stopping'));
    }
    final pending = _work.replenishment;
    if (pending != null) return pending;
    late final Future<({int otpks, int kyber})> operation;
    operation =
        _replenish(otpkThreshold, otpkBatchSize, kyberThreshold, kyberBatchSize)
            .whenComplete(() {
      if (identical(_work.replenishment, operation)) _work.replenishment = null;
    });
    _work.replenishment = operation;
    return operation;
  }

  Future<({int otpks, int kyber})> _replenish(int otpkThreshold,
      int otpkBatchSize, int kyberThreshold, int kyberBatchSize) async {
    final initialization = _work.initialization;
    if (initialization != null) await initialization;
    final owner = await _signal.keyOwner();
    final bundle = await _signal.currentPublicBundle();
    if (owner == null || bundle == null) {
      throw const KeyRecoveryRequired(
          'Encryption keys must be registered before replenishment');
    }
    final status = await _api.deviceKeyStatus();
    if (status['identity_key_pub'] != base64.encode(bundle.identityPublic)) {
      // Registered by another device. That needs the recovery screen.
      return (otpks: 0, kyber: 0);
    }
    final freshOtpks = _work.pending?.otpks ??
        await _signal.replenishOneTimePreKeys(
          remaining: status['one_time_prekeys_remaining'] as int,
          threshold: otpkThreshold,
          batchSize: otpkBatchSize,
        );
    // Preserve the completed first batch before generating the second pool.
    // Its private records already count toward the local inventory threshold.
    _work.pending = (otpks: freshOtpks, kyber: _work.pending?.kyber);
    final freshKyber = _work.pending?.kyber ??
        await _signal.replenishKyberPreKeys(
          remaining: status['kyber_prekeys_remaining'] as int,
          threshold: kyberThreshold,
          batchSize: kyberBatchSize,
        );
    if (freshOtpks.isEmpty && freshKyber.isEmpty) {
      _work.pending = null;
      return (otpks: 0, kyber: 0);
    }

    _work.pending = (otpks: freshOtpks, kyber: freshKyber);
    await _api.replenishPreKeys(
      ownerUserId: owner,
      identityKey: base64.encode(bundle.identityPublic),
      oneTimePreKeys: freshOtpks.map((k) => k.toJson()).toList(growable: false),
      kyberPreKeys: freshKyber.map((k) => k.toJson()).toList(growable: false),
    );
    _work.pending = null;
    return (otpks: freshOtpks.length, kyber: freshKyber.length);
  }

  /// Generates a fresh signed prekey, persists, and uploads. Called
  /// by the weekly rotation scheduler (Phase 2).
  Future<void> rotateSignedPreKey() async {
    if (_work.reset != null ||
        _work.recovery != null ||
        _work.confirmation != null) {
      throw StateError('Messaging setup is busy');
    }
    final newSpk = await _signal.rotateSignedPreKey();
    await _api.rotateSignedPreKey(newSpk.toJson());
  }

  /// Sign-out cleanup: revoke on server + wipe locally. Safe to call
  /// even if no keys exist (the server side is idempotent). Pass [revoke]
  /// false when the account, and so its registration, is already gone.
  Future<void> resetKeys({bool revoke = true}) {
    final pending = _work.reset;
    if (pending != null) return pending;
    late final Future<void> operation;
    operation = _resetKeys(revoke).whenComplete(() {
      if (identical(_work.reset, operation)) _work.reset = null;
    });
    _work.reset = operation;
    return operation;
  }

  Future<void> _resetKeys(bool revoke) async {
    // Drain already-started writes before revocation, and block new work while
    // resetting. A late upload must not run after deliberate sign-out cleanup.
    try {
      await _work.initialization;
    } catch (_) {}
    try {
      await _work.replenishment;
    } catch (_) {}
    try {
      await _work.recovery;
    } catch (_) {}
    cancelMessagingRecovery();
    // Server first so any stale keys are neutralized even if local
    // wipe somehow fails partway. Always wipe local keys on a deliberate
    // sign-out even if the best-effort server revocation cannot complete.
    try {
      if (revoke) await _api.revokeDeviceKeys();
    } finally {
      await _signal.wipeKeys();
      _work.pending = null;
    }
  }

  /// Fetches a peer's bundle for session setup. Thin passthrough,
  /// exposed here so crypto-path callers only ever talk to this
  /// class rather than reaching into ApiService directly.
  Future<Map<String, dynamic>> fetchPeerKeyBundle(String userId) {
    return _api.getUserKeyBundle(userId);
  }
}
