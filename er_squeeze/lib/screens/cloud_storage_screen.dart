import 'dart:async';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../models/cloud_account.dart';
import '../models/video_job.dart';
import '../providers/cloud_storage_provider.dart';
import '../providers/google_drive_provider.dart';
import '../providers/storage_provider.dart';
import '../services/compression_manager.dart';
import '../services/google_drive_auth.dart';
import '../services/storage.dart';
import '../services/video_job_repository.dart';

class CloudStorageScreen extends StatefulWidget {
  const CloudStorageScreen({super.key, this.onStarted});
  final VoidCallback? onStarted;

  @override
  State<CloudStorageScreen> createState() => _CloudStorageScreenState();
}

class _CloudStorageScreenState extends State<CloudStorageScreen> {
  final _manager = CompressionManager();
  final _storage = StorageService();
  List<CloudAccount> _accounts = [];
  List<VideoJob> _jobs = [];
  CloudSelection? _selection;
  String? _message;
  bool _busy = false;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  Future<void> _refresh() async {
    try {
      await _manager.syncServiceState();
      final options = await _storage.loadOptions();
      final raw = options['cloudAccounts'] as List? ?? [];
      final accounts = raw.map((e) => CloudAccount.fromMap(
          Map<String, dynamic>.from(e as Map))).toList();
      final selection = options['cloudSelection'];
      final repository = await VideoJobRepository.open();
      final jobs = await repository.load();
      if (!mounted) return;
      setState(() {
        _accounts = accounts;
        _selection = selection is Map
            ? CloudSelection.fromMap(Map<String, dynamic>.from(selection)) : null;
        _message = options['cloudMessage'] as String?;
        _jobs = jobs.where((j) => j.key.source.provider == GoogleDriveProvider.providerId).toList();
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() {
        _loading = false;
        _error = 'Could not load connected storage. Try refreshing.';
      });
    }
  }

  Future<void> _action(Future<void> Function() action) async {
    if (_busy) return;
    setState(() { _busy = true; _error = null; });
    try {
      await _manager.syncServiceState();
      if (_manager.isRunning) {
        throw const CloudTransferException('Pause or finish compression first.');
      }
      await action();
    } on CloudTransferException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } catch (_) {
      if (mounted) setState(() => _error =
          'Could not connect to Google Drive. Check your account and try again.');
    } finally {
      if (mounted) {
        await _refresh();
        if (mounted) setState(() => _busy = false);
      }
    }
  }

  Future<void> _connect({CloudAccount? account}) => _action(() async {
    final provider = await GoogleDriveProvider.connect(account: account, interactive: true);
    try {
      final identity = provider.account;
      final updated = [
        ..._accounts.where((a) => a.source != identity.source),
        identity,
      ];
      if (!mounted) return;
      await _storage.saveOptions(cloudAccounts: updated.map((a) => a.toMap()).toList());
    } finally {
      provider.close();
    }
  });

  Future<void> _disconnect(CloudAccount account) => _action(() async {
    final approved = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Disconnect this account?'),
        content: const Text('Your Drive files stay as they are. Squeeze will remove its access and local processing history for this account.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Disconnect')),
        ],
      ),
    );
    if (approved != true) return;
    await GoogleDriveAuth().revoke(account.email);
    final repository = await VideoJobRepository.open();
    final support = await getApplicationSupportDirectory();
    final staging = p.join(support.path, 'squeeze_encode_tmp');
    for (final job in await repository.load()) {
      final path = job.stagedOutputPath;
      if (job.key.source == account.source && path != null &&
          p.isWithin(staging, p.normalize(path))) {
        final file = File(path);
        if (await file.exists()) await file.delete();
      }
    }
    await repository.removeSource(account.source);
    final active = _selection?.account.source == account.source;
    await _storage.saveOptions(
      cloudAccounts: _accounts.where((a) => a.source != account.source).map((a) => a.toMap()).toList(),
      clearCloudSelection: active,
      manualPause: active ? false : null,
      runRequested: active ? false : null,
      cloudMessage: active ? '' : null,
    );
  });

  Future<void> _browse(CloudAccount account) => _action(() async {
    final provider = await GoogleDriveProvider.connect(account: account, interactive: true);
    StorageFolder? folder;
    try {
      if (!mounted) return;
      folder = await Navigator.of(context).push<StorageFolder>(
        MaterialPageRoute(builder: (_) => _FolderPicker(provider: provider)),
      );
    } finally {
      provider.close();
    }
    if (folder == null || !mounted) return;
    final approved = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Squeeze ${folder!.name}?'),
        content: const Text(
          'Videos you own in this folder and its subfolders will be compressed on your phone. '
          'Smaller verified copies will be saved next to the originals in Drive. '
          'Originals are kept; storage is not reclaimed until you review and remove them. '
          'Downloads and uploads may use mobile data.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Start')),
        ],
      ),
    );
    if (approved != true || !mounted) return;
    await _manager.start(cloud: CloudSelection(account: account, folder: folder));
    if (mounted && _manager.isRunning) {
      Navigator.pop(context);
      widget.onStarted?.call();
    }
  });

  Future<void> _openFile(String id, CloudAccount account) async {
    final uri = Uri.https('drive.google.com', '/open', {'id': id, 'authuser': account.email});
    try {
      if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) {
        throw StateError('Unable to open');
      }
    } catch (_) {
      if (mounted) setState(() => _error = 'Could not open Google Drive.');
    }
  }

  String _size(int bytes) => bytes >= 1000000000
      ? '${(bytes / 1000000000).toStringAsFixed(2)} GB'
      : '${(bytes / 1000000).toStringAsFixed(1)} MB';

  @override
  Widget build(BuildContext context) {
    final locked = _busy || _manager.isRunning;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Cloud storage'),
        actions: [IconButton(onPressed: _busy ? null : _refresh, icon: const Icon(Icons.refresh), tooltip: 'Refresh')],
      ),
      body: _loading ? const Center(child: CircularProgressIndicator()) : ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text('Connect Google Drive to squeeze videos without keeping them on your phone.'),
          const SizedBox(height: 12),
          if (_busy) const LinearProgressIndicator(),
          if (_error != null) Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
          ),
          if (_manager.isRunning)
            const ListTile(leading: Icon(Icons.hourglass_top), title: Text('Compression is running'), subtitle: Text('Pause or finish it before changing accounts.')),
          if (_selection != null && (_message?.isNotEmpty ?? false))
            ListTile(leading: const Icon(Icons.info_outline), title: Text(_message!)),
          for (final account in _accounts) ...[
            Card(
              child: Column(
                children: [
                  ListTile(
                    leading: const Icon(Icons.cloud_outlined),
                    title: Text(account.name),
                    subtitle: Text(account.email),
                    trailing: PopupMenuButton<String>(
                      enabled: !locked,
                      onSelected: (value) {
                        if (value == 'reconnect') {
                          unawaited(_connect(account: account));
                        } else {
                          unawaited(_disconnect(account));
                        }
                      },
                      itemBuilder: (_) => const [
                        PopupMenuItem(value: 'reconnect', child: Text('Reconnect')),
                        PopupMenuItem(value: 'disconnect', child: Text('Disconnect')),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                    child: SizedBox(
                      width: double.infinity,
                      child: FilledButton.tonalIcon(
                        onPressed: locked ? null : () => _browse(account),
                        icon: const Icon(Icons.folder_open),
                        label: const Text('Choose folder'),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            ..._jobs.where((j) => j.key.source == account.source && j.stage == VideoJobStage.completed && j.remoteOutputId != null).map(
              (job) => ListTile(
                title: Text(job.name),
                subtitle: Text('${_size(job.originalBytes)} → ${_size(job.compressedBytes ?? 0)} · Copy saved'),
                onTap: () => _openFile(job.remoteOutputId!, account),
                trailing: PopupMenuButton<String>(
                  onSelected: (value) => _openFile(value == 'copy' ? job.remoteOutputId! : job.key.videoId, account),
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: 'copy', child: Text('Open compressed copy')),
                    PopupMenuItem(value: 'original', child: Text('Open original')),
                  ],
                ),
              ),
            ),
          ],
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: locked ? null : () => _connect(),
            icon: const Icon(Icons.add),
            label: const Text('Connect Google Drive'),
          ),
          const SizedBox(height: 8),
          Text('Squeeze processes videos on this phone. It does not send them to a compression server.',
              style: Theme.of(context).textTheme.bodySmall),
        ],
      ),
    );
  }
}

class _FolderPicker extends StatefulWidget {
  const _FolderPicker({required this.provider});
  final GoogleDriveProvider provider;

  @override
  State<_FolderPicker> createState() => _FolderPickerState();
}

class _FolderPickerState extends State<_FolderPicker> {
  final List<StorageFolder> _path = [GoogleDriveProvider.root];
  List<StorageFolder> _folders = [];
  CloudQuota? _quota;
  bool _loading = true;
  String? _error;
  int _request = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
    unawaited(_loadQuota());
  }

  Future<void> _loadQuota() async {
    try {
      final quota = await widget.provider.quota();
      if (mounted) setState(() => _quota = quota);
    } catch (_) {}
  }

  Future<void> _load() async {
    final request = ++_request;
    setState(() { _loading = true; _error = null; _folders = []; });
    try {
      final folders = await widget.provider.childFolders(_path.last.id);
      if (mounted && request == _request) setState(() => _folders = folders);
    } catch (_) {
      if (mounted && request == _request) setState(() => _error = 'Could not load folders. Try again.');
    } finally {
      if (mounted && request == _request) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Choose Drive folder')),
    body: Column(
      children: [
        ListTile(
          leading: IconButton(
            tooltip: 'Parent folder',
            onPressed: _path.length == 1 ? null : () { _path.removeLast(); unawaited(_load()); },
            icon: const Icon(Icons.arrow_upward),
          ),
          title: Text(_path.map((folder) => folder.name).join(' / ')),
          subtitle: _quota == null ? null : Text(
            '${(_quota!.used / 1000000000).toStringAsFixed(1)} GB used'
            '${_quota!.limit == null ? '' : ' of ${(_quota!.limit! / 1000000000).toStringAsFixed(1)} GB'}',
          ),
        ),
        if (_loading) const LinearProgressIndicator(),
        if (_error != null) ListTile(title: Text(_error!), trailing: IconButton(icon: const Icon(Icons.refresh), onPressed: _load)),
        Expanded(child: ListView.builder(
          itemCount: _folders.length,
          itemBuilder: (_, index) => ListTile(
            leading: const Icon(Icons.folder_outlined),
            title: Text(_folders[index].name),
            trailing: const Icon(Icons.chevron_right),
            onTap: () { _path.add(_folders[index]); unawaited(_load()); },
          ),
        )),
        SafeArea(
          minimum: const EdgeInsets.all(16),
          child: SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: _loading || _error != null ? null : () => Navigator.pop(context, _path.last),
              child: const Text('Squeeze this folder'),
            ),
          ),
        ),
      ],
    ),
  );
}
