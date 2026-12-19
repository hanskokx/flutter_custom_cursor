import "dart:convert";

import "package:flutter/foundation.dart";
import "package:flutter/services.dart";

import "cursor.dart";
import "cursor_asset.dart";
import "cursor_decoder.dart";

/// Loads one of a scheme's cursor files: receives a [CursorSchemeEntry.path]
/// as the scheme spells it and returns the file's bytes, or null when the
/// file is missing.
typedef CursorSchemeFileLoader = Future<Uint8List?> Function(String path);

/// A parsed Windows cursor scheme (`.crs`): the cursor roles it names and the
/// cursor files those roles point to.
///
/// A `.crs` file is a UTF-8 (BOM allowed) INI-style text file: `[Role]`
/// sections, each with a `Path=` key naming a cursor file relative to the
/// scheme. The scheme holds no cursor images itself; load the cursors it
/// names with [loadCursorScheme] or [loadCursorSchemeFromAsset].
final class CursorScheme {
  CursorScheme._(List<CursorSchemeEntry> entries)
    : _entries = List<CursorSchemeEntry>.unmodifiable(entries);

  /// Parses a `.crs` scheme from its file [bytes].
  ///
  /// Roles compare case-insensitively: when a role appears more than once its
  /// last `Path=` wins and the first spelling of the role stays. Keys other
  /// than `Path=` and lines before the first section are ignored.
  ///
  /// Throws a [FormatException] when [bytes] are not valid UTF-8 text or
  /// name no cursors.
  factory CursorScheme.parseBytes(Uint8List bytes) {
    final String text;
    try {
      text = utf8.decode(bytes);
    } on FormatException {
      throw const FormatException("cursor scheme is not valid UTF-8");
    }

    final String body = text.startsWith("\u{FEFF}") ? text.substring(1) : text;

    final List<CursorSchemeEntry> entries = [];
    String? role;

    for (final String raw in body.split(_lineBreaks)) {
      final String line = raw.trim();
      if (line.isEmpty) continue;

      if (line.startsWith("[") && line.endsWith("]")) {
        role = line.substring(1, line.length - 1).trim();
        continue;
      }

      final int equals = line.indexOf("=");
      if (equals < 0 || role == null) continue;

      final String section = role;
      if (section.isEmpty) continue;

      final String key = line.substring(0, equals).trim();
      if (key.toLowerCase() != "path") continue;

      final String path = line.substring(equals + 1).trim();
      if (path.isEmpty) continue;

      final String sectionKey = section.toLowerCase();
      final int at = entries.indexWhere(
        (entry) => entry.role.toLowerCase() == sectionKey,
      );

      if (at < 0) {
        entries.add(CursorSchemeEntry(section, path));
      } else {
        entries[at] = CursorSchemeEntry(entries[at].role, path);
      }
    }

    if (entries.isEmpty) {
      throw const FormatException("cursor scheme names no cursors");
    }

    return CursorScheme._(entries);
  }

  /// The scheme's entries in file order.
  List<CursorSchemeEntry> get entries => _entries;

  /// The entry for [role], matched case-insensitively, or null when the
  /// scheme does not name [role].
  CursorSchemeEntry? entryFor(String role) {
    final String key = role.toLowerCase();
    for (final CursorSchemeEntry entry in _entries) {
      if (entry.role.toLowerCase() == key) return entry;
    }
    return null;
  }

  final List<CursorSchemeEntry> _entries;
}

/// One role-to-file pair of a [CursorScheme]: a cursor role such as `Arrow`
/// and the cursor file the scheme names for it.
final class CursorSchemeEntry {
  /// Creates an entry for [role] pointing at [path].
  const CursorSchemeEntry(this.role, this.path);

  /// The cursor role, spelled as the scheme writes it (e.g. `Arrow`).
  final String role;

  /// The cursor file the role names, relative to the scheme file and written
  /// with `\` or `/` separators (e.g. `mouse0.ani`).
  final String path;

  @override
  bool operator ==(Object other) {
    return other is CursorSchemeEntry &&
        other.role == role &&
        other.path == path;
  }

  @override
  int get hashCode => Object.hash(role, path);

  @override
  String toString() => "CursorSchemeEntry($role, $path)";
}

/// The cursors a cursor scheme names, loaded and ready to show.
///
/// Build one with [loadCursorScheme] or [loadCursorSchemeFromAsset].
final class CursorSchemeCursors {
  /// Creates the cursors for [scheme], keyed by role.
  CursorSchemeCursors({
    required this.scheme,
    required Map<String, CustomMouseCursor> cursors,
  }) : cursors = Map<String, CustomMouseCursor>.unmodifiable(cursors);

  /// The parsed scheme: every role it names, whether or not its cursor
  /// loaded.
  final CursorScheme scheme;

  /// The loaded cursors keyed by role as the scheme spells it. A role whose
  /// cursor file was missing or malformed is absent.
  final Map<String, CustomMouseCursor> cursors;

  /// The loaded cursor for [role], matched case-insensitively, or null when
  /// the scheme does not name [role] or its cursor did not load.
  CustomMouseCursor? cursorFor(String role) {
    final String key = role.toLowerCase();
    for (final MapEntry<String, CustomMouseCursor> entry in cursors.entries) {
      if (entry.key.toLowerCase() == key) return entry.value;
    }
    return null;
  }
}

/// Decodes the `.crs` scheme in [schemeBytes] and loads each cursor it names
/// with [loadFile].
///
/// [loadFile] receives an entry's [CursorSchemeEntry.path] exactly as the
/// scheme spells it and returns the file's bytes, or null when the file is
/// missing. A role whose file is missing or malformed is skipped; the result
/// still lists every entry the scheme names.
///
/// Throws a [FormatException] when [schemeBytes] are not a cursor scheme.
Future<CursorSchemeCursors> loadCursorScheme(
  Uint8List schemeBytes,
  CursorSchemeFileLoader loadFile,
) async {
  final CursorScheme scheme = CursorScheme.parseBytes(schemeBytes);
  final Map<String, CustomMouseCursor> cursors = {};

  for (final CursorSchemeEntry entry in scheme.entries) {
    final Uint8List? bytes = await loadFile(entry.path);
    if (bytes == null) continue;

    final DecodedCursor decoded;
    try {
      decoded = await decodeCursorAsset(bytes);
    } on FormatException {
      // A malformed cursor file skips its role, like a missing one.
      continue;
    }

    cursors[entry.role] = CustomMouseCursor.decoded(decoded);
  }

  return CursorSchemeCursors(scheme: scheme, cursors: cursors);
}

/// Loads the `.crs` scheme at [assetName] and the cursors it names from
/// [bundle] (the root bundle by default).
///
/// Sibling paths resolve relative to the scheme's folder inside the bundle,
/// with `\` and `/` both acting as separators; [package] prefixes the scheme
/// and its siblings as [CustomMouseCursor.fromAsset] does. A role whose file
/// is missing or malformed is skipped.
///
/// Throws when the scheme asset itself is missing, as [AssetBundle.load]
/// does, or a [FormatException] when it is not a cursor scheme.
Future<CursorSchemeCursors> loadCursorSchemeFromAsset(
  String assetName, {
  AssetBundle? bundle,
  String? package,
}) async {
  final AssetBundle assets = bundle ?? rootBundle;

  String bundled(String path) =>
      package == null ? path : "packages/$package/$path";

  Future<Uint8List?> load(String path) async {
    try {
      final ByteData data = await assets.load(bundled(path));
      return data.buffer.asUint8List(
        data.offsetInBytes,
        data.lengthInBytes,
      );
    } on FlutterError {
      // A missing asset skips its role, like a missing file does.
      return null;
    }
  }

  // The scheme itself must load; let a missing one fail like the bundle's
  // own error does.
  final ByteData schemeData = await assets.load(bundled(assetName));

  return loadCursorScheme(
    schemeData.buffer.asUint8List(
      schemeData.offsetInBytes,
      schemeData.lengthInBytes,
    ),
    (String entryPath) => load(_resolveSchemePath(assetName, entryPath)),
  );
}

/// Splits scheme text on any of CRLF, CR, or LF, as `.crs` files vary.
final RegExp _lineBreaks = RegExp("\r\n|\r|\n");

/// Joins a scheme-relative [entryPath] onto the folder of [schemeAssetName],
/// treating `\` and `/` as separators and resolving `.` and `..` segments.
String _resolveSchemePath(String schemeAssetName, String entryPath) {
  final List<String> segments = schemeAssetName.split("/")..removeLast();

  for (final String part in entryPath.replaceAll("\\", "/").split("/")) {
    if (part.isEmpty || part == ".") continue;
    if (part == "..") {
      if (segments.isNotEmpty) segments.removeLast();
    } else {
      segments.add(part);
    }
  }

  return segments.join("/");
}
