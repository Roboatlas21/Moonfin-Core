import 'package:dio/dio.dart';
import 'package:server_core/server_core.dart';

import '../models/aggregated_item.dart';
import '../repositories/item_mutation_repository.dart';
import 'moonbase_endpoint.dart';
import 'plugin_sync_service.dart' show pluginRequestOptions;
import 'user_data_sync.dart';

enum VodKind { movie, series, season, episode }

enum VodShelf { group, favorites, resume }

typedef VodGroup = ({VodKind kind, VodShelf shelf, String id, String name});
typedef VodCapabilities = ({bool movies, bool series, String account});

class VodTitle {
  VodTitle.fromJson(Map<String, dynamic> json)
    : kind = VodKind.values.byName(json['Kind'] as String),
      id = json['Id'] as String,
      name = json['Name'] as String,
      season = json['Season'] as int?,
      episode = json['Number'] as int?,
      seriesId = json['SeriesId'] as String?,
      image = json['Image'] as String?,
      overview = json['Summary'] as String?,
      itemId = json['ItemId'] as String?;

  final VodKind kind;
  final String id;
  final String name;
  final int? season;
  final int? episode;
  final String? seriesId;
  String? image;
  final String? overview;
  String? itemId;
  AggregatedItem? _item;
  AggregatedItem? get item => userDataSync.applyOrNull(_item);
  bool get favorite => item?.isFavorite ?? false;
  bool get played => item?.isPlayed ?? false;
  int get ticks => item?.playbackPositionTicks ?? 0;
  bool belongsTo(VodShelf shelf) => switch (shelf) {
    VodShelf.group => true,
    VodShelf.favorites => favorite,
    VodShelf.resume => ticks > 0 && !played,
  };

  double get progress {
    final runtime = item?.runTimeTicks ?? 0;
    return runtime > 0 ? (ticks / runtime).clamp(0.0, 1.0) : 0;
  }
}

class XtreamVod {
  XtreamVod(
    this.client,
    this.serverId, {
    required this.account,
    this.onUnavailable,
    Dio? http,
  }) : _dio = http ?? Dio(pluginRequestOptions()),
       _session = userDataSync.session,
       _account = (client.baseUrl, client.userId),
       _mutations = ItemMutationRepository(client) {
    if (http == null) configureServerDio(_dio);
  }

  final MediaServerClient client;
  final String serverId;
  final String account;
  final void Function()? onUnavailable;
  final (String, String?) _account;
  final int _session;
  final ItemMutationRepository _mutations;
  final Dio _dio;
  final _cancel = CancelToken();
  bool get active =>
      !_cancel.isCancelled &&
      _session == userDataSync.session &&
      _account == (client.baseUrl, client.userId);

  void dispose() {
    _cancel.cancel();
    _dio.close(force: true);
  }

  void _check() {
    if (!active) throw StateError('VOD session ended');
  }

  Future<dynamic> _request(
    String action,
    Map<String, dynamic> params, {
    bool post = false,
  }) async {
    _check();
    final endpoint = await moonbaseEndpoint(client, _dio);
    _check();
    if (endpoint == null) {
      onUnavailable?.call();
      throw StateError('Moonbase unavailable');
    }
    try {
      final response = await _dio.request<dynamic>(
        '${endpoint.base}/Moonfin/Vod/$action',
        queryParameters: post ? null : {...params, 'account': account},
        data: post ? {...params, 'Account': account} : null,
        options: Options(
          method: post ? 'POST' : 'GET',
          headers: endpoint.headers,
        ),
        cancelToken: _cancel,
      );
      _check();
      return response.data;
    } on DioException catch (error) {
      if (active &&
          const [401, 403, 404].contains(error.response?.statusCode)) {
        onUnavailable?.call();
      }
      rethrow;
    }
  }

  final _groups = <VodKind, List<VodGroup>>{};
  Future<List<VodGroup>> groups(VodKind kind) async {
    _check();
    if (_groups[kind] case final cached?) return cached;
    final rows = await _request('Groups', {'kind': kind.name}) as List;
    return _groups[kind] = [
      for (final row in rows.cast<Map<String, dynamic>>())
        (
          kind: kind,
          shelf: VodShelf.group,
          id: row['Id'] as String,
          name: row['Name'] as String,
        ),
    ];
  }

  Future<({List<VodTitle> titles, int next, int total})> page(
    VodGroup group, {
    required int start,
    VodTitle? series,
    VodTitle? season,
  }) async {
    final kind = series == null
        ? group.kind
        : season == null
        ? VodKind.season
        : VodKind.episode;
    final saved = series == null && group.shelf != VodShelf.group;
    final result = await _request('Items', {
      'kind': kind.name,
      if (saved) 'saved': true,
      if (saved && group.shelf == VodShelf.resume) 'resume': true,
      if (group.shelf == VodShelf.group) 'groupId': group.id,
      if (series != null) 'seriesId': series.id,
      if (season != null) 'season': season.season,
      'start': start,
      'limit': 60,
    }) as Map;
    final rows = (result['Items'] as List).cast<Map<String, dynamic>>();
    final titles = rows.map(VodTitle.fromJson).toList();
    await refresh(titles);
    if (saved) titles.removeWhere((title) => !title.belongsTo(group.shelf));
    final next = start + rows.length;
    return (
      titles: titles,
      next: next,
      total: rows.isEmpty ? next : result['TotalRecordCount'] as int,
    );
  }

  // Jellyfin 12.4 can return a stale IsFavorite for a series on /Items/{id}.
  // Always use the same batch route for posters, details and post-mutation updates.
  Future<void> refresh(Iterable<VodTitle> titles) async {
    _check();
    final existing = {
      for (final t in titles)
        if (t.itemId != null) t.itemId!: t,
    };
    if (existing.isEmpty) return;
    final result = await client.itemsApi.getItems(
      ids: existing.keys.toList(),
      recursive: true,
      enableUserData: true,
      enableTotalRecordCount: false,
    );
    _check();
    final changes = <String, Map<String, dynamic>>{};
    for (final row in (result['Items'] as List).cast<Map<String, dynamic>>()) {
      final id = row['Id'] as String;
      final title = existing[id];
      if (title == null) continue;
      title._item = AggregatedItem(id: id, serverId: serverId, rawData: row);
      // Saved shelves can use the image on the server item without fetching
      // the original provider category just for its poster.
      if ((row['ImageTags'] as Map?)?['Primary'] case final String tag) {
        title.image ??= client.imageApi.getPrimaryImageUrl(
          id,
          tag: tag,
          maxWidth: 500,
        );
      }
      if (row['UserData'] case final Map<String, dynamic> data) {
        changes[id] = data;
      }
    }
    userDataSync.publishAll(changes, replace: true);
  }

  Future<AggregatedItem> resolve(VodGroup group, VodTitle title) async {
    _check();
    if (title.itemId == null) {
      final result = await _request('Resolve', {
        'Kind': title.kind.name,
        'Id': title.id,
        if (group.shelf == VodShelf.group) 'GroupId': group.id,
        if (title.seriesId != null) 'SeriesId': title.seriesId,
      }, post: true) as Map;
      title.itemId = result['ItemId'] as String;
    }
    await refresh([title]);
    _check();
    return title.item ?? (throw StateError('VOD item unavailable'));
  }

  Future<void> toggle(
    VodGroup group,
    VodTitle title, {
    required bool favorite,
  }) async {
    final item = await resolve(group, title);
    if (favorite) {
      await _mutations.setFavorite(item.id, isFavorite: !item.isFavorite);
    } else {
      await _mutations.setPlayed(item.id, isPlayed: !item.isPlayed);
    }
    await refresh([title]);
  }
}
