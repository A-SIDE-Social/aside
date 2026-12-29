import 'dart:typed_data';

import 'package:aside/core/crypto/key_storage.dart';
import 'package:aside/models/models.dart';
import 'package:aside/src/rust/api/prekeys.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class _Platform extends Mock implements FlutterSecureStorage {}

Uint8List _bytes(int value) => Uint8List.fromList(List.filled(33, value));

void main() {
  late Map<String, String> values;
  late _Platform platform;

  /// How many more writes or deletes succeed. Null means no limit.
  int? allowed;

  void step() {
    final left = allowed;
    if (left == null) return;
    if (left == 0) throw StateError('app was killed');
    allowed = left - 1;
  }

  setUp(() {
    values = {'auth_token': 'kept'};
    allowed = null;
    platform = _Platform();
    when(() => platform.read(key: any(named: 'key')))
        .thenAnswer((i) async => values[i.namedArguments[#key]]);
    when(() => platform.readAll()).thenAnswer((_) async => Map.of(values));
    when(() =>
            platform.write(key: any(named: 'key'), value: any(named: 'value')))
        .thenAnswer((i) async {
      step();
      values[i.namedArguments[#key] as String] =
          i.namedArguments[#value] as String;
    });
    when(() => platform.delete(key: any(named: 'key'))).thenAnswer((i) async {
      step();
      values.remove(i.namedArguments[#key]);
    });
  });

  Future<SecureKeyStorage> seeded() async {
    final storage = SecureKeyStorage(storage: platform);
    await storage.saveOneTimePreKey(OneTimePreKey(
        id: 7, serialized: Uint8List(1), publicKey: Uint8List(33)));
    await storage.saveSession('friend', _bytes(1));
    return storage;
  }

  CryptoUpdate received() => CryptoUpdate(
        peerUserId: 'friend',
        session: _bytes(2),
        identity: PeerIdentityInfo(identityPublic: _bytes(5)),
        usedOneTimePreKey: 7,
        plaintext: (id: 'm1', text: 'hello'),
      );

  Future<List<Object?>> snapshot(SecureKeyStorage storage) async => [
        (await storage.loadSession('friend'))!.first,
        (await storage.loadPeerIdentityInfo('friend'))?.identityPublic.first,
        await storage.loadPlaintext('m1'),
        (await storage.loadOneTimePreKey(7))?.id,
      ];

  test('being killed at any point leaves the old state or the new one',
      () async {
    final outcomes = <String>{};
    for (var steps = 0;; steps++) {
      values = {};
      allowed = null;
      final storage = await seeded();
      allowed = steps;
      var finished = true;
      try {
        await storage.apply(received());
      } on StateError {
        finished = false;
      }
      allowed = null;
      final reopened = SecureKeyStorage(storage: platform);
      await reopened.recover();
      final state = await snapshot(reopened);
      expect(state,
          anyOf(equals([1, null, null, 7]), equals([2, 5, 'hello', null])),
          reason: 'after $steps steps');
      expect(values.keys.where((key) => key.contains('journal')), isEmpty);
      outcomes.add('$state');
      if (finished) break;
    }
    expect(outcomes, hasLength(2));
  });

  test('an unfinished save is completed before the next one', () async {
    final storage = await seeded();
    allowed = 2;
    await expectLater(storage.apply(received()), throwsStateError);
    allowed = null;
    await storage.apply(CryptoUpdate(peerUserId: 'friend', session: _bytes(3)));
    expect(await snapshot(storage), [3, 5, 'hello', null]);
  });

  test('wiping drops an unfinished save for good', () async {
    final storage = await seeded();
    allowed = 2;
    await expectLater(storage.apply(received()), throwsStateError);
    allowed = null;
    await storage.wipe();
    await SecureKeyStorage(storage: platform).recover();
    expect(values, {'auth_token': 'kept'});
  });

  test('keeps group key progress and waiting group keys', () async {
    final storage = SecureKeyStorage(storage: platform);
    final delivery = GroupKeyDelivery(
        epoch: 4,
        distribution: _bytes(9),
        delivered: const {'a'}).withDelivered('b');
    await storage.apply(CryptoUpdate(
        delivery: (conversationId: 'g', ownUserId: 'me', value: delivery)));
    final loaded = (await storage.loadGroupKeyDelivery('g', 'me'))!;
    expect(loaded.epoch, 4);
    expect(loaded.distribution, _bytes(9));
    expect(loaded.delivered, {'a', 'b'});

    final message = Message(
        id: 'k1',
        conversationId: 'g',
        senderId: 'a',
        createdAt: DateTime.utc(2026),
        senderDisplayName: 'A',
        ciphertextBase64: 'AQ==',
        envelopeType: 'signal_skdm',
        protocolVersion: 2);
    await storage.saveWaitingGroupKey(message);
    expect(await storage.loadWaitingGroupKeys('other'), isEmpty);
    final waiting = (await storage.loadWaitingGroupKeys('g')).single;
    expect(waiting.toJson(), message.toJson());

    final reopened = SecureKeyStorage(storage: platform);
    expect(await reopened.loadWaitingGroupKeys('g'), hasLength(1));
    await reopened.deleteWaitingGroupKey(message);
    expect(await reopened.loadWaitingGroupKeys('g'), isEmpty);
    expect(await SecureKeyStorage(storage: platform).loadWaitingGroupKeys('g'),
        isEmpty);
  });

  test('group keys sent after the refresh are kept apart', () async {
    final storage = SecureKeyStorage(storage: platform);
    CryptoUpdate key(int value, {bool afterRefresh = false}) => CryptoUpdate(
        senderKey: (
          conversationId: 'chat',
          senderUserId: 'friend',
          record: _bytes(value)
        ),
        afterRefresh: afterRefresh,
        plaintext: (id: 'm$value', text: 'handled'));
    Future<List<int?>> saved() async => [
          (await storage.loadSenderKey('chat', 'friend'))?.first,
          (await storage.loadSenderKey('chat', 'friend', afterRefresh: true))
              ?.first,
        ];
    await storage.apply(key(1));
    expect(await saved(), [1, null]);
    await storage.apply(key(2, afterRefresh: true));
    expect(await saved(), [1, 2]);

    expect(await storage.loadGroupKeysRefreshedAt(), isNull);
    final time = DateTime.utc(2026, 12, 28, 12, 30, 15, 250);
    await storage.saveGroupKeysRefreshedAt(time.toLocal());
    expect(await SecureKeyStorage(storage: platform).loadGroupKeysRefreshedAt(),
        time);
    await storage.wipe();
    expect(await saved(), [null, null]);
    expect(await storage.loadGroupKeysRefreshedAt(), isNull);
  });

  test('waiting group keys are read once, and a damaged one is dropped',
      () async {
    final message = Message(
        id: 'k1',
        conversationId: 'g',
        senderId: 'a',
        createdAt: DateTime.utc(2026),
        senderDisplayName: 'A',
        ciphertextBase64: 'AQ==',
        envelopeType: 'signal_skdm');
    await SecureKeyStorage(storage: platform).saveWaitingGroupKey(message);
    final saved = values.keys.singleWhere((key) => key.endsWith('g:k1'));
    values[saved.replaceFirst('k1', 'k2')] = '{broken';
    clearInteractions(platform);

    final storage = SecureKeyStorage(storage: platform);
    expect((await storage.loadWaitingGroupKeys('g')).single.id, 'k1');
    await storage.loadWaitingGroupKeys('g');
    verify(() => platform.readAll()).called(1);
    expect(values.keys.where((key) => key.endsWith('k2')), isEmpty);

    await storage.wipe();
    expect(await storage.loadWaitingGroupKeys('g'), isEmpty);
  });

  test('a pending identity survives a reload', () async {
    final storage = SecureKeyStorage(storage: platform);
    await storage.savePeerIdentityInfo('friend',
        PeerIdentityInfo(identityPublic: _bytes(1)).withPending(_bytes(2)));
    final info = (await storage.loadPeerIdentityInfo('friend'))!;
    expect(info.identityPublic, _bytes(1));
    expect(info.pendingPublic, _bytes(2));
    expect(info.needsConfirmation, isTrue);
  });
}
