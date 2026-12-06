// ==============================================================================
// Lisko Mobile Safety Application - Parent Account Management Screen
// File: lib/screens/parent_account_screen.dart
//
// Role & Architectural Context:
// Interactive UI flow allowing students to view/save student information,
// generate single-use linking codes via Cloud Functions, listen in real time
// for incoming parent/guardian linking requests, approve/reject requests,
// and manage up to five active parent/guardian connections.
//
// ISO/IEC 25010 Software Quality Standards Alignment:
// - Security: All mutations go exclusively through verified Cloud Functions
//   (`createLinkingCode`, `approveLinkingRequest`, `rejectLinkingRequest`,
//   `unlinkParent`, `upsertStudentProfile`). No direct client Firestore writes.
// - Usability (Visual Continuity & Operability): Standard LisKo UI components,
//   typography, and card layouts providing intuitive navigation.
// ==============================================================================

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';

import '../constants/app_colors.dart';
import '../services/student_linking_service.dart';
import '../services/student_profile_service.dart';

String _formatDateTime(DateTime? dt) {
  if (dt == null) return 'Not available';
  const months = <String>[
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  final local = dt.toLocal();
  final month = months[local.month - 1];
  final hour12 = local.hour == 0
      ? 12
      : (local.hour > 12 ? local.hour - 12 : local.hour);
  final minute = local.minute.toString().padLeft(2, '0');
  final period = local.hour >= 12 ? 'PM' : 'AM';
  return '$month ${local.day}, ${local.year} · $hour12:$minute $period';
}

String _formatCountdown(Duration remaining) {
  final totalSeconds = remaining.inSeconds < 0 ? 0 : remaining.inSeconds;
  final minutes = totalSeconds ~/ 60;
  final seconds = totalSeconds % 60;
  return '${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
}

/// Screen for managing student information and parent / guardian account connections.
class ParentAccountScreen extends StatefulWidget {
  const ParentAccountScreen({
    super.key,
    this.profileService,
    this.linkingService,
    @visibleForTesting this.initialIsLinkedForTesting,
  });

  final StudentProfileService? profileService;
  final StudentLinkingService? linkingService;
  final bool? initialIsLinkedForTesting;

  @override
  State<ParentAccountScreen> createState() => _ParentAccountScreenState();
}

class _ParentAccountScreenState extends State<ParentAccountScreen> {
  late final StudentProfileService _profileService =
      widget.profileService ?? StudentProfileService();
  late final StudentLinkingService _linkingService =
      widget.linkingService ?? StudentLinkingService();
  final TextEditingController _nameController = TextEditingController();

  bool _isStudentNameSaved = false;
  String _savedStudentName = '';
  StudentProfileData? _confirmedProfile;

  bool _isLoadingProfile = true;
  bool _isSaving = false;
  bool _isEditingLinkedName = false;
  bool _isNavigatingToCode = false;
  bool _isOfflineCachedDisplay = false;
  String? _errorMessage;
  String? _successMessage;

  // Real-time relationship state
  StreamSubscription<StudentLinksSnapshot>? _linksSub;
  StreamSubscription<StudentDocSnapshot>? _studentDocSub;
  Timer? _expiryTicker;

  StudentLinksSnapshot _linksSnapshot = const StudentLinksSnapshot(links: []);
  List<String> _docActiveParentUids = const [];
  bool _linksFromCache = false;
  bool _docFromCache = false;
  String? _linksStreamError;
  String? _linkingActionError;
  String? _unlinkingPairId;

  @override
  void initState() {
    super.initState();
    _loadProfile();
    _startRealtimeListeners();
    _expiryTicker = Timer.periodic(const Duration(seconds: 15), (_) {
      if (mounted && _linksSnapshot.links.any((l) => l.status == AccountLinkStatus.pending)) {
        setState(() {});
      }
    });
  }

  @override
  void dispose() {
    _expiryTicker?.cancel();
    _linksSub?.cancel();
    _studentDocSub?.cancel();
    _nameController.dispose();
    super.dispose();
  }

  void _startRealtimeListeners() {
    _linksSub?.cancel();
    _linksSub = _linkingService.watchAccountLinks().listen(
      (snapshot) {
        if (!mounted) return;
        setState(() {
          _linksSnapshot = snapshot;
          _linksFromCache = snapshot.isFromCache;
          _linksStreamError = null;
        });
      },
      onError: (Object error) {
        if (!mounted) return;
        setState(() {
          _linksStreamError =
              'Unable to sync parent/guardian connections right now.';
        });
      },
    );

    _studentDocSub?.cancel();
    _studentDocSub = _linkingService.watchStudentDocument().listen(
      (docSnap) {
        if (!mounted) return;
        setState(() {
          _docFromCache = docSnap.isFromCache;
          _docActiveParentUids = docSnap.activeParentUids;
        });
      },
      onError: (_) {
        // Non-fatal: profile load and account_links stream remain primary.
      },
    );
  }

  Future<void> _refreshLinksFromServer() async {
    final refreshed = await _linkingService.refreshLinksFromServer();
    if (!mounted || refreshed == null) return;
    setState(() {
      _linksSnapshot = refreshed;
      _linksFromCache = refreshed.isFromCache;
      _linksStreamError = null;
    });
  }

  Future<void> _loadProfile() async {
    setState(() {
      _isLoadingProfile = true;
      _errorMessage = null;
    });

    final result = await _profileService.loadProfile();
    if (!mounted) return;

    setState(() {
      _isLoadingProfile = false;
      if (result.isServerConfirmed && result.profile != null) {
        _confirmedProfile = result.profile;
        _savedStudentName = result.profile!.fullName;
        _nameController.text = result.profile!.fullName;
        _isStudentNameSaved = true;
        _isOfflineCachedDisplay = false;
        _errorMessage = null;
      } else if (result.isOfflineFallback && result.profile != null) {
        _confirmedProfile = null;
        _savedStudentName = '';
        _nameController.text = result.profile!.fullName;
        _isStudentNameSaved = false;
        _isOfflineCachedDisplay = true;
        _errorMessage =
            result.errorMessage ??
            'Internet access is required to verify or save your profile and generate a linking code.';
      } else {
        _confirmedProfile = null;
        _savedStudentName = '';
        _isStudentNameSaved = false;
        _isOfflineCachedDisplay = false;
        _errorMessage = result.errorMessage;
      }
    });
  }

  DateTime get _now => _linkingService.now();

  List<AccountLinkRecord> get _activeLinks => _linksSnapshot.activeLinks;

  List<AccountLinkRecord> get _pendingLinks =>
      _linksSnapshot.pendingLinksAt(_now);

  List<AccountLinkRecord> get _inactiveLinks =>
      _linksSnapshot.inactiveLinksAt(_now);

  int get _activeParentCount {
    final fromLinks = _activeLinks.length;
    final fromDoc = _docActiveParentUids.length;
    final fromProfile = _confirmedProfile?.activeParentUids.length ?? 0;
    return math.max(fromLinks, math.max(fromDoc, fromProfile));
  }

  bool get _hasActiveParents {
    if (widget.initialIsLinkedForTesting == true) return true;
    return _activeParentCount > 0;
  }

  bool get _isAtMaxParents => _activeParentCount >= kMaxActiveParentsPerStudent;

  bool get _isOffline =>
      _isOfflineCachedDisplay || _linksFromCache || _docFromCache;

  bool get _canSave =>
      !_isLoadingProfile &&
      !_isSaving &&
      _nameController.text.trim().isNotEmpty;

  bool get _canGenerateCode =>
      !_isLoadingProfile &&
      !_isSaving &&
      !_isNavigatingToCode &&
      !_isOffline &&
      !_isAtMaxParents &&
      _isStudentNameSaved &&
      StudentProfileService.canGenerateLinkingCode(
        confirmedProfile: _confirmedProfile,
        currentInputText: _nameController.text,
      );

  Future<void> _handleSaveInformation() async {
    if (_isSaving) return;

    final rawInput = _nameController.text;
    final validationError = StudentProfileService.validateFullName(rawInput);
    if (validationError != null) {
      setState(() {
        _errorMessage = validationError;
        _successMessage = null;
      });
      return;
    }

    setState(() {
      _isSaving = true;
      _errorMessage = null;
      _successMessage = null;
    });

    final result = await _profileService.saveProfile(
      fullName: rawInput,
      existingActiveParentUids: _docActiveParentUids.isNotEmpty
          ? _docActiveParentUids
          : (_confirmedProfile?.activeParentUids ?? const []),
      existingCreatedAt: _confirmedProfile?.createdAt,
    );

    if (!mounted) return;

    setState(() {
      _isSaving = false;
      if (result.isSuccess && result.profile != null) {
        _confirmedProfile = result.profile;
        _savedStudentName = result.profile!.fullName;
        _nameController.text = result.profile!.fullName;
        _isStudentNameSaved = true;
        _isOfflineCachedDisplay = false;
        _isEditingLinkedName = false;
        _errorMessage = null;
        _successMessage = 'Student information saved successfully.';
      } else {
        _isStudentNameSaved = StudentProfileService.canGenerateLinkingCode(
          confirmedProfile: _confirmedProfile,
          currentInputText: _nameController.text,
        );
        _errorMessage =
            result.errorMessage ??
            'Could not save your profile right now. Please try again.';
        _successMessage = null;
      }
    });
  }

  Future<void> _handleGenerateLinkingCode() async {
    if (_isNavigatingToCode) return;
    if (_isOffline) {
      setState(() {
        _linkingActionError =
            'Internet access is required to generate a linking code.';
      });
      return;
    }
    if (_isAtMaxParents) {
      setState(() {
        _linkingActionError =
            'Maximum of $kMaxActiveParentsPerStudent active parents/guardians reached.';
      });
      return;
    }
    if (!_canGenerateCode ||
        _confirmedProfile == null ||
        !_confirmedProfile!.isServerConfirmed ||
        _confirmedProfile!.studentUid.isEmpty) {
      setState(() {
        _errorMessage =
            'Please save and confirm your Student Full Name before generating a linking code.';
      });
      return;
    }

    setState(() {
      _isNavigatingToCode = true;
      _linkingActionError = null;
    });

    try {
      await Navigator.push<void>(
        context,
        MaterialPageRoute(
          builder: (context) => YourLinkingCodeScreen(
            studentName: _confirmedProfile!.fullName,
            linkingService: _linkingService,
            initialPendingPairIds: _pendingLinks.map((l) => l.pairId).toSet(),
          ),
        ),
      );
      if (mounted) {
        await _refreshLinksFromServer();
      }
    } finally {
      if (mounted) {
        setState(() {
          _isNavigatingToCode = false;
        });
      }
    }
  }

  Future<void> _openPendingRequest(AccountLinkRecord link) async {
    if (_isOffline) {
      setState(() {
        _linkingActionError =
            'Internet access is required to review and respond to linking requests.';
      });
      return;
    }

    setState(() => _linkingActionError = null);

    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (context) => LinkingRequestScreen(
          link: link,
          studentName: _confirmedProfile?.fullName ?? _savedStudentName,
          linkingService: _linkingService,
          isOffline: _isOffline,
        ),
      ),
    );
    if (mounted) {
      await _refreshLinksFromServer();
    }
  }

  Future<void> _confirmAndUnlink(AccountLinkRecord link) async {
    if (_unlinkingPairId != null || _linkingService.isPairActionInFlight(link.pairId)) {
      return;
    }
    if (_isOffline) {
      setState(() {
        _linkingActionError =
            'Internet access is required to unlink a parent or guardian.';
      });
      return;
    }

    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        backgroundColor: Colors.white,
        title: Text(
          'Unlink Parent / Guardian?',
          style: GoogleFonts.plusJakartaSans(
            fontSize: 18,
            fontWeight: FontWeight.w800,
            color: AppColors.header,
          ),
        ),
        content: Text(
          'Are you sure you want to unlink ${link.displayParentName}? They will no longer receive your trip updates or emergency alerts. Your past trip and emergency records will be preserved.',
          style: GoogleFonts.plusJakartaSans(
            fontSize: 13.5,
            fontWeight: FontWeight.w500,
            color: AppColors.body,
            height: 1.45,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(
              'Cancel',
              style: GoogleFonts.plusJakartaSans(
                fontWeight: FontWeight.w700,
                color: AppColors.header,
              ),
            ),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            style: FilledButton.styleFrom(backgroundColor: AppColors.primary),
            child: Text(
              'Unlink',
              style: GoogleFonts.plusJakartaSans(fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) return;

    setState(() {
      _unlinkingPairId = link.pairId;
      _linkingActionError = null;
    });

    final result = await _linkingService.unlinkParent(pairId: link.pairId);
    if (!mounted) return;

    if (result.wasTimeout) {
      await _refreshLinksFromServer();
      if (!mounted) return;
    }

    setState(() {
      _unlinkingPairId = null;
      if (result.isSuccess) {
        _linkingActionError = null;
      } else {
        _linkingActionError =
            result.errorMessage ??
            'Could not unlink right now. Please try again.';
      }
    });

    if (result.isSuccess) {
      await _refreshLinksFromServer();
      if (!mounted) return;
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '${link.displayParentName} has been unlinked.',
            style: GoogleFonts.plusJakartaSans(
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
          backgroundColor: AppColors.header,
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  void _startEditingLinkedName() {
    setState(() {
      _nameController.text = _confirmedProfile?.fullName ?? _savedStudentName;
      _isEditingLinkedName = true;
      _errorMessage = null;
      _successMessage = null;
    });
  }

  void _cancelEditingLinkedName() {
    setState(() {
      _nameController.text = _confirmedProfile?.fullName ?? _savedStudentName;
      _isEditingLinkedName = false;
      _errorMessage = null;
    });
  }

  BoxDecoration _cardDecoration() {
    return BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(16),
      border: Border.all(color: AppColors.border),
      boxShadow: const [
        BoxShadow(
          color: Color(0x0A000000),
          blurRadius: 10,
          offset: Offset(0, 2),
        ),
      ],
    );
  }

  AppBar _buildAppBar() {
    return AppBar(
      backgroundColor: Colors.white,
      elevation: 0,
      scrolledUnderElevation: 0,
      leadingWidth: 56,
      leading: Padding(
        padding: const EdgeInsets.only(left: 16),
        child: Center(
          child: Material(
            color: AppColors.canvas,
            shape: const CircleBorder(),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () => Navigator.pop(context),
              child: Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: AppColors.border),
                ),
                child: const Icon(
                  Icons.arrow_back_rounded,
                  color: AppColors.header,
                  size: 20,
                ),
              ),
            ),
          ),
        ),
      ),
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            'Parent / Guardian Account',
            style: GoogleFonts.plusJakartaSans(
              fontSize: 18,
              fontWeight: FontWeight.w800,
              color: AppColors.header,
            ),
          ),
          if (_hasActiveParents) ...[
            const SizedBox(height: 2),
            Text(
              'Manage your connections',
              style: GoogleFonts.plusJakartaSans(
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
                color: AppColors.body,
              ),
            ),
          ],
        ],
      ),
      bottom: const PreferredSize(
        preferredSize: Size.fromHeight(1),
        child: Divider(height: 1, thickness: 1, color: AppColors.border),
      ),
    );
  }

  Widget _buildOfflineBanner() {
    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFFFEF3C7),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFFDE68A)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(
            Icons.wifi_off_rounded,
            color: Color(0xFFD97706),
            size: 18,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'Showing cached data. Internet access is required to generate linking codes or change parent/guardian connections.',
              style: GoogleFonts.plusJakartaSans(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: const Color(0xFF92400E),
                height: 1.35,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPendingRequestsSection() {
    final pending = _pendingLinks;
    if (pending.isEmpty) return const SizedBox.shrink();

    return Column(
      children: [
        Container(
          decoration: _cardDecoration(),
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Text(
                      'Pending Linking Requests',
                      style: GoogleFonts.plusJakartaSans(
                        fontSize: 16,
                        fontWeight: FontWeight.w800,
                        color: AppColors.header,
                      ),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFEF3C7),
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: const Color(0xFFFDE68A)),
                    ),
                    child: Text(
                      '${pending.length} Pending',
                      style: GoogleFonts.plusJakartaSans(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: const Color(0xFFD97706),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              for (var i = 0; i < pending.length; i++) ...[
                _buildPendingRequestTile(pending[i]),
                if (i < pending.length - 1) const SizedBox(height: 12),
              ],
            ],
          ),
        ),
        const SizedBox(height: 20),
      ],
    );
  }

  Widget _buildPendingRequestTile(AccountLinkRecord link) {
    final remaining = link.expiresAt?.difference(_now);
    final subtitleParts = <String>[
      if (link.parentRelationship != null) link.parentRelationship!,
      if (remaining != null && !remaining.isNegative)
        'Expires in ${_formatCountdown(remaining)}'
      else
        'Pending approval',
    ];

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.canvas,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFFDE68A)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: const BoxDecoration(
                  color: AppColors.header,
                  shape: BoxShape.circle,
                ),
                alignment: Alignment.center,
                child: Text(
                  link.initials,
                  style: GoogleFonts.plusJakartaSans(
                    fontSize: 14,
                    fontWeight: FontWeight.w800,
                    color: Colors.white,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      link.displayParentName,
                      style: GoogleFonts.plusJakartaSans(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w800,
                        color: AppColors.header,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitleParts.join(' · '),
                      style: GoogleFonts.plusJakartaSans(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: const Color(0xFFD97706),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: _isOffline ? null : () => _openPendingRequest(link),
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.primary,
                disabledBackgroundColor: AppColors.primary.withValues(alpha: 0.4),
                padding: const EdgeInsets.symmetric(vertical: 11),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
              child: Text(
                'Review Request',
                style: GoogleFonts.plusJakartaSans(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildActiveParentCard(AccountLinkRecord link) {
    final isUnlinking = _unlinkingPairId == link.pairId;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.canvas,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        children: [
          Row(
            children: [
              Container(
                width: 42,
                height: 42,
                decoration: const BoxDecoration(
                  color: AppColors.successContainer,
                  shape: BoxShape.circle,
                ),
                alignment: Alignment.center,
                child: Text(
                  link.initials,
                  style: GoogleFonts.plusJakartaSans(
                    fontSize: 15,
                    fontWeight: FontWeight.w800,
                    color: AppColors.successText,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      link.displayParentName,
                      style: GoogleFonts.plusJakartaSans(
                        fontSize: 15,
                        fontWeight: FontWeight.w800,
                        color: AppColors.header,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      link.parentRelationship != null
                          ? '${link.parentRelationship} · Connected'
                          : 'Connected to $_savedStudentName',
                      style: GoogleFonts.plusJakartaSans(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                        color: AppColors.body,
                      ),
                    ),
                  ],
                ),
              ),
              const Icon(
                Icons.verified_user_rounded,
                color: AppColors.success,
                size: 22,
              ),
            ],
          ),
          const Divider(height: 20, thickness: 1, color: AppColors.border),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                'Date linked',
                style: GoogleFonts.plusJakartaSans(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: AppColors.body,
                ),
              ),
              Text(
                _formatDateTime(link.approvedAt ?? link.updatedAt),
                style: GoogleFonts.plusJakartaSans(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: AppColors.header,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: isUnlinking
                      ? null
                      : () {
                          Navigator.push<void>(
                            context,
                            MaterialPageRoute(
                              builder: (context) => ConnectionDetailsScreen(
                                link: link,
                              ),
                            ),
                          );
                        },
                  icon: const Icon(Icons.info_outline_rounded, size: 16),
                  label: Text(
                    'Details',
                    style: GoogleFonts.plusJakartaSans(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: (isUnlinking || _isOffline || _unlinkingPairId != null)
                      ? null
                      : () => _confirmAndUnlink(link),
                  icon: isUnlinking
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: AppColors.primary,
                          ),
                        )
                      : const Icon(
                          Icons.link_off_rounded,
                          color: AppColors.primary,
                          size: 16,
                        ),
                  label: Text(
                    isUnlinking ? 'Unlinking...' : 'Unlink',
                    style: GoogleFonts.plusJakartaSans(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: AppColors.primary,
                    ),
                  ),
                  style: OutlinedButton.styleFrom(
                    side: BorderSide(
                      color: AppColors.primary.withValues(alpha: 0.4),
                    ),
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildInactiveHistorySection() {
    final inactive = _inactiveLinks;
    if (inactive.isEmpty) return const SizedBox.shrink();

    return Column(
      children: [
        const SizedBox(height: 20),
        Container(
          decoration: _cardDecoration(),
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Past & Expired Requests',
                style: GoogleFonts.plusJakartaSans(
                  fontSize: 15,
                  fontWeight: FontWeight.w800,
                  color: AppColors.header,
                ),
              ),
              const SizedBox(height: 12),
              for (var i = 0; i < inactive.length; i++) ...[
                _buildInactiveTile(inactive[i]),
                if (i < inactive.length - 1)
                  const Divider(height: 16, thickness: 1, color: AppColors.border),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildInactiveTile(AccountLinkRecord link) {
    final displayStatus = link.displayStatusAt(_now);
    final (String label, Color bg, Color fg) = switch (displayStatus) {
      AccountLinkStatus.rejected => (
        'Rejected',
        const Color(0xFFFEF2F2),
        AppColors.primary,
      ),
      AccountLinkStatus.expired => (
        'Expired',
        const Color(0xFFFEF3C7),
        const Color(0xFFD97706),
      ),
      AccountLinkStatus.unlinked => (
        'Unlinked',
        AppColors.canvas,
        AppColors.body,
      ),
      _ => ('Inactive', AppColors.canvas, AppColors.body),
    };

    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                link.displayParentName,
                style: GoogleFonts.plusJakartaSans(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w700,
                  color: AppColors.header,
                ),
              ),
              if (link.parentRelationship != null)
                Text(
                  link.parentRelationship!,
                  style: GoogleFonts.plusJakartaSans(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: AppColors.body,
                  ),
                ),
            ],
          ),
        ),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: AppColors.border),
          ),
          child: Text(
            label,
            style: GoogleFonts.plusJakartaSans(
              fontSize: 11.5,
              fontWeight: FontWeight.w700,
              color: fg,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildGenerateCodeCard({required bool hasActive}) {
    return Container(
      decoration: _cardDecoration(),
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: Text(
                  hasActive
                      ? 'Add Another Parent / Guardian'
                      : 'Parent / Guardian Account',
                  softWrap: true,
                  style: GoogleFonts.plusJakartaSans(
                    fontSize: 16,
                    fontWeight: FontWeight.w800,
                    color: AppColors.header,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 4,
                ),
                decoration: BoxDecoration(
                  color: AppColors.canvas,
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: AppColors.border),
                ),
                child: Text(
                  hasActive
                      ? '$_activeParentCount / $kMaxActiveParentsPerStudent Active'
                      : '• Not Linked',
                  style: GoogleFonts.plusJakartaSans(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: AppColors.body,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Text(
            _isAtMaxParents
                ? 'You have reached the maximum of $kMaxActiveParentsPerStudent active parents or guardians. Unlink an existing connection before adding another.'
                : 'Connect your parent / guardian\'s LisKo account to receive trip updates and emergency response notifications.',
            style: GoogleFonts.plusJakartaSans(
              fontSize: 13,
              fontWeight: FontWeight.w500,
              color: AppColors.body,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 20),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: _canGenerateCode ? _handleGenerateLinkingCode : null,
              icon: const Icon(Icons.pin_rounded, size: 18),
              label: Text(
                'Generate Linking Code',
                style: GoogleFonts.plusJakartaSans(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.primary,
                disabledBackgroundColor: AppColors.primary.withValues(alpha: 0.4),
                disabledForegroundColor: Colors.white.withValues(alpha: 0.7),
                padding: const EdgeInsets.symmetric(vertical: 14),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
            ),
          ),
          const SizedBox(height: 16),
          if (!_isStudentNameSaved)
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: AppColors.canvas,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: AppColors.border),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(
                    Icons.info_outline_rounded,
                    color: AppColors.body,
                    size: 18,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Save your required student information before generating a linking code.',
                      style: GoogleFonts.plusJakartaSans(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: AppColors.body,
                        height: 1.35,
                      ),
                    ),
                  ),
                ],
              ),
            )
          else if (!_isAtMaxParents)
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: AppColors.header,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(
                    Icons.info_outline_rounded,
                    color: Colors.white,
                    size: 18,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Student information saved successfully. You will need to approve their request before the accounts are connected.',
                      style: GoogleFonts.plusJakartaSans(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: Colors.white,
                        height: 1.35,
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final activeLinks = _activeLinks;

    return Scaffold(
      backgroundColor: AppColors.canvas,
      appBar: _buildAppBar(),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_isOffline) _buildOfflineBanner(),
              if (_linksStreamError != null || _linkingActionError != null) ...[
                Container(
                  margin: const EdgeInsets.only(bottom: 16),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: const Color(0xFFFEF2F2),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: const Color(0xFFFCA5A5)),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Icon(
                        Icons.error_outline_rounded,
                        color: AppColors.primary,
                        size: 18,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _linkingActionError ?? _linksStreamError!,
                          style: GoogleFonts.plusJakartaSans(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: AppColors.primary,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              if (!_hasActiveParents) ...[
                // --- UNLINKED STATE: Card 1 — Student Information ---
                Container(
                  decoration: _cardDecoration(),
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Container(
                            width: 38,
                            height: 38,
                            decoration: BoxDecoration(
                              color: const Color(0xFFFFDAD8),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: const Center(
                              child: Icon(
                                Icons.person_rounded,
                                color: AppColors.primary,
                                size: 20,
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Text(
                            'Student Information',
                            style: GoogleFonts.plusJakartaSans(
                              fontSize: 16,
                              fontWeight: FontWeight.w800,
                              color: AppColors.header,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      Text(
                        'Enter your information so your parent or guardian can identify your account after you approve their connection.',
                        style: GoogleFonts.plusJakartaSans(
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                          color: AppColors.body,
                          height: 1.4,
                        ),
                      ),
                      const SizedBox(height: 18),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            'Full Name',
                            style: GoogleFonts.plusJakartaSans(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w700,
                              color: AppColors.header,
                            ),
                          ),
                          Text(
                            'Required',
                            style: GoogleFonts.plusJakartaSans(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: AppColors.primary,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      TextField(
                        controller: _nameController,
                        enabled: !_isLoadingProfile && !_isSaving,
                        autofocus: false,
                        onChanged: (val) {
                          setState(() {
                            _errorMessage = null;
                            _successMessage = null;
                            _isStudentNameSaved =
                                StudentProfileService.canGenerateLinkingCode(
                                  confirmedProfile: _confirmedProfile,
                                  currentInputText: val,
                                );
                          });
                        },
                        decoration: InputDecoration(
                          hintText: 'Juan Dela Cruz',
                          hintStyle: GoogleFonts.plusJakartaSans(
                            color: const Color(0xFF94A3B8),
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                          ),
                          filled: true,
                          fillColor: AppColors.canvas,
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 14,
                          ),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: const BorderSide(color: AppColors.border),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: const BorderSide(color: AppColors.border),
                          ),
                          focusedBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: const BorderSide(color: AppColors.primary),
                          ),
                        ),
                        style: GoogleFonts.plusJakartaSans(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: AppColors.header,
                        ),
                      ),
                      const SizedBox(height: 16),
                      Text(
                        'School',
                        style: GoogleFonts.plusJakartaSans(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                          color: AppColors.header,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 14,
                        ),
                        decoration: BoxDecoration(
                          color: AppColors.canvas,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: AppColors.border),
                        ),
                        child: Row(
                          children: [
                            const Icon(
                              Icons.school_rounded,
                              color: AppColors.body,
                              size: 20,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                'Polytechnic University of the Philippines – Santa Maria',
                                style: GoogleFonts.plusJakartaSans(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                  color: AppColors.header,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            const Icon(
                              Icons.lock_outline_rounded,
                              color: Color(0xFF94A3B8),
                              size: 18,
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        'Prefilled and cannot be edited.',
                        style: GoogleFonts.plusJakartaSans(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: AppColors.body,
                        ),
                      ),
                      const SizedBox(height: 20),
                      if (_isLoadingProfile)
                        const Padding(
                          padding: EdgeInsets.only(bottom: 12),
                          child: Row(
                            children: [
                              SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: AppColors.primary,
                                ),
                              ),
                              SizedBox(width: 8),
                              Text('Loading saved student profile...'),
                            ],
                          ),
                        ),
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton.icon(
                          onPressed: _canSave ? _handleSaveInformation : null,
                          icon: _isSaving
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: Colors.white,
                                  ),
                                )
                              : const Icon(Icons.save_rounded, size: 18),
                          label: Text(
                            _isSaving
                                ? 'Saving...'
                                : _isOfflineCachedDisplay
                                    ? 'Retry Save to Server'
                                    : 'Save Information',
                            style: GoogleFonts.plusJakartaSans(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          style: FilledButton.styleFrom(
                            backgroundColor: AppColors.primary,
                            disabledBackgroundColor:
                                AppColors.primary.withValues(alpha: 0.4),
                            disabledForegroundColor:
                                Colors.white.withValues(alpha: 0.7),
                            padding: const EdgeInsets.symmetric(vertical: 14),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                        ),
                      ),
                      if (_errorMessage != null) ...[
                        const SizedBox(height: 10),
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Icon(
                              Icons.error_outline_rounded,
                              color: AppColors.primary,
                              size: 16,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                _errorMessage!,
                                style: GoogleFonts.plusJakartaSans(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                  color: AppColors.primary,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                      if (_isStudentNameSaved && _errorMessage == null) ...[
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            const Icon(
                              Icons.check_circle_rounded,
                              color: AppColors.success,
                              size: 16,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                _successMessage ??
                                    'Student information saved successfully.',
                                style: GoogleFonts.plusJakartaSans(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                  color: AppColors.successText,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 20),
                _buildPendingRequestsSection(),
                _buildGenerateCodeCard(hasActive: false),
              ] else ...[
                // --- CONNECTED / LINKED STATE: Card 1 — Student Information ---
                Container(
                  decoration: _cardDecoration(),
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Container(
                            width: 38,
                            height: 38,
                            decoration: BoxDecoration(
                              color: const Color(0xFFFFDAD8),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: const Center(
                              child: Icon(
                                Icons.person_rounded,
                                color: AppColors.primary,
                                size: 20,
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              'Student Information',
                              style: GoogleFonts.plusJakartaSans(
                                fontSize: 16,
                                fontWeight: FontWeight.w800,
                                color: AppColors.header,
                              ),
                            ),
                          ),
                          if (!_isEditingLinkedName)
                            TextButton.icon(
                              onPressed: _isSaving ? null : _startEditingLinkedName,
                              icon: const Icon(
                                Icons.edit_rounded,
                                size: 16,
                                color: AppColors.primary,
                              ),
                              label: Text(
                                'Edit',
                                style: GoogleFonts.plusJakartaSans(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w700,
                                  color: AppColors.primary,
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 16),
                      if (_isEditingLinkedName) ...[
                        TextField(
                          controller: _nameController,
                          enabled: !_isSaving,
                          decoration: InputDecoration(
                            labelText: 'Full Name',
                            hintText: 'Juan Dela Cruz',
                            filled: true,
                            fillColor: AppColors.canvas,
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 14,
                            ),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(12),
                              borderSide: const BorderSide(color: AppColors.border),
                            ),
                            enabledBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(12),
                              borderSide: const BorderSide(color: AppColors.border),
                            ),
                            focusedBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(12),
                              borderSide: const BorderSide(color: AppColors.primary),
                            ),
                          ),
                          style: GoogleFonts.plusJakartaSans(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: AppColors.header,
                          ),
                          onChanged: (_) {
                            setState(() {
                              _errorMessage = null;
                            });
                          },
                        ),
                        if (_errorMessage != null) ...[
                          const SizedBox(height: 8),
                          Text(
                            _errorMessage!,
                            style: GoogleFonts.plusJakartaSans(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: AppColors.primary,
                            ),
                          ),
                        ],
                        const SizedBox(height: 12),
                        Row(
                          children: [
                            Expanded(
                              child: OutlinedButton(
                                onPressed:
                                    _isSaving ? null : _cancelEditingLinkedName,
                                style: OutlinedButton.styleFrom(
                                  padding: const EdgeInsets.symmetric(vertical: 12),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                ),
                                child: Text(
                                  'Cancel',
                                  style: GoogleFonts.plusJakartaSans(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w700,
                                    color: AppColors.header,
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: FilledButton(
                                onPressed:
                                    _isSaving ? null : _handleSaveInformation,
                                style: FilledButton.styleFrom(
                                  backgroundColor: AppColors.primary,
                                  padding: const EdgeInsets.symmetric(vertical: 12),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                ),
                                child: _isSaving
                                    ? const SizedBox(
                                        width: 16,
                                        height: 16,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                          color: Colors.white,
                                        ),
                                      )
                                    : Text(
                                        'Save Changes',
                                        style: GoogleFonts.plusJakartaSans(
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 14),
                      ],
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: AppColors.canvas,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: AppColors.border),
                        ),
                        child: Column(
                          children: [
                            Row(
                              children: [
                                const Icon(
                                  Icons.badge_outlined,
                                  color: AppColors.body,
                                  size: 18,
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        'Full Name',
                                        style: GoogleFonts.plusJakartaSans(
                                          fontSize: 11.5,
                                          fontWeight: FontWeight.w600,
                                          color: AppColors.body,
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        _confirmedProfile?.fullName ??
                                            (_savedStudentName.isEmpty
                                                ? 'Not set'
                                                : _savedStudentName),
                                        style: GoogleFonts.plusJakartaSans(
                                          fontSize: 14,
                                          fontWeight: FontWeight.w700,
                                          color: AppColors.header,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                            const Divider(
                              height: 20,
                              thickness: 1,
                              color: AppColors.border,
                            ),
                            Row(
                              children: [
                                const Icon(
                                  Icons.school_rounded,
                                  color: AppColors.body,
                                  size: 18,
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        'School',
                                        style: GoogleFonts.plusJakartaSans(
                                          fontSize: 11.5,
                                          fontWeight: FontWeight.w600,
                                          color: AppColors.body,
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        'Polytechnic University of the Philippines – Santa Maria',
                                        style: GoogleFonts.plusJakartaSans(
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w700,
                                          color: AppColors.header,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      if (_successMessage != null && !_isEditingLinkedName) ...[
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            const Icon(
                              Icons.check_circle_rounded,
                              color: AppColors.success,
                              size: 16,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                _successMessage!,
                                style: GoogleFonts.plusJakartaSans(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                  color: AppColors.successText,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 20),

                _buildPendingRequestsSection(),

                // Card 2 — Linked Parent / Guardian(s)
                Container(
                  decoration: _cardDecoration(),
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Linked Parent / Guardian',
                                  style: GoogleFonts.plusJakartaSans(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w800,
                                    color: AppColors.header,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  '$_activeParentCount of $kMaxActiveParentsPerStudent active connections',
                                  style: GoogleFonts.plusJakartaSans(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w500,
                                    color: AppColors.body,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              color: AppColors.successContainer,
                              borderRadius: BorderRadius.circular(20),
                              border: Border.all(
                                color: AppColors.success.withValues(alpha: 0.3),
                              ),
                            ),
                            child: Text(
                              '• Connected',
                              style: GoogleFonts.plusJakartaSans(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: AppColors.successText,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 16),
                      if (activeLinks.isNotEmpty)
                        for (var i = 0; i < activeLinks.length; i++) ...[
                          _buildActiveParentCard(activeLinks[i]),
                          if (i < activeLinks.length - 1)
                            const SizedBox(height: 12),
                        ]
                      else
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(14),
                          decoration: BoxDecoration(
                            color: AppColors.canvas,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: AppColors.border),
                          ),
                          child: Text(
                            '$_activeParentCount active parent/guardian connection(s) synced with your account.',
                            style: GoogleFonts.plusJakartaSans(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: AppColors.header,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 20),

                // Allow generating additional linking codes while below 5 active parents
                _buildGenerateCodeCard(hasActive: true),
              ],
              _buildInactiveHistorySection(),
            ],
          ),
        ),
      ),
    );
  }
}

// ==============================================================================
// 2. Your Linking Code Screen (Real Cloud Function + Backend Expiry + Live Watch)
// ==============================================================================
class YourLinkingCodeScreen extends StatefulWidget {
  const YourLinkingCodeScreen({
    super.key,
    required this.studentName,
    required this.linkingService,
    this.initialPendingPairIds = const <String>{},
  });

  final String studentName;
  final StudentLinkingService linkingService;
  final Set<String> initialPendingPairIds;

  @override
  State<YourLinkingCodeScreen> createState() => _YourLinkingCodeScreenState();
}

class _YourLinkingCodeScreenState extends State<YourLinkingCodeScreen> {
  LinkingCodeData? _codeData;
  bool _isGenerating = false;
  String? _errorMessage;
  Timer? _countdownTimer;
  Duration _remaining = Duration.zero;

  StreamSubscription<StudentLinksSnapshot>? _linksSub;
  AccountLinkRecord? _arrivedRequest;
  bool _isFromCache = false;

  @override
  void initState() {
    super.initState();
    _generateCode();
    _listenForIncomingRequests();
  }

  @override
  void dispose() {
    _countdownTimer?.cancel();
    _linksSub?.cancel();
    super.dispose();
  }

  void _listenForIncomingRequests() {
    _linksSub = widget.linkingService.watchAccountLinks().listen((snapshot) {
      if (!mounted) return;
      final now = widget.linkingService.now();
      final pending = snapshot.pendingLinksAt(now);
      AccountLinkRecord? newest;
      for (final link in pending) {
        if (!widget.initialPendingPairIds.contains(link.pairId)) {
          newest = link;
          break;
        }
      }
      setState(() {
        _isFromCache = snapshot.isFromCache;
        _arrivedRequest = newest ?? (pending.isNotEmpty ? pending.first : null);
      });
    });
  }

  Future<void> _generateCode() async {
    if (_isGenerating) return;
    _countdownTimer?.cancel();

    setState(() {
      _isGenerating = true;
      _errorMessage = null;
      _codeData = null;
      _remaining = Duration.zero;
    });

    final result = await widget.linkingService.createLinkingCode();
    if (!mounted) return;

    if (result.isSuccess && result.codeData != null) {
      final codeData = result.codeData!;
      final remaining = codeData.remainingAt(widget.linkingService.now());
      setState(() {
        _isGenerating = false;
        _codeData = codeData;
        _remaining = remaining;
        _errorMessage = null;
      });
      _startCountdownTimer();
    } else {
      setState(() {
        _isGenerating = false;
        _codeData = null;
        _remaining = Duration.zero;
        _errorMessage =
            result.errorMessage ??
            'Could not generate a linking code right now. Please try again.';
      });
    }
  }

  void _startCountdownTimer() {
    _countdownTimer?.cancel();
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted || _codeData == null) {
        timer.cancel();
        return;
      }
      final rem = _codeData!.remainingAt(widget.linkingService.now());
      setState(() {
        _remaining = rem;
      });
      if (rem <= Duration.zero) {
        timer.cancel();
      }
    });
  }

  bool get _isCodeValid =>
      _codeData != null && !_codeData!.isExpiredAt(widget.linkingService.now());

  String get _formattedDisplayCode {
    final raw = _codeData?.code ?? '------';
    return raw.split('').join(' ');
  }

  void _handleCopyCode() {
    final code = _codeData?.code;
    if (!_isCodeValid || code == null) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Code has expired. Generate a new code to continue.',
            style: GoogleFonts.plusJakartaSans(
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
          backgroundColor: AppColors.primary,
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }

    Clipboard.setData(ClipboardData(text: code));
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          'Code copied ($code)',
          style: GoogleFonts.plusJakartaSans(
            fontSize: 13,
            fontWeight: FontWeight.w600,
          ),
        ),
        backgroundColor: AppColors.header,
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  void _openArrivedRequest(AccountLinkRecord link) {
    Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (context) => LinkingRequestScreen(
          link: link,
          studentName: widget.studentName,
          linkingService: widget.linkingService,
          isOffline: _isFromCache,
        ),
      ),
    );
  }

  BoxDecoration _cardDecoration() {
    return BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(16),
      border: Border.all(color: AppColors.border),
      boxShadow: const [
        BoxShadow(
          color: Color(0x0A000000),
          blurRadius: 10,
          offset: Offset(0, 2),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.canvas,
      appBar: AppBar(
        backgroundColor: Colors.white,
        elevation: 0,
        scrolledUnderElevation: 0,
        leadingWidth: 56,
        leading: Padding(
          padding: const EdgeInsets.only(left: 16),
          child: Center(
            child: Material(
              color: AppColors.canvas,
              shape: const CircleBorder(),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: () => Navigator.pop(context),
                child: Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: AppColors.border),
                  ),
                  child: const Icon(
                    Icons.arrow_back_rounded,
                    color: AppColors.header,
                    size: 20,
                  ),
                ),
              ),
            ),
          ),
        ),
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Your Linking Code',
              style: GoogleFonts.plusJakartaSans(
                fontSize: 18,
                fontWeight: FontWeight.w800,
                color: AppColors.header,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              'Single-use temporary code',
              style: GoogleFonts.plusJakartaSans(
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
                color: AppColors.body,
              ),
            ),
          ],
        ),
        bottom: const PreferredSize(
          preferredSize: Size.fromHeight(1),
          child: Divider(height: 1, thickness: 1, color: AppColors.border),
        ),
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Main white card
              Container(
                decoration: _cardDecoration(),
                padding: const EdgeInsets.all(20),
                child: Column(
                  children: [
                    Text(
                      'Share this temporary code with your parent / guardian so they can request a connection through their LisKo Parent App.',
                      style: GoogleFonts.plusJakartaSans(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w500,
                        color: AppColors.body,
                        height: 1.45,
                      ),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 20),
                    if (_isGenerating) ...[
                      const SizedBox(height: 16),
                      const CircularProgressIndicator(color: AppColors.primary),
                      const SizedBox(height: 12),
                      Text(
                        'Generating secure linking code...',
                        style: GoogleFonts.plusJakartaSans(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: AppColors.body,
                        ),
                      ),
                      const SizedBox(height: 16),
                    ] else if (_errorMessage != null) ...[
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFEF2F2),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: const Color(0xFFFCA5A5)),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Icon(
                              Icons.error_outline_rounded,
                              color: AppColors.primary,
                              size: 20,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                _errorMessage!,
                                style: GoogleFonts.plusJakartaSans(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: AppColors.primary,
                                  height: 1.35,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 16),
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton.icon(
                          onPressed: _generateCode,
                          icon: const Icon(Icons.refresh_rounded, size: 18),
                          label: Text(
                            'Try Again',
                            style: GoogleFonts.plusJakartaSans(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          style: FilledButton.styleFrom(
                            backgroundColor: AppColors.primary,
                            padding: const EdgeInsets.symmetric(vertical: 14),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                        ),
                      ),
                    ] else if (_codeData != null) ...[
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 24,
                          vertical: 16,
                        ),
                        decoration: BoxDecoration(
                          color: AppColors.canvas,
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: AppColors.border),
                        ),
                        child: Text(
                          _formattedDisplayCode,
                          style: GoogleFonts.plusJakartaSans(
                            fontSize: 32,
                            fontWeight: FontWeight.w900,
                            color: _isCodeValid
                                ? AppColors.header
                                : AppColors.body,
                            letterSpacing: 4,
                            decoration: _isCodeValid
                                ? TextDecoration.none
                                : TextDecoration.lineThrough,
                          ),
                        ),
                      ),
                      const SizedBox(height: 16),
                      if (_isCodeValid)
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 6,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xFFFEF3C7),
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(color: const Color(0xFFFDE68A)),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.timer_outlined,
                                color: Color(0xFFD97706),
                                size: 16,
                              ),
                              const SizedBox(width: 6),
                              Text(
                                'Expires in ${_formatCountdown(_remaining)}',
                                style: GoogleFonts.plusJakartaSans(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w700,
                                  color: const Color(0xFFD97706),
                                ),
                              ),
                            ],
                          ),
                        )
                      else
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 6,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xFFFEF2F2),
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(color: const Color(0xFFFCA5A5)),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.error_outline_rounded,
                                color: AppColors.primary,
                                size: 16,
                              ),
                              const SizedBox(width: 6),
                              Text(
                                'Code Expired',
                                style: GoogleFonts.plusJakartaSans(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w700,
                                  color: AppColors.primary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      const SizedBox(height: 20),
                      if (_isCodeValid)
                        SizedBox(
                          width: double.infinity,
                          child: OutlinedButton.icon(
                            onPressed: _handleCopyCode,
                            icon: const Icon(Icons.copy_rounded, size: 18),
                            label: Text(
                              'Copy Code',
                              style: GoogleFonts.plusJakartaSans(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            style: OutlinedButton.styleFrom(
                              padding: const EdgeInsets.symmetric(vertical: 14),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                            ),
                          ),
                        )
                      else
                        SizedBox(
                          width: double.infinity,
                          child: FilledButton.icon(
                            onPressed: _isGenerating ? null : _generateCode,
                            icon: const Icon(Icons.refresh_rounded, size: 18),
                            label: Text(
                              'Generate New Code',
                              style: GoogleFonts.plusJakartaSans(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            style: FilledButton.styleFrom(
                              backgroundColor: AppColors.primary,
                              padding: const EdgeInsets.symmetric(vertical: 14),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                            ),
                          ),
                        ),
                      const SizedBox(height: 8),
                      TextButton(
                        onPressed: () => Navigator.pop(context),
                        child: Text(
                          'Back to Parent / Guardian Account',
                          style: GoogleFonts.plusJakartaSans(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            color: AppColors.body,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 20),

              // Live incoming request notification card
              if (_arrivedRequest != null) ...[
                Container(
                  decoration: BoxDecoration(
                    color: const Color(0xFFFEF3C7),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: const Color(0xFFFDE68A)),
                  ),
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Icon(
                            Icons.person_add_rounded,
                            color: Color(0xFFD97706),
                            size: 22,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              'Incoming Linking Request',
                              style: GoogleFonts.plusJakartaSans(
                                fontSize: 15,
                                fontWeight: FontWeight.w800,
                                color: const Color(0xFF92400E),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        '${_arrivedRequest!.displayParentName} requested to connect with your account.',
                        style: GoogleFonts.plusJakartaSans(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: const Color(0xFF92400E),
                        ),
                      ),
                      const SizedBox(height: 12),
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton(
                          onPressed: () => _openArrivedRequest(_arrivedRequest!),
                          style: FilledButton.styleFrom(
                            backgroundColor: AppColors.primary,
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10),
                            ),
                          ),
                          child: Text(
                            'Review Incoming Request',
                            style: GoogleFonts.plusJakartaSans(
                              fontSize: 14,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 20),
              ] else ...[
                Container(
                  decoration: _cardDecoration(),
                  padding: const EdgeInsets.all(16),
                  child: Row(
                    children: [
                      const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: AppColors.primary,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          'Waiting for your parent / guardian to enter this code in their LisKo Parent App...',
                          style: GoogleFonts.plusJakartaSans(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: AppColors.body,
                            height: 1.35,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 20),
              ],

              // Security info card
              Container(
                decoration: _cardDecoration(),
                padding: const EdgeInsets.all(18),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 36,
                      height: 36,
                      decoration: BoxDecoration(
                        color: AppColors.canvas,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: const Center(
                        child: Icon(
                          Icons.shield_outlined,
                          color: AppColors.header,
                          size: 20,
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Secure by design',
                            style: GoogleFonts.plusJakartaSans(
                              fontSize: 15,
                              fontWeight: FontWeight.w800,
                              color: AppColors.header,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            'This code expires in 10 minutes, works only once, and never exposes your private account identifier. Your profile name (${widget.studentName}) is shared only after you approve the request.',
                            style: GoogleFonts.plusJakartaSans(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w500,
                              color: AppColors.body,
                              height: 1.4,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ==============================================================================
// 3. Parent / Guardian Linking Request Screen (Real Approve & Reject Callables)
// ==============================================================================
class LinkingRequestScreen extends StatefulWidget {
  const LinkingRequestScreen({
    super.key,
    required this.link,
    required this.studentName,
    required this.linkingService,
    this.isOffline = false,
  });

  final AccountLinkRecord link;
  final String studentName;
  final StudentLinkingService linkingService;
  final bool isOffline;

  @override
  State<LinkingRequestScreen> createState() => _LinkingRequestScreenState();
}

class _LinkingRequestScreenState extends State<LinkingRequestScreen> {
  bool _isSubmitting = false;
  String? _errorMessage;
  Timer? _expiryTicker;

  @override
  void initState() {
    super.initState();
    _expiryTicker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _expiryTicker?.cancel();
    super.dispose();
  }

  bool get _isExpired => widget.link.isExpiredAt(widget.linkingService.now());

  BoxDecoration _cardDecoration() {
    return BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(16),
      border: Border.all(color: AppColors.border),
      boxShadow: const [
        BoxShadow(
          color: Color(0x0A000000),
          blurRadius: 10,
          offset: Offset(0, 2),
        ),
      ],
    );
  }

  Future<void> _showApprovalDialog() async {
    if (_isSubmitting || _isExpired || widget.isOffline) return;

    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => ApproveConnectionDialog(
        parentName: widget.link.displayParentName,
        parentRelationship: widget.link.parentRelationship,
      ),
    );

    if (confirmed != true || !mounted) return;
    await _approveRequest();
  }

  Future<void> _approveRequest() async {
    if (_isSubmitting) return;
    setState(() {
      _isSubmitting = true;
      _errorMessage = null;
    });

    final result = await widget.linkingService.approveLinkingRequest(
      pairId: widget.link.pairId,
      attemptId: widget.link.attemptId,
    );

    if (!mounted) return;

    if (result.wasTimeout) {
      await widget.linkingService.refreshLinksFromServer();
      if (!mounted) return;
    }

    setState(() => _isSubmitting = false);

    if (result.isSuccess) {
      Navigator.pushReplacement<void, void>(
        context,
        MaterialPageRoute(
          builder: (context) => ConnectedSuccessScreen(
            studentName: widget.studentName,
            link: widget.link,
          ),
        ),
      );
      return;
    }

    setState(() {
      _errorMessage =
          result.errorMessage ??
          'Could not approve this linking request right now. Please try again.';
    });
  }

  Future<void> _rejectRequest() async {
    if (_isSubmitting || _isExpired || widget.isOffline) return;
    setState(() {
      _isSubmitting = true;
      _errorMessage = null;
    });

    final result = await widget.linkingService.rejectLinkingRequest(
      pairId: widget.link.pairId,
      attemptId: widget.link.attemptId,
    );

    if (!mounted) return;

    if (result.wasTimeout) {
      await widget.linkingService.refreshLinksFromServer();
      if (!mounted) return;
    }

    setState(() => _isSubmitting = false);

    if (result.isSuccess) {
      Navigator.pushReplacement<void, void>(
        context,
        MaterialPageRoute(
          builder: (context) => RequestRejectedScreen(
            parentName: widget.link.displayParentName,
          ),
        ),
      );
      return;
    }

    setState(() {
      _errorMessage =
          result.errorMessage ??
          'Could not reject this linking request right now. Please try again.';
    });
  }

  @override
  Widget build(BuildContext context) {
    final link = widget.link;
    final remaining = link.expiresAt?.difference(widget.linkingService.now());
    final actionsDisabled = _isSubmitting || _isExpired || widget.isOffline;

    return Scaffold(
      backgroundColor: AppColors.canvas,
      appBar: AppBar(
        backgroundColor: Colors.white,
        elevation: 0,
        scrolledUnderElevation: 0,
        toolbarHeight: 76,
        leadingWidth: 56,
        leading: Padding(
          padding: const EdgeInsets.only(left: 16),
          child: Center(
            child: Material(
              color: AppColors.canvas,
              shape: const CircleBorder(),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: _isSubmitting ? null : () => Navigator.pop(context),
                child: Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: AppColors.border),
                  ),
                  child: const Icon(
                    Icons.arrow_back_rounded,
                    color: AppColors.header,
                    size: 20,
                  ),
                ),
              ),
            ),
          ),
        ),
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Parent / Guardian Linking Request',
              softWrap: true,
              maxLines: 2,
              style: GoogleFonts.plusJakartaSans(
                fontSize: 16,
                fontWeight: FontWeight.w800,
                color: AppColors.header,
                height: 1.2,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              'Review before approving',
              style: GoogleFonts.plusJakartaSans(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: AppColors.body,
              ),
            ),
          ],
        ),
        bottom: const PreferredSize(
          preferredSize: Size.fromHeight(1),
          child: Divider(height: 1, thickness: 1, color: AppColors.border),
        ),
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                decoration: _cardDecoration(),
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Container(
                          width: 44,
                          height: 44,
                          decoration: const BoxDecoration(
                            color: AppColors.header,
                            shape: BoxShape.circle,
                          ),
                          alignment: Alignment.center,
                          child: Text(
                            link.initials,
                            style: GoogleFonts.plusJakartaSans(
                              fontSize: 16,
                              fontWeight: FontWeight.w800,
                              color: Colors.white,
                            ),
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: _isExpired
                                ? const Color(0xFFFEF2F2)
                                : const Color(0xFFFEF3C7),
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(
                              color: _isExpired
                                  ? const Color(0xFFFCA5A5)
                                  : const Color(0xFFFDE68A),
                            ),
                          ),
                          child: Text(
                            _isExpired ? '• Expired' : '• Pending Approval',
                            style: GoogleFonts.plusJakartaSans(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: _isExpired
                                  ? AppColors.primary
                                  : const Color(0xFFD97706),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Text(
                      link.displayParentName,
                      style: GoogleFonts.plusJakartaSans(
                        fontSize: 18,
                        fontWeight: FontWeight.w800,
                        color: AppColors.header,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      [
                        if (link.parentRelationship != null)
                          link.parentRelationship!,
                        'Requested ${_formatDateTime(link.requestedAt)}',
                      ].join(' · '),
                      style: GoogleFonts.plusJakartaSans(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                        color: AppColors.body,
                      ),
                    ),
                    if (!_isExpired &&
                        remaining != null &&
                        !remaining.isNegative) ...[
                      const SizedBox(height: 6),
                      Text(
                        'Request expires in ${_formatCountdown(remaining)}',
                        style: GoogleFonts.plusJakartaSans(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: const Color(0xFFD97706),
                        ),
                      ),
                    ],
                    const SizedBox(height: 18),
                    if (_isExpired)
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFEF2F2),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: const Color(0xFFFCA5A5)),
                        ),
                        child: Row(
                          children: [
                            const Icon(
                              Icons.timer_off_rounded,
                              color: AppColors.primary,
                              size: 20,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                'This linking request has expired. Generate a new linking code if you still want to connect.',
                                style: GoogleFonts.plusJakartaSans(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: AppColors.primary,
                                  height: 1.35,
                                ),
                              ),
                            ),
                          ],
                        ),
                      )
                    else
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFEF3C7),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: const Color(0xFFFDE68A)),
                        ),
                        child: Row(
                          children: [
                            const Icon(
                              Icons.person_add_rounded,
                              color: Color(0xFFD97706),
                              size: 20,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                'This parent / guardian wants to connect to your LisKo Student App.',
                                style: GoogleFonts.plusJakartaSans(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: const Color(0xFF92400E),
                                  height: 1.35,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    const SizedBox(height: 14),
                    Container(
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: AppColors.canvas,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: AppColors.border),
                      ),
                      child: Row(
                        children: [
                          const Icon(
                            Icons.badge_outlined,
                            color: AppColors.body,
                            size: 20,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              'Student account identified as ${widget.studentName}.',
                              style: GoogleFonts.plusJakartaSans(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                color: AppColors.header,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (_errorMessage != null) ...[
                      const SizedBox(height: 14),
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFEF2F2),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: const Color(0xFFFCA5A5)),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Icon(
                              Icons.error_outline_rounded,
                              color: AppColors.primary,
                              size: 18,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                _errorMessage!,
                                style: GoogleFonts.plusJakartaSans(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                  color: AppColors.primary,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 24),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        onPressed: actionsDisabled ? null : _showApprovalDialog,
                        icon: _isSubmitting
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.white,
                                ),
                              )
                            : const Icon(Icons.check_rounded, size: 18),
                        label: Text(
                          _isSubmitting ? 'Processing...' : 'Approve Request',
                          style: GoogleFonts.plusJakartaSans(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        style: FilledButton.styleFrom(
                          backgroundColor: AppColors.primary,
                          disabledBackgroundColor:
                              AppColors.primary.withValues(alpha: 0.4),
                          padding: const EdgeInsets.symmetric(vertical: 14),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        onPressed: actionsDisabled ? null : _rejectRequest,
                        icon: const Icon(Icons.close_rounded, size: 18),
                        label: Text(
                          'Reject Request',
                          style: GoogleFonts.plusJakartaSans(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w700,
                            color: AppColors.body,
                          ),
                        ),
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 14),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ==============================================================================
// 4. Approval Confirmation Dialog
// ==============================================================================
class ApproveConnectionDialog extends StatelessWidget {
  const ApproveConnectionDialog({
    super.key,
    required this.parentName,
    this.parentRelationship,
  });

  final String parentName;
  final String? parentRelationship;

  @override
  Widget build(BuildContext context) {
    final parentDescriptor = parentRelationship != null
        ? '$parentName ($parentRelationship)'
        : parentName;

    return Dialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      backgroundColor: Colors.white,
      child: Padding(
        padding: const EdgeInsets.all(22),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: const Color(0xFFFFDAD8),
                borderRadius: BorderRadius.circular(12),
              ),
              child: const Center(
                child: Icon(
                  Icons.supervisor_account_rounded,
                  color: AppColors.primary,
                  size: 24,
                ),
              ),
            ),
            const SizedBox(height: 16),
            Text(
              'Approve Parent / Guardian Connection?',
              style: GoogleFonts.plusJakartaSans(
                fontSize: 18,
                fontWeight: FontWeight.w800,
                color: AppColors.header,
                height: 1.25,
              ),
            ),
            const SizedBox(height: 10),
            Text(
              'Are you sure you want to connect $parentDescriptor? They will be able to receive your trip updates and emergency alerts.',
              style: GoogleFonts.plusJakartaSans(
                fontSize: 13.5,
                fontWeight: FontWeight.w500,
                color: AppColors.body,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 24),
            Row(
              children: [
                Expanded(
                  child: SizedBox(
                    height: 48,
                    child: OutlinedButton(
                      onPressed: () => Navigator.pop(context, false),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          'Cancel',
                          style: GoogleFonts.plusJakartaSans(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            color: AppColors.header,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: SizedBox(
                    height: 48,
                    child: FilledButton(
                      onPressed: () => Navigator.pop(context, true),
                      style: FilledButton.styleFrom(
                        backgroundColor: AppColors.primary,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          'Confirm',
                          style: GoogleFonts.plusJakartaSans(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

void _popToParentAccount(BuildContext context) {
  Navigator.popUntil(context, (route) {
    if (route.isFirst) return true;
    try {
      final dynamic r = route;
      final widget = r.builder(context);
      if (widget is ParentAccountScreen) return true;
    } catch (_) {}
    return false;
  });
}

// ==============================================================================
// 5. Request Rejected Screen
// ==============================================================================
class RequestRejectedScreen extends StatelessWidget {
  const RequestRejectedScreen({super.key, this.parentName});

  final String? parentName;

  BoxDecoration _cardDecoration() {
    return BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(16),
      border: Border.all(color: AppColors.border),
      boxShadow: const [
        BoxShadow(
          color: Color(0x0A000000),
          blurRadius: 10,
          offset: Offset(0, 2),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final description = parentName != null && parentName!.trim().isNotEmpty
        ? 'The connection request from $parentName has been rejected.'
        : 'The parent / guardian account connection request has been rejected.';

    return Scaffold(
      backgroundColor: AppColors.canvas,
      appBar: AppBar(
        backgroundColor: Colors.white,
        elevation: 0,
        scrolledUnderElevation: 0,
        leadingWidth: 56,
        leading: Padding(
          padding: const EdgeInsets.only(left: 16),
          child: Center(
            child: Material(
              color: AppColors.canvas,
              shape: const CircleBorder(),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: () => _popToParentAccount(context),
                child: Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: AppColors.border),
                  ),
                  child: const Icon(
                    Icons.arrow_back_rounded,
                    color: AppColors.header,
                    size: 20,
                  ),
                ),
              ),
            ),
          ),
        ),
        title: Text(
          'Request Rejected',
          style: GoogleFonts.plusJakartaSans(
            fontSize: 18,
            fontWeight: FontWeight.w800,
            color: AppColors.header,
          ),
        ),
        bottom: const PreferredSize(
          preferredSize: Size.fromHeight(1),
          child: Divider(height: 1, thickness: 1, color: AppColors.border),
        ),
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Center(
            child: Container(
              decoration: _cardDecoration(),
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 56,
                    height: 56,
                    decoration: const BoxDecoration(
                      color: AppColors.canvas,
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.cancel_outlined,
                      color: AppColors.body,
                      size: 32,
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    'Request Rejected',
                    style: GoogleFonts.plusJakartaSans(
                      fontSize: 20,
                      fontWeight: FontWeight.w800,
                      color: AppColors.header,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    description,
                    style: GoogleFonts.plusJakartaSans(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w500,
                      color: AppColors.body,
                      height: 1.4,
                    ),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 24),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton(
                      onPressed: () => _popToParentAccount(context),
                      style: FilledButton.styleFrom(
                        backgroundColor: AppColors.header,
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      child: Text(
                        'Done',
                        style: GoogleFonts.plusJakartaSans(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ==============================================================================
// 6. Connected Success Screen (Actual Parent Name & Relationship)
// ==============================================================================
class ConnectedSuccessScreen extends StatelessWidget {
  const ConnectedSuccessScreen({
    super.key,
    required this.studentName,
    required this.link,
  });

  final String studentName;
  final AccountLinkRecord link;

  BoxDecoration _cardDecoration() {
    return BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(16),
      border: Border.all(color: AppColors.border),
      boxShadow: const [
        BoxShadow(
          color: Color(0x0A000000),
          blurRadius: 10,
          offset: Offset(0, 2),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.canvas,
      appBar: AppBar(
        backgroundColor: Colors.white,
        elevation: 0,
        scrolledUnderElevation: 0,
        leadingWidth: 56,
        leading: Padding(
          padding: const EdgeInsets.only(left: 16),
          child: Center(
            child: Material(
              color: AppColors.canvas,
              shape: const CircleBorder(),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: () => _popToParentAccount(context),
                child: Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: AppColors.border),
                  ),
                  child: const Icon(
                    Icons.arrow_back_rounded,
                    color: AppColors.header,
                    size: 20,
                  ),
                ),
              ),
            ),
          ),
        ),
        title: Text(
          'Parent / Guardian Connected',
          style: GoogleFonts.plusJakartaSans(
            fontSize: 18,
            fontWeight: FontWeight.w800,
            color: AppColors.header,
          ),
        ),
        bottom: const PreferredSize(
          preferredSize: Size.fromHeight(1),
          child: Divider(height: 1, thickness: 1, color: AppColors.border),
        ),
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
          child: Container(
            decoration: _cardDecoration(),
            padding: const EdgeInsets.all(24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Container(
                  width: 60,
                  height: 60,
                  decoration: const BoxDecoration(
                    color: AppColors.successContainer,
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.verified_user_rounded,
                    color: AppColors.success,
                    size: 34,
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  'Parent / Guardian Account Connected',
                  style: GoogleFonts.plusJakartaSans(
                    fontSize: 20,
                    fontWeight: FontWeight.w800,
                    color: AppColors.header,
                  ),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 8),
                Text(
                  '${link.displayParentName} is now connected. They can receive your trip updates and emergency alerts.',
                  style: GoogleFonts.plusJakartaSans(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w500,
                    color: AppColors.body,
                    height: 1.45,
                  ),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 20),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: AppColors.successContainer,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: AppColors.success.withValues(alpha: 0.3),
                    ),
                  ),
                  child: Column(
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            'Student',
                            style: GoogleFonts.plusJakartaSans(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: AppColors.successText,
                            ),
                          ),
                          Text(
                            studentName,
                            style: GoogleFonts.plusJakartaSans(
                              fontSize: 13,
                              fontWeight: FontWeight.w800,
                              color: AppColors.header,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'School',
                            style: GoogleFonts.plusJakartaSans(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: AppColors.successText,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              'Polytechnic University of the Philippines – Santa Maria',
                              style: GoogleFonts.plusJakartaSans(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w700,
                                color: AppColors.header,
                              ),
                              textAlign: TextAlign.right,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: AppColors.canvas,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: AppColors.border),
                  ),
                  child: Column(
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            'Linked Parent / Guardian',
                            style: GoogleFonts.plusJakartaSans(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: AppColors.body,
                            ),
                          ),
                          Text(
                            link.displayParentName,
                            style: GoogleFonts.plusJakartaSans(
                              fontSize: 13,
                              fontWeight: FontWeight.w800,
                              color: AppColors.header,
                            ),
                          ),
                        ],
                      ),
                      if (link.parentRelationship != null) ...[
                        const SizedBox(height: 8),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              'Relationship',
                              style: GoogleFonts.plusJakartaSans(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: AppColors.body,
                              ),
                            ),
                            Text(
                              link.parentRelationship!,
                              style: GoogleFonts.plusJakartaSans(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w700,
                                color: AppColors.header,
                              ),
                            ),
                          ],
                        ),
                      ],
                      const SizedBox(height: 8),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            'Connection status',
                            style: GoogleFonts.plusJakartaSans(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: AppColors.body,
                            ),
                          ),
                          Text(
                            'Connected',
                            style: GoogleFonts.plusJakartaSans(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w700,
                              color: AppColors.successText,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 24),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: () => _popToParentAccount(context),
                    style: FilledButton.styleFrom(
                      backgroundColor: AppColors.success,
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    child: Text(
                      'Done',
                      style: GoogleFonts.plusJakartaSans(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ==============================================================================
// 7. Connection Details Screen (Actual AccountLinkRecord Snapshot)
// ==============================================================================
class ConnectionDetailsScreen extends StatelessWidget {
  const ConnectionDetailsScreen({
    super.key,
    required this.link,
  });

  final AccountLinkRecord link;

  BoxDecoration _cardDecoration() {
    return BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(16),
      border: Border.all(color: AppColors.border),
      boxShadow: const [
        BoxShadow(
          color: Color(0x0A000000),
          blurRadius: 10,
          offset: Offset(0, 2),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.canvas,
      appBar: AppBar(
        backgroundColor: Colors.white,
        elevation: 0,
        scrolledUnderElevation: 0,
        leadingWidth: 56,
        leading: Padding(
          padding: const EdgeInsets.only(left: 16),
          child: Center(
            child: Material(
              color: AppColors.canvas,
              shape: const CircleBorder(),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: () => Navigator.pop(context),
                child: Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: AppColors.border),
                  ),
                  child: const Icon(
                    Icons.arrow_back_rounded,
                    color: AppColors.header,
                    size: 20,
                  ),
                ),
              ),
            ),
          ),
        ),
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Connection Details',
              style: GoogleFonts.plusJakartaSans(
                fontSize: 18,
                fontWeight: FontWeight.w800,
                color: AppColors.header,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              link.displayParentName,
              style: GoogleFonts.plusJakartaSans(
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
                color: AppColors.body,
              ),
            ),
          ],
        ),
        bottom: const PreferredSize(
          preferredSize: Size.fromHeight(1),
          child: Divider(height: 1, thickness: 1, color: AppColors.border),
        ),
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Relationship summary card
              Container(
                decoration: _cardDecoration(),
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      link.displayParentName,
                      style: GoogleFonts.plusJakartaSans(
                        fontSize: 16,
                        fontWeight: FontWeight.w800,
                        color: AppColors.header,
                      ),
                    ),
                    const SizedBox(height: 12),
                    if (link.parentRelationship != null) ...[
                      _detailRow('Relationship', link.parentRelationship!),
                      const SizedBox(height: 8),
                    ],
                    _detailRow('Status', link.status.name.toUpperCase()),
                    const SizedBox(height: 8),
                    _detailRow('Requested', _formatDateTime(link.requestedAt)),
                    const SizedBox(height: 8),
                    _detailRow('Approved', _formatDateTime(link.approvedAt)),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              Container(
                decoration: _cardDecoration(),
                padding: const EdgeInsets.all(20),
                child: Column(
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(
                          width: 38,
                          height: 38,
                          decoration: BoxDecoration(
                            color: AppColors.canvas,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: const Icon(
                            Icons.navigation_rounded,
                            color: AppColors.header,
                            size: 20,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Trip Started updates',
                                style: GoogleFonts.plusJakartaSans(
                                  fontSize: 15,
                                  fontWeight: FontWeight.w700,
                                  color: AppColors.header,
                                ),
                              ),
                              const SizedBox(height: 3),
                              Text(
                                'Available when a monitored trip successfully begins.',
                                style: GoogleFonts.plusJakartaSans(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w500,
                                  color: AppColors.body,
                                  height: 1.35,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const Divider(
                      height: 24,
                      thickness: 1,
                      color: AppColors.border,
                    ),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(
                          width: 38,
                          height: 38,
                          decoration: BoxDecoration(
                            color: AppColors.successContainer,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: const Icon(
                            Icons.check_circle_rounded,
                            color: AppColors.successText,
                            size: 20,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Safe Arrival updates',
                                style: GoogleFonts.plusJakartaSans(
                                  fontSize: 15,
                                  fontWeight: FontWeight.w700,
                                  color: AppColors.header,
                                ),
                              ),
                              const SizedBox(height: 3),
                              Text(
                                'Available only after you confirm arrival.',
                                style: GoogleFonts.plusJakartaSans(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w500,
                                  color: AppColors.body,
                                  height: 1.35,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const Divider(
                      height: 24,
                      thickness: 1,
                      color: AppColors.border,
                    ),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(
                          width: 38,
                          height: 38,
                          decoration: BoxDecoration(
                            color: const Color(0xFFFFDAD8),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: const Icon(
                            Icons.warning_rounded,
                            color: AppColors.primary,
                            size: 20,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Emergency alerts',
                                style: GoogleFonts.plusJakartaSans(
                                  fontSize: 15,
                                  fontWeight: FontWeight.w700,
                                  color: AppColors.primary,
                                ),
                              ),
                              const SizedBox(height: 3),
                              Text(
                                'Includes emergency details and response synchronization.',
                                style: GoogleFonts.plusJakartaSans(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w500,
                                  color: AppColors.body,
                                  height: 1.35,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: const Color(0xFFEFF6FF),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: const Color(0xFFBFDBFE)),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(
                      Icons.info_outline_rounded,
                      color: Color(0xFF1D4ED8),
                      size: 18,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        'Parent / Guardian notifications complement your trusted-contact SMS alerts and do not replace them.',
                        style: GoogleFonts.plusJakartaSans(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w500,
                          color: const Color(0xFF1E40AF),
                          height: 1.4,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _detailRow(String label, String value) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(
          label,
          style: GoogleFonts.plusJakartaSans(
            fontSize: 12.5,
            fontWeight: FontWeight.w500,
            color: AppColors.body,
          ),
        ),
        Text(
          value,
          style: GoogleFonts.plusJakartaSans(
            fontSize: 12.5,
            fontWeight: FontWeight.w700,
            color: AppColors.header,
          ),
        ),
      ],
    );
  }
}
