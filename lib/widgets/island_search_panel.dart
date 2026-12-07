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

import 'dart:async';

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/main.dart';
import 'package:musify/screens/search_page.dart';
import 'package:musify/services/common_services.dart';
import 'package:musify/services/data_manager.dart';
import 'package:musify/widgets/floating_surface.dart';

const _suggestionsDebounce = Duration(milliseconds: 300);
const _maxRecent = 30;
const _maxRecentWhileTyping = 5;

/// Recent searches and suggestions under the island's search field, so the
/// global search needs no page of its own until a search is sent.
class IslandSearchPanel extends StatefulWidget {
  const IslandSearchPanel({
    super.key,
    required this.controller,
    required this.maxHeight,
    required this.onSelected,
  });

  /// The island field's text, which the panel follows.
  final TextEditingController controller;
  final double maxHeight;
  final ValueChanged<String> onSelected;

  @override
  State<IslandSearchPanel> createState() => _IslandSearchPanelState();
}

class _IslandSearchPanelState extends State<IslandSearchPanel> {
  late String _text = widget.controller.text.trim();
  List<String> _suggestions = [];
  Timer? _debounce;
  int _request = 0;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onText);
  }

  @override
  void didUpdateWidget(IslandSearchPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onText);
      widget.controller.addListener(_onText);
      _onText();
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onText);
    _debounce?.cancel();
    super.dispose();
  }

  void _onText() {
    final text = widget.controller.text.trim();
    // The controller also tells of the cursor moving.
    if (text == _text) return;
    _debounce?.cancel();
    final request = ++_request;
    setState(() {
      _text = text;
      _suggestions = [];
    });
    if (text.isEmpty) return;
    _debounce = Timer(_suggestionsDebounce, () async {
      try {
        final found = await getSearchSuggestions(text);
        if (!mounted || request != _request) return;
        setState(() => _suggestions = List<String>.from(found));
      } catch (e, stackTrace) {
        logger.log(
          'Error while fetching search suggestions',
          error: e,
          stackTrace: stackTrace,
        );
      }
    });
  }

  Future<void> _remove(String query) async {
    final updated = List.of(searchHistoryNotifier.value)..remove(query);
    searchHistoryNotifier.value = updated;
    await addOrUpdateData<List>('user', 'searchHistory', updated);
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<List>(
    valueListenable: searchHistoryNotifier,
    builder: (context, history, _) {
      final recent = matchingRecentSearches(
        history,
        _text,
      ).take(_text.isEmpty ? _maxRecent : _maxRecentWhileTyping).toSet();
      final choices = [
        ...recent,
        ..._suggestions.where((query) => !recent.contains(query)),
      ];
      if (choices.isEmpty) return const SizedBox.shrink();
      final colorScheme = Theme.of(context).colorScheme;
      return FloatingSurface(
        strongerTranslucentTint: true,
        borderRadius: const BorderRadius.all(Radius.circular(24)),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: widget.maxHeight),
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.symmetric(vertical: 6),
            children: [
              for (final query in choices)
                InkWell(
                  mouseCursor: WidgetStateMouseCursor.clickable,
                  onTap: () => widget.onSelected(query),
                  child: SizedBox(
                    height: 44,
                    child: Row(
                      children: [
                        const SizedBox(width: 14),
                        Icon(
                          recent.contains(query)
                              ? FluentIcons.history_24_regular
                              : FluentIcons.search_24_regular,
                          size: 20,
                          color: colorScheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            query,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              color: colorScheme.onSurface,
                            ),
                          ),
                        ),
                        if (recent.contains(query))
                          IconButton(
                            icon: const Icon(
                              FluentIcons.dismiss_24_regular,
                              size: 18,
                            ),
                            tooltip: context.l10n!.clear,
                            onPressed: () => unawaited(_remove(query)),
                          )
                        else
                          const SizedBox(width: 14),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      );
    },
  );
}
