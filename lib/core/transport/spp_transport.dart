// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';

import 'package:flutter/services.dart';

import '../../domain/models.dart';
import 'transport.dart';

/// Bluetooth Classic RFCOMM, implemented natively:
/// Android: android/app/src/main/kotlin/mx/metta/metta_watch/SppPlugin.kt
/// Windows: windows/runner/spp_channel.cpp
class SppTransport implements WatchTransport {
  SppTransport({this.serviceUuid = defaultUuid});

  /// Serial Port Profile UUID, the one Gadgetbridge's XiaomiSppSupport uses.
  static const defaultUuid = '00001101-0000-1000-8000-00805f9b34fb';

  /// Redmi Watch 6 Bluetooth names, from Gadgetbridge's coordinator.
  static final redmiWatch6Name = RegExp(r'^Redmi Watch 6( NFC)? [0-9A-F]{4}$', caseSensitive: false);

  /// RFCOMM service UUID of the watch.
  final String serviceUuid;

  static const _method = MethodChannel('metta_watch/spp');
  static const _data = EventChannel('metta_watch/spp_data');
  static const _state = EventChannel('metta_watch/spp_state');

  @override
  TransportKind get kind => TransportKind.spp;
  @override
  Stream<Uint8List> get incoming => _data.receiveBroadcastStream().map((e) => e as Uint8List);
  @override
  Stream<bool> get linkUp => _state.receiveBroadcastStream().map((e) => e as bool);
  @override
  int get maxWriteSize => 1024;

  /// Watches already paired with the OS over Bluetooth Classic.
  static Future<List<FoundWatch>> bondedDevices() async {
    final list = await _method.invokeListMethod<Map<Object?, Object?>>('bonded') ?? const [];
    return [for (final m in list) FoundWatch(m['id']! as String, (m['name'] as String?) ?? '?', TransportKind.spp)];
  }

  /// Nearby Bluetooth Classic devices, paired or not. Only the Mac implements
  /// it for now; elsewhere it returns an empty list.
  static Future<List<FoundWatch>> nearbyDevices({int seconds = 10}) async {
    try {
      final list = await _method.invokeListMethod<Map<Object?, Object?>>('scan', {'seconds': seconds}) ?? const [];
      return [for (final m in list) FoundWatch(m['id']! as String, (m['name'] as String?) ?? '?', TransportKind.spp)];
    } on MissingPluginException {
      return const [];
    } on PlatformException catch (e) {
      throw TransportException(e.message ?? e.code);
    }
  }

  @override
  Future<void> connect(String deviceId) async {
    if (serviceUuid.isEmpty) {
      throw const TransportException('Falta el UUID RFCOMM del reloj');
    }
    try {
      await _method.invokeMethod<void>('connect', {'id': deviceId, 'uuid': serviceUuid});
    } on PlatformException catch (e) {
      throw TransportException(e.message ?? e.code);
    }
  }

  @override
  Future<void> disconnect() => _method.invokeMethod<void>('disconnect');

  @override
  Future<void> write(Uint8List data) => _method.invokeMethod<void>('write', data);
}
