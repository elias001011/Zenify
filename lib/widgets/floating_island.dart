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
import 'package:flutter/rendering.dart' show RenderAnimatedSize;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/constants/motion.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/screens/search_page.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/utilities/platform_utils.dart';
import 'package:musify/widgets/floating_surface.dart';
import 'package:musify/widgets/overflow_menu_button.dart' show OpenOverflowMenu;
import 'package:musify/widgets/spinner.dart';

const double _islandHeight = 44;
const double _islandMargin = FloatingSurface.edgeMargin;

/// How wide the island is as a search field, room allowing.
const double _fieldWidth = 480;

/// How long the island takes to grow: as long as a page takes to come in,
/// so both settle together. Shrinking takes the way back's pace, as a page
/// leaving does.
const _growDuration = Duration(milliseconds: 170);
const _shrinkDuration = Duration(milliseconds: 140);

/// The island fading in or out, and its title fading into an empty one.
/// A touch slower than [Motion.short]: at 150 ms the fade was over before
/// it could be noticed.
const _fadeDuration = Duration(milliseconds: 220);

/// The one island over the pages of [child], as the dock is one: the page in
/// front fills it, and it changes shape between pages instead of each page
/// bringing its own. An [IslandScaffold] with no host above it (outside the
/// tabs) still shows its own.
class IslandHost extends StatefulWidget {
  const IslandHost({super.key, required this.child});

  final Widget child;

  static _IslandHostState? _of(BuildContext context) =>
      context.getInheritedWidgetOfExactType<_IslandHostScope>()?.host;

  @override
  State<IslandHost> createState() => _IslandHostState();
}

class _IslandHostScope extends InheritedWidget {
  const _IslandHostScope({required this.host, required super.child});

  final _IslandHostState host;

  @override
  bool updateShouldNotify(_IslandHostScope oldWidget) => host != oldWidget.host;
}

class _IslandHostState extends State<IslandHost> {
  /// The page in front in each tab. It stays the one under a menu or a sheet,
  /// which are routes of the tab too.
  final _fronts = <NavigatorState, BuildContext>{};
  BuildContext? _page;
  Widget? _island;
  final _text = _IslandText();

  /// Called by [page] each time it builds, which it also does when it comes
  /// to the front or leaves it: it reads its route and its tab's
  /// [TickerMode] (off in the tabs not shown) here, so nothing else has to
  /// watch the navigation.
  void _show(BuildContext page, Widget? island) {
    final navigator = Navigator.of(page);
    final shown = TickerMode.valuesOf(page).enabled;
    if (ModalRoute.isCurrentOf(page) ?? true) _fronts[navigator] = page;
    if (!shown || _fronts[navigator] != page) return;
    _afterBuild(() {
      _page = page;
      _island = island;
    });
  }

  void _leave(BuildContext page) {
    _fronts.removeWhere((_, front) => front == page);
    if (_page != page) return;
    // Unless the page that takes its place has filled the island by then.
    _afterBuild(() {
      if (_page == page) _page = _island = null;
    });
  }

  void _afterBuild(VoidCallback change) =>
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(change);
      });

  @override
  Widget build(BuildContext context) => _IslandHostScope(
    host: this,
    child: Stack(
      fit: StackFit.passthrough,
      children: [
        widget.child,
        Positioned.fill(
          child: _IslandLayer(
            // Pages all fill the same island; only one with none fades it.
            // The fade carries no key of its own, so each copy gets the
            // switcher's: coming back mid-fade crossfades with the copy
            // on its way out instead of dropping it.
            child: AnimatedSwitcher(
              duration: _fadeDuration,
              transitionBuilder: (child, animation) =>
                  FadeTransition(opacity: animation, child: child),
              // The layer anchors the island at the physical top left,
              // in either direction; the copies keep that edge too, or
              // in RTL a narrower one aligns to the wide copy's right.
              layoutBuilder: (current, previous) => Stack(
                alignment: Alignment.topLeft,
                children: [
                  // A copy on its way out takes no taps.
                  for (final child in previous) IgnorePointer(child: child),
                  ?current,
                ],
              ),
              child: KeyedSubtree(
                key: ValueKey(_island == null ? 'no-island' : 'island'),
                child: _island ?? const SizedBox.shrink(),
              ),
            ),
          ),
        ),
      ],
    ),
  );
}

/// A page of the tabs with an app bar of its own: no island over it.
class IslandHidden extends StatelessWidget {
  const IslandHidden({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    IslandHost._of(context)?._show(context, null);
    return child;
  }
}

/// Where the island floats: below the status bar, beside the desktop rail.
/// Its own layer and layout, so a resizing island never touches the page.
class _IslandLayer extends StatelessWidget {
  const _IslandLayer({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: Padding(
      padding: EdgeInsets.only(
        top: MediaQuery.viewPaddingOf(context).top + _islandMargin,
        left: MediaQuery.paddingOf(context).left + _islandMargin,
        right: _islandMargin,
      ),
      child: Align(alignment: Alignment.topLeft, child: child),
    ),
  );
}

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
          Positioned.fill(
            child: _Island(
              title: widget.title,
              titleShown: _titleShown,
              actions: widget.actions,
              onBack: widget.onBack,
              onFilter: widget.onFilter,
              globalSearch: widget.globalSearch,
              pageSearch: widget.pageSearch,
            ),
          ),
        ],
      ),
    );
  }
}

/// What a page puts in the island, and the state of its filter. It hands the
/// island to the [IslandHost] above, or shows it itself without one.
class _Island extends StatefulWidget {
  const _Island({
    required this.title,
    required this.titleShown,
    required this.actions,
    required this.onBack,
    required this.onFilter,
    required this.globalSearch,
    required this.pageSearch,
  });

  final String title;
  final ValueListenable<bool> titleShown;
  final List<Widget> actions;
  final VoidCallback? onBack;
  final ValueChanged<String>? onFilter;
  final bool globalSearch;
  final IslandPageSearch? pageSearch;

  @override
  State<_Island> createState() => _IslandState();
}

class _IslandState extends State<_Island> {
  final _ownController = TextEditingController();
  final _ownFocusNode = FocusNode();
  bool _searching = false;
  _IslandHostState? _host;
  final _ownText = _IslandText();

  /// Whether the search button opens the search page, which needs a network.
  bool get _usesOnlineSearch =>
      widget.pageSearch == null &&
      widget.onFilter == null &&
      widget.globalSearch;

  @override
  void initState() {
    super.initState();
    if (widget.pageSearch?.autofocus ?? false) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _focusWhenGrown());
    }
  }

  @override
  void didUpdateWidget(_Island oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.pageSearch != null) _searching = false;
  }

  // A page search brings its own, which the page owns.
  TextEditingController get _controller =>
      widget.pageSearch?.controller ?? _ownController;
  FocusNode get _focusNode => widget.pageSearch?.focusNode ?? _ownFocusNode;

  @override
  void dispose() {
    _host?._leave(context);
    _ownController.dispose();
    _ownFocusNode.dispose();
    super.dispose();
  }

  /// On phones the keyboard rises after the island has grown, not on top of
  /// it.
  void _focusWhenGrown() {
    if (!mounted) return;
    final animation = ModalRoute.of(context)?.animation;
    if (!isMobilePlatform || animation == null || animation.isCompleted) {
      _focusNode.requestFocus();
      return;
    }
    // Once: it takes itself off when the transition ends, either way.
    void onEnd(AnimationStatus status) {
      if (status.isAnimating) return;
      animation.removeStatusListener(onEnd);
      if (status.isCompleted && mounted) _focusNode.requestFocus();
    }

    animation.addStatusListener(onEnd);
  }

  void _openSearch() {
    if (OpenOverflowMenu.close()) return;
    // The global search is its own page, history included; the island
    // field is only for filtering this page.
    if (_usesOnlineSearch) {
      openSearch();
      return;
    }
    setState(() => _searching = true);
    _ownFocusNode.requestFocus();
  }

  void _closeSearch() {
    _controller.clear();
    widget.onFilter?.call('');
    setState(() => _searching = false);
    _ownFocusNode.unfocus();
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
  Widget build(BuildContext context) {
    final field = widget.pageSearch != null || _searching;
    final host = _host = IslandHost._of(context);
    final text = host?._text ?? _ownText;
    final island = _IslandSurface(
      text: text,
      contentKey: ValueKey((this, field)),
      back: _buildBack(context),
      content: field ? _buildField(context) : _buildBar(context, text),
      search: _buildSearchButton(context, field),
      searchNeedsNetwork: _usesOnlineSearch,
      width: field ? _fieldWidth : null,
    );
    host?._show(context, island);

    return PopScope(
      // Back closes an open search before it leaves the page (a page search
      // never closes).
      canPop: !_searching,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _searching) _closeSearch();
      },
      child: host == null ? _IslandLayer(child: island) : const SizedBox(),
    );
  }

  /// Only pages pushed over another one in their own navigator: a tab's
  /// first page has nowhere to go back to.
  bool _canPop(BuildContext context) =>
      !(ModalRoute.of(context)?.isFirst ?? true);

  /// A filter is cancelled by its back arrow, as the search page is left by
  /// its own.
  Widget? _buildBack(BuildContext context) {
    if (!_searching && !_canPop(context)) return null;
    return IconButton(
      icon: const Icon(FluentIcons.arrow_left_24_regular),
      tooltip: MaterialLocalizations.of(context).backButtonTooltip,
      onPressed: _searching
          ? _closeSearch
          : widget.onBack ?? () => Navigator.of(context).maybePop(),
    );
  }

  /// Opens the search; in the field, submits what is typed.
  Widget? _buildSearchButton(BuildContext context, bool field) {
    if (!field && widget.onFilter == null && !widget.globalSearch) return null;
    final button = IconButton(
      icon: const Icon(FluentIcons.search_24_regular),
      tooltip: context.l10n!.search,
      onPressed: field ? () => _submit(_controller.text) : _openSearch,
    );
    final loading = widget.pageSearch?.loading;
    if (loading == null) return button;
    return ValueListenableBuilder<bool>(
      valueListenable: loading,
      builder: (context, loading, _) => loading
          ? SizedBox(
              // The button's own width, so its centre does not jump.
              width: _ButtonSpace.width(context),
              child: const Center(child: Spinner(size: 20, strokeWidth: 2)),
            )
          : button,
    );
  }

  Widget _buildBar(BuildContext context, _IslandText text) {
    final colorScheme = Theme.of(context).colorScheme;

    final titleText = Padding(
      padding: EdgeInsetsDirectional.only(
        start: _canPop(context) ? 2 : 14,
        end: 10,
      ),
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
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          // Empty while hidden, so the island stays compact.
          child: _IslandTitle(
            text: text,
            shown: widget.titleShown,
            child: widget.title.isEmpty ? null : titleText,
          ),
        ),
        ...widget.actions,
      ],
    );
  }

  /// The text and its clear button, the same in a page filter and on the
  /// search page.
  Widget _buildField(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final page = widget.pageSearch;
    return Row(
      children: [
        SizedBox(width: _searching || _canPop(context) ? 2 : 14),
        Expanded(
          child: Focus(
            onKeyEvent: _onKey,
            canRequestFocus: false,
            skipTraversal: true,
            child: TextField(
              controller: _controller,
              focusNode: _focusNode,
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
      ],
    );
  }
}

/// The island itself. Whatever changes in it, the page included, it grows or
/// shrinks from the width it has: Back and the search button stay on its
/// edges, and only what is between them fades from one to the next.
class _IslandSurface extends StatefulWidget {
  const _IslandSurface({
    required this.text,
    required this.contentKey,
    required this.back,
    required this.content,
    required this.search,
    required this.searchNeedsNetwork,
    required this.width,
  });

  final _IslandText text;
  final Key contentKey;
  final Widget? back;
  final Widget content;
  final Widget? search;

  /// The search button hides offline.
  final bool searchNeedsNetwork;

  /// Null for as wide as the content.
  final double? width;

  @override
  State<_IslandSurface> createState() => _IslandSurfaceState();
}

class _IslandSurfaceState extends State<_IslandSurface> {
  // A field has text too: its own or its hint. The surface claims it for
  // as long as it is the field, and lets go when it goes away, so an
  // island that empties (a page with none) leaves no text behind.
  @override
  void initState() {
    super.initState();
    if (widget.width != null) widget.text._claim(this);
  }

  @override
  void didUpdateWidget(_IslandSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.text != oldWidget.text) oldWidget.text._release(this);
    if (widget.width != null) {
      widget.text._claim(this);
    } else if (oldWidget.width != null) {
      // The title taking the field's place mounts this frame and must
      // still see the field's text; drop the claim once it has, leaving
      // the title's own. If an empty title took the place, the island
      // is left with no text, as it should be.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.width == null) widget.text._release(this);
      });
    }
  }

  @override
  void dispose() {
    widget.text._release(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final width = widget.width;
    final contentKey = widget.contentKey;
    final back = widget.back;
    final content = widget.content;
    final searchNeedsNetwork = widget.searchNeedsNetwork;
    return FloatingSurface(
      strongerTranslucentTint: true,
      borderRadius: const BorderRadius.all(Radius.circular(_islandHeight / 2)),
      child: SizedBox(
        height: _islandHeight,
        child: ValueListenableBuilder<bool>(
          valueListenable: offlineMode,
          builder: (context, offline, _) {
            final search = searchNeedsNetwork && offline ? null : widget.search;
            return Stack(
              fit: StackFit.passthrough,
              children: [
                // Laid out at its final width at once; the island's own shape
                // cuts what is still past its edge.
                // While it grows, the title shows up to the search button, not
                // under it.
                ClipRect(
                  clipper: _BeforeButton(
                    search == null ? 0 : _ButtonSpace.width(context) + 2,
                    Directionality.of(context),
                  ),
                  child: _IslandSize(
                    curve: Motion.curve,
                    alignment: AlignmentDirectional.centerStart,
                    clipBehavior: Clip.none,
                    child: SizedBox(
                      key: contentKey,
                      width: width,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (back != null) const _ButtonSpace(),
                          Flexible(
                            fit: width == null ? FlexFit.loose : FlexFit.tight,
                            child: content,
                          ),
                          if (search != null) const _ButtonSpace(),
                          const SizedBox(width: 2),
                        ],
                      ),
                    ),
                  ),
                ),
                PositionedDirectional(
                  start: 0,
                  top: 0,
                  bottom: 0,
                  child: _button(back),
                ),
                PositionedDirectional(
                  end: 2,
                  top: 0,
                  bottom: 0,
                  child: _button(search),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  /// One key for every page's button, so that it stays put between them.
  /// Centred at its own size: stretched to the island's height, its touch would
  /// be an oval cut by the island's edges.
  static Widget _button(Widget? button) => button == null
      ? const SizedBox.shrink()
      : Center(key: const ValueKey(true), widthFactor: 1, child: button);
}

/// [AnimatedSize] at the island's two paces: growing at [_growDuration],
/// shrinking at [_shrinkDuration]. The stock widget only ever runs its
/// clock forward, so its reverse duration never applies to a shrink; the
/// direction has to be read from the sizes themselves, in layout, where
/// every cause of a resize passes (a page change, the field closing, the
/// title leaving on scroll) and no listener has to watch for it.
class _IslandSize extends StatefulWidget {
  const _IslandSize({
    required this.curve,
    required this.alignment,
    required this.clipBehavior,
    required this.child,
  });

  final Curve curve;
  final AlignmentGeometry alignment;
  final Clip clipBehavior;
  final Widget child;

  @override
  State<_IslandSize> createState() => _IslandSizeState();
}

class _IslandSizeState extends State<_IslandSize>
    with SingleTickerProviderStateMixin {
  @override
  Widget build(BuildContext context) => _IslandSizeRender(
    vsync: this,
    curve: widget.curve,
    alignment: widget.alignment,
    clipBehavior: widget.clipBehavior,
    child: widget.child,
  );
}

class _IslandSizeRender extends SingleChildRenderObjectWidget {
  const _IslandSizeRender({
    required this.vsync,
    required this.curve,
    required this.alignment,
    required this.clipBehavior,
    required super.child,
  });

  final TickerProvider vsync;
  final Curve curve;
  final AlignmentGeometry alignment;
  final Clip clipBehavior;

  @override
  _RenderIslandSize createRenderObject(BuildContext context) =>
      _RenderIslandSize(
        vsync: vsync,
        curve: curve,
        alignment: alignment,
        textDirection: Directionality.maybeOf(context),
        clipBehavior: clipBehavior,
      );

  @override
  void updateRenderObject(BuildContext context, _RenderIslandSize render) {
    render
      ..curve = curve
      ..alignment = alignment
      ..textDirection = Directionality.maybeOf(context)
      ..clipBehavior = clipBehavior;
  }
}

class _RenderIslandSize extends RenderAnimatedSize {
  _RenderIslandSize({
    required super.vsync,
    required super.curve,
    required super.alignment,
    required super.textDirection,
    required super.clipBehavior,
  }) : super(duration: _growDuration);

  @override
  void performLayout() {
    final child = this.child;
    if (child != null && hasSize && !constraints.isTight) {
      // The size it is heading for, laid out as the animation's own layout
      // is about to: the second layout in super is the cached one. Mid
      // flight the current width is where the island is, so an interrupted
      // resize still takes the pace of the way it now moves. Setting the
      // duration does not touch a clock already running; it is read when
      // the next resize starts, in this same layout.
      child.layout(constraints, parentUsesSize: true);
      final target = constraints.constrain(child.size);
      duration = target.width < size.width ? _shrinkDuration : _growDuration;
    }
    super.performLayout();
  }
}

/// As wide as the [IconButton] over it: they are smaller on desktop.
class _ButtonSpace extends StatelessWidget {
  const _ButtonSpace();

  @override
  Widget build(BuildContext context) => SizedBox(width: width(context));

  static double width(BuildContext context) =>
      Theme.of(context).materialTapTargetSize == MaterialTapTargetSize.padded
      ? kMinInteractiveDimension
      : 40;
}

/// Leaves out the [space] at the end, where the search button is.
class _BeforeButton extends CustomClipper<Rect> {
  const _BeforeButton(this.space, this.direction);

  final double space;
  final TextDirection direction;

  @override
  Rect getClip(Size size) =>
      EdgeInsetsDirectional.only(end: space)
          .resolve(direction)
          .deflateRect(Offset.zero & size);

  @override
  bool shouldReclip(_BeforeButton oldClipper) =>
      space != oldClipper.space || direction != oldClipper.direction;
}

/// Whether the island has text in it now, whichever page put it there.
/// Claimed by the title or the field showing it and released when that
/// goes away, so a copy still fading out can neither clear its
/// successor's claim nor leave one behind in an empty island.
class _IslandText {
  final _owners = <Object>{};

  bool get shown => _owners.isNotEmpty;

  void _claim(Object owner) => _owners.add(owner);

  void _release(Object owner) => _owners.remove(owner);
}

/// The title fades into an island with no text. In place of another text it is
/// there at once, or the island would blink from page to page.
class _IslandTitle extends StatefulWidget {
  const _IslandTitle({
    required this.text,
    required this.shown,
    required this.child,
  });

  final _IslandText text;
  final ValueListenable<bool> shown;

  /// Null for a page with no title.
  final Widget? child;

  @override
  State<_IslandTitle> createState() => _IslandTitleState();
}

class _IslandTitleState extends State<_IslandTitle> {
  /// Where the fade starts; null while there is no title.
  double? _from;

  @override
  void didUpdateWidget(_IslandTitle oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.text != oldWidget.text) oldWidget.text._release(this);
  }

  @override
  void dispose() {
    widget.text._release(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: widget.shown,
    child: widget.child,
    builder: (context, shown, child) {
      if (!shown || child == null) {
        _from = null;
        widget.text._release(this);
        return const SizedBox.shrink();
      }
      // Decided before claiming: another text already there means this
      // one takes its place at once, with no fade to run at all.
      final from = _from ??= widget.text.shown ? 1 : 0;
      widget.text._claim(this);
      if (from == 1) return child;
      return TweenAnimationBuilder<double>(
        tween: Tween(begin: from, end: 1),
        duration: _fadeDuration,
        curve: Motion.curve,
        // Once faded in, the plain title again: no tween left running
        // over a title that only changes its words.
        onEnd: () {
          if (mounted && _from == 0) setState(() => _from = 1);
        },
        builder: (context, opacity, child) =>
            Opacity(opacity: opacity, child: child),
        child: child,
      );
    },
  );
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
