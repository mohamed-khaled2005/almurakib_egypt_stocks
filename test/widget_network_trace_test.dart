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
import 'package:egyptian_stock_monitor/core/models/stock_model.dart';
import 'package:egyptian_stock_monitor/core/services/favorites_service.dart';
import 'package:egyptian_stock_monitor/core/services/stock_service.dart';
import 'package:egyptian_stock_monitor/core/services/translation_service.dart';
import 'package:egyptian_stock_monitor/providers/app_manager_provider.dart';
import 'package:egyptian_stock_monitor/screens/home_screen.dart';
import 'package:egyptian_stock_monitor/screens/stock_comparison_screen.dart';
import 'package:egyptian_stock_monitor/screens/stock_detail_screen.dart';

class _FakeAuthAppManager extends AppManagerProvider {
  _FakeAuthAppManager() : super();

  @override
  bool get initialized => true;

  @override
  bool get isAuthenticated => true;
}

Map<String, dynamic> _comiEntry() => <String, dynamic>{
      'ticker': 'EGX:COMI',
      'id': 'EGX:COMI',
      'active': <String, dynamic>{
        'c': 125.90,
        'ch': 1.25,
        'chp': 1.00,
        'o': 124.80,
        'h': 126.50,
        'l': 124.20,
        'v': 2500000,
        'pc': 124.65,
      },
      'profile': <String, dynamic>{
        'name': 'Commercial International Bank',
        'sector': 'Financials',
        'isin': 'EGS60121C018',
        'currency': 'EGP',
        'exchange': 'EGX',
        'sub_type': 'common',
      },
    };

Map<String, dynamic> _tmghEntry() => <String, dynamic>{
      'ticker': 'EGX:TMGH',
      'id': 'EGX:TMGH',
      'active': <String, dynamic>{
        'c': 55.40,
        'ch': -0.30,
        'chp': -0.54,
        'o': 55.80,
        'h': 56.00,
        'l': 54.90,
        'v': 1400000,
        'pc': 55.70,
      },
      'profile': <String, dynamic>{
        'name': 'Talaat Moustafa Group',
        'sector': 'Real Estate',
        'isin': 'EGS691S1C011',
        'currency': 'EGP',
        'exchange': 'EGX',
        'sub_type': 'common',
      },
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<String> requestedPaths;
  late List<Uri> requestedUrls;

  setUpAll(() async {
    await initializeDateFormatting('en');
    await initializeDateFormatting('ar');
  });

  setUp(() async {
    requestedPaths = <String>[];
    requestedUrls = <Uri>[];
    SharedPreferences.setMockInitialValues(<String, Object>{
      'favorite_stocks': <String>['EGX:COMI'],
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
          'symbol': 'EGX70',
          'name_en': 'EGX 70 EWI Index',
          'name_ar': 'مؤشر EGX70 متساوي الأوزان',
        },
      ]),
    });

    ApiClient.resetForTest();
    StockService.resetAllCachesForTest();
    TranslationService.clearCache();
    await FavoritesService.overwriteFavorites(<String>['EGX:COMI']);
    await TranslationService.getTranslations();

    ApiClient.testHttpClient = MockClient((request) async {
      final path = request.url.path;
      requestedPaths.add(path);
      requestedUrls.add(request.url);

      if (path.endsWith('/indices_latest')) {
        return http.Response(
          jsonEncode(<String, dynamic>{
            'status': true,
            'response': <Map<String, dynamic>>[
              <String, dynamic>{
                'ticker': 'FTSE:MIB',
                'name': 'FTSE MIB',
                'active': <String, dynamic>{'c': 33000.0, 'ch': 50.0, 'chp': 0.15},
              },
              <String, dynamic>{
                'ticker': 'EGX:EGX30',
                'exchange': 'EGX',
                'active': <String, dynamic>{'c': 30500.0, 'ch': 250.0, 'chp': 0.82},
              },
              <String, dynamic>{
                'ticker': 'EGX:EGX70EWI',
                'exchange': 'EGX',
                'active': <String, dynamic>{'c': 8200.0, 'ch': 40.0, 'chp': 0.49},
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
            'response': <Map<String, dynamic>>[_comiEntry(), _tmghEntry()],
          }),
          200,
        );
      }

      if (path.endsWith('/latest')) {
        return http.Response(
          jsonEncode(<String, dynamic>{
            'status': true,
            'response': <Map<String, dynamic>>[_comiEntry()],
          }),
          200,
        );
      }

      if (path.endsWith('/history')) {
        return http.Response(
          jsonEncode(<String, dynamic>{
            'status': true,
            'response': <String, dynamic>{
              '1795939200': <String, dynamic>{'o': 123.0, 'h': 125.0, 'l': 122.5, 'c': 124.2, 'v': 100000, 't': 1795939200},
              '1796025600': <String, dynamic>{'o': 124.2, 'h': 125.8, 'l': 123.8, 'c': 124.9, 'v': 120000, 't': 1796025600},
              '1796112000': <String, dynamic>{'o': 124.9, 'h': 126.1, 'l': 124.1, 'c': 125.5, 'v': 140000, 't': 1796112000},
              '1796198400': <String, dynamic>{'o': 125.5, 'h': 126.5, 'l': 124.2, 'c': 125.9, 'v': 150000, 't': 1796198400},
            },
          }),
          200,
        );
      }

      if (path.endsWith('/indicators')) {
        return http.Response(
          jsonEncode(<String, dynamic>{
            'status': true,
            'response': <String, dynamic>{
              'EGX:COMI': <String, dynamic>{
                'indicators': <String, dynamic>{'RSI': '61.2', 'MACD': '1.4'},
                'summary': 'Buy',
              },
            },
          }),
          200,
        );
      }

      if (path.endsWith('/forecast')) {
        return http.Response(
          jsonEncode(<String, dynamic>{
            'status': true,
            'response': <String, dynamic>{
              'EGX:COMI': <String, dynamic>{'avg_target': 145.0},
            },
          }),
          200,
        );
      }

      return http.Response(
        jsonEncode(<String, dynamic>{'status': false, 'code': 404, 'msg': 'Not Found'}),
        404,
      );
    });
  });

  tearDown(() {
    ApiClient.testHttpClient = null;
    ApiClient.resetForTest();
    StockService.resetAllCachesForTest();
  });

  testWidgets('HomeScreen makes only 2 requests (indices_latest + advance) and filters foreign indices', (tester) async {
    await tester.pumpWidget(
      ChangeNotifierProvider<AppManagerProvider>.value(
        value: _FakeAuthAppManager(),
        child: const MaterialApp(
          home: Scaffold(body: HomeScreen()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(requestedPaths.where((p) => p.endsWith('/indices_latest')).length, 1);
    expect(requestedPaths.where((p) => p.endsWith('/advance')).length, 1);
    expect(requestedPaths.where((p) => p.endsWith('/list')).length, 0);
    expect(requestedPaths.where((p) => p.endsWith('/indices_list') || p.endsWith('/indices')).length, 0);
    // Favorites resolved from cached allStocks with 0 extra latest?symbol calls
    expect(requestedPaths.where((p) => p.endsWith('/latest')).length, 0);
    expect(find.textContaining('FTSE'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('StockDetailScreen makes 1d + 15m history calls without duplicates, zero dividend/get_profile/profile calls, and lazy-loads tabs', (tester) async {
    final seedStock = StockModel(
      id: 'EGX:COMI',
      symbol: 'EGX:COMI',
      name: 'Commercial International Bank',
      arabicName: 'التجاري الدولي',
      price: 125.90,
      change: 1.25,
      changePercent: 1.00,
      sector: 'Financials',
      isin: 'EGS60121C018',
      type: 'stock',
      subType: 'common',
    );

    await tester.pumpWidget(
      ChangeNotifierProvider<AppManagerProvider>.value(
        value: _FakeAuthAppManager(),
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
          home: StockDetailScreen(stock: seedStock),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Expect distinct non-duplicate 1d (chart) and 15m (24h sparkline) history calls + 1 latest call on entry.
    final historyUrls =
        requestedUrls.where((u) => u.path.endsWith('/history')).toList();
    expect(historyUrls.length, 2);
    expect(
      historyUrls.map((u) => u.queryParameters['period']).toSet(),
      <String>{'1d', '15m'},
    );
    expect(requestedPaths.where((p) => p.endsWith('/latest')).length, 1);
    expect(requestedPaths.where((p) => p.endsWith('/dividend')).length, 0);
    expect(requestedPaths.where((p) => p.endsWith('/get_profile')).length, 0);
    expect(requestedPaths.where((p) => p.endsWith('/profile')).length, 0);
    expect(requestedPaths.where((p) => p.endsWith('/indicators')).length, 0);
    expect(requestedPaths.where((p) => p.endsWith('/pivot_points')).length, 0);
    expect(requestedPaths.where((p) => p.endsWith('/statistics')).length, 0);
    expect(requestedPaths.where((p) => p.endsWith('/balance_sheet')).length, 0);
    expect(find.text('التوزيعات'), findsNothing);

    // Tapping Company Profile tab uses merged latest/profile data (0 extra calls!)
    await tester.tap(find.text('ملف الشركة'));
    await tester.pumpAndSettle();
    expect(requestedPaths.where((p) => p.endsWith('/get_profile')).length, 0);
    expect(requestedPaths.where((p) => p.endsWith('/latest')).length, 1);
    expect(find.text('الاسم الرسمي'), findsOneWidget);
    expect(find.text('EGS60121C018'), findsNWidgets(2));

    // Tapping Technical Indicators triggers indicators lazily once
    await tester.tap(find.text('المؤشرات الفنية'));
    await tester.pumpAndSettle();
    expect(requestedPaths.where((p) => p.endsWith('/indicators')).length, 1);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('StockComparisonScreen has zero dividend calls or labels', (tester) async {
    final stockA = StockModel(
      id: 'EGX:COMI',
      symbol: 'EGX:COMI',
      name: 'CIB',
      arabicName: 'التجاري الدولي',
      price: 125.90,
      change: 1.25,
      changePercent: 1.00,
    );
    final stockB = StockModel(
      id: 'EGX:TMGH',
      symbol: 'EGX:TMGH',
      name: 'TMG',
      arabicName: 'طلعت مصطفى',
      price: 55.40,
      change: -0.30,
      changePercent: -0.54,
    );

    await tester.pumpWidget(
      MaterialApp(
        home: StockComparisonScreen(
          initialStockA: stockA,
          initialStockB: stockB,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(requestedPaths.where((p) => p.endsWith('/dividend')).length, 0);
    expect(find.textContaining('توزيعات الأرباح'), findsNothing);
    expect(find.textContaining('عائد التوزيع'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}
