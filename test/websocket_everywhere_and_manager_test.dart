import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:egyptian_stock_monitor/core/api/api_client.dart';
import 'package:egyptian_stock_monitor/core/api/api_keys.dart';
import 'package:egyptian_stock_monitor/core/models/stock_model.dart';
import 'package:egyptian_stock_monitor/core/services/favorites_service.dart';
import 'package:egyptian_stock_monitor/core/services/live_socket_service.dart';
import 'package:egyptian_stock_monitor/core/services/price_alerts_service.dart';
import 'package:egyptian_stock_monitor/core/services/stock_service.dart';
import 'package:egyptian_stock_monitor/core/services/translation_service.dart';
import 'package:egyptian_stock_monitor/models/remote_ui_config_model.dart';
import 'package:egyptian_stock_monitor/providers/app_manager_provider.dart';
import 'package:egyptian_stock_monitor/screens/all_stocks_screen.dart';
import 'package:egyptian_stock_monitor/screens/company_profile_screen.dart';
import 'package:egyptian_stock_monitor/screens/favorites_screen.dart';
import 'package:egyptian_stock_monitor/screens/home_screen.dart';
import 'package:egyptian_stock_monitor/screens/market_indices_screen.dart';
import 'package:egyptian_stock_monitor/screens/market_today_screen.dart';
import 'package:egyptian_stock_monitor/screens/stock_comparison_screen.dart';
import 'package:egyptian_stock_monitor/screens/stock_pivot_points_screen.dart';
import 'package:egyptian_stock_monitor/services/push_notification_service.dart';
import 'package:egyptian_stock_monitor/widgets/ad_banner_card.dart';
import 'package:firebase_messaging/firebase_messaging.dart';

class _FakeAuthManager extends AppManagerProvider {
  _FakeAuthManager() : super();

  @override
  bool get initialized => true;

  @override
  bool get isAuthenticated => true;
}

Map<String, dynamic> _stockJson(
  String ticker,
  String name,
  double price,
  double change,
  double changePercent,
) {
  return <String, dynamic>{
    'ticker': ticker,
    'id': ticker,
    'active': <String, dynamic>{
      'c': price,
      'ch': change,
      'chp': changePercent,
      'o': price - 0.5,
      'h': price + 1.0,
      'l': price - 1.0,
      'v': 1500000,
      'pc': price - change,
    },
    'profile': <String, dynamic>{
      'name': name,
      'sector': 'Financials',
      'isin': 'EGS00000001',
      'currency': 'EGP',
      'exchange': 'EGX',
      'sub_type': 'common',
    },
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<Uri> recordedRequests;

  setUpAll(() async {
    await initializeDateFormatting('en');
    await initializeDateFormatting('ar');
  });

  setUp(() async {
    recordedRequests = <Uri>[];
    SharedPreferences.setMockInitialValues(<String, Object>{
      'favorite_stocks': <String>['EGX:COMI'],
      'manager_cached_stock_translations': jsonEncode(<String, dynamic>{
        'EGX:COMI': <String, String>{'ar': 'التجاري الدولي', 'en': 'CIB'},
        'EGX:TMGH': <String, String>{'ar': 'طلعت مصطفى', 'en': 'TMG'},
        'EGX:ABUK': <String, String>{'ar': 'أبو قير للأسمدة', 'en': 'Abu Qir'},
      }),
      'manager_allowed_symbols': <String>[
        'EGX:COMI',
        'COMI',
        'EGX:TMGH',
        'TMGH',
        'EGX:ABUK',
        'ABUK',
      ],
      'manager_managed_indices_json': jsonEncode(<Map<String, dynamic>>[
        <String, dynamic>{
          'symbol': 'EGX30',
          'name_en': 'EGX 30 Index',
          'name_ar': 'مؤشر البورصة المصرية الرئيسي EGX30',
        },
      ]),
    });

    ApiClient.resetForTest();
    StockService.resetAllCachesForTest();
    LiveSocketService.instance.resetForTest();
    TranslationService.clearCache();
    await FavoritesService.overwriteFavorites(<String>['EGX:COMI']);
    await TranslationService.getTranslations();

    ApiClient.testHttpClient = MockClient((request) async {
      recordedRequests.add(request.url);
      final path = request.url.path;

      if (path.endsWith('/indices_latest')) {
        return http.Response(
          jsonEncode(<String, dynamic>{
            'status': true,
            'response': <Map<String, dynamic>>[
              <String, dynamic>{
                'ticker': 'EGX:EGX30',
                'exchange': 'EGX',
                'active': <String, dynamic>{'c': 30500.0, 'ch': 250.0, 'chp': 0.82},
              },
            ],
          }),
          200,
        );
      }

      if (path.endsWith('/advance')) {
        return http.Response(
          jsonEncode(<String, dynamic>{
            'status': true,
            'response': <Map<String, dynamic>>[
              _stockJson('EGX:COMI', 'CIB', 100.0, 2.0, 2.04),
              _stockJson('EGX:TMGH', 'TMG', 50.0, -1.0, -1.96),
            ],
          }),
          200,
        );
      }

      if (path.endsWith('/latest')) {
        final symbolParam = request.url.queryParameters['symbol'] ?? '';
        final rows = <Map<String, dynamic>>[];
        if (symbolParam.contains('ABUK')) {
          rows.add(_stockJson('EGX:ABUK', 'Abu Qir', 75.0, 1.5, 2.04));
        }
        if (symbolParam.contains('COMI') || rows.isEmpty) {
          rows.add(_stockJson('EGX:COMI', 'CIB', 100.0, 2.0, 2.04));
        }
        return http.Response(
          jsonEncode(<String, dynamic>{
            'status': true,
            'response': rows,
          }),
          200,
        );
      }

      if (path.endsWith('/indicators')) {
        return http.Response(
          jsonEncode(<String, dynamic>{
            'status': true,
            'response': <String, dynamic>{
              'EGX:COMI': <String, dynamic>{'indicators': <String, dynamic>{}},
            },
          }),
          200,
        );
      }

      if (path.endsWith('/forecast')) {
        return http.Response(
          jsonEncode(<String, dynamic>{
            'status': true,
            'response': <String, dynamic>{'EGX:COMI': <String, dynamic>{}},
          }),
          200,
        );
      }

      return http.Response(
        jsonEncode(<String, dynamic>{'status': false, 'code': 404}),
        404,
      );
    });
  });

  tearDown(() {
    ApiClient.testHttpClient = null;
    ApiClient.resetForTest();
    StockService.resetAllCachesForTest();
    LiveSocketService.instance.resetForTest();
    ApiKeys.setLiveSocketKey(ApiKeys.defaultLiveSocketKey);
  });

  group('StockModel & LiveSocketService unit rules', () {
    test('applyLiveUpdate ignores <=0 prices, non-common assets, and derives missing change/percent', () {
      final base = StockModel(
        id: 'EGX:COMI',
        symbol: 'EGX:COMI',
        name: 'CIB',
        price: 100.0,
        change: 2.0,
        changePercent: 2.04,
        previousClose: 98.0,
      );

      final zeroIgnored = base.applyLiveUpdate(
        LivePriceUpdate(
          symbol: 'EGX:COMI',
          price: 0,
          receivedAt: DateTime.now(),
        ),
      );
      expect(zeroIgnored.price, 100.0);

      final derived = base.applyLiveUpdate(
        LivePriceUpdate(
          symbol: 'COMI',
          price: 107.8,
          receivedAt: DateTime.now(),
        ),
      );
      expect(derived.price, 107.8);
      expect(derived.change, closeTo(9.8, 0.001));
      expect(derived.changePercent, closeTo(10.0, 0.001));

      final fund = StockModel(
        id: 'EGX:FUND1',
        symbol: 'EGX:FUND1',
        name: 'Egypt Fund',
        price: 10.0,
        change: 0.0,
        changePercent: 0.0,
        type: 'fund',
        subType: 'reit',
      );
      final untouchedFund = fund.applyLiveUpdate(
        LivePriceUpdate(
          symbol: 'EGX:FUND1',
          price: 99.0,
          receivedAt: DateTime.now(),
        ),
      );
      expect(untouchedFund.price, 10.0);
    });

    test('LiveSocketService filters non-EGX updates and updates key dynamically', () {
      LiveSocketService.instance.emitUpdateForTest(
        LivePriceUpdate(
          symbol: 'BVB:COMI',
          price: 999.0,
          receivedAt: DateTime.now(),
        ),
      );
      expect(LiveSocketService.instance.getLatestPrice('EGX:COMI'), isNull);

      LiveSocketService.instance.emitUpdateForTest(
        LivePriceUpdate(
          symbol: 'EGX:COMI',
          price: 111.50,
          change: 3.5,
          changePercent: 3.24,
          receivedAt: DateTime.now(),
        ),
      );
      expect(LiveSocketService.instance.getLatestPrice('COMI')?.price, 111.50);

      LiveSocketService.instance.reconnectWithUpdatedKey('amk_new_test_key');
      expect(ApiKeys.liveSocketKey, 'amk_new_test_key');
    });

    test('StockService central cache merges socket updates and batches only missing symbols', () async {
      final list = await StockService.getStocksList();
      expect(list.length, 2);
      expect(recordedRequests.where((u) => u.path.endsWith('/advance')).length, 1);

      LiveSocketService.instance.setAuthenticatedForTest(true);
      LiveSocketService.instance.emitUpdateForTest(
        LivePriceUpdate(
          symbol: 'EGX:COMI',
          price: 112.25,
          change: 14.25,
          changePercent: 14.54,
          receivedAt: DateTime.now(),
        ),
      );

      // Cached getters & getBySymbols reflect socket update immediately with 0 REST calls
      final resolved = StockService.resolveCachedSymbols(<String>['EGX:COMI']);
      expect(resolved.single.price, 112.25);

      final favs = await StockService.getBySymbols(<String>['EGX:COMI', 'EGX:TMGH']);
      expect(favs.first.price, 112.25);
      expect(recordedRequests.where((u) => u.path.endsWith('/latest')).length, 0);

      // Detail uses live-updated cache when socket is authenticated (0 /latest calls)
      final detail = await StockService.getStockDetail('EGX:COMI');
      expect(detail.price, 112.25);
      expect(recordedRequests.where((u) => u.path.endsWith('/latest')).length, 0);

      // Partial cache miss requests ONLY the missing symbol (EGX:ABUK)
      final partial = await StockService.getBySymbols(<String>['EGX:COMI', 'EGX:ABUK']);
      expect(partial.length, 2);
      expect(partial.first.price, 112.25);
      expect(partial.last.price, 75.0);
      final latestReqs = recordedRequests.where((u) => u.path.endsWith('/latest')).toList();
      expect(latestReqs.length, 1);
      expect(latestReqs.single.queryParameters['symbol'], 'EGX:ABUK');
    });

    test('RemoteUiConfigModel parses both live_socket_key and livesocket_key', () {
      final fromManager = RemoteUiConfigModel.fromJson(<String, dynamic>{
        'live_socket_key': 'key_from_manager',
      });
      expect(fromManager.liveSocketKey, 'key_from_manager');

      final legacy = RemoteUiConfigModel.fromJson(<String, dynamic>{
        'livesocket_key': 'legacy_key',
      });
      expect(legacy.liveSocketKey, 'legacy_key');
    });

    test('PriceAlertsService syncs alerts to server and deduplicates background/closed FCM triggers', () async {
      PriceAlertsService.instance.resetForTest();

      final syncedPayloads = <List<Map<String, dynamic>>>[];
      PriceAlertsService.bindRemoteSyncHandler((payload) async {
        syncedPayloads.add(payload);
        return payload;
      });

      await PriceAlertsService.instance.init();
      await PriceAlertsService.instance.addAlert(
        symbol: 'COMI',
        stockName: 'التجاري الدولي',
        targetPrice: 120.0,
        direction: AlertDirection.above,
      );

      expect(syncedPayloads.isNotEmpty, isTrue);
      final latestSynced = syncedPayloads.last;
      expect(latestSynced.single['symbol'], 'EGX:COMI');
      expect(latestSynced.single['target_price'], 120.0);
      expect(latestSynced.single['direction'], 'above');
      expect(latestSynced.single['is_triggered'], false);

      final createdId = latestSynced.single['client_alert_id'] as String;

      // Simulate FCM price-alert notification arriving while app was closed/in background.
      await PushNotificationService.handleBackgroundRemoteMessage(
        RemoteMessage(
          messageId: 'fcm_price_alert_1',
          notification: const RemoteNotification(
            title: '🔔 تنبيه وصول السعر (التجاري الدولي)',
            body: 'وصل سهم التجاري الدولي إلى 122.00 ج.م',
          ),
          data: <String, dynamic>{
            'kind': 'price_alert',
            'alert_id': createdId,
            'symbol': 'EGX:COMI',
            'stock_name': 'التجاري الدولي',
          },
        ),
      );

      final updatedAlert =
          PriceAlertsService.instance.alerts.firstWhere((a) => a.id == createdId);
      expect(updatedAlert.isTriggered, isTrue);

      // Runtime ApiKeys overrides persist for background WorkManager isolates.
      ApiKeys.setAlmurakibToken('persisted_mgr_token');
      ApiKeys.setAlmurakibBaseUrl('https://data.almurakib.com');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('runtime_almurakib_token_v1', 'persisted_mgr_token_2');
      await ApiKeys.restorePersistedOverrides();
      expect(ApiKeys.almurakibToken, 'persisted_mgr_token_2');
      expect(ApiKeys.almurakibBaseUrl, 'https://data.almurakib.com/api/v1/smart/stock');

      PriceAlertsService.instance.resetForTest();
      ApiKeys.setAlmurakibToken(ApiKeys.defaultAlmurakibToken);
      ApiKeys.setAlmurakibBaseUrl(ApiKeys.defaultAlmurakibBaseUrl);
    });

    test('PriceAlertsService restores server alerts after local wipe and tracks deletes', () async {
      PriceAlertsService.instance.resetForTest();
      SharedPreferences.setMockInitialValues(<String, Object>{});

      final syncedDeletedBatches = <List<String>>[];
      final serverStore = <Map<String, dynamic>>[
        <String, dynamic>{
          'client_alert_id': 'alt_srv_99',
          'symbol': 'EGX:COMI',
          'stock_name': 'التجاري الدولي',
          'target_price': 140.0,
          'direction': 'above',
          'is_active': true,
          'is_triggered': false,
        },
      ];

      PriceAlertsService.bindRemotePullHandler(() async => serverStore);
      PriceAlertsService.bindRemoteSyncWithDeletesHandler((payload, deletedIds) async {
        syncedDeletedBatches.add(deletedIds);
        serverStore.removeWhere((row) => deletedIds.contains(row['client_alert_id']));
        return serverStore;
      });

      await PriceAlertsService.instance.init();

      expect(PriceAlertsService.instance.alerts.length, 1);
      expect(PriceAlertsService.instance.alerts.single.id, 'alt_srv_99');
      expect(PriceAlertsService.instance.alerts.single.targetPrice, 140.0);

      await PriceAlertsService.instance.removeAlert('alt_srv_99');
      expect(syncedDeletedBatches.last, contains('alt_srv_99'));
      expect(PriceAlertsService.instance.alerts, isEmpty);

      PriceAlertsService.instance.resetForTest();
    });

    test('StockService.getBySymbols resolves directly from LiveSocket with 0 REST calls on cold cache', () async {
      // Clear pre-seeded stocks cache cleanly
      StockService.resetAllCachesForTest();
      LiveSocketService.instance.setAuthenticatedForTest(true);
      LiveSocketService.instance.emitUpdateForTest(
        LivePriceUpdate(
          symbol: 'EGX:COMI',
          price: 135.75,
          change: 3.25,
          changePercent: 2.45,
          receivedAt: DateTime.now(),
        ),
      );

      final result = await StockService.getBySymbols(<String>['EGX:COMI']);
      expect(result.length, 1);
      expect(result.single.price, 135.75);
      expect(result.single.displayName, 'التجاري الدولي');
      expect(recordedRequests, isEmpty);
    });

    test('TranslationService deduplicates duplicate Manager index entries keeping Arabic name', () async {
      await TranslationService.applyManagerTranslations(
        <String, dynamic>{},
        managedIndices: <Map<String, dynamic>>[
          <String, dynamic>{
            'symbol': 'EGX30',
            'name_en': 'EGX 30 Index',
            'name_ar': 'مؤشر البورصة المصرية الرئيسي EGX30',
          },
          <String, dynamic>{
            'symbol': 'EGX:EGX30',
            'name_en': 'EGX:EGX30',
            'name_ar': null,
          },
        ],
      );

      expect(TranslationService.managedIndices.length, 1);
      expect(
        TranslationService.managedIndices.single.preferredName,
        'مؤشر البورصة المصرية الرئيسي EGX30',
      );
    });

    testWidgets('AdBannerCard hides completely with zero dummy fallback ad when activeAd is null', (tester) async {
      await tester.pumpWidget(
        ChangeNotifierProvider<AppManagerProvider>.value(
          value: _FakeAuthManager(),
          child: const MaterialApp(
            home: Scaffold(
              body: AdBannerCard(
                padding: EdgeInsets.all(16),
              ),
            ),
          ),
        ),
      );

      expect(find.textContaining('الأمل'), findsNothing);
      expect(find.textContaining('ابدأ التداول'), findsNothing);
      expect(find.textContaining('افتح حساب'), findsNothing);
      expect(tester.getSize(find.byType(AdBannerCard)), Size.zero);
    });
  });

  group('All screens update live via WebSocket without per-symbol REST polling', () {
    Widget wrapApp(Widget child) {
      return ChangeNotifierProvider<AppManagerProvider>.value(
        value: _FakeAuthManager(),
        child: MaterialApp(
          locale: const Locale('ar', 'EG'),
          supportedLocales: const <Locale>[
            Locale('ar', 'EG'),
            Locale('en', 'US'),
          ],
          localizationsDelegates: const <LocalizationsDelegate<dynamic>>[
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          home: Scaffold(body: child),
        ),
      );
    }

    testWidgets('FavoritesScreen uses batched cache and updates live on socket ticks', (tester) async {
      await tester.pumpWidget(wrapApp(const FavoritesScreen()));
      await tester.pumpAndSettle();

      // Single /advance load, zero per-symbol /latest calls, zero duplicate suggested call
      expect(recordedRequests.where((u) => u.path.endsWith('/advance')).length, 1);
      expect(recordedRequests.where((u) => u.path.endsWith('/latest')).length, 0);
      expect(find.textContaining('100.00'), findsOneWidget);

      LiveSocketService.instance.emitUpdateForTest(
        LivePriceUpdate(
          symbol: 'EGX:COMI',
          price: 118.45,
          change: 20.45,
          changePercent: 20.87,
          receivedAt: DateTime.now(),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.textContaining('118.45'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('MarketTodayScreen updates prices live on socket ticks', (tester) async {
      await tester.pumpWidget(wrapApp(const MarketTodayScreen()));
      await tester.pumpAndSettle();

      expect(find.textContaining('100.00'), findsOneWidget);

      LiveSocketService.instance.emitUpdateForTest(
        LivePriceUpdate(
          symbol: 'EGX:COMI',
          price: 119.80,
          change: 21.80,
          changePercent: 22.24,
          receivedAt: DateTime.now(),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.textContaining('119.80'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('StockComparisonScreen updates stock A and B live on socket ticks', (tester) async {
      final stockA = StockModel(
        id: 'EGX:COMI',
        symbol: 'EGX:COMI',
        name: 'CIB',
        arabicName: 'التجاري الدولي',
        price: 100.0,
        change: 2.0,
        changePercent: 2.04,
      );
      final stockB = StockModel(
        id: 'EGX:TMGH',
        symbol: 'EGX:TMGH',
        name: 'TMG',
        arabicName: 'طلعت مصطفى',
        price: 50.0,
        change: -1.0,
        changePercent: -1.96,
      );

      await tester.pumpWidget(
        wrapApp(
          StockComparisonScreen(
            initialStockA: stockA,
            initialStockB: stockB,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('100.00'), findsWidgets);

      LiveSocketService.instance.emitUpdateForTest(
        LivePriceUpdate(
          symbol: 'EGX:COMI',
          price: 121.35,
          change: 23.35,
          changePercent: 23.83,
          receivedAt: DateTime.now(),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.textContaining('121.35'), findsWidgets);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('CompanyProfileScreen updates market snapshot live on socket ticks', (tester) async {
      final initialComi = StockModel(
        id: 'EGX:COMI',
        symbol: 'EGX:COMI',
        name: 'CIB',
        arabicName: 'التجاري الدولي',
        price: 100.0,
        change: 2.0,
        changePercent: 2.04,
      );

      await tester.pumpWidget(wrapApp(CompanyProfileScreen(initialStock: initialComi)));
      await tester.pumpAndSettle();

      expect(find.text('100.00'), findsOneWidget);

      LiveSocketService.instance.emitUpdateForTest(
        LivePriceUpdate(
          symbol: 'EGX:COMI',
          price: 123.60,
          change: 25.60,
          changePercent: 26.12,
          receivedAt: DateTime.now(),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.text('123.60'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('HomeScreen and MarketIndicesScreen update prices live on socket ticks', (tester) async {
      await tester.pumpWidget(wrapApp(const HomeScreen()));
      await tester.pumpAndSettle();

      expect(find.textContaining('100.00'), findsWidgets);

      LiveSocketService.instance.emitUpdateForTest(
        LivePriceUpdate(
          symbol: 'EGX:COMI',
          price: 127.90,
          change: 29.90,
          changePercent: 30.51,
          receivedAt: DateTime.now(),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.textContaining('127.90'), findsWidgets);

      await tester.pumpWidget(wrapApp(const MarketIndicesScreen()));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).first, 'COMI');
      await tester.pump();
      expect(find.textContaining('127.90'), findsOneWidget);

      LiveSocketService.instance.emitUpdateForTest(
        LivePriceUpdate(
          symbol: 'EGX:COMI',
          price: 129.40,
          change: 31.40,
          changePercent: 32.04,
          receivedAt: DateTime.now(),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('129.40'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('AllStocksScreen and StockPivotPointsScreen update prices live on socket ticks', (tester) async {
      await tester.pumpWidget(wrapApp(const AllStocksScreen()));
      await tester.pumpAndSettle();

      expect(find.textContaining('100.00'), findsOneWidget);

      LiveSocketService.instance.emitUpdateForTest(
        LivePriceUpdate(
          symbol: 'EGX:COMI',
          price: 131.50,
          change: 33.50,
          changePercent: 34.18,
          receivedAt: DateTime.now(),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('131.50'), findsOneWidget);

      await tester.pumpWidget(
        wrapApp(
          StockPivotPointsScreen(
            initialStock: StockModel(
              id: 'EGX:COMI',
              symbol: 'EGX:COMI',
              name: 'CIB',
              arabicName: 'التجاري الدولي',
              price: 131.50,
              change: 33.50,
              changePercent: 34.18,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('131.50'), findsWidgets);

      LiveSocketService.instance.emitUpdateForTest(
        LivePriceUpdate(
          symbol: 'EGX:COMI',
          price: 133.20,
          change: 35.20,
          changePercent: 35.92,
          receivedAt: DateTime.now(),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('133.20'), findsWidgets);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  });
}
