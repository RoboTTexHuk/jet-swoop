import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform, HttpHeaders, HttpClient;

import 'package:appsflyer_sdk/appsflyer_sdk.dart' as af_core;
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodChannel, SystemChrome, SystemUiOverlayStyle;
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' as r;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:jetswoop/pushwooops.dart';
import 'package:logger/logger.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:timezone/data/latest.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz_zone;

// ============================================================================
// Константы
// ============================================================================
const String kOnceLoadedFlag = "loaded_event_sent_once";
const String kFlightStatEndpoint = "https://cfd.mafiaexplorer.cfd/stat";
const String kCachedFcmTokenKey = "cached_fcm_token";

// ============================================================================
// Hangar — контейнер сервисов
// ============================================================================
class Hangar {
  static final Hangar _i = Hangar._();
  Hangar._();
  factory Hangar() => _i;

  final FlutterSecureStorage secureBay = const FlutterSecureStorage();
  final FlightLogger log = FlightLogger();
  final Connectivity towerConnectivity = Connectivity();
}

class FlightLogger {
  final Logger _lg = Logger();
  void info(Object msg) => _lg.i(msg);
  void warn(Object msg) => _lg.w(msg);
  void err(Object msg) => _lg.e(msg);
}

// ============================================================================
// TelemetryWire — сеть/обмен
// ============================================================================
class TelemetryWire {
  final Hangar _hangar = Hangar();

  Future<bool> isOnline() async {
    final c = await _hangar.towerConnectivity.checkConnectivity();
    return c != ConnectivityResult.none;
  }

  Future<void> postJson(String url, Map<String, dynamic> body) async {
    try {
      await http.post(
        Uri.parse(url),
        headers: {"Content-Type": "application/json"},
        body: jsonEncode(body),
      );
    } catch (e) {
      _hangar.log.err("postJson error: $e");
    }
  }
}

// ============================================================================
// FlightProfile — профиль устройства/сессии
// ============================================================================
class FlightProfile {
  String? airframeId;
  String? sortieId = "mafia-one-off";
  String? platform;      // android / ios
  String? osVersion;     // os
  String? appVersion;    // app version
  String? locale;        // lang
  String? timeZone;      // timezone
  bool pushEnabled = true;

  Future<void> assemble() async {
    final info = DeviceInfoPlugin();
    if (Platform.isAndroid) {
      final a = await info.androidInfo;
      airframeId = a.id;
      platform = "android";
      osVersion = a.version.release;
    } else if (Platform.isIOS) {
      final i = await info.iosInfo;
      airframeId = i.identifierForVendor;
      platform = "ios";
      osVersion = i.systemVersion;
    }
    final pkg = await PackageInfo.fromPlatform();
    appVersion = pkg.version;
    locale = Platform.localeName.split('_')[0];
    timeZone = tz_zone.local.name;
    sortieId = "sortie-${DateTime.now().millisecondsSinceEpoch}";
  }

  Map<String, dynamic> toDevicePayload({String? parrot}) => {
    "fcm_token": parrot ?? 'missing_token',
    "device_id": airframeId ?? 'missing_id',
    "app_name": "swoopjet",
    "instance_id": sortieId ?? 'missing_session',
    "platform": platform ?? 'missing_system',
    "os_version": osVersion ?? 'missing_build',
    "app_version": appVersion ?? 'missing_app',
    "language": locale ?? 'en',
    "timezone": timeZone ?? 'UTC',
    "push_enabled": pushEnabled,
  };
}

// ============================================================================
// ATCConsigliere — AppsFlyer (диспетчер)
// ============================================================================
class ATCConsigliere with ChangeNotifier {
  af_core.AppsFlyerOptions? _opts;
  af_core.AppsflyerSdk? _sdk;

  String afUid = "";
  String afPayload = "";

  void initialize(VoidCallback bump) {
    final cfg = af_core.AppsFlyerOptions(
      afDevKey: "qsBLmy7dAXDQhowM8V3ca4",
      appId: "6753073423",
      showDebug: true,
      timeToWaitForATTUserAuthorization: 0,
    );
    _opts = cfg;
    _sdk = af_core.AppsflyerSdk(cfg);

    _sdk?.initSdk(
      registerConversionDataCallback: true,
      registerOnAppOpenAttributionCallback: true,
      registerOnDeepLinkingCallback: true,
    );
    _sdk?.startSDK(
      onSuccess: () => Hangar().log.info("ATCConsigliere ready"),
      onError: (int c, String m) => Hangar().log.err("ATC error $c: $m"),
    );
    _sdk?.onInstallConversionData((data) {
      afPayload = data.toString();
      bump();
      notifyListeners();
    });
    _sdk?.getAppsFlyerUID().then((v) {
      afUid = v.toString();
      bump();
      notifyListeners();
    });
  }
}

// ============================================================================
// Providers (Riverpod + Provider)
// ============================================================================
final flightProfileProvider = r.FutureProvider<FlightProfile>((ref) async {
  final fp = FlightProfile();
  await fp.assemble();
  return fp;
});

final atcProvider = p.ChangeNotifierProvider<ATCConsigliere>(
  create: (_) => ATCConsigliere(),
);

// ============================================================================
// Новый лоадер: JetswoopLoader — текст + неоновые линии и звёздочки
// ============================================================================
class JetswoopLoader extends StatefulWidget {
  const JetswoopLoader({Key? key}) : super(key: key);

  @override
  State<JetswoopLoader> createState() => _JetswoopLoaderState();
}

class _JetswoopLoaderState extends State<JetswoopLoader>
    with SingleTickerProviderStateMixin {
  late AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2200),
    )..repeat();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF0D0F1A),
      body: Stack(
        children: [
          Positioned.fill(
            child: AnimatedBuilder(
              animation: _ctrl,
              builder: (_, __) {
                return CustomPaint(
                  painter: _JetswoopTrailsPainter(progress: _ctrl.value),
                );
              },
            ),
          ),
          Center(
            child: AnimatedBuilder(
              animation: _ctrl,
              builder: (_, __) {
                final scale = 1.0 + 0.02 * (1 - (2 * (_ctrl.value - 0.5)).abs());
                return Transform.scale(
                  scale: scale,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      ShaderMask(
                        shaderCallback: (rect) => const LinearGradient(
                          colors: [Color(0xFFB36BFF), Color(0xFF5BE1FF)],
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                        ).createShader(rect),
                        child: Text(
                          "Jetswoop",
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 44,
                            fontWeight: FontWeight.w900,
                            color: Colors.white,
                            letterSpacing: 1.0,
                            shadows: [
                              Shadow(
                                color: Colors.black.withOpacity(0.5),
                                blurRadius: 6,
                                offset: const Offset(0, 2),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(height: 12),
                      Container(
                        width: 160,
                        height: 4,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(999),
                          gradient: const LinearGradient(
                            colors: [Color(0xFFB36BFF), Color(0xFF5BE1FF)],
                          ),
                        ),
                        alignment: Alignment.centerLeft,
                        child: FractionallySizedBox(
                          widthFactor: (_ctrl.value < 0.5
                              ? _ctrl.value * 2
                              : (1 - _ctrl.value) * 2)
                              .clamp(0.15, 1.0),
                          child: Container(
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(999),
                              color: Colors.white.withOpacity(0.9),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _JetswoopTrailsPainter extends CustomPainter {
  final double progress;
  _JetswoopTrailsPainter({required this.progress});

  final List<Color> _trailColors = const [
    Color(0xFF7A2DFF),
    Color(0xFFB36BFF),
    Color(0xFF7A2DFF),
  ];

  @override
  void paint(Canvas canvas, Size size) {
    final bgStars = Paint()..color = const Color(0xFF121528);
    // subtle vignette (optional)
    final rect = Offset.zero & size;
    final vignette = Paint()
      ..shader = RadialGradient(
        colors: [Colors.transparent, Colors.black.withOpacity(0.35)],
        stops: const [0.7, 1.0],
        center: Alignment.center,
        radius: 1.0,
      ).createShader(rect);
    canvas.drawRect(rect, bgStars);
    canvas.drawRect(rect, vignette);

    final centerY = size.height * 0.62;
    final startX = size.width * -0.2;
    final endX = size.width * 1.2;

    // draw multiple bezier trails with phase offsets
    for (int i = 0; i < 3; i++) {
      final p = (progress + i * 0.25) % 1.0;
      final yShift = (i - 1) * 22.0;
      final path = Path();
      final x1 = startX + (endX - startX) * p;
      final cp1 = Offset(x1 - 160, centerY - 60 + yShift);
      final cp2 = Offset(x1 + 40, centerY + 70 + yShift);
      final to = Offset(x1 + 240, centerY + yShift);

      path.moveTo(x1 - 280, centerY + yShift);
      path.cubicTo(cp1.dx, cp1.dy, cp2.dx, cp2.dy, to.dx, to.dy);

      final paint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 6
        ..shader = LinearGradient(
          colors: [
            _trailColors[i].withOpacity(0.0),
            _trailColors[i].withOpacity(0.8),
            Colors.white.withOpacity(0.9),
          ],
          stops: const [0.0, 0.6, 1.0],
        ).createShader(Rect.fromLTWH(0, 0, size.width, size.height))
        ..strokeCap = StrokeCap.round;

      // glow
      final glow = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 12
        ..color = _trailColors[i].withOpacity(0.25)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 12);

      canvas.drawPath(path, glow);
      canvas.drawPath(path, paint);
    }

    // stars
    final starPaint = Paint()..color = const Color(0xFF6CF1FF);
    for (int i = 0; i < 16; i++) {
      final t = (progress + i * 0.06) % 1.0;
      final x = (i.isEven ? size.width * t : size.width * (1 - t));
      final y = (i * 73 % size.height).toDouble();
      final r = 1.2 + (i % 3) * 0.6 + (0.6 * (1 - (2 * (t - 0.5)).abs()));
      canvas.drawCircle(Offset(x, y), r, starPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _JetswoopTrailsPainter oldDelegate) =>
      oldDelegate.progress != progress;
}

// ============================================================================
// FCM background
// ============================================================================
@pragma('vm:entry-point')
Future<void> fcmBackgroundHandler(RemoteMessage msg) async {
  Hangar().log.info("bg-fcm: ${msg.messageId}");
  Hangar().log.info("bg-data: ${msg.data}");
}

// ============================================================================
// FcmBridge — токен из нативного канала
// ============================================================================
class FcmBridge extends ChangeNotifier {
  final Hangar _hangar = Hangar();
  String? _token;
  final List<void Function(String)> _awaiters = [];

  String? get token => _token;

  FcmBridge() {
    const MethodChannel('com.example.fcm/token').setMethodCallHandler((call) async {
      if (call.method == 'setToken') {
        final String s = call.arguments as String;
        if (s.isNotEmpty) _setToken(s);
      }
    });
    _restoreCached();
  }

  Future<void> _restoreCached() async {
    try {
      final sp = await SharedPreferences.getInstance();
      final cached = sp.getString(kCachedFcmTokenKey);
      if (cached != null && cached.isNotEmpty) {
        _setToken(cached, notifyNative: false);
      } else {
        final ss = await _hangar.secureBay.read(key: kCachedFcmTokenKey);
        if (ss != null && ss.isNotEmpty) {
          _setToken(ss, notifyNative: false);
        }
      }
    } catch (_) {}
  }

  void _setToken(String t, {bool notifyNative = true}) async {
    _token = t;
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.setString(kCachedFcmTokenKey, t);
      await _hangar.secureBay.write(key: kCachedFcmTokenKey, value: t);
    } catch (_) {}
    for (final cb in List.of(_awaiters)) {
      try {
        cb(t);
      } catch (e) {
        _hangar.log.warn("fcm-await error: $e");
      }
    }
    _awaiters.clear();
    notifyListeners();
  }

  Future<void> waitToken(Function(String t) onToken) async {
    try {
      await FirebaseMessaging.instance.requestPermission(alert: true, badge: true, sound: true);
      if (_token != null && _token!.isNotEmpty) {
        onToken(_token!);
        return;
      }
      _awaiters.add(onToken);
    } catch (e) {
      _hangar.log.err("FcmBridge waitToken: $e");
    }
  }
}

// ============================================================================
// RunwayGate — сплэш с новым лоадером Jetswoop
// ============================================================================
class RunwayGate extends StatefulWidget {
  const RunwayGate({Key? key}) : super(key: key);

  @override
  State<RunwayGate> createState() => _RunwayGateState();
}

class _RunwayGateState extends State<RunwayGate> {
  final FcmBridge _bridge = FcmBridge();
  bool _once = false;
  Timer? _fallback;

  @override
  void initState() {
    super.initState();

    SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
      statusBarColor: Colors.black,
      statusBarIconBrightness: Brightness.light,
      statusBarBrightness: Brightness.dark,
    ));

    _bridge.waitToken((t) => _go(t));
    _fallback = Timer(const Duration(seconds: 8), () => _go(''));
  }

  void _go(String token) {
    if (_once) return;
    _once = true;
    _fallback?.cancel();
    Navigator.pushReplacement(
      context,
      MaterialPageRoute(builder: (_) => ControlTower(initialFcm: token)),
    );
  }

  @override
  void dispose() {
    _fallback?.cancel();
    _bridge.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return const JetswoopLoader();
  }
}

// ============================================================================
// ViewModel + Courier
// ============================================================================
class FlightViewModel with ChangeNotifier {
  final FlightProfile profile;
  final ATCConsigliere atc;

  FlightViewModel({required this.profile, required this.atc});

  Map<String, dynamic> devicePayload(String? token) => profile.toDevicePayload(parrot: token);

  Map<String, dynamic> afPayload(String? token) => {
    "content": {
      "af_data": atc.afPayload,
      "af_id": atc.afUid,
      "fb_app_name": "swoopjet",
      "app_name": "swoopjet",
      "deep": null,
      "bundle_identifier": "com.emulitr.jetswoop",
      "app_version": "1.0.0",
      "apple_id": "6753073423",
      "fcm_token": token ?? "no_token",
      "device_id": profile.airframeId ?? "no_device",
      "instance_id": profile.sortieId ?? "no_instance",
      "platform": profile.platform ?? "no_type",
      "os_version": profile.osVersion ?? "no_os",
      "app_version": profile.appVersion ?? "no_app",
      "language": profile.locale ?? "en",
      "timezone": profile.timeZone ?? "UTC",
      "push_enabled": profile.pushEnabled,
      "useruid": atc.afUid,
    },
  };
}

class AvionicsCourier {
  final FlightViewModel model;
  final InAppWebViewController Function() getWeb;

  AvionicsCourier({required this.model, required this.getWeb});

  Future<void> cacheDeviceInLocalStorage(String? token) async {
    print("TToo"+token.toString());

    final m = model.devicePayload(token);
    await getWeb().evaluateJavascript(source: '''
localStorage.setItem('app_data', JSON.stringify(${jsonEncode(m)}));
''');
  }

  Future<void> sendAfRaw(String? token) async {
    final payload = model.afPayload(token);
    final jsonString = jsonEncode(payload);
    Hangar().log.info("SendRawData: $jsonString");
    await getWeb().evaluateJavascript(source: "sendRawData(${jsonEncode(jsonString)});");
  }
}

// ============================================================================
// Навигация/статистика
// ============================================================================
Future<String> resolveFinalUrl(String startUrl, {int maxHops = 10}) async {
  final client = HttpClient();
  client.userAgent = 'Mozilla/5.0 (Flutter; dart:io HttpClient)';
  try {
    var current = Uri.parse(startUrl);
    for (int i = 0; i < maxHops; i++) {
      final req = await client.getUrl(current);
      req.followRedirects = false;
      final res = await req.close();
      if (res.isRedirect) {
        final loc = res.headers.value(HttpHeaders.locationHeader);
        if (loc == null || loc.isEmpty) break;
        final next = Uri.parse(loc);
        current = next.hasScheme ? next : current.resolveUri(next);
        continue;
      }
      return current.toString();
    }
    return current.toString();
  } catch (e) {
    debugPrint("resolveFinalUrl error: $e");
    return startUrl;
  } finally {
    client.close(force: true);
  }
}

Future<void> postFlightStat({
  required String event,
  required int timeStart,
  required String url,
  required int timeFinish,
  required String appSid,
  int? firstPageLoadTs,
}) async {
  try {
    final finalUrl = await resolveFinalUrl(url);
    final payload = {
      "event": event,
      "timestart": timeStart,
      "timefinsh": timeFinish,
      "url": finalUrl,
      "appleID": "6753073423",
      "open_count": "$appSid/$timeStart",
    };

    debugPrint("loadingstatinsic $payload");
    final res = await http.post(
      Uri.parse("$kFlightStatEndpoint/$appSid"),
      headers: {"Content-Type": "application/json"},
      body: jsonEncode(payload),
    );
    debugPrint(" ur _loaded$kFlightStatEndpoint/$appSid");
    debugPrint("_postStat status=${res.statusCode} body=${res.body}");
  } catch (e) {
    debugPrint("_postStat error: $e");
  }
}

// ============================================================================
// ControlTower — главный WebView
// ============================================================================
class ControlTower extends StatefulWidget {
  final String? initialFcm;
  const ControlTower({super.key, required this.initialFcm});

  @override
  State<ControlTower> createState() => _ControlTowerState();
}

class _ControlTowerState extends State<ControlTower> with WidgetsBindingObserver {
  late InAppWebViewController _wv;
  bool _busy = false;
  final String _home = "https://dapi.swoopjet.best/";
  final FlightProfile _profile = FlightProfile();
  final ATCConsigliere _atc = ATCConsigliere();

  int _key = 0;
  DateTime? _pauseAt;
  bool _veil = false;
  double _warmProgress = 0.0;
  late Timer _warmTimer;
  final int _warmSecs = 6;
  bool _cover = true;

  bool _onceLoadedSent = false;
  int? _firstPageTs;

  AvionicsCourier? _courier;
  FlightViewModel? _vm;

  String _currentUrl = "";
  var _startLoadTs = 0;

  final Set<String> _schemeSet = {
    'tg', 'telegram',
    'whatsapp',
    'viber',
    'skype',
    'fb-messenger',
    'sgnl',
    'tel',
    'mailto',
    'bnl',
  };

  final Set<String> _externalHosts = {
    't.me', 'telegram.me', 'telegram.dog',
    'wa.me', 'api.whatsapp.com', 'chat.whatsapp.com',
    'm.me',
    'signal.me',
    'bnl.com', 'www.bnl.com',
  };
  final List<String> BANANA_AD_URLS = [
    ".*.doubleclick.net/.*",
    ".*.ads.pubmatic.com/.*",
    ".*.googlesyndication.com/.*",
    ".*.google-analytics.com/.*",
    ".*.adservice.google.*/.*",
    ".*.adbrite.com/.*",
    ".*.exponential.com/.*",
    ".*.quantserve.com/.*",
    ".*.scorecardresearch.com/.*",
    ".*.zedo.com/.*",
    ".*.adsafeprotected.com/.*",
    ".*.teads.tv/.*",
    ".*.outbrain.com/.*",
  ];

  List<ContentBlocker> getContentBlockers() {
    final contentBlockers = <ContentBlocker>[];

    for (final adUrlFilter in BANANA_AD_URLS) {
      contentBlockers.add(
        ContentBlocker(
          trigger: ContentBlockerTrigger(urlFilter: adUrlFilter),
          action: ContentBlockerAction(type: ContentBlockerActionType.BLOCK),
        ),
      );
    }

    contentBlockers.add(
      ContentBlocker(
        trigger: ContentBlockerTrigger(
          urlFilter: ".cookie",
          resourceType: [
            ContentBlockerTriggerResourceType.RAW,
          ],
        ),
        action: ContentBlockerAction(
          type: ContentBlockerActionType.BLOCK,
          selector: ".notification",
        ),
      ),
    );

    contentBlockers.add(
      ContentBlocker(
        trigger: ContentBlockerTrigger(
          urlFilter: ".cookie",
          resourceType: [
            ContentBlockerTriggerResourceType.RAW,
          ],
        ),
        action: ContentBlockerAction(
          type: ContentBlockerActionType.CSS_DISPLAY_NONE,
          selector: ".privacy-info",
        ),
      ),
    );
    contentBlockers.add(
      ContentBlocker(
        trigger: ContentBlockerTrigger(urlFilter: ".*"),
        action: ContentBlockerAction(
          type: ContentBlockerActionType.CSS_DISPLAY_NONE,
          selector: ".banner, .banners, .ads, .ad, .advert",
        ),
      ),
    );

    return contentBlockers;
  }
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _firstPageTs = DateTime.now().millisecondsSinceEpoch;

    Future.delayed(const Duration(seconds: 2), () {
      if (mounted) setState(() => _cover = false);
    });

    Future.delayed(const Duration(seconds: 7), () {
      if (!mounted) return;
      setState(() => _veil = true);
    });

    _boot();
  }

  Future<void> _loadOnceFlag() async {
    final sp = await SharedPreferences.getInstance();
    _onceLoadedSent = sp.getBool(kOnceLoadedFlag) ?? false;
  }

  Future<void> _saveOnceFlag() async {
    final sp = await SharedPreferences.getInstance();
    await sp.setBool(kOnceLoadedFlag, true);
    _onceLoadedSent = true;
  }

  Future<void> sendLoadedOnce({required String url, required int timestart}) async {
    if (_onceLoadedSent) {
      debugPrint("Loaded already sent, skipping");
      return;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    await postFlightStat(
      event: "Loaded",
      timeStart: timestart,
      timeFinish: now,
      url: url,
      appSid: _atc.afUid,
      firstPageLoadTs: _firstPageTs,
    );
    await _saveOnceFlag();
  }

  void _boot() {
    _warmBar();
    _wireFcmForeground();
    _atc.initialize(() => setState(() {}));
    _bindNotificationBell();
    _prepareProfile();

    Future.delayed(const Duration(seconds: 6), () async {
      await _pushDevice();
      await _pushAF();
    });
  }

  void _wireFcmForeground() {
    FirebaseMessaging.onMessage.listen((msg) {
      final link = msg.data['uri'];
      if (link != null) {
        _navigate(link.toString());
      } else {
        _resetHome();
      }
    });
    FirebaseMessaging.onMessageOpenedApp.listen((msg) {
      final link = msg.data['uri'];
      if (link != null) {
        _navigate(link.toString());
      } else {
        _resetHome();
      }
    });
  }

  void _bindNotificationBell() {
    MethodChannel('com.example.fcm/notification').setMethodCallHandler((call) async {
      if (call.method == "onNotificationTap") {
        final Map<String, dynamic> payload = Map<String, dynamic>.from(call.arguments);
        if (payload["uri"] != null && !payload["uri"].contains("Нет URI")) {
          Navigator.pushAndRemoveUntil(
            context,
            MaterialPageRoute(builder: (context) => FlightDeck(payload["uri"].toString())),
                (route) => false,
          );
        }
      }
    });
  }

  Future<void> _prepareProfile() async {
    try {
      await _profile.assemble();
      await _askPushPerms();
      _vm = FlightViewModel(profile: _profile, atc: _atc);
      _courier = AvionicsCourier(model: _vm!, getWeb: () => _wv);
      await _loadOnceFlag();
    } catch (e) {
      Hangar().log.err("prepare-profile fail: $e");
    }
  }

  Future<void> _askPushPerms() async {
    FirebaseMessaging m = FirebaseMessaging.instance;
    await m.requestPermission(alert: true, badge: true, sound: true);
  }

  void _navigate(String link) async {
    if (_wv != null) {
      await _wv.loadUrl(urlRequest: URLRequest(url: WebUri(link)));
    }
  }

  void _resetHome() async {
    Future.delayed(const Duration(seconds: 3), () {
      if (_wv != null) {
        _wv.loadUrl(urlRequest: URLRequest(url: WebUri(_home)));
      }
    });
  }

  Future<void> _pushDevice() async {
    Hangar().log.info("TOKEN ${widget.initialFcm}");
    if (!mounted) return;
    setState(() => _busy = true);
    try {
      await _courier?.cacheDeviceInLocalStorage(widget.initialFcm);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pushAF() async {
    await _courier?.sendAfRaw(widget.initialFcm);
  }

  void _warmBar() {
    int n = 0;
    _warmProgress = 0.0;
    _warmTimer = Timer.periodic(const Duration(milliseconds: 100), (t) {
      if (!mounted) return;
      setState(() {
        n++;
        _warmProgress = n / (_warmSecs * 10);
        if (_warmProgress >= 1.0) {
          _warmProgress = 1.0;
          _warmTimer.cancel();
        }
      });
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.paused) {
      _pauseAt = DateTime.now();
    }
    if (s == AppLifecycleState.resumed) {
      if (Platform.isIOS && _pauseAt != null) {
        final now = DateTime.now();
        final drift = now.difference(_pauseAt!);
        if (drift > const Duration(minutes: 25)) {
          _hardReboard();
        }
      }
      _pauseAt = null;
    }
  }

  void _hardReboard() {
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      Navigator.pushAndRemoveUntil(
        context,
        MaterialPageRoute(builder: (context) => ControlTower(initialFcm: widget.initialFcm)),
            (route) => false,
      );
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _warmTimer.cancel();
    super.dispose();
  }

  // ================== URL helpers ==================
  bool _looksBareMail(Uri u) {
    final s = u.scheme;
    if (s.isNotEmpty) return false;
    final raw = u.toString();
    return raw.contains('@') && !raw.contains(' ');
  }

  Uri _toMailto(Uri u) {
    final full = u.toString();
    final parts = full.split('?');
    final email = parts.first;
    final qp = parts.length > 1 ? Uri.splitQueryString(parts[1]) : <String, String>{};
    return Uri(scheme: 'mailto', path: email, queryParameters: qp.isEmpty ? null : qp);
  }

  bool _isPlatformish(Uri u) {
    final s = u.scheme.toLowerCase();
    if (_schemeSet.contains(s)) return true;

    if (s == 'http' || s == 'https') {
      final h = u.host.toLowerCase();
      if (_externalHosts.contains(h)) return true;
      if (h.endsWith('t.me')) return true;
      if (h.endsWith('wa.me')) return true;
      if (h.endsWith('m.me')) return true;
      if (h.endsWith('signal.me')) return true;
    }
    return false;
  }

  Uri _mapToHttp(Uri u) {
    final s = u.scheme.toLowerCase();

    if (s == 'tg' || s == 'telegram') {
      final qp = u.queryParameters;
      final domain = qp['domain'];
      if (domain != null && domain.isNotEmpty) {
        return Uri.https('t.me', '/$domain', {if (qp['start'] != null) 'start': qp['start']!});
      }
      final path = u.path.isNotEmpty ? u.path : '';
      return Uri.https('t.me', '/$path', u.queryParameters.isEmpty ? null : u.queryParameters);
    }

    if ((s == 'http' || s == 'https') && u.host.toLowerCase().endsWith('t.me')) {
      return u;
    }

    if (s == 'viber') return u;

    if (s == 'whatsapp') {
      final qp = u.queryParameters;
      final phone = qp['phone'];
      final text = qp['text'];
      if (phone != null && phone.isNotEmpty) {
        return Uri.https('wa.me', '/${_digits(phone)}', {if (text != null && text.isNotEmpty) 'text': text});
      }
      return Uri.https('wa.me', '/', {if (text != null && text.isNotEmpty) 'text': text});
    }

    if ((s == 'http' || s == 'https') &&
        (u.host.toLowerCase().endsWith('wa.me') || u.host.toLowerCase().endsWith('whatsapp.com'))) {
      return u;
    }

    if (s == 'skype') return u;

    if (s == 'fb-messenger') {
      final path = u.pathSegments.isNotEmpty ? u.pathSegments.join('/') : '';
      final qp = u.queryParameters;
      final id = qp['id'] ?? qp['user'] ?? path;
      if (id.isNotEmpty) {
        return Uri.https('m.me', '/$id', u.queryParameters.isEmpty ? null : u.queryParameters);
      }
      return Uri.https('m.me', '/', u.queryParameters.isEmpty ? null : u.queryParameters);
    }

    if (s == 'sgnl') {
      final qp = u.queryParameters;
      final ph = qp['phone'];
      final un = u.queryParameters['username'];
      if (ph != null && ph.isNotEmpty) return Uri.https('signal.me', '/#p/${_digits(ph)}');
      if (un != null && un.isNotEmpty) return Uri.https('signal.me', '/#u/$un');
      final path = u.pathSegments.join('/');
      if (path.isNotEmpty) return Uri.https('signal.me', '/$path', u.queryParameters.isEmpty ? null : u.queryParameters);
      return u;
    }

    if (s == 'tel') {
      return Uri.parse('tel:${_digits(u.path)}');
    }

    if (s == 'mailto') return u;

    if (s == 'bnl') {
      final newPath = u.path.isNotEmpty ? u.path : '';
      return Uri.https('bnl.com', '/$newPath', u.queryParameters.isEmpty ? null : u.queryParameters);
    }

    return u;
  }

  Future<bool> _openMailWeb(Uri mailto) async {
    final u = _gmailize(mailto);
    return await _openWeb(u);
  }

  Uri _gmailize(Uri m) {
    final qp = m.queryParameters;
    final params = <String, String>{
      'view': 'cm',
      'fs': '1',
      if (m.path.isNotEmpty) 'to': m.path,
      if ((qp['subject'] ?? '').isNotEmpty) 'su': qp['subject']!,
      if ((qp['body'] ?? '').isNotEmpty) 'body': qp['body']!,
      if ((qp['cc'] ?? '').isNotEmpty) 'cc': qp['cc']!,
      if ((qp['bcc'] ?? '').isNotEmpty) 'bcc': qp['bcc']!,
    };
    return Uri.https('mail.google.com', '/mail/', params);
  }

  Future<bool> _openWeb(Uri u) async {
    try {
      if (await launchUrl(u, mode: LaunchMode.inAppBrowserView)) return true;
      return await launchUrl(u, mode: LaunchMode.externalApplication);
    } catch (e) {
      debugPrint('openInAppBrowser error: $e; url=$u');
      try {
        return await launchUrl(u, mode: LaunchMode.externalApplication);
      } catch (_) {
        return false;
      }
    }
  }





  String _digits(String s) => s.replaceAll(RegExp(r'[^0-9+]'), '');

  @override
  Widget build(BuildContext context) {
    _bindNotificationBell(); // повторная привязка

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          children: [
            if (_cover)
              const JetswoopLoader()
            else
              Container(
                color: Colors.black,
                child: Stack(
                  children: [
                    InAppWebView(
                      key: ValueKey(_key),
                      initialSettings: InAppWebViewSettings(
                        javaScriptEnabled: true,
                        disableDefaultErrorPage: true,
                        contentBlockers: getContentBlockers(),
                        mediaPlaybackRequiresUserGesture: false,
                        allowsInlineMediaPlayback: true,
                        allowsPictureInPictureMediaPlayback: true,
                        useOnDownloadStart: true,
                        javaScriptCanOpenWindowsAutomatically: true,
                        useShouldOverrideUrlLoading: true,
                        supportMultipleWindows: true,
                        transparentBackground: true,
                      ),
                      initialUrlRequest: URLRequest(url: WebUri(_home)),
                      onWebViewCreated: (c) {
                        _wv = c;

                        _vm ??= FlightViewModel(profile: _profile, atc: _atc);
                        _courier ??= AvionicsCourier(model: _vm!, getWeb: () => _wv);

                        _wv.addJavaScriptHandler(
                          handlerName: 'onServerResponse',
                          callback: (args) {
                            try {
                              final saved = args.isNotEmpty &&
                                  args[0] is Map &&
                                  args[0]['savedata'].toString() == "false";

                            } catch (_) {}
                            if (args.isEmpty) return null;
                            try {
                              return args.reduce((curr, next) => curr + next);
                            } catch (_) {
                              return args.first;
                            }
                          },
                        );
                      },
                      onLoadStart: (c, u) async {
                        setState(() {
                          _startLoadTs = DateTime.now().millisecondsSinceEpoch;
                        });
                        setState(() => _busy = true);
                        final v = u;
                        if (v != null) {
                          if (_looksBareMail(v)) {
                            try {
                              await c.stopLoading();
                            } catch (_) {}
                            final mailto = _toMailto(v);
                            await _openMailWeb(mailto);
                            return;
                          }
                          final sch = v.scheme.toLowerCase();
                          if (sch != 'http' && sch != 'https') {
                            try {
                              await c.stopLoading();
                            } catch (_) {}
                          }
                        }
                      },
                      onLoadError: (controller, url, code, message) async {
                        final now = DateTime.now().millisecondsSinceEpoch;
                        final ev = "InAppWebViewError(code=$code, message=$message)";
                        await postFlightStat(
                          event: ev,
                          timeStart: now,
                          timeFinish: now,
                          url: url?.toString() ?? '',
                          appSid: _atc.afUid,
                          firstPageLoadTs: _firstPageTs,
                        );
                        if (mounted) setState(() => _busy = false);
                      },
                      onReceivedHttpError: (controller, request, errorResponse) async {
                        final now = DateTime.now().millisecondsSinceEpoch;
                        final ev = "HTTPError(status=${errorResponse.statusCode}, reason=${errorResponse.reasonPhrase})";
                        await postFlightStat(
                          event: ev,
                          timeStart: now,
                          timeFinish: now,
                          url: request.url?.toString() ?? '',
                          appSid: _atc.afUid,
                          firstPageLoadTs: _firstPageTs,
                        );
                      },
                      onReceivedError: (controller, request, error) async {
                        final now = DateTime.now().millisecondsSinceEpoch;
                        final desc = (error.description ?? '').toString();
                        final ev = "WebResourceError(code=${error}, message=$desc)";
                        await postFlightStat(
                          event: ev,
                          timeStart: now,
                          timeFinish: now,
                          url: request.url?.toString() ?? '',
                          appSid: _atc.afUid,
                          firstPageLoadTs: _firstPageTs,
                        );
                      },
                      onLoadStop: (c, u) async {
                        await c.evaluateJavascript(source: "console.log('ControlTower up!');");
                        await _pushDevice();
                        await _pushAF();

                        setState(() => _currentUrl = u.toString());

                        Future.delayed(const Duration(seconds: 20), () {
                          sendLoadedOnce(url: _currentUrl.toString(), timestart: _startLoadTs);
                        });

                        if (mounted) setState(() => _busy = false);
                      },
                      shouldOverrideUrlLoading: (c, action) async {
                        final uri = action.request.url;
                        if (uri == null) return NavigationActionPolicy.ALLOW;

                        if (_looksBareMail(uri)) {
                          final mailto = _toMailto(uri);
                          await _openMailWeb(mailto);
                          return NavigationActionPolicy.CANCEL;
                        }

                        final sch = uri.scheme.toLowerCase();

                        if (sch == 'mailto') {
                          await _openMailWeb(uri);
                          return NavigationActionPolicy.CANCEL;
                        }

                        if (sch == 'tel') {
                          await launchUrl(uri, mode: LaunchMode.externalApplication);
                          return NavigationActionPolicy.CANCEL;
                        }

                        if (_isPlatformish(uri)) {
                          final web = _mapToHttp(uri);
                          if (web.scheme == 'http' || web == uri) {
                            await _openWeb(web);
                          } else {
                            try {
                              if (await canLaunchUrl(uri)) {
                                await launchUrl(uri, mode: LaunchMode.externalApplication);
                              } else if (web != uri && (web.scheme == 'http' || web.scheme == 'https')) {
                                await _openWeb(web);
                              }
                            } catch (_) {}
                          }
                          return NavigationActionPolicy.CANCEL;
                        }

                        if (sch != 'http' && sch != 'https') {
                          return NavigationActionPolicy.CANCEL;
                        }

                        return NavigationActionPolicy.ALLOW;
                      },
                      onCreateWindow: (c, req) async {
                        final uri = req.request.url;
                        if (uri == null) return false;

                        if (_looksBareMail(uri)) {
                          final mailto = _toMailto(uri);
                          await _openMailWeb(mailto);
                          return false;
                        }

                        final sch = uri.scheme.toLowerCase();

                        if (sch == 'mailto') {
                          await _openMailWeb(uri);
                          return false;
                        }

                        if (sch == 'tel') {
                          await launchUrl(uri, mode: LaunchMode.externalApplication);
                          return false;
                        }

                        if (_isPlatformish(uri)) {
                          final web = _mapToHttp(uri);
                          if (web.scheme == 'http' || web.scheme == 'https') {
                            await _openWeb(web);
                          } else {
                            try {
                              if (await canLaunchUrl(uri)) {
                                await launchUrl(uri, mode: LaunchMode.externalApplication);
                              } else if (web != uri && (web.scheme == 'http' || web.scheme == 'https')) {
                                await _openWeb(web);
                              }
                            } catch (_) {}
                          }
                          return false;
                        }

                        if (sch == 'http' || sch == 'https') {
                          c.loadUrl(urlRequest: URLRequest(url: uri));
                        }
                        return false;
                      },
                      onDownloadStartRequest: (c, req) async {
                        await _openWeb(req.url);
                      },
                    ),
                    Visibility(
                      visible: !_veil,
                      child: const JetswoopLoader(),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

// ============================================================================
// AirstripSingleView — отдельный вебвью для внешней ссылки
// ============================================================================
class AirstripSingleView extends StatefulWidget with WidgetsBindingObserver {
  final String routeUrl;
  const AirstripSingleView(this.routeUrl, {super.key});

  @override
  State<AirstripSingleView> createState() => _AirstripSingleViewState();
}

class _AirstripSingleViewState extends State<AirstripSingleView> with WidgetsBindingObserver {
  late InAppWebViewController _deck;

  @override
  Widget build(BuildContext context) {
    final night = MediaQuery.of(context).platformBrightness == Brightness.dark;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: night ? SystemUiOverlayStyle.dark : SystemUiOverlayStyle.light,
      child: Scaffold(
        backgroundColor: Colors.black,
        body: InAppWebView(
          initialSettings: InAppWebViewSettings(
            javaScriptEnabled: true,
            disableDefaultErrorPage: true,
            mediaPlaybackRequiresUserGesture: false,
            allowsInlineMediaPlayback: true,
            allowsPictureInPictureMediaPlayback: true,
            useOnDownloadStart: true,
            javaScriptCanOpenWindowsAutomatically: true,
            useShouldOverrideUrlLoading: true,
            supportMultipleWindows: true,
          ),
          initialUrlRequest: URLRequest(url: WebUri(widget.routeUrl)),
          onWebViewCreated: (c) => _deck = c,
        ),
      ),
    );
  }
}



// ============================================================================
// main()
// ============================================================================
void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  await Firebase.initializeApp();
  FirebaseMessaging.onBackgroundMessage(fcmBackgroundHandler);

  if (Platform.isAndroid) {
    await InAppWebViewController.setWebContentsDebuggingEnabled(true);
  }
  tz_data.initializeTimeZones();

  runApp(
    p.MultiProvider(
      providers: [
        atcProvider,
      ],
      child: r.ProviderScope(
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          home: const RunwayGate(),
        ),
      ),
    ),
  );
}