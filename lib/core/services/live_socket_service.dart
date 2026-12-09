import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../api/api_keys.dart';
import '../utils/egx_symbol.dart';

typedef LiveQuoteUpdate = LivePriceUpdate;

/// Live price update payload adhering to Almurakib LiveSocket v2.0 protocol
class LivePriceUpdate {
  final String symbol;
  final String? timeframe;
  final double price;
  final double? bid;
  final double? ask;
  final double? open;
  final double? high;
  final double? low;
  final double? volume;
  final double? change;
  final double? changePercent;
  final double? previousClose;
  final String source; // 'websocket' or 'rest'
  final bool snapshot;
  final bool stale;
  final String freshness; // 'fresh', 'stale', etc.
  final int? sourceUpdate; // Unix seconds
  final DateTime receivedAt;

  const LivePriceUpdate({
    required this.symbol,
    this.timeframe = '60',
    required this.price,
    this.bid,
    this.ask,
    this.open,
    this.high,
    this.low,
    this.volume,
    this.change,
    this.changePercent,
    this.previousClose,
    this.source = 'websocket',
    this.snapshot = false,
    this.stale = false,
    this.freshness = 'fresh',
    this.sourceUpdate,
    required this.receivedAt,
  });

  factory LivePriceUpdate.fromJson(Map<String, dynamic> json) {
    final sym = (json['symbol'] ?? json['s'] ?? '').toString().trim();
    final rawChangePercent = json['changePercent'] ?? json['cp'] ?? json['chp'];
    final rawChange = json['change'] ?? json['ch'];
    final rawPrevClose = json['previousClose'] ?? json['pc'];

    return LivePriceUpdate(
      symbol: sym,
      timeframe: json['timeframe']?.toString() ?? '60',
      price: _parseDouble(json['price'] ?? json['p'] ?? json['c']),
      bid: _parseNullableDouble(json['bid'] ?? json['b']),
      ask: _parseNullableDouble(json['ask'] ?? json['a']),
      open: _parseNullableDouble(json['open'] ?? json['o']),
      high: _parseNullableDouble(json['high'] ?? json['h']),
      low: _parseNullableDouble(json['low'] ?? json['l']),
      volume: _parseNullableDouble(json['volume'] ?? json['v']),
      change: _parseNullableDouble(rawChange),
      changePercent: _parseNullableDouble(rawChangePercent),
      previousClose: _parseNullableDouble(rawPrevClose),
      source: (json['source'] ?? 'websocket').toString(),
      snapshot: json['snapshot'] == true,
      stale: json['stale'] == true,
      freshness: (json['freshness'] ?? 'fresh').toString(),
      sourceUpdate: json['sourceUpdate'] is num
          ? (json['sourceUpdate'] as num).toInt()
          : null,
      receivedAt: json['receivedAt'] is num
          ? DateTime.fromMillisecondsSinceEpoch((json['receivedAt'] as num).toInt())
          : DateTime.now(),
    );
  }

  static double _parseDouble(dynamic val) {
    if (val == null) return 0.0;
    if (val is num) return val.toDouble();
    if (val is String) {
      final clean = val.replaceAll(RegExp(r'[^\d\.-]'), '');
      return double.tryParse(clean) ?? 0.0;
    }
    return 0.0;
  }

  static double? _parseNullableDouble(dynamic val) {
    if (val == null) return null;
    if (val is num) return val.toDouble();
    if (val is String) {
      final clean = val.replaceAll(RegExp(r'[^\d\.-]'), '');
      return double.tryParse(clean);
    }
    return null;
  }

  bool get hasSpread => bid != null && ask != null && bid! > 0 && ask! > 0;
  double? get spread => hasSpread ? (ask! - bid!) : null;
  double? get spreadPercent =>
      hasSpread && bid! > 0 ? (((ask! - bid!) / bid!) * 100.0) : null;
}

/// Almurakib LiveSocket v2.0 Client
///
/// Implements connection lifecycle, auth handshake, subscription batching,
/// exponential backoff reconnection, ping keepalives, and event streams.
class LiveSocketService {
  LiveSocketService._();
  static final LiveSocketService instance = LiveSocketService._();

  WebSocketChannel? _channel;
  StreamSubscription? _subscription;
  Timer? _pingTimer;
  Timer? _reconnectTimer;

  bool _isConnected = false;
  bool _isAuthenticated = false;
  int _reconnectAttempts = 0;
  bool _stopped = false;
  String? _activeAuthKey;
  DateTime? _lastMessageAt;

  final Set<String> _subscribedSymbols = <String>{};
  final Map<String, LivePriceUpdate> _latestPrices = <String, LivePriceUpdate>{};
  final StreamController<LivePriceUpdate> _priceStreamController =
      StreamController<LivePriceUpdate>.broadcast();

  final List<void Function(LivePriceUpdate)> _priceAlertListeners = [];

  bool get isConnected => _isConnected;
  bool get isAuthenticated => _isAuthenticated;
  Stream<LivePriceUpdate> get priceStream => _priceStreamController.stream;

  /// Snapshot of all latest valid WebSocket quotes, keyed canonically (`EGX:SYM`).
  List<LivePriceUpdate> get latestUpdatesSnapshot {
    final byCanonical = <String, LivePriceUpdate>{};
    for (final update in _latestPrices.values) {
      if (update.price <= 0 || update.symbol.isEmpty) continue;
      final canonical = EgxSymbol.qualify(update.symbol);
      if (canonical.isNotEmpty && EgxSymbol.isEgx(canonical)) {
        byCanonical[canonical] = update;
      }
    }
    return byCanonical.values.toList();
  }

  Stream<LivePriceUpdate> streamFor(String symbol) {
    return _priceStreamController.stream
        .where((u) => EgxSymbol.matches(u.symbol, symbol));
  }

  LivePriceUpdate? getLatestPrice(String symbol) {
    final exch = EgxSymbol.exchangeOf(symbol);
    if (exch.isNotEmpty && exch != EgxSymbol.exchange) return null;
    final norm = _normalize(symbol);
    final clean = _cleanSymbol(symbol);
    return _latestPrices[norm] ?? _latestPrices[clean];
  }

  @visibleForTesting
  void emitUpdateForTest(LivePriceUpdate update) {
    _recordAndEmitUpdate(update);
  }

  @visibleForTesting
  void setAuthenticatedForTest(bool value) {
    _isAuthenticated = value;
  }

  @visibleForTesting
  Set<String> get subscribedSymbolsForTest =>
      Set<String>.unmodifiable(_subscribedSymbols);

  @visibleForTesting
  static Future<Map<String, LivePriceUpdate>> Function(List<String> symbols)?
      snapshotFetcherForTest;

  @visibleForTesting
  void resetForTest() {
    stop();
    snapshotFetcherForTest = null;
    _subscribedSymbols.clear();
    _latestPrices.clear();
    _activeAuthKey = null;
    _lastMessageAt = null;
    _reconnectAttempts = 0;
  }

  /// Ensures the WebSocket connection is active (useful after resuming from
  /// background when Android/iOS may have suspended the underlying TCP socket).
  void ensureConnected() {
    if (_stopped) return;
    if (!_isConnected || !_isAuthenticated) {
      _reconnectAttempts = 0;
      connect();
      return;
    }

    final lastMsg = _lastMessageAt;
    if (lastMsg != null &&
        DateTime.now().difference(lastMsg) > const Duration(seconds: 35)) {
      _handleDisconnect();
      return;
    }

    try {
      _channel?.sink.add(jsonEncode({'type': 'ping'}));
    } catch (_) {
      _handleDisconnect();
    }
  }

  /// Subscribes to [symbols] and briefly waits for initial socket snapshots
  /// when the WebSocket is actively connected. Returns immediately (0ms) when
  /// offline/stopped so callers fall back to REST without delay.
  Future<void> subscribeAndAwaitQuotes(
    List<String> symbols, {
    Duration timeout = const Duration(milliseconds: 900),
  }) async {
    final targets = symbols
        .map(EgxSymbol.qualify)
        .where((s) => s.isNotEmpty && EgxSymbol.isEgx(s))
        .toSet()
        .toList();
    if (targets.isEmpty) return;

    subscribeBatch(targets);

    final missing = targets.where((s) => getLatestPrice(s) == null).toSet();
    if (missing.isEmpty) return;

    if (_stopped || !_isConnected) return;

    final completer = Completer<void>();
    Timer? timer;
    StreamSubscription<LivePriceUpdate>? sub;

    void finish() {
      timer?.cancel();
      sub?.cancel();
      if (!completer.isCompleted) {
        completer.complete();
      }
    }

    timer = Timer(timeout, finish);
    sub = _priceStreamController.stream.listen((update) {
      if (update.price <= 0) return;
      final q = EgxSymbol.qualify(update.symbol);
      missing.remove(q);
      if (missing.isEmpty) {
        finish();
      }
    });

    await completer.future;
  }

  /// Fetches fresh snapshots for a batch of EGX symbols using a short-lived
  /// isolated WebSocket connection (safe in WorkManager/headless isolates).
  static Future<Map<String, LivePriceUpdate>> fetchSnapshotBatch(
    List<String> symbols, {
    Duration timeout = const Duration(seconds: 4),
    String? overrideUrl,
    String? overrideKey,
  }) async {
    final testFetcher = snapshotFetcherForTest;
    if (testFetcher != null) {
      return testFetcher(symbols);
    }

    final normalized = <String>{};
    for (final raw in symbols) {
      final norm = EgxSymbol.qualify(raw);
      if (norm.isNotEmpty && EgxSymbol.isEgx(norm)) {
        normalized.add(norm);
      }
    }
    if (normalized.isEmpty) return <String, LivePriceUpdate>{};

    final url = (overrideUrl ?? ApiKeys.liveSocketUrl).trim();
    final key = (overrideKey ?? ApiKeys.liveSocketKey).trim();
    if (url.isEmpty || key.isEmpty) return <String, LivePriceUpdate>{};

    final expectedShort = normalized.map(EgxSymbol.stripExchange).toSet();
    final results = <String, LivePriceUpdate>{};
    final completer = Completer<Map<String, LivePriceUpdate>>();

    WebSocketChannel? channel;
    StreamSubscription? sub;
    Timer? timer;

    Future<void> finish() async {
      timer?.cancel();
      try {
        await sub?.cancel();
      } catch (_) {}
      try {
        await channel?.sink.close();
      } catch (_) {}
      if (!completer.isCompleted) {
        completer.complete(results);
      }
    }

    timer = Timer(timeout, () {
      unawaited(finish());
    });

    try {
      channel = IOWebSocketChannel.connect(Uri.parse(url));
      var subscribed = false;

      sub = channel.stream.listen(
        (raw) {
          try {
            final decoded = jsonDecode(raw.toString());
            if (decoded is! Map<String, dynamic>) return;
            final type = decoded['type']?.toString();
            if (type == 'authenticated' && !subscribed) {
              subscribed = true;
              final items = normalized
                  .map((sym) => {'symbol': sym, 'timeframe': '60'})
                  .toList();
              channel?.sink.add(jsonEncode({
                'type': 'subscribe_batch',
                'items': items,
              }));
            } else if (type == 'price') {
              final update = LivePriceUpdate.fromJson(decoded);
              if (update.symbol.isEmpty || update.price <= 0) return;
              final exch = EgxSymbol.exchangeOf(update.symbol);
              if (exch.isNotEmpty && exch != EgxSymbol.exchange) return;
              final canonical = EgxSymbol.qualify(update.symbol);
              results[canonical] = update;
              if (expectedShort
                  .every((short) => results.containsKey('EGX:$short'))) {
                unawaited(finish());
              }
            }
          } catch (_) {}
        },
        onError: (_) => unawaited(finish()),
        onDone: () => unawaited(finish()),
        cancelOnError: true,
      );

      channel.sink.add(jsonEncode({
        'type': 'auth',
        'key': key,
      }));
    } catch (_) {
      await finish();
    }

    return completer.future;
  }

  void reconnectWithUpdatedKey(String? nextKey) {
    final trimmed = nextKey?.trim() ?? '';
    if (trimmed.isEmpty) return;
    ApiKeys.setLiveSocketKey(trimmed);
    if (_stopped) return;
    if ((_isConnected || _isAuthenticated) && _activeAuthKey != trimmed) {
      stop();
      init();
    } else if (!_isConnected) {
      connect();
    }
  }

  void addPriceAlertListener(void Function(LivePriceUpdate) listener) {
    _priceAlertListeners.add(listener);
  }

  void removePriceAlertListener(void Function(LivePriceUpdate) listener) {
    _priceAlertListeners.remove(listener);
  }

  void init() {
    _stopped = false;
    connect();
  }

  void connect() {
    if (_stopped || _isConnected) return;
    _cancelTimers();

    final url = ApiKeys.liveSocketUrl;
    try {
      final uri = Uri.parse(url);
      _channel = IOWebSocketChannel.connect(
        uri,
        pingInterval: const Duration(seconds: 30),
      );
      _isConnected = true;

      _subscription = _channel?.stream.listen(
        _onMessageReceived,
        onError: _onError,
        onDone: _onDone,
        cancelOnError: false,
      );

      _authenticate();
    } catch (e) {
      if (kDebugMode) {
        print('LiveSocket connection error: $e');
      }
      _handleDisconnect();
    }
  }

  void _authenticate() {
    if (_channel == null) return;
    try {
      final key = ApiKeys.liveSocketKey;
      _activeAuthKey = key;
      final authMsg = jsonEncode({
        'type': 'auth',
        'key': key,
      });
      _channel?.sink.add(authMsg);
    } catch (_) {}
  }

  void _recordAndEmitUpdate(LivePriceUpdate update) {
    if (update.symbol.isEmpty || update.price <= 0) return;
    final exch = EgxSymbol.exchangeOf(update.symbol);
    if (exch.isNotEmpty && exch != EgxSymbol.exchange) return;

    final norm = _normalize(update.symbol);
    final clean = _cleanSymbol(update.symbol);
    if (norm.isEmpty || clean.isEmpty) return;

    _latestPrices[norm] = update;
    _latestPrices[clean] = update;
    _priceStreamController.add(update);

    for (final listener in List<void Function(LivePriceUpdate)>.from(
        _priceAlertListeners)) {
      try {
        listener(update);
      } catch (_) {}
    }
  }

  void _onMessageReceived(dynamic rawMessage) {
    try {
      _lastMessageAt = DateTime.now();
      final decoded = jsonDecode(rawMessage.toString());
      if (decoded is! Map<String, dynamic>) return;

      final type = decoded['type']?.toString();

      switch (type) {
        case 'authenticated':
          _isAuthenticated = true;
          _reconnectAttempts = 0;
          _startPingTimer();
          _resubscribeAll();
          break;

        case 'price':
          final update = LivePriceUpdate.fromJson(decoded);
          _recordAndEmitUpdate(update);
          break;

        case 'subscribed':
          // Confirmed subscription upstream
          break;

        case 'unsubscribed':
          // Confirmed unsubscription upstream
          break;

        case 'pong':
          // Keepalive OK
          break;

        case 'market_status':
          // Optional market status broadcast
          break;

        case 'quote_status':
          // Optional quote quality broadcast
          break;

        case 'error':
          if (kDebugMode) {
            print('LiveSocket server error: ${decoded['message']}');
          }
          break;

        default:
          break;
      }
    } catch (e) {
      if (kDebugMode) {
        print('LiveSocket message parse error: $e');
      }
    }
  }

  void _startPingTimer() {
    _pingTimer?.cancel();
    _pingTimer = Timer.periodic(const Duration(seconds: 25), (_) {
      if (_channel != null && _isAuthenticated) {
        try {
          _channel?.sink.add(jsonEncode({'type': 'ping'}));
        } catch (_) {}
      }
    });
  }

  void _resubscribeAll() {
    if (!_isAuthenticated || _subscribedSymbols.isEmpty) return;
    final items = _subscribedSymbols
        .map((sym) => {'symbol': sym, 'timeframe': '60'})
        .toList();
    try {
      _channel?.sink.add(jsonEncode({
        'type': 'subscribe_batch',
        'items': items,
      }));
    } catch (_) {}
  }

  void subscribe(String symbol) {
    final norm = _normalize(symbol);
    if (norm.isEmpty) return;
    final exch = EgxSymbol.exchangeOf(norm);
    if (exch.isNotEmpty && exch != EgxSymbol.exchange) return;

    final wasEmpty = !_subscribedSymbols.contains(norm);
    _subscribedSymbols.add(norm);

    if (_isAuthenticated && wasEmpty) {
      try {
        _channel?.sink.add(jsonEncode({
          'type': 'subscribe',
          'symbol': norm,
          'timeframe': '60',
        }));
      } catch (_) {}
    }
  }

  void subscribeBatch(List<String> symbols) {
    final toAdd = <String>[];
    for (final s in symbols) {
      final norm = _normalize(s);
      final exch = EgxSymbol.exchangeOf(norm);
      if (exch.isNotEmpty && exch != EgxSymbol.exchange) continue;
      if (norm.isNotEmpty && !_subscribedSymbols.contains(norm)) {
        _subscribedSymbols.add(norm);
        toAdd.add(norm);
      }
    }

    if (_isAuthenticated && toAdd.isNotEmpty) {
      try {
        final items = toAdd
            .map((sym) => {'symbol': sym, 'timeframe': '60'})
            .toList();
        _channel?.sink.add(jsonEncode({
          'type': 'subscribe_batch',
          'items': items,
        }));
      } catch (_) {}
    }
  }

  void unsubscribe(String symbol) {
    final norm = _normalize(symbol);
    if (norm.isEmpty) return;
    if (_subscribedSymbols.remove(norm) && _isAuthenticated) {
      try {
        _channel?.sink.add(jsonEncode({
          'type': 'unsubscribe',
          'symbol': norm,
          'timeframe': '60',
        }));
      } catch (_) {}
    }
  }

  void unsubscribeBatch(List<String> symbols) {
    final toRemove = <String>[];
    for (final s in symbols) {
      final norm = _normalize(s);
      if (_subscribedSymbols.remove(norm)) {
        toRemove.add(norm);
      }
    }

    if (_isAuthenticated && toRemove.isNotEmpty) {
      try {
        final items = toRemove
            .map((sym) => {'symbol': sym, 'timeframe': '60'})
            .toList();
        _channel?.sink.add(jsonEncode({
          'type': 'unsubscribe_batch',
          'items': items,
        }));
      } catch (_) {}
    }
  }

  void _onError(dynamic error) {
    if (kDebugMode) {
      print('LiveSocket stream error: $error');
    }
    _handleDisconnect();
  }

  void _onDone() {
    _handleDisconnect();
  }

  void _handleDisconnect() {
    _isConnected = false;
    _isAuthenticated = false;
    _cancelTimers();
    try {
      _subscription?.cancel();
    } catch (_) {}
    _subscription = null;
    _channel = null;

    if (!_stopped) {
      _scheduleReconnect();
    }
  }

  void _cancelTimers() {
    _pingTimer?.cancel();
    _pingTimer = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
  }

  /// Exponential backoff reconnect formula adhering to LiveSocket v2.0 Guide:
  /// delay = min(30000, 1000 * 2^min(attempts, 5)) + random(500)
  void _scheduleReconnect() {
    if (_stopped || (_reconnectTimer != null && _reconnectTimer!.isActive)) return;

    final expDelay = 1000 * (1 << math.min(_reconnectAttempts, 5));
    _reconnectAttempts++;
    final delayMs = math.min(30000, expDelay) + math.Random().nextInt(500);

    _reconnectTimer = Timer(Duration(milliseconds: delayMs), () {
      connect();
    });
  }

  String _normalize(String s) {
    var str = s.trim().toUpperCase();
    if (str.isEmpty) return '';
    if (!str.contains(':')) {
      str = 'EGX:$str';
    }
    return str;
  }

  String _cleanSymbol(String s) {
    var str = s.trim().toUpperCase();
    if (str.contains(':')) {
      str = str.split(':').last;
    }
    return str;
  }

  void stop() {
    _stopped = true;
    _cancelTimers();
    _subscription?.cancel();
    _subscription = null;
    try {
      _channel?.sink.close();
    } catch (_) {}
    _channel = null;
    _isConnected = false;
    _isAuthenticated = false;
  }

  void dispose() {
    stop();
    _priceStreamController.close();
  }
}
