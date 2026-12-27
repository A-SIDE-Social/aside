import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/config/env.dart';
import '../core/crypto/key_registry_sync.dart';
import '../core/network/api_client.dart';
import '../core/network/api_service.dart';
import '../core/platform/app_group_channel.dart';
import '../core/platform/deep_link.dart';
import '../core/platform/push_notification_service.dart';
import '../core/services/revenuecat_service.dart';
import '../core/services/socket_service.dart';
import '../core/storage/secure_storage.dart';
import '../models/user.dart';
import 'crypto_provider.dart';
import 'draft_provider.dart';
import 'socket_provider.dart';
import 'feed_updates_provider.dart';

enum AuthStatus {
  initial,
  loading,
  recoveryRequired,
  unauthenticated,
  authenticated
}

enum KeyRegistrationStatus { pending, ready, unavailable, recoveryRequired }

enum KeyRegistrationIssue {
  none,
  connection,
  service,
  storage,
  conflict,
  prekeyConflict,
  accountRecovery
}

class AuthState {
  final AuthStatus status;
  final User? user;
  final String? error;
  final bool isNewRegistration;
  final KeyRegistrationStatus keyRegistrationStatus;
  final KeyRegistrationIssue keyRegistrationIssue;

  const AuthState({
    this.status = AuthStatus.initial,
    this.user,
    this.error,
    this.isNewRegistration = false,
    this.keyRegistrationStatus = KeyRegistrationStatus.pending,
    this.keyRegistrationIssue = KeyRegistrationIssue.none,
  });

  AuthState copyWith(
      {AuthStatus? status,
      User? user,
      String? error,
      KeyRegistrationStatus? keyRegistrationStatus,
      KeyRegistrationIssue? keyRegistrationIssue}) {
    return AuthState(
      status: status ?? this.status,
      user: user ?? this.user,
      error: error,
      isNewRegistration: isNewRegistration,
      keyRegistrationStatus:
          keyRegistrationStatus ?? this.keyRegistrationStatus,
      keyRegistrationIssue: keyRegistrationIssue ?? this.keyRegistrationIssue,
    );
  }
}

/// Riverpod 3 Notifier — `build()` resolves deps (either from ref-driven
/// providers or test-injected overrides), kicks off `initialize()`, and
/// returns the synchronous initial state.
///
/// Why deps live on the notifier as nullable injection slots: tests
/// construct `AuthNotifier(secureStorage: …, apiService: …, …)` and
/// override the provider via `authProvider.overrideWith(() => …)` so
/// the subclass-style deps land before `build()` runs. Production
/// reads everything from sibling providers (signalClientProvider,
/// socketServiceProvider) and constructs the inline ApiClient/ApiService
/// pair to break the apiClient↔auth Riverpod cycle (see comment near
/// the bottom of the file).
class AuthNotifier extends Notifier<AuthState> {
  AuthNotifier({
    SecureStorage? secureStorage,
    ApiService? apiService,
    void Function(String route)? onDeepLink,
    KeyRegistrySync? keyRegistrySync,
    SocketService? socketService,
    PushNotificationService? pushService,
    bool autoInitialize = true,
    User? initialUser,
  })  : _injectedSecureStorage = secureStorage,
        _injectedApiService = apiService,
        _injectedOnDeepLink = onDeepLink,
        _injectedKeyRegistrySync = keyRegistrySync,
        _injectedSocketService = socketService,
        _injectedPushService = pushService,
        _autoInitialize = autoInitialize,
        _initialUser = initialUser;

  // Test-injection slots — null in production.
  final SecureStorage? _injectedSecureStorage;
  final ApiService? _injectedApiService;
  final void Function(String route)? _injectedOnDeepLink;
  final KeyRegistrySync? _injectedKeyRegistrySync;
  final SocketService? _injectedSocketService;
  final PushNotificationService? _injectedPushService;
  final bool _autoInitialize;
  final User? _initialUser;

  // Resolved deps — set during build(). late-final because build() runs
  // exactly once per provider lifetime.
  late final SecureStorage _secureStorage;
  late final ApiService _apiService;
  late final void Function(String route) _onDeepLink;
  KeyRegistrySync? _keyRegistrySync;
  SocketService? _socketService;
  PushNotificationService? _pushService;
  Future<void>? _signOutInFlight;

  @override
  AuthState build() {
    _secureStorage = _injectedSecureStorage ?? SecureStorage();

    final injectedApi = _injectedApiService;
    if (injectedApi != null) {
      _apiService = injectedApi;
    } else {
      // Construct a dedicated ApiClient/ApiService pair inline rather
      // than reading `apiServiceProvider`. That provider's
      // `apiClientProvider` parent installs an `onAuthFailure` callback
      // that closes back into `authProvider.notifier.signOut()` — a
      // top-level Riverpod cycle if we tried to read it from this
      // notifier's `build()`. The inline pair has its own auth-failure
      // hook that calls our own `signOut()` method directly.
      final apiClient = ApiClient(
        secureStorage: _secureStorage,
        onAuthFailure: () {
          // An unrecoverable session failure cannot safely call protected
          // cleanup endpoints. Clear only local session state and preserve
          // the E2EE identity for the next successful authentication.
          unawaited(handleAuthFailure());
        },
      );
      _apiService = ApiService(apiClient);
    }

    _keyRegistrySync = _injectedKeyRegistrySync ??
        KeyRegistrySync(ref.read(signalClientProvider), _apiService);
    _socketService = _injectedSocketService ?? ref.read(socketServiceProvider);
    _pushService = _injectedPushService;

    _onDeepLink = _injectedOnDeepLink ??
        (route) {
          ref.read(pendingDeepLinkProvider.notifier).set(route);
        };

    if (_autoInitialize) {
      // Schedule on a microtask so the first `state =` assignment
      // inside initialize() runs AFTER build() returns its initial
      // value. Riverpod 3 throws "Tried to read the state of an
      // uninitialized provider" if we mutate state before build()
      // completes its first return.
      // ignore: discarded_futures
      Future.microtask(initialize);
    }

    if (_initialUser != null) {
      return AuthState(status: AuthStatus.authenticated, user: _initialUser);
    }
    return const AuthState();
  }

  /// Connects the realtime socket with the current auth token so
  /// incoming DMs can push to the conversation screen live. Safe to
  /// call on every transition into authenticated — the service
  /// disconnects any existing connection before reconnecting.
  Future<void> _connectSocket() async {
    final service = _socketService;
    if (service == null) return;
    if (await _secureStorage.getAuthToken() == null) return;
    service.connect(_freshAuthToken);
  }

  Future<String?> _freshAuthToken() async {
    final token = await _secureStorage.getAuthToken();
    if (token == null || !accessTokenExpired(token)) return token;
    await refreshSession();
    return _secureStorage.getAuthToken();
  }

  /// Live updates stop while the app is in the background, and again if the
  /// server ends the connection. Pick them up when the user comes back.
  Future<void> reconnectSocket() async {
    if (_socketService?.isConnected ?? true) return;
    await _connectSocket();
  }

  /// Fire-and-forget E2EE key bootstrap. Safe to call on every
  /// transition into [AuthStatus.authenticated] — a no-op if keys
  /// are already provisioned locally. Failures are logged but don't
  /// block sign-in: E2EE isn't required for core app functionality
  /// until DM encryption ships (Phase 1e), and a subsequent sign-in
  /// attempt will retry.
  void _bootstrapE2eeKeys() {
    unawaited(retryKeyRegistration());
  }

  /// Retry non-destructive reconciliation. Failures never reset encryption keys.
  Future<void> retryKeyRegistration() async {
    final sync = _keyRegistrySync;
    if (sync == null) return;
    final ownerUserId = state.user?.id;
    if (ownerUserId == null) return;
    state = state.copyWith(
        keyRegistrationStatus: KeyRegistrationStatus.pending,
        keyRegistrationIssue: KeyRegistrationIssue.none);
    try {
      await sync.ensureKeysInitialized(ownerUserId: ownerUserId);
      if (ref.mounted && state.user?.id == ownerUserId) {
        state = state.copyWith(
            keyRegistrationStatus: KeyRegistrationStatus.ready,
            keyRegistrationIssue: KeyRegistrationIssue.none);
        unawaited(refillPrekeys());
      }
    } catch (error) {
      if (!ref.mounted || state.user?.id != ownerUserId) return;
      final conflict = error is KeyRecoveryRequired ||
          (error is DioException && error.response?.statusCode == 409);
      var issue = KeyRegistrationIssue.storage;
      if (error is KeyRecoveryRequired) {
        issue = KeyRegistrationIssue.accountRecovery;
      } else if (error is DioException) {
        if (error.response?.statusCode == 409) {
          final data = error.response?.data;
          issue = data is Map && data['code'] == 'key_prekey_conflict'
              ? KeyRegistrationIssue.prekeyConflict
              : KeyRegistrationIssue.conflict;
        } else if (error.response != null) {
          issue = KeyRegistrationIssue.service;
        } else {
          issue = KeyRegistrationIssue.connection;
        }
      }
      state = state.copyWith(
          keyRegistrationIssue: issue,
          keyRegistrationStatus: conflict
              ? KeyRegistrationStatus.recoveryRequired
              : KeyRegistrationStatus.unavailable);
      // Do not print request options or provider errors containing key material.
      debugPrint(conflict
          ? 'Encryption key recovery is required'
          : 'Encryption key registration is temporarily unavailable');
    }
  }

  DateTime? _lastRefill;

  /// Keeps enough prekeys on the server for new contacts to start a chat.
  /// Called on every resume, so it only checks once an hour.
  Future<void> refillPrekeys() async {
    final sync = _keyRegistrySync;
    final last = _lastRefill;
    if (sync == null ||
        state.keyRegistrationStatus != KeyRegistrationStatus.ready ||
        (last != null &&
            DateTime.now().difference(last) < const Duration(hours: 1))) {
      return;
    }
    _lastRefill = DateTime.now();
    try {
      await sync.replenishIfNeeded();
    } catch (_) {
      _lastRefill = null;
      debugPrint('Prekey refill will be retried');
    }
  }

  Future<void> startEmailChange() => _apiService.startEmailChange();

  Future<String> verifyEmailChange(String code) =>
      _apiService.verifyEmailChange(code);

  Future<void> sendNewEmailCode(
          {required String ticket, required String email}) =>
      _apiService.sendNewEmailCode(ticket: ticket, email: email);

  Future<void> confirmEmailChange(
      {required String ticket,
      required String email,
      required String code}) async {
    final owner = state.user?.id;
    final saved = await _apiService.confirmEmailChange(
        ticket: ticket, email: email, code: code);
    final user = state.user;
    if (!ref.mounted || user == null || user.id != owner) return;
    state = state.copyWith(user: user.copyWith(email: saved));
  }

  Future<void> requestMessagingRecovery() async {
    final owner = state.user?.id;
    final sync = _keyRegistrySync;
    if (owner == null || sync == null) throw StateError('Sign in to continue');
    await sync.requestMessagingRecovery(ownerUserId: owner);
    if (!ref.mounted || state.user?.id != owner) {
      sync.cancelMessagingRecovery();
      throw StateError('The signed-in account changed');
    }
  }

  Future<void> confirmMessagingRecovery(String code) async {
    final owner = state.user?.id;
    final sync = _keyRegistrySync;
    if (owner == null || sync == null) throw StateError('Sign in to continue');
    await sync.confirmMessagingRecovery(ownerUserId: owner, code: code);
    if (!ref.mounted || state.user?.id != owner) return;
    state = state.copyWith(
        keyRegistrationStatus: KeyRegistrationStatus.ready,
        keyRegistrationIssue: KeyRegistrationIssue.none);
  }

  void cancelMessagingRecovery() => _keyRegistrySync?.cancelMessagingRecovery();

  void _initPush() {
    _pushService ??= PushNotificationService(
      _apiService,
      onDeepLink: _onDeepLink,
      onNewPost: (postId) {
        if (state.status == AuthStatus.authenticated) {
          ref.read(feedUpdatesProvider.notifier).receive(postId);
        }
      },
    );
    _pushService!.initialize();
  }

  /// Re-assert the FCM token with the backend. The backend upsert is
  /// idempotent, so this is safe to call on every app resume and repairs a
  /// missing server-side device-token row without waiting for token rotation.
  Future<void> reregisterPushToken() async {
    await _pushService?.reregister();
  }

  /// Check for existing tokens and attempt to load the user profile.
  Future<void> initialize() async {
    state = state.copyWith(status: AuthStatus.loading);

    try {
      final token = await _secureStorage.getAuthToken();
      final refreshToken = await _secureStorage.getRefreshToken();

      if (token == null && refreshToken == null) {
        await AppGroupChannel.clearToken();
        state = state.copyWith(status: AuthStatus.unauthenticated);
        return;
      }

      // Try to fetch the user profile. If the access token is expired,
      // the interceptor will automatically refresh it and retry.
      final data = await _apiService.getMe() as Map<String, dynamic>;
      final user = User.fromJson(data['user'] as Map<String, dynamic>);

      // Sync token to App Group for extensions — re-read in case interceptor refreshed it
      final currentToken = await _secureStorage.getAuthToken();
      if (currentToken != null) {
        await AppGroupChannel.setToken(currentToken);
        await AppGroupChannel.setApiBaseUrl(Env.apiBaseUrl);
        await AppGroupChannel.setUserId(user.id);
        await AppGroupChannel.reloadWidgets();
      }

      state = AuthState(status: AuthStatus.authenticated, user: user);

      // Identify user with RevenueCat.
      RevenueCatService.identify(user.id);

      // Initialize push notifications after auth
      _initPush();

      // Kick off E2EE key provisioning if this is the first run with
      // E2EE enabled (or if the client generated keys but failed to
      // upload last time). No-op if already provisioned.
      _bootstrapE2eeKeys();

      // Connect the realtime socket so new DMs push live.
      unawaited(_connectSocket());
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      if (status == 401) {
        await handleAuthFailure();
        return;
      }
      // A failed session check is not a sign-out. Let the user retry
      // with the saved credentials instead of requesting another email code.
      state = state.copyWith(status: AuthStatus.recoveryRequired);
    } catch (_) {
      // Storage and response failures can also be temporary.
      state = state.copyWith(status: AuthStatus.recoveryRequired);
    }
  }

  /// Request an OTP code to be sent to the user's email.
  Future<void> requestOtp(String email) async {
    await _apiService.requestOtp(email);
  }

  /// Verify the OTP code and authenticate or register.
  /// For new users, pass [inviteCode] and [displayName].
  Future<void> verifyOtp(
    String email,
    String code, {
    String? inviteCode,
    String? displayName,
  }) async {
    try {
      final data = await _apiService.verifyOtp(
        email,
        code,
        inviteCode: inviteCode,
        displayName: displayName,
      );

      final responseMap = data as Map<String, dynamic>;
      final token =
          (responseMap['access_token'] ?? responseMap['token']) as String;
      final refreshToken = (responseMap['refresh_token'] ??
          responseMap['refreshToken']) as String;
      final userData = responseMap['user'] as Map<String, dynamic>;

      await _secureStorage.setAuthToken(token);
      await _secureStorage.setRefreshToken(refreshToken);

      // Sync to App Group for Share Extension and Widget
      await AppGroupChannel.setToken(token);
      await AppGroupChannel.setApiBaseUrl(Env.apiBaseUrl);

      final user = User.fromJson(userData);
      await _secureStorage.setUserId(user.id);
      await AppGroupChannel.setUserId(user.id);
      await AppGroupChannel.reloadWidgets();

      if (displayName != null) {
        try {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setBool('pending_welcome_sheet', true);
        } catch (_) {
          debugPrint('Could not save welcome preference');
        }
      }
      state = AuthState(
        status: AuthStatus.authenticated,
        user: user,
        isNewRegistration: displayName != null,
      );

      // Identify user with RevenueCat.
      RevenueCatService.identify(user.id);

      // Initialize push notifications after auth
      _initPush();

      // Fresh sign-in: generate and upload the user's E2EE key
      // bundle so peers can initiate sessions with them. Fire-and-
      // forget; user can use the app even if this fails.
      _bootstrapE2eeKeys();

      // Connect the realtime socket so incoming DMs push live.
      unawaited(_connectSocket());
    } catch (e) {
      // Don't change auth state — the sign-in screen handles the error.
      // Changing to unauthenticated triggers a router rebuild that resets
      // the screen's local state (losing the OTP step / registration step).
      rethrow;
    }
  }

  /// Refresh the current auth session using the stored refresh token.
  Future<void> refreshSession() async {
    String? refreshToken;
    try {
      refreshToken = await _secureStorage.getRefreshToken();
      if (refreshToken == null) {
        await handleAuthFailure();
        return;
      }

      final data = await _apiService.refreshToken(refreshToken);
      final responseMap = data as Map<String, dynamic>;
      final newToken =
          (responseMap['access_token'] ?? responseMap['token']) as String;
      final newRefreshToken = (responseMap['refresh_token'] ??
          responseMap['refreshToken']) as String?;
      // The shared API client may already have persisted this rotation. Never
      // overwrite a newer sign-in, but still sync the renewed extension token.
      final savedRefresh = await _secureStorage.getRefreshToken();
      if (newRefreshToken == null || savedRefresh != newRefreshToken) {
        return;
      }
      // ApiService already committed these credentials atomically. A second
      // write here could overwrite a newer rotation or restore a logged-out
      // session while an asynchronous platform write is in progress.
      // Keep App Group token in sync
      await AppGroupChannel.setToken(newToken);
    } on DioException catch (error) {
      if (error.response?.statusCode == 401) {
        if (await _secureStorage.getRefreshToken() == refreshToken) {
          await handleAuthFailure();
        }
        return;
      }
      // Temporary provider/network failures do not invalidate credentials.
      rethrow;
    }
  }

  /// Clear an invalid local session without making authenticated requests.
  /// The E2EE identity remains intact so a later sign-in can reuse the key
  /// bundle that is still active on the server.
  Future<void> handleAuthFailure() =>
      _beginSignOut(performServerCleanup: false);

  /// Deliberate user sign-out: best-effort server cleanup, then local cleanup.
  Future<void> signOut() => _beginSignOut(performServerCleanup: true);

  Future<void> signOutOtherDevices() => _apiService.endOtherSessions();

  Future<void> requestAccountDeletion() => _apiService.requestAccountDeletion();

  /// Deletes the account, then clears everything it left on this device.
  Future<void> deleteAccount(String code) async {
    final owner = state.user?.id;
    await _apiService.deleteMe(code);
    try {
      if (owner != null) await ref.read(draftStorageProvider).clear(owner);
    } catch (_) {
      debugPrint('Drafts could not be cleared');
    }
    try {
      await _keyRegistrySync?.resetKeys(revoke: false);
    } catch (_) {
      debugPrint('Local encryption keys could not be cleared');
    }
    await _beginSignOut(performServerCleanup: false);
  }

  Future<void> _beginSignOut({required bool performServerCleanup}) {
    final inFlight = _signOutInFlight;
    if (inFlight != null) return inFlight;

    late final Future<void> operation;
    operation = _performSignOut(performServerCleanup: performServerCleanup)
        .whenComplete(() {
      if (identical(_signOutInFlight, operation)) {
        _signOutInFlight = null;
      }
    });
    _signOutInFlight = operation;
    return operation;
  }

  Future<void> _performSignOut({required bool performServerCleanup}) async {
    _keyRegistrySync?.cancelMessagingRecovery();
    if (performServerCleanup) {
      // Revoke this session's registry before ending the session that proves
      // ownership. A stale device's cleanup cannot revoke a newer transfer.
      try {
        await _keyRegistrySync?.resetKeys();
      } catch (_) {}
      try {
        await _pushService?.unregister();
      } catch (_) {}
      try {
        final refreshToken = await _secureStorage.getRefreshToken();
        if (refreshToken != null) {
          await _apiService.logout(refreshToken);
        }
      } catch (_) {
        // Best-effort server logout; continue clearing local state.
      }
    } else {
      try {
        await _pushService?.stop();
      } catch (_) {}
    }
    _socketService?.disconnect();
    try {
      await RevenueCatService.logOut();
    } catch (_) {}
    await _secureStorage.clearAll();
    await AppGroupChannel.clearToken();
    state = const AuthState(status: AuthStatus.unauthenticated);
  }

  /// Disable push notifications by unregistering the device token.
  Future<void> disablePush() async {
    await _pushService?.unregister();
  }

  /// Re-enable push notifications by re-initializing the push service.
  Future<void> enablePush() async {
    _initPush();
  }

  /// Update the local user after a profile edit without re-fetching.
  void setUser(User user) {
    state = AuthState(status: AuthStatus.authenticated, user: user);
  }
}

/// Reads the expiry inside the token. Anything unreadable counts as expired.
@visibleForTesting
bool accessTokenExpired(String token) {
  try {
    final payload = jsonDecode(utf8.decode(
        base64Url.decode(base64Url.normalize(token.split('.')[1])))) as Map;
    final expiry =
        DateTime.fromMillisecondsSinceEpoch((payload['exp'] as int) * 1000);
    return !DateTime.now().add(const Duration(seconds: 30)).isBefore(expiry);
  } catch (_) {
    return true;
  }
}

final authProvider = NotifierProvider<AuthNotifier, AuthState>(
  AuthNotifier.new,
);
