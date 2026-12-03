import 'package:flutter_test/flutter_test.dart';

import 'package:egyptian_stock_monitor/core/api/api_endpoints.dart';

Map<String, String> _query(String url) => Uri.parse(url).queryParameters;

void main() {
  group('single-symbol endpoints always request EGX data', () {
    test('latest qualifies the symbol and sends exchange/country', () {
      final params = _query(ApiEndpoints.latest(symbol: 'COMI'));
      expect(params['symbol'], 'EGX:COMI');
      expect(params['exchange'], 'EGX');
      expect(params['country'], 'egypt');
    });

    test('latest qualifies comma separated symbols', () {
      final params = _query(
        ApiEndpoints.latest(symbol: 'COMI,EGX:HRHO,egx:ETEL'),
      );
      expect(params['symbol'], 'EGX:COMI,EGX:HRHO,EGX:ETEL');
      expect(params['exchange'], 'EGX');
    });

    test('latest keeps the market query on advance with EGX filter', () {
      final url = ApiEndpoints.latest(perPage: 20, page: 1);
      expect(Uri.parse(url).path, endsWith('/advance'));
      final params = _query(url);
      expect(params['exchange'], 'EGX');
      expect(params['country'], 'egypt');
    });

    test('history and indicators never strip the exchange prefix', () {
      final history = _query(
        ApiEndpoints.history(symbol: 'EGX:ALEX', period: '1d', length: 24),
      );
      expect(history['symbol'], 'EGX:ALEX');
      expect(history['exchange'], 'EGX');
      expect(history['country'], 'egypt');
      expect(history['period'], '1d');
      expect(history['length'], '24');

      final indicators = _query(ApiEndpoints.indicators(symbol: 'ALEX'));
      expect(indicators['symbol'], 'EGX:ALEX');
      expect(indicators['exchange'], 'EGX');
    });

    test('performance, pivot points and profile stay on EGX', () {
      final performance = _query(ApiEndpoints.performance(symbol: 'ALEX'));
      expect(performance['symbol'], 'EGX:ALEX');
      expect(performance['exchange'], 'EGX');

      final pivot = _query(
        ApiEndpoints.pivotPoints(symbol: 'ALEX', period: '1d'),
      );
      expect(pivot['symbol'], 'EGX:ALEX');
      expect(pivot['exchange'], 'EGX');
      expect(pivot['period'], '1d');
    });

    test('index requests keep type=index and the EGX prefix', () {
      final params = _query(
        ApiEndpoints.history(symbol: 'EGX30', isIndex: true),
      );
      expect(params['symbol'], 'EGX:EGX30');
      expect(params['type'], 'index');
      expect(params['exchange'], 'EGX');
    });

    test('indicesLatest enforces EGX exchange and strips foreign symbols', () {
      final url = ApiEndpoints.indicesLatest(
        exchange: 'FTSE',
        symbol: 'EGX:EGX30,FTSE:MIB,SPX,EGX:TAMAYUZ',
      );
      final params = _query(url);
      expect(params['exchange'], 'EGX');
      expect(params['country'], 'egypt');
      expect(params['symbol'], 'EGX:EGX30,EGX:TAMAYUZ');
      expect(url.contains('dividend'), isFalse);
    });

    test('fundamental endpoints are exchange-qualified too', () {
      for (final params in [
        _query(ApiEndpoints.forecast(symbol: 'COMI')),
        _query(ApiEndpoints.statistics(symbol: 'COMI')),
        _query(ApiEndpoints.balanceSheet(symbol: 'COMI')),
        _query(ApiEndpoints.incomeStatements(symbol: 'COMI')),
        _query(ApiEndpoints.cashFlow(symbol: 'COMI')),
      ]) {
        expect(params['symbol'], 'EGX:COMI');
        expect(params['exchange'], 'EGX');
        expect(params['country'], 'egypt');
      }
    });
  });
}
