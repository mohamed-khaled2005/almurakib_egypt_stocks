import 'package:flutter_test/flutter_test.dart';

import 'package:egyptian_stock_monitor/core/models/company_profile_model.dart';
import 'package:egyptian_stock_monitor/core/models/financial_data_model.dart';
import 'package:egyptian_stock_monitor/core/models/stock_indicator_model.dart';
import 'package:egyptian_stock_monitor/core/models/stock_performance_model.dart';
import 'package:egyptian_stock_monitor/core/models/stock_pivot_points_model.dart';

void main() {
  group('models ignore foreign listings when an EGX row exists', () {
    test('StockIndicatorModel parses the EGX row, not the first row', () {
      final model = StockIndicatorModel.fromJson(
        {
          'response': [
            {
              'ticker': 'OSL:AUTO',
              'signal': {'summary': 'Foreign'},
              'oscillators': {
                'rsi': {'v': 1, 's': 'Strong Sell'},
              },
            },
            {
              'ticker': 'EGX:COMI',
              'signal': {'summary': 'Sell'},
              'oscillators': {
                'rsi': {'v': 47.9157, 's': 'Neutral'},
              },
            },
          ],
        },
        symbol: 'COMI',
      );

      expect(model.overallSummary, 'Sell');
      expect(model.rsi?.value, closeTo(47.9157, 0.0001));
    });

    test('StockPerformanceModel parses the EGX row', () {
      final model = StockPerformanceModel.fromJson(
        {
          'response': [
            {
              'ticker': 'BVB:COMI',
              'perf': {'perf_1w': 99},
            },
            {
              'ticker': 'EGX:COMI',
              'perf': {'perf_1w': -0.474308},
            },
          ],
        },
        symbol: 'COMI',
      );

      expect(model.ticker, 'EGX:COMI');
      expect(model.getNum('perf_1w'), closeTo(-0.474308, 0.000001));
    });

    test('StockPivotPointsModel parses the EGX row', () {
      final model = StockPivotPointsModel.fromJson(
        {
          'response': [
            {
              'ticker': 'OSL:AUTO',
              'pivots': {
                'classic': {'P': 999},
              },
            },
            {
              'ticker': 'EGX:COMI',
              'pivots': {
                'classic': {'P': 125.5},
              },
            },
          ],
        },
        symbol: 'COMI',
      );

      expect(model.ticker, 'EGX:COMI');
      expect(model.classic.pivot, 125.5);
    });

    test('CompanyProfileModel parses the EGX row', () {
      final model = CompanyProfileModel.fromJson(
        {
          'response': [
            {
              'ticker': 'BVB:COMI',
              'profile': {'name': 'Foreign COMI', 'exchange': 'BVB'},
            },
            {
              'ticker': 'EGX:COMI',
              'profile': {
                'name': 'Commercial International Bank',
                'exchange': 'EGX',
              },
            },
          ],
        },
        symbol: 'COMI',
      );

      expect(model.exchange, 'EGX');
      expect(model.name, 'Commercial International Bank');
    });

    test('FinancialsData parses the EGX keyed response', () {
      final metrics = FinancialsData.parseMetricsFromResponse(
        {
          'BVB:COMI': {
            'statistics': {
              'fy': {
                'pe': {'id': 'pe', 'name': 'P/E', 'current': 99},
              },
            },
          },
          'EGX:COMI': {
            'statistics': {
              'fy': {
                'pe': {'id': 'pe', 'name': 'P/E', 'current': 8.5},
              },
            },
          },
        },
        subSection: 'statistics',
        symbol: 'COMI',
      );

      expect(metrics, hasLength(1));
      expect(metrics.first.current, 8.5);
    });
  });
}
