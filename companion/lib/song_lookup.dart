import 'dart:async';
import 'package:flutter/foundation.dart';

typedef LookupRequest = Future<Map<String, dynamic>> Function(String path);

/// Two independent debounced request lanes. Each keeps at most one running
/// request and one latest pending request. Old responses never update the UI.
class SongLookup extends ChangeNotifier {
  SongLookup(this.request, {
    this.suggestDelay = const Duration(milliseconds: 180),
    this.searchDelay = const Duration(milliseconds: 380),
  });

  final LookupRequest request;
  final Duration suggestDelay, searchDelay;
  final _suggestLane = _LookupLane(), _searchLane = _LookupLane();
  final Map<String, List<String>> _suggestCache = {};
  final Map<String, List<Map<String, dynamic>>> _resultCache = {};
  List<String> suggestions = [];
  List<Map<String, dynamic>> results = [];
  bool loading = false, failed = false;
  bool _disposed = false;
  int _revision = 0;
  String _text = '', _guild = '';

  bool get visible => _text.length >= 2 && _guild.isNotEmpty && !_isLink(_text);
  static bool _isLink(String value) => RegExp(r'^https?://', caseSensitive: false).hasMatch(value);

  void update(String value, String guild) {
    final text = value.trim();
    if (text == _text && guild == _guild) return;
    final id = ++_revision;
    _suggestLane.cancel();
    _searchLane.cancel();
    _text = text;
    _guild = guild;
    suggestions = [];
    results = [];
    failed = false;
    loading = false;
    if (visible) {
      final key = '$guild:${text.toLowerCase()}';
      suggestions = _suggestCache[key] ?? [];
      results = _resultCache[key] ?? [];
      loading = !_resultCache.containsKey(key);
      if (!_suggestCache.containsKey(key)) {
        _suggestLane.schedule(suggestDelay, () async {
          if (!_current(id)) return;
          try {
            final response = await request(_url('suggest', text, guild));
            if (!_current(id)) return;
            final values = (response['suggestions'] as List? ?? []).whereType<String>()
              .where((s) => s.trim().isNotEmpty && s.toLowerCase() != text.toLowerCase())
              .take(6).toList();
            _cache(_suggestCache, key, values);
            suggestions = values;
            notifyListeners();
          } catch (_) {
            // Search remains usable if suggestions are unavailable.
          }
        });
      }
      if (!_resultCache.containsKey(key)) {
        _searchLane.schedule(searchDelay, () async {
          if (!_current(id)) return;
          try {
            final response = await request(_url('search', text, guild));
            if (!_current(id)) return;
            final values = (response['results'] as List? ?? []).whereType<Map>()
              .map((item) => Map<String, dynamic>.from(item))
              .where((item) => item['url'] is String && (item['url'] as String).isNotEmpty)
              .take(8).toList();
            _cache(_resultCache, key, values);
            results = values;
          } catch (_) {
            if (_current(id)) failed = true;
          } finally {
            if (_current(id)) {
              loading = false;
              notifyListeners();
            }
          }
        });
      }
    }
    notifyListeners();
  }

  static String _url(String endpoint, String query, String guild) =>
      Uri(path: '/api/$endpoint', queryParameters: {'guild_id': guild, 'q': query}).toString();

  static void _cache<T>(Map<String, T> cache, String key, T value) {
    if (cache.length >= 48) cache.remove(cache.keys.first);
    cache[key] = value;
  }

  bool _current(int revision) => !_disposed && revision == _revision;

  void clear({bool forgetCache = false}) {
    if (forgetCache) {
      _suggestCache.clear();
      _resultCache.clear();
    }
    update('', '');
  }

  @override
  void dispose() {
    _disposed = true;
    ++_revision;
    _suggestLane.cancel();
    _searchLane.cancel();
    super.dispose();
  }
}

class _LookupLane {
  Timer? _timer;
  Future<void> Function()? _pending;
  bool _running = false;

  void schedule(Duration delay, Future<void> Function() task) {
    cancel();
    _timer = Timer(delay, () {
      _pending = task;
      unawaited(_drain());
    });
  }

  void cancel() {
    _timer?.cancel();
    _timer = null;
    _pending = null;
  }

  Future<void> _drain() async {
    if (_running) return;
    _running = true;
    try {
      while (_pending != null) {
        final task = _pending!;
        _pending = null;
        await task();
      }
    } finally {
      _running = false;
    }
  }
}
