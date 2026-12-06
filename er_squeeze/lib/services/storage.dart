import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:path_provider/path_provider.dart';
import '../models/folder_job.dart';
import '../models/trash_item.dart';

/// Serialized read-modify-write transactions for one owning isolate.
class StorageService {
  static final StorageService _i = StorageService._();
  StorageService._();
  factory StorageService() => _i;

  File? _file;
  Future<void> _tail = Future<void>.value();

  Future<T> _serialize<T>(Future<T> Function() action) {
    final result = _tail.then((_) => action());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }

  Future<File> _ensureFile() async {
    if (_file != null) return _file!;
    final dir = await getApplicationSupportDirectory();
    await dir.create(recursive: true);
    final file = File('${dir.path}/jobs_state.json');
    if (!await file.exists()) {
      await _writeFile(file, {
        'jobs': <String, dynamic>{},
        'options': {
          'suffix': '',
          'keepOriginal': false,
          'selectedFolders': <String>[],
        },
        'trash': <dynamic>[],
      });
    }
    _file = file;
    return file;
  }

  Future<void> _writeFile(File file, Map<String, dynamic> data) async {
    final temporary = File('${file.path}.tmp');
    await temporary.writeAsString(jsonEncode(data), flush: true);
    await temporary.rename(file.path);
  }

  Future<Map<String, dynamic>> _read() async =>
      jsonDecode(await (await _ensureFile()).readAsString())
          as Map<String, dynamic>;

  Future<void> _mutate(void Function(Map<String, dynamic>) change) =>
      _serialize(() async {
        final data = await _read();
        change(data);
        await _writeFile(await _ensureFile(), data);
      });

  Future<Map<String, dynamic>> readAll() => _serialize(_read);

  Future<void> writeAll(Map<String, dynamic> data) =>
      _serialize(() async => _writeFile(await _ensureFile(), data));

  Future<Map<String, FolderJob>> loadJobs() async {
    final data = await readAll();
    final raw = (data['jobs'] ?? {}) as Map<String, dynamic>;
    return {
      for (final entry in raw.entries)
        entry.key: FolderJob.fromMap(Map<String, dynamic>.from(entry.value)),
    };
  }

  Future<void> saveJobs(Map<String, FolderJob> jobs) => _mutate((data) {
        data['jobs'] = {for (final e in jobs.entries) e.key: e.value.toMap()};
      });

  Future<Map<String, dynamic>> loadOptions() async =>
      Map<String, dynamic>.from((await readAll())['options'] ?? {});

  Future<void> saveOptions({
    String? suffix,
    bool? keepOriginal,
    List<String>? selectedFolders,
    bool? manualPause,
    bool? runRequested,
    List<Map<String, dynamic>>? cloudAccounts,
    Map<String, dynamic>? cloudSelection,
    bool clearCloudSelection = false,
    String? cloudMessage,
    String? cloudNetworkPreference,
  }) =>
      _mutate((data) {
        final options = Map<String, dynamic>.from(data['options'] ?? {});
        if (suffix != null) options['suffix'] = suffix;
        if (keepOriginal != null) options['keepOriginal'] = keepOriginal;
        if (selectedFolders != null) options['selectedFolders'] = selectedFolders;
        if (manualPause != null) options['manualPause'] = manualPause;
        if (runRequested != null) options['runRequested'] = runRequested;
        if (cloudAccounts != null) options['cloudAccounts'] = cloudAccounts;
        if (clearCloudSelection) options.remove('cloudSelection');
        if (cloudSelection != null) options['cloudSelection'] = cloudSelection;
        if (cloudMessage != null) options['cloudMessage'] = cloudMessage;
        if (cloudNetworkPreference != null) options['cloudNetworkPreference'] = cloudNetworkPreference;
        data['options'] = options;
      });

  List<TrashItem> _trash(Map<String, dynamic> data) =>
      ((data['trash'] ?? const <dynamic>[]) as List)
          .map((e) => TrashItem.fromMap(Map<String, dynamic>.from(e as Map)))
          .toList();

  void _setTrash(Map<String, dynamic> data, List<TrashItem> items) {
    data['trash'] = items.map((item) => item.toMap()).toList();
  }

  Future<List<TrashItem>> loadTrash() async => _trash(await readAll());

  Future<void> saveTrash(List<TrashItem> items) =>
      _mutate((data) => _setTrash(data, items));

  /// Keep recovery records even when their staged files cannot be read.
  Future<List<TrashItem>> loadTrashValidated({bool persist = true}) async {
    final items = await loadTrash();
    final kept = <TrashItem>[];
    for (final item in items) {
      try {
        if (item.replacementAssetId != null ||
            await File(item.trashedPath).length() == item.compressedBytes &&
                item.compressedBytes > 0) {
          kept.add(item);
        }
      } catch (_) {
        // Do not offer a missing staged file for deletion.
      }
    }
    return kept;
  }

  Future<void> addTrashItem(TrashItem item) => _mutate((data) {
        final items = _trash(data);
        final index = items.indexWhere((e) =>
            item.assetId.isNotEmpty && e.assetId.isNotEmpty
                ? e.assetId == item.assetId
                : e.originalPath == item.originalPath);
        if (index >= 0) {
          items[index] = item;
        } else {
          items.add(item);
        }
        _setTrash(data, items);
      });

  Future<void> updateTrashItem(TrashItem item) => _mutate((data) {
        final items = _trash(data);
        final index = items.indexWhere((e) => e.trashedPath == item.trashedPath);
        if (index < 0) throw StateError('Recovery record missing');
        items[index] = item;
        _setTrash(data, items);
      });

  Future<void> removeTrashItem(TrashItem item) => _mutate((data) {
        final items = _trash(data)
          ..removeWhere((e) => e.trashedPath == item.trashedPath);
        _setTrash(data, items);
      });

  Future<void> clearTrash() => saveTrash([]);

  Future<bool> loadOnboardingSeen() async =>
      ((await loadOptions())['onboardingSeen'] ?? false) as bool;

  Future<void> saveOnboardingSeen(bool seen) => _mutate((data) {
        final options = Map<String, dynamic>.from(data['options'] ?? {});
        options['onboardingSeen'] = seen;
        data['options'] = options;
      });
}
