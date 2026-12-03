import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import '../../utils/safe_error_message.dart';
import 'api_keys.dart';

class ApiHttpException implements Exception {
  final int statusCode;
  final String? errorCode;
  final String message;

  const ApiHttpException({
    required this.statusCode,
    required this.message,
    this.errorCode,
  });

  @override
  String toString() => message;
}

class _CachedApiEntry {
  final Map<String, dynamic> data;
  final DateTime fetchedAt;

  const _CachedApiEntry({
    required this.data,
    required this.fetchedAt,
  });
}

class _CooldownEntry {
  final DateTime until;
  final String message;
  final int statusCode;
  final String? errorCode;

  const _CooldownEntry({
    required this.until,
    required this.message,
    required this.statusCode,
    this.errorCode,
  });
}

class ApiClient {
  static final Map<String, _CachedApiEntry> _cache = {};
  static final Map<String, Future<Map<String, dynamic>>> _inFlight = {};
  static final Map<String, _CooldownEntry> _urlCooldowns = {};
  static final Map<String, _CooldownEntry> _endpointGroupCooldowns = {};

  static DateTime? _gatewayRateLimitedUntil;
  static int _gatewayRateLimitStreak = 0;

  @visibleForTesting
  static http.Client? testHttpClient;

  // Lightweight network telemetry for verification and audit comparisons
  static int networkRequestsSent = 0;
  static int cacheHits = 0;
  static int dedupedInFlightHits = 0;
  static int cooldownBlockedHits = 0;
  static final Map<String, int> networkCountByEndpoint = <String, int>{};

  @visibleForTesting
  static void resetForTest() {
    _cache.clear();
    _inFlight.clear();
    _urlCooldowns.clear();
    _endpointGroupCooldowns.clear();
    _gatewayRateLimitedUntil = null;
    _gatewayRateLimitStreak = 0;
    networkRequestsSent = 0;
    cacheHits = 0;
    dedupedInFlightHits = 0;
    cooldownBlockedHits = 0;
    networkCountByEndpoint.clear();
  }

  static void clearCache() {
    _cache.clear();
  }

  static String _endpointKey(Uri uri) {
    final path = uri.path.toLowerCase();
    final endpointParam = (uri.queryParameters['endpoint'] ?? '').toLowerCase();
    if (endpointParam.isNotEmpty) return endpointParam;
    final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    return segments.isNotEmpty ? segments.last.toLowerCase() : path;
  }

  static Duration defaultTtlForUri(Uri uri) {
    final ep = _endpointKey(uri);
    switch (ep) {
      case 'history':
        return const Duration(minutes: 30);
      case 'indicators':
      case 'pivot_points':
      case 'pivot':
      case 'support_resistance':
      case 'performance':
      case 'forecast':
      case 'statistics':
      case 'income_statements':
      case 'cash_flow':
      case 'balance_sheet':
        return const Duration(minutes: 10);
      case 'converter':
        return const Duration(minutes: 2);
      default:
        return const Duration(seconds: 25);
    }
  }

  static String _cacheKey(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return url.trim();
    final sortedKeys = uri.queryParameters.keys.toList()..sort();
    final orderedParams = <String, String>{
      for (final k in sortedKeys) k: uri.queryParameters[k]!,
    };
    return uri.replace(queryParameters: orderedParams).toString();
  }

  static String _groupCooldownKey(Uri uri) {
    final ep = _endpointKey(uri);
    final symbol = (uri.queryParameters['symbol'] ?? '').trim().toUpperCase();
    if (ep == 'profile' ||
        ep == 'get_profile' ||
        ep == 'indices' ||
        ep == 'indices_list' ||
        ep == 'balance_sheet' ||
        ep == 'dividend') {
      return '${uri.host}::$ep';
    }
    return '${uri.host}::$ep::$symbol';
  }

  static Future<Map<String, dynamic>> get(
    String url, {
    bool forceRefresh = false,
    Duration? cacheTtl,
    bool deduplicateInFlight = true,
  }) async {
    final uri = Uri.parse(url);
    final key = _cacheKey(url);
    final ep = _endpointKey(uri);
    final ttl = cacheTtl ?? defaultTtlForUri(uri);
    final now = DateTime.now();

    // 1. Check host-wide 429 rate-limit backoff before any network call
    if (_gatewayRateLimitedUntil != null &&
        now.isBefore(_gatewayRateLimitedUntil!)) {
      cooldownBlockedHits++;
      final cached = _cache[key];
      if (cached != null) return cached.data;
      throw const ApiHttpException(
        statusCode: 429,
        errorCode: 'rate_limited_cooldown',
        message: SafeErrorMessage.serviceUpdating,
      );
    }

    // 2. Check per-URL or unsupported-endpoint negative cooldowns (404 / 422 / 503)
    final urlCooldown = _urlCooldowns[key];
    if (urlCooldown != null && now.isBefore(urlCooldown.until)) {
      cooldownBlockedHits++;
      throw ApiHttpException(
        statusCode: urlCooldown.statusCode,
        errorCode: urlCooldown.errorCode,
        message: urlCooldown.message,
      );
    }
    final groupKey = _groupCooldownKey(uri);
    final groupCooldown = _endpointGroupCooldowns[groupKey];
    if (groupCooldown != null && now.isBefore(groupCooldown.until)) {
      cooldownBlockedHits++;
      throw ApiHttpException(
        statusCode: groupCooldown.statusCode,
        errorCode: groupCooldown.errorCode,
        message: groupCooldown.message,
      );
    }

    // 3. Return fresh cached data if allowed and valid
    if (!forceRefresh && ttl > Duration.zero) {
      final cached = _cache[key];
      if (cached != null && now.difference(cached.fetchedAt) < ttl) {
        cacheHits++;
        if (kDebugMode) {
          debugPrint('⚡ CACHE HIT ($ep): ${SafeErrorMessage.redactedForLog(url)}');
        }
        return cached.data;
      }
    }

    // 4. Deduplicate concurrent in-flight calls to the exact same URL
    if (deduplicateInFlight) {
      final existing = _inFlight[key];
      if (existing != null) {
        dedupedInFlightHits++;
        if (kDebugMode) {
          debugPrint('🔁 DEDUP IN-FLIGHT ($ep): ${SafeErrorMessage.redactedForLog(url)}');
        }
        return existing;
      }
    }

    final future = _executeGet(url, uri, key, groupKey, ep);
    if (deduplicateInFlight) {
      _inFlight[key] = future;
    }

    try {
      return await future;
    } finally {
      if (identical(_inFlight[key], future)) {
        _inFlight.remove(key);
      }
    }
  }

  static Future<Map<String, dynamic>> _executeGet(
    String url,
    Uri uri,
    String cacheKey,
    String groupKey,
    String ep,
  ) async {
    networkRequestsSent++;
    networkCountByEndpoint[ep] = (networkCountByEndpoint[ep] ?? 0) + 1;
    if (kDebugMode) {
      debugPrint('🔄 GET ($ep): ${SafeErrorMessage.redactedForLog(url)}');
    }

    final token = ApiKeys.almurakibToken.trim();
    final headers = <String, String>{
      'Accept': 'application/json',
      if (token.isNotEmpty) 'Authorization': 'Bearer $token',
      if (token.isNotEmpty) 'X-Gateway-Key': token,
      if (token.isNotEmpty) 'x-api-key': token,
    };

    final client = testHttpClient;
    late final http.Response response;
    try {
      final reqFuture = client != null
          ? client.get(uri, headers: headers)
          : http.get(uri, headers: headers);

      response = await reqFuture.timeout(
        const Duration(seconds: 25),
        onTimeout: () => throw Exception(SafeErrorMessage.serviceUpdating),
      );
    } catch (_) {
      // Short per-URL transient failure guard (5s) prevents instant retry loops
      _urlCooldowns[cacheKey] = _CooldownEntry(
        until: DateTime.now().add(const Duration(seconds: 5)),
        statusCode: 504,
        errorCode: 'network_timeout',
        message: SafeErrorMessage.serviceUpdating,
      );
      rethrow;
    }

    if (kDebugMode) {
      debugPrint('📡 Status ($ep): ${response.statusCode}');
    }

    Map<String, dynamic>? decoded;
    try {
      final dynamic tmp = json.decode(response.body);
      if (tmp is Map<String, dynamic>) decoded = tmp;
    } catch (_) {
      decoded = null;
    }

    final errorCode = _extractErrorCode(decoded);

    if (response.statusCode != 200) {
      final msg =
          decoded?['msg']?.toString() ?? decoded?['message']?.toString();
      final sanitized = msg != null
          ? SafeErrorMessage.sanitizeText(
              msg,
              fallback: SafeErrorMessage.serviceUpdating,
            )
          : SafeErrorMessage.serviceUpdating;

      _recordErrorCooldown(
        statusCode: response.statusCode,
        errorCode: errorCode,
        message: sanitized,
        cacheKey: cacheKey,
        groupKey: groupKey,
        responseHeaders: response.headers,
      );

      throw ApiHttpException(
        statusCode: response.statusCode,
        errorCode: errorCode,
        message: sanitized,
      );
    }

    if (decoded == null) {
      throw const ApiHttpException(
        statusCode: 500,
        errorCode: 'invalid_json',
        message: SafeErrorMessage.serviceUpdating,
      );
    }

    final status = decoded['status'] ?? decoded['success'];
    if (status == false) {
      final msg = decoded['msg']?.toString() ?? decoded['message']?.toString();
      final sanitized = msg != null
          ? SafeErrorMessage.sanitizeText(
              msg,
              fallback: SafeErrorMessage.serviceUpdating,
            )
          : SafeErrorMessage.serviceUpdating;
      final declaredCode = decoded['code'] is int ? decoded['code'] as int : 500;
      _recordErrorCooldown(
        statusCode: declaredCode,
        errorCode: errorCode,
        message: sanitized,
        cacheKey: cacheKey,
        groupKey: groupKey,
        responseHeaders: response.headers,
      );
      throw ApiHttpException(
        statusCode: declaredCode,
        errorCode: errorCode,
        message: sanitized,
      );
    }

    // Reset rate-limit backoff streak on clean 200
    _gatewayRateLimitStreak = 0;
    _gatewayRateLimitedUntil = null;
    _cache[cacheKey] = _CachedApiEntry(
      data: decoded,
      fetchedAt: DateTime.now(),
    );

    return decoded;
  }

  static String? _extractErrorCode(Map<String, dynamic>? decoded) {
    final err = decoded?['error'];
    if (err is Map && err['code'] != null) {
      return err['code'].toString().trim().toLowerCase();
    }
    return null;
  }

  static void _recordErrorCooldown({
    required int statusCode,
    required String? errorCode,
    required String message,
    required String cacheKey,
    required String groupKey,
    required Map<String, String> responseHeaders,
  }) {
    final now = DateTime.now();

    if (statusCode == 429) {
      _gatewayRateLimitStreak = (_gatewayRateLimitStreak + 1).clamp(1, 4);
      final retryAfterRaw = responseHeaders['retry-after'];
      final retrySeconds = int.tryParse(retryAfterRaw ?? '');
      final defaultBackoff = 15 * (1 << (_gatewayRateLimitStreak - 1));
      final seconds = (retrySeconds ?? defaultBackoff).clamp(10, 180);
      _gatewayRateLimitedUntil = now.add(Duration(seconds: seconds));
      return;
    }

    if (statusCode == 404 || statusCode == 410 || statusCode == 422) {
      final entry = _CooldownEntry(
        until: now.add(const Duration(hours: 6)),
        statusCode: statusCode,
        errorCode: errorCode,
        message: message,
      );
      _urlCooldowns[cacheKey] = entry;
      _endpointGroupCooldowns[groupKey] = entry;
      return;
    }

    if (statusCode == 503 && errorCode == 'no_compatible_adapter') {
      final entry = _CooldownEntry(
        until: now.add(const Duration(minutes: 30)),
        statusCode: statusCode,
        errorCode: errorCode,
        message: message,
      );
      _urlCooldowns[cacheKey] = entry;
      _endpointGroupCooldowns[groupKey] = entry;
      return;
    }

    if (statusCode >= 500) {
      _urlCooldowns[cacheKey] = _CooldownEntry(
        until: now.add(const Duration(seconds: 20)),
        statusCode: statusCode,
        errorCode: errorCode,
        message: message,
      );
    }
  }
}
