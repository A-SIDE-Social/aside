import 'package:aside/core/crypto/key_registry_sync.dart';
import 'package:aside/core/crypto/key_storage.dart';
import 'package:aside/core/crypto/message_decryptor.dart';
import 'package:aside/core/crypto/message_sender.dart';
import 'package:aside/core/crypto/signal_client.dart';
import 'package:aside/core/services/socket_service.dart';
import 'package:aside/features/conversations/conversation_detail_screen.dart';
import 'package:aside/models/models.dart';
import 'package:aside/providers/providers.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../../../helpers/fixtures.dart';
import '../../../helpers/mocks.dart';

class _Signal extends Mock implements SignalClient {}

class _Sync extends Mock implements KeyRegistrySync {}

class _Socket extends Mock implements SocketService {}

class _Sender extends Mock implements MessageSender {}

/// Treats the ciphertext as the text, so the screen can be tested alone.
class _Decryptor extends Fake implements MessageDecryptor {
  Set<String> changed = {};

  @override
  Future<DecryptedMessages> decrypt(List<Message> raw) async =>
      DecryptedMessages([
        for (final m in raw)
          m.isEncryptedEnvelope && !changed.contains(m.senderId)
              ? m.copyWithEnvelope(body: m.ciphertextBase64)
              : m
      ], {
        for (final m in raw)
          if (changed.contains(m.senderId)) m.senderId
      }, false);
}

Map<String, dynamic> _message(int n,
        {String? secret, String from = 'user-2'}) =>
    {
      'id': 'm$n',
      'conversation_id': 'conv-1',
      'sender_id': from,
      'sender_display_name': 'Other User',
      'created_at': DateTime.utc(2026, 12, 1, 12, n).toIso8601String(),
      if (secret == null) 'body': 'plain $n',
      if (secret != null) ...{
        'ciphertext': secret,
        'envelope_type': 'signal_1to1',
        'protocol_version': 3,
      },
    };

void main() {
  const marker = 'Earlier messages weren’t end-to-end encrypted';
  late MockApiService api;
  late _Signal signal;
  late _Sender sender;
  late _Decryptor decryptor;
  late Map<String, dynamic> conversation;
  late List<Map<String, dynamic>> newestFirst;

  setUpAll(() {
    registerFallbackValue(Uint8List(0));
    registerFallbackValue(testConversation());
  });

  setUp(() {
    api = MockApiService();
    signal = _Signal();
    sender = _Sender();
    decryptor = _Decryptor();
    conversation = conversationJson();
    newestFirst = [];
    when(() => api.getConversationById(any()))
        .thenAnswer((_) async => conversation);
    when(() => api.getConversations()).thenAnswer((_) async => []);
    when(() => api.markAsRead(any())).thenAnswer((_) async {});
    when(() => api.getMessages(any(), before: any(named: 'before'))).thenAnswer(
        (_) async => {'messages': newestFirst, 'has_older_messages': false});
    when(() => signal.peerIdentityInfo(any())).thenAnswer((_) async => null);
    when(() => sender.accept(any())).thenAnswer((_) async {});
  });

  Future<void> open(WidgetTester tester) async {
    final sync = _Sync();
    final socket = _Socket();
    when(() =>
            sync.ensureKeysInitialized(ownerUserId: any(named: 'ownerUserId')))
        .thenAnswer((_) async => false);
    when(() => sync.replenishIfNeeded())
        .thenAnswer((_) async => (otpks: 0, kyber: 0));
    when(() => socket.newMessages).thenAnswer((_) => const Stream.empty());
    final container = ProviderContainer(overrides: [
      apiServiceProvider.overrideWithValue(api),
      signalClientProvider.overrideWithValue(signal),
      socketServiceProvider.overrideWithValue(socket),
      messageSenderProvider.overrideWithValue(sender),
      messageDecryptorProvider.overrideWithValue(decryptor),
      authProvider.overrideWith(() => AuthNotifier(
            secureStorage: MockSecureStorage(),
            apiService: api,
            keyRegistrySync: sync,
            autoInitialize: false,
            initialUser: User.fromJson(userJson(id: 'user-1')),
          )),
    ]);
    addTearDown(container.dispose);
    await container.read(authProvider.notifier).retryKeyRegistration();
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(
          home: ConversationDetailScreen(conversationId: 'conv-1')),
    ));
    await tester.pumpAndSettle();
  }

  Future<void> type(WidgetTester tester, String text) async {
    await tester.enterText(find.byType(TextField), text);
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await tester.pumpAndSettle();
  }

  String draft(WidgetTester tester) =>
      tester.widget<TextField>(find.byType(TextField)).controller!.text;

  double top(WidgetTester tester, String text) =>
      tester.getTopLeft(find.text(text)).dy;

  testWidgets('the marker sits between old and encrypted messages',
      (tester) async {
    conversation['last_unencrypted_at'] = '2026-12-01T12:02:00.000Z';
    newestFirst = [
      _message(4, secret: 'secret 4'),
      _message(3, secret: 'secret 3'),
      _message(2),
      _message(1),
    ];
    await open(tester);
    expect(find.text(marker), findsOneWidget);
    expect(top(tester, 'plain 2'), lessThan(top(tester, marker)));
    expect(top(tester, marker), lessThan(top(tester, 'secret 3')));
    expect(find.byIcon(Icons.lock_rounded), findsOneWidget);
  });

  testWidgets('the marker goes on top when the old messages aren’t shown',
      (tester) async {
    conversation['last_unencrypted_at'] = '2026-01-01T12:00:00.000Z';
    newestFirst = [_message(3, secret: 'secret 3')];
    await open(tester);
    expect(top(tester, marker), lessThan(top(tester, 'secret 3')));
  });

  testWidgets('a fully encrypted group has the lock and no marker',
      (tester) async {
    conversation = {
      'id': 'conv-1',
      'conversation_type': 'group',
      'name': 'Trip',
      'created_at': '2026-01-01T00:00:00.000Z',
      'members': [userJson(id: 'user-1'), userJson(id: 'user-2')],
    };
    newestFirst = [_message(1, secret: 'secret 1')];
    await open(tester);
    expect(find.text(marker), findsNothing);
    expect(find.byIcon(Icons.lock_rounded), findsOneWidget);
  });

  testWidgets('says yes before sending to a new phone', (tester) async {
    newestFirst = [_message(1, secret: 'secret 1')];
    var accepted = false;
    when(() => sender.accept(any())).thenAnswer((_) async => accepted = true);
    when(() => sender.send(any(), any())).thenAnswer((_) async {
      if (!accepted) throw const RecipientsChanged(['user-2']);
      return SentMessage(
          Message.fromJson(messageJson(id: 'mine', body: 'hello again')));
    });
    await open(tester);

    await type(tester, 'hello again');
    expect(find.text('Messaging was set up again'), findsOneWidget);
    await tester.tap(find.text('Not now'));
    await tester.pumpAndSettle();
    expect(accepted, isFalse);
    expect(draft(tester), 'hello again');

    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    verify(() => sender.accept({'user-2'})).called(1);
    expect(draft(tester), isEmpty);
  });

  testWidgets('held back messages show after the change is accepted',
      (tester) async {
    decryptor.changed = {'user-2'};
    newestFirst = [_message(1, secret: 'secret 1')];
    when(() => sender.accept(any()))
        .thenAnswer((_) async => decryptor.changed = {});
    await open(tester);
    expect(find.text('secret 1'), findsNothing);
    await tester.tap(find.text('Review'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Other User set up messaging again, usually'),
        findsOneWidget);
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(find.text('secret 1'), findsOneWidget);
    expect(find.text('Review'), findsNothing);
  });

  testWidgets('a banner stays until a known change is accepted',
      (tester) async {
    when(() => signal.peerIdentityInfo('user-2')).thenAnswer((_) async =>
        PeerIdentityInfo(identityPublic: Uint8List(33))
            .withPending(Uint8List.fromList(List.filled(33, 1))));
    newestFirst = [_message(1, secret: 'secret 1')];
    await open(tester);
    expect(find.text('Review'), findsOneWidget);
  });

  for (final (error, notice) in <(Object, String)>[
    (const RecipientsNotReady(), 'They need to open A/SIDE'),
    (const RecipientsNotReady(Duration(hours: 1)), 'in about an hour'),
    (const RecipientsNotReady(Duration(minutes: 90)), 'in about 2 hours'),
    (const RecipientsNotReady(Duration(seconds: 5)), 'in 1 min'),
    (DioException(requestOptions: RequestOptions(path: '/')), 'No connection'),
    (StateError('private detail'), 'Couldn’t send that'),
  ]) {
    testWidgets('keeps the draft and explains: $notice', (tester) async {
      when(() => sender.send(any(), any())).thenThrow(error);
      await open(tester);
      await type(tester, 'don’t lose me');
      expect(find.textContaining(notice), findsOneWidget);
      expect(find.textContaining('private detail'), findsNothing);
      expect(draft(tester), 'don’t lose me');
    });
  }
}
