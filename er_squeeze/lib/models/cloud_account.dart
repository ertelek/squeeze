import '../providers/storage_provider.dart';

class CloudAccount {
  const CloudAccount({
    required this.source,
    required this.email,
    required this.name,
  });

  final StorageSourceId source;
  final String email;
  final String name;

  Map<String, dynamic> toMap() => {
        'source': source.toMap(),
        'email': email,
        'name': name,
      };

  factory CloudAccount.fromMap(Map<String, dynamic> map) => CloudAccount(
        source: StorageSourceId.fromMap(
          Map<String, dynamic>.from(map['source'] as Map),
        ),
        email: map['email'] as String,
        name: map['name'] as String,
      );
}

class CloudSelection {
  CloudSelection({
    required this.account,
    required Iterable<String> fileIds,
    this.outputFolder,
    this.allowMobileData = false,
    this.replaceOriginal = false,
    Map<String, String> selectedVersions = const {},
  }) : selectedVersions = Map.unmodifiable(selectedVersions),
       fileIds = List.unmodifiable(fileIds.where((id) => id.isNotEmpty).toSet());

  final CloudAccount account;
  final List<String> fileIds;
  final StorageFolder? outputFolder;
  final bool allowMobileData;
  final bool replaceOriginal;
  final Map<String, String> selectedVersions;

  Map<String, dynamic> toMap() => {
        'account': account.toMap(),
        'fileIds': fileIds,
        'allowMobileData': allowMobileData,
        'replaceOriginal': replaceOriginal,
        'selectedVersions': selectedVersions,
        if (outputFolder != null)
          'outputFolder': {'id': outputFolder!.id, 'name': outputFolder!.name},
      };

  factory CloudSelection.fromMap(Map<String, dynamic> map) {
    final folder = map['outputFolder'];
    return CloudSelection(
      account: CloudAccount.fromMap(Map<String, dynamic>.from(map['account'] as Map)),
      // Old folder-only selections never become a permission to scan.
      fileIds: (map['fileIds'] as List? ?? []).whereType<String>(),
      allowMobileData: map['allowMobileData'] == true,
      replaceOriginal: map['replaceOriginal'] == true,
      selectedVersions: Map<String, String>.from(map['selectedVersions'] as Map? ?? {}),
      outputFolder: folder is Map
          ? StorageFolder(id: folder['id'] as String, name: folder['name'] as String)
          : null,
    );
  }
}
