import "dart:convert";
import "dart:io";

import "package:custom_cursor/custom_cursor.dart";
import "package:flutter/foundation.dart";
import "package:flutter/services.dart";
import "package:flutter_test/flutter_test.dart";

/// A scheme covering the loader's cases: a resolvable sibling with a `\`
/// separator, a sibling in a subfolder, a missing file, and a malformed one.
const String _schemeBody = r"""
[Arrow]
Path=normal.cur

[Wait]
Path=sub\wait.cur

[Help]
Path=ghost.cur

[AppStarting]
Path=bad.cur
""";

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group("CursorScheme.parseBytes", () {
    test("reads a BOM, CRLF lines, sections and Path keys", () {
      final CursorScheme scheme = CursorScheme.parseBytes(_crs(_schemeBody));
      expect(scheme.entries, <CursorSchemeEntry>[
        const CursorSchemeEntry("Arrow", "normal.cur"),
        const CursorSchemeEntry("Wait", r"sub\wait.cur"),
        const CursorSchemeEntry("Help", "ghost.cur"),
        const CursorSchemeEntry("AppStarting", "bad.cur"),
      ]);
    });

    test("accepts LF-only text without a BOM", () {
      final Uint8List bytes = Uint8List.fromList(
        utf8.encode("[Arrow]\nPath=a.cur\n"),
      );
      expect(
        CursorScheme.parseBytes(bytes).entries,
        <CursorSchemeEntry>[const CursorSchemeEntry("Arrow", "a.cur")],
      );
    });

    test("ignores lines before a section and keys other than Path", () {
      const String text = """
not part of any section
[Arrow]
Description=a mouse
Hotspot=0,0
PATH = a.cur
""";
      final CursorScheme scheme = CursorScheme.parseBytes(
        Uint8List.fromList(utf8.encode(text)),
      );
      expect(
        scheme.entries,
        <CursorSchemeEntry>[const CursorSchemeEntry("Arrow", "a.cur")],
      );
    });

    test("trims whitespace around keys and values", () {
      final Uint8List bytes = Uint8List.fromList(
        utf8.encode("[ Arrow ]\n  Path  =   a.cur  \n"),
      );
      expect(
        CursorScheme.parseBytes(bytes).entries,
        <CursorSchemeEntry>[const CursorSchemeEntry("Arrow", "a.cur")],
      );
    });

    test("keeps the last Path per role, first spelling of the role", () {
      const String text =
          "[Arrow]\nPath=first.cur\n [ARROW]\nPath=second.cur\n";
      final CursorScheme scheme = CursorScheme.parseBytes(
        Uint8List.fromList(utf8.encode(text)),
      );
      expect(
        scheme.entries,
        <CursorSchemeEntry>[const CursorSchemeEntry("Arrow", "second.cur")],
      );
    });

    test("skips empty Path values and empty sections", () {
      const String text = "[]\nPath=a.cur\n[Arrow]\nPath=\nPath=b.cur\n";
      final CursorScheme scheme = CursorScheme.parseBytes(
        Uint8List.fromList(utf8.encode(text)),
      );
      expect(
        scheme.entries,
        <CursorSchemeEntry>[const CursorSchemeEntry("Arrow", "b.cur")],
      );
    });

    test("throws when the text names no cursors", () {
      expect(
        () => CursorScheme.parseBytes(Uint8List(0)),
        throwsFormatException,
      );
      expect(
        () => CursorScheme.parseBytes(
          Uint8List.fromList(utf8.encode("readme text\n")),
        ),
        throwsFormatException,
      );
      expect(
        () => CursorScheme.parseBytes(
          Uint8List.fromList(utf8.encode("[Arrow]\nHotspot=1,1\n")),
        ),
        throwsFormatException,
      );
    });

    test("throws when the bytes are not valid UTF-8", () {
      expect(
        () => CursorScheme.parseBytes(
          Uint8List.fromList(<int>[0xFF, 0xFE, 0xFD]),
        ),
        throwsFormatException,
      );
    });
  });

  group("CursorScheme.entryFor", () {
    test("matches a role case-insensitively", () {
      final CursorScheme scheme = CursorScheme.parseBytes(_crs(_schemeBody));
      expect(
        scheme.entryFor("ARROW"),
        const CursorSchemeEntry("Arrow", "normal.cur"),
      );
      expect(
        scheme.entryFor("help"),
        const CursorSchemeEntry("Help", "ghost.cur"),
      );
      expect(scheme.entryFor("Crosshair"), isNull);
    });
  });

  group("loadCursorScheme", () {
    testWidgets("loads what resolves and skips the rest", (tester) async {
      final Map<String, Uint8List?> files = <String, Uint8List?>{
        "normal.cur": _fixture("normal"),
        r"sub\wait.cur": _fixture("move"),
        "bad.cur": Uint8List.fromList(utf8.encode("not a cursor")),
        // "ghost.cur" is missing: the resolver returns null for it.
      };

      final CursorSchemeCursors? loaded = await tester.runAsync(
        () => loadCursorScheme(
          _crs(_schemeBody),
          (String path) async => files[path],
        ),
      );
      final CursorSchemeCursors cursors = loaded!;

      expect(cursors.cursors.keys, <String>["Arrow", "Wait"]);
      expect(cursors.scheme.entries, hasLength(4));
      expect(cursors.cursorFor("arrow"), isNotNull);
      expect(cursors.cursorFor("HELP"), isNull);
      expect(cursors.cursorFor("AppStarting"), isNull);
      expect(() => cursors.cursors.clear(), throwsUnsupportedError);
    });
  });

  group("loadCursorSchemeFromAsset", () {
    testWidgets("resolves siblings beside the scheme", (tester) async {
      final _MemoryBundle bundle = _MemoryBundle(<String, Uint8List>{
        "schemes/test.crs": _crs(_schemeBody),
        "schemes/normal.cur": _fixture("normal"),
        "schemes/sub/wait.cur": _fixture("move"),
        "schemes/bad.cur": Uint8List.fromList(utf8.encode("not a cursor")),
      });

      final CursorSchemeCursors? loaded = await tester.runAsync(
        () => loadCursorSchemeFromAsset("schemes/test.crs", bundle: bundle),
      );
      final CursorSchemeCursors cursors = loaded!;

      expect(cursors.cursors.keys, <String>["Arrow", "Wait"]);
      expect(cursors.cursorFor("WAIT"), isNotNull); // sub\wait.cur resolved
      expect(cursors.cursorFor("Help"), isNull); // ghost.cur is missing
      expect(cursors.cursorFor("AppStarting"), isNull); // malformed skipped
    });

    testWidgets("resolves .. segments and package prefixes", (tester) async {
      const String body =
          "[Arrow]\nPath=../shared.cur\n[Wait]\nPath=normal.cur\n";
      final _MemoryBundle bundle = _MemoryBundle(<String, Uint8List>{
        "packages/demo/nested/test.crs": _crs(body),
        "packages/demo/shared.cur": _fixture("normal"),
        "packages/demo/nested/normal.cur": _fixture("move"),
      });

      final CursorSchemeCursors? loaded = await tester.runAsync(
        () => loadCursorSchemeFromAsset(
          "nested/test.crs",
          bundle: bundle,
          package: "demo",
        ),
      );
      final CursorSchemeCursors cursors = loaded!;

      expect(cursors.cursors.keys, <String>["Arrow", "Wait"]);
    });

    test("fails when the scheme asset is missing", () async {
      final _MemoryBundle bundle = _MemoryBundle(<String, Uint8List>{});
      await expectLater(
        loadCursorSchemeFromAsset("missing.crs", bundle: bundle),
        throwsA(isA<FlutterError>()),
      );
    });
  });
}

/// Builds `.crs` text the way Windows tools write it: a UTF-8 BOM and CRLF
/// lines.
Uint8List _crs(String body) {
  final String text = body.replaceAll("\n", "\r\n");
  return Uint8List.fromList(<int>[0xEF, 0xBB, 0xBF, ...utf8.encode(text)]);
}

/// Reads one of the curated corpus cursors the regression tests use.
Uint8List _fixture(String name) {
  final File file = File("example/assets/cursors/$name.cur");
  return file.existsSync()
      ? file.readAsBytesSync()
      : fail("missing fixture ${file.path}");
}

/// An [AssetBundle] serving [files], failing with a [FlutterError] for keys
/// it does not have, as the root bundle does.
class _MemoryBundle extends AssetBundle {
  _MemoryBundle(this.files);

  final Map<String, Uint8List> files;

  @override
  Future<ByteData> load(String key) async {
    final Uint8List? bytes = files[key];
    if (bytes == null) {
      throw FlutterError("Unable to load asset: $key");
    }
    return ByteData.sublistView(bytes);
  }
}
