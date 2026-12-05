import 'dart:async';
import 'package:flutter/material.dart';
import 'package:vibration/vibration.dart';
import '../constants/app_colors.dart';

/// Explicit terminal dispatch status displayed by [EmergencyAlertScreen].
enum EmergencyDispatchUiStatus {
  /// Confirmed SMS dispatch request succeeded for at least one trusted contact.
  sent,

  /// Confirmed SMS dispatch failure (no contacts dispatched or error occurred).
  failed,

  /// Dispatch result was not received within the UI wait window.
  statusUnavailable,
}

/// Outcome of a delegated cancellation request to Background Service.
enum EmergencyCancelUiOutcome {
  /// Background Service explicitly confirmed cancellation (`sosCancelled`).
  cancelled,

  /// Background Service already passed the commit point (`sosCancelRejected`).
  rejectedDispatchStarted,

  /// Cancellation acknowledgment did not arrive within the UI wait window.
  statusUnavailable,
}

class EmergencyAlertScreen extends StatefulWidget {
  const EmergencyAlertScreen({
    super.key,
    required this.onExecute,
    required this.onCancel,
    this.isManualSos = true,
    this.onExtend,
    this.immediateExecute = false,
    this.skipCompletionDelay = false,
    this.initialCountdownSeconds,
    this.expiresAtMs,
    this.nowProvider,
    this.onExecuteWithResult,
    this.onCancelWithResult,
  });

  final Future<void> Function() onExecute;
  final VoidCallback onCancel;
  final bool isManualSos;
  final VoidCallback? onExtend;
  final bool immediateExecute;
  final bool skipCompletionDelay;

  /// Optional synchronized starting seconds for background-owned countdowns.
  final int? initialCountdownSeconds;

  /// Optional absolute wall-clock expiry timestamp (ms since epoch) used in
  /// notification delegate mode so background pauses/resumes never replay a
  /// stale 5-second countdown.
  final int? expiresAtMs;

  /// Optional clock provider for deterministic deadline testing.
  final DateTime Function()? nowProvider;

  /// Optional result-aware execution callback used by notification delegate mode.
  /// When provided, the UI displays success ONLY on [EmergencyDispatchUiStatus.sent].
  final Future<EmergencyDispatchUiStatus> Function()? onExecuteWithResult;

  /// Optional result-aware cancel callback used by notification delegate mode.
  final Future<EmergencyCancelUiOutcome> Function()? onCancelWithResult;

  @override
  State<EmergencyAlertScreen> createState() => _EmergencyAlertScreenState();
}

class _EmergencyAlertScreenState extends State<EmergencyAlertScreen>
    with WidgetsBindingObserver {
  late int countdown;
  Timer? _timer;
  bool _executing = false;
  bool _cancelling = false;
  bool _done = false;
  EmergencyDispatchUiStatus? _dispatchStatus;
  String? _neutralStatusMessage;

  int _computeRemainingFromDeadline() {
    final nowMs = (widget.nowProvider ?? DateTime.now)().millisecondsSinceEpoch;
    final diffMs = widget.expiresAtMs! - nowMs;
    if (diffMs <= 0) return 0;
    return (diffMs / 1000).ceil();
  }

  @override
  void initState() {
    final defaultSeconds = widget.isManualSos ? 5 : 90;
    if (widget.immediateExecute) {
      countdown = 0;
    } else if (widget.expiresAtMs != null) {
      countdown = _computeRemainingFromDeadline();
    } else {
      final configuredSeconds = widget.initialCountdownSeconds ?? defaultSeconds;
      countdown = configuredSeconds < 0 ? 0 : configuredSeconds;
    }
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.immediateExecute || countdown == 0) {
      Future.microtask(() {
        if (mounted) _executeAlert();
      });
    } else {
      _startCountdown();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        widget.expiresAtMs != null &&
        !_executing &&
        !_cancelling &&
        !_done) {
      _syncCountdownToDeadline();
    }
  }

  void _syncCountdownToDeadline() {
    if (!mounted || widget.expiresAtMs == null) return;
    final remaining = _computeRemainingFromDeadline();
    if (remaining <= 0) {
      _timer?.cancel();
      Vibration.cancel();
      _executeAlert();
    } else if (remaining != countdown) {
      setState(() => countdown = remaining);
    }
  }

  void _startCountdown() {
    _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) return;
      if (widget.expiresAtMs != null) {
        _syncCountdownToDeadline();
        return;
      }
      if (countdown > 0) {
        setState(() => countdown--);
        if (countdown == 0) {
          _timer?.cancel();
          Vibration.cancel();
          _executeAlert();
        }
      }
    });
  }

  Future<void> _executeAlert() async {
    if (_executing || _done) return;
    setState(() {
      countdown = 0;
      _executing = true;
      _cancelling = false;
    });

    EmergencyDispatchUiStatus resolvedStatus = EmergencyDispatchUiStatus.sent;
    if (widget.onExecuteWithResult != null) {
      try {
        resolvedStatus = await widget.onExecuteWithResult!();
      } catch (_) {
        resolvedStatus = EmergencyDispatchUiStatus.failed;
      }
    } else {
      await widget.onExecute();
    }

    if (mounted) {
      setState(() {
        _executing = false;
        _done = true;
        _dispatchStatus = resolvedStatus;
      });
      if (!widget.skipCompletionDelay) {
        Future.delayed(const Duration(seconds: 2), () {
          if (mounted && Navigator.of(context).canPop()) {
            Navigator.of(
              context,
            ).pop(resolvedStatus == EmergencyDispatchUiStatus.sent);
          }
        });
      }
    }
  }

  Future<void> _cancel() async {
    if (_cancelling || _executing || _done) return;
    _timer?.cancel();
    Vibration.cancel();

    if (widget.onCancelWithResult != null) {
      setState(() {
        _cancelling = true;
      });
      final outcome = await widget.onCancelWithResult!();
      if (!mounted) return;

      switch (outcome) {
        case EmergencyCancelUiOutcome.cancelled:
          if (Navigator.of(context).canPop()) {
            Navigator.pop(context, false);
          }
          return;
        case EmergencyCancelUiOutcome.rejectedDispatchStarted:
          // Dispatch already committed: transition directly to awaiting result.
          await _executeAlert();
          return;
        case EmergencyCancelUiOutcome.statusUnavailable:
          setState(() {
            _cancelling = false;
            _done = true;
            _dispatchStatus = EmergencyDispatchUiStatus.statusUnavailable;
            _neutralStatusMessage =
                'Cancellation Requested\nCheck Notifications for Status';
          });
          if (!widget.skipCompletionDelay) {
            Future.delayed(const Duration(seconds: 2), () {
              if (mounted && Navigator.of(context).canPop()) {
                Navigator.of(context).pop(null);
              }
            });
          }
          return;
      }
    }

    widget.onCancel();
    if (mounted && Navigator.of(context).canPop()) {
      Navigator.pop(context, false);
    }
  }

  IconData _resolveHeaderIcon() {
    if (!_done) return Icons.warning_rounded;
    switch (_dispatchStatus) {
      case EmergencyDispatchUiStatus.sent:
        return Icons.check_rounded;
      case EmergencyDispatchUiStatus.failed:
        return Icons.error_outline_rounded;
      case EmergencyDispatchUiStatus.statusUnavailable:
        return Icons.info_outline_rounded;
      case null:
        return Icons.check_rounded;
    }
  }

  String _resolveStatusSubtitle() {
    if (_neutralStatusMessage != null) return _neutralStatusMessage!;
    if (_cancelling) return 'Cancelling Alert...';
    if (_executing) return 'Sending Alert...';
    if (!_done) return 'Sending Alert\nLocation Shared\nSMS Sent';
    switch (_dispatchStatus) {
      case EmergencyDispatchUiStatus.sent:
        return 'SMS Sent & Location Shared';
      case EmergencyDispatchUiStatus.failed:
        return 'Failed to Send Emergency SMS';
      case EmergencyDispatchUiStatus.statusUnavailable:
        return 'Alert Status Unavailable\nCheck Notifications';
      case null:
        return 'SMS Sent & Location Shared';
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    Vibration.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.primary,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24.0, vertical: 40.0),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              const Spacer(),
              Container(
                width: 100,
                height: 100,
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(50),
                ),
                child: Icon(
                  _resolveHeaderIcon(),
                  size: 50,
                  color: AppColors.primary,
                ),
              ),
              const SizedBox(height: 32),
              Text(
                widget.isManualSos ? 'Manual SOS Triggered' : 'Inactivity Safety Alert',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 32,
                  fontWeight: FontWeight.w800,
                  color: Colors.white,
                ),
              ),
              const SizedBox(height: 12),
              Text(
                _resolveStatusSubtitle(),
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w600,
                  color: Colors.white70,
                  height: 1.4,
                ),
              ),
              const Spacer(),
              if (!_done && !_executing && !_cancelling) ...[
                const Text(
                  'ALERTING CONTACTS IN',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 14,
                    letterSpacing: 1.2,
                    fontWeight: FontWeight.w800,
                    color: Colors.white70,
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  '$countdown',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 72,
                    fontWeight: FontWeight.w800,
                    color: Colors.white,
                  ),
                ),
                const Spacer(),
              ],
              if (_executing || _cancelling)
                const CircularProgressIndicator(color: Colors.white),
              const Spacer(),
              if (!_done && !_executing && !_cancelling)
                if (widget.isManualSos)
                  SizedBox(
                    width: double.infinity,
                    height: 56,
                    child: ElevatedButton(
                      onPressed: _cancel,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.white,
                        foregroundColor: AppColors.primary,
                        elevation: 0,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                      ),
                      child: const Text('Cancel', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
                    ),
                  )
                else
                  Column(
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: ElevatedButton(
                              onPressed: _cancel, // I'm Safe
                              style: ElevatedButton.styleFrom(
                                backgroundColor: AppColors.success,
                                foregroundColor: Colors.white,
                                padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 4),
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                              ),
                              child: const FittedBox(child: Text("I'm Safe", style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold))),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: ElevatedButton(
                              onPressed: () {
                                widget.onExtend?.call();
                                Navigator.pop(context);
                              },
                              style: ElevatedButton.styleFrom(
                                backgroundColor: Colors.white24,
                                foregroundColor: Colors.white,
                                padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 4),
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                              ),
                              child: const FittedBox(child: Text("+15 mins", style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold))),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      SizedBox(
                        width: double.infinity,
                        child: ElevatedButton(
                          onPressed: () {
                            _timer?.cancel();
                            Vibration.cancel();
                            _executeAlert();
                          },
                          style: ElevatedButton.styleFrom(
                            backgroundColor: Colors.white,
                            foregroundColor: AppColors.primary,
                            padding: const EdgeInsets.symmetric(vertical: 16),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                          ),
                          child: const Text("Need Help / SOS", style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                        ),
                      ),
                    ],
                  ),
            ],
          ),
        ),
      ),
    );
  }
}

