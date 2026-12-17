import 'package:moonlight/features/chat/data/presence/chat_presence.dart';
import 'package:moonlight/core/services/pending_agent_code_service.dart';
import 'package:moonlight/core/services/scroll_to_top_service.dart';
import 'package:flutter/material.dart';
import 'package:moonlight/features/call_setup/call_setup_screen.dart';
import 'package:flutter/services.dart';
import 'package:moonlight/core/routing/route_names.dart';
import 'package:moonlight/core/ui/empty_tab.dart';
import 'package:moonlight/features/home/presentation/pages/animated_tab_stack.dart';
import 'package:moonlight/features/home/presentation/pages/home_screen.dart';
import 'package:moonlight/features/clubs/presentation/pages/discover_clubs_tab.dart';
import 'package:moonlight/features/profile_setup/presentation/pages/my_profile_tab.dart';
import 'package:moonlight/widgets/top_snack.dart';
import '../widgets/bottom_nav.dart';

class AppShell extends StatefulWidget {
  const AppShell({super.key});

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> with WidgetsBindingObserver {
  int _index = 0;
  DateTime? _lastBackPress;

  late final List<Widget> _tabs;

  @override
  void initState() {
    super.initState();
    PendingAgentCodeService.applyIfPending();
    WidgetsBinding.instance.addObserver(this);
    // Chat "Online" / "Last seen" heartbeat while the app is open.
    ChatPresence.instance.start();
    // Each app open: if the phone is missing a permission calls need,
    // walk the user through it. A short delay lets the home screen settle.
    Future<void>.delayed(const Duration(seconds: 2), () {
      if (mounted) CallSetupGate.maybeShow(context);
    });
    _tabs = const [
      HomeScreen(), // 0
      EmptyTab(), // 1 (Go Live modal)
      EmptyTab(), // 2 (Create Post modal)
      DiscoverClubsTab(), // 3
      MyProfileTab(), // 4
    ];
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    ChatPresence.instance.stop();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    ChatPresence.instance.onLifecycle(state);
    // Back from the background: re-check (at most every few hours).
    if (state == AppLifecycleState.resumed && mounted) {
      CallSetupGate.maybeShow(context, onResume: true);
    }
  }

  void _onTabSelected(int index) {
    if (_index == index) return;
    setState(() => _index = index);
  }

  Future<bool> _handleBack() async {
    // 1️⃣ If not on Home → go Home instead of exiting
    if (_index != 0) {
      setState(() => _index = 0);
      HapticFeedback.selectionClick();
      return false;
    }

    // 2️⃣ Double-back to exit
    final now = DateTime.now();
    if (_lastBackPress == null ||
        now.difference(_lastBackPress!) > const Duration(seconds: 2)) {
      _lastBackPress = now;
      TopSnack.info(context, 'Press back again to exit');
      HapticFeedback.selectionClick();
      return false;
    }

    // 3️⃣ Allow system exit
    return true;
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false, // ⛔ block default system pop
      onPopInvoked: (didPop) async {
        if (didPop) return;

        final shouldExit = await _handleBack();
        if (shouldExit && mounted) {
          SystemNavigator.pop();
        }
      },
      child: Scaffold(
        // extendBody: true was reverted — it let page content scroll
        // underneath the bottom nav for a true see-through blur, but broke
        // the nav bar's own vertical position on some tabs (extra gap below
        // it instead of sitting flush at the screen edge). The nav keeps
        // its translucent/blurred look either way — it just blurs its own
        // Scaffold background now instead of live content behind it, which
        // reads almost the same and isn't worth the layout risk.
        body: AnimatedTabStack(index: _index, children: _tabs),
        bottomNavigationBar: HomeBottomNav(
          currentIndex: _index,
          onTabSelected: _onTabSelected,
          onTabReselected: (i) {
            // Tapping Home while already on Home scrolls the current
            // Watch/Discover list back to the top.
            if (i == 0) {
              ScrollToTopService.request(ScrollTarget.watch);
              ScrollToTopService.request(ScrollTarget.discover);
            }
          },
          onGoLive: () {
            Navigator.pushNamed(context, RouteNames.goLive);
          },
          onCreatePost: () {
            Navigator.pushNamed(context, RouteNames.createPost);
          },
          onSearch: () {
            Navigator.pushNamed(context, RouteNames.search);
          },
        ),
      ),
    );
  }
}
