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
import '../providers/cloud_provider_registry.dart';
import '../services/cloud_cleanup.dart';
import '../providers/storage_provider.dart';
import '../services/compression_manager.dart';
import '../services/cloud_network_gate.dart';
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
  String _networkPreference = 'ask';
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
        _networkPreference = ['wifi', 'ask', 'any'].contains(options['cloudNetworkPreference'])
            ? options['cloudNetworkPreference'] as String : 'ask';
        _selection = selection is Map
            ? CloudSelection.fromMap(Map<String, dynamic>.from(selection)) : null;
        _message = options['cloudMessage'] as String?;
        _jobs = jobs.where((j) => j.key.source != StorageSourceId.phone).toList();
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
          'Could not connect. Please try again.');
    } finally {
      if (mounted) {
        await _refresh();
        if (mounted) setState(() => _busy = false);
      }
    }
  }

  Future<void> _connect(String providerId, {CloudAccount? account}) => _action(() async {
    final provider = await CloudProviderRegistry.authorize(providerId, account: account, interactive: true);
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
        content: const Text('Your files will stay as they are.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Disconnect')),
        ],
      ),
    );
    if (approved != true) return;
    await CloudProviderRegistry.disconnect(account);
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
    final isDrive = account.source.provider == GoogleDriveProvider.providerId;
    List<String>? ids;
    if (isDrive) {
      ids = await GoogleDriveProvider.pickVideos(account);
      if (ids.isEmpty || !mounted) return;
    }
    final videos = <CloudVideo>[];
    final provider = await CloudProviderRegistry.connect(account);
    final canReplace = provider is RevisionReplacementProvider;
    try {
      if (!isDrive && provider is BrowsableCloudProvider) {
        if (!mounted) return;
        ids = await Navigator.of(context).push<List<String>>(
          MaterialPageRoute(builder: (_) => _CloudVideoPicker(provider: provider)),
        );
      }
      if (ids == null || ids.isEmpty || !mounted) return;
      for (final id in ids) {
        final video = await provider.selectedVideo(id);
        if (video != null && video.revision != null && !_jobs.any((job) =>
            job.key.source == account.source &&
            ((job.key.videoId == video.id && job.key.revision == video.revision &&
              (job.stage == VideoJobStage.completed || job.stage == VideoJobStage.skipped)) ||
             (job.stage == VideoJobStage.completed &&
              job.verifiedOutputFileId == video.id &&
              job.verifiedOutputRevision == video.revision)))) {
          videos.add(video);
        }
      }
    } finally { provider.close(); }
    if (!mounted) return;
    if (videos.isEmpty) throw const CloudTransferException('No supported videos selected.');
    final download = videos.fold<int>(0, (total, video) => total + video.originalBytes);
    final wifi = await CloudNetworkGate.hasWifi();
    if (!mounted) return;
    StorageFolder? destination;
    if (isDrive) {
      final chooseFolder = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Save copies to'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('My Drive')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Choose folder')),
          ],
        ),
      );
      if (chooseFolder == null || !mounted) return;
      if (chooseFolder) {
        destination = await GoogleDriveProvider.pickOutputFolder(account);
        if (destination == null || !mounted) return;
      }
    }
    var replace = canReplace;
    final allowMobile = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(builder: (context, update) => AlertDialog(
        title: Text('Squeeze ' + videos.length.toString() + ' videos?'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Download: ' + _size(download)),
            Text('Upload: less than ' + _size(download)),
            const Text('Retries may use extra data.', style: TextStyle(fontSize: 12)),
            const SizedBox(height: 12),
            if (canReplace)
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: replace,
                onChanged: (value) => update(() => replace = value ?? false),
                title: const Text('Replace originals'),
                subtitle: Text(replace ? 'Smaller videos, same filenames.' : 'Keep both versions.'),
              )
            else const Text('Save smaller copies. Originals stay.'),
            if (!wifi) const Text('Wi-Fi is not available.'),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          if (_networkPreference != 'wifi' && (!wifi || _networkPreference == 'any'))
            TextButton(onPressed: () => Navigator.pop(context, true),
              child: Text(wifi ? 'Use any network' : 'Use mobile data')),
          FilledButton(onPressed: () => Navigator.pop(context, false),
            child: Text(wifi ? 'Start on Wi-Fi' : 'Wait for Wi-Fi')),
        ],
      )),
    );
    if (allowMobile == null || !mounted) return;
    await _manager.start(cloud: CloudSelection(
      account: account, fileIds: videos.map((v) => v.id),
      selectedVersions: {for (final v in videos) v.id: v.revision!},
      outputFolder: destination, allowMobileData: allowMobile, replaceOriginal: replace,
    ));
    if (mounted && _manager.isRunning) {
      Navigator.pop(context);
      widget.onStarted?.call();
    }
  });

  Future<void> _openFile(String id, CloudAccount account) => _action(() async {
    Uri? uri;
    if (account.source.provider == GoogleDriveProvider.providerId) {
      uri = Uri.https('drive.google.com', '/open', {'id': id, 'authuser': account.email});
    } else {
      final provider = await CloudProviderRegistry.connect(account);
      try {
        if (provider is BrowsableCloudProvider) uri = await provider.reviewUrl(id);
      } finally { provider.close(); }
    }
    if (uri == null || !await launchUrl(uri, mode: LaunchMode.externalApplication)) {
      throw const CloudTransferException('Could not open video.');
    }
  });

  Future<void> _clearOriginal(VideoJob job, CloudAccount account) => _action(() async {
    final approved = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Remove original?'),
        content: const Text('Check that the smaller video plays correctly first. The original will move to your cloud recycle bin.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Remove original')),
        ],
      ),
    );
    if (approved != true) return;
    final provider = await CloudProviderRegistry.connect(account);
    try {
      if (provider is! VersionedCleanupProvider) {
        throw const CloudTransferException('Remove this original in your cloud app.');
      }
      final repository = await VideoJobRepository.open();
      final current = await repository.find(job.key);
      if (current == null) throw const CloudTransferException('Video history missing.');
      await CloudCleanup.moveOriginalToTrash(provider, repository, current);
    } finally { provider.close(); }
  });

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
          const Text('Make more room for your memories.'),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.wifi),
            title: const Text('Cloud data usage'),
            trailing: DropdownButton<String>(
              value: _networkPreference,
              onChanged: locked ? null : (value) {
                if (value != null) unawaited(_action(() =>
                  _storage.saveOptions(cloudNetworkPreference: value)));
              },
              items: const [
                DropdownMenuItem(value: 'wifi', child: Text('Wi-Fi only')),
                DropdownMenuItem(value: 'ask', child: Text('Ask first')),
                DropdownMenuItem(value: 'any', child: Text('Any network')),
              ],
            ),
          ),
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
          if (_jobs.any((j) => j.stage == VideoJobStage.completed && !j.originalRemoved))
            const ListTile(leading: Icon(Icons.info_outline),
              title: Text('Review your copies before removing originals.'),
              subtitle: Text('Cloud trash and old versions may still use space.')),
          for (final account in _accounts) ...[
            Card(
              child: Column(
                children: [
                  ListTile(
                    leading: const Icon(Icons.cloud_outlined),
                    title: Text(CloudProviderRegistry.name(account.source.provider)),
                    subtitle: Text(account.email),
                    trailing: PopupMenuButton<String>(
                      enabled: !locked,
                      onSelected: (value) {
                        if (value == 'reconnect') {
                          unawaited(_connect(account.source.provider, account: account));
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
                        icon: const Icon(Icons.video_library_outlined),
                        label: const Text('Choose videos'),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            ..._jobs.where((j) => j.key.source == account.source && j.stage == VideoJobStage.completed && j.remoteOutputId != null).map(
              (job) => ListTile(
                title: Text(job.name),
                subtitle: Text(_size(job.originalBytes) + ' → ' + _size(job.compressedBytes ?? 0) +
                  (job.remoteOutputId == job.key.videoId ? ' · Replaced' :
                    job.originalRemoved ? ' · Original removed' : ' · Copy saved')),
                onTap: locked ? null : () => _openFile(job.remoteOutputId!, account),
                trailing: PopupMenuButton<String>(
                  enabled: !locked,
                  onSelected: (value) {
                    if (value == 'remove') {
                      unawaited(_clearOriginal(job, account));
                    } else {
                      unawaited(_openFile(value == 'copy' ? job.remoteOutputId! : job.key.videoId, account));
                    }
                  },
                  itemBuilder: (_) => [
                    const PopupMenuItem(value: 'copy', child: Text('Open smaller video')),
                    if (!job.originalRemoved && job.remoteOutputId != job.key.videoId)
                      const PopupMenuItem(value: 'original', child: Text('Open original')),
                    if (!job.originalRemoved && job.verifiedOutputRevision != null &&
                        account.source.provider != GoogleDriveProvider.providerId)
                      const PopupMenuItem(value: 'remove', child: Text('Remove original')),
                  ],
                ),
              ),
            ),
          ],
          const SizedBox(height: 8),
          for (final id in ['google-drive', 'dropbox', 'onedrive'])
            OutlinedButton.icon(
              onPressed: locked || !CloudProviderRegistry.configured(id) ? null : () => _connect(id),
              icon: const Icon(Icons.add),
              label: Text('Connect ' + CloudProviderRegistry.name(id) +
                (CloudProviderRegistry.configured(id) ? '' : ' (not configured)')),
            ),
          const SizedBox(height: 8),
          Text('Videos are squeezed on your phone.',
              style: Theme.of(context).textTheme.bodySmall),
        ],
      ),
    );
  }
}


class _CloudVideoPicker extends StatefulWidget {
  const _CloudVideoPicker({required this.provider});
  final BrowsableCloudProvider provider;
  @override
  State<_CloudVideoPicker> createState() => _CloudVideoPickerState();
}

class _CloudVideoPickerState extends State<_CloudVideoPicker> {
  late final List<StorageFolder> _path = [widget.provider.root];
  final Set<String> _selected = {};
  CloudFolderContents? _contents;
  String? _error;
  int _request = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final request = ++_request;
    setState(() { _contents = null; _error = null; });
    try {
      final contents = await widget.provider.children(_path.last.id);
      if (mounted && request == _request) setState(() => _contents = contents);
    } catch (_) {
      if (mounted && request == _request) setState(() => _error = 'Could not load this folder.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final contents = _contents;
    return Scaffold(
      appBar: AppBar(title: const Text('Choose videos')),
      body: Column(
        children: [
          ListTile(
            leading: IconButton(
              tooltip: 'Parent folder',
              onPressed: _path.length == 1 ? null : () { _path.removeLast(); unawaited(_load()); },
              icon: const Icon(Icons.arrow_upward),
            ),
            title: Text(_path.last.name),
            trailing: contents == null || contents.videos.isEmpty ? null : TextButton(
              onPressed: () => setState(() {
                final ids = contents.videos.map((v) => v.id);
                if (ids.every(_selected.contains)) { _selected.removeAll(ids); }
                else { _selected.addAll(ids); }
              }),
              child: Text(contents.videos.every((v) => _selected.contains(v.id)) ? 'Deselect all' : 'Select all'),
            ),
          ),
          if (_error != null) ListTile(title: Text(_error!),
            trailing: IconButton(onPressed: _load, icon: const Icon(Icons.refresh))),
          if (contents == null && _error == null) const LinearProgressIndicator(),
          if (contents != null)
            Expanded(child: ListView.builder(
              itemCount: contents.folders.length + contents.videos.length,
              itemBuilder: (context, index) {
                if (index < contents.folders.length) {
                  final folder = contents.folders[index];
                  return ListTile(leading: const Icon(Icons.folder_outlined), title: Text(folder.name),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () { _path.add(folder); unawaited(_load()); });
                }
                final video = contents.videos[index - contents.folders.length];
                return CheckboxListTile(
                  title: Text(video.name),
                  subtitle: Text((video.originalBytes / 1000000).toStringAsFixed(1) + ' MB'),
                  value: _selected.contains(video.id),
                  onChanged: (value) => setState(() {
                    if (value == true) { _selected.add(video.id); }
                    else { _selected.remove(video.id); }
                  }),
                );
              },
            ))
          else const Spacer(),
          SafeArea(
            minimum: const EdgeInsets.all(16),
            child: SizedBox(width: double.infinity, child: FilledButton(
              onPressed: _selected.isEmpty || contents == null ? null :
                  () => Navigator.pop(context, _selected.toList()),
              child: Text('Continue (' + _selected.length.toString() + ')'),
            )),
          ),
        ],
      ),
    );
  }
}
