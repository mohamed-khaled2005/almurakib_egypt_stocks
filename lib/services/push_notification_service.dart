import 'dart:async';
import 'dart:convert';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/services/price_alerts_service.dart';
import '../screens/notifications_screen.dart';
import '../utils/app_manager_config.dart';

@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  try {
    if (Firebase.apps.isEmpty) {
      await Firebase.initializeApp();
    }
  } catch (_) {}

  await PushNotificationService.handleBackgroundRemoteMessage(message);
}

class ParsedPushPayload {
  final String id;
  final String? alertId;
  final String title;
  final String body;
  final String symbol;
  final String stockName;
  final double changePercent;
  final bool hasChangePercent;
  final bool isGain;
  final int? displayTimeoutSeconds;
  final String? targetType;
  final String? targetUrl;
  final String? targetScreen;
  final String? targetSymbol;
  final String? kind;
  final String? notificationId;
  final String? androidTag;

  const ParsedPushPayload({
    required this.id,
    this.alertId,
    required this.title,
    required this.body,
    required this.symbol,
    required this.stockName,
    required this.changePercent,
    this.hasChangePercent = false,
    required this.isGain,
    this.displayTimeoutSeconds,
    this.targetType,
    this.targetUrl,
    this.targetScreen,
    this.targetSymbol,
    this.kind,
    this.notificationId,
    this.androidTag,
  });
}

class PushNotificationService {
  PushNotificationService._();

  static const AndroidNotificationChannel _defaultAndroidChannel =
      AndroidNotificationChannel(
    'default_channel',
    'General Notifications',
    description: 'General app notifications',
    importance: Importance.max,
    playSound: true,
    enableVibration: true,
    enableLights: true,
  );

  static final PushNotificationService instance = PushNotificationService._();

  FirebaseMessaging get _messaging => FirebaseMessaging.instance;
  final FlutterLocalNotificationsPlugin _localNotifications =
      FlutterLocalNotificationsPlugin();
  final StreamController<Map<String, dynamic>> _openedController =
      StreamController<Map<String, dynamic>>.broadcast();

  bool _initialized = false;
  bool _listenersBound = false;
  bool _localNotificationsReady = false;
  bool _topicsSubscribed = false;
  String? _cachedToken;
  Future<void>? _initializationFuture;
  Map<String, dynamic>? _pendingOpenedPayload;
  final Map<String, DateTime> _recentlyDisplayed = <String, DateTime>{};

  Stream<Map<String, dynamic>> get onNotificationOpened =>
      _openedController.stream;

  Map<String, dynamic>? consumePendingOpenedPayload() {
    final pending = _pendingOpenedPayload;
    _pendingOpenedPayload = null;
    return pending;
  }

  void emitOpenedPayload(Map<String, dynamic> data) {
    final copy = Map<String, dynamic>.from(data);
    if (!_openedController.hasListener) {
      _pendingOpenedPayload = copy;
    } else {
      _openedController.add(copy);
    }
  }

  bool markAndShouldShowLocal(
    String? dedupKey, {
    Duration window = const Duration(minutes: 3),
  }) {
    final key = (dedupKey ?? '').trim();
    if (key.isEmpty) return true;

    final now = DateTime.now();
    _recentlyDisplayed.removeWhere(
      (_, shownAt) => now.difference(shownAt) >= window,
    );

    final prev = _recentlyDisplayed[key];
    if (prev != null && now.difference(prev) < window) {
      return false;
    }

    _recentlyDisplayed[key] = now;
    return true;
  }

  @visibleForTesting
  void resetDedupForTest() {
    _recentlyDisplayed.clear();
    _pendingOpenedPayload = null;
  }

  static Future<bool> launchTargetUrl(String rawUrl) async {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return false;
    final uri = Uri.tryParse(trimmed);
    if (uri == null || (!uri.isScheme('http') && !uri.isScheme('https'))) {
      return false;
    }
    try {
      return await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      return false;
    }
  }

  Future<bool> openTargetFromPayload(
    Map<String, dynamic> data, {
    BuildContext? context,
  }) async {
    final url =
        (data['target_url'] ?? data['url'] ?? data['link'] ?? '').toString().trim();
    if (url.isNotEmpty) {
      return launchTargetUrl(url);
    }

    emitOpenedPayload(data);
    return true;
  }

  static void registerBackgroundHandler() {
    FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler);
  }

  /// Determines whether a background/terminated FCM message must be surfaced
  /// via local notifications (true for data-only messages where the OS does
  /// not auto-render a system tray alert).
  static bool shouldShowBackgroundLocalNotification({
    required bool hasNotificationBlock,
    required String title,
    required String body,
  }) {
    if (hasNotificationBlock) return false;
    return title.trim().isNotEmpty || body.trim().isNotEmpty;
  }

  static ParsedPushPayload parseRemoteMessage(RemoteMessage message) {
    final data = message.data;
    final title = (message.notification?.title ?? data['title'] ?? '')
        .toString()
        .trim();
    final body =
        (message.notification?.body ?? data['body'] ?? '').toString().trim();
    final kindRaw = (data['kind'] ?? '').toString().trim();
    final targetSymRaw = (data['target_symbol'] ?? '').toString().trim();
    final rawSymbol =
        (targetSymRaw.isNotEmpty ? targetSymRaw : (data['symbol'] ?? data['ticker'] ?? ''))
            .toString()
            .trim();
    final symbol = rawSymbol.isNotEmpty
        ? rawSymbol
        : (kindRaw == 'egypt_index_price_alert' ? 'EGX:EGX30' : '');
    final stockName =
        (data['stock_name'] ?? data['name'] ?? symbol).toString().trim();

    final rawPctStr =
        (data['change_percent'] ?? '').toString().replaceAll('%', '').trim();
    final parsedPct = rawPctStr.isEmpty ? null : double.tryParse(rawPctStr);
    final hasChangePercent = parsedPct != null;
    final changePercent = parsedPct ?? 0.0;

    final timeoutRaw =
        int.tryParse((data['display_timeout_seconds'] ?? '').toString());
    final alertIdRaw = (data['alert_id'] ?? '').toString().trim();
    final notificationIdRaw = (data['notification_id'] ?? '').toString().trim();
    final targetTypeRaw = (data['target_type'] ?? '').toString().trim();
    final targetUrlRaw =
        (data['target_url'] ?? data['url'] ?? data['link'] ?? '')
            .toString()
            .trim();
    final targetScreenRaw =
        (data['target_screen'] ?? data['screen'] ?? data['route'] ?? '')
            .toString()
            .trim();

    final msgId = alertIdRaw.isNotEmpty
        ? 'alert_$alertIdRaw'
        : ((message.messageId ?? '').trim().isNotEmpty
            ? message.messageId!.trim()
            : (notificationIdRaw.isNotEmpty
                ? 'notif_$notificationIdRaw'
                : 'fcm_${title.hashCode}_${body.hashCode}_${DateTime.now().millisecondsSinceEpoch ~/ 60000}'));

    final androidTag = alertIdRaw.isNotEmpty
        ? 'price_alert_$alertIdRaw'
        : (notificationIdRaw.isNotEmpty ? 'push_notif_$notificationIdRaw' : null);

    return ParsedPushPayload(
      id: msgId,
      alertId: alertIdRaw.isNotEmpty ? alertIdRaw : null,
      title: title,
      body: body,
      symbol: symbol,
      stockName: stockName.isNotEmpty ? stockName : symbol,
      changePercent: changePercent,
      hasChangePercent: hasChangePercent,
      isGain: changePercent >= 0,
      displayTimeoutSeconds:
          timeoutRaw != null && timeoutRaw > 0 ? timeoutRaw : null,
      targetType: targetTypeRaw.isNotEmpty ? targetTypeRaw : null,
      targetUrl: targetUrlRaw.isNotEmpty ? targetUrlRaw : null,
      targetScreen: targetScreenRaw.isNotEmpty ? targetScreenRaw : null,
      targetSymbol: targetSymRaw.isNotEmpty ? targetSymRaw : null,
      kind: kindRaw.isNotEmpty ? kindRaw : null,
      notificationId: notificationIdRaw.isNotEmpty ? notificationIdRaw : null,
      androidTag: androidTag,
    );
  }

  static int _notificationIdFor(ParsedPushPayload parsed) {
    final alertId = parsed.alertId;
    if (alertId != null && alertId.isNotEmpty) {
      return alertId.hashCode;
    }
    if (parsed.notificationId != null && parsed.notificationId!.isNotEmpty) {
      return 'notif_${parsed.notificationId}'.hashCode;
    }
    return parsed.id.hashCode;
  }

  static String _dedupKeyFor(ParsedPushPayload parsed) {
    if (parsed.alertId != null && parsed.alertId!.isNotEmpty) {
      return 'alert_${parsed.alertId}';
    }
    if (parsed.notificationId != null && parsed.notificationId!.isNotEmpty) {
      return 'notif_${parsed.notificationId}';
    }
    return 'msg_${parsed.id}';
  }

  static String _encodeLocalPayload(ParsedPushPayload parsed) {
    return jsonEncode(<String, dynamic>{
      'id': parsed.id,
      if (parsed.alertId != null) 'alert_id': parsed.alertId,
      if (parsed.symbol.isNotEmpty) 'symbol': parsed.symbol,
      if (parsed.kind != null) 'kind': parsed.kind,
      if (parsed.targetType != null) 'target_type': parsed.targetType,
      if (parsed.targetUrl != null) 'target_url': parsed.targetUrl,
      if (parsed.targetScreen != null) 'target_screen': parsed.targetScreen,
      if (parsed.targetSymbol != null) 'target_symbol': parsed.targetSymbol,
    });
  }

  static Future<void> handleBackgroundRemoteMessage(
    RemoteMessage message,
  ) async {
    final parsed = parseRemoteMessage(message);

    if (parsed.alertId != null && parsed.alertId!.isNotEmpty) {
      await PriceAlertsService.instance.markTriggeredFromRemote(parsed.alertId!);
    }

    if (parsed.title.isNotEmpty || parsed.body.isNotEmpty) {
      await NotificationsScreen.appendIncomingNotification(
        AppNotificationItem(
          id: parsed.id,
          symbol: parsed.symbol,
          stockName: parsed.stockName,
          title: parsed.title.isNotEmpty ? parsed.title : 'تنبيه جديد',
          subtitle: parsed.body,
          changePercent: parsed.changePercent,
          hasChangePercent: parsed.hasChangePercent,
          isGain: parsed.isGain,
          timestamp: DateTime.now(),
          targetUrl: parsed.targetUrl,
          targetScreen: parsed.targetScreen,
          targetSymbol: parsed.targetSymbol,
          isRead: false,
        ),
      );
    }

    if (shouldShowBackgroundLocalNotification(
      hasNotificationBlock: message.notification != null,
      title: parsed.title,
      body: parsed.body,
    )) {
      await instance.showLocalAlert(
        title: parsed.title,
        body: parsed.body,
        id: _notificationIdFor(parsed),
        tag: parsed.androidTag,
        dedupKey: _dedupKeyFor(parsed),
        timeoutAfterMs: parsed.displayTimeoutSeconds != null
            ? parsed.displayTimeoutSeconds! * 1000
            : null,
        payload: _encodeLocalPayload(parsed),
      );
    }
  }

  Future<void> initialize() {
    if (_initialized || kIsWeb) {
      _initialized = true;
      return Future<void>.value();
    }

    final inFlight = _initializationFuture;
    if (inFlight != null) {
      return inFlight;
    }

    final future = _initializeInternal();
    _initializationFuture = future;
    return future;
  }

  Future<void> _initializeInternal() async {
    try {
      if (defaultTargetPlatform != TargetPlatform.android &&
          defaultTargetPlatform != TargetPlatform.iOS) {
        _initialized = true;
        return;
      }

      await _initializeLocalNotifications();
      await _bindListeners();

      final permission = await _messaging.requestPermission(
        alert: true,
        badge: true,
        sound: true,
        announcement: false,
        carPlay: false,
        criticalAlert: false,
        provisional: false,
      );

      if (kDebugMode) {
        debugPrint(
          'FCM permission status: ${permission.authorizationStatus.name}',
        );
      }

      await _requestAndroidNotificationPermission();
      await _messaging.setAutoInitEnabled(true);
      await _messaging.setForegroundNotificationPresentationOptions(
        alert: true,
        badge: true,
        sound: true,
      );

      _cachedToken ??= await _fetchTokenWithTimeout();
      await _waitForApnsTokenIfNeeded(maxAttempts: 8);
      _cachedToken ??= await _fetchTokenWithTimeout();
      unawaited(_subscribeToDefaultTopics());
      _printToken();
      _initialized = true;
    } finally {
      if (_initialized) {
        _initializationFuture = Future<void>.value();
      } else {
        _initializationFuture = null;
      }
    }
  }

  Future<void> syncDefaultTopicsIfNeeded({bool force = false}) async {
    if (kIsWeb || (_topicsSubscribed && !force)) return;
    await _subscribeToDefaultTopics(force: force);
  }

  Future<void> _subscribeToDefaultTopics({bool force = false}) async {
    if (kIsWeb || (_topicsSubscribed && !force)) return;
    if (defaultTargetPlatform != TargetPlatform.android &&
        defaultTargetPlatform != TargetPlatform.iOS) {
      return;
    }

    const base = AppManagerConfig.appSlug;
    final topics = <String>[
      'app_${base}_all',
      if (defaultTargetPlatform == TargetPlatform.android) 'app_${base}_android',
      if (defaultTargetPlatform == TargetPlatform.iOS) 'app_${base}_ios',
    ];

    var allSucceeded = true;
    for (final topic in topics) {
      try {
        await _messaging
            .subscribeToTopic(topic)
            .timeout(const Duration(seconds: 5));
        if (kDebugMode) {
          debugPrint('FCM subscribed to topic: $topic');
        }
      } catch (e) {
        allSucceeded = false;
        if (kDebugMode) {
          debugPrint('FCM topic subscription failed ($topic): $e');
        }
      }
    }
    _topicsSubscribed = allSucceeded;
  }

  Future<String?> getToken() async {
    if (kIsWeb) return null;
    if (!_initialized) {
      await initialize();
    }

    if (_cachedToken == null || _cachedToken!.trim().isEmpty) {
      await _waitForApnsTokenIfNeeded(maxAttempts: 4);
      _cachedToken = await _fetchTokenWithTimeout();
      if (_cachedToken != null && !_topicsSubscribed) {
        unawaited(_subscribeToDefaultTopics());
      }
      _printToken();
    }
    return _cachedToken;
  }

  Stream<String> get onTokenRefresh => _messaging.onTokenRefresh;

  /// فحص حالة تفعيل الإشعارات على مستوى النظام بمرونة ودقة
  Future<bool> areNotificationsEnabled() async {
    try {
      if (kIsWeb) return true;

      if (defaultTargetPlatform == TargetPlatform.android) {
        await _initializeLocalNotifications();
        final androidPlugin = _localNotifications
            .resolvePlatformSpecificImplementation<
                AndroidFlutterLocalNotificationsPlugin>();
        final enabled = await androidPlugin?.areNotificationsEnabled();
        if (enabled != null) {
          return enabled;
        }
      }

      final settings = await _messaging.getNotificationSettings();
      return settings.authorizationStatus == AuthorizationStatus.authorized ||
          settings.authorizationStatus == AuthorizationStatus.provisional;
    } catch (_) {
      return true;
    }
  }

  /// طلب صلاحية الإشعارات مباشرة من النظام
  Future<bool> requestNotificationPermission() async {
    try {
      if (kIsWeb) return true;

      if (defaultTargetPlatform == TargetPlatform.android) {
        await _initializeLocalNotifications();
        final androidPlugin = _localNotifications
            .resolvePlatformSpecificImplementation<
                AndroidFlutterLocalNotificationsPlugin>();
        final granted = await androidPlugin?.requestNotificationsPermission();
        if (granted != null && granted) {
          await syncDefaultTopicsIfNeeded(force: true);
          return true;
        }
      }

      final permission = await _messaging.requestPermission(
        alert: true,
        badge: true,
        sound: true,
      );
      final fcmGranted =
          permission.authorizationStatus == AuthorizationStatus.authorized ||
              permission.authorizationStatus == AuthorizationStatus.provisional;

      if (fcmGranted) {
        await syncDefaultTopicsIfNeeded(force: true);
      }

      if (fcmGranted && defaultTargetPlatform == TargetPlatform.android) {
        return await areNotificationsEnabled();
      }
      return fcmGranted;
    } catch (_) {
      return false;
    }
  }

  Future<void> _initializeLocalNotifications() async {
    if (_localNotificationsReady || kIsWeb) return;

    const settings = InitializationSettings(
      android: AndroidInitializationSettings('@mipmap/ic_launcher'),
      iOS: DarwinInitializationSettings(
        requestAlertPermission: false,
        requestBadgePermission: false,
        requestSoundPermission: false,
      ),
    );

    await _localNotifications.initialize(
      settings,
      onDidReceiveNotificationResponse: (details) {
        final rawPayload = details.payload?.trim() ?? '';
        if (rawPayload.isEmpty) {
          emitOpenedPayload(const <String, dynamic>{});
          return;
        }
        try {
          final decoded = jsonDecode(rawPayload);
          if (decoded is Map<String, dynamic>) {
            emitOpenedPayload(decoded);
            return;
          }
          if (decoded is Map) {
            emitOpenedPayload(Map<String, dynamic>.from(decoded));
            return;
          }
        } catch (_) {}
        emitOpenedPayload(<String, dynamic>{'symbol': rawPayload});
      },
    );

    final androidPlugin =
        _localNotifications.resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>();
    await androidPlugin?.createNotificationChannel(_defaultAndroidChannel);

    _localNotificationsReady = true;
  }

  Future<void> _requestAndroidNotificationPermission() async {
    if (defaultTargetPlatform != TargetPlatform.android ||
        !_localNotificationsReady) {
      return;
    }

    final androidPlugin =
        _localNotifications.resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>();
    await androidPlugin?.requestNotificationsPermission();
  }

  Future<void> _waitForApnsTokenIfNeeded({int maxAttempts = 6}) async {
    if (defaultTargetPlatform != TargetPlatform.iOS) return;

    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      final apnsToken = await _messaging.getAPNSToken();
      if (apnsToken != null && apnsToken.isNotEmpty) {
        if (kDebugMode) {
          debugPrint('APNs Token: $apnsToken');
        }
        return;
      }

      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
  }

  Future<void> _bindListeners() async {
    if (_listenersBound) return;
    _listenersBound = true;

    FirebaseMessaging.onMessage.listen(_showForegroundNotification);

    FirebaseMessaging.onMessageOpenedApp.listen((message) async {
      await _recordOpenedMessage(message);
    });

    final initialMessage = await _messaging.getInitialMessage().timeout(
          const Duration(seconds: 3),
          onTimeout: () => null,
        );
    if (initialMessage != null) {
      await _recordOpenedMessage(initialMessage);
    }
  }

  Future<void> _recordOpenedMessage(RemoteMessage message) async {
    if (kDebugMode) {
      debugPrint(
        'FCM opened id=${message.messageId ?? "-"} data=${message.data}',
      );
    }
    final parsed = parseRemoteMessage(message);
    if (parsed.alertId != null && parsed.alertId!.isNotEmpty) {
      await PriceAlertsService.instance.markTriggeredFromRemote(parsed.alertId!);
    }
    if (parsed.title.isNotEmpty || parsed.body.isNotEmpty) {
      await NotificationsScreen.appendIncomingNotification(
        AppNotificationItem(
          id: parsed.id,
          symbol: parsed.symbol,
          stockName: parsed.stockName,
          title: parsed.title.isNotEmpty ? parsed.title : 'تنبيه جديد',
          subtitle: parsed.body,
          changePercent: parsed.changePercent,
          hasChangePercent: parsed.hasChangePercent,
          isGain: parsed.isGain,
          timestamp: DateTime.now(),
          targetUrl: parsed.targetUrl,
          targetScreen: parsed.targetScreen,
          targetSymbol: parsed.targetSymbol,
          isRead: false,
        ),
      );
    }
    final openPayload = <String, dynamic>{
      ...message.data,
      if (parsed.targetUrl != null) 'target_url': parsed.targetUrl,
      if (parsed.targetScreen != null) 'target_screen': parsed.targetScreen,
      if (parsed.targetSymbol != null) 'target_symbol': parsed.targetSymbol,
      if (parsed.symbol.isNotEmpty) 'symbol': parsed.symbol,
      if (parsed.kind != null) 'kind': parsed.kind,
    };
    emitOpenedPayload(openPayload);
  }

  Future<String?> _fetchTokenWithTimeout() async {
    try {
      final token = await _messaging.getToken().timeout(
            const Duration(seconds: 6),
            onTimeout: () => null,
          );
      return (token != null && token.trim().isNotEmpty) ? token.trim() : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> _showForegroundNotification(RemoteMessage message) async {
    final parsed = parseRemoteMessage(message);
    var alreadyTriggeredLocally = false;
    if (parsed.alertId != null && parsed.alertId!.isNotEmpty) {
      final newlyMarked = await PriceAlertsService.instance
          .markTriggeredFromRemote(parsed.alertId!);
      // If the local socket/worker had already triggered and shown this exact
      // alert locally seconds ago, skip ringing/popping it a second time.
      alreadyTriggeredLocally = !newlyMarked &&
          PriceAlertsService.instance.alerts
              .any((a) => a.id == parsed.alertId && a.isTriggered);
    }
    if (parsed.title.isEmpty && parsed.body.isEmpty) return;

    await NotificationsScreen.appendIncomingNotification(
      AppNotificationItem(
        id: parsed.id,
        symbol: parsed.symbol,
        stockName: parsed.stockName,
        title: parsed.title.isNotEmpty ? parsed.title : 'تنبيه جديد',
        subtitle: parsed.body,
        changePercent: parsed.changePercent,
        hasChangePercent: parsed.hasChangePercent,
        isGain: parsed.isGain,
        timestamp: DateTime.now(),
        targetUrl: parsed.targetUrl,
        targetScreen: parsed.targetScreen,
        targetSymbol: parsed.targetSymbol,
        isRead: false,
      ),
    );

    if (alreadyTriggeredLocally) return;

    if (!_localNotificationsReady) {
      await _initializeLocalNotifications();
    }

    // On iOS, notification-block pushes are already presented by APNs options;
    // display locally when data-only or on Android.
    final shouldShowOnPlatform =
        defaultTargetPlatform == TargetPlatform.android ||
            message.notification == null;
    if (!shouldShowOnPlatform) return;

    await showLocalAlert(
      title: parsed.title,
      body: parsed.body,
      id: _notificationIdFor(parsed),
      tag: parsed.androidTag,
      dedupKey: _dedupKeyFor(parsed),
      timeoutAfterMs: parsed.displayTimeoutSeconds != null
          ? parsed.displayTimeoutSeconds! * 1000
          : null,
      payload: _encodeLocalPayload(parsed),
    );
  }

  Future<void> showLocalAlert({
    required String title,
    required String body,
    int? id,
    String? tag,
    String? dedupKey,
    int? timeoutAfterMs,
    String? payload,
  }) async {
    if (kIsWeb) return;
    if (!markAndShouldShowLocal(dedupKey)) return;
    try {
      if (!_localNotificationsReady) {
        await _initializeLocalNotifications();
      }
      if (!_localNotificationsReady) return;

      final notificationId = id ?? (DateTime.now().millisecondsSinceEpoch ~/ 1000);
      await _localNotifications.show(
        notificationId,
        title,
        body,
        NotificationDetails(
          android: AndroidNotificationDetails(
            _defaultAndroidChannel.id,
            _defaultAndroidChannel.name,
            channelDescription: _defaultAndroidChannel.description,
            importance: Importance.max,
            priority: Priority.high,
            icon: '@mipmap/ic_launcher',
            tag: tag,
            playSound: true,
            enableVibration: true,
            enableLights: true,
            timeoutAfter: timeoutAfterMs,
          ),
          iOS: const DarwinNotificationDetails(
            presentAlert: true,
            presentBadge: true,
            presentSound: true,
          ),
        ),
        payload: payload,
      );
    } catch (e) {
      if (kDebugMode) {
        debugPrint('Failed to show local notification: $e');
      }
    }
  }

  void _printToken() {
    if (!kDebugMode) return;

    final token = _cachedToken?.trim();
    if (token == null || token.isEmpty) {
      debugPrint('FCM Token is empty.');
      return;
    }

    debugPrint('FCM Token: $token');
  }
}
