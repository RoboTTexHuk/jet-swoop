import 'dart:convert';
import 'dart:io';

import 'package:appsflyer_sdk/appsflyer_sdk.dart' show AppsFlyerOptions, AppsflyerSdk;
import 'package:device_info_plus/device_info_plus.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodCall, MethodChannel, SystemUiOverlayStyle;
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:timezone/data/latest.dart' as timezone_data;
import 'package:timezone/timezone.dart' as timezone;
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';

import 'main.dart' show MainHandler, WebPage, PortalView, ScreenPortal, GateVortex, ZxHubView, hvViewModel, crHarbor, MafiaHarbor, ControlTower;

/// FCM Background Handler — авиарация слушает канал связи
@pragma('vm:entry-point')
Future<void> runwayBgComms(RemoteMessage atcMessage) async {
  print("Bottle ID: ${atcMessage.messageId}");
  print("Bottle Data: ${atcMessage.data}");
}

/// Экран с веб-вью — основной борт/кабина пилота
class FlightDeck extends StatefulWidget with WidgetsBindingObserver {
  String flightRoute;
  FlightDeck(this.flightRoute, {super.key});

  @override
  State<FlightDeck> createState() => _FlightDeckState(flightRoute);
}

class _FlightDeckState extends State<FlightDeck> with WidgetsBindingObserver {
  _FlightDeckState(this._currentRoute);

  late InAppWebViewController _cockpit;        // _helm
  String? _fcmBeacon;                           // _parrotToken
  String? _airframeId;                          // _shipId
  String? _airframeBuild;                       // _shipBuild
  String? _airframePlatform;                    // _shipKind
  String? _localeCode;                          // _shipOS
  String? _tzName;                               // _appSextant
  bool _pushArmed = true;                       // _cannonArmed
  bool _crewLoading = false;                    // _crewBusy
  var _gateOpen = true;
  String _currentRoute;
  DateTime? _lastBackgroundAt;                  // _lastDockTime

  // Внешние “аэропорты”/хабы (tg/wa/bnl)
  final Set<String> _hubHosts = {
    't.me', 'telegram.me', 'telegram.dog',
    'wa.me', 'api.whatsapp.com', 'chat.whatsapp.com',
    'bnl.com', 'www.bnl.com',
  };
  final Set<String> _hubSchemes = {'tg', 'telegram', 'whatsapp', 'bnl'};

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState phase) {
    if (phase == AppLifecycleState.paused) {
      _lastBackgroundAt = DateTime.now();
    }
    if (phase == AppLifecycleState.resumed) {
      if (Platform.isIOS && _lastBackgroundAt != null) {
        final now = DateTime.now();
        final drift = now.difference(_lastBackgroundAt!);
        if (drift > const Duration(minutes: 25)) {
          hardReloadToApron();
        }
      }
      _lastBackgroundAt = null;
    }
  }

  void hardReloadToApron() {
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      Navigator.pushAndRemoveUntil(
        context,
        MaterialPageRoute(
          builder: (context) => ControlTower( initialFcm: '',),
        ),
            (route) => false,
      );
    });
  }

  @override
  void initState() {
    super.initState();

    WidgetsBinding.instance.addObserver(this);

    FirebaseMessaging.onBackgroundMessage(runwayBgComms);

    _initFcmBeacon();
    _scanAvionics();
    _wireForegroundFcm();
    _bindNotificationBell();

    Future.delayed(const Duration(seconds: 2), () {
      // отложенная инициализация курса
    });
    Future.delayed(const Duration(seconds: 6), () {
      // резерв
    });
  }

  void _wireForegroundFcm() {
    FirebaseMessaging.onMessage.listen((RemoteMessage msg) {
      if (msg.data['uri'] != null) {
        _navigateTo(msg.data['uri'].toString());
      } else {
        _returnToRoute();
      }
    });

    FirebaseMessaging.onMessageOpenedApp.listen((RemoteMessage msg) {
      if (msg.data['uri'] != null) {
        _navigateTo(msg.data['uri'].toString());
      } else {
        _returnToRoute();
      }
    });
  }

  void _navigateTo(String newLeg) async {
    if (_cockpit != null) {
      await _cockpit.loadUrl(urlRequest: URLRequest(url: WebUri(newLeg)));
    }
  }

  void _returnToRoute() async {
    Future.delayed(const Duration(seconds: 3), () {
      if (_cockpit != null) {
        _cockpit.loadUrl(urlRequest: URLRequest(url: WebUri(_currentRoute)));
      }
    });
  }

  Future<void> _initFcmBeacon() async {
    FirebaseMessaging tower = FirebaseMessaging.instance;
    NotificationSettings perm = await tower.requestPermission(alert: true, badge: true, sound: true);
    _fcmBeacon = await tower.getToken();
  }

  AppsflyerSdk? _afSdk; // _afSpyglass
  String _afPayload = ""; // _afChest
  String _afUid = "";     // _afId

  Future<void> _scanAvionics() async {
    try {
      final dev = DeviceInfoPlugin();
      if (Platform.isAndroid) {
        final a = await dev.androidInfo;
        _airframeId = a.id;
        _airframePlatform = "android";
        _airframeBuild = a.version.release;
      } else if (Platform.isIOS) {
        final i = await dev.iosInfo;
        _airframeId = i.identifierForVendor;
        _airframePlatform = "ios";
        _airframeBuild = i.systemVersion;
      }
      final pkg = await PackageInfo.fromPlatform();
      _localeCode = Platform.localeName.split('_')[0];
      _tzName = timezone.local.name;
    } catch (e) {
      debugPrint("Avionics Scan Error: $e");
    }
  }

  /// Колокол уведомлений из нативного слоя
  void _bindNotificationBell() {
    MethodChannel('com.example.fcm/notification').setMethodCallHandler((MethodCall call) async {
      if (call.method == "onNotificationTap") {
        final Map<String, dynamic> payload = Map<String, dynamic>.from(call.arguments);
        print("URI from mast: ${payload['uri']}");
        if (payload["uri"] != null && !payload["uri"].toString().contains("Нет URI")) {
          Navigator.pushAndRemoveUntil(
            context,
            MaterialPageRoute(builder: (context) => FlightDeck(payload["uri"])),
                (route) => false,
          );
        }
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    _bindNotificationBell(); // как в исходнике — повторная привязка

    final isNight = MediaQuery.of(context).platformBrightness == Brightness.dark;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: isNight ? SystemUiOverlayStyle.dark : SystemUiOverlayStyle.light,
      child: Scaffold(
        body: Stack(
          children: [
            InAppWebView(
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
              initialUrlRequest: URLRequest(url: WebUri.uri(Uri.parse(_currentRoute))),
              onWebViewCreated: (controller) {
                _cockpit = controller;

                _cockpit.addJavaScriptHandler(
                  handlerName: 'onServerResponse',
                  callback: (args) {
                    print("JS Args: $args");
                    try {
                      return args.reduce((v, e) => v + e);
                    } catch (_) {
                      return args.toString();
                    }
                  },
                );
              },
              onLoadStart: (controller, uri) async {
                if (uri != null) {
                  if (_looksLikeBareMail(uri)) {
                    try { await controller.stopLoading(); } catch (_) {}
                    final mailto = _toMailto(uri);
                    await _openMailViaWeb(mailto);
                    return;
                  }
                  final s = uri.scheme.toLowerCase();
                  if (s != 'http' && s != 'https') {
                    try { await controller.stopLoading(); } catch (_) {}
                  }
                }
              },
              onLoadStop: (controller, uri) async {
                await controller.evaluateJavascript(source: "console.log('Ahoy from JS!');");
              },
              shouldOverrideUrlLoading: (controller, nav) async {
                final uri = nav.request.url;
                if (uri == null) return NavigationActionPolicy.ALLOW;

                if (_looksLikeBareMail(uri)) {
                  final mailto = _toMailto(uri);
                  await _openMailViaWeb(mailto);
                  return NavigationActionPolicy.CANCEL;
                }

                final sch = uri.scheme.toLowerCase();
                if (sch == 'mailto') {
                  await _openMailViaWeb(uri);
                  return NavigationActionPolicy.CANCEL;
                }

                if (_isExternalHub(uri)) {
                  await _openExternal(_mapExternalToHttp(uri));
                  return NavigationActionPolicy.CANCEL;
                }

                if (sch != 'http' && sch != 'https') {
                  return NavigationActionPolicy.CANCEL;
                }

                return NavigationActionPolicy.ALLOW;
              },
              onCreateWindow: (controller, req) async {
                final u = req.request.url;
                if (u == null) return false;

                if (_looksLikeBareMail(u)) {
                  final m = _toMailto(u);
                  await _openMailViaWeb(m);
                  return false;
                }

                final sch = u.scheme.toLowerCase();
                if (sch == 'mailto') {
                  await _openMailViaWeb(u);
                  return false;
                }

                if (_isExternalHub(u)) {
                  await _openExternal(_mapExternalToHttp(u));
                  return false;
                }

                if (sch == 'http' || sch == 'https') {
                  controller.loadUrl(urlRequest: URLRequest(url: u));
                }
                return false;
              },
            ),

            if (_crewLoading)
              Positioned.fill(
                child: Container(
                  color: Colors.black87,
                  child: Center(
                    child: CircularProgressIndicator(
                      backgroundColor: Colors.grey.shade800,
                      valueColor: const AlwaysStoppedAnimation<Color>(Colors.amber),
                      strokeWidth: 6,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  // =========================
  // Авиа-утилиты навигации/почты
  // =========================

  bool _looksLikeBareMail(Uri u) {
    final s = u.scheme;
    if (s.isNotEmpty) return false;
    final raw = u.toString();
    return raw.contains('@') && !raw.contains(' ');
  }

  Uri _toMailto(Uri u) {
    final full = u.toString();
    final bits = full.split('?');
    final who = bits.first;
    final qp = bits.length > 1 ? Uri.splitQueryString(bits[1]) : <String, String>{};
    return Uri(
      scheme: 'mailto',
      path: who,
      queryParameters: qp.isEmpty ? null : qp,
    );
  }

  bool _isExternalHub(Uri u) {
    final sch = u.scheme.toLowerCase();
    if (_hubSchemes.contains(sch)) return true;

    if (sch == 'http' || sch == 'https') {
      final h = u.host.toLowerCase();
      if (_hubHosts.contains(h)) return true;
    }
    return false;
  }

  Uri _mapExternalToHttp(Uri u) {
    final sch = u.scheme.toLowerCase();

    if (sch == 'tg' || sch == 'telegram') {
      final qp = u.queryParameters;
      final domain = qp['domain'];
      if (domain != null && domain.isNotEmpty) {
        return Uri.https('t.me', '/$domain', {
          if (qp['start'] != null) 'start': qp['start']!,
        });
      }
      final path = u.path.isNotEmpty ? u.path : '';
      return Uri.https('t.me', '/$path', u.queryParameters.isEmpty ? null : u.queryParameters);
    }

    if (sch == 'whatsapp') {
      final qp = u.queryParameters;
      final phone = qp['phone'];
      final text = qp['text'];
      if (phone != null && phone.isNotEmpty) {
        return Uri.https('wa.me', '/${_digitsOnly(phone)}', {
          if (text != null && text.isNotEmpty) 'text': text,
        });
      }
      return Uri.https('wa.me', '/', {if (text != null && text.isNotEmpty) 'text': text});
    }

    if (sch == 'bnl') {
      final newPath = u.path.isNotEmpty ? u.path : '';
      return Uri.https('bnl.com', '/$newPath', u.queryParameters.isEmpty ? null : u.queryParameters);
    }

    return u;
  }

  Future<bool> _openMailViaWeb(Uri m) async {
    final g = _gmailComposer(m);
    return await _openExternal(g);
  }

  Uri _gmailComposer(Uri m) {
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

  Future<bool> _openExternal(Uri u) async {
    try {
      if (await launchUrl(u, mode: LaunchMode.inAppBrowserView)) return true;
      return await launchUrl(u, mode: LaunchMode.externalApplication);
    } catch (e) {
      debugPrint('openExternal error: $e; url=$u');
      try {
        return await launchUrl(u, mode: LaunchMode.externalApplication);
      } catch (_) {
        return false;
      }
    }
  }

  String _digitsOnly(String s) => s.replaceAll(RegExp(r'[^0-9+]'), '');
}