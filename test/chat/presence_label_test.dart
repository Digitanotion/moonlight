import 'package:flutter_test/flutter_test.dart';
import 'package:moonlight/features/chat/data/presence/chat_presence.dart';

void main() {
  final now = DateTime(2026, 12, 2, 15, 30);
  String? label(DateTime? seen, {bool online = false, bool use24h = true}) =>
      presenceLabel(
        UserPresence(online: online, lastSeen: seen),
        now: now,
        use24h: use24h,
      );

  test('online wins', () => expect(label(null, online: true), 'Online'));
  test('nothing known', () {
    expect(presenceLabel(null), isNull);
    expect(label(null), isNull);
  });
  test('relative and calendar labels', () {
    expect(label(now.subtract(const Duration(seconds: 20))), 'Last seen just now');
    expect(label(now.subtract(const Duration(minutes: 5))), 'Last seen 5m ago');
    expect(label(DateTime(2026, 12, 2, 14, 2).subtract(const Duration(hours: 1))),
        'Last seen today at 13:02');
    expect(label(DateTime(2026, 12, 1, 14, 2)), 'Last seen yesterday at 14:02');
    expect(label(DateTime(2026, 11, 12, 9)), 'Last seen 12 Nov');
    expect(label(DateTime(2025, 11, 12, 9)), 'Last seen 12 Nov 2025');
    expect(label(DateTime(2026, 12, 1, 14, 2), use24h: false),
        'Last seen yesterday at 2:02\u202FPM');
  });
  test('phone clock behind the server still reads sensibly', () {
    expect(label(now.add(const Duration(minutes: 2))), 'Last seen just now');
  });
}
