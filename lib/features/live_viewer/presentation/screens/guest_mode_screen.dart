// lib/features/live_viewer/presentation/screens/guest_mode_screen.dart
//
// CHANGES vs original:
//   1. Accepts optional `pool` and `channelId` (same pattern as
//      ViewerModeScreen). Passed through to DynamicSplitScreen so its
//      TOP half (host video) can render from the pool's current slot.
//   2. _performCleanupAndExit guards the singleton leave() call — in
//      pool mode, the pool owns the host-video engine; the singleton is
//      only used for the local co-host preview/publish, so only ITS
//      leave (which actually does belong to the singleton, since
//      promoteToCoHost() ran on it) still needs to happen regardless of
//      pool mode. See inline note below for why this one is different
//      from ViewerModeScreen's guard.

import 'dart:ui' as ui;

import 'package:moonlight/features/gifts/fx/gift_fx_service.dart';
import 'package:moonlight/features/gifts/fx/gift_fx_layer.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:moonlight/core/injection_container.dart';
import 'package:moonlight/core/network/dio_client.dart';
import 'package:moonlight/core/services/agora_engine_pool.dart';
import 'package:moonlight/core/services/agora_viewer_service.dart';
import 'package:moonlight/core/services/mini_player_controller.dart';
import 'package:moonlight/core/services/pip_service.dart';
import 'package:moonlight/core/services/pusher_service.dart';
import 'package:moonlight/features/home/domain/repositories/live_feed_repository.dart';
import 'package:moonlight/features/live_viewer/data/repositories/viewer_repository_impl.dart';
import 'package:moonlight/features/live_viewer/presentation/bloc/viewer_bloc.dart';
import 'package:moonlight/features/live_viewer/presentation/widgets/gift_bottom_sheet.dart';
import 'package:moonlight/features/live_viewer/presentation/widgets/glass.dart';
import 'package:moonlight/features/live_viewer/presentation/widgets/live_guest_strip.dart';
import 'package:moonlight/core/services/current_user_service.dart';
import 'package:moonlight/features/live_viewer/presentation/widgets/overlays/chat_panel.dart';
import 'package:moonlight/features/live_viewer/presentation/widgets/overlays/follow_prompt_overlay.dart';
import 'package:moonlight/features/live_viewer/presentation/widgets/overlays/gift_overlay.dart';
import 'package:moonlight/features/live_viewer/presentation/widgets/overlays/loading_overlay.dart';
import 'package:moonlight/features/live_viewer/presentation/widgets/overlays/pause_overlay.dart';
import 'package:moonlight/features/live_viewer/presentation/widgets/overlays/premium_overlay.dart';
import 'package:moonlight/features/live_viewer/presentation/widgets/overlays/reconnection_overlay.dart';
import 'package:moonlight/features/live_viewer/presentation/widgets/overlays/removal_overlay.dart';
import 'package:moonlight/features/live_viewer/presentation/widgets/overlays/role_change_toast.dart';
import 'package:moonlight/features/live_viewer/presentation/widgets/status/top_status_bar.dart';
import 'package:moonlight/features/live_viewer/presentation/widgets/video_layouts/controls/comment_input_bar.dart';
import 'package:moonlight/features/live_viewer/presentation/widgets/video_layouts/controls/guest_control_panel.dart';
import 'package:moonlight/features/live_viewer/presentation/widgets/pool_video_view.dart';
import 'package:moonlight/widgets/top_snack.dart';
import 'package:moonlight/core/services/screen_guard.dart';
import 'package:uuid/uuid.dart';

class GuestModeScreen extends StatefulWidget {
  final ViewerRepositoryImpl repository;

  // ── NEW optional pool params ─────────────────────────────────────────
  final AgoraEnginePool? pool;
  final String? channelId;

  const GuestModeScreen({
    super.key,
    required this.repository,
    this.pool,
    this.channelId,
  });

  @override
  State<GuestModeScreen> createState() => _GuestModeScreenState();
}

class _GuestModeScreenState extends State<GuestModeScreen> {
  final TextEditingController _commentCtrl = TextEditingController();
  bool _immersive = false;
  bool _overlayShown = false;
  String? _lastNotifiedRole;

  bool _isProcessingPayment = false;
  String? _paymentError;

  /// In the OS PiP window (or the in-app mini window) only the stream
  /// shows — no chat, buttons or tiles, like every major platform.
  bool _pip =
      PipService.instance.isInPipMode.value ||
      MiniPlayerController.instance.minimized;
  void _onPipChanged() {
    final v =
        PipService.instance.isInPipMode.value ||
        MiniPlayerController.instance.minimized;
    if (mounted && v != _pip) setState(() => _pip = v);
  }

  /// Where you dragged the mic/cam pill (null = default spot, bottom right).
  Offset? _controlsPos;
  bool _draggingControls = false;
  static const _controlsSize = Size(52, 166);

  Offset _defaultControlsPos(Size screen) => Offset(
    screen.width - _controlsSize.width - 12,
    screen.height - _controlsSize.height - 84,
  );

  Offset _clampControls(Offset p, Size screen, EdgeInsets pad) => Offset(
    p.dx.clamp(8.0, screen.width - _controlsSize.width - 8),
    p.dy.clamp(
      pad.top + 8,
      screen.height - _controlsSize.height - pad.bottom - 8,
    ),
  );

  late final LiveGuestsController _guests = LiveGuestsController(
    livestreamParam: widget.repository.livestreamParam,
    numericId: widget.repository.livestreamIdNumeric,
  );

  @override
  void initState() {
    super.initState();
    // Doc item 11: "Nobody will be able to screenshot or video record
    // a streamer." — same protection as ViewerModeScreen, since this
    // is also a livestream-viewing screen (just for guest/co-host role).
    ScreenGuard.acquire();
    PipService.instance.isInPipMode.addListener(_onPipChanged);
    MiniPlayerController.instance.addListener(_onPipChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final bloc = context.read<ViewerBloc>();
      if (bloc.state.giftCatalog.isEmpty) {
        bloc.add(GiftsFetchRequested());
      }
    });
  }

  @override
  void dispose() {
    ScreenGuard.release();
    PipService.instance.isInPipMode.removeListener(_onPipChanged);
    MiniPlayerController.instance.removeListener(_onPipChanged);
    _commentCtrl.dispose();
    _guests.dispose();
    super.dispose();
  }

  void _openControlSheet(BuildContext context) {
    showGuestControlSheet(
      context,
      agoraService: sl<AgoraViewerService>(),
      onEndCall: () => _performCleanupAndExit(context),
      onLeaveBox: _leaveBox,
    );
  }

  /// Step out of the box but keep watching. The server flips our role to
  /// viewer and broadcasts it; the normal role-change path then switches
  /// the call back to audience and this screen back to viewer mode.
  Future<void> _leaveBox() async {
    try {
      await sl<DioClient>().dio.post(
        '/api/v1/live/${widget.repository.livestreamParam}/leave-box',
      );
      if (mounted) TopSnack.info(context, 'You left the box — still watching.');
    } catch (_) {
      if (mounted)
        TopSnack.error(context, 'Couldn\'t leave the box. Try again.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final bloc = context.read<ViewerBloc>();

    return MultiBlocListener(
      listeners: [
        // ── Role promotion ────────────────────────────────────────────────
        BlocListener<ViewerBloc, ViewerState>(
          listenWhen: (p, n) => p.currentRole != n.currentRole,
          listener: (ctx, state) {
            final role = state.currentRole;
            if (role == null || role == _lastNotifiedRole) return;
            _lastNotifiedRole = role;
            if (role == 'guest' || role == 'cohost') {
              TopSnack.show(
                ctx,
                "You're now a co-host! Tap ••• to control mic & camera.",
                icon: Icons.star_rounded,
                accent: const Color(0xFFFF7A00),
              );
            } else if (role == 'audience') {
              TopSnack.info(ctx, 'You have been moved back to audience.');
            }
          },
        ),

        // ── Stream ended ─────────────────────────────────────────────────
        BlocListener<ViewerBloc, ViewerState>(
          listenWhen: (p, n) => !p.isEnded && n.isEnded,
          listener: (ctx, state) async {
            // Use outer StatefulWidget context — BlocListener's ctx is
            // a nested child context and canPop()/pop() may target the
            // wrong navigator when inside a PageView.
            TopSnack.info(
              context,
              state.errorMessage ?? 'This live stream has ended.',
            );
            // Demote cleanly before closing so mic/cam stop publishing.
            try {
              await sl<AgoraViewerService>().demoteToAudience();
            } catch (_) {}
            await Future.delayed(const Duration(milliseconds: 1200));
            if (context.mounted) {
              // popUntil(first) is reliable regardless of nesting depth.
              Navigator.of(context).popUntil((route) => route.isFirst);
            }
          },
        ),

        // ── Stream unstable / recovered ──────────────────────────────────
        BlocListener<ViewerBloc, ViewerState>(
          listenWhen: (p, n) => p.isStreamUnstable != n.isStreamUnstable,
          listener: (ctx, state) {
            if (state.isStreamUnstable) {
              TopSnack.warning(
                ctx,
                state.streamUnstableMessage ??
                    'Stream is unstable — trying to reach host network…',
                duration: const Duration(seconds: 6),
              );
            } else {
              TopSnack.success(ctx, 'Stream is back online!');
            }
          },
        ),

        // ── Premium access required ──────────────────────────────────────
        BlocListener<ViewerBloc, ViewerState>(
          listenWhen: (p, n) =>
              !p.requiresPremiumPayment && n.requiresPremiumPayment,
          listener: (ctx, _) {
            setState(() {
              _isProcessingPayment = false;
              _paymentError = null;
            });
            TopSnack.warning(ctx, 'This stream requires payment to watch.');
          },
        ),

        // ── Removal overlay ──────────────────────────────────────────────
        BlocListener<ViewerBloc, ViewerState>(
          listenWhen: (p, n) => p.showRemovalOverlay != n.showRemovalOverlay,
          listener: (ctx, state) {
            if (state.showRemovalOverlay && !_overlayShown) {
              _overlayShown = true;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                showDialog(
                  context: ctx,
                  barrierDismissible: false,
                  barrierColor: Colors.transparent,
                  builder: (_) => RemovalOverlay(
                    repository: widget.repository,
                    onReturn: () => _performCleanupAndExit(ctx),
                  ),
                );
              });
            }
          },
        ),
      ],

      child: BlocBuilder<ViewerBloc, ViewerState>(
        buildWhen: (p, n) =>
            p.requiresPremiumPayment != n.requiresPremiumPayment ||
            p.currentRole != n.currentRole ||
            p.isStreamUnstable != n.isStreamUnstable ||
            p.showChatUI != n.showChatUI ||
            p.chat != n.chat,
        builder: (context, state) {
          final isCurrentUserGuest =
              state.currentRole == 'guest' || state.currentRole == 'cohost';

          return Scaffold(
            backgroundColor: Colors.black,
            body: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onHorizontalDragEnd: (details) {
                final v = details.primaryVelocity ?? 0;
                if (v > 300) setState(() => _immersive = true);
                if (v < -300) setState(() => _immersive = false);
              },
              child: SafeArea(
                top: !_pip,
                bottom: false,
                child: Stack(
                  children: [
                    // Host full screen; you're the first tile in the box
                    // column, other guests below (tap one to spotlight).
                    Positioned.fill(
                      child: LiveSpotlightStage(
                        main: (widget.pool != null && widget.channelId != null)
                            ? PoolVideoView(pool: widget.pool!)
                            : sl<AgoraViewerService>().buildHostVideo(),
                        mainLabel: state.host?.name ?? 'Host',
                        mainUid: sl<AgoraViewerService>().currentHostUid,
                        mainAvatar: state.host?.avatarUrl,
                        guests: _guests,
                        hideUuid: sl<CurrentUserService>().getCurrentUserId(),
                        showGuests: !_pip && !state.requiresPremiumPayment,
                        top: MediaQuery.of(context).padding.top + 64,
                        leadingTile: isCurrentUserGuest && !_pip
                            ? (w, h) => const _SelfTile()
                            : null,
                        videoFor: (g) =>
                            sl<AgoraViewerService>().remoteVideoFor(g.uid),
                      ),
                    ),

                    if (!_pip &&
                        !_immersive &&
                        !state.requiresPremiumPayment) ...[
                      const TopStatusBar(),
                      const FollowPromptOverlay(),
                      if (state.isStreamUnstable) const _UnstableBanner(),
                      const _GiftToast(),
                      const GiftOverlay(),
                      const PauseOverlay(),
                      const LoadingOverlay(),
                      const RoleChangeToast(),
                      const ReconnectionOverlay(),
                      // Full-screen gift animations (never takes touches).
                      const Positioned.fill(child: GiftFxLayer()),

                      Align(
                        alignment: Alignment.bottomLeft,
                        child: Padding(
                          padding: EdgeInsets.only(
                            left: 12,
                            // Leave room for the controls pill on the right.
                            right: isCurrentUserGuest ? 72 : 12,
                            bottom: 80,
                          ),
                          child: BlocBuilder<ViewerBloc, ViewerState>(
                            buildWhen: (p, n) =>
                                p.showChatUI != n.showChatUI ||
                                p.chat != n.chat,
                            builder: (_, s) => Visibility(
                              visible: s.showChatUI,
                              child: const ChatPanel(),
                            ),
                          ),
                        ),
                      ),

                      Align(
                        alignment: Alignment.bottomCenter,
                        child: CommentInputBar(
                          controller: _commentCtrl,
                          onSend: (text) {
                            final t = text.trim();
                            if (t.isNotEmpty) {
                              bloc.add(CommentSent(t));
                              _commentCtrl.clear();
                            }
                          },
                          onGiftTap: () =>
                              showGiftBottomSheet(context, widget.repository),
                          onToggleControls: isCurrentUserGuest
                              ? () => _openControlSheet(context)
                              : null,
                        ),
                      ),
                    ],

                    // Controls sit ABOVE the chat (drawn after it) while you're in the box.
                    if (isCurrentUserGuest &&
                        !_pip &&
                        !_immersive &&
                        !state.requiresPremiumPayment)
                      Builder(
                        builder: (context) {
                          final mq = MediaQuery.of(context);
                          final pos = _clampControls(
                            _controlsPos ?? _defaultControlsPos(mq.size),
                            mq.size,
                            mq.padding,
                          );
                          // Drag it anywhere; on release it glides to the
                          // nearest side so it never sits over the video.
                          return AnimatedPositioned(
                            duration: _draggingControls
                                ? Duration.zero
                                : const Duration(milliseconds: 260),
                            curve: Curves.easeOutCubic,
                            left: pos.dx,
                            top: pos.dy,
                            child: GestureDetector(
                              onPanStart: (_) => setState(() {
                                _draggingControls = true;
                                _controlsPos = pos;
                              }),
                              onPanUpdate: (d) => setState(
                                () => _controlsPos = _clampControls(
                                  (_controlsPos ?? pos) + d.delta,
                                  mq.size,
                                  mq.padding,
                                ),
                              ),
                              onPanEnd: (_) => setState(() {
                                _draggingControls = false;
                                final p = _controlsPos ?? pos;
                                final toLeft =
                                    p.dx + _controlsSize.width / 2 <
                                    mq.size.width / 2;
                                _controlsPos = Offset(
                                  toLeft
                                      ? 12
                                      : mq.size.width -
                                            _controlsSize.width -
                                            12,
                                  p.dy,
                                );
                              }),
                              child: AnimatedScale(
                                scale: _draggingControls ? 1.06 : 1,
                                duration: const Duration(milliseconds: 150),
                                child: _BoxControls(
                                  onMore: () => _openControlSheet(context),
                                ),
                              ),
                            ),
                          );
                        },
                      ),

                    if (state.requiresPremiumPayment && !_pip)
                      Positioned.fill(
                        child: PremiumOverlay(
                          fee: state.premiumEntryFeeCoins,
                          isLoading: _isProcessingPayment,
                          statusMessage: _paymentError,
                          onOpenPayment: () => _handlePremiumPayment(context),
                          onOpenWallet: () =>
                              Navigator.of(context).pushNamed('/wallet'),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _handlePremiumPayment(BuildContext context) async {
    setState(() {
      _isProcessingPayment = true;
      _paymentError = null;
    });

    try {
      final repo = sl<LiveFeedRepository>();
      final response = await repo.payPremium(
        liveId: widget.repository.livestreamIdNumeric,
        idempotencyKey: const Uuid().v4(),
      );

      final status = (response['status'] ?? '').toString().toLowerCase();
      final message = (response['message'] as String?) ?? '';

      if (status == 'success') {
        if (mounted) {
          setState(() => _isProcessingPayment = false);
          context.read<ViewerBloc>().add(const PremiumAccessGranted());
          TopSnack.success(context, 'Access unlocked! Enjoy the stream.');
        }
      } else {
        if (mounted) {
          setState(() {
            _isProcessingPayment = false;
            _paymentError = message.isNotEmpty
                ? message
                : 'Payment failed. Please try again.';
          });
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isProcessingPayment = false;
          _paymentError = 'Network error. Please try again.';
        });
      }
    }
  }

  // ── Cleanup ──────────────────────────────────────────────────────────────
  void _performCleanupAndExit(BuildContext context) async {
    final livestreamId = widget.repository.livestreamIdNumeric;
    widget.repository.dispose();

    // NOTE: unlike ViewerModeScreen's cleanup, this leave() is NOT
    // guarded by pool-mode. The reason: by the time this runs, the user
    // WAS a co-host — promoteToCoHost() ran on the singleton
    // AgoraViewerService, publishing their camera/mic through it. That
    // engine genuinely needs to leaveChannel() regardless of whether the
    // pool is also separately managing the host's video — they are two
    // different engines/connections to the same channel (one audience-
    // side via the pool's slot, one publisher-side via the singleton).
    try {
      await sl<AgoraViewerService>().leave();
    } catch (_) {}

    final pusher = sl<PusherService>();
    for (final ch in [
      'live.$livestreamId.meta',
      'live.$livestreamId.chat',
      'live.$livestreamId.join',
      'live.$livestreamId',
      'live.$livestreamId.gifts',
    ]) {
      try {
        await pusher.unsubscribe(ch);
        pusher.clearChannelHandlers(ch);
      } catch (_) {}
    }
    if (context.mounted && Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
    if (context.mounted && Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    } else if (context.mounted) {
      Navigator.of(context).pushReplacementNamed('/home');
    }
  }
}

// ── Unstable banner ───────────────────────────────────────────────────────
class _UnstableBanner extends StatelessWidget {
  const _UnstableBanner();

  @override
  Widget build(BuildContext context) {
    return Positioned(
      top: 56,
      left: 12,
      right: 12,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: const Color(0xFF4A3A0F).withOpacity(0.92),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: const Color(0xFFFFA726).withOpacity(0.4)),
        ),
        child: const Row(
          children: [
            Icon(
              Icons.wifi_tethering_error_rounded,
              color: Color(0xFFFFA726),
              size: 16,
            ),
            SizedBox(width: 8),
            Expanded(
              child: Text(
                'Stream unstable — trying to reach host network…',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ── Gift toast ────────────────────────────────────────────────────────────
class _GiftToast extends StatelessWidget {
  const _GiftToast();

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<ViewerBloc, ViewerState>(
      buildWhen: (p, n) =>
          p.showGiftToast != n.showGiftToast || p.gift != n.gift,
      builder: (_, s) {
        // Android plays the full-screen 3D animation instead (GiftFxLayer).
        if (GiftFx.instance.supported || !s.showGiftToast || s.gift == null) {
          return const SizedBox.shrink();
        }
        final g = s.gift!;
        return Align(
          alignment: Alignment.centerLeft,
          child: Padding(
            padding: const EdgeInsets.only(left: 12, top: 210),
            child: glass(
              radius: 16,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 300),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Container(
                        width: 30,
                        height: 30,
                        decoration: BoxDecoration(
                          color: Colors.orange.withOpacity(0.15),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: const Icon(
                          Icons.card_giftcard,
                          color: Colors.orange,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              "${g.from} sent a '${g.giftName}' gift",
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '(worth ${g.coins} coins!)',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      const Icon(
                        Icons.redeem,
                        color: Colors.orangeAccent,
                        size: 20,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Your own camera as a tile in the box: live preview, "You", mic state.
class _SelfTile extends StatefulWidget {
  const _SelfTile();

  @override
  State<_SelfTile> createState() => _SelfTileState();
}

class _SelfTileState extends State<_SelfTile> {
  final _agora = sl<AgoraViewerService>();

  /// Your camera view. The screen switches to guest mode the moment the
  /// role changes, a beat BEFORE the camera connection is ready — so keep
  /// asking until it exists, then keep that one widget (never rebuilt).
  Widget? _preview;

  @override
  void initState() {
    super.initState();
    _agora.addListener(_changed);
  }

  @override
  void dispose() {
    _agora.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    _preview ??= _agora.buildLocalPreview();
    final camOff = _agora.isCamMuted;
    final micOff = _agora.isMicMuted;
    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFFF2D55), width: 1.5),
        boxShadow: const [BoxShadow(color: Colors.black54, blurRadius: 12)],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(13),
        child: Stack(
          fit: StackFit.expand,
          children: [
            const ColoredBox(color: Color(0xFF1B1446)),
            // Preview stays in the tree; muting just covers it.
            if (_preview case final p?) p,
            if (camOff)
              Builder(
                builder: (context) {
                  final me = sl<CurrentUserService>().currentUser;
                  return DecoratedBox(
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [Color(0xFF1B1446), Colors.black],
                      ),
                    ),
                    child: LayoutBuilder(
                      builder: (_, c) => Center(
                        child: LiveAvatarCircle(
                          name: me?.fullname ?? me?.userSlug ?? 'You',
                          avatar: me?.avatarUrl,
                          size: c.biggest.shortestSide * 0.5,
                        ),
                      ),
                    ),
                  );
                },
              ),
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: Container(
                padding: const EdgeInsets.fromLTRB(6, 10, 6, 5),
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Colors.transparent, Colors.black87],
                  ),
                ),
                child: Row(
                  children: [
                    LiveTalkIndicator(uid: 0, muted: micOff),
                    const SizedBox(width: 4),
                    const Text(
                      'You',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Floating glass pill: mic, camera, more (leave box / leave live).
class _BoxControls extends StatefulWidget {
  final VoidCallback onMore;
  const _BoxControls({required this.onMore});

  @override
  State<_BoxControls> createState() => _BoxControlsState();
}

class _BoxControlsState extends State<_BoxControls> {
  final _agora = sl<AgoraViewerService>();

  @override
  void initState() {
    super.initState();
    _agora.addListener(_changed);
  }

  @override
  void dispose() {
    _agora.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  Widget _btn(IconData icon, VoidCallback onTap, {bool warn = false}) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 42,
        height: 42,
        margin: const EdgeInsets.symmetric(vertical: 3),
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: warn
              ? const Color(0xFFFF2D55).withValues(alpha: 0.85)
              : Colors.white.withValues(alpha: 0.12),
        ),
        child: Icon(icon, color: Colors.white, size: 20),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final micOff = _agora.isMicMuted;
    final camOff = _agora.isCamMuted;
    return ClipRRect(
      borderRadius: BorderRadius.circular(28),
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(sigmaX: 14, sigmaY: 14),
        child: Container(
          padding: const EdgeInsets.all(4),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.35),
            borderRadius: BorderRadius.circular(28),
            border: Border.all(color: Colors.white.withValues(alpha: 0.12)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Grip: hints that the pill can be dragged.
              Container(
                width: 16,
                height: 3,
                margin: const EdgeInsets.only(top: 3, bottom: 3),
                decoration: BoxDecoration(
                  color: Colors.white38,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              _btn(
                micOff ? Icons.mic_off_rounded : Icons.mic_rounded,
                () => _agora.setMicEnabled(micOff),
                warn: micOff,
              ),
              _btn(
                camOff ? Icons.videocam_off_rounded : Icons.videocam_rounded,
                () => _agora.setCamEnabled(camOff),
                warn: camOff,
              ),
              _btn(Icons.more_horiz_rounded, widget.onMore),
            ],
          ),
        ),
      ),
    );
  }
}
