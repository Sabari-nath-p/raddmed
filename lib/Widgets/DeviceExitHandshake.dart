import 'dart:async';

import 'package:flutter/material.dart';
import 'package:raddmed/Services/SerialService.dart';

/// Called with a log message and a level ('info', 'success', 'warning',
/// 'error') so the calling screen can add it to its own log.
typedef HandshakeLogger = void Function(String message, String level);

/// How long the device has to reply `page 7` after the exit command `AC`.
const kExitTimeout = Duration(seconds: 5);

/// How often `AC` is sent again while waiting for `page 7`.
const kExitRepeatInterval = Duration(milliseconds: 200);

/// Pause before `04`, so the device sees it as a separate command from `AC`
/// even when the `page 7` reply arrives at once.
const kExitSyncDelay = Duration(milliseconds: 500);

/// The page the device reports when it is back on its idle screen.
const kExitConfirmPage = 7;

/// The device handshake used to leave the Active Ablation screen and to close
/// Infusion Mode. Returns once the caller may leave.
///
/// Port connected: send `AC` every 200 ms until `page 7` arrives (at most 5 s),
/// pause briefly, then send `04`; leave whether or not the reply came, so the user is never stuck
/// on the screen. Port not connected: leave without sending anything.
///
/// A blocking "Exiting..." dialog is shown during the wait.
Future<void> runDeviceExitHandshake(
  BuildContext context, {
  HandshakeLogger? log,
}) async {
  final serial = SerialService.instance;
  void l(String msg, [String level = 'info']) => log?.call(msg, level);

  if (!serial.isConnected) {
    l('Exited without device confirmation (port not connected).', 'warning');
    return;
  }
  if (!context.mounted) return;

  l('Serial: Sent EXIT (AC), waiting for PAGE $kExitConfirmPage...');
  await _withWaitingDialog(context, 'Exiting... waiting for device', () async {
    final ok = await serial.sendAndAwaitPage(
      const ['AC'],
      page: kExitConfirmPage,
      timeout: kExitTimeout,
      repeatEvery: kExitRepeatInterval,
    );
    l(
      ok
          ? 'Device confirmed PAGE $kExitConfirmPage after exit.'
          : 'No PAGE $kExitConfirmPage within ${kExitTimeout.inSeconds} s '
                'after exit. Leaving anyway.',
      ok ? 'success' : 'error',
    );
    await Future.delayed(kExitSyncDelay);
    if (serial.sendSync()) l('Serial: Sent SYNC (04).');
  });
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
