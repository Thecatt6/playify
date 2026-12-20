import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:playify_deck/song_lookup.dart';

void main() {
  testWidgets('debounces lookup and discards stale results', (tester) async {
    final requests = <String, Completer<Map<String, dynamic>>>{};
    final lookup = SongLookup((path) {
      final result = Completer<Map<String, dynamic>>();
      requests[path] = result;
      return result.future;
    });
    addTearDown(lookup.dispose);

    lookup.update('da', '42');
    await tester.pump(const Duration(milliseconds: 100));
    lookup.update('daft', '42');
    await tester.pump(const Duration(milliseconds: 400));
    expect(requests.keys, hasLength(2));
    expect(requests.keys.every((path) => path.endsWith('q=daft')), isTrue);

    lookup.update('queen', '42');
    await tester.pump(const Duration(milliseconds: 400));
    // Both lanes wait for their outstanding request.
    expect(requests.keys, hasLength(2));
    for (final request in requests.values.toList()) {
      request.complete({'suggestions': ['stale'], 'results': [{'title': 'Stale', 'url': 'stale'}]});
    }
    await tester.pump();
    expect(lookup.results, isEmpty);
    expect(lookup.suggestions, isEmpty);
    expect(requests.keys, hasLength(4));

    requests.entries.firstWhere((e) => e.key.contains('/suggest?') && e.key.endsWith('q=queen'))
      .value.complete({'suggestions': ['queen live', 'queen']});
    requests.entries.firstWhere((e) => e.key.contains('/search?') && e.key.endsWith('q=queen'))
      .value.complete({'results': [{'title': 'Queen', 'url': 'song'}]});
    await tester.pump();
    expect(lookup.suggestions, ['queen live']);
    expect(lookup.results.single['title'], 'Queen');
    expect(lookup.loading, isFalse);

    lookup.clear();
    lookup.update('queen', '42');
    expect(lookup.results.single['title'], 'Queen');
    expect(requests.keys, hasLength(4));
    lookup.clear(forgetCache: true);
  });

  testWidgets('URLs and missing voice access do not trigger requests', (tester) async {
    var count = 0;
    final lookup = SongLookup((path) async {
      count++;
      return {};
    });
    addTearDown(lookup.dispose);
    lookup.update('https://example.com/song', '42');
    await tester.pump(const Duration(seconds: 1));
    expect(lookup.visible, isFalse);
    lookup.update('queen', '');
    await tester.pump(const Duration(seconds: 1));
    expect(count, 0);
  });
}
