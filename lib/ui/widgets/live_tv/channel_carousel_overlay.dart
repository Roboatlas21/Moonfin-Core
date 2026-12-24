import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:collection/collection.dart' show IterableExtension;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:moonfin_design/moonfin_design.dart';
import 'package:server_core/server_core.dart';

import '../../../data/models/live_tv_recording_state.dart';
import '../../../data/services/user_data_sync.dart';
import '../../../data/viewmodels/live_tv_guide_view_model.dart';
import '../../../l10n/app_localizations.dart';
import '../../../preference/preference_constants.dart';
import '../../../util/focus/dpad_keys.dart';
import '../../screens/livetv/epg/epg_genre.dart';
import '../../screens/livetv/guide/guide_window.dart';
import 'channel_carousel.dart';
import 'channel_carousel_card.dart';
import '../marquee_text.dart';

/// How long the strip takes to slide up into place.
const Duration kCarouselEnterDuration = Duration(milliseconds: 180);

/// The way out is a secret touch quicker than the way in, so dismissal never feels
/// like it is holding the picture back.
const Duration kCarouselExitDuration = Duration(milliseconds: 140);

/// Viewport capacity assumed before the strip has been laid out once.
const int _defaultVisibleCards = 5;

/// The player and strip normally share an order. Favourites First can move
/// a station in the strip while the player's surfing order stays the same.
int carouselIndex(List<GuideChannel> channels, String id, int? index) {
  if (index != null &&
      index >= 0 &&
      index < channels.length &&
      channels[index].id == id) {
    return index;
  }
  return channels.indexWhere((c) => c.id == id);
}

/// The run of channels around [center] the strip can show, wrapping at
/// both ends. Shared so a warm fetch asks for exactly what an open one would.
List<String> carouselNeighborhood(
  List<GuideChannel> channels,
  int center, [
  int visibleCards = _defaultVisibleCards,
]) => _channelIdsAround(channels, center, (visibleCards / 2).ceil() + 1);

List<String> carouselInitialNeighborhood(
  List<GuideChannel> channels, int center, int radius,
) {
  final nearby = carouselNeighborhood(channels, center);
  if (radius <= 4 || nearby.length >= channels.length) return nearby;
  return _channelIdsAround(channels, center, math.min(radius, channels.length ~/ 2));
}

List<String> _channelIdsAround(
  List<GuideChannel> channels,
  int center,
  int radius,
) {
  if (channels.isEmpty) return const [];
  return {
    for (var offset = -radius; offset <= radius; offset++)
      channels[(center + offset) % channels.length].id,
  }.toList();
}

/// Keeps the channel changer's guide data loaded while the overlay is closed,
/// so the first UP press opens onto real cards instead of skeletons.
///
/// Data only: presentation entries are still built from `build`, where the
/// localisations `TimeOfDay.format` needs are available. Warming them here
/// would mean formatting off a context the holder doesn't have, and the
/// entries a closed overlay could produce are mostly placeholders that the
/// neighbourhood fetch invalidates a moment later anyway.
class ChannelCarouselPrewarm {
  /// Let rapid channel changes settle before fetching nearby listings.
  static const Duration settleDelay = Duration(seconds: 1);

  final LiveTvGuideViewModel viewModel;
  final Duration _hourlyRefreshInterval;
  final DateTime Function() _now;

  Timer? _timer;
  Timer? _visibleRetry;
  Timer? _hourlyTimer;
  DateTime? _hourlyDueAt;
  Future<void>? _inFlight;
  List<String> _inFlightWarmIds = const [];
  bool _warmPending = false;
  bool _canRetryWarm = false;
  bool _hourlyPending = false;
  bool _disposed = false;

  ChannelCarouselPrewarm(
    MediaServerClient client, {
    LiveTvGuideViewModel Function(MediaServerClient)? viewModelFactory,
    this._hourlyRefreshInterval = const Duration(hours: 1),
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now,
       viewModel =
           viewModelFactory?.call(client) ?? LiveTvGuideViewModel(client) {
    liveTvRecordingRevision.addListener(_onRecordingsChanged);
  }

  /// The cached programs carry each showing's recording state, so a change
  /// made in the player or guide re-reads them.
  void _onRecordingsChanged() {
    if (_disposed || !isWarm) return;
    if (_inFlight != null) {
      _hourlyPending = true;
      return;
    }
    unawaited(_runExclusive(() => viewModel.refreshCarouselPrograms()));
  }

  /// True once the lineup and its carousel programs are resident, which is
  /// what lets the overlay mount already showing cards.
  bool get isWarm => viewModel.state == GuideState.ready;

  @visibleForTesting
  DateTime? get hourlyDueAt => _hourlyDueAt;

  List<String> _warmIds = const [];
  String? _refreshChannel;
  int? _lastCenter;
  int _browseStep = 0;
  ({List<GuideChannel> source, List<GuideChannel> sorted})? _favoriteOrder;

  // A confirmed empty schedule is reusable. A gap in a populated one isn't.
  bool _canReuseListings(String id) =>
      viewModel.hasUnfilteredListingsFor(id, at: _now()) &&
      (viewModel.unfilteredProgramsForChannel(id).isEmpty ||
          viewModel.nowNextForChannel(id).now != null);

  /// A cache miss starts one batch that the player can also use for its title.
  Future<void>? tuned(List<GuideChannel> channels, String channelId, {
    int? index,
  }) {
    if (_disposed) return null;
    _timer?.cancel();
    _visibleRetry?.cancel();
    if (!identical(_favoriteOrder?.source, channels)) _favoriteOrder = null;
    final center = math.max(0, carouselIndex(channels, channelId, index));
    resetBrowseCenter(center);
    final nearby = carouselNeighborhood(channels, center);
    // Keep Plex free-channel requests near the viewport. Other servers preload
    // 249 stations on cold playback; recurring refreshes stay local.
    _warmIds = isWarm
        ? nearby
        : carouselInitialNeighborhood(channels, center, viewModel.carouselInitialPreloadRadius);
    viewModel.setCarouselTune(nearby);
    _refreshChannel = null;
    _warmPending = false;
    _canRetryWarm = true;
    if (_warmIds.isEmpty) return null;
    if (_canReuseListings(channelId)) {
      _timer = Timer(settleDelay, _requestWarm);
      return null;
    }
    _refreshChannel = channelId;
    final pending = _inFlightWarmIds.isEmpty
        ? viewModel.adoptPendingCarouselTune(channelId)
        : null;
    _requestWarm();
    return pending ?? (_inFlightWarmIds.contains(channelId)
        ? _waitForExclusiveWork(channelId: channelId)
        : null);
  }

  bool _missing(List<String> ids) {
    final now = _now();
    return ids.any((id) => !viewModel.hasUnfilteredListingsFor(id, at: now));
  }

  void _requestWarm() {
    if (_disposed) return;
    if (_inFlight != null) {
      _warmPending = true;
      return;
    }
    unawaited(_warm());
  }

  Future<void> _warm() async {
    if (_disposed || _warmIds.isEmpty) return;
    final ids = _warmIds;
    final refresh = _refreshChannel;
    _refreshChannel = null;
    await _runExclusive(() async {
      await _warmPrograms(ids, refresh);
      // A recording change may have occurred before warming or its refresh
      // may have been superseded by the latest tune.
      if (!_disposed && isWarm && !_hourlyPending) {
        await viewModel.reloadIfRecordingsChanged();
      }
    }, warmIds: ids);
    if (_disposed) return;
    // Hourly refresh only covers cached rows. Retry a missing first page too.
    if (identical(ids, _warmIds) && _canRetryWarm && _missing(ids)) {
      _canRetryWarm = false;
      _timer = Timer(settleDelay, _requestWarm);
    }
    viewModel.scheduleBoundaryRefresh();
    if (_hourlyDueAt == null) _armHourly();
  }

  Future<void> _warmPrograms(List<String> ids, String? refresh) async {
    if (isWarm) {
      // A preceding batch may already have supplied a queued tune.
      if (refresh != null && !_canReuseListings(refresh)) {
        await viewModel.refreshCarouselTune(refresh, ids);
      } else {
        await viewModel.ensureProgramsForChannels(ids, fromPlaybackLineup: true);
      }
      return;
    }
    await viewModel.load(
      initialChannelIds: ids,
      windowStart: guideLeftEdge(_now()),
      livePosition: true,
    );
  }

  Future<void> _runExclusive(Future<void> Function() work, {
    List<String> warmIds = const [],
  }) async {
    final inFlight = _inFlight;
    if (inFlight != null) {
      await inFlight;
      return;
    }
    _inFlightWarmIds = warmIds;
    late Future<void> tracked;
    tracked = Future<void>.sync(work)
        .catchError((Object _) {
          // Failed listings requests leave the last good cache in place.
        })
        .whenComplete(() {
          if (identical(_inFlight, tracked)) {
            _inFlight = null;
            _inFlightWarmIds = const [];
            _drainPending();
          }
        });
    _inFlight = tracked;
    await tracked;
  }

  void _drainPending() {
    if (_disposed || _inFlight != null) return;
    if (_warmPending) {
      _warmPending = false;
      unawaited(_warm());
    } else if (_hourlyPending) {
      _hourlyPending = false;
      unawaited(_refreshHourly());
    }
  }

  void _armHourly() {
    if (_disposed) return;
    _hourlyTimer?.cancel();
    _hourlyDueAt = _now().add(_hourlyRefreshInterval);
    _hourlyTimer = Timer(_hourlyRefreshInterval, () {
      _hourlyTimer = null;
      _hourlyDueAt = null;
      unawaited(_refreshHourly());
    });
  }

  Future<void> _refreshHourly() async {
    if (_disposed) return;
    if (_inFlight != null) {
      _hourlyPending = true;
      await _waitForExclusiveWork();
      return;
    }
    await _runExclusive(() => viewModel.refreshCarouselPrograms());
    if (_disposed) return;
    _armHourly();
  }

  Future<void> _waitForExclusiveWork({String? channelId}) async {
    while (!_disposed) {
      // A tune only needs its own listings, even if the next warm batch has
      // already started fetching the surrounding stations.
      if (channelId != null &&
          (_canReuseListings(channelId) || !_inFlightWarmIds.contains(channelId))) {
        return;
      }
      final inFlight = _inFlight;
      if (inFlight == null) return;
      await inFlight;
    }
  }

  /// Re-arms boundary scheduling and performs any hourly work missed while the
  /// app was suspended. The player forwards resume here. The overlay doesn't
  /// become a second lifecycle owner when it adopts this prewarm.
  Future<void> onAppResumed() async {
    if (_disposed) return;
    final due = _hourlyDueAt;
    if (due == null || !due.isAfter(_now())) {
      await _refreshHourly();
      await _waitForExclusiveWork();
    }
    if (!_disposed) viewModel.scheduleBoundaryRefresh();
  }

  static const _maxCoalescedBrowseStep = 20;

  void resetBrowseCenter([int? center]) {
    _lastCenter = center;
    _browseStep = 0;
  }

  // Track movement even while a listings request is in flight. Small
  // coalesced moves have a direction; distant jumps load only visible cards.
  void _observeBrowseCenter(int count, int center) {
    final previous = _lastCenter;
    _lastCenter = center;
    if (count <= 1 || previous == null) {
      _browseStep = 0;
      return;
    }
    final forward = (center - previous) % count;
    if (forward == 0) return;
    final backward = count - forward;
    if (forward == backward ||
        math.min(forward, backward) > _maxCoalescedBrowseStep) {
      _browseStep = 0;
    } else {
      _browseStep = forward < backward ? 1 : -1;
    }
  }

  ({int step, int offset})? _browsePreload(
    List<GuideChannel> channels,
    int center,
  ) {
    final count = channels.length;
    final step = _browseStep;
    if (count <= 1 || step == 0) return null;
    final now = _now();
    // Start at the first missing station within the backend’s lookahead.
    final limit = math.min(viewModel.carouselBrowseLookahead + 1, count - 1);
    for (var offset = 1; offset <= limit; offset++) {
      final id = channels[(center + step * offset) % count].id;
      if (!viewModel.hasUnfilteredListingsFor(id, at: now)) {
        return (step: step, offset: offset);
      }
    }
    return null;
  }

  // Preload ahead without adding the extra stations to the hourly refresh.
  List<String> _browseBatch(
    List<String> ids,
    List<GuideChannel> channels,
    int center,
  ) {
    _observeBrowseCenter(channels.length, center);
    final preload = _browsePreload(channels, center);
    _browseStep = 0;
    final count = channels.length;
    if (preload == null || ids.isEmpty || ids.length >= count) return ids;
    final end = math.min(preload.offset + viewModel.carouselPreloadBatchSize, count);
    return {
      ...ids,
      // Include the cached lookahead so loading the next batch keeps it recent.
      for (var i = 1; i < end; i++)
        channels[(center + preload.step * i) % count].id,
    }.toList();
  }

  /// Returns whether the initial visible load ran before being superseded.
  Future<bool> ensureVisibleChannels(
    List<String> channelIds, {
    ({List<GuideChannel> channels, int center})? strip,
    bool Function()? isCurrent,
    bool Function()? isVisible,
  }) async {
    final tune = _warmIds;
    bool current() =>
        !_disposed && identical(tune, _warmIds) && isCurrent?.call() != false;
    bool visible() => current() && isVisible?.call() != false;
    if (!visible()) return false;
    viewModel.setVisibleCarouselChannels(channelIds);
    Future<bool> load(List<String> ids) async {
      while (_inFlight != null && !_disposed) {
        await _waitForExclusiveWork();
      }
      if (!visible()) return false;
      await _runExclusive(
        () => viewModel.ensureProgramsForChannels(
          ids,
          isCurrent: current,
          fromPlaybackLineup: true,
        ),
      );
      if (!_disposed) viewModel.scheduleBoundaryRefresh();
      return true;
    }

    _visibleRetry?.cancel();
    final batch = strip == null
        ? channelIds
        : _browseBatch(channelIds, strip.channels, strip.center);
    final attempted = await load(batch);
    if (visible() && _missing(batch)) {
      _visibleRetry?.cancel();
      _visibleRetry = Timer(settleDelay, () => unawaited(load(batch)));
    }
    return attempted;
  }

  Future<void> ensureReady() async {
    if (_disposed) return;
    // Join a pending first fetch when the strip opens.
    if (!isWarm && _inFlight != null) return _waitForExclusiveWork();
    if (isWarm) {
      final due = _hourlyDueAt;
      if (due == null || !due.isAfter(_now())) {
        await _refreshHourly();
        await _waitForExclusiveWork();
      }
      if (!_disposed) viewModel.scheduleBoundaryRefresh();
      return;
    }
    _timer?.cancel();
    _timer = null;
    _requestWarm();
    final inFlight = _inFlight;
    if (inFlight != null) await inFlight;
  }

  void dispose() {
    _disposed = true;
    liveTvRecordingRevision.removeListener(_onRecordingsChanged);
    _timer?.cancel();
    _visibleRetry?.cancel();
    _hourlyTimer?.cancel();
    _hourlyTimer = null;
    _hourlyDueAt = null;
    viewModel.cancelBoundaryRefresh();
    viewModel.dispose();
  }
}

/// Owns the carousel's guide data and timers while video remains behind it.
class ChannelCarouselOverlay extends StatefulWidget {
  final MediaServerClient client;
  final List<GuideChannel> channels;
  final String currentChannelId;

  /// When present, the player supplies the ordered lineup and favourite changes.
  final int? playbackIndex;
  final bool preservePlaybackOrder;
  final int selectionRevision;
  final ValueChanged<String> onChannelSelected;
  final VoidCallback onDismiss;
  final VoidCallback onShowControls;
  final Duration inactivityDuration;
  final LiveTvGuideViewModel Function(MediaServerClient)? viewModelFactory;

  /// Guide data warmed at tune time. When supplied the overlay adopts it and
  /// doesn't dispose it. The host that warmed it owns its lifetime.
  final ChannelCarouselPrewarm? prewarm;

  const ChannelCarouselOverlay({
    super.key,
    required this.client,
    required this.channels,
    required this.currentChannelId,
    this.playbackIndex,
    this.preservePlaybackOrder = false,
    this.selectionRevision = 0,
    required this.onChannelSelected,
    required this.onDismiss,
    required this.onShowControls,
    this.inactivityDuration = const Duration(minutes: 2),
    this.viewModelFactory,
    this.prewarm,
  });

  @override
  State<ChannelCarouselOverlay> createState() => _ChannelCarouselOverlayState();
}

class _ChannelCarouselOverlayState extends State<ChannelCarouselOverlay>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  // Keep this longer than the carousel's 110 ms hold-repeat interval so a
  // sustained left/right press settles before visible guide data is loaded.
  static const _debounce = Duration(milliseconds: 150);

  /// The header reserves room for its four lines whether or not the centred
  /// program fills them, so the strip never shifts as the selection moves.
  /// Measuring the lines rather than guessing a fixed height keeps that
  /// promise without leaving a band of empty scrim above the cards.
  static const EdgeInsets _headerPadding = EdgeInsets.fromLTRB(16, 6, 16, 0);
  static const double _titleGap = 2;
  static const double _overviewGap = 4;
  static const int _overviewLines = 2;

  /// The header is the one place a viewer reads more than a label, so its
  /// three lines are sized for reading at ten feet. A panel paints the canvas
  /// at about 1.67 pixels to the point, which lands the description near 30
  /// and the metadata near 23, and the title keeps a step on both.
  static const TextStyle _titleStyle = TextStyle(
    color: Colors.white,
    fontSize: AppTypography.fontSizeXl,
    fontWeight: FontWeight.w700,
  );
  static const TextStyle _metaStyle = TextStyle(
    color: Colors.white70,
    fontSize: AppTypography.fontSizeSm,
  );
  static const TextStyle _overviewStyle = TextStyle(
    color: Colors.white60,
    fontSize: AppTypography.fontSizeLg,
    height: 1.25,
  );
  late final ChannelCarouselPrewarm _prewarm;
  LiveTvGuideViewModel get _vm => _prewarm.viewModel;
  late final bool _ownsPrewarm;
  late final AnimationController _slide;
  late final Animation<Offset> _offset;
  late List<GuideChannel> _channels;

  List<ChannelCarouselEntry>? _entries;
  int _center = 0;
  String get _centeredId => _channels.isEmpty ? '' : _channels[_center].id;
  Timer? _headerTimer;
  Timer? _loadTimer;
  Timer? _hideTimer;
  GuideProgram? _headerProgram;
  GuideChannel? _headerChannel;
  int _visibleCards = _defaultVisibleCards;
  bool _scrolling = false;
  bool _ready = false;
  bool _dismissed = false;
  bool _loadingVisible = false;
  bool _loadAgain = false;
  final FocusNode _overlayFocus = FocusNode(
    debugLabel: 'ChannelCarouselOverlay',
  );
  final FocusNode _carouselFocus = FocusNode(debugLabel: 'ChannelCarousel');

  @override
  void initState() {
    super.initState();
    _ownsPrewarm = widget.prewarm == null;
    _prewarm = widget.prewarm ?? ChannelCarouselPrewarm(
      widget.client, viewModelFactory: widget.viewModelFactory,
    );
    _slide = AnimationController(
      vsync: this,
      duration: kCarouselEnterDuration,
      reverseDuration: kCarouselExitDuration,
    );
    _offset = Tween(begin: const Offset(0, 1), end: Offset.zero).animate(
      CurvedAnimation(
        parent: _slide,
        curve: Curves.easeOutCubic,
        reverseCurve: Curves.easeInCubic,
      ),
    );
    _slide.addStatusListener(_onSlideStatus);
    _slide.forward();
    _channels = _playbackLineup(widget.channels);
    _center = math.max(0, _playingIndex);
    // The player already has the lineup. Only listings need to wait.
    _updateHeader();
    _ready = _prewarm.isWarm && _channels.isNotEmpty;
    _vm.addListener(_onDataChanged);
    userDataSync.addListener(_onChannelUserDataChanged);
    WidgetsBinding.instance.addObserver(this);
    if (_ownsPrewarm) {
      _prewarm.tuned(_channels, _centeredId, index: _center);
    } else {
      _prewarm.resetBrowseCenter(_center);
    }
    _resetInactivity();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _carouselFocus.canRequestFocus) {
        FocusScope.of(context).requestFocus(_carouselFocus);
      }
    });
    if (_ready) {
      // Already warm: top up only what the neighbourhood is missing.
      unawaited(_prewarm.ensureReady());
      _scheduleHeader();
      _scheduleVisibleLoad();
    } else {
      unawaited(_load());
    }
  }

  int get _playingIndex =>
      carouselIndex(_channels, widget.currentChannelId, widget.playbackIndex);

  bool get _sortFavorites =>
      !widget.preservePlaybackOrder && _vm.sortBy == ChannelSortBy.favoritesFirst;

  List<GuideChannel> _playbackLineup(List<GuideChannel> channels) {
    if (widget.preservePlaybackOrder ||
        (widget.playbackIndex != null && !_sortFavorites)) {
      return channels;
    }
    // The player replaces the list on a favourite change or a new lineup.
    final cached = _prewarm._favoriteOrder;
    if (_sortFavorites && cached != null && identical(cached.source, channels)) {
      return cached.sorted;
    }
    final compare = LiveTvGuideViewModel.comparatorFor(_vm.sortBy);
    final sorted = channels.isSorted(compare)
        ? channels
        : (channels.toList()..sort(compare));
    if (_sortFavorites) {
      _prewarm._favoriteOrder = (source: channels, sorted: sorted);
    }
    return sorted;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _invalidateEntries();
  }

  @override
  void didUpdateWidget(covariant ChannelCarouselOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    _restoreCarouselFocus();
    final selectionChanged =
        oldWidget.selectionRevision != widget.selectionRevision;
    final lineupChanged = oldWidget.channels != widget.channels;
    if (oldWidget.currentChannelId == widget.currentChannelId &&
        !selectionChanged) {
      if (lineupChanged) _updateFavorites(widget.channels);
      return;
    }
    _directionalBackoff?.cancel();
    if (lineupChanged) {
      _channels = _playbackLineup(widget.channels);
      if (_channels.isNotEmpty) _ready = true;
      _invalidateEntries();
    }
    final index = _playingIndex;
    if (index < 0 && !lineupChanged) return;
    _center = math.max(0, index);
    if (_ownsPrewarm) {
      _prewarm.tuned(_channels, _centeredId, index: _center);
    } else {
      _prewarm.resetBrowseCenter(_center);
    }
    if (_channels.isEmpty) return;
    if (lineupChanged) _updateHeader();
    _scheduleHeader();
    _scheduleVisibleLoad();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _headerTimer?.cancel();
    _loadTimer?.cancel();
    _directionalBackoff?.cancel();
    _hideTimer?.cancel();
    userDataSync.removeListener(_onChannelUserDataChanged);
    _vm.removeListener(_onDataChanged);
    if (_ownsPrewarm) {
      _prewarm.dispose();
    } else {
      _vm.setVisibleCarouselChannels(const []);
    }
    _slide.dispose();
    _overlayFocus.dispose();
    _carouselFocus.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      if (_ownsPrewarm) unawaited(_prewarm.onAppResumed());
      _scheduleHeader();
      setState(_invalidateEntries);
    }
  }

  Future<void> _load() async {
    await _prewarm.ensureReady();
    if (!mounted) return;
    setState(() {
      _ready = true;
      _invalidateEntries();
    });
    if (_channels.isEmpty) {
      _dismiss();
      return;
    }
    _scheduleHeader();
    _scheduleVisibleLoad();
  }

  List<String> _neighborhood() =>
      carouselNeighborhood(_channels, _center, _visibleCards);

  void _onChannelUserDataChanged() {
    if (!mounted || widget.playbackIndex != null) return;
    final updated = GuideChannel.withSyncedUserDataAll(_channels);
    if (updated != null) setState(() => _updateFavorites(updated));
  }

  void _updateFavorites(List<GuideChannel> updated) {
    final id = _centeredId;
    _channels = _playbackLineup(updated);
    _center = math.max(0, carouselIndex(_channels, id, _center));
    _invalidateEntries();
    if (_sortFavorites) {
      _prewarm.resetBrowseCenter(_center);
      _scheduleVisibleLoad();
    }
  }

  void _onDataChanged() {
    if (!mounted) return;
    setState(() {
      _invalidateEntries();
      if (_ready && !_scrolling) _updateHeader();
    });
    if (_ready && _scrolling) _scheduleHeader();
    _restoreCarouselFocus();
  }

  void _updateHeader() {
    _headerChannel = _channels.isEmpty ? null : _channels[_center];
    _headerProgram = _currentProgram(_centeredId);
  }

  /// A player-level program refresh can rebuild this overlay at the same
  /// instant that the guide promotes a new program. Keep navigation owned by
  /// the carousel child. Otherwise the parent player focus node receives the
  /// next arrow event and the open carousel looks frozen.
  void _restoreCarouselFocus() {
    if (_dismissed) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          !_dismissed &&
          !_carouselFocus.hasFocus &&
          _carouselFocus.canRequestFocus) {
        FocusScope.of(context).requestFocus(_carouselFocus);
      }
    });
  }

  void _invalidateEntries() => _entries = null;

  // List.map supports indexed access. Only format the cards the strip builds.
  List<ChannelCarouselEntry> get _currentEntries {
    final cached = _entries;
    if (cached != null) return cached;
    final now = _prewarm._now();
    final entries = Map<GuideChannel, ChannelCarouselEntry>.identity();
    return _entries = UnmodifiableListView(
      _channels.map(
        (channel) => entries.putIfAbsent(channel, () => _entry(channel, now)),
      ),
    );
  }

  void _centered(int index) {
    setState(() {
      _center = index;
      _headerChannel = null;
      _headerProgram = null;
    });
    _scheduleHeader();
    _scheduleVisibleLoad();
  }

  void _clearHeader() {
    if (!mounted || (_headerChannel == null && _headerProgram == null)) return;
    setState(() {
      _headerChannel = null;
      _headerProgram = null;
    });
  }

  /// Landing on a channel with nothing cached forces a fetch instead, at most
  /// this often, without allowing sustained movement to queue one load per
  /// repeated key event.
  static const _blindThrottle = Duration(milliseconds: 500);
  DateTime? _lastBlindLoad;
  Timer? _directionalBackoff;

  void _scheduleVisibleLoad() {
    _loadTimer?.cancel();
    _prewarm._observeBrowseCenter(_channels.length, _center);
    // A held scroll can keep the debounce from firing. Start the next batch
    // as soon as it reaches the lookahead threshold instead.
    if (_ready && _prewarm._browsePreload(_channels, _center) != null) {
      if (_directionalBackoff?.isActive != true) unawaited(_loadVisible());
      return;
    }
    if (_ready && _vm.unfilteredProgramsForChannel(_centeredId).isEmpty) {
      final now = DateTime.now();
      final last = _lastBlindLoad;
      if (last == null || now.difference(last) >= _blindThrottle) {
        _lastBlindLoad = now;
        unawaited(_loadVisible());
        return;
      }
    }
    _loadTimer = Timer(_debounce, () => unawaited(_loadVisible()));
  }

  Future<void> _loadVisible() async {
    if (!_ready || !mounted || _dismissed) return;
    if (_loadingVisible) {
      _loadAgain = true;
      return;
    }
    _loadingVisible = true;
    final revision = widget.selectionRevision;
    final center = _centeredId;
    final preload = _prewarm._browsePreload(_channels, _center);
    final firstMissing = preload == null ? null :
        _channels[(_center + preload.step * preload.offset) % _channels.length].id;
    bool isCurrent() =>
        mounted &&
        !_dismissed &&
        revision == widget.selectionRevision;
    bool isVisible() => isCurrent() && center == _centeredId;
    var attempted = false;
    try {
      attempted = await _prewarm.ensureVisibleChannels(
        _neighborhood(),
        strip: (channels: _channels, center: _center),
        isCurrent: isCurrent,
        isVisible: isVisible,
      );
    } catch (_) {
      // Keep cached cards until the next visible load or scheduled refresh.
    } finally {
      if (attempted && isCurrent() && firstMissing != null &&
          !_vm.hasUnfilteredListingsFor(firstMissing, at: _prewarm._now())) {
        _directionalBackoff?.cancel();
        _directionalBackoff = Timer(_blindThrottle, () {
          // Stationary browsing already has a one-shot batch retry.
          if (mounted && !_dismissed && _prewarm._browseStep != 0) {
            _scheduleVisibleLoad();
          }
        });
      }
      _loadingVisible = false;
      if (mounted && !_dismissed && _loadAgain) {
        _loadAgain = false;
        _scheduleVisibleLoad();
      }
    }
  }

  void _scheduleHeader() {
    _headerTimer?.cancel();
    _headerTimer = Timer(_debounce, () {
      if (_scrolling) {
        _scheduleHeader();
        return;
      }
      setState(() {
        _invalidateEntries();
        _updateHeader();
      });
    });
  }

  bool _onScroll(ScrollNotification notification) {
    if (notification.metrics.axis != Axis.horizontal) return false;
    if (notification is ScrollStartNotification) {
      _scrolling = true;
      _clearHeader();
      _scheduleHeader();
    } else if (notification is ScrollEndNotification) {
      _scrolling = false;
      _scheduleHeader();
    }
    return false;
  }

  void _resetInactivity() {
    _hideTimer?.cancel();
    if (!_dismissed) _hideTimer = Timer(widget.inactivityDuration, _dismiss);
  }

  /// Reverses the entrance before handing back to the host. The overlay stays
  /// mounted and focused throughout, so the back key-up that follows the
  /// key-down it consumed is swallowed here rather than reaching the route.
  /// The host's own suppression window then covers the unmounted case.
  void _dismiss() {
    if (_dismissed) return;
    _dismissed = true;
    _hideTimer?.cancel();
    _slide.reverse();
  }

  /// The host is told only once the strip has left the screen, so the overlay
  /// keeps focus, and keeps eating the trailing back key-up, until then.
  void _onSlideStatus(AnimationStatus status) {
    if (status == AnimationStatus.dismissed && _dismissed && mounted) {
      widget.onDismiss();
    }
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    _resetInactivity();
    if (event.logicalKey.isBackKey) {
      if (event is KeyDownEvent) _dismiss();
      return KeyEventResult.handled;
    }
    if (event.logicalKey.isDownKey) {
      if (event is KeyDownEvent) {
        _dismissed = true;
        _hideTimer?.cancel();
        widget.onShowControls();
      }
      return KeyEventResult.handled;
    }
    // The strip only moves sideways. Left unhandled, UP falls through to the
    // host and then to directional traversal, which pulls focus off the strip
    // so LEFT, RIGHT and OK stop reaching it and only back gets out.
    if (event.logicalKey.isUpKey) return KeyEventResult.handled;
    return KeyEventResult.ignored;
  }

  GuideProgram? _currentProgram(String channelId, [DateTime? at]) {
    final now = at ?? DateTime.now();
    for (final program in _vm.unfilteredProgramsForChannel(channelId)) {
      if (!now.isBefore(program.startDate) && now.isBefore(program.endDate)) {
        return program;
      }
    }
    return null;
  }

  /// [GuideFilter] is localised here, at the UI edge, so the data layer stays
  /// language-free.
  String _filterLabel(GuideFilter filter) {
    final l10n = AppLocalizations.of(context);
    return switch (filter) {
      GuideFilter.all => l10n.all,
      GuideFilter.movies => l10n.movies,
      GuideFilter.series => l10n.series,
      GuideFilter.sports => l10n.sports,
      GuideFilter.news => l10n.news,
      GuideFilter.kids => l10n.kids,
      GuideFilter.premiere => l10n.premiere,
      GuideFilter.favorites => l10n.favorites,
    };
  }

  List<String> _categoryLabels(GuideProgram program) => [
    for (final tag in program.categoryTags) _filterLabel(tag),
  ];

  String _timeRange(GuideProgram program) =>
      '${TimeOfDay.fromDateTime(program.startDate).format(context)} - '
      '${TimeOfDay.fromDateTime(program.endDate).format(context)}';

  ChannelCarouselEntry _entry(GuideChannel channel, DateTime now) {
    final program = _currentProgram(channel.id, now);
    return ChannelCarouselEntry(
      channelId: channel.id,
      channelNumber: channel.number,
      channelName: channel.name,
      logoUrl: channel.imageTag == null
          ? null
          : _vm.imageApi.getPrimaryImageUrl(
              channel.id,
              maxHeight: 80,
              tag: channel.imageTag,
            ),
      isFavorite: channel.isFavorite,
      programTitle: program?.name,
      timeLabel: program == null ? null : _timeRange(program),
      rating: program?.officialRating,
      tags: program == null ? const [] : _categoryLabels(program),
      genre: program == null ? null : epgGenreFor(program),
      isLive: program != null,
      progress: program?.progressAt(now) ?? 0,
      hasTimer: program?.hasTimer == true,
      hasSeriesTimer: program?.hasSeriesTimer == true,
      programLoading:
          program == null &&
          _vm.loadStateFor(channel.id) != GuideChannelLoadState.loaded,
    );
  }

  /// Height the four header lines occupy. The header styles name no font, so
  /// the theme's family decides the line boxes and belongs in the key: a pixel
  /// theme lays out taller than the default one. Cached because laying out
  /// three `TextPainter`s on every debounced rebuild would cost more than the
  /// header does.
  static final Map<(TextScaler, TextStyle, TextStyle, TextStyle), double>
  _headerExtents = {};

  static double _headerExtent(BuildContext context) {
    final base = DefaultTextStyle.of(context).style;
    final scaler = MediaQuery.textScalerOf(context);
    final title = base.merge(_titleStyle);
    final meta = base.merge(_metaStyle);
    final overview = base.merge(_overviewStyle);
    return _headerExtents[(scaler, title, meta, overview)] ??=
        _headerPadding.vertical +
        _lineHeight(title, scaler) +
        _titleGap +
        _lineHeight(meta, scaler) +
        _overviewGap +
        _overviewLines * _lineHeight(overview, scaler);
  }

  static double _lineHeight(TextStyle style, TextScaler scaler) {
    final painter = TextPainter(
      text: TextSpan(text: 'Ag', style: style),
      textDirection: TextDirection.ltr,
      textScaler: scaler,
      maxLines: 1,
    )..layout();
    final height = painter.height.ceilToDouble();
    painter.dispose();
    return height;
  }

  Widget _header() {
    final channel = _headerChannel;
    final program = _headerProgram;
    if (channel == null) return const SizedBox.shrink();
    final number = program?.seasonEpisodeLabel;
    final suffix = number == null ? '' : ' ($number)';
    // Some sources repeat the program name as the episode title. Showing it
    // twice reads as a glitch.
    final episodeTitle = program?.episodeTitle;
    final episodeName =
        episodeTitle != null &&
            episodeTitle.isNotEmpty &&
            episodeTitle != program?.name
        ? ' - $episodeTitle'
        : '';
    // No panel of its own: the description and the strip read as one block
    // over the overlay scrim, which is what carries legibility here.
    return Container(
      key: const ValueKey('carousel-program-header'),
      width: double.infinity,
      padding: _headerPadding,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '${program?.name ?? channel.name}$episodeName$suffix',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: _titleStyle,
          ),
          const SizedBox(height: _titleGap),
          Text(
            [
              // Channel number and call sign are on the focused card already.
              if (program != null) _timeRange(program),
              if (program?.officialRating?.trim() case final String rating
                  when rating.isNotEmpty)
                rating,
              if (program != null) ..._categoryLabels(program),
            ].join(' · '),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: _metaStyle,
          ),
          if (program?.overview case final String overview) ...[
            const SizedBox(height: _overviewGap),
            MarqueeText(
              text: overview,
              maxLines: _overviewLines,
              style: _overviewStyle,
              pauseDurationMs: 1600,
              showDotSeparator: false,
            ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Focus(
    focusNode: _overlayFocus,
    onKeyEvent: _onKey,
    child: Align(
      alignment: Alignment.bottomCenter,
      child: SlideTransition(
        position: _offset,
        child: Container(
          // Inside the 5% a television keeps clear at its edges, which is
          // about 37 points of the canvas every panel lays out on, while
          // still dropping the overlay close to that line.
          padding: const EdgeInsets.fromLTRB(33, 33, 33, 33),
          decoration: BoxDecoration(
            // Reaches most of its darkness by the time it is behind the
            // description, which no longer carries a panel of its own.
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              stops: const [0.0, 0.28, 1.0],
              colors: [
                Colors.transparent,
                Colors.black.withValues(alpha: 0.82),
                Colors.black.withValues(alpha: 0.94),
              ],
            ),
          ),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final visible = ChannelCarouselCard.layoutFor(
                constraints.maxWidth,
              ).count;
              if (_scrolling && _channels.length <= visible) {
                _scrolling = false;
                _updateHeader();
              }
              if (_visibleCards != visible) {
                _visibleCards = visible;
                _scheduleVisibleLoad();
              }
              return Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(height: _headerExtent(context), child: _header()),
                  const SizedBox(height: 12),
                  if (_channels.isNotEmpty)
                    NotificationListener<ScrollNotification>(
                      onNotification: _onScroll,
                      child: ChannelCarousel(
                        focusNode: _carouselFocus,
                        channels: _currentEntries,
                        selectionRevision: widget.selectionRevision,
                        initialIndex: _center,
                        onChannelCentered: _centered,
                        onChannelSelected: (entry) =>
                            widget.onChannelSelected(entry.channelId),
                        onBack: _dismiss,
                        onKeyInteraction: _resetInactivity,
                      ),
                    )
                  else
                    const SizedBox(height: ChannelCarousel.stripHeight),
                ],
              );
            },
          ),
        ),
      ),
    ),
  );
}
