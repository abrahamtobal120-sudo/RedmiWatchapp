// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Runs on the phone. The phone is the only device that talks to the watch;
// PCs on the same network connect here and control everything through it.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../app/session.dart';
import '../core/log/packet_log.dart';
import '../domain/models.dart';
import '../services/watch_api.dart';
import 'codec.dart';
import 'discovery.dart';
import 'rpc.dart';
import 'secure_link.dart';

/// A PC that was paired with this phone.
class PairedPc {
  const PairedPc(this.id, this.name, this.pairedAt);
  final String id;
  final String name;
  final DateTime pairedAt;
}

/// Small key-value store; the real one is the system keystore.
abstract class SecretStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

class SystemSecretStore implements SecretStore {
  SystemSecretStore([FlutterSecureStorage? s]) : _s = s ?? const FlutterSecureStorage(mOptions: MacOsOptions(usesDataProtectionKeychain: false));
  final FlutterSecureStorage _s;
  @override
  Future<String?> read(String key) => _s.read(key: key);
  @override
  Future<void> write(String key, String value) => _s.write(key: key, value: value);
  @override
  Future<void> delete(String key) => _s.delete(key: key);
}

class MemorySecretStore implements SecretStore {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> delete(String key) async => values.remove(key);
}

class HubServer extends ChangeNotifier implements LinkAuthority {
  HubServer({
    required this.session,
    SecretStore? store,
    this.port = defaultHubPort,
    this.discoveryPort = defaultDiscoveryPort,
  }) : _store = store ?? SystemSecretStore();

  final WatchSession session;
  final SecretStore _store;
  final int port;
  final int discoveryPort;

  static const _kPcs = 'hub_pcs';
  static const _kId = 'hub_id';

  HttpServer? _http;
  DiscoveryResponder? _discovery;
  String _serverId = '';
  final _pcs = <String, (String name, DateTime at, Uint8List token)>{};
  final _clients = <_PanelClient>[];
  int _nextSlot = 0;

  String? _code;
  DateTime? _codeExpires;
  int _codeFailures = 0;
  Timer? _codeTimer;

  bool get running => _http != null;
  int? get boundPort => _http?.port;
  String get serverName => _phoneName();
  List<PairedPc> get pairedPcs => [for (final e in _pcs.entries) PairedPc(e.key, e.value.$1, e.value.$2)];
  List<String> get connectedPcNames => [for (final c in _clients) c.name];
  String? get activeCode => _code;
  DateTime? get codeExpires => _codeExpires;

  /// A PC asked to control music (presenter mode or PC media sync).
  bool get panelOwnsMedia => _clients.any((c) => c.ownsMedia);

  Future<void> start() async {
    if (running) return;
    await _load();
    _http = await HttpServer.bind(InternetAddress.anyIPv4, port, shared: true);
    _http!.listen(_onRequest, onError: (Object _) {});
    try {
      _discovery = await DiscoveryResponder.start(
        discoveryPort,
        () => DiscoveryAnswer(id: _serverId, name: serverName, port: _http?.port ?? port),
      );
    } catch (e) {
      session.log.error('No pude anunciar el teléfono en la red: $e');
    }
    session.log.info('Panel para PC escuchando en el puerto ${_http!.port}');
    _listen();
    notifyListeners();
  }

  bool _listening = false;
  void _listen() {
    if (_listening) return;
    _listening = true;
    session.addListener(_onSessionChanged);
    session.log.addListener(_onLog);
  }

  Future<void> stop() async {
    _listening = false;
    session.removeListener(_onSessionChanged);
    session.log.removeListener(_onLog);
    _logTimer?.cancel();
    for (final c in List.of(_clients)) {
      await c.rpc.close();
    }
    _clients.clear();
    await _http?.close(force: true);
    _http = null;
    _discovery?.close();
    _discovery = null;
    cancelPairing();
    notifyListeners();
  }

  @override
  void dispose() {
    unawaited(stop());
    super.dispose();
  }

  Future<void> _load() async {
    _serverId = await _store.read(_kId) ?? '';
    if (_serverId.isEmpty) {
      _serverId = base64Url.encode(randomBytes(12));
      await _store.write(_kId, _serverId);
    }
    _pcs.clear();
    final raw = await _store.read(_kPcs);
    if (raw == null) return;
    try {
      for (final e in (jsonDecode(raw) as List).cast<Map<String, Object?>>()) {
        _pcs['${e['id']}'] = (
          '${e['name']}',
          DateTime.fromMillisecondsSinceEpoch((e['at'] as num).toInt()),
          base64Decode('${e['token']}'),
        );
      }
    } catch (_) {}
  }

  Future<void> _savePcs() => _store.write(
    _kPcs,
    jsonEncode([
      for (final e in _pcs.entries)
        {'id': e.key, 'name': e.value.$1, 'at': e.value.$2.millisecondsSinceEpoch, 'token': base64Encode(e.value.$3)},
    ]),
  );

  // ---------------------------------------------------------------- pairing

  /// Shows a new one-time code for 5 minutes.
  String startPairing() {
    _code = PairingCode.generate();
    _codeExpires = DateTime.now().add(const Duration(minutes: 5));
    _codeFailures = 0;
    _codeTimer?.cancel();
    _codeTimer = Timer(const Duration(minutes: 5), cancelPairing);
    notifyListeners();
    return _code!;
  }

  void cancelPairing() {
    _codeTimer?.cancel();
    _code = null;
    _codeExpires = null;
    notifyListeners();
  }

  @override
  String? get pairingCode {
    final exp = _codeExpires;
    if (exp != null && DateTime.now().isAfter(exp)) cancelPairing();
    return _code;
  }

  @override
  bool pairingFailed() {
    _codeFailures++;
    if (_codeFailures >= 5) {
      cancelPairing();
      return true;
    }
    return false;
  }

  @override
  Future<Uint8List?> tokenFor(String clientId) async => _pcs[clientId]?.$3;

  @override
  Future<void> paired(String clientId, String clientName, Uint8List token) async {
    _pcs[clientId] = (clientName, DateTime.now(), token);
    await _savePcs();
    cancelPairing();
    session.log.info('PC emparejada: $clientName');
  }

  Future<void> removePc(String id) async {
    _pcs.remove(id);
    await _savePcs();
    for (final c in _clients.where((c) => c.id == id).toList()) {
      await c.rpc.close();
    }
    notifyListeners();
  }

  // ---------------------------------------------------------------- connections

  Future<void> _onRequest(HttpRequest req) async {
    if (req.uri.path != '/metta' || !WebSocketTransformer.isUpgradeRequest(req)) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }
    // Only local networks (and VPNs like Tailscale, which use 100.64.0.0/10).
    final remote = req.connectionInfo?.remoteAddress;
    if (remote == null || !(remote.isLoopback || isPrivateIPv4(remote.address))) {
      session.log.error('Rechacé una conexión desde fuera de la red local: ${remote?.address ?? '?'}');
      req.response.statusCode = HttpStatus.forbidden;
      await req.response.close();
      return;
    }
    final ws = await WebSocketTransformer.upgrade(req);
    final ch = WebSocketFrameChannel(ws);
    try {
      final link = await serverHandshake(ch, serverId: _serverId, serverName: serverName, authority: this);
      _attach(link, req.connectionInfo?.remoteAddress.address ?? '');
    } catch (e) {
      session.log.error('Una PC no pudo conectarse: $e');
    }
  }

  /// Public for tests: serves an already-authenticated link.
  Future<void> attachForTest(SecureLink link) async {
    if (_serverId.isEmpty) await _load();
    _listen();
    _attach(link, 'prueba');
  }

  /// Public for tests: the handshake without the network.
  Future<void> serveForTest(FrameChannel ch) async {
    if (_serverId.isEmpty) await _load();
    _listen();
    final link = await serverHandshake(ch, serverId: _serverId, serverName: serverName, authority: this);
    _attach(link, 'prueba');
  }

  void _attach(SecureLink link, String address) {
    final client = _PanelClient(this, link, _nextSlot++ & 0xff, address);
    _clients.add(client);
    session.log.info('PC conectada: ${client.name} ($address)');
    notifyListeners();
    unawaited(
      client.rpc.done.then((_) {
        _clients.remove(client);
        session.log.info('PC desconectada: ${client.name}');
        notifyListeners();
      }),
    );
  }

  // Pushes to every PC.

  void _onSessionChanged() {
    final s = stateJson();
    for (final c in _clients) {
      c.rpc.emit('state', s);
    }
  }

  int _logSent = 0;
  Timer? _logTimer;

  void _onLog() {
    _logTimer ??= Timer(const Duration(milliseconds: 500), () {
      _logTimer = null;
      final entries = session.log.entries;
      if (_logSent > entries.length) _logSent = 0;
      final fresh = entries.skip(_logSent).toList();
      _logSent = entries.length;
      if (fresh.isEmpty) return;
      final lines = [for (final e in fresh.take(200)) _logJson(e)];
      for (final c in _clients) {
        c.rpc.emit('log', lines);
      }
    });
  }

  static Map<String, Object?> _logJson(LogEntry e) => {
    't': e.time.millisecondsSinceEpoch,
    'd': e.direction.name,
    'x': e.text,
  };

  /// A shared setting changed on the phone: tell every PC.
  void broadcastPref(String key, Object? value) {
    for (final c in _clients) {
      c.rpc.emit('prefs', {key: value});
    }
  }

  void forwardWatchEvent(WatchEvent e) {
    final j = Codec.watchEvent(e);
    if (j == null) return;
    for (final c in _clients) {
      c.sendEvent(e, j);
    }
  }

  Map<String, Object?> stateJson() {
    final s = session.state;
    return {
      'phase': s.phase.name,
      'paired': s.paired,
      'sim': s.simulator,
      'name': s.saved?.name,
      if (s.battery != null) 'battery': Codec.battery(s.battery!),
      if (s.info != null) 'info': Codec.deviceInfo(s.info!),
      if (s.live != null) 'live': Codec.live(s.live!),
      'error': s.error,
      'lastHealth': s.lastHealthSync?.millisecondsSinceEpoch,
      'syncing': s.syncingHealth,
    };
  }

  static String _phoneName() {
    try {
      final h = Platform.localHostname;
      return h.isEmpty || h == 'localhost' ? 'Teléfono' : h;
    } catch (_) {
      return 'Teléfono';
    }
  }
}

/// One connected PC.
class _PanelClient {
  _PanelClient(this.hub, SecureLink link, this.slot, this.address) : id = link.peerId, name = link.peerName {
    rpc = RpcPeer(link, handler: _handle);
  }

  final HubServer hub;
  final int slot;
  final String address;
  final String id;
  final String name;
  late final RpcPeer rpc;
  bool ownsMedia = false;
  final _uploads = <String, BytesBuilder>{};
  final _uploadMeta = <String, (String name, InstallableKind kind, int size)>{};
  int _nextUpload = 1;

  WatchSession get session => hub.session;

  // PC notification ids live in their own range on the watch so they never
  // collide with the phone's own notifications.
  int _toWatchId(int pcId) => 0x20000000 | (slot << 20) | (pcId & 0xFFFFF);
  int? _fromWatchId(int watchId) =>
      (watchId & 0x70000000) == 0x20000000 && ((watchId >> 20) & 0xff) == slot ? watchId & 0xFFFFF : null;

  void sendEvent(WatchEvent e, Map<String, Object?> j) {
    switch (e) {
      case NotificationReplyFromWatch(:final notificationId):
      case NotificationDismissedOnWatch(:final notificationId):
      case OpenOnPhoneRequested(:final notificationId):
        final mine = _fromWatchId(notificationId);
        if (mine == null) return; // the phone's own notification
        rpc.emit('watch', {...j, 'id': mine});
      case MediaCommandFromWatch():
        if (ownsMedia) rpc.emit('watch', j);
      default:
        rpc.emit('watch', j);
    }
  }

  WatchApi get _w {
    final w = session.watch;
    if (w == null || !session.state.ready) throw const WatchException('El reloj no está conectado al teléfono.');
    return w;
  }

  Future<Object?> _handle(String m, Map<String, Object?> p) async {
    switch (m) {
      // Connection and state
      case 'hello':
        return {'state': hub.stateJson(), 'prefs': session.prefs.exportShared(), 'name': hub.serverName};
      case 'state.get':
        return hub.stateJson();
      case 'watch.reconnect':
        unawaited(session.connect());
        return null;
      case 'watch.disconnect':
        await session.disconnect();
        return null;
      case 'log.recent':
        return [for (final e in session.log.entries.reversed.take(300).toList().reversed) HubServer._logJson(e)];

      // Shared settings
      case 'prefs.get':
        return session.prefs.exportShared();
      case 'prefs.set':
        final key = '${p['key']}';
        if (!session.prefs.sharedKeysContains(key)) throw RpcError('Ajuste desconocido: $key');
        session.prefs.applyShared(key, p['value']);
        _afterPrefChange(key);
        for (final c in hub._clients) {
          if (c != this) c.rpc.emit('prefs', {key: p['value']});
        }
        return null;

      // Watch features
      case 'deviceInfo':
        return Codec.deviceInfo(await _w.deviceInfo());
      case 'battery':
        return Codec.battery(await _w.battery());
      case 'showNotification':
        final n = Codec.toNotification(p['n']);
        await _w.showNotification(
          WatchNotification(
            id: _toWatchId(n.id),
            appId: n.appId,
            appName: '${n.appName} (PC)',
            title: n.title,
            body: n.body,
            when: n.when,
            quickReplies: n.quickReplies,
          ),
        );
        return null;
      case 'removeNotification':
        await _w.removeNotification(_toWatchId((p['id'] as num).toInt()));
        return null;
      case 'showCall':
        await _w.showCall(Codec.toCall(p['c']));
        return null;
      case 'findWatch':
        await _w.findWatch(p['on'] == true);
        return null;
      case 'alarms':
        return [for (final a in await _w.alarms()) Codec.alarm(a)];
      case 'saveAlarm':
        await _w.saveAlarm(Codec.toAlarm(p['a']));
        return null;
      case 'reminders':
        return [for (final r in await _w.reminders()) Codec.reminder(r)];
      case 'saveReminder':
        await _w.saveReminder(Codec.toReminder(p['r']));
        return null;
      case 'deleteReminder':
        await _w.deleteReminder((p['id'] as num).toInt());
        return null;
      case 'deleteAlarm':
        await _w.deleteAlarm((p['id'] as num).toInt());
        return null;
      case 'worldClocks':
        return [for (final c in await _w.worldClocks()) Codec.clock(c)];
      case 'setWorldClocks':
        await _w.setWorldClocks([for (final c in (p['c'] as List)) Codec.toClock(c)]);
        return null;
      case 'weather.refresh':
        session.restartWeather();
        return null;
      case 'sendWeather':
        await _w.sendWeather(Codec.toWeather(p['w']));
        return null;
      case 'media.claim':
        ownsMedia = p['on'] == true;
        return null;
      case 'sendMedia':
        if (ownsMedia) await _w.sendMedia(Codec.toMedia(p['m']));
        return null;
      case 'health.fetch':
        return Codec.health(
          await _health(p['since'] == null ? null : DateTime.fromMillisecondsSinceEpoch((p['since'] as num).toInt())),
        );
      case 'installedApps':
        return [for (final a in await _w.installedApps()) Codec.app(a)];
      case 'install.begin':
        final u = '${_nextUpload++}';
        _uploads[u] = BytesBuilder(copy: false);
        _uploadMeta[u] = (
          '${p['name'] ?? 'archivo'}',
          InstallableKind.values.firstWhere((k) => k.name == p['kind'], orElse: () => InstallableKind.quickApp),
          (p['size'] as num?)?.toInt() ?? 0,
        );
        return u;
      case 'install.chunk':
        final b = _uploads['${p['u']}'];
        if (b == null) throw const RpcError('Esa subida ya no existe.');
        b.add(Codec.toBytes(p['data']));
        if (b.length > 64 * 1024 * 1024) {
          _uploads.remove('${p['u']}');
          throw const RpcError('El archivo es demasiado grande.');
        }
        return b.length;
      case 'install.run':
        final u = '${p['u']}';
        final b = _uploads.remove(u);
        final meta = _uploadMeta.remove(u);
        if (b == null || meta == null) throw const RpcError('Esa subida ya no existe.');
        final bytes = b.takeBytes();
        if (meta.$3 != 0 && bytes.length != meta.$3) throw const RpcError('El archivo llegó incompleto.');
        _runInstall(u, bytes, meta.$2, meta.$1);
        return null;
      case 'uninstall':
        await _w.uninstall('${p['pkg']}');
        return null;
      case 'setActiveWatchface':
        await _w.setActiveWatchface('${p['pkg']}');
        return null;
      case 'setCalendar':
        await _w.setCalendar([for (final e in (p['e'] as List)) Codec.toEvent(e)]);
        return null;
      case 'setContacts':
        await _w.setContacts([for (final c in (p['c'] as List)) Codec.toContact(c)]);
        return null;
      case 'settings':
        return Codec.settings(await _w.settings());
      case 'updateSettings':
        await _w.updateSettings(Codec.toSettings(p['s']));
        return null;
      case 'nudge':
        await _w.nudge('${p['title']}', '${p['body']}');
        return null;
      case 'setCannedReplies':
        await _w.setCannedReplies([for (final r in (p['r'] as List)) '$r']);
        return null;
      case 'sendAppMessage':
        await _w.sendAppMessage('${p['pkg']}', Codec.toBytes(p['data']));
        return null;
      case 'setDnd':
        await _w.setDnd(p['on'] == true);
        return null;
      default:
        throw RpcError('El teléfono no conoce "$m". Actualiza la app del teléfono.');
    }
  }

  void _afterPrefChange(String key) {
    switch (key) {
      case 'weather_place' || 'weather_interval':
        session.restartWeather();
      case 'quick_replies':
        session.watch?.setCannedReplies(session.prefs.quickReplies).catchError((Object _) {});
      case 'contacts':
        final c = session.loadContacts();
        session.watch?.setContacts(c).catchError((Object _) {});
    }
  }

  Future<HealthBatch> _health(DateTime? since) async {
    // Wait for a sync that is already running, then fetch what is new.
    for (var i = 0; i < 300 && session.state.syncingHealth; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    if (session.state.ready) await session.syncHealth();
    final now = DateTime.now();
    final from = since ?? now.subtract(const Duration(days: 30));
    final db = session.db;
    return HealthBatch(
      samples: await db.samplesBetween(from, now),
      sleep: await db.sleepBetween(from, now),
      workouts: [
        for (final w in await db.allWorkouts())
          if (!w.start.isBefore(from)) w,
      ],
      totals: await db.totalsBetween(from, now.add(const Duration(days: 1))),
    );
  }

  void _runInstall(String u, Uint8List bytes, InstallableKind kind, String fileName) {
    () async {
      try {
        await for (final pr in _w.install(bytes, kind, fileName: fileName)) {
          rpc.emit('install', {'u': u, 'p': Codec.progress(pr)});
        }
        rpc.emit('install', {'u': u, 'done': true});
      } catch (e) {
        rpc.emit('install', {'u': u, 'error': e is WatchException ? e.message : '$e'});
      }
    }();
  }
}

/// [FrameChannel] over a dart:io WebSocket (binary messages).
class WebSocketFrameChannel implements FrameChannel {
  WebSocketFrameChannel(this._ws)
    : frames = _ws.where((m) => m is List<int>).map((m) => m is Uint8List ? m : Uint8List.fromList(m as List<int>));

  final WebSocket _ws;
  @override
  final Stream<Uint8List> frames;
  @override
  void send(Uint8List data) {
    if (_ws.readyState == WebSocket.open) _ws.add(data);
  }

  @override
  Future<void> close() => _ws.close();
}
