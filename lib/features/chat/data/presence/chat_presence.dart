import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:intl/intl.dart';
import 'package:moonlight/core/injection_container.dart';
import 'package:moonlight/core/network/dio_client.dart';
import 'package:moonlight/core/services/pusher_service.dart';
import 'package:moonlight/features/auth/data/datasources/auth_local_datasource.dart';

/// Online status of one chat contact.
class UserPresence {
  final bool online;
  final DateTime? lastSeen; // local time

  const UserPresence({required this.online, this.lastSeen});
}

/// Chat "Online" / "Last seen".
///
/// * While the app is in the foreground it pings `POST /v1/presence` every
///   90s (a few hundred bytes), and says `online: false` a few seconds after
///   it goes to the background. The server shows "Online" only while pings
///   keep arriving, so a killed app drops off by itself.
/// * Contacts' status comes from the chat list / open chat responses and from
///   the `presence.changed` Pusher event on this user's own chat channel —
///   the server only sends it to people the user has a direct chat with.
class ChatPresence {
  ChatPresence._();
  static final ChatPresence instance = ChatPresence._();

  static const Duration _heartbeat = Duration(seconds: 90);

  /// Short trips out of the app (camera, file picker, a call screen) don't
  /// flash "offline" to contacts.
  static const Duration _offlineDelay = Duration(seconds: 8);

  /// The other users' status, by user uuid. Widgets listen to this.
  final ValueNotifier<Map<String, UserPresence>> contacts =
      ValueNotifier<Map<String, UserPresence>>(const {});

  Timer? _beatTimer;
  Timer? _offlineTimer;
  bool _active = false; // logged in and the app shell is up
  bool _foreground = false;
  String? _boundChannel;

  UserPresence? of(String? userUuid) =>
      userUuid == null ? null : contacts.value[userUuid];

  void put(String? userUuid, {required bool online, DateTime? lastSeen}) {
    if (userUuid == null || userUuid.isEmpty) return;
    final old = contacts.value[userUuid];
    // Keep a known last-seen time if this update doesn't carry one.
    final seen = lastSeen ?? old?.lastSeen;
    if (old != null && old.online == online && old.lastSeen == seen) return;
    contacts.value = {
      ...contacts.value,
      userUuid: UserPresence(online: online, lastSeen: seen),
    };
  }

  /// From API / Pusher JSON (`online`, `last_seen_at`).
  void putJson(String? userUuid, Object? online, Object? lastSeenAt) {
    if (online == null && lastSeenAt == null) return; // older API
    put(
      userUuid,
      online: online == true || online == 1 || online == '1',
      lastSeen: _parse(lastSeenAt),
    );
  }

  static DateTime? _parse(Object? v) {
    if (v is! String || v.isEmpty) return null;
    return DateTime.tryParse(v)?.toLocal();
  }

  /* ----------------------------- own heartbeat ---------------------------- */

  /// Logged in and inside the app (AppShell mounted).
  void start() {
    _active = true;
    _onForeground();
  }

  /// Logging out / leaving the app shell.
  void stop() {
    if (!_active) return;
    _active = false;
    _beatTimer?.cancel();
    _offlineTimer?.cancel();
    if (_foreground) _send(false);
    _foreground = false;
  }

  void onLifecycle(AppLifecycleState state) {
    if (!_active) return;
    switch (state) {
      case AppLifecycleState.resumed:
        _onForeground();
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
      case AppLifecycleState.detached:
        _onBackground();
      case AppLifecycleState.inactive:
        break; // notification shade, system dialogs: still "in the app"
    }
  }

  void _onForeground() {
    _offlineTimer?.cancel();
    _bindPusher();
    if (_foreground && (_beatTimer?.isActive ?? false)) return;
    _foreground = true;
    _send(true);
    _beatTimer?.cancel();
    _beatTimer = Timer.periodic(_heartbeat, (_) => _send(true));
  }

  void _onBackground() {
    _beatTimer?.cancel();
    if (!_foreground || (_offlineTimer?.isActive ?? false)) return;
    _offlineTimer = Timer(_offlineDelay, () {
      _foreground = false;
      _send(false);
    });
  }

  Future<void> _send(bool online) async {
    try {
      await sl<DioClient>().dio.post(
        '/api/v1/presence',
        data: {'online': online},
      );
    } catch (e) {
      debugPrint('presence ping failed: $e');
    }
  }

  /* ----------------------------- live updates ----------------------------- */

  void _onPresenceEvent(dynamic data) {
    final map = _asMap(data);
    if (map == null) return;
    putJson(map['user_uuid']?.toString(), map['online'], map['last_seen_at']);
  }

  /// Listen on this user's own chat channel (the chat repository subscribes
  /// to it too; subscribing twice is harmless). Re-done on every resume
  /// since a Pusher disconnect drops bindings.
  Future<void> _bindPusher() async {
    try {
      final uuid = await sl<AuthLocalDataSource>().getCurrentUserUuid();
      if (uuid == null || uuid.isEmpty) return;
      final pusher = sl<PusherService>();
      if (!pusher.isInitialized) return;
      final channel = 'private-conversations.$uuid';
      if (_boundChannel != null && _boundChannel != channel) {
        pusher.unbind(_boundChannel!, 'presence.changed', _onPresenceEvent);
      }
      if (!pusher.isConnected) await pusher.connect();
      await pusher.subscribe(channel);
      pusher.bind(channel, 'presence.changed', _onPresenceEvent);
      _boundChannel = channel;
    } catch (e) {
      debugPrint('presence bind failed: $e');
    }
  }

  /// Current status of the other person in a direct chat (one small GET).
  /// Returns that person's uuid.
  Future<String?> refreshConversation(String conversationUuid) async {
    try {
      final res = await sl<DioClient>().dio.get(
        '/api/v1/chat/conversations/$conversationUuid/presence',
      );
      final map = _asMap(res.data);
      if (map == null) return null;
      final uuid = map['user_uuid']?.toString();
      putJson(uuid, map['online'], map['last_seen_at']);
      return uuid;
    } catch (e) {
      debugPrint('presence fetch failed: $e');
      return null;
    }
  }

  static Map<String, dynamic>? _asMap(dynamic data) {
    if (data is Map) return Map<String, dynamic>.from(data);
    if (data is String && data.isNotEmpty) {
      try {
        final decoded = jsonDecode(data);
        if (decoded is Map) return Map<String, dynamic>.from(decoded);
      } catch (_) {}
    }
    return null;
  }
}

/// "Online", "Last seen 5m ago", "Last seen today at 14:02",
/// "Last seen yesterday at 14:02", "Last seen 12 Nov" (with the year if it
/// isn't this year). Null when nothing is known.
String? presenceLabel(UserPresence? p, {bool use24h = true, DateTime? now}) {
  if (p == null) return null;
  if (p.online) return 'Online';
  final seen = p.lastSeen;
  if (seen == null) return null;

  final n = now ?? DateTime.now();
  final diff = n.difference(seen);
  final time = (use24h ? DateFormat.Hm() : DateFormat.jm()).format(seen);
  final today = DateTime(n.year, n.month, n.day);
  final day = DateTime(seen.year, seen.month, seen.day);

  if (diff.inMinutes < 1) return 'Last seen just now';
  if (diff.inMinutes < 60) return 'Last seen ${diff.inMinutes}m ago';
  if (day == today) return 'Last seen today at $time';
  if (day == today.subtract(const Duration(days: 1))) {
    return 'Last seen yesterday at $time';
  }
  final date = seen.year == n.year
      ? DateFormat('d MMM').format(seen)
      : DateFormat('d MMM yyyy').format(seen);
  return 'Last seen $date';
}
