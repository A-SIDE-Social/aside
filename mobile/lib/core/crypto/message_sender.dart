import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../../models/models.dart';
import '../network/api_service.dart';
import 'key_storage.dart';
import 'message_decryptor.dart';
import 'message_envelope.dart';
import 'signal_client.dart';

/// These people changed their messaging setup. Nothing was sent. Accept them
/// with [MessageSender.accept] once the person agrees, then send again.
class RecipientsChanged implements Exception {
  final List<String> userIds;
  const RecipientsChanged(this.userIds);
}

/// Nobody could be sent the message.
class RecipientsNotReady implements Exception {
  /// Set when the server asked us to wait.
  final Duration? retryAfter;
  const RecipientsNotReady([this.retryAfter]);
}

class SentMessage {
  final Message message;

  /// Group members who can't read it until their messaging setup is ready.
  final Set<String> notReady;
  const SentMessage(this.message, [this.notReady = const {}]);
}

/// Encrypts and sends to one person or a group.
class MessageSender {
  final SignalClient _signal;
  final ApiService _api;
  final KeyStorage _storage;
  final String _ownUserId;

  MessageSender(this._signal, this._api, this._storage, this._ownUserId);

  Future<void> accept(Iterable<String> userIds) async {
    for (final id in userIds) {
      await _signal.acceptPeerIdentity(id,
          fetchIdentity: () => _api.getUserKeyIdentity(id));
    }
  }

  Future<SentMessage> send(Conversation conversation, Uint8List envelope) =>
      conversation.isGroup
          ? _sendToGroup(conversation.id, envelope)
          : _sendDirect(conversation.id, conversation.otherUserId!, envelope);

  Future<void> _openSession(String userId) => _signal.ensureSessionWithPeer(
        _ownUserId,
        userId,
        () async =>
            PeerKeyBundle.fromServerJson(await _api.getUserKeyBundle(userId)),
        fetchIdentity: () => _api.getUserKeyIdentity(userId),
      );

  Future<SentMessage> _sendDirect(
      String conversationId, String peerId, Uint8List envelope) async {
    try {
      await _openSession(peerId);
    } on PeerIdentityChanged {
      throw RecipientsChanged([peerId]);
    } on DioException catch (error) {
      if (!_isNotReady(error)) rethrow;
      throw RecipientsNotReady(_retryAfter(error));
    }
    final encrypted =
        await _signal.encryptMessageFor(_ownUserId, peerId, envelope);
    return SentMessage(await _saved(
        await _api.sendMessage(
          conversationId,
          ciphertextBase64: base64.encode(encrypted.ciphertext),
          envelopeType: 'signal_1to1',
          protocolVersion: encrypted.messageType,
        ),
        envelope));
  }

  Future<SentMessage> _sendToGroup(
      String conversationId, Uint8List envelope) async {
    for (var attempt = 0;; attempt++) {
      try {
        return await _tryGroup(conversationId, envelope);
      } on DioException catch (error) {
        // Someone joined, left or moved phones between our check and the send.
        if (attempt > 0 || error.response?.statusCode != 409) rethrow;
      }
    }
  }

  Future<SentMessage> _tryGroup(
      String conversationId, Uint8List envelope) async {
    final group =
        Conversation.fromJson(await _api.getConversationById(conversationId));
    final others = [
      for (final member in group.members ?? const <User>[])
        if (member.id != _ownUserId) member.id
    ];
    if (others.isEmpty) throw const RecipientsNotReady();

    final key = await _signal.prepareGroupKey(
      ownUserId: _ownUserId,
      conversationId: conversationId,
      currentEpoch: group.epoch,
    );
    final changed = <String>[];
    final notReady = <String>{};
    final waiting = others.where((id) => !key.delivered.contains(id)).toList();
    Duration? retryAfter;
    for (final id in waiting) {
      try {
        await _openSession(id);
      } on PeerIdentityChanged {
        changed.add(id);
      } on DioException catch (error) {
        if (!_isNotReady(error)) rethrow;
        notReady.add(id);
        retryAfter = _retryAfter(error) ?? retryAfter;
      }
    }
    // Ask about everyone at once, before anything goes out.
    if (changed.isNotEmpty) throw RecipientsChanged(changed);
    if (notReady.length == others.length) throw RecipientsNotReady(retryAfter);

    for (final id in waiting) {
      if (notReady.contains(id)) continue;
      final encrypted = await _signal.encryptMessageFor(
          _ownUserId,
          id,
          encodeGroupSkdmEnvelope(
              groupConversationId: conversationId,
              skdmBytes: key.distribution));
      await _api.sendMessage(
        conversationId,
        ciphertextBase64: base64.encode(encrypted.ciphertext),
        envelopeType: 'signal_skdm',
        protocolVersion: encrypted.messageType,
        recipientId: id,
      );
      await _signal.markGroupKeyDelivered(
        ownUserId: _ownUserId,
        conversationId: conversationId,
        epoch: key.epoch,
        memberId: id,
      );
    }

    final ciphertext = await _signal.encryptGroupMessage(
      ownUserId: _ownUserId,
      conversationId: conversationId,
      plaintext: envelope,
    );
    return SentMessage(
        await _saved(
            await _api.sendMessage(
              conversationId,
              ciphertextBase64: base64.encode(ciphertext),
              envelopeType: 'signal_group',
              protocolVersion: 1,
              conversationEpoch: group.epoch,
            ),
            envelope),
        notReady);
  }

  /// Our own messages can't be decrypted later, so keep the text now.
  Future<Message> _saved(dynamic response, Uint8List envelope) async {
    final message = Message.fromJson(response as Map<String, dynamic>);
    final text = utf8.decode(envelope);
    await _storage.savePlaintext(message.id, text);
    return applyEnvelope(message, text);
  }

  static bool _isNotReady(DioException error) {
    final data = error.response?.data;
    return data is Map &&
        (data['code'] == 'peer_keys_unavailable' ||
            data['code'] == 'key_bundle_limit');
  }

  static Duration? _retryAfter(DioException error) {
    final data = error.response?.data;
    final seconds = data is Map ? data['retry_after_seconds'] : null;
    return seconds is int ? Duration(seconds: seconds) : null;
  }
}
