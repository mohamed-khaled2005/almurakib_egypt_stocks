import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../screens/notifications_screen.dart';
import '../../services/push_notification_service.dart';
import '../utils/egx_symbol.dart';
import 'live_socket_service.dart';
import 'stock_service.dart';

enum AlertDirection {
  above('أعلى من'),
  below('أدنى من');

  final String label;
  const AlertDirection(this.label);
}

class StockPriceAlert {
  final String id;
  final String symbol;
  final String stockName;
  final double targetPrice;
  final AlertDirection direction;
  final bool isActive;
  final bool isTriggered;
  final DateTime createdAt;
  final DateTime? triggeredAt;

  const StockPriceAlert({
    required this.id,
    required this.symbol,
    required this.stockName,
    required this.targetPrice,
    required this.direction,
    this.isActive = true,
    this.isTriggered = false,
    required this.createdAt,
    this.triggeredAt,
  });

  StockPriceAlert copyWith({
    double? targetPrice,
    AlertDirection? direction,
    bool? isActive,
    bool? isTriggered,
    DateTime? triggeredAt,
    bool clearTriggeredAt = false,
  }) {
    return StockPriceAlert(
      id: id,
      symbol: symbol,
      stockName: stockName,
      targetPrice: targetPrice ?? this.targetPrice,
      direction: direction ?? this.direction,
      isActive: isActive ?? this.isActive,
      isTriggered: isTriggered ?? this.isTriggered,
      createdAt: createdAt,
      triggeredAt: clearTriggeredAt ? null : (triggeredAt ?? this.triggeredAt),
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'symbol': symbol,
      'stockName': stockName,
      'targetPrice': targetPrice,
      'direction': direction.name,
      'isActive': isActive,
      'isTriggered': isTriggered,
      'createdAt': createdAt.toIso8601String(),
      'triggeredAt': triggeredAt?.toIso8601String(),
    };
  }

  factory StockPriceAlert.fromJson(Map<String, dynamic> json) {
    final rawId = (json['id'] ?? json['client_alert_id'] ?? '').toString().trim();
    final rawTarget = json['targetPrice'] ?? json['target_price'] ?? 0.0;
    final rawStockName = (json['stockName'] ?? json['stock_name'] ?? '').toString();
    final rawActive = json.containsKey('isActive')
        ? json['isActive']
        : json['is_active'];
    final rawTriggered = json.containsKey('isTriggered')
        ? json['isTriggered']
        : json['is_triggered'];
    final rawCreated = json['createdAt'] ?? json['created_at'];
    final rawTriggeredAt = json['triggeredAt'] ?? json['triggered_at'];

    return StockPriceAlert(
      id: rawId,
      symbol: EgxSymbol.qualify((json['symbol'] ?? '').toString()),
      stockName: rawStockName.isNotEmpty
          ? rawStockName
          : EgxSymbol.stripExchange((json['symbol'] ?? '').toString()),
      targetPrice: (rawTarget is num)
          ? rawTarget.toDouble()
          : double.tryParse(rawTarget.toString()) ?? 0.0,
      direction: json['direction'] == 'below'
          ? AlertDirection.below
          : AlertDirection.above,
      isActive: rawActive != false,
      isTriggered: rawTriggered == true,
      createdAt: DateTime.tryParse(rawCreated?.toString() ?? '') ?? DateTime.now(),
      triggeredAt: rawTriggeredAt != null
          ? DateTime.tryParse(rawTriggeredAt.toString())
          : null,
    );
  }
}

class PriceAlertsService {
  PriceAlertsService._();
  static final PriceAlertsService instance = PriceAlertsService._();

  static Future<void> Function(bool hasActiveAlerts)? onActiveAlertsChanged;
  static Future<List<Map<String, dynamic>>> Function()? _remotePullHandler;
  static Future<List<Map<String, dynamic>>> Function(
    List<Map<String, dynamic>> serializedAlerts,
  )? _remoteSyncHandler;
  static Future<List<Map<String, dynamic>>> Function(
    List<Map<String, dynamic>> serializedAlerts,
    List<String> deletedIds,
  )? _remoteSyncWithDeletesHandler;

  static void bindRemotePullHandler(
    Future<List<Map<String, dynamic>>> Function()? handler,
  ) {
    _remotePullHandler = handler;
  }

  static void bindRemoteSyncHandler(
    Future<List<Map<String, dynamic>>> Function(
      List<Map<String, dynamic>> serializedAlerts,
    )? handler,
  ) {
    _remoteSyncHandler = handler;
  }

  static void bindRemoteSyncWithDeletesHandler(
    Future<List<Map<String, dynamic>>> Function(
      List<Map<String, dynamic>> serializedAlerts,
      List<String> deletedIds,
    )? handler,
  ) {
    _remoteSyncWithDeletesHandler = handler;
  }

  static const String _storageKey = 'stock_price_alerts_v1';
  static const String _deletedStorageKey = 'stock_price_alerts_deleted_v1';
  final ValueNotifier<List<StockPriceAlert>> alertsNotifier =
      ValueNotifier<List<StockPriceAlert>>(<StockPriceAlert>[]);

  bool _initialized = false;
  bool _reconcilingRemote = false;
  bool _hasPulledRemote = false;
  Future<void>? _syncInFlight;
  bool _syncQueued = false;
  final Set<String> _pendingDeletedIds = <String>{};
  final Set<String> _queuedRearmedIds = <String>{};

  @visibleForTesting
  void resetForTest() {
    _initialized = false;
    _reconcilingRemote = false;
    _hasPulledRemote = false;
    _syncInFlight = null;
    _syncQueued = false;
    _pendingDeletedIds.clear();
    _queuedRearmedIds.clear();
    _remotePullHandler = null;
    _remoteSyncHandler = null;
    _remoteSyncWithDeletesHandler = null;
    onActiveAlertsChanged = null;
    alertsNotifier.value = <StockPriceAlert>[];
  }

  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;

    await _loadAlerts();
    LiveSocketService.instance.addPriceAlertListener(_onLivePriceReceived);
    await pullAndSyncWithRemote();
  }

  Future<void> reloadFromStorage() async {
    await _loadAlerts();
  }

  Future<void> clearLocalForLogout() async {
    _hasPulledRemote = false;
    _pendingDeletedIds.clear();
    _queuedRearmedIds.clear();
    alertsNotifier.value = <StockPriceAlert>[];
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_storageKey);
      await prefs.remove(_deletedStorageKey);
    } catch (_) {}
    await onActiveAlertsChanged?.call(false);
  }

  Future<void> _loadAlerts() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final rawDeleted = prefs.getStringList(_deletedStorageKey) ?? <String>[];
      _pendingDeletedIds
        ..clear()
        ..addAll(rawDeleted.map((e) => e.trim()).where((e) => e.isNotEmpty));

      final rawList = prefs.getStringList(_storageKey) ?? <String>[];
      final alerts = <StockPriceAlert>[];
      for (final item in rawList) {
        try {
          final decoded = jsonDecode(item);
          if (decoded is Map<String, dynamic>) {
            alerts.add(StockPriceAlert.fromJson(decoded));
          }
        } catch (_) {}
      }
      alertsNotifier.value = alerts;

      final activeSymbols = alerts
          .where((a) => a.isActive && !a.isTriggered)
          .map((a) => a.symbol)
          .toSet()
          .toList();
      if (activeSymbols.isNotEmpty) {
        LiveSocketService.instance.subscribeBatch(activeSymbols);
      }
      await onActiveAlertsChanged?.call(activeSymbols.isNotEmpty);
    } catch (_) {}
  }

  Future<void> _persistDeletedIds() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_pendingDeletedIds.isEmpty) {
        await prefs.remove(_deletedStorageKey);
      } else {
        await prefs.setStringList(
          _deletedStorageKey,
          _pendingDeletedIds.toList(),
        );
      }
    } catch (_) {}
  }

  Future<void> _saveAlerts(
    List<StockPriceAlert> alerts, {
    bool syncRemote = true,
    Set<String> rearmedIds = const <String>{},
  }) async {
    alertsNotifier.value = alerts;
    try {
      final prefs = await SharedPreferences.getInstance();
      final stringList = alerts.map((a) => jsonEncode(a.toJson())).toList();
      await prefs.setStringList(_storageKey, stringList);
    } catch (_) {}
    final activeSymbols = alerts
        .where((a) => a.isActive && !a.isTriggered)
        .map((a) => a.symbol)
        .toSet()
        .toList();
    if (activeSymbols.isNotEmpty) {
      LiveSocketService.instance.subscribeBatch(activeSymbols);
    }
    await onActiveAlertsChanged?.call(activeSymbols.isNotEmpty);
    if (syncRemote && !_reconcilingRemote) {
      await syncWithRemote(rearmedIds: rearmedIds);
    }
  }

  List<Map<String, dynamic>> _serializeForRemote(
    List<StockPriceAlert> alerts, {
    Set<String> rearmedIds = const <String>{},
  }) {
    return alerts
        .map((a) => <String, dynamic>{
              'client_alert_id': a.id,
              'symbol': EgxSymbol.qualify(a.symbol),
              'stock_name': a.stockName,
              'target_price': a.targetPrice,
              'direction': a.direction.name,
              'is_active': a.isActive,
              'is_triggered': a.isTriggered,
              if (rearmedIds.contains(a.id)) 'rearm': true,
            })
        .toList();
  }

  Future<void> pullAndSyncWithRemote({
    Set<String> rearmedIds = const <String>{},
  }) async {
    await syncWithRemote(rearmedIds: rearmedIds, forcePull: true);
  }

  Future<void> syncWithRemote({
    Set<String> rearmedIds = const <String>{},
    bool forcePull = false,
  }) async {
    final hasAnySyncHandler =
        _remoteSyncWithDeletesHandler != null || _remoteSyncHandler != null;
    if (!hasAnySyncHandler && _remotePullHandler == null) return;

    _queuedRearmedIds.addAll(rearmedIds);
    if (_syncInFlight != null) {
      _syncQueued = true;
      return _syncInFlight;
    }

    final future = _runSyncCycle(forcePull: forcePull);
    _syncInFlight = future;
    try {
      await future;
    } finally {
      if (identical(_syncInFlight, future)) {
        _syncInFlight = null;
      }
    }
  }

  Future<void> _runSyncCycle({required bool forcePull}) async {
    var shouldPull = forcePull || !_hasPulledRemote;
    do {
      _syncQueued = false;
      final rearmed = Set<String>.from(_queuedRearmedIds);
      _queuedRearmedIds.clear();

      try {
        final pullHandler = _remotePullHandler;
        if (shouldPull && pullHandler != null) {
          final pulled =
              await pullHandler().timeout(const Duration(seconds: 15));
          await reconcileServerAlerts(pulled, additive: true);
          _hasPulledRemote = true;
        } else if (pullHandler == null) {
          _hasPulledRemote = true;
        }
        shouldPull = false;

        final payload =
            _serializeForRemote(alertsNotifier.value, rearmedIds: rearmed);
        final deletedBatch = _pendingDeletedIds.toList();

        List<Map<String, dynamic>> remoteAlerts;
        if (_remoteSyncWithDeletesHandler != null) {
          remoteAlerts = await _remoteSyncWithDeletesHandler!(
            payload,
            deletedBatch,
          ).timeout(const Duration(seconds: 15));
        } else if (_remoteSyncHandler != null) {
          remoteAlerts = await _remoteSyncHandler!(payload)
              .timeout(const Duration(seconds: 15));
        } else {
          remoteAlerts = const <Map<String, dynamic>>[];
        }

        if (deletedBatch.isNotEmpty) {
          _pendingDeletedIds.removeAll(deletedBatch);
          await _persistDeletedIds();
        }
        await reconcileServerAlerts(remoteAlerts, additive: true);
      } catch (_) {
        // Offline/transient failure still persists locally & retries next resume/sync.
      }
    } while (_syncQueued);
  }

  Future<void> reconcileServerAlerts(
    List<Map<String, dynamic>> serverAlerts, {
    bool additive = true,
  }) async {
    if (serverAlerts.isEmpty || _reconcilingRemote) return;
    _reconcilingRemote = true;
    try {
      final byId = <String, Map<String, dynamic>>{};
      final orderedServerIds = <String>[];
      for (final row in serverAlerts) {
        final id = (row['client_alert_id'] ?? row['id'] ?? '').toString().trim();
        if (id.isEmpty) continue;
        byId[id] = row;
        orderedServerIds.add(id);
      }

      final current = List<StockPriceAlert>.from(alertsNotifier.value);
      final localIds = <String>{for (final a in current) a.id};
      var modified = false;

      for (var i = 0; i < current.length; i++) {
        final local = current[i];
        final remote = byId[local.id];
        if (remote == null) continue;

        final remoteTriggered = remote['is_triggered'] == true;
        if (remoteTriggered && !local.isTriggered) {
          final triggeredAt = remote['triggered_at'] != null
              ? DateTime.tryParse(remote['triggered_at'].toString())
              : null;
          current[i] = local.copyWith(
            isTriggered: true,
            triggeredAt: triggeredAt ?? DateTime.now(),
          );
          modified = true;

          final triggeredPriceRaw = remote['triggered_price'];
          final livePriceText = triggeredPriceRaw is num
              ? triggeredPriceRaw.toDouble().toStringAsFixed(2)
              : local.targetPrice.toStringAsFixed(2);
          final directionText =
              local.direction == AlertDirection.above ? 'تجاوز' : 'انخفض دون';

          final rawRemotePct = remote['change_percent'];
          double? resolvedPct;
          if (rawRemotePct is num) {
            resolvedPct = rawRemotePct.toDouble();
          } else if (rawRemotePct != null) {
            resolvedPct = double.tryParse(
                rawRemotePct.toString().replaceAll('%', '').trim());
          }
          resolvedPct ??= _resolveChangePercent(local.symbol);

          await NotificationsScreen.appendIncomingNotification(
            AppNotificationItem(
              id: 'alert_${local.id}',
              symbol: local.symbol,
              stockName: local.stockName,
              title: '🔔 تنبيه وصول السعر (${local.stockName})',
              subtitle:
                  'وصل سهم ${local.stockName} إلى $livePriceText ج.م ($directionText السعر المستهدف ${local.targetPrice.toStringAsFixed(2)} ج.م)',
              changePercent: resolvedPct ?? 0.0,
              hasChangePercent: resolvedPct != null,
              isGain: resolvedPct != null
                  ? resolvedPct >= 0
                  : local.direction == AlertDirection.above,
              timestamp: triggeredAt ?? DateTime.now(),
              isRead: false,
            ),
          );
        }
      }

      if (additive) {
        for (final id in orderedServerIds) {
          if (localIds.contains(id) || _pendingDeletedIds.contains(id)) {
            continue;
          }
          final remote = byId[id];
          if (remote == null) continue;
          final parsed = StockPriceAlert.fromJson(remote);
          if (parsed.id.isNotEmpty &&
              parsed.symbol.isNotEmpty &&
              parsed.targetPrice > 0) {
            current.add(parsed);
            localIds.add(parsed.id);
            modified = true;
          }
        }
      }

      if (modified) {
        await _saveAlerts(current, syncRemote: false);
      }
    } finally {
      _reconcilingRemote = false;
    }
  }

  Future<bool> markTriggeredFromRemote(
    String clientAlertId, {
    DateTime? triggeredAt,
  }) async {
    final cleanId = clientAlertId.trim();
    if (cleanId.isEmpty) return false;

    await _loadAlerts();
    final current = List<StockPriceAlert>.from(alertsNotifier.value);
    final idx = current.indexWhere((a) => a.id == cleanId);
    if (idx < 0 || current[idx].isTriggered) return false;

    current[idx] = current[idx].copyWith(
      isTriggered: true,
      triggeredAt: triggeredAt ?? DateTime.now(),
    );
    await _saveAlerts(current, syncRemote: false);
    return true;
  }

  double? _resolveChangePercent(String symbol) {
    final live = LiveSocketService.instance.getLatestPrice(symbol);
    if (live?.changePercent != null) {
      return live!.changePercent;
    }
    final cached = StockService.resolveCachedSymbols(<String>[symbol]);
    if (cached.isNotEmpty && cached.first.changePercent != 0.0) {
      return cached.first.changePercent;
    }
    if (live != null && live.previousClose != null && live.previousClose! > 0) {
      return ((live.price - live.previousClose!) / live.previousClose!) * 100.0;
    }
    return cached.isNotEmpty ? cached.first.changePercent : null;
  }

  List<StockPriceAlert> get alerts => alertsNotifier.value;

  List<StockPriceAlert> alertsForStock(String symbol) {
    final norm = EgxSymbol.qualify(symbol);
    return alertsNotifier.value.where((a) => a.symbol == norm).toList();
  }

  Future<void> addAlert({
    required String symbol,
    required String stockName,
    required double targetPrice,
    required AlertDirection direction,
  }) async {
    final cleanSymbol = EgxSymbol.qualify(symbol);
    final id =
        'alt_${DateTime.now().millisecondsSinceEpoch}_${cleanSymbol.replaceAll(':', '_')}';
    final newAlert = StockPriceAlert(
      id: id,
      symbol: cleanSymbol,
      stockName: stockName,
      targetPrice: targetPrice,
      direction: direction,
      createdAt: DateTime.now(),
    );

    final current = List<StockPriceAlert>.from(alertsNotifier.value);
    current.insert(0, newAlert);
    await _saveAlerts(current);

    LiveSocketService.instance.subscribe(cleanSymbol);
  }

  Future<void> removeAlert(String id) async {
    final current = List<StockPriceAlert>.from(alertsNotifier.value);
    final removedIndex = current.indexWhere((a) => a.id == id);
    if (removedIndex >= 0) {
      final removed = current.removeAt(removedIndex);
      _pendingDeletedIds.add(removed.id);
      await _persistDeletedIds();
      await _saveAlerts(current);

      final hasOther = current.any(
          (a) => a.symbol == removed.symbol && a.isActive && !a.isTriggered);
      if (!hasOther) {
        LiveSocketService.instance.unsubscribe(removed.symbol);
      }
    }
  }

  Future<void> updateAlert({
    required String id,
    required double targetPrice,
    required AlertDirection direction,
  }) async {
    final current = List<StockPriceAlert>.from(alertsNotifier.value);
    final index = current.indexWhere((a) => a.id == id);
    if (index >= 0) {
      final alert = current[index];
      final updated = alert.copyWith(
        targetPrice: targetPrice,
        direction: direction,
        isTriggered: false,
        clearTriggeredAt: true,
      );
      current[index] = updated;
      await _saveAlerts(current, rearmedIds: <String>{id});

      if (updated.isActive) {
        LiveSocketService.instance.subscribe(updated.symbol);
      }
    }
  }

  Future<void> toggleAlert(String id) async {
    final current = List<StockPriceAlert>.from(alertsNotifier.value);
    final index = current.indexWhere((a) => a.id == id);
    if (index >= 0) {
      final alert = current[index];
      final nextActive = !alert.isActive;
      final shouldRearm = nextActive && alert.isTriggered;
      final updated = alert.copyWith(
        isActive: nextActive,
        isTriggered: shouldRearm ? false : alert.isTriggered,
        clearTriggeredAt: shouldRearm,
      );
      current[index] = updated;
      await _saveAlerts(
        current,
        rearmedIds: shouldRearm ? <String>{id} : const <String>{},
      );

      if (updated.isActive && !updated.isTriggered) {
        LiveSocketService.instance.subscribe(updated.symbol);
      }
    }
  }

  Future<void> clearTriggered() async {
    final removedIds = alertsNotifier.value
        .where((a) => a.isTriggered)
        .map((a) => a.id)
        .where((id) => id.isNotEmpty);
    _pendingDeletedIds.addAll(removedIds);
    await _persistDeletedIds();
    final current = alertsNotifier.value.where((a) => !a.isTriggered).toList();
    await _saveAlerts(current);
  }

  void _onLivePriceReceived(LivePriceUpdate update) {
    final qualified = EgxSymbol.qualify(update.symbol);
    if (qualified.isEmpty) return;
    double? pct = update.changePercent;
    if (pct == null &&
        update.previousClose != null &&
        update.previousClose! > 0) {
      pct = ((update.price - update.previousClose!) / update.previousClose!) *
          100.0;
    }
    evaluatePricesMap(
      {qualified: update.price},
      changePercentsBySymbol: pct != null ? {qualified: pct} : null,
    );
  }

  Future<void> evaluatePricesMap(
    Map<String, double> pricesBySymbol, {
    Map<String, double>? changePercentsBySymbol,
  }) async {
    if (pricesBySymbol.isEmpty) return;
    final normalizedPrices = <String, double>{
      for (final e in pricesBySymbol.entries)
        EgxSymbol.stripExchange(e.key): e.value,
    };
    final normalizedPercents = <String, double>{
      if (changePercentsBySymbol != null)
        for (final e in changePercentsBySymbol.entries)
          EgxSymbol.stripExchange(e.key): e.value,
    };

    final current = List<StockPriceAlert>.from(alertsNotifier.value);
    var modified = false;
    final pendingNotifications = <({
      StockPriceAlert alert,
      String title,
      String body,
      double? changePercent,
    })>[];

    for (var i = 0; i < current.length; i++) {
      final alert = current[i];
      if (!alert.isActive || alert.isTriggered) continue;
      final aNorm = EgxSymbol.stripExchange(alert.symbol);
      final livePrice = normalizedPrices[aNorm];
      if (livePrice == null || livePrice <= 0) continue;

      final shouldTrigger = (alert.direction == AlertDirection.above &&
              livePrice >= alert.targetPrice) ||
          (alert.direction == AlertDirection.below &&
              livePrice <= alert.targetPrice);

      if (shouldTrigger) {
        current[i] = alert.copyWith(
          isTriggered: true,
          triggeredAt: DateTime.now(),
        );
        modified = true;

        final resolvedPct =
            normalizedPercents[aNorm] ?? _resolveChangePercent(alert.symbol);
        final directionText =
            alert.direction == AlertDirection.above ? 'تجاوز' : 'انخفض دون';
        final title = '🔔 تنبيه وصول السعر (${alert.stockName})';
        final body =
            'وصل سهم ${alert.stockName} إلى ${livePrice.toStringAsFixed(2)} ج.م ($directionText السعر المستهدف ${alert.targetPrice.toStringAsFixed(2)} ج.م)';

        pendingNotifications.add((
          alert: alert,
          title: title,
          body: body,
          changePercent: resolvedPct,
        ));
      }
    }

    if (modified) {
      // Save locally and push isTriggered=true to Manager first so server cron
      // does not fire a duplicate FCM push while we display locally.
      await _saveAlerts(current);
    }

    for (final entry in pendingNotifications) {
      final pct = entry.changePercent;
      await NotificationsScreen.appendIncomingNotification(
        AppNotificationItem(
          id: 'alert_${entry.alert.id}',
          symbol: entry.alert.symbol,
          stockName: entry.alert.stockName,
          title: entry.title,
          subtitle: entry.body,
          changePercent: pct ?? 0.0,
          hasChangePercent: pct != null,
          isGain: pct != null
              ? pct >= 0
              : entry.alert.direction == AlertDirection.above,
          timestamp: DateTime.now(),
          isRead: false,
        ),
      );

      await PushNotificationService.instance.showLocalAlert(
        title: entry.title,
        body: entry.body,
        id: entry.alert.id.hashCode,
        tag: 'price_alert_${entry.alert.id}',
        dedupKey: 'alert_${entry.alert.id}',
        payload: jsonEncode(<String, dynamic>{
          'id': 'alert_${entry.alert.id}',
          'alert_id': entry.alert.id,
          'symbol': entry.alert.symbol,
          'kind': 'price_alert',
        }),
      );
    }
  }
}
