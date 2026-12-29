import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:aside/core/crypto/message_decryptor.dart';
import 'package:aside/core/crypto/message_envelope.dart';
import 'package:aside/core/crypto/message_sender.dart';
import 'package:aside/core/crypto/signal_client.dart';
import 'package:aside/core/network/api_service.dart';
import 'package:aside/models/models.dart';
import 'package:aside/src/rust/frb_generated.dart';
import 'package:dio/dio.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../../../helpers/in_memory_key_storage.dart';

const _group = 'b60b7c7e-4312-4ccc-884f-bf430c94e6a9';

DioException _refused(int status, String? code, {int? retryAfter}) {
  final request = RequestOptions(path: '/');
  return DioException(
      requestOptions: request,
      response: Response(requestOptions: request, statusCode: status, data: {
        if (code != null) 'code': code,
        if (retryAfter != null) 'retry_after_seconds': retryAfter,
      }));
}

/// The parts of the server that chats rely on.
class _Server {
  final registered = <String, PublicKeyBundle>{};
  final nextKey = <String, int>{};
  final messages = <Map<String, dynamic>>[];
  final bundleFetches = <String>[];
  final members = <String>[];
  var epoch = 0;
  var online = true;
  DioException? refuseBundle;

  /// Runs before a message is stored. Throw to refuse it.
  void Function(Map<String, dynamic> message)? beforeStore;

  var _ticks = 0;
  DateTime now() =>
      DateTime.now().toUtc().add(Duration(milliseconds: _ticks++));

  void check() {
    if (!online) throw DioException(requestOptions: RequestOptions(path: '/'));
  }
}

class _Api extends Mock implements ApiService {
  _Api(this.server, this.userId);
  final _Server server;
  final String userId;

  @override
  Future<String> getUserKeyIdentity(String userId) async {
    server.check();
    final bundle = server.registered[userId];
    if (bundle == null) throw _refused(404, 'peer_keys_unavailable');
    return base64.encode(bundle.identityPublic);
  }

  @override
  Future<Map<String, dynamic>> getUserKeyBundle(String userId) async {
    server.check();
    final refused = server.refuseBundle;
    if (refused != null) throw refused;
    final bundle = server.registered[userId]!;
    final index =
        server.nextKey.update(userId, (i) => i + 1, ifAbsent: () => 0);
    server.bundleFetches.add(userId);
    return {
      ...bundle.toJson(),
      'one_time_prekey': bundle.oneTimePreKeys[index].toJson(),
      'kyber_prekey': bundle.kyberPreKeys[index].toJson(),
    };
  }

  @override
  Future<Map<String, dynamic>> getConversationById(String id) async => {
        'id': id,
        'conversation_type': 'group',
        'created_at': '2026-01-01T00:00:00Z',
        'epoch': server.epoch,
        'members': [
          for (final member in server.members)
            {
              'id': member,
              'display_name': member,
              'created_at': '2026-01-01T00:00:00Z'
            }
        ],
      };

  @override
  Future<dynamic> sendMessage(String conversationId,
      {required String ciphertextBase64,
      required String envelopeType,
      required int protocolVersion,
      int? conversationEpoch,
      String? recipientId}) async {
    server.check();
    final message = {
      'id': 'm${server.messages.length + 1}',
      'conversation_id': conversationId,
      'sender_id': userId,
      'sender_display_name': userId,
      'created_at': server.now().toIso8601String(),
      'ciphertext': ciphertextBase64,
      'envelope_type': envelopeType,
      'protocol_version': protocolVersion,
      'recipient_id': recipientId,
    };
    server.beforeStore?.call(message);
    if (envelopeType == 'signal_group' && conversationEpoch != server.epoch) {
      throw _refused(409, null);
    }
    server.messages.add(message);
    return message;
  }
}

/// Sends as Alice with a group key made on another phone.
class _OldKey {
  _OldKey(this.server);
  final _Server server;
  final signal = SignalClient(InMemoryKeyStorage());

  Future<Uint8List> key() async => (await signal.prepareGroupKey(
          ownUserId: 'alice', conversationId: _group, currentEpoch: 0))
      .distribution;

  Future<void> write(String text) async {
    final ciphertext = await signal.encryptGroupMessage(
        ownUserId: 'alice',
        conversationId: _group,
        plaintext: encodeTextEnvelope(text));
    await _Api(server, 'alice').sendMessage(_group,
        ciphertextBase64: base64.encode(ciphertext),
        envelopeType: 'signal_group',
        protocolVersion: 1,
        conversationEpoch: server.epoch);
  }
}

class _Phone {
  _Phone(this.server, this.userId);
  final _Server server;
  final String userId;
  final store = InMemoryKeyStorage();
  late final signal = SignalClient(store);
  late final api = _Api(server, userId);
  late final sender = MessageSender(signal, api, store, userId);
  late final decryptor =
      MessageDecryptor(signal, store, userId, api.getUserKeyIdentity);

  Future<void> register() async {
    server.registered[userId] =
        await signal.generateInitialKeys(otpkCount: 8, kyberCount: 8);
    server.nextKey.remove(userId);
  }

  Future<void> refreshGroupKeys() => signal.refreshGroupKeys(() async {
        server.check();
        server.epoch++;
        return server.now();
      });

  Future<SentMessage> write(String text, {String? to}) => sender.send(
      Conversation(
          id: to == null ? _group : 'direct',
          type: to == null ? 'group' : 'direct',
          otherUserId: to,
          createdAt: DateTime(2026),
          unreadCount: 0),
      encodeTextEnvelope(text));

  /// What the server returns for this person: newest first, page by page.
  List<Message> page({int from = 0, int? to}) => [
        for (final message in server.messages.sublist(from, to).reversed)
          if (message['recipient_id'] == null ||
              message['recipient_id'] == userId)
            Message.fromJson(message)
      ];

  Future<DecryptedMessages> open([List<Message>? page]) =>
      decryptor.decrypt(page ?? this.page());

  Future<List<String?>> read([List<Message>? page]) async =>
      [for (final m in (await open(page)).messages.reversed) m.body];
}

void main() {
  final library = Platform.environment['ASIDE_CRYPTO_TEST_LIBRARY'];
  final skip = library == null
      ? 'Set ASIDE_CRYPTO_TEST_LIBRARY to run native protocol tests'
      : null;

  setUpAll(() async {
    if (library != null) {
      await RustLib.init(externalLibrary: ExternalLibrary.open(library));
    }
  });

  late _Server server;
  late _Phone alice, bob, cara;

  setUp(() async {
    server = _Server();
    alice = _Phone(server, 'alice');
    bob = _Phone(server, 'bob');
    cara = _Phone(server, 'cara');
    if (library == null) return;
    await alice.register();
    await bob.register();
    await cara.register();
    server.members.addAll(['alice', 'bob', 'cara']);
  });

  Future<Uint8List?> trusted(_Phone phone, String peer) async =>
      (await phone.store.loadPeerIdentityInfo(peer))?.identityPublic;

  group('direct chats', () {
    test('messages arriving newest first are all read', () async {
      await alice.write('one', to: 'bob');
      await alice.write('two', to: 'bob');
      expect(await bob.read(), ['one', 'two']);
      await bob.write('three', to: 'alice');
      await alice.write('four', to: 'bob');
      await alice.write('five', to: 'bob');
      expect(await bob.read(), ['one', 'two', 'three', 'four', 'five']);
      expect(await alice.read(), ['one', 'two', 'three', 'four', 'five']);
      expect(await trusted(bob, 'alice'),
          server.registered['alice']!.identityPublic);
    });

    test('a first message waits when its sender can’t be checked', () async {
      await alice.write('hello', to: 'bob');
      final page = bob.page();
      server.online = false;
      expect(await bob.read(page), [null]);
      expect(await trusted(bob, 'alice'), isNull);
      expect(await bob.store.loadSession('alice'), isNull);
      expect(await bob.store.listOneTimePreKeyIds(), hasLength(8));
      server.online = true;
      expect(await bob.read(page), ['hello']);
      expect(await bob.store.listOneTimePreKeyIds(), hasLength(7));
    });

    test('an established chat doesn’t need the check', () async {
      await alice.write('one', to: 'bob');
      await bob.read();
      await bob.write('two', to: 'alice');
      await alice.read();
      await alice.write('three', to: 'bob');
      final page = bob.page();
      server.online = false;
      expect(await bob.read(page), ['one', 'two', 'three']);
    });

    test('an opening message from an unregistered key is never trusted',
        () async {
      final impostor = _Phone(server, 'alice');
      final real = server.registered['alice']!;
      await impostor.register();
      server.registered['alice'] = real;
      await impostor.write('it’s me', to: 'bob');
      final result = await bob.open();
      expect(result.messages.single.body, isNull);
      expect(result.changedSenders, isEmpty);
      expect(await trusted(bob, 'alice'), isNull);
    });

    test('a new phone needs a yes before anything is read or sent', () async {
      await alice.write('one', to: 'bob');
      await bob.read();
      await bob.write('two', to: 'alice');
      await alice.read();
      final session = await alice.store.loadSession('bob');
      final before = await trusted(alice, 'bob');

      final newPhone = _Phone(server, 'bob');
      await newPhone.register();
      await newPhone.write('new phone!', to: 'alice');
      final sent = server.messages.length;

      final held = await alice.open();
      expect(held.changedSenders, {'bob'});
      expect(held.messages.first.body, isNull);
      await expectLater(
          alice.write('still you?', to: 'bob'),
          throwsA(isA<RecipientsChanged>()
              .having((e) => e.userIds, 'people', ['bob'])));
      expect(server.messages, hasLength(sent));
      expect(await alice.store.loadSession('bob'), session);
      expect(await trusted(alice, 'bob'), before);

      await alice.sender.accept(['bob']);
      expect(await alice.read(), ['one', 'two', 'new phone!']);
      await alice.write('welcome back', to: 'bob');
      expect((await newPhone.read()).last, 'welcome back');
      expect((await alice.open()).changedSenders, isEmpty);
    });

    test('a new phone is asked about when only the session was saved',
        () async {
      await alice.write('one', to: 'bob');
      await bob.read();
      await bob.write('two', to: 'alice');
      await alice.read();
      final before = await trusted(alice, 'bob');
      final session = await alice.store.loadSession('bob');
      alice.store.forgetTrustedKey('bob');

      final newPhone = _Phone(server, 'bob');
      await newPhone.register();
      await newPhone.write('new phone!', to: 'alice');
      final held = await alice.open();
      expect(held.changedSenders, {'bob'});
      expect(held.messages.first.body, isNull);
      expect(await alice.store.loadSession('bob'), session);
      expect(await trusted(alice, 'bob'), before);

      await alice.sender.accept(['bob']);
      expect(await alice.read(), ['one', 'two', 'new phone!']);
    });

    test('a saved session keeps working when its key wasn’t recorded',
        () async {
      await alice.write('one', to: 'bob');
      await bob.read();
      bob.store.forgetTrustedKey('alice');
      await alice.write('two', to: 'bob');
      final opened = await bob.open();
      expect(opened.changedSenders, isEmpty);
      expect(opened.messages.first.body, 'two');
      expect(await trusted(bob, 'alice'),
          server.registered['alice']!.identityPublic);
    });

    test('a failed save loses nothing', () async {
      await alice.write('hello', to: 'bob');
      bob.store.failNextApply = true;
      expect(await bob.read(), [null]);
      expect(await bob.read(), ['hello']);
    });

    test('sending while receiving keeps every message', () async {
      await alice.write('start', to: 'bob');
      await bob.read();
      await bob.write('ok', to: 'alice');
      await alice.read();
      for (var round = 0; round < 5; round++) {
        final aliceSees = alice.page();
        final bobSees = bob.page();
        await Future.wait([
          alice.write('a$round', to: 'bob'),
          alice.read(aliceSees),
          bob.write('b$round', to: 'alice'),
          bob.read(bobSees),
        ]);
      }
      final everything = await alice.read();
      expect(everything, hasLength(12));
      expect(everything, isNot(contains(null)));
      expect(await bob.read(), everything);
    });

    test('both opening at once ends with a working chat', () async {
      await Future.wait([
        alice.write('hi bob', to: 'bob'),
        bob.write('hi alice', to: 'alice')
      ]);
      expect(await alice.read(), unorderedEquals(['hi bob', 'hi alice']));
      expect(await bob.read(), unorderedEquals(['hi bob', 'hi alice']));
      await alice.write('works', to: 'bob');
      await bob.write('both ways', to: 'alice');
      expect((await bob.read()), contains('works'));
      expect((await alice.read()), contains('both ways'));
    });

    test('a session saved for another key is rebuilt', () async {
      await alice.write('one', to: 'bob');
      await cara.write('hi', to: 'bob');
      // Alice trusts Bob but holds a session made with Cara's key.
      await alice.write('hey', to: 'cara');
      await alice.store
          .saveSession('bob', (await alice.store.loadSession('cara'))!);
      final fetches = server.bundleFetches.length;
      await alice.write('two', to: 'bob');
      expect(server.bundleFetches.length, fetches + 1);
      expect((await bob.read()), containsAll(<String>['one', 'two']));
    });

    test('a session saved without a trusted key is checked before use',
        () async {
      await alice.write('one', to: 'bob');
      final session = (await alice.store.loadSession('bob'))!;
      final upgraded = _Phone(server, 'alice');
      await upgraded.store
          .saveIdentityKeyPair((await alice.store.loadIdentityKeyPair())!);
      await upgraded.store.saveSession('bob', session);
      final fetches = server.bundleFetches.length;
      await upgraded.write('two', to: 'bob');
      expect(server.bundleFetches.length, fetches);
      expect(await trusted(upgraded, 'bob'),
          server.registered['bob']!.identityPublic);
      expect(await bob.read(), ['one', 'two']);
    });

    test('says when someone can’t be messaged yet', () async {
      server.registered.remove('bob');
      await expectLater(
          alice.write('hi', to: 'bob'), throwsA(isA<RecipientsNotReady>()));
      server.registered['bob'] = (await bob.signal.currentPublicBundle())!;
      server.refuseBundle = _refused(429, 'key_bundle_limit', retryAfter: 3600);
      await expectLater(
          alice.write('hi', to: 'bob'),
          throwsA(isA<RecipientsNotReady>()
              .having((e) => e.retryAfter, 'wait', const Duration(hours: 1))));
      server.refuseBundle = _refused(500, null);
      await expectLater(
          alice.write('hi', to: 'bob'), throwsA(isA<DioException>()));
      expect(server.messages, isEmpty);
    });
  }, skip: skip);

  group('groups', () {
    test('everyone reads it, and the key goes out once', () async {
      await alice.write('one');
      await alice.write('two');
      expect(await bob.read(), ['one', 'two']);
      expect(await cara.read(), ['one', 'two']);
      expect(server.messages.where((m) => m['envelope_type'] == 'signal_skdm'),
          hasLength(2));
      // Reading again applies nothing twice.
      expect(await bob.read(), ['one', 'two']);
      expect((await bob.open()).gotGroupKey, isFalse);
    });

    test('someone without messaging set up catches up later', () async {
      final bundle = server.registered.remove('cara')!;
      final sent = await alice.write('one');
      expect(sent.notReady, {'cara'});
      expect(await bob.read(), ['one']);
      expect(await cara.read(), [null]);
      server.registered['cara'] = bundle;
      expect((await alice.write('two')).notReady, isEmpty);
      expect(await cara.read(), ['one', 'two']);
      expect(await bob.read(), ['one', 'two']);
    });

    test('nothing is sent when nobody can read it', () async {
      server.registered
        ..remove('bob')
        ..remove('cara');
      await expectLater(
          alice.write('hello?'), throwsA(isA<RecipientsNotReady>()));
      expect(server.messages, isEmpty);
    });

    test('an interrupted first send only finishes what’s missing', () async {
      server.beforeStore = (message) {
        if (message['recipient_id'] == 'cara') throw _refused(500, null);
      };
      await expectLater(alice.write('one'), throwsA(isA<DioException>()));
      expect(server.bundleFetches, ['bob', 'cara']);
      server.beforeStore = null;
      await alice.write('one');
      expect(server.bundleFetches, ['bob', 'cara']);
      expect([for (final m in server.messages) m['recipient_id']],
          ['bob', 'cara', null]);
      expect(await cara.read(), ['one']);
    });

    test('a group key that can’t be used yet is kept for later', () async {
      await alice.write('one');
      final keyPage = bob.page(to: 2);
      final messagePage = bob.page(from: 2);
      server.online = false;
      expect(await bob.read(keyPage), isEmpty);
      expect(await bob.read(messagePage), [null]);
      server.online = true;
      // The page with the key isn't loaded again.
      final later = await bob.open(messagePage);
      expect(later.messages.single.body, 'one');
      expect(later.gotGroupKey, isTrue);
      expect(await bob.store.loadWaitingGroupKeys(_group), isEmpty);
    });

    test('a key decrypted just before a crash is still applied', () async {
      await alice.write('one');
      final key =
          bob.page().singleWhere((m) => m.envelopeType == 'signal_skdm');
      await bob.signal.decryptMessageFrom('bob', 'alice', key.protocolVersion!,
          base64.decode(key.ciphertextBase64!),
          messageId: key.id,
          fetchIdentity: () => bob.api.getUserKeyIdentity('alice'));
      expect(await bob.read(), ['one']);
      expect(await bob.store.loadPlaintext(key.id), SignalClient.handledText);
    });

    test('a member with a new phone is asked about before anything goes out',
        () async {
      await alice.write('one');
      await bob.read();
      final newPhone = _Phone(server, 'bob');
      await newPhone.register();
      server.epoch++;
      final sent = server.messages.length;
      await expectLater(
          alice.write('two'),
          throwsA(isA<RecipientsChanged>()
              .having((e) => e.userIds, 'people', ['bob'])));
      expect(server.messages, hasLength(sent));
      await alice.sender.accept(['bob']);
      await alice.write('two');
      expect((await newPhone.read()).last, 'two');
      expect((await cara.read()).last, 'two');
    });

    test('a member who leaves can’t read what comes next', () async {
      await alice.write('one');
      await cara.read();
      server.members.remove('cara');
      server.epoch++;
      await alice.write('two');
      expect(await bob.read(), ['one', 'two']);
      expect(await cara.read(), ['one', null]);
    });

    test('retries once when membership changes mid-send', () async {
      await alice.write('one');
      var moved = false;
      server.beforeStore = (message) {
        if (!moved && message['envelope_type'] == 'signal_group') {
          moved = true;
          server.epoch++;
        }
      };
      await alice.write('two');
      expect(await bob.read(), ['one', 'two']);
    });

    test('a group key saved before the refresh can’t open newer messages',
        () async {
      await alice.write('hi');
      await bob.read();
      final oldKey = _OldKey(server);
      await bob.signal.processGroupSenderKeyFrom(
          senderUserId: 'alice',
          conversationId: _group,
          skdmBytes: await oldKey.key(),
          sentAt: server.now());
      await oldKey.write('old key');
      expect(await bob.read(), ['hi', 'old key']);

      await bob.refreshGroupKeys();
      await oldKey.write('old key again');
      expect((await bob.read()).last, isNull);
      await alice.write('new key');
      await oldKey.write('old key once more');
      expect((await bob.read()).skip(2), [null, 'new key', null]);
    });

    test('a leftover copy of an old group key stays with the old ones',
        () async {
      final oldKey = _OldKey(server);
      final key = encodeGroupSkdmEnvelope(
          groupConversationId: _group, skdmBytes: await oldKey.key());
      await _Api(server, 'alice').sendMessage(_group,
          ciphertextBase64: base64.encode(key),
          envelopeType: 'signal_skdm',
          protocolVersion: 2,
          recipientId: 'bob');
      // Decrypted by an older version, which was closed before applying it.
      await bob.store.savePlaintext('m1', utf8.decode(key));
      await bob.refreshGroupKeys();
      await oldKey.write('hello');
      final opened = await bob.open();
      expect(opened.gotGroupKey, isTrue);
      expect(opened.messages.single.body, isNull);
    });

    test('nothing sent around the refresh is lost', () async {
      await alice.write('one');
      await bob.read();
      await alice.write('two');
      await cara.write('three');
      await bob.refreshGroupKeys();
      await cara.write('four');
      await alice.write('five');
      expect(await bob.read(), ['one', 'two', 'three', 'four', 'five']);
      expect(await cara.read(), ['one', 'two', 'three', 'four', 'five']);
      await cara.refreshGroupKeys();
      await bob.write('six');
      await alice.write('seven');
      for (final phone in [alice, bob, cara]) {
        expect((await phone.read()).skip(5), ['six', 'seven']);
      }
    });

    test('a key that arrives during the refresh counts as new', () async {
      await alice.write('one');
      await bob.read();
      final answer = Completer<void>();
      final refreshing = bob.signal.refreshGroupKeys(() async {
        server.epoch++;
        final time = server.now();
        await answer.future;
        return time;
      });
      await alice.write('two');
      final reading = bob.read();
      await pumpEventQueue();
      answer.complete();
      await refreshing;
      expect(await reading, ['one', 'two']);
      await alice.write('three');
      expect(await bob.read(), ['one', 'two', 'three']);
    });

    test('a failed refresh changes nothing and is tried again', () async {
      await alice.write('one');
      await bob.read();
      server.online = false;
      await expectLater(bob.refreshGroupKeys(), throwsA(isA<DioException>()));
      server.online = true;
      expect(await bob.store.loadGroupKeysRefreshedAt(), isNull);
      await alice.write('two');
      expect(await bob.read(), ['one', 'two']);
      await bob.refreshGroupKeys();
      final epoch = server.epoch;
      await bob.refreshGroupKeys();
      expect(server.epoch, epoch);
      await alice.write('three');
      expect(await bob.read(), ['one', 'two', 'three']);
    });

    test('a phone with new keys needs no refresh', () async {
      await bob.signal.skipGroupKeyRefresh();
      await bob.refreshGroupKeys();
      expect(server.epoch, 0);
      await alice.write('one');
      expect(await bob.read(), ['one']);
    });

    test('old group keys stop working for good after 60 days', () async {
      await alice.write('one');
      await bob.store.saveGroupKeysRefreshedAt(
          DateTime.now().toUtc().subtract(const Duration(days: 61)));
      final old = Message.fromJson({
        ...server.messages.last,
        'created_at': DateTime.now()
            .toUtc()
            .subtract(const Duration(days: 62))
            .toIso8601String(),
      });
      expect(await bob.read([old]), [null]);
    });

    test('a group key only counts for the group it arrived in', () async {
      await alice.write('hi', to: 'bob');
      final key = await alice.signal.prepareGroupKey(
          ownUserId: 'alice', conversationId: _group, currentEpoch: 0);
      final wrapped = await alice.signal.encryptMessageFor(
          'alice',
          'bob',
          encodeGroupSkdmEnvelope(
              groupConversationId: _group, skdmBytes: key.distribution));
      await alice.api.sendMessage('0f9d1a52-2f0b-4b5e-9f0e-0a6d5a1f7c11',
          ciphertextBase64: base64.encode(wrapped.ciphertext),
          envelopeType: 'signal_skdm',
          protocolVersion: wrapped.messageType,
          recipientId: 'bob');
      expect((await bob.open()).gotGroupKey, isFalse);
      expect(await bob.store.loadSenderKey(_group, 'alice'), isNull);
    });
  }, skip: skip);
}
