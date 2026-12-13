// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// The 16-byte key that Mi Fitness creates when the watch is paired.
/// Users paste it as 32 hex characters, optionally with a 0x prefix.
class AuthKey {
  AuthKey._(this.bytes);

  final Uint8List bytes;

  static final _pattern = RegExp(r'^(0x)?[0-9a-fA-F]{32}$');

  /// Returns null and a reason if [input] is not a valid key.
  static String? validate(String input) {
    final s = input.trim().replaceAll(' ', '');
    if (s.isEmpty) return 'Pega la llave de 32 caracteres';
    if (!_pattern.hasMatch(s)) {
      final hex = s.toLowerCase().startsWith('0x') ? s.substring(2) : s;
      if (hex.length != 32) return 'La llave debe tener 32 caracteres (tiene ${hex.length})';
      return 'Solo se permiten números y letras de la a a la f';
    }
    return null;
  }

  factory AuthKey.parse(String input) {
    final error = validate(input);
    if (error != null) throw FormatException(error);
    var s = input.trim().replaceAll(' ', '');
    if (s.toLowerCase().startsWith('0x')) s = s.substring(2);
    final out = Uint8List(16);
    for (var i = 0; i < 16; i++) {
      out[i] = int.parse(s.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return AuthKey._(out);
  }

  String get hex => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  /// For logs and the UI: never print the whole key.
  String get masked => '${hex.substring(0, 4)}…${hex.substring(28)}';
}

/// Saved pairing for one watch.
class SavedWatch {
  final String deviceId;
  final String name;
  final String transport; // 'spp' (Redmi Watch 6) or 'ble'
  const SavedWatch(this.deviceId, this.name, this.transport);
}

/// Keeps the auth key in the OS keystore (Android Keystore / Windows DPAPI).
class AuthKeyStore {
  AuthKeyStore([FlutterSecureStorage? storage]) : _s = storage ?? const FlutterSecureStorage(mOptions: MacOsOptions(usesDataProtectionKeychain: false));
  final FlutterSecureStorage _s;

  static const _kKey = 'auth_key';
  static const _kDevice = 'device_id';
  static const _kName = 'device_name';
  static const _kTransport = 'transport';

  Future<void> save(SavedWatch watch, AuthKey key) async {
    await _s.write(key: _kKey, value: key.hex);
    await _s.write(key: _kDevice, value: watch.deviceId);
    await _s.write(key: _kName, value: watch.name);
    await _s.write(key: _kTransport, value: watch.transport);
  }

  Future<(SavedWatch, AuthKey)?> load() async {
    final key = await _s.read(key: _kKey);
    final id = await _s.read(key: _kDevice);
    if (key == null || id == null) return null;
    return (
      SavedWatch(id, await _s.read(key: _kName) ?? 'Redmi Watch 6', await _s.read(key: _kTransport) ?? 'spp'),
      AuthKey.parse(key),
    );
  }

  Future<void> clear() async {
    for (final k in [_kKey, _kDevice, _kName, _kTransport]) {
      await _s.delete(key: k);
    }
  }
}
