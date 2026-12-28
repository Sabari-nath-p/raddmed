import 'dart:async';
import 'dart:convert';
import 'dart:developer';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_libserialport/flutter_libserialport.dart';

/// Singleton service that manages serial port communication with the
/// RADDMED ablation device.
///
/// ## Protocol Reference
/// ### Outgoing (App → Device)
/// | Cmd  | Format       | Description                          |
/// |------|--------------|--------------------------------------|
/// | 11   | `11\n`       | Start procedure                      |
/// | 12   | `12{VAL}\n`  | Set power (e.g. `1275` = 75 W)       |
/// | 13   | `13{VAL}\n`  | Set timer (e.g. `13300` = 300 s)     |
/// | 14   | `1401\n`     | Pump ON                              |
/// |      | `1400\n`     | Pump OFF                             |
/// | 15   | `1500\n`     | Oven OFF (Continuous)                |
/// |      | `1501\n`     | Oven ON  (Continuous)                |
/// | 16   | `1600\n`     | Oven OFF (Footswitch/Endovorus)      |
/// |      | `1601\n`     | Oven ON  (Footswitch/Endovorus)      |
/// | 17   | `17{VAL}\n`  | Set pump flow rate (Endovorus)       |
/// | 18   | `18{VAL}\n`  | Set infusion flow rate               |
/// | 21   | `2101\n`     | Timer/cycle end (Footswitch/Endovorus) |
/// | 04   | `04\n`       | Device sync/reset — sent on port connect, on opening the Create Ablation and Active Ablation screens, on ending the procedure, and on closing Infusion Mode |
/// | AC   | `AC`         | Exit — sent when leaving Active Ablation / Infusion Mode; `04` follows after the `page 7` reply or timeout (see `DeviceExitHandshake`) |
///
/// ### Incoming (Device → App)
/// Current (Nextion-style) format — plain decimal values, no scaling.
/// Confirmed on real hardware: every message is terminated by three 0xFF
/// bytes (NOT a newline), e.g. `n1.val=049\xFF\xFF\xFF`. `\n` is still
/// accepted as a fallback terminator — see the line-splitting logic in
/// `_onData` below.
/// | Tag       | Format           | Description                                  |
/// |-----------|------------------|-----------------------------------------------|
/// | `n1.val`  | `n1.val=150\xFF\xFF\xFF` | Power, direct value (e.g. 150 = 150 W)       |
/// | `n2.val`  | `n2.val=120\xFF\xFF\xFF` | Shaft temperature, direct value (°C)         |
/// | `n3.val`  | `n3.val=160\xFF\xFF\xFF` | Edge temperature, direct value (°C)          |
/// | `tm0.en`  | `tm0.en=1\xFF\xFF\xFF`   | Footswitch PRESSED (level signal, held down) |
/// |           | `tm0.en=0\xFF\xFF\xFF`   | Footswitch RELEASED                          |
/// | `page N`  | `page 7\xFF\xFF\xFF`     | Device switched to page N. `page 7` is the reply to `AC` that confirms it is safe to leave Active Ablation / Infusion Mode. Also accepted: `PAGE7`, `page=7`, noise around or inside the text, a missing terminator, and the binary Nextion page-id reply `0x66 0x07`. |
///
/// The footswitch is a level (dead-man) signal, not a one-shot pulse. Most
/// of the time it only drives the app's LOCAL UI/timer state — but it DOES
/// send `1601` for a cyclic restart, since that automatic re-arm (after a
/// timer-end) has no button click to send it from instead:
///  - `tm0.en=1`:
///    - Oven armed by a real button click (first cycle) → local start
///      only, no command (`1601` was already sent at the click).
///    - Oven re-armed automatically after a timer-end (`2101`, cycle 2+,
///      no button click happened) → THIS press sends `1601`.
///    - Resumes a paused oven → local only, no command.
///    - Endovorus phase 1 (pump-wait) → sends the pump flow-rate-ON
///      command (arming the pump also has no separate button click).
///  - `tm0.en=0` pauses a running oven (Footswitch / Endovorus modes) and,
///    in Endovorus mode, re-arms the pump wait so the next press turns it
///    back on. No serial command is sent for a release, in either case.
///
/// Legacy hex protocol (kept as a fallback for older firmware):
/// | Cmd  | Format       | Description                          |
/// |------|--------------|--------------------------------------|
/// | 22   | `22{DATA}\n` | Shaft temperature (×10, e.g. 22E6=37.0°C, 0xE6=230) |
/// | 23   | `23{DATA}\n` | Edge temperature  (×10, hex)         |
/// | 24   | `24{DATA}\n` | Power           (×10, hex)          |
/// | 25   | `25\n`       | Footswitch activated                 |
/// |26    | 26{DATA}\n | Endovonuse Pumb on          (×10, hex)              |
class SerialService {
  // ── Singleton ──────────────────────────────────────────────────────────────
  SerialService._();
  static final SerialService instance = SerialService._();

  // ── Port state ─────────────────────────────────────────────────────────────
  SerialPort? _port;
  SerialPortReader? _reader;
  StreamSubscription<Uint8List>? _readerSub;
  String? _connectedPortName;

  /// The last port opened successfully. Kept after [disconnect] so a retry
  /// can reopen it (see [reconnect]).
  String? _lastPortName;
  final StringBuffer _buffer = StringBuffer();

  // ── Public state ───────────────────────────────────────────────────────────
  bool get isConnected => _port?.isOpen ?? false;
  String? get connectedPort => _connectedPortName;

  // ── Streams ────────────────────────────────────────────────────────────────
  final _statusCtrl = StreamController<SerialConnectionStatus>.broadcast();
  Stream<SerialConnectionStatus> get statusStream => _statusCtrl.stream;

  final _dataCtrl = StreamController<SerialCommand>.broadcast();
  Stream<SerialCommand> get dataStream => _dataCtrl.stream;


  // ── Configuration ──────────────────────────────────────────────────────────
  int baudRate = 115200;

  // ── Port Discovery ─────────────────────────────────────────────────────────
  /// Returns all serial + PTY ports available on this machine.
  ///
  /// `flutter_libserialport` (via `libserialport`) only enumerates real
  /// hardware ports through the OS device manager (IOKit on macOS, udev on
  /// Linux). It intentionally skips pseudo-terminal (PTY) devices such as
  /// `/dev/ttys*`, `/dev/ptyp*`, etc., which are commonly used by serial
  /// simulators, virtual COM tools, and socat tunnels.
  ///
  /// This override merges both lists so that PTY ports appear in the dropdown.
  List<String> get availablePorts {
    final hw = SerialPort.availablePorts; // hardware / USB-serial / BT-serial
    // final pty = _scanPtyDevices();
    // Merge, preserving order: hardware first, then PTY-only entries.
    return [...hw]; //...pty.where((p) => !hw.contains(p))];
  }

  /// Scans `/dev/` for pseudo-terminal and software-serial devices.
  /// On macOS the relevant patterns are:
  ///   - `/dev/ttys*`   – slave PTYs (socat, screen, minicom targets)
  ///   - `/dev/ptyp*`   – BSD-style master PTYs
  ///   - `/dev/tty.*`   – macOS IOKit cu/tty pairs (already in hw list but
  ///                       caught here as fallback)

  /// Returns a user-friendly map of port name → description.

  // ── Connect ────────────────────────────────────────────────────────────────

  /// Returns true when [portName] is a pseudo-terminal device.
  /// PTY slaves cannot accept hardware serial port configuration (baud rate
  /// via IOKit, flow control, etc.) — applying it causes SP_ERR_FAIL (code 2).

  /// Opens the given serial port for read/write communication.
  bool connect(String portName) {
    disconnect(); // Clean up any existing connection

    try {
      _port = SerialPort(portName);

      // Open first — libserialport validates the path at this point.
      // For PTY devices we MUST open before calling config, otherwise the
      // library tries to query IOKit for a device that doesn't exist in the
      // hardware registry and returns SP_ERR_FAIL (error code 2 = ENOENT).
      if (!_port!.openReadWrite()) {
        final err = SerialPort.lastError;

        _statusCtrl.add(
          SerialConnectionStatus(
            connected: false,
            portName: portName,
            error: 'Failed to open port: $err',
          ),
        );
        _port!.dispose();
        _port = null;
        return false;
      }

      // Apply serial configuration only for real hardware ports.
      // Pseudo-terminal devices don't support IOKit-based baud rate config;
      // they inherit whatever the master side sets.

      _connectedPortName = portName;
      _lastPortName = portName;

      // Start listening
      _reader = SerialPortReader(_port!, timeout: 100);
      _readerSub = _reader!.stream.listen(
        _onData,
        onError: (e) {
          _statusCtrl.add(
            SerialConnectionStatus(
              connected: false,
              portName: portName,
              error: 'Read error: $e',
            ),
          );
        },
        cancelOnError: false,
      );

      _statusCtrl.add(
        SerialConnectionStatus(connected: true, portName: portName),
       
      );
       var config = _port!.config;

         config.setFlowControl(SerialPortFlowControl.none);
         config.dtr = SerialPortDsr.invalid;
         config.rts = SerialPortDsr.invalid;
        _port!.config = config;

      return true;
    } catch (e) {
      _statusCtrl.add(
        SerialConnectionStatus(
          connected: false,
          portName: portName,
          error: 'Connection error: $e',
        ),
      );
      _port?.dispose();
      _port = null;
      return false;
    }
  }

  /// Closes and reopens the last used port (e.g. after the cable was
  /// replugged). Returns false when there is no known port or it can't be
  /// opened.
  bool reconnect() {
    final name = _connectedPortName ?? _lastPortName;
    if (name == null) return false;
    return connect(name);
  }

  // ── Disconnect ─────────────────────────────────────────────────────────────
  void disconnect() {
    _readerSub?.cancel();
    _readerSub = null;
    _reader = null;
    _buffer.clear();

    if (_port != null) {
      if (_port!.isOpen) _port!.close();
      _port!.dispose();
      _port = null;
    }

    if (_connectedPortName != null) {
      _statusCtrl.add(
        SerialConnectionStatus(connected: false, portName: _connectedPortName),
      );
      _connectedPortName = null;
    }
  }

  // ── Hex helper ─────────────────────────────────────────────────────────────
  /// Converts [value] to uppercase hexadecimal string, zero-padded to at
  /// least 2 digits.
  /// e.g.  10 → '0A'   (not 'A')
  ///       16 → '10'
  ///      255 → 'FF'
  ///      300 → '012C'
  static String _toHex(int value) {
    final hex = value.toRadixString(16).toUpperCase();
    // Ensure minimum 2 hex digits so 10 → '0A', giving '120A' not '12A'
    return hex.length < 2 ? hex.padLeft(2, '0') : hex;
  }

  // ── Send Command ───────────────────────────────────────────────────────────
  /// Sends a command string to the device.
  /// Always prints to debug console regardless of connection state.
  bool send(String cmd) {
    log("send : $cmd");
    var command = hexToNumber(cmd).toString();
    // log("send  HEX: $command");

    var newcomd = hexToBytes(cmd);
    log(newcomd.toString());
    if (_port == null || !_port!.isOpen) return false;
    try {
      //final bytes = Uint8List.fromList();
      print(_port!.write(newcomd,));
      return true;
    } catch (_) {
     print("error truger");
      return false;
    }
  }

  

  // ── Convenience Senders ────────────────────────────────────────────────────

  /// Send `04` — device sync/reset command. Sent on: port connect, Create
  /// Ablation screen open, Active Ablation screen open, end of procedure,
  /// and Infusion Mode close.
  bool sendSync() => send('04');

  /// Send `AC` — exit command, sent when leaving Active Ablation / Infusion
  /// Mode.
  bool sendExit() => send('AC');

  // ── Request / reply ────────────────────────────────────────────────────────

  /// Sends [commands] in order (with [gap] between them, so the device sees
  /// separate commands rather than one merged byte run) and waits up to
  /// [timeout] for the device to report `page [page]`.
  ///
  /// Returns `true` only when that page reply arrives in time. Returns
  /// `false` straight away, without sending anything, when the port is not
  /// connected, and `false` when a send fails, the port disconnects while
  /// waiting, or [timeout] passes.
  ///
  /// With [repeatEvery], the last command is sent again at that interval until
  /// the wait is over.
  ///
  /// The listener is attached BEFORE the first command is written, so a
  /// fast reply cannot be missed.
  Future<bool> sendAndAwaitPage(
    List<String> commands, {
    int page = 7,
    required Duration timeout,
    Duration gap = const Duration(milliseconds: 100),
    Duration? repeatEvery,
  }) async {
    if (!isConnected) return false;

    final done = Completer<bool>();
    void finish(bool ok) {
      if (!done.isCompleted) done.complete(ok);
    }

    final dataSub = dataStream.listen((c) {
      if (c.type == SerialCommandType.page && c.value.toInt() == page) {
        finish(true);
      }
    });
    final statusSub = statusStream.listen((s) {
      if (!s.connected) finish(false);
    });
    final timer = Timer(timeout, () => finish(false));
    Timer? repeater;

    try {
      for (var i = 0; i < commands.length; i++) {
        if (i > 0) await Future.delayed(gap);
        if (done.isCompleted) break; // already answered / disconnected
        if (!send(commands[i])) {
          finish(false);
          break;
        }
      }
      if (repeatEvery != null && !done.isCompleted) {
        repeater = Timer.periodic(repeatEvery, (_) {
          if (!done.isCompleted && !send(commands.last)) finish(false);
        });
      }
      return await done.future;
    } finally {
      timer.cancel();
      repeater?.cancel();
      await dataSub.cancel();
      await statusSub.cancel();
    }
  }

  /// Send `11` — start procedure
  bool sendStartProcedure() => send('11');

  /// Send `1100` — activation screen opened in Continuous mode
  /// Send `1101` — activation screen opened in Footswitch / Endovascular mode
  bool sendActivation(bool footswitchOrEndo) =>
      send(footswitchOrEndo ? '1101' : '1100');

  /// Send `12{HEX2}` — set power in watts, value zero-padded to ≥2 hex digits
  /// e.g.  10 W → '120A'
  ///       75 W → '124B'
  ///      150 W → '1296'
  bool sendPower(int watts) => send('12${_toHex(watts)}');

  /// Send `13{HEX2}` — set timer in seconds, value zero-padded to ≥2 hex digits
  /// e.g.  10 s → '130A'
  ///       60 s → '133C'
  ///      300 s → '1312C'
  bool sendTimer(int seconds) => send('13${_toHex(seconds)}');

  /// Send `1401` / `1400` — pump ON / OFF
  bool sendPump(bool on) => send(on ? '1401' : '1400');

  /// Send `1501` / `1500` — oven ON/OFF in Continuous mode
  bool sendOvenContinuous(bool on) => send(on ? '1501' : '1500');

  /// Send `1601` / `1600` — oven ON/OFF in Footswitch/Endovorus mode
  bool sendOvenFootswitch(bool on) => send(on ? '1601' : '1600');

  /// Send `2101` — timer/cycle end signal in Footswitch/Endovorus mode.
  /// Sent when the countdown reaches zero, in place of the `1600` oven-OFF
  /// command used elsewhere.
  bool sendOvenFootswitchTimerEnd() => send('2101');

  /// Send `17{HEX2}` — set pump flow rate in Endovorus mode
  /// Value = rateL × 10 (tenths of L/min), zero-padded to ≥2 hex digits
  /// e.g. 1.0 L/min → 10 → '170A'
  ///      5.0 L/min → 50 → '1732'
  bool sendPumpFlowRate(double rateL) {
    final raw = (rateL).round();
    return send('17${_toHex(raw)}');
  }

  /// Send `18{HEX2}` — set infusion flow rate (value in L/min × 10, encoded as hex)
  /// e.g. 1.0 L/min → 10 → '180A'
  bool sendInfusionFlowRate(double rateL) {
    final raw = (rateL).round();
    // decimal value of 18 is 24
    return send('18${_toHex(raw)}');
    // return send('24${raw}');
  }

  // ── Incoming Data Parser ───────────────────────────────────────────────────
  void _onData(Uint8List data) {
    try {
      final chunk = String.fromCharCodes(data);
      _buffer.write(chunk);
      final hex = data.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');
      final text = chunk.replaceAll(_noiseRegex, '.');
      log("RAW : $hex | $text");

      while (true) {
        final content = _buffer.toString();

        final ffIdx = content.indexOf('ÿÿÿ');
        final nlIdx = content.indexOf('\n');

        int endIdx;
        int termLen;
        if (ffIdx != -1 && (nlIdx == -1 || ffIdx < nlIdx)) {
          endIdx = ffIdx;
          termLen = 3;
        } else if (nlIdx != -1) {
          endIdx = nlIdx;
          termLen = 1;
        } else {
          break; // no complete message yet — wait for more bytes
        }

        final line = content.substring(0, endIdx).trim();
        _buffer.clear();
        _buffer.write(content.substring(endIdx + termLen));

        if (line.isEmpty) continue;
        log("GET : $line");
        try {
          _parseLine(line);
        } catch (e, st) {
          log("Serial parse error for line '$line': $e", stackTrace: st);
          _dataCtrl.add(
            SerialCommand(
              type: SerialCommandType.unknown,
              value: 0,
              raw: 'PARSE ERROR: $e (line="$line")',
            ),
          );
        }
      }

      // A page reply whose terminator was lost or corrupted would otherwise
      // sit in the buffer forever.
      final pending = _buffer.toString();
      final page = pageFrom(pending);
      if (page == 7) {
        _buffer.clear();
        _emitPage(page!, pending);
      }
    } catch (e, st) {
      log("Serial receive error: $e", stackTrace: st);
      _buffer.clear(); // drop whatever partial data caused the failure
      _dataCtrl.add(
        SerialCommand(
          type: SerialCommandType.unknown,
          value: 0,
          raw: 'RECEIVE ERROR: $e',
        ),
      );
    }
  }

  /// `page 7` anywhere in the text: any case, with up to 4 non-digit
  /// characters (space, `=`, noise) before the number.
  static final _pageRegex = RegExp(
    r'p\s*a\s*g\s*e[^0-9]{0,4}(\d+)',
    caseSensitive: false,
  );

  /// Anything outside printable ASCII, i.e. line noise.
  static final _noiseRegex = RegExp(r'[^\x20-\x7E]');

  /// The page number reported in [text], or null when there is none. Noise
  /// around or inside the message is ignored.
  static int? pageFrom(String text) {
    // Binary Nextion "current page id" reply: 0x66 <pageId> FF FF FF.
    if (text.length >= 2 && text.codeUnitAt(text.length - 2) == 0x66) {
      final id = text.codeUnitAt(text.length - 1);
      if (id < 0x20) return id;
    }
    final match = _pageRegex.firstMatch(text.replaceAll(_noiseRegex, ''));
    return match == null ? null : int.tryParse(match.group(1)!);
  }

  void _emitPage(int page, String raw) {
    _dataCtrl.add(
      SerialCommand(
        type: SerialCommandType.page,
        value: page.toDouble(),
        raw: raw,
      ),
    );
  }

  void _parseLine(String line) {
    print(line);

    // ── Page change ─────────────────────────────────────────────────────────
    final page = pageFrom(line);
    if (page != null) {
      _emitPage(page, line);
      return;
    }

    // ── Current (Nextion-style) protocol ────────────────────────────────────
    // n1.val=<int> → power (direct value, no scaling), e.g. n1.val=150 = 150 W
    // n2.val=<int> → shaft temperature (direct value, °C)
    // n3.val=<int> → edge temperature (direct value, °C)
    // tm0.en=1/0   → footswitch level signal: 1 = pressed/held, 0 = released
    if (line.startsWith('n1.val=')) {
      final v = int.tryParse(line.substring('n1.val='.length).trim());
      if (v != null) {
        _dataCtrl.add(
          SerialCommand(
            type: SerialCommandType.voltage,
            value: v.toDouble(),
            raw: line,
          ),
        );
        return;
      }
    }

    if (line.startsWith('n2.val=')) {
      final v = int.tryParse(line.substring('n2.val='.length).trim());
      if (v != null) {
        _dataCtrl.add(
          SerialCommand(
            type: SerialCommandType.shaftTemp,
            value: v.toDouble(),
            raw: line,
          ),
        );
        return;
      }
    }

    if (line.startsWith('n3.val=')) {
      final v = int.tryParse(line.substring('n3.val='.length).trim());
      if (v != null) {
        _dataCtrl.add(
          SerialCommand(
            type: SerialCommandType.edgeTemp,
            value: v.toDouble(),
            raw: line,
          ),
        );
        return;
      }
    }

    if (line.startsWith('tm0.en=')) {
      final v = int.tryParse(line.substring('tm0.en='.length).trim());
      if (v != null) {
        _dataCtrl.add(
          SerialCommand(
            type: SerialCommandType.footswitch,
            // Level signal: 1 = pressed/held, 0 = released. Any non-zero
            // value is treated as "pressed" so the app stays robust to
            // stray values from the panel.
            value: v == 0 ? 0.0 : 1.0,
            raw: line,
          ),
        );
        return;
      }
    }

    // ── Legacy hex protocol (fallback for older firmware) ──────────────────
    // Command 25 — footswitch (exact match, no data payload)
    if (line == '25') {
      _dataCtrl.add(
        const SerialCommand(
          type: SerialCommandType.footswitch,
          value: 1.0,
          raw: '25',
        ),
      );
      return;
    }

    // Commands 22xx, 23xx, 24xx — sensor data
    if (line.length >= 3) {
      final prefix = line.substring(0, 2);
      final dataStr = line.substring(2);
      // Device sends sensor readings as hex text (matching the hex-based
      // outgoing protocol, see _toHex/hexToBytes above) — e.g. "22FF" means
      // raw hex FF (255), not decimal 255. Parsing this as decimal silently
      // fails (returns null) whenever the value contains A-F, so no data
      // event is emitted and the live graph never updates for that sample.
      final rawVal = int.tryParse(dataStr, radix: 16);

      if (rawVal != null) {
        switch (prefix) {
          case '22':
            _dataCtrl.add(
              SerialCommand(
                type: SerialCommandType.shaftTemp,
                value: rawVal / 10.0,
                raw: line, // unparsed line, e.g. for temporary debug display
              ),
            );
            return;
          case '23':
            _dataCtrl.add(
              SerialCommand(
                type: SerialCommandType.edgeTemp,
                value: rawVal / 10.0,
                raw: line,
              ),
            );
            return;
          case '24':
            _dataCtrl.add(
              SerialCommand(
                type: SerialCommandType.voltage,
                value: rawVal / 10.0,
                raw: line,
              ),
            );
            return;
        }
      }
    }

    // Unknown command — emit as raw for debugging
    _dataCtrl.add(
      SerialCommand(type: SerialCommandType.unknown, value: 0, raw: line),
    );
  }

  // ── Cleanup ────────────────────────────────────────────────────────────────
  void dispose() {
    disconnect();
    _statusCtrl.close();
    _dataCtrl.close();
  }

  void sendShaftTemp(int v) {
    send("27${_toHex(v)}");
  }

  void sendEdgeTemp(int v) {
    send("28${_toHex(v)}");
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Data Models
// ─────────────────────────────────────────────────────────────────────────────

/// The type of data received from the device.
enum SerialCommandType {
  shaftTemp, // n2.val (legacy: 22)
  edgeTemp, // n3.val (legacy: 23)
  voltage, // n1.val — power (legacy: 24)
  footswitch, // tm0.en — level signal, value 1.0=pressed / 0.0=released (legacy: 25)
  page, // `page N` — device switched to page N (value = N)
  unknown,
}

/// A parsed incoming command from the device.
class SerialCommand {
  final SerialCommandType type;
  final double value;
  final String? raw;
  const SerialCommand({required this.type, required this.value, this.raw});

  @override
  String toString() =>
      'SerialCommand($type, $value${raw != null ? ', raw=$raw' : ''})';
}

/// Connection status event.
class SerialConnectionStatus {
  final bool connected;
  final String? portName;
  final String? error;
  const SerialConnectionStatus({
    required this.connected,
    this.portName,
    this.error,
  });
}

// String hexToString(String hex) {
//   // Strip common prefixes/whitespace, just in case
//   final cleanHex = hex.replaceAll(RegExp(r'\s+'), '').replaceAll('0x', '');

//   if (cleanHex.length % 2 != 0) {
//     throw FormatException('Invalid hex string: odd length');
//   }

//   final bytes = <int>[];
//   for (int i = 0; i < cleanHex.length; i += 2) {
//     final byteHex = cleanHex.substring(i, i + 2);
//     bytes.add(int.parse(byteHex, radix: 16));
//   }

//   return utf8.decode(bytes);
// }

int hexToNumber(String hex) {
  final cleanHex = hex.trim().replaceAll('0x', '').replaceAll('0X', '');
  return int.parse(cleanHex, radix: 16);
}

Uint8List hexToBytes(String hex) {
  // Remove spaces if present
  hex = hex.replaceAll(' ', '').toUpperCase();

  if (hex.length.isOdd) {
    throw Exception('Hex string must have an even number of characters');
  }

  final bytes = <int>[];

  for (int i = 0; i < hex.length; i += 2) {
    bytes.add(int.parse(hex.substring(i, i + 2), radix: 16));
  }

  return Uint8List.fromList(bytes);
}
