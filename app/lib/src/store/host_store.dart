// Secure storage of hosts, application keys and per-host state (docs/architecture.md#state-status-and-logs,
// docs/security.md#rules-for-implementers rule 4). Values are stored as JSON strings in a SecureBackend.
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import '../keys/normalize.dart';
import 'secure_backend.dart';

/// A host the app knows. [key] is the normalized 9-symbol key; [appKeyIndex] is the position of the
/// host's application key in [HostStore.appKeys].
class Host {
  const Host({required this.id, required this.name, required this.key, required this.appKeyIndex});

  final String id;
  final String name;
  final String key;
  final int appKeyIndex;
}

/// The host label of a VPN name: the host's name lowercased, each run of characters other than a to z and
/// 0 to 9 replaced by one dash, with dashes trimmed at the ends (spec/ipc.md, decided point 7).
String vpnLabel(String hostName) =>
    hostName.toLowerCase().replaceAll(RegExp('[^a-z0-9]+'), '-').replaceAll(RegExp(r'^-+|-+$'), '');

/// [name], or the first of "name 2", "name 3", ... that no host in [hosts] has. Names with the same VPN label count as the
/// same name, because VPN names have to differ too. A name with no label becomes "Host".
String unusedHostName(Iterable<Host> hosts, [String name = 'Host']) {
  final taken = {for (final host in hosts) vpnLabel(host.name)};
  final base = vpnLabel(name).isEmpty ? 'Host' : name;
  var unused = base;
  for (var n = 2; taken.contains(vpnLabel(unused)); n++) {
    unused = '$base $n';
  }
  return unused;
}

/// Hosts, application keys and per-host state, kept in a [SecureBackend]. Every read goes to the
/// backend, so a store over the same backend sees the same state.
///
/// Each host record carries its application key (base64), so the distinct application keys are
/// derived from the records: removing the last host that uses a key drops the key too.
class HostStore {
  HostStore(this._backend);

  final SecureBackend _backend;
  Future<void> _lastWrite = Future<void>.value();

  static const _hostsKey = 'hosts';
  static const _relayKeyKey = 'relayKey';
  static String _stateKey(String hostId) => 'host.$hostId';

  /// Every host, in the order it was added.
  Future<List<Host>> hosts() async => _toHosts(await _records());

  /// Adds a host. [key] is normalized as typed input; a second host with the same key is refused
  /// with a StateError that does not name the key.
  Future<Host> addHost({
    required String name,
    required String key,
    required Uint8List appKey,
  }) => _write(() async {
    final normalized = normalizeKey(key);
    final records = await _records();
    if (records.any((record) => record.key == normalized)) {
      throw StateError('this host is already added');
    }
    final added = _Record(_newId(), name, normalized, base64Encode(appKey));
    await _saveRecords([...records, added]);
    return _toHosts([...records, added]).last;
  });

  /// Removes a host and its ports, cert pins, services cache and kinds, LAN addresses, port and discovery port, Share with
  /// my network setting, VPN addresses, identity and PIN.
  Future<void> removeHost(String id) => _write(() async {
    await _saveRecords((await _records()).where((record) => record.id != id).toList());
    await _backend.delete(_stateKey(id));
  });

  Future<void> rename(String id, String name) => _write(() async {
    final records = await _records();
    _find(records, id).name = name;
    await _saveRecords(records);
  });

  /// The distinct application keys held, in the order first added.
  Future<List<Uint8List>> appKeys() async => [
    for (final encoded in _distinctAppKeys(await _records())) base64Decode(encoded),
  ];

  /// The cached service names of a host; empty when none are cached.
  Future<List<String>> servicesCache(String hostId) async => (await _state(hostId)).services;

  Future<void> saveServices(String hostId, List<String> services) =>
      _update(hostId, (state) => state.services = List<String>.of(services));

  /// The service kinds of a host, by service name, in the wire numbering (spec/ipc.md, Encoding).
  /// Kept beside the names cache, and empty when none are saved, as in a state file written before
  /// kinds were stored.
  Future<Map<String, int>> serviceKinds(String hostId) async => (await _state(hostId)).kinds;

  /// Saves the kinds of a host's services. The controller saves them with the names cache, at the
  /// same moments.
  Future<void> saveServiceKinds(String hostId, Map<String, int> kinds) =>
      _update(hostId, (state) => state.kinds = Map<String, int>.of(kinds));

  /// The port hint of each service of a host, by service name (spec/ipc.md, Encoding). Empty when none are
  /// saved, as in a state file written before port hints were stored.
  Future<Map<String, int>> servicePortHints(String hostId) async =>
      (await _state(hostId)).portHints;

  /// Saves the port hints of a host's services. The controller saves them with the names cache.
  Future<void> saveServicePortHints(String hostId, Map<String, int> hints) =>
      _update(hostId, (state) => state.portHints = Map<String, int>.of(hints));

  /// The origins the host owner listed for each service of a host, by service name. Kept only in the
  /// per-host state, and empty when none are saved.
  Future<Map<String, List<String>>> serviceOrigins(String hostId) async =>
      (await _state(hostId)).origins;

  /// Saves the origins of a host's services. The controller saves them with the names cache.
  Future<void> saveServiceOrigins(String hostId, Map<String, List<String>> origins) => _update(
    hostId,
    (state) => state.origins = {
      for (final entry in origins.entries) entry.key: List<String>.of(entry.value),
    },
  );

  /// The local port of each service of a host, by service name.
  Future<Map<String, int>> ports(String hostId) async => (await _state(hostId)).ports;

  Future<void> savePort(String hostId, String service, int port) =>
      _update(hostId, (state) => state.ports[service] = port);

  Future<List<String>> lanAddresses(String hostId) async => (await _state(hostId)).lan;

  Future<void> saveLan(String hostId, List<String> addresses) =>
      _update(hostId, (state) => state.lan = List<String>.of(addresses));

  /// The LAN port the host reported with its addresses (the lan struct of connect), or 0 when none is
  /// saved.
  Future<int> lanPort(String hostId) async => (await _state(hostId)).lanPort;

  Future<void> saveLanPort(String hostId, int port) =>
      _update(hostId, (state) => state.lanPort = port);

  /// The UDP discovery port the host reported with its LAN addresses and port, or 0 when none is saved (a
  /// state file written before it was stored, or a host that did not report one).
  Future<int> lanDiscoveryPort(String hostId) async => (await _state(hostId)).lanDiscoveryPort;

  /// Saves the LAN discovery port of a host, with its LAN addresses and port (see saveLan and saveLanPort).
  Future<void> saveLanDiscoveryPort(String hostId, int port) =>
      _update(hostId, (state) => state.lanDiscoveryPort = port);

  /// Whether Share with my network is on for a host: its listeners bind 0.0.0.0 instead of 127.0.0.1
  /// (docs/cli.md#the-app). False until it is saved, and for a state file written before the setting.
  Future<bool> shared(String hostId) async => (await _state(hostId)).shared;

  /// Saves the Share with my network setting of a host. Refuses an unknown host with a StateError.
  Future<void> saveShared(String hostId, bool shared) =>
      _update(hostId, (state) => state.shared = shared);

  /// The identity the host proved on first contact, 64 hex digits, or empty while none is pinned
  /// (docs/security.md#the-hosts-identity).
  Future<String> identity(String hostId) async => (await _state(hostId)).identity;

  Future<void> saveIdentity(String hostId, String identity) =>
      _update(hostId, (state) => state.identity = identity);

  /// The PIN of the host's key, or empty when none was asked for (docs/security.md#the-pin-of-a-key).
  Future<String> keyPin(String hostId) async => (await _state(hostId)).keyPin;

  Future<void> saveKeyPin(String hostId, String pin) => _update(hostId, (state) => state.keyPin = pin);

  /// The certificate pin of one service of a host, or null when none is set.
  Future<String?> certPins(String hostId, String service) async =>
      (await _state(hostId)).pins[service];

  Future<void> savePin(String hostId, String service, String pin) =>
      _update(hostId, (state) => state.pins[service] = pin);

  Future<void> removePin(String hostId, String service) =>
      _update(hostId, (state) => state.pins.remove(service));

  /// The relay key the app uses, or null when none is set. Passing null clears it.
  Future<String?> relayKey() async {
    final raw = await _backend.read(_relayKeyKey);
    return raw == null ? null : jsonDecode(raw) as String;
  }

  Future<void> saveRelayKey(String? key) => _write(() async {
    if (key == null) {
      await _backend.delete(_relayKeyKey);
    } else {
      await _backend.write(_relayKeyKey, jsonEncode(normalizeKey(key)));
    }
  });

  Future<List<String>> vpnAddresses(String hostId) async => (await _state(hostId)).vpn;

  Future<void> saveVpnAddresses(String hostId, List<String> addresses) =>
      _update(hostId, (state) => state.vpn = List<String>.of(addresses));

  Future<List<_Record>> _records() async {
    final raw = await _backend.read(_hostsKey);
    if (raw == null) return [];
    return [
      for (final item in jsonDecode(raw) as List) _Record.fromJson(item as Map<String, dynamic>),
    ];
  }

  Future<void> _saveRecords(List<_Record> records) =>
      _backend.write(_hostsKey, jsonEncode([for (final record in records) record.toJson()]));

  Future<_HostState> _state(String hostId) async {
    final raw = await _backend.read(_stateKey(hostId));
    return _HostState.fromJson(raw == null ? {} : jsonDecode(raw) as Map<String, dynamic>);
  }

  /// Changes one host's state. Refuses an unknown host, so no state outlives its host.
  Future<void> _update(String hostId, void Function(_HostState state) change) => _write(() async {
    _find(await _records(), hostId);
    final state = await _state(hostId);
    change(state);
    await _backend.write(_stateKey(hostId), jsonEncode(state.toJson()));
  });

  /// Runs writes one after another, so two read-modify-write calls cannot lose each other's change.
  Future<T> _write<T>(Future<T> Function() write) {
    final done = _lastWrite.then((_) => write());
    _lastWrite = done.then<void>((_) {}, onError: (_) {});
    return done;
  }

  _Record _find(List<_Record> records, String id) => records.firstWhere(
    (record) => record.id == id,
    orElse: () => throw StateError('no such host'),
  );

  static List<Host> _toHosts(List<_Record> records) {
    final appKeys = _distinctAppKeys(records);
    return [
      for (final record in records)
        Host(
          id: record.id,
          name: record.name,
          key: record.key,
          appKeyIndex: appKeys.indexOf(record.appKey),
        ),
    ];
  }

  static List<String> _distinctAppKeys(List<_Record> records) => {
    for (final record in records) record.appKey,
  }.toList();

  static String _newId() {
    final random = Random.secure();
    return [
      for (var i = 0; i < 16; i++) random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
  }
}

/// A host as stored: its id, name, normalized key and base64 application key.
class _Record {
  _Record(this.id, this.name, this.key, this.appKey);

  factory _Record.fromJson(Map<String, dynamic> json) => _Record(
    json['id'] as String,
    json['name'] as String,
    json['key'] as String,
    json['appKey'] as String,
  );

  final String id;
  String name;
  final String key;
  final String appKey;

  Map<String, dynamic> toJson() => {'id': id, 'name': name, 'key': key, 'appKey': appKey};
}

/// The per-host state that is not the host record: services and their kinds, port hints and origins, ports,
/// cert pins, LAN addresses, port and discovery port, the Share with my network setting, VPN addresses, the host's
/// identity and the key's PIN. What a state file does not have is read as none (off).
class _HostState {
  _HostState.fromJson(Map<String, dynamic> json)
    : services = List<String>.from(json['services'] as List? ?? const []),
      kinds = Map<String, int>.from(json['kinds'] as Map? ?? const {}),
      portHints = Map<String, int>.from(json['portHints'] as Map? ?? const {}),
      origins = {
        for (final entry in (json['origins'] as Map? ?? const {}).entries)
          entry.key as String: List<String>.from(entry.value as List),
      },
      lanPort = (json['lanPort'] as int?) ?? 0,
      lanDiscoveryPort = (json['lanDiscoveryPort'] as int?) ?? 0,
      shared = (json['shared'] as bool?) ?? false,
      identity = (json['identity'] as String?) ?? '',
      keyPin = (json['keyPin'] as String?) ?? '',
      ports = Map<String, int>.from(json['ports'] as Map? ?? const {}),
      pins = Map<String, String>.from(json['pins'] as Map? ?? const {}),
      lan = List<String>.from(json['lan'] as List? ?? const []),
      vpn = List<String>.from(json['vpn'] as List? ?? const []);

  List<String> services;
  Map<String, int> kinds;
  Map<String, int> portHints;
  Map<String, List<String>> origins;
  int lanPort;
  int lanDiscoveryPort;
  bool shared;
  String identity;
  String keyPin;
  final Map<String, int> ports;
  final Map<String, String> pins;
  List<String> lan;
  List<String> vpn;

  Map<String, dynamic> toJson() => {
    'services': services,
    'kinds': kinds,
    'portHints': portHints,
    'origins': origins,
    'lanPort': lanPort,
    'lanDiscoveryPort': lanDiscoveryPort,
    'shared': shared,
    'identity': identity,
    'keyPin': keyPin,
    'ports': ports,
    'pins': pins,
    'lan': lan,
    'vpn': vpn,
  };
}
