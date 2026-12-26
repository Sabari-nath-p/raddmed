import 'dart:async';

import 'package:flutter/material.dart';
import 'package:raddmed/Services/SerialService.dart';

/// Called with a log message and a level ('info', 'success', 'warning',
/// 'error') so the calling screen can add it to its own log.
typedef HandshakeLogger = void Function(String message, String level);

/// How long the device has to reply `page 7` after `04`.
const kExitSyncTimeout = Duration(seconds: 4);

/// How long the device has to reply `page 7` after the forced exit `AC`.
const kExitForceTimeout = Duration(seconds: 5);

/// The page the device reports when it is back on its idle screen.
const kExitConfirmPage = 7;

enum _ErrorChoice { retry, exit }

/// The device handshake used to leave the Active Ablation screen and to close
/// Infusion Mode. Returns once the caller may leave.
///
/// 1. Port connected: send `04` and wait up to 4 s for `page 7`.
///    The reply arrives → done.
/// 2. No reply, or the port is not connected (then nothing is sent) → show a
///    "Connection Error" dialog with **Retry** and **Exit**.
///    - Retry → reopen the last used port, then start again at step 1.
///    - Exit  → if connected, send `AC`, wait up to 5 s for `page 7`, then
///      send `04`; then leave, whether or not the reply came, so the user
///      is never stuck on the screen. If not connected, leave without
///      sending anything.
///
/// A blocking "Waiting for device…" dialog is shown during every wait.
Future<void> runDeviceExitHandshake(
  BuildContext context, {
  HandshakeLogger? log,
}) async {
  final serial = SerialService.instance;
  void l(String msg, [String level = 'info']) => log?.call(msg, level);

  while (true) {
    if (!context.mounted) return;
    if (serial.isConnected) {
      l('Serial: Sent SYNC (04), waiting for PAGE 7...');
      final ok = await _withWaitingDialog(
        context,
        'Waiting for device confirmation...',
        () => serial.sendAndAwaitPage(
          const ['04'],
          page: kExitConfirmPage,
          timeout: kExitSyncTimeout,
        ),
      );
      if (ok) {
        l('Device confirmed PAGE $kExitConfirmPage.', 'success');
        return;
      }
      l(
        'No PAGE $kExitConfirmPage from device within '
        '${kExitSyncTimeout.inSeconds} s.',
        'error',
      );
    } else {
      l('Device not connected: 04 not sent.', 'error');
    }

    if (!context.mounted) return;
    final choice = await _showConnectionError(
      context,
      connected: serial.isConnected,
    );
    if (choice == _ErrorChoice.retry) {
      // Reopen the port first (the cable may have been replugged), then
      // run the handshake again from step 1.
      final reopened = serial.reconnect();
      l(
        reopened
            ? 'Reconnected to ${serial.connectedPort}. Retrying device handshake.'
            : 'Could not reconnect to the port. Retrying device handshake.',
        reopened ? 'success' : 'warning',
      );
      continue;
    }

    // ── Exit ──────────────────────────────────────────────────────────────
    if (!serial.isConnected) {
      l('Exited without device confirmation (port not connected).', 'warning');
      return;
    }
    l('Serial: Sent EXIT (AC), waiting for PAGE 7...', 'warning');
    if (!context.mounted) return;
    final ok = await _withWaitingDialog(
      context,
      'Exiting... waiting for device',
      () => serial.sendAndAwaitPage(
        const ['AC'],
        page: kExitConfirmPage,
        timeout: kExitForceTimeout,
      ),
    );
    l(
      ok
          ? 'Device confirmed PAGE $kExitConfirmPage after exit.'
          : 'No PAGE $kExitConfirmPage within ${kExitForceTimeout.inSeconds} s '
                'after exit. Leaving anyway.',
      ok ? 'success' : 'error',
    );
    // `04` goes out only after the wait for `AC` is over.
    if (serial.sendSync()) l('Serial: Sent SYNC (04).');
    return;
  }
}

/// Shows a blocking progress dialog while [task] runs, then removes it.
Future<T> _withWaitingDialog<T>(
  BuildContext context,
  String message,
  Future<T> Function() task,
) async {
  if (!context.mounted) return task();
  final nav = Navigator.of(context, rootNavigator: true);
  final route = DialogRoute<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => PopScope(
      canPop: false,
      child: AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        content: Row(
          children: [
            const SizedBox(
              width: 22,
              height: 22,
              child: CircularProgressIndicator(strokeWidth: 2.5),
            ),
            const SizedBox(width: 16),
            Flexible(
              child: Text(
                message,
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    ),
  );
  unawaited(nav.push(route));
  try {
    return await task();
  } finally {
    if (route.isActive) nav.removeRoute(route);
  }
}

Future<_ErrorChoice> _showConnectionError(
  BuildContext context, {
  required bool connected,
}) async {
  const red = Color(0xFFE3192B);
  const subText = Color(0xFF8A96A8);
  const navy = Color(0xFF0D1B2A);

  final choice = await showDialog<_ErrorChoice>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => PopScope(
      canPop: false,
      child: AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        title: const Row(
          children: [
            Icon(Icons.portable_wifi_off_rounded, color: red),
            SizedBox(width: 8),
            Text(
              'Connection Error',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
            ),
          ],
        ),
        content: Text(
          connected
              ? 'The device did not confirm (PAGE $kExitConfirmPage) within '
                    '${kExitSyncTimeout.inSeconds} seconds.\n\n'
                    'Retry to send the sync command again, or Exit to force '
                    'the device out of this mode.'
              : 'The device is not connected, so no command was sent.\n\n'
                    'Reconnect the port and Retry, or Exit without device '
                    'confirmation.',
          style: const TextStyle(fontSize: 13, color: subText),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, _ErrorChoice.exit),
            child: const Text(
              'Exit',
              style: TextStyle(color: navy, fontWeight: FontWeight.w700),
            ),
          ),
          ElevatedButton.icon(
            onPressed: () => Navigator.pop(ctx, _ErrorChoice.retry),
            icon: const Icon(Icons.refresh_rounded, color: Colors.white),
            label: const Text(
              'Retry',
              style: TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.w700,
              ),
            ),
            style: ElevatedButton.styleFrom(
              backgroundColor: red,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
              ),
            ),
          ),
        ],
      ),
    ),
  );
  return choice ?? _ErrorChoice.retry;
}
