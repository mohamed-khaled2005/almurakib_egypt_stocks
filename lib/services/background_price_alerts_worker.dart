import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';

import '../core/api/api_client.dart';
import '../core/api/api_endpoints.dart';
import '../core/api/api_keys.dart';
import '../core/services/live_socket_service.dart';
import '../core/services/price_alerts_service.dart';
import '../core/utils/egx_symbol.dart';
import 'app_manager_api_service.dart';

const String kPriceAlertsBackgroundTaskId =
    'com.almurakib.egyptappstocks.priceAlertsCheck';
const String kPriceAlertsBackgroundOneOffId =
    'com.almurakib.egyptappstocks.priceAlertsImmediate';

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
        if (defaultTargetPlatform == TargetPlatform.android) {
          await Workmanager().cancelByUniqueName(kPriceAlertsBackgroundOneOffId);
        }
        return;
      }

      await Workmanager().registerPeriodicTask(
        kPriceAlertsBackgroundTaskId,
        kPriceAlertsBackgroundTaskId,
        frequency: const Duration(minutes: 15),
        existingWorkPolicy: ExistingPeriodicWorkPolicy.keep,
        constraints: Constraints(networkType: NetworkType.connected),
      );
    } catch (e) {
      if (kDebugMode) {
        debugPrint('Workmanager schedule sync failed: $e');
      }
    }
  }

  static Future<void> scheduleOneOffCheck({
    Duration delay = const Duration(seconds: 30),
  }) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    if (!_initialized) {
      await ensureInitialized();
    }
    if (!_initialized) return;

    try {
      await Workmanager().registerOneOffTask(
        kPriceAlertsBackgroundOneOffId,
        kPriceAlertsBackgroundTaskId,
        initialDelay: delay,
        existingWorkPolicy: ExistingWorkPolicy.replace,
        constraints: Constraints(networkType: NetworkType.connected),
      );
    } catch (e) {
      if (kDebugMode) {
        debugPrint('Workmanager one-off schedule failed: $e');
      }
    }
  }

  static Future<bool> runBackgroundCheck() async {
    try {
      await ApiKeys.restorePersistedOverrides();
      await PriceAlertsService.instance.reloadFromStorage();

      // Reconcile server alert state first so alerts already pushed via FCM
      // (is_triggered=true on server) are never fired a second time locally.
      try {
        final prefs = await SharedPreferences.getInstance();
        final deviceId = (prefs.getString('app_manager_device_id') ?? '').trim();
        final token = (prefs.getString('app_manager_token') ?? '').trim();
        if (deviceId.isNotEmpty || token.isNotEmpty) {
          final api = AppManagerApiService();
          final platform = defaultTargetPlatform == TargetPlatform.iOS
              ? 'ios'
              : 'android';
          PriceAlertsService.bindRemoteSyncWithDeletesHandler(
            (serialized, deletedIds) => api.syncPriceAlerts(
              deviceId: deviceId,
              platform: platform,
              alerts: serialized,
              deletedIds: deletedIds,
              mergeOnly: true,
              token: token.isNotEmpty ? token : null,
            ),
          );
          final remoteAlerts = await api
              .getPriceAlerts(
                deviceId: deviceId,
                token: token.isNotEmpty ? token : null,
              )
              .timeout(const Duration(seconds: 6));
          await PriceAlertsService.instance.reconcileServerAlerts(
            remoteAlerts,
            additive: true,
          );
        }
      } catch (_) {}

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

      final pricesBySymbol = <String, double>{};
      final changePercentsBySymbol = <String, double>{};

      // 1. LiveSocket-first check (works 24/7 all week, matching in-app live prices)
      try {
        final socketSnapshots = await LiveSocketService.fetchSnapshotBatch(
          symbols,
          timeout: const Duration(seconds: 4),
        );
        for (final entry in socketSnapshots.entries) {
          if (entry.value.price > 0) {
            final q = EgxSymbol.qualify(entry.key);
            pricesBySymbol[q] = entry.value.price;
            final pct = entry.value.changePercent ??
                (entry.value.previousClose != null &&
                        entry.value.previousClose! > 0
                    ? ((entry.value.price - entry.value.previousClose!) /
                            entry.value.previousClose!) *
                        100.0
                    : null);
            if (pct != null) {
              changePercentsBySymbol[q] = pct;
            }
          }
        }
      } catch (_) {}

      // 2. REST API fallback ONLY for symbols with no WebSocket response
      final missingSymbols =
          symbols.where((s) => !pricesBySymbol.containsKey(s)).toList();

      if (missingSymbols.isNotEmpty) {
        final data = await ApiClient.get(
          ApiEndpoints.latest(
            symbol: missingSymbols.join(','),
            getProfile: false,
            type: 'stock',
            subType: 'common',
          ),
          forceRefresh: true,
          cacheTtl: Duration.zero,
        );

        final resp = data['response'];
        if (resp is List && resp.isNotEmpty) {
          for (final raw in resp.whereType<Map>()) {
            final ticker =
                (raw['ticker'] ?? raw['symbol'] ?? raw['s'] ?? '')
                    .toString()
                    .trim();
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
            final rawPrice =
                activeMap['c'] ?? raw['c'] ?? raw['price'] ?? raw['last'];
            final price = rawPrice is num
                ? rawPrice.toDouble()
                : double.tryParse((rawPrice ?? '').toString()) ?? 0.0;
            if (price > 0) {
              final q = EgxSymbol.qualify(ticker);
              pricesBySymbol.putIfAbsent(q, () => price);
              final rawChp =
                  activeMap['chp'] ?? raw['chp'] ?? raw['change_percent'];
              final pct = rawChp is num
                  ? rawChp.toDouble()
                  : double.tryParse(
                      (rawChp ?? '').toString().replaceAll('%', '').trim());
              if (pct != null) {
                changePercentsBySymbol.putIfAbsent(q, () => pct);
              }
            }
          }
        }
      }

      if (pricesBySymbol.isNotEmpty) {
        await PriceAlertsService.instance.evaluatePricesMap(
          pricesBySymbol,
          changePercentsBySymbol: changePercentsBySymbol,
        );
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
