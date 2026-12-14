// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../../core/auth/auth_key.dart';
import '../../core/transport/ble_transport.dart';
import '../../core/transport/spp_transport.dart';
import '../../core/transport/transport.dart';
import '../../domain/models.dart';
import '../widgets.dart';
import 'cloud_key_dialog.dart';
import 'panel_connect_page.dart';

/// First screen. On the phone: pick the paired watch and get its auth key.
/// On the PC: pair with the phone.
class ConnectPage extends StatelessWidget {
  const ConnectPage({super.key});
  @override
  Widget build(BuildContext context) => context.session.isPanel ? const PanelConnectPage() : const WatchConnectPage();
}

class WatchConnectPage extends StatefulWidget {
  const WatchConnectPage({super.key});
  @override
  State<WatchConnectPage> createState() => _ConnectPageState();
}

class _ConnectPageState extends State<WatchConnectPage> {
  final _key = TextEditingController();
  List<FoundWatch> _found = const [];
  FoundWatch? _picked;
  bool _loading = false;
  String? _error;
  bool _hideKey = true;
  String? _status;

  /// On the Mac the watch does not have to be paired first: the app finds it.
  bool get _canSearch => Platform.isMacOS;

  @override
  void initState() {
    super.initState();
    _refresh().then((_) {
      if (mounted && _canSearch && _picked == null) _autoFind();
    });
  }

  @override
  void dispose() {
    _key.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final bonded = await SppTransport.bondedDevices();
      bonded.sort((a, b) => (b.looksLikeRedmiWatch ? 1 : 0) - (a.looksLikeRedmiWatch ? 1 : 0));
      setState(() {
        _found = bonded;
        _picked =
            bonded.where((w) => SppTransport.redmiWatch6Name.hasMatch(w.name)).firstOrNull ??
            bonded.where((w) => w.looksLikeRedmiWatch).firstOrNull;
      });
    } catch (e) {
      setState(
        () => _error =
            'No pude leer los dispositivos Bluetooth emparejados. '
            'Empareja el reloj en la configuración de Bluetooth del sistema y vuelve a intentar.',
      );
    } finally {
      setState(() => _loading = false);
    }
  }

  static FoundWatch? _best(List<FoundWatch> list) =>
      list.where((w) => SppTransport.redmiWatch6Name.hasMatch(w.name)).firstOrNull ??
      list.where((w) => w.looksLikeRedmiWatch).firstOrNull;

  /// Looks for the watch nearby (paired or not) and picks it.
  Future<FoundWatch?> _autoFind() async {
    setState(() {
      _loading = true;
      _error = null;
      _status = 'Buscando tu reloj cerca de la Mac…';
    });
    try {
      final near = await SppTransport.nearbyDevices(seconds: 10);
      final merged = [..._found];
      for (final w in near) {
        if (!merged.any((x) => x.id == w.id)) merged.add(w);
      }
      merged.sort((a, b) => (b.looksLikeRedmiWatch ? 1 : 0) - (a.looksLikeRedmiWatch ? 1 : 0));
      if (!mounted) return null;
      setState(() {
        _found = merged;
        _picked ??= _best(merged);
      });
      return _picked;
    } catch (e) {
      if (mounted) setState(() => _error = 'No pude buscar el reloj: $e');
      return null;
    } finally {
      if (mounted) {
        setState(() {
          _loading = false;
          _status = null;
        });
      }
    }
  }

  Future<void> _scanBle() async {
    setState(() => _loading = true);
    final list = <FoundWatch>[..._found];
    try {
      await for (final w in BleTransport.scan()) {
        if (!list.any((x) => x.id == w.id)) {
          setState(() => _found = [...list..add(w)]);
        }
      }
    } catch (e) {
      setState(() => _error = 'La búsqueda por Bluetooth LE falló: $e');
    }
    setState(() => _loading = false);
  }

  Future<void> _fromAccount() async {
    final w = _picked;
    // On Android the device id is the watch's Bluetooth address.
    final key = await getKeyFromXiaomiAccount(context, watchMac: w?.id);
    if (key == null || !mounted) return;
    setState(() {
      _key.text = key;
      _error = null;
    });
    if (w != null || _canSearch) await _connect();
  }

  Future<void> _connect() async {
    final err = AuthKey.validate(_key.text);
    if (err != null) {
      setState(() => _error = err);
      return;
    }
    var w = _picked;
    if (w == null && _canSearch) w = await _autoFind();
    if (!mounted) return;
    if (w == null) {
      setState(
        () => _error = _canSearch
            ? 'No encontré el reloj cerca. Apaga el Bluetooth del teléfono al que estaba conectado, '
                  'deja el reloj con la pantalla prendida junto a la Mac y toca Conectar otra vez.'
            : 'Elige tu reloj de la lista.',
      );
      return;
    }
    final watch = w;
    setState(() => _status = 'Conectando con ${watch.name}… Si el reloj pide confirmar, acepta.');
    await context.session.pair(
      SavedWatch(watch.id, watch.name, watch.kind == TransportKind.ble ? 'ble' : 'spp'),
      AuthKey.parse(_key.text),
    );
    if (mounted) setState(() => _status = null);
  }

  @override
  Widget build(BuildContext context) {
    final session = context.session;
    final s = session.state;
    return Scaffold(
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: ListView(
            padding: const EdgeInsets.all(24),
            shrinkWrap: true,
            children: [
              Text('Conecta tu Redmi Watch 6', style: Theme.of(context).textTheme.headlineMedium),
              const SizedBox(height: 8),
              if (_canSearch)
                const Text(
                  '1. Apaga el Bluetooth del teléfono al que estaba conectado el reloj.\n'
                  '2. Deja el reloj con la pantalla prendida junto a la Mac.\n'
                  '3. Pega la llave (o sácala con tu cuenta Xiaomi) y toca Conectar. '
                  'La app busca el reloj y lo empareja sola.',
                )
              else
              Text(
                '1. Empareja el reloj desde la configuración de Bluetooth '
                '${Platform.isWindows ? 'de Windows (Configuración > Bluetooth y dispositivos)' : Platform.isMacOS ? 'de la Mac (Ajustes del Sistema > Bluetooth)' : 'del teléfono'}.\n'
                '2. Elígelo aquí abajo.\n'
                '3. Saca su llave con tu cuenta Xiaomi, o pégala si ya la tienes.',
              ),
              if (Platform.isWindows)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: () => switchPcMode(context, direct: false),
                    icon: const Icon(Icons.smartphone),
                    label: const Text('Mejor conectar esta PC con mi teléfono'),
                  ),
                ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(child: Text(_canSearch ? 'Relojes' : 'Relojes emparejados')),
                  if (_loading) const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                  IconButton(
                    tooltip: 'Actualizar',
                    onPressed: _loading ? null : _refresh,
                    icon: const Icon(Icons.refresh),
                  ),
                  if (_canSearch)
                    TextButton(onPressed: _loading ? null : _autoFind, child: const Text('Buscar cerca'))
                  else
                    TextButton(onPressed: _loading ? null : _scanBle, child: const Text('Buscar por BLE')),
                ],
              ),
              if (_status != null)
                ListTile(leading: const Icon(Icons.bluetooth_searching), title: Text(_status!)),
              if (_found.isEmpty && !_loading)
                ListTile(
                  leading: const Icon(Icons.info_outline),
                  title: Text(_canSearch ? 'Todavía no encuentro el reloj' : 'No veo ningún reloj emparejado'),
                  subtitle: Text(
                    _canSearch
                        ? 'No pasa nada: pon la llave y toca Conectar, la app lo vuelve a buscar.'
                        : 'Empareja el Redmi Watch 6 en el sistema primero.',
                  ),
                ),
              RadioGroup<String>(
                groupValue: _picked?.id,
                onChanged: (id) => setState(() => _picked = _found.firstWhere((w) => w.id == id)),
                child: Column(
                  children: [
                    for (final w in _found)
                      RadioListTile<String>(
                        value: w.id,
                        title: Text(w.name),
                        subtitle: Text('${w.kind == TransportKind.ble ? 'BLE' : 'Bluetooth clásico'} · ${w.id}'),
                        secondary: w.looksLikeRedmiWatch ? const Icon(Icons.watch) : null,
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              FilledButton.tonalIcon(
                onPressed: _fromAccount,
                icon: const Icon(Icons.account_circle),
                label: const Text('Sacar la llave con mi cuenta Xiaomi'),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _key,
                obscureText: _hideKey,
                autocorrect: false,
                enableSuggestions: false,
                decoration: InputDecoration(
                  labelText: 'Llave de autenticación',
                  hintText: '0123456789abcdef0123456789abcdef',
                  border: const OutlineInputBorder(),
                  suffixIcon: IconButton(
                    icon: Icon(_hideKey ? Icons.visibility : Icons.visibility_off),
                    onPressed: () => setState(() => _hideKey = !_hideKey),
                  ),
                ),
              ),
              const SizedBox(height: 6),
              Text(
                'La llave queda guardada en el almacén seguro del sistema y no se muestra en el registro. '
                'Si prefieres sacarla a mano, Gadgetbridge lo explica en "Xiaomi devices · Getting the auth key".',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              if (_error != null || s.error != null) ...[
                const SizedBox(height: 12),
                Text(_error ?? s.error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
              ],
              const SizedBox(height: 16),
              FilledButton.icon(onPressed: _connect, icon: const Icon(Icons.link), label: const Text('Conectar')),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: () => session.useSimulator(true),
                icon: const Icon(Icons.science),
                label: const Text('Probar con el reloj simulado'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
