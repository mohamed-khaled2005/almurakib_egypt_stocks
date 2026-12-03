import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../screens/notifications_screen.dart';
import '../../services/push_notification_service.dart';
import '../utils/egx_symbol.dart';
import 'live_socket_service.dart';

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
    return StockPriceAlert(
      id: (json['id'] ?? '').toString(),
      symbol: EgxSymbol.qualify((json['symbol'] ?? '').toString()),
      stockName: (json['stockName'] ?? '').toString(),
      targetPrice: (json['targetPrice'] is num)
          ? (json['targetPrice'] as num).toDouble()
          : double.tryParse(json['targetPrice'].toString()) ?? 0.0,
      direction: json['direction'] == 'below'
          ? AlertDirection.below
          : AlertDirection.above,
      isActive: json['isActive'] != false,
      isTriggered: json['isTriggered'] == true,
      createdAt: DateTime.tryParse(json['createdAt']?.toString() ?? '') ??
          DateTime.now(),
      triggeredAt: json['triggeredAt'] != null
          ? DateTime.tryParse(json['triggeredAt'].toString())
          : null,
    );
  }
}

class PriceAlertsService {
  PriceAlertsService._();
  static final PriceAlertsService instance = PriceAlertsService._();

  static Future<void> Function(bool hasActiveAlerts)? onActiveAlertsChanged;
  static Future<List<Map<String, dynamic>>> Function(
    List<Map<String, dynamic>> serializedAlerts,
  )? _remoteSyncHandler;

  static void bindRemoteSyncHandler(
    Future<List<Map<String, dynamic>>> Function(
      List<Map<String, dynamic>> serializedAlerts,
    )? handler,
  ) {
    _remoteSyncHandler = handler;
  }

  static const String _storageKey = 'stock_price_alerts_v1';
  final ValueNotifier<List<StockPriceAlert>> alertsNotifier =
      ValueNotifier<List<StockPriceAlert>>(<StockPriceAlert>[]);

  bool _initialized = false;
  bool _reconcilingRemote = false;

  @visibleForTesting
  void resetForTest() {
    _initialized = false;
    _reconcilingRemote = false;
    _remoteSyncHandler = null;
    onActiveAlertsChanged = null;
    alertsNotifier.value = <StockPriceAlert>[];
  }

  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;

    await _loadAlerts();
    LiveSocketService.instance.addPriceAlertListener(_onLivePriceReceived);
    await syncWithRemote();
  }

  Future<void> reloadFromStorage() async {
    await _loadAlerts();
  }

  Future<void> _loadAlerts() async {
    try {
      final prefs = await SharedPreferences.getInstance();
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
    final hasActive = alerts.any((a) => a.isActive && !a.isTriggered);
    await onActiveAlertsChanged?.call(hasActive);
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

  Future<void> syncWithRemote({
    Set<String> rearmedIds = const <String>{},
  }) async {
    final handler = _remoteSyncHandler;
    if (handler == null || _reconcilingRemote) return;
    try {
      final payload =
          _serializeForRemote(alertsNotifier.value, rearmedIds: rearmedIds);
      final remoteAlerts =
          await handler(payload).timeout(const Duration(seconds: 8));
      await reconcileServerAlerts(remoteAlerts);
    } catch (_) {
      // Offline/transient failure still persists locally & retries next resume/sync.
    }
  }

  Future<void> reconcileServerAlerts(
    List<Map<String, dynamic>> serverAlerts,
  ) async {
    if (serverAlerts.isEmpty || _reconcilingRemote) return;
    _reconcilingRemote = true;
    try {
      final byId = <String, Map<String, dynamic>>{
        for (final row in serverAlerts)
          if ((row['client_alert_id'] ?? '').toString().trim().isNotEmpty)
            row['client_alert_id'].toString().trim(): row,
      };

      final current = List<StockPriceAlert>.from(alertsNotifier.value);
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

          await NotificationsScreen.appendIncomingNotification(
            AppNotificationItem(
              id: 'alert_${local.id}',
              symbol: local.symbol,
              stockName: local.stockName,
              title: '🔔 تنبيه وصول السعر (${local.stockName})',
              subtitle:
                  'وصل سهم ${local.stockName} إلى $livePriceText ج.م ($directionText السعر المستهدف ${local.targetPrice.toStringAsFixed(2)} ج.م)',
              changePercent: 0.0,
              isGain: local.direction == AlertDirection.above,
              timestamp: triggeredAt ?? DateTime.now(),
              isRead: false,
            ),
          );
        }
      }

      if (modified) {
        await _saveAlerts(current, syncRemote: false);
      }
    } finally {
      _reconcilingRemote = false;
    }
  }

  Future<void> markTriggeredFromRemote(
    String clientAlertId, {
    DateTime? triggeredAt,
  }) async {
    final cleanId = clientAlertId.trim();
    if (cleanId.isEmpty) return;

    await _loadAlerts();
    final current = List<StockPriceAlert>.from(alertsNotifier.value);
    final idx = current.indexWhere((a) => a.id == cleanId);
    if (idx < 0 || current[idx].isTriggered) return;

    current[idx] = current[idx].copyWith(
      isTriggered: true,
      triggeredAt: triggeredAt ?? DateTime.now(),
    );
    await _saveAlerts(current, syncRemote: false);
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
    final current = alertsNotifier.value.where((a) => !a.isTriggered).toList();
    await _saveAlerts(current);
  }

  void _onLivePriceReceived(LivePriceUpdate update) {
    final qualified = EgxSymbol.qualify(update.symbol);
    if (qualified.isEmpty) return;
    evaluatePricesMap({qualified: update.price});
  }

  Future<void> evaluatePricesMap(Map<String, double> pricesBySymbol) async {
    if (pricesBySymbol.isEmpty) return;
    final normalizedPrices = <String, double>{
      for (final e in pricesBySymbol.entries)
        EgxSymbol.stripExchange(e.key): e.value,
    };

    final current = List<StockPriceAlert>.from(alertsNotifier.value);
    var modified = false;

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

        final directionText =
            alert.direction == AlertDirection.above ? 'تجاوز' : 'انخفض دون';
        final title = '🔔 تنبيه وصول السعر (${alert.stockName})';
        final body =
            'وصل سهم ${alert.stockName} إلى $livePrice ج.م ($directionText السعر المستهدف ${alert.targetPrice} ج.م)';

        await NotificationsScreen.appendIncomingNotification(
          AppNotificationItem(
            id: 'alert_${alert.id}',
            symbol: alert.symbol,
            stockName: alert.stockName,
            title: title,
            subtitle: body,
            changePercent: 0.0,
            isGain: alert.direction == AlertDirection.above,
            timestamp: DateTime.now(),
            isRead: false,
          ),
        );

        await PushNotificationService.instance.showLocalAlert(
          title: title,
          body: body,
          id: alert.id.hashCode,
          payload: alert.symbol,
        );
      }
    }

    if (modified) {
      await _saveAlerts(current);
    }
  }
}
