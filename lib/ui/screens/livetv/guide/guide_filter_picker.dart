import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get_it/get_it.dart';
import 'package:moonfin_design/moonfin_design.dart';

import '../../../../data/viewmodels/live_tv_guide_view_model.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../preference/user_preferences.dart';
import '../../../../util/focus/dpad_keys.dart';
import '../../../../util/focus/key_event_utils.dart';
import '../../../../util/platform_detection.dart';
import '../../../widgets/local_search_field.dart';
import '../../../widgets/overlay_sheet.dart';

export '../../../../data/viewmodels/live_tv_guide_view_model.dart'
    show GuideFilterChoice;

typedef _RowId = (GuideFilterChoice, bool);


class GuideFilterPicker extends StatefulWidget {
  const GuideFilterPicker({
    super.key,
    required this.vm,
    required this.includeCategories,
    required this.filterLabel,
    required this.sidePanel,
    this.onDirectionalClose,
  });

  final LiveTvGuideViewModel vm;
  final bool includeCategories;
  final String Function(GuideFilter) filterLabel;
  final bool sidePanel;
  final VoidCallback? onDirectionalClose;

  @override
  State<GuideFilterPicker> createState() => _GuideFilterPickerState();
}

typedef _Row = ({String label, _RowId? id, IconData? icon, int? count});

class _GuideFilterPickerState extends State<GuideFilterPicker> {
  final _prefs = GetIt.instance<UserPreferences>();
  final _searchFieldKey = GlobalKey();
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  final _nodes = <_RowId, FocusNode>{};
  final _focusedRow = ValueNotifier<_RowId?>(null);
  final _hold = FocusedKeyHold();
  ScrollController? _scroll;
  bool _resetScrollOnAttach = false;
  String _query = '';
  List<_Row> _visibleRows = const [];
  Set<GuideFilterChoice> _visiblePins = const {};
  int _saveAttempt = 0;
  ({GuideFilterChoice choice, int attempt})? _saveError;
  Timer? _saveErrorTimer;

  @override
  void initState() {
    super.initState();
    if (!PlatformDetection.isTV || !widget.sidePanel) return;
    // The TV route observer can give Search focus before the list lays out.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || ModalRoute.isCurrentOf(context) != true) return;
      final active = _visibleRows
          .where((row) => row.id?.$1 == widget.vm.filterChoice)
          .firstOrNull
          ?.id;
      if (active != null) _focusRow(active);
    });
  }

  List<GuideFilterChoice> get _saved => widget.vm.availableSavedFilters(
    includeCategories: widget.includeCategories,
  );

  void _focusRow(_RowId id) {
    final index = _visibleRows.indexWhere((row) => row.id == id);
    final scroll = _scroll;
    if (index < 0 || scroll == null || !scroll.hasClients) return;
    final height = _rowHeight;
    final top = index * height;
    final position = scroll.position;
    final visibleRoom = (position.viewportDimension - height).clamp(
      0.0,
      double.infinity,
    );
    final offset = position.pixels
        .clamp(top - visibleRoom, top)
        .clamp(0.0, position.maxScrollExtent);
    if (position.pixels != offset) scroll.jumpTo(offset);
    // Lazy rows beyond the old viewport attach during the next layout.
    final node = _nodes.putIfAbsent(id, FocusNode.new);
    node.requestFocus();
  }

  double get _rowHeight => MediaQuery.textScalerOf(context).scale(20) + 36;

  Future<void> _toggle(GuideFilterChoice choice) async {
    final attempt = ++_saveAttempt;
    try {
      await widget.vm.toggleSavedFilter(choice, pinned: !_visiblePins.contains(choice));
      final error = _saveError;
      if (mounted && error != null &&
          error.choice == choice && error.attempt < attempt) {
        _saveErrorTimer?.cancel();
        setState(() => _saveError = null);
      }
    } catch (error) {
      debugPrint('Could not save guide favorites (${error.runtimeType})');
      _showSaveError(choice, attempt);
    }
  }

  // A local edit or another device can remove the focused saved copy.
  // Move with the list rebuild, even while a local upload is still waiting.
  void _restoreRemovedPinFocus(Set<GuideFilterChoice> saved) {
    final id = _focusedRow.value;
    if (!PlatformDetection.isTV ||
        _query.isNotEmpty ||
        id == null ||
        !id.$2 ||
        saved.contains(id.$1) ||
        _nodes[id]?.hasFocus != true) {
      return;
    }
    final previous = _visibleRows.where((row) => row.id?.$2 == true).toList();
    final index = previous.indexWhere((row) => row.id == id);
    if (index < 0) return;
    final target = saved.isEmpty
        ? (id.$1, false)
        : (saved.elementAt(index.clamp(0, saved.length - 1)), true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _query.isNotEmpty || ModalRoute.isCurrentOf(context) != true) {
        return;
      }
      final focused = _focusedRow.value;
      if (_searchFocus.hasFocus || (focused != null && focused != id)) return;
      _focusRow(target);
    });
  }

  void _showSaveError(GuideFilterChoice choice, int attempt) {
    if (!mounted || ModalRoute.isCurrentOf(context) != true) return;
    _saveErrorTimer?.cancel();
    setState(() => _saveError = (choice: choice, attempt: attempt));
    _saveErrorTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _saveError = null);
    });
  }

  List<_Row> _rows(AppLocalizations l10n, Set<GuideFilterChoice> saved) {
    final rows = <_Row>[];
    void section(String label) =>
        rows.add((label: label, id: null, icon: null, count: null));

    void add(GuideFilterChoice choice, {bool savedCopy = false}) {
      final (filter, group) = choice;
      final label = group ??
          (filter == GuideFilter.all ? l10n.guideAllChannels : widget.filterLabel(filter));
      if (!label.toLowerCase().contains(_query)) return;
      rows.add((
        id: (choice, savedCopy),
        label: label,
        icon: group != null
            ? Icons.folder_outlined
            : switch (filter) {
                GuideFilter.movies => Icons.movie_outlined,
                GuideFilter.series => Icons.tv,
                GuideFilter.sports => Icons.sports_soccer,
                GuideFilter.news => Icons.newspaper,
                GuideFilter.kids => Icons.child_care,
                GuideFilter.premiere => Icons.new_releases_outlined,
                GuideFilter.favorites => Icons.favorite_border,
                GuideFilter.all => Icons.live_tv,
              },
        count: group == null ? null : widget.vm.channelCountForGroup(group),
      ));
    }

    add((GuideFilter.all, null));
    add((GuideFilter.favorites, null));
    if (_query.isEmpty && saved.isNotEmpty) {
      section(l10n.guideFavoriteGroupsAndCategories);
      for (final choice in saved) {
        add(choice, savedCopy: true);
      }
    }
    void addSection(String title, Iterable<GuideFilterChoice> choices) {
      final start = rows.length;
      section(title);
      for (final choice in choices) {
        add(choice);
      }
      if (rows.length == start + 1) rows.removeLast();
    }

    addSection(
      l10n.liveTvChannelGroups,
      widget.vm.availableGroups.map((g) => (GuideFilter.all, g)),
    );
    if (widget.includeCategories) {
      addSection(
        l10n.liveTvProgrammeCategories,
        widget.vm.availableProgrammeCategories.map((f) => (f, null)),
      );
    }
    return rows;
  }

  Widget _remoteHint(String key, String action) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      DecoratedBox(
        decoration: BoxDecoration(
          color: AppColorScheme.onSurface.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(5),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          child: Text(key),
        ),
      ),
      const SizedBox(width: 6),
      Text(action),
    ],
  );

  @override
  void dispose() {
    _saveErrorTimer?.cancel();
    _scroll?.dispose();
    _search.dispose();
    _searchFocus.dispose();
    _hold.dispose();
    _focusedRow.dispose();
    for (final node in _nodes.values) {
      node.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final direction = Directionality.of(context);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final heightAboveKeyboard = MediaQuery.sizeOf(context).height - keyboard;
    final compact =
        !widget.sidePanel &&
        keyboard > 0 &&
        heightAboveKeyboard < 240;
    const topPadding = 8.0;
    final availableHeight = (heightAboveKeyboard -
            MediaQuery.paddingOf(context).vertical - topPadding)
        .clamp(0.0, double.infinity);
    final headerOnly = compact && availableHeight < kMinInteractiveDimension;
    final search = LocalSearchField(
      key: _searchFieldKey,
      controller: _search,
      focusNode: _searchFocus,
      compact: compact,
      hint: widget.includeCategories
          ? l10n.guideSearchGroupsAndCategories
          : l10n.guideSearchGroups,
      onChanged: (value) {
        setState(() => _query = value.trim().toLowerCase());
        if (_scroll?.hasClients == true) {
          _scroll!.jumpTo(0);
        } else {
          _resetScrollOnAttach = true;
        }
      },
    );
    final header = Row(
      children: [
        if (!widget.sidePanel) const BackButton(),
        Expanded(
          child: compact
              ? search
              : Text(
                  l10n.filters,
                  style: Theme.of(context).textTheme.titleLarge,
                  overflow: TextOverflow.ellipsis,
                ),
        ),
      ],
    );
    final saveWarning = _saveError == null
        ? null
        : Semantics(
            liveRegion: true,
            child: compact
                ? Text(
                    l10n.guideSavedFilterSaveFailed,
                    style: Theme.of(context).textTheme.labelSmall,
                  )
                : Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: ListTile(
                      dense: true,
                      tileColor: AppColors.red500.withValues(alpha: 0.18),
                      shape: RoundedRectangleBorder(
                        side: const BorderSide(color: AppColors.red500),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      leading: const Icon(
                        Icons.error_outline,
                        color: AppColors.red500,
                      ),
                      title: Text(l10n.guideSavedFilterSaveFailed),
                    ),
                  ),
          );
    final closeOnBack = createDialogBackCloseHandler(context);
    return Focus(
      canRequestFocus: false,
      onKeyEvent: (_, event) {
        final id = _focusedRow.value;
        final rowFocus = _nodes[id];
        if (PlatformDetection.isTV &&
            id != null &&
            rowFocus != null &&
            rowFocus.hasFocus) {
          if (event.isActionable && event.logicalKey.isUpKey) {
            final previous = _visibleRows
                .takeWhile((row) => row.id != id)
                .map((row) => row.id)
                .nonNulls
                .lastOrNull;
            if (previous == null) {
              _searchFocus.requestFocus();
            } else {
              _focusRow(previous);
            }
            return KeyEventResult.handled;
          }
          if (isActivateKey(event)) {
            final canPin = id.$1.canFavorite;
            void select() => Navigator.of(context).pop(id.$1);
            return _hold.start(
              event,
              origin: rowFocus,
              stillFocused: () =>
                  rowFocus.hasPrimaryFocus &&
                  ModalRoute.isCurrentOf(context) == true,
              onPress: canPin ? null : select,
              onTap: canPin ? select : null,
              onHold: () {
                if (canPin) unawaited(_toggle(id.$1));
              },
            );
          }
        }
        if (event.isActionable &&
            event.logicalKey.isBackKey &&
            !(event.logicalKey == LogicalKeyboardKey.backspace &&
                _searchFocus.hasFocus)) {
          if (event is KeyDownEvent &&
              !DialogBackSuppressor.handleAppKeyboardBack(event, isAndroid: PlatformDetection.isAndroid)) {
            closeOnBack();
          }
          return KeyEventResult.handled;
        }
        if (widget.sidePanel &&
            (PlatformDetection.isTV || !_searchFocus.hasFocus) &&
            event is KeyDownEvent &&
            event.logicalKey.isTowardEnd(direction)) {
          widget.onDirectionalClose?.call();
          Navigator.of(context).pop();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: Material(
        color: AppColorScheme.surface,
        child: SafeArea(
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              12,
              topPadding,
              12,
              (compact ? 0 : 8) + keyboard,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Keep the search alive while the keyboard covers the list.
                if (compact)
                  ConstrainedBox(
                    constraints: BoxConstraints(maxHeight: availableHeight),
                    child: SingleChildScrollView(
                      primary: false,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          ?saveWarning,
                          header,
                        ],
                      ),
                    ),
                  )
                else
                  header,
                if (!compact) ...[
                  const SizedBox(height: 8),
                  search,
                  const SizedBox(height: 8),
                ],
                if (!headerOnly) Expanded(
                  child: ListenableBuilder(
                    listenable: Listenable.merge([widget.vm, _prefs]),
                    builder: (context, _) {
                      final saved = _visiblePins = _saved.toSet();
                      _restoreRemovedPinFocus(saved);
                      final rows = _visibleRows = _rows(l10n, saved);
                      final rowHeight = _rowHeight;
                      final indices = {
                        for (var i = 0; i < rows.length; i++)
                          if (rows[i].id != null) rows[i].id!: i,
                      };
                      final selected = rows.indexWhere(
                        (row) => row.id?.$1 == widget.vm.filterChoice,
                      );
                      _scroll ??= ScrollController(
                        initialScrollOffset: selected > 2
                            ? (selected - 2) * rowHeight
                            : 0,
                        onAttach: (position) {
                          if (!_resetScrollOnAttach) return;
                          WidgetsBinding.instance.addPostFrameCallback((_) {
                            if (mounted &&
                                _resetScrollOnAttach &&
                                _scroll?.positions.contains(position) == true) {
                              _resetScrollOnAttach = false;
                              position.jumpTo(0);
                            }
                          });
                        },
                      );
                      final list = ListView.builder(
                        controller: _scroll,
                        findChildIndexCallback: (key) =>
                            key is ValueKey<_RowId> ? indices[key.value] : null,
                        itemCount: rows.length,
                        itemExtent: rowHeight,
                        itemBuilder: (context, index) {
                          final row = rows[index];
                          final id = row.id;
                          if (id == null) {
                            return Align(
                              alignment: AlignmentDirectional.centerStart,
                              child: Text(
                                row.label,
                                style: Theme.of(context).textTheme.labelLarge,
                              ),
                            );
                          }
                          final choice = id.$1;
                          final active = choice == widget.vm.filterChoice;
                          return ListTile(
                            key: ValueKey(id),
                            focusNode: _nodes.putIfAbsent(id, FocusNode.new),
                            onFocusChange: (focused) {
                              if (focused) {
                                _focusedRow.value = id;
                              } else if (_focusedRow.value == id) {
                                _focusedRow.value = null;
                              }
                            },
                            autofocus:
                                widget.sidePanel &&
                                index == selected &&
                                _query.isEmpty,
                            selected: active,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                            focusColor: AppColorScheme.accent.withValues(
                              alpha: 0.32,
                            ),
                            selectedColor: widget.sidePanel
                                ? AppColorScheme.accent
                                : Colors.black,
                            selectedTileColor: widget.sidePanel
                                ? null
                                : AppColorScheme.accent,
                            leading: Icon(
                              row.icon,
                              color: choice.$1 == GuideFilter.favorites
                                  ? AppColorScheme.onSurface
                                  : null,
                            ),
                            title: Text(
                              row.label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (saved.contains(choice))
                                  Padding(
                                    padding: const EdgeInsetsDirectional.only(end: 4),
                                    child: Icon(
                                      Icons.favorite,
                                      semanticLabel: l10n.favorited,
                                      size: 12,
                                      color: AppColors.red500,
                                    ),
                                  ),
                                if (row.count != null) Text('${row.count}'),
                                if (active) const Icon(Icons.check),
                              ],
                            ),
                            onTap: () => Navigator.of(context).pop(choice),
                            onLongPress: choice.canFavorite
                                ? () => _toggle(choice)
                                : null,
                          );
                        },
                      );
                      // Keep the list attached so query edits can reset its offset.
                      return Stack(
                        fit: StackFit.expand,
                        children: [
                          list,
                          if (rows.isEmpty) Center(child: Text(l10n.noResults)),
                        ],
                      );
                    },
                  ),
                ),
                if (!compact && saveWarning != null) saveWarning,
                if (PlatformDetection.isTV)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Wrap(
                      spacing: 16,
                      children: [
                        _remoteHint(l10n.ok, l10n.select),
                        if (widget.sidePanel) _remoteHint(direction == TextDirection.ltr ? '→' : '←', l10n.close),
                        ListenableBuilder(
                          listenable: Listenable.merge([
                            _focusedRow,
                            widget.vm,
                            _prefs,
                          ]),
                          builder: (context, _) {
                            final choice = _focusedRow.value?.$1;
                            if (choice == null || !choice.canFavorite) {
                              return const SizedBox.shrink();
                            }
                            return _remoteHint(
                              l10n.guideHoldOk,
                              _saved.contains(choice)
                                  ? l10n.guideUnfavorite
                                  : l10n.favorite,
                            );
                          },
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
