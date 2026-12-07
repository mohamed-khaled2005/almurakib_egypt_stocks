import 'dart:async';

import '../api/api_client.dart';
import '../api/api_endpoints.dart';
import '../api/api_keys.dart';
import '../models/market_index_model.dart';
import '../models/stock_model.dart';
import '../models/tasi_index_model.dart';
import '../models/stock_indicator_model.dart';
import '../models/stock_performance_model.dart';
import '../models/stock_forecast_model.dart';
import '../models/financial_data_model.dart';
import '../models/market_status_model.dart';
import '../models/currency_conversion_model.dart';
import '../models/stock_pivot_points_model.dart';
import '../models/company_profile_model.dart';
import '../utils/egx_symbol.dart';
import 'translation_service.dart';
import 'last_update_service.dart';
import 'live_socket_service.dart';

class _CachedItem<T> {
  final T value;
  final DateTime fetchedAt;

  const _CachedItem(this.value, this.fetchedAt);
}

class StockService {
  static List<MarketIndexModel>? _marketIndicesCache;
  static DateTime? _lastIndicesCacheFetch;
  static Future<List<MarketIndexModel>>? _marketIndicesInFlight;
  static MarketStatusModel? _cachedMarketStatus;
  static DateTime? _lastMarketStatusFetch;

  // Cached stocks list to avoid redundant API calls
  static List<StockModel>? _stocksCache;
  static DateTime? _lastStocksCacheFetch;
  static int _stocksCacheCatalogVersion = -1;
  static Future<List<StockModel>>? _stocksInFlight;

  // Cached funds/REITs list
  static List<StockModel>? _fundsCache;
  static DateTime? _lastFundsCacheFetch;
  static Future<List<StockModel>>? _fundsInFlight;

  // Per-symbol short/medium caches & in-flight deduplication
  static final Map<String, _CachedItem<StockModel>> _stockDetailCache = {};
  static final Map<String, Future<StockModel>> _detailInFlight = {};
  static final Map<String, _CachedItem<CompanyProfileModel>> _companyProfileCache =
      {};
  static final Map<String, _CachedItem<FinancialsData>> _financialsCache = {};
  static final Map<String, Future<FinancialsData>> _financialsInFlight = {};

  static const Duration _stocksCacheTtl = Duration(seconds: 45);
  static const Duration _indicesCacheTtl = Duration(seconds: 30);
  static const Duration _detailCacheTtl = Duration(seconds: 30);
  static const Duration _forceRefreshMinGap = Duration(seconds: 2);

  static bool get hasFreshStocksCache =>
      _stocksCache != null &&
      _stocksCache!.isNotEmpty &&
      _lastStocksCacheFetch != null &&
      DateTime.now().difference(_lastStocksCacheFetch!) < _stocksCacheTtl;

  static List<StockModel>? get cachedStocks => _stocksCache == null
      ? null
      : mergeLatestSocketQuotes(_stocksCache!);

  static StreamSubscription<LivePriceUpdate>? _socketCacheSubscription;

  static void ensureSocketCacheBinding() {
    _socketCacheSubscription ??=
        LiveSocketService.instance.priceStream.listen(_applyLiveUpdateToCaches);
  }

  static void _applyLiveUpdateToCaches(LivePriceUpdate update) {
    if (update.price <= 0 || update.symbol.isEmpty) return;

    if (_stocksCache != null && _stocksCache!.isNotEmpty) {
      for (int i = 0; i < _stocksCache!.length; i++) {
        final item = _stocksCache![i];
        if (item.canUseWebSocket && item.matchesSymbol(update.symbol)) {
          _stocksCache![i] = item.applyLiveUpdate(update);
        }
      }
    }

    for (final entry in _stockDetailCache.entries.toList()) {
      final cachedStock = entry.value.value;
      if (cachedStock.canUseWebSocket &&
          cachedStock.matchesSymbol(update.symbol)) {
        final updated = cachedStock.applyLiveUpdate(update);
        _stockDetailCache[entry.key] =
            _CachedItem<StockModel>(updated, DateTime.now());
      }
    }
  }

  static StockModel mergeLatestSocketQuote(StockModel stock) {
    if (!stock.canUseWebSocket) return stock;
    final live = LiveSocketService.instance.getLatestPrice(stock.symbol) ??
        LiveSocketService.instance.getLatestPrice(stock.id);
    return live != null ? stock.applyLiveUpdate(live) : stock;
  }

  static List<StockModel> mergeLatestSocketQuotes(List<StockModel> stocks) {
    return stocks.map(mergeLatestSocketQuote).toList();
  }

  static List<StockModel> mergeSocketUpdateIntoList(
    List<StockModel> stocks,
    LivePriceUpdate update,
  ) {
    if (update.price <= 0 || stocks.isEmpty) return stocks;
    bool changed = false;
    final next = List<StockModel>.from(stocks);
    for (int i = 0; i < next.length; i++) {
      final item = next[i];
      if (item.canUseWebSocket && item.matchesSymbol(update.symbol)) {
        next[i] = item.applyLiveUpdate(update);
        changed = true;
      }
    }
    return changed ? next : stocks;
  }

  static StockModel? _findCachedSymbol(String rawSymbol) {
    final canonical = EgxSymbol.qualify(rawSymbol);
    if (canonical.isNotEmpty) {
      final detailCached = _stockDetailCache[canonical]?.value;
      if (detailCached != null && detailCached.price > 0) {
        return detailCached;
      }
    }
    if (_stocksCache != null) {
      for (final item in _stocksCache!) {
        if (item.matchesSymbol(rawSymbol) && item.price > 0) {
          return item;
        }
      }
    }
    if (_fundsCache != null) {
      for (final item in _fundsCache!) {
        if (item.matchesSymbol(rawSymbol) && item.price > 0) {
          return item;
        }
      }
    }
    return null;
  }

  static StockModel? _buildSocketBackedStock(
    String rawSymbol,
    LivePriceUpdate live,
  ) {
    if (live.price <= 0) return null;
    final canonical = EgxSymbol.qualify(rawSymbol);
    if (canonical.isEmpty || !EgxSymbol.isEgx(canonical)) return null;
    final shortId = EgxSymbol.stripExchange(canonical);
    final arName =
        TranslationService.getArabicNameDirect(id: shortId, symbol: canonical);
    final cachedProfile = _companyProfileCache[canonical]?.value;

    return StockModel.fromLivePriceUpdate(
      live,
      arabicName: (arName != null && arName.trim().isNotEmpty)
          ? arName.trim()
          : cachedProfile?.nameAr,
      englishName: cachedProfile?.name,
      selfLogo: cachedProfile?.selfLogo,
      sector: cachedProfile?.sector,
      isin: cachedProfile?.isin,
    );
  }

  static List<StockModel> resolveCachedSymbols(List<String> symbols) {
    if (symbols.isEmpty) return const <StockModel>[];
    ensureSocketCacheBinding();
    final resolved = <StockModel>[];
    for (final sym in symbols) {
      final found = _findCachedSymbol(sym);
      if (found != null) {
        resolved.add(mergeLatestSocketQuote(found));
        continue;
      }
      final live = LiveSocketService.instance.getLatestPrice(sym);
      if (live != null && live.price > 0) {
        final built = _buildSocketBackedStock(sym, live);
        if (built != null) {
          resolved.add(built);
        }
      }
    }
    return resolved;
  }

  static void clearStocksCache() {
    _stocksCache = null;
    _lastStocksCacheFetch = null;
    _stocksCacheCatalogVersion = -1;
  }

  static void resetAllCachesForTest() {
    _socketCacheSubscription?.cancel();
    _socketCacheSubscription = null;
    clearIndicesCache();
    clearStocksCache();
    _marketIndicesInFlight = null;
    _cachedMarketStatus = null;
    _lastMarketStatusFetch = null;
    _stocksInFlight = null;
    _fundsCache = null;
    _lastFundsCacheFetch = null;
    _fundsInFlight = null;
    _stockDetailCache.clear();
    _detailInFlight.clear();
    _companyProfileCache.clear();
    _financialsCache.clear();
    _financialsInFlight.clear();
  }

  static Future<TasiIndexModel> getTasiIndex() async {
    final indices = await getMarketIndices();
    if (indices.isEmpty) {
      throw Exception('لا توجد بيانات للمؤشر');
    }

    final mainIndex = indices.firstWhere(
      (item) => _tickerMatches(item.ticker, ApiKeys.egyptMainIndexTicker),
      orElse: () => indices.first,
    );

    return TasiIndexModel(
      value: mainIndex.value,
      change: mainIndex.change,
      changePercent: mainIndex.changePercent,
      updateTimeUtc: mainIndex.updateTimeUtc,
      indexSymbol: mainIndex.ticker,
    );
  }

  static void clearIndicesCache() {
    _marketIndicesCache = null;
    _lastIndicesCacheFetch = null;
  }

  /// Marks in-memory caches stale so an explicit user refresh always fetches
  /// fresh data immediately without discarding existing fallback data if offline.
  static void expireFreshnessWindows() {
    _lastIndicesCacheFetch = null;
    _lastStocksCacheFetch = null;
    _lastFundsCacheFetch = null;
    _lastMarketStatusFetch = null;
  }

  static Future<List<MarketIndexModel>> getMarketIndices({
    bool forceRefresh = false,
  }) async {
    final now = DateTime.now();
    if (!forceRefresh &&
        _marketIndicesCache != null &&
        _lastIndicesCacheFetch != null &&
        now.difference(_lastIndicesCacheFetch!) < _indicesCacheTtl) {
      return _marketIndicesCache!;
    }

    if (forceRefresh &&
        _marketIndicesCache != null &&
        _lastIndicesCacheFetch != null &&
        now.difference(_lastIndicesCacheFetch!) < _forceRefreshMinGap) {
      return _marketIndicesCache!;
    }

    if (_marketIndicesInFlight != null) {
      return _marketIndicesInFlight!;
    }

    final future = _loadMarketIndices(forceRefresh: forceRefresh);
    _marketIndicesInFlight = future;
    try {
      final indices = await future;
      if (indices.isNotEmpty) {
        _marketIndicesCache = indices;
        _lastIndicesCacheFetch = DateTime.now();
      }
      return indices;
    } catch (_) {
      if (_marketIndicesCache != null && _marketIndicesCache!.isNotEmpty) {
        return _marketIndicesCache!;
      }
      rethrow;
    } finally {
      if (identical(_marketIndicesInFlight, future)) {
        _marketIndicesInFlight = null;
      }
    }
  }

  static Future<List<MarketIndexModel>> _loadMarketIndices({
    bool forceRefresh = false,
  }) async {
    // 1. Ensure latest translations and managed indices are loaded from Manager
    await TranslationService.getTranslations();

    // 2. Fetch live EGX index quotes from API Gateway
    final liveByNormalizedKey = <String, MarketIndexModel>{};
    try {
      final latestData = await ApiClient.get(
        ApiEndpoints.indicesLatest(exchange: ApiKeys.egyptExchange),
        forceRefresh: forceRefresh,
      );
      LastUpdateService.updateFromApi(latestData);

      final latestResponse = latestData['response'];
      if (latestResponse is List) {
        for (final entry in latestResponse.whereType<Map>()) {
          final rawExchange = (entry['exchange'] ?? '').toString();
          final rawTicker =
              (entry['ticker'] ?? entry['symbol'] ?? '').toString();
          if (!EgxSymbol.isEgxIndex(rawTicker, exchangeHeader: rawExchange)) {
            continue;
          }
          if (TranslationService.isBlocked(rawTicker)) {
            continue;
          }
          final m = MarketIndexModel.fromJson(Map<String, dynamic>.from(entry));
          final key = TranslationService.normalizeIndexKey(m.ticker);
          if (key.isNotEmpty) {
            liveByNormalizedKey[key] = m;
          }
        }
      }
    } catch (_) {
      // Proceed gracefully even if live prices endpoint is temporarily down
    }

    // 3. Dynamic binding with Manager: strictly allow EGX indices only
    if (TranslationService.hasManagedIndices) {
      final result = <MarketIndexModel>[];
      final seenKeys = <String>{};
      for (final managed in TranslationService.managedIndices) {
        if (!EgxSymbol.isEgxIndex(managed.symbol) ||
            TranslationService.isBlocked(managed.symbol)) {
          continue;
        }
        final normKey = TranslationService.normalizeIndexKey(managed.symbol);
        if (normKey.isEmpty || !seenKeys.add(normKey)) {
          continue;
        }

        MarketIndexModel? matchedLive;
        for (final entry in liveByNormalizedKey.entries) {
          if (TranslationService.matchIndexSymbols(managed.symbol, entry.key)) {
            matchedLive = entry.value;
            break;
          }
        }

        final preferredName = managed.preferredName;
        final canonicalTicker = (matchedLive != null &&
                matchedLive.ticker.isNotEmpty &&
                EgxSymbol.isEgxIndex(matchedLive.ticker))
            ? EgxSymbol.qualify(matchedLive.ticker)
            : EgxSymbol.qualify(managed.symbol);

        if (matchedLive != null && matchedLive.value > 0) {
          result.add(
            matchedLive.copyWith(
              ticker: canonicalTicker,
              name: preferredName,
              hasMarketData: true,
            ),
          );
        } else {
          result.add(
            MarketIndexModel(
              ticker: canonicalTicker,
              name: preferredName,
              value: 0.0,
              change: 0.0,
              changePercent: 0.0,
              hasMarketData: false,
            ),
          );
        }
      }
      if (result.isNotEmpty) {
        return result;
      }
    }

    // 4. EGX-only fallback from indices_latest (never calls deprecated 404 indices_list)
    final seenTickers = <String>{};
    final fallbackIndices = <MarketIndexModel>[];
    for (final index in liveByNormalizedKey.values) {
      final canonical = EgxSymbol.qualify(index.ticker);
      final normKey = TranslationService.normalizeIndexKey(canonical);
      if (normKey.isEmpty || !seenTickers.add(normKey)) {
        continue;
      }
      if (TranslationService.isBlocked(canonical) ||
          !EgxSymbol.isEgxIndex(canonical)) {
        continue;
      }
      final resolvedName = TranslationService.resolveIndexDisplayName(
        ticker: canonical,
        fallbackName: index.name,
      );
      fallbackIndices.add(
        index.copyWith(
          ticker: canonical,
          name: resolvedName,
          hasMarketData: index.value > 0,
        ),
      );
    }

    fallbackIndices.sort((a, b) {
      final aMain = _tickerMatches(a.ticker, ApiKeys.egyptMainIndexTicker) ? 0 : 1;
      final bMain = _tickerMatches(b.ticker, ApiKeys.egyptMainIndexTicker) ? 0 : 1;
      return aMain.compareTo(bMain);
    });

    return fallbackIndices;
  }

  static bool _tickerMatches(String actual, String expected) {
    return _normalizeTicker(actual) == _normalizeTicker(expected);
  }

  static String _normalizeTicker(String value) {
    return value.trim().toUpperCase();
  }

  static Future<List<StockModel>> getTopGainers({int limit = 10}) async {
    ensureSocketCacheBinding();
    if (hasFreshStocksCache && _stocksCache!.length >= 50) {
      final gainers = mergeLatestSocketQuotes(_stocksCache!)
          .where((s) => s.price > 0 && s.changePercent > 0)
          .toList()
        ..sort((a, b) => b.changePercent.compareTo(a.changePercent));
      return gainers.take(limit).toList();
    }

    await TranslationService.getTranslations();
    final data = await ApiClient.get(
      ApiEndpoints.latest(
        country: ApiKeys.defaultCountry,
        sortBy: 'chp_desc',
        perPage: limit * 3,
        page: 1,
        getProfile: true,
        type: 'stock',
        subType: 'common',
      ),
    );

    LastUpdateService.updateFromApi(data);

    final stocks = _parseStocks(data);
    final attached = await attachArabicNames(stocks);
    final allowed = mergeLatestSocketQuotes(
      attached
          .where((s) =>
              TranslationService.isStockAllowed(s.symbol, s.id) &&
              s.price > 0 &&
              s.changePercent > 0)
          .take(limit)
          .toList(),
    );

    LiveSocketService.instance.subscribeBatch(
      allowed.where((s) => s.canUseWebSocket).map((s) => s.symbol).toList(),
    );
    return allowed;
  }

  static Future<List<StockModel>> getTopLosers({int limit = 10}) async {
    ensureSocketCacheBinding();
    if (hasFreshStocksCache && _stocksCache!.length >= 50) {
      final losers = mergeLatestSocketQuotes(_stocksCache!)
          .where((s) => s.price > 0 && s.changePercent < 0)
          .toList()
        ..sort((a, b) => a.changePercent.compareTo(b.changePercent));
      return losers.take(limit).toList();
    }

    await TranslationService.getTranslations();
    final data = await ApiClient.get(
      ApiEndpoints.latest(
        country: ApiKeys.defaultCountry,
        sortBy: 'chp_asc',
        perPage: limit * 3,
        page: 1,
        getProfile: true,
        type: 'stock',
        subType: 'common',
      ),
    );

    LastUpdateService.updateFromApi(data);

    final stocks = _parseStocks(data);
    final attached = await attachArabicNames(stocks);
    final allowed = mergeLatestSocketQuotes(
      attached
          .where((s) =>
              TranslationService.isStockAllowed(s.symbol, s.id) &&
              s.price > 0 &&
              s.changePercent < 0)
          .take(limit)
          .toList(),
    );

    LiveSocketService.instance.subscribeBatch(
      allowed.where((s) => s.canUseWebSocket).map((s) => s.symbol).toList(),
    );
    return allowed;
  }

  static bool _matchesSymbolOrId(StockModel a, String query) {
    return a.matchesSymbol(query);
  }

  static Future<List<StockModel>> getBySymbols(
    List<String> symbols, {
    bool forceRefresh = false,
  }) async {
    if (symbols.isEmpty) return [];
    ensureSocketCacheBinding();
    await TranslationService.getTranslations();
    final allowedSymbols =
        symbols.where((s) => TranslationService.isStockAllowed(s)).toList();
    if (allowedSymbols.isEmpty) return [];

    // 1. LiveSocket-first: immediately subscribe requested symbols and wait
    // briefly for real-time snapshots when the socket is active.
    await LiveSocketService.instance.subscribeAndAwaitQuotes(allowedSymbols);

    final resolvedByKey = <String, StockModel>{};
    final missingSymbols = <String>[];

    void resolveFromSocketAndCache(List<String> targets) {
      missingSymbols.clear();
      final socketLive = LiveSocketService.instance.isAuthenticated;
      final canServeFromCache =
          !forceRefresh && (hasFreshStocksCache || socketLive);

      for (final sym in targets) {
        final key = EgxSymbol.qualify(sym);
        final live = LiveSocketService.instance.getLatestPrice(sym);
        final cached = _findCachedSymbol(sym);

        if (live != null && live.price > 0) {
          if (cached != null) {
            resolvedByKey[key] = cached.applyLiveUpdate(live);
          } else {
            final built = _buildSocketBackedStock(sym, live);
            if (built != null) {
              resolvedByKey[key] = built;
            }
          }
          if (resolvedByKey.containsKey(key)) continue;
        }

        if (canServeFromCache && cached != null) {
          resolvedByKey[key] = mergeLatestSocketQuote(cached);
        } else {
          missingSymbols.add(sym);
        }
      }
    }

    resolveFromSocketAndCache(allowedSymbols);

    if (missingSymbols.isEmpty) {
      final matches = allowedSymbols
          .map((s) => resolvedByKey[EgxSymbol.qualify(s)])
          .whereType<StockModel>()
          .toList();
      LiveSocketService.instance.subscribeBatch(
        matches.where((s) => s.canUseWebSocket).map((s) => s.symbol).toList(),
      );
      return matches;
    }

    // 2. Cold-start batched market load fallback (populations logos & full list in 1 call)
    if (_stocksCache == null || _stocksCache!.isEmpty) {
      try {
        await getStocksList();
        resolveFromSocketAndCache(allowedSymbols);
      } catch (_) {}
    }

    if (missingSymbols.isEmpty) {
      final matches = allowedSymbols
          .map((s) => resolvedByKey[EgxSymbol.qualify(s)])
          .whereType<StockModel>()
          .toList();
      LiveSocketService.instance.subscribeBatch(
        matches.where((s) => s.canUseWebSocket).map((s) => s.symbol).toList(),
      );
      return matches;
    }

    // 3. REST API fallback strictly for symbols missing from WebSocket & cache
    try {
      final joined = missingSymbols.map(EgxSymbol.qualify).join(',');
      final data = await ApiClient.get(
        ApiEndpoints.latest(
          symbol: joined,
          getProfile: true,
          type: 'stock',
          subType: 'common',
        ),
        forceRefresh: forceRefresh,
      );

      LastUpdateService.updateFromApi(data);

      final stocks = _parseStocks(data);
      final attached = await attachArabicNames(stocks);

      // Enrich with selfLogo from _stocksCache if missing & merge socket quote
      final enriched = attached.map((s) {
        var item = s;
        if ((item.selfLogo == null || item.selfLogo!.trim().isEmpty) &&
            _stocksCache != null &&
            _stocksCache!.isNotEmpty) {
          for (final cached in _stocksCache!) {
            if (_matchesSymbolOrId(cached, item.symbol) ||
                _matchesSymbolOrId(cached, item.id)) {
              if (cached.selfLogo != null &&
                  cached.selfLogo!.trim().isNotEmpty) {
                item = item.copyWith(selfLogo: cached.selfLogo);
                break;
              }
            }
          }
        }
        return mergeLatestSocketQuote(item);
      }).toList();

      for (final s in enriched) {
        if (TranslationService.isStockAllowed(s.symbol, s.id)) {
          _cacheDetailAndProfile(s);
          resolvedByKey[EgxSymbol.qualify(s.symbol)] = s;
        }
      }
    } catch (_) {
      // Keep any socket-resolved or stale cached symbols even if REST fallback fails
      for (final sym in missingSymbols) {
        final key = EgxSymbol.qualify(sym);
        if (!resolvedByKey.containsKey(key)) {
          final stale = _findCachedSymbol(sym);
          if (stale != null) {
            resolvedByKey[key] = mergeLatestSocketQuote(stale);
          }
        }
      }
    }

    final combined = <StockModel>[];
    for (final sym in allowedSymbols) {
      final match = resolvedByKey[EgxSymbol.qualify(sym)];
      if (match != null &&
          TranslationService.isStockAllowed(match.symbol, match.id)) {
        combined.add(match);
      }
    }

    LiveSocketService.instance.subscribeBatch(
      combined.where((s) => s.canUseWebSocket).map((s) => s.symbol).toList(),
    );
    return combined;
  }

  static Future<List<StockModel>> getStocksList({
    int perPage = 500,
    int page = 1,
    bool forceRefresh = false,
  }) async {
    ensureSocketCacheBinding();
    await TranslationService.getTranslations();
    final now = DateTime.now();

    if (page == 1 &&
        _stocksCache != null &&
        _stocksCache!.isNotEmpty &&
        _lastStocksCacheFetch != null &&
        _stocksCacheCatalogVersion == TranslationService.catalogVersion) {
      final age = now.difference(_lastStocksCacheFetch!);
      if ((!forceRefresh && age < _stocksCacheTtl) ||
          (forceRefresh && age < _forceRefreshMinGap)) {
        final merged = mergeLatestSocketQuotes(_stocksCache!);
        return perPage < merged.length ? merged.take(perPage).toList() : merged;
      }
    }

    if (page == 1 && _stocksInFlight != null) {
      final existing = mergeLatestSocketQuotes(await _stocksInFlight!);
      return perPage < existing.length
          ? existing.take(perPage).toList()
          : existing;
    }

    // Single Smart API call (`advance?merge=latest,profile`) — already includes selfLogo
    final requestPerPage = page == 1 && perPage < 500 ? 500 : perPage;
    final future = _fetchStocksPage(
      perPage: requestPerPage,
      page: page,
      forceRefresh: forceRefresh,
    );

    if (page == 1) {
      _stocksInFlight = future;
    }

    try {
      final allowed = await future;
      if (page == 1) {
        _stocksCache = allowed;
        _lastStocksCacheFetch = DateTime.now();
        _stocksCacheCatalogVersion = TranslationService.catalogVersion;
      }
      final merged = mergeLatestSocketQuotes(allowed);
      return perPage < merged.length ? merged.take(perPage).toList() : merged;
    } catch (_) {
      if (page == 1 && _stocksCache != null && _stocksCache!.isNotEmpty) {
        final merged = mergeLatestSocketQuotes(_stocksCache!);
        return perPage < merged.length ? merged.take(perPage).toList() : merged;
      }
      if (page == 1) {
        final socketFallback = LiveSocketService.instance.latestUpdatesSnapshot
            .map((u) => _buildSocketBackedStock(u.symbol, u))
            .whereType<StockModel>()
            .where((s) => TranslationService.isStockAllowed(s.symbol, s.id))
            .toList();
        if (socketFallback.isNotEmpty) {
          return perPage < socketFallback.length
              ? socketFallback.take(perPage).toList()
              : socketFallback;
        }
      }
      rethrow;
    } finally {
      if (page == 1 && identical(_stocksInFlight, future)) {
        _stocksInFlight = null;
      }
    }
  }

  static Future<List<StockModel>> _fetchStocksPage({
    required int perPage,
    required int page,
    required bool forceRefresh,
  }) async {
    final latestData = await ApiClient.get(
      ApiEndpoints.latest(
        country: ApiKeys.defaultCountry,
        perPage: perPage,
        page: page,
        getProfile: true,
        type: 'stock',
        subType: 'common',
      ),
      forceRefresh: forceRefresh,
    );

    LastUpdateService.updateFromApi(latestData);

    final latestStocks = _parseStocks(latestData);
    final result = await attachArabicNames(latestStocks);
    final allowed = mergeLatestSocketQuotes(
      result
          .where((s) => TranslationService.isStockAllowed(s.symbol, s.id))
          .toList(),
    );

    for (final stock in allowed) {
      _cacheDetailAndProfile(stock);
    }

    LiveSocketService.instance.subscribeBatch(
      allowed.where((s) => s.canUseWebSocket).map((s) => s.symbol).toList(),
    );

    return allowed;
  }

  /// ✅ Fetch Investment Funds (صناديق الاستثمار) with 10m cache & dedup
  /// CRITICAL ARCHITECTURAL RULE: Funds/REITs are strictly REST API only (never WebSocket).
  static Future<List<StockModel>> getAssetsByCategory(
    String category, {
    bool forceRefresh = false,
  }) async {
    final cat = category.toLowerCase().trim();
    if (cat == 'funds' ||
        cat == 'fund' ||
        cat == 'reits' ||
        cat == 'reit' ||
        cat == 'etfs' ||
        cat == 'etf') {
      final now = DateTime.now();
      if (!forceRefresh &&
          _fundsCache != null &&
          _lastFundsCacheFetch != null &&
          now.difference(_lastFundsCacheFetch!) < const Duration(minutes: 10)) {
        return _fundsCache!;
      }

      if (_fundsInFlight != null) {
        return _fundsInFlight!;
      }

      final future = _fetchFunds(forceRefresh: forceRefresh);
      _fundsInFlight = future;
      try {
        final allowed = await future;
        _fundsCache = allowed;
        _lastFundsCacheFetch = DateTime.now();
        return allowed;
      } catch (_) {
        return _fundsCache ?? <StockModel>[];
      } finally {
        if (identical(_fundsInFlight, future)) {
          _fundsInFlight = null;
        }
      }
    }

    return getStocksList();
  }

  static Future<List<StockModel>> _fetchFunds({
    required bool forceRefresh,
  }) async {
    try {
      await TranslationService.getTranslations();
      final data = await ApiClient.get(
        ApiEndpoints.latest(
          country: ApiKeys.defaultCountry,
          exchange: ApiKeys.egyptExchange,
          getProfile: true,
          type: 'fund',
          perPage: 100,
        ),
        forceRefresh: forceRefresh,
      );
      final stocks = _parseStocks(data);
      if (stocks.isEmpty) return <StockModel>[];
      final attached = await attachArabicNames(stocks);
      return attached
          .where((s) => TranslationService.isStockAllowed(s.symbol, s.id))
          .toList();
    } catch (_) {
      return _fundsCache ?? <StockModel>[];
    }
  }

  static void _cacheDetailAndProfile(
    StockModel stock, {
    Map<String, dynamic>? rawResponseMap,
  }) {
    final key = EgxSymbol.qualify(stock.symbol);
    if (key.isEmpty) return;
    final now = DateTime.now();
    _stockDetailCache[key] = _CachedItem<StockModel>(stock, now);

    if (rawResponseMap != null) {
      _companyProfileCache[key] = _CachedItem<CompanyProfileModel>(
        CompanyProfileModel.fromJson(
          {'response': rawResponseMap},
          symbol: stock.symbol,
          nameAr: stock.displayName,
        ),
        now,
      );
    } else if (stock.sector != null ||
        stock.isin != null ||
        stock.name.trim().isNotEmpty) {
      _companyProfileCache[key] = _CachedItem<CompanyProfileModel>(
        CompanyProfileModel(
          ticker: key,
          symbol: key,
          name: stock.name.trim().isNotEmpty ? stock.name : stock.displayName,
          nameAr: stock.arabicName ?? stock.displayName,
          sector: stock.sector ?? '',
          isin: stock.isin ?? '',
          currency: 'EGP',
          exchange: ApiKeys.egyptExchange,
          subType: stock.subType.isNotEmpty ? stock.subType : 'common',
          selfLogo: stock.selfLogo,
        ),
        now,
      );
    }
  }

  static Future<StockModel> getStockDetail(
    String symbol, {
    StockModel? seed,
    bool forceRefresh = false,
  }) async {
    ensureSocketCacheBinding();
    final canonical = EgxSymbol.qualify(symbol);
    final now = DateTime.now();

    if (!forceRefresh) {
      final liveQuote = (seed == null || seed.canUseWebSocket)
          ? LiveSocketService.instance.getLatestPrice(canonical)
          : null;
      if (liveQuote != null && liveQuote.price > 0) {
        final base = _stockDetailCache[canonical]?.value ??
            _findCachedSymbol(canonical) ??
            seed;
        if (base != null && base.canUseWebSocket) {
          final updated = base.applyLiveUpdate(liveQuote);
          _cacheDetailAndProfile(updated);
          LiveSocketService.instance.subscribe(updated.symbol);
          return updated;
        }
      }

      final cached = _stockDetailCache[canonical];
      final isLiveOrFresh = cached != null &&
          cached.value.price > 0 &&
          (LiveSocketService.instance.isAuthenticated ||
              now.difference(cached.fetchedAt) < _detailCacheTtl);
      if (isLiveOrFresh) {
        final merged = mergeLatestSocketQuote(cached.value);
        if (merged.canUseWebSocket) {
          LiveSocketService.instance.subscribe(merged.symbol);
        }
        return merged;
      }

      if (hasFreshStocksCache || LiveSocketService.instance.isAuthenticated) {
        final found = _findCachedSymbol(canonical);
        if (found != null && found.price > 0) {
          final merged = mergeLatestSocketQuote(found);
          _cacheDetailAndProfile(merged);
          if (merged.canUseWebSocket) {
            LiveSocketService.instance.subscribe(merged.symbol);
          }
          return merged;
        }
      }
    }

    if (_detailInFlight.containsKey(canonical)) {
      return _detailInFlight[canonical]!;
    }

    final future =
        _fetchStockDetail(canonical, seed: seed, forceRefresh: forceRefresh);
    _detailInFlight[canonical] = future;
    try {
      return await future;
    } catch (_) {
      final stale = _stockDetailCache[canonical]?.value;
      if (stale != null) return mergeLatestSocketQuote(stale);
      if (seed != null) return mergeLatestSocketQuote(seed);
      rethrow;
    } finally {
      if (identical(_detailInFlight[canonical], future)) {
        _detailInFlight.remove(canonical);
      }
    }
  }

  static Future<StockModel> _fetchStockDetail(
    String canonical, {
    StockModel? seed,
    required bool forceRefresh,
  }) async {
    final isFundOrIndex = seed != null &&
        (seed.isFund || seed.isReit || seed.isEtf || seed.isIndex);
    final data = await ApiClient.get(
      ApiEndpoints.latest(
        symbol: canonical,
        getProfile: true,
        type: isFundOrIndex ? seed.type : 'stock',
        subType: isFundOrIndex ? seed.subType : 'common',
      ),
      forceRefresh: forceRefresh,
    );

    LastUpdateService.updateFromApi(data);

    final list = _parseStocks(data);
    if (list.isEmpty) throw Exception('لم يتم العثور على بيانات السهم');

    final exact =
        list.where((stock) => EgxSymbol.matches(stock.symbol, canonical)).toList();
    final selected = exact.isNotEmpty ? exact.first : list.first;

    final translated = await attachArabicNames([selected]);
    var result = translated.first;

    if ((result.selfLogo == null || result.selfLogo!.trim().isEmpty)) {
      final seedLogo = seed?.selfLogo?.trim();
      if (seedLogo != null && seedLogo.isNotEmpty) {
        result = result.copyWith(selfLogo: seedLogo);
      } else if (_stocksCache != null && _stocksCache!.isNotEmpty) {
        for (final cached in _stocksCache!) {
          if (_matchesSymbolOrId(cached, result.symbol) ||
              _matchesSymbolOrId(cached, result.id)) {
            if (cached.selfLogo != null && cached.selfLogo!.trim().isNotEmpty) {
              result = result.copyWith(selfLogo: cached.selfLogo);
              break;
            }
          }
        }
      }
    }

    result = mergeLatestSocketQuote(result);

    final rawList = data['response'];
    Map<String, dynamic>? rawSelected;
    if (rawList is List) {
      rawSelected = EgxSymbol.pickPreferred(rawList, symbol: canonical);
    }
    _cacheDetailAndProfile(result, rawResponseMap: rawSelected);

    if (result.canUseWebSocket) {
      LiveSocketService.instance.subscribe(result.symbol);
    }

    return result;
  }

  /// ✅ Unified cached History call (prevents duplicate 1y + 1h requests)
  static Future<Map<String, dynamic>> getHistory({
    required String symbol,
    String period = '1d',
    int length = 300,
    bool isIndex = false,
    bool forceRefresh = false,
  }) {
    final endpoint = ApiEndpoints.history(
      symbol: symbol,
      period: period,
      length: length,
      isIndex: isIndex,
    );
    return ApiClient.get(endpoint, forceRefresh: forceRefresh);
  }

  static Future<StockIndicatorModel> getIndicators(
    String symbol, {
    bool isIndex = false,
    bool forceRefresh = false,
  }) async {
    final data = await ApiClient.get(
      ApiEndpoints.indicators(symbol: symbol, isIndex: isIndex),
      forceRefresh: forceRefresh,
    );
    LastUpdateService.updateFromApi(data);
    return StockIndicatorModel.fromJson(data, symbol: symbol);
  }

  static Future<StockPerformanceModel> getPerformance(
    String symbol, {
    bool isIndex = false,
    bool forceRefresh = false,
  }) async {
    try {
      final data = await ApiClient.get(
        ApiEndpoints.performance(symbol: symbol, isIndex: isIndex),
        forceRefresh: forceRefresh,
      );
      LastUpdateService.updateFromApi(data);
      return StockPerformanceModel.fromJson(data, symbol: symbol);
    } catch (_) {
      return StockPerformanceModel.fallback(symbol);
    }
  }

  // ===================================================================
  // ✅ Analyst Forecasts (توقعات المحللين)
  // ===================================================================
  static Future<StockForecast> getForecast(
    String symbol, {
    bool forceRefresh = false,
  }) async {
    try {
      final url = ApiEndpoints.forecast(symbol: symbol);
      final data = await ApiClient.get(url, forceRefresh: forceRefresh);
      final resp = data['response'];
      if (resp is Map) {
        final responseMap = Map<String, dynamic>.from(resp);
        final stockMap = EgxSymbol.pickPreferredEntry(
              responseMap,
              symbol: symbol,
            ) ??
            resp.values.firstWhere((v) => v is Map, orElse: () => null);
        if (stockMap is Map) {
          return StockForecast.fromJson(Map<String, dynamic>.from(stockMap));
        }
      }
      return StockForecast(ticker: symbol);
    } catch (_) {
      return StockForecast(ticker: symbol);
    }
  }

  // ===================================================================
  // ✅ Financial Statements & Ratios (القوائم المالية والنسب)
  // ===================================================================
  static Future<FinancialsData> getFinancials(
    String symbol, {
    bool forceRefresh = false,
  }) async {
    final canonical = EgxSymbol.qualify(symbol);
    final now = DateTime.now();
    if (!forceRefresh) {
      final cached = _financialsCache[canonical];
      if (cached != null &&
          now.difference(cached.fetchedAt) < const Duration(minutes: 15)) {
        return cached.value;
      }
    }

    if (_financialsInFlight.containsKey(canonical)) {
      return _financialsInFlight[canonical]!;
    }

    final future = _fetchFinancials(canonical, forceRefresh: forceRefresh);
    _financialsInFlight[canonical] = future;
    try {
      final result = await future;
      _financialsCache[canonical] =
          _CachedItem<FinancialsData>(result, DateTime.now());
      return result;
    } catch (_) {
      return _financialsCache[canonical]?.value ?? FinancialsData(ticker: symbol);
    } finally {
      if (identical(_financialsInFlight[canonical], future)) {
        _financialsInFlight.remove(canonical);
      }
    }
  }

  static Future<FinancialsData> _fetchFinancials(
    String symbol, {
    required bool forceRefresh,
  }) async {
    try {
      final futures = await Future.wait([
        ApiClient.get(
          ApiEndpoints.statistics(symbol: symbol),
          forceRefresh: forceRefresh,
        ).catchError((_) => <String, dynamic>{}),
        ApiClient.get(
          ApiEndpoints.balanceSheet(symbol: symbol),
          forceRefresh: forceRefresh,
        ).catchError((_) => <String, dynamic>{}),
        ApiClient.get(
          ApiEndpoints.incomeStatements(symbol: symbol),
          forceRefresh: forceRefresh,
        ).catchError((_) => <String, dynamic>{}),
        ApiClient.get(
          ApiEndpoints.cashFlow(symbol: symbol),
          forceRefresh: forceRefresh,
        ).catchError((_) => <String, dynamic>{}),
      ]);

      final statData = futures[0]['response'];
      final balanceData = futures[1]['response'];
      final incomeData = futures[2]['response'];
      final cashData = futures[3]['response'];

      return FinancialsData(
        ticker: symbol,
        ratios: FinancialsData.parseMetricsFromResponse(statData,
            subSection: 'statistics', symbol: symbol),
        balanceSheet: FinancialsData.parseMetricsFromResponse(balanceData,
            subSection: 'balance_sheet', symbol: symbol),
        incomeStatement: FinancialsData.parseMetricsFromResponse(incomeData,
            subSection: 'income_statement', symbol: symbol),
        cashFlow: FinancialsData.parseMetricsFromResponse(cashData,
            subSection: 'cash_flow', symbol: symbol),
      );
    } catch (_) {
      return FinancialsData(ticker: symbol);
    }
  }

  // ===================================================================
  // ✅ Market Status (حالة السوق والعد التنازلي - حساب محلي دون استهلاك 503)
  // ===================================================================
  static Future<MarketStatusModel> getMarketStatus({
    bool forceRefresh = false,
  }) async {
    final now = DateTime.now();
    if (!forceRefresh &&
        _cachedMarketStatus != null &&
        _lastMarketStatusFetch != null &&
        now.difference(_lastMarketStatusFetch!) < const Duration(seconds: 60)) {
      return _cachedMarketStatus!;
    }

    final status = MarketStatusModel.calculateCurrentStatus();
    _cachedMarketStatus = status;
    _lastMarketStatusFetch = now;
    return status;
  }

  // ===================================================================
  // ✅ Currency Converter (محول العملات)
  // ===================================================================
  static Future<CurrencyConversionResult> convertCurrency({
    required String from,
    required String to,
    required double amount,
  }) async {
    final url =
        ApiEndpoints.currencyConverter(from: from, to: to, amount: amount);
    final data = await ApiClient.get(url);
    return CurrencyConversionResult.fromJson(
      json: data,
      from: from,
      to: to,
      amount: amount,
    );
  }

  // ===================================================================
  // ✅ Pivot Points / Support & Resistance (الدعم والمقاومة للأسهم)
  // ===================================================================
  static Future<StockPivotPointsModel> getPivotPoints({
    required String symbol,
    String period = '1d',
    bool isIndex = false,
    bool forceRefresh = false,
  }) async {
    try {
      final url = ApiEndpoints.pivotPoints(
        symbol: symbol,
        period: period,
        isIndex: isIndex,
      );
      final data = await ApiClient.get(url, forceRefresh: forceRefresh);
      LastUpdateService.updateFromApi(data);
      return StockPivotPointsModel.fromJson(data,
          symbol: symbol, period: period);
    } catch (_) {
      return StockPivotPointsModel.fallback(symbol: symbol, period: period);
    }
  }

  // ===================================================================
  // ✅ Company Profile (بروفايل الشركة - مدمج مع latest بدون get_profile المعطل)
  // ===================================================================
  static Future<CompanyProfileModel> getCompanyProfile(
    String symbol, {
    String? nameAr,
    StockModel? seedStock,
    bool forceRefresh = false,
  }) async {
    final canonical = EgxSymbol.qualify(symbol);
    final now = DateTime.now();

    if (!forceRefresh) {
      final cached = _companyProfileCache[canonical];
      if (cached != null &&
          now.difference(cached.fetchedAt) < const Duration(minutes: 30)) {
        return cached.value;
      }

      if (seedStock != null) {
        _cacheDetailAndProfile(seedStock);
        final seeded = _companyProfileCache[canonical]?.value;
        if (seeded != null) return seeded;
      }

      final cachedDetail = _stockDetailCache[canonical]?.value;
      if (cachedDetail != null) {
        _cacheDetailAndProfile(cachedDetail);
        final fromDetail = _companyProfileCache[canonical]?.value;
        if (fromDetail != null) return fromDetail;
      }

      if (_stocksCache != null && _stocksCache!.isNotEmpty) {
        for (final s in _stocksCache!) {
          if (_matchesSymbolOrId(s, canonical)) {
            _cacheDetailAndProfile(s);
            final fromList = _companyProfileCache[canonical]?.value;
            if (fromList != null) return fromList;
            break;
          }
        }
      }
    }

    try {
      final url = ApiEndpoints.latest(symbol: canonical, getProfile: true);
      final data = await ApiClient.get(url, forceRefresh: forceRefresh);
      if (data['status'] == true && data['response'] != null) {
        LastUpdateService.updateFromApi(data);
        final profile = CompanyProfileModel.fromJson(
          data,
          symbol: symbol,
          nameAr: nameAr,
        );
        _companyProfileCache[canonical] =
            _CachedItem<CompanyProfileModel>(profile, DateTime.now());
        return profile;
      }
    } catch (_) {}

    return CompanyProfileModel.fallback(symbol, nameAr: nameAr);
  }

  static Future<List<StockModel>> attachArabicNames(
      List<StockModel> stocks) async {
    final translations = await TranslationService.getTranslations();
    if (translations == null) return stocks;

    return stocks.map((s) {
      final ar = translations.getArabicName(id: s.id, symbol: s.symbol);
      return s.copyWith(arabicName: ar);
    }).toList();
  }

  static List<StockModel> _parseStocks(Map<String, dynamic> data) {
    final resp = data['response'];
    if (resp is! List) throw Exception('صيغة response غير متوقعة');
    if (resp.isEmpty) return [];

    final stocks = resp
        .whereType<Map>()
        .map((e) => StockModel.fromJson(Map<String, dynamic>.from(e)))
        .toList();

    // Safety net: if the gateway ever ignores `exchange`, never let a foreign
    // listing shadow the Egyptian one. Keep the original list when the gateway
    // does not expose exchange prefixes at all (e.g. legacy proxy).
    final egxOnly =
        stocks.where((stock) => EgxSymbol.isEgx(stock.symbol)).toList();
    return egxOnly.isNotEmpty ? egxOnly : stocks;
  }
}
