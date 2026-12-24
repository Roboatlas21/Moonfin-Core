import 'package:dio/dio.dart';
import 'package:server_core/server_core.dart';

import '../plex_cloud_transport.dart'
    if (dart.library.js_interop) '../plex_cloud_transport_web.dart';

/// The Plex Cloud favorite-channel endpoint. This API uses a Plex *account*
/// token supplied by its caller, which may differ from a PMS access token.
///
/// A PUT replaces the full account list, including channels on other servers.
class PlexLiveTvFavoritesApi {
  static const _url = 'https://epg.provider.plex.tv/settings/favoriteChannels';

  final Dio _dio;

  PlexLiveTvFavoritesApi({Dio? dio})
    : _dio = dio ??
          Dio(
            BaseOptions(
              connectTimeout: const Duration(seconds: 8),
              receiveTimeout: const Duration(seconds: 15),
            ),
          ) {
    configurePlexCloudTransport(_dio);
  }

  static Map<String, String> _headers(
    DeviceInfo deviceInfo,
    String accountToken,
  ) => {
    'X-Plex-Token': accountToken,
    'X-Plex-Client-Identifier': deviceInfo.id,
    'X-Plex-Product': deviceInfo.appName,
    'X-Plex-Provider-Version': '5.1',
    'Accept': 'application/json',
  };

  Future<List<Map<String, dynamic>>> readFavorites({
    required DeviceInfo deviceInfo,
    required String accountToken,
  }) async {
    final response = await _dio.get<Map<String, dynamic>>(
      _url,
      options: Options(
        headers: _headers(deviceInfo, accountToken),
        followRedirects: false,
      ),
    );
    final container = response.data?['MediaContainer'];
    if (container is! Map) {
      throw const FormatException('Invalid Plex favorite-channel response');
    }
    final raw = container['FavoriteChannel'];
    final size = container['size'];
    if (raw == null && (size == 0 || size == '0')) return [];
    if (raw is! List ||
        (size != null && int.tryParse('$size') != raw.length)) {
      throw const FormatException('Invalid Plex favorite-channel list');
    }
    _validateRows(raw);
    return [for (final row in raw) Map<String, dynamic>.from(row as Map)];
  }

  static void _validateRows(List<Object?> rows) {
    bool hasValue(Object? value) => value is String && value.trim().isNotEmpty;
    for (final row in rows) {
      if (row is! Map || !hasValue(row['source']) || !hasValue(row['id'])) {
        throw const FormatException('Invalid Plex favorite-channel identity');
      }
    }
  }

  Future<void> writeFavorites({
    required DeviceInfo deviceInfo,
    required String accountToken,
    required List<Map<String, dynamic>> rows,
  }) async {
    _validateRows(rows);
    await _dio.put<void>(
      _url,
      data: rows,
      options: Options(
        sendTimeout: _dio.options.sendTimeout ?? const Duration(seconds: 15),
        followRedirects: false,
        headers: {
          ..._headers(deviceInfo, accountToken),
          'Content-Type': 'application/json',
        },
      ),
    );
  }
}
