import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get_it/get_it.dart';
import 'package:moonfin_design/moonfin_design.dart';
import 'package:playback_core/playback_core.dart';

import '../../../../data/services/user_data_sync.dart';
import '../../../../data/services/xtream_vod.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../util/focus/dpad_keys.dart';
import '../../../../util/platform_detection.dart';
import '../../../navigation/destinations.dart';
import '../../../navigation/playback_launcher.dart';
import '../../../widgets/bounded_network_image.dart';
import '../../../widgets/focus/menu_action_row.dart';
import '../../../widgets/media_card.dart';
import '../../../widgets/track_selector_dialog.dart';

/// The guide stays mounted below this view. Each level keeps its own scroll
/// position and last selected tile, including across a player route.
class VodBrowser extends StatefulWidget {
  const VodBrowser({
    super.key,
    required this.group,
    required this.api,
    required this.onBrowse,
    required this.onClose,
  });
  final VodGroup group;
  final XtreamVod api;
  final VoidCallback onBrowse;
  final VoidCallback onClose;
  @override
  State<VodBrowser> createState() => VodBrowserState();
}

class _Level {
  _Level({this.series, this.season});
  final VodTitle? series;
  final VodTitle? season;
  final scroll = ScrollController();
  final tiles = <VodTitle>[];
  final nodes = <int, FocusNode>{};
  int selected = 0;
  int next = 0;
  bool more = true;
  bool loading = false;
  bool failed = false;
  bool disposed = false;

  void dispose() {
    disposed = true;
    scroll.dispose();
    for (final n in nodes.values) {
      n.dispose();
    }
  }
}

enum _Action { play, resume, favorite, watched }

class VodBrowserState extends State<VodBrowser> {
  final _levels = <_Level>[];
  final _browse = FocusNode();
  bool _busy = false;
  _Level get _current => _levels.last;
  AppLocalizations get _labels => AppLocalizations.of(context);

  @override
  void initState() {
    super.initState();
    userDataSync.addListener(_userChanged);
    _push(_Level());
  }

  void _userChanged() {
    if (!mounted) return;
    if (!widget.api.active) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !widget.api.active) widget.onClose();
      });
    } else {
      setState(() {});
    }
  }

  @override
  void didUpdateWidget(VodBrowser oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.group != widget.group || oldWidget.api != widget.api) {
      for (final l in _levels) {
        l.dispose();
      }
      _levels.clear();
      _push(_Level());
    }
  }

  @override
  void dispose() {
    userDataSync.removeListener(_userChanged);
    _browse.dispose();
    for (final l in _levels) {
      l.dispose();
    }
    super.dispose();
  }

  void _push(_Level level) {
    _levels.add(level);
    level.scroll.addListener(() => _loadNearEnd(level));
    unawaited(_load(level));
  }

  void _loadNearEnd(_Level level) {
    if (!mounted || level.disposed || level != _current) return;
    if (level.failed || _busy) return;
    if (level.tiles.isEmpty ||
        (level.scroll.hasClients && level.scroll.position.extentAfter < 450)) {
      unawaited(_load(level));
    }
  }

  Future<void> _load(_Level level) async {
    if (level.disposed || level.loading || !level.more) return;
    final first = level.tiles.isEmpty;
    level.loading = true;
    level.failed = false;
    try {
      do {
        final start = level.next;
        final page = await widget.api.page(
          widget.group,
          start: start,
          series: level.series,
          season: level.season,
        );
        if (!mounted || level.disposed) return;
        // A saved item may have been removed while this page was in flight.
        if (_busy && !first && widget.group.shelf != VodShelf.group) return;
        if (start != level.next) continue;
        level.next = page.next;
        level.more = page.next < page.total;
        level.tiles.addAll(page.titles);
        // The saved shelves only contain items for the current user.
        if (page.titles.isNotEmpty) break;
      } while (level.more);
    } catch (_) {
      level.failed = true;
    } finally {
      if (mounted && !level.disposed) {
        setState(() => level.loading = false);
        if (first && level == _current) {
          _restore(level);
        } else if (level.more) {
          WidgetsBinding.instance.addPostFrameCallback(
            (_) => _loadNearEnd(level),
          );
        }
      }
    }
  }

  void _restore(_Level level) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _loadNearEnd(level);
      if (!PlatformDetection.isTV && !PlatformDetection.useDesktopUi) return;
      if (!mounted ||
          level.disposed ||
          level != _current ||
          ModalRoute.isCurrentOf(context) == false) {
        return;
      }
      final node = level.nodes[level.selected];
      if (node?.context != null) {
        node!.requestFocus();
        Scrollable.ensureVisible(
          node.context!,
          alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
        );
      } else if (!level.failed) {
        _browse.requestFocus();
      }
    });
  }

  void back() {
    if (_levels.length <= 1) {
      widget.onClose();
      return;
    }
    setState(() => _levels.removeLast().dispose());
    _restore(_current);
  }

  String _name(VodTitle title) {
    if (title.kind == VodKind.season) {
      return _labels.seasonNumber(title.season ?? 1);
    }
    if (title.kind == VodKind.episode && title.episode != null) {
      return 'S${title.season ?? 1} E${title.episode} · ${title.name}';
    }
    return title.name;
  }

  Future<void> _select(_Level level, int index) async {
    if (_busy || !widget.api.active) return;
    level.selected = index;
    final title = level.tiles[index];
    switch (title.kind) {
      case VodKind.series:
        setState(() => _push(_Level(series: title)));
      case VodKind.season:
        setState(() => _push(_Level(series: level.series, season: title)));
      case VodKind.movie:
      case VodKind.episode:
        await _actions(level, title);
    }
  }

  Future<void> _actions(_Level level, VodTitle title) async {
    final labels = _labels;
    final resume = title.ticks > 0;
    final action = await showStyledPlayerDialog<_Action>(
      context,
      title: _name(title),
      builder: (dialog) {
        Widget option(_Action action, IconData icon, String text) =>
            MenuActionRow(
              icon: icon,
              label: text,
              autofocus: action == (resume ? _Action.resume : _Action.play),
              onPressed: () => Navigator.of(dialog).pop(action),
            );
        return SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (title.overview case final description?)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 8,
                  ),
                  child: Text(
                    description,
                    maxLines: 5,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              if (resume)
                option(_Action.resume, Icons.play_arrow, labels.resume),
              option(
                _Action.play,
                resume ? Icons.replay : Icons.play_arrow,
                resume ? labels.startOver : labels.play,
              ),
              option(
                _Action.favorite,
                title.favorite ? Icons.favorite : Icons.favorite_border,
                title.favorite
                    ? labels.contextMenuRemoveFromFavorites
                    : labels.contextMenuAddToFavorites,
              ),
              option(
                _Action.watched,
                Icons.check_circle_outline,
                title.played
                    ? labels.contextMenuMarkUnwatched
                    : labels.contextMenuMarkWatched,
              ),
            ],
          ),
        );
      },
    );
    if (action != null && mounted && !level.disposed) {
      await _act(level, title, action);
    }
  }

  Future<void> _act(_Level level, VodTitle title, _Action action) async {
    if (_busy || !widget.api.active) return;
    final api = widget.api;
    final group = widget.group;
    setState(() => _busy = true);
    try {
      if (action == _Action.favorite || action == _Action.watched) {
        await api.toggle(group, title, favorite: action == _Action.favorite);
      } else {
        final item = await api.resolve(group, title);
        if (!mounted || !api.active || level.disposed || level != _current) {
          return;
        }
        final player = GetIt.instance<PlaybackManager>();
        final position = action == _Action.resume
            ? Duration(microseconds: title.ticks ~/ 10)
            : Duration.zero;
        await launchPlayerWhilePreparing(
          context,
          manager: player,
          destination: Destinations.videoPlayer,
          startPlayback: (session) async {
            if (!api.active) return false;
            await runPlaybackStart(
              session,
              () => player.playItems(
                [item],
                startPosition: position,
                enableDirectPlay: false,
              ),
            );
            return true;
          },
        );
        if (mounted && api.active) await api.refresh([title]);
      }
      if (!mounted || level.disposed || !api.active) return;
      if (!title.belongsTo(group.shelf)) {
        // Saved shelves use offsets. Removing an entry moves the next unseen row up.
        final first = _levels.first;
        final index = first.tiles.indexWhere((t) => t.itemId == title.itemId);
        if (index < 0) return;
        first.tiles.removeAt(index);
        first.next--;
        if (index < first.selected || first.selected == first.tiles.length) {
          first.selected = math.max(0, first.selected - 1);
        }
      }
    } catch (_) {
      if (mounted && api.active) {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(SnackBar(content: Text(_labels.failedToLoad)));
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _restore(_current);
      }
    }
  }

  KeyEventResult _move(
    _Level level,
    int index,
    int columns,
    double stride,
    KeyEvent event,
  ) {
    final key = event.logicalKey;
    if (!event.isActionable || !key.isDirectional) {
      return KeyEventResult.ignored;
    }
    final direction = Directionality.of(context);
    if (key.isTowardStart(direction) && index % columns == 0) {
      if (event is KeyDownEvent) widget.onBrowse();
      return KeyEventResult.handled;
    }
    if (key.isUpKey && index < columns) {
      _browse.requestFocus();
      return KeyEventResult.handled;
    }
    if (key.isTowardEnd(direction) && index % columns == columns - 1) {
      return KeyEventResult.handled;
    }
    var target = key.isUpKey
        ? index - columns
        : key.isDownKey
        ? index + columns
        : key.isTowardStart(direction)
        ? index - 1
        : index + 1;
    if (target >= level.tiles.length) {
      if (level.more && !level.failed) unawaited(_load(level));
      if (!key.isDownKey ||
          index ~/ columns == (level.tiles.length - 1) ~/ columns) {
        return level.failed ? KeyEventResult.ignored : KeyEventResult.handled;
      }
      target = level.tiles.length - 1;
    }
    if (level.scroll.hasClients) {
      final pos = level.scroll.position;
      final offset = (target ~/ columns) * stride;
      final want = pos.pixels.clamp(
        offset - math.max(0.0, pos.viewportDimension - stride),
        offset,
      );
      if (want != pos.pixels) {
        level.scroll.jumpTo(want.clamp(0.0, pos.maxScrollExtent));
      }
    }
    level.nodes.putIfAbsent(target, FocusNode.new).requestFocus();
    return KeyEventResult.handled;
  }

  Widget _tile(_Level level, int index, int columns, double stride) {
    final title = level.tiles[index];
    final node = level.nodes.putIfAbsent(index, FocusNode.new);
    final name = _name(title);
    final art = title.image ?? level.series?.image;
    final placeholder = ColoredBox(
      color: AppColorScheme.surfaceVariant,
      child: Center(
        child: Icon(
          title.kind == VodKind.movie ? Icons.movie_outlined : Icons.tv,
          size: 38,
          color: Colors.white54,
        ),
      ),
    );
    return Padding(
      padding: const EdgeInsets.all(6),
      child: MediaCard(
        focusNode: node,
        cardFocusExpansion: false,
        onFocus: () => level.selected = index,
        onKeyEvent: (_, event) => _move(level, index, columns, stride, event),
        onTap: () => _select(level, index),
        aspectRatio: 0.7,
        isFavorite: title.favorite,
        isPlayed: title.played,
        playedPercentage: title.played ? null : title.progress * 100,
        art: art == null
            ? placeholder
            : BoundedNetworkImage(
                imageUrl: art,
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => placeholder,
              ),
        subtitleWidget: ListenableBuilder(
          listenable: node,
          builder: (_, _) => Text(
            name,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontWeight: node.hasFocus ? FontWeight.bold : FontWeight.w500,
            ),
          ),
        ),
      ),
    );
  }

  Widget _retry(_Level level) => Center(
    child: TextButton.icon(
      autofocus: true,
      onPressed: () {
        setState(() => level.failed = false);
        unawaited(_load(level));
      },
      icon: const Icon(Icons.refresh),
      label: Text(_labels.retry),
    ),
  );

  Widget _grid(_Level level) {
    if (level.tiles.isEmpty) {
      if (level.failed) return _retry(level);
      if (level.loading) {
        return const Center(child: CircularProgressIndicator());
      }
      return Center(child: Text(_labels.noResults));
    }
    return LayoutBuilder(
      builder: (context, box) {
        final columns = math.max(
          1,
          (box.maxWidth / (PlatformDetection.isTV ? 162 : 142)).floor(),
        );
        final width = (box.maxWidth - 12 * (columns - 1)) / columns;
        final height =
            width * 1.43 + MediaQuery.textScalerOf(context).scale(52);
        return Column(
          children: [
            Expanded(
              child: GridView.builder(
                key: ObjectKey(level),
                controller: level.scroll,
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: columns,
                  crossAxisSpacing: 12,
                  mainAxisSpacing: 12,
                  mainAxisExtent: height,
                ),
                itemCount: level.tiles.length,
                itemBuilder: (_, i) => _tile(level, i, columns, height + 12),
              ),
            ),
            if (level.failed) _retry(level),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final level = _current;
    final series = level.series;
    final labels = _labels;
    final title = series == null
        ? widget.group.name
        : level.season == null
        ? series.name
        : '${series.name} · ${_name(level.season!)}';
    return Material(
      color: AppColorScheme.surface,
      child: SafeArea(
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: PlatformDetection.isTV ? 28 : 12,
          ),
          child: Column(
            children: [
              Row(
                children: [
                  BackButton(onPressed: back),
                  Focus(
                    canRequestFocus: false,
                    onKeyEvent: (_, event) {
                      if (event.isActionable &&
                          event.logicalKey.isDownKey &&
                          level.tiles.isNotEmpty) {
                        _restore(level);
                        return KeyEventResult.handled;
                      }
                      return KeyEventResult.ignored;
                    },
                    child: TextButton.icon(
                      focusNode: _browse,
                      onPressed: widget.onBrowse,
                      icon: const Icon(Icons.menu),
                      label: Text(labels.browse),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      title,
                      style: Theme.of(context).textTheme.titleMedium,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (series != null)
                    IconButton(
                      tooltip: series.favorite
                          ? labels.contextMenuRemoveFromFavorites
                          : labels.contextMenuAddToFavorites,
                      icon: Icon(
                        series.favorite
                            ? Icons.favorite
                            : Icons.favorite_border,
                      ),
                      onPressed: () => _act(level, series, _Action.favorite),
                    ),
                ],
              ),
              SizedBox(
                height: 3,
                child: _busy || level.loading
                    ? const LinearProgressIndicator()
                    : null,
              ),
              const SizedBox(height: 6),
              Expanded(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    for (final page in _levels)
                      Offstage(
                        key: ObjectKey(page),
                        offstage: page != level,
                        child: ExcludeFocus(
                          excluding: page != level,
                          child: _grid(page),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
