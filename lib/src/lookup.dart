import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as path;

import 'package:xdg_icons/src/data.dart';

/// Looks up icons according to the
/// [freedesktop.org icon theme specification](https://specifications.freedesktop.org/icon-theme-spec/icon-theme-spec-latest.html).
abstract final class XdgIconsLookup {
  /// The theme that is always used as the final fallback.
  static const defaultTheme = 'hicolor';

  /// Extensions searched for, in the order required by the specification.
  static const _extensions = <String>['png', 'svg', 'xpm'];

  /// The icon base directories, in lookup order.
  static final List<String> _baseDirectories = _defaultBaseDirectories();

  /// Looks up the icon [name] for the given [size] and [scale].
  ///
  /// The icon is searched for in [theme] and its parents first, then in the
  /// "hicolor" theme, and finally as an unthemed icon in the icon base
  /// directories.
  static Future<XdgIconData?> lookup({
    required String name,
    required int size,
    String? theme,
    int? scale,
  }) async {
    if (!Platform.isLinux) throw Exception("lookup only works in linux platforms");

    theme ??= defaultTheme;
    final iconScale = scale ?? 1;
    final cache = _IconThemeCache.instance;
    final resolver = _ThemeResolver(cache, _baseDirectories, size, iconScale);

    // Keep the visited set across both searches so a theme that already
    // inherited hicolor is not scanned twice.
    final visited = <String>{};
    var icon = await resolver.findIcon(name, theme, visited);
    if (icon == null && theme != defaultTheme) {
      icon = await resolver.findIcon(name, defaultTheme, visited);
    }
    return icon ?? resolver.lookupFallbackIcon(name);
  }

  /// The icon base directories, in lookup order.
  ///
  /// These are `$HOME/.icons`, the directories in `$XDG_DATA_DIRS` followed by
  /// `/icons`, and `/usr/share/pixmaps`. The user data directory is included
  /// as well, since this is where user-installed themes usually live.
  static List<String> _defaultBaseDirectories() {
    final environment = Platform.environment;
    final directories = <String>[];

    final home = environment['HOME'];
    if (home != null && home.isNotEmpty) {
      directories.add(path.join(home, '.icons'));
      final dataHome = environment['XDG_DATA_HOME'];
      directories.add(
        path.join(
          dataHome == null || dataHome.isEmpty
              ? path.join(home, '.local', 'share')
              : dataHome,
          'icons',
        ),
      );
    }

    final dataDirectories = environment['XDG_DATA_DIRS'];
    final dataDirectoryList = dataDirectories == null || dataDirectories.isEmpty
        ? const <String>['/usr/local/share', '/usr/share']
        : dataDirectories.split(':');

    for (final directory in dataDirectoryList) {
      if (directory.isNotEmpty) {
        directories.add(path.join(directory, 'icons'));
      }
    }

    directories.add('/usr/share/pixmaps');

    // Remove duplicates while preserving lookup order.
    final seen = <String>{};
    return <String>[
      for (final directory in directories)
        if (seen.add(path.normalize(directory))) path.normalize(directory),
    ];
  }
}

/// Resolves icon names in a particular icon base directory list.
class _ThemeResolver {
  _ThemeResolver(this.cache, this.baseDirectories, this.size, this.scale);

  final _IconThemeCache cache;
  final List<String> baseDirectories;
  final int size;
  final int scale;

  Future<XdgIconData?> findIcon(
    String name,
    String themeName,
    Set<String> visited,
  ) async {
    if (!visited.add(themeName)) {
      return null;
    }

    final theme = await cache.load(themeName, baseDirectories);
    if (theme == null) {
      return null;
    }

    // Populate the directory cache in the background. This does not affect
    // the first lookup, but makes subsequent lookups filesystem-free.
    cache.warmTheme(theme, baseDirectories);

    final icon = await _lookupIcon(name, theme);
    if (icon != null) {
      return icon;
    }

    for (final parent in theme.parents) {
      final inherited = await findIcon(name, parent, visited);
      if (inherited != null) {
        return inherited;
      }
    }
    return null;
  }

  Future<XdgIconData?> _lookupIcon(String name, _IconTheme theme) async {
    final exact = _lookupExact(name, theme);
    if (exact != null) {
      return exact;
    }

    // There was no exact match. The closest-size search visits every
    // directory, so make sure the directory contents are indexed first.
    await cache.ensureIndexed(theme);
    return _lookupClosest(name, theme);
  }

  XdgIconData? _lookupExact(String name, _IconTheme theme) {
    for (
      var directoryIndex = 0;
      directoryIndex < theme.directories.length;
      directoryIndex++
    ) {
      final directory = theme.directories[directoryIndex];
      if (!_matchesSize(directory)) {
        continue;
      }

      for (
        var rootIndex = 0;
        rootIndex < theme.baseDirectories.length;
        rootIndex++
      ) {
        for (final extension in XdgIconsLookup._extensions) {
          final fileName = '$name.$extension';
          if (_contains(theme, rootIndex, directoryIndex, fileName)) {
            return _iconData(
              path.join(
                theme.directoryPaths[rootIndex][directoryIndex],
                fileName,
              ),
              directory,
              name,
            );
          }
        }
      }
    }
    return null;
  }

  XdgIconData? _lookupClosest(String name, _IconTheme theme) {
    var minimalDistance = 1 << 62;
    _ThemeDirectory? closestDirectory;
    String? closestFile;

    for (
      var directoryIndex = 0;
      directoryIndex < theme.directories.length;
      directoryIndex++
    ) {
      final directory = theme.directories[directoryIndex];
      final distance = _sizeDistance(directory);
      if (distance >= minimalDistance) {
        continue;
      }

      for (
        var rootIndex = 0;
        rootIndex < theme.baseDirectories.length;
        rootIndex++
      ) {
        for (final extension in XdgIconsLookup._extensions) {
          final fileName = '$name.$extension';
          if (distance < minimalDistance &&
              _contains(theme, rootIndex, directoryIndex, fileName)) {
            closestDirectory = directory;
            closestFile = path.join(
              theme.directoryPaths[rootIndex][directoryIndex],
              fileName,
            );
            minimalDistance = distance;
          }
        }
      }
    }

    if (closestFile != null && closestDirectory != null) {
      return _iconData(closestFile, closestDirectory, name);
    }
    return null;
  }

  bool _contains(
    _IconTheme theme,
    int rootIndex,
    int directoryIndex,
    String fileName,
  ) {
    final directory = theme.directoryPaths[rootIndex][directoryIndex];
    final hashes = cache.directoryContents(directory);
    if (hashes == null) {
      return _exists(path.join(directory, fileName));
    }

    // The hash only tells us that something with this name exists. Verify the
    // actual path to protect against the unlikely hash collision.
    return hashes.contains(_fileNameHash(fileName)) &&
        _exists(path.join(directory, fileName));
  }

  XdgIconData? lookupFallbackIcon(String name) {
    for (final baseDirectory in baseDirectories) {
      for (final extension in XdgIconsLookup._extensions) {
        final file = path.join(baseDirectory, '$name.$extension');
        if (_exists(file)) {
          return XdgIconData(
            baseScale: scale,
            baseSize: size,
            fileName: file,
            isSymbolic: _isSymbolic(name),
          );
        }
      }
    }
    return null;
  }

  bool _matchesSize(_ThemeDirectory directory) {
    if (directory.scale != scale) {
      return false;
    }

    switch (directory.type) {
      case _IconDirectoryType.fixed:
        return directory.size == size;
      case _IconDirectoryType.scalable:
        return directory.minSize <= size && size <= directory.maxSize;
      case _IconDirectoryType.threshold:
        return directory.size - directory.threshold <= size &&
            size <= directory.size + directory.threshold;
    }
  }

  int _sizeDistance(_ThemeDirectory directory) {
    final requested = size * scale;

    switch (directory.type) {
      case _IconDirectoryType.fixed:
        return (directory.size * directory.scale - requested).abs();
      case _IconDirectoryType.scalable:
        final minimum = directory.minSize * directory.scale;
        final maximum = directory.maxSize * directory.scale;
        if (requested < minimum) {
          return minimum - requested;
        }
        if (requested > maximum) {
          return requested - maximum;
        }
        return 0;
      case _IconDirectoryType.threshold:
        final minimum =
            (directory.size - directory.threshold) * directory.scale;
        final maximum =
            (directory.size + directory.threshold) * directory.scale;
        if (requested < minimum) {
          return minimum - requested;
        }
        if (requested > maximum) {
          return requested - maximum;
        }
        return 0;
    }
  }

  XdgIconData _iconData(
    String fileName,
    _ThemeDirectory directory,
    String name,
  ) {
    return XdgIconData(
      baseScale: directory.scale,
      baseSize: directory.size,
      fileName: fileName,
      isSymbolic: _isSymbolic(name),
    );
  }

  static bool _exists(String file) {
    try {
      return File(file).existsSync();
    } on FileSystemException {
      return false;
    }
  }

  static bool _isSymbolic(String name) {
    return path.basenameWithoutExtension(name).endsWith('-symbolic');
  }
}

/// Caches theme metadata and directory contents in the UI isolate.
///
/// Directory contents are built by short-lived worker isolates, then kept in
/// memory. Lookups after a directory has been indexed perform no directory
/// scans; misses are rejected from memory and hits cost one existence check.
class _IconThemeCache {
  _IconThemeCache._();

  static final _IconThemeCache instance = _IconThemeCache._();

  final Map<String, _IconTheme?> _themes = <String, _IconTheme?>{};
  final Map<String, Map<String, DateTime?>> _rootTimes =
      <String, Map<String, DateTime?>>{};
  final Map<String, Future<_IconTheme?>> _loadingThemes =
      <String, Future<_IconTheme?>>{};
  final Map<String, Set<int>> _directoryContents = <String, Set<int>>{};
  final Map<String, Future<void>> _indexing = <String, Future<void>>{};
  final Map<String, DateTime?> _baseTimes = <String, DateTime?>{};
  final Set<String> _warmed = <String>{};

  List<String> _baseDirectories = const <String>[];
  DateTime _lastValidation = DateTime.fromMillisecondsSinceEpoch(0);
  int _generation = 0;

  Future<_IconTheme?> load(String name, List<String> baseDirectories) async {
    _validate(baseDirectories);

    final key = _cacheKey(baseDirectories, name);
    if (_themes.containsKey(key)) {
      return _themes[key];
    }

    final loadingKey = '$_generation|$key';
    final pending = _loadingThemes[loadingKey];
    if (pending != null) {
      return pending;
    }

    final generation = _generation;
    final future = _loadTheme(key, name, baseDirectories)
        .then((theme) {
          if (generation == _generation) {
            _themes[key] = theme;
            _rootTimes[key] = <String, DateTime?>{
              if (theme != null)
                for (final root in theme.baseDirectories) root: _modified(root),
            };
          }
          return theme;
        })
        .whenComplete(() {
          _loadingThemes.remove(loadingKey);
        });
    _loadingThemes[loadingKey] = future;
    return future;
  }

  Set<int>? directoryContents(String directory) {
    return _directoryContents[directory];
  }

  /// Starts indexing [theme] and its inheritance tree in the background.
  void warmTheme(_IconTheme theme, List<String> baseDirectories) {
    final generation = _generation;
    final warmKey = '$generation|${theme.cacheKey}';
    if (!_warmed.add(warmKey)) {
      return;
    }

    indexInBackground(theme);

    // Defer the inheritance tree so loading it does not add work to the
    // current lookup.
    unawaited(
      Future<void>(() async {
        final visited = <String>{theme.cacheKey};
        Future<void> warmParents(_IconTheme current) async {
          for (final parent in current.parents) {
            if (generation != _generation || !visited.add(parent)) {
              continue;
            }
            final parentTheme = await load(parent, baseDirectories);
            if (parentTheme == null ||
                generation != _generation ||
                !_warmed.add('$generation|${parentTheme.cacheKey}')) {
              continue;
            }
            indexInBackground(parentTheme);
            await warmParents(parentTheme);
          }
        }

        try {
          await warmParents(theme);
        } on Object {
          // Warming is best effort; lookups can use direct file checks.
        }
      }),
    );
  }

  void indexInBackground(_IconTheme theme) {
    unawaited(ensureIndexed(theme).catchError((Object _) {}));
  }

  Future<void> ensureIndexed(_IconTheme theme) {
    final missing = <String>[];
    for (final root in theme.directoryPaths) {
      for (final directory in root) {
        if (!_directoryContents.containsKey(directory)) {
          missing.add(directory);
        }
      }
    }
    if (missing.isEmpty) {
      return Future<void>.value();
    }

    final key = '$_generation|${theme.cacheKey}';
    final pending = _indexing[key];
    if (pending != null) {
      return pending;
    }

    final generation = _generation;
    final completer = Completer<void>();
    final port = ReceivePort();
    late final StreamSubscription<dynamic> subscription;
    subscription = port.listen((dynamic message) {
      if (message is List && message.length == 2 && message[0] == 'batch') {
        if (generation == _generation) {
          final batch = (message[1] as Map).cast<String, Set<int>>();
          _directoryContents.addAll(batch);
        }
        return;
      }

      subscription.cancel();
      port.close();
      _indexing.remove(key);
      if (!completer.isCompleted) {
        completer.complete();
      }
    });

    final future = completer.future.whenComplete(() {
      _indexing.remove(key);
    });
    _indexing[key] = future;

    unawaited(
      Isolate.spawn(
        _indexWorkerMain,
        <Object?>[port.sendPort, missing],
        onError: port.sendPort,
        errorsAreFatal: true,
      ).then<void>(
        (_) {},
        onError: (Object _) {
          subscription.cancel();
          port.close();
          _indexing.remove(key);
          if (!completer.isCompleted) {
            completer.complete();
          }
        },
      ),
    );

    return future;
  }

  void _validate(List<String> baseDirectories) {
    final now = DateTime.now();
    if (now.difference(_lastValidation) < const Duration(seconds: 5)) {
      return;
    }
    _lastValidation = now;

    var changed = !_sameDirectories(_baseDirectories, baseDirectories);
    if (changed) {
      _baseDirectories = List<String>.of(baseDirectories);
      _baseTimes.clear();
      _clear();
    }

    for (final baseDirectory in baseDirectories) {
      final modified = _modified(baseDirectory);
      if (_baseTimes[baseDirectory] != modified) {
        changed = true;
      }
      _baseTimes[baseDirectory] = modified;
    }

    if (changed) {
      _clear();
      return;
    }

    final stale = <String>{};
    _rootTimes.forEach((key, rootTimes) {
      for (final entry in rootTimes.entries) {
        if (_modified(entry.key) != entry.value) {
          stale.add(key);
          break;
        }
      }
    });
    for (final key in stale) {
      _themes.remove(key);
      _rootTimes.remove(key);
    }
    if (stale.isNotEmpty) {
      _directoryContents.clear();
      _warmed.clear();
      _generation++;
    }
  }

  void _clear() {
    _themes.clear();
    _rootTimes.clear();
    _directoryContents.clear();
    _warmed.clear();
    _generation++;
  }

  static bool _sameDirectories(List<String> a, List<String> b) {
    if (a.length != b.length) {
      return false;
    }
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) {
        return false;
      }
    }
    return true;
  }

  static String _cacheKey(List<String> baseDirectories, String name) {
    return '${baseDirectories.join('\u0000')}\u0000$name';
  }
}

void _indexWorkerMain(List<Object?> arguments) {
  final responsePort = arguments[0] as SendPort;
  final directories = (arguments[1] as List).cast<String>();

  var batch = <String, Set<int>>{};
  var hashesInBatch = 0;

  void flush() {
    if (batch.isEmpty) {
      return;
    }
    responsePort.send(<Object?>['batch', batch]);
    batch = <String, Set<int>>{};
    hashesInBatch = 0;
  }

  for (final directory in directories) {
    final hashes = <int>{};
    try {
      for (final entity in Directory(directory).listSync(followLinks: false)) {
        if (entity is! File && entity is! Link) {
          continue;
        }
        final fileName = path.basename(entity.path);
        if (!_hasIconExtension(fileName)) {
          continue;
        }
        hashes.add(_fileNameHash(fileName));
      }
    } on FileSystemException {
      // Missing or unreadable directories are simply empty.
    }

    batch[directory] = hashes;
    hashesInBatch += hashes.length;

    if (batch.length >= 8 || hashesInBatch >= 2048) {
      flush();
    }
  }
  flush();
  responsePort.send('done');
}

bool _hasIconExtension(String fileName) {
  final extension = path.extension(fileName).toLowerCase();
  return extension == '.png' || extension == '.svg' || extension == '.xpm';
}

int _fileNameHash(String fileName) {
  var hash = 0xcbf29ce484222325;
  for (var i = 0; i < fileName.length; i++) {
    hash ^= fileName.codeUnitAt(i);
    hash *= 0x100000001b3;
  }
  return hash;
}

const _syncIndexParseLimit = 24 * 1024;

Future<_IconTheme?> _loadTheme(
  String cacheKey,
  String name,
  List<String> baseDirectories,
) async {
  final roots = <String>[];
  for (final baseDirectory in baseDirectories) {
    final root = path.join(baseDirectory, name);
    if (_isDirectory(root)) {
      roots.add(root);
    }
  }

  if (roots.isEmpty) {
    return null;
  }

  Map<String, Map<String, String>>? index;
  for (final root in roots) {
    final indexFile = File(path.join(root, 'index.theme'));
    if (indexFile.existsSync()) {
      try {
        if (indexFile.lengthSync() > _syncIndexParseLimit) {
          final indexFilePath = indexFile.path;
          try {
            index = await Isolate.run(
              () => _parseIni(File(indexFilePath).readAsStringSync()),
            );
          } on Object {
            index = _parseIni(indexFile.readAsStringSync());
          }
        } else {
          index = _parseIni(indexFile.readAsStringSync());
        }
        break;
      } on Object {
        // Ignore unreadable or malformed theme descriptions.
      }
    }
  }

  final directories = _parseDirectories(index);
  return _IconTheme(
    cacheKey: cacheKey,
    baseDirectories: roots,
    parents: _parseParents(index),
    directories: directories,
    directoryPaths: <List<String>>[
      for (final root in roots)
        <String>[
          for (final directory in directories) path.join(root, directory.path),
        ],
    ],
  );
}

class _IconTheme {
  const _IconTheme({
    required this.cacheKey,
    required this.baseDirectories,
    required this.parents,
    required this.directories,
    required this.directoryPaths,
  });

  final String cacheKey;
  final List<String> baseDirectories;
  final List<String> parents;
  final List<_ThemeDirectory> directories;

  /// Full directory paths, grouped by base directory.
  final List<List<String>> directoryPaths;
}

enum _IconDirectoryType { fixed, scalable, threshold }

class _ThemeDirectory {
  const _ThemeDirectory({
    required this.path,
    required this.size,
    required this.scale,
    required this.type,
    required this.minSize,
    required this.maxSize,
    required this.threshold,
  });

  final String path;
  final int size;
  final int scale;
  final _IconDirectoryType type;
  final int minSize;
  final int maxSize;
  final int threshold;
}

List<String> _parseParents(Map<String, Map<String, String>>? index) {
  final inherits = index?['Icon Theme']?['Inherits'];
  return _splitList(inherits);
}

List<_ThemeDirectory> _parseDirectories(
  Map<String, Map<String, String>>? index,
) {
  if (index == null) {
    return const <_ThemeDirectory>[];
  }

  final iconTheme = index['Icon Theme'];
  if (iconTheme == null) {
    return const <_ThemeDirectory>[];
  }

  final names = <String>[
    ..._splitList(iconTheme['Directories']),
    ..._splitList(iconTheme['ScaledDirectories']),
  ];

  final seen = <String>{};
  final directories = <_ThemeDirectory>[];
  for (final name in names) {
    if (!seen.add(name)) {
      continue;
    }

    final section = index[name];
    if (section == null) {
      continue;
    }

    final size = int.tryParse(section['Size'] ?? '');
    if (size == null) {
      continue;
    }

    final scaleValue = int.tryParse(section['Scale'] ?? '') ?? 1;
    final thresholdValue = int.tryParse(section['Threshold'] ?? '') ?? 2;
    final minSize = int.tryParse(section['MinSize'] ?? '') ?? size;
    final maxSize = int.tryParse(section['MaxSize'] ?? '') ?? size;

    directories.add(
      _ThemeDirectory(
        path: name,
        size: size,
        scale: scaleValue > 0 ? scaleValue : 1,
        type: switch (section['Type']?.toLowerCase()) {
          'fixed' => _IconDirectoryType.fixed,
          'scalable' => _IconDirectoryType.scalable,
          _ => _IconDirectoryType.threshold,
        },
        minSize: minSize,
        maxSize: maxSize,
        threshold: thresholdValue < 0 ? 0 : thresholdValue,
      ),
    );
  }
  return directories;
}

List<String> _splitList(String? value) {
  if (value == null) {
    return const <String>[];
  }
  return <String>[
    for (final item in value.split(','))
      if (item.trim().isNotEmpty) item.trim(),
  ];
}

Map<String, Map<String, String>> _parseIni(String contents) {
  if (contents.startsWith('\uFEFF')) {
    contents = contents.substring(1);
  }

  final result = <String, Map<String, String>>{};
  Map<String, String>? section;

  for (var line in contents.split(RegExp(r'\r\n|\n|\r'))) {
    line = line.trim();
    if (line.isEmpty || line.startsWith('#') || line.startsWith(';')) {
      continue;
    }

    if (line.startsWith('[') && line.endsWith(']')) {
      final name = line.substring(1, line.length - 1).trim();
      section = result.putIfAbsent(name, () => <String, String>{});
      continue;
    }

    final separator = line.indexOf('=');
    if (separator <= 0) {
      continue;
    }

    final key = line.substring(0, separator).trim();
    if (key.isEmpty) {
      continue;
    }

    section ??= result.putIfAbsent('', () => <String, String>{});
    section[key] = line.substring(separator + 1).trim();
  }

  return result;
}

bool _isDirectory(String directory) {
  try {
    return Directory(directory).existsSync();
  } on FileSystemException {
    return false;
  }
}

DateTime? _modified(String fileSystemPath) {
  try {
    return Directory(fileSystemPath).statSync().modified;
  } on FileSystemException {
    return null;
  }
}
