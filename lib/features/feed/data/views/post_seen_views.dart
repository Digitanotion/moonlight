import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';
import 'package:moonlight/core/injection_container.dart';
import 'package:moonlight/core/network/dio_client.dart';
import 'package:visibility_detector/visibility_detector.dart';

/// A post counts as viewed once it has been SEEN in Discover or Watch: at
/// least 60% of its card on screen for 1 second. No tap needed.
///
/// Seen posts are sent together (`POST /v1/posts/views`, up to 50 at a time)
/// a few seconds after the first one, so scrolling a feed costs one small
/// request instead of one per card. The server counts one view per person
/// per post, so a post seen again, or opened later, is not counted twice.
class PostSeenViews with WidgetsBindingObserver {
  PostSeenViews._() {
    WidgetsBinding.instance.addObserver(this);
  }
  static final PostSeenViews instance = PostSeenViews._();

  static const Duration _batchDelay = Duration(seconds: 4);
  static const int _maxBatch = 50;

  /// Posts already sent (or queued) during this app run.
  final Set<String> _done = {};
  final List<String> _pending = [];
  Timer? _timer;
  bool _sending = false;

  final StreamController<Map<String, int>> _counts =
      StreamController<Map<String, int>>.broadcast();

  /// Updated view counts from the server, by post uuid. Feeds listen to this
  /// to refresh the numbers on their cards.
  Stream<Map<String, int>> get counts => _counts.stream;

  /// The post was seen (or opened). [now] sends without waiting for a batch.
  void seen(String postId, {bool now = false}) {
    if (postId.isEmpty || !_done.add(postId)) return;
    _pending.add(postId);
    if (now || _pending.length >= _maxBatch) {
      _flush();
    } else {
      _timer ??= Timer(_batchDelay, _flush);
    }
  }

  Future<void> _flush() async {
    _timer?.cancel();
    _timer = null;
    if (_sending || _pending.isEmpty) return;
    _sending = true;
    final batch = _pending.take(_maxBatch).toList();
    _pending.removeRange(0, batch.length);
    try {
      final res = await sl<DioClient>().dio.post(
        '/api/v1/posts/views',
        data: {'posts': batch},
      );
      final views = (res.data is Map) ? res.data['views'] : null;
      if (views is Map && views.isNotEmpty) {
        _counts.add({
          for (final e in views.entries)
            e.key.toString(): (e.value as num?)?.toInt() ?? 0,
        });
      }
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) {
        // Server without the batch endpoint yet: one request per post.
        await _sendOneByOne(batch);
      } else {
        // Offline / server busy: count them the next time they're seen.
        _done.removeAll(batch);
        debugPrint('post views not sent: $e');
      }
    } catch (e) {
      // Offline / server busy: let these be counted the next time they're seen.
      _done.removeAll(batch);
      debugPrint('post views not sent: $e');
    } finally {
      _sending = false;
      if (_pending.isNotEmpty) _timer ??= Timer(_batchDelay, _flush);
    }
  }

  Future<void> _sendOneByOne(List<String> ids) async {
    final counts = <String, int>{};
    for (final id in ids) {
      try {
        final res = await sl<DioClient>().dio.post('/api/v1/posts/$id/view');
        final n = (res.data is Map) ? res.data['views'] : null;
        if (n is num) counts[id] = n.toInt();
      } catch (_) {
        _done.remove(id);
      }
    }
    if (counts.isNotEmpty) _counts.add(counts);
  }

  /// Leaving the app: send what's queued instead of waiting.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) _flush();
  }
}

/// Wrap a feed card: reports the post as seen after it has been at least
/// 60% on screen for one second.
class PostSeenTracker extends StatefulWidget {
  final String postId;
  final Widget child;

  const PostSeenTracker({super.key, required this.postId, required this.child});

  @override
  State<PostSeenTracker> createState() => _PostSeenTrackerState();
}

class _PostSeenTrackerState extends State<PostSeenTracker> {
  static const double _minVisible = 0.6;
  static const Duration _dwell = Duration(seconds: 1);

  Timer? _dwellTimer;
  bool _reported = false;

  void _onVisibility(VisibilityInfo info) {
    if (_reported || !mounted) return;
    // A card taller than the screen can't be 60% visible: half the screen
    // filled by it counts too.
    final screen = MediaQuery.sizeOf(context).height;
    final onScreen =
        info.visibleFraction >= _minVisible ||
        (info.visibleFraction > 0 && info.visibleBounds.height >= screen * 0.5);
    if (onScreen) {
      _dwellTimer ??= Timer(_dwell, () {
        _reported = true;
        PostSeenViews.instance.seen(widget.postId);
      });
    } else {
      _dwellTimer?.cancel();
      _dwellTimer = null;
    }
  }

  @override
  void didUpdateWidget(PostSeenTracker oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.postId != widget.postId) {
      _dwellTimer?.cancel();
      _dwellTimer = null;
      _reported = false;
    }
  }

  @override
  void dispose() {
    _dwellTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return VisibilityDetector(
      key: Key('post_seen_${widget.postId}'),
      onVisibilityChanged: _onVisibility,
      child: widget.child,
    );
  }
}
