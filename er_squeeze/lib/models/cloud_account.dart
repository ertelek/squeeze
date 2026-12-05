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
  const CloudSelection({required this.account, required this.folder});

  final CloudAccount account;
  final StorageFolder folder;

  Map<String, dynamic> toMap() => {
        'account': account.toMap(),
        'folder': {'id': folder.id, 'name': folder.name},
      };

  factory CloudSelection.fromMap(Map<String, dynamic> map) => CloudSelection(
        account: CloudAccount.fromMap(Map<String, dynamic>.from(map['account'] as Map)),
        folder: StorageFolder(
          id: (map['folder'] as Map)['id'] as String,
          name: (map['folder'] as Map)['name'] as String,
        ),
      );
}
