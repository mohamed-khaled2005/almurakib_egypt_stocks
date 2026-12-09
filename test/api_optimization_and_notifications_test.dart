import 'dart:convert';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:egyptian_stock_monitor/core/api/api_client.dart';
import 'package:egyptian_stock_monitor/core/api/api_endpoints.dart';
import 'package:egyptian_stock_monitor/core/services/live_socket_service.dart';
import 'package:egyptian_stock_monitor/core/services/price_alerts_service.dart';
import 'package:egyptian_stock_monitor/core/services/stock_service.dart';
import 'package:egyptian_stock_monitor/core/services/translation_service.dart';
import 'package:egyptian_stock_monitor/core/utils/egx_symbol.dart';
import 'package:egyptian_stock_monitor/screens/notifications_screen.dart';
import 'package:egyptian_stock_monitor/services/background_price_alerts_worker.dart';
import 'package:egyptian_stock_monitor/services/push_notification_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      // Pre-seed minimal catalog cache so TranslationService does not attempt
      // live HTTP sync to amanager.almurakib.com during deterministic unit tests.
      'manager_cached_stock_translations': jsonEncode(<String, dynamic>{
        'EGX:COMI': <String, String>{'ar': 'التجاري الدولي', 'en': 'CIB'},
        'EGX:TMGH': <String, String>{'ar': 'طلعت مصطفى', 'en': 'TMG'},
      }),
      'manager_allowed_symbols': <String>['EGX:COMI', 'COMI', 'EGX:TMGH', 'TMGH'],
      'manager_managed_indices_json': jsonEncode(<Map<String, dynamic>>[
        <String, dynamic>{
          'symbol': 'EGX30',
          'name_en': 'EGX 30 Index',
          'name_ar': 'مؤشر البورصة المصرية الرئيسي EGX30',
        },
        <String, dynamic>{
          'symbol': 'TAMAYUZ',
          'name_en': 'Tamayuz Index',
          'name_ar': 'مؤشر تميز للشركات الصغيرة والمتوسطة',
        },
      ]),
    });
    ApiClient.resetForTest();
    StockService.resetAllCachesForTest();
    TranslationService.clearCache();
    await TranslationService.getTranslations();
  });

  tearDown(() {
    ApiClient.testHttpClient = null;
    ApiClient.resetForTest();
    StockService.resetAllCachesForTest();
  });

  group('ApiClient deduplication, caching, and stability', () {
    test('deduplicates concurrent identical requests into 1 network call', () async {
      var httpCalls = 0;
      ApiClient.testHttpClient = MockClient((request) async {
        httpCalls++;
        await Future<void>.delayed(const Duration(milliseconds: 25));
        return http.Response(
          jsonEncode(<String, dynamic>{
            'status': true,
            'response': <String, dynamic>{
              '1796198400': <String, dynamic>{'o': 125.0, 'h': 127.0, 'l': 124.5, 'c': 126.0, 'v': 1000, 't': 1796198400},
              '1796212800': <String, dynamic>{'o': 126.0, 'h': 128.0, 'l': 125.0, 'c': 127.5, 'v': 1200, 't': 1796212800},
            },
          }),
          200,
        );
      });

      final results = await Future.wait([
        StockService.getHistory(symbol: 'EGX:COMI'),
        StockService.getHistory(symbol: 'EGX:COMI'),
        StockService.getHistory(symbol: 'EGX:COMI'),
        StockService.getHistory(symbol: 'EGX:COMI'),
      ]);

      expect(results.length, 4);
      expect(httpCalls, 1);
      expect(ApiClient.networkRequestsSent, 1);
      expect(ApiClient.dedupedInFlightHits, 3);

      // Subsequent call hits 30m cache cleanly with zero extra HTTP call
      await StockService.getHistory(symbol: 'EGX:COMI');
      expect(httpCalls, 1);
      expect(ApiClient.cacheHits, 1);
    });

    test('applies cooldown on 404/503/429 without infinite retries', () async {
      var httpCalls = 0;
      ApiClient.testHttpClient = MockClient((request) async {
        httpCalls++;
        if (request.url.path.endsWith('/balance_sheet')) {
          return http.Response(
            jsonEncode(<String, dynamic>{
              'status': false,
              'code': 503,
              'msg': 'No compatible provider adapter',
              'error': <String, dynamic>{'code': 'no_compatible_adapter'},
            }),
            503,
          );
        }
        return http.Response(
          jsonEncode(<String, dynamic>{
            'status': false,
            'code': 429,
            'msg': 'Too many requests',
            'error': <String, dynamic>{'code': 'rate_limited'},
          }),
          429,
          headers: <String, String>{'retry-after': '30'},
        );
      });

      final bsUrl = ApiEndpoints.balanceSheet(symbol: 'COMI');
      await expectLater(ApiClient.get(bsUrl), throwsException);
      expect(httpCalls, 1);

      // Second attempt on another symbol is blocked immediately by endpoint group cooldown
      await expectLater(
        ApiClient.get(ApiEndpoints.balanceSheet(symbol: 'TMGH')),
        throwsException,
      );
      expect(httpCalls, 1);
      expect(ApiClient.cooldownBlockedHits, 1);

      // Trigger 429 rate limit once and confirm host cooldown prevents storming
      final latestUrl = ApiEndpoints.latest(symbol: 'COMI');
      await expectLater(ApiClient.get(latestUrl), throwsException);
      expect(httpCalls, 2);

      await expectLater(
        ApiClient.get(ApiEndpoints.indicators(symbol: 'COMI')),
        throwsException,
      );
      expect(httpCalls, 2);
      expect(ApiClient.cooldownBlockedHits, 2);
    });
  });

  group('EGX-only indices and merged stock calls', () {
    test('EgxSymbol.isEgxIndex filters out foreign indices strictly', () {
      expect(EgxSymbol.isEgxIndex('EGX:EGX30'), isTrue);
      expect(EgxSymbol.isEgxIndex('EGX:EGX70EWI'), isTrue);
      expect(EgxSymbol.isEgxIndex('EGX:EGX100EWI'), isTrue);
      expect(EgxSymbol.isEgxIndex('EGX:EGX30CAPPED'), isTrue);
      expect(EgxSymbol.isEgxIndex('EGX:TAMAYUZ'), isTrue);

      expect(EgxSymbol.isEgxIndex('FTSE:MIB'), isFalse);
      expect(EgxSymbol.isEgxIndex('FTSE:ITMC'), isFalse);
      expect(EgxSymbol.isEgxIndex('EGX:SPX'), isFalse);
      expect(EgxSymbol.isEgxIndex('SPX'), isFalse);
      expect(EgxSymbol.isEgxIndex('TADAWUL:TASI'), isFalse);
      expect(EgxSymbol.isEgxIndex('NASDAQ:NDX'), isFalse);
      expect(
        EgxSymbol.isEgxIndex('EGX:EGX30', exchangeHeader: 'NASDAQ'),
        isFalse,
      );
    });

    test('getMarketIndices ignores foreign payloads and never calls indices_list', () async {
      final requestedPaths = <String>[];
      ApiClient.testHttpClient = MockClient((request) async {
        requestedPaths.add(request.url.path);
        return http.Response(
          jsonEncode(<String, dynamic>{
            'status': true,
            'response': <Map<String, dynamic>>[
              <String, dynamic>{
                'ticker': 'FTSE:MIB',
                'name': 'FTSE MIB Index',
                'active': <String, dynamic>{'c': 33000.0, 'ch': 120.0, 'chp': 0.36},
              },
              <String, dynamic>{
                'ticker': 'SPX',
                'name': 'S&P 500',
                'active': <String, dynamic>{'c': 5900.0, 'ch': 10.0, 'chp': 0.17},
              },
              <String, dynamic>{
                'ticker': 'EGX:EGX30',
                'exchange': 'EGX',
                'name': 'EGX 30',
                'active': <String, dynamic>{'c': 30500.0, 'ch': 250.0, 'chp': 0.82},
              },
            ],
          }),
          200,
        );
      });

      final indices = await StockService.getMarketIndices();
      expect(indices.any((m) => m.ticker.contains('MIB') || m.ticker.contains('SPX')), isFalse);
      expect(indices.first.ticker, 'EGX:EGX30');
      expect(indices.first.value, 30500.0);
      expect(requestedPaths.any((p) => p.contains('indices_list') || p.endsWith('/indices')), isFalse);
      expect(requestedPaths.length, 1);
    });

    test('getStocksList uses 1 advance call (no list call), and profile/marketStatus use 0 extra calls', () async {
      final requestedPaths = <String>[];
      ApiClient.testHttpClient = MockClient((request) async {
        requestedPaths.add(request.url.path);
        return http.Response(
          jsonEncode(<String, dynamic>{
            'status': true,
            'response': <Map<String, dynamic>>[
              <String, dynamic>{
                'ticker': 'EGX:COMI',
                'id': 'EGX:COMI',
                'active': <String, dynamic>{'c': 125.9, 'ch': 1.2, 'chp': 0.96},
                'profile': <String, dynamic>{
                  'name': 'Commercial International Bank',
                  'sector': 'Financials',
                  'isin': 'EGS60121C018',
                  'self_logo': 'https://cdn.example.com/comi.svg',
                },
              },
              <String, dynamic>{
                'ticker': 'EGX:TMGH',
                'id': 'EGX:TMGH',
                'active': <String, dynamic>{'c': 55.4, 'ch': -0.3, 'chp': -0.54},
                'profile': <String, dynamic>{
                  'name': 'Talaat Moustafa Group',
                  'sector': 'Real Estate',
                },
              },
            ],
          }),
          200,
        );
      });

      final stocks = await StockService.getStocksList(perPage: 500, page: 1);
      expect(stocks.length, 2);
      expect(requestedPaths.length, 1);
      expect(requestedPaths.single, endsWith('/advance'));

      // Shared data reuse: getBySymbols, getStockDetail, getCompanyProfile, and getMarketStatus cost 0 calls!
      final favs = await StockService.getBySymbols(<String>['EGX:COMI']);
      expect(favs.single.symbol, 'EGX:COMI');

      final detail = await StockService.getStockDetail('EGX:COMI', seed: stocks.first);
      expect(detail.price, 125.9);

      final profile = await StockService.getCompanyProfile('EGX:COMI', seedStock: detail);
      expect(profile.isin, 'EGS60121C018');
      expect(profile.sector, 'Financials');

      final status = await StockService.getMarketStatus();
      expect(status.timezone, 'Africa/Cairo');

      expect(requestedPaths.length, 1);
      expect(requestedPaths.any((p) => p.contains('get_profile') || p.contains('dividend')), isFalse);
    });
  });

  group('Push notifications and background price alerts', () {
    test('distinguishes background notification-block vs data-only payloads cleanly', () {
      expect(
        PushNotificationService.shouldShowBackgroundLocalNotification(
          hasNotificationBlock: true,
          title: 'تنبيه EGX30',
          body: 'ارتفع المؤشر',
        ),
        isFalse,
      );
      expect(
        PushNotificationService.shouldShowBackgroundLocalNotification(
          hasNotificationBlock: false,
          title: 'تنبيه EGX30',
          body: 'ارتفع المؤشر 1.2%',
        ),
        isTrue,
      );

      final parsed = PushNotificationService.parseRemoteMessage(
        const RemoteMessage(
          messageId: 'msg_101',
          data: <String, dynamic>{
            'title': 'إغلاق السوق',
            'body': 'وصل EGX30 إلى 30500',
            'symbol': 'EGX:EGX30',
            'stock_name': 'EGX30',
            'change_percent': '1.25',
            'display_timeout_seconds': '45',
          },
        ),
      );
      expect(parsed.id, 'msg_101');
      expect(parsed.title, 'إغلاق السوق');
      expect(parsed.displayTimeoutSeconds, 45);
      expect(parsed.isGain, isTrue);
    });

    test('background handler stores incoming alert and price alerts trigger offline check', () async {
      await PushNotificationService.handleBackgroundRemoteMessage(
        const RemoteMessage(
          messageId: 'bg_msg_1',
          notification: RemoteNotification(
            title: 'مؤشر EGX30',
            body: 'اختبار إشعار في الخلفية',
          ),
          data: <String, dynamic>{
            'symbol': 'EGX:EGX30',
            'change_percent': '0.85',
          },
        ),
      );

      await NotificationsScreen.syncUnreadCountFromStorage();
      expect(NotificationsScreen.unreadCountNotifier.value, 1);

      // Deduplicates same messageId
      await PushNotificationService.handleBackgroundRemoteMessage(
        const RemoteMessage(
          messageId: 'bg_msg_1',
          notification: RemoteNotification(
            title: 'مؤشر EGX30',
            body: 'اختبار إشعار في الخلفية',
          ),
        ),
      );
      await NotificationsScreen.syncUnreadCountFromStorage();
      expect(NotificationsScreen.unreadCountNotifier.value, 1);

      // User price alert evaluation triggers & updates stored notification list
      final alert = StockPriceAlert(
        id: 'alert_comi_1',
        symbol: 'EGX:COMI',
        stockName: 'التجاري الدولي',
        targetPrice: 125.0,
        direction: AlertDirection.above,
        createdAt: DateTime.now(),
      );
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(
        'stock_price_alerts_v1',
        <String>[jsonEncode(alert.toJson())],
      );
      await PriceAlertsService.instance.reloadFromStorage();
      await PriceAlertsService.instance.evaluatePricesMap(
        const <String, double>{'EGX:COMI': 126.5},
      );

      expect(PriceAlertsService.instance.alerts.single.isTriggered, isTrue);
      await NotificationsScreen.syncUnreadCountFromStorage();
      expect(NotificationsScreen.unreadCountNotifier.value, 2);
    });

    testWidgets(
        'NotificationsScreen header title renders without truncation or overflow on compact screens',
        (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(340, 760));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(NotificationsScreen.hasSeededKey, true);
      await prefs.setStringList(NotificationsScreen.storageKey, <String>[
        jsonEncode(
          AppNotificationItem(
            id: 'ui_header_test_1',
            symbol: 'EGX:COMI',
            stockName: 'التجاري الدولي',
            title: '🔔 تنبيه وصول السعر المستهدف',
            subtitle:
                'وصل سهم البنك التجاري الدولي إلى 125.90 ج.م (تجاوز السعر المستهدف 124.00 ج.م)',
            changePercent: 2.45,
            hasChangePercent: true,
            isGain: true,
            timestamp: DateTime.now(),
            isRead: false,
          ).toJson(),
        ),
      ]);

      await tester.pumpWidget(
        const MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(
              size: Size(340, 760),
              textScaler: TextScaler.linear(1.25),
            ),
            child: NotificationsScreen(),
          ),
        ),
      );

      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(tester.takeException(), isNull);
      final titleFinder = find.text('الإشعارات');
      expect(titleFinder, findsOneWidget);

      final titleRect = tester.getRect(titleFinder);
      final appBarRect = tester.getRect(find.byType(AppBar));
      expect(titleRect.width, greaterThan(40));
      expect(titleRect.left, greaterThanOrEqualTo(appBarRect.left));
      expect(titleRect.right, lessThanOrEqualTo(appBarRect.right));
      expect(find.text('قراءة الكل'), findsOneWidget);
      expect(find.byTooltip('مسح جميع الإشعارات'), findsOneWidget);

      final itemTitleWidget =
          tester.widget<Text>(find.text('🔔 تنبيه وصول السعر المستهدف'));
      expect(itemTitleWidget.maxLines, greaterThanOrEqualTo(3));
      final itemSubtitleWidget = tester.widget<Text>(
        find.text(
          'وصل سهم البنك التجاري الدولي إلى 125.90 ج.م (تجاوز السعر المستهدف 124.00 ج.م)',
        ),
      );
      expect(itemSubtitleWidget.maxLines, greaterThanOrEqualTo(5));
      expect(find.text('+2.45%'), findsOneWidget);
    });

    test('StockService.expireFreshnessWindows forces immediate re-fetch on manual refresh',
        () async {
      StockService.resetAllCachesForTest();

      var advanceHits = 0;
      ApiClient.testHttpClient = MockClient((request) async {
        if (request.url.path.endsWith('/advance')) {
          advanceHits++;
          return http.Response(
            jsonEncode(<String, dynamic>{
              'status': true,
              'response': <Map<String, dynamic>>[
                <String, dynamic>{
                  'ticker': 'EGX:COMI',
                  'name': 'CIB',
                  'active': <String, dynamic>{
                    'c': 100.0 + advanceHits,
                    'ch': 1.0,
                    'chp': 1.0,
                  },
                },
              ],
            }),
            200,
          );
        }
        return http.Response('{"status":true,"response":[]}', 200);
      });

      final first = await StockService.getStocksList(perPage: 500, page: 1);
      expect(first.single.price, 101.0);
      expect(advanceHits, 1);

      // Even immediately within 2s, expireFreshnessWindows allows real refresh.
      StockService.expireFreshnessWindows();
      final second = await StockService.getStocksList(
        perPage: 500,
        page: 1,
        forceRefresh: true,
      );
      expect(second.single.price, 102.0);
      expect(advanceHits, 2);
    });

    test(
        'BackgroundPriceAlertsWorker uses LiveSocket only and never falls back to REST API',
        () async {
      PriceAlertsService.instance.resetForTest();
      LiveSocketService.instance.resetForTest();
      addTearDown(() {
        LiveSocketService.instance.resetForTest();
        PriceAlertsService.instance.resetForTest();
      });

      final sphtAlert = StockPriceAlert(
        id: 'alert_spht_socket_only',
        symbol: 'EGX:SPHT',
        stockName: 'الشمس بيراميدز',
        targetPrice: 1.39,
        direction: AlertDirection.above,
        createdAt: DateTime.now(),
      );
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(
        'stock_price_alerts_v1',
        <String>[jsonEncode(sphtAlert.toJson())],
      );

      var restHits = 0;
      ApiClient.testHttpClient = MockClient((request) async {
        restHits++;
        return http.Response(
          jsonEncode(<String, dynamic>{
            'status': true,
            'response': <Map<String, dynamic>>[
              <String, dynamic>{
                'ticker': 'EGX:SPHT',
                'exchange': 'EGX',
                'active': <String, dynamic>{'c': 1.42, 'chp': 0},
              },
            ],
          }),
          200,
        );
      });

      // Case 1: LiveSocket returns empty/timeout -> REST must NOT be called and alert must NOT fire.
      LiveSocketService.snapshotFetcherForTest = (_) async => <String, LivePriceUpdate>{};
      final okEmpty = await BackgroundPriceAlertsWorker.runBackgroundCheck();
      expect(okEmpty, isTrue);
      expect(restHits, 0);
      expect(PriceAlertsService.instance.alerts.single.isTriggered, isFalse);

      // Case 2: LiveSocket returns real price 1.38 (below 1.39) -> stays untriggered with 0 REST calls.
      LiveSocketService.snapshotFetcherForTest = (_) async => <String, LivePriceUpdate>{
        'EGX:SPHT': LivePriceUpdate(
          symbol: 'EGX:SPHT',
          price: 1.38,
          changePercent: 20.0,
          receivedAt: DateTime.now(),
        ),
      };
      await BackgroundPriceAlertsWorker.runBackgroundCheck();
      expect(restHits, 0);
      expect(PriceAlertsService.instance.alerts.single.isTriggered, isFalse);

      // Case 3: LiveSocket crosses target (1.40 >= 1.39) -> triggers strictly from LiveSocket, 0 REST calls.
      LiveSocketService.snapshotFetcherForTest = (_) async => <String, LivePriceUpdate>{
        'EGX:SPHT': LivePriceUpdate(
          symbol: 'EGX:SPHT',
          price: 1.40,
          changePercent: 20.0,
          receivedAt: DateTime.now(),
        ),
      };
      await BackgroundPriceAlertsWorker.runBackgroundCheck();
      expect(restHits, 0);
      expect(PriceAlertsService.instance.alerts.single.isTriggered, isTrue);
    });
  });
}
