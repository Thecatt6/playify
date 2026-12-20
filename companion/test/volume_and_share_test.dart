import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:playify_deck/volume_control.dart';
import 'package:playify_deck/shared_song.dart';

void main() {
  testWidgets('volume stays on one line on narrow screens', (tester) async {
    int? changed;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Center(
      child: SizedBox(width: 200, child: VolumeControl(volume: 100, onChange: (v) => changed = v)),
    ))));
    final label = tester.widget<Text>(find.text('Volume 100%'));
    expect(label.softWrap, isFalse);
    expect(label.maxLines, 1);
    expect(tester.takeException(), isNull);
    await tester.tap(find.byTooltip('Increase volume'));
    expect(changed, 110);
  });

  test('shared text extracts a link or a plain title and rejects file URIs', () {
    expect(sharedSongQuery('Song by artist\nhttps://music.youtube.com/watch?v=abc'), 'https://music.youtube.com/watch?v=abc');
    expect(sharedSongQuery('  Song by Artist  '), 'Song by Artist');
    expect(sharedSongQuery('content://media/1'), isNull);
    expect(sharedSongQuery('https://user:pass@example.com/'), isNull);
    expect(sharedSongQuery(''), isNull);
  });
}
