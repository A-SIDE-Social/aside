import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:image_picker/image_picker.dart';

import '../../src/rust/api/attachments.dart' as rust_aead;

import '../../core/cache/image_cache_manager.dart';
import '../../core/config/app_colors.dart';
import '../../core/config/constants.dart';
import '../../core/crypto/key_storage.dart';
import '../../core/crypto/message_decryptor.dart';
import '../../core/crypto/message_envelope.dart';
import '../../core/crypto/message_sender.dart';
import '../../models/models.dart';
import '../../providers/providers.dart';
import '../../widgets/widgets.dart';
import 'conversations_screen.dart' show conversationsProvider;

/// Reads and sends encrypted messages for the signed-in account.
final messageDecryptorProvider = Provider.autoDispose<MessageDecryptor?>((ref) {
  final ownId = ref.watch(authProvider.select((auth) => auth.user?.id));
  if (ownId == null) return null;
  return MessageDecryptor(
      ref.watch(signalClientProvider),
      ref.watch(keyStorageProvider),
      ownId,
      ref.watch(apiServiceProvider).getUserKeyIdentity);
});

final messageSenderProvider = Provider.autoDispose<MessageSender?>((ref) {
  final ownId = ref.watch(authProvider.select((auth) => auth.user?.id));
  if (ownId == null) return null;
  return MessageSender(ref.watch(signalClientProvider),
      ref.watch(apiServiceProvider), ref.watch(keyStorageProvider), ownId);
});

/// Result of loading messages, including paywall gate info.
class MessagesResult {
  final List<Message> messages;
  final bool hasOlderMessages;
  final Set<String> changedSenders;

  /// Where the next page starts. Pages can include hidden group key rows, so
  /// this can't be worked out from [messages].
  final DateTime? oldestLoaded;
  final bool hasMore;

  const MessagesResult({
    required this.messages,
    this.hasOlderMessages = false,
    this.changedSenders = const {},
    this.oldestLoaded,
    this.hasMore = false,
  });
}

/// Provider family for a conversation's messages (initial load).
final messagesProvider = FutureProvider.autoDispose
    .family<MessagesResult, String>((ref, conversationId) async {
  final api = ref.watch(apiServiceProvider);
  final data = await api.getMessages(conversationId) as Map<String, dynamic>;
  final list = (data['messages'] as List<dynamic>?) ?? [];
  final raw =
      list.map((e) => Message.fromJson(e as Map<String, dynamic>)).toList();

  final decrypted = await ref.watch(messageDecryptorProvider)?.decrypt(raw);
  return MessagesResult(
    messages: decrypted?.messages ?? raw,
    changedSenders: decrypted?.changedSenders ?? const {},
    oldestLoaded: raw.lastOrNull?.createdAt,
    hasMore: raw.length >= 20,
    hasOlderMessages: data['has_older_messages'] as bool? ?? false,
  );
});

/// Provider family to fetch conversation metadata. Hits the
/// single-conversation endpoint (GET /v1/conversations/:id) so a
/// freshly-created conversation with no messages yet still loads —
/// the list endpoint filters those out via `last_message_at IS NOT
/// NULL`, which would leave `firstWhere` with nothing to match.
final conversationProvider = FutureProvider.autoDispose
    .family<Conversation, String>((ref, conversationId) async {
  final api = ref.watch(apiServiceProvider);
  final json = await api.getConversationById(conversationId);
  return Conversation.fromJson(json);
});

class ConversationDetailScreen extends ConsumerStatefulWidget {
  /// One of these MUST be non-null:
  ///   - `conversationId` for an existing server-persisted conversation
  ///   - `draft` for a new group composed but not yet sent
  const ConversationDetailScreen({
    super.key,
    this.conversationId,
    this.draft,
  }) : assert(conversationId != null || draft != null,
            'Either conversationId or draft must be provided');

  final String? conversationId;
  final DraftGroup? draft;

  @override
  ConsumerState<ConversationDetailScreen> createState() =>
      _ConversationDetailScreenState();
}

class _ConversationDetailScreenState
    extends ConsumerState<ConversationDetailScreen> {
  final _messageController = TextEditingController();
  final _scrollController = ScrollController();
  final List<Message> _messages = [];
  String? _beforeCursor;
  bool _hasMore = true;
  bool _loadingMore = false;
  bool _sending = false;
  bool _hasOlderMessages = false;

  /// Becomes non-null once a draft is materialized on the server (after
  /// the first successful message send). In normal (non-draft) mode
  /// this stays null and we use `_convId!`.
  String? _materializedId;

  /// The effective conversation id — either the originally-passed id
  /// for existing conversations, or the materialized id for a draft
  /// that's been sent into. Null only while a draft is still pending
  /// its first send.
  String? get _convId => widget.conversationId ?? _materializedId;

  /// True while we're in pre-send draft mode (no server row yet).
  bool get _isDraft => widget.draft != null && _materializedId == null;

  /// Whether we've taken the initial seed from the messagesProvider.
  /// Tracked separately from `_messages.isEmpty` so that a conversation
  /// whose recent-window is empty (but full history is plan-gated)
  /// still seeds `_hasOlderMessages` and renders the paywall banner
  /// instead of the "Say hello!" empty state.
  bool _providerSeeded = false;
  StreamSubscription<Map<String, dynamic>>? _socketSub;
  // Phase 1f: socket handlers are serialized through this chain so
  // an SKDM's `saveSenderKey` await point can't be preempted by the
  // subsequent group message's `loadSenderKey`. Without this, the
  // group ciphertext that arrived right after its own SKDM could
  // fail to decrypt (null record) and render as an empty bubble.
  // Reassigned on every inbound event — each new event appends to
  // the tail of the chain.
  Future<void> _socketHandlerChain = Future<void>.value();
  PeerIdentityInfo? _peerIdentity;

  /// People whose new messages wait until their new setup is accepted.
  final Set<String> _changedPeople = {};

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
    // Nothing to mark-as-read for a draft — there are no messages yet
    // and the conversation doesn't exist on the server.
    if (!_isDraft) {
      _markAsRead();

      // Force a fresh fetch on every entry. Riverpod's autoDispose
      // has a grace period — a quick pop + re-push can re-watch the
      // previous Future before it's disposed, returning stale data
      // from the initial load (missing any messages that arrived via
      // socket while the screen was off-screen, and any sent from
      // the other device). Invalidating here guarantees the next
      // read is a round-trip to the server.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ref.invalidate(messagesProvider(_convId!));
      });
    }

    // Subscribe to live incoming messages from the socket. Filters
    // to this conversation; decrypts E2EE envelopes the same way
    // the fetch path does (via _decryptMessages on a single-item
    // list). Own-sent messages already land in the list via the
    // send path — we skip any echo that might come back via socket.
    //
    // Events are appended to a serialization chain so an SKDM
    // handler (which persists a sender-key record) always completes
    // before the subsequent group-message handler (which reads that
    // record) begins. Socket events arrive in server-insert order,
    // but without this chain their async await points interleave —
    // the race produced empty bubbles for the first message from a
    // new-to-the-group sender, since the group decrypt ran before
    // the SKDM save finished persisting.
    _socketSub = ref.read(socketServiceProvider).newMessages.listen((data) {
      _socketHandlerChain = _socketHandlerChain
          .then((_) => _onSocketMessage(data))
          .catchError((Object e, StackTrace _) {
        // Swallow per-event failures so one bad message can't
        // freeze the whole chain. The handler itself already logs
        // via debugPrint, so no user-visible surface is needed here.
        debugPrint('[socket] handler error (chain continues): $e');
      });
    });

    // Load any peer-identity change info so we can surface the
    // Phase 1i TOFU banner. Only relevant on direct conversations —
    // group E2EE is Phase 1f.
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      await _refreshPeerIdentityBanner();
    });
  }

  Future<void> _refreshPeerIdentityBanner() async {
    final convId = _convId;
    if (convId == null) return;
    final conv = await ref.read(conversationProvider(convId).future);
    final peerId = conv.otherUserId;
    if (conv.isGroup || peerId == null) return;
    final info = await ref.read(signalClientProvider).peerIdentityInfo(peerId);
    if (!mounted) return;
    setState(() {
      _peerIdentity = info;
      if (info?.needsConfirmation ?? false) _changedPeople.add(peerId);
    });
  }

  String _namesOf(Iterable<String> userIds) {
    final conv = ref.read(conversationProvider(_convId!)).value;
    final names = [
      for (final id in userIds)
        if (conv?.otherUserId == id)
          conv?.otherDisplayName ?? 'Someone'
        else
          [
                for (final member in conv?.members ?? const <User>[])
                  if (member.id == id) member.displayName
              ].firstOrNull ??
              'Someone'
    ];
    if (names.length < 2) return names.firstOrNull ?? 'Someone';
    return '${names.take(names.length - 1).join(', ')} and ${names.last}';
  }

  /// Asks before trusting a new key. True once it's accepted.
  Future<bool> _confirmChanged(Set<String> userIds) async {
    final sender = ref.read(messageSenderProvider);
    if (sender == null || userIds.isEmpty) return false;
    final names = _namesOf(userIds);
    final accepted = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Messaging was set up again'),
        content: Text(
            '$names set up messaging again, usually because of a new phone or '
            'a reinstall. If that seems unexpected, check with them another '
            'way first.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Not now')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Continue')),
        ],
      ),
    );
    if (accepted != true || !mounted) return false;
    try {
      await sender.accept(userIds);
    } catch (_) {
      _showNotice('Couldn’t update messaging just now. Try again shortly.');
      return false;
    }
    if (!mounted) return false;
    setState(() => _changedPeople.removeAll(userIds));
    ref.invalidate(messagesProvider(_convId!));
    await _refreshPeerIdentityBanner();
    return true;
  }

  void _showNotice(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(text), duration: const Duration(seconds: 6)));
  }

  /// Sends, asking first if anyone's messaging setup changed. Null if the
  /// person chose not to continue.
  Future<Message?> _send(Conversation conv, Uint8List envelope) async {
    final sender = ref.read(messageSenderProvider);
    if (sender == null) throw StateError('Sign in to continue');
    SentMessage sent;
    try {
      sent = await sender.send(conv, envelope);
    } on RecipientsChanged catch (change) {
      if (!mounted || !await _confirmChanged({...change.userIds})) return null;
      sent = await sender.send(conv, envelope);
    }
    if (sent.notReady.isNotEmpty) {
      _showNotice('${_namesOf(sent.notReady)} can’t read this yet. They need '
          'to open A/SIDE and finish setting up messaging.');
    }
    return sent.message;
  }

  String _sendError(Object error) {
    if (error is RecipientsNotReady) {
      final wait = error.retryAfter;
      if (wait == null) {
        return 'This can’t be sent yet. They need to open A/SIDE and finish '
            'setting up messaging.';
      }
      final hours = (wait.inMinutes / 60).ceil();
      final time = hours > 1
          ? 'in about $hours hours'
          : wait.inMinutes >= 60
              ? 'in about an hour'
              : 'in ${math.max(1, wait.inMinutes)} min';
      return 'Secure setup was tried too often. Try again $time.';
    }
    if (error is DioException && error.response == null) {
      return 'No connection. Your message wasn’t sent.';
    }
    return 'Couldn’t send that. Please try again.';
  }

  Future<void> _dismissIdentityChange() async {
    final convId = _convId;
    if (convId == null) return;
    final conv = ref.read(conversationProvider(convId)).value;
    final peerId = conv?.otherUserId;
    if (peerId == null) return;
    await ref.read(signalClientProvider).dismissIdentityChange(peerId);
    await _refreshPeerIdentityBanner();
  }

  Future<void> _onSocketMessage(Map<String, dynamic> data) async {
    final convId = _convId;
    if (convId == null) return;
    if (data['conversation_id'] != convId) return; // different conv
    final ownId = ref.read(authProvider).user?.id;
    if (ownId == null) return;

    final raw = Message.fromJson(data);
    // Skip if we already have this one (e.g. our own send already
    // inserted it at POST time, or a duplicate socket event).
    if (_messages.any((m) => m.id == raw.id)) return;
    // Skip our own echoes — the send path already inserted with
    // plaintext body, and decrypting an own-E2EE envelope won't work.
    if (raw.senderId == ownId) return;

    final result = await ref.read(messageDecryptorProvider)?.decrypt([raw]);
    if (!mounted || result == null) return;
    setState(() {
      _changedPeople.addAll(result.changedSenders);
      if (result.messages.isNotEmpty) {
        _messages.insert(0, result.messages.first);
      }
    });
    if (result.gotGroupKey) await _retryUnreadable();
  }

  /// A group key can arrive after the messages it unlocks.
  Future<void> _retryUnreadable() async {
    final unreadable = [
      for (final message in _messages)
        if (message.isEncryptedEnvelope &&
            message.body == null &&
            message.attachment == null)
          message
    ];
    if (unreadable.isEmpty) return;
    final result =
        await ref.read(messageDecryptorProvider)?.decrypt(unreadable);
    if (!mounted || result == null) return;
    final updated = {for (final m in result.messages) m.id: m};
    setState(() {
      for (var i = 0; i < _messages.length; i++) {
        _messages[i] = updated[_messages[i].id] ?? _messages[i];
      }
    });
  }

  @override
  void dispose() {
    _socketSub?.cancel();
    _messageController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _markAsRead() async {
    try {
      final api = ref.read(apiServiceProvider);
      await api.markAsRead(_convId!);
      // Refresh the conversations list so the unread-dot badge on
      // the Messages bottom-nav icon clears (and the row in the list
      // loses its bold/blue treatment) as soon as we've successfully
      // told the server we've seen this convo.
      if (mounted) ref.invalidate(conversationsProvider);
    } catch (_) {}
  }

  void _onScroll() {
    if (_scrollController.position.pixels >=
            _scrollController.position.maxScrollExtent - 200 &&
        !_loadingMore &&
        _hasMore) {
      _loadMore();
    }
  }

  Future<void> _loadMore() async {
    if (_beforeCursor == null || !_hasMore || _loadingMore) return;

    setState(() => _loadingMore = true);
    try {
      final api = ref.read(apiServiceProvider);
      final data = await api.getMessages(
        _convId!,
        before: _beforeCursor,
      ) as Map<String, dynamic>;
      final list = (data['messages'] as List<dynamic>?) ?? [];
      final raw =
          list.map((e) => Message.fromJson(e as Map<String, dynamic>)).toList();
      final result = await ref.read(messageDecryptorProvider)?.decrypt(raw);
      if (!mounted) return;
      setState(() {
        _messages.addAll(result?.messages ?? raw);
        _changedPeople.addAll(result?.changedSenders ?? const {});
        // Cursor must be a timestamp — server expects $2::timestamptz.
        _beforeCursor = raw.isNotEmpty
            ? raw.last.createdAt.toUtc().toIso8601String()
            : null;
        _hasMore = raw.length >= 20;
        _loadingMore = false;
      });
      if (result?.gotGroupKey ?? false) await _retryUnreadable();
    } catch (_) {
      if (!mounted) return;
      setState(() => _loadingMore = false);
    }
  }

  bool _messagingReady() {
    if (ref.read(authProvider).keyRegistrationStatus ==
        KeyRegistrationStatus.ready) {
      return true;
    }
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text(
            'Finish messaging setup from Messages before sending. Your draft has been kept.')));
    return false;
  }

  Future<void> _sendMessage() async {
    final text = _messageController.text.trim();
    if (text.isEmpty || _sending) return;
    if (!_messagingReady()) return;

    setState(() => _sending = true);
    _messageController.clear();

    try {
      final api = ref.read(apiServiceProvider);

      // Materialize the draft on the server if this is still a draft.
      // We do this lazily — the group row only exists once the first
      // message is committed — so abandoned drafts leave no trace in
      // the DB and the "don't show conversations with no messages"
      // product rule stays enforceable purely by the server query.
      String? convId = _convId;
      if (_isDraft) {
        final draft = widget.draft!;
        final groupData = await api.createGroupConversation(
          memberIds: draft.members.map((m) => m.id).toList(),
          name: draft.name,
        );
        final conv = Conversation.fromJson(groupData as Map<String, dynamic>);
        convId = conv.id;
        // Record the materialized id so subsequent sends / provider
        // watches / invalidations all point at the real row.
        setState(() => _materializedId = conv.id);
      }

      final conv = await ref.read(conversationProvider(convId!).future);
      final message = await _send(conv, encodeTextEnvelope(text));
      if (!mounted) return;
      if (message == null) {
        setState(() => _sending = false);
        _keepDraft(text);
        return;
      }
      setState(() {
        _messages.insert(0, message);
        _sending = false;
      });

      // After a successful first send out of draft mode, nudge the
      // conversations list to refetch — the new group will now pass
      // the `last_message_at IS NOT NULL` filter and appear at the
      // top when the user navigates back.
      if (widget.draft != null) {
        ref.invalidate(conversationsProvider);
      }
    } catch (e, st) {
      debugPrint('[send] failed: ${e.runtimeType}\n$st');
      if (!mounted) return;
      setState(() => _sending = false);
      _keepDraft(text);
      _showNotice(_sendError(e));
    }
  }

  void _keepDraft(String text) {
    if (_messageController.text.isEmpty) _messageController.text = text;
  }

  /// Phase 1g + 1f: E2EE image send. Works for direct (Double
  /// Ratchet) and group (Sender Keys) conversations — the attachment
  /// blob encryption is identical either way (fresh ChaCha20-Poly1305
  /// file key + private-bucket PUT); only the envelope wrapping that
  /// carries the file key + blob reference differs.
  Future<void> _sendImageAttachment() async {
    if (_sending) return;
    if (!_messagingReady()) return;
    final convId = _convId;
    if (convId == null) return;

    final conv = ref.read(conversationProvider(convId)).value;
    if (conv == null) return;

    // Dismiss the keyboard *before* the picker presents. On iPad this
    // noticeably reduces the "content-behind-picker flicker": without
    // it, the text field's resignFirstResponder animation runs at the
    // same time the photos sheet animates in, so the message list
    // resizes underneath the incoming modal. Unfocusing first lets
    // the keyboard animate away cleanly, and only the picker's
    // presentation animation plays when it opens.
    FocusManager.instance.primaryFocus?.unfocus();

    // Make sure the Rust dylib is loaded. _sendImageAttachment is
    // the only path that calls rust_aead functions directly without
    // first going through SignalClient (which handles init itself),
    // so if this tap is the first Rust-using action in the app's
    // lifetime, we'd otherwise throw "flutter_rust_bridge has not
    // been initialized". Idempotent — SignalClient.initialize
    // tolerates being called twice.
    final signal = ref.read(signalClientProvider);
    await signal.initialize();

    final picker = ImagePicker();
    final picked = await picker.pickImage(
      source: ImageSource.gallery,
      imageQuality: 80, // light compression to bound blob size
      maxWidth: 2400,
      maxHeight: 2400,
    );
    if (picked == null) return;

    setState(() => _sending = true);
    try {
      final imageBytes = await picked.readAsBytes();
      final mime = _mimeForPath(picked.path);

      // Encrypt bytes locally with a fresh per-attachment AEAD key.
      final fileKey = rust_aead.generateFileKey();
      final ciphertext = rust_aead.encryptAttachment(
        fileKey: fileKey,
        plaintext: imageBytes,
      );

      final api = ref.read(apiServiceProvider);

      // Get upload URL + blob key, PUT ciphertext bytes.
      final uploadInfo = await api.getDMAttachmentUploadUrl(mime);
      final key = uploadInfo['key'] as String;
      final uploadUrl = uploadInfo['upload_url'] as String;
      await api.uploadBytes(uploadUrl, ciphertext, mime);

      final attachmentRef = AttachmentRef(
        key: key,
        fileKey: fileKey,
        mime: mime,
      );
      final envelope = encodeImageEnvelope(attachmentRef);

      final message = await _send(conv, envelope);
      if (!mounted) return;
      if (message == null) {
        setState(() => _sending = false);
        return;
      }

      // Show the bytes we just encrypted rather than downloading them again.
      final local = message.withAttachmentBytes(imageBytes);
      setState(() {
        _messages.insert(0, local);
        _sending = false;
      });
    } catch (e, st) {
      debugPrint('[send-image] failed: ${e.runtimeType}\n$st');
      if (!mounted) return;
      setState(() => _sending = false);
      _showNotice(_sendError(e));
    }
  }

  String _mimeForPath(String path) {
    final lower = path.toLowerCase();
    if (lower.endsWith('.png')) return 'image/png';
    if (lower.endsWith('.gif')) return 'image/gif';
    if (lower.endsWith('.heic') || lower.endsWith('.heif')) return 'image/heic';
    return 'image/jpeg';
  }

  String _formatTime(DateTime dateTime) {
    final local = dateTime.toLocal();
    final hour = local.hour;
    final minute = local.minute.toString().padLeft(2, '0');
    final period = hour >= 12 ? 'PM' : 'AM';
    final displayHour = hour == 0
        ? 12
        : hour > 12
            ? hour - 12
            : hour;
    return '$displayHour:$minute $period';
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.of(context);
    final theme = Theme.of(context);

    // Draft mode: no server row yet. Render the AppBar from the draft
    // and show an empty message area — no provider watches (they'd
    // 404 against a nonexistent conversation id). The `_sendMessage`
    // path materializes on first send, which flips us out of draft
    // mode and lets the normal rendering path take over.
    if (_isDraft) {
      return Scaffold(
        appBar: AppBar(
          leading: IconButton(
            icon: const Icon(Icons.arrow_back),
            onPressed: () {
              if (Navigator.of(context).canPop()) {
                Navigator.of(context).pop();
              } else {
                context.go('/messages');
              }
            },
          ),
          titleSpacing: 0,
          title: _buildDraftTitle(widget.draft!),
        ),
        body: Column(
          children: [
            const Expanded(
              child: EmptyState(
                icon: Icons.chat_bubble_outline_rounded,
                title: 'No messages yet',
                subtitle: 'Say hello!',
              ),
            ),
            _buildInputBar(colors, theme),
          ],
        ),
      );
    }

    final convId = _convId!;
    final convo = ref.watch(conversationProvider(convId));
    final initialMessages = ref.watch(messagesProvider(convId));

    // Reactively re-sync _messages whenever the provider yields a
    // new snapshot — including after invalidate-forced refetches on
    // re-entry. Replaces an older "seed once" pattern that couldn't
    // absorb later updates (so re-entering a conversation after
    // messages arrived via socket would show the stale initial
    // load). Provider is the source of truth; local optimistic
    // inserts from send + socket arrivals are also in the server's
    // fresh response, so a full replace is safe.
    ref.listen<AsyncValue<MessagesResult>>(
      messagesProvider(convId),
      (_, next) {
        next.whenData((result) {
          if (!mounted) return;
          setState(() {
            _messages
              ..clear()
              ..addAll(result.messages);
            _changedPeople
              ..clear()
              ..addAll(result.changedSenders);
            if (_peerIdentity?.needsConfirmation ?? false) {
              final peerId =
                  ref.read(conversationProvider(convId)).value?.otherUserId;
              if (peerId != null) _changedPeople.add(peerId);
            }
            _beforeCursor = result.oldestLoaded?.toUtc().toIso8601String();
            _hasMore = result.hasMore;
            _hasOlderMessages = result.hasOlderMessages;
            _providerSeeded = true;
          });
        });
      },
    );

    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          onPressed: () {
            if (Navigator.of(context).canPop()) {
              Navigator.of(context).pop();
            } else {
              context.go('/messages');
            }
          },
        ),
        titleSpacing: 0,
        title: convo.when(
          loading: () => const SizedBox.shrink(),
          error: (_, __) => const Text('Chat'),
          data: (c) => _buildTitle(c),
        ),
      ),
      body: Column(
        children: [
          if (_changedPeople.isNotEmpty)
            _SetupChangedBanner(
              names: _namesOf(_changedPeople),
              onReview: () => _confirmChanged({..._changedPeople}),
            )
          else if (_peerIdentity?.showChangeBanner ?? false)
            _IdentityChangeBanner(
              displayName: convo.value?.otherDisplayName ?? 'This person',
              onDismiss: _dismissIdentityChange,
            ),
          Expanded(
            child: initialMessages.when(
              loading: () => const LoadingIndicator(),
              error: (e, _) => ErrorView(
                message: 'Failed to load messages',
                onRetry: () => ref.invalidate(messagesProvider(convId)),
              ),
              data: (result) {
                final loaded = result.messages;
                // Seed _messages + flags from the provider exactly once,
                // regardless of whether the payload was empty. Previously
                // the seed required `loaded.isNotEmpty`, which meant a
                // conversation whose entire history sits behind the Free
                // 30-day gate fell through to "No messages yet / Say
                // hello!" with no hint that older content existed. That
                // was the iPad-cross-device bug report.
                if (_messages.isEmpty && !_providerSeeded) {
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (!mounted || _providerSeeded) return;
                    setState(() {
                      _providerSeeded = true;
                      _messages.addAll(loaded);
                      _changedPeople.addAll(result.changedSenders);
                      _beforeCursor =
                          result.oldestLoaded?.toUtc().toIso8601String();
                      _hasMore = result.hasMore;
                      _hasOlderMessages = result.hasOlderMessages;
                    });
                  });
                  if (loaded.isNotEmpty) {
                    return _buildMessageList(loaded, colors, theme);
                  }
                  // Intentionally fall through to the empty-state block
                  // below so the paywall banner can render in place of
                  // "Say hello!" when older messages exist but are gated.
                }

                if (_messages.isEmpty) {
                  final isFree = !AppLimits.isPaid(
                    ref.read(authProvider).user?.subscriptionStatus,
                  );
                  if (result.hasOlderMessages && isFree) {
                    // History exists but is plan-gated. Show the
                    // upgrade prompt instead of the default empty
                    // state — matches what _buildMessageList does for
                    // the top-of-list case when there ARE recent
                    // messages. PaywallBanner handles its own padding.
                    return const Center(child: PaywallBanner());
                  }
                  return const EmptyState(
                    icon: Icons.chat_bubble_outline_rounded,
                    title: 'No messages yet',
                    subtitle: 'Say hello!',
                  );
                }

                return _buildMessageList(_messages, colors, theme);
              },
            ),
          ),
          _buildInputBar(colors, theme),
        ],
      ),
    );
  }

  /// AppBar title row. Direct conversations show a single avatar and
  /// the other user's display name. Group conversations show stacked
  /// member avatars (2 of the non-self members for visual variety) and
  /// the group name, and the whole row is tappable to open the group
  /// info sheet.
  Widget _buildTitle(Conversation c) {
    if (!c.isGroup) {
      return Row(
        children: [
          Avatar(
            imageUrl: c.otherAvatarUrl,
            displayName: c.otherDisplayName ?? '?',
            size: 32,
          ),
          const SizedBox(width: 10),
          Flexible(
            child: Text(
              c.otherDisplayName ?? 'Chat',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: 6),
          const _EncryptedLock(),
        ],
      );
    }

    final currentUserId = ref.read(authProvider).user?.id;
    final others =
        (c.members ?? []).where((m) => m.id != currentUserId).toList();
    return InkWell(
      onTap: () => _showGroupInfoSheet(c),
      child: Row(
        children: [
          StackedAvatars(
            members: others,
            groupName: c.name ?? '?',
            size: 32,
          ),
          const SizedBox(width: 10),
          Flexible(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: Text(
                        c.name ?? 'Group',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 6),
                    const _EncryptedLock(),
                  ],
                ),
                Text(
                  '${(c.members ?? []).length} members',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: AppColors.of(context).textTertiary,
                        fontSize: 11,
                      ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// AppBar title for a draft group (not yet persisted). Member count
  /// and avatars come from the DraftGroup's in-memory member list —
  /// no server call. The "+ 1" on member count accounts for the
  /// current user, who isn't in draft.members but will be on the
  /// server after materialization.
  Widget _buildDraftTitle(DraftGroup draft) {
    return Row(
      children: [
        StackedAvatars(
          members: draft.members,
          groupName: draft.name,
          size: 32,
        ),
        const SizedBox(width: 10),
        Flexible(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                draft.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              Text(
                '${draft.members.length + 1} members',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: AppColors.of(context).textTertiary,
                      fontSize: 11,
                    ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// Group info sheet: member list + creator actions (rename, add
  /// members, remove members) + leave. Non-creators see member list +
  /// leave only.
  void _showGroupInfoSheet(Conversation c) {
    final currentUserId = ref.read(authProvider).user?.id;
    final isCreator = c.isCreator(currentUserId ?? '');
    final members = c.members ?? [];

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) {
        final colors = AppColors.of(ctx);
        final theme = Theme.of(ctx);
        return DraggableScrollableSheet(
          initialChildSize: 0.6,
          minChildSize: 0.3,
          maxChildSize: 0.9,
          expand: false,
          builder: (ctx, scrollController) => Column(
            children: [
              const SizedBox(height: 12),
              Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: colors.textTertiary.withValues(alpha: 0.3),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        c.name ?? 'Group',
                        style: theme.textTheme.titleLarge,
                      ),
                    ),
                    if (isCreator)
                      IconButton(
                        icon: const Icon(Icons.edit_outlined, size: 20),
                        onPressed: () {
                          Navigator.pop(ctx);
                          _showRenameDialog(c);
                        },
                      ),
                  ],
                ),
              ),
              Divider(height: 0.5, thickness: 0.5, color: colors.border),
              Expanded(
                child: ListView(
                  controller: scrollController,
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  children: [
                    // Member header with member count + creator-only
                    // "Add members" action.
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                      child: Row(
                        children: [
                          Text(
                            'Members (${members.length})',
                            style: theme.textTheme.labelLarge?.copyWith(
                              color: colors.textSecondary,
                            ),
                          ),
                          const Spacer(),
                          if (isCreator)
                            TextButton.icon(
                              icon: const Icon(Icons.person_add_outlined,
                                  size: 16),
                              label: const Text('Add'),
                              onPressed: () {
                                Navigator.pop(ctx);
                                _showAddMembersSheet(c);
                              },
                            ),
                        ],
                      ),
                    ),
                    ...members.map((m) {
                      final isSelf = m.id == currentUserId;
                      return ListTile(
                        leading: Avatar(
                          imageUrl: m.avatarUrl,
                          displayName: m.displayName,
                          size: 40,
                        ),
                        title: Text(m.displayName),
                        subtitle: c.createdBy == m.id
                            ? Text(
                                'Creator',
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: colors.textTertiary,
                                ),
                              )
                            : null,
                        // Creator can remove anyone except themselves.
                        // Non-creators have no per-member action.
                        trailing: (isCreator && !isSelf)
                            ? IconButton(
                                icon: Icon(
                                  Icons.remove_circle_outline,
                                  color: AppColors.error,
                                ),
                                onPressed: () => _confirmRemove(ctx, c, m),
                              )
                            : null,
                      );
                    }),
                    const Divider(height: 24),
                    ListTile(
                      leading: Icon(
                        Icons.logout_rounded,
                        color: AppColors.error,
                      ),
                      title: Text(
                        'Leave group',
                        style: TextStyle(color: AppColors.error),
                      ),
                      onTap: () {
                        Navigator.pop(ctx);
                        _confirmLeave(c);
                      },
                    ),
                    const SizedBox(height: 24),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _showRenameDialog(Conversation c) async {
    final controller = TextEditingController(text: c.name ?? '');
    final newName = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Rename group'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: 50,
          decoration: const InputDecoration(hintText: 'Group name'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              final v = controller.text.trim();
              if (v.isNotEmpty) Navigator.pop(ctx, v);
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (newName == null || !mounted) return;

    try {
      final api = ref.read(apiServiceProvider);
      await api.renameConversation(_convId!, newName);
      ref.invalidate(conversationProvider(_convId!));
      ref.invalidate(conversationsProvider);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to rename: $e')),
      );
    }
  }

  Future<void> _showAddMembersSheet(Conversation c) async {
    final api = ref.read(apiServiceProvider);
    List<User> mutualFollows;
    try {
      final data = await api.getMutualFollows();
      mutualFollows = (data as List)
          .map((e) => User.fromJson(e as Map<String, dynamic>))
          .toList();
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Failed to load contacts')),
      );
      return;
    }
    if (!mounted) return;

    final currentMemberIds = (c.members ?? []).map((m) => m.id).toSet();
    final eligible =
        mutualFollows.where((u) => !currentMemberIds.contains(u.id)).toList();
    if (eligible.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('No eligible mutuals to add')),
      );
      return;
    }

    final selected = <String>{};
    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            final theme = Theme.of(ctx);
            // Remaining capacity (creator + current + new ≤ 10).
            final remaining = 10 - currentMemberIds.length;
            return DraggableScrollableSheet(
              initialChildSize: 0.6,
              minChildSize: 0.3,
              maxChildSize: 0.9,
              expand: false,
              builder: (ctx, scrollController) => Column(
                children: [
                  const SizedBox(height: 12),
                  Padding(
                    padding: const EdgeInsets.all(16),
                    child: Row(
                      children: [
                        Text('Add members', style: theme.textTheme.titleLarge),
                        const Spacer(),
                        TextButton(
                          onPressed: selected.isEmpty
                              ? null
                              : () async {
                                  Navigator.pop(ctx);
                                  try {
                                    await api.addConversationMembers(
                                      _convId!,
                                      selected.toList(),
                                    );
                                    ref.invalidate(
                                        conversationProvider(_convId!));
                                    ref.invalidate(conversationsProvider);
                                  } catch (e) {
                                    if (!mounted) return;
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      SnackBar(
                                        content: Text('Failed to add: $e'),
                                      ),
                                    );
                                  }
                                },
                          child: const Text('Done'),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: ListView.builder(
                      controller: scrollController,
                      itemCount: eligible.length,
                      itemBuilder: (ctx, i) {
                        final u = eligible[i];
                        final isSelected = selected.contains(u.id);
                        final atCap = selected.length >= remaining;
                        final enabled = isSelected || !atCap;
                        return CheckboxListTile(
                          value: isSelected,
                          enabled: enabled,
                          onChanged: (v) {
                            setSheetState(() {
                              if (v == true) {
                                selected.add(u.id);
                              } else {
                                selected.remove(u.id);
                              }
                            });
                          },
                          secondary: Avatar(
                            imageUrl: u.avatarUrl,
                            displayName: u.displayName,
                            size: 40,
                          ),
                          title: Text(u.displayName),
                        );
                      },
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  Future<void> _confirmRemove(
      BuildContext sheetContext, Conversation c, User member) async {
    final confirmed = await showDialog<bool>(
      context: sheetContext,
      builder: (ctx) => AlertDialog(
        title: Text('Remove ${member.displayName}?'),
        content: const Text('They will no longer see this group.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(
              'Remove',
              style: TextStyle(color: AppColors.error),
            ),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    if (!sheetContext.mounted) return;

    try {
      final api = ref.read(apiServiceProvider);
      final sheetNavigator = Navigator.of(sheetContext);
      await api.removeConversationMember(_convId!, member.id);
      ref.invalidate(conversationProvider(_convId!));
      ref.invalidate(conversationsProvider);
      if (mounted) sheetNavigator.maybePop();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to remove: $e')),
      );
    }
  }

  Future<void> _confirmLeave(Conversation c) async {
    final currentUserId = ref.read(authProvider).user?.id;
    final others =
        (c.members ?? []).where((m) => m.id != currentUserId).toList();
    final isCreator = c.isCreator(currentUserId ?? '');

    // Creator with other members still present: must pick a successor.
    // Sole-creator and non-creator cases fall through to the confirm
    // dialog (server handles both without new_admin_id).
    User? newAdmin;
    if (isCreator && others.isNotEmpty) {
      newAdmin = await _pickNewAdmin(others);
      if (newAdmin == null) return; // cancelled
      if (!mounted) return;
    }

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final String title;
        final String body;
        if (others.isEmpty) {
          title = 'Leave and delete group?';
          body =
              "You're the only member. Leaving will permanently delete this group and all its messages.";
        } else if (newAdmin != null) {
          title = 'Transfer admin and leave?';
          body =
              "${newAdmin.displayName} will become the new admin. You won't receive new messages.";
        } else {
          title = 'Leave this group?';
          body = "You won't receive new messages.";
        }
        return AlertDialog(
          title: Text(title),
          content: Text(body),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text('Leave', style: TextStyle(color: AppColors.error)),
            ),
          ],
        );
      },
    );
    if (confirmed != true || !mounted) return;

    try {
      final api = ref.read(apiServiceProvider);
      await api.leaveConversation(
        _convId!,
        newAdminId: newAdmin?.id,
      );
      ref.invalidate(conversationsProvider);
      if (mounted) context.pop();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to leave: $e')),
      );
    }
  }

  /// Picks a current member to become the new admin. Returns null if
  /// the user dismisses the sheet without choosing.
  Future<User?> _pickNewAdmin(List<User> others) async {
    return showModalBottomSheet<User>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) {
        final theme = Theme.of(ctx);
        final colors = AppColors.of(ctx);
        return DraggableScrollableSheet(
          initialChildSize: 0.6,
          minChildSize: 0.3,
          maxChildSize: 0.9,
          expand: false,
          builder: (ctx, scrollController) => Column(
            children: [
              const SizedBox(height: 12),
              Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: colors.textTertiary.withValues(alpha: 0.3),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                child: Text(
                  'Choose new admin',
                  style: theme.textTheme.titleLarge,
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Text(
                  "You're the admin. Pick a member to take over before you leave.",
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.textSecondary,
                  ),
                ),
              ),
              Divider(height: 0.5, thickness: 0.5, color: colors.border),
              Expanded(
                child: ListView.builder(
                  controller: scrollController,
                  itemCount: others.length,
                  itemBuilder: (ctx, i) {
                    final u = others[i];
                    return ListTile(
                      leading: Avatar(
                        imageUrl: u.avatarUrl,
                        displayName: u.displayName,
                        size: 44,
                      ),
                      title: Text(u.displayName),
                      onTap: () => Navigator.pop(ctx, u),
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildMessageList(
    List<Message> messages,
    AppColorTokens colors,
    ThemeData theme,
  ) {
    final currentUserId = ref.read(authProvider).user?.id;
    final isFree = !AppLimits.isPaid(
      ref.read(authProvider).user?.subscriptionStatus,
    );
    final showBanner = _hasOlderMessages && isFree && !_hasMore;
    final conversation = ref.read(conversationProvider(_convId!)).value;
    final isGroup = conversation?.isGroup ?? false;

    // Sits just below the newest unencrypted message. When that message is
    // too old to be shown, it goes above everything that is.
    final newestPlain =
        messages.indexWhere((message) => !message.isEncryptedEnvelope);
    final markerIndex = newestPlain >= 0
        ? newestPlain
        : conversation?.lastUnencryptedAt != null && !_hasMore
            ? messages.length
            : null;
    final rows = messages.length + (markerIndex == null ? 0 : 1);
    final extraItems = (_loadingMore ? 1 : 0) + (showBanner ? 1 : 0);

    // RepaintBoundary isolates the message area's paint layer so
    // transient MediaQuery / safe-area changes during iPad modal
    // presentations (image picker form-sheet, share sheet, etc.) can't
    // force the whole bubble list to repaint behind the modal. On
    // iPhone the picker covers the screen so this is invisible either
    // way; on iPad it reduces the content-behind-modal flicker the
    // user reported when tapping the attach icon.
    return RepaintBoundary(
      child: ListView.builder(
        controller: _scrollController,
        reverse: true,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        itemCount: rows + extraItems,
        itemBuilder: (context, row) {
          // Loading indicator at the very end (oldest)
          if (_loadingMore && row == rows + extraItems - 1) {
            return const Padding(
              padding: EdgeInsets.all(16),
              child: LoadingIndicator(),
            );
          }

          // Paywall banner after all messages (at the "top" visually)
          if (showBanner && row == rows) {
            return const PaywallBanner();
          }

          if (row == markerIndex) return const _EncryptionStartedMarker();
          final index =
              markerIndex != null && row > markerIndex ? row - 1 : row;
          final message = messages[index];
          final isOwn = message.senderId == currentUserId;

          // In groups, show the sender's display name above their bubble
          // (unless it matches the previous message — keeps consecutive
          // messages from the same sender visually grouped).
          // `messages` is reversed (newest first), so the "previous" in
          // reading order is actually the next index up.
          final priorSenderId = (index + 1 < messages.length)
              ? messages[index + 1].senderId
              : null;
          final showSenderLabel =
              isGroup && !isOwn && message.senderId != priorSenderId;

          return _MessageBubble(
            // Key by message id so the ListView doesn't recycle the State
            // of nested stateful children (most importantly
            // `_EncryptedImageBubble`, which holds decrypted bytes) when
            // a new message is inserted and everything shifts by one
            // position. Without this key, the image bubble at a given
            // index keeps the previously-decrypted bytes after the insert
            // because `widget.attachment` changes but `initState` doesn't
            // rerun. Classic Flutter-state-recycling bug — see fix notes.
            key: ValueKey(message.id),
            message: message,
            isOwn: isOwn,
            colors: colors,
            theme: theme,
            timeLabel: _formatTime(message.createdAt),
            showSenderLabel: showSenderLabel,
          );
        },
      ),
    );
  }

  Widget _buildInputBar(AppColorTokens colors, ThemeData theme) {
    return Container(
      decoration: BoxDecoration(
        color: colors.surfaceAlt,
        border: Border(
          top: BorderSide(
            color: colors.border,
            width: 0.5,
          ),
        ),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            children: [
              if (!_isDraft) ...[
                SizedBox(
                  width: 36,
                  height: 36,
                  child: IconButton(
                    onPressed: _sending ? null : _sendImageAttachment,
                    padding: EdgeInsets.zero,
                    icon: Icon(
                      Icons.image_outlined,
                      color: colors.textSecondary,
                      size: 22,
                    ),
                    tooltip: 'Send encrypted photo',
                  ),
                ),
                const SizedBox(width: 4),
              ],
              Expanded(
                child: TextField(
                  controller: _messageController,
                  textInputAction: TextInputAction.send,
                  textCapitalization: TextCapitalization.sentences,
                  minLines: 1,
                  maxLines: 4,
                  onSubmitted: (_) => _sendMessage(),
                  decoration: InputDecoration(
                    hintText: 'Message',
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 10,
                    ),
                    filled: true,
                    fillColor: colors.card,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: BorderSide(
                        color: colors.border,
                        width: 0.5,
                      ),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: BorderSide(
                        color: colors.border,
                        width: 0.5,
                      ),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: BorderSide(
                        color: colors.textTertiary,
                        width: 0.5,
                      ),
                    ),
                  ),
                ),
              ),
              SpeechInputButton(controller: _messageController),
              const SizedBox(width: 4),
              SizedBox(
                width: 36,
                height: 36,
                child: IconButton(
                  onPressed: _sending ? null : _sendMessage,
                  padding: EdgeInsets.zero,
                  icon: Icon(
                    Icons.arrow_upward_rounded,
                    color: colors.textPrimary,
                    size: 20,
                  ),
                  style: IconButton.styleFrom(
                    backgroundColor: colors.textPrimary.withValues(alpha: 0.1),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MessageBubble extends StatelessWidget {
  const _MessageBubble({
    super.key,
    required this.message,
    required this.isOwn,
    required this.colors,
    required this.theme,
    required this.timeLabel,
    this.showSenderLabel = false,
  });

  final Message message;
  final bool isOwn;
  final AppColorTokens colors;
  final ThemeData theme;
  final String timeLabel;

  /// In group DMs, set this true for the first message in a run by a
  /// non-self sender so the display name appears above the bubble.
  /// Suppressed for own messages and for direct DMs.
  final bool showSenderLabel;

  @override
  Widget build(BuildContext context) {
    final screenWidth = MediaQuery.of(context).size.width;
    final maxBubbleWidth = screenWidth * 0.75;

    final bubbleRadius = isOwn
        ? const BorderRadius.only(
            topLeft: Radius.circular(14),
            topRight: Radius.circular(14),
            bottomLeft: Radius.circular(14),
            bottomRight: Radius.circular(2),
          )
        : const BorderRadius.only(
            topLeft: Radius.circular(14),
            topRight: Radius.circular(14),
            bottomLeft: Radius.circular(2),
            bottomRight: Radius.circular(14),
          );

    // Both bubbles use the dedicated `bubbleOwn` / `bubbleOther` tokens
    // (defined in app_colors.dart) — soft greys that sit gently above
    // the surface in both themes. Previously own bubbles used
    // `textPrimary` (pure white in dark, near-black in light) which
    // produced an aggressive contrast slap. Text stays at `textPrimary`
    // for both sides so it reads against either bubble shade.
    final bubbleColor = isOwn ? colors.bubbleOwn : colors.bubbleOther;
    final textColor = colors.textPrimary;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Column(
        crossAxisAlignment:
            isOwn ? CrossAxisAlignment.end : CrossAxisAlignment.start,
        children: [
          if (showSenderLabel)
            Padding(
              padding: const EdgeInsets.only(left: 4, bottom: 2),
              child: Text(
                message.senderDisplayName,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colors.textTertiary,
                  fontSize: 11,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          Container(
            constraints: BoxConstraints(maxWidth: maxBubbleWidth),
            decoration: BoxDecoration(
              color: bubbleColor,
              borderRadius: bubbleRadius,
              border: isOwn
                  ? null
                  : Border.all(
                      color: colors.border,
                      width: 0.5,
                    ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (message.attachment != null) ...[
                  _EncryptedImageBubble(
                    // Belt-and-suspenders alongside the outer
                    // `_MessageBubble` key: also key the image bubble by
                    // message id so even a ListView without the outer
                    // key wouldn't recycle this widget's State across
                    // different messages.
                    key: ValueKey('img-${message.id}'),
                    attachment: message.attachment!,
                    messageId: message.id,
                    hasCaption:
                        message.body != null && message.body!.isNotEmpty,
                    isOwn: isOwn,
                    colors: colors,
                  ),
                ],
                if (message.mediaUrl != null) ...[
                  ClipRRect(
                    borderRadius: BorderRadius.only(
                      topLeft: const Radius.circular(14),
                      topRight: const Radius.circular(14),
                      bottomLeft: message.body != null
                          ? Radius.zero
                          : isOwn
                              ? const Radius.circular(14)
                              : const Radius.circular(2),
                      bottomRight: message.body != null
                          ? Radius.zero
                          : isOwn
                              ? const Radius.circular(2)
                              : const Radius.circular(14),
                    ),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 250),
                      child: CachedNetworkImage(
                        imageUrl: message.mediaUrl!,
                        cacheKey: mediaCacheKey(message.mediaUrl!),
                        fit: BoxFit.cover,
                        cacheManager: AppImageCacheManager.instance,
                        memCacheWidth:
                            (250 * MediaQuery.devicePixelRatioOf(context))
                                .round(),
                        fadeInDuration: const Duration(milliseconds: 150),
                        placeholder: (context, url) => Container(
                          height: 150,
                          color: colors.surfaceAlt,
                          child: const Center(
                            child: SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                              ),
                            ),
                          ),
                        ),
                        errorWidget: (context, url, error) => Container(
                          height: 150,
                          color: colors.surfaceAlt,
                          child: Icon(
                            Icons.broken_image_outlined,
                            color: colors.textTertiary,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
                if (message.isEncryptedEnvelope &&
                    message.body == null &&
                    message.attachment == null)
                  const Padding(
                      padding:
                          EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      child: Text(
                          'This encrypted message isn’t readable on this device.')),
                if (message.body != null && message.body!.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    child: LinkifiedText(
                      text: message.body!,
                      style: theme.textTheme.bodyLarge?.copyWith(
                        color: textColor,
                      ),
                      linkStyle: theme.textTheme.bodyLarge?.copyWith(
                        color:
                            isOwn ? Colors.white.withValues(alpha: 0.9) : null,
                        decoration: TextDecoration.underline,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 2),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Text(
              timeLabel,
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.textTertiary,
                fontSize: 10,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _EncryptedLock extends StatelessWidget {
  const _EncryptedLock();

  @override
  Widget build(BuildContext context) => Tooltip(
        message: 'End-to-end encrypted',
        child: Icon(
          Icons.lock_rounded,
          size: 14,
          color: AppColors.of(context).textTertiary,
          semanticLabel: 'End-to-end encrypted',
        ),
      );
}

class _EncryptionStartedMarker extends StatelessWidget {
  const _EncryptionStartedMarker();

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 12),
        child: Text(
          'Earlier messages weren’t end-to-end encrypted',
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: AppColors.of(context).textTertiary,
              ),
        ),
      );
}

/// Shown while someone's new messaging setup hasn't been accepted yet.
class _SetupChangedBanner extends StatelessWidget {
  const _SetupChangedBanner({required this.names, required this.onReview});

  final String names;
  final VoidCallback onReview;

  @override
  Widget build(BuildContext context) {
    final warn = Colors.amber.shade700;
    return Container(
      color: warn.withValues(alpha: 0.12),
      padding: const EdgeInsets.fromLTRB(16, 6, 8, 6),
      child: Row(
        children: [
          Icon(Icons.shield_moon_outlined, size: 18, color: warn),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '$names set up messaging again. New messages are waiting for '
              'your OK.',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: AppColors.of(context).textPrimary,
                  ),
            ),
          ),
          TextButton(onPressed: onReview, child: const Text('Review')),
        ],
      ),
    );
  }
}

/// Phase 1i TOFU banner. Appears when a peer's identity public key
/// changes from what we had on file (new install, new device — or
/// worse, a server-mounted MITM). Not fatal: user can keep sending,
/// but should verify out-of-band if they weren't expecting it.
class _IdentityChangeBanner extends StatelessWidget {
  const _IdentityChangeBanner({
    required this.displayName,
    required this.onDismiss,
  });

  final String displayName;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.of(context);
    // No dedicated "warning" token in AppColorTokens yet; amber is
    // the closest "pay attention but not critical" shade.
    final warn = Colors.amber.shade700;
    return Container(
      color: warn.withValues(alpha: 0.12),
      padding: const EdgeInsets.fromLTRB(16, 10, 8, 10),
      child: Row(
        children: [
          Icon(Icons.shield_moon_outlined, size: 18, color: warn),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              "$displayName's security code changed. This usually means "
              'they reinstalled or got a new phone. If you weren\'t '
              'expecting this, verify before continuing.',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: colors.textPrimary,
                  ),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.close, size: 18),
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
            onPressed: onDismiss,
            tooltip: 'Dismiss',
          ),
        ],
      ),
    );
  }
}

/// Phase 1g: renders an E2EE image attachment. If `decryptedBytes`
/// is already present (e.g. the user's own send, or a prior cache
/// hit), renders immediately. Otherwise fetches the ciphertext via
/// a short-TTL presigned GET and decrypts with the file key carried
/// in the message envelope — no round trip for the plaintext.
class _EncryptedImageBubble extends ConsumerStatefulWidget {
  const _EncryptedImageBubble({
    super.key,
    required this.attachment,
    required this.messageId,
    required this.hasCaption,
    required this.isOwn,
    required this.colors,
  });

  final AttachmentRef attachment;
  final String messageId;
  final bool hasCaption;
  final bool isOwn;
  final AppColorTokens colors;

  @override
  ConsumerState<_EncryptedImageBubble> createState() =>
      _EncryptedImageBubbleState();
}

class _EncryptedImageBubbleState extends ConsumerState<_EncryptedImageBubble> {
  Uint8List? _bytes;
  bool _loading = false;
  bool _failed = false;

  // Resolve the initial bytes for this bubble from, in order:
  //   1. AttachmentRef.decryptedBytes — populated only on the local
  //      sender's own-send path (we keep the picked plaintext around
  //      so the sender's bubble never has to round-trip).
  //   2. The app-wide plaintext cache — populated the first time this
  //      blob was decrypted in the current auth session. Survives
  //      scroll-out-of-cacheExtent + navigation away and back.
  // Returns null if the attachment still needs a fetch + decrypt.
  Uint8List? _resolveCachedBytes() {
    final local = widget.attachment.decryptedBytes;
    if (local != null) return local;
    return ref
        .read(attachmentPlaintextCacheProvider)
        .get(widget.attachment.key);
  }

  @override
  void initState() {
    super.initState();
    _bytes = _resolveCachedBytes();
    if (_bytes == null) {
      _fetchAndDecrypt();
    }
  }

  @override
  void didUpdateWidget(_EncryptedImageBubble oldWidget) {
    super.didUpdateWidget(oldWidget);
    // If our parent recycles this State for a different message (no
    // ValueKey in the list, or a future refactor that loses the key),
    // `widget.attachment` will change while `_bytes` still holds the
    // previous message's decrypted plaintext. Detect that and reload.
    // Compare on the stable identifiers (message id + blob key) rather
    // than the AttachmentRef instance, since `Message.fromJson` builds
    // fresh refs each refresh even for the same logical attachment.
    if (oldWidget.messageId != widget.messageId ||
        oldWidget.attachment.key != widget.attachment.key) {
      _bytes = _resolveCachedBytes();
      _loading = false;
      _failed = false;
      if (_bytes == null) {
        _fetchAndDecrypt();
      }
    }
  }

  Future<void> _fetchAndDecrypt() async {
    if (_loading) return;
    setState(() => _loading = true);
    try {
      // In the normal path _decryptMessages has already loaded the
      // Rust dylib (every E2EE message triggers it). Call it anyway
      // so a pathological first-paint-with-only-attachments doesn't
      // throw "flutter_rust_bridge has not been initialized".
      await ref.read(signalClientProvider).initialize();
      // Key is "dm/<uuid>"; the API takes the uuid tail.
      final id = widget.attachment.key.startsWith('dm/')
          ? widget.attachment.key.substring(3)
          : widget.attachment.key;
      final api = ref.read(apiServiceProvider);
      final url = await api.getDMAttachmentDownloadUrl(id);
      final ciphertext = await api.downloadAttachmentCiphertext(url);
      final plaintext = rust_aead.decryptAttachment(
        fileKey: widget.attachment.fileKey,
        ciphertextWithNonce: ciphertext,
      );
      // Populate the app-wide cache before we setState so a sibling
      // bubble that's also about to paint this same blob (extremely
      // unlikely — blob keys are unique per send — but cheap) picks
      // up the hit.
      ref
          .read(attachmentPlaintextCacheProvider)
          .put(widget.attachment.key, plaintext);
      if (!mounted) return;
      setState(() {
        _bytes = plaintext;
        _loading = false;
      });
    } catch (e) {
      debugPrint('[attachment] fetch/decrypt failed: $e');
      if (!mounted) return;
      setState(() {
        _failed = true;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.only(
      topLeft: const Radius.circular(14),
      topRight: const Radius.circular(14),
      bottomLeft: widget.hasCaption
          ? Radius.zero
          : widget.isOwn
              ? const Radius.circular(14)
              : const Radius.circular(2),
      bottomRight: widget.hasCaption
          ? Radius.zero
          : widget.isOwn
              ? const Radius.circular(2)
              : const Radius.circular(14),
    );
    final placeholder = Container(
      constraints: const BoxConstraints(maxWidth: 250, minHeight: 150),
      color: widget.colors.surfaceAlt,
      child: Center(
        child: _failed
            ? Icon(Icons.broken_image_outlined,
                color: widget.colors.textTertiary)
            : const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
      ),
    );
    return ClipRRect(
      borderRadius: radius,
      child: _bytes != null
          ? ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 250),
              child: Image.memory(
                _bytes!,
                fit: BoxFit.cover,
                gaplessPlayback: true,
              ),
            )
          : placeholder,
    );
  }
}
