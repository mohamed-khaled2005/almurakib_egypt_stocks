import '../api/api_keys.dart';

/// Central helper for Egyptian Exchange (EGX) tickers.
///
/// The Smart API gateway aggregates listings that share the same short code
/// across exchanges when a request omits the exchange qualifier. For example
/// `symbol=COMI` can return both `EGX:COMI` and `BVB:COMI`. This app must only
/// ever ask for, and accept, EGX data.
///
/// All per-symbol requests should go through [qualify] (or [qualifyList]) and
/// responses should be filtered with [isEgx] / [matches] / [pickPreferred].
class EgxSymbol {
  const EgxSymbol._();

  /// The exchange qualifier used by the manager catalog and the gateway.
  static const String exchange = ApiKeys.egyptExchange;

  /// Uppercases and trims a raw ticker without changing its exchange.
  static String normalize(String raw) => raw.trim().toUpperCase();

  /// Removes any exchange prefix: `EGX:COMI` -> `COMI`.
  static String stripExchange(String raw) {
    final value = normalize(raw);
    if (value.isEmpty) return value;
    final separator = value.indexOf(':');
    return separator >= 0 ? value.substring(separator + 1).trim() : value;
  }

  /// Always returns an EGX-qualified ticker: `COMI` -> `EGX:COMI`.
  ///
  /// Already-qualified tickers are normalised to EGX as well, so a stale or
  /// foreign prefix can never leak into an Egypt-only request.
  static String qualify(String raw) {
    final short = stripExchange(raw);
    return short.isEmpty ? '' : '$exchange:$short';
  }

  /// Qualifies a comma-separated list of tickers, preserving order.
  static String qualifyList(String raw) {
    return raw
        .split(',')
        .map(qualify)
        .where((ticker) => ticker.isNotEmpty)
        .join(',');
  }

  /// Returns the exchange prefix of a ticker, or an empty string when absent.
  static String exchangeOf(String raw) {
    final value = normalize(raw);
    final separator = value.indexOf(':');
    if (separator <= 0) return '';
    return value.substring(0, separator);
  }

  /// True when the ticker explicitly belongs to the Egyptian Exchange.
  static bool isEgx(String raw) => exchangeOf(raw) == exchange;

  static const Set<String> _knownForeignIndexCodes = {
    'SPX',
    'GSPC',
    'DJI',
    'IXIC',
    'NDX',
    'RUT',
    'FTSE',
    'FTSEMIB',
    'MIB',
    'ITMC',
    'AIM',
    'DAX',
    'CAC',
    'N225',
    'NIKKEI',
    'HSI',
    'TASI',
    'DFMGI',
    'ADI',
    'QSI',
    'GNRI',
    'BHB',
    'KWSE',
    'MSM30',
  };

  /// True strictly for Egyptian Exchange (EGX) market indices.
  ///
  /// Rejects foreign exchange prefixes (`FTSE:`, `TADAWUL:`, `DFM:`, etc.),
  /// non-EGX `exchange` payloads, and known global index tickers.
  static bool isEgxIndex(String raw, {String? exchangeHeader}) {
    final trimmed = normalize(raw);
    if (trimmed.isEmpty) return false;

    final exchField = normalize(exchangeHeader ?? '');
    if (exchField.isNotEmpty &&
        exchField != exchange &&
        !exchField.contains('EGX') &&
        !exchField.contains('EGYPT')) {
      return false;
    }

    final prefix = exchangeOf(trimmed);
    if (prefix.isNotEmpty && prefix != exchange) {
      return false;
    }

    final short = stripExchange(trimmed);
    if (short.isEmpty) return false;
    final clean = short.replaceAll(RegExp(r'[^A-Z0-9]'), '');
    if (clean.isEmpty || _knownForeignIndexCodes.contains(clean)) {
      return false;
    }
    if (clean.contains('MIB') ||
        clean.contains('ITMC') ||
        clean.contains('AIM') ||
        clean.startsWith('FTSE')) {
      return false;
    }

    return clean.startsWith('EGX') ||
        clean == 'TAMAYUZ' ||
        clean.contains('SHARIAH');
  }

  /// True when [ticker] is the EGX listing of [symbol].
  ///
  /// A bare response ticker is accepted, but an explicit foreign exchange
  /// (`BVB:COMI`) never matches, because the app must not consume it.
  static bool matches(String ticker, String symbol) {
    final tickerExchange = exchangeOf(ticker);
    if (tickerExchange.isNotEmpty && tickerExchange != exchange) return false;
    final a = stripExchange(ticker);
    final b = stripExchange(symbol);
    return a.isNotEmpty && b.isNotEmpty && a == b;
  }

  /// Picks the correct row from a gateway `response` list.
  ///
  /// Priority: exact EGX match -> exact bare match -> first EGX row. Returns
  /// null when no EGX row exists so callers can fall back instead of silently
  /// displaying another exchange's data.
  static Map<String, dynamic>? pickPreferred(
    List<dynamic> rows, {
    String? symbol,
  }) {
    final items = rows
        .whereType<Map>()
        .map((row) => Map<String, dynamic>.from(row))
        .toList();
    if (items.isEmpty) return null;

    String tickerOf(Map<String, dynamic> row) =>
        (row['ticker'] ?? row['symbol'] ?? row['s'] ?? '').toString();

    if (symbol != null && symbol.trim().isNotEmpty) {
      for (final row in items) {
        final ticker = tickerOf(row);
        if (isEgx(ticker) && matches(ticker, symbol)) return row;
      }
      for (final row in items) {
        final ticker = tickerOf(row);
        if (exchangeOf(ticker).isEmpty && matches(ticker, symbol)) return row;
      }
    }

    for (final row in items) {
      if (isEgx(tickerOf(row))) return row;
    }
    return null;
  }

  /// Picks the EGX entry from a `response` map keyed by ticker.
  static Map<String, dynamic>? pickPreferredEntry(
    Map<String, dynamic> response, {
    String? symbol,
  }) {
    if (response.isEmpty) return null;

    if (symbol != null && symbol.trim().isNotEmpty) {
      final target = qualify(symbol);
      final direct = response[target];
      if (direct is Map) return Map<String, dynamic>.from(direct);

      for (final entry in response.entries) {
        if (entry.value is Map && matches(entry.key, symbol)) {
          return Map<String, dynamic>.from(entry.value as Map);
        }
      }
    }

    for (final entry in response.entries) {
      if (entry.value is Map && isEgx(entry.key)) {
        return Map<String, dynamic>.from(entry.value as Map);
      }
    }
    return null;
  }
}
