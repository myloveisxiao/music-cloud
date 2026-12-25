import 'package:flutter_test/flutter_test.dart';
import 'package:music/models/track.dart';

void main() {
  test('Track round-trips through maps', () {
    const t = Track(
      id: '1',
      uri: 'content://media/external/audio/media/1',
      title: 'Hello',
      artist: 'Adele',
      album: '25',
      duration: 295000,
      sampleRate: 96000,
      bitDepth: 24,
      codec: 'FLAC',
    );
    final back = Track.fromMap(t.toMap());
    expect(back.title, 'Hello');
    expect(back.duration, 295000);
    expect(back.qualityLabel.contains('Hi-Res'), isTrue);
  });
}
