// lib/utils/app_lifecycle_refresh.dart
import 'package:flutter/material.dart';

/// إشارات دورة حياة التطبيق (Resume/Foreground) وتنسيق التحديث الشامل لجميع الشاشات.
class AppLifecycleSignals {
  AppLifecycleSignals._();

  static final ValueNotifier<int> resumeTick = ValueNotifier<int>(0);
  static final ValueNotifier<int> manualRefreshTick = ValueNotifier<int>(0);
  static final ValueNotifier<bool> isRefreshingNotifier =
      ValueNotifier<bool>(false);

  static final Map<int, GlobalKey<RefreshIndicatorState>> _tabRefreshKeys =
      <int, GlobalKey<RefreshIndicatorState>>{};

  static Future<void> Function({bool showSnackBar})? _fullRefreshHandler;
  static Future<void>? _activeFullRefresh;

  static void triggerManualRefresh() {
    manualRefreshTick.value++;
  }

  static void registerTabRefreshKey(
    int tabIndex,
    GlobalKey<RefreshIndicatorState> key,
  ) {
    _tabRefreshKeys[tabIndex] = key;
  }

  static void unregisterTabRefreshKey(
    int tabIndex,
    GlobalKey<RefreshIndicatorState> key,
  ) {
    if (identical(_tabRefreshKeys[tabIndex], key)) {
      _tabRefreshKeys.remove(tabIndex);
    }
  }

  static GlobalKey<RefreshIndicatorState>? refreshKeyForTab(int tabIndex) {
    final key = _tabRefreshKeys[tabIndex];
    final state = key?.currentState;
    if (key != null && state != null && state.mounted) {
      return key;
    }
    return null;
  }

  static void bindFullRefreshHandler(
    Future<void> Function({bool showSnackBar}) handler,
  ) {
    _fullRefreshHandler = handler;
  }

  static void unbindFullRefreshHandler(
    Future<void> Function({bool showSnackBar}) handler,
  ) {
    if (identical(_fullRefreshHandler, handler)) {
      _fullRefreshHandler = null;
    }
  }

  static Future<void> trackActiveFullRefresh(Future<void> future) {
    _activeFullRefresh = future;
    return future.whenComplete(() {
      if (identical(_activeFullRefresh, future)) {
        _activeFullRefresh = null;
      }
    });
  }

  static Future<void> handleTabPullToRefresh({
    required Future<void> Function() fallbackRefresh,
  }) async {
    final active = _activeFullRefresh;
    if (active != null) {
      await active;
      return;
    }

    final handler = _fullRefreshHandler;
    if (handler != null) {
      await handler(showSnackBar: false);
      return;
    }

    await fallbackRefresh();
  }

  static bool _initialized = false;

  /// استدعِ هذه الدالة مرة واحدة (يفضل في main) لتفعيل مراقبة دورة الحياة.
  static void ensureInitialized() {
    if (_initialized) return;
    _initialized = true;

    WidgetsBinding.instance.addObserver(_LifecycleObserver());
  }
}

class _LifecycleObserver with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      AppLifecycleSignals.resumeTick.value++;
    }
  }
}
