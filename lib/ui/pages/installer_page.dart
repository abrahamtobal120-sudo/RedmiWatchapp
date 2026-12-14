// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart' show PlatformException, rootBundle;
import 'package:material_ui/material_ui.dart';

import '../../core/services/install_service.dart';
import '../../domain/models.dart';
import '../../services/updater.dart';
import '../widgets.dart';

class InstallerPage extends StatefulWidget {
  const InstallerPage({super.key});
  @override
  State<InstallerPage> createState() => _InstallerPageState();
}

class _InstallerPageState extends State<InstallerPage> {
  Future<List<InstalledApp>>? _apps;
  InspectedFile? _file;
  String? _fileError;
  InstallProgress? _progress;
  StreamSubscription<InstallProgress>? _install;
  final _msgTarget = TextEditingController();
  final _msgBody = TextEditingController();
  StreamSubscription<String>? _devLogSub;
  final _devLog = <String>[];

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final s = context.session;
    if (_apps == null && s.state.ready) _apps = s.watch!.installedApps();
    _devLogSub ??= s.devLog.stream.listen((line) {
      if (mounted) setState(() => _devLog.insert(0, line));
    });
  }

  @override
  void dispose() {
    _install?.cancel();
    _devLogSub?.cancel();
    _msgTarget.dispose();
    _msgBody.dispose();
    super.dispose();
  }

  void _refresh() => setState(() => _apps = context.session.watch!.installedApps());

  Future<void> _pick() async {
    final PickedFile? picked;
    try {
      picked = await pickOneFile(extensions: ['rpk', 'bin', 'face', 'zip'], title: 'Elige una app o carátula');
    } catch (e) {
      if (mounted) setState(() => _fileError = 'No pude abrir el archivo: ${e is PlatformException ? e.message : e}');
      return;
    }
    if (picked == null) return;
    final f = picked;
    setState(() {
      _progress = null;
      try {
        _file = FileInspector.inspect(f.bytes, fileName: f.name);
        _fileError = null;
      } on InvalidInstallFile catch (e) {
        _file = null;
        _fileError = e.message;
      }
    });
  }

  bool _fetchingWatchApp = false;

  /// Downloads the mailbox app from the newest release and installs it.
  Future<void> _installWatchApp() async {
    setState(() {
      _fetchingWatchApp = true;
      _fileError = null;
    });
    try {
      final u = Updater();
      final rel = await u.latest();
      final asset = rel?.watchApp;
      if (asset == null) throw const UpdateException('La versión más reciente todavía no trae la app del reloj.');
      final file = await u.download(asset, await Updater.downloadDir());
      final bytes = await file.readAsBytes();
      if (!mounted) return;
      setState(() {
        _progress = null;
        _file = FileInspector.inspect(bytes, fileName: asset.name);
      });
      _startInstall();
    } on Object catch (e) {
      if (mounted) setState(() => _fileError = e is UpdateException ? e.message : 'No pude bajar la app del reloj: $e');
    } finally {
      if (mounted) setState(() => _fetchingWatchApp = false);
    }
  }

  /// Apps that ship inside this app: one tap installs them on the watch.
  static const _bundled = [
    ('Calculadora', 'Calculadora.rpk', Icons.calculate),
    ('Notas', 'Notas.rpk', Icons.note),
    ('Atrapa el punto (juego)', 'Atrapa-el-punto.rpk', Icons.sports_esports),
    ('Cronómetro y temporizador', 'Cronometro.rpk', Icons.timer),
    ('Linterna', 'Linterna.rpk', Icons.flashlight_on),
    ('Mi Ruta GPS', 'Mi-Ruta-GPS.rpk', Icons.map),
    ('Prueba de Bluetooth', 'BT-Llamadas-release.rpk', Icons.bluetooth),
  ];

  Future<void> _installBundled(String asset) async {
    try {
      final data = await rootBundle.load('assets/watch_apps/$asset');
      final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      if (!mounted) return;
      setState(() {
        _progress = null;
        _fileError = null;
        _file = FileInspector.inspect(bytes, fileName: asset);
      });
      _startInstall();
    } on InvalidInstallFile catch (e) {
      if (mounted) setState(() => _fileError = e.message);
    } on Object catch (e) {
      if (mounted) setState(() => _fileError = 'No pude preparar $asset: $e');
    }
  }

  void _startInstall() {
    final f = _file!;
    final w = context.session.watch!;
    setState(() => _progress = InstallProgress(0, f.bytes.length, 'Preparando'));
    _install = w
        .install(f.bytes, f.kind, fileName: f.name)
        .listen(
          (p) => setState(() => _progress = p),
          onError: (Object e) {
            setState(() => _progress = null);
            if (mounted) {
              ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('No se pudo instalar: $e')));
            }
          },
          onDone: () {
            if (!mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('${f.name} quedó instalada.')));
            setState(() {
              _install = null;
              _file = null;
            });
            _refresh();
          },
        );
  }

  @override
  Widget build(BuildContext context) {
    final s = context.session;
    if (!s.state.ready) {
      return const PageBody(title: 'Apps y carátulas', children: [NeedsWatch()]);
    }
    final w = s.watch!;
    final busy = _install != null;
    return PageBody(
      title: 'Apps y carátulas',
      actions: [IconButton(onPressed: _refresh, icon: const Icon(Icons.refresh))],
      children: [
        Section(
          title: 'Buzón en el reloj',
          subtitle:
              'La app Zinarix Watch para el reloj guarda tus avisos y te deja contestarlos con respuestas rápidas '
              'o con un teclado. En un aviso que se puede contestar, toca "Abrir en el teléfono" en el reloj.',
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Row(
                children: [
                  FilledButton.icon(
                    onPressed: busy || _fetchingWatchApp ? null : _installWatchApp,
                    icon: const Icon(Icons.download),
                    label: Text(_fetchingWatchApp ? 'Bajando…' : 'Instalar en el reloj'),
                  ),
                ],
              ),
            ),
          ],
        ),
        Section(
          title: 'Apps incluidas',
          subtitle: 'Toca Instalar y espera a que llegue a 100 %. Deja el reloj cerca y con la pantalla prendida.',
          children: [
            for (final (label, asset, icon) in _bundled)
              ListTile(
                leading: Icon(icon),
                title: Text(label),
                trailing: FilledButton(
                  onPressed: busy ? null : () => _installBundled(asset),
                  child: const Text('Instalar'),
                ),
              ),
          ],
        ),
        Section(
          title: 'Instalar desde la computadora',
          subtitle:
              'Apps rápidas de terceros (.rpk) y carátulas (.bin) hechas para el Redmi Watch 6. '
              'Instala solo archivos de fuentes en las que confías.',
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                children: [
                  FilledButton.icon(
                    onPressed: busy ? null : _pick,
                    icon: const Icon(Icons.file_open),
                    label: const Text('Elegir archivo'),
                  ),
                ],
              ),
            ),
            if (_fileError != null)
              ListTile(
                leading: const Icon(Icons.error_outline, color: Colors.red),
                title: Text(_fileError!),
              ),
            if (_file != null)
              ListTile(
                leading: Icon(_file!.kind == InstallableKind.watchface ? Icons.watch : Icons.apps),
                title: Text(_file!.name),
                subtitle: Text(
                  [
                    _kindName(_file!.kind),
                    if (_file!.version.isNotEmpty) 'versión ${_file!.version}',
                    _file!.id,
                    '${(_file!.bytes.length / 1024).toStringAsFixed(0)} KB',
                  ].join(' · '),
                ),
                trailing: FilledButton(onPressed: busy ? null : _startInstall, child: const Text('Instalar')),
              ),
            if (_progress != null)
              Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    LinearProgressIndicator(value: _progress!.fraction),
                    const SizedBox(height: 6),
                    Text('${_progress!.stage} · ${(_progress!.fraction * 100).round()} %'),
                  ],
                ),
              ),
          ],
        ),
        Section(
          title: 'En el reloj',
          children: [
            FutureBuilder<List<InstalledApp>>(
              future: _apps,
              builder: (context, snap) {
                if (snap.hasError) {
                  return ListTile(title: Text('No pude leer la lista: ${snap.error}'));
                }
                if (!snap.hasData) return const LinearProgressIndicator();
                final apps = snap.data!;
                if (apps.isEmpty) {
                  return const ListTile(title: Text('No hay apps ni carátulas instaladas.'));
                }
                return Column(
                  children: [
                    for (final a in apps)
                      ListTile(
                        leading: Icon(a.kind == InstallableKind.watchface ? Icons.watch : Icons.apps),
                        title: Text(a.name.isEmpty ? a.packageName : a.name),
                        subtitle: Text(
                          '${_kindName(a.kind)} · ${a.packageName}${a.version.isEmpty ? '' : ' · ${a.version}'}',
                        ),
                        onTap: a.kind == InstallableKind.quickApp
                            ? () => setState(() => _msgTarget.text = a.packageName)
                            : null,
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (a.kind == InstallableKind.watchface)
                              IconButton(
                                tooltip: 'Usar esta carátula',
                                icon: const Icon(Icons.check_circle_outline),
                                onPressed: () => runWithFeedback(
                                  context,
                                  () => w.setActiveWatchface(a.packageName),
                                  done: 'Carátula activada',
                                ),
                              ),
                            if (a.removable)
                              IconButton(
                                tooltip: 'Desinstalar',
                                icon: const Icon(Icons.delete_outline),
                                onPressed: () async {
                                  final ok = await showDialog<bool>(
                                    context: context,
                                    builder: (c) => AlertDialog(
                                      title: Text('¿Desinstalar ${a.name.isEmpty ? a.packageName : a.name}?'),
                                      content: const Text(
                                        'Se borra del reloj. Puedes volver a instalarla si tienes el archivo.',
                                      ),
                                      actions: [
                                        TextButton(
                                          onPressed: () => Navigator.pop(c, false),
                                          child: const Text('Cancelar'),
                                        ),
                                        FilledButton(
                                          onPressed: () => Navigator.pop(c, true),
                                          child: const Text('Desinstalar'),
                                        ),
                                      ],
                                    ),
                                  );
                                  if (ok != true || !context.mounted) return;
                                  await runWithFeedback(
                                    context,
                                    () => w.uninstall(a.packageName),
                                    done: 'Desinstalada',
                                  );
                                  _refresh();
                                },
                              ),
                          ],
                        ),
                      ),
                  ],
                );
              },
            ),
          ],
        ),
        if (s.watch != null)
          Section(
            title: 'Mensaje a una app del reloj',
            subtitle:
                'Para desarrolladores: manda texto a una app rápida que escuche mensajes del teléfono. '
                'Toca una app de la lista para llenar su paquete.',
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Column(
                  children: [
                    TextField(
                      controller: _msgTarget,
                      decoration: const InputDecoration(labelText: 'Paquete (com.ejemplo.app)'),
                    ),
                    TextField(
                      controller: _msgBody,
                      decoration: const InputDecoration(labelText: 'Mensaje'),
                      maxLines: 3,
                      minLines: 1,
                    ),
                    const SizedBox(height: 8),
                    Align(
                      alignment: Alignment.centerRight,
                      child: FilledButton(
                        onPressed: () {
                          if (_msgTarget.text.trim().isEmpty) return;
                          s.watch
                              ?.sendAppMessage(_msgTarget.text.trim(), Uint8List.fromList(utf8.encode(_msgBody.text)))
                              .catchError((Object _) {});
                          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Mensaje enviado')));
                        },
                        child: const Text('Enviar'),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        Section(
          title: 'Carpeta de desarrollo',
          subtitle: 'Cuando guardas un .rpk en esta carpeta, la app lo vuelve a instalar sola en el reloj.',
          children: [
            ListTile(
              leading: const Icon(Icons.folder_open),
              title: Text(s.prefs.devWatchFolder ?? 'Sin carpeta'),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (s.prefs.devWatchFolder != null)
                    IconButton(
                      icon: const Icon(Icons.close),
                      onPressed: () {
                        setState(() => s.prefs.devWatchFolder = null);
                        s.restartPcFeatures();
                      },
                    ),
                  TextButton(
                    onPressed: () async {
                      final uri = await FilePicker.pickDirectory(dialogTitle: 'Carpeta con tus .rpk');
                      if (uri == null || uri.scheme != 'file') return;
                      final dir = uri.toFilePath();
                      setState(() => s.prefs.devWatchFolder = dir);
                      s.restartPcFeatures();
                    },
                    child: const Text('Elegir'),
                  ),
                ],
              ),
            ),
            for (final line in _devLog.take(8)) ListTile(dense: true, title: Text(line)),
          ],
        ),
      ],
    );
  }
}

String _kindName(InstallableKind k) => switch (k) {
  InstallableKind.quickApp => 'App',
  InstallableKind.watchface => 'Carátula',
  InstallableKind.firmware => 'Firmware',
};
