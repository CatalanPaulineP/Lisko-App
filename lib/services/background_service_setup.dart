import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:flutter_app/services/local_storage_service.dart';
import 'package:flutter_app/services/cor_parser_service.dart';
import 'package:flutter_app/services/notification_service.dart';
import 'package:flutter_app/services/sms_alert_service.dart';

Future<void> initializeBackgroundService() async {
  final service = FlutterBackgroundService();

  await service.configure(
    androidConfiguration: AndroidConfiguration(
      onStart: onStart,
      autoStart: false,
      autoStartOnBoot: false,
      isForegroundMode: true,
      notificationChannelId: 'lisko_foreground',
      initialNotificationTitle: 'LisKo Safety',
      initialNotificationContent: 'Monitoring commute schedules...',
      foregroundServiceNotificationId: 888,
      foregroundServiceTypes: [
        AndroidForegroundType.location,
        AndroidForegroundType.dataSync,
      ],
    ),
    iosConfiguration: IosConfiguration(
      autoStart: false,
      onForeground: onStart,
      onBackground: onIosBackground,
    ),
  );

  await service.startService();
}

@pragma('vm:entry-point')
bool onIosBackground(ServiceInstance service) {
  return true;
}

@pragma('vm:entry-point')
void onStart(ServiceInstance service) async {
  // Initialize notifications for this background isolate
  await NotificationService().initializeForBackgroundService();

  if (service is AndroidServiceInstance) {
    service.on('setAsForeground').listen((event) {
      service.setAsForegroundService();
    });
    service.on('setAsBackground').listen((event) {
      service.setAsBackgroundService();
    });
  }

  service.on('stopService').listen((event) {
    service.stopSelf();
  });

  service.on('checkProactiveNow').listen((event) {
    debugPrint('[LisKo-BG] Immediate proactive check requested via event.');
    _checkProactiveSuggestions();
  });

  // 1. Suggestion Logic (Every 5 mins)
  Timer.periodic(const Duration(minutes: 5), (timer) async {
    _checkProactiveSuggestions();
  });

  // 2. SMS Retry Queue (Every 2 mins)
  Timer.periodic(const Duration(minutes: 2), (timer) async {
    await SmsAlertService().processRetryQueue();
  });

  // Initial checks
  _checkProactiveSuggestions();
}

/// Force an immediate check for proactive suggestions.
/// Exported so UI can trigger it after schedule updates.
Future<void> triggerProactiveCheck() async {
  await _checkProactiveSuggestions();
}

Future<void> _checkProactiveSuggestions() async {
  try {
    const storage = LocalStorageService();

    // Check Silent Hours
    if (await storage.isSilentHoursEnabled()) {
      final now = DateTime.now();
      final startStr = await storage.readSilentHoursStart();
      final endStr = await storage.readSilentHoursEnd();

      final sParts = startStr.split(':');
      final eParts = endStr.split(':');

      final start = DateTime(now.year, now.month, now.day, int.parse(sParts[0]), int.parse(sParts[1]));
      var end = DateTime(now.year, now.month, now.day, int.parse(eParts[0]), int.parse(eParts[1]));

      // Handle overnight window (e.g., 23:00 to 07:00)
      if (end.isBefore(start)) {
        if (now.isAfter(start)) {
          end = end.add(const Duration(days: 1));
        } else {
          // If now is before start, check if it's currently between midnight and end
          final startPrev = start.subtract(const Duration(days: 1));
          if (now.isAfter(startPrev) && now.isBefore(end)) {
            debugPrint('[LisKo-BG] Silent hours active (overnight). Suppressing suggestions.');
            return;
          }
        }
      }

      if (now.isAfter(start) && now.isBefore(end)) {
        debugPrint('[LisKo-BG] Silent hours active. Suppressing suggestions.');
        return;
      }
    }

    final schedule = await storage.readCorSchedule();
    if (schedule == null) return;

    final today = CorParserService.getTodayDay();
    final daySchedule = schedule.firstWhere(
      (s) => s.day == today,
      orElse: () => DailySchedule(day: today, isOffDay: true),
    );

    if (daySchedule.isOffDay ||
        daySchedule.startTime == null ||
        daySchedule.endTime == null) {
      return;
    }

    final now = DateTime.now();
    final partsStart = daySchedule.startTime!.split(':');
    final partsEnd = daySchedule.endTime!.split(':');

    final classStart = DateTime(
      now.year,
      now.month,
      now.day,
      int.parse(partsStart[0]),
      int.parse(partsStart[1]),
    );
    final classEnd = DateTime(
      now.year,
      now.month,
      now.day,
      int.parse(partsEnd[0]),
      int.parse(partsEnd[1]),
    );

    // 1. Morning Commute Suggestion (60 mins before class)
    final morningTrigger = classStart.subtract(const Duration(minutes: 60));
    if (now.isAfter(morningTrigger) && now.isBefore(classStart)) {
      final slotId = '${today}_morning';
      if (!(await storage.wasSuggestionTriggeredToday(slotId))) {
        await NotificationService().showCommuteSuggestion(
          title: 'Morning Commute',
          body: 'Your first class starts at ${daySchedule.startTime}. Start your trip now?',
          payload: 'commute:Campus',
        );
        await storage.markSuggestionTriggeredToday(slotId);
      }
    }

    // 2. Evening Commute Suggestion (15 mins after class)
    final eveningTrigger = classEnd.add(const Duration(minutes: 15));
    final eveningWindowEnd = eveningTrigger.add(const Duration(hours: 1));
    if (now.isAfter(eveningTrigger) && now.isBefore(eveningWindowEnd)) {
      final slotId = '${today}_evening';
      if (!(await storage.wasSuggestionTriggeredToday(slotId))) {
        await NotificationService().showCommuteSuggestion(
          title: 'Going Home?',
          body: 'Your classes have ended. Start your trip home?',
          payload: 'commute:Home',
        );
        await storage.markSuggestionTriggeredToday(slotId);
      }
    }

    // 3. Class Window Started / Reminder
    // Trigger within first 15 mins of class starting
    final classWindowEnd = classStart.add(const Duration(minutes: 15));
    if (now.isAfter(classStart) && now.isBefore(classWindowEnd)) {
      final slotId = '${today}_reminder';
      if (!(await storage.wasSuggestionTriggeredToday(slotId))) {
        await NotificationService().showCommuteSuggestion(
          title: 'Class Started',
          body: 'Your ${daySchedule.day} class window (${daySchedule.startTime} - ${daySchedule.endTime}) is now active.',
          payload: 'class_reminder',
          actionLabel: 'Setup Trip',
          actionId: kNotifActionSetupTrip,
        );
        await storage.markSuggestionTriggeredToday(slotId);
      }
    }
  } catch (e) {
    debugPrint('[LisKo-BG] Error checking proactive suggestions: $e');
  }
}
