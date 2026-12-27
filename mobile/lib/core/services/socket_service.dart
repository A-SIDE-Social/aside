// Socket.io client for real-time message delivery.
//
// Server (src/socket.ts) accepts a JWT in the handshake auth
// payload, verifies it, then joins the socket to `user:<userId>` on
// connection. Every incoming DM fans out via
// `io.to('user:' + recipientId).emit('new_message', message)`
// (see src/routes/conversations.ts in the message-send handler).
//
// This class is a thin Dart-side wrapper that exposes the
// `new_message` firehose as a broadcast stream. The conversation
// detail screen subscribes and filters by conversation id; the
// auth provider owns the connect/disconnect lifecycle.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:socket_io_client/socket_io_client.dart' as io;

class SocketService {
  final String _apiBaseUrl;
  io.Socket? _socket;
  final _newMessageStream = StreamController<Map<String, dynamic>>.broadcast();
  final _newPostStream = StreamController<String>.broadcast();

  SocketService(this._apiBaseUrl);

  /// Broadcast stream of raw `new_message` payloads from the server.
  /// The payload matches the Message JSON shape — caller is
  /// responsible for filtering by conversation id and decrypting
  /// E2EE envelopes before rendering.
  Stream<Map<String, dynamic>> get newMessages => _newMessageStream.stream;
  Stream<String> get newPosts => _newPostStream.stream;

  bool get isConnected => _socket?.connected ?? false;

  /// Disconnects any existing connection first. [authToken] is asked again on
  /// every reconnect, since access tokens only last a few minutes.
  void connect(Future<String?> Function() authToken) {
    disconnect();
    final socket = io.io(
      _apiBaseUrl,
      io.OptionBuilder()
          .setTransports(['websocket'])
          .setAuthFn((send) async {
            String? token;
            try {
              token = await authToken();
            } catch (_) {
              // The server refuses the connection. The next resume tries again.
            }
            send({'token': token});
          })
          .disableAutoConnect()
          // Otherwise the library hands back the previous connection, still
          // signed in as whoever opened it.
          .enableForceNew()
          .enableReconnection()
          .setReconnectionDelay(1000)
          .setReconnectionDelayMax(30000)
          .build(),
    );

    socket.onConnect((_) {
      debugPrint('[socket] connected');
    });
    socket.onDisconnect((_) {
      debugPrint('[socket] disconnected');
    });
    socket.onConnectError((_) {
      debugPrint('[socket] connect error');
    });
    socket.on('new_message', (data) {
      if (data is Map) {
        _newMessageStream.add(Map<String, dynamic>.from(data));
      }
    });

    socket.on('new_post', (data) {
      if (data is Map && data['post_id'] is String) {
        _newPostStream.add(data['post_id'] as String);
      }
    });

    socket.connect();
    _socket = socket;
  }

  void disconnect() {
    final s = _socket;
    if (s == null) return;
    s.disconnect();
    s.clearListeners();
    s.close();
    _socket = null;
  }

  void dispose() {
    disconnect();
    _newMessageStream.close();
    _newPostStream.close();
  }
}
