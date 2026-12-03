import 'package:flutter_test/flutter_test.dart';

import 'package:egyptian_stock_monitor/core/utils/egx_symbol.dart';

void main() {
  group('EgxSymbol.qualify', () {
    test('adds the EGX prefix to a bare ticker', () {
      expect(EgxSymbol.qualify('COMI'), 'EGX:COMI');
      expect(EgxSymbol.qualify(' comi '), 'EGX:COMI');
    });

    test('normalises an already qualified ticker to EGX', () {
      expect(EgxSymbol.qualify('EGX:COMI'), 'EGX:COMI');
      expect(EgxSymbol.qualify('egx:comi'), 'EGX:COMI');
      expect(EgxSymbol.qualify('BVB:COMI'), 'EGX:COMI');
    });

    test('keeps an index ticker usable', () {
      expect(EgxSymbol.qualify('EGX30'), 'EGX:EGX30');
      expect(EgxSymbol.qualify('EGX:EGX30'), 'EGX:EGX30');
    });

    test('qualifies comma separated lists', () {
      expect(
        EgxSymbol.qualifyList('COMI, EGX:HRHO,egx:ETEL'),
        'EGX:COMI,EGX:HRHO,EGX:ETEL',
      );
      expect(EgxSymbol.qualifyList(' , '), '');
    });
  });

  group('EgxSymbol helpers', () {
    test('stripExchange removes any prefix', () {
      expect(EgxSymbol.stripExchange('EGX:COMI'), 'COMI');
      expect(EgxSymbol.stripExchange('BVB:COMI'), 'COMI');
      expect(EgxSymbol.stripExchange('COMI'), 'COMI');
    });

    test('isEgx and matches only accept the Egyptian listing', () {
      expect(EgxSymbol.isEgx('EGX:COMI'), isTrue);
      expect(EgxSymbol.isEgx('BVB:COMI'), isFalse);
      expect(EgxSymbol.isEgx('COMI'), isFalse);

      expect(EgxSymbol.matches('EGX:COMI', 'COMI'), isTrue);
      expect(EgxSymbol.matches('EGX:COMI', 'EGX:COMI'), isTrue);
      expect(EgxSymbol.matches('BVB:COMI', 'COMI'), isFalse);
    });
  });

  group('EgxSymbol.pickPreferred', () {
    test('never prefers a foreign listing that appears first', () {
      final selected = EgxSymbol.pickPreferred(
        [
          {'ticker': 'OMXHEX:ALEX', 'price': 12.25},
          {'ticker': 'TSXV:ALEX', 'price': 0.225},
          {'ticker': 'EGX:ALEX', 'price': 20.5},
        ],
        symbol: 'ALEX',
      );
      expect(selected?['ticker'], 'EGX:ALEX');
    });

    test('matches the requested symbol among several EGX rows', () {
      final selected = EgxSymbol.pickPreferred(
        [
          {'ticker': 'EGX:COMI', 'name': 'COMI'},
          {'ticker': 'EGX:HRHO', 'name': 'HRHO'},
        ],
        symbol: 'HRHO',
      );
      expect(selected?['name'], 'HRHO');
    });

    test('returns null when only foreign listings exist', () {
      final selected = EgxSymbol.pickPreferred(
        [
          {'ticker': 'OSL:AUTO'},
          {'ticker': 'LSE:AUTO'},
        ],
        symbol: 'AUTO',
      );
      expect(selected, isNull);
    });
  });

  group('EgxSymbol.pickPreferredEntry', () {
    test('selects the EGX entry from a keyed response', () {
      final selected = EgxSymbol.pickPreferredEntry(
        {
          'BVB:COMI': {'ticker': 'BVB:COMI', 'value': 0.0136},
          'EGX:COMI': {'ticker': 'EGX:COMI', 'value': 125.9},
        },
        symbol: 'COMI',
      );
      expect(selected?['value'], 125.9);
    });
  });
}
