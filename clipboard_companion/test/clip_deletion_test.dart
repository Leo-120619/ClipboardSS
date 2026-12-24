import 'dart:convert';

import 'package:clipboard_companion/core/app_state.dart';
import 'package:clipboard_companion/core/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test(
    'deleteClip removes one clip and persists the remaining clips',
    () async {
      final clips = [
        _clip('clip-1', 'First', DateTime.now()),
        _clip('clip-2', 'Second', DateTime.now()),
      ];
      SharedPreferences.setMockInitialValues({
        'saved_clips': jsonEncode(clips.map((clip) => clip.toJson()).toList()),
      });
      final prefs = await SharedPreferences.getInstance();
      final state = AppState();
      await state.init(prefs);

      await state.deleteClip('clip-1');

      expect(state.clips.map((clip) => clip.id), ['clip-2']);
      final saved =
          jsonDecode(prefs.getString('saved_clips')!) as List<dynamic>;
      expect(saved.map((clip) => (clip as Map<String, dynamic>)['id']), [
        'clip-2',
      ]);
    },
  );

  test('clearClips removes all clips and persists an empty list', () async {
    final clips = [
      _clip('clip-1', 'First', DateTime.now()),
      _clip('clip-2', 'Second', DateTime.now()),
    ];
    SharedPreferences.setMockInitialValues({
      'saved_clips': jsonEncode(clips.map((clip) => clip.toJson()).toList()),
    });
    final prefs = await SharedPreferences.getInstance();
    final state = AppState();
    await state.init(prefs);

    await state.clearClips();

    expect(state.clips, isEmpty);
    expect(jsonDecode(prefs.getString('saved_clips')!), isEmpty);
  });

  test('one saved clip that cannot be read does not lose the others', () async {
    final saved = [
      _clip('clip-1', 'First', DateTime.now()).toJson(),
      {'id': 'damaged'},
      'not a clip',
      _clip('clip-2', 'Second', DateTime.now()).toJson(),
    ];
    SharedPreferences.setMockInitialValues({'saved_clips': jsonEncode(saved)});
    final state = AppState();
    await state.init(await SharedPreferences.getInstance());

    expect(state.clips.map((clip) => clip.id), ['clip-1', 'clip-2']);
  });

  test('the oldest clips make room once there are too many', () async {
    SharedPreferences.setMockInitialValues({});
    final state = AppState();
    await state.init(await SharedPreferences.getInstance());

    for (var i = 0; i <= AppState.maxClips; i++) {
      state.recordOutgoingClip(_clip('clip-$i', 'Text $i', DateTime.now()));
    }

    expect(state.clips, hasLength(AppState.maxClips));
    expect(state.clips.first.id, 'clip-${AppState.maxClips}');
    expect(state.clips.last.id, 'clip-1');
  });

  test('the oldest clips make room once they take up too much', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final state = AppState();
    await state.init(prefs);
    final half = 'a' * (AppState.maxClipCharacters ~/ 2);

    state.recordOutgoingClip(_clip('small', 'Small', DateTime.now()));
    state.recordOutgoingClip(_clip('half', half, DateTime.now()));
    expect(state.clips.map((clip) => clip.id), ['half', 'small']);
    state.recordOutgoingClip(_clip('other half', half, DateTime.now()));
    expect(state.clips.map((clip) => clip.id), ['other half', 'half']);

    // The newest stays, however large it is.
    state.recordOutgoingClip(_clip('huge', half * 3, DateTime.now()));
    expect(state.clips.map((clip) => clip.id), ['huge']);
    // It is too large to be saved, though.
    expect(jsonDecode(prefs.getString('saved_clips')!), isEmpty);
  });
}

ClipPayload _clip(String id, String text, DateTime createdAt) {
  return ClipPayload(
    id: id,
    type: ClipType.text,
    createdAt: createdAt,
    text: text,
    contentHash: '$id-hash',
    sourceDeviceName: 'Mac',
  );
}
