// lib/features/gifts/fx/gift_fx_service.dart
//
// Full-screen gift animations ("gift FX"), TikTok-style: a big transparent
// 3D video with sound over the live when an expensive gift is sent.
//
// Every animation is built into the app (assets/gift_fx/<code>-v<n>.mp4, a
// "side-by-side alpha" HEVC MP4 — see android/.../GiftFxChannel.kt), so
// gifts play instantly, with no download. The server keeps H.264 copies
// for the few phones without an HEVC decoder. The server's gift
// catalog (`meta.fx` = {url, v}) can still ship a newer version of one or a
// brand-new gift: only then is a file downloaded and cached.
//
// Anything that learns about a sent gift calls [GiftFx.instance.show];
// the GiftFxLayer on screen (live viewer / host) plays them in order.

import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:moonlight/core/injection_container.dart';
import 'package:moonlight/core/network/dio_client.dart';
import 'package:path_provider/path_provider.dart';

/// One gift to animate.
class GiftFxEvent {
  final String giftCode;
  final String giftTitle;
  final String senderName;
  final String? senderAvatar;
  final String? recipientName; // null = the host
  final int quantity;
  final int coins;

  const GiftFxEvent({
    required this.giftCode,
    required this.giftTitle,
    required this.senderName,
    this.senderAvatar,
    this.recipientName,
    this.quantity = 1,
    this.coins = 0,
  });
}

/// A gift's animation as set on the server.
class GiftFxSpec {
  final String url;
  final int version;
  const GiftFxSpec(this.url, this.version);
}

class GiftFx {
  GiftFx._();
  static final GiftFx instance = GiftFx._();

  static const native = MethodChannel('com.app.moonlightstream/gift_fx');

  /// Transparent video playback is Android-only for now; iOS keeps the
  /// small gift card.
  bool get supported => !kIsWeb && Platform.isAndroid;

  final _events = StreamController<GiftFxEvent>.broadcast();
  Stream<GiftFxEvent> get events => _events.stream;

  /// Player events from native: (textureId, firstFrame|completed|error).
  final _playerEvents = StreamController<(int, String)>.broadcast();
  Stream<(int, String)> get playerEvents {
    _listenNative();
    return _playerEvents.stream;
  }

  bool _nativeHooked = false;
  void _listenNative() {
    if (_nativeHooked) return;
    _nativeHooked = true;
    native.setMethodCallHandler((call) async {
      if (call.method != 'event' || call.arguments is! Map) return;
      final m = call.arguments as Map;
      final id = (m['textureId'] as num?)?.toInt();
      if (id != null) _playerEvents.add((id, '${m['type']}'));
    });
  }

  /// Animations built into the app: code → version (assets/gift_fx/).
  /// Add a file there and a line here when a gift's video changes.
  static const bundled = <String, int>{
    'apple': 1,
    'bible': 1,
    'biscuit': 1,
    'blueberry': 1,
    'bra': 1,
    'car': 1,
    'chocolate': 1,
    'cranberry': 1,
    'cucumber': 1,
    'diamond': 1,
    'durian': 1,
    'eagle': 1,
    'elephant': 2,
    'gold': 1,
    'gold_ring': 1,
    'grape': 1,
    'guava': 1,
    'handbag': 1,
    'honeydew': 1,
    'ice_cream': 1,
    'jewelry': 1,
    'kiwi': 1,
    'lemon': 1,
    'love': 1,
    'milk': 1,
    'moon': 1,
    'nightingale': 1,
    'panda': 1,
    'pants': 1,
    'passionfruit': 1,
    'peacock': 1,
    'pear': 1,
    'perfume': 1,
    'pineapple': 1,
    'pizza': 1,
    'quince': 1,
    'quran': 1,
    'rainbow': 1,
    'rose': 1,
    'satsuma': 1,
    'shawarma': 1,
    'strawberry': 1,
    'universe': 1,
    'wine': 1,
  };

  Map<String, GiftFxSpec> _specs = {};
  Map<String, String> _titles = {};
  DateTime? _loadedAt;
  Future<void>? _loading;
  final Map<String, Future<String?>> _downloads = {};

  /// A sent gift. Shown full screen when the gift has an animation.
  void show(GiftFxEvent e) {
    if (!supported) return;
    _events.add(e);
  }

  /// Whether [code] has a full-screen animation (built in, or from the
  /// server's catalog once loaded).
  bool hasFx(String code) =>
      bundled.containsKey(code) || _specs.containsKey(code);

  /// The server has a newer animation for [code] than the built-in one.
  bool _serverNewer(String code) {
    final spec = _specs[code];
    return spec != null && spec.version > (bundled[code] ?? 0);
  }

  String titleFor(String code) => _titles[code] ?? _prettify(code);

  /// Loads the catalog's animation links (at most every 10 minutes).
  Future<void> loadCatalog({bool force = false}) {
    if (!supported) return Future.value();
    final fresh =
        _loadedAt != null &&
        DateTime.now().difference(_loadedAt!) < const Duration(minutes: 10);
    if (fresh && !force) return Future.value();
    return _loading ??= _fetchCatalog().whenComplete(() => _loading = null);
  }

  Future<void> _fetchCatalog() async {
    try {
      final res = await sl<DioClient>().dio.get('/api/v1/wallet/gifts');
      final list = (res.data is Map ? res.data['data'] : null) as List? ?? [];
      final specs = <String, GiftFxSpec>{};
      final titles = <String, String>{};
      for (final g in list) {
        if (g is! Map) continue;
        final code = '${g['code'] ?? ''}';
        if (code.isEmpty) continue;
        titles[code] = '${g['title'] ?? code}';
        final meta = g['meta'];
        final fx = meta is Map ? meta['fx'] : null;
        var url = fx is Map ? '${fx['url'] ?? ''}' : '';
        // "/gift-fx/…" = on the API's own domain.
        if (url.startsWith('/')) {
          url = Uri.parse(
            sl<DioClient>().dio.options.baseUrl,
          ).resolve(url).toString();
        }
        if (url.startsWith('http')) {
          specs[code] = GiftFxSpec(url, (fx['v'] as num?)?.toInt() ?? 1);
        }
      }
      _specs = specs;
      _titles = titles;
      _loadedAt = DateTime.now();
      debugPrint('🎁 [GiftFx] ${specs.length} gift animations: ${specs.keys}');
    } catch (e) {
      debugPrint('⚠️ [GiftFx] catalog load failed: $e');
    }
  }

  /// Downloads animations the server has newer than the built-in ones, one
  /// at a time (called when a live opens) — on Wi-Fi only. On mobile data a
  /// newer file is fetched the first time someone sends that gift; until it
  /// is there the built-in version plays.
  Future<void> prefetchAll() async {
    if (!supported || _prefetching) return;
    _prefetching = true;
    try {
      await loadCatalog();
      final hevc = await _hevcOk();
      unawaited(_dropOldDownloads());
      for (final code
          in _specs.keys.where((c) => !hevc || _serverNewer(c)).toList()) {
        if (!await _onWifi()) return; // stop if they leave Wi-Fi
        await _fetch(code);
      }
    } finally {
      _prefetching = false;
    }
  }

  bool _prefetching = false;

  static Future<bool> _onWifi() async {
    try {
      final r = await Connectivity().checkConnectivity();
      return r.contains(ConnectivityResult.wifi) ||
          r.contains(ConnectivityResult.ethernet);
    } catch (_) {
      return false;
    }
  }

  /// Earlier builds downloaded every animation (~55 MB); the built-in ones
  /// make those copies useless, so free the space.
  Future<void> _dropOldDownloads() async {
    try {
      final dir = Directory(
        '${(await getApplicationSupportDirectory()).path}/gift_fx',
      );
      if (!await dir.exists()) return;
      await for (final f in dir.list()) {
        final m = RegExp(
          r'^(.+)_v(\d+)\.mp4(\.part)?$',
        ).firstMatch(f.uri.pathSegments.last);
        if (m == null) continue;
        final v = int.parse(m.group(2)!);
        if (_hevc == true && v <= (bundled[m.group(1)!] ?? 0)) {
          try {
            await f.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  /// Where [code]'s animation is: "asset:…" for a built-in one, else a
  /// downloaded file (fetched now if needed). Null when the gift has none
  /// or the download fails.
  Future<String?> fileFor(String code) async {
    // Built-in files are HEVC; without a decoder use the server's H.264.
    final builtIn = await _hevcOk() ? bundled[code] : null;
    final asset = builtIn == null
        ? null
        : 'asset:assets/gift_fx/$code-v$builtIn.mp4';
    if (asset != null) {
      // Plays at once. If the server has a newer version, it is fetched in
      // the background and used from the next time on.
      unawaited(loadCatalog());
      if (!_serverNewer(code)) return asset;
      final newer = _ready['${code}_v${_specs[code]!.version}'];
      if (newer != null) return newer;
      unawaited(_fetch(code));
      return asset;
    }
    await loadCatalog(); // a gift only the server knows about
    return _fetch(code);
  }

  bool? _hevc;
  Future<bool> _hevcOk() async {
    if (_hevc != null) return _hevc!;
    try {
      final caps = await native.invokeMapMethod<String, dynamic>('caps');
      _hevc = caps?['hevc'] == true;
    } catch (_) {
      _hevc = false;
    }
    return _hevc!;
  }

  /// Downloaded files, by `<code>_v<n>`.
  final Map<String, String> _ready = {};

  Future<String?> _fetch(String code) {
    final spec = _specs[code];
    if (spec == null) return Future.value(null);
    final key = '${code}_v${spec.version}';
    return _downloads[key] ??= _download(key, spec).then((p) {
      if (p == null) {
        _downloads.remove(key); // retry next time
      } else {
        _ready[key] = p;
      }
      return p;
    });
  }

  Future<String?> _download(String key, GiftFxSpec spec) async {
    try {
      final dir = Directory(
        '${(await getApplicationSupportDirectory()).path}/gift_fx',
      );
      if (!await dir.exists()) await dir.create(recursive: true);
      final file = File('${dir.path}/$key.mp4');
      if (await file.exists() && await file.length() > 1024) return file.path;
      final tmp = File('${file.path}.part');
      await Dio().download(
        spec.url,
        tmp.path,
        options: Options(receiveTimeout: const Duration(seconds: 60)),
      );
      await tmp.rename(file.path);
      // Old versions of this gift's animation.
      final prefix = key.substring(0, key.lastIndexOf('_v') + 2);
      await for (final f in dir.list()) {
        final name = f.uri.pathSegments.last;
        if (name.startsWith(prefix) && !name.startsWith(key)) {
          try {
            await f.delete();
          } catch (_) {}
        }
      }
      return file.path;
    } catch (e) {
      debugPrint('⚠️ [GiftFx] download ${spec.url} failed: $e');
      return null;
    }
  }

  static String _prettify(String code) => code
      .split('_')
      .where((w) => w.isNotEmpty)
      .map((w) => w[0].toUpperCase() + w.substring(1))
      .join(' ');
}
