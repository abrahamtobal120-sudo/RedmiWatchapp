// SPDX-License-Identifier: AGPL-3.0-or-later
//
// macOS runner. Besides the Flutter window it registers the same platform
// channels as windows/runner (spp_channel.cpp, watch_channels.cpp):
//  - metta_watch/spp, spp_data, spp_state: Bluetooth Classic RFCOMM to the
//    watch through IOBluetooth (the "without phone" mode).
//  - metta_watch/system: time zone, idle time, ringing; the rest are no-ops.
//  - notifications / media: present so Dart never gets MissingPluginException,
//    but they do not forward anything on macOS yet.

import Cocoa
import FlutterMacOS
import IOBluetooth

// IOKit's error macros don't reach Swift; same values as IOReturn.h.
private let ioOK: IOReturn = 0
private func ioErr(_ x: UInt32) -> IOReturn { IOReturn(bitPattern: 0xE000_0000 | x) }

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    WatchChannels.shared.register(flutterViewController.engine.binaryMessenger)

    super.awakeFromNib()
  }
}

final class SinkHolder: NSObject, FlutterStreamHandler {
  var sink: FlutterEventSink?
  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    return nil
  }
  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    return nil
  }
}

final class WatchChannels: NSObject {
  static let shared = WatchChannels()
  private var keep: [AnyObject] = []
  private let spp = SppBridge()
  private var ringTimer: Timer?

  func register(_ m: FlutterBinaryMessenger) {
    spp.register(m, keep: &keep)

    for name in ["metta_watch/notifications", "metta_watch/media", "metta_watch/calls"] {
      let ch = FlutterEventChannel(name: name, binaryMessenger: m)
      let h = SinkHolder()
      ch.setStreamHandler(h)
      keep += [ch, h]
    }

    let notif = FlutterMethodChannel(name: "metta_watch/notifications_ctl", binaryMessenger: m)
    notif.setMethodCallHandler { call, result in
      switch call.method {
      case "hasAccess", "requestAccess", "reply": result(false)
      case "listenerConnected": result(true)
      default: result(nil)
      }
    }
    let media = FlutterMethodChannel(name: "metta_watch/media_ctl", binaryMessenger: m)
    media.setMethodCallHandler { _, result in result(nil) }
    let calls = FlutterMethodChannel(name: "metta_watch/calls_ctl", binaryMessenger: m)
    calls.setMethodCallHandler { call, result in result(call.method == "requestAccess" ? false : nil) }

    let system = FlutterMethodChannel(name: "metta_watch/system", binaryMessenger: m)
    system.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "timeZoneId": result(TimeZone.current.identifier)
      case "utcOffsetMinutes": result(TimeZone.current.secondsFromGMT() / 60)
      case "idleSeconds":
        let mouse = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved)
        let key = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
        result(Int(min(mouse, key)))
      case "focusMode": result(false)
      case "startRinging":
        self?.ringTimer?.invalidate()
        NSSound(named: "Glass")?.play()
        self?.ringTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { _ in
          NSSound(named: "Glass")?.play()
        }
        result(nil)
      case "stopRinging":
        self?.ringTimer?.invalidate()
        self?.ringTimer = nil
        result(nil)
      default: result(nil)  // lock, sendKey, autostart, background
      }
    }
    keep += [notif, media, calls, system]
  }
}

/// RFCOMM serial port to the watch. The watch has to be paired first in
/// System Settings > Bluetooth. All IOBluetooth work runs on the main thread.
final class SppBridge: NSObject, IOBluetoothRFCOMMChannelDelegate {
  private let data = SinkHolder()
  private let state = SinkHolder()
  private var channel: IOBluetoothRFCOMMChannel?
  private var device: IOBluetoothDevice?
  private var pending: FlutterResult?
  private var pendingUuid: IOBluetoothSDPUUID?
  private var triedChannels: [BluetoothRFCOMMChannelID] = []
  private var errors: [String] = []
  private var timeout: Timer?

  func register(_ m: FlutterBinaryMessenger, keep: inout [AnyObject]) {
    let d = FlutterEventChannel(name: "metta_watch/spp_data", binaryMessenger: m)
    d.setStreamHandler(data)
    let s = FlutterEventChannel(name: "metta_watch/spp_state", binaryMessenger: m)
    s.setStreamHandler(state)
    let ch = FlutterMethodChannel(name: "metta_watch/spp", binaryMessenger: m)
    ch.setMethodCallHandler { [weak self] call, result in self?.handle(call, result) }
    keep += [d, s, ch]
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    switch call.method {
    case "bonded":
      result(bonded())
    case "connect":
      guard let args = call.arguments as? [String: Any], let id = args["id"] as? String,
        let uuid = args["uuid"] as? String
      else { return result(FlutterError(code: "connect", message: "Falta el reloj.", details: nil)) }
      connect(id: id, uuid: uuid, result: result)
    case "write":
      guard let typed = call.arguments as? FlutterStandardTypedData else {
        return result(FlutterError(code: "write", message: "Sin datos.", details: nil))
      }
      write(typed.data, result: result)
    case "disconnect":
      finishPending(error: "Se canceló la conexión.")
      close()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func bonded() -> [[String: String]] {
    let list = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
    return list.map { d in
      let id = (d.addressString ?? "").replacingOccurrences(of: "-", with: ":").uppercased()
      return ["id": id, "name": (d.name?.isEmpty == false ? d.name! : id)]
    }
  }

  private static func sdpUuid(_ s: String) -> IOBluetoothSDPUUID? {
    let hex = s.replacingOccurrences(of: "-", with: "")
    guard hex.count == 32 else { return nil }
    var bytes = [UInt8]()
    var i = hex.startIndex
    while i < hex.endIndex {
      let j = hex.index(i, offsetBy: 2)
      guard let b = UInt8(hex[i..<j], radix: 16) else { return nil }
      bytes.append(b)
      i = j
    }
    return IOBluetoothSDPUUID(bytes: bytes, length: UInt32(bytes.count))
  }

  private func connect(id: String, uuid: String, result: @escaping FlutterResult) {
    finishPending(error: "Se reemplazó por otra conexión.")
    close()
    let addr = id.replacingOccurrences(of: ":", with: "-").lowercased()
    guard let dev = IOBluetoothDevice(addressString: addr) else {
      return result(FlutterError(code: "connect", message: "La dirección del reloj no es válida (\(id)).", details: nil))
    }
    guard let sdp = SppBridge.sdpUuid(uuid) else {
      return result(FlutterError(code: "connect", message: "El UUID del puerto serie no es válido.", details: nil))
    }
    device = dev
    pending = result
    pendingUuid = sdp
    triedChannels = []
    errors = []
    timeout?.invalidate()
    timeout = Timer.scheduledTimer(withTimeInterval: 25, repeats: false) { [weak self] _ in
      self?.close()
      self?.finishPending(error: "El reloj no respondió (¿está cerca y con el Bluetooth prendido?).")
    }
    // Same order as Windows/Android: the channel the watch announces for the
    // serial port service first, then channel 1.
    if let rec = dev.getServiceRecord(for: sdp) {
      openFromRecord(rec)
    } else {
      // Not cached yet: ask the watch for its services.
      let r = dev.performSDPQuery(self, uuids: [sdp])
      if r != ioOK { tryChannel(1) }
    }
  }

  @objc func sdpQueryComplete(_ device: IOBluetoothDevice!, status: IOReturn) {
    guard pending != nil, device === self.device else { return }
    if status == ioOK, let sdp = pendingUuid, let rec = device.getServiceRecord(for: sdp) {
      openFromRecord(rec)
    } else {
      errors.append("por servicio: no lo anunció (\(status))")
      tryChannel(1)
    }
  }

  private func openFromRecord(_ rec: IOBluetoothSDPServiceRecord) {
    var chId: BluetoothRFCOMMChannelID = 0
    if rec.getRFCOMMChannelID(&chId) == ioOK, chId != 0 {
      tryChannel(chId)
    } else {
      errors.append("por servicio: sin canal")
      tryChannel(1)
    }
  }

  private func tryChannel(_ chId: BluetoothRFCOMMChannelID) {
    guard let dev = device, pending != nil else { return }
    if triedChannels.contains(chId) {
      return failPending()
    }
    triedChannels.append(chId)
    var ch: IOBluetoothRFCOMMChannel?
    let r = dev.openRFCOMMChannelAsync(&ch, withChannelID: chId, delegate: self)
    if r != ioOK {
      errors.append("canal \(chId): \(SppBridge.text(r))")
      nextAfterFailure(chId)
    } else {
      channel = ch
    }
  }

  private func nextAfterFailure(_ chId: BluetoothRFCOMMChannelID) {
    if chId != 1 && !triedChannels.contains(1) {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.tryChannel(1) }
    } else {
      failPending()
    }
  }

  private func failPending() {
    let detail = errors.isEmpty ? "sin detalle" : errors.joined(separator: "; ")
    finishPending(
      error: "No pude abrir el puerto serie del reloj (\(detail)). Revisa que esté emparejado en "
        + "Ajustes del Sistema > Bluetooth de la Mac y que el teléfono no esté conectado a él.")
  }

  private func finishPending(error: String?) {
    timeout?.invalidate()
    timeout = nil
    guard let p = pending else { return }
    pending = nil
    if let e = error { p(FlutterError(code: "connect", message: e, details: nil)) } else { p(nil) }
  }

  private static func text(_ r: IOReturn) -> String {
    switch r {
    case ioErr(0x2e2), ioErr(0x2c1):
      return "macOS no dejó usar el Bluetooth (dale permiso en Ajustes > Privacidad > Bluetooth)"
    case ioErr(0x2d6): return "el reloj no respondió"
    case ioErr(0x2c0), ioErr(0x2f0): return "no encuentro el reloj (¿está cerca?)"
    case ioErr(0x2d5): return "el reloj está ocupado (¿lo tiene conectado otro teléfono?)"
    default: return String(format: "error 0x%08x", UInt32(bitPattern: r))
    }
  }

  private func close() {
    let ch = channel
    channel = nil
    if let ch = ch {
      _ = ch.setDelegate(nil)
      _ = ch.close()
      state.sink?(false)
    }
  }

  private func write(_ bytes: Data, result: @escaping FlutterResult) {
    guard let ch = channel, ch.isOpen() else {
      return result(FlutterError(code: "write", message: "El reloj no está conectado.", details: nil))
    }
    var buf = [UInt8](bytes)
    let mtu = max(Int(ch.getMTU()), 64)
    var off = 0
    while off < buf.count {
      let n = min(mtu, buf.count - off)
      let r = buf.withUnsafeMutableBytes { raw -> IOReturn in
        ch.writeSync(raw.baseAddress!.advanced(by: off), length: UInt16(n))
      }
      if r != ioOK {
        return result(FlutterError(code: "write", message: "Se cortó la conexión con el reloj.", details: nil))
      }
      off += n
    }
    result(nil)
  }

  // MARK: IOBluetoothRFCOMMChannelDelegate

  func rfcommChannelOpenComplete(_ rfcommChannel: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
    guard rfcommChannel === channel else { return }
    if error == ioOK {
      state.sink?(true)
      finishPending(error: nil)
    } else {
      let chId = rfcommChannel.getChannelID()
      errors.append("canal \(chId): \(SppBridge.text(error))")
      channel = nil
      nextAfterFailure(chId)
    }
  }

  func rfcommChannelData(_ rfcommChannel: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
    guard rfcommChannel === channel, let p = dataPointer, dataLength > 0 else { return }
    let chunk = Data(bytes: p, count: dataLength)
    data.sink?(FlutterStandardTypedData(bytes: chunk))
  }

  func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel!) {
    guard rfcommChannel === channel else { return }
    channel = nil
    state.sink?(false)
  }
}
