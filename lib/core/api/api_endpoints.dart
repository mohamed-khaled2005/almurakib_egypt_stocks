import 'api_keys.dart';
import '../utils/egx_symbol.dart';

class ApiEndpoints {
  /// Parameters shared by every single-symbol endpoint.
  ///
  /// The gateway aggregates the same short code across exchanges unless the
  /// symbol is exchange-qualified or `exchange` is supplied. We always send
  /// both so Egypt-only requests can never resolve to a foreign listing.
  static Map<String, String> _symbolParams(
    String symbol, {
    bool isIndex = false,
  }) {
    return <String, String>{
      'symbol': EgxSymbol.qualify(symbol),
      'exchange': ApiKeys.egyptExchange,
      'country': ApiKeys.defaultCountry,
      if (isIndex) 'type': 'index',
    };
  }

  static String _build(String endpointKey, Map<String, String> params) {
    final endpoint = ApiKeys.resolveEndpoint(endpointKey);
    final baseUrl = ApiKeys.almurakibBaseUrl.trim();
    final token = ApiKeys.almurakibToken.trim();

    final qp = <String, String>{
      if (token.isNotEmpty) 'api_key': token,
      if (baseUrl.contains('.php')) 'endpoint': endpoint,
      ...params,
    };

    if (baseUrl.contains('.php')) {
      return Uri.parse(baseUrl).replace(queryParameters: qp).toString();
    }

    // Modern Smart API gateway format e.g. https://data.almurakib.com/api/v1/smart/stock/{endpoint}
    final cleanBase = baseUrl.endsWith('/')
        ? baseUrl.substring(0, baseUrl.length - 1)
        : baseUrl;
    final path = endpoint.startsWith('/') ? endpoint : '/$endpoint';
    return Uri.parse('$cleanBase$path').replace(queryParameters: qp).toString();
  }

  /// ✅ Indices Latest - Strictly filtered by exchange=EGX & country=egypt
  static String indicesLatest({
    String? exchange,
    String? symbol,
    String? symbols,
  }) {
    final params = <String, String>{
      'exchange': ApiKeys.egyptExchange,
      'country': ApiKeys.defaultCountry,
    };

    final rawSym = (symbol != null && symbol.trim().isNotEmpty)
        ? symbol.trim()
        : (symbols != null ? symbols.trim() : '');
    if (rawSym.isNotEmpty) {
      final egxOnly = rawSym
          .split(',')
          .map((s) => s.trim())
          .where((s) => EgxSymbol.isEgxIndex(s))
          .map(EgxSymbol.qualify)
          .where((s) => s.isNotEmpty)
          .toList();
      if (egxOnly.isNotEmpty) {
        params['symbol'] = egxOnly.join(',');
      }
    }

    return _build('indices_latest', params);
  }

  /// ✅ Stocks & REITs Latest / Advance
  /// In Smart API:
  /// - When symbol is passed: uses `/latest` for specific quotes.
  /// - When symbol is absent: uses `/advance` with `merge=latest,profile` for market sorting/listing.
  static String latest({
    String? symbol,
    String? country,
    String? exchange,
    String? sector,
    String? sortBy,
    int? page,
    int? perPage,
    bool getProfile = true,
    String type = 'stock',
    String? subType,
  }) {
    final safeExchange = (exchange != null && exchange.trim().isNotEmpty)
        ? exchange.trim()
        : ApiKeys.egyptExchange;

    final safeCountry = (country == null || country.trim().isEmpty)
        ? ApiKeys.defaultCountry
        : country.trim();

    // Specific symbol(s) quote
    if (symbol != null && symbol.trim().isNotEmpty) {
      final params = <String, String>{
        'symbol': EgxSymbol.qualifyList(symbol),
        'exchange': safeExchange,
        'country': safeCountry,
        'period': '1d',
        if (getProfile) 'get_profile': '1',
      };
      return _build('latest', params);
    }

    // Market query (Advance): all stocks, gainers, losers, REITs
    final params = <String, String>{
      'exchange': safeExchange,
      'country': safeCountry,
      'merge': 'latest,profile',
    };

    if (type == 'fund' || subType == 'reit' || subType == 'etf') {
      params['type'] = 'fund';
    }
    if (subType != null && subType.trim().isNotEmpty) {
      params['sub_type'] = subType.trim();
    }

    if (sortBy != null && sortBy.trim().isNotEmpty) {
      final s = sortBy.trim();
      if (s == 'chp_desc') {
        params['sort_by'] = 'active.chp_desc';
      } else if (s == 'chp_asc') {
        params['sort_by'] = 'active.chp_asc';
      } else if (s.contains('.')) {
        params['sort_by'] = s;
      } else {
        params['sort_by'] = 'active.$s';
      }
    }

    if (sector != null && sector.isNotEmpty) params['sector'] = sector;
    if (page != null) params['page'] = page.toString();
    if (perPage != null) params['per_page'] = perPage.toString();

    // If using legacy .php proxy, pass endpoint=latest
    if (ApiKeys.almurakibBaseUrl.contains('.php')) {
      params['type'] = type;
      if (subType != null) params['sub_type'] = subType;
      return _build('latest', params);
    }

    return _build('advance', params);
  }

  /// ✅ Stock List - Always filtered by exchange=EGX
  static String list({
    String? country,
    String? exchange,
    int perPage = 500,
    int page = 1,
  }) {
    final safeCountry = (country == null || country.trim().isEmpty)
        ? ApiKeys.defaultCountry
        : country.trim();

    final safeExchange = (exchange != null && exchange.trim().isNotEmpty)
        ? exchange.trim()
        : ApiKeys.egyptExchange;

    return _build('list', {
      'country': safeCountry,
      'exchange': safeExchange,
      'per_page': perPage.toString(),
      'page': page.toString(),
    });
  }

  static const Set<String> _validHistoryPeriods = {
    '1m',
    '5m',
    '15m',
    '30m',
    '1h',
    '4h',
    '1d',
    '1w',
    '1month',
    '1',
    '5',
    '15',
    '30',
    '60',
    '240',
    '1440',
    '10080',
  };

  static String _sanitizeHistoryPeriod(String p) {
    final t = p.trim();
    if (t.isEmpty) return '1d';
    if (_validHistoryPeriods.contains(t)) return t;

    final low = t.toLowerCase();
    if (_validHistoryPeriods.contains(low)) return low;

    if (t == '1M' || low == '1mo' || low == '1mon') return '1month';
    return '1d';
  }

  /// ✅ History (Candles)
  static String history({
    required String symbol,
    String period = '1d',
    int length = 300,
    bool isIndex = false,
  }) {
    final safePeriod = _sanitizeHistoryPeriod(period);
    return _build('history', {
      ..._symbolParams(symbol, isIndex: isIndex),
      'period': safePeriod,
      'length': length.toString(),
    });
  }

  static String indicators({required String symbol, bool isIndex = false}) {
    return _build('indicators', _symbolParams(symbol, isIndex: isIndex));
  }

  static String performance({required String symbol, bool isIndex = false}) {
    return _build('performance', _symbolParams(symbol, isIndex: isIndex));
  }

  static String profile({required String symbol}) {
    return _build('profile', _symbolParams(symbol));
  }

  /// ✅ Pivot Points (الدعم والمقاومة للأسهم) - endpoint: pivot_points
  static String pivotPoints({
    required String symbol,
    String period = '1d',
    bool isIndex = false,
  }) {
    final endpointKey = ApiKeys.endpoints.containsKey('pivot_points')
        ? 'pivot_points'
        : (ApiKeys.endpoints.containsKey('pivot')
            ? 'pivot'
            : (ApiKeys.endpoints.containsKey('support_resistance')
                ? 'support_resistance'
                : 'pivot_points'));
    return _build(endpointKey, {
      ..._symbolParams(symbol, isIndex: isIndex),
      'period': period,
    });
  }

  static String forecast({required String symbol}) {
    return _build('forecast', _symbolParams(symbol));
  }

  static String statistics({required String symbol}) {
    return _build('statistics', _symbolParams(symbol));
  }

  static String balanceSheet({required String symbol}) {
    return _build('balance_sheet', _symbolParams(symbol));
  }

  static String incomeStatements({required String symbol}) {
    return _build('income_statements', _symbolParams(symbol));
  }

  static String cashFlow({required String symbol}) {
    return _build('cash_flow', _symbolParams(symbol));
  }

  /// ✅ Currency Converter via Smart Forex Gateway
  static String currencyConverter({
    required String from,
    required String to,
    required double amount,
  }) {
    final token = ApiKeys.almurakibToken.trim();
    final qp = <String, String>{
      if (token.isNotEmpty) 'api_key': token,
      'pair1': from.trim().toUpperCase(),
      'pair2': to.trim().toUpperCase(),
      'amount': amount.toString(),
    };

    return Uri.parse('${ApiKeys.forexBaseUrl}/converter')
        .replace(queryParameters: qp)
        .toString();
  }
}
