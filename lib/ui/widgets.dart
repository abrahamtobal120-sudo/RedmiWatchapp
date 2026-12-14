// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:material_ui/material_ui.dart';

import '../app/brand.dart';
import '../app/session.dart';
import '../services/watch_api.dart';
import 'app.dart';
import 'theme.dart';

/// Scrollable page with a title, used by every screen.
class PageBody extends StatelessWidget {
  const PageBody({super.key, required this.title, required this.children, this.actions = const [], this.subtitle});
  final String title;
  final String? subtitle;
  final List<Widget> children;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final wide = MediaQuery.sizeOf(context).width >= 840;
    return SafeArea(
      child: Align(
        alignment: Alignment.topLeft,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1040),
          child: ListView(
            padding: EdgeInsets.fromLTRB(wide ? 32 : 16, wide ? 28 : 16, wide ? 32 : 16, 40),
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(title, style: wide ? t.headlineMedium : t.headlineSmall),
                        if (subtitle != null) ...[
                          const SizedBox(height: 4),
                          Text(subtitle!, style: t.bodyMedium?.copyWith(color: cs.onSurfaceVariant)),
                        ],
                      ],
                    ),
                  ),
                  ...actions,
                ],
              ),
              const SizedBox(height: 20),
              ...children,
            ],
          ),
        ),
      ),
    );
  }
}

/// A small label above a block, set like a printed form's heading.
class BlockLabel extends StatelessWidget {
  const BlockLabel(this.text, {super.key, this.trailing});
  final String text;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 0, 2, 8),
      child: Row(
        children: [
          Expanded(child: Text(text.toUpperCase(), style: ZTheme.label(context))),
          ?trailing,
        ],
      ),
    );
  }
}

class Section extends StatelessWidget {
  const Section({super.key, required this.title, required this.children, this.subtitle});
  final String title;
  final String? subtitle;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          BlockLabel(title),
          if (subtitle != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(2, 0, 2, 10),
              child: Text(
                subtitle!,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
              ),
            ),
          Card(
            margin: EdgeInsets.zero,
            clipBehavior: Clip.antiAlias,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: children),
            ),
          ),
        ],
      ),
    );
  }
}

/// Shown instead of a feature when the watch is not connected.
class NeedsWatch extends StatelessWidget {
  const NeedsWatch({super.key});
  @override
  Widget build(BuildContext context) {
    final s = SessionScope.of(context);
    return ListTile(
      leading: const Icon(Icons.bluetooth_disabled),
      title: const Text('El reloj no está conectado'),
      subtitle: Text(s.state.error ?? 'Acércalo y asegúrate de que el Bluetooth esté encendido.'),
      trailing: TextButton(onPressed: s.connect, child: const Text('Reintentar')),
    );
  }
}

/// Runs [action] and shows the result or the error in a snackbar.
/// Windows: switches between connecting to the watch directly ([direct])
/// and controlling it through the phone, then opens the app again.
Future<void> switchPcMode(BuildContext context, {required bool direct}) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (c) => AlertDialog(
      title: Text(direct ? '¿Conectar el reloj directo a esta PC?' : '¿Conectar esta PC con tu teléfono?'),
      content: Text(
        direct
            ? 'La PC habla con el reloj por Bluetooth, sin el teléfono. Antes desconecta el reloj en la app del '
                  'teléfono, porque el reloj solo acepta una conexión. La app se vuelve a abrir.'
            : 'La PC deja de hablar con el reloj y lo controla a través del teléfono. La app se vuelve a abrir.',
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancelar')),
        FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Cambiar')),
      ],
    ),
  );
  if (ok != true || !context.mounted) return;
  final s = context.session;
  await s.disconnect();
  s.prefs.pcDirect = direct;
  await restartApp();
}

Future<void> runWithFeedback(BuildContext context, Future<void> Function() action, {String? done}) async {
  final messenger = ScaffoldMessenger.of(context);
  try {
    await action();
    if (done != null) messenger.showSnackBar(SnackBar(content: Text(done)));
  } on WatchException catch (e) {
    messenger.showSnackBar(SnackBar(content: Text(e.message)));
  } catch (e) {
    messenger.showSnackBar(SnackBar(content: Text('Algo falló: $e')));
  }
}

extension SessionX on BuildContext {
  WatchSession get session => SessionScope.of(this);
}

/// A file the user picked: its name and bytes.
typedef PickedFile = ({String name, String? path, Uint8List bytes});

Future<PickedFile?> pickOneFile({List<String>? extensions, String? title}) async {
  if (Platform.isMacOS) {
    // The plugin's panel did not open on some Macs; use the runner's own.
    final r = await const MethodChannel('metta_watch/system').invokeMapMethod<String, Object?>(
      'pickFile',
      {'extensions': extensions ?? const <String>[], 'title': title ?? 'Elige un archivo'},
    );
    if (r == null) return null;
    return (name: r['name'] as String, path: r['path'] as String?, bytes: r['bytes'] as Uint8List);
  }
  final files = await FilePicker.pickFiles(
    dialogTitle: title,
    type: extensions == null ? FileType.any : FileType.custom,
    allowedExtensions: extensions,
  );
  if (files.isEmpty) return null;
  final f = files.first;
  return (name: f.name, path: f.path, bytes: await f.readAsBytes());
}

/// Asks where to save and writes the bytes. Returns false if the user cancelled.
Future<bool> saveBytes(String fileName, Uint8List bytes, {String mime = 'application/octet-stream'}) async {
  final uri = await FilePicker.saveFile(fileName: fileName, bytes: bytes, mimeType: mime);
  return uri != null;
}

Future<void> saveText(BuildContext context, String fileName, String text, String mime) async {
  try {
    final ok = await saveBytes(fileName, Uint8List.fromList(utf8.encode(text)), mime: mime);
    if (ok && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Guardé $fileName')));
    }
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('No pude guardar: $e')));
    }
  }
}

/// The Zinarix "Z" on its black tile.
class BrandMark extends StatelessWidget {
  const BrandMark({super.key, this.size = 40});
  final double size;

  @override
  Widget build(BuildContext context) => Image.asset(
    brandMark,
    width: size,
    height: size,
    filterQuality: FilterQuality.medium,
    errorBuilder: (_, _, _) => Icon(Icons.watch, size: size),
  );
}
