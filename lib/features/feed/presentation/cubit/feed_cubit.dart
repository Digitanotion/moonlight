// lib/features/feed/presentation/cubit/feed_cubit.dart

import 'dart:async';
import 'dart:math';

import 'package:bloc/bloc.dart';
import 'package:equatable/equatable.dart';
import 'package:get_it/get_it.dart';
import 'package:moonlight/core/network/error_parser.dart';
import 'package:moonlight/core/services/follow_state_service.dart';
import 'package:moonlight/core/services/like_memory.dart';
import 'package:moonlight/features/feed/data/views/post_seen_views.dart';
import 'package:moonlight/features/feed/domain/repositories/feed_repository.dart';
import 'package:moonlight/features/post_view/domain/entities/post.dart';

class FeedState extends Equatable {
  final List<Post> items;
  final bool initialLoading;
  final bool paging;
  final String? error;
  final int page;
  final bool hasMore;

  const FeedState({
    this.items = const [],
    this.initialLoading = false,
    this.paging = false,
    this.error,
    this.page = 1,
    this.hasMore = true,
  });

  FeedState copyWith({
    List<Post>? items,
    bool? initialLoading,
    bool? paging,
    String? error,
    bool clearError = false,
    int? page,
    bool? hasMore,
  }) {
    return FeedState(
      items: items ?? this.items,
      initialLoading: initialLoading ?? this.initialLoading,
      paging: paging ?? this.paging,
      // clearError=true explicitly clears it; passing error= sets it;
      // passing neither preserves existing value.
      error: clearError ? null : (error ?? this.error),
      page: page ?? this.page,
      hasMore: hasMore ?? this.hasMore,
    );
  }

  @override
  List<Object?> get props => [
    items,
    initialLoading,
    paging,
    error,
    page,
    hasMore,
  ];
}

class FeedCubit extends Cubit<FeedState> {
  final FeedRepository repo;

  // Both null by default — the Posts screen's instance never sets these and
  // keeps getting exactly today's mixed photo/video, latest-first feed. The
  // home video grid constructs its OWN FeedCubit instance with
  // type: 'video', sort: 'trending' instead — same class, same pagination
  // machinery, different data source. Fixed for the life of one instance so
  // every page of a scroll session stays consistent.
  final String? type;
  final String? sort;

  // Unlike type/sort (fixed for an instance's lifetime), country can change
  // at runtime — the user picks a different one from the same filter sheet
  // the live directory already uses. Mutable; see setCountry().
  String? country;

  // Trending's ranking includes a bounded random jitter server-side so a
  // returning user doesn't see an identical order every app-open — but
  // pagination within ONE scroll session must stay stable (page 2 can't
  // reshuffle relative to page 1, or posts duplicate/vanish across pages).
  // Fresh seed picked on every loadFirstPage() (new session = new shuffle),
  // then reused as-is by loadNextPage() for the rest of that session.
  int? _seed;
  final Random _random = Random();

  StreamSubscription<FollowChange>? _followSub;
  StreamSubscription<Map<String, int>>? _viewsSub;

  FeedCubit(this.repo, {this.type, this.sort, this.country})
    : super(const FeedState()) {
    // A follow/unfollow made from ANY screen — this feed's own cards, a
    // different feed instance entirely, or the profile page's Follow
    // button — patches this cubit's items too, so every card by that
    // author reflects it, not just the ones in the feed the action
    // happened in. See FollowStateService for why this exists.
    _followSub = FollowStateService.instance.changes.listen((change) {
      _applyFollowChange(change.authorId, change.isFollowing);
    });
    // View counts from posts seen in any feed (Discover / Watch / pager).
    _viewsSub = PostSeenViews.instance.counts.listen(_applyViewCounts);
  }

  void _applyViewCounts(Map<String, int> counts) {
    if (isClosed) return;
    var changed = false;
    final items = state.items.map((p) {
      final n = counts[p.id];
      if (n == null || n == p.views) return p;
      changed = true;
      return p.copyWith(views: n);
    }).toList();
    if (changed) emit(state.copyWith(items: items));
  }

  @override
  Future<void> close() {
    _followSub?.cancel();
    _viewsSub?.cancel();
    return super.close();
  }

  /// Updates the country filter and reloads from page 1 if it actually
  /// changed. No-op on a redundant call with the same value.
  Future<void> setCountry(String? iso) async {
    if (country == iso) return;
    country = iso;
    await loadFirstPage();
  }

  static const _perPage = 20;

  // ── private helpers ──────────────────────────────────────────────────────

  Post _applyLocalLike(Post p) {
    final mem = GetIt.I<LikeMemory>();
    return mem.isLiked(p.id) ? p.copyWith(isLiked: true) : p;
  }

  // ── public API ───────────────────────────────────────────────────────────

  Future<void> loadFirstPage() async {
    // New shuffle every full (re)load — sort=='trending' is the only mode
    // that actually uses it server-side, but generating it unconditionally
    // is harmless.
    _seed = _random.nextInt(1 << 31);
    emit(state.copyWith(initialLoading: true, clearError: true, page: 1));
    try {
      final page1 = await repo.fetchFeed(
        page: 1,
        perPage: _perPage,
        type: type,
        sort: sort,
        country: country,
        seed: _seed,
      );
      final hydrated = page1.data.map(_applyLocalLike).toList();
      emit(
        state.copyWith(
          items: hydrated,
          initialLoading: false,
          page: 1,
          hasMore: page1.hasMore,
          clearError: true,
        ),
      );
    } catch (e) {
      emit(state.copyWith(initialLoading: false, error: apiErrorMessage(e)));
    }
  }

  Future<void> loadNextPage() async {
    if (state.paging || !state.hasMore || state.initialLoading) return;
    emit(state.copyWith(paging: true, clearError: true));
    try {
      final next = state.page + 1;
      final r = await repo.fetchFeed(
        page: next,
        perPage: _perPage,
        type: type,
        sort: sort,
        country: country,
        // Same seed as this session's loadFirstPage() — keeps pagination
        // stable instead of reshuffling mid-scroll.
        seed: _seed,
      );
      final hydrated = r.data.map(_applyLocalLike).toList();
      emit(
        state.copyWith(
          items: [...state.items, ...hydrated],
          paging: false,
          page: next,
          hasMore: r.hasMore,
        ),
      );
    } catch (e) {
      emit(state.copyWith(paging: false, error: apiErrorMessage(e)));
    }
  }

  Future<void> toggleLikeAt(int index) async {
    if (index < 0 || index >= state.items.length) return;
    final current = state.items[index];

    // 1) Optimistic update
    final optimistic = current.copyWith(
      isLiked: !current.isLiked,
      likes: current.isLiked
          ? (current.likes - 1).clamp(0, 1 << 31)
          : current.likes + 1,
    );
    emit(state.copyWith(items: [...state.items]..[index] = optimistic));

    try {
      // 2) Server reconciliation
      final serverPost = await repo.toggleLike(current.id);
      final likes = (serverPost.likes <= 0 && optimistic.likes > 0)
          ? optimistic.likes
          : serverPost.likes;
      final merged = optimistic.copyWith(
        likes: likes,
        isLiked: serverPost.isLiked,
      );

      // 3) Persist final like state in memory
      final mem = GetIt.I<LikeMemory>();
      mem.setLiked(current.id, merged.isLiked);

      // 4) Emit final merged item
      emit(state.copyWith(items: [...state.items]..[index] = merged));
    } catch (e) {
      // Roll back on error
      emit(
        state.copyWith(
          items: [...state.items]..[index] = current,
          error: apiErrorMessage(e),
        ),
      );
    }
  }

  /// Keep a card's comment count in sync after the user comments from the
  /// in-place comment sheet (no full feed refresh).
  void setCommentsCountAt(int index, int count) {
    if (index < 0 || index >= state.items.length) return;
    if (state.items[index].commentsCount == count) return;
    emit(
      state.copyWith(
        items: [...state.items]
          ..[index] = state.items[index].copyWith(commentsCount: count),
      ),
    );
  }

  Future<void> shareAt(int index) async {
    if (index < 0 || index >= state.items.length) return;
    final current = state.items[index];
    final optimistic = current.copyWith(shares: current.shares + 1);
    emit(state.copyWith(items: [...state.items]..[index] = optimistic));
    try {
      final shares = await repo.share(current.id);
      emit(
        state.copyWith(
          items: [...state.items]
            ..[index] = optimistic.copyWith(shares: shares),
        ),
      );
    } catch (e) {
      emit(
        state.copyWith(
          items: [...state.items]..[index] = current,
          error: apiErrorMessage(e),
        ),
      );
    }
  }

  /// The post at [index] was opened (or shown full screen in the video
  /// pager). Usually it was already counted when it was seen in the feed;
  /// if not, it is counted now. The new count arrives through
  /// PostSeenViews.counts (see _applyViewCounts).
  Future<void> incrementViewsAt(int index) async {
    if (index < 0 || index >= state.items.length) return;
    PostSeenViews.instance.seen(state.items[index].id, now: true);
  }

  /// Called when you return from PostView with an updated Post.
  void replaceAt(int index, Post updated) {
    if (index < 0 || index >= state.items.length) return;
    GetIt.I<LikeMemory>().setLiked(updated.id, updated.isLiked);
    final merged = _applyLocalLike(updated);
    emit(state.copyWith(items: [...state.items]..[index] = merged));
  }

  /// Drops a post the user just deleted so every view of this feed
  /// (grid + video pager) stops showing it without a refetch.
  void removePostById(String postId) {
    final items = state.items.where((p) => p.id != postId).toList();
    if (items.length != state.items.length) {
      emit(state.copyWith(items: items));
    }
  }

  /// Marks every loaded post authored by [authorId] as followed in THIS
  /// cubit's own items, immediately (no round trip through the broadcast
  /// stream) — call this from the widget that actually performed the
  /// follow, for instant feedback, then ALSO call
  /// `FollowStateService.instance.notify(...)` so every other feed
  /// instance updates too. See _applyFollowChange for the shared logic.
  void markAuthorFollowed(String authorId) =>
      _applyFollowChange(authorId, true);

  void _applyFollowChange(String authorId, bool isFollowing) {
    if (authorId.isEmpty) return;
    var changed = false;
    final updated = state.items.map((p) {
      if (p.author.id == authorId && p.author.isFollowing != isFollowing) {
        changed = true;
        return p.copyWith(author: p.author.copyWith(isFollowing: isFollowing));
      }
      return p;
    }).toList();
    if (changed) emit(state.copyWith(items: updated));
  }

  Future<void> refresh() => loadFirstPage();
}
