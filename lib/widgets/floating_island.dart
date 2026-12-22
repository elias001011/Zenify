/*
 *     Copyright (C) 2026 Valeri Gokadze
 *
 *     Musify is free software: you can redistribute it and/or modify
 *     it under the terms of the GNU General Public License as published by
 *     the Free Software Foundation, either version 3 of the License, or
 *     (at your option) any later version.
 *
 *     Musify is distributed in the hope that it will be useful,
 *     but WITHOUT ANY WARRANTY; without even the implied warranty of
 *     MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 *     GNU General Public License for more details.
 *
 *     You should have received a copy of the GNU General Public License
 *     along with this program.  If not, see <https://www.gnu.org/licenses/>.
 *
 *
 *     For more information about Musify, including how to contribute,
 *     please visit: https://github.com/gokadzev/Musify
 */

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/constants/motion.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/screens/search_page.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/widgets/floating_surface.dart';
import 'package:musify/widgets/spinner.dart';

const double _islandHeight = 44;
const double _islandMargin = FloatingSurface.edgeMargin;

/// About the width of the title island a page search grows out of.
const double _islandCompactWidth = 184;

/// The search field of a page that is, above all, a search: the island shows
/// it all the time, bound to the page's own [controller] and [focusNode], in
/// place of the title and the search shortcut. It never closes; Back leaves
/// the page.
class IslandPageSearch {
  const IslandPageSearch({
    required this.controller,
    required this.focusNode,
    required this.onSubmitted,
    this.autofocus = false,
    this.onChanged,
    this.loading,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final ValueChanged<String> onSubmitted;
  final bool autofocus;
  final ValueChanged<String>? onChanged;

  /// While true, the field's search icon turns into a spinner.
  final ValueListenable<bool>? loading;
}

/// A page with the floating island in place of an app bar: back (when there
/// is somewhere to go back to), the page title and optional actions.
///
/// The body extends under the island and gets its height as top padding,
/// which scroll views read like the bottom padding of the floating dock.
class IslandScaffold extends StatefulWidget {
  const IslandScaffold({
    super.key,
    required this.title,
    required this.body,
    this.headerTitleKey,
    this.actions = const [],
    this.onBack,
    this.onFilter,
    this.globalSearch = true,
    this.pageSearch,
    this.background,
  }) : assert(
         pageSearch == null || onFilter == null,
         'The island field is a page filter or a page search, not both',
       );

  final String title;
  final Widget body;

  /// Makes the island this page's search field, kept open.
  final IslandPageSearch? pageSearch;

  /// Behind the body and the island, e.g. the page glow; it does not scroll.
  final Widget? background;

  /// Turns the search shortcut into a live filter of this page (playlists).
  final ValueChanged<String>? onFilter;

  /// Offer the search shortcut, which opens the search page.
  final bool globalSearch;

  /// The title in the scrolling header. Show the island title only once its
  /// bottom has left the visible page, including wrapped and scaled text.
  final GlobalKey? headerTitleKey;
  final List<Widget> actions;

  /// Replaces the default pop, e.g. to return a result.
  final VoidCallback? onBack;

  /// Space a page keeps free at the top for the island.
  static const double inset = _islandHeight + _islandMargin * 2;

  /// Space a page keeps free at the top: the status bar, which its background
  /// reaches under, and the island. The same wherever it is read on the page,
  /// since it comes from the view padding, which the scaffold leaves alone.
  static double topSpace(BuildContext context) =>
      MediaQuery.viewPaddingOf(context).top + inset;

  @override
  State<IslandScaffold> createState() => _IslandScaffoldState();
}

class _IslandScaffoldState extends State<IslandScaffold> {
  late final _titleShown = ValueNotifier<bool>(widget.headerTitleKey == null);
  bool _visibilityScheduled = false;

  void _scheduleTitleVisibility() {
    if (widget.headerTitleKey == null || _visibilityScheduled) return;
    _visibilityScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _visibilityScheduled = false;
      if (!mounted) return;
      final title = widget.headerTitleKey?.currentContext?.findRenderObject();
      final page = context.findRenderObject();
      if (title is RenderBox && title.hasSize && page is RenderBox) {
        final bottom = title
            .localToGlobal(Offset(0, title.size.height), ancestor: page)
            .dy;
        _titleShown.value = bottom <= MediaQuery.viewPaddingOf(context).top;
      }
    });
  }

  @override
  void didUpdateWidget(IslandScaffold oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.headerTitleKey != oldWidget.headerTitleKey) {
      _titleShown.value = widget.headerTitleKey == null;
    }
  }

  @override
  void dispose() {
    _titleShown.dispose();
    super.dispose();
  }

  bool _onScroll(ScrollUpdateNotification notification) {
    if (notification.depth == 0 && notification.metrics.axis == Axis.vertical) {
      _scheduleTitleVisibility();
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    _scheduleTitleVisibility();
    final media = MediaQuery.of(context);
    // Room for the desktop rail, which floats over the page's background.
    final left = media.padding.left;

    return Scaffold(
      body: Stack(
        fit: StackFit.expand,
        children: [
          if (widget.background case final background?)
            Positioned.fill(child: IgnorePointer(child: background)),
          NotificationListener<ScrollUpdateNotification>(
            onNotification: _onScroll,
            child: Padding(
              padding: EdgeInsets.only(left: left),
              child: MediaQuery(
                data: media.copyWith(
                  padding: media.padding.copyWith(
                    top: IslandScaffold.topSpace(context),
                    left: 0,
                  ),
                ),
                child: NotificationListener<ScrollMetricsNotification>(
                  onNotification: (_) {
                    _scheduleTitleVisibility();
                    return false;
                  },
                  child: widget.body,
                ),
              ),
            ),
          ),
          Positioned(
            top: media.viewPadding.top + _islandMargin,
            left: left + _islandMargin,
            child: _Island(
              title: widget.title,
              titleShown: _titleShown,
              actions: widget.actions,
              onBack: widget.onBack,
              onFilter: widget.onFilter,
              globalSearch: widget.globalSearch,
              pageSearch: widget.pageSearch,
              maxWidth: media.size.width - left - _islandMargin * 2,
            ),
          ),
        ],
      ),
    );
  }
}

class _Island extends StatefulWidget {
  const _Island({
    required this.title,
    required this.titleShown,
    required this.actions,
    required this.onBack,
    required this.onFilter,
    required this.globalSearch,
    required this.pageSearch,
    required this.maxWidth,
  });

  final String title;
  final ValueListenable<bool> titleShown;
  final List<Widget> actions;
  final VoidCallback? onBack;
  final ValueChanged<String>? onFilter;
  final bool globalSearch;
  final IslandPageSearch? pageSearch;
  final double maxWidth;

  @override
  State<_Island> createState() => _IslandState();
}

class _IslandState extends State<_Island> with SingleTickerProviderStateMixin {
  static const _searchWidth = 480.0;

  final _ownController = TextEditingController();
  final _ownFocusNode = FocusNode();
  bool _searching = false;

  /// The bar's width as last laid out: the field grows out of exactly the
  /// island it replaces, and shrinks back into it.
  final _barKey = GlobalKey();
  double? _barWidth;

  static bool _usesOnlineSearch(_Island island) =>
      island.pageSearch == null &&
      island.onFilter == null &&
      island.globalSearch;

  // 1 with the field shown.
  late final _field = AnimationController(
    vsync: this,
    duration: Motion.medium,
    value: widget.pageSearch != null ? 1 : 0,
  )..addStatusListener((_) => setState(() {}));
  late final _fieldCurve = CurvedAnimation(
    parent: _field,
    curve: Motion.curve,
    reverseCurve: Motion.curve.flipped,
  );

  @override
  void didUpdateWidget(_Island oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_usesOnlineSearch(oldWidget) != _usesOnlineSearch(widget)) {
      if (_usesOnlineSearch(widget)) {
        offlineMode.addListener(_onOfflineChanged);
      } else {
        offlineMode.removeListener(_onOfflineChanged);
      }
    }
    // A page search arriving or leaving shows or hides the field.
    final had = oldWidget.pageSearch != null;
    final has = widget.pageSearch != null;
    if (has && !had) {
      _searching = false;
      _field.forward();
    } else if (!has && had && !_searching) {
      _field.reverse();
    }
  }

  // A page search brings its own, which the page owns.
  TextEditingController get _controller =>
      widget.pageSearch?.controller ?? _ownController;
  FocusNode get _focusNode => widget.pageSearch?.focusNode ?? _ownFocusNode;

  @override
  void dispose() {
    if (_usesOnlineSearch(widget))
      offlineMode.removeListener(_onOfflineChanged);
    _fieldCurve.dispose();
    _field.dispose();
    _ownController.dispose();
    _ownFocusNode.dispose();
    super.dispose();
  }

  void _openSearch() {
    // The global search is its own page, history included; the island
    // field is only for filtering this page.
    if (_usesOnlineSearch(widget)) {
      openSearch();
      return;
    }
    setState(() => _searching = true);
    _field.forward();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _searching) _ownFocusNode.requestFocus();
    });
  }

  void _closeSearch() {
    _controller.clear();
    widget.onFilter?.call('');
    setState(() => _searching = false);
    if (widget.pageSearch == null) {
      _ownFocusNode.unfocus();
      _field.reverse();
    }
  }

  /// The clear button: the text goes, the field and the focus stay.
  /// Leaving is the back arrow's job, in a filter as on the search page.
  void _clearText() {
    _controller.clear();
    widget.pageSearch?.onChanged?.call('');
    widget.onFilter?.call('');
    _focusNode.requestFocus();
  }

  void _submit(String query) {
    _focusNode.unfocus();
    if (widget.pageSearch case final page?) {
      page.onSubmitted(query);
      return;
    }
    final trimmed = query.trim();
    if (trimmed.isEmpty || offlineMode.value) return;
    if (widget.onFilter != null && !globalSearchOnEnter.value) return;
    // Keep the page filter and its text intact for Back from global search.
    openSearch(trimmed);
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final isPageSearch = widget.pageSearch != null;
    if (key == LogicalKeyboardKey.escape) {
      // A page search stays open; Escape only leaves the field.
      if (isPageSearch) {
        _focusNode.unfocus();
      } else {
        _closeSearch();
      }
      return KeyEventResult.handled;
    }
    if (isPageSearch && key == LogicalKeyboardKey.numpadEnter) {
      _submit(_controller.text);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  void initState() {
    super.initState();
    if (_usesOnlineSearch(widget)) offlineMode.addListener(_onOfflineChanged);
  }

  // The search button hides offline; the island field itself only filters
  // this page, so there is nothing to close.
  void _onOfflineChanged() => setState(() {});

  /// How wide the island is while the field grows or shrinks: from the
  /// bar it replaces to the field's own width. A page search the search
  /// button opens (it autofocuses) grows with its route instead, from
  /// about the compact island's width; one opened with its query already
  /// typed, Enter in a page filter, replaces an island that was already
  /// wide, so it is born wide and this stays at [fieldWidth].
  double _growingWidth(double fieldWidth, Animation<double>? route) {
    final start = route != null
        ? _islandCompactWidth
        : (_barWidth ?? _islandCompactWidth);
    var t = _fieldCurve.value;
    if (route != null) {
      t *= Motion.curve.transform(route.value.clamp(0.0, 1.0));
    }
    return start + (fieldWidth - start) * t.clamp(0.0, 1.0);
  }

  @override
  Widget build(BuildContext context) {
    final showSearch =
        widget.onFilter != null || (widget.globalSearch && !offlineMode.value);
    final fieldWidth = widget.maxWidth < _searchWidth
        ? widget.maxWidth
        : _searchWidth;
    final routeAnimation = widget.pageSearch?.autofocus == true
        ? ModalRoute.of(context)?.animation
        : null;
    // The field, from the tap that opens it to the end of its shrinking;
    // the bar only at rest. One part at a time, so nothing blank rides
    // along and the field's own layout never changes while it grows.
    final showField =
        widget.pageSearch != null || _searching || _field.isAnimating;
    final Widget content;
    if (!showField) {
      content = NotificationListener<SizeChangedLayoutNotification>(
        onNotification: (_) {
          final box = _barKey.currentContext?.findRenderObject();
          if (box is RenderBox && box.hasSize) _barWidth = box.size.width;
          return true;
        },
        child: SizeChangedLayoutNotifier(
          child: ConstrainedBox(
            key: _barKey,
            constraints: BoxConstraints(maxWidth: widget.maxWidth),
            child: _buildBar(context, showSearch),
          ),
        ),
      );
    } else {
      content = AnimatedBuilder(
        animation: routeAnimation == null
            ? _fieldCurve
            : Listenable.merge([_fieldCurve, routeAnimation]),
        // Not clipped here: the island's own shape cuts what passes its
        // edge. Back stays put at the start; the search button at the
        // field's end is translated onto the growing edge (see
        // _buildSearchField), so it travels with the animation instead
        // of being revealed by it.
        builder: (context, child) => Align(
          alignment: AlignmentDirectional.centerStart,
          widthFactor: fieldWidth == 0
              ? 1
              : _growingWidth(fieldWidth, routeAnimation) / fieldWidth,
          child: child,
        ),
        child: SizedBox(
          width: fieldWidth,
          child: IgnorePointer(
            // Shrinking back into the bar: no taps on the way out.
            ignoring: _field.status == AnimationStatus.reverse,
            child: _buildSearchField(context, fieldWidth, routeAnimation),
          ),
        ),
      );
    }

    // Its own layer: with blur on, resizing would repaint the page each frame.
    return PopScope(
      // Back closes an open search before it leaves the page (a page search
      // never closes).
      canPop: !_searching,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _searching) _closeSearch();
      },
      child: RepaintBoundary(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: widget.maxWidth),
          child: FloatingSurface(
            strongerTranslucentTint: true,
            borderRadius: const BorderRadius.all(
              Radius.circular(_islandHeight / 2),
            ),
            child: SizedBox(height: _islandHeight, child: content),
          ),
        ),
      ),
    );
  }

  /// Only pages pushed over another one in their own navigator: a tab's
  /// first page has nowhere to go back to.
  bool _canPop(BuildContext context) =>
      !(ModalRoute.of(context)?.isFirst ?? true);

  Widget _backButton(BuildContext context) => IconButton(
    icon: const Icon(FluentIcons.arrow_left_24_regular),
    tooltip: MaterialLocalizations.of(context).backButtonTooltip,
    onPressed: widget.onBack ?? () => Navigator.of(context).maybePop(),
  );

  Widget _buildBar(BuildContext context, bool showSearch) {
    final colorScheme = Theme.of(context).colorScheme;
    final canPop = _canPop(context);

    final titleText = Padding(
      padding: EdgeInsetsDirectional.only(start: canPop ? 2 : 14, end: 10),
      child: Text(
        widget.title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        // The logo font sits low in its line box; even leading centres it.
        style: TextStyle(
          fontSize: 18,
          height: 1,
          leadingDistribution: TextLeadingDistribution.even,
          fontFamily: 'paytoneOne',
          color: colorScheme.primary,
        ),
      ),
    );
    return ValueListenableBuilder<bool>(
      valueListenable: widget.titleShown,
      builder: (context, titleShown, _) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (canPop) _backButton(context),
          if (widget.title.isNotEmpty)
            Flexible(
              // Empty while hidden, so the island stays compact.
              child: AnimatedSize(
                duration: Motion.medium,
                curve: Motion.curve,
                alignment: AlignmentDirectional.centerStart,
                child: titleShown
                    ? TweenAnimationBuilder<double>(
                        tween: Tween(begin: 0, end: 1),
                        duration: Motion.medium,
                        builder: (context, opacity, child) =>
                            Opacity(opacity: opacity, child: child),
                        child: titleText,
                      )
                    : const SizedBox.shrink(),
              ),
            ),
          ...widget.actions,
          if (showSearch)
            IconButton(
              icon: const Icon(FluentIcons.search_24_regular),
              tooltip: context.l10n!.search,
              onPressed: _openSearch,
            ),
          const SizedBox(width: 2),
        ],
      ),
    );
  }

  /// The one search field, the same in a page filter and on the search
  /// page: Back at the start (it cancels the filter, or leaves the page),
  /// the text, then clear and the search button at the end. The end
  /// buttons ride the island's edge while it grows or shrinks.
  Widget _buildSearchField(
    BuildContext context,
    double fieldWidth,
    Animation<double>? routeAnimation,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    final page = widget.pageSearch;
    // A filter is cancelled by its back arrow, like the search page is
    // left by its own; a tab's search page has nowhere to go back to.
    final showBack =
        (page != null && _canPop(context)) ||
        (page == null && widget.onFilter != null);
    final searchButton = IconButton(
      icon: const Icon(FluentIcons.search_24_regular),
      tooltip: context.l10n!.search,
      onPressed: () => _submit(_controller.text),
    );
    final endButtons = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ValueListenableBuilder<TextEditingValue>(
          valueListenable: _controller,
          builder: (context, value, _) => value.text.isEmpty
              ? const SizedBox.shrink()
              : IconButton(
                  icon: const Icon(FluentIcons.dismiss_24_regular),
                  tooltip: context.l10n!.clear,
                  onPressed: _clearText,
                ),
        ),
        if (page?.loading case final notifier?)
          ValueListenableBuilder<bool>(
            valueListenable: notifier,
            builder: (context, loading, _) => loading
                ? const SizedBox(
                    width: 48,
                    child: Center(child: Spinner(size: 20, strokeWidth: 2)),
                  )
                : searchButton,
          )
        else
          searchButton,
        const SizedBox(width: 2),
      ],
    );
    final backButton = page != null
        ? _backButton(context)
        : IconButton(
            icon: const Icon(FluentIcons.arrow_left_24_regular),
            tooltip: MaterialLocalizations.of(context).backButtonTooltip,
            onPressed: _closeSearch,
          );
    return Row(
      children: [
        if (showBack) backButton,
        SizedBox(width: showBack ? 2 : 14),
        Expanded(
          child: Focus(
            onKeyEvent: _onKey,
            canRequestFocus: false,
            skipTraversal: true,
            child: TextField(
              controller: _controller,
              focusNode: _focusNode,
              autofocus: page?.autofocus ?? false,
              textInputAction: TextInputAction.search,
              onChanged: page == null ? widget.onFilter : page.onChanged,
              onSubmitted: _submit,
              style: TextStyle(fontSize: 16, color: colorScheme.onSurface),
              decoration: InputDecoration(
                hintText: context.l10n!.search,
                filled: false,
                border: InputBorder.none,
                isDense: true,
                contentPadding: EdgeInsets.zero,
              ),
            ),
          ),
        ),
        // Paint-only travel: the field keeps its full-width layout, the
        // buttons are shifted onto the island's current edge.
        AnimatedBuilder(
          animation: routeAnimation == null
              ? _fieldCurve
              : Listenable.merge([_fieldCurve, routeAnimation]),
          builder: (context, child) {
            final offset =
                _growingWidth(fieldWidth, routeAnimation) - fieldWidth;
            if (offset == 0) return child!;
            final rtl = Directionality.of(context) == TextDirection.rtl;
            return Transform.translate(
              offset: Offset(rtl ? -offset : offset, 0),
              child: child,
            );
          },
          child: endButtons,
        ),
      ],
    );
  }
}

/// [padding] plus [IslandScaffold.topSpace], for scroll views that do not
/// read the top padding themselves (e.g. [SingleChildScrollView]).
EdgeInsets withIslandInset(BuildContext context, EdgeInsets padding) =>
    padding.copyWith(top: padding.top + IslandScaffold.topSpace(context));

/// Settings and other pages of controls and text keep to this width on wide
/// windows, centred, as desktop players do; music lists use the whole window.
const double readableWidth = 860;

/// [padding] with the island's space on top and whatever room either side
/// centres the content within [readableWidth]. The margins stay part of the
/// scroll view, so it scrolls from anywhere and its scrollbar keeps to the
/// window's edge. Read it with the page's own context, outside the
/// [IslandScaffold], where the window's width less the rail is the page's.
EdgeInsets readableInset(BuildContext context, EdgeInsets padding) {
  final inset = withIslandInset(context, padding);
  final width =
      MediaQuery.sizeOf(context).width - MediaQuery.paddingOf(context).left;
  final side = (width - readableWidth) / 2;
  return side <= 0
      ? inset
      : inset.copyWith(left: inset.left + side, right: inset.right + side);
}

/// The island's space as the first sliver of a [CustomScrollView].
class SliverIslandTopSpace extends StatelessWidget {
  const SliverIslandTopSpace({super.key});

  @override
  Widget build(BuildContext context) => SliverToBoxAdapter(
    child: SizedBox(height: IslandScaffold.topSpace(context)),
  );
}
