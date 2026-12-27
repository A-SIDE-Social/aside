import 'package:aside/core/network/api_service.dart';
import 'package:aside/features/settings/change_email_screen.dart';
import 'package:aside/features/settings/delete_account_screen.dart';
import 'package:aside/providers/auth_provider.dart';
import 'package:aside/providers/draft_provider.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:aside/core/crypto/key_registry_sync.dart';
import 'package:aside/core/services/socket_service.dart';
import 'package:aside/core/storage/secure_storage.dart';

import 'package:aside/models/models.dart';

class _Api extends Mock implements ApiService {}

class _Storage extends Mock implements SecureStorage {}

class _Sync extends Mock implements KeyRegistrySync {}

class _Socket extends Mock implements SocketService {}

class _Drafts extends Mock implements DraftStorage {}

DioException _refused(int status, String code) {
  final request = RequestOptions(path: '/');
  return DioException(
      requestOptions: request,
      response: Response(
          requestOptions: request, statusCode: status, data: {'code': code}));
}

void main() {
  late _Api api;
  late _Storage storage;
  late _Sync sync;
  late _Drafts drafts;
  late ProviderContainer container;

  setUp(() {
    api = _Api();
    storage = _Storage();
    sync = _Sync();
    drafts = _Drafts();
    when(() => drafts.clear(any())).thenAnswer((_) async {});
    when(() => storage.clearAll()).thenAnswer((_) async {});
    when(() => sync.resetKeys(revoke: any(named: 'revoke')))
        .thenAnswer((_) async {});
  });

  Future<void> open(WidgetTester tester, Widget screen,
      {String status = 'free'}) async {
    container = ProviderContainer(overrides: [
      draftStorageProvider.overrideWithValue(drafts),
      authProvider.overrideWith(() => AuthNotifier(
            apiService: api,
            secureStorage: storage,
            keyRegistrySync: sync,
            socketService: _Socket(),
            autoInitialize: false,
            initialUser: User(
                id: 'me',
                displayName: 'Me',
                email: 'old@example.com',
                subscriptionStatus: status,
                createdAt: DateTime(2026)),
          )),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.push(
                  context, MaterialPageRoute<void>(builder: (_) => screen)),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  Future<void> submit(WidgetTester tester, String label) async {
    await tester.tap(find.widgetWithText(FilledButton, label));
    await tester.pumpAndSettle();
  }

  group('changing the sign-in email', () {
    testWidgets('confirms both inboxes, then shows the new address',
        (tester) async {
      when(() => api.startEmailChange()).thenAnswer((_) async {});
      when(() => api.verifyEmailChange('111111'))
          .thenAnswer((_) async => 'ticket');
      when(() =>
              api.sendNewEmailCode(ticket: 'ticket', email: 'new@example.com'))
          .thenAnswer((_) async {});
      when(() => api.confirmEmailChange(
          ticket: 'ticket',
          email: 'new@example.com',
          code: '222222')).thenAnswer((_) async => 'new@example.com');
      await open(tester, const ChangeEmailScreen());
      expect(find.text('old@example.com'), findsOneWidget);

      await submit(tester, 'Email me a code');
      await tester.enterText(find.byType(TextField), '111111');
      await tester.pump();
      await submit(tester, 'Continue');
      await tester.enterText(find.byType(TextField), ' New@Example.com ');
      await tester.pump();
      await submit(tester, 'Send code');
      expect(container.read(authProvider).user!.email, 'old@example.com');
      expect(
          find.textContaining('already has an A/SIDE account'), findsOneWidget);

      await tester.enterText(find.byType(TextField), '222222');
      await tester.pump();
      await submit(tester, 'Change email');
      expect(container.read(authProvider).user!.email, 'new@example.com');
      expect(find.byType(ChangeEmailScreen), findsNothing);
    });

    testWidgets('a wrong code keeps the step and the old address',
        (tester) async {
      when(() => api.startEmailChange()).thenAnswer((_) async {});
      when(() => api.verifyEmailChange(any()))
          .thenThrow(_refused(400, 'otp_invalid'));
      await open(tester, const ChangeEmailScreen());
      await submit(tester, 'Email me a code');
      await tester.enterText(find.byType(TextField), '999999');
      await tester.pump();
      await submit(tester, 'Continue');
      expect(find.textContaining('incorrect or expired'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, 'Continue'), findsOneWidget);
      expect(container.read(authProvider).user!.email, 'old@example.com');
    });

    testWidgets('an expired change starts over', (tester) async {
      when(() => api.startEmailChange()).thenAnswer((_) async {});
      when(() => api.verifyEmailChange(any())).thenAnswer((_) async => 't');
      when(() => api.sendNewEmailCode(
              ticket: any(named: 'ticket'), email: any(named: 'email')))
          .thenThrow(_refused(409, 'email_change_restart'));
      await open(tester, const ChangeEmailScreen());
      await submit(tester, 'Email me a code');
      await tester.enterText(find.byType(TextField), '111111');
      await tester.pump();
      await submit(tester, 'Continue');
      await tester.enterText(find.byType(TextField), 'new@example.com');
      await tester.pump();
      await submit(tester, 'Send code');
      expect(find.textContaining('start again'), findsOneWidget);
      expect(
          find.widgetWithText(FilledButton, 'Email me a code'), findsOneWidget);
    });
  });

  group('deleting the account', () {
    testWidgets('needs the code, then clears this device', (tester) async {
      when(() => api.requestAccountDeletion()).thenAnswer((_) async {});
      when(() => api.deleteMe('123456')).thenAnswer((_) async {});
      await open(tester, const DeleteAccountScreen());
      expect(find.text('Manage subscription'), findsNothing);
      await submit(tester, 'Email me a code');
      expect(
          tester
              .widget<FilledButton>(
                  find.widgetWithText(FilledButton, 'Delete my account'))
              .onPressed,
          isNull);
      await tester.enterText(find.byType(TextField), '123456');
      await tester.pump();
      await submit(tester, 'Delete my account');
      expect(container.read(authProvider).status, AuthStatus.unauthenticated);
      verify(() => sync.resetKeys(revoke: false)).called(1);
      verify(() => storage.clearAll()).called(1);
      verify(() => drafts.clear('me')).called(1);
    });

    testWidgets('a refused code deletes and clears nothing', (tester) async {
      when(() => api.requestAccountDeletion()).thenAnswer((_) async {});
      when(() => api.deleteMe(any())).thenThrow(_refused(400, 'otp_invalid'));
      await open(tester, const DeleteAccountScreen(), status: 'active');
      expect(find.text('Manage subscription'), findsOneWidget);
      await submit(tester, 'Email me a code');
      await tester.enterText(find.byType(TextField), '000000');
      await tester.pump();
      await submit(tester, 'Delete my account');
      expect(container.read(authProvider).status, AuthStatus.authenticated);
      verifyNever(() => storage.clearAll());
      expect(find.textContaining('incorrect or expired'), findsOneWidget);
    });
  });
}
