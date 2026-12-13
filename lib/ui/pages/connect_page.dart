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

  @override
  void initState() {
    super.initState();
    _refresh();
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
    if (w != null) await _connect();
  }

  Future<void> _connect() async {
    final w = _picked;
    final err = AuthKey.validate(_key.text);
    if (w == null) {
      setState(() => _error = 'Elige tu reloj de la lista.');
      return;
    }
    if (err != null) {
      setState(() => _error = err);
      return;
    }
    await context.session.pair(
      SavedWatch(w.id, w.name, w.kind == TransportKind.ble ? 'ble' : 'spp'),
      AuthKey.parse(_key.text),
    );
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
                  const Expanded(child: Text('Relojes emparejados')),
                  if (_loading) const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                  IconButton(
                    tooltip: 'Actualizar',
                    onPressed: _loading ? null : _refresh,
                    icon: const Icon(Icons.refresh),
                  ),
                  TextButton(onPressed: _loading ? null : _scanBle, child: const Text('Buscar por BLE')),
                ],
              ),
              if (_found.isEmpty && !_loading)
                const ListTile(
                  leading: Icon(Icons.info_outline),
                  title: Text('No veo ningún reloj emparejado'),
                  subtitle: Text('Empareja el Redmi Watch 6 en el sistema primero.'),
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
