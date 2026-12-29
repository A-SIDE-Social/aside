import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../models/models.dart';
import 'key_storage.dart';
import 'message_envelope.dart';
import 'signal_client.dart';

class DecryptedMessages {
  /// In the order they were given, without group key messages.
  final List<Message> messages;

  /// Senders whose messages are held back until the person accepts their
  /// new messaging setup.
  final Set<String> changedSenders;

  /// A group key was applied, so messages that failed before may work now.
  final bool gotGroupKey;

  const DecryptedMessages(this.messages, this.changedSenders, this.gotGroupKey);
}

Message applyEnvelope(Message message, String text) {
  final content = decodeEnvelope(Uint8List.fromList(utf8.encode(text)));
  return message.copyWithEnvelope(
      body: content.body, attachment: content.attachment);
}

class MessageDecryptor {
  final SignalClient _signal;
  final KeyStorage _storage;
  final String _ownUserId;
  final Future<String> Function(String userId) _fetchIdentity;

  MessageDecryptor(
      this._signal, this._storage, this._ownUserId, this._fetchIdentity);

  static const _keepWaitingFor = Duration(days: 60);

  Future<DecryptedMessages> decrypt(List<Message> raw) async {
    final changed = <String>{};
    var gotGroupKey = false;

    // Oldest first: a reply can't be read before the message that opened the
    // session, or a group message before its key.
    final oldestFirst = [...raw]
      ..sort((a, b) => a.createdAt.compareTo(b.createdAt));

    final keys = {
      for (final id in {for (final message in raw) message.conversationId})
        for (final message in await _storage.loadWaitingGroupKeys(id))
          message.id: message,
      for (final message in oldestFirst)
        if (message.envelopeType == 'signal_skdm' &&
            message.senderId != _ownUserId)
          message.id: message,
    }.values.toList()
      ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    for (final message in keys) {
      if (await _applyGroupKey(message, changed)) gotGroupKey = true;
    }

    final readable = <String, Message>{};
    for (final message in oldestFirst) {
      if (message.envelopeType == 'signal_skdm') continue;
      readable[message.id] = await _decryptOne(message, changed);
    }
    return DecryptedMessages([
      for (final message in raw)
        if (readable[message.id] case final result?) result,
    ], changed, gotGroupKey);
  }

  Future<bool> _applyGroupKey(Message message, Set<String> changed) async {
    try {
      // A saved copy means it was decrypted but not applied yet.
      final saved = await _storage.loadPlaintext(message.id);
      if (saved == SignalClient.handledText) return false;
      final bytes = saved != null
          ? Uint8List.fromList(utf8.encode(saved))
          : await _signal.decryptMessageFrom(
              _ownUserId,
              message.senderId,
              message.protocolVersion ?? 3,
              base64.decode(message.ciphertextBase64!),
              messageId: message.id,
              fetchIdentity: () => _fetchIdentity(message.senderId),
            );
      final content = decodeEnvelope(bytes);
      final key = content.groupSkdmBytes;
      // The key names its group. Only the group it arrived in counts.
      final usable = key != null &&
          content.groupSkdmConversationId == message.conversationId;
      if (usable) {
        await _signal.processGroupSenderKeyFrom(
          senderUserId: message.senderId,
          conversationId: message.conversationId,
          skdmBytes: key,
          sentAt: message.createdAt,
          messageId: message.id,
        );
      } else {
        await _storage.savePlaintext(message.id, SignalClient.handledText);
      }
      await _storage.deleteWaitingGroupKey(message);
      return usable;
    } catch (error) {
      if (error is PeerIdentityChanged) changed.add(message.senderId);
      debugPrint('[e2ee] group key ${message.id} not applied yet');
      try {
        final age = DateTime.now().difference(message.createdAt);
        if (age > _keepWaitingFor) {
          await _storage.deleteWaitingGroupKey(message);
        } else {
          await _storage.saveWaitingGroupKey(message);
        }
      } catch (_) {
        debugPrint('[e2ee] group key ${message.id} not saved for later');
      }
      return false;
    }
  }

  Future<Message> _decryptOne(Message message, Set<String> changed) async {
    if (!message.isEncryptedEnvelope || message.attachment != null) {
      return message;
    }
    try {
      // Covers our own messages too, which can't be decrypted again.
      final saved = await _storage.loadPlaintext(message.id);
      if (saved != null) return applyEnvelope(message, saved);
      if (message.senderId == _ownUserId) return message;

      final ciphertext = base64.decode(message.ciphertextBase64!);
      final plaintext = message.envelopeType == 'signal_group'
          ? await _signal.decryptGroupMessage(
              senderUserId: message.senderId,
              conversationId: message.conversationId,
              ciphertext: ciphertext,
              sentAt: message.createdAt,
              messageId: message.id,
            )
          : await _signal.decryptMessageFrom(
              _ownUserId,
              message.senderId,
              message.protocolVersion ?? 3,
              ciphertext,
              messageId: message.id,
              fetchIdentity: () => _fetchIdentity(message.senderId),
            );
      return applyEnvelope(message, utf8.decode(plaintext));
    } catch (error) {
      if (error is PeerIdentityChanged) changed.add(message.senderId);
      debugPrint('[e2ee] message ${message.id} not readable');
      return message;
    }
  }
}
