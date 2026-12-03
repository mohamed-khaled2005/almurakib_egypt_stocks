import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:workmanager/workmanager.dart';

import '../core/api/api_client.dart';
import '../core/api/api_endpoints.dart';
import '../core/api/api_keys.dart';
import '../core/services/price_alerts_service.dart';
import '../core/utils/egx_symbol.dart';

const String kPriceAlertsBackgroundTaskId =
    'com.almurakib.egyptappstocks.priceAlertsCheck';

@pragma('vm:entry-point')
void priceAlertsCallbackDispatcher() {
  Workmanager().executeTask((taskName, inputData) async {
    WidgetsFlutterBinding.ensureInitialized();
    return BackgroundPriceAlertsWorker.runBackgroundCheck();
  });
}

/// Manages periodic background verification of custom user price alerts when the
/// app is backgrounded or terminated. Schedules work ONLY when active untriggered
/// alerts exist, keeping battery and API consumption minimal.
class BackgroundPriceAlertsWorker {
  BackgroundPriceAlertsWorker._();

  static bool _initialized = false;

  static Future<void> ensureInitialized() async {
    PriceAlertsService.onActiveAlertsChanged = syncSchedule;

    if (kIsWeb || _initialized) return;
    if (defaultTargetPlatform != TargetPlatform.android &&
        defaultTargetPlatform != TargetPlatform.iOS) {
      return;
    }

    try {
      await Workmanager().initialize(priceAlertsCallbackDispatcher);
      _initialized = true;
    } catch (e) {
      if (kDebugMode) {
        debugPrint('Workmanager init skipped: $e');
      }
    }
  }

  static Future<void> syncSchedule(bool hasActiveAlerts) async {
    if (kIsWeb) return;
    if (defaultTargetPlatform != TargetPlatform.android &&
        defaultTargetPlatform != TargetPlatform.iOS) {
      return;
    }
    if (!_initialized) {
      await ensureInitialized();
    }
    if (!_initialized) return;

    try {
      if (!hasActiveAlerts) {
        await Workmanager().cancelByUniqueName(kPriceAlertsBackgroundTaskId);
        return;
      }

      await Workmanager().registerPeriodicTask(
        kPriceAlertsBackgroundTaskId,
        kPriceAlertsBackgroundTaskId,
        frequency: const Duration(minutes: 15),
        existingWorkPolicy: ExistingPeriodicWorkPolicy.update,
        constraints: Constraints(networkType: NetworkType.connected),
      );
    } catch (e) {
      if (kDebugMode) {
        debugPrint('Workmanager schedule sync failed: $e');
      }
    }
  }

  static Future<bool> runBackgroundCheck() async {
    try {
      await ApiKeys.restorePersistedOverrides();
      await PriceAlertsService.instance.reloadFromStorage();
      final activeAlerts = PriceAlertsService.instance.alerts
          .where((a) => a.isActive && !a.isTriggered)
          .toList();

      if (activeAlerts.isEmpty) {
        await syncSchedule(false);
        return true;
      }

      final symbols = activeAlerts
          .map((a) => EgxSymbol.qualify(a.symbol))
          .where((s) => s.isNotEmpty)
          .toSet()
          .toList();
      if (symbols.isEmpty) return true;

      // Single batched quote request covering all active alerted symbols
      final data = await ApiClient.get(
        ApiEndpoints.latest(
          symbol: symbols.join(','),
          getProfile: false,
          type: 'stock',
          subType: 'common',
        ),
        forceRefresh: true,
        cacheTtl: Duration.zero,
      );

      final resp = data['response'];
      if (resp is! List || resp.isEmpty) return true;

      final pricesBySymbol = <String, double>{};
      for (final raw in resp.whereType<Map>()) {
        final ticker =
            (raw['ticker'] ?? raw['symbol'] ?? raw['s'] ?? '').toString().trim();
        if (ticker.isEmpty) continue;
        final exchange = (raw['exchange'] ?? '').toString();
        if (exchange.isNotEmpty &&
            !exchange.toUpperCase().contains('EGX')) {
          continue;
        }
        if (EgxSymbol.exchangeOf(ticker).isNotEmpty &&
            !EgxSymbol.isEgx(ticker)) {
          continue;
        }

        final activeMap = raw['active'] is Map ? raw['active'] as Map : raw;
        final rawPrice = activeMap['c'] ?? raw['c'] ?? raw['price'] ?? raw['last'];
        final price = rawPrice is num
            ? rawPrice.toDouble()
            : double.tryParse((rawPrice ?? '').toString()) ?? 0.0;
        if (price > 0) {
          pricesBySymbol[EgxSymbol.qualify(ticker)] = price;
        }
      }

      if (pricesBySymbol.isNotEmpty) {
        await PriceAlertsService.instance.evaluatePricesMap(pricesBySymbol);
      }

      final stillActive = PriceAlertsService.instance.alerts
          .any((a) => a.isActive && !a.isTriggered);
      if (!stillActive) {
        await syncSchedule(false);
      }

      return true;
    } catch (e) {
      if (kDebugMode) {
        debugPrint('Background price alerts check error: $e');
      }
      return false;
    }
  }
}
