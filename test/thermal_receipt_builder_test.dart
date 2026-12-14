import 'package:esc_pos_utils_plus/esc_pos_utils_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gopal_vadapav_pos/services/thermal_receipt_builder.dart';
import 'package:image/image.dart' as img;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('ThermalReceiptBuilder raster band chunking', () {
    test('slices tall image into <=64px GS v 0 bands with ESC 3 0 / ESC 2',
        () async {
      final profile = await CapabilityProfile.load();
      final generator = Generator(PaperSize.mm58, profile);

      // 384x200 image -> 4 bands (64, 64, 64, 8) + 1 footer chunk = 5 chunks
      final image = img.Image(width: 384, height: 200, numChannels: 4);
      img.fill(image, color: img.ColorRgba8(255, 255, 255, 255));

      final chunks =
          ThermalReceiptBuilder.buildRasterChunksFromImage(generator, image);

      expect(chunks.length, equals(5));

      // First chunk begins with ESC @ (reset) and sets ESC 3 0 (0-dot line feed)
      expect(chunks.first.sublist(0, 2), equals([27, 64]));
      expect(_containsSublist(chunks.first, [27, 51, 0]), isTrue);

      // Verify each of the 4 raster band chunks has a valid GS v 0 header with yH == 0
      final expectedHeights = [64, 64, 64, 8];
      for (int i = 0; i < 4; i++) {
        final chunk = chunks[i];
        final gsIdx = _indexOfSublist(chunk, [29, 118, 48]);
        expect(gsIdx, isNonNegative, reason: 'Missing GS v 0 in band $i');
        // GS v 0 m xL xH yL yH
        final xL = chunk[gsIdx + 4];
        final xH = chunk[gsIdx + 5];
        final yL = chunk[gsIdx + 6];
        final yH = chunk[gsIdx + 7];
        expect(xL, equals(48)); // 384 / 8
        expect(xH, equals(0));
        expect(yL, equals(expectedHeights[i]));
        expect(yH, equals(0));
      }

      // Final chunk restores default line spacing (ESC 2) before feed & cut
      expect(chunks.last.sublist(0, 2), equals([27, 50]));
    });
  });
}

int _indexOfSublist(List<int> list, List<int> sublist) {
  for (int i = 0; i <= list.length - sublist.length; i++) {
    bool match = true;
    for (int j = 0; j < sublist.length; j++) {
      if (list[i + j] != sublist[j]) {
        match = false;
        break;
      }
    }
    if (match) return i;
  }
  return -1;
}

bool _containsSublist(List<int> list, List<int> sublist) =>
    _indexOfSublist(list, sublist) >= 0;
