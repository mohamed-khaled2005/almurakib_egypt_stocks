import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/services/favorites_service.dart';
import '../core/services/live_socket_service.dart';
import '../core/services/price_alerts_service.dart';
import '../core/utils/egx_symbol.dart';
import '../providers/app_manager_provider.dart';
import '../screens/notifications_screen.dart';
import '../services/background_price_alerts_worker.dart';
import '../services/push_notification_service.dart';

class AppManagerLifecycleObserver extends StatefulWidget {
  const AppManagerLifecycleObserver({
    super.key,
    required this.child,
  });

  final Widget child;

  @override
  State<AppManagerLifecycleObserver> createState() =>
      _AppManagerLifecycleObserverState();
}

class _AppManagerLifecycleObserverState
    extends State<AppManagerLifecycleObserver> with WidgetsBindingObserver {
  StreamSubscription<String>? _tokenRefreshSub;
  AppManagerProvider? _manager;
  bool _updatingLocalFavorites = false;
  bool _lastAuthState = false;
  String _lastRemoteFavoritesSignature = '';
  String _lastLocalFavoritesSignature = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => _bootstrap());
  }

  @override
  void dispose() {
    _tokenRefreshSub?.cancel();
    FavoritesService.favoritesNotifier.removeListener(_handleLocalFavorites);
    _manager?.removeListener(_handleManagerChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final manager = _manager;
    if (manager == null) {
      return;
    }

    if (state == AppLifecycleState.resumed) {
      LiveSocketService.instance.ensureConnected();
      manager.startSessionIfNeeded();
      manager.startAutoRefresh();
      manager.refreshManagedContent(force: false);
      unawaited(PriceAlertsService.instance.reloadFromStorage());
      unawaited(PriceAlertsService.instance.pullAndSyncWithRemote());
      unawaited(NotificationsScreen.syncUnreadCountFromStorage());
      unawaited(PushNotificationService.instance.syncDefaultTopicsIfNeeded());
      unawaited(manager.syncPushToken());
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.detached) {
      manager.stopAutoRefresh();
      manager.endSession();
      final hasActiveAlerts = PriceAlertsService.instance.alerts
          .any((a) => a.isActive && !a.isTriggered);
      if (hasActiveAlerts) {
        unawaited(BackgroundPriceAlertsWorker.scheduleOneOffCheck());
      }
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;

  Future<void> _bootstrap() async {
    if (!mounted) {
      return;
    }

    await FavoritesService.init();
    if (!mounted) {
      return;
    }

    final manager = context.read<AppManagerProvider>();
    _manager = manager;
    _lastAuthState = manager.isAuthenticated;
    manager.addListener(_handleManagerChanged);
    FavoritesService.favoritesNotifier.addListener(_handleLocalFavorites);

    manager.startSessionIfNeeded();
    manager.startAutoRefresh();
    manager.refreshManagedContent();

    unawaited(_bootstrapPushToken(manager));
    await _syncManagerFavoritesToLocal(force: true);
  }

  Future<void> _bootstrapPushToken(AppManagerProvider manager) async {
    try {
      await Future<void>.delayed(const Duration(milliseconds: 600));
      if (!mounted) {
        return;
      }

      await _bindPushToken(manager);
    } catch (_) {
      // Notification bootstrap should not block the app.
    }
  }

  Future<void> _bindPushToken(AppManagerProvider manager) async {
    try {
      await PushNotificationService.instance.initialize();
      if (!mounted) {
        return;
      }

      final token = await PushNotificationService.instance.getToken();
      if (token != null && token.isNotEmpty) {
        await manager.registerPushToken(token);
      }

      _tokenRefreshSub?.cancel();
      _tokenRefreshSub =
          PushNotificationService.instance.onTokenRefresh.listen((newToken) {
        if (kDebugMode && newToken.trim().isNotEmpty) {
          debugPrint('FCM Token refreshed: $newToken');
        }
        manager.registerPushToken(newToken, force: true);
      });
    } catch (_) {
      // Notification bootstrap should not block the app.
    }
  }

  void _handleManagerChanged() {
    final manager = _manager;
    if (manager == null) {
      return;
    }

    final remoteSignature = _signature(manager.preferences.favoriteItems);
    if (remoteSignature != _lastRemoteFavoritesSignature) {
      _lastRemoteFavoritesSignature = remoteSignature;
      unawaited(_syncManagerFavoritesToLocal());
    }

    if (manager.isAuthenticated && !_lastAuthState) {
      unawaited(manager.syncPushToken());
    }

    _lastAuthState = manager.isAuthenticated;
  }

  void _handleLocalFavorites() {
    final manager = _manager;
    if (manager == null || _updatingLocalFavorites) {
      return;
    }

    final items = FavoritesService.favoritesNotifier.value.toList()..sort();
    final localSignature = _signature(items);
    if (localSignature == _lastLocalFavoritesSignature) {
      return;
    }

    _lastLocalFavoritesSignature = localSignature;
    unawaited(
      manager.replaceFavoriteItems(
        items,
        pushRemote: manager.isAuthenticated,
      ),
    );
  }

  Future<void> _syncManagerFavoritesToLocal({bool force = false}) async {
    final manager = _manager;
    if (manager == null) {
      return;
    }

    final remote = List<String>.from(manager.preferences.favoriteItems)..sort();
    final remoteSignature = _signature(remote);
    final local = FavoritesService.favoritesNotifier.value.toList()..sort();
    final localSignature = _signature(local);

    if (!force && remoteSignature == localSignature) {
      return;
    }

    _updatingLocalFavorites = true;
    try {
      await FavoritesService.overwriteFavorites(remote);
      _lastRemoteFavoritesSignature = remoteSignature;
      _lastLocalFavoritesSignature = remoteSignature;
    } finally {
      _updatingLocalFavorites = false;
    }
  }

  String _signature(Iterable<String> values) {
    // Qualify before comparing so a bare `COMI` from the server and a local
    // `EGX:COMI` are treated as the same favorite instead of triggering a
    // needless remote/local overwrite on every startup.
    final sorted = values.map(EgxSymbol.qualify).toList()..sort();
    return sorted.join('|');
  }
}
