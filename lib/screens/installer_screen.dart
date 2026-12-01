import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show kReleaseMode;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:optimal_wrap_text/optimal_wrap_text.dart';
import 'package:path/path.dart' as path;
import 'package:url_launcher/url_launcher.dart';
import 'package:window_manager/window_manager.dart';

import '../main.dart'
    show
        appendLog,
        appendLogRaw,
        appLocale,
        appVersion,
        installerLog,
        launchArgs,
        rootScaffoldMessengerKey,
        showElevationRequiredDialog;
import '../l10n/app_localizations.dart';
import '../l10n/connect_failure_l10n.dart';
import '../l10n/configuration_summary.dart';
import '../models/board_state.dart';
import '../services/ums_board_probe.dart';
import '../models/connect_failure.dart';
import '../models/configuration_preservation.dart';
import '../models/download_state.dart';
import '../models/local_tile_selection.dart';
import '../models/dashboard_messages.dart';
import '../models/install_plan.dart';
import '../widgets/preparation_step.dart';
import '../models/install_gate.dart';
import '../models/install_time_estimate.dart';
import '../models/keycard_master.dart';
import '../models/keycard_preset.dart';
import '../models/keycard_progress.dart';
import '../l10n/phase_l10n.dart';
import '../models/finish_handover.dart';
import '../models/final_screen_state.dart';
import '../models/installer_phase.dart';
import '../models/keycard_capability.dart';
import '../models/phase_attempt.dart';
import '../models/resume_state.dart';
import '../models/wait_plan.dart';
import '../models/mdb_boot_action.dart';
import '../models/region.dart';
import '../models/scooter_health.dart';
import '../models/substep.dart';
import '../models/trampoline_status.dart';
import '../models/version_label.dart' as versions;
import '../services/artifact_service.dart';
import '../services/connect_diagnosis.dart';
import '../services/configuration_preservation_service.dart';
import '../services/critical_operation_coordinator.dart';
import '../services/data_partition_service.dart';
import '../services/dashboard_upload_preflight.dart';
import '../services/debug_shell.dart';
import '../services/dry_run_operation.dart';
import '../services/finalize_script.dart';
import '../services/finalize_recovery_service.dart';
import '../services/install_phase_scripts.dart';
import '../services/previous_install_failure.dart';
import '../services/installer_sounds.dart';
import '../services/journey_log.dart';
import '../services/keycard_feedback.dart';
import '../services/serial_polling_loop.dart';
import '../services/recovering_subscription.dart';
import '../services/services.dart';
import '../services/relaunch_target.dart';
import '../services/update_service.dart';
import '../services/window_close_coordinator.dart';
import '../widgets/artifact_progress_panel.dart';
import '../widgets/connect_failure_panel.dart';
import '../widgets/completion_cue_settings.dart';
import '../widgets/dbc_incomplete_notice.dart';
import '../widgets/dialog_prose.dart';
import '../widgets/health_check_panel.dart';
import '../widgets/brake_gesture.dart';
import '../widgets/install_plan_panel.dart';
import '../widgets/instruction_step.dart';
import '../widgets/phase_layout.dart';
import '../widgets/notice_card.dart';
import '../widgets/driver_blocked_panel.dart';
import '../widgets/dashboard_handoff_status.dart';
import '../widgets/dashboard_handoff_signal_guide.dart';
import '../widgets/dashboard_preparation_notice.dart';
import '../widgets/firmware_channel_selector.dart';
import '../widgets/dbc_flash_outcomes.dart';
import '../widgets/overlay_card.dart';
import '../widgets/phase_sidebar.dart';
import '../widgets/region_picker.dart';
import '../widgets/local_tile_picker.dart';
import '../widgets/substep_list.dart';
import '../widgets/wait_overlay.dart';
import '../widgets/action_overlay.dart';
import '../widgets/wait_scaffold.dart';
import '../widgets/welcome_requirements.dart';
import '../theme.dart';

class InstallerScreen extends StatefulWidget {
  const InstallerScreen({super.key});

  @override
  State<InstallerScreen> createState() => _InstallerScreenState();
}

/// How long the keycard screen gives the service to answer a command, and how
/// long it waits to hear that the reader is missing.
///
/// Three seconds was the budget for both, and both run against a
/// keycard-service that was just started: on a clean install it is coming up,
/// its reader is initialising, and the board may be busy. An answer returns the
/// moment it arrives, so this only costs patience on a service that says
/// nothing at all.
const keycardAnswerBudget = Duration(seconds: 15);
const keycardReaderBudget = Duration(seconds: 10);

/// How long the board gets to come back as a USB mass-storage device.
///
/// Three minutes: finding it on Windows takes several ~12 s PowerShell round
/// trips, so one minute fit roughly one attempt on a slow machine.
const mdbUmsWait = Duration(minutes: 3);

Future<void> stopKeycardMasterAfterPendingStart({
  required Future<void>? pendingStart,
  required Future<void> Function() sendStop,
  void Function(Object error)? onStartError,
}) async {
  if (pendingStart != null) {
    try {
      await pendingStart;
    } catch (error) {
      onStartError?.call(error);
    }
  }
  await sendStop();
}

class _InstallerScreenState extends State<InstallerScreen> with WindowListener {
  InstallerPhase _currentPhase = InstallerPhase.welcome;
  final Set<InstallerPhase> _completedPhases = {};
  final Set<InstallerPhase> _skippedPhases = {};
  String _statusMessage = '';
  bool _isProcessing = false;
  double _progress = 0.0;
  bool _isElevated = false;

  /// Set only to warn about x64-on-ARM64 emulation, where the bundled RNDIS
  /// package has no section to bind with.
  HostArchVerdict _hostArch = HostArchVerdict.unknown;

  // Services
  late final UsbDetector _usbDetector;
  late final DownloadService _downloadService;
  late final UpdateService _updateService;
  final SshService _sshService = SshService();
  final InstallerSounds _sounds = InstallerSounds();
  bool _firstImageBootSoundPlayed = false;
  late final ConfigurationPreservationService _configurationService =
      ConfigurationPreservationService(_sshService);

  // State
  final DownloadState _downloadState = DownloadState();
  LocalTileSelection? _localTiles;
  ScooterHealth? _scooterHealth;
  UsbDevice? _device;

  // Welcome screen state
  Map<DownloadChannel, ({String tag, String date})>? _availableChannels;
  bool _channelsLoading = true;
  bool _channelsLoadFailed = false;
  // Regions on offer, derived from the published tile assets. Seeded with the
  // offline catalogue so the dropdown is populated immediately, then replaced
  // once the live listing resolves.
  List<Region> _availableRegions = Region.all;
  List<Region> _publishedRegions = Region.all;

  // Phase guard flags (prevent auto-start methods from re-firing on rebuild)
  bool _mdbConnectStarted = false;

  /// What the current connect attempt ran into, with the raw exception under
  /// it. Null while an attempt is running without having hit anything.
  ConnectFailure? _connectFailure;

  /// Whether a USB device has turned up during this attempt. A board that was
  /// never on the bus and one that walked away mid-connect are different
  /// problems with different answers, and the exception says neither.
  bool _usbDeviceSeen = false;

  /// How long the connect phase waits for a USB device before it starts
  /// saying what to check. Long enough that a board which is merely slow to
  /// enumerate never gets there.
  static const Duration _usbWaitBeforeAdvice = Duration(seconds: 30);

  /// EHOSTUNREACH on macOS after the route retries, meaning the link is up
  /// (the board answers pings) but the app is not allowed to reach it.
  bool get _mdbConnectNoRoute =>
      _connectFailure?.kind == ConnectFailureKind.localNetworkBlocked;
  Timer? _noRouteRetry;

  DateTime? _noRouteRetryStart;

  bool get _noRouteWatchSpent {
    final since = _noRouteRetryStart;
    return since != null &&
        DateTime.now().difference(since) > _noRouteRetryWindow;
  }

  /// The last screen that had content, kept so a wait can dim it instead of
  /// replacing it with an empty frame. It is the built widget, not a rebuild:
  /// the phase builders start work as a side effect, and none of that may run
  /// again just because something is waiting in front of it.
  Widget? _frozenBackdrop;

  /// The steps of the wait currently running, and where it has got to.
  List<WaitStep> _waitSteps = const [];
  int _waitStep = 0;
  DateTime? _waitStartedAt;
  DateTime? _waitStepStartedAt;
  final List<String> _waitLog = [];

  /// Which physical-prep step is open. Three photo pairs at once made that
  /// screen nearly two windows tall; one at a time is what someone with a
  /// screwdriver in hand is actually working on.
  bool _healthCheckStarted = false;
  final PhaseAttempt _mdbToUmsAttempt = PhaseAttempt();
  bool _mdbFlashStarted = false;

  /// Set when the flash stopped for a reason retrying on its own cannot clear
  /// (failed safety check, no device path, retries exhausted). It keeps the
  /// build from auto-starting the flash again and shows the manual controls.
  bool _mdbFlashBlocked = false;
  bool _mdbFlashOwnershipUncertain = false;
  final PhaseAttempt _mdbBootAttempt = PhaseAttempt();
  final PhaseAttempt _reconnectAttempt = PhaseAttempt();

  final PhaseAttempt _finishAttempt = PhaseAttempt();
  bool _dbcPrepStarted = false;
  bool _dbcUploadReady = false;

  /// Set when the CBB phase is left. The poll below sits in a wait loop for up
  /// to three minutes, and the widget it belongs to is never unmounted, so
  /// without this it keeps writing status over whatever screen replaced it and
  /// applies its verdict long after the user has moved on.
  bool _cbbPollAbandoned = false;

  /// True while the laptop-to-MDB dashboard upload runs ahead of its own
  /// phase. It stands in for [_isProcessing] there, which other phases read to
  /// decide whether to start their own work.
  bool _dbcStageInFlight = false;
  int _dbcUploadGeneration = 0;

  String? _dbcStageError;

  /// The transfer running behind another phase's steps, and how far it is.
  /// Kept apart from [_statusMessage] so the phase's own status is not
  /// overwritten by work the user is not waiting on yet.
  String? _bgTaskLabel;
  double? _bgTaskProgress;
  bool _reconnectStarted = false;
  final bool _showElevatedHandoff = false;
  bool _dbcFlashSimulateError = false;
  _DbcOutcome _dbcOutcome = _DbcOutcome.pending;
  bool _completionCueObserved = false;
  bool _completionSound = false;

  /// The scripts that carry the choice are rendered at the end of the dashboard
  /// upload; from then on it can no longer change.
  bool get _completionCueLocked =>
      _dbcUploadReady ||
      _dbcPrepSubsteps.any(
        (step) => step.id == 'script' && step.state != SubstepState.pending,
      );
  bool _mdbFinishErrorObserved = false;
  String? _dbcOutcomeReason;
  String? _dbcFailureDetails;

  /// Both restarts look like a USB disconnect. Viewing the manual instructions
  /// does not select them; the user confirms that CBB and AUX were disconnected.
  bool _manualPowerCut = false;
  bool _manualInstructionsSeen = false;

  /// True once the main pack is confirmed off, which is the precondition for
  /// telling anyone to plug the CBB back in.
  bool _mainPackOffForCbb = false;

  /// The MDB artifact upload and mender run, tracked while they happen behind
  /// the pairing and keycard screens. The gate at mdbArtifact waits on these
  /// rather than starting the work itself.
  bool _mdbStageStarted = false;
  bool _mdbStageDone = false;
  double _mdbStageProgress = 0;
  String? _mdbStageError;

  /// True while the nRF52 is restarting its radio after the no-whitelisting
  /// advertising command, i.e. while a pairing attempt would fail.
  bool _btAdvertisingSettling = false;

  /// True once a trampoline was started that carries the finish with it.
  /// The laptop must then not redo the settings restore, the cleanup or the
  /// reboot: on the happy path it is not even connected, and after a
  /// reconnect the device has already done all three.
  bool _deviceFinishArmed = false;

  final String _installRunId = createInstallRunId();
  String? _recoveredRunId;
  bool _resumeFinalizerPending = false;
  Future<void> _installStateWriteQueue = Future.value();
  int _installStateSequence = 0;
  DeviceInfo? _mdbInfo;

  /// What the last on-device finish recorded, when there was one. Read at
  /// connect so a run nobody watched can still say what it did.
  String? _previousRunRecord;

  /// The record's `finished` and `mdb` lines, when both are present. Null when
  /// there is no record or it predates those fields.
  ({String when, String version})? get _previousRun {
    final raw = _previousRunRecord;
    if (raw == null) return null;
    String? field(String key) {
      for (final line in raw.split('\n')) {
        final t = line.trim();
        if (t.startsWith('$key: ')) {
          final v = t.substring(key.length + 2).trim();
          return v.isEmpty ? null : v;
        }
      }
      return null;
    }

    final when = field('finished');
    final version = field('mdb');
    if (when == null || version == null) return null;
    return (when: when, version: version);
  }

  InstallPlan? _plan;

  /// The MDB was found already in U-Boot mass storage, so nothing on either
  /// board was read: the plan screen shows the MDB as the clean install it
  /// has to be and asks about the dashboard, and the flash starts without the
  /// UMS phase, whose SSH work has no board to talk to.
  bool _directMassStorageRoute = false;
  BoardState _mdbState = const BoardState(
    board: Board.mdb,
    isLibrescoot: false,
    provenance: StateProvenance.unknown,
  );
  BoardState _dbcState = const BoardState(
    board: Board.dbc,
    isLibrescoot: false,
    provenance: StateProvenance.unknown,
  );

  /// True between a stage-0 write and the artifact's reboot. Without it the
  /// no-redis check in _autoConnectMdb would read the bootstrap image we just
  /// wrote on purpose as a broken install and send the user back to flashing.
  bool _expectMinimalMdb = false;

  /// mender's stderr from a failed artifact install, null while it is going
  /// well. Drives the retry / fall-back controls on the artifact screen.
  String? _artifactError;
  bool _artifactStarted = false;
  ConfigurationInventory _configurationInventory = const ConfigurationInventory(
    [],
  );
  Set<ConfigurationCategory> _selectedConfiguration = {};
  ConfigurationBackup? _configurationBackup;
  String? _configurationBackupError;
  bool _configurationInspectionFailed = false;
  bool _configurationRestoreVerified = false;
  bool _configurationPostFinalizeVerified = false;
  bool _configurationPostFinalizeVerificationInFlight = false;
  bool _flashConfirmed = false;
  final Map<String, int> _retryCounts = {};
  bool _btPairingActive = false;
  bool _bluetoothPairingStarting = false;
  int _bluetoothPairingGeneration = 0;
  String? _blePinCode;
  bool _bleConnected = false;

  /// Rising edges on the link seen since the pairing window opened.
  ///
  /// The radio holds one central at a time, and every advertising restart in
  /// the firmware is guarded on there being no connection, so a device already
  /// on the link prevents the next one from pairing. Presence alone therefore
  /// says nothing: a bonded phone reconnects by itself. An edge after the
  /// window opened is the closest the vehicle gets to reporting a pairing.
  int _blePairedCount = 0;
  String? _bleMac;
  final SerialPollingLoop _blePinPolling = SerialPollingLoop();

  /// Re-arms the open pairing window. The nRF advertises in bounded cycles and
  /// puts the whitelist back when one ends, so a single command gives the user
  /// less than a minute: long enough to miss while they are still hunting
  /// through their phone's Bluetooth settings, and it fails silently when they
  /// do. Re-sending well inside the cycle keeps the window open for as long as
  /// the panel is.
  final SerialPollingLoop _bleAdvRearming = SerialPollingLoop();
  final ScrollController _phaseScrollController = ScrollController();
  bool _keycardLearning = false;
  bool _keycardLearningStarting = false;
  int _keycardLearningGeneration = 0;
  bool _keycardMasterLearning = false;
  int? _keycardMasterOwnerGeneration;
  Future<void>? _keycardMasterStartPending;
  bool _keycardMasterStopInProgress = false;
  String? _keycardMasterStartError;
  int _keycardAuthorizedCountBefore = 0; // captured at Start, compared at Done
  // The cards the board had when the laptop connected. Re-added at the
  // keycard step only on a plan that keeps /data.
  List<String> _keycardCapturedUids = const [];
  int _keycardSessionTapCount = 0; // driven by card-learned events
  // Substage of the keycardSetup phase. The phase is rendered as a small
  // state machine so we can branch between the cards-only legacy flow and
  // the new master-teach-in flow without splitting it into separate phases.
  _KeycardStage _keycardStage = _KeycardStage.loading;
  Future<void>? _keycardSetupPreparation;
  // null = capability still unknown, true = new keycard-service (supports
  // learn:master:start / reset / keycard:events), false = old service (only
  // the original learn:start/learn:stop/set-master commands).
  bool? _keycardServiceCanMaster;

  /// Null until the counts have been read. A zero meant both "none
  /// registered" and "not asked yet", and the screen showed the second as the
  /// first while it was still looking.
  int? _keycardMasterCount;
  int? _keycardAuthorizedCount;
  RecoveringSubscription? _keycardEvents;
  String? _keycardToastMessage;
  Color _keycardToastColor = Colors.green;
  Timer? _keycardToastTimer;

  Timer? _keycardAdvanceTimer;
  String?
  _awaitingUnlockState; // null when not awaiting; current vehicle state otherwise

  bool _unlockCancelledFromRtd = false;
  String?
  _resumePreviousError; // first error line from a leftover trampoline-status, if any
  String? _resumeCleanupError;
  String? _resumeWaitingRunId;
  String? _resumeStage; // stage the previous run reached, from the run state
  String? _resumeActor; // who wrote that state last: installer or trampoline
  String _resumeLogTail = ''; // last lines of the previous run's own log
  String? _resumeEvidenceKey;
  String? _reportedPreviousFailureKey;
  bool _resumeStillRunning = false; // the board is mid-run, leave it alone
  // MDB answered SSH but has no Librescoot stack -> recover by re-flashing.
  // Stock boards also lack it and are healthy, so the routing reads
  // _mdbLacksLibrescootStack and only the rendering reads this.
  bool _mdbStackMissing = false;
  ServiceStack? _mdbStack;

  /// No Librescoot units under any name: stock and minimal both. Every
  /// redis-backed step here is written against Librescoot's schema, so both
  /// route around them.
  bool get _mdbLacksLibrescootStack =>
      _mdbStackMissing || _mdbStack == ServiceStack.stock;
  Completer<bool>? _unlockCompleter;
  late final CriticalOperationCoordinator _criticalOperations;
  bool get _isCriticalOperation => _criticalOperations.isCritical;
  bool _windowClosing = false;
  bool _awaitingFinishHandover = false;
  bool _finishCompletionChecking = false;

  bool _finishCompletionExhausted = false;
  bool _finishCompletionConfirmed = false;

  /// Consecutive finish-confirmation passes that found the board's USB ethernet
  /// adapter present but not up. The gadget enumerates well before its service
  /// port carries anything, so one pass proves nothing; this many passes
  /// (about fifteen seconds) is a port that is off, not one that is starting.
  int _mdbUsbLinkDownStreak = 0;
  bool _mdbUsbLinkDownReported = false;
  static const int _mdbUsbLinkDownPasses = 5;
  Process? _caffeinateProcess; // macOS sleep prevention
  int _caffeinateGeneration = 0;
  final WindowCloseCoordinator _windowCloseCoordinator =
      WindowCloseCoordinator();

  StreamSubscription<UsbDevice?>? _deviceSub;

  @override
  void initState() {
    super.initState();
    windowManager.addListener(this);
    _criticalOperations = CriticalOperationCoordinator(
      onChanged: _criticalOperationChanged,
    );
    _usbDetector = UsbDetector();
    _downloadService = DownloadService();
    _updateService = UpdateService();
    _deviceSub = _usbDetector.deviceStream.listen((device) {
      if (!mounted || _windowClosing) return;
      final shouldRefreshFinish =
          device != null && _currentPhase == InstallerPhase.finish;
      setState(() {
        _device = device;
        if (shouldRefreshFinish) _finishCompletionExhausted = false;
      });
      // A laptop reconnect after the handover is our one chance to replace an
      // assumed device-side finish with the completion record's verdict.
      if (!_windowClosing && shouldRefreshFinish) {
        unawaited(_refreshFinishCompletion());
      }
    });
    if (!_isDryRun) _usbDetector.startMonitoring();
    _sshService.setManualPasswordPrompt(_promptManualRootPassword);
    _checkElevation();
    _applyLaunchArgs();
    Future.microtask(_detectResumeState);
    _resolveAvailableChannels();
    _loadAvailableRegions();
    _detectRegionFromIp();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (!launchArgs.autoStart) _sounds.play(InstallerCue.boot);
      unawaited(_checkForInstallerUpdate());
    });
  }

  Future<String?> _promptManualRootPassword({
    required String? version,
    required int previousAttempts,
  }) async {
    if (!mounted) return null;
    final entered = await showDialog<String?>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => _ManualPasswordDialog(
        version: version,
        previousAttempts: previousAttempts,
        maxAttempts: SshService.maxManualPasswordAttempts,
      ),
    );
    if (entered == _ManualPasswordDialog.unknown) {
      // Not knowing it is the common case and it has an answer, so the run
      // ends on where to find one rather than on a failed connection.
      if (mounted) setState(() => _rootPasswordUnknown = true);
      return null;
    }
    return entered;
  }

  /// The user said they do not know the root password, so the connect screen
  /// explains where to get it instead of reporting a login failure.
  bool _rootPasswordUnknown = false;

  /// Set when the RNDIS driver could not be put on the device, because
  /// something else on the machine holds it or because Windows wants a
  /// restart to finish. Carries the diagnosis so the screen can name what
  /// took the port instead of showing a connection error.
  DriverInstallResult? _driverBlocked;

  /// The laptop owed the finish and could not reach the board. On a run with
  /// no trampoline that means the install never happened, so the screen says
  /// so instead of congratulating the owner.
  bool _finishBlocked = false;

  Future<void> _loadAvailableRegions() async {
    final regions = await _downloadService.fetchAvailableRegions();
    if (!mounted || regions.isEmpty) return;
    setState(() {
      _publishedRegions = regions;
      _availableRegions = regions;
      // Keep launch-argument and IP selections when the live list arrives.
      final selected = _downloadState.selectedRegion;
      if (selected != null) {
        _downloadState.selectedRegion =
            regions.where((r) => r.slug == selected.slug).firstOrNull ??
            (_localTiles != null ? selected : null);
        if (_localTiles != null &&
            !regions.any((r) => r.slug == selected.slug)) {
          _availableRegions = [...regions, selected];
        }
      }
    });
  }

  Future<void> _detectRegionFromIp() async {
    if (_downloadState.selectedRegion != null) {
      return; // already set (e.g. from launch args)
    }
    final slug = await Region.detectSlugFromIp();
    if (slug == null || !mounted || _downloadState.selectedRegion != null) {
      return;
    }
    // Only preselect if we actually offer tiles for the detected region.
    final region = _availableRegions.where((r) => r.slug == slug).firstOrNull;
    if (region != null) {
      setState(() => _downloadState.selectedRegion = region);
    }
  }

  void _applyLaunchArgs() {
    final args = launchArgs;
    if (args.channel != null) {
      final ch = DownloadChannel.values
          .where((c) => c.name == args.channel)
          .firstOrNull;
      if (ch != null) _downloadState.channel = ch;
    }
    if (args.region != null) {
      final r = Region.all.where((r) => r.slug == args.region).firstOrNull;
      if (r != null) _downloadState.selectedRegion = r;
    }
    if (args.osmTiles != null || args.valhallaTiles != null) {
      _localTiles = LocalTileSelection.fromPaths(
        mapPath: args.osmTiles,
        routingPath: args.valhallaTiles,
      );
      if (_localTiles!.regionSlug case final slug?) {
        _downloadState.selectedRegion = Region.fromSlug(slug);
        if (!_availableRegions.any((r) => r.slug == slug)) {
          _availableRegions = [
            ..._availableRegions,
            _downloadState.selectedRegion!,
          ];
        }
      }
    }
    if (args.noOfflineMaps) {
      _downloadState.wantsOfflineMaps = false;
    }
    if (args.autoStart) {
      // Auto-advance past welcome to notices on the elevated relaunch.
      // The user already filled in the welcome form on the unelevated
      // parent and clicked Start, so showing Welcome again would just
      // be noise; stop on Notices so the warnings still get read.
      // Use addPostFrameCallback so the first frame paints first
      // (otherwise the user briefly sees nothing while we transition),
      // but don't add a real delay, the old 2 s wait was for channel
      // resolution which Notices doesn't need.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _currentPhase == InstallerPhase.welcome) {
          _setPhase(InstallerPhase.notices);
        }
      });
    }
  }

  Future<void> _checkElevation() async {
    _hostArch = detectHostArchitecture();
    final elevated = await ElevationService.isElevated();
    if (mounted) setState(() => _isElevated = elevated);
  }

  Future<void> _checkForInstallerUpdate() async {
    if (launchArgs.autoStart) return;

    try {
      final update = await _updateService.check(appVersion);
      if (!mounted ||
          update == null ||
          _currentPhase != InstallerPhase.welcome ||
          _isProcessing) {
        return;
      }

      final l10n = AppLocalizations.of(context)!;
      final publishedAt = update.publishedAt;
      final releaseDate = publishedAt?.toIso8601String().substring(0, 10);
      final releaseNotes = update.releaseNotes.trim();
      final openDownloads = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          icon: const Icon(Icons.system_update_alt, size: 36),
          title: Text(
            update.isPrerelease
                ? '${l10n.updateAvailableTitle} (${l10n.updateBetaLabel})'
                : l10n.updateAvailableTitle,
          ),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520, maxHeight: 420),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  DialogProse(
                    l10n.updateAvailableBody(
                      update.latestVersion,
                      update.currentVersion,
                    ),
                    maxWidth: 520,
                  ),
                  if (releaseDate != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      l10n.updatePublishedDate(releaseDate),
                      style: TextStyle(color: Colors.grey.shade400),
                    ),
                  ],
                  if (releaseNotes.isNotEmpty) ...[
                    const SizedBox(height: 20),
                    Text(
                      l10n.updateReleaseNotesTitle,
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 6),
                    MarkdownBody(
                      data: releaseNotes,
                      selectable: true,
                      onTapLink: (_, href, _) {
                        final uri = href == null ? null : Uri.tryParse(href);
                        if (uri != null &&
                            (uri.scheme == 'https' || uri.scheme == 'http')) {
                          unawaited(_openExternalUrl(href!));
                        }
                      },
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(l10n.updateNotNow),
            ),
            FilledButton.icon(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              icon: const Icon(Icons.open_in_new),
              label: Text(l10n.updateOpenDownloads),
            ),
          ],
        ),
      );
      if (openDownloads == true && mounted) {
        await _openExternalUrl(UpdateService.downloadsUri.toString());
      }
    } catch (e) {
      debugPrint('Installer update check failed: $e');
    }
  }

  Future<void> _detectResumeState() async {
    // Detection happens in _autoConnectMdb: no early jumping here.
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    _sounds.dispose();
    _handoffHeartbeat?.cancel();
    unawaited(_debugShell.stop());
    _debugShell.dispose();
    _debugOutput.dispose();
    _debugController.dispose();
    _downloadCancellationToken?.cancel();
    _deviceSub?.cancel();
    _usbDetector.stopMonitoring();
    _updateService.dispose();
    unawaited(_blePinPolling.stop());
    unawaited(_bleAdvRearming.stop());
    _keycardToastTimer?.cancel();
    _keycardAdvanceTimer?.cancel();
    _noRouteRetry?.cancel();
    unawaited(_keycardEvents?.stop());
    _keycardEvents = null;
    _phaseScrollController.dispose();
    if (_unlockCompleter != null && !_unlockCompleter!.isCompleted) {
      _unlockCompleter!.complete(false);
    }
    _allowSleep();
    super.dispose();
  }

  @override
  void onWindowClose() {
    unawaited(_handleWindowClose());
  }

  Future<void> _handleWindowClose() async {
    if (_keycardMasterStartPending != null) {
      final l10n = AppLocalizations.of(context)!;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n.keycardMasterStartPendingClose),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }
    if (!_isDryRun &&
        (_trampolineStartFailed ||
            (_dashboardTransferSkipped && !_deviceFinishArmed))) {
      final l10n = AppLocalizations.of(context)!;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n.restoreScooterBeforeClosing),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }
    final isCritical = _isCriticalOperation;
    if (!isCritical) _windowClosing = true;
    final closed = await _windowCloseCoordinator.requestClose(
      isCritical: isCritical,
      cleanup: _cleanupBeforeClose,
      closeWindow: _exitProcess,
    );
    if (!closed && mounted) {
      _windowClosing = false;
      final l10n = AppLocalizations.of(context)!;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n.cannotQuitWhileFlashing),
          backgroundColor: Colors.red,
        ),
      );
    }
  }

  /// The way out once cleanup is done, the same one the finish screen takes.
  ///
  /// Asking the window manager to destroy the window only posts the quit
  /// message; the runner then tears the engine and the window down from its
  /// destructor chain, and on Windows that teardown dies in flutter_windows.dll
  /// on every close, an access violation and then the fatal callback
  /// exception, with the window sitting there until it does. The log is
  /// written synchronously, so ending the process here loses nothing.
  Future<void> _exitProcess() async => exit(0);

  Future<void> _cleanupBeforeClose() async {
    await runBoundedCleanupActions([
      if (!_mdbFlashOwnershipUncertain) DriverService.restoreAutoPlay,
      if (!_mdbFlashOwnershipUncertain) DiskArbitrationService.disarmWatch,
      if (_btPairingActive ||
          _bleWhitelistDisabled ||
          _pairingVehicleStateChanged)
        () => _stopBluetoothPairing(advance: false),
      if (_keycardLearning ||
          _keycardLearningStarting ||
          _keycardMasterLearning)
        _stopActiveKeycardModes,
    ]);
    await _keycardTearDown().timeout(
      const Duration(seconds: 2),
      onTimeout: () {},
    );
    if (_finishCompletionConfirmed &&
        !_dbcOutcome.isIncomplete &&
        _configurationRestoreVerified &&
        _configurationPostFinalizeVerified) {
      final backup = _configurationBackup;
      if (backup != null) {
        try {
          await _configurationService.deleteBackup(backup);
          _configurationBackup = null;
        } catch (error) {
          debugPrint(
            'Config: could not delete completed backup ${backup.directoryPath}: '
            '$error',
          );
        }
      }
    }
    _allowSleep();
  }

  /// Returns true if the operation should be retried, false if max retries exceeded.
  /// Handles backoff delay and retry counting.
  Future<bool> _shouldRetry(
    String key, {
    int maxRetries = 5,
    int delaySecs = 5,
  }) async {
    _retryCounts[key] = (_retryCounts[key] ?? 0) + 1;
    final count = _retryCounts[key]!;
    if (count >= maxRetries) {
      debugPrint('$key: giving up after $count attempts');
      return false;
    }
    debugPrint('$key: retry $count/$maxRetries in ${delaySecs}s');
    await Future.delayed(Duration(seconds: delaySecs));
    return mounted;
  }

  void _resetRetries(String key) => _retryCounts.remove(key);

  Future<void> _resolveAvailableChannels() async {
    try {
      final channels = await _downloadService.fetchAvailableChannels();
      if (mounted) {
        setState(() {
          _availableChannels = channels;
          _channelsLoading = false;
          _channelsLoadFailed = channels.isEmpty;
          // Default to best available: stable > testing > nightly. But only
          // if the user (or launchArgs --channel=) hasn't already chosen
          // one, otherwise the elevated relaunch's --channel=nightly would
          // get clobbered when this async fetch eventually completes.
          if (channels.isNotEmpty && launchArgs.channel == null) {
            if (channels.containsKey(DownloadChannel.stable)) {
              _downloadState.channel = DownloadChannel.stable;
            } else if (channels.containsKey(DownloadChannel.testing)) {
              _downloadState.channel = DownloadChannel.testing;
            } else if (channels.containsKey(DownloadChannel.nightly)) {
              _downloadState.channel = DownloadChannel.nightly;
            }
          }
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _channelsLoading = false;
          _channelsLoadFailed = true;
        });
      }
    }
  }

  void _retryChannelLoading() {
    if (_channelsLoading) return;
    setState(() {
      _channelsLoading = true;
      _channelsLoadFailed = false;
    });
    unawaited(_resolveAvailableChannels());
  }

  void _setPhase(InstallerPhase phase) {
    final leaving = _currentPhase;
    logJourneyEvent('phase_changed', {'from': leaving.name, 'to': phase.name});
    setState(() {
      if (phase == InstallerPhase.mdbToUms && leaving != phase) {
        _mdbToUmsAttempt.reset();
      }
      if (phase == InstallerPhase.mdbBoot && leaving != phase) {
        _mdbBootAttempt.reset();
      }
      _completedPhases.add(_currentPhase);
      _currentPhase = phase;
      _statusMessage = '';
      _progress = 0.0;
      _isProcessing = false;
    });
    _queueInstallPhaseRecord(phase);
    if (phase != leaving) {
      final cue = cueForPhase(phase);
      if (cue != null) _sounds.play(cue);
    }
    if (leaving == InstallerPhase.keycardSetup &&
        phase != InstallerPhase.keycardSetup) {
      unawaited(_cleanupKeycardPhase());
    }
    if (leaving == InstallerPhase.bluetoothPairing &&
        phase != InstallerPhase.bluetoothPairing &&
        (_blePinPolling.isRunning ||
            _bleAdvRearming.isRunning ||
            _btPairingActive ||
            _bluetoothPairingStarting ||
            _bleWhitelistDisabled ||
            _pairingVehicleStateChanged)) {
      unawaited(_stopBluetoothPairing(advance: false));
    }
    if (phase == InstallerPhase.cbbReconnect) {
      _cbbPollAbandoned = false;
      _cbbAutoCheckStarted = false;
    } else if (leaving == InstallerPhase.cbbReconnect) {
      _cbbPollAbandoned = true;
    }
    if (leaving == InstallerPhase.mdbConnect && phase != leaving) {
      _noRouteRetry?.cancel();
      _noRouteRetryStart = null;
    }
    if (phase == InstallerPhase.keycardSetup && leaving != phase) {
      _beginKeycardSetupPreparation();
    }
    if (phase == InstallerPhase.finish && leaving != phase) {
      unawaited(_startFinishEntry());
    }
    if (leaving == InstallerPhase.dbcFlash && phase != leaving) {
      _handoffHeartbeat?.cancel();
    }
    if (phase == InstallerPhase.dbcFlash) {
      _dbcFlashWatchStarted = false;
      _dbcUsbDisconnected = false;
      _dbcDisconnectedAt = null;
      _dbcShowingStatus = false;
    }
    if (phase == InstallerPhase.bluetoothPairing) {
      _fetchBleMac();
      _beginKeycardSetupPreparation();
    }
    if (phase == InstallerPhase.mdbToUms && leaving != phase) {
      Future.microtask(_startMdbToUms);
    }
    if (phase == InstallerPhase.mdbBoot && leaving != phase) {
      Future.microtask(_startMdbBoot);
    }
  }

  void _queueInstallPhaseRecord(InstallerPhase phase) {
    if (_isDryRun ||
        _deviceFinishArmed ||
        _resumeStillRunning ||
        phase == InstallerPhase.mdbConnect ||
        phase == InstallerPhase.resumeDetected ||
        !_sshService.isConnected) {
      return;
    }
    final sequence = ++_installStateSequence;
    final content = serializeInstallRunState(
      runId: _installRunId,
      actor: 'installer',
      stage: phase.name,
      sequence: sequence,
    );
    _installStateWriteQueue = _installStateWriteQueue
        .then((_) async {
          if (_deviceFinishArmed || !_sshService.isConnected) return;
          await _sshService.writeInstallRunState(
            runId: _installRunId,
            content: content,
          );
        })
        .catchError((Object error) {
          debugPrint(
            'UI: could not record installer phase ${phase.name}: $error',
          );
        });
  }

  /// Read the scooter's BLE MAC from the MDB so the user can match it against
  /// the device they're pairing to. Best-effort; leaves _bleMac null on error.
  Future<void> _fetchBleMac() async {
    if (_isDryRun || !_sshService.isConnected) return;
    try {
      final out = (await _sshService.runCommand(
        'redis-cli hget ble mac-address',
        timeout: const Duration(seconds: 15),
      )).trim();
      if (mounted && out.isNotEmpty) {
        setState(() => _bleMac = out.toUpperCase());
      }
    } catch (e) {
      debugPrint('UI: BLE MAC fetch failed: $e');
    }
  }

  /// Park the two settings that interfere with a long-running install:
  /// auto-standby (would suspend the MDB mid-install) and the alarm (would
  /// trip on motion while we're working). Both are persisted by
  /// settings-service, so [_onEnterFinish] undoes them before we reapply the
  /// user's actual choices: see [_resetPersistedSettings], which restores the
  /// copy [_backupPersistedSettings] took on the routes that keep /data.
  /// Best-effort: older images may not know these keys.
  Future<void> _disableInstallerHazards({required String label}) async {
    if (_isDryRun || !_sshService.isConnected) return;
    try {
      await _sshService.runCommand('lsc set scooter.auto-standby-seconds 0');
      debugPrint('UI: scooter.auto-standby-seconds=0 ($label)');
    } catch (e) {
      debugPrint(
        'UI: failed to set scooter.auto-standby-seconds=0 at $label (ok): $e',
      );
    }
    try {
      await _sshService.runCommand('lsc set alarm.enabled false');
      debugPrint('UI: alarm.enabled=false ($label)');
    } catch (e) {
      debugPrint('UI: failed to set alarm.enabled=false at $label (ok): $e');
    }
    await _disarmAlarm(label: label);
  }

  /// The runtime half of disabling the alarm, which is the half that works on
  /// a board with no settings-service.
  ///
  /// `alarm.enabled` propagates via a publish, and if alarm-service is
  /// mid-restart, was already armed when the flag was set, or the publish gets
  /// dropped, the FSM can stay in an armed state. Pushing a disarm onto the
  /// command queue drops it to Disarmed regardless of how the setting
  /// propagated. The stage-0 image ships valkey, so this lands there too.
  Future<void> _disarmAlarm({required String label}) async {
    if (_isDryRun || !_sshService.isConnected) return;
    try {
      await _sshService.redisLpush('scooter:alarm', 'disarm');
      debugPrint('UI: scooter:alarm disarm ($label)');
    } catch (e) {
      debugPrint('UI: failed to push scooter:alarm disarm at $label (ok): $e');
    }
  }

  /// Where the pre-install copy of the persisted settings lives. Top level
  /// of /data rather than /data/installer so it does not depend on that
  /// directory surviving the run. Only the restore removes it: generic
  /// cleanup used to, and a run that died between the park and the restore
  /// then left the parked values looking like the user's own settings for
  /// the next run to back up and faithfully put back.
  static const _settingsBackupPath = '/data/settings.toml.preinstall';

  /// Write-once snapshot of the settings as the first installer run ever
  /// found them. Never overwritten, never deleted. It is the fallback when
  /// an upgrade reaches the restore with no [_settingsBackupPath] to put
  /// back: the user's settings from their last install beat the shipped
  /// defaults as a guess, and both beat leaving ours in place.
  static const _settingsDefaultPath = '/data/settings.toml.default';

  /// Copy the persisted settings aside before the installer parks any of
  /// them. Runs at connect time, before the first `lsc set`, so the copy is
  /// the user's own state rather than ours. Idempotent: a second connect in
  /// the same session must not overwrite the first copy with one that
  /// already has our overrides baked in.
  ///
  /// A clean install reformats /data and takes this with it, which is
  /// correct: there is nothing to restore on a board that was erased.
  Future<void> _backupPersistedSettings() async {
    if (_isDryRun || !_sshService.isConnected) return;
    try {
      await _sshService.runCommand(
        'if [ -f /data/settings.toml ]; then '
        'if [ ! -f $_settingsBackupPath ]; then '
        'cp /data/settings.toml $_settingsBackupPath; fi; '
        'if [ ! -f $_settingsDefaultPath ]; then '
        'cp /data/settings.toml $_settingsDefaultPath; fi; '
        'fi',
      );
      debugPrint('UI: settings backed up to $_settingsBackupPath');
    } catch (e) {
      debugPrint('UI: failed to back up persisted settings (ok): $e');
    }
  }

  /// Read the cards the board knows now, while it still knows them. Read
  /// from the file rather than asked of keycard-service, which is stopped
  /// for most of a run and absent on a stock board.
  Future<void> _captureBoardKeycards() async {
    if (_isDryRun) return;
    try {
      final out = await _sshService.runCommand(
        'cat /data/keycard/authorized_uids.txt 2>/dev/null; true',
        timeout: const Duration(seconds: 20),
      );
      _keycardCapturedUids = parseKeycardUidFile(out);
      debugPrint(
        'UI: captured ${_keycardCapturedUids.length} keycard(s) from the board',
      );
    } catch (e) {
      debugPrint('UI: could not read the board keycards (ok): $e');
    }
  }

  Future<void> _startFinishEntry() async {
    if (!_finishAttempt.isRunning) _finishAttempt.reset();
    final generation = _finishAttempt.begin();
    if (generation == null) {
      debugPrint('UI: finish entry already running, not starting another');
      return;
    }
    final criticalOperation = _acquireCriticalOperation();
    try {
      await _onEnterFinish();
      _finishAttempt.complete(generation);
    } catch (e, stack) {
      _finishAttempt.fail(generation, e);
      debugPrint('UI: finish entry failed: $e\n$stack');
      if (mounted) {
        final failureState = finishEntryFailureState();
        setState(() {
          _finishBlocked = failureState.blocked;
          _awaitingFinishHandover = failureState.awaitingHandover;
        });
      }
    } finally {
      criticalOperation.release();
    }
  }

  /// Completes a laptop-owned finish or leaves it to the device coordinator.
  Future<void> _onEnterFinish() async {
    // Read before the first await: reaching for the context after one is how
    // a disposed widget turns a best-effort settings write into a crash.
    final lang = Localizations.localeOf(context).languageCode;
    final handoverL10n = AppLocalizations.of(context)!;

    if (_isDryRun) {
      if (mounted) setState(() => _awaitingFinishHandover = false);
      return;
    }
    // A matching record prevents a second restore from consuming the settings
    // backup again. No answer may simply mean the device owns the disconnected
    // finish.
    var reported = await _deviceReportedFinished();
    _recordDeviceCompletion(reported);
    var todo = finishHandover(
      dryRun: _isDryRun,
      linkUp: _sshService.isConnected,
      deviceArmed: _deviceFinishArmed,
      deviceReported: reported,
    );

    // Owed but unreachable. The link is the only way to hand it over and a
    // dropped session is usually momentary, so ask once more before treating
    // it as lost.
    if (todo == FinishHandover.blocked) {
      try {
        await _sshService.ensureConnected('finish');
        reported = await _deviceReportedFinished();
        _recordDeviceCompletion(reported);
        todo = finishHandover(
          dryRun: _isDryRun,
          linkUp: _sshService.isConnected,
          deviceArmed: _deviceFinishArmed,
          deviceReported: reported,
        );
      } catch (e) {
        debugPrint('UI: could not reconnect for the finish: $e');
      }
    }

    if (todo == FinishHandover.blocked) {
      // Never the success screen. On this route the finish IS the install:
      // the artifact is staged, nothing has been queued to install it, and
      // nothing else will.
      debugPrint('UI: the finish is owed and the link is gone');
      if (mounted) {
        setState(() {
          _finishBlocked = true;
          _awaitingFinishHandover = false;
        });
      }
      return;
    }

    // Owed on paper, but the device may be mid-way through it: the
    // coordinator running, or phases still queued for a boot. Re-arming on
    // top of that stages a second copy of the artifact phase over one that
    // may be writing, wipes the completion record, and starts a second
    // coordinator beside the first. That run finishes on its own.
    if (todo == FinishHandover.run &&
        _deviceFinishArmed &&
        !_dbcOutcome.isIncomplete &&
        await _sshService.installPhasesActive()) {
      debugPrint('UI: the device still has phases to run, not re-arming');
      todo = FinishHandover.none;
    }

    if (todo == FinishHandover.none) {
      debugPrint('UI: nothing for the laptop to finish (reported=$reported)');
      if (mounted) setState(() => _awaitingFinishHandover = false);
      return;
    }

    if (mounted) setState(() => _awaitingFinishHandover = true);

    // Install the wait plan before updating its status.
    _beginWait([
      WaitStep(
        label: handoverL10n.finishHandoverRestoring,
        typical: const Duration(seconds: 25),
      ),
      WaitStep(
        label: handoverL10n.finishHandoverTitle,
        typical: const Duration(seconds: 20),
      ),
    ]);
    _setStatus(handoverL10n.finishHandoverRestoring);

    // Kill the green success-blink (and the amber guard) before anything
    // else. The vehicle-service restart below tears down the transient
    // systemd-run units anyway, but if it doesn't fire (or doesn't fire
    // promptly) this is what keeps the scooter from sitting in standby with the LP5562
    // blinking green until someone power-cycles it.
    await _stopBootLedBlink();

    // Stage finalize before cleanup. Queued phases keep the coordinator alive
    // so the next boot can recover a detached run.
    try {
      // Before the first upload, not as part of the coordinator install that
      // follows it. uploadFile does not create directories, so without this
      // the first phase fails its chmod and the catch below swallows the rest
      // of the staging with it.
      await _sshService.runCommand(
        'mkdir -p ${SshService.installerScriptsDir}',
      );
      await _sshService.uploadFile(
        Uint8List.fromList(
          utf8.encode(
            FinalizeScript.render(
              template: await FinalizeScript.loadTemplate(),
              mdbAction: (_plan?.mdb.action ?? BoardAction.cleanInstall).name,
              runId: _installRunId,
              mode: (_plan?.needsMdbStage0 ?? false) ? 'flash' : 'upgrade',
              language: (lang == 'en' || lang == 'de') ? lang : '',
              channel: _downloadState.channel.name,
              dbcVersion: _deviceFinishArmed ? (_dbcState.version ?? '') : '',
              dbcAction: (_plan?.dbc.action ?? BoardAction.leave).name,
              releaseTag: _downloadState.releaseTag ?? '',
              region: _dashboardTransferSkipped
                  ? ''
                  : (_downloadState.selectedRegion?.slug ?? ''),
              dashboardResult: _dbcOutcome.isIncomplete
                  ? 'incomplete'
                  : _dashboardTransferSkipped
                  ? 'skipped'
                  : ((_plan?.needsHandoff ?? false)
                        ? 'complete'
                        : 'not-requested'),
              completionSound: _completionSound,
              preserveSettings:
                  _configurationBackup?.categories.contains(
                    ConfigurationCategory.settings,
                  ) ??
                  false,
            ),
          ),
        ),
        FinalizeScript.remotePath,
      );
      debugPrint('UI: staged ${FinalizeScript.phaseName}');

      // A run that never handed off to the trampoline has nothing queued yet,
      // and its MDB artifact is staged but not installed. Queue the same two
      // phases the trampoline would have, so a dashboard-less plan finishes
      // the same way: install, one reboot, hand back.

      await _sshService.uploadFile(
        Uint8List.fromList(
          utf8.encode(
            MdbArtifactScript.render(
              template: await MdbArtifactScript.loadTemplate(),
              runId: _installRunId,
              artifactPath: _stagedMdbArtifactPath(),
            ),
          ),
        ),
        MdbArtifactScript.remotePath,
      );
      await _sshService.uploadFile(
        Uint8List.fromList(
          utf8.encode(
            RebootPhaseScript.render(
              template: await RebootPhaseScript.loadTemplate(),
              runId: _installRunId,
            ),
          ),
        ),
        RebootPhaseScript.remotePath,
      );
      debugPrint(
        'UI: staged ${MdbArtifactScript.phaseName} and '
        '${RebootPhaseScript.phaseName}',
      );
    } catch (e) {
      debugPrint('UI: could not stage the install phases: $e');
      rethrow;
    }

    // Wipe installer staging from /data before we hand the vehicle back, so
    // the user doesn't carry a few hundred MB of leftover image/tile files
    // around forever. Selective now: the record and both halves' logs live in
    // there too. Skipped in non-release builds so devs can poke at the
    // trampoline state after a failed run.
    if (kReleaseMode) {
      await _cleanupMdb();
    } else {
      debugPrint('UI: skipping MDB cleanup (non-release build)');
    }

    // After the sweep, which is selective and keeps the history, but before
    // the handover, which takes the link down. The board's half of the run is
    // already in there; this is the laptop's.
    final logPath = LogService.filePath;
    if (logPath != null) {
      await _sshService.keepInstallerLog(
        runId: _installRunId,
        localPath: logPath,
      );
    }
    await _sshService.trimInstallHistory();

    // Hand the rest to the board. The coordinator installs the MDB artifact,
    // reboots once to activate it, and hands the vehicle back on the far
    // side. All three take the link down in turn, which is why it is detached
    // and why nothing below can rely on SSH surviving.
    try {
      await _armInstallPhases(
        expectDbcPhase:
            (_plan?.needsHandoff ?? false) &&
            _deviceFinishArmed &&
            !_dbcOutcome.isIncomplete,
      );
      await _sshService.startInstallPhasesDetached();
      _deviceFinishArmed = true;
      debugPrint('UI: handed off to the coordinator');
    } catch (e) {
      debugPrint('UI: failed to start the install phases: $e');
      rethrow;
    }

    // The detached finish can outlive this connection. The completion cue is
    // visible on the scooter; only a matching device record verifies it here.
    _setStatus(handoverL10n.finishHandoverTitle);
    // A moment for the detached coordinator to be running before the link is
    // dropped underneath it, then let go rather than waiting to be cut off.
    await Future.delayed(const Duration(seconds: 2));
    _sshService.disconnect();
    if (mounted) setState(() => _awaitingFinishHandover = false);
  }

  /// Whether the device wrote the completion record its autonomous finish
  /// ends with. Null when the question could not be put: the answer then says
  /// nothing about the install, only that there is no link to ask over, and
  /// every step of the laptop-side finish needs that same link.
  Future<InstallCompletionOutcome?> _deviceReportedFinished() async {
    try {
      final out = await _sshService.runCommand(
        'cat ${SshService.installerLastInstall} 2>/dev/null || '
        'cat ${SshService.legacyLastInstall} 2>/dev/null; true',
        timeout: const Duration(seconds: 20),
      );
      return TrampolineStatus.parseCompletionRecord(
        out,
      ).completionFor(_recoveredRunId ?? _installRunId);
    } catch (e) {
      debugPrint('UI: could not read the completion record ($e)');
      return null;
    }
  }

  void _recordDeviceCompletion(
    InstallCompletionOutcome? outcome, {
    bool verifyDashboard = false,
  }) {
    if (!mounted ||
        outcome == null ||
        outcome == InstallCompletionOutcome.notComplete) {
      return;
    }
    setState(() {
      _finishCompletionConfirmed = true;
      if (outcome == InstallCompletionOutcome.incomplete) {
        _dbcOutcome = _DbcOutcome.incomplete;
        _dbcOutcomeReason ??= AppLocalizations.of(
          context,
        )!.dbcFinishedWithoutCompletionReason;
      } else if (verifyDashboard && !_dbcOutcome.isIncomplete) {
        _dbcOutcome = _DbcOutcome.verified;
        _dbcOutcomeReason = null;
        _dbcFailureDetails = null;
      }
    });
    if (outcome == InstallCompletionOutcome.complete) {
      if (_configurationBackup != null && !_configurationRestoreVerified) {
        setState(() {
          _configurationBackupError = ConfigurationRestoreException(
            _configurationBackup!.directoryPath,
            'Configuration restoration was not verified.',
          ).toString();
        });
      } else {
        unawaited(_verifyConfigurationAfterFinalization());
      }
    }
  }

  Future<void> _verifyConfigurationAfterFinalization({
    bool reconnect = false,
  }) async {
    final backup = _configurationBackup;
    if (backup == null ||
        !_configurationRestoreVerified ||
        _configurationPostFinalizeVerified ||
        _configurationPostFinalizeVerificationInFlight) {
      return;
    }
    setState(() {
      _configurationPostFinalizeVerificationInFlight = true;
      _configurationBackupError = null;
    });
    try {
      await _prepareMdbStatusConnection(forceReconnect: reconnect);
      await _configurationService.verify(backup, afterFinalization: true);
      if (!mounted) return;
      setState(() {
        _configurationPostFinalizeVerified = true;
        _configurationBackupError = null;
      });
      debugPrint('UI: restored configuration verified after finalization');
    } catch (error) {
      if (!mounted) return;
      setState(() => _configurationBackupError = error.toString());
      debugPrint('UI: post-finalization configuration verification failed');
    } finally {
      if (mounted) {
        setState(() => _configurationPostFinalizeVerificationInFlight = false);
      }
    }
  }

  /// Refresh the final-screen verdict after the laptop can reach the MDB
  /// again. USB Ethernet returns before sshd and before finalization finish,
  /// so one connection attempt and one record read are both racy. Keep this
  /// read-only probe alive long enough for the autonomous reboot/finalizer.
  Future<void> _refreshFinishCompletion() async {
    if (_isDryRun ||
        _finishCompletionConfirmed ||
        _finishCompletionChecking ||
        _finishCompletionExhausted) {
      return;
    }
    final generation = _dbcUploadGeneration;
    setState(() => _finishCompletionChecking = true);
    try {
      const attempts = 80;
      for (var attempt = 1; attempt <= attempts; attempt++) {
        if (!_ownsDbcUpload(generation) || _finishCompletionConfirmed) return;
        try {
          await _prepareMdbStatusConnection();
          if (!_ownsDbcUpload(generation)) return;
          final completed = await _deviceReportedFinished();
          if (!_ownsDbcUpload(generation)) return;
          if (completed != null &&
              completed != InstallCompletionOutcome.notComplete) {
            _recordDeviceCompletion(completed, verifyDashboard: true);
            debugPrint('UI: autonomous finish confirmed after reconnect');
            return;
          }
        } catch (e) {
          debugPrint(
            'UI: finish confirmation attempt $attempt/$attempts failed: $e',
          );
          // The board is up and enumerating, its service port is what is not
          // carrying traffic. Saying nothing here leaves an operator watching
          // a retry loop that looks the same as a slow boot, and the fix is on
          // the vehicle, not on the cable.
          if (_mdbUsbLinkDownStreak >= _mdbUsbLinkDownPasses &&
              !_mdbUsbLinkDownReported) {
            _mdbUsbLinkDownReported = true;
            _mdbUsbLinkDownStreak = 0;
            debugPrint(
              'UI: the board is present but its usb0 link is down; '
              'not a cable or driver problem',
            );
            if (mounted) {
              setState(() {});
              _setStatus(AppLocalizations.of(context)!.mdbUsbLinkDown);
            }
          }
        }
        if (attempt < attempts) {
          await Future.delayed(const Duration(seconds: 3));
        }
      }
      debugPrint('UI: autonomous finish was not confirmed before timeout');
      if (mounted) setState(() => _finishCompletionExhausted = true);
    } finally {
      if (_ownsDbcUpload(generation)) {
        setState(() => _finishCompletionChecking = false);
      }
    }
  }

  Future<DeviceInfo?> _prepareMdbStatusConnection({
    bool forceReconnect = false,
  }) async {
    if (forceReconnect) _sshService.disconnect();
    if (_sshService.isConnected) return _mdbInfo;
    await _ensureDriverBinding();
    final iface = await NetworkService().findLibrescootInterface();
    if (iface != null && !iface.isUp) {
      _mdbUsbLinkDownStreak += 1;
    } else {
      // No adapter at all is "not there yet": the board is still booting, and
      // reporting the service port as switched off would be wrong.
      _mdbUsbLinkDownStreak = 0;
      _mdbUsbLinkDownReported = false;
    }
    if (iface != null) await NetworkService().configureInterface(iface);
    return await _sshService.connectToMdbForStatus();
  }

  Future<void> _retryFinishCompletion() async {
    if (_finishCompletionChecking) return;
    setState(() => _finishCompletionExhausted = false);
    _sshService.disconnect();
    await _refreshFinishCompletion();
  }

  /// Progress for the transfer running beside the current phase. It gets the
  /// overlay's second line rather than the status the phase is reporting.
  void _setBackgroundStatus(String? message, {double? progress}) {
    if (!mounted) return;
    setState(() {
      _bgTaskLabel = message;
      _bgTaskProgress = progress;
    });
  }

  void _setStatus(String message, {double? progress, InstallerCue? cue}) {
    if (cue != null && message != _statusMessage) _sounds.play(cue);
    if (message.isNotEmpty) appendLog(message);
    // A wait's steps are its status messages, so a phase advances itself just
    // by saying what it is doing. No second set of call sites to keep in step
    // with the first.
    if (message.isNotEmpty && _waitSteps.isNotEmpty) {
      final now = DateTime.now();
      _waitLog.add(
        '${now.hour.toString().padLeft(2, '0')}:'
        '${now.minute.toString().padLeft(2, '0')}:'
        '${now.second.toString().padLeft(2, '0')} $message',
      );
      if (_waitLog.length > 60) _waitLog.removeAt(0);
      final at = _waitSteps.indexWhere((step) => step.matches(message));
      if (at > _waitStep) {
        _waitStep = at;
        _waitStepStartedAt = now;
        // The bar belongs to the step that reported it. Carrying it into the
        // next one shows a figure that describes work already finished. Zero
        // reads as indeterminate at every consumer.
        if (progress == null) _progress = 0.0;
      }
    }
    setState(() {
      _statusMessage = message;
      if (progress != null) _progress = progress;
    });
  }

  final _debugController = TextEditingController();

  /// Bumped for every line the debug shell appends, so an open log dialog
  /// redraws as output streams in.
  final _debugOutput = ValueNotifier<int>(0);
  late final _debugShell = DebugShell(
    appendLine: (line) {
      appendLogRaw(line);
      _debugOutput.value++;
    },
  );

  void _showLogDialog() {
    final l10n = AppLocalizations.of(context)!;
    var debugShellOpen = false;
    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          Future<void> runDebugCommand() async {
            final cmd = _debugController.text;
            if (cmd.trim().isEmpty) return;
            if (_debugShell.running) {
              appendLogRaw(l10n.debugCommandStillRunning);
              _debugOutput.value++;
              return;
            }
            _debugController.clear();
            await _debugShell.run(cmd);
          }

          return AlertDialog(
            constraints: const BoxConstraints(maxWidth: 760),
            title: Text(l10n.logDebugShell),
            content: SizedBox(
              width: 700,
              height: 500,
              child: ListenableBuilder(
                listenable: Listenable.merge([_debugShell, _debugOutput]),
                builder: (ctx, _) => Column(
                  children: [
                    Expanded(
                      child: SingleChildScrollView(
                        reverse: true,
                        child: SelectableText(
                          installerLog.join('\n'),
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11,
                          ),
                        ),
                      ),
                    ),
                    if (LogService.filePath != null)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: SelectableText(
                          l10n.logFilePath(LogService.filePath!),
                          style: TextStyle(
                            fontSize: 11,
                            color: kTextPrimary.withValues(alpha: 0.6),
                          ),
                        ),
                      ),
                    const Divider(),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        onPressed: () => setDialogState(
                          () => debugShellOpen = !debugShellOpen,
                        ),
                        icon: Icon(
                          debugShellOpen
                              ? Icons.expand_less
                              : Icons.expand_more,
                          size: 18,
                        ),
                        label: Text(l10n.debugShell),
                      ),
                    ),
                    if (debugShellOpen)
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _debugController,
                              autofocus: true,
                              style: const TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 12,
                              ),
                              decoration: InputDecoration(
                                hintText: l10n.debugCommandHint,
                                isDense: true,
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 8,
                                ),
                              ),
                              onSubmitted: (_) => runDebugCommand(),
                            ),
                          ),
                          if (_debugShell.running)
                            IconButton(
                              icon: const Icon(Icons.stop),
                              tooltip: l10n.debugStopCommand,
                              onPressed: () => unawaited(_debugShell.stop()),
                            )
                          else
                            IconButton(
                              icon: const Icon(Icons.play_arrow),
                              onPressed: runDebugCommand,
                            ),
                        ],
                      ),
                  ],
                ),
              ),
            ),
            actions: [
              if (LogService.filePath != null)
                TextButton.icon(
                  onPressed: () => LogService.revealInFileManager(),
                  icon: const Icon(Icons.folder_open, size: 16),
                  label: Text(l10n.revealLogFile),
                ),
              TextButton(
                onPressed: () async {
                  await _copyToClipboard(installerLog.join('\n'));
                  if (ctx.mounted) Navigator.pop(ctx);
                },
                child: Text(l10n.copyToClipboard),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(l10n.closeButton),
              ),
            ],
          );
        },
      ),
    );
  }

  /// Puts [text] on the clipboard the user actually pastes from.
  ///
  /// Flutter's Clipboard writes to the pasteboard of the session the process
  /// belongs to, which on macOS is root's once the installer has elevated,
  /// and nothing pastes out of that one. pbcopy via launchctl asuser reaches
  /// the logged-in user's instead.
  Future<void> _copyToClipboard(String text) async {
    if (!Platform.isMacOS) {
      await Clipboard.setData(ClipboardData(text: text));
      return;
    }
    try {
      final uid = (await Process.run('stat', [
        '-f',
        '%u',
        '/dev/console',
      ])).stdout.toString().trim();
      final (exe, args, env) = LogService.pbcopyCommand(uid);
      final proc = await Process.start(exe, args, environment: env);
      proc.stdin.write(text);
      await proc.stdin.close();
      await proc.exitCode.timeout(
        const Duration(seconds: 5),
        onTimeout: () {
          proc.kill();
          throw TimeoutException('pbcopy did not finish');
        },
      );
    } catch (e) {
      debugPrint('Clipboard: pbcopy failed ($e), falling back to Flutter');
      await Clipboard.setData(ClipboardData(text: text));
    }
  }

  void _criticalOperationChanged(bool critical) {
    if (!mounted) return;
    setState(() {});
    if (critical) {
      _usbDetector.stopMonitoring();
      debugPrint('USB detector: paused during critical operation');
      _preventSleep();
    } else {
      if (!_isDryRun) _usbDetector.startMonitoring();
      debugPrint('USB detector: resumed after critical operation');
      _allowSleep();
    }
  }

  CriticalOperationLease _acquireCriticalOperation() =>
      _criticalOperations.acquire();

  void _preventSleep() {
    if (Platform.isMacOS) {
      final generation = ++_caffeinateGeneration;
      _caffeinateProcess?.kill();
      _caffeinateProcess = null;
      Process.start('caffeinate', ['-s'])
          .then((p) {
            if (generation != _caffeinateGeneration || !_isCriticalOperation) {
              p.kill();
              return;
            }
            _caffeinateProcess = p;
            debugPrint(
              'UI: sleep prevention started (caffeinate pid ${p.pid})',
            );
          })
          .catchError((_) {});
    }
  }

  void _allowSleep() {
    _caffeinateGeneration++;
    if (_caffeinateProcess != null) {
      debugPrint('UI: sleep prevention stopped');
      _caffeinateProcess!.kill();
      _caffeinateProcess = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return PopScope(
      canPop: !_isCriticalOperation,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _isCriticalOperation) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(l10n.cannotQuitWhileFlashing),
              backgroundColor: Colors.red,
            ),
          );
        }
      },
      child: Scaffold(
        body: Stack(
          children: [
            Column(
              children: [
                // Elevation is handled at flash time via pkexec/sudo, no warning needed
                Expanded(
                  child: Row(
                    children: [
                      PhaseSidebar(
                        currentPhase: _currentPhase,
                        completedPhases: _completedPhases,
                        skippedPhases: _skippedPhases,
                        upgradingSteps: _upgradingSteps,
                        dbcMapsOnly: _dbcMapsOnly,
                        downloadItems: _downloadState.items,
                        statusMessage:
                            _currentPhase == InstallerPhase.finish &&
                                !_awaitingFinishHandover
                            ? null
                            : _statusMessage,
                        isBusy: _isProcessing,
                        progress: _progress,
                        onShowLog: _showLogDialog,
                      ),
                      Expanded(
                        child: Column(
                          children: [
                            Expanded(
                              child: LayoutBuilder(
                                builder: (context, constraints) {
                                  // A PhaseLayout owns its own title, scrolling
                                  // and action bar, so it needs the height
                                  // rather than a scroll view around it. Phases
                                  // not yet moved over keep the old behaviour:
                                  // one scroll for the whole screen.
                                  final content = _buildPhaseContent(l10n);
                                  if (content is PhaseLayout ||
                                      content is OwnsPhaseLayout ||
                                      content is WaitScaffold) {
                                    return content;
                                  }
                                  return Scrollbar(
                                    controller: _phaseScrollController,
                                    thumbVisibility: true,
                                    child: SingleChildScrollView(
                                      controller: _phaseScrollController,
                                      padding: const EdgeInsets.all(32),
                                      child: ConstrainedBox(
                                        constraints: BoxConstraints(
                                          minHeight: constraints.maxHeight - 64,
                                        ),
                                        child: Center(child: content),
                                      ),
                                    ),
                                  );
                                },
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
          ],
        ),
      ),
    );
  }

  Widget _buildPhaseContent(AppLocalizations l10n) {
    if (_showElevatedHandoff) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.open_in_new, size: 48, color: kAccent),
            const SizedBox(height: 16),
            Text(
              l10n.installationContinuesInNewWindow,
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            Text(
              l10n.youCanCloseThisWindow,
              style: TextStyle(color: Colors.grey.shade400),
            ),
          ],
        ),
      );
    }
    final content = _phaseContent(l10n);
    // Waits draw over the screen the user just left, so only screens with
    // something to show get remembered. Decided by what was built, not by
    // which phase built it: a phase that turns into a wait partway through
    // would otherwise capture its own wait as the backdrop of the next
    // rebuild, one level deeper every time.
    if (content is! WaitScaffold) _frozenBackdrop = content;
    return content;
  }

  Widget _phaseContent(AppLocalizations l10n) {
    final blocked = _driverBlocked;
    if (blocked != null) return _buildDriverBlocked(l10n, blocked);

    return switch (_currentPhase) {
      InstallerPhase.welcome => _buildWelcome(l10n),
      InstallerPhase.notices => _buildNotices(l10n),
      InstallerPhase.physicalPrep => _buildPhysicalPrep(l10n),
      InstallerPhase.mdbConnect => _buildMdbConnect(l10n),
      InstallerPhase.resumeDetected => _buildResumeDetected(l10n),
      InstallerPhase.healthCheck => _buildHealthCheck(l10n),
      InstallerPhase.installPlan => _buildInstallPlan(l10n),
      InstallerPhase.configurationConfirmation =>
        _buildConfigurationConfirmation(l10n),
      InstallerPhase.mdbToUms => _buildMdbToUms(l10n),
      InstallerPhase.mdbFlash => _buildMdbFlash(l10n),
      InstallerPhase.scooterPrep => _buildScooterPrep(l10n),
      InstallerPhase.mdbBoot => _buildMdbBoot(l10n),
      InstallerPhase.mdbArtifact => _buildMdbArtifact(l10n),
      InstallerPhase.cbbReconnect => _buildCbbReconnect(l10n),
      InstallerPhase.dbcPrep => _buildDbcPrep(l10n),
      InstallerPhase.dbcFlash => _buildDbcFlash(l10n),
      InstallerPhase.reconnect => _buildReconnect(l10n),
      InstallerPhase.bluetoothPairing => _buildBluetoothPairing(l10n),
      InstallerPhase.keycardSetup => _buildKeycardSetup(l10n),
      InstallerPhase.finish => _buildFinish(l10n),
    };
  }

  /// A wait: the previous screen, dimmed and inert, with the overlay over it.
  /// The sidebar sits outside this and stays lit, so the step list keeps
  /// running while the card explains what the board is doing.
  Widget _waitPhase({
    required String title,
    String? warning,
    double? progress,
    List<Widget> actions = const [],
    bool showBackground = true,
  }) {
    return WaitScaffold(
      backdrop: _frozenBackdrop,
      overlay: WaitOverlay(
        title: title,
        steps: _waitSteps,
        currentStep: _waitStep,
        startedAt: _waitStartedAt ?? DateTime.now(),
        stepStartedAt: _waitStepStartedAt,
        progress: progress,
        warning: warning,
        logTail: _waitLog,
        actions: actions,
        backgroundLabel: showBackground ? _bgTaskLabel : null,
        backgroundProgress: showBackground ? _bgTaskProgress : null,
      ),
    );
  }

  /// Start a wait at its first step. Called where the work begins, not where
  /// the screen is built, so a rebuild cannot restart the clock.
  void _beginWait(List<WaitStep> steps) {
    final now = DateTime.now();
    _waitSteps = steps;
    _waitStep = 0;
    _waitStartedAt = now;
    _waitStepStartedAt = now;
    _waitLog.clear();
  }

  Future<void> _showLocalTilePicker() async {
    final choice = await showDialog<LocalTileChoice>(
      context: context,
      builder: (context) => LocalTilePicker(
        regions: _publishedRegions,
        selectedRegion: _downloadState.selectedRegion,
        initialSelection: _localTiles,
      ),
    );
    if (!mounted || choice == null) return;
    _updateDownloadSelection(() {
      _localTiles = choice.selection;
      _downloadState.selectedRegion = choice.region;
      if (choice.region != null &&
          !_availableRegions.any((r) => r.slug == choice.region!.slug)) {
        _availableRegions = [..._availableRegions, choice.region!];
      }
      if (choice.selection != null) _downloadState.wantsOfflineMaps = true;
    });
  }

  Widget _buildWelcome(AppLocalizations l10n) {
    final needsAdmin = Platform.isWindows && !_isElevated;
    return PhaseLayout(
      title: l10n.welcomeHeading,
      subtitle: l10n.welcomeSubheading,
      footerLeading: needsAdmin
          ? Text(
              l10n.elevationNoticeWelcome,
              key: const ValueKey('welcome-admin-notice'),
              style: TextStyle(fontSize: 12, color: Colors.grey.shade400),
            )
          : null,
      actions: [
        PhaseAction(
          label: l10n.continueButton,
          icon: needsAdmin ? Icons.shield_outlined : Icons.arrow_forward,
          primary: true,
          onPressed:
              canStartWelcome(
                isProcessing: _isProcessing,
                localImagesOnly: launchArgs.hasLocalImagesOnly,
                channelsLoading: _channelsLoading,
                channelsLoadFailed: _channelsLoadFailed,
                hasChannels: _availableChannels?.isNotEmpty ?? false,
                wantsOfflineMaps: _downloadState.wantsOfflineMaps,
                hasRegion: _downloadState.selectedRegion != null,
              )
              ? _startClickedAdvanceToNotices
              : null,
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          WelcomeRequirements(onOpenUrl: _openExternalUrl),
          const SizedBox(height: 24),

          // Channel selection
          Text(
            l10n.firmwareChannel,
            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
          ),
          const SizedBox(height: 8),
          if (_channelsLoading)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Row(
                children: [
                  const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(width: 12),
                  Text(
                    l10n.loadingChannels,
                    style: TextStyle(color: Colors.grey.shade400),
                  ),
                ],
              ),
            )
          else if (_channelsLoadFailed)
            Row(
              children: [
                Expanded(
                  child: Text(
                    l10n.channelNoReleases,
                    style: TextStyle(color: Colors.amber.shade300),
                  ),
                ),
                TextButton(
                  onPressed: _retryChannelLoading,
                  child: Text(l10n.retryButton),
                ),
              ],
            )
          else
            FirmwareChannelSelector(
              channels: _availableChannels,
              selected: _downloadState.channel,
              onSelected: (channel) => _updateDownloadSelection(() {
                _downloadState.channel = channel;
              }),
            ),
          // The cards look the same whether the list came from the network or
          // from the snapshot compiled into the app, so say which.
          if (_downloadService.manifestIsBundled) ...[
            const SizedBox(height: 8),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.cloud_off, size: 15, color: Colors.amber.shade300),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    l10n.manifestBundledNotice,
                    style: TextStyle(
                      fontSize: 12,
                      color: Colors.amber.shade200,
                    ),
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 24),

          // Region selection with skip checkbox inline. The checkbox belongs
          // to this heading, so it stays beside it instead of at the far edge.
          Row(
            children: [
              Expanded(
                child: Wrap(
                  alignment: WrapAlignment.start,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 12,
                  runSpacing: 4,
                  children: [
                    Text(
                      l10n.region,
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 16,
                      ),
                    ),
                    InkWell(
                      onTap: () => _updateDownloadSelection(() {
                        _downloadState.wantsOfflineMaps =
                            !_downloadState.wantsOfflineMaps;
                      }),
                      borderRadius: BorderRadius.circular(4),
                      child: Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Checkbox(
                              value: !_downloadState.wantsOfflineMaps,
                              onChanged: (v) => _updateDownloadSelection(() {
                                _downloadState.wantsOfflineMaps = !(v ?? false);
                              }),
                            ),
                            Flexible(
                              child: Text(
                                l10n.skipOfflineMaps,
                                style: TextStyle(
                                  fontSize: 13,
                                  color: Colors.grey.shade400,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              TextButton.icon(
                key: const ValueKey('local-tiles-browse'),
                onPressed: _showLocalTilePicker,
                icon: Icon(
                  _localTiles == null
                      ? Icons.folder_open_outlined
                      : Icons.check_circle_outline,
                  size: 16,
                ),
                label: Text(l10n.localTilesBrowse),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (_downloadState.wantsOfflineMaps)
            RegionPicker(
              regions: _availableRegions,
              selectedRegion: _downloadState.selectedRegion,
              onSelected: (region) => _updateDownloadSelection(() {
                _localTiles = null;
                _downloadState.selectedRegion = region;
              }),
            ),

          const SizedBox(height: 24),

          // x64 build under ARM64 emulation: works, but slow and with no
          // ARM64 RNDIS driver. Worth saying before the first USB wait.
          if (_hostArch == HostArchVerdict.x64OnArm64) ...[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.memory_outlined,
                  size: 18,
                  color: Colors.orange.shade300,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    l10n.arm64EmulationNoticeWelcome,
                    style: TextStyle(
                      fontSize: 12,
                      color: Colors.orange.shade300,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
          ],
        ],
      ),
    );
  }

  Widget _buildNotices(AppLocalizations l10n) {
    // Defer startup to avoid mutating state during build.
    if (!_downloadsKicked && _downloadsFailed == null) {
      Future.microtask(_kickoffDownloads);
    }
    final missingAssets = _downloadState.missingRequiredTypes;
    final downloadsReady =
        _downloadState.allReady && _downloadState.items.isNotEmpty;
    final hasItems = _downloadState.items.isNotEmpty;
    final waitingOnDownloads =
        !downloadsReady && hasItems && missingAssets.isEmpty;
    // Nothing resolved at all. An empty queue used to read as "nothing to
    // wait for" rather than "nothing resolved", so Continue stayed enabled
    // and walked the user toward a flash with no firmware behind it. The
    // requiredTypes gate does not catch this either: it is only populated
    // after a successful resolve, so on the exception path it is empty and
    // missingAssets passes.
    final nothingResolved = !hasItems && !launchArgs.hasLocalImages;
    return PhaseLayout(
      title: l10n.noticesHeading,
      subtitle: l10n.noticesSubheading,
      footerLeading: Text(
        downloadsReady
            ? l10n.downloadsReadyOffline
            : l10n.downloadsBeforeScooter,
        style: const TextStyle(fontSize: 12),
      ),
      onBack: _isProcessing ? null : () => _setPhase(InstallerPhase.welcome),
      backLabel: l10n.backButton,
      actions: [
        if (waitingOnDownloads)
          PhaseAction(
            label: l10n.noticesContinueOfflineAnyway,
            onPressed: _isProcessing
                ? null
                : () => _setPhase(InstallerPhase.physicalPrep),
          ),
        PhaseAction.custom(
          primary: true,
          child: FilledButton.icon(
            onPressed:
                _isProcessing ||
                    waitingOnDownloads ||
                    nothingResolved ||
                    missingAssets.isNotEmpty
                ? null
                : _startDownloadsAndContinue,
            icon: waitingOnDownloads || nothingResolved
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                : const Icon(Icons.arrow_forward),
            label: Text(
              waitingOnDownloads || nothingResolved
                  ? l10n.noticesWaitingForDownloads
                  : l10n.noticesAcknowledgeButton,
            ),
          ),
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_downloadsFailed != null) ...[
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: Colors.orange.shade900.withValues(alpha: 0.2),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.orange.shade700),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(Icons.cloud_off, color: Colors.orange),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          l10n.downloadsFailedHeading,
                          style: const TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 15,
                          ),
                        ),
                        const SizedBox(height: 4),
                        OptimalWrapText(
                          l10n.downloadsFailedBody,
                          style: TextStyle(
                            fontSize: 13,
                            color: Colors.grey.shade300,
                          ),
                        ),
                        const SizedBox(height: 6),
                        SelectableText(
                          _downloadsFailed!,
                          style: TextStyle(
                            fontSize: 11,
                            fontFamily: 'monospace',
                            color: Colors.grey.shade400,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  FilledButton.icon(
                    onPressed: () => setState(() {
                      _downloadsFailed = null;
                      _downloadsKicked = false;
                    }),
                    icon: const Icon(Icons.refresh),
                    label: Text(l10n.downloadsRetry),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
          ],

          // The one that ruins a scooter, so it is the loud one. Users pull
          // power when they think something is stuck, and that is what bricks
          // a board mid-flash.
          Builder(
            builder: (context) {
              final (lead, dos, why) = NoticeCard.splitBullets(
                l10n.noPowerCycleWarningBody,
              );
              return NoticeCard(
                severity: NoticeSeverity.danger,
                title: l10n.noPowerCycleWarningTitle,
                body: lead,
                bullets: dos,
                trail: why,
                footer: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    _noticeLink(
                      Icons.chat_bubble_outline,
                      l10n.openLibrescootDiscord,
                      discordUrl,
                      Colors.red.shade200,
                    ),
                    _noticeLink(
                      Icons.menu_book_outlined,
                      l10n.gettingStartedLinkHandbook,
                      _handbookUrl,
                      Colors.red.shade200,
                    ),
                  ],
                ),
              );
            },
          ),
          const SizedBox(height: 12),

          // Flash failures are dominated by USB drops and laptop sleep, so
          // this is a checklist rather than prose.
          Builder(
            builder: (context) {
              final (lead, bullets, _) = NoticeCard.splitBullets(
                l10n.reliabilityWarningBody,
              );
              return NoticeCard(
                severity: NoticeSeverity.warning,
                title: l10n.reliabilityWarningTitle,
                body: lead,
                bullets: bullets,
              );
            },
          ),
          if (missingAssets.isNotEmpty) ...[
            const SizedBox(height: 16),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: Colors.red.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.red.shade400),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.report_problem,
                    color: Colors.red.shade300,
                    size: 24,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          l10n.releaseMissingAssetsTitle,
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            color: Colors.red.shade300,
                          ),
                        ),
                        const SizedBox(height: 6),
                        OptimalWrapText(
                          l10n.releaseMissingAssetsBody(
                            _downloadState.releaseTag ?? '',
                            missingAssets
                                .map((t) => _assetLabel(l10n, t))
                                .join(', '),
                          ),
                          style: TextStyle(
                            fontSize: 13,
                            color: Colors.grey.shade200,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 16),
        ],
      ),
    );
  }

  String _assetLabel(AppLocalizations l10n, DownloadItemType type) =>
      switch (type) {
        DownloadItemType.mdbArtifact => l10n.assetMdbArtifact,
        DownloadItemType.dbcArtifact => l10n.assetDbcArtifact,
        DownloadItemType.mdbFirmware => l10n.assetMdbImage,
        DownloadItemType.dbcFirmware => l10n.assetDbcImage,
        _ => type.name,
      };

  /// Welcome → Notices Start handler. Validates that a region was picked
  /// (when offline maps are wanted), then self-elevates on Windows / macOS
  /// if needed. On a successful elevation kick-off the parent exits and
  /// the elevated child resumes here via --auto-start. On UAC decline /
  /// silent abort, surface the explanatory dialog and bail. Linux relies
  /// on pkexec for the individual privileged calls; no UAC dance here.
  Future<void> _startClickedAdvanceToNotices() async {
    final l10n = AppLocalizations.of(context)!;
    if (_downloadState.wantsOfflineMaps &&
        _downloadState.selectedRegion == null &&
        !launchArgs.hasLocalImagesOnly) {
      _setStatus(l10n.selectRegionError, cue: InstallerCue.critical);
      return;
    }

    logJourneyEvent('install_started', {
      'channel': _downloadState.channel.name,
      'region': _downloadState.selectedRegion?.slug,
      'offline_maps': _downloadState.wantsOfflineMaps,
      'local_images': launchArgs.hasLocalImages,
      'dry_run': _isDryRun,
    });
    setState(() => _isProcessing = true);

    // macOS: don't self-elevate the GUI. TCC gates /dev/rdiskN by responsible
    // app, and a self-elevated unsigned .app gets EPERM on raw disk opens even
    // as root. Instead let the bundled flasher pop its own authopen dialog
    // when it needs to write the device. Re-enable once the .app is signed +
    // notarised and Removable Volumes TCC can be granted to the bundle id.
    if (Platform.isWindows && !await ElevationService.isElevated()) {
      _setStatus(l10n.requestingAdminPrivileges);
      debugPrint('Elevation: not elevated, attempting self-elevate');
      final relaunched = await ElevationService.elevateIfNeeded(
        extraArgs: launchArgs.relaunchArgs(
          channelName: _downloadState.channel.name,
          regionSlug: _downloadState.selectedRegion?.slug,
          wantsOfflineMaps: _downloadState.wantsOfflineMaps,
          localTiles: _localTiles,
        ),
      );
      if (relaunched) {
        debugPrint('Elevation: relaunched as elevated process, exiting parent');
        exit(0);
      }
      debugPrint('Elevation: user declined or relaunch failed; showing dialog');
      if (mounted) await showElevationRequiredDialog(context);
      if (mounted) {
        _setStatus('');
        setState(() => _isProcessing = false);
      }
      return;
    }

    if (mounted) {
      _setStatus('');
      setState(() => _isProcessing = false);
      _setPhase(InstallerPhase.notices);
    }
  }

  bool _downloadsKicked = false;
  bool _mapSelectionChangedAtPlan = false;
  int _downloadGeneration = 0;
  DownloadCancellationToken? _downloadCancellationToken;

  void _updateDownloadSelection(void Function() update) {
    setState(() {
      update();
      _downloadGeneration++;
      _downloadCancellationToken?.cancel();
      _downloadCancellationToken = null;
      _downloadsKicked = false;
      _downloadsFailed = null;
      _downloadState.releaseTag = null;
      _downloadState.requiredTypes = const {};
      _downloadState.items = [];
      _downloadState.error = null;
    });
  }

  bool _ownsDownloadGeneration(
    int generation,
    DownloadCancellationToken cancellationToken,
  ) =>
      mounted &&
      generation == _downloadGeneration &&
      identical(cancellationToken, _downloadCancellationToken) &&
      !cancellationToken.isCancelled;

  /// Why the last kick failed, or null. Holding the reason here is what stops
  /// the retry: the kick is scheduled from build(), so re-arming
  /// [_downloadsKicked] in the catch turned a failure into a loop that reran
  /// as fast as the failing request resolved. A field log caught it at ~23
  /// requests a second for 156s, which was most of the log.
  String? _downloadsFailed;

  void _recordDownloadFailure(String message) {
    if (_downloadsFailed != message) _sounds.play(InstallerCue.error);
    _downloadsFailed = message;
  }

  /// A queue entry backed by a file already on disk rather than a download.
  Future<DownloadItem> _localImageItem(
    DownloadItemType type,
    String path,
  ) async {
    final size = await File(path).length();
    return DownloadItem(
        type: type,
        url: '',
        filename: File(path).uri.pathSegments.last,
        expectedSize: size,
        userProvided: true,
      )
      ..localPath = path
      ..bytesDownloaded = size;
  }

  /// Build the download queue and start downloads in the background.
  /// Called when the user enters the Notices phase so the sidebar shows
  /// progress while they read the warnings; the Continue button on
  /// Notices then waits on _downloadState.allReady (or the override).
  Future<void> _kickoffDownloads() async {
    if (_downloadsKicked) return;
    if (!mounted) return;
    _downloadsKicked = true;
    final generation = ++_downloadGeneration;
    _downloadCancellationToken?.cancel();
    final cancellationToken = DownloadCancellationToken(generation);
    _downloadCancellationToken = cancellationToken;
    final channel = _downloadState.channel;
    final region = _downloadState.selectedRegion;
    final wantsOfflineMaps = _downloadState.wantsOfflineMaps;
    final localTiles = _localTiles;
    final l10n = AppLocalizations.of(context)!;
    setState(() {
      _isProcessing = true;
      _downloadState.error = null;
    });
    try {
      if (launchArgs.hasLocalImagesOnly) {
        _setStatus(l10n.usingLocalFirmwareImages);
        final items = <DownloadItem>[];
        // Only the boards whose flag was actually passed: a queue that
        // claims the other board's image is coming is what made
        // --dbc-image alone wait for an MDB download that never starts.
        _downloadState.requiredTypes = {
          if (launchArgs.mdbImage != null) DownloadItemType.mdbFirmware,
          if (launchArgs.dbcImage != null) DownloadItemType.dbcFirmware,
        };
        if (launchArgs.mdbImage != null) {
          items.add(
            await _localImageItem(
              DownloadItemType.mdbFirmware,
              launchArgs.mdbImage!,
            ),
          );
        }
        if (launchArgs.dbcImage != null) {
          items.add(
            await _localImageItem(
              DownloadItemType.dbcFirmware,
              launchArgs.dbcImage!,
            ),
          );
        }
        if (!_ownsDownloadGeneration(generation, cancellationToken)) return;
        setState(() => _downloadState.items = items);
      } else {
        _setStatus(l10n.resolvingReleases);
        // The tag is the target version every later check compares a board
        // against, so it has to be recorded, not just used to pick assets.
        // Reads the same in-memory manifest the queue build does.
        final release = await _downloadService.resolveRelease(channel);
        if (!_ownsDownloadGeneration(generation, cancellationToken)) return;
        // Covers everything buildDownloadQueue does under the hood: the tile
        // repo round trips when maps are wanted, plus assembling the queue
        // itself. Set unconditionally so the status line never sits on a
        // step that already finished for however long this takes.
        _setStatus(l10n.preparingDownloads);
        final items = await _downloadService.buildDownloadQueue(
          channel: channel,
          region: region,
          wantsOfflineMaps: wantsOfflineMaps,
          localTiles: localTiles,
        );
        if (!_ownsDownloadGeneration(generation, cancellationToken)) return;
        // A local image named alongside a release stands in for that board's
        // image only. The rest of the queue, the artifacts and the tiles, is
        // still the release's, which is what makes a locally built stage-0
        // usable in an otherwise ordinary install.
        for (final entry in {
          DownloadItemType.mdbFirmware: (
            launchArgs.mdbImage,
            DownloadItemType.mdbBmap,
          ),
          DownloadItemType.dbcFirmware: (
            launchArgs.dbcImage,
            DownloadItemType.dbcBmap,
          ),
        }.entries) {
          final (path, bmapType) = entry.value;
          if (path == null) continue;
          final at = items.indexWhere((i) => i.type == entry.key);
          if (at < 0) continue;
          items[at] = await _localImageItem(entry.key, path);
          debugPrint('Downloads: ${entry.key} overridden with $path');

          // A bmap describes the block layout of one specific image, so the
          // release's cannot be paired with a local one: the write would skip
          // whatever the two disagree about and report success. Take the
          // image's own if it is beside it, and otherwise drop the bmap so the
          // flasher writes the image whole.
          final bmapAt = items.indexWhere((i) => i.type == bmapType);
          if (bmapAt < 0) continue;
          final sibling = File(
            path.replaceFirst(RegExp(r'\.sdimg\.gz$'), '.sdimg.bmap'),
          );
          if (path.endsWith('.sdimg.gz') && await sibling.exists()) {
            items[bmapAt] = await _localImageItem(bmapType, sibling.path);
            debugPrint('Downloads: $bmapType overridden with ${sibling.path}');
          } else {
            items.removeAt(bmapAt);
            debugPrint('Downloads: $bmapType dropped, no bmap beside $path');
          }
        }
        setState(() {
          _downloadState.releaseTag = release.tag;
          _downloadState.requiredTypes = DownloadState.defaultRequiredTypes;
          _downloadState.items = items;
        });
        // A release that does not ship what the install needs has to say so
        // here, on a screen with a Back button and a channel picker behind
        // it, not at the artifact install or halfway through the DBC.
        if (_downloadState.missingRequiredTypes.isNotEmpty) {
          debugPrint(
            'Downloads: release ${release.tag} is missing '
            '${_downloadState.missingRequiredTypes}',
          );
          _sounds.play(InstallerCue.error);
          return;
        }
        // Check the disk before starting rather than filling it and failing
        // partway through several hundred MB, which leaves the cache full of
        // half-written files and the user with no idea why.
        final cacheDir = await DownloadService.getCacheDir();
        final shortfall = await DownloadService.shortfallFor(
          _downloadState.items,
          cacheDir,
        );
        if (!_ownsDownloadGeneration(generation, cancellationToken)) return;
        if (shortfall != null) {
          final mb = (shortfall / (1024 * 1024)).ceil();
          debugPrint('Downloads: $mb MB short on ${cacheDir.path}');
          if (mounted) {
            setState(
              () => _recordDownloadFailure(l10n.notEnoughDiskSpace('$mb MB')),
            );
          }
          return;
        }
        _downloadInBackground(items, generation, cancellationToken);
      }
    } on DownloadCancelled {
      return;
    } catch (e) {
      // Deliberately NOT re-arming _downloadsKicked: the retry is the user's
      // to ask for, via the button this failure puts on screen.
      if (_ownsDownloadGeneration(generation, cancellationToken)) {
        setState(() => _recordDownloadFailure(e.toString()));
      }
    } finally {
      if (_ownsDownloadGeneration(generation, cancellationToken)) {
        // Leave a failure on screen. Clearing unconditionally was why the
        // error only ever flickered: the catch set it and the finally wiped
        // it on the next frame, so the user got a strobing status line and no
        // readable reason.
        if (_downloadsFailed == null) _setStatus('');
        setState(() => _isProcessing = false);
      }
    }
  }

  Future<void> _startDownloadsAndContinue() async {
    // Downloads are kicked off when entering Notices (_kickoffDownloads),
    // so by the time Continue is clicked here all we need to do is move
    // the phase along. Falls back to _kickoffDownloads for the rare
    // race where the user landed here without going through Notices.
    if (!_downloadsKicked) {
      await _kickoffDownloads();
    }
    if (mounted) _setPhase(InstallerPhase.physicalPrep);
  }

  void _downloadInBackground(
    List<DownloadItem> items,
    int generation,
    DownloadCancellationToken cancellationToken,
  ) async {
    // The resolve this follows takes milliseconds when the manifest is
    // cached, so leaving its status up meant the sidebar said "resolving
    // releases" for the several minutes the transfer actually takes. Reuses
    // the string the Continue button already shows, so the two agree.
    if (_ownsDownloadGeneration(generation, cancellationToken) && mounted) {
      _setStatus(AppLocalizations.of(context)!.noticesWaitingForDownloads);
    }
    try {
      await _downloadService.downloadAll(
        items,
        cancellationToken: cancellationToken,
        onProgress: (item, bytes, total) {
          if (_ownsDownloadGeneration(generation, cancellationToken)) {
            _repaintDownloadProgress();
          }
        },
      );
      // The last onProgress fires before localPath is set on the final item,
      // so the UI is stuck in "almost-but-not-done" without this final rebuild.
      if (_ownsDownloadGeneration(generation, cancellationToken)) {
        setState(() {});
        if (mounted) {
          _setStatus(AppLocalizations.of(context)!.downloadsFinished);
        }
      }
    } on DownloadCancelled {
      return;
    } catch (e) {
      if (_ownsDownloadGeneration(generation, cancellationToken)) {
        final message = e.toString();
        setState(() {
          _downloadState.error = message;
          _recordDownloadFailure(message);
        });
      }
    }
  }

  DateTime? _downloadRepaintAt;

  /// Progress arrives once per network chunk, which on a fast link is
  /// hundreds of times a second, and every rebuild redraws the whole screen.
  /// A bar cannot show more than a few updates a second anyway; the final
  /// state is drawn by the completion path, not by this.
  void _repaintDownloadProgress() {
    if (!mounted) return;
    final now = DateTime.now();
    final last = _downloadRepaintAt;
    if (last != null &&
        now.difference(last) < const Duration(milliseconds: 250)) {
      return;
    }
    _downloadRepaintAt = now;
    setState(() {});
  }

  void _restartFailedDownloads() {
    if (_downloadState.error == null) return;
    var cancellationToken = _downloadCancellationToken;
    if (cancellationToken == null || cancellationToken.isCancelled) {
      final generation = ++_downloadGeneration;
      cancellationToken = DownloadCancellationToken(generation);
      _downloadCancellationToken = cancellationToken;
    }
    setState(() {
      _downloadState.error = null;
      _downloadsFailed = null;
    });
    _downloadInBackground(
      _downloadState.items,
      _downloadGeneration,
      cancellationToken,
    );
  }

  int _physicalPrepPage = 0;

  Widget _buildPhysicalPrep(AppLocalizations l10n) {
    return PhaseLayout(
      key: ValueKey('physical-prep-$_physicalPrepPage'),
      title: switch (_physicalPrepPage) {
        0 => l10n.physicalPrepHeading,
        1 => l10n.removeBraces,
        _ => l10n.laptopPrepHeading,
      },
      subtitle: _physicalPrepPage == 0 ? l10n.physicalPrepSubheading : null,
      onBack: () {
        if (_physicalPrepPage > 0) {
          setState(() => _physicalPrepPage--);
        } else {
          _setPhase(InstallerPhase.notices);
        }
      },
      backLabel: l10n.backButton,
      actions: [
        PhaseAction(
          label: switch (_physicalPrepPage) {
            0 => l10n.continueToBraces,
            1 => l10n.continueToUsb,
            _ => l10n.doneDetectDevice,
          },
          icon: Icons.arrow_forward,
          primary: true,
          onPressed: () {
            if (_physicalPrepPage == 2) {
              _setPhase(InstallerPhase.mdbConnect);
            } else {
              setState(() => _physicalPrepPage++);
            }
          },
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: _physicalPrepPage == 2
            ? [
                PreparationStep(
                  number: 1,
                  title: l10n.unscrewUsbCable,
                  description: l10n.unscrewUsbCableDesc,
                  images: const [
                    'assets/images/lsi-mdb_usb_connected.jpg',
                    'assets/images/lsi-mdb_usb_disconnected.jpg',
                  ],
                ),
                PreparationStep(
                  number: 2,
                  title: l10n.connectLaptopUsb,
                  description: l10n.connectLaptopUsbDesc,
                ),
                PreparationStep(
                  number: 3,
                  title: l10n.keepScooterAwake,
                  description: l10n.keepScooterAwakeDesc,
                ),
              ]
            : [
                if (_physicalPrepPage == 0)
                  PreparationStep(
                    number: 1,
                    title: l10n.removeFootwellCover,
                    description: l10n.removeFootwellCoverDesc,
                    images: const [
                      'assets/images/lsi-unu_scooter_footwell_closed.jpg',
                      'assets/images/lsi-unu_scooter_footwell_open.jpg',
                    ],
                  ),
                if (_physicalPrepPage == 1)
                  PreparationStep(
                    number: 2,
                    title: l10n.removeBraces,
                    description: l10n.removeBracesDesc,
                    images: const [
                      'assets/images/braces-in-place.jpg',
                      'assets/images/braces-removal.jpg',
                    ],
                  ),
              ],
      ),
    );
  }

  /// Re-check the Windows driver binding before leaning on the network again.
  ///
  /// A board that reboots or gets replugged comes back on a fresh device node
  /// and Windows ranks it from scratch, so a binding that was right at connect
  /// time is not still right afterwards. Repairs it in place where it can;
  /// the caller keeps going either way, because the waits and the diagnostic
  /// panel are a better place to stall than a half-finished reconnect.
  Future<bool> _ensureDriverBinding() async {
    if (!Platform.isWindows) return true;

    final diagnosis = await DriverService.diagnoseBinding();
    if (diagnosis.state == DriverBinding.correct ||
        diagnosis.state == DriverBinding.notPresent) {
      if (_driverBlocked != null && mounted) {
        setState(() => _driverBlocked = null);
      }
      return true;
    }

    debugPrint(
      'Driver: binding drifted to ${diagnosis.state.name}, '
      'reinstalling before using the network',
    );
    final result = await DriverService.installDriver();
    if (result.success && !result.rebootRequired) {
      if (_driverBlocked != null && mounted) {
        setState(() => _driverBlocked = null);
      }
      return true;
    }

    debugPrint('Driver: reinstall did not take: ${result.error}');
    if (mounted) setState(() => _driverBlocked = result);
    return false;
  }

  /// Something else on the machine holds the scooter's USB port, or Windows
  /// wants a restart before the driver it just staged goes live.
  Widget _buildDriverBlocked(AppLocalizations l10n, DriverInstallResult r) {
    final diagnosis = r.diagnosis;
    final details = diagnosis == null
        ? (r.error ?? '')
        : DriverService.describeForSupport(diagnosis);

    return DriverBlockedPanel(
      title: r.rebootRequired
          ? l10n.driverNeedsRebootHeading
          : l10n.driverClaimedHeading,
      body: r.rebootRequired
          ? l10n.driverNeedsRebootBody
          : l10n.driverClaimedBody(
              diagnosis == null
                  ? 'another driver'
                  : DriverService.describeHolder(diagnosis),
            ),
      detailsLabel: l10n.driverClaimedDetailsLabel,
      details: details,
      actions: [
        PhaseAction(
          label: l10n.driverRecheck,
          icon: Icons.refresh,
          primary: true,
          onPressed: () async {
            setState(() => _driverBlocked = null);
            final ok = await _ensureDriverBinding();
            if (ok && mounted && _currentPhase == InstallerPhase.mdbConnect) {
              _retryMdbConnect();
            }
          },
        ),
        if (details.isNotEmpty)
          PhaseAction(
            label: l10n.copyToClipboard,
            icon: Icons.copy,
            onPressed: () => Clipboard.setData(ClipboardData(text: details)),
          ),
      ],
    );
  }

  Widget _buildMdbConnect(AppLocalizations l10n) {
    if (!_mdbConnectStarted && !_isProcessing) {
      _mdbConnectStarted = true;
      Future.microtask(_autoConnectMdb);
    }

    if (_awaitingUnlockState != null) {
      return _buildAwaitingUnlock(l10n);
    }

    // Ahead of the wait rather than after it: the case where no USB device
    // ever appears keeps polling the bus while it shows its advice, so it is
    // a failure with the attempt still running behind it.
    final failure = _connectFailure;
    if (failure != null) return _buildConnectFailure(l10n, failure);

    // While it is running it is a wait; a stall gets the frame back so the
    // retry has somewhere to live.
    if (_isProcessing) {
      return _waitPhase(
        title: l10n.connectingToMdb,
        warning: l10n.connectionPurpose,
      );
    }

    // Not knowing the password is a dead end for this run, but it is one with
    // an answer, so the screen carries the answer rather than a login failure.
    if (_rootPasswordUnknown) {
      return PhaseLayout(
        title: l10n.manualPasswordUnknownHeading,
        actions: [
          PhaseAction(
            label: l10n.retryMdbConnect,
            icon: Icons.refresh,
            primary: true,
            onPressed: () {
              setState(() => _rootPasswordUnknown = false);
              _retryMdbConnect();
            },
          ),
        ],
        child: OptimalWrapText(
          l10n.manualPasswordUnknownBody,
          style: TextStyle(
            fontSize: 14,
            height: 1.5,
            color: Colors.grey.shade300,
          ),
        ),
      );
    }

    return _waitingPhase(
      title: l10n.connectingToMdb,
      status: _statusMessage.isEmpty
          ? l10n.waitingForUsbDevice
          : _statusMessage,
      actions: [
        if (!_isProcessing)
          PhaseAction(
            label: l10n.retryMdbConnect,
            icon: Icons.refresh,
            primary: true,
            onPressed: _retryMdbConnect,
          ),
      ],
    );
  }

  Widget _buildConnectFailure(AppLocalizations l10n, ConnectFailure failure) {
    return ConnectFailurePanel(
      title: failure.kind.heading(l10n),
      body: failure.kind.body(l10n),
      checklistTitle: l10n.connectFailedWhatToCheck,
      detailsLabel: l10n.connectFailedDetailsLabel,
      details: failure.details,
      copyLabel: l10n.copyToClipboard,
      askForHelpLabel: l10n.openLibrescootDiscord,
      onAskForHelp: () => _openExternalUrl(discordUrl),
      actions: [
        // Reading the log is neither going on nor going back, so it sits
        // away from the action that moves the install.
        PhaseAction(
          label: l10n.showLog,
          icon: Icons.article_outlined,
          side: ActionSide.back,
          onPressed: _showLogDialog,
        ),
        if (failure.kind == ConnectFailureKind.localNetworkBlocked) ...[
          PhaseAction(
            label: l10n.macosOpenLocalNetworkSettings,
            icon: Icons.settings,
            primary: !_noRouteWatchSpent,
            onPressed: _openLocalNetworkSettings,
          ),
          if (_noRouteWatchSpent)
            PhaseAction(
              label: l10n.retryMdbConnect,
              icon: Icons.refresh,
              primary: true,
              onPressed: _retryMdbConnect,
            ),
        ]
        // The self-healing ones are still watching, and say so. A retry there
        // would restart an attempt that never stopped.
        else if (!failure.selfHealing)
          PhaseAction(
            label: l10n.retryMdbConnect,
            icon: Icons.refresh,
            primary: true,
            onPressed: _retryMdbConnect,
          ),
      ],
    );
  }

  void _retryMdbConnect() {
    setState(() {
      _connectFailure = null;
      _mdbConnectStarted = true;
    });
    _noRouteRetryStart = null;
    NetworkService.allowElevationPromptAgain();
    Future.microtask(_autoConnectMdb);
  }

  /// Name what went wrong, and write down enough of it that a bug report has
  /// something to go on. [error] is null for the one failure that never
  /// throws, the wait for a USB device that nothing answers.
  ConnectFailure _describeConnectFailure(Object? error) {
    final device = _device;
    final kind = classifyConnectFailure(
      error: error,
      platform: Platform.operatingSystem,
      usbDevicePresent: device != null,
      usbDeviceSeen: _usbDeviceSeen,
    );
    return ConnectFailure(
      kind: kind,
      details: describeConnectFailureForSupport(
        kind: kind,
        error: error,
        platform: Platform.operatingSystem,
        platformVersion: Platform.operatingSystemVersion,
        device: device,
      ),
    );
  }

  Future<void> _openLocalNetworkSettings() async {
    try {
      await launchUrl(
        Uri.parse(
          'x-apple.systempreferences:com.apple.preference.security'
          '?Privacy_LocalNetwork',
        ),
      );
    } catch (e) {
      debugPrint('UI: could not open Local Network settings: $e');
    }
  }

  static const Duration _noRouteRetryWindow = Duration(minutes: 10);

  /// Local Network access takes effect live, so the install can continue the
  /// moment the user allows it without them touching anything here.
  void _scheduleNoRouteRetry() {
    final since = _noRouteRetryStart ??= DateTime.now();
    if (DateTime.now().difference(since) > _noRouteRetryWindow) {
      debugPrint(
        'UI: local network still blocked after '
        '${_noRouteRetryWindow.inMinutes} minutes, leaving the panel up',
      );
      return;
    }
    _noRouteRetry?.cancel();
    _noRouteRetry = Timer(const Duration(seconds: 5), () {
      if (!mounted || _isProcessing) return;
      if (_currentPhase != InstallerPhase.mdbConnect) return;
      _mdbConnectStarted = true;
      unawaited(_autoConnectMdb());
    });
  }

  Widget _buildAwaitingUnlock(AppLocalizations l10n) {
    final isRtd = _awaitingUnlockState == 'ready-to-drive';
    return WaitScaffold(
      backdrop: _frozenBackdrop,
      overlay: ActionOverlay(
        title: isRtd ? l10n.awaitingParkHeading : l10n.awaitingUnlockHeading,
        instruction: isRtd
            ? l10n.awaitingParkDetail
            : l10n.awaitingUnlockDetail,
        icon: isRtd ? Icons.local_parking : Icons.lock_open,
        hints: isRtd
            ? const []
            : [l10n.awaitingUnlockHintKeycard, l10n.awaitingUnlockHintPhone],
        watching: isRtd
            ? l10n.awaitingParkWatching
            : l10n.awaitingUnlockWatching,
        actions: [
          TextButton(
            onPressed: _userCancelUnlockWait,
            child: Text(l10n.cancelButton),
          ),
          // Only the ready-to-drive case has an override: a scooter that is
          // simply locked has nothing to go on with.
          if (isRtd)
            FilledButton.icon(
              onPressed: _userOverrideRtd,
              icon: const Icon(Icons.arrow_forward, size: 18),
              label: Text(l10n.awaitingParkContinueAnyway),
            ),
        ],
      ),
    );
  }

  Future<bool> _waitForUnlock(AppLocalizations l10n) async {
    final completer = Completer<bool>();
    _unlockCompleter = completer;
    var asked = false;

    Future<void> poll() async {
      while (!completer.isCompleted) {
        if (!mounted) {
          if (!completer.isCompleted) completer.complete(false);
          return;
        }
        String? state;
        try {
          state = await _sshService.getVehicleState();
        } catch (e) {
          debugPrint('SSH: vehicle state read failed: $e');
        }
        if (!mounted || completer.isCompleted) return;
        if (state == 'parked') {
          completer.complete(true);
          return;
        }
        if (!asked) {
          asked = true;
          _setStatus(l10n.waitingForUnlock);
        }
        final shown = state ?? 'stand-by';
        if (shown != _awaitingUnlockState && mounted) {
          setState(() => _awaitingUnlockState = shown);
        }
        await Future.delayed(const Duration(seconds: 1));
      }
    }

    unawaited(poll());
    final result = await completer.future;
    if (mounted) setState(() => _awaitingUnlockState = null);
    if (identical(_unlockCompleter, completer)) _unlockCompleter = null;
    return result;
  }

  void _userOverrideRtd() {
    if (_awaitingUnlockState == 'ready-to-drive' &&
        _unlockCompleter != null &&
        !_unlockCompleter!.isCompleted) {
      debugPrint('UI: user override accepted ready-to-drive as parked');
      _unlockCompleter!.complete(true);
    }
  }

  void _userCancelUnlockWait() {
    if (_unlockCompleter != null && !_unlockCompleter!.isCompleted) {
      debugPrint('UI: user cancelled unlock wait');
      _unlockCancelledFromRtd = _awaitingUnlockState == 'ready-to-drive';
      _unlockCompleter!.complete(false);
    }
  }

  /// Connect, redoing the network setup if the host refuses to route there.
  /// The interface can be published after the configure pass already ran,
  /// which is why restarting the installer fixes it.
  Future<DeviceInfo> _connectToMdbRetryingRoute(
    AppLocalizations l10n, {
    bool preservePowerManager = false,
  }) async {
    for (var attempt = 1; ; attempt++) {
      try {
        return preservePowerManager
            ? await _sshService.connectToMdbForStatus()
            : await _sshService.connectToMdb();
      } catch (e) {
        if (!NetworkService.isLinkNotReady(e) ||
            attempt >= _routeRecoveryAttempts) {
          rethrow;
        }
        debugPrint(
          'SSH: link not ready ($e), redoing network setup '
          '(attempt $attempt/$_routeRecoveryAttempts)',
        );
        _setStatus(l10n.configuringNetwork);
        await _reconfigureNetworkQuietly();
        _setStatus(l10n.connectingSsh);
      }
    }
  }

  static const int _routeRecoveryAttempts = 3;

  Future<void> _reconfigureNetworkQuietly() async {
    final networkService = NetworkService();
    try {
      final iface = await networkService.findLibrescootInterface();
      if (iface != null) await networkService.configureInterface(iface);
    } catch (e) {
      debugPrint('Network: reconfigure during route recovery failed: $e');
    }
    await Future.delayed(const Duration(seconds: 2));
  }

  Future<void> _autoConnectMdb() async {
    final l10n = AppLocalizations.of(context)!;
    final keepFailure = _mdbConnectNoRoute;
    setState(() {
      _isProcessing = true;
      if (!keepFailure) _connectFailure = null;
      _usbDeviceSeen = false;
    });

    if (_isDryRun) {
      _setStatus(l10n.waitingForRndis);
      await Future.delayed(const Duration(seconds: 5));
      if (!mounted) return;
      _setPhase(InstallerPhase.healthCheck);
      return;
    }

    _setStatus(l10n.waitingForRndis);
    // Wait for any USB device (RNDIS or UMS). The wait itself has no end: a
    // board that is slow to enumerate is ordinary and the poll picks it up
    // whenever it arrives. What it grows after a while is advice, because a
    // spinner that has said "waiting for USB device" for a minute tells
    // someone whose cable is in the wrong port nothing they can act on.
    final adviseAt = DateTime.now().add(_usbWaitBeforeAdvice);
    while (_device == null) {
      if (_connectFailure == null && DateTime.now().isAfter(adviseAt)) {
        setState(() => _connectFailure = _describeConnectFailure(null));
      }
      await Future.delayed(const Duration(seconds: 1));
      if (!mounted) return;
    }
    // It turned up on its own, so the advice goes and the wait carries on
    if (_connectFailure != null && !keepFailure) {
      setState(() => _connectFailure = null);
    }
    _usbDeviceSeen = true;

    if (_device!.mode == DeviceMode.massStorage) {
      // This route never saw the boards. The normal release queue carries
      // minimal stage-0 images: they erase /data but still need their
      // artifacts installed afterwards, so the MDB is a clean install and
      // says so before any later phase asks whether an artifact or reboot is
      // required. The dashboard is a separate board that this route cannot
      // see any more than it can see the MDB, so it goes through the plan
      // screen rather than being assumed. Local --*-image arguments are
      // self-contained full images and keep their legacy null plan semantics.
      if (_plan == null && !launchArgs.hasLocalImages) {
        setState(() {
          _plan = InstallPlan.directMassStorage();
          _expectMinimalMdb = true;
          _directMassStorageRoute = true;
        });
        _setStatus(l10n.mdbDetectedUmsSkipping);
        await Future.delayed(const Duration(seconds: 1));
        _setPhase(InstallerPhase.installPlan);
        return;
      }
      _setStatus(l10n.mdbDetectedUmsSkipping);
      await Future.delayed(const Duration(seconds: 1));
      _setPhase(InstallerPhase.mdbFlash);
      return;
    }

    // RNDIS mode: normal flow.
    //
    // Always run installDriver() rather than gating on what is in the driver
    // store: the driver may be staged from a prior run while the device is
    // currently bound to usbser. installDriver() short-circuits internally
    // when the binding is already correct, and pnputil /add-driver is
    // idempotent.
    if (Platform.isWindows) {
      _setStatus(l10n.checkingRndisDriver);
      final driver = await DriverService.installDriver();
      if (!driver.success || driver.rebootRequired) {
        // Stop here. Carrying on reaches findLibrescootInterface(), which
        // queries Win32_NetworkAdapter and finds nothing for a device sitting
        // in class Ports, so network config is skipped without comment and
        // the run ends on a generic SSH failure with the actual cause,
        // already diagnosed, thrown away.
        debugPrint('Driver: blocked: ${driver.error ?? 'reboot required'}');
        setState(() {
          _driverBlocked = driver;
          _isProcessing = false;
        });
        return;
      }
    }

    _setStatus(l10n.configuringNetwork);
    final networkService = NetworkService();
    final iface = await networkService.findLibrescootInterface();
    if (iface != null) {
      try {
        final configured = await networkService.configureInterface(iface);
        if (!configured && !await networkService.isMdbReachable()) {
          // A false here says only that the board did not answer in the
          // couple of seconds after the address was set, which is the
          // ordinary state of a board still booting or re-enumerating.
          // Carry on and let the SSH connect retry against it.
          //
          // Configuring the address is not what fails: `networksetup
          // -setmanual` needs no admin rights and succeeds unprivileged on
          // every platform this runs on. A genuine denial comes out of the
          // ifconfig fallback as NetworkPrivilegeException, caught below.
          _setStatus(l10n.waitingForMdb);
        }
      } on NetworkPrivilegeException catch (e) {
        _setStatus(l10n.errorPrefix(e.toString()), cue: InstallerCue.error);
        setState(() => _isProcessing = false);
        return;
      }
    }

    _setStatus(l10n.connectingSsh);
    try {
      await _sshService.loadDeviceConfig('assets');
      final info = await _connectToMdbRetryingRoute(l10n);
      setState(() => _mdbInfo = info);
      debugPrint(
        'SSH: firmware=${info.firmwareVersion}, serial=${info.serialNumber ?? "unknown"}',
      );

      if (await _sshService.installerExecutionActive()) {
        await _observeExistingInstall();
        return;
      }
      _resumeStillRunning = false;

      // A scooter accidentally flashed with a minimal/bootstrap image answers
      // SSH but has no redis: the resume screen's Continue, the parked-state
      // gate, and the pre-flash lock all die with `redis-cli: not found`,
      // wedging the installer. Detect that here and route straight to the
      // health screen (which shows a recovery banner) and on to re-flashing
      // the full firmware, bypassing every redis-backed step.
      final stack = await _sshService.detectServiceStack();
      if (stack != null && stack != ServiceStack.librescoot) {
        debugPrint('SSH: MDB has no Librescoot stack (${stack.name})');
        if (!mounted) return;
        setState(() {
          _mdbStack = stack;
          _mdbStackMissing = stack == ServiceStack.none;
          _isProcessing = false;
        });
        if (_expectMinimalMdb) {
          // We put this image here a minute ago. Carry on with the plan and
          // install the artifact rather than offering to re-flash.
          _setPhase(_beginMdbInstall());
          return;
        }
        _setStatus(
          stack == ServiceStack.stock
              ? l10n.stockFirmwareStatus
              : l10n.incompleteImageStatus,
        );
        _setPhase(InstallerPhase.healthCheck);
        return;
      }

      // An install that died mid-flash leaves /data/installer behind with
      // keycard + bluetooth masked (the trampoline masks them pre-flash).
      // After a power cycle such a scooter cannot be unlocked at all: no
      // keycard reader, no BLE, so the parked-state gate below would wait
      // forever. The leftovers prove an earlier session already passed the
      // gate, so skip it and clean up the masked services / error signals
      // before redoing the install.
      //
      // Testing for the files alone is not enough, and got this wrong on real
      // hardware: a SUCCESSFUL run leaves trampoline-status behind too, so a
      // healthy scooter was announced as an interrupted install, with no error
      // to explain it, and the unlock gate was skipped on the strength of that.
      // Read the verdict. Only a run that did not reach a verdict, or reached a
      // failing one, is unfinished. A completion record is proof of the
      // opposite and is reported rather than treated as damage.
      var resumingUnfinished = false;
      var stillRunning = false;
      String? previousRun;
      try {
        final leftover = await _sshService.runCommand(
          'ls /data/installer/trampoline-status '
          '/data/installer/scripts/trampoline.sh '
          '/data/installer/trampoline.sh 2>/dev/null; true',
        );
        final leftoversPresent = leftover.trim().isNotEmpty;
        var written = TrampolineResult.unknown;
        if (leftoversPresent) {
          // The first line is the verdict; anything else is detail.
          final verdict = (await _sshService.runCommand(
            'head -n 1 /data/installer/trampoline-status 2>/dev/null; true',
          )).trim().toLowerCase();
          written = verdict == 'success'
              ? TrampolineResult.success
              : verdict.startsWith('error')
              ? TrampolineResult.error
              : TrampolineResult.running;
          // A finish on the device sweeps the status file and leaves the
          // trampoline behind, so the files alone read as a run that never
          // reached a verdict. The completion record is that verdict.
          if (written == TrampolineResult.running &&
              await _sshService.lastInstallSucceeded()) {
            written = TrampolineResult.success;
          }
        }
        // Ask the board what it is doing before acting on what it wrote. A
        // run that is still going owns the masked services and the error
        // signals this screen would otherwise clear out from under it.
        final verdict = resumeVerdict(
          leftoversPresent: leftoversPresent,
          result: written,
          trampolineAlive: await _sshService.installerExecutionActive(),
        );
        resumingUnfinished = verdict == ResumeVerdict.unfinished;
        stillRunning = verdict == ResumeVerdict.running;
        if (leftoversPresent) {
          debugPrint(
            'SSH: leftovers found, wrote "$written", '
            'verdict=${verdict.name}',
          );
        }
        // Written by a finish that ran on the device, where nobody was here to
        // read the outcome. Surfacing it is the whole point of writing it.
        final record = (await _sshService.runCommand(
          'cat ${SshService.installerLastInstall} 2>/dev/null || '
          'cat ${SshService.legacyLastInstall} 2>/dev/null; true',
        )).trim();
        if (record.isNotEmpty) {
          previousRun = record;
          debugPrint(
            'SSH: previous run completed on the device: '
            '${record.replaceAll('\n', ', ')}',
          );
        }
      } catch (e) {
        debugPrint('SSH: could not establish previous-install ownership: $e');
        _setStatus(
          l10n.sshConnectionFailed(e.toString()),
          cue: InstallerCue.error,
        );
        if (mounted) setState(() => _isProcessing = false);
        return;
      }
      if (mounted && previousRun != null) {
        setState(() => _previousRunRecord = previousRun);
      }

      if (stillRunning) {
        await _observeExistingInstall();
        return;
      }

      if (resumingUnfinished) {
        debugPrint('SSH: unfinished install detected, skipping unlock gate');
        _setStatus(l10n.unfinishedInstallDetected);
        try {
          await _sshService.runCommand(
            '[ -x /data/installer/stop-error-signals.sh ] && /data/installer/stop-error-signals.sh; '
            '[ -x /data/stop-error-signals.sh ] && /data/stop-error-signals.sh; true',
          );
        } catch (_) {}
        // The staged stop-error-signals.sh is whatever the PREVIOUS
        // installer version wrote; older builds only handled keycard and
        // the LEDs. Re-assert the unmasks ourselves so we don't depend on
        // it: without bluetooth-service the nRF52 bridge is down and the
        // upcoming health check sees no AUX/CBB data at all. Keycard is
        // unmasked but deliberately not started (keycardSetup starts it
        // after disengaging auto-master-learn).
        try {
          await _sshService.runCommand(
            'systemctl unmask librescoot-keycard '
            'librescoot-bluetooth librescoot-ums 2>/dev/null; '
            'systemctl start librescoot-bluetooth librescoot-ums 2>/dev/null; true',
          );
        } catch (e) {
          debugPrint('SSH: service unmask on resume failed (ok): $e');
        }
        // Surface what the previous run recorded, if anything, then let
        // the user acknowledge before continuing.
        String? prevError;
        try {
          final firstLine = await _sshService.runCommand(
            'head -1 /data/installer/trampoline-status 2>/dev/null; true',
          );
          final trimmed = firstLine.trim();
          if (trimmed.startsWith('error:')) {
            prevError = trimmed.substring('error:'.length).trim();
          }
        } catch (_) {}
        await _loadResumeEvidence();
        if (!mounted) return;
        setState(() {
          _resumePreviousError = prevError;
          _resumeStillRunning = false;
          _isProcessing = false;
        });
        _setPhase(InstallerPhase.resumeDetected);
        return;
      }

      try {
        final failure = await probePreviousInstallFailure(
          (command) => _sshService.runCommand(
            command,
            timeout: const Duration(seconds: 10),
          ),
        );
        final key = failure?.runId ?? failure?.reason;
        if (mounted && failure != null && key != _reportedPreviousFailureKey) {
          _reportedPreviousFailureKey = key;
          await _showPreviousInstallFailure(l10n, failure);
          if (!mounted || _currentPhase != InstallerPhase.mdbConnect) return;
        }
      } catch (e) {
        debugPrint('SSH: could not check retained install errors: $e');
      }

      // Give the NFC reader its slow startup time while the user handles the
      // unlock gate and health/plan screens. The command queues the master-mode
      // guard before starting the service, so an incidental tap cannot become
      // a master card during this head start.
      try {
        await _sshService.prestartKeycardService();
        debugPrint('UI: prestarted librescoot-keycard before unlock gate');
      } catch (e) {
        debugPrint('UI: keycard prestart failed (will retry at setup): $e');
      }

      // Wait for scooter to be in parked state (or user-overridden
      // ready-to-drive)
      // The status and the overlay come from the wait itself, once it has
      // read a state that is not parked. Set here, "unlock the scooter to
      // continue" flashed at every scooter that was already parked.
      final ok = await _waitForUnlock(l10n);
      if (!ok) {
        if (mounted) {
          _setStatus(
            _unlockCancelledFromRtd
                ? l10n.parkWaitCancelled
                : l10n.unlockWaitCancelled,
          );
          setState(() => _isProcessing = false);
        }
        return;
      }
      debugPrint('SSH: scooter is parked (or overridden), locking...');

      await _completeConnectionSetup(l10n);
    } catch (e) {
      if (NetworkService.isNoRouteToHost(e)) {
        final iface = await NetworkService().findLibrescootInterface();
        debugPrint(await NetworkService().gatherMacOSDiagnostics(iface?.name));
      }
      // The log line keeps the exception on one line. The screen below turns
      // the same exception into a heading and a checklist.
      _setStatus(
        l10n.sshConnectionFailed(e.toString()),
        cue: InstallerCue.error,
      );
      // No auto-retry here: SSH failure means the previous network config
      // didn't actually deliver a reachable MDB. Repeating the same dance
      // every second flickers the UI. The retry button below explicitly
      // re-arms _mdbConnectStarted and re-invokes us.
      setState(() {
        _isProcessing = false;
        // Not knowing the root password already has a screen, and where to
        // find one is a better answer than which login was rejected.
        if (!_rootPasswordUnknown) {
          _connectFailure = _describeConnectFailure(e);
        }
      });
      if (_mdbConnectNoRoute) _scheduleNoRouteRetry();
    }
  }

  /// Shared tail of the connect phase: runs after the unlock gate (normal
  /// flow) or after the user confirms the resume screen. Pins the USB
  /// gadget, disables alarm/auto-standby, locks the scooter, and moves on
  /// to the health check.
  Future<void> _completeConnectionSetup(
    AppLocalizations l10n, {
    bool servicesRecovered = false,
  }) async {
    // A run that died between masking these and its own cleanup leaves them
    // masked, and the consequence is not subtle: with bluetooth-service masked
    // the main processor never reports boot to the nRF, whose watchdog then
    // power-cycles the whole scooter about every two minutes. The board comes
    // back with a new gadget MAC each time, so the host sees a fresh
    // unconfigured interface, and every symptom points at the network rather
    // than at a service that was never restarted. Clearing them costs nothing
    // when they were already fine.
    if (!servicesRecovered) {
      try {
        await _sshService.reviveInstallerServices();
        debugPrint('UI: cleared any leftover service masks');
      } catch (e) {
        debugPrint('UI: could not clear service masks (ok): $e');
      }
    }

    // Before the first `lsc set` below, so the copy is the user's own
    // settings and not ours. An upgrade puts it back at finish.
    await _backupPersistedSettings();
    await _captureBoardKeycards();

    // Hand the overrides to settings-service if this board has somewhere to
    // put them. What follows is then a no-op on the keys the overlay covers:
    // it forces the same values, so settings-service reads those writes as its
    // own and leaves its captured base alone.
    await _sshService.enableServiceMode();

    // Keep MDB USB gadget powered while the scooter is locked so we don't
    // lose RNDIS mid-flash. Best-effort: the key may not exist on older
    // images and `lsc set` returns non-zero in that case.
    try {
      await _sshService.runCommand('lsc set scooter.usb0-policy always-on');
      debugPrint('UI: scooter.usb0-policy=always-on');
    } catch (e) {
      debugPrint('UI: failed to set scooter.usb0-policy=always-on (ok): $e');
    }

    // Don't let the old image fall into auto-standby or trip its alarm
    // during the install. We get reset on the new image (see keycardSetup
    // entry) and explicitly cleaned up at finish. Best-effort.
    await _disableInstallerHazards(label: 'pre-flash');

    // Lock the scooter for safe flashing. Best-effort: an image without the
    // redis stack (minimal/broken) can't be locked and can't move anyway, so
    // a `redis-cli: not found` here must not abort the whole connect flow.
    _setStatus(l10n.lockingScooter);
    try {
      await _sshService.redisLpush('scooter:state', 'lock');
      final locked = await _sshService.waitForVehicleState(
        'stand-by',
        timeout: const Duration(seconds: 30),
      );
      if (!locked) {
        debugPrint('SSH: lock did not reach stand-by, continuing anyway');
      }
      debugPrint('SSH: scooter locked');
    } catch (e) {
      debugPrint('SSH: lock failed (continuing, likely incomplete image): $e');
    }

    _setStatus(l10n.connected);
    setState(() => _isProcessing = false);
    _setPhase(InstallerPhase.healthCheck);
  }

  Future<void> _showPreviousInstallFailure(
    AppLocalizations l10n,
    PreviousInstallFailure failure,
  ) async {
    final report = '${failure.reason}\n\n${failure.logTail}';
    appendLogRaw('--- retained MDB installation failure ---');
    appendLogRaw(report.trimRight());
    appendLogRaw('--- end retained MDB installation failure ---');
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        constraints: const BoxConstraints(maxWidth: 700),
        title: Text(l10n.previousInstallErrorHeading),
        content: SizedBox(
          width: 620,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              DialogProse(l10n.previousInstallErrorBody, maxWidth: 620),
              const SizedBox(height: 16),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 340),
                child: SingleChildScrollView(
                  child: SelectableText(
                    failure.logTail.isEmpty
                        ? '${failure.reason}\n${l10n.previousInstallErrorNoLog}'
                        : report,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton.icon(
            onPressed: () => _copyToClipboard(report),
            icon: const Icon(Icons.copy),
            label: Text(l10n.copyErrorAndLog),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(l10n.continueButton),
          ),
        ],
      ),
    );
  }

  /// Continue button on the resume screen.
  Future<void> _continueFromResume() async {
    final l10n = AppLocalizations.of(context)!;
    setState(() {
      _isProcessing = true;
      _resumeCleanupError = null;
    });
    try {
      // The screen promises the leftovers are dealt with, so deal with them:
      // an abandoned trampoline is still armed for the next MDB reboot, and
      // the services it masked are still masked.
      _setStatus(
        _resumeFinalizerPending
            ? l10n.resumeFinalizationProgress
            : l10n.resumeClearingLeftovers,
      );
      await _sshService.ensureConnected('previous installation ownership');
      if (await _sshService.installerExecutionActive()) {
        await _observeExistingInstall();
        return;
      }
      if (_resumeFinalizerPending) {
        final recovery = FinalizeRecoveryService(_sshService);
        final plan = await recovery.inspect();
        if (plan == null) {
          throw StateError(
            'Finalization cannot be safely resumed; retained installation state was left unchanged',
          );
        }
        _recoveredRunId = plan.runId;
        _deviceFinishArmed = true;
        await recovery.start(plan);
        await _observeExistingInstall();
        return;
      }
      await _sshService.disarmTrampolineOnboot();
      await _sshService.reviveInstallerServices();
      debugPrint('UI: disarmed the previous trampoline and revived services');
    } catch (e) {
      final message = l10n.resumeCleanupFailed(e.toString());
      debugPrint('UI: could not safely clear the previous run: $e');
      _setStatus(message);
      if (mounted) {
        setState(() {
          _resumeCleanupError = e.toString();
          _isProcessing = false;
        });
      }
      return;
    }
    try {
      await _completeConnectionSetup(l10n, servicesRecovered: true);
    } catch (e) {
      _setStatus(
        l10n.sshConnectionFailed(e.toString()),
        cue: InstallerCue.error,
      );
      if (mounted) setState(() => _isProcessing = false);
    }
  }

  /// What the previous run got as far as, for the screen that reports it.
  /// Best-effort: a board that cannot answer still gets a usable screen.
  Future<void> _loadResumeEvidence() async {
    final state = await _sshService.readInstallRunState();
    String? waitingRunId;
    if (state?.stage == 'waiting-for-dashboard' && state?.runId != null) {
      final runId = state!.runId!;
      if (await TrampolineService(_sshService).resumeWaiting(runId: runId)) {
        waitingRunId = runId;
      }
    }
    final tail = await _sshService.readTrampolineLogTail();
    // The log goes into this session's own log file as well. That file is
    // what the user sends when they ask what went wrong, and the screen it
    // is shown on is gone by then.
    if (tail.isNotEmpty) {
      appendLogRaw('--- previous run, last lines of its log ---');
      appendLogRaw(tail);
      appendLogRaw('--- end previous run log ---');
    }
    final evidenceKey = '${state?.runId}:${state?.stage}';
    if (_resumeEvidenceKey != evidenceKey) {
      if (await _captureTrampolineEvidence(null)) {
        _resumeEvidenceKey = evidenceKey;
      }
    }
    if (!mounted) return;
    setState(() {
      _resumeWaitingRunId = waitingRunId;
      _resumeStage = state?.stage;
      _resumeActor = state?.actor;
      _resumeFinalizerPending = FinalizeRecoveryService.eligibleState(state);
      _resumeLogTail = tail;
    });
  }

  Future<void> _cancelResumedHandoff() async {
    final runId = _resumeWaitingRunId;
    if (runId == null || _isProcessing) return;
    setState(() => _isProcessing = true);
    try {
      final trampoline = TrampolineService(_sshService);
      if (!await trampoline.resumeWaiting(runId: runId) ||
          !await trampoline.cancelWaiting(runId: runId)) {
        throw StateError('Dashboard handoff could not be safely cancelled');
      }
      if (!mounted) return;
      setState(() {
        _resumeWaitingRunId = null;
        _resumeStillRunning = false;
        _resumeCleanupError = null;
        _mdbConnectStarted = false;
      });
      _setPhase(InstallerPhase.mdbConnect);
    } catch (e) {
      if (mounted) setState(() => _resumeCleanupError = e.toString());
    } finally {
      if (mounted) setState(() => _isProcessing = false);
    }
  }

  Future<void> _observeExistingInstall() async {
    debugPrint('SSH: an installer is executing; observing without changing it');
    if (!mounted) return;
    setState(() {
      _resumeStillRunning = true;
      _resumeCleanupError = null;
      _isProcessing = false;
    });
    await _loadResumeEvidence();
    if (!mounted) return;
    _setPhase(InstallerPhase.resumeDetected);
    unawaited(_watchRunningTrampoline());
  }

  /// Observe the device-owned run across its activation reboot.
  Future<void> _watchRunningTrampoline() async {
    while (mounted &&
        _resumeStillRunning &&
        _currentPhase == InstallerPhase.resumeDetected) {
      await Future.delayed(const Duration(seconds: 5));
      if (!mounted || _currentPhase != InstallerPhase.resumeDetected) return;
      try {
        await _sshService.ensureConnected('previous installation status');
        if (await _sshService.installerExecutionActive()) {
          await _loadResumeEvidence();
          continue;
        }
      } catch (e) {
        debugPrint('SSH: previous installation status unavailable: $e');
        continue;
      }
      if (!mounted) return;
      if (_recoveredRunId != null) {
        final status = await _sshService.readTrampolineStatus(
          expectedRunId: _recoveredRunId,
        );
        final completion = status.completionFor(_recoveredRunId!);
        if (!mounted) return;
        if (completion != InstallCompletionOutcome.notComplete) {
          setState(() => _resumeStillRunning = false);
          _recordDeviceCompletion(completion, verifyDashboard: true);
          _setPhase(InstallerPhase.finish);
        } else {
          await _loadResumeEvidence();
          if (!mounted) return;
          setState(() {
            _resumeStillRunning = false;
            _resumePreviousError = status.message;
          });
        }
        return;
      }
      setState(() {
        _resumeStillRunning = false;
        _mdbConnectStarted = false;
      });
      _setPhase(InstallerPhase.mdbConnect);
      return;
    }
  }

  /// The phase name the previous run wrote down, in the user's language.
  ///
  /// Both sides record the stage as the enum's own name, so the stored value
  /// is an identifier like `dbcPrep`. The sidebar already has a title for
  /// every phase; this is the same title. An unrecognised value is shown as
  /// stored rather than dropped, because a stage nobody can name is still the
  /// one fact about where the run stopped.
  String _localizedStage(String stage, AppLocalizations l10n) {
    for (final phase in InstallerPhase.values) {
      if (phase.name == stage) return phase.localizedTitle(l10n);
    }
    return stage;
  }

  /// One pasteable account of an interrupted run: what the installer is,
  /// what it was talking to, where the run stopped, and both logs.
  ///
  /// Everything on this screen is already selectable, but the parts someone
  /// is asked for in support are spread over four widgets, and a hand-picked
  /// selection loses the version and the scooter it came from every time.
  String _resumeReport(AppLocalizations l10n) {
    final b = StringBuffer()
      ..writeln(
        'Librescoot Installer $appVersion (${Platform.operatingSystem})',
      )
      ..writeln('Interrupted installation');
    if (_resumeStage != null) {
      final actor = _resumeActor == null ? '' : ' [$_resumeActor]';
      b.writeln(
        'Stage: ${_localizedStage(_resumeStage!, l10n)}'
        ' ($_resumeStage)$actor',
      );
    }
    final info = _mdbInfo;
    if (info != null) {
      b.writeln(
        'MDB: ${info.firmwareVersion}'
        '${info.serialNumber == null ? '' : ' serial ${info.serialNumber}'}',
      );
    }
    if (_resumePreviousError != null) {
      b.writeln('Last error: $_resumePreviousError');
    }
    if (_resumeCleanupError != null) {
      b.writeln('Cleanup error: $_resumeCleanupError');
    }
    if (_resumeLogTail.isNotEmpty) {
      b
        ..writeln()
        ..writeln('Scooter log:')
        ..writeln('```')
        ..writeln(_resumeLogTail.trimRight())
        ..writeln('```');
    }
    b
      ..writeln()
      ..writeln('Installer log:')
      ..writeln('```')
      ..writeln(installerLog.join('\n').trimRight())
      ..writeln('```');
    return b.toString();
  }

  Future<void> _copyResumeReport(AppLocalizations l10n) async {
    await _copyToClipboard(_resumeReport(l10n));
    rootScaffoldMessengerKey.currentState
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(l10n.copiedToClipboard),
          duration: const Duration(seconds: 3),
        ),
      );
  }

  Widget _buildResumeDetected(AppLocalizations l10n) {
    final running = _resumeStillRunning;
    final actor = switch (_resumeActor) {
      'trampoline' => l10n.resumeActorScooter,
      'installer' => l10n.resumeActorInstaller,
      _ => null,
    };
    return PhaseLayout(
      title: running ? l10n.resumeRunningHeading : l10n.resumeFoundHeading,
      subtitle: running
          ? l10n.resumeRunningBody
          : _resumeFinalizerPending
          ? l10n.resumeFinalizationBody
          : l10n.resumeFoundBody,
      actions: [
        // Handing the run's account to someone who can read it is neither
        // going on nor going back, so it sits away from Continue.
        PhaseAction(
          label: l10n.copyErrorAndLog,
          icon: Icons.copy_all_outlined,
          side: ActionSide.back,
          onPressed: () => _copyResumeReport(l10n),
        ),
        if (running && _resumeWaitingRunId != null)
          PhaseAction(
            label: l10n.cancelButton,
            icon: Icons.cancel_outlined,
            onPressed: _isProcessing ? null : _cancelResumedHandoff,
          ),
        if (!running)
          PhaseAction(
            label: _resumeFinalizerPending
                ? l10n.resumeFinalizationButton
                : _resumeCleanupError == null
                ? l10n.continueButton
                : l10n.retryButton,
            icon: Icons.arrow_forward,
            primary: true,
            onPressed: _isProcessing ? null : _continueFromResume,
          ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_isProcessing && !running) ...[
            Row(
              children: [
                const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    _resumeFinalizerPending
                        ? l10n.resumeFinalizationProgress
                        : l10n.resumeClearingLeftovers,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
          ],
          if (_resumeCleanupError != null) ...[
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Colors.red.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.red.withValues(alpha: 0.3)),
              ),
              child: SelectableText(
                l10n.resumeCleanupFailed(_resumeCleanupError!),
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 12,
                  color: Colors.redAccent,
                ),
              ),
            ),
            const SizedBox(height: 16),
          ],
          if (running) ...[
            Row(
              children: [
                const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    l10n.resumeRunningWait,
                    style: TextStyle(color: Colors.grey.shade300),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
          ],
          // Without an error or a trampoline log this screen had a paragraph
          // and one line on an otherwise empty frame, while being one of the
          // more alarming ones to land on. The paragraph said what the
          // installer would do internally; this says what it means for the
          // scooter, which is what someone in this state is actually asking.
          if (!running) ...[
            Text(
              l10n.resumeWhatHappensHeading,
              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
            ),
            const SizedBox(height: 8),
            for (final line in [
              l10n.resumeWhatHappensCleanup,
              l10n.resumeWhatHappensRestart,
              l10n.resumeWhatHappensKeep,
              l10n.resumeTakesAsLong,
            ])
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.check_circle_outline,
                      size: 16,
                      color: Colors.grey.shade500,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        line,
                        style: TextStyle(
                          fontSize: 13,
                          height: 1.4,
                          color: Colors.grey.shade300,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 8),
          ],
          // Which step it reached is the first thing anyone asks, and it is
          // the one fact both sides of the install write down.
          if (_resumeStage != null)
            Row(
              children: [
                Icon(
                  Icons.flag_outlined,
                  size: 18,
                  color: Colors.grey.shade400,
                ),
                const SizedBox(width: 10),
                Flexible(
                  child: Text(
                    l10n.resumeStageLabel(_localizedStage(_resumeStage!, l10n)),
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
                if (actor != null) ...[
                  const SizedBox(width: 8),
                  Text(
                    actor,
                    style: TextStyle(fontSize: 12, color: Colors.grey.shade500),
                  ),
                ],
              ],
            ),
          if (_resumePreviousError != null) ...[
            const SizedBox(height: 16),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Colors.red.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.red.withValues(alpha: 0.3)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.resumeFoundLastError,
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                      color: Colors.redAccent,
                    ),
                  ),
                  const SizedBox(height: 4),
                  SelectableText(
                    _resumePreviousError!,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
          ],
          // The trampoline runs with nobody watching, so its log is the only
          // account of the part of the install this installer did not see.
          if (_resumeLogTail.isNotEmpty) ...[
            const SizedBox(height: 16),
            Text(
              l10n.resumeLogHeading,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.bold,
                color: Colors.grey.shade400,
              ),
            ),
            const SizedBox(height: 6),
            Container(
              width: double.infinity,
              height: 220,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0xFF111111),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
              ),
              child: SingleChildScrollView(
                reverse: true,
                child: SelectableText(
                  _resumeLogTail,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 11.5,
                    height: 1.35,
                    color: Colors.grey.shade300,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  bool get _isDryRun => launchArgs.dryRun;

  Future<bool> _waitForDevice(
    DeviceMode mode, {
    Duration timeout = const Duration(seconds: 120),
  }) => _waitForAnyDevice([mode], timeout: timeout);

  /// Waits for the board to turn up in any of [modes], so a caller that can
  /// use more than one does not have to pick wrong and time out against a
  /// board that is right there.
  Future<bool> _waitForAnyDevice(
    List<DeviceMode> modes, {
    Duration timeout = const Duration(seconds: 120),
  }) async {
    if (_isDryRun) {
      await Future.delayed(const Duration(seconds: 1));
      return true;
    }
    final deadline = DateTime.now().add(timeout);
    var repairAttempted = false;
    while (!modes.contains(_device?.mode)) {
      if (DateTime.now().isAfter(deadline)) return false;
      // A board that came back under another driver never reaches any of
      // these modes on its own. Put ours back once, the same as the RNDIS
      // wait does, rather than sit out the deadline against it.
      if (!repairAttempted && _device?.mode == DeviceMode.hijacked) {
        repairAttempted = true;
        debugPrint('Wait: device held by another driver, repairing binding');
        await _ensureDriverBinding();
      }
      await Future.delayed(const Duration(seconds: 1));
      if (!mounted) return false;
    }
    return true;
  }

  /// Like _waitForDevice(DeviceMode.ethernet), but with a 5-minute soft
  /// deadline that surfaces the reconnect diagnostic panel, and a hard one
  /// that gives up. Returns true once the device shows up, false if the user
  /// navigated away, or if [timeout] passed. Updates the [setStep] callback's
  /// detail with elapsed time so the substep row shows a live counter.
  ///
  /// The hard deadline matches the status poll running alongside it. Without
  /// one this loop ran forever, and the thing it waits for can fail
  /// permanently: a board that comes back held by another driver never
  /// reaches ethernet mode no matter how long anyone waits.
  Future<bool> _waitForRndisWithTimeout(
    AppLocalizations l10n,
    void Function(String, SubstepState, {String? detail}) setStep,
    int generation, {
    Duration timeout = const Duration(minutes: 15),
  }) async {
    if (_isDryRun) {
      await Future.delayed(const Duration(seconds: 1));
      return true;
    }
    final start = DateTime.now();
    var repairAttempted = false;
    while (_device?.mode != DeviceMode.ethernet) {
      // Covers a retry superseding this run as well as the user leaving: the
      // phase stays reconnect across a retry, so phase alone would leave the
      // older run waiting here forever.
      if (!_ownsReconnect(generation)) return false;

      final elapsed = DateTime.now().difference(start);
      if (elapsed >= timeout) {
        debugPrint(
          'Reconnect: RNDIS never came back within '
          '${timeout.inMinutes} minutes',
        );
        setStep(
          'rndis',
          SubstepState.failed,
          detail: l10n.elapsedSeconds(elapsed.inSeconds),
        );
        await _surfaceReconnectDiagnostics(l10n);
        return false;
      }

      setStep(
        'rndis',
        SubstepState.active,
        detail: l10n.elapsedSeconds(elapsed.inSeconds),
      );

      // The board is back but something else on the machine holds it. Waiting
      // cannot resolve that, so put our driver back once and keep watching.
      if (!repairAttempted && _device?.mode == DeviceMode.hijacked) {
        repairAttempted = true;
        debugPrint('Reconnect: device returned held by another driver');
        await _ensureDriverBinding();
      }

      if (elapsed.inSeconds >= 300 && !_reconnectShowDiagnostics) {
        await _surfaceReconnectDiagnostics(l10n);
      }
      await Future.delayed(const Duration(seconds: 1));
    }
    return true;
  }

  /// Show the orange diagnostic panel after a long-running wait. Probes
  /// the OS for the current USB device list (lsusb / system_profiler /
  /// PowerShell) and dumps it into [_reconnectDiagnostics]. The panel
  /// stays visible until the user clicks one of the action buttons.
  Future<void> _surfaceReconnectDiagnostics(AppLocalizations l10n) async {
    if (!mounted) return;
    setState(() {
      _reconnectShowDiagnostics = true;
      _reconnectDiagnostics = l10n.collectingUsbInfo;
    });
    String snapshot;
    try {
      if (Platform.isMacOS) {
        // macOS 26 renamed SPUSBDataType to SPUSBHostDataType; the legacy
        // name still exits 0 there but reports nothing, so fall through on an
        // empty snapshot rather than showing the user a blank panel.
        snapshot = '';
        for (final dataType in const ['SPUSBHostDataType', 'SPUSBDataType']) {
          final r = await Process.run('/usr/sbin/system_profiler', [
            dataType,
          ]).timeout(const Duration(seconds: 30));
          if (r.exitCode == 0 && r.stdout.toString().trim().isNotEmpty) {
            snapshot = r.stdout.toString();
            break;
          }
        }
        // ioreg always resolves the USB->disk mapping, which system_profiler
        // no longer exposes on macOS 26. Append it so the panel stays useful
        // for diagnosing target-selection failures.
        try {
          final io = await Process.run('/usr/sbin/ioreg', [
            '-r',
            '-c',
            'IOUSBHostDevice',
            '-l',
            '-w',
            '0',
          ]).timeout(const Duration(seconds: 30));
          if (io.exitCode == 0) {
            final bsd = RegExp(
              r'"BSD Name"\s*=\s*"(disk\d+)"',
            ).allMatches(io.stdout.toString()).map((m) => m.group(1)!).toSet();
            if (bsd.isNotEmpty) {
              snapshot =
                  '$snapshot\n\nUSB block devices (ioreg): ${bsd.join(", ")}';
            }
          }
        } catch (_) {}
      } else if (Platform.isLinux) {
        final r = await Process.run(
          'lsusb',
          [],
        ).timeout(const Duration(seconds: 30));
        snapshot = r.stdout.toString();
      } else if (Platform.isWindows) {
        final r = await Process.run('powershell', [
          '-NoProfile',
          '-Command',
          "Get-PnpDevice -PresentOnly | Where-Object { \$_.InstanceId -like '*VID_0525*' -or \$_.InstanceId -like '*VID_15A2*' } | Format-List Name,Status,Class,InstanceId",
        ]).timeout(const Duration(seconds: 30));
        snapshot = r.stdout.toString();
      } else {
        snapshot = l10n.usbInfoUnsupportedPlatform;
      }
    } catch (e) {
      snapshot = '${l10n.usbInfoCollectFailed}: $e';
    }
    if (!mounted) return;
    setState(() => _reconnectDiagnostics = snapshot.trim());
  }

  /// What is on the board, named. A bare version number does not say which
  /// distribution it belongs to, and the two use overlapping numbering.
  String _installedVersionLabel(AppLocalizations l10n) {
    final version = _mdbInfo?.firmwareVersion ?? '';
    final bootstrap =
        imageIdIsBootstrap(_mdbInfo?.imageId) ||
        (_isLibrescootFirmware && _mdbStackMissing);
    final distro = bootstrap
        ? l10n.bootstrapImageLabel('MDB')
        : _isLibrescootFirmware
        ? l10n.distroLibrescoot
        : l10n.distroStock;
    return versions.installedVersionLabel(distro, version);
  }

  /// What the run intends to put there, with the channel it came from, since
  /// stable and nightly of the same version are different artifacts.
  String? _targetVersionLabel(AppLocalizations l10n) {
    final tag = _downloadState.releaseTag;
    if (tag == null || tag.isEmpty) return null;
    return versions.targetVersionLabel(
      l10n.distroLibrescoot,
      _downloadState.channel.name,
      tag,
    );
  }

  bool get _isLibrescootFirmware {
    // /etc/os-release ID= is the authoritative discriminator. Stable
    // Librescoot ships VERSION_ID=1.0.1, indistinguishable from stock by
    // version alone: the channel-tag heuristic only catches nightly /
    // testing builds. Fall back to the heuristic if osId wasn't readable.
    final id = _mdbInfo?.osId ?? '';
    if (id.startsWith('librescoot')) return true;
    final v = _mdbInfo?.firmwareVersion ?? '';
    return v.contains('librescoot') ||
        v.contains('nightly') ||
        v.contains('testing') ||
        v.contains('stable');
  }

  /// Read what the MDB is running. `mender-update show-artifact` is what
  /// separates a bootstrap image from a full one: both report the same
  /// os-release ID, but only the full image brings up a service stack, and
  /// the artifact name carries the image recipe.
  Future<BoardState> _detectMdbState() async {
    if (_isDryRun) {
      return const BoardState(
        board: Board.mdb,
        isLibrescoot: false,
        provenance: StateProvenance.live,
        version: 'v1.15.0',
      );
    }
    final osRelease = await _sshService.readOsRelease();
    final version = osRelease['VERSION_ID'] ?? _mdbInfo?.firmwareVersion;
    // Probe the stack instead of trusting _mdbStackMissing. After the
    // artifact's reboot that field still holds the answer the stage-0 board
    // gave before the install, which would make every clean install look as
    // if it had never left the bootstrap image.
    //
    // Before mender, not after: the probe retries for as long as a minute on
    // a board that is still starting, and the artifact name only becomes
    // current when update-service commits, which is one of the things that
    // board is still starting. Asking mender first read a name from before
    // the install on every run that got here quickly.
    final stack = await _sshService.detectServiceStack();
    final hasMender = await _sshService.hasMenderUpdate();
    final artifact = hasMender ? await _sshService.menderArtifactName() : null;
    final minimal = looksLikeBootstrapImage(
      artifactName: artifact,
      serviceStack: stack,
      runningVersion: version,
      imageId: osRelease['IMAGE_ID'],
    );
    final stageZeroFilename = _downloadState.imageFor(Board.mdb)?.filename;
    final resumableMinimal =
        minimal &&
        canResumeMinimalMdb(
          artifactName: artifact,
          runningVersion: version,
          stageZeroFilename: stageZeroFilename,
          hasMender: hasMender,
        );
    // The inputs to the verdict, in the log, next to the verdict. Without them
    // a false "still on the bootstrap image" is undiagnosable from a report.
    // Including which input was discarded: an artifact name in the log that
    // did not decide anything reads as the reason for the verdict otherwise.
    final stale = artifact != null && artifactNameIsStale(artifact, version);
    debugPrint(
      'State: mdb artifact=${artifact ?? "none"}${stale ? " (stale)" : ""} '
      'stack=${stack?.name ?? "unanswered"} '
      'version=${version ?? "unknown"} '
      'stage0=${stageZeroFilename ?? "none"} '
      '-> minimal=$minimal resumable=$resumableMinimal',
    );

    return BoardState(
      board: Board.mdb,
      isLibrescoot: _isLibrescootFirmware,
      provenance: StateProvenance.live,
      version: version,
      artifactName: artifact,
      hasMender: hasMender,
      isMinimalImage: minimal,
      isResumableMinimalImage: resumableMinimal,
    );
  }

  /// The DBC cannot be reached while the laptop occupies the MDB's only OTG
  /// port, so its version is whatever the MDB last saw. Valkey on the MDB is
  /// memory-only, so an MDB that rebooted since the DBC was last powered
  /// reports nothing at all, which is indistinguishable from a stock DBC.
  /// hasMender is assumed rather than probed; the trampoline finds out for
  /// real and falls back to stage 0 on the spot.
  Future<BoardState> _detectDbcState() async {
    if (_isDryRun) return BoardState.unknown;
    String? version;
    try {
      final hash = await _sshService.redisHgetall('version:dbc');
      version = hash['version_id'];
      final id = hash['id'] ?? '';
      if (version != null &&
          version.isNotEmpty &&
          id.startsWith('librescoot')) {
        return BoardState(
          board: Board.dbc,
          isLibrescoot: true,
          provenance: StateProvenance.lastSeen,
          version: version,
          hasMender: true,
          isMinimalImage: imageIdIsBootstrap(hash['image_id']),
        );
      }
    } catch (e) {
      debugPrint('SSH: version:dbc read failed: $e');
    }
    return const BoardState(
      board: Board.dbc,
      isLibrescoot: false,
      provenance: StateProvenance.unknown,
    );
  }

  bool get _isUntestedStockFirmware {
    if (_isLibrescootFirmware) return false;
    final v = _mdbInfo?.firmwareVersion ?? '';
    if (v.isEmpty || v.toLowerCase() == 'unknown') return false;
    return _semverLessThan(v, '1.12.0');
  }

  bool _semverLessThan(String a, String b) {
    int n(String s) {
      final c = s.trim().toLowerCase().replaceFirst('v', '');
      final p = c.split('.');
      final major = p.isNotEmpty ? int.tryParse(p[0]) ?? 0 : 0;
      final minor = p.length > 1 ? int.tryParse(p[1]) ?? 0 : 0;
      final patch = p.length > 2 ? int.tryParse(p[2]) ?? 0 : 0;
      return major * 1000000 + minor * 1000 + patch;
    }

    return n(a) < n(b);
  }

  Widget _buildHealthCheck(AppLocalizations l10n) {
    if (!_healthCheckStarted && _scooterHealth == null && !_isProcessing) {
      _healthCheckStarted = true;
      _isProcessing = true;
      Future.microtask(_runHealthCheck);
    }

    if (_scooterHealth == null) {
      return _waitPhase(
        title: l10n.healthCheckHeading,
        warning: _isProcessing ? l10n.healthCheckPurpose : _statusMessage,
        actions: [
          if (!_isProcessing)
            FilledButton.icon(
              onPressed: () {
                setState(() {
                  _healthCheckStarted = false;
                  _statusMessage = '';
                });
              },
              icon: const Icon(Icons.refresh),
              label: Text(l10n.retryButton),
            ),
        ],
      );
    }

    Future<void> proceed() async {
      // Two SSH round trips: without the guard a double click fires both
      // probes twice and lands on the plan screen twice.
      if (_isProcessing) return;
      // Local images leave the plan screen nothing to choose between, so
      // skip it and let _startPlan seed the full-image plan itself.
      if (launchArgs.hasLocalImages) {
        _startPlan();
        return;
      }
      setState(() => _isProcessing = true);
      final target = _downloadState.releaseTag;
      final BoardState mdb;
      final BoardState dbc;
      try {
        mdb = await _detectMdbState();
        dbc = await _detectDbcState();
      } catch (e) {
        if (!mounted) return;
        _setStatus(l10n.errorPrefix(e.toString()), cue: InstallerCue.error);
        setState(() => _isProcessing = false);
        return;
      }
      if (!mounted) return;
      setState(() {
        _mdbState = mdb;
        _dbcState = dbc;
        _plan = InstallPlan.defaults(
          mdb: mdb,
          dbc: dbc,
          targetVersion: target,
          installTiles: _downloadState.wantsOfflineMaps,
        );
      });
      // _setPhase clears _isProcessing.
      _setPhase(InstallerPhase.installPlan);
    }

    final health = _scooterHealth;
    Widget warning(IconData icon, Widget content) => Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.amber.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.amber.withValues(alpha: 0.4)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: Colors.amber),
          const SizedBox(width: 12),
          Expanded(child: content),
        ],
      ),
    );

    final actions = <PhaseAction>[
      if (_mdbStackMissing)
        PhaseAction(
          label: l10n.reflashToRecover,
          icon: Icons.build,
          primary: true,
          onPressed: _isProcessing ? null : () => proceed(),
        )
      else if (health != null && health.allOk)
        PhaseAction(
          label: l10n.continueButton,
          icon: Icons.arrow_forward,
          primary: true,
          onPressed: _isProcessing ? null : () => proceed(),
        )
      else if (health != null) ...[
        PhaseAction(
          label: l10n.proceedAtOwnRisk,
          danger: true,
          onPressed: _isProcessing ? null : () => proceed(),
        ),
        PhaseAction(
          label: l10n.checkAgain,
          icon: Icons.refresh,
          primary: true,
          onPressed: () {
            setState(() {
              _scooterHealth = null;
              _healthCheckStarted = false;
            });
          },
        ),
      ],
    ];

    return WaitScaffold(
      backdrop: _frozenBackdrop,
      overlay: OverlayCard(
        title: l10n.healthCheckHeading,
        children: [
          Text(l10n.healthCheckPurpose, style: const TextStyle(fontSize: 13)),
          const SizedBox(height: 12),
          if (health != null) ...[
            HealthCheckPanel(health: health),
            const SizedBox(height: 16),
          ],
          if (_mdbInfo != null)
            Text(
              _downloadState.releaseTag == null
                  ? l10n.firmwareVersionDisplay(_installedVersionLabel(l10n))
                  : l10n.healthVersionPlan(
                      _installedVersionLabel(l10n),
                      _targetVersionLabel(l10n) ?? _downloadState.releaseTag!,
                    ),
              style: TextStyle(color: Colors.grey.shade400),
            ),
          // Surface the last unattended completion record.
          if (_previousRun != null) ...[
            const SizedBox(height: 4),
            Text(
              l10n.previousRunSummary(
                _previousRun!.when,
                _previousRun!.version,
              ),
              style: TextStyle(color: Colors.grey.shade500, fontSize: 12),
            ),
          ],
          if (_mdbLacksLibrescootStack) ...[
            const SizedBox(height: 16),
            warning(
              _mdbStackMissing ? Icons.healing : Icons.info_outline,
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _mdbStackMissing
                        ? l10n.incompleteImageHeading
                        : l10n.stockFirmwareHeading,
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      color: Colors.amber,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    _mdbStackMissing
                        ? l10n.incompleteImageBody
                        : l10n.stockFirmwareBody,
                    style: TextStyle(fontSize: 13, color: Colors.grey.shade300),
                  ),
                ],
              ),
            ),
          ],
          if (_isUntestedStockFirmware) ...[
            const SizedBox(height: 16),
            warning(
              Icons.warning_amber,
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.untestedFirmwareHeading,
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      color: Colors.amber,
                    ),
                  ),
                  const SizedBox(height: 4),
                  OptimalWrapText(
                    l10n.untestedFirmwareBody(_mdbInfo?.firmwareVersion ?? ''),
                    style: TextStyle(fontSize: 13, color: Colors.grey.shade300),
                  ),
                  const SizedBox(height: 8),
                  TextButton.icon(
                    onPressed: () => _openExternalUrl(discordUrl),
                    icon: const Icon(
                      Icons.chat_bubble_outline,
                      size: 16,
                      color: Colors.amber,
                    ),
                    label: Text(
                      l10n.openLibrescootDiscord,
                      style: const TextStyle(color: Colors.amber),
                    ),
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                  ),
                ],
              ),
            ),
          ],
          if (health != null && _configurationInventory.categories.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 16),
              child: Row(
                children: [
                  const Icon(Icons.check_circle, color: Colors.green, size: 18),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      configurationDetectedSummary(l10n, [
                        for (final category in _configurationDisplayOrder)
                          if (_configurationInventory.categories.contains(
                            category,
                          ))
                            _configurationCategoryLabel(l10n, category),
                      ]),
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ),
                ],
              ),
            ),
          if (actions.isNotEmpty) ...[
            const SizedBox(height: 18),
            Wrap(
              alignment: WrapAlignment.end,
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final action in actions)
                  action.build(context, screen: l10n.healthCheckHeading),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _runHealthCheck() async {
    final l10n = AppLocalizations.of(context)!;
    _beginWait([
      WaitStep(
        label: l10n.waitingForBatteryData,
        typical: const Duration(seconds: 90),
      ),
      WaitStep(
        label: l10n.inspectingConfiguration,
        typical: const Duration(seconds: 15),
      ),
    ]);
    if (!mounted) return;
    _setStatus(l10n.waitingForBatteryData);
    if (!mounted) return;
    setState(() => _isProcessing = true);
    if (_isDryRun) {
      await Future.delayed(const Duration(seconds: 5));
      if (!mounted || _currentPhase != InstallerPhase.healthCheck) return;
      setState(
        () => _scooterHealth = ScooterHealth()
          ..auxCharge = 75
          ..cbbStateOfHealth = 100
          ..cbbCharge = 92
          ..batteryPresent = true,
      );
      if (mounted) setState(() => _isProcessing = false);
      return;
    }
    if (_mdbStackMissing) {
      // The bootstrap image has no vehicle stack, but it does run valkey and
      // bluetooth-service, and bluetooth-service is what writes aux-battery
      // and cb-battery from the nRF52. So AUX and the CBB read here; only the
      // main pack does not, since battery-service is not on this image.
      //
      // Read once rather than polling: nothing is warming up that would make a
      // second look different, and a board that answers nothing should not
      // cost the user the full battery-data wait on the way to a re-flash.
      try {
        final health = await _sshService.queryHealth();
        if (!mounted) return;
        setState(() => _scooterHealth = health);
        if (!health.allOk) _sounds.play(InstallerCue.critical);
      } catch (e) {
        debugPrint('Health: bootstrap image answered nothing: $e');
        if (!mounted) return;
        setState(() => _scooterHealth = ScooterHealth());
        _sounds.play(InstallerCue.critical);
      }
      try {
        _setStatus(l10n.inspectingConfiguration);
        final inventory = await _configurationService.inspect();
        if (!mounted) return;
        setState(() {
          _configurationInventory = inventory;
          _selectedConfiguration = inventory.categories;
          _configurationInspectionFailed = false;
        });
      } catch (error) {
        if (!mounted) return;
        setState(() => _configurationInspectionFailed = true);
        _setStatus(
          l10n.healthCheckFailed(error.toString()),
          cue: InstallerCue.error,
        );
      }
      if (mounted) setState(() => _isProcessing = false);
      return;
    }
    try {
      // aux-battery and cb-battery in Redis are bridged from the nRF52 by
      // bluetooth-service. If that was just unmasked and started (resuming
      // an unfinished install) or the MDB only just booted, the hashes are
      // empty for a while and a single read fails every check except main
      // battery presence. Poll until the data lands before rendering the
      // verdict; after the deadline show whatever we have (a genuinely
      // disconnected CBB/AUX should still surface as a failure).
      var health = await _sshService.queryHealth();
      final deadline = DateTime.now().add(const Duration(seconds: 90));
      // A CBB that reports itself absent has nothing to wait for; its charge
      // and state-of-health never arrive.
      bool stillWaiting(ScooterHealth h) =>
          h.auxCharge == null ||
          (h.cbbPresent != false &&
              (h.cbbCharge == null || h.cbbStateOfHealth == null));
      while (stillWaiting(health) && DateTime.now().isBefore(deadline)) {
        _setStatus(l10n.waitingForBatteryData);
        await Future.delayed(const Duration(seconds: 3));
        if (!mounted) return;
        health = await _sshService.queryHealth();
      }
      if (!mounted) return;
      setState(() => _scooterHealth = health);
      if (!health.allOk) _sounds.play(InstallerCue.critical);
      await _sshService.logScooterStats('health-check');
      if (!mounted) return;

      _setStatus(l10n.inspectingConfiguration);
      final inventory = await _configurationService.inspect();
      if (!mounted) return;
      setState(() {
        _configurationInventory = inventory;
        _selectedConfiguration = inventory.categories;
        _configurationInspectionFailed = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() => _configurationInspectionFailed = true);
        _setStatus(
          l10n.healthCheckFailed(e.toString()),
          cue: InstallerCue.error,
        );
      }
    } finally {
      if (mounted) setState(() => _isProcessing = false);
    }
  }

  Future<void> _changePlanOfflineMaps(AppLocalizations l10n) async {
    var wantsMaps = _downloadState.wantsOfflineMaps;
    var region = _downloadState.selectedRegion;
    final choice = await showDialog<({bool wantsMaps, Region? region})>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, refresh) => AlertDialog(
          title: Text(l10n.planChangeOfflineMaps),
          content: SizedBox(
            width: 460,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                CheckboxListTile(
                  value: !wantsMaps,
                  title: Text(l10n.skipOfflineMaps),
                  onChanged: (skip) =>
                      refresh(() => wantsMaps = !(skip ?? false)),
                ),
                if (wantsMaps)
                  RegionPicker(
                    regions: _availableRegions,
                    selectedRegion: region,
                    maxRegionHeight: 240,
                    onSelected: (value) => refresh(() => region = value),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(l10n.cancelButton),
            ),
            FilledButton(
              onPressed: !wantsMaps || region != null
                  ? () => Navigator.pop(dialogContext, (
                      wantsMaps: wantsMaps,
                      region: region,
                    ))
                  : null,
              child: Text(l10n.continueButton),
            ),
          ],
        ),
      ),
    );
    if (!mounted ||
        choice == null ||
        (choice.wantsMaps == _downloadState.wantsOfflineMaps &&
            choice.region == _downloadState.selectedRegion)) {
      return;
    }
    _updateDownloadSelection(() {
      _downloadState.wantsOfflineMaps = choice.wantsMaps;
      if (choice.region != _downloadState.selectedRegion) _localTiles = null;
      _downloadState.selectedRegion = choice.region;
    });
    setState(() {
      _mapSelectionChangedAtPlan = true;
      _plan = _plan!.withTiles(choice.wantsMaps && _plan!.installTiles);
    });
    unawaited(_kickoffDownloads());
  }

  Widget _buildInstallPlan(AppLocalizations l10n) {
    final cleanMdb =
        _plan!.mdb.action == BoardAction.cleanInstall ||
        _plan!.mdb.action == BoardAction.fullImage;
    final blocked =
        _isProcessing ||
        _plan!.isNoOp ||
        _plan!.dbcWorkStrandedOn(_mdbState) ||
        (_plan!.installTiles && !_plan!.tilesAllowedFor(_dbcState)) ||
        (cleanMdb && _configurationInspectionFailed) ||
        (_mapSelectionChangedAtPlan &&
            (_downloadState.releaseTag == null ||
                _downloadsFailed != null ||
                _downloadState.missingRequiredTypes.isNotEmpty ||
                (_plan!.installTiles && !_downloadState.offlineMapsReady)));
    return PhaseLayout(
      title: l10n.installPlanHeading,
      subtitle: l10n.installPlanIntro,
      actions: [
        if (!launchArgs.hasLocalImagesOnly)
          PhaseAction(
            label: l10n.planChangeOfflineMaps,
            icon: Icons.map_outlined,
            side: ActionSide.back,
            onPressed: _isProcessing
                ? null
                : () => _changePlanOfflineMaps(l10n),
          ),
        PhaseAction(
          label: l10n.continueButton,
          primary: true,
          onPressed: blocked ? null : _continueFromInstallPlan,
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InstallPlanPanel(
            plan: _plan!,
            mdbState: _mdbState,
            dbcState: _dbcState,
            targetVersion: _downloadState.releaseTag ?? '',
            tilesAvailable: _downloadState.wantsOfflineMaps,
            mdbLockedNote: _directMassStorageRoute
                ? l10n.planMdbInMassStorage
                : null,
            onChanged: (p) => setState(() {
              _plan = p;
              _configurationBackupError = null;
            }),
          ),
          // Plans with dashboard work ask on the dashboard preparation screen.
          if (!_plan!.needsHandoff) ...[
            const SizedBox(height: 24),
            CompletionCueSettings(
              soundEnabled: _completionSound,
              onChanged: (value) => setState(() => _completionSound = value),
            ),
          ],
          if (_mapSelectionChangedAtPlan && _downloadsFailed != null) ...[
            Text(
              _downloadsFailed!,
              style: const TextStyle(color: Colors.redAccent),
            ),
            TextButton(
              onPressed: () {
                _updateDownloadSelection(() {});
                unawaited(_kickoffDownloads());
              },
              child: Text(l10n.retryButton),
            ),
          ] else if (_mapSelectionChangedAtPlan &&
              _plan!.installTiles &&
              !_downloadState.offlineMapsReady)
            Text(l10n.planMapDownloadsPending),
        ],
      ),
    );
  }

  void _continueFromInstallPlan() {
    final action = _plan!.mdb.action;
    final destructive =
        action == BoardAction.cleanInstall || action == BoardAction.fullImage;
    if (destructive && _configurationInventory.categories.isNotEmpty) {
      _setPhase(InstallerPhase.configurationConfirmation);
      return;
    }
    unawaited(_startPlan());
  }

  Widget _buildConfigurationConfirmation(AppLocalizations l10n) {
    return PhaseLayout(
      title: l10n.configurationRestoreHeading,
      subtitle: l10n.configurationRestoreDetail,
      onBack: _isProcessing
          ? null
          : () => _setPhase(InstallerPhase.installPlan),
      backLabel: l10n.backButton,
      actions: [
        PhaseAction(
          label: l10n.continueButton,
          icon: Icons.arrow_forward,
          primary: true,
          onPressed: _isProcessing ? null : _startPlan,
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final category in _configurationDisplayOrder)
            if (_configurationInventory.categories.contains(category))
              CheckboxListTile(
                value: _selectedConfiguration.contains(category),
                onChanged: _isProcessing
                    ? null
                    : (selected) => setState(() {
                        if (selected ?? false) {
                          _selectedConfiguration = {
                            ..._selectedConfiguration,
                            category,
                          };
                        } else {
                          _selectedConfiguration = {..._selectedConfiguration}
                            ..remove(category);
                        }
                        _configurationBackupError = null;
                      }),
                title: Text(_configurationCategoryLabel(l10n, category)),
                subtitle: Text(
                  _configurationCategoryDescription(l10n, category),
                ),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 4,
                  vertical: 4,
                ),
                controlAffinity: ListTileControlAffinity.leading,
              ),
          if (_configurationBackupError != null)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(
                _configurationBackupError!,
                style: const TextStyle(color: Colors.redAccent),
              ),
            ),
        ],
      ),
    );
  }

  static const _configurationDisplayOrder = [
    ConfigurationCategory.settings,
    ConfigurationCategory.keycards,
    ConfigurationCategory.identity,
    ConfigurationCategory.wireGuard,
    ConfigurationCategory.uplink,
    ConfigurationCategory.radioGaga,
  ];

  String _configurationCategoryLabel(
    AppLocalizations l10n,
    ConfigurationCategory category,
  ) => switch (category) {
    ConfigurationCategory.identity => l10n.configurationIdentity,
    ConfigurationCategory.wireGuard => l10n.configurationWireGuard,
    ConfigurationCategory.uplink => l10n.configurationUplink,
    ConfigurationCategory.radioGaga => l10n.configurationRadioGaga,
    ConfigurationCategory.settings => l10n.configurationSettings,
    ConfigurationCategory.keycards => l10n.configurationKeycards,
  };

  String _configurationCategoryDescription(
    AppLocalizations l10n,
    ConfigurationCategory category,
  ) => switch (category) {
    ConfigurationCategory.identity => l10n.configurationIdentityDescription,
    ConfigurationCategory.wireGuard => l10n.configurationWireGuardDescription,
    ConfigurationCategory.uplink => l10n.configurationUplinkDescription,
    ConfigurationCategory.radioGaga => l10n.configurationRadioGagaDescription,
    ConfigurationCategory.settings => l10n.configurationSettingsDescription,
    ConfigurationCategory.keycards => l10n.configurationKeycardsDescription,
  };

  /// Installs the coordinator and declares the phases it must observe.
  /// Only the trampoline can create 20-dbc.sh.
  Future<void> _armInstallPhases({required bool expectDbcPhase}) async {
    try {
      await _sshService.installOnbootShim();
      await _sshService.declareExpectedPhases(
        expectedInstallPhases(expectDbcPhase: expectDbcPhase),
      );
    } catch (e) {
      debugPrint('UI: could not arm the install phases: $e');
      rethrow;
    }
  }

  /// The MDB artifact this run actually staged, or empty when it staged none.
  ///
  /// The download queue always carries one, so it cannot answer this. A
  /// dashboard-only plan handed that path would reboot a board it promised to
  /// leave alone, or stop the reboot the dashboard still needs.
  String _stagedMdbArtifactPath() {
    if (!(_plan?.needsMdbArtifact ?? false)) return '';
    final item = _downloadState.artifactFor(Board.mdb);
    if (item == null) return '';
    return artifactSeedPath(Board.mdb, item.filename);
  }

  Future<bool> _confirmMainBatteryOverride({required bool atPreflight}) async {
    final l10n = AppLocalizations.of(context)!;
    var acknowledged = false;
    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, refresh) => AlertDialog(
          title: Text(
            atPreflight
                ? l10n.mainBatteryPreflightTitle
                : l10n.mainBatteryHandoffTitle,
          ),
          content: SizedBox(
            width: 480,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  atPreflight
                      ? l10n.mainBatteryPreflightWarning
                      : l10n.mainBatteryHandoffWarning,
                ),
                CheckboxListTile(
                  value: acknowledged,
                  title: Text(l10n.mainBatteryPreflightAcknowledge),
                  onChanged: (value) =>
                      refresh(() => acknowledged = value ?? false),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(l10n.cancelButton),
            ),
            FilledButton(
              onPressed: acknowledged
                  ? () => Navigator.pop(dialogContext, true)
                  : null,
              child: Text(l10n.mainBatteryPreflightOverride),
            ),
          ],
        ),
      ),
    );
    return confirmed == true && mounted;
  }

  Future<void> _startPlan() async {
    // --mdb-image / --dbc-image supply full sdimgs and no artifacts, so the
    // only thing a plan can mean there is the legacy full-image path.
    if (launchArgs.hasLocalImages) {
      // One action per flag, not both for either. Seeding fullImage for the
      // board whose image was never passed dead-ends: --mdb-image alone hit
      // the DBC asset guard, --dbc-image alone waited forever for an MDB
      // firmware download that was never queued. Tiles are off because the
      // local-image queue holds no tile items either.
      _plan = InstallPlan(
        mdb: BoardPlan(
          board: Board.mdb,
          action: launchArgs.mdbImage != null
              ? BoardAction.fullImage
              : BoardAction.leave,
        ),
        dbc: BoardPlan(
          board: Board.dbc,
          action: launchArgs.dbcImage != null
              ? BoardAction.fullImage
              : BoardAction.leave,
        ),
        installTiles: false,
      );
    }
    final plan = _plan!;
    if ((plan.needsMdbWork || plan.needsHandoff) &&
        _scooterHealth?.batteryPresent == false &&
        !await _confirmMainBatteryOverride(atPreflight: true)) {
      return;
    }
    if (!mounted) return;
    final preserveConfiguration =
        (plan.mdb.action == BoardAction.cleanInstall ||
            plan.mdb.action == BoardAction.fullImage) &&
        _selectedConfiguration.isNotEmpty;
    if (preserveConfiguration && !_isDryRun && _configurationBackup == null) {
      if (_configurationInspectionFailed) return;
      setState(() {
        _isProcessing = true;
        _configurationBackupError = null;
      });
      _setStatus(AppLocalizations.of(context)!.backingUpConfig);
      try {
        final logPath = LogService.filePath;
        final baseDirectory = logPath == null
            ? (await DownloadService.getCacheDir()).path
            : path.dirname(logPath);
        final backup = await _configurationService.backup(
          inventory: _configurationInventory,
          selected: _selectedConfiguration,
          baseDirectory: baseDirectory,
          runId: _installRunId,
        );
        if (!mounted) return;
        setState(() {
          _configurationBackup = backup;
          _isProcessing = false;
        });
        debugPrint('UI: selected device configuration backed up');
      } catch (error) {
        if (!mounted) return;
        setState(() {
          _configurationBackupError = error.toString();
          _isProcessing = false;
        });
        return;
      }
    }
    logJourneyEvent('plan_confirmed', {
      'mdb': plan.mdb.action.name,
      'dbc': plan.dbc.action.name,
      'offline_maps': plan.installTiles,
      'preserve_configuration': _selectedConfiguration
          .map((category) => category.name)
          .toList(),
      'direct_mass_storage': _directMassStorageRoute,
    });
    _skippedPhases.clear();

    if (!plan.needsMdbWork) {
      _skippedPhases.addAll(MajorStep.mdbFlash.phases);
    } else if (!plan.needsMdbStage0) {
      // An upgrade skips everything the sdimg write needs: no u-boot UMS,
      // no CBB dance.
      _skippedPhases.addAll([
        InstallerPhase.mdbToUms,
        InstallerPhase.mdbFlash,
        InstallerPhase.scooterPrep,
        InstallerPhase.mdbBoot,
      ]);
    }
    if (!plan.needsHandoff) {
      _skippedPhases.addAll(MajorStep.dbcFlash.phases);
    }

    if (_directMassStorageRoute) {
      // Already in mass storage, so the UMS phase has nothing to do and
      // nothing to talk to.
      _skippedPhases.add(InstallerPhase.mdbToUms);
      _expectMinimalMdb = true;
      _setPhase(InstallerPhase.mdbFlash);
    } else if (plan.needsMdbStage0) {
      _expectMinimalMdb = plan.mdb.action == BoardAction.cleanInstall;
      _setPhase(InstallerPhase.mdbToUms);
    } else if (plan.needsMdbWork) {
      _setPhase(_beginMdbInstall());
    } else if (plan.needsHandoff) {
      _beginBackgroundUploads();
      _setPhase(InstallerPhase.bluetoothPairing);
    } else {
      _setPhase(InstallerPhase.bluetoothPairing);
    }
  }

  /// A phase with nothing for the user to do but watch: one line of status,
  /// the sidebar's spinner doing the spinning, and whatever they can reach
  /// for if it stalls.
  Widget _waitingPhase({
    required String title,
    String? subtitle,
    required String status,
    List<PhaseAction> actions = const [],
    List<Widget> extra = const [],
  }) {
    return PhaseLayout(
      title: title,
      subtitle: subtitle,
      actions: actions,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            status,
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.grey.shade400),
          ),
          ...extra,
        ],
      ),
    );
  }

  Widget _buildMdbToUms(AppLocalizations l10n) {
    final stalled = _mdbToUmsAttempt.isFailed;
    // While it is going, it is a wait: the overlay over the screen the user
    // just left. A failure gets the whole frame back, because that is where
    // the log and the retry live.
    if (!stalled) {
      return _waitPhase(
        title: l10n.configuringMdbBootloader,
        // The claim should keep the dialog away, but it can lose to a helper
        // that failed to start, and Eject there aborts the install.
        warning: Platform.isMacOS
            ? '${l10n.usbPreparationHint}\n\n${l10n.macosDiskNotReadable}'
            : l10n.usbPreparationHint,
      );
    }
    return _waitingPhase(
      title: l10n.configuringMdbBootloader,
      status: _statusMessage.isEmpty ? l10n.preparing : _statusMessage,
      actions: [
        if (stalled) ...[
          // Reading the log is neither going on nor going back, so it sits
          // away from the action that moves the install.
          PhaseAction(
            label: l10n.showLog,
            icon: Icons.article_outlined,
            side: ActionSide.back,
            onPressed: _showLogDialog,
          ),
          PhaseAction(
            label: l10n.retryMdbToUms,
            icon: Icons.refresh,
            primary: true,
            onPressed: _startMdbToUms,
          ),
        ],
      ],
    );
  }

  /// Best-effort: the reboot moments later deactivates the pack regardless,
  /// so a board that will not answer is not a reason to stop the install.
  Future<void> _deactivateMainBattery() async {
    if (_isDryRun) return;
    // A minimal image has no redis, so every call here fails. Catching that
    // is not enough: a failure inside executeWithReplayPolicy can invalidate
    // the connection, and the mandatory step after this one needs it.
    if (_mdbLacksLibrescootStack) {
      debugPrint(
        'Battery: no Librescoot stack, skipping main-pack deactivation',
      );
      return;
    }
    try {
      await _sshService.deactivateMainBattery();
      final deadline = DateTime.now().add(const Duration(seconds: 30));
      while (DateTime.now().isBefore(deadline)) {
        if (!await _sshService.isMainBatteryActive()) {
          debugPrint('Battery: main pack deactivated via seatbox-open');
          await _sshService.logScooterStats('main-battery-deactivated');
          return;
        }
        await Future.delayed(const Duration(seconds: 1));
      }
      debugPrint('Battery: still active after 30s, the UMS reboot will do it');
    } catch (e) {
      debugPrint('Battery: could not deactivate the main pack (ok): $e');
    }
  }

  void _startMdbToUms() {
    if (!mounted || _currentPhase != InstallerPhase.mdbToUms) return;
    final generation = _mdbToUmsAttempt.begin();
    if (generation == null) return;
    setState(() => _isProcessing = true);
    unawaited(_configureMdbUms(generation));
  }

  bool _ownsMdbToUmsAttempt(int generation) {
    return mounted &&
        _currentPhase == InstallerPhase.mdbToUms &&
        _mdbToUmsAttempt.isCurrent(generation);
  }

  Future<void> _configureMdbUms(int generation) async {
    final l10n = AppLocalizations.of(context)!;
    // reboot() disconnects on purpose and clears the stored credential with
    // it, so nothing can reconnect on its own. A retry therefore arrives here
    // with no session and has to rebuild one before the first SSH step.
    final resuming = !_isDryRun && !_sshService.isConnected;
    // Timings from real runs on a healthy board; the reboot is the long pole.
    _beginWait([
      if (resuming)
        WaitStep(
          label: l10n.waitingForMdb,
          typical: const Duration(seconds: 45),
        ),
      WaitStep(
        label: l10n.deactivatingMainBattery,
        typical: const Duration(seconds: 15),
      ),
      WaitStep(
        label: l10n.uploadingBootloaderTools,
        typical: const Duration(seconds: 20),
      ),
      WaitStep(
        label: l10n.rebootingMdbUms,
        typical: const Duration(seconds: 60),
      ),
      WaitStep(
        label: l10n.waitingForUmsDevice,
        typical: const Duration(seconds: 25),
      ),
    ]);
    if (_isDryRun) {
      _setStatus(l10n.deactivatingMainBattery);
      await Future.delayed(const Duration(seconds: 4));
      if (!_ownsMdbToUmsAttempt(generation)) return;
      _setStatus(l10n.uploadingBootloaderTools);
      await Future.delayed(const Duration(seconds: 5));
      if (!_ownsMdbToUmsAttempt(generation)) return;
      _setStatus(l10n.rebootingMdbUms);
      await Future.delayed(const Duration(seconds: 8));
      if (!_ownsMdbToUmsAttempt(generation)) return;
      _setStatus(l10n.waitingForUmsDevice);
      await Future.delayed(const Duration(seconds: 6));
      if (!_ownsMdbToUmsAttempt(generation)) return;
      setState(
        () => _device = UsbDevice(
          id: 'dry-run-mdb',
          name: 'Librescoot MDB (Mass Storage)',
          path: Platform.isMacOS
              ? '/dev/rdisk4'
              : Platform.isWindows
              ? r'\\.\PHYSICALDRIVE2'
              : '/dev/sdb',
          vendorId: 0x0525,
          productId: 0xa4a5,
          mode: DeviceMode.massStorage,
          sizeBytes: FlashService.mdbEmmcBytes,
          isRemovable: true,
        ),
      );
      _mdbToUmsAttempt.complete(generation);
      _setPhase(InstallerPhase.mdbFlash);
      return;
    }
    var autoPlayHandedToFlash = false;
    String? failureStatus;
    try {
      if (resuming) {
        // The board rebooted out from under the previous attempt. A previous
        // attempt that got as far as writing the bootloader leaves bootcmd on
        // `ums`, so it comes back in mass storage rather than ethernet, which
        // is the state the next phase wants anyway.
        _setStatus(l10n.waitingForMdb);
        if (!await _waitForAnyDevice(const [
          DeviceMode.ethernet,
          DeviceMode.massStorage,
        ], timeout: mdbUmsWait)) {
          throw _LocalizedInstallException(l10n.umsNotDetectedTimeout);
        }
        if (!_ownsMdbToUmsAttempt(generation)) return;
        if (_device?.mode == DeviceMode.massStorage) {
          _setStatus(l10n.mdbDetectedUmsSkipping);
          _mdbToUmsAttempt.complete(generation);
          _setPhase(InstallerPhase.mdbFlash);
          return;
        }
        _setStatus(l10n.reconnectingSsh);
        await _sshService.connectToMdb();
      }

      // Turn the main pack off before the board goes away. The UMS reboot
      // deactivates it either way, but only by the pack noticing the MDB has
      // stopped talking and timing out, which takes as long as it takes and
      // leaves the contactors closed until it does. Saying so explicitly is
      // both faster and the same outcome the old battery-removal step bought
      // with a seatbox that cannot be closed again from software.
      _setStatus(l10n.deactivatingMainBattery);
      await _deactivateMainBattery();

      _setStatus(l10n.uploadingBootloaderTools);
      await _sshService.configureMassStorageMode();

      // Verify the bootcmd was actually set.
      // fw_setenv behaves as fw_printenv when invoked under that name.
      _setStatus(l10n.verifyingBootloaderConfig);
      try {
        await _sshService.runCommand('ln -sf /tmp/fw_setenv /tmp/fw_printenv');
        final bootcmd = await _sshService.runCommand(
          'fw_printenv bootcmd 2>/dev/null || /tmp/fw_printenv -c /tmp/fw_env.config bootcmd',
        );
        debugPrint('SSH: verified bootcmd = $bootcmd');
        if (!bootcmd.contains('ums')) {
          failureStatus =
              'fw_setenv failed: bootcmd is still: ${bootcmd.trim()}';
        }
      } catch (e) {
        debugPrint('SSH: bootcmd verification failed ($e), proceeding');
      }

      if (failureStatus == null) {
        // Suppress Windows "format this disk" popup before UMS mode
        if (_windowClosing) return;
        await DriverService.suppressAutoPlay();
        await DiskArbitrationService.armWatch();
        if (_windowClosing) return;

        _setStatus(l10n.rebootingMdbUms);
        await _sshService.reboot();
        _setStatus(l10n.waitingForUmsDevice);
        final found = await _waitForDevice(
          DeviceMode.massStorage,
          timeout: mdbUmsWait,
        );
        if (found) {
          if (!_ownsMdbToUmsAttempt(generation)) return;
          autoPlayHandedToFlash = true;
          _mdbToUmsAttempt.complete(generation);
          _setPhase(InstallerPhase.mdbFlash);
          return;
        }

        failureStatus = l10n.umsNotDetectedTimeout;
      }
    } catch (e) {
      failureStatus = 'Error: $e';
    } finally {
      if (!autoPlayHandedToFlash) {
        await DriverService.restoreAutoPlay();
        await DiskArbitrationService.disarmWatch();
      }
    }
    if (!_ownsMdbToUmsAttempt(generation)) return;
    _setStatus(failureStatus, cue: InstallerCue.error);
    setState(() {
      _isProcessing = false;
      _mdbToUmsAttempt.fail(generation, failureStatus);
    });
  }

  /// One labelled fact about the write, with an optional second line for the
  /// thing worth being able to select and paste, such as the device path.
  Widget _flashFact(
    String label,
    String value, {
    String? detail,
    required IconData icon,
  }) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 18, color: Colors.grey.shade500),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                label,
                style: TextStyle(fontSize: 11, color: Colors.grey.shade500),
              ),
              const SizedBox(height: 2),
              Text(value, style: const TextStyle(fontSize: 14)),
              if (detail != null) ...[
                const SizedBox(height: 2),
                SelectableText(
                  detail,
                  style: TextStyle(fontSize: 12, color: Colors.grey.shade400),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _flashNote(IconData icon, String text, {bool danger = false}) {
    final color = danger ? Colors.orange : Colors.grey.shade400;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 16, color: color),
        const SizedBox(width: 12),
        Expanded(
          child: Text(
            text,
            style: TextStyle(fontSize: 13, height: 1.4, color: color),
          ),
        ),
      ],
    );
  }

  Widget _buildMdbFlash(AppLocalizations l10n) {
    if (!_flashConfirmed) {
      final target = _device;
      final image = _downloadState.itemOfType(DownloadItemType.mdbFirmware);
      // The last screen before a destructive write says what is about to be
      // written and where. The confirmation dialog shows the same facts, but
      // only when the system-disk probe came back unknown, so a healthy host
      // was told less about the target than a host whose probe failed.
      return PhaseLayout(
        title: l10n.readyToFlash,
        subtitle: l10n.readyToFlashHint,
        actions: [
          PhaseAction(
            label: l10n.beginFlashing,
            icon: Icons.flash_on,
            primary: true,
            onPressed: () {
              _resetRetries('mdbFlash');
              setState(() => _flashConfirmed = true);
            },
          ),
        ],
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            _flashFact(
              l10n.readyToFlashTargetLabel,
              target == null
                  ? l10n.readyToFlashNoTarget
                  : '${target.name}  ${target.sizeFormatted}',
              detail: (target?.path.isNotEmpty ?? false) ? target!.path : null,
              icon: Icons.storage,
            ),
            if (image != null) ...[
              const SizedBox(height: 12),
              _flashFact(
                l10n.readyToFlashImageLabel,
                image.filename,
                icon: Icons.system_update_alt,
              ),
            ],
            const SizedBox(height: 16),
            _flashNote(
              Icons.delete_forever,
              l10n.readyToFlashErases,
              danger: true,
            ),
            const SizedBox(height: 8),
            if (_configurationBackup != null)
              _flashNote(
                Icons.settings_backup_restore,
                l10n.selectedSettingsRestore,
              ),
            _flashNote(Icons.schedule, l10n.readyToFlashDuration),
            if (Platform.isMacOS) ...[
              const SizedBox(height: 8),
              _flashNote(Icons.info_outline, l10n.macosDiskNotReadable),
            ],
          ],
        ),
      );
    }

    if (!_mdbFlashStarted && !_isProcessing && !_mdbFlashBlocked) {
      _mdbFlashStarted = true;
      Future.microtask(_flashMdb);
    }
    // The longest wait in the install, so it follows the same rule as the
    // others: the overlay while it runs, the whole frame back on a failure,
    // where the log and the retry live.
    if (!_mdbFlashBlocked) {
      // The writer asks macOS for privilege and blocks on a modal until a
      // human answers it, so before the first byte the true state is "waiting
      // for you", not "writing". Telling someone not to disconnect while
      // nothing is happening is how a stalled dialog becomes a pulled cable.
      // While the step is the download, the bar is the download's.
      final image = _downloadState.itemOfType(DownloadItemType.mdbFirmware);
      final downloading =
          image != null &&
          !image.isComplete &&
          _waitSteps.isNotEmpty &&
          _waitSteps[_waitStep.clamp(0, _waitSteps.length - 1)].label ==
              l10n.waitingForMdbFirmware;
      final progress = downloading ? image.progress : _progress;
      final awaitingAuth = Platform.isMacOS && !downloading && _progress <= 0;
      return _waitPhase(
        title: awaitingAuth ? l10n.flashAuthorisationHeading : l10n.flashingMdb,
        warning: awaitingAuth
            ? l10n.flashAwaitingAuthorisation
            : l10n.dbcFlashDoNotDisconnect,
        progress: progress > 0 ? progress : null,
      );
    }
    return PhaseLayout(
      title: l10n.flashingMdb,
      subtitle: l10n.flashingMdbSubheading,
      actions: [
        if (_mdbFlashBlocked) ...[
          PhaseAction(
            label: l10n.showLog,
            icon: Icons.article_outlined,
            side: ActionSide.back,
            onPressed: _showLogDialog,
          ),
          if (!_mdbFlashOwnershipUncertain)
            PhaseAction(
              label: l10n.retryMdbFlash,
              icon: Icons.refresh,
              primary: true,
              onPressed: () {
                _resetRetries('mdbFlash');
                _restartFailedDownloads();
                setState(() {
                  _mdbFlashBlocked = false;
                  _mdbFlashStarted = true;
                });
                Future.microtask(_flashMdb);
              },
            ),
        ],
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LinearProgressIndicator(value: _progress, minHeight: 8),
          const SizedBox(height: 8),
          Text(
            _statusMessage,
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.grey.shade400),
          ),
        ],
      ),
    );
  }

  /// Ask the user to confirm the target before writing, for the case where
  /// Windows could not tell us whether that disk carries boot or system.
  ///
  /// Only the detected disk can be accepted. The other USB disks are shown so
  /// the user has something to compare against, and internal disks are left
  /// out entirely so nothing they could mistake for their own drive appears.
  Future<bool> _confirmFlashTarget(UsbDevice target, String devicePath) async {
    final l10n = AppLocalizations.of(context)!;
    final others = (await _usbDetector.listUsbDisks(
      detectedPath: devicePath,
    )).where((disk) => !disk.isDetectedTarget).toList();
    if (!mounted) return false;

    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.confirmFlashTargetTitle),
        content: SizedBox(
          width: 480,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                DialogProse(l10n.confirmFlashTargetBody, maxWidth: 480),
                const SizedBox(height: 16),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    border: Border.all(color: kAccent),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${target.name}  ${target.sizeFormatted}',
                        style: const TextStyle(fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 4),
                      SelectableText(
                        devicePath,
                        style: TextStyle(
                          fontSize: 12,
                          color: kTextPrimary.withValues(alpha: 0.7),
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        l10n.confirmFlashTargetDetected,
                        style: const TextStyle(fontSize: 12, color: kAccent),
                      ),
                    ],
                  ),
                ),
                if (others.isNotEmpty) ...[
                  const SizedBox(height: 16),
                  Text(
                    l10n.confirmFlashTargetOthers,
                    style: TextStyle(
                      color: kTextPrimary.withValues(alpha: 0.7),
                    ),
                  ),
                  const SizedBox(height: 4),
                  for (final disk in others)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        '${disk.model}  ${disk.sizeFormatted}  ${disk.path}',
                        style: TextStyle(
                          fontSize: 12,
                          color: kTextPrimary.withValues(alpha: 0.5),
                        ),
                      ),
                    ),
                ],
                const SizedBox(height: 16),
                Text(
                  l10n.confirmFlashTargetInternalHidden,
                  style: TextStyle(
                    fontSize: 12,
                    color: kTextPrimary.withValues(alpha: 0.5),
                  ),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.cancelButton),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.confirmFlashTargetAccept),
          ),
        ],
      ),
    );
    return confirmed ?? false;
  }

  /// Stop the flash and hand control back to the user.
  ///
  /// The build path starts the flash whenever it is neither running nor
  /// already started, so a failure that only clears those two flags is picked
  /// up again on the very next frame and spins. Blocking is what turns a
  /// failure the code cannot resolve by itself into a manual retry.
  void _blockMdbFlash({bool ownershipUncertain = false}) {
    if (!mounted) return;
    setState(() {
      _isProcessing = false;
      _mdbFlashStarted = false;
      _mdbFlashBlocked = true;
      _mdbFlashOwnershipUncertain =
          _mdbFlashOwnershipUncertain || ownershipUncertain;
    });
  }

  Future<void> _flashMdb() async {
    if (_windowClosing || !mounted) return;
    var retryFlashAfterCleanup = false;
    final l10n = AppLocalizations.of(context)!;
    bool mdbDownloadsReady() {
      final image = _downloadState.itemOfType(DownloadItemType.mdbFirmware);
      final bmap = _downloadState.itemOfType(DownloadItemType.mdbBmap);
      return image != null &&
          image.isComplete &&
          (bmap == null || bmap.isComplete);
    }

    // Timings from real runs: the path resolves in seconds, the bmap write of
    // a stage-0 image takes about a minute and a half. The flasher's own
    // per-phase messages carry the detail and land in the log tail. The
    // download is a step of its own where it is still running, so the card
    // does not sit on "waiting for device path" for a file that has not
    // arrived.
    _beginWait([
      if (!mdbDownloadsReady())
        WaitStep(
          label: l10n.waitingForMdbFirmware,
          typical: const Duration(minutes: 3),
        ),
      WaitStep(
        label: l10n.waitingForDevicePath,
        typical: const Duration(seconds: 15),
      ),
      WaitStep(label: l10n.flashingMdb, typical: const Duration(seconds: 90)),
    ]);
    setState(() => _isProcessing = true);
    // Taken once the write is about to start, not here: the lease is what
    // refuses to quit the installer, and there is nothing to protect while
    // the image is still downloading.
    CriticalOperationLease? criticalOperation;

    if (_isDryRun) {
      criticalOperation = _acquireCriticalOperation();
      try {
        _setStatus(l10n.waitingForDevicePath);
        await Future.delayed(const Duration(seconds: 5));
        if (!mounted || _currentPhase != InstallerPhase.mdbFlash) return;
        for (var i = 0; i <= 100; i++) {
          _setStatus(l10n.flashingMdb, progress: i / 100);
          await Future.delayed(const Duration(milliseconds: 900));
          if (!mounted || _currentPhase != InstallerPhase.mdbFlash) return;
        }
        _setPhase(InstallerPhase.scooterPrep);
        return;
      } finally {
        criticalOperation.release();
      }
    }

    // Every full-image write reformats /data. A fallback after an artifact
    // failure may therefore erase configuration that was already restored
    // after the stage-0 write; make the next boot verify and restore it again.
    if (_configurationBackup != null) {
      _configurationRestoreVerified = false;
      _configurationPostFinalizeVerified = false;
    }

    await DriverService.suppressAutoPlay();
    await DiskArbitrationService.armWatch();
    try {
      if (!mdbDownloadsReady()) {
        _setStatus(l10n.waitingForMdbFirmware);
        await waitForDownloads(
          isReady: mdbDownloadsReady,
          currentError: () => _downloadState.error,
          isCancelled: () => !mounted,
        );
      }
      final mdbItem = _downloadState.itemOfType(DownloadItemType.mdbFirmware)!;
      criticalOperation = _acquireCriticalOperation();

      // Resolve the block device path (macOS needs diskutil lookup)
      _setStatus(l10n.waitingForDevicePath);
      String? devicePath;
      for (var i = 0; i < 45; i++) {
        devicePath = _device?.path;
        if (devicePath != null && devicePath.isNotEmpty) break;
        devicePath = await _usbDetector.resolveDevicePath();
        if (devicePath != null && devicePath.isNotEmpty) break;
        await Future.delayed(const Duration(seconds: 1));
        if (!mounted) return;
      }
      if (devicePath == null || devicePath.isEmpty) {
        criticalOperation.release();
        await _logMassStorageDiagnostics();
        // The board answered as U-Boot's download gadget: that is a USB
        // device with no disk behind it, and it is not the cable.
        _setStatus(
          (_device ?? _usbDetector.currentDevice)?.mode ==
                  DeviceMode.massStorage
              ? l10n.massStorageWithoutDisk
              : l10n.noDevicePathFound,
        );
        _blockMdbFlash();
        return;
      }
      debugPrint('Flash: device path resolved: $devicePath');

      final flashService = FlashService()..l10n = l10n;

      // Fall back to the detector's own last-known device: _device is set
      // from the poll stream via setState, so it can lag a frame behind the
      // path we just resolved. Without the fallback that lag would present
      // as vendorId 0 and block a perfectly good flash. If both are null we
      // genuinely cannot confirm what we are about to write to, and the
      // guard below refuses -- which is the outcome we want.
      var target = _device ?? _usbDetector.currentDevice;

      // Windows could not say whether this disk carries boot or system. The
      // detector already matched it by vendor and product, so put that to the
      // user rather than guessing in either direction.
      // Only a mass-storage target is worth confirming; anything else is
      // refused by the product-ID guard regardless of the answer.
      if (target != null &&
          target.mode == DeviceMode.massStorage &&
          target.systemDiskVerdict == SystemDiskVerdict.unknown) {
        final confirmed = await _confirmFlashTarget(target, devicePath);
        if (!mounted) return;
        if (!confirmed) {
          debugPrint('Flash: user did not confirm $devicePath as the target');
          criticalOperation.release();
          _setStatus(l10n.flashTargetNotConfirmed, cue: InstallerCue.critical);
          _blockMdbFlash();
          return;
        }
        debugPrint('Flash: user confirmed $devicePath as the target');
      }

      // The confirmation dialog and the path lookup both yield to the event
      // loop. Re-probe immediately before any destructive validation so a
      // removed disk cannot be replaced by another device at the same path.
      final freshTarget = await _usbDetector.detectDevice();
      final freshPath = await _usbDetector.resolveDevicePath();
      if (!mounted) return;
      final sameTarget = UsbDetector.isSameMassStorageTarget(
        expected: target,
        observed: freshTarget,
        expectedPath: devicePath,
        observedPath: freshPath,
      );
      if (!sameTarget || freshTarget == null || freshPath == null) {
        debugPrint(
          'Flash: target changed before write (old=$target/$devicePath '
          'new=$freshTarget/$freshPath)',
        );
        criticalOperation.release();
        _setStatus(l10n.noDevicePathFound, cue: InstallerCue.error);
        _blockMdbFlash(ownershipUncertain: true);
        return;
      }
      final verifiedTarget = freshTarget;
      final verifiedPath = freshPath;
      target = verifiedTarget;
      devicePath = verifiedPath;

      // Linux has no verdict from the enumeration itself, so ask now, with the
      // resolved path in hand. Anything mounted on the disk answers this
      // without needing to know which disk is which.
      final linuxVerdict = Platform.isLinux
          ? await _usbDetector.linuxSystemDiskVerdict(devicePath)
          : null;
      if (linuxVerdict != null) {
        debugPrint(
          'Flash: linux system-disk verdict for $devicePath: '
          '${linuxVerdict.name}',
        );
      }
      SafetyCheck validateTarget({
        UmsBoard board = UmsBoard.unknown,
      }) => flashService.validateDevice(
        devicePath: verifiedPath,
        sizeBytes: verifiedTarget.sizeBytes,
        isRemovable: verifiedTarget.isRemovable,
        isSystemDisk: verifiedTarget.isSystemDisk,
        vendorId: verifiedTarget.vendorId,
        productId: verifiedTarget.productId,
        // Inert in validateDevice off Linux, but passed so a rule added
        // there later reads the real verdict rather than a constant unknown.
        systemDiskVerdict: linuxVerdict ?? verifiedTarget.systemDiskVerdict,
        detectedPath: verifiedTarget.path,
        bootloaderBoard: board,
      );
      var safetyCheck = validateTarget();
      if (safetyCheck.passed) {
        _setStatus(l10n.verifyingBootloaderConfig);
        final probeGeneration = _usbDetector.deviceEventGeneration;
        final board = await flashService.probeUmsBoard(verifiedPath);
        if (!mounted) return;
        safetyCheck = validateTarget(board: board);

        // A slow UMS read can outlive a disconnect and disk-number reuse.
        final afterProbe = await _usbDetector.detectDevice();
        final afterProbePath = await _usbDetector.resolveDevicePath();
        if (!mounted) return;
        if (probeGeneration != _usbDetector.deviceEventGeneration ||
            !UsbDetector.isSameMassStorageTarget(
              expected: verifiedTarget,
              observed: afterProbe,
              expectedPath: verifiedPath,
              observedPath: afterProbePath,
            )) {
          criticalOperation.release();
          _setStatus(l10n.noDevicePathFound, cue: InstallerCue.error);
          _blockMdbFlash(ownershipUncertain: true);
          return;
        }
      }
      if (!safetyCheck.passed) {
        debugPrint(
          'Flash: safety check failed: ${safetyCheck.errors.join('; ')}',
        );
        criticalOperation.release();
        _setStatus(
          '${l10n.safetyCheckFailed}: ${l10n.cannotFlashSafety}\n${safetyCheck.errors.join('\n')}',
        );
        _blockMdbFlash();
        return;
      }

      final bmapPath = _downloadState.bmapPathFor(DownloadItemType.mdbFirmware);
      _setStatus(l10n.flashingMdb);
      await flashService.writeTwoPhase(
        mdbItem.localPath!,
        devicePath,
        bmapPath: bmapPath,
        onProgress: (progress, message) {
          _setStatus(message, progress: progress);
        },
      );

      criticalOperation.release();
      _setStatus(l10n.mdbFlashComplete);
      await Future.delayed(const Duration(seconds: 1));
      _setPhase(InstallerPhase.scooterPrep);
    } on DownloadWaitCancelled {
      return;
    } catch (e, stackTrace) {
      debugPrint('Flash ERROR: $e');
      debugPrint('Flash STACKTRACE: $stackTrace');
      criticalOperation?.release();

      final errText = e.toString();
      final failureDeviceGeneration = _usbDetector.deviceEventGeneration;
      if (e is FlashStalledException) {
        _setStatus(errText, cue: InstallerCue.error);
        _blockMdbFlash(ownershipUncertain: true);
        return;
      }
      final downloadFailure = e is DownloadWaitFailure;
      final badImage = FlashService.isSourceImageFailure(errText);
      final midWrite = FlashService.failedWrite(errText);
      final pathGone =
          errText.contains('No such file or directory') ||
          errText.contains('authopen') ||
          errText.contains('device not configured');

      String diagnosis = errText;
      if (downloadFailure) {
        diagnosis = errText;
      } else if (badImage) {
        final cacheDir = await DownloadService.getCacheDir();
        diagnosis +=
            '\n\nThe downloaded firmware image is damaged or incomplete. '
            'The boot area was not written. Retrying with the same file '
            'fails the same way: delete the firmware files in '
            '${cacheDir.path} and start the installer again to download a '
            'fresh copy.';
      } else if (midWrite != null) {
        final mb = (midWrite.bytes / (1024 * 1024)).toStringAsFixed(1);
        diagnosis +=
            '\n\nDevice stopped responding mid-write ${midWrite.preposition} $mb MB. '
            'This is almost always the USB cable or port. '
            'Unplug and replug the USB cable (try a different cable or port), then retry. '
            'Only power-cycle the MDB if the device does not reappear.';
      } else if (pathGone || _device == null) {
        diagnosis +=
            '\n\nDevice is no longer present. '
            'Unplug and replug the USB cable, then retry. '
            'Only power-cycle the MDB if the device does not reappear.';
      } else if (_device!.mode != DeviceMode.massStorage) {
        diagnosis +=
            '\n\nDevice is in ${_device!.mode.name} mode, not mass storage. '
            'Power-cycle the board so u-boot re-enters UMS mode.';
      } else {
        diagnosis += '\n\nDevice is still visible: you can retry.';
      }
      _setStatus(diagnosis, cue: InstallerCue.error);
      setState(() => _isProcessing = false);

      if (!await _shouldRetry('mdbFlash')) {
        _blockMdbFlash();
        return;
      }

      // otherwise we burn retries against a stale path that can't be
      // opened. Detector was resumed by releasing our lease above.
      _setStatus('$diagnosis\n\n${l10n.waitingForDeviceRedetection}');
      final back = await _waitForMassStorageDevice(
        timeout: const Duration(seconds: 60),
        afterDeviceGeneration: failureDeviceGeneration,
      );

      // A board that comes back as a network device booted the image, which
      // means the write that "failed" had already finished. Retrying then
      // waits forever for a mass-storage device that is never coming, and the
      // user is stuck in front of a flash screen for a flash that is done.
      //
      // _mdbFlashStarted stays set, as on the success path above. Clearing it
      // satisfies the build path's start conditions again and launches a
      // second flash before the phase change lands.
      if (!back && _device?.mode == DeviceMode.ethernet) {
        debugPrint('Flash: board booted the image, treating the flash as done');
        _setStatus(l10n.mdbFlashComplete);
        await Future.delayed(const Duration(seconds: 1));
        _setPhase(InstallerPhase.scooterPrep);
        return;
      }

      if (!back) {
        _setStatus(
          '$diagnosis\n\nDevice did not come back within 60s. '
          'Replug the USB (or, as a last resort, power-cycle the MDB) '
          'and use the manual retry button.',
        );
        _blockMdbFlash();
        return;
      }
      retryFlashAfterCleanup = true;
    } finally {
      try {
        if (!_mdbFlashOwnershipUncertain) {
          await DriverService.restoreAutoPlay();
          await DiskArbitrationService.disarmWatch();
        } else {
          debugPrint(
            'Flash: keeping host disk suppression because the writer may '
            'still own the device',
          );
        }
      } finally {
        criticalOperation?.release();
      }
      if (retryFlashAfterCleanup && mounted) {
        setState(() => _mdbFlashStarted = false);
      }
    }
  }

  Future<bool> _waitForMassStorageDevice({
    required Duration timeout,
    required int afterDeviceGeneration,
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      if (!mounted) return false;
      if (_usbDetector.deviceEventGeneration <= afterDeviceGeneration) {
        await Future.delayed(const Duration(seconds: 1));
        continue;
      }
      final detected = _usbDetector.currentDevice;
      if (detected == null || detected.mode != DeviceMode.massStorage) {
        await Future.delayed(const Duration(seconds: 1));
        continue;
      }
      final detectedIdentity = (
        detected.id,
        detected.mode,
        detected.path,
        detected.sizeBytes,
        detected.vendorId,
        detected.productId,
      );
      final path = await _usbDetector.resolveDevicePath();
      final current = _usbDetector.currentDevice;
      final identityStillMatches =
          current != null &&
          (
                current.id,
                current.mode,
                current.path,
                current.sizeBytes,
                current.vendorId,
                current.productId,
              ) ==
              detectedIdentity;
      if (identityStillMatches &&
          UsbDetector.acceptsFreshMassStorageTarget(
            failureGeneration: afterDeviceGeneration,
            currentGeneration: _usbDetector.deviceEventGeneration,
            device: current,
            path: path,
          )) {
        _device = current;
        debugPrint('Flash: device reappeared as $path');
        return true;
      }
      await Future.delayed(const Duration(seconds: 1));
    }
    return false;
  }

  void _advanceFromScooterPrep({required bool manualPowerCut}) {
    setState(() => _manualPowerCut = manualPowerCut);
    _setPhase(InstallerPhase.mdbBoot);
  }

  Widget _buildScooterPrep(AppLocalizations l10n) {
    return PhaseLayout(
      title: l10n.scooterPrepHeading,
      subtitle: l10n.scooterPrepSubheading,
      actions: [
        if (_manualInstructionsSeen)
          PhaseAction(
            label: l10n.confirmManualPowerCut,
            icon: Icons.build_outlined,
            onPressed: () => _advanceFromScooterPrep(manualPowerCut: true),
          ),
        PhaseAction(
          label: l10n.doneBrakeRestart,
          icon: Icons.arrow_forward,
          primary: true,
          onPressed: () => _advanceFromScooterPrep(manualPowerCut: false),
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // The brake gesture is the primary route because it reaches the same
          // outcome without the seatbox: no main battery to lift out, no CBB to
          // unplug, no pole to unbolt, and so none of the ways those go wrong.
          // The nRF52 sees the brake line directly, which is why it still works
          // with the main processor parked in the bootloader.
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: Colors.cyan.shade900.withValues(alpha: 0.15),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: Colors.cyan.shade800),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l10n.brakeResetHeading,
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 6),
                OptimalWrapText(
                  l10n.brakeResetIntro,
                  style: TextStyle(color: Colors.grey.shade300, height: 1.4),
                ),
                const SizedBox(height: 18),
                BrakeGesturePacer(onCue: _sounds.play),
                const SizedBox(height: 14),
                OptimalWrapText(
                  l10n.brakeResetAfterNote,
                  style: TextStyle(fontSize: 12, color: Colors.grey.shade500),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),

          // Kept, not replaced: a scooter whose levers are already apart for
          // other work, or one where the gesture does not take, still needs the
          // route that always works.
          ExpansionTile(
            leading: const Icon(Icons.build_outlined, size: 20, color: kAccent),
            title: Text(
              l10n.scooterPrepManualFallback,
              style: const TextStyle(
                fontSize: 14,
                color: kAccent,
                fontWeight: FontWeight.w600,
              ),
            ),
            onExpansionChanged: (open) {
              if (open && !_manualInstructionsSeen) {
                setState(() => _manualInstructionsSeen = true);
              }
            },
            expandedCrossAxisAlignment: CrossAxisAlignment.start,
            children: [
              InstructionStep(
                number: 1,
                title: l10n.disconnectCbb,
                description: l10n.disconnectCbbDesc,
                isWarning: true,
                beforeImageAsset:
                    'assets/images/lsi-unu_scooter_cbb_connected.jpg',
                imageAsset:
                    'assets/images/lsi-unu_scooter_cbb_disconnected.jpg',
              ),
              InstructionStep(
                number: 2,
                title: l10n.disconnectAuxPole,
                description: l10n.disconnectAuxPoleDesc,
                isWarning: true,
                beforeImageAsset:
                    'assets/images/lsi-unu_scooter_aux_connected.jpg',
                imageAsset:
                    'assets/images/lsi-unu_scooter_aux_pos_disconnected.jpg',
              ),
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.orange.shade900.withValues(alpha: 0.3),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.orange.shade700),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.warning, color: Colors.orange),
                    const SizedBox(width: 12),
                    Expanded(
                      child: OptimalWrapText(
                        l10n.auxDisconnectWarning,
                        style: const TextStyle(
                          color: Colors.orange,
                          fontSize: 13,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _returnToManualRestart() async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.manualRestartFallbackTitle),
        content: DialogProse(l10n.manualRestartFallbackWarning),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(l10n.cancelButton),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(l10n.manualRestartFallbackAction),
          ),
        ],
      ),
    );
    if (confirmed == true &&
        mounted &&
        _currentPhase == InstallerPhase.mdbBoot) {
      _setPhase(InstallerPhase.scooterPrep);
    }
  }

  Widget _buildMdbBoot(AppLocalizations l10n) {
    // The manual route has something to do on this screen - the AUX pole goes
    // back on - so it keeps the whole frame. The brake-gesture route is pure
    // waiting, and a failure gets the frame back for the retry.
    if (!_manualPowerCut && !_mdbBootAttempt.isFailed) {
      return _waitPhase(
        title: l10n.waitingForMdbBoot,
        warning: l10n.mdbBootRestartingNote,
        actions: [
          TextButton(
            onPressed: _returnToManualRestart,
            child: Text(l10n.manualRestartFallbackAction),
          ),
        ],
      );
    }
    return _waitingPhase(
      title: l10n.waitingForMdbBoot,
      status: _statusMessage.isEmpty
          ? l10n.waitingForUsbDevice
          : _statusMessage,
      actions: [
        if (_mdbBootAttempt.isFailed) ...[
          if (!_manualPowerCut)
            PhaseAction(
              label: l10n.manualRestartFallbackAction,
              icon: Icons.build_outlined,
              side: ActionSide.back,
              onPressed: _returnToManualRestart,
            ),
          PhaseAction(
            label: l10n.retryMdbBoot,
            icon: Icons.refresh,
            primary: true,
            onPressed: () => _startMdbBoot(explicitRetry: true),
          ),
        ],
      ],
      extra: [
        const SizedBox(height: 20),
        // Only the manual route unplugs anything, and the installer cannot
        // tell the two restarts apart from outside, so this follows what the
        // user actually chose. Asking for an AUX pole back from someone who
        // used the brake gesture sends them looking for a screw they never
        // undid.
        if (_manualPowerCut)
          InstructionStep(
            title: l10n.reconnectAuxPole,
            description: l10n.reconnectAuxPoleDesc,
            imageAsset: 'assets/images/lsi-unu_scooter_aux_connected.jpg',
          )
        else
          OptimalWrapText(
            l10n.mdbBootRestartingNote,
            style: TextStyle(color: Colors.grey.shade400),
            textAlign: TextAlign.center,
          ),
        const SizedBox(height: 16),
        OptimalWrapText(
          l10n.dbcLedHint,
          textAlign: TextAlign.center,
          style: TextStyle(color: Colors.grey.shade500, fontSize: 12),
        ),
      ],
    );
  }

  static const Duration _mdbBootCeiling = Duration(minutes: 10);

  void _startMdbBoot({bool explicitRetry = false}) {
    if (!mounted || _currentPhase != InstallerPhase.mdbBoot) return;
    if (explicitRetry) NetworkService.allowElevationPromptAgain();
    final generation = _mdbBootAttempt.begin();
    if (generation == null) return;
    setState(() => _isProcessing = true);
    unawaited(_waitForMdbBoot(generation));
  }

  /// Whether this reconnect run is still the live one.
  ///
  /// Retrying supersedes rather than queues: the newer run owns _isProcessing
  /// and the substep list, so a superseded run returns without touching
  /// either. Without this, offering a retry during the wait would let two
  /// runs write the same substeps and share one SSH session.
  bool _ownsReconnect(int generation) {
    return mounted &&
        _currentPhase == InstallerPhase.reconnect &&
        _reconnectAttempt.isCurrent(generation);
  }

  bool _ownsMdbBootAttempt(int generation) {
    return mounted &&
        _currentPhase == InstallerPhase.mdbBoot &&
        _mdbBootAttempt.isCurrent(generation);
  }

  void _failMdbBoot(int generation, String message) {
    if (!_ownsMdbBootAttempt(generation)) return;
    _setStatus(message);
    setState(() {
      _isProcessing = false;
      _mdbBootAttempt.fail(generation, message);
    });
  }

  Future<void> _waitForMdbBoot(int generation) async {
    final l10n = AppLocalizations.of(context)!;
    // The board is off for most of this; two minutes is normal, and saying so
    // is the difference between waiting and reaching for the cable. Measured
    // on a healthy board: gadget back on the bus at +10s, network up at
    // ~+114s, ten stable pings at ~+132s. A typical under that marks every
    // good boot as running long, which is how an overdue mark stops meaning
    // anything.
    _beginWait([
      WaitStep(
        label: l10n.waitingStableConnection,
        typical: stableConnectionTypical,
      ),
      WaitStep(
        label: l10n.reconnectingSsh,
        typical: const Duration(seconds: 25),
      ),
    ]);

    if (_isDryRun) {
      _setStatus(l10n.waitingForMdbRestart);
      await Future.delayed(const Duration(seconds: 25));
      if (!_ownsMdbBootAttempt(generation)) return;
      _setStatus(l10n.reconnectingSsh);
      await Future.delayed(const Duration(seconds: 20));
      if (!_ownsMdbBootAttempt(generation)) return;
      _mdbBootAttempt.complete(generation);
      _setPhase(_beginMdbInstall());
      return;
    }

    // A board still in mass storage has not been restarted yet: that is the
    // state a successful flash leaves it in, and the restart is what ends it.
    // Only a board that goes away and comes BACK as mass storage failed to
    // take the image, so wait for it to leave before judging the mode, or a
    // correctly written board gets re-written at the moment its power is
    // pulled.
    //
    // A board that is already anything else has restarted, whether or not this
    // screen saw it happen. Waiting for it to disappear then would be waiting
    // for something that is already done.
    var sawRestart = false;
    final deadline = DateTime.now().add(_mdbBootCeiling);
    Duration remaining() => deadline.difference(DateTime.now());
    bool expired() => !DateTime.now().isBefore(deadline);
    while (true) {
      final action = mdbBootActionFor(
        mode: _device?.mode,
        sawRestart: sawRestart,
      );
      if (action == MdbBootAction.proceed || action == MdbBootAction.reflash) {
        break;
      }
      if (expired()) {
        _failMdbBoot(generation, l10n.mdbBootGaveUp(_mdbBootCeiling.inMinutes));
        return;
      }
      _setStatus(switch (action) {
        MdbBootAction.waitForRestart => l10n.waitingForMdbRestart,
        // The board is announcing this on the bus under the boot ROM's own
        // identity. Saying nothing leaves an operator watching a wait that
        // looks identical to a slow boot, and the one thing that would cost
        // them the board here is deciding to intervene.
        MdbBootAction.waitForRecovery => l10n.waitingForBoardRecovery,
        _ => l10n.waitingForUsbDevice,
      });
      // Leaving mass storage, or leaving the bus at all, is the restart.
      if (_device?.mode != DeviceMode.massStorage) sawRestart = true;
      await Future.delayed(const Duration(seconds: 1));
      if (!_ownsMdbBootAttempt(generation)) return;
    }

    if (expired()) {
      _failMdbBoot(generation, l10n.mdbBootGaveUp(_mdbBootCeiling.inMinutes));
      return;
    }
    if (mdbBootActionFor(mode: _device?.mode, sawRestart: sawRestart) ==
        MdbBootAction.reflash) {
      if (!_ownsMdbBootAttempt(generation)) return;
      _mdbBootAttempt.complete(generation);
      _setStatus(l10n.mdbStillUms, cue: InstallerCue.critical);
      setState(() {
        _isProcessing = false;
        _mdbFlashStarted = false;
        _mdbFlashBlocked = false;
      });
      _setPhase(InstallerPhase.mdbFlash);
      return;
    }

    _setStatus(l10n.mdbDetectedNetwork);
    if (!_firstImageBootSoundPlayed && _mdbFlashStarted) {
      _firstImageBootSoundPlayed = true;
      _sounds.play(InstallerCue.boot);
    }

    // Reconfigure the host iface BEFORE pinging. The MDB reboot tears down the
    // cdc_ether USB iface; on Linux+NetworkManager the new iface (often a fresh
    // enxXXXX) doesn't carry our prior unmanaged flag or 192.168.7.50, so pings
    // would never succeed without redoing the static config. configureInterface
    // no-ops if the MDB is already reachable.
    //
    // The board came back on a fresh device node, so Windows ranked its
    // drivers again from scratch and anything that outranks ours has just
    // won. Put the binding back before assuming there is an interface.
    if (expired()) {
      _failMdbBoot(generation, l10n.mdbBootGaveUp(_mdbBootCeiling.inMinutes));
      return;
    }
    await _ensureDriverBinding();
    if (!_ownsMdbBootAttempt(generation) || expired()) {
      if (expired()) {
        _failMdbBoot(generation, l10n.mdbBootGaveUp(_mdbBootCeiling.inMinutes));
      }
      return;
    }

    final networkService = NetworkService();
    final iface = await networkService.findLibrescootInterface();
    if (!_ownsMdbBootAttempt(generation)) return;
    if (expired()) {
      _failMdbBoot(generation, l10n.mdbBootGaveUp(_mdbBootCeiling.inMinutes));
      return;
    }
    if (iface != null) {
      try {
        await networkService.configureInterface(iface);
      } on NetworkPrivilegeException catch (e) {
        _failMdbBoot(generation, l10n.errorPrefix(e.toString()));
        return;
      }
      if (!_ownsMdbBootAttempt(generation)) return;
    }

    // A board that has just been written boots stage 0 from scratch, which
    // takes a couple of minutes. Until that is up, pings failing is what a
    // healthy install looks like, so the hint about the host's network stack
    // has to stay off the screen for longer than the boot takes. It used to
    // count loop iterations rather than seconds, and each iteration is a ping
    // plus a delay, so "15" arrived after about 27 seconds and accused
    // NetworkManager while the scooter was still starting up.
    const stallHintAfter = stableConnectionStallAfter;
    var stableCount = 0;
    DateTime? failingSince;
    var diagnosticsLogged = false;
    while (stableCount < 10) {
      if (expired()) {
        _failMdbBoot(generation, l10n.mdbBootGaveUp(_mdbBootCeiling.inMinutes));
        return;
      }
      final reachable = await _pingMdb(timeout: remaining());
      if (!_ownsMdbBootAttempt(generation)) return;
      if (expired()) {
        _failMdbBoot(generation, l10n.mdbBootGaveUp(_mdbBootCeiling.inMinutes));
        return;
      }
      if (reachable) {
        stableCount++;
        failingSince = null;
        _setStatus(l10n.pingStable(stableCount));
      } else {
        stableCount = 0;
        failingSince ??= DateTime.now();
        final failedFor = DateTime.now().difference(failingSince);
        if (failedFor >= stallHintAfter &&
            !diagnosticsLogged &&
            Platform.isLinux &&
            iface != null) {
          diagnosticsLogged = true;
          final diag = await networkService.gatherLinuxDiagnostics(iface.name);
          if (!_ownsMdbBootAttempt(generation)) return;
          debugPrint(
            'Network: stable-ping stalled ${failedFor.inSeconds}s '
            'on ${iface.name}.\n$diag',
          );
          _setStatus(l10n.stableConnectionStallHint);
        } else if (!diagnosticsLogged) {
          _setStatus(l10n.waitingStableConnection);
        }
      }
      final pause = remaining();
      if (pause <= Duration.zero) {
        _failMdbBoot(generation, l10n.mdbBootGaveUp(_mdbBootCeiling.inMinutes));
        return;
      }
      await Future.delayed(
        pause < const Duration(seconds: 1) ? pause : const Duration(seconds: 1),
      );
      if (!_ownsMdbBootAttempt(generation)) return;
    }

    if (expired()) {
      _failMdbBoot(generation, l10n.mdbBootGaveUp(_mdbBootCeiling.inMinutes));
      return;
    }
    _setStatus(l10n.reconnectingSsh);
    try {
      await _sshService.connectToMdb();
      if (!_ownsMdbBootAttempt(generation)) return;

      // Reapply the install-time scooter config on the freshly-flashed image:
      // usb0 must stay up while the scooter is locked (so we keep RNDIS for
      // the rest of the install), auto-standby and the alarm must be off so
      // the next 10–20 minutes of DBC flash + BT pairing + keycard setup
      // don't put the MDB into suspend or honk the alarm at the workshop.
      // All three get reset at finish, see _resetPersistedSettings.
      //
      // All of them are redis writes, and the image running right now is the
      // stage-0 bootstrap one whenever the artifact phase is what comes next,
      // which has no redis for them to reach. Skip them in that case and let
      // the artifact phase run them after its reboot. Note this is not the
      // same test as _expectMinimalMdb: the shortcut that finds the board
      // already in mass storage also writes a stage-0 image without ever
      // setting that flag.
      if (!_mdbArtifactPending) {
        try {
          await _sshService.runCommand('lsc set scooter.usb0-policy always-on');
          debugPrint('UI: scooter.usb0-policy=always-on (mdb-boot)');
        } catch (e) {
          debugPrint(
            'UI: failed to set scooter.usb0-policy=always-on at mdb-boot (ok): $e',
          );
        }
        await _disableInstallerHazards(label: 'mdb-boot');
      }

      // A freshly written stage-0 image is still mounting and resizing /data.
      // Restoring before that mount would write into the root filesystem and
      // then report success for files the real data partition will hide.
      final configurationBackup = _configurationBackup;
      if (configurationBackup != null && !_configurationRestoreVerified) {
        _setStatus(l10n.restoringConfig);
        if (!await _waitForDataPartition()) return;
        if (!_ownsMdbBootAttempt(generation)) return;
        await _configurationService.restore(configurationBackup);
        if (!_ownsMdbBootAttempt(generation)) return;
        setState(() => _configurationRestoreVerified = true);
      }

      // Start the reader only after selected keycard files have been restored,
      // so it sees the real master list. Do this before background artifact
      // uploads begin; they share the SSH transport and used to turn reader
      // startup into a long wait on the keycard screen.
      try {
        await _sshService.prestartKeycardService();
        debugPrint('SSH: prestarted librescoot-keycard after MDB restore');
      } catch (e) {
        debugPrint(
          'SSH: keycard prestart after MDB restore failed (will retry): $e',
        );
      }

      if (!_ownsMdbBootAttempt(generation)) return;
      _mdbBootAttempt.complete(generation);
      _setPhase(_beginMdbInstall());
    } on DataPartitionWaitException catch (e) {
      _failMdbBoot(generation, l10n.errorPrefix(e.toString()));
    } catch (e) {
      _failMdbBoot(generation, l10n.sshReconnectionFailed(e.toString()));
    }
  }

  /// What the dashboard says while the trampoline works, in the language this
  /// installer is running in.
  ///
  /// The operator reading the dashboard is the one who started the run, so the
  /// UI language is the right one. Separate from [DeviceFinish.language],
  /// which is the owner's dashboard language afterwards.
  DashboardMessages _buildDashboardMessages() {
    final l10n = AppLocalizations.of(context)!;
    return DashboardMessages(
      banner: l10n.dbcSayBanner,
      installing: l10n.dbcSayInstalling,
      installed: l10n.dbcSayInstalled,
      // The version is not ours to fill: the script reads it off the board
      // after the reboot, long after this string is written.
      running: l10n.dbcSayRunning(DashboardMessages.versionToken),
      maps: l10n.dbcSayMaps,
      routing: l10n.dbcSayRouting,
      failed: l10n.dbcSayFailed,
      swap1: l10n.dbcSaySwap1,
      swap2: l10n.dbcSaySwap2,
      done: l10n.dbcSayDone,
      failOnboot: l10n.dbcSayFailOnboot,
      failDbc: l10n.dbcSayFailDbc,
      failTiles: l10n.dbcSayFailTiles(DashboardMessages.tileErrorsToken),
    );
  }

  /// What the trampoline needs to close the install out without the laptop.
  /// Everything here is settled by the time the dashboard files are staged:
  /// the plan on the plan screen, the language on the welcome screen, the
  /// channel with the download queue, and the keycards two phases ago.
  DeviceFinish _buildDeviceFinish() {
    final lang = Localizations.localeOf(context).languageCode;
    final artifact = _downloadState.artifactFor(Board.mdb);
    return DeviceFinish(
      onDevice: true,
      // Normal mass-storage entry seeds a clean-install plan before flashing.
      // A null plan remains only for the legacy --*-image path, whose image is
      // self-contained and intentionally has full-image semantics.
      mdbAction: _plan?.mdb.action ?? BoardAction.fullImage,
      mdbTargetVersion: artifact == null
          ? ''
          : _downloadState.releaseTag ??
                _versionFromArtifactFilename(artifact.filename) ??
                '',
      // Anything outside the two the dashboard ships would be a settings key
      // it cannot honour, so leave it unset and let the default stand.
      language: (lang == 'en' || lang == 'de') ? lang : '',
      otaChannel: _downloadState.channel.name,
      completionSound: _completionSound,
      preserveSettings:
          _configurationBackup?.categories.contains(
            ConfigurationCategory.settings,
          ) ??
          false,
    );
  }

  /// Where the CBB step hands off. There are two ways into it and they arrive
  /// from opposite sides of the pairing block: after the artifact gate, where
  /// pairing is already behind us, and straight from the plan screen when
  /// there is no MDB work at all, where it has not happened yet. Sending the
  /// second case onward would skip pairing and keycards for a dashboard-only
  /// install.
  InstallerPhase get _phaseAfterCbbReconnect => (_plan?.needsHandoff ?? true)
      ? InstallerPhase.dbcPrep
      : InstallerPhase.finish;

  /// Where the artifact gate hands off once the board is on the new version.
  InstallerPhase get _phaseAfterMdbInstall => _phaseBeforeDbcWork;

  /// The dashboard work, or the CBB step first when there is a disconnection
  /// to undo.
  ///
  /// Only the manual power cut asks the user to unplug the CBB, and only that
  /// route has anything to check afterwards. On every other route the CBB has
  /// not been touched since the health check said it was fine, so the screen
  /// has nothing to say and stands between the user and the upload progress.
  InstallerPhase get _phaseBeforeDbcWork {
    if (!(_plan?.needsHandoff ?? true)) return InstallerPhase.finish;
    return _manualPowerCut
        ? InstallerPhase.cbbReconnect
        : InstallerPhase.dbcPrep;
  }

  /// Where the pairing block hands off. Bluetooth and keycards run before
  /// the dashboard is flashed, because the trampoline stops and masks
  /// librescoot-bluetooth and librescoot-keycard for the whole of its run
  /// and the laptop is unplugged by then: a pairing window opened after
  /// TrampolineService.start() has no services behind it. With no dashboard
  /// work in the plan there is no trampoline either, so the laptop-side
  /// finish takes over directly.
  InstallerPhase get _phaseAfterKeycardSetup {
    // The gate first, whenever there is artifact work to collect. It is where
    // the background install is waited on and the single reboot happens.
    if (_mdbArtifactPending || _mdbStageStarted) {
      return InstallerPhase.mdbArtifact;
    }
    return _phaseBeforeDbcWork;
  }

  /// Stage 0 and the UMS shortcut still need an artifact; a full image does not.
  bool get _mdbArtifactPending => _plan?.needsMdbArtifact ?? true;

  Set<DownloadItemType> get _requestedHandoffDownloadTypes {
    final plan = _plan;
    final types = <DownloadItemType>{};
    if (_mdbArtifactPending) types.add(DownloadItemType.mdbArtifact);
    if (!(plan?.needsHandoff ?? true)) return types;

    final needsDbcStage0 = plan?.needsDbcStage0 ?? true;
    final action = plan?.dbc.action;
    final needsDbcArtifact =
        action == null ||
        action == BoardAction.upgrade ||
        action == BoardAction.cleanInstall;
    if (needsDbcStage0) {
      types.add(DownloadItemType.dbcFirmware);
      if (_downloadState.itemOfType(DownloadItemType.dbcBmap) != null) {
        types.add(DownloadItemType.dbcBmap);
      }
    }
    if (needsDbcArtifact) types.add(DownloadItemType.dbcArtifact);
    if (plan?.installTiles ?? _downloadState.wantsOfflineMaps) {
      types.addAll([DownloadItemType.osmTiles, DownloadItemType.valhallaTiles]);
    }
    return types;
  }

  List<DownloadItem> get _requestedHandoffDownloads => _downloadState.items
      .where((item) => _requestedHandoffDownloadTypes.contains(item.type))
      .toList();

  List<DownloadItem> get _requestedDbcDownloads => _requestedHandoffDownloads
      .where((item) => item.type != DownloadItemType.mdbArtifact)
      .toList();

  bool get _handoffDownloadsReady =>
      _requestedHandoffDownloads.every((item) => item.isComplete);

  bool get _dbcDownloadsReady =>
      _requestedDbcDownloads.every((item) => item.isComplete);

  double? get _handoffDownloadProgress {
    final items = _requestedHandoffDownloads;
    final total = items.fold<int>(0, (sum, item) => sum + item.expectedSize);
    if (total <= 0) return null;
    final downloaded = items.fold<int>(
      0,
      (sum, item) =>
          sum +
          (item.isComplete
              ? item.expectedSize
              : item.bytesDownloaded.clamp(0, item.expectedSize)),
    );
    return (downloaded / total).clamp(0, 1);
  }

  /// Send the user to the interactive work and start the machine work behind
  /// it. Everything the artifact install needs is known by now, and nothing it
  /// does requires anyone to be watching.
  InstallerPhase _beginMdbInstall() {
    _beginBackgroundUploads();
    return InstallerPhase.bluetoothPairing;
  }

  /// Start every laptop-to-MDB transfer behind whatever screen the user is on.
  ///
  /// Everything these need is settled once the plan is confirmed and none of
  /// it requires anyone watching, so they run under the pairing and keycard
  /// screens. The artifact goes first and the dashboard files follow, one
  /// transfer at a time: they share a single SSH session. The dashboard files
  /// land in /data, which survives the reboot the artifact gate performs.
  ///
  /// Only laptop-to-MDB transfers belong here. Moving anything on to the
  /// dashboard is the trampoline's work and cannot begin until the cable has
  /// been swapped.
  void _beginBackgroundUploads() {
    final generation = ++_dbcUploadGeneration;
    if (_mdbArtifactPending) {
      unawaited(
        _stageMdbArtifact().whenComplete(() {
          if (_ownsDbcUpload(generation)) {
            _beginBackgroundDbcUpload();
          }
        }),
      );
    } else {
      _beginBackgroundDbcUpload();
    }
  }

  bool _ownsDbcUpload(int generation) =>
      mounted && generation == _dbcUploadGeneration;

  void _beginBackgroundDbcUpload() {
    _beginBackgroundDbcUploadForGeneration(_dbcUploadGeneration);
  }

  void _beginBackgroundDbcUploadForGeneration(int generation) {
    if (!_ownsDbcUpload(generation)) return;
    if (!(_plan?.needsHandoff ?? true)) return;
    if (_dbcPrepStarted) return;
    _dbcPrepStarted = true;
    _dbcStageInFlight = true;
    _dbcStageError = null;
    // The line goes away with the transfer, however it ends.
    unawaited(
      _uploadDbcFiles(background: true, generation: generation)
          .catchError((Object e, StackTrace stack) {
            debugPrint('UI: background dashboard upload failed: $e\n$stack');
            if (!_ownsDbcUpload(generation)) return;
            setState(() {
              _dbcStageError = e.toString();
              _dbcStageInFlight = false;
            });
          })
          .whenComplete(() {
            if (_ownsDbcUpload(generation)) _setBackgroundStatus(null);
          }),
    );
  }

  Future<bool> _pingMdb({Duration? timeout}) async {
    try {
      final operation = Process.run(
        'ping',
        NetworkService.pingArgs('192.168.7.1'),
      );
      final result = timeout == null
          ? await operation
          : await operation.timeout(timeout);
      return result.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  // Stop the boot-LED blinker started on MDB by /data/onboot.sh (green on
  // success / red on failure). onboot.sh runs the loop as a transient
  // systemd-run unit (librescoot-bootled-blink) in its own cgroup so it
  // survives onboot.sh exiting, which means `systemctl stop` is the only
  // thing that actually ends it. The PID-file kill below is legacy cleanup
  // for older images that drove the blink via /data/bootled-blink.pid; the
  // i2cset calls are the final LED-off once the loop is gone (do them last,
  // after the loop is stopped, or it just re-asserts the colour 400ms
  // later). The boot-LED guard re-asserts amber every 2s, so stop it too.
  // Both drive the LP5562 over the same i2c bus the keycard reader uses.
  Future<void> _stopBootLedBlink() async {
    if (_isDryRun) return;
    try {
      await _sshService.runCommand(
        r'''systemctl stop librescoot-bootled-blink.service 2>/dev/null; systemctl stop librescoot-bootled-guard.service 2>/dev/null; [ -f /data/bootled-blink.pid ] && kill "$(cat /data/bootled-blink.pid)" 2>/dev/null; rm -f /data/bootled-blink.pid; i2cset -f -y 2 0x30 0x02 0x00 2>/dev/null; i2cset -f -y 2 0x30 0x03 0x00 2>/dev/null; i2cset -f -y 2 0x30 0x04 0x00 2>/dev/null; true''',
      );
      debugPrint('SSH: stopped boot LED blink');
    } catch (_) {}
  }

  bool _cbbAutoCheckStarted = false;
  bool _cbbDetected = false;
  bool _batteryDetected = false;
  bool _cbbWaitNoticeShown = false;

  // Poll for CBB presence. Up to 3 minutes (90 × 2s); flips _cbbWaitNoticeShown
  // after 30s so the "be patient" notice appears.
  static const int _cbbPollIterations = 90;
  static const int _cbbNoticeAfterIterations = 15;

  Future<bool> _pollForCbb(AppLocalizations l10n) async {
    if (_isDryRun) {
      _setStatus(l10n.cbbDetected);
      await Future.delayed(const Duration(seconds: 1));
      return true;
    }
    // Force the nRF52 to re-emit every cached field on the next 1s tick,
    // so any stale `present=true` latched in its old_* cache (e.g. from a
    // disconnect that happened while the data stream was off) gets cleared
    // before the user reconnects the cable. Best-effort; ignore errors.
    try {
      await _sshService.redisLpush('scooter:bluetooth', 'data-stream-sync');
    } catch (e) {
      debugPrint('CBB: data-stream-sync failed (non-fatal): $e');
    }
    debugPrint('CBB: waiting for insert on cb-battery');
    for (var i = 0; i < _cbbPollIterations; i++) {
      if (!mounted || _cbbPollAbandoned) {
        debugPrint('CBB: poll dropped, the phase moved on');
        return false;
      }
      if (await _sshService.isCbbPresent()) {
        debugPrint('CBB: insert detected on cb-battery');
        return true;
      }
      if (!mounted || _cbbPollAbandoned) return false;
      if (i + 1 == _cbbNoticeAfterIterations && !_cbbWaitNoticeShown) {
        setState(() => _cbbWaitNoticeShown = true);
      }
      _setStatus(l10n.waitingForCbb(i + 1));
      await Future.delayed(const Duration(seconds: 2));
    }
    debugPrint('CBB: poll timed out (no insert seen)');
    return false;
  }

  Widget _buildMdbArtifact(AppLocalizations l10n) {
    if (!_artifactStarted && !_isProcessing) {
      _artifactStarted = true;
      Future.microtask(_runMdbArtifactInstall);
    }
    final downloading = !_handoffDownloadsReady;
    final staging =
        _mdbStageStarted && !_mdbStageDone && _mdbStageError == null;
    final error = _artifactError ?? _mdbStageError;
    if (error == null) {
      return _waitPhase(
        title: l10n.phaseMdbArtifactTitle,
        progress: downloading
            ? _handoffDownloadProgress
            : staging
            ? (_mdbStageProgress > 0 ? _mdbStageProgress : null)
            : (_progress > 0 ? _progress : null),
        warning:
            '${_plan?.mdb.action == BoardAction.upgrade ? l10n.mdbSoftwareUpdate : l10n.mdbSoftwareFresh}\n\n${l10n.dbcFlashDoNotDisconnect}',
        showBackground: downloading || !staging,
      );
    }
    // Only the failed case reaches here; the running one is an overlay.
    return PhaseLayout(
      title: l10n.phaseMdbArtifactTitle,
      actions: [
        ...[
          // Writing the whole image instead is a different install, not a
          // second go at this one, so it is kept apart from the retry.
          PhaseAction(
            label: l10n.artifactFallBackToFullImage,
            side: ActionSide.back,
            onPressed: _fallBackToFullImage,
          ),
          PhaseAction(
            label: l10n.artifactRetry,
            primary: true,
            onPressed: () {
              NetworkService.allowElevationPromptAgain();
              // A failed download is one of the errors this panel shows, and
              // the install routes rethrow it as long as it is set. The other
              // retries clear it; without this one the retry failed again
              // within a second, with the same message, every time.
              _restartFailedDownloads();
              setState(() {
                _artifactError = null;
                _artifactStarted = false;
                _mdbStageError = null;
                _mdbStageStarted = false;
                _mdbStageDone = false;
                _mdbStageProgress = 0;
              });
            },
          ),
        ],
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          ArtifactProgressPanel(
            // The run has stopped, so the last live status is not what is
            // happening any more. Leaving it there had the screen saying it
            // was reconnecting directly above saying it had given up.
            status: '',
            progress: 0,
            error: error,
          ),
          if (error == l10n.artifactRebootTimeout) ...[
            const SizedBox(height: 12),
            OptimalWrapText(
              l10n.artifactRebootTimeoutHint,
              style: TextStyle(
                fontSize: 13,
                height: 1.4,
                color: Colors.grey.shade400,
              ),
            ),
          ],
          const SizedBox(height: 20),
          // Both buttons are offered together and one of them erases the
          // board, so each says what it costs rather than leaving the user to
          // infer it from the label.
          _flashNote(Icons.refresh, l10n.artifactRetryDetail),
          const SizedBox(height: 8),
          _flashNote(
            Icons.delete_forever,
            l10n.artifactFullImageDetail,
            danger: true,
          ),
        ],
      ),
    );
  }

  /// Wait for /data to be mounted and grown. A board that has just taken a
  /// stage-0 image resizes its data partition on first boot, and until
  /// data.mount has run, `df /data` answers for the root filesystem instead,
  /// which would make the free-space preflight meaningless.
  Future<bool> _waitForDataPartition() async {
    final result = await waitForMdbDataPartition(
      runCommand: (command, timeout) =>
          _sshService.runCommand(command, timeout: timeout),
      isCancelled: () => !mounted,
    );
    return result == DataPartitionWaitResult.ready;
  }

  /// Wait for the board to come back after a reboot we issued, and
  /// re-establish SSH. Unlike _waitForMdbBoot this does not set a phase: the
  /// caller is mid-install and decides where to go next.
  Future<void> _reconnectAfterReboot(
    AppLocalizations l10n, {
    Duration settle = const Duration(seconds: 15),
  }) async {
    // Let the board actually go down first. reboot() returns as soon as the
    // command is accepted, so connecting immediately would land on the system
    // that is about to disappear. A caller that is not following a reboot of
    // its own passes zero: there is nothing to wait out.
    if (settle > Duration.zero) await Future.delayed(settle);

    // Only log a status line when it changes: this loop runs for up to five
    // minutes and _setStatus appends to the installer log every time.
    String? shown;
    void status(String message) {
      if (shown == message) return;
      shown = message;
      _setStatus(message);
    }

    status(l10n.configuringNetwork);
    final networkService = NetworkService();
    final deadline = DateTime.now().add(const Duration(minutes: 5));
    NetworkPrivilegeException? privilegeError;
    while (DateTime.now().isBefore(deadline)) {
      if (!mounted) return;

      // Reconfigure on every pass rather than once on a timer. The reboot
      // tears down the USB ethernet interface, so at any single early moment
      // the interface is either the dying pre-reboot one or not there at all,
      // and on Linux+NetworkManager the replacement comes back as a fresh
      // enxXXXX carrying neither our unmanaged flag nor 192.168.7.50. A
      // one-shot call therefore configures nothing that survives, and nothing
      // would ever configure the interface the board actually comes back on.
      // configureInterface no-ops once the board answers, so repeating it is
      // cheap.
      final iface = await networkService.findLibrescootInterface();
      if (iface != null) {
        try {
          await networkService.configureInterface(iface);
          privilegeError = null;
        } on NetworkPrivilegeException catch (e) {
          // Not fatal on the spot: the macOS auth dialog is asynchronous, so
          // a later pass often succeeds. Held on to so a loop that runs out
          // reports the real reason instead of a bare timeout.
          privilegeError = e;
          debugPrint('Network: post-reboot configure needs privileges: $e');
        }
      }

      // The connection attempt is not gated on the USB detector.
      // _setCritical paused it for the duration of the install, so _device is
      // frozen at whatever the last poll left there, and a frozen null would
      // suppress every attempt for the full five minutes on a board that came
      // back fine.
      status(iface == null ? l10n.waitingForUsbDevice : l10n.reconnectingSsh);
      try {
        final info = await _sshService.connectToMdb();
        if (!mounted) return;
        setState(() => _mdbInfo = info);
        return;
      } catch (e) {
        debugPrint('SSH: post-reboot connect not ready: $e');
      }

      await Future.delayed(const Duration(seconds: 5));
    }
    if (privilegeError != null) {
      throw _LocalizedInstallException(
        l10n.errorPrefix(privilegeError.toString()),
      );
    }
    throw _LocalizedInstallException(l10n.artifactRebootTimeout);
  }

  /// The version component of a release asset name, e.g.
  /// `librescoot-unu-mdb-1.2.1.mender` -> `1.2.1`. The image recipes build
  /// the asset name and the board's VERSION_ID from the same variable, so
  /// this is what a board has to report once the artifact is actually
  /// running. Only a fallback: the release tag says the same thing and is
  /// what the rest of the flow compares against.
  static String? _versionFromArtifactFilename(String filename) => RegExp(
    r'^librescoot-unu-(?:mdb|dbc)-(.+)\.mender$',
  ).firstMatch(filename)?.group(1);

  /// Upload the artifact while the user pairs a phone and enrols keycards.
  Future<void> _stageMdbArtifact() async {
    if (_mdbStageStarted) return;
    _mdbStageStarted = true;
    final l10n = AppLocalizations.of(context)!;

    if (_isDryRun) {
      for (var pct = 0; pct <= 100; pct += 5) {
        if (!mounted) return;
        setState(() => _mdbStageProgress = pct / 100);
        await Future.delayed(const Duration(seconds: 3));
      }
      if (mounted) setState(() => _mdbStageDone = true);
      return;
    }

    final item = _downloadState.artifactFor(Board.mdb);
    if (item == null) {
      if (mounted) {
        _sounds.play(InstallerCue.error);
        setState(() => _mdbStageError = l10n.artifactNoneDownloaded);
      }
      return;
    }

    try {
      if (item.localPath == null) {
        while (item.localPath == null) {
          await Future.delayed(const Duration(seconds: 1));
          if (!mounted) return;
          if (_downloadState.error != null) {
            throw Exception(_downloadState.error);
          }
        }
      }

      final artifacts = ArtifactService(
        _sshService,
        TrampolineService(_sshService),
      );
      if (!await _waitForDataPartition()) return;
      if (!mounted) return;

      final preflight = await artifacts.preflight(
        board: Board.mdb,
        artifactBytes: item.expectedSize,
        assetName: item.filename,
      );
      if (!preflight.ok) {
        throw _LocalizedInstallException(_preflightMessage(l10n, preflight));
      }

      // Upload only. mender runs on the far side of the cable swap, as
      // 10-mdb-artifact.sh, so the upload is the whole of this bar.
      await artifacts.stage(
        board: Board.mdb,
        localPath: item.localPath!,
        onProgress: (sent, total) {
          if (mounted && total > 0) {
            final progress = sent / total;
            setState(() => _mdbStageProgress = progress);
            _setBackgroundStatus(l10n.artifactStaging, progress: progress);
          }
        },
      );
      if (!mounted) return;
      if (mounted) {
        setState(() {
          _mdbStageDone = true;
          _mdbStageProgress = 1;
        });
      }
    } catch (e) {
      if (mounted) {
        _sounds.play(InstallerCue.error);
        setState(() => _mdbStageError = e.toString());
      }
    } finally {
      _setBackgroundStatus(null);
    }
  }

  Future<void> _runMdbArtifactInstall() async {
    final l10n = AppLocalizations.of(context)!;
    final reconnecting = !_isDryRun && !_sshService.isConnected;
    final downloading = !_isDryRun && !_handoffDownloadsReady;
    _beginWait([
      if (downloading)
        WaitStep(
          label: l10n.waitingForDownloads,
          typical: const Duration(minutes: 3),
        ),
      if (reconnecting && !downloading)
        WaitStep(
          label: l10n.reconnectingSsh,
          typical: const Duration(seconds: 20),
        ),
      WaitStep(
        label: l10n.artifactStaging,
        typical: const Duration(minutes: 2),
      ),
      if (_plan?.needsHandoff ?? true)
        WaitStep(
          label: l10n.waitingForDbcUpload,
          typical: const Duration(minutes: 3),
        ),
    ]);

    if (_isDryRun) {
      setState(() {
        _isProcessing = true;
        _artifactError = null;
      });
      for (var pct = 0; pct <= 100; pct += 5) {
        _setStatus(l10n.artifactStaging, progress: pct / 100);
        await Future.delayed(const Duration(seconds: 3));
        if (!mounted || _currentPhase != InstallerPhase.mdbArtifact) return;
      }
      // As on a real run, the dashboard files finish before the step ends.
      if (_dbcStageInFlight) {
        _setStatus(l10n.waitingForDbcUpload);
        try {
          await waitForDownloads(
            isReady: () => !_dbcStageInFlight,
            currentError: () => _dbcStageError,
            isCancelled: () =>
                !mounted || _currentPhase != InstallerPhase.mdbArtifact,
            subject: 'The dashboard upload',
          );
        } on DownloadWaitCancelled {
          return;
        } on DownloadWaitFailure catch (e) {
          setState(() {
            _artifactError = e.toString();
            _isProcessing = false;
          });
          return;
        }
      }
      _expectMinimalMdb = false;
      _setPhase(_phaseAfterMdbInstall);
      return;
    }

    final item = _downloadState.artifactFor(Board.mdb);
    if (item == null) {
      _sounds.play(InstallerCue.error);
      setState(() {
        _artifactError = l10n.artifactNoneDownloaded;
        _isProcessing = false;
      });
      return;
    }

    setState(() {
      _isProcessing = true;
      _artifactError = null;
    });
    CriticalOperationLease? criticalOperation;
    try {
      // A retry may enter after the previous attempt lost its SSH session.
      if (!_sshService.isConnected) {
        debugPrint('UI: artifact install has no SSH session, reconnecting');
        await _reconnectAfterReboot(l10n, settle: Duration.zero);
        if (!mounted) return;
      }

      var alreadyStaged = false;
      if (_mdbStageStarted) {
        criticalOperation ??= _acquireCriticalOperation();
        String? shown;
        while (!_mdbStageDone && _mdbStageError == null) {
          final message = _handoffDownloadsReady
              ? l10n.artifactStaging
              : l10n.waitingForDownloads;
          if (message != shown) {
            shown = message;
            _setStatus(message);
          }
          await Future.delayed(const Duration(milliseconds: 500));
          if (!mounted) return;
        }
        if (_mdbStageError != null) {
          throw _LocalizedInstallException(_mdbStageError!);
        }
        alreadyStaged = true;
      }
      if (item.localPath == null) {
        _setStatus(l10n.waitingForDownloads);
        while (item.localPath == null) {
          await Future.delayed(const Duration(seconds: 1));
          if (!mounted) return;
          if (_downloadState.error != null) {
            throw Exception(_downloadState.error);
          }
        }
      }

      // Keep the laptop awake and block window close during the transfer.
      criticalOperation ??= _acquireCriticalOperation();

      if (!alreadyStaged) {
        final artifacts = ArtifactService(
          _sshService,
          TrampolineService(_sshService),
        );

        if (!await _waitForDataPartition()) return;
        if (!mounted) return;

        // Discount an artifact already staged by a dropped attempt.
        final preflight = await artifacts.preflight(
          board: Board.mdb,
          artifactBytes: item.expectedSize,
          assetName: item.filename,
        );
        if (!preflight.ok) {
          throw _LocalizedInstallException(_preflightMessage(l10n, preflight));
        }

        if (reconnecting) {
          // Explicitly, so the step is active while it actually happens.
          _setStatus(l10n.reconnectingSsh);
          await _sshService.ensureConnected('artifact retry');
        }
        await artifacts.stage(
          board: Board.mdb,
          localPath: item.localPath!,
          onProgress: (sent, total) {
            final progress = total > 0 ? sent / total : 0.0;
            if (_handoffDownloadsReady) {
              _setBackgroundStatus(null);
              _setStatus(l10n.artifactStaging, progress: progress);
            } else {
              if (_statusMessage != l10n.waitingForDownloads) {
                _setStatus(l10n.waitingForDownloads);
              }
              _setBackgroundStatus(l10n.artifactStaging, progress: progress);
            }
          },
        );
        _setBackgroundStatus(null);
      }

      if ((_plan?.needsHandoff ?? true) && !_handoffDownloadsReady) {
        _setStatus(l10n.waitingForDownloads);
        await waitForDownloads(
          isReady: () => _handoffDownloadsReady,
          currentError: () => _downloadState.error,
          isCancelled: () => !mounted,
        );
      }

      if (_dbcStageInFlight) {
        _setStatus(l10n.waitingForDbcUpload);
        await waitForDownloads(
          isReady: () => !_dbcStageInFlight,
          currentError: () => _dbcStageError,
          isCancelled: () => !mounted,
          subject: 'The dashboard upload',
        );
        if (!mounted) return;
      }

      // Installation and reboot happen later in the on-device phases.
      _setPhase(_phaseAfterMdbInstall);
    } catch (e) {
      if (!mounted) return;
      debugPrint('UI: MDB artifact install failed: $e');
      _sounds.play(InstallerCue.error);
      setState(() {
        _artifactError = e.toString();
        _isProcessing = false;
      });
    } finally {
      criticalOperation?.release();
    }
  }

  String _preflightMessage(
    AppLocalizations l10n,
    ArtifactPreflight preflight,
  ) => switch (preflight.problem) {
    ArtifactPreflightProblem.noMender => l10n.artifactPreflightNoMender,
    ArtifactPreflightProblem.notEnoughSpace => l10n.artifactPreflightNoSpace(
      preflight.freeMiB,
      preflight.neededMiB,
    ),
    ArtifactPreflightProblem.otaInProgress => l10n.artifactPreflightOtaBusy(
      preflight.otaStatus ?? '',
    ),
    null => '',
  };

  /// The one action that needs a download the plan did not queue. Offered
  /// only after a failure.
  Future<void> _fallBackToFullImage() async {
    final l10n = AppLocalizations.of(context)!;

    // An upgrade is the one action that keeps /data. The full image erases
    // it, so this button silently trades away the settings, keycards,
    // offline maps the upgrade route exists to preserve.
    // Say so before doing it. A clean install was going to wipe /data
    // anyway, so it gets no dialog.
    if (_plan?.mdb.action == BoardAction.upgrade) {
      final confirmed = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => AlertDialog(
          title: Text(l10n.fallBackWipeTitle),
          content: SizedBox(
            width: 480,
            child: SingleChildScrollView(
              child: DialogProse(l10n.fallBackWipeBody, maxWidth: 480),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(l10n.cancelButton),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(l10n.fallBackWipeConfirm),
            ),
          ],
        ),
      );
      // Cancelling leaves _artifactError set, so the user lands back on the
      // error panel with Retry still on offer.
      if (confirmed != true || !mounted) return;
    }

    // The shortcut that finds the board already in mass storage never passes
    // the plan screen, so there may be no plan to amend. Seed one from what
    // we know: without it _phaseAfterMdbFlash would not see the fullImage
    // action, route back into the artifact phase, and loop through the same
    // failure forever.
    final plan =
        _plan ??
        InstallPlan.defaults(
          mdb: _mdbState,
          dbc: _dbcState,
          targetVersion: _downloadState.releaseTag,
          installTiles: _downloadState.wantsOfflineMaps,
        );
    _dbcUploadGeneration++;
    setState(() {
      _plan = plan.withMdb(plan.mdb.withAction(BoardAction.fullImage));
      _artifactError = null;
      _artifactStarted = false;
      _expectMinimalMdb = false;
      _isProcessing = true;
      // The background stage and the dashboard upload are a different run's
      // work now. The image write erases /data, so anything already uploaded
      // is gone, and a stale verdict from the stage would route straight
      // back to the panel the user just left.
      _mdbStageStarted = false;
      _mdbStageDone = false;
      _mdbStageError = null;
      _mdbStageProgress = 0;
      _dbcPrepStarted = false;
      _dbcUploadReady = false;
      _dbcStageInFlight = false;
      // An upgrade marked these skipped on the way in; we are about to walk
      // through all of them after all.
      _skippedPhases.removeAll(MajorStep.mdbFlash.phases);
    });
    _setStatus(l10n.waitingForDownloads, progress: 0);
    try {
      // Only the MDB. Promoting the DBC too would swap its 54 MiB stage-0
      // image for a 424 MiB one over the slow link and then install the
      // artifact on top regardless, which is about an extra hour of work
      // nobody asked for.
      final items = await _downloadService.buildDownloadQueue(
        channel: _downloadState.channel,
        region: _downloadState.selectedRegion,
        wantsOfflineMaps: _downloadState.wantsOfflineMaps,
        localTiles: _localTiles,
        fullImageBoards: const {Board.mdb},
      );
      if (!mounted) return;
      setState(() {
        _downloadState.requiredTypes = DownloadState.defaultRequiredTypes;
        _downloadState.items = items;
      });
      await _downloadService.downloadAll(
        _downloadState.items,
        onProgress: (item, bytes, total) => _repaintDownloadProgress(),
      );
    } catch (e) {
      if (!mounted) return;
      _sounds.play(InstallerCue.error);
      setState(() {
        _artifactError = e.toString();
        _isProcessing = false;
      });
      return;
    }
    if (!mounted) return;
    setState(() => _isProcessing = false);
    // A fallback changes an upgrade into a destructive plan. Return through
    // the plan screen so the detected, preselected configuration categories
    // can be reviewed and the normal host-backup gate runs before UMS.
    _setPhase(InstallerPhase.installPlan);
  }

  Widget _buildCbbReconnect(AppLocalizations l10n) {
    // Auto-check CBB on enter: poll for up to 3 minutes
    if (!_cbbAutoCheckStarted && !_isProcessing) {
      _cbbAutoCheckStarted = true;
      Future.microtask(() async {
        if (mounted) setState(() => _isProcessing = true);

        // Nobody gets told to reconnect the CBB while the main pack is live.
        // That is the same ordering the disconnect step warns about, run
        // backwards, and the new flow walks straight into it: the pack is
        // deactivated before the UMS reboot, and vehicle-service switches it
        // back on when the full image comes up.
        if (_manualPowerCut && !_isDryRun) {
          _setStatus(l10n.turningMainBatteryOff);
          await _deactivateMainBattery();
        }
        if (mounted) setState(() => _mainPackOffForCbb = true);

        _setStatus(l10n.checkingCbb);
        final detected = await _pollForCbb(l10n);
        // Proceeding without the CBB is a decision the user can make while
        // this is still waiting, and it moves the phase on. The verdict is
        // stale in that case and would put _cbbDetected back to false.
        if (!mounted || _cbbPollAbandoned) return;
        setState(() {
          _cbbDetected = detected;
          _isProcessing = false;
        });
        _setStatus('');
        if (detected) {
          final bat = _isDryRun
              ? true
              : _mdbStackMissing
              ? false
              : await _sshService.isBatteryPresent();
          if (bat) {
            debugPrint('Battery: insert detected on battery:0');
            await _sshService.logScooterStats('cbb-and-battery-reconnected');
          }
          // The pack goes back on before we leave: the dashboard flash wants
          // the vehicle whole, and vehicle-service is what the trampoline
          // drives the dashboard through.
          if (_manualPowerCut && !_isDryRun) {
            _setStatus(l10n.turningMainBatteryOn);
            try {
              await _sshService.reactivateMainBattery();
            } catch (e) {
              debugPrint(
                'Battery: could not reactivate the main pack (ok): $e',
              );
            }
          }
          if (mounted) {
            setState(() => _batteryDetected = bat);
            if (bat) _setPhase(_phaseAfterCbbReconnect);
          }
        }
      });
    }

    // Only the manual power cut unplugs the CBB, so only that route is told to
    // plug it back in. The battery step then carries whichever number is left.
    final showCbbStep = _manualPowerCut && _mainPackOffForCbb;

    final verifyCbb = PhaseAction(
      label: l10n.verifyCbbConnection,
      primary: true,
      onPressed: () async {
        setState(() => _isProcessing = true);
        _setStatus(l10n.checkingCbb);
        final detected = await _pollForCbb(l10n);
        if (!mounted || _cbbPollAbandoned) return;
        if (detected) {
          setState(() {
            _cbbDetected = true;
            _isProcessing = false;
          });
          _setStatus('');
        } else {
          _setStatus(l10n.cbbNotDetected, cue: InstallerCue.critical);
          setState(() {
            _isProcessing = false;
            _cbbDetected = false;
          });
        }
      },
    );

    final verifyBattery = PhaseAction(
      label: _mdbStackMissing
          ? l10n.confirmMainBatteryInstalled
          : l10n.verifyBatteryPresence,
      primary: true,
      onPressed: () async {
        if (_mdbStackMissing) {
          debugPrint('Battery: main pack physically confirmed (bootstrap)');
          _setPhase(_phaseAfterCbbReconnect);
          return;
        }
        setState(() => _isProcessing = true);
        _setStatus(l10n.checkingCbbAndBattery);
        final bat = _isDryRun ? true : await _sshService.isBatteryPresent();
        if (bat) {
          debugPrint('Battery: insert detected on battery:0 (manual verify)');
          await _sshService.logScooterStats('cbb-and-battery-reconnected');
          setState(() {
            _batteryDetected = true;
            _isProcessing = false;
          });
          await Future.delayed(const Duration(seconds: 1));
          if (mounted) _setPhase(_phaseAfterCbbReconnect);
        } else {
          _setStatus(l10n.mainBatteryNotDetected, cue: InstallerCue.critical);
          setState(() => _isProcessing = false);
        }
      },
    );

    // Going on without the CBB is still going on, so it keeps the company of
    // the check rather than sitting where an abort would.
    final proceedAnyway = PhaseAction(
      label: _cbbDetected
          ? (_mdbStackMissing
                ? l10n.proceedWithoutBatteryConfirmation
                : l10n.proceedWithoutMainBattery)
          : l10n.proceedWithoutCbb,
      danger: true,
      onPressed: _cbbDetected
          ? () async {
              if (await _confirmMainBatteryOverride(atPreflight: false) &&
                  mounted &&
                  _currentPhase == InstallerPhase.cbbReconnect) {
                _setPhase(_phaseAfterCbbReconnect);
              }
            }
          : () => setState(() => _cbbDetected = true),
    );

    Widget detected(String text) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Icon(Icons.check_circle, size: 16, color: kAccent),
        const SizedBox(width: 8),
        Text(text, style: const TextStyle(color: kAccent, fontSize: 13)),
      ],
    );

    return PhaseLayout(
      title: _manualPowerCut
          ? l10n.reconnectCbbHeading
          : l10n.checkingCbbAndBattery,
      actions: [
        if (!_isProcessing) ...[
          proceedAnyway,
          if (!_cbbDetected)
            verifyCbb
          else if (!_batteryDetected)
            verifyBattery,
        ],
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // The check below runs either way: a CBB missing for some other
          // reason still matters before the dashboard flash.
          if (showCbbStep)
            InstructionStep(
              number: 1,
              title: l10n.reconnectCbbStep,
              description: l10n.reconnectCbbStepDesc,
              imageAsset: 'assets/images/lsi-unu_scooter_cbb_connected.jpg',
            ),
          if (_cbbDetected)
            detected(l10n.cbbDetected)
          else if (_cbbWaitNoticeShown)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 4),
              child: Text(
                l10n.cbbDetectionMayTakeMinutes,
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: Colors.grey.shade400,
                  fontSize: 12,
                  fontStyle: FontStyle.italic,
                ),
              ),
            ),
          const SizedBox(height: 16),
          // Nothing in this install takes the main pack out, so there is no
          // step to give here. The pack is only reported, and only spoken
          // about when it is missing, which does block the dashboard flash.
          if (_cbbDetected && _batteryDetected)
            detected(l10n.batteryDetected)
          else if (_cbbDetected)
            Container(
              width: 400,
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: Colors.orangeAccent.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: Colors.orangeAccent.withValues(alpha: 0.3),
                ),
              ),
              child: Column(
                children: [
                  const Icon(
                    Icons.battery_alert,
                    size: 28,
                    color: Colors.orangeAccent,
                  ),
                  const SizedBox(height: 10),
                  Text(
                    _mdbStackMissing
                        ? l10n.mainBatteryUnverifiableHeading
                        : l10n.mainBatteryMissingHeading,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      color: Colors.orangeAccent,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    _mdbStackMissing
                        ? l10n.mainBatteryUnverifiableHint
                        : l10n.mainBatteryMissingHint,
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 13, color: Colors.grey.shade400),
                  ),
                ],
              ),
            ),
          if (_isProcessing) ...[
            const SizedBox(height: 20),
            const CircularProgressIndicator(),
            const SizedBox(height: 8),
            Text(
              _statusMessage,
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.grey.shade400),
            ),
          ],
        ],
      ),
    );
  }

  bool _dbcPrepBlocked = false;
  bool _trampolineStartFailed = false;
  bool _trampolineStartInFlight = false;
  bool _dashboardTransferSkipped = false;
  bool _dashboardRetryPending = false;

  Widget _buildDbcPrep(AppLocalizations l10n) {
    final busy = _isProcessing || _dbcStageInFlight;
    // needsHandoff is true for tiles alone, so this step runs for a plan that
    // leaves the dashboard untouched. What it does then is copy maps, and a
    // screen titled for a firmware flash promises something else entirely.
    final mapsOnly = !(_plan?.needsDbcWork ?? true);
    if (_dbcUploadReady &&
        !busy &&
        !_trampolineStartInFlight &&
        !_trampolineStartFailed) {
      _trampolineStartInFlight = true;
      Future.microtask(_startTrampoline);
    }
    if (!_dbcPrepStarted && !_dbcUploadReady && !busy) {
      _dbcPrepStarted = true;
      final generation = ++_dbcUploadGeneration;
      Future.microtask(() => _uploadDbcFiles(generation: generation));
    }
    return PhaseLayout(
      title: mapsOnly ? l10n.preparingMapTransfer : l10n.preparingDbcFlash,
      subtitle: mapsOnly
          ? l10n.preparingMapTransferSubtitle
          : l10n.preparingDbcFlashSubtitle,
      actions: [
        if (_dbcUploadReady && _trampolineStartFailed) ...[
          // The plan decided there was dashboard work, and nothing between
          // there and here re-examines it: the laptop occupies the MDB's only
          // OTG port, so the dashboard cannot be probed and its presence is
          // assumed the whole way. On a board that turns out not to have one,
          // starting the trampoline arms a run that fails an hour later with a
          // red LED, so leaving has to be an option here and not only after a
          // failure.
          PhaseAction(
            // Skipping a firmware write is an escape hatch and should read
            // like one. Skipping a map copy costs stale offline maps, which
            // is recoverable and repeatable, so it reads as an ordinary
            // choice.
            label: _trampolineStartFailed
                ? l10n.restoreScooterWithoutTransfer
                : (mapsOnly ? l10n.skipMapTransfer : l10n.skipToFinish),
            side: ActionSide.back,
            onPressed: busy ? null : _skipDashboardTransfer,
          ),
          PhaseAction(
            label: _trampolineStartInFlight
                ? l10n.startingTrampoline
                : (mapsOnly ? l10n.dbcReadyButtonMaps : l10n.dbcReadyButton),
            icon: _trampolineStartInFlight ? Icons.hourglass_top : Icons.bolt,
            primary: true,
            onPressed: busy ? null : _startTrampoline,
          ),
        ] else if (!busy) ...[
          if (_dbcPrepBlocked)
            PhaseAction(
              label: l10n.restoreScooterWithoutTransfer,
              onPressed: _skipDashboardTransfer,
            ),
          PhaseAction(
            label: l10n.retryDbcPrep,
            icon: Icons.refresh,
            primary: true,
            onPressed: () {
              _restartFailedDownloads();
              _dbcUploadGeneration++;
              setState(() {
                _dbcPrepStarted = false;
                _dbcStageInFlight = false;
                _dbcPrepBlocked = false;
                _dbcPrepSubsteps = const [];
              });
              Future.microtask(() {
                if (!mounted) return;
                final generation = ++_dbcUploadGeneration;
                setState(() => _dbcPrepStarted = true);
                unawaited(_uploadDbcFiles(generation: generation));
              });
            },
          ),
        ],
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            mapsOnly
                ? l10n.preparingMapTransferExplainer
                : l10n.preparingDbcFlashExplainer,
            style: TextStyle(
              fontSize: 14,
              height: 1.5,
              color: Colors.grey.shade300,
            ),
          ),
          if (_dbcUploadReady) ...[
            const SizedBox(height: 16),
            DashboardPreparationNotice(
              error: _trampolineStartFailed ? _statusMessage : null,
            ),
          ],
          const SizedBox(height: 20),
          CompletionCueSettings(
            soundEnabled: _completionSound,
            onChanged: _completionCueLocked
                ? null
                : (value) => setState(() => _completionSound = value),
          ),
          const SizedBox(height: 20),
          LinearProgressIndicator(value: _progress, minHeight: 6),
          const SizedBox(height: 16),
          if (_dbcPrepSubsteps.isNotEmpty)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              decoration: BoxDecoration(
                color: const Color(0xFF1A1A1A),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.grey.shade800),
              ),
              child: SubstepList(substeps: _dbcPrepSubsteps),
            )
          else
            Text(
              _statusMessage,
              style: TextStyle(color: Colors.grey.shade400, fontSize: 13),
              textAlign: TextAlign.center,
            ),
        ],
      ),
    );
  }

  SubstepLabels _substepLabels(AppLocalizations l10n) => SubstepLabels(
    checkExisting: l10n.substepCheckExisting,
    uploadFlasher: l10n.substepUploadFlasher,
    uploadFwTools: l10n.substepUploadFwTools,
    uploadScript: l10n.substepUploadScript,
    uploadFile: l10n.substepUploadFile,
    verifying: l10n.substepVerifying,
    imageName: l10n.substepFileImage,
    imageMapName: l10n.substepFileImageMap,
    firmwareName: l10n.substepFileFirmware,
    mapsName: l10n.substepFileMaps,
    routingName: l10n.substepFileRouting,
    alreadyThere: l10n.substepAlreadyThere,
    starting: l10n.substepUploadStarting,
    complete: l10n.substepUploadComplete,
    nothingToDo: l10n.substepUploadNothingToDo,
    remaining: l10n.substepRemaining,
  );

  Future<bool> _prepareDashboardUploadConnection(int generation) async {
    final l10n = AppLocalizations.of(context)!;
    final retry = _dashboardRetryPending;
    final reconnect = retry || !_sshService.isConnected;
    return prepareDashboardUpload(
      owns: () => _ownsDbcUpload(generation),
      connectForStatus: () async {
        if (!reconnect) return;
        _setStatus(l10n.reconnectUsbToLaptop);
        if (!await _waitForDevice(DeviceMode.ethernet)) {
          throw TimeoutException(l10n.waitingForRndis);
        }
        if (!_ownsDbcUpload(generation)) return;
        final expectedSerial = _mdbInfo?.serialNumber;
        _setStatus(l10n.connectingSsh);
        final info = await _prepareMdbStatusConnection(forceReconnect: retry);
        if (retry &&
            expectedSerial != null &&
            info?.serialNumber != expectedSerial) {
          throw StateError(l10n.dashboardRetryIdentityFailed);
        }
        if (_ownsDbcUpload(generation) && info != null) {
          setState(() => _mdbInfo = info);
        }
      },
      verifyUsbRoute: () => TrampolineService(_sshService).verifyUsbRoute(),
      installerActive: _sshService.installerExecutionActive,
      observeActive: () async {
        setState(() {
          _dbcStageInFlight = false;
          _isProcessing = false;
        });
        await _observeExistingInstall();
      },
      connectForWork: () async {
        if (!reconnect) return;
        final expectedSerial = _mdbInfo?.serialNumber;
        _sshService.disconnect();
        final info = await _connectToMdbRetryingRoute(
          l10n,
          preservePowerManager: retry,
        );
        if (expectedSerial != null && info.serialNumber != expectedSerial) {
          throw StateError(l10n.dashboardRetryIdentityFailed);
        }
      },
    );
  }

  /// [background] when this runs behind another phase's screen: its progress
  /// then belongs on the overlay's second line, not in the status the phase
  /// is reporting for itself.
  Future<void> _uploadDbcFiles({
    bool background = false,
    int? generation,
  }) async {
    final uploadGeneration = generation ?? ++_dbcUploadGeneration;
    if (!_ownsDbcUpload(uploadGeneration)) return;
    final l10n = AppLocalizations.of(context)!;
    if (!_dbcStageInFlight) setState(() => _isProcessing = true);

    if (_isDryRun) {
      setState(() {
        _dbcUploadReady = false;
        _dbcPrepBlocked = false;
      });
      final labels = _substepLabels(l10n);
      final stagesImage = _plan?.needsDbcStage0 ?? true;
      final dbcAction = _plan?.dbc.action;
      final stagesArtifact =
          dbcAction == null ||
          dbcAction == BoardAction.upgrade ||
          dbcAction == BoardAction.cleanInstall;
      final stagesTiles =
          (_plan?.installTiles ?? _downloadState.wantsOfflineMaps) &&
          (_plan?.tilesAllowedFor(_dbcState) ?? true);
      int sizeOf(String? path, int fallback) {
        final file = path == null ? null : File(path);
        return file != null && file.existsSync() ? file.lengthSync() : fallback;
      }

      const mb = 1024 * 1024;
      final files = [
        if (stagesImage)
          DryRunFile(
            labels.imageName,
            sizeOf(_downloadState.imageFor(Board.dbc)?.localPath, 600 * mb),
          ),
        if (stagesImage)
          DryRunFile(
            labels.imageMapName,
            sizeOf(
              _downloadState.itemOfType(DownloadItemType.dbcBmap)?.localPath,
              mb,
            ),
          ),
        if (stagesArtifact)
          DryRunFile(
            labels.firmwareName,
            sizeOf(_downloadState.artifactFor(Board.dbc)?.localPath, 250 * mb),
          ),
        if (stagesTiles)
          DryRunFile(
            labels.mapsName,
            sizeOf(
              _downloadState.itemOfType(DownloadItemType.osmTiles)?.localPath,
              300 * mb,
            ),
          ),
        if (stagesTiles)
          DryRunFile(
            labels.routingName,
            sizeOf(
              _downloadState
                  .itemOfType(DownloadItemType.valhallaTiles)
                  ?.localPath,
              200 * mb,
            ),
          ),
      ];
      await const DryRunUploadOperation().execute(
        coordinator: _criticalOperations,
        delay: () => simulateDryRunUpload(
          files: files,
          stagesImage: stagesImage,
          labels: labels,
          owns: () => _ownsDbcUpload(uploadGeneration),
          onSubsteps: (steps) => setState(() => _dbcPrepSubsteps = steps),
          onProgress: (status, progress) => background
              ? _setBackgroundStatus(status, progress: progress)
              : _setStatus(status, progress: progress),
        ),
        owns: () => _ownsDbcUpload(uploadGeneration),
        onOwned: () {
          _setStatus(l10n.filesStagedWaitingForHandoff, progress: 1);
          setState(() {
            _isProcessing = false;
            _dbcStageInFlight = false;
            _dbcUploadReady = true;
          });
        },
      );
      return;
    }

    CriticalOperationLease? criticalOperation;
    try {
      setState(() {
        _dbcUploadReady = false;
        _dbcPrepBlocked = false;
      });
      if (!await _prepareDashboardUploadConnection(uploadGeneration)) return;
      if (_dashboardRetryPending) {
        setState(() {
          _dashboardRetryPending = false;
          _deviceFinishArmed = false;
          _dashboardTransferSkipped = false;
          _finishCompletionConfirmed = false;
          _finishCompletionExhausted = false;
        });
      }
      criticalOperation = _acquireCriticalOperation();

      if (!_dbcDownloadsReady) {
        if (!background) _setStatus(l10n.waitingForDownloads);
        await waitForDownloads(
          isReady: () => _dbcDownloadsReady,
          currentError: () => _downloadState.error,
          isCancelled: () => !mounted || !_ownsDbcUpload(uploadGeneration),
        );
      }
      if (!_ownsDbcUpload(uploadGeneration)) return;

      final trampolineService = TrampolineService(_sshService);
      final dbcImage = _downloadState.imageFor(Board.dbc);
      final dbcArtifact = _downloadState.artifactFor(Board.dbc);
      final osmItem = _downloadState.itemOfType(DownloadItemType.osmTiles);
      final valhallaItem = _downloadState.itemOfType(
        DownloadItemType.valhallaTiles,
      );
      final tilesRequested =
          _plan?.installTiles ?? _downloadState.wantsOfflineMaps;
      final installTiles =
          tilesRequested && (_plan?.tilesAllowedFor(_dbcState) ?? true);

      final dbcBmapItem = _downloadState.itemOfType(DownloadItemType.dbcBmap);

      // No plan means the shortcut that found the board already in mass
      // storage: it never passes the plan screen and writes a stage-0 image,
      // so the DBC gets what a clean install gets, image then artifact.
      final needsDbcStage0 = _plan?.needsDbcStage0 ?? true;
      // A full sdimg already carries its firmware, so that one action wants
      // no artifact on top. Upgrade and clean install both do.
      final dbcAction = _plan?.dbc.action;
      final needsDbcArtifact =
          dbcAction == null ||
          dbcAction == BoardAction.upgrade ||
          dbcAction == BoardAction.cleanInstall;

      // uploadAll reads the mode off the stage-0 image: an image means flash,
      // no image means upgrade. Passing one for an upgrade would silently
      // turn a job that keeps /data into a full re-flash, so the path goes in
      // only when the plan asked for stage 0.
      final dbcImagePath = needsDbcStage0 ? dbcImage?.localPath : null;
      final dbcArtifactPath = needsDbcArtifact ? dbcArtifact?.localPath : null;

      // A file the plan needs and the queue never produced would otherwise
      // decide the mode by accident: a missing image reads as "upgrade", and
      // a missing artifact as "tiles only". Both would report success having
      // left the board alone.
      final missing = needsDbcStage0 && dbcImagePath == null
          ? l10n.dbcImageMissing
          : needsDbcArtifact && dbcArtifactPath == null
          ? l10n.artifactNoneDownloaded
          : null;
      if (missing != null) {
        _setStatus(missing);
        // Retry re-runs the same check against the same queue, so on its own
        // it is a loop. The main board is already done by this point, so
        // finishing without the dashboard is a real outcome rather than a
        // failure, and the finish screen offers redoing the rest.
        setState(() {
          _isProcessing = false;
          _dbcStageInFlight = false;
          _dbcPrepBlocked = true;
        });
        return;
      }

      await trampolineService.uploadAll(
        runId: _installRunId,
        releaseTag: _downloadState.releaseTag ?? '',
        dbcImageLocalPath: dbcImagePath,
        dbcBmapLocalPath: needsDbcStage0 ? dbcBmapItem?.localPath : null,
        dbcArtifactLocalPath: dbcArtifactPath,
        // What the trampoline checks the DBC against after its reboot: the
        // installer cannot see that board, so this is the only thing
        // standing between a rolled-back install and a success report.
        dbcTargetVersion: dbcArtifact == null
            ? null
            : _downloadState.releaseTag ??
                  _versionFromArtifactFilename(dbcArtifact.filename),
        osmTilesLocalPath: installTiles ? osmItem?.localPath : null,
        valhallaTilesLocalPath: installTiles ? valhallaItem?.localPath : null,
        region: installTiles ? _downloadState.selectedRegion : null,
        mdbArtifactPath: _stagedMdbArtifactPath(),
        finish: _buildDeviceFinish(),
        resolveFinish: _buildDeviceFinish,
        messages: _buildDashboardMessages(),
        onProgress: (status, progress) {
          if (!_ownsDbcUpload(uploadGeneration)) return;
          if (background) {
            _setBackgroundStatus(status, progress: progress);
          } else {
            _setStatus(status, progress: progress);
          }
        },
        onSubsteps: (steps) {
          if (_ownsDbcUpload(uploadGeneration)) {
            setState(() => _dbcPrepSubsteps = steps);
          }
        },
        labels: _substepLabels(l10n),
      );

      // Starting the trampoline is an explicit user action after staging.
      if (!_ownsDbcUpload(uploadGeneration)) return;
      _setStatus(l10n.filesStagedWaitingForHandoff, progress: 1);
      setState(() {
        _isProcessing = false;
        _dbcStageInFlight = false;
        _dbcUploadReady = true;
      });
    } on DownloadWaitCancelled {
      return;
    } catch (e) {
      if (!_ownsDbcUpload(uploadGeneration)) return;
      _setStatus(l10n.uploadError(e.toString()), cue: InstallerCue.error);
      debugPrint('DBC prep error: $e');
      setState(() {
        _isProcessing = false;
        _dbcStageInFlight = false;
      });
      // Don't reset _dbcPrepStarted: retry button handles that
    } finally {
      criticalOperation?.release();
    }
  }

  /// Confirm handler for the "Ready to flash DBC" button on the prep page:
  /// fire the trampoline (the last thing we do over SSH) and hand off to the
  /// swap-cables screen, which is the first place the user is told to touch
  /// the cable.
  Future<void> _skipDashboardTransfer() async {
    final l10n = AppLocalizations.of(context)!;
    if (!_dbcMapsOnly) {
      final confirmed = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => AlertDialog(
          title: Text(l10n.finishWithoutDbcConfirmTitle),
          content: DialogProse(
            !_deviceFinishArmed && (_plan?.needsMdbArtifact ?? false)
                ? l10n.finishWithoutDbcPendingMdbBody
                : l10n.finishWithoutDbcConfirmBody,
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(l10n.cancelButton),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(l10n.finishWithoutDbc),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }
    if (!_isDryRun) {
      final operation = _acquireCriticalOperation();
      setState(() => _isProcessing = true);
      var cancelled = false;
      try {
        cancelled = await TrampolineService(
          _sshService,
        ).cancelWaiting(runId: _installRunId);
      } catch (e) {
        debugPrint('Could not cancel dashboard handoff: $e');
      } finally {
        operation.release();
        if (mounted) setState(() => _isProcessing = false);
      }
      if (!mounted) return;
      if (!cancelled) {
        _setStatus(l10n.handoffCancelFailed);
        return;
      }
    }
    _handoffHeartbeat?.cancel();
    _deviceFinishArmed = false;
    _dbcUploadGeneration++;
    setState(() {
      _dashboardTransferSkipped = _dbcMapsOnly;
      if (!_dbcMapsOnly) {
        _dbcOutcome = _DbcOutcome.incomplete;
        _dbcOutcomeReason = l10n.dbcFinishedWithoutCompletionReason;
      }
      _trampolineStartFailed = false;
      _trampolineStartInFlight = false;
      _dbcPrepBlocked = false;
    });
    _setPhase(InstallerPhase.finish);
  }

  Future<void> _startTrampoline() async {
    final l10n = AppLocalizations.of(context)!;
    setState(() {
      _isProcessing = true;
      _trampolineStartInFlight = true;
      _trampolineStartFailed = false;
    });
    final criticalOperation = _acquireCriticalOperation();

    if (_isDryRun) {
      _setStatus(l10n.startingTrampoline);
      await Future.delayed(const Duration(seconds: 8));
      criticalOperation.release();
      _trampolineStartInFlight = false;
      _setPhase(InstallerPhase.dbcFlash);
      return;
    }

    try {
      _setStatus(l10n.startingTrampoline);
      await _installStateWriteQueue;
      final trampoline = TrampolineService(_sshService);
      await trampoline.verifyUsbRoute();
      _setStatus(l10n.lockingScooter);
      await _sshService.prepareDashboardHandoff();
      _setStatus(l10n.startingTrampoline);
      await _armInstallPhases(expectDbcPhase: _plan?.needsHandoff ?? false);
      await trampoline.start(runId: _installRunId);
      _startHandoffHeartbeat();
      _deviceFinishArmed = true;
      _dashboardTransferSkipped = false;
      criticalOperation.release();
      _trampolineStartInFlight = false;
      _setPhase(InstallerPhase.dbcFlash);
    } catch (e) {
      criticalOperation.release();
      String? diagnosticsPath;
      if (e is TrampolineStartException) {
        diagnosticsPath = await _saveTrampolineFailureDiagnostics(e);
      }
      _setStatus(
        e is TrampolineStartException
            ? (diagnosticsPath == null
                  ? l10n.trampolineStartFailedNoPath
                  : l10n.trampolineStartFailed(diagnosticsPath))
            : l10n.handoffPreparationError(e.toString()),
        cue: InstallerCue.error,
      );
      debugPrint('Trampoline start error: $e');
      // The upload is still intact; re-offer the begin button instead of
      // demoting the user to a full prep retry over a transient SSH error.
      setState(() {
        _isProcessing = false;
        _dbcUploadReady = true;
        _trampolineStartInFlight = false;
        _trampolineStartFailed = true;
      });
    } finally {
      criticalOperation.release();
    }
  }

  Future<String?> _saveTrampolineFailureDiagnostics(
    TrampolineStartException error,
  ) async {
    final logFile = LogService.filePath;
    if (logFile == null) return null;
    final target = Directory(
      path.join(path.dirname(logFile), 'diagnostics-$_installRunId'),
    );
    try {
      final saved = await saveTrampolineDiagnostics(
        runId: _installRunId,
        target: target,
        downloadFile: _sshService.downloadFileTail,
        launch: error.diagnostics,
      );
      debugPrint(
        'Trampoline: saved ${saved.length} diagnostic file(s) to '
        '${target.path}',
      );
      return target.path;
    } catch (e) {
      debugPrint('Trampoline: could not save local diagnostics: $e');
      return null;
    }
  }

  Timer? _handoffHeartbeat;
  bool _handoffHeartbeatBusy = false;

  void _startHandoffHeartbeat() {
    _handoffHeartbeat?.cancel();
    _handoffHeartbeat = Timer.periodic(const Duration(seconds: 2), (_) async {
      if (!mounted || _currentPhase != InstallerPhase.dbcFlash) {
        _handoffHeartbeat?.cancel();
        return;
      }
      if (_handoffHeartbeatBusy) return;
      _handoffHeartbeatBusy = true;
      try {
        await TrampolineService(_sshService).heartbeat(runId: _installRunId);
      } catch (e) {
        debugPrint('Handoff presence unavailable: $e');
      } finally {
        _handoffHeartbeatBusy = false;
      }
    });
  }

  bool _dbcFlashWatchStarted = false;
  bool _dbcUsbDisconnected = false;
  DateTime? _dbcDisconnectedAt;
  bool _dbcShowingStatus = false;
  List<Substep> _dbcPrepSubsteps = const [];
  List<Substep> _reconnectSubsteps = const [];
  DateTime? _reconnectRndisWaitStart;
  DateTime? _reconnectStatusWaitStart;

  /// How long the reconnect phase waits for a verdict before saying it does
  /// not have one. The slowest thing on the far side is a dashboard first
  /// boot resizing its filesystem, which is minutes, not tens of them.
  static const _reconnectStatusCeiling = Duration(minutes: 15);

  bool _reconnectShowDiagnostics = false;
  String? _reconnectDiagnostics;

  InstallTimeEstimate _autonomousHandoffEstimate() {
    final plan =
        _plan ??
        InstallPlan(
          mdb: const BoardPlan(board: Board.mdb, action: BoardAction.leave),
          dbc: const BoardPlan(
            board: Board.dbc,
            action: BoardAction.cleanInstall,
          ),
          installTiles: _downloadState.wantsOfflineMaps,
        );
    return InstallTimeEstimate.forAutonomousHandoff(
      plan: plan,
      assets: InstallEstimateAssets(
        dbcStage0ImageBytes: _downloadState.imageFor(Board.dbc)?.expectedSize,
        dbcArtifactBytes: _downloadState.artifactFor(Board.dbc)?.expectedSize,
        osmTilesBytes: _downloadState
            .itemOfType(DownloadItemType.osmTiles)
            ?.expectedSize,
        routingTilesBytes: _downloadState
            .itemOfType(DownloadItemType.valhallaTiles)
            ?.expectedSize,
      ),
    );
  }

  Widget _buildDbcFlash(AppLocalizations l10n) {
    // Start watching for USB disconnect and MDB reconnect
    if (!_dbcFlashWatchStarted) {
      _dbcFlashWatchStarted = true;
      _watchDbcFlash();
    }

    if (_dbcShowingStatus && _dbcDisconnectedAt != null) {
      return PhaseLayout(
        key: const ValueKey('dashboard-status'),
        title: l10n.dbcFlashInProgress,
        subtitle: l10n.handoffDisconnected,
        onBack: () => setState(() => _dbcShowingStatus = false),
        backLabel: l10n.handoffCableInstructions,
        child: DashboardHandoffStatus(
          estimate: _autonomousHandoffEstimate(),
          disconnectedAt: _dbcDisconnectedAt!,
          onError: () {
            logJourneyEvent('button_pressed', {
              'screen': l10n.dbcFlashInProgress,
              'label': l10n.dbcFlashErrorLabel,
              'side': ActionSide.forward.name,
            });
            _dbcFlashSimulateError = true;
            _setPhase(InstallerPhase.reconnect);
          },
          onSuccess: _isProcessing
              ? null
              : () {
                  logJourneyEvent('button_pressed', {
                    'screen': l10n.dbcFlashInProgress,
                    'label': l10n.dbcFlashSuccessLabel,
                    'side': ActionSide.forward.name,
                  });
                  _finishAfterDbcSuccess();
                },
        ),
      );
    }

    return PhaseLayout(
      key: const ValueKey('dashboard-cable-swap'),
      title: l10n.dbcFlashSwapCablesTitle,
      subtitle: _dbcUsbDisconnected
          ? l10n.handoffDisconnected
          : l10n.dbcFlashSwapCablesDeadline,
      actions: [
        if (!_dbcUsbDisconnected)
          PhaseAction(
            label: l10n.handoffCancel,
            onPressed: _isProcessing ? null : _skipDashboardTransfer,
          ),
        PhaseAction(
          label: l10n.handoffShowStatus,
          icon: Icons.arrow_forward,
          primary: true,
          onPressed: _dbcUsbDisconnected
              ? () => setState(() => _dbcShowingStatus = true)
              : null,
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PreparationStep(
            number: 1,
            title: l10n.disconnectUsbFromLaptop,
            description: l10n.disconnectUsbFromLaptopDesc,
            images: const [
              'assets/images/lsi-mdb_usb_laptop.jpg',
              'assets/images/lsi-mdb_usb_dbc.jpg',
            ],
            imageLabels: [l10n.laptopCableLabel, l10n.dashboardCableLabel],
            imageHeight: 115,
          ),
          PreparationStep(
            number: 2,
            title: l10n.reconnectDbcUsbToMdb,
            description: l10n.reconnectDbcUsbToMdbDesc,
          ),
          NoticeCard(
            severity: NoticeSeverity.info,
            title: l10n.dbcFlashInProgress,
            body: l10n.handoffLedSignals,
          ),
          const SizedBox(height: 12),
          const DashboardHandoffSignalGuide(compact: true),
        ],
      ),
    );
  }

  Future<void> _watchDbcFlash() async {
    // Detect the connected → disconnected transition, not the static null
    // state. If `_device` happens to be momentarily null when this watcher
    // starts (USB detector poll lag, brief enumeration glitch right after
    // trampoline upload), we'd otherwise skip the prep screen entirely and
    // go straight to the autonomous flash view, leaving the user without
    // the disconnect-USB-and-plug-into-DBC instructions.
    //
    // Device absence alone is not an observed connected-to-disconnected transition.
    if (_isDryRun) {
      await Future.delayed(const Duration(seconds: 10));
    } else {
      while (mounted &&
          _currentPhase == InstallerPhase.dbcFlash &&
          _device == null) {
        await Future.delayed(const Duration(milliseconds: 500));
      }
      while (mounted &&
          _currentPhase == InstallerPhase.dbcFlash &&
          _device != null) {
        await Future.delayed(const Duration(seconds: 1));
      }
    }
    if (!mounted || _currentPhase != InstallerPhase.dbcFlash) return;
    final l10n = AppLocalizations.of(context)!;
    setState(() {
      _dbcUsbDisconnected = true;
      _dbcDisconnectedAt = DateTime.now();
      if (_isDryRun) _device = null;
    });
    _handoffHeartbeat?.cancel();
    _setStatus(l10n.handoffDisconnected);

    // Poll for MDB reconnect every 10s: only while still on dbcFlash phase
    while (mounted && _currentPhase == InstallerPhase.dbcFlash) {
      await Future.delayed(const Duration(seconds: 10));
      if (_currentPhase != InstallerPhase.dbcFlash) return;
      if (_device != null && _device!.mode == DeviceMode.ethernet) {
        _setStatus(l10n.mdbReconnectedVerifying);
        await Future.delayed(const Duration(seconds: 2));
        if (mounted && _currentPhase == InstallerPhase.dbcFlash) {
          _setPhase(InstallerPhase.reconnect);
        }
        return;
      }
    }
  }

  Widget _buildReconnect(AppLocalizations l10n) {
    if (!_reconnectStarted && !_isProcessing) {
      _reconnectStarted = true;
      Future.microtask(_startDbcVerification);
    }
    return PhaseLayout(
      title: _dbcMapsOnly
          ? l10n.verifyingMapsInstallation
          : l10n.verifyingDbcInstallation,
      actions: [
        // Hidden while a run is going normally, so nobody interrupts a working
        // reconnect. Once the diagnostic panel is up the wait has already
        // failed to explain itself, and the comment further down promising the
        // user can keep waiting, retry or skip has to become true.
        if (!_isProcessing || _reconnectShowDiagnostics) ...[
          // Redoing the dashboard install means going back through the prep
          // phase, so it belongs on the leaving side; the checks and the way
          // out of this screen stay on the right.
          PhaseAction(
            label: _dbcMapsOnly ? l10n.retryMaps : l10n.retryDbcFlash,
            icon: Icons.replay,
            side: ActionSide.back,
            onPressed: () => _returnToDbcPrep(),
          ),
          // The DBC's version is a last-seen guess, so a plan that said
          // Upgrade can meet a board with no mender layout. Retrying the
          // flash renders the same upgrade-mode trampoline and fails the same
          // way; the way out is stage 0, which the queue already holds.
          // Offered only where it is a change: a plan that already says clean
          // install has nothing to switch to.
          if (_plan?.dbc.action == BoardAction.upgrade)
            PhaseAction(
              label: l10n.dbcCleanInstallButton,
              icon: Icons.restart_alt,
              side: ActionSide.back,
              onPressed: () => _cleanInstallDbcAfterFailure(l10n),
            ),
          PhaseAction(
            label: l10n.finishWithoutDbc,
            onPressed: () => _finishWithoutDbc(l10n),
          ),
          PhaseAction(
            label: l10n.retryVerification,
            icon: Icons.refresh,
            primary: true,
            onPressed: () {
              NetworkService.allowElevationPromptAgain();
              setState(() {
                _reconnectStarted = true;
                _reconnectShowDiagnostics = false;
                _reconnectDiagnostics = null;
              });
              Future.microtask(_startDbcVerification);
            },
          ),
        ],
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PreparationStep(
            number: 1,
            title: l10n.laptopPrepHeading,
            description: l10n.recoveryCableInstructions,
            images: const [
              'assets/images/lsi-mdb_usb_dbc.jpg',
              'assets/images/lsi-mdb_usb_laptop.jpg',
            ],
            imageLabels: [l10n.dashboardCableLabel, l10n.laptopCableLabel],
          ),
          if (_dbcOutcome.isIncomplete) ...[
            DbcIncompleteNotice(
              title: _dbcMapsOnly
                  ? l10n.dbcMapsIncompleteHeading
                  : l10n.dbcIncompleteHeading,
              body: l10n.dbcIncompleteBody(
                _dbcOutcomeReason ?? l10n.trampolineStatusUnknown,
              ),
              detailsLabel:
                  _dbcFailureDetails == null && _dbcOutcomeReason == null
                  ? null
                  : l10n.showDetails,
              onShowDetails:
                  _dbcFailureDetails == null && _dbcOutcomeReason == null
                  ? null
                  : () => unawaited(_showAndAcknowledgeDbcFailureDetails(l10n)),
            ),
            const SizedBox(height: 16),
          ],
          if (_reconnectSubsteps.isNotEmpty)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              decoration: BoxDecoration(
                color: const Color(0xFF1A1A1A),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.grey.shade800),
              ),
              child: SubstepList(substeps: _reconnectSubsteps),
            )
          else
            Center(
              child: Text(
                _statusMessage.isEmpty
                    ? l10n.reconnectUsbToLaptop
                    : _statusMessage,
                style: TextStyle(color: Colors.grey.shade400),
                textAlign: TextAlign.center,
              ),
            ),
          if (_reconnectShowDiagnostics) ...[
            const SizedBox(height: 16),
            _buildReconnectDiagnosticsPanel(l10n),
          ],
        ],
      ),
    );
  }

  /// Major steps the sidebar should title "Upgrade" rather than "Flash".
  /// Nothing before the plan screen is an upgrade, so an empty set until
  /// then is the right answer.
  ///
  /// The MDB's step is mdbInstall, not mdbFlash: mdbFlash prepares the board
  /// for a raw write and is the step an upgrade skips, so it keeps its own
  /// name. mdbInstall is where the upgrade happens.
  /// needsHandoff is true for tiles by themselves, so the dashboard block runs
  /// for a plan that leaves the dashboard untouched. What it does then is copy
  /// maps, and every label on it otherwise says flash.
  bool get _dbcMapsOnly =>
      !(_plan?.needsDbcWork ?? true) && (_plan?.installTiles ?? false);

  Set<MajorStep> get _upgradingSteps => {
    if (_plan?.mdb.action == BoardAction.upgrade) MajorStep.mdbInstall,
    if (_plan?.dbc.action == BoardAction.upgrade) MajorStep.dbcFlash,
  };

  Future<void> _finishWithoutDbc(AppLocalizations l10n) async {
    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.finishWithoutDbcConfirmTitle),
        content: DialogProse(
          _dbcMapsOnly
              ? l10n.mapsIncompleteBody
              : l10n.finishWithoutDbcConfirmBody,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(l10n.cancelButton),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(l10n.finishWithoutDbc),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    _reconnectAttempt.reset();
    _dbcUploadGeneration++;
    setState(() {
      _dbcOutcome = _DbcOutcome.incomplete;
      _dbcOutcomeReason ??= l10n.dbcFinishedWithoutCompletionReason;
      _dashboardTransferSkipped = false;
    });
    await _acknowledgeDbcFailureSignals();
    if (mounted) _setPhase(InstallerPhase.finish);
  }

  Future<void> _showDbcFailureDetails(AppLocalizations l10n) async {
    final details = _dbcFailureDetails ?? _dbcOutcomeReason;
    if (details == null || !mounted) return;
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.dbcFlashError),
        content: SingleChildScrollView(
          child: SelectableText(
            details,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(l10n.closeButton),
          ),
        ],
      ),
    );
  }

  Future<void> _showAndAcknowledgeDbcFailureDetails(
    AppLocalizations l10n,
  ) async {
    await _showDbcFailureDetails(l10n);
    await _acknowledgeDbcFailureSignals();
  }

  Future<void> _acknowledgeDbcFailureSignals() async {
    if (_isDryRun || !_sshService.isConnected) return;
    try {
      await _sshService.runCommand(
        '[ -x /data/installer/stop-error-signals.sh ] && /data/installer/stop-error-signals.sh; '
        '[ -x /data/stop-error-signals.sh ] && /data/stop-error-signals.sh; true',
      );
    } catch (_) {}
  }

  /// Go back to the prep phase and re-stage everything for another
  /// trampoline run, whatever the plan now says.
  void _returnToDbcPrep() {
    _reconnectAttempt.reset();
    _dbcUploadGeneration++;
    setState(() {
      _dashboardRetryPending = true;
      _finishCompletionChecking = false;
      _dbcPrepStarted = false;
      _dbcStageInFlight = false;
      _dbcStageError = null;
      _dbcPrepSubsteps = const [];
      _dbcPrepBlocked = false;
      _dbcUploadReady = false;
      _trampolineStartFailed = false;
      _trampolineStartInFlight = false;
      _reconnectStarted = false;
      _reconnectShowDiagnostics = false;
      _reconnectDiagnostics = null;
      _reconnectSubsteps = const [];
    });
    _setPhase(InstallerPhase.dbcPrep);
  }

  /// Switch the DBC to a clean install after the upgrade route failed on it,
  /// then go round again. Costs a second cable swap and the stage-0 write;
  /// the minimal image is already in the queue, so nothing is downloaded.
  Future<void> _cleanInstallDbcAfterFailure(AppLocalizations l10n) async {
    final plan = _plan;
    if (plan == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.dbcCleanInstallTitle),
        content: SizedBox(
          width: 480,
          child: SingleChildScrollView(
            child: DialogProse(l10n.dbcCleanInstallBody, maxWidth: 480),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(l10n.cancelButton),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(l10n.dbcCleanInstallConfirm),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(
      () => _plan = plan.withDbc(plan.dbc.withAction(BoardAction.cleanInstall)),
    );
    _returnToDbcPrep();
  }

  Widget _buildReconnectDiagnosticsPanel(AppLocalizations l10n) {
    final waitedSecs = _reconnectRndisWaitStart != null
        ? DateTime.now().difference(_reconnectRndisWaitStart!).inSeconds
        : (_reconnectStatusWaitStart != null
              ? DateTime.now().difference(_reconnectStatusWaitStart!).inSeconds
              : 0);
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.orange.withValues(alpha: 0.10),
        border: Border.all(color: Colors.orange.shade700),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.warning_amber,
                color: Colors.orange.shade300,
                size: 22,
              ),
              const SizedBox(width: 8),
              Text(
                l10n.reconnectTimeoutHeading,
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  color: Colors.orange.shade100,
                  fontSize: 15,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          OptimalWrapText(
            l10n.reconnectTimeoutBody(waitedSecs ~/ 60),
            style: TextStyle(color: Colors.orange.shade100, fontSize: 13),
          ),
          const SizedBox(height: 10),
          Text(
            '${l10n.usbDeviceCurrentlyDetected}: '
            '${_device?.name ?? l10n.usbDeviceNone}',
            style: TextStyle(color: Colors.grey.shade300, fontSize: 12),
          ),
          if (_reconnectDiagnostics != null) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(8),
              constraints: const BoxConstraints(maxHeight: 160),
              decoration: BoxDecoration(
                color: const Color(0xFF111111),
                borderRadius: BorderRadius.circular(4),
              ),
              child: SingleChildScrollView(
                child: SelectableText(
                  _reconnectDiagnostics!,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _finishAfterDbcSuccess() async {
    if (_isProcessing) return;
    _dbcFlashSimulateError = false;
    setState(() => _isProcessing = true);
    try {
      if (!_isDryRun) {
        final detected = await _usbDetector.detectDevice() ?? _device;
        if (detected?.mode == DeviceMode.ethernet) {
          if (mounted) setState(() => _device = detected);
          await _ensureDriverBinding();
          final iface = await NetworkService().findLibrescootInterface();
          if (iface != null) await NetworkService().configureInterface(iface);
          _finishCompletionExhausted = false;
          await _refreshFinishCompletion();
        }
      }
    } catch (e) {
      debugPrint('UI: could not verify completion before Finish: $e');
    }
    if (!mounted) return;
    setState(() {
      _completionCueObserved = true;
      if (_finishCompletionConfirmed && !_dbcOutcome.isIncomplete) {
        _dbcOutcome = _DbcOutcome.verified;
        _dbcOutcomeReason = null;
        _dbcFailureDetails = null;
      }
    });
    _setPhase(InstallerPhase.finish);
  }

  Future<void> _startDbcVerification() async {
    final l10n = AppLocalizations.of(context)!;
    // reset() bumps the generation, so starting a second run sends any run
    // already in flight home at its next guard.
    _reconnectAttempt.reset();
    final generation = _reconnectAttempt.begin();
    if (generation == null) return;
    try {
      await _verifyDbcFlash(generation);
    } catch (e, stack) {
      debugPrint('UI: DBC verification failed: $e\n$stack');
      if (!_ownsReconnect(generation)) return;
      _reconnectAttempt.fail(generation, e);
      _failReconnect(l10n.errorPrefix(e.toString()));
    }
  }

  void _failReconnect(String status) {
    if (!mounted) return;
    _setStatus(status);
    setState(() {
      _isProcessing = false;
      _dbcOutcome = _DbcOutcome.incomplete;
      _dbcOutcomeReason = status;
    });
  }

  Future<void> _verifyDbcFlash(int generation) async {
    final l10n = AppLocalizations.of(context)!;
    setState(() {
      _isProcessing = true;
      _reconnectShowDiagnostics = false;
      _reconnectDiagnostics = null;
      _reconnectSubsteps = [
        Substep(id: 'rndis', label: l10n.substepWaitRndis),
        Substep(id: 'net', label: l10n.substepConfigureNetwork),
        Substep(id: 'ssh', label: l10n.substepConnectSsh),
        Substep(id: 'completion', label: l10n.substepCheckCompletionRecord),
        Substep(id: 'status', label: l10n.substepReadStatus),
      ];
    });
    void setStep(String id, SubstepState state, {String? detail}) {
      if (!mounted) return;
      setState(() {
        final idx = _reconnectSubsteps.indexWhere((s) => s.id == id);
        if (idx < 0) return;
        _reconnectSubsteps = [
          for (var i = 0; i < _reconnectSubsteps.length; i++)
            if (i == idx)
              _reconnectSubsteps[i].copyWith(state: state, detail: detail)
            else
              _reconnectSubsteps[i],
        ];
      });
    }

    if (_isDryRun) {
      await const DryRunReconnectOperation().execute(
        delay: () async {
          for (final (id, status, seconds) in [
            ('rndis', l10n.waitingForRndisDevice, 20),
            ('net', l10n.configuringNetwork, 4),
            ('ssh', l10n.reconnectingSsh, 12),
            ('completion', l10n.substepCheckCompletionRecord, 5),
            ('status', l10n.substepReadStatus, 5),
          ]) {
            if (!_ownsReconnect(generation)) return;
            setStep(id, SubstepState.active);
            _setStatus(status);
            await Future.delayed(Duration(seconds: seconds));
            if (!_ownsReconnect(generation)) return;
            setStep(id, SubstepState.done);
          }
        },
        owns: () => _ownsReconnect(generation),
        onOwned: () {
          if (_dbcFlashSimulateError) {
            final reason = l10n.dbcFlashFailed('DBC UMS timeout');
            const details =
                '12:34:56 Trampoline started\n'
                '12:34:57 Waiting for laptop to disconnect...\n'
                '12:35:02 Laptop disconnected\n'
                '12:35:03 Powering on DBC...\n'
                '12:35:18 DBC is reachable\n'
                '12:35:19 Configuring DBC bootloader...\n'
                '12:35:25 Rebooting DBC...\n'
                '12:35:30 Switching USB to host mode...\n'
                '12:35:32 Waiting for DBC UMS device...\n'
                '12:37:32 ERROR: DBC UMS device not found within 120s';
            _setStatus(reason);
            setStep('status', SubstepState.failed, detail: reason);
            setState(() {
              _isProcessing = false;
              _dbcOutcome = _DbcOutcome.failed;
              _dbcOutcomeReason = reason;
              _dbcFailureDetails = details;
            });
            unawaited(_showDbcFailureDetails(l10n));
            return;
          }
          _setStatus(l10n.dbcFlashSuccessful);
          setState(() {
            _dbcOutcome = _DbcOutcome.verified;
            _dbcOutcomeReason = null;
            _dbcFailureDetails = null;
          });
          _setPhase(InstallerPhase.finish);
        },
      );
      return;
    }

    setStep('rndis', SubstepState.active);
    _setStatus(l10n.waitingForRndisDevice);
    _reconnectRndisWaitStart = DateTime.now();
    final rndisOk = await _waitForRndisWithTimeout(l10n, setStep, generation);
    _reconnectRndisWaitStart = null;
    if (!rndisOk) return;
    if (!_ownsReconnect(generation)) return;
    setStep('rndis', SubstepState.done);
    // RNDIS came back: pop the timeout panel even if it was showing.
    if (_reconnectShowDiagnostics) {
      setState(() {
        _reconnectShowDiagnostics = false;
        _reconnectDiagnostics = null;
      });
    }

    setStep('net', SubstepState.active);
    _setStatus(l10n.configuringNetwork);
    // Same re-enumeration risk as the post-reboot reconnect above.
    await _ensureDriverBinding();
    final iface = await NetworkService().findLibrescootInterface();
    if (!_ownsReconnect(generation)) return;
    if (iface != null) {
      try {
        await NetworkService().configureInterface(iface);
      } on NetworkPrivilegeException catch (e) {
        if (!_ownsReconnect(generation)) return;
        setStep('net', SubstepState.failed, detail: e.toString());
        _reconnectAttempt.fail(generation, e);
        _failReconnect(l10n.errorPrefix(e.toString()));
        return;
      }
    }
    setStep('net', SubstepState.done);

    setStep('ssh', SubstepState.active);
    _setStatus(l10n.connectingSsh);
    try {
      await _sshService.connectToMdbForStatus();
    } catch (e) {
      if (!_ownsReconnect(generation)) return;
      setStep('ssh', SubstepState.failed, detail: e.toString());
      _reconnectAttempt.fail(generation, e);
      _failReconnect(l10n.sshConnectionFailed(e.toString()));
      return;
    }
    if (!_ownsReconnect(generation)) return;
    setStep('ssh', SubstepState.done);

    setStep('completion', SubstepState.active);
    _setStatus(l10n.checkingCompletionRecord);
    final completed = await _deviceReportedFinished();
    if (!_ownsReconnect(generation)) return;
    setStep('completion', SubstepState.done);
    if (completed != null &&
        completed != InstallCompletionOutcome.notComplete) {
      _recordDeviceCompletion(completed, verifyDashboard: true);
      _setPhase(InstallerPhase.finish);
      return;
    }

    final waitingForDashboard = await TrampolineService(
      _sshService,
    ).resumeWaiting(runId: _installRunId);
    if (!_ownsReconnect(generation)) return;
    if (waitingForDashboard) {
      _reconnectAttempt.complete(generation);
      _startHandoffHeartbeat();
      _setPhase(InstallerPhase.dbcFlash);
      return;
    }

    setStep('status', SubstepState.active);
    // First boot can take 5–10 minutes; show diagnostics after five.
    _setStatus(l10n.readingTrampolineStatus);
    _reconnectStatusWaitStart = DateTime.now();
    TrampolineStatus status;
    final pollStart = DateTime.now();
    while (true) {
      status = await _sshService.readTrampolineStatus(
        expectedRunId: _installRunId,
      );
      // `running` is as much a reason to keep polling as an absent file: the
      // trampoline writes it before the reboot that starts the dashboard
      // work, so it means "not finished", not "finished well".
      if (status.result != TrampolineResult.unknown &&
          status.result != TrampolineResult.running) {
        break;
      }
      final elapsed = DateTime.now().difference(pollStart).inSeconds;
      debugPrint(
        'Trampoline: status still unknown after ${elapsed}s, waiting...',
      );
      _setStatus(l10n.readingTrampolineStatusElapsed(elapsed));
      setStep(
        'status',
        SubstepState.active,
        detail: l10n.readingTrampolineStatusElapsed(elapsed),
      );
      if (elapsed >= 300 && !_reconnectShowDiagnostics) {
        await _surfaceReconnectDiagnostics(l10n);
      }
      // End the poll with an explicit unknown verdict rather than wait forever.
      if (elapsed >= _reconnectStatusCeiling.inSeconds) {
        debugPrint('Trampoline: giving up on the status after ${elapsed}s');
        status = TrampolineStatus(result: TrampolineResult.unknown);
        break;
      }
      await Future.delayed(const Duration(seconds: 5));
      if (!_ownsReconnect(generation)) return;
    }
    if (!_ownsReconnect(generation)) return;
    _reconnectStatusWaitStart = null;

    if (status.result == TrampolineResult.success) {
      final hadIncompleteDbc = _dbcOutcome.isIncomplete;
      setStep('status', SubstepState.done);
      setState(() {
        _dbcOutcome = _DbcOutcome.verified;
        _dbcOutcomeReason = null;
        _dbcFailureDetails = null;
      });
      // Stop the success blink once the laptop has read the verdict. A retry
      // that recovered an earlier failure also acknowledges its red/hazards.
      await _stopBootLedBlink();
      if (hadIncompleteDbc) await _acknowledgeDbcFailureSignals();
      if (!_ownsReconnect(generation)) return;
      // Say which version actually landed when the trampoline reported one.
      // It is absent on a tiles-only job and on any status file written
      // before the field existed, so the bare verdict stays the fallback.
      final landedVersion = status.dbcVersion;
      _setStatus(
        landedVersion == null
            ? l10n.dbcFlashSuccessful
            : l10n.dbcInstallSuccessfulVersion(landedVersion),
      );
      await Future.delayed(const Duration(seconds: 2));
      if (!_ownsReconnect(generation)) return;
      _setPhase(InstallerPhase.finish);
    } else if (status.result == TrampolineResult.error) {
      final reason = l10n.dbcFlashFailed(status.message ?? '');
      setStep('status', SubstepState.failed, detail: reason);
      _setStatus(reason);
      setState(() {
        _isProcessing = false;
        _dbcOutcome = _DbcOutcome.failed;
        _dbcOutcomeReason = reason;
        _dbcFailureDetails = status.errorLog;
      });
      // Establish the persistent danger state first. The vehicle's red/hazard
      // signal is cleared only after the owner closes the retained details.
      await _captureTrampolineEvidence(status.errorLog);
      if (!_ownsReconnect(generation)) return;
      await _showAndAcknowledgeDbcFailureDetails(l10n);
    } else {
      final reason = l10n.trampolineStatusUnknown;
      setStep('status', SubstepState.failed, detail: reason);
      _setStatus(reason);
      setState(() {
        _isProcessing = false;
        _dbcOutcome = _DbcOutcome.incomplete;
        _dbcOutcomeReason = reason;
        _dbcFailureDetails = status.message;
      });
      // The unknown branch used to log nothing at all, which is the worst
      // case to be told nothing about: we have a status file we could not
      // make sense of, and the file itself is the only thing that explains why.
      await _captureTrampolineEvidence(status.message);
      if (!_ownsReconnect(generation)) return;
    }
  }

  /// Put the trampoline's own account of a failure into the installer log,
  /// and fetch the journal alongside it. The status file carries the step
  /// markers and the lsusb dump; the journal carries what systemd saw, which
  /// is the half that explains a script that died rather than failed.
  Future<bool> _captureTrampolineEvidence(String? errorLog) async {
    if (errorLog != null && errorLog.trim().isNotEmpty) {
      appendLogRaw('--- trampoline status file ---');
      appendLogRaw(errorLog.trimRight());
      appendLogRaw('--- end trampoline status file ---');
    }
    if (_isDryRun || !_sshService.isConnected) return false;
    try {
      final evidence = await _sshService.readRetainedInstallerDiagnostics();
      if (evidence.trim().isNotEmpty) {
        appendLogRaw('--- retained installation diagnostics ---');
        appendLogRaw(evidence.trimRight());
        appendLogRaw('--- end retained installation diagnostics ---');
      }
      return true;
    } catch (e) {
      debugPrint('UI: could not fetch retained installation diagnostics: $e');
      return false;
    }
  }

  /// What the nRF advertises itself as, which is what a phone's Bluetooth
  /// list shows. Nothing publishes it at runtime (the `ble` hash carries the
  /// address, the link state and the firmware status, but no name), so it is
  /// written here and checked against the hardware.
  static const _advertisedBleName = 'unu Scooter';

  Widget _buildBluetoothPairing(AppLocalizations l10n) {
    // Poll from the moment the panel opens, not from Start: the state that
    // matters most (someone already holds the link) is true before the user
    // touches anything.
    if (!_blePinPolling.isRunning) _startBlePinPolling();

    final (String state, Color colour) = switch ((
      _btPairingActive,
      _bleConnected,
      _blePairedCount > 0,
    )) {
      (_, true, true) => (l10n.blePairedHeading, Colors.green),
      (_, true, false) => (l10n.bleLinkHeldHeading, Colors.orangeAccent),
      (true, false, _) => (l10n.blePairingStateVisible, Colors.blueAccent),
      (false, false, _) => (l10n.blePairingStateIdle, Colors.grey),
    };

    Widget field(String label, String value) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: TextStyle(fontSize: 11, color: Colors.grey.shade500),
        ),
        const SizedBox(height: 4),
        SelectableText(
          value,
          style: const TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w600,
            fontFamily: 'monospace',
          ),
        ),
      ],
    );

    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          l10n.blePairingWhy,
          style: TextStyle(fontSize: 14, color: Colors.grey.shade300),
        ),
        const SizedBox(height: 20),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              flex: 3,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  InstructionStep(
                    number: 1,
                    title: l10n.blePairingStep1,
                    description: l10n.blePairingStep1Desc,
                  ),
                  InstructionStep(
                    number: 2,
                    title: l10n.blePairingStep2,
                    description: l10n.blePairingStep2DescCompare,
                  ),
                  InstructionStep(
                    number: 3,
                    title: l10n.blePairingStep3,
                    description: l10n.blePairingStep3DescOverlay,
                  ),
                ],
              ),
            ),
            const SizedBox(width: 24),
            Expanded(
              flex: 2,
              child: Container(
                padding: const EdgeInsets.all(18),
                decoration: BoxDecoration(
                  color: colour.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: colour.withValues(alpha: 0.3)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 9,
                          height: 9,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: colour,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            state,
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              color: colour,
                              fontSize: 14,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    field(l10n.blePairingDeviceName, _advertisedBleName),
                    const SizedBox(height: 14),
                    if (_bleMac != null) field(l10n.bleMacLabel, _bleMac!),
                    if (_btAdvertisingSettling) ...[
                      const SizedBox(height: 14),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const SizedBox(
                            width: 12,
                            height: 12,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              l10n.blePreparingRadio,
                              style: TextStyle(
                                fontSize: 12,
                                color: Colors.grey.shade400,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.link_off, size: 15, color: Colors.grey.shade500),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                l10n.blePairingOneAtATime,
                style: TextStyle(fontSize: 12, color: Colors.grey.shade500),
              ),
            ),
          ],
        ),
      ],
    );

    final screen = PhaseLayout(
      title: l10n.bluetoothPairingHeading,
      actions: [
        // Both choices carry on: one pairs a phone first, the other does not.
        // The window is open or it is not, so each state gets one way to end
        // it rather than a Start that turns into a Start over.
        if (!_btPairingActive) ...[
          PhaseAction(
            label: l10n.skipPairing,
            onPressed: () => _setPhase(InstallerPhase.keycardSetup),
          ),
          PhaseAction(
            label: l10n.startPairing,
            icon: Icons.bluetooth_searching,
            primary: true,
            onPressed: _startBluetoothPairing,
          ),
        ] else
          PhaseAction(
            label: l10n.pairingDone,
            icon: Icons.check,
            primary: true,
            onPressed: _stopBluetoothPairing,
          ),
      ],
      child: body,
    );

    final pin = _blePinCode;
    if (pin == null || pin.isEmpty) return screen;

    // The one moment in the flow that wants the whole screen: the phone is
    // asking, and the number has to be compared and confirmed there.
    return WaitScaffold(
      backdrop: screen,
      overlay: Container(
        constraints: const BoxConstraints(maxWidth: 460),
        padding: const EdgeInsets.fromLTRB(28, 26, 28, 22),
        decoration: BoxDecoration(
          color: kBgSidebar,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: Colors.white.withValues(alpha: 0.12)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              l10n.blePinConfirmTitle,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.bold,
                color: kAccent,
              ),
            ),
            const SizedBox(height: 20),
            SelectableText(
              pin,
              style: const TextStyle(
                fontSize: 46,
                fontWeight: FontWeight.bold,
                letterSpacing: 10,
                fontFamily: 'monospace',
              ),
            ),
            const SizedBox(height: 18),
            OptimalWrapText(
              l10n.blePinConfirmHint,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: Colors.grey.shade400),
            ),
          ],
        ),
      ),
    );
  }

  /// How long the nRF52 needs after an advertising restart before a pairing
  /// attempt takes. The command restarts the radio; an attempt made into that
  /// window fails, and the user is left retrying a pair that cannot work.
  static const _bleAdvertisingSettle = Duration(seconds: 15);

  /// Vehicle state before pairing, restored when the window closes.
  /// A bootstrap with no published state returns to `stand-by`.
  String? _stateBeforePairing;
  bool _pairingVehicleStateChanged = false;
  bool _bleWhitelistDisabled = false;

  Future<void> _startBluetoothPairing() async {
    if (!canStartBluetoothPairing(
      active: _btPairingActive,
      starting: _bluetoothPairingStarting,
    )) {
      return;
    }
    final l10n = AppLocalizations.of(context)!;
    final generation = ++_bluetoothPairingGeneration;
    setState(() {
      _btPairingActive = true;
      _bluetoothPairingStarting = true;
    });
    String? claimedVehicleState;
    var claimedVehicleStateChange = false;
    bool isCurrent() =>
        mounted &&
        !_windowClosing &&
        _currentPhase == InstallerPhase.bluetoothPairing &&
        generation == _bluetoothPairingGeneration;
    if (_isDryRun) {
      setState(() {
        _bluetoothPairingStarting = false;
        _btAdvertisingSettling = true;
        _bleConnected = false;
        _blePairedCount = 0;
        _blePinCode = null;
      });
      await Future.delayed(const Duration(seconds: 2));
      if (!isCurrent()) return;
      setState(() {
        _btAdvertisingSettling = false;
        _blePinCode = '123456';
      });
      await Future.delayed(const Duration(seconds: 8));
      if (!isCurrent()) return;
      setState(() {
        _bleConnected = true;
        _blePairedCount = 1;
        _blePinCode = null;
      });
      _sounds.play(InstallerCue.confirmed);
      return;
    }
    Future<void> stopStaleStart() async {
      if (isCurrent()) return;
      await _stopBluetoothPairing(advance: false);
      if (!_isDryRun) {
        try {
          await _sshService.redisLpush(
            'scooter:bluetooth',
            'advertising-start-with-whitelisting',
          );
          _bleWhitelistDisabled = false;
          if (claimedVehicleStateChange && claimedVehicleState != 'parked') {
            await _sshService.forceVehicleState(
              claimedVehicleState ?? 'stand-by',
            );
            _pairingVehicleStateChanged = false;
            _stateBeforePairing = null;
          }
        } catch (e) {
          debugPrint('UI: stale BLE start cleanup failed (ok): $e');
        }
      }
    }

    try {
      // The nRF grants a re-pairing request only while the vehicle reads
      // parked; in stand-by it leaves the request unanswered and the peer
      // manager refuses. The install runs with the scooter locked, so the
      // window is opened here and closed again in _stopBluetoothPairing.
      if (!_isDryRun && !_pairingVehicleStateChanged) {
        try {
          _stateBeforePairing = await _sshService.getVehicleState();
          if (!isCurrent()) {
            await stopStaleStart();
            return;
          }
          if (_stateBeforePairing != 'parked') {
            claimedVehicleState = _stateBeforePairing;
            claimedVehicleStateChange = true;
            await _sshService.forceVehicleState('parked');
            _pairingVehicleStateChanged = true;
            if (!isCurrent()) {
              await stopStaleStart();
              return;
            }
            debugPrint(
              'UI: vehicle state -> parked for the pairing window '
              '(was $_stateBeforePairing)',
            );
          }
        } catch (e) {
          if (!isCurrent()) {
            await stopStaleStart();
            return;
          }
          debugPrint('UI: could not open the pairing state gate (ok): $e');
        }
      }
      // Pairing normally needs the vehicle unlocked, and this used to unlock
      // it for exactly that reason. It cannot any more: the phase now runs
      // ahead of the trampoline, so a pairing window the user walks away from
      // would leave the vehicle unlocked for the whole autonomous run. The
      // no-whitelisting restart overrides the unlock gate instead, so a locked
      // scooter pairs and its state is never touched.
      await _sshService.redisLpush(
        'scooter:bluetooth',
        'advertising-restart-no-whitelisting',
      );
      _bleWhitelistDisabled = true;
      if (!isCurrent()) {
        await stopStaleStart();
        return;
      }
      _bluetoothPairingStarting = false;
      debugPrint('UI: BLE advertising restarted without whitelisting');
      _startBleAdvRearm();
      setState(() {
        // Edges only count from here, so a link that was already up reads as
        // held rather than as a pairing this window produced.
        _blePairedCount = 0;
        _btPairingActive = true;
        _btAdvertisingSettling = true;
        _blePinCode = null;
      });
      _startBlePinPolling();
      await Future.delayed(_bleAdvertisingSettle);
      if (isCurrent()) setState(() => _btAdvertisingSettling = false);
    } catch (e) {
      if (!isCurrent()) {
        await stopStaleStart();
        return;
      }
      debugPrint('UI: failed to restart BLE advertising: $e');
      await _stopBluetoothPairing(advance: false);
      if (mounted) _setStatus(l10n.pairingStartFailed(e.toString()));
    }
  }

  /// Keep re-issuing the no-whitelisting restart while the pairing panel is
  /// open. Harmless to repeat: the firmware ignores it outright once something
  /// is connected, which is exactly when we no longer need it.
  void _startBleAdvRearm() {
    _bleAdvRearming.start(
      interval: const Duration(seconds: 30),
      poll: (generation) async {
        if (!generation.isCurrent || !mounted || !_btPairingActive) return;
        try {
          await _sshService.redisLpush(
            'scooter:bluetooth',
            'advertising-restart-no-whitelisting',
            timeout: const Duration(seconds: 2),
          );
          if (!generation.isCurrent) return;
          debugPrint('UI: re-armed the BLE pairing window');
        } catch (e) {
          debugPrint('UI: failed to re-arm the BLE pairing window (ok): $e');
        }
      },
    );
  }

  void _startBlePinPolling() {
    _blePinPolling.start(
      interval: const Duration(seconds: 1),
      poll: (generation) async {
        if (!generation.isCurrent ||
            !mounted ||
            _currentPhase != InstallerPhase.bluetoothPairing) {
          return;
        }
        try {
          // bluetooth-service writes `status` (connected/disconnected) from
          // the nRF's own link state.
          final output = await _sshService.runCommand(
            'redis-cli --raw HMGET ble status pin-code',
            timeout: const Duration(seconds: 2),
            replayOnDisconnect: true,
          );
          if (!generation.isCurrent ||
              !mounted ||
              _currentPhase != InstallerPhase.bluetoothPairing) {
            return;
          }
          final values = output.split('\n');
          final status = values.isEmpty ? null : values[0].trim();
          final rawPin = values.length < 2 ? null : values[1].trim();
          final pin = rawPin == null || rawPin.isEmpty ? null : rawPin;
          final isConnected = status == 'connected';
          if (isConnected != _bleConnected || pin != _blePinCode) {
            setState(() {
              if (isConnected && !_bleConnected && _btPairingActive) {
                _blePairedCount++;
                _sounds.play(InstallerCue.confirmed);
              }
              _bleConnected = isConnected;
              _blePinCode = pin;
            });
          }
        } catch (_) {}
      },
    );
  }

  Future<void> _restoreBluetoothWhitelist() async {
    if (!_bleWhitelistDisabled) return;
    try {
      await _sshService.redisLpush(
        'scooter:bluetooth',
        'advertising-start-with-whitelisting',
      );
      _bleWhitelistDisabled = false;
      debugPrint('UI: BLE advertising restored to whitelisting');
    } catch (e) {
      debugPrint('UI: failed to restore BLE whitelisting: $e');
      rethrow;
    }
  }

  Future<void> _restorePairingVehicleState() async {
    if (!_pairingVehicleStateChanged || _isDryRun) return;
    final before = _stateBeforePairing ?? 'stand-by';
    if (before == 'parked') {
      _pairingVehicleStateChanged = false;
      _stateBeforePairing = null;
      return;
    }
    try {
      await _sshService.forceVehicleState(before);
      _pairingVehicleStateChanged = false;
      _stateBeforePairing = null;
      debugPrint('UI: vehicle state restored to $before after pairing');
    } catch (e) {
      debugPrint('UI: could not restore vehicle state (ok): $e');
      rethrow;
    }
  }

  Future<void> _stopBluetoothPairing({bool advance = true}) async {
    ++_bluetoothPairingGeneration;
    _bluetoothPairingStarting = false;
    final stopPinPolling = _blePinPolling.stop();
    final stopAdvRearming = _bleAdvRearming.stop();
    await runBoundedCleanupActions([
      () => stopPinPolling,
      () => stopAdvRearming,
      if (_bleWhitelistDisabled) _restoreBluetoothWhitelist,
      if (_pairingVehicleStateChanged) _restorePairingVehicleState,
    ]);
    if (!_pairingVehicleStateChanged) _stateBeforePairing = null;
    if (!mounted) return;
    setState(() {
      _btPairingActive = false;
      _btAdvertisingSettling = false;
      _blePinCode = null;
      _bleConnected = false;
    });
    if (advance) _setPhase(InstallerPhase.keycardSetup);
  }

  void _beginKeycardSetupPreparation() {
    _keycardSetupPreparation ??= _prepareKeycardSetup();
  }

  Future<void> _prepareKeycardSetup() async {
    try {
      await _onEnterKeycardSetup();
    } catch (error, stack) {
      debugPrint('UI: keycard preparation failed: $error\n$stack');
      if (!mounted) return;
      setState(() {
        _keycardCapability = KeycardCapability.unreachable;
        _keycardStage = _KeycardStage.cards;
      });
    }
  }

  Future<void> _onEnterKeycardSetup() async {
    ++_keycardLearningGeneration;
    _keycardLearningStarting = false;
    setState(() {
      _keycardLearning = false;
      _keycardMasterLearning = false;
      _keycardStage = _KeycardStage.loading;
      _keycardServiceCanMaster = null;
      _keycardMasterCount = null;
      _keycardAuthorizedCount = null;
      _keycardSessionTapCount = 0;
      _keycardToastMessage = null;
    });
    if (!_canDriveKeycard) {
      if (mounted) setState(() => _keycardStage = _KeycardStage.cards);
      return;
    }

    if (_isDryRun) {
      debugPrint('UI: simulated set-master:NONE');
      // Pretend the new service is present so the master flow is testable.
      setState(() {
        _keycardServiceCanMaster = true;
        _keycardAuthorizedCount = 0;
        _keycardMasterCount = 0;
        _keycardStage = _KeycardStage.cards;
      });
      return;
    }

    // Artifact-pending routes either lack settings-service or retain the
    // pre-flash overrides. Reapply them only after full-image/leave routes.
    if (!_mdbArtifactPending) {
      try {
        await _sshService.runCommand('lsc set scooter.usb0-policy always-on');
        debugPrint('UI: scooter.usb0-policy=always-on (keycardSetup)');
      } catch (e) {
        debugPrint(
          'UI: failed to set scooter.usb0-policy=always-on at keycardSetup (ok): $e',
        );
      }
      await _disableInstallerHazards(label: 'keycardSetup');
    } else {
      // The alarm is the one hazard that can still be armed on a board this
      // skipped, and its runtime queue is there even when the settings are
      // not.
      await _disarmAlarm(label: 'keycardSetup');
    }

    // Stop our manual green LED blinker before keycard-service starts; both
    // drive the LP5562 via i2c and would otherwise race.
    await _stopBootLedBlink();

    // Bring librescoot-keycard back up. We stopped it post-flash to prevent
    // accidental master teach-in during the install; this is the first phase
    // that actually needs it.
    //
    // is-enabled prints "masked" and exits 1, so it needs || true to be read
    // at all. The bootstrap image ships this unit masked.
    String enabledState = 'unknown';
    try {
      enabledState = (await _sshService.runCommand(
        'systemctl is-enabled librescoot-keycard 2>&1 || true',
      )).trim();
    } catch (_) {}
    if (enabledState == 'masked') {
      debugPrint('UI: unmasking librescoot-keycard for keycard setup');
      try {
        await _sshService.runCommand('systemctl unmask librescoot-keycard');
      } catch (e) {
        debugPrint('UI: unmask of librescoot-keycard failed: $e');
      }
    }

    // Keep the startup count from the instance prestarted before the unlock
    // gate. Deleting it and then `systemctl start`-ing an already-active unit
    // loses the only readiness response: start is a no-op, so the count is not
    // republished. An inactive unit is different; clear any stale response so
    // the count below can only come from the instance started here.
    String activeState = 'unknown';
    try {
      activeState = (await _sshService.runCommand(
        'systemctl is-active librescoot-keycard 2>&1 || true',
      )).trim();
    } catch (_) {}
    final alreadyActive = activeState == 'active';

    try {
      if (!alreadyActive) {
        await _sshService.runCommand(
          'redis-cli hdel system keycard-master-count >/dev/null 2>&1; true',
        );
      }
      // Queue this even for the prestarted instance. A board with no master
      // enters master learning mode on service start, and every start/retry
      // must have a stop waiting before a card can be tapped.
      await _sshService.redisLpush('scooter:keycard', 'learn:master:stop');
      if (!alreadyActive) {
        await _sshService.runCommand(
          'systemctl start librescoot-keycard 2>/dev/null; true',
        );
        debugPrint('UI: started librescoot-keycard for keycard setup phase');
      } else {
        debugPrint('UI: librescoot-keycard was ready from prestart');
      }
    } catch (e) {
      debugPrint('UI: failed to start librescoot-keycard: $e');
    }

    // Poll briefly so an inactive service is logged before capability probing.
    for (var i = 0; i < 10; i++) {
      await Future.delayed(const Duration(milliseconds: 300));
      try {
        // is-active exits 3 while the unit is inactive, so without || true
        // the answer was an exception and the state stayed "unknown".
        activeState = (await _sshService.runCommand(
          'systemctl is-active librescoot-keycard 2>&1 || true',
        )).trim();
      } catch (_) {}
      if (activeState == 'active') break;
    }
    if (activeState != 'active') {
      debugPrint(
        'UI: librescoot-keycard not active after start (state=$activeState)',
      );
    }

    // Subscribe to keycard:events early so we don't miss any tap during the
    // capability probe or initial state read. Both the regular learn flow
    // (card-learned, card-duplicate) and the master teach-in flow emit on
    // this channel; legacy services don't publish here, which is harmless.
    try {
      await _keycardSubscribeEvents();
    } catch (e) {
      debugPrint('UI: failed to subscribe to keycard events: $e');
    }

    // Disengage boot-time auto-master-learning before any tap can land, but
    // only on a board that has it armed.
    //
    // `set-master:NONE` is the only command that clears masterLearningMode
    // (learn:master:stop only leaves teach-in), and it is destructive:
    // SetMaster replaces the whole master list with the NONE sentinel and
    // persists it, and GetMasterCount does not count NONE. Sent to a board
    // that already has a master it erases a registration and then reports
    // zero, which is what an upgrade did to a user's card. A board with a
    // master never armed auto-learning in the first place, so there is
    // nothing to disengage there and nothing lost by staying quiet.
    //
    // A count nobody could read is not a zero: unreadable leaves the command
    // unsent, which risks the next tap being learned as master on a board
    // with none, against erasing one on a board that has it.
    final masterCount = await _keycardReadMasterCount();
    if (shouldDisengageMasterLearning(masterCount)) {
      try {
        await _sshService.redisLpush('scooter:keycard', 'set-master:NONE');
        debugPrint('UI: keycardSetup entered, master mode disengaged');
      } catch (e) {
        debugPrint('UI: failed to disengage master-learning on entry: $e');
      }
    } else {
      debugPrint(
        'UI: keycardSetup entered, left the master list alone '
        '(count=${masterCount ?? "unreadable"})',
      );
    }

    final capability = await _keycardCheckReader(
      await _keycardDetectCapability(),
    );
    await _keycardRefreshCounts();
    if (!mounted) return;

    setState(() {
      _keycardCapability = capability;
      final canMaster = capability == KeycardCapability.current;
      _keycardServiceCanMaster = canMaster;
      final masters = _keycardMasterCount ?? 0;
      final cards = _keycardAuthorizedCount ?? 0;
      if (canMaster && (masters > 0 || cards > 0)) {
        // Master-card setup stays an advanced action. Existing unlock cards
        // must not turn it into a step in the default installer path.
        _keycardStage = _KeycardStage.alreadyConfigured;
      } else {
        _keycardStage = _KeycardStage.cards;
      }
    });

    await _keycardAddKnownCards(capability);
  }

  /// Authorise the cards known before the reader saw any: the ones named on
  /// the command line and the ones the board had at connect. Each goes in
  /// as an `add:<uid>` command, which only the current keycard-service
  /// answers; a legacy one gets nothing and the cards are logged instead.
  Future<void> _keycardAddKnownCards(KeycardCapability capability) async {
    final uids = keycardsToAdd(
      preset: launchArgs.keycards,
      captured: _keycardCapturedUids,
      // A clean install wipes the cards deliberately and they stay gone;
      // an upgrade keeps /data and with it the cards, so this is at most a
      // no-op there. No plan yet means nothing was decided about /data.
      dataKept:
          _plan?.mdb.action == BoardAction.upgrade ||
          _plan?.mdb.action == BoardAction.leave,
    );
    if (uids.isEmpty || _isDryRun) return;
    if (capability != KeycardCapability.current) {
      debugPrint(
        'UI: ${uids.length} known keycard(s) not added, the service cannot '
        '(${capability.name})',
      );
      return;
    }
    var added = 0;
    for (final uid in uids) {
      final result = await _keycardCommand('add:$uid');
      if (result == 'ok') {
        added++;
      } else {
        debugPrint('UI: add:$uid -> ${result ?? "no answer"}');
      }
    }
    debugPrint('UI: added $added of ${uids.length} known keycard(s)');
    await _keycardRefreshCounts();
    if (!mounted) return;
    final l10n = AppLocalizations.of(context)!;
    _keycardShowToast(l10n.keycardKnownAdded(added, uids.length), kAccent);
  }

  /// One command on the keycard queue and its answer. command-result is a
  /// single field the service overwrites, so it is cleared first: two
  /// commands answered "ok" in a row would otherwise look like no answer.
  Future<String?> _keycardCommand(String command) async {
    try {
      await _sshService.runCommand(
        'redis-cli hdel keycard command-result >/dev/null; true',
      );
      await _sshService.redisLpush('scooter:keycard', command);
      final deadline = DateTime.now().add(keycardAnswerBudget);
      while (DateTime.now().isBefore(deadline)) {
        await Future.delayed(const Duration(milliseconds: 150));
        final result = await _sshService.redisHget('keycard', 'command-result');
        if (result != null) return result.trim();
      }
    } catch (e) {
      debugPrint('UI: keycard command $command failed: $e');
    }
    return null;
  }

  KeycardCapability? _keycardCapability;

  /// A reader nobody answers for cannot enrol a card, so the buttons that
  /// drive it are dead regardless of the link being up.
  bool get _canDriveKeycard =>
      (_sshService.isConnected &&
          _keycardCapability != KeycardCapability.unreachable &&
          _keycardCapability != KeycardCapability.noReader) ||
      _isDryRun;

  /// A service that answers the probe may still have no reader: it retries
  /// the chip in the background and serves commands meanwhile, so the
  /// learning screen came up over a dashboard that was not plugged in. The
  /// fault it raises on the failed connect is the only sign, and the first
  /// attempt fails within a couple of seconds of the start, so this waits
  /// that long for it. Nothing marks the opposite, so a healthy reader
  /// costs the full wait.
  Future<KeycardCapability> _keycardCheckReader(
    KeycardCapability capability,
  ) async {
    if (capability == KeycardCapability.unreachable || _isDryRun) {
      return capability;
    }
    try {
      final deadline = DateTime.now().add(keycardReaderBudget);
      while (DateTime.now().isBefore(deadline)) {
        final faults = await _sshService.runCommand(
          'redis-cli SMEMBERS keycard:fault 2>/dev/null; true',
        );
        if (keycardReaderMissing(faults)) {
          debugPrint(
            'UI: keycard-service reports no reader (fault set: '
            '${faults.trim().replaceAll('\n', ' ')})',
          );
          return KeycardCapability.noReader;
        }
        await Future.delayed(const Duration(milliseconds: 250));
      }
    } catch (e) {
      debugPrint('UI: keycard fault read failed (ok): $e');
    }
    return capability;
  }

  /// Probe the keycard-service for new-command support by sending
  /// `learn:master:stop` and inspecting `keycard.command-result`. The new
  /// service answers `ok` or `error:not in master teach-in`; the old service
  /// answers `error:unknown command`. command-result is deleted first so the
  /// wait is for an answer to appear, not for the value to differ from
  /// whatever a previous command left there.
  ///
  /// Silence is its own answer. Nobody writing command-result at all means no
  /// keycard-service is listening, which is not an old one: the reader sits on
  /// the DBC panel, so a board with no dashboard reachable cannot enrol
  /// anything. Reporting that as legacy sends the UI down a path that offers
  /// teach-in on hardware that cannot do it.
  Future<KeycardCapability> _keycardDetectCapability() async {
    try {
      // Deleted rather than snapshotted: waiting for the value to change
      // cannot see an answer that equals the previous one, and two identical
      // answers in a row is the ordinary case once the guard push before the
      // service start writes the same result this probe does.
      await _sshService.runCommand(
        'redis-cli HDEL keycard command-result >/dev/null 2>&1; true',
      );
      await _sshService.redisLpush('scooter:keycard', 'learn:master:stop');
      // An answer lands well under 500 ms on the local USB-network link when
      // the service is ready, but on a clean install it may still be starting.
      final deadline = DateTime.now().add(keycardAnswerBudget);
      while (DateTime.now().isBefore(deadline)) {
        await Future.delayed(const Duration(milliseconds: 150));
        final result = await _sshService.redisHget('keycard', 'command-result');
        if (result == null) continue;
        final lower = result.toLowerCase();
        if (lower.startsWith('error:unknown')) {
          debugPrint('UI: keycard capability probe -> legacy ($result)');
          return KeycardCapability.legacy;
        }
        debugPrint('UI: keycard capability probe -> new ($result)');
        return KeycardCapability.current;
      }
      debugPrint('UI: keycard capability probe: nobody answered');
    } catch (e) {
      debugPrint('UI: keycard capability probe failed: $e');
    }
    return KeycardCapability.unreachable;
  }

  /// How many real master cards the board has on file, or null when nobody
  /// could say. keycard-service publishes this when it starts, so a read that
  /// races its startup answers about the read rather than about the board.
  Future<int?> _keycardReadMasterCount() async {
    if (_isDryRun) return null;
    for (var attempt = 1; attempt <= 5; attempt++) {
      try {
        final raw = await _sshService.redisHget(
          'system',
          'keycard-master-count',
        );
        final parsed = int.tryParse(raw ?? '');
        if (parsed != null) return parsed;
      } catch (e) {
        debugPrint('UI: master-count read failed (attempt $attempt): $e');
      }
      if (attempt < 5) await Future.delayed(const Duration(milliseconds: 1500));
    }
    debugPrint('UI: master count never answered');
    return null;
  }

  Future<void> _keycardRefreshCounts() async {
    if (_isDryRun) return;
    try {
      final m = await _sshService.redisHget('system', 'keycard-master-count');
      final a = await _sshService.redisHget(
        'system',
        'keycard-authorized-count',
      );
      if (!mounted) return;
      setState(() {
        // Null when absent or unparseable: the panel has to tell "not read"
        // apart from "none".
        _keycardMasterCount = int.tryParse(m ?? '');
        _keycardAuthorizedCount = int.tryParse(a ?? '');
      });
    } catch (e) {
      debugPrint('UI: failed to read keycard counts: $e');
    }
  }

  void _keycardShowToast(String message, Color color, {int ms = 3000}) {
    _keycardToastTimer?.cancel();
    setState(() {
      _keycardToastMessage = message;
      _keycardToastColor = color;
    });
    _keycardToastTimer = Timer(Duration(milliseconds: ms), () {
      if (!mounted) return;
      setState(() => _keycardToastMessage = null);
    });
  }

  Future<void> _keycardTearDown() async {
    _keycardToastTimer?.cancel();
    _keycardToastTimer = null;
    final events = _keycardEvents;
    _keycardEvents = null;
    await events?.stop();
  }

  Future<void> _stopActiveKeycardModes() async {
    _keycardLearningGeneration++;
    final masterOwner = _keycardMasterOwnerGeneration;
    if (_isDryRun) {
      _keycardLearning = false;
      _keycardLearningStarting = false;
      _keycardMasterLearning = false;
      _keycardMasterOwnerGeneration = null;
      return;
    }
    Future<void> stopLearning() async {
      _keycardLearning = false;
      _keycardLearningStarting = false;
      await _sshService.redisLpush('scooter:keycard', 'learn:stop');
      debugPrint('UI: stopped keycard learning during cleanup');
    }

    final pendingMasterStart = _keycardMasterStartPending;
    await runBoundedCleanupActions([
      if (_keycardLearning) stopLearning,
      if (_keycardLearningStarting) stopLearning,
      if (_keycardMasterLearning)
        () async {
          await stopKeycardMasterAfterPendingStart(
            pendingStart: pendingMasterStart,
            sendStop: () =>
                _sshService.redisLpush('scooter:keycard', 'learn:master:stop'),
            onStartError: (error) => debugPrint(
              'UI: master teach-in start settled with an error: $error',
            ),
          );
          if (_keycardMasterOwnerGeneration == masterOwner) {
            _keycardMasterLearning = false;
            _keycardMasterOwnerGeneration = null;
          }
          debugPrint('UI: stopped master keycard learning during cleanup');
        },
    ]);
  }

  Future<void> _cleanupKeycardPhase() async {
    await _stopActiveKeycardModes();
    await _keycardTearDown();
  }

  Future<void> _startKeycardLearning() async {
    if (!canStartKeycardLearning(
      learning: _keycardLearning,
      starting: _keycardLearningStarting,
    )) {
      return;
    }
    final generation = ++_keycardLearningGeneration;
    setState(() => _keycardLearningStarting = true);
    bool isCurrent() =>
        mounted &&
        !_windowClosing &&
        _currentPhase == InstallerPhase.keycardSetup &&
        generation == _keycardLearningGeneration;
    Future<void> stopStaleStart() async {
      if (!isCurrent()) await _stopKeycardLearning(advance: false);
    }

    if (_isDryRun) {
      // Carry the previous session's count forward so "Add more" simulates
      // the additive semantics of the real service.
      _keycardAuthorizedCountBefore = _keycardAuthorizedCount ?? 0;
    } else {
      try {
        final raw = await _sshService.redisHget(
          'system',
          'keycard-authorized-count',
        );
        _keycardAuthorizedCountBefore = int.tryParse(raw ?? '') ?? 0;
      } catch (e) {
        debugPrint('UI: failed to read authorized count before learn: $e');
        _keycardAuthorizedCountBefore = 0;
      }
      if (!isCurrent()) {
        await stopStaleStart();
        return;
      }
      // Read, not fired and forgotten: a build still in boot-time master
      // learning mode refuses this, and a learning screen over a reader
      // that is not learning hands the next tap to that mode, which crowns
      // the card as master and says nothing.
      var answer = await _keycardCommand('learn:start');
      if (!isCurrent()) {
        await stopStaleStart();
        return;
      }
      var outcome = learnStartOutcome(answer);
      if (outcome == LearnStartOutcome.disengageMasterAndRetry) {
        debugPrint(
          'UI: learn:start refused by master learning mode, disengaging',
        );
        await _keycardCommand('set-master:NONE');
        if (!isCurrent()) {
          await stopStaleStart();
          return;
        }
        answer = await _keycardCommand('learn:start');
        if (!isCurrent()) {
          await stopStaleStart();
          return;
        }
        outcome = learnStartOutcome(answer);
      }
      if (outcome != LearnStartOutcome.started) {
        debugPrint(
          'UI: failed to start keycard learning: ${answer ?? "no answer"}',
        );
        if (mounted && isCurrent()) {
          _setStatus(
            AppLocalizations.of(
              context,
            )!.keycardStartLearningFailed(answer ?? 'no answer'),
          );
        }
        if (mounted && isCurrent()) {
          setState(() => _keycardLearningStarting = false);
        }
        return;
      }
    }
    if (!isCurrent()) {
      await stopStaleStart();
      return;
    }
    _keycardLearningStarting = false;
    debugPrint('UI: keycard learning started');
    // Live tap progress is driven by card-learned events on keycard:events
    // (subscribed at keycardSetup entry). The count hash on `system` is only
    // updated after learn:stop fsyncs, so polling it during the session is
    // pointless, the events are the source of truth.
    setState(() {
      _keycardLearning = true;
      _keycardStage = _KeycardStage.cards;
      _keycardSessionTapCount = 0;
      _keycardAuthorizedCount = _keycardAuthorizedCountBefore;
    });
    if (_isDryRun && launchArgs.recordingDemo) {
      await Future.delayed(const Duration(seconds: 5));
      if (isCurrent() && _keycardLearning) _keycardSimulateCardTap();
    }
  }

  Future<void> _stopKeycardLearning({bool advance = true}) async {
    ++_keycardLearningGeneration;
    _keycardLearningStarting = false;
    int sessionDelta = _keycardSessionTapCount;
    if (_isDryRun && sessionDelta == 0) sessionDelta = 1;
    if (!_isDryRun) {
      try {
        final answer = await _keycardCommand('learn:stop');
        if (answer != 'ok') {
          debugPrint('UI: learn:stop -> ${answer ?? "no answer"}');
        }
      } catch (e) {
        debugPrint('UI: failed to stop keycard learning: $e');
      }
      // Wait for the count hash to settle to the value events already told
      // us about. fsync after learn:stop can take 2+ seconds on a freshly
      // flashed eMMC, so poll for up to ~5 s. Trust the event-derived count
      // if the hash never catches up, we've seen each tap directly.
      final expected = _keycardAuthorizedCountBefore + sessionDelta;
      int polled = _keycardAuthorizedCountBefore;
      for (var i = 0; i < 25; i++) {
        try {
          final raw = await _sshService.redisHget(
            'system',
            'keycard-authorized-count',
          );
          polled = int.tryParse(raw ?? '') ?? polled;
        } catch (_) {}
        if (polled >= expected) break;
        await Future.delayed(const Duration(milliseconds: 200));
      }
      if (polled != expected) {
        debugPrint(
          'UI: count after learn:stop ($polled) != expected ($expected); '
          'reconciling stored total (sessionDelta=$sessionDelta)',
        );
      }
      _keycardAuthorizedCount = reconciledKeycardTotal(
        before: _keycardAuthorizedCountBefore,
        observed: sessionDelta,
        stored: polled,
      );
    }
    final registered = (_keycardAuthorizedCount ?? 0) > 0 || sessionDelta > 0;
    debugPrint(
      'UI: keycard learning stopped (registered=$registered, sessionDelta=$sessionDelta)',
    );
    if (!mounted) return;
    setState(() {
      _keycardLearning = false;
      _keycardSessionTapCount = sessionDelta;
      if (advance) {
        _keycardStage = registered
            ? _KeycardStage.cardsReview
            : _KeycardStage.cards;
      }
    });
  }

  void _keycardSimulateCardTap() {
    if (!_isDryRun || !_keycardLearning) return;
    setState(() {
      _keycardSessionTapCount += 1;
      _keycardAuthorizedCount = (_keycardAuthorizedCount ?? 0) + 1;
    });
  }

  /// Put the vehicle into master teach-in and show the stage that asks for a
  /// tap.
  ///
  /// Subscribing and starting are one operation, because the screen is only
  /// honest when both worked. A failed start means a tap does nothing at all;
  /// a failed subscribe is worse, because the vehicle really does enrol the
  /// card while the installer never hears the event, never advances, and ends
  /// up disagreeing with the scooter about what happened.
  Future<void> _keycardStartMasterStage({bool retry = false}) async {
    final generation = ++_keycardLearningGeneration;
    _keycardMasterLearning = true;
    _keycardMasterOwnerGeneration = generation;
    setState(() {
      _keycardStage = _KeycardStage.master;
      _keycardToastMessage = null;
      _keycardMasterStartError = null;
    });
    bool isCurrent() => ownsKeycardMasterStart(
      startGeneration: generation,
      currentGeneration: _keycardLearningGeneration,
      ownerGeneration: _keycardMasterOwnerGeneration,
      mounted: mounted,
      windowClosing: _windowClosing,
      inKeycardPhase: _currentPhase == InstallerPhase.keycardSetup,
      masterStage: _keycardStage == _KeycardStage.master,
    );

    if (_isDryRun) {
      if (launchArgs.recordingDemo) {
        await Future.delayed(const Duration(seconds: 8));
        if (isCurrent()) {
          await _keycardSimulateMasterEvent('master-learned:DEADBEEF');
        }
      }
      return;
    }

    Future<void> stopStaleStart() async {
      if (_keycardMasterOwnerGeneration != generation) return;
      try {
        await _sshService.redisLpush('scooter:keycard', 'learn:master:stop');
      } catch (e) {
        debugPrint('UI: could not stop stale master teach-in: $e');
      } finally {
        if (_keycardMasterOwnerGeneration == generation) {
          _keycardMasterLearning = false;
          _keycardMasterOwnerGeneration = null;
        }
      }
    }

    try {
      await _keycardSubscribeEvents();
      if (!isCurrent()) {
        await stopStaleStart();
        return;
      }
      if (retry) {
        // A push that threw may still have reached the service, so the board
        // can already be in master mode. Put it back to a known state before
        // asking again rather than starting on top of a start.
        await _sshService.redisLpush('scooter:keycard', 'learn:master:stop');
        if (!isCurrent()) {
          await stopStaleStart();
          return;
        }
      }
      // Set before the push, not after. If this throws we do not know whether
      final pendingStart = _sshService.redisLpush(
        'scooter:keycard',
        'learn:master:start',
      );
      _keycardMasterStartPending = pendingStart;
      try {
        await pendingStart;
      } finally {
        if (identical(_keycardMasterStartPending, pendingStart)) {
          _keycardMasterStartPending = null;
        }
      }
      if (!isCurrent()) {
        await stopStaleStart();
        return;
      }
    } catch (e) {
      debugPrint('UI: master teach-in did not start: $e');
      await stopStaleStart();
      if (!mounted || generation != _keycardLearningGeneration) return;
      _sounds.play(InstallerCue.error);
      setState(() => _keycardMasterStartError = e.toString());
    }
  }

  Future<void> _keycardSubscribeEvents() async {
    final events = _keycardEvents ??= RecoveringSubscription(
      connect: () => _sshService.subscribeRedisChannel('keycard:events'),
      onEvent: _handleKeycardEvent,
      onConnected: _keycardRefreshCounts,
      onError: (error) => debugPrint('UI: keycard event stream error: $error'),
    );
    await events.start();
  }

  void _handleKeycardEvent(String payload) {
    debugPrint('UI: keycard event: $payload');
    if (!mounted ||
        _windowClosing ||
        _currentPhase != InstallerPhase.keycardSetup) {
      return;
    }
    final l10n = AppLocalizations.of(context)!;
    final errorCue = keycardLearningErrorCue(
      payload,
      learningCards: _keycardLearning,
      learningMaster:
          _keycardMasterLearning &&
          ownsKeycardMasterEvent(
            eventGeneration: _keycardLearningGeneration,
            currentGeneration: _keycardLearningGeneration,
            ownerGeneration: _keycardMasterOwnerGeneration,
            mounted: mounted,
            windowClosing: _windowClosing,
            inKeycardPhase: _currentPhase == InstallerPhase.keycardSetup,
            masterStage: _keycardStage == _KeycardStage.master,
          ),
    );
    if (errorCue != null) _sounds.play(errorCue);
    if (payload.startsWith('card-learned:')) {
      // Per-tap event during regular learn mode. The count hash isn't
      // updated until learn:stop fsyncs, so events are the only live signal.
      if (_keycardLearning) {
        setState(() {
          _keycardSessionTapCount += 1;
          _keycardAuthorizedCount = (_keycardAuthorizedCount ?? 0) + 1;
        });
        _sounds.play(InstallerCue.confirmed);
      }
    } else if (payload.startsWith('card-duplicate:')) {
      if (_keycardLearning) {
        _keycardShowToast(l10n.keycardCardDuplicateToast, Colors.orangeAccent);
      }
    } else if (payload.startsWith('master-learned:')) {
      final generation = _keycardLearningGeneration;
      if (!_keycardMasterLearning ||
          !ownsKeycardMasterEvent(
            eventGeneration: generation,
            currentGeneration: _keycardLearningGeneration,
            ownerGeneration: _keycardMasterOwnerGeneration,
            mounted: mounted,
            windowClosing: _windowClosing,
            inKeycardPhase: _currentPhase == InstallerPhase.keycardSetup,
            masterStage: _keycardStage == _KeycardStage.master,
          )) {
        return;
      }
      _keycardMasterLearning = false;
      _sounds.play(InstallerCue.confirmed);
      _keycardShowToast(l10n.keycardMasterStageLearnedToast, Colors.green);
      _keycardRefreshCounts();
      _keycardAdvanceTimer?.cancel();
      _keycardAdvanceTimer = Timer(
        const Duration(milliseconds: 1200),
        () async {
          if (!ownsKeycardMasterEvent(
            eventGeneration: generation,
            currentGeneration: _keycardLearningGeneration,
            ownerGeneration: _keycardMasterOwnerGeneration,
            mounted: mounted,
            windowClosing: _windowClosing,
            inKeycardPhase: _currentPhase == InstallerPhase.keycardSetup,
            masterStage: _keycardStage == _KeycardStage.master,
          )) {
            return;
          }
          await _keycardTearDown();
          if (!ownsKeycardMasterEvent(
            eventGeneration: generation,
            currentGeneration: _keycardLearningGeneration,
            ownerGeneration: _keycardMasterOwnerGeneration,
            mounted: mounted,
            windowClosing: _windowClosing,
            inKeycardPhase: _currentPhase == InstallerPhase.keycardSetup,
            masterStage: _keycardStage == _KeycardStage.master,
          )) {
            return;
          }
          _setPhase(_phaseAfterKeycardSetup);
        },
      );
    } else if (payload.startsWith('rejected:already-authorized:')) {
      _keycardShowToast(l10n.keycardMasterStageRejectedToast, Colors.redAccent);
    } else if (payload.startsWith('error:save-failed:')) {
      _keycardShowToast(
        l10n.keycardMasterStageSaveFailedToast,
        Colors.redAccent,
      );
    } else if (payload == 'reset') {
      // Service told everyone state was wiped; refresh counts.
      _keycardRefreshCounts();
    }
  }

  Future<void> _keycardSimulateMasterEvent(String payload) async {
    if (!_isDryRun) return;
    if (payload.startsWith('master-learned:')) {
      setState(() {
        _keycardMasterCount = (_keycardMasterCount ?? 0) + 1;
      });
    }
    _handleKeycardEvent(payload);
  }

  Future<void> _keycardStopMasterStage({required bool advance}) async {
    if (_keycardMasterStopInProgress) return;
    final pendingStart = _keycardMasterStartPending;
    final owner = _keycardMasterOwnerGeneration;
    ++_keycardLearningGeneration;
    setState(() => _keycardMasterStopInProgress = true);
    var stopped = _isDryRun;
    try {
      if (!_isDryRun) {
        try {
          await stopKeycardMasterAfterPendingStart(
            pendingStart: pendingStart,
            sendStop: () =>
                _sshService.redisLpush('scooter:keycard', 'learn:master:stop'),
            onStartError: (error) => debugPrint(
              'UI: master teach-in start settled with an error: $error',
            ),
          );
          stopped = true;
        } catch (error) {
          debugPrint('UI: failed to stop master teach-in: $error');
        }
      }
      if (!stopped) return;
      if (_keycardMasterOwnerGeneration == owner) {
        _keycardMasterLearning = false;
        _keycardMasterOwnerGeneration = null;
      }
      await _keycardTearDown();
      if (!mounted) return;
      if (advance) {
        _setPhase(_phaseAfterKeycardSetup);
      } else {
        setState(() {
          _keycardStage = _KeycardStage.cardsReview;
        });
      }
    } finally {
      if (mounted) {
        setState(() => _keycardMasterStopInProgress = false);
      }
    }
  }

  Future<void> _keycardStartOver() async {
    if (_keycardMasterStopInProgress) return;
    final l10n = AppLocalizations.of(context)!;
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.keycardStartOverConfirmTitle),
        content: DialogProse(l10n.keycardStartOverConfirmBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(l10n.keycardStartOverConfirmNo),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(l10n.keycardStartOverConfirmYes),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted || _keycardMasterStopInProgress) return;
    setState(() => _keycardMasterStopInProgress = true);
    final pendingStart = _keycardMasterStartPending;
    try {
      ++_keycardLearningGeneration;
      _keycardLearningStarting = false;
      _keycardMasterLearning = false;
      _keycardMasterOwnerGeneration = null;
      _keycardAdvanceTimer?.cancel();
      _keycardAdvanceTimer = null;
      if (_keycardLearning) {
        // Don't bother advancing, we're going to wipe anyway.
        _keycardLearning = false;
      }
      if (!_isDryRun) {
        try {
          await stopKeycardMasterAfterPendingStart(
            pendingStart: pendingStart,
            sendStop: () =>
                _sshService.redisLpush('scooter:keycard', 'learn:master:stop'),
            onStartError: (error) => debugPrint(
              'UI: master teach-in start settled with an error: $error',
            ),
          );
        } catch (error) {
          debugPrint('UI: failed to stop master teach-in: $error');
        }
        try {
          await _sshService.redisLpush('scooter:keycard', 'reset');
        } catch (error) {
          debugPrint('UI: failed to send reset: $error');
        }
        // Brief wait for keycard-service to flush counts.
        await Future.delayed(const Duration(milliseconds: 300));
        await _keycardRefreshCounts();
      }
      if (!mounted) return;
      setState(() {
        _keycardSessionTapCount = 0;
        if (_isDryRun) {
          _keycardMasterCount = null;
          _keycardAuthorizedCount = null;
        }
        _keycardStage = _KeycardStage.cards;
      });
    } finally {
      if (mounted) {
        setState(() => _keycardMasterStopInProgress = false);
      }
    }
  }

  Future<void> _skipKeycardSetupEntirely() async {
    if (_keycardLearning && _canDriveKeycard) {
      await _stopKeycardLearning(advance: false);
    }
    await _keycardTearDown();
    if (mounted) _setPhase(_phaseAfterKeycardSetup);
  }

  Widget _buildKeycardSetup(AppLocalizations l10n) {
    return PhaseLayout(
      title: _keycardStageHeading(l10n),
      actions: switch (_keycardStage) {
        _KeycardStage.cards => _keycardCardsActions(l10n),
        _KeycardStage.cardsReview => _keycardCardsReviewActions(l10n),
        _KeycardStage.alreadyConfigured => _keycardAlreadyConfiguredActions(
          l10n,
        ),
        _ => const [],
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_keycardStage != _KeycardStage.master) ...[
            Text(
              l10n.keycardWhy,
              style: TextStyle(fontSize: 14, color: Colors.grey.shade300),
            ),
            if (!_mdbState.isLibrescoot &&
                !_mdbState.isMinimalImage &&
                _mdbState.provenance == StateProvenance.live) ...[
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.04),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(Icons.info_outline, size: 18, color: kTextMuted),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        l10n.originalKeycardsNotice,
                        style: const TextStyle(fontSize: 13, color: kTextMuted),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 20),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  flex: 3,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      InstructionStep(
                        number: 1,
                        title: l10n.keycardStep1,
                        description: l10n.keycardStep1Desc,
                      ),
                      InstructionStep(
                        number: 2,
                        title: l10n.keycardStep2,
                        description: l10n.keycardStep2Desc,
                      ),
                      InstructionStep(
                        number: 3,
                        title: l10n.keycardStep3,
                        description: l10n.keycardStep3Desc,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 24),
                Expanded(flex: 2, child: _keycardStatusPanel(l10n)),
              ],
            ),
            const SizedBox(height: 12),
          ],
          switch (_keycardStage) {
            _KeycardStage.loading || _KeycardStage.done => Row(
              children: [
                const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 12),
                Text(
                  l10n.keycardPreparingReader,
                  style: TextStyle(color: Colors.grey.shade400),
                ),
              ],
            ),
            _KeycardStage.alreadyConfigured => _buildKeycardAlreadyConfigured(
              l10n,
            ),
            _KeycardStage.cards => _buildKeycardCardsStage(l10n),
            _KeycardStage.cardsReview => _buildKeycardCardsReview(l10n),
            _KeycardStage.master => _buildKeycardMasterStage(l10n),
          },
        ],
      ),
    );
  }

  String _keycardStageHeading(AppLocalizations l10n) {
    switch (_keycardStage) {
      case _KeycardStage.alreadyConfigured:
        return l10n.keycardEntryAlreadyConfiguredHeading;
      case _KeycardStage.master:
        return l10n.keycardMasterStageHeading;
      default:
        return l10n.keycardLearningHeading;
    }
  }

  List<PhaseAction> _keycardAlreadyConfiguredActions(AppLocalizations l10n) => [
    PhaseAction(
      label: l10n.keycardStartOverButton,
      icon: Icons.refresh,
      onPressed: _keycardMasterStopInProgress ? null : _keycardStartOver,
    ),
    if ((_keycardServiceCanMaster ?? false) &&
        (_keycardMasterCount ?? 0) == 0 &&
        (_keycardAuthorizedCount ?? 0) > 0)
      PhaseAction(
        label: l10n.keycardCardsStageAddMasterButton,
        icon: Icons.shield_outlined,
        onPressed: _keycardStartMasterStage,
      ),
    PhaseAction(
      label: l10n.keycardAddMore,
      icon: Icons.nfc,
      onPressed: _canDriveKeycard && !_keycardLearningStarting
          ? _startKeycardLearning
          : null,
    ),
    PhaseAction(
      label: l10n.keycardEntryContinueButton,
      icon: Icons.arrow_forward,
      primary: true,
      onPressed: () => _setPhase(_phaseAfterKeycardSetup),
    ),
  ];

  Widget _buildKeycardAlreadyConfigured(AppLocalizations l10n) =>
      OptimalWrapText(
        l10n.keycardEntryAlreadyConfiguredBody(
          _keycardMasterCount ?? 0,
          _keycardAuthorizedCount ?? 0,
        ),
        style: TextStyle(fontSize: 14, color: Colors.grey.shade300),
      );

  Widget _buildKeycardCardsStage(AppLocalizations l10n) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Nothing to show before the first card: the action bar already
        // carries Start, and having it here too made one screen ask twice.
        if (_keycardLearning || (_keycardAuthorizedCount ?? 0) > 0) ...[
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: kAccent.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: kAccent.withValues(alpha: 0.3)),
            ),
            child: Column(
              children: [
                const Icon(Icons.contactless, size: 28, color: kAccent),
                const SizedBox(height: 8),
                Text(
                  _keycardLearning
                      ? l10n.keycardLearningActive
                      : l10n.keycardCardsTaught(_keycardAuthorizedCount ?? 0),
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    color: kAccent,
                  ),
                ),
                const SizedBox(height: 4),
                OptimalWrapText(
                  l10n.keycardLearningActiveHint,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12, color: Colors.grey.shade400),
                ),
                const SizedBox(height: 8),
                Text(
                  _keycardLearning
                      ? l10n.keycardLearningTapped(_keycardSessionTapCount)
                      : l10n.keycardCardsTaught(_keycardAuthorizedCount ?? 0),
                  style: TextStyle(
                    fontSize: 13,
                    color: _keycardSessionTapCount > 0
                        ? Colors.green
                        : Colors.grey.shade400,
                    fontWeight: _keycardSessionTapCount > 0
                        ? FontWeight.bold
                        : FontWeight.normal,
                  ),
                ),
              ],
            ),
          ),
          if (_isDryRun && !launchArgs.recordingDemo) ...[
            const SizedBox(height: 8),
            Center(
              child: TextButton.icon(
                onPressed: _keycardSimulateCardTap,
                icon: const Icon(Icons.touch_app, size: 16),
                label: Text(l10n.keycardSimulateTapButton),
              ),
            ),
          ],
        ],
      ],
    );
  }

  /// Shows reader state and the card count that enables Finish.
  Widget _keycardStatusPanel(AppLocalizations l10n) {
    final scanning = _keycardLearning;
    final preparing =
        _keycardStage == _KeycardStage.loading ||
        _keycardStage == _KeycardStage.done;
    final unreachable = _keycardCapability == KeycardCapability.unreachable;
    final noReader = _keycardCapability == KeycardCapability.noReader;
    final (state, colour) = switch ((
      preparing,
      unreachable,
      noReader,
      scanning,
    )) {
      (true, _, _, _) => (l10n.keycardReaderPreparing, Colors.grey.shade400),
      // Nobody answered the capability probe, so there is no reader to hold a
      // card to. Saying "Ready" here would be the panel's only lie.
      (_, true, _, _) => (l10n.keycardReaderUnreachable, Colors.orange),
      // The service answered and said so itself.
      (_, _, true, _) => (l10n.keycardReaderMissing, Colors.orange),
      (_, _, _, true) => (l10n.keycardReaderScanning, Colors.amber),
      _ => (l10n.keycardReaderReady, kAccent),
    };
    // Taps arrive as events before the count hash settles, so the running
    // total leads with what this session has seen and falls back to the hash
    // where that is higher, which is the case on a board that already had
    // cards before the installer touched it.
    final session = _keycardAuthorizedCountBefore + _keycardSessionTapCount;
    final stored = _keycardAuthorizedCount;
    // Null while the stored count has not come back and nothing has been
    // tapped: the panel said "0 cards" and offered "register at least one"
    // before it had asked, which reads as an answer rather than a question.
    final int? cards = stored == null
        ? (_keycardSessionTapCount > 0 ? session : null)
        : (session > stored ? session : stored);
    final masters = _keycardMasterCount;

    Widget line(String text) => Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Text(text, style: const TextStyle(fontSize: 13)),
    );

    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: colour.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: colour.withValues(alpha: 0.3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Container(
                width: 9,
                height: 9,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: colour,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  state,
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    color: colour,
                    fontSize: 14,
                  ),
                ),
              ),
            ],
          ),
          line(
            cards == null
                ? l10n.keycardCardsChecking
                : l10n.keycardCardsTaught(cards),
          ),
          // Only when one exists: a scooter with no master card is the
          // ordinary case and a zero here would read as something missing.
          if ((masters ?? 0) > 0) line(l10n.keycardMastersRegistered(masters!)),
          if (noReader) ...[
            const SizedBox(height: 12),
            OptimalWrapText(
              l10n.keycardReaderMissingHint,
              style: TextStyle(fontSize: 12, color: Colors.grey.shade400),
            ),
          ],
          if (cards == 0 && !unreachable && !noReader) ...[
            const SizedBox(height: 12),
            Text(
              l10n.keycardNeedOneToFinish,
              style: TextStyle(fontSize: 12, color: Colors.grey.shade400),
            ),
          ],
        ],
      ),
    );
  }

  List<PhaseAction> _keycardCardsActions(AppLocalizations l10n) {
    // A tap this session counts even before the hash catches up: learn:stop
    // can take seconds to settle on a freshly flashed eMMC.
    final taught =
        (_keycardAuthorizedCount ?? 0) > 0 || _keycardSessionTapCount > 0;
    return [
      if (!_keycardLearning && (_keycardServiceCanMaster ?? false))
        PhaseAction(
          label: l10n.keycardStartOverButton,
          icon: Icons.refresh,
          side: ActionSide.back,
          onPressed: _keycardMasterStopInProgress ? null : _keycardStartOver,
        ),
      // Nobody answered the probe, so Start is dead. The only ways out used
      // to be skipping the step or restarting the installer; this runs the
      // entry again, service start and probe included.
      if (_keycardCapability == KeycardCapability.unreachable ||
          _keycardCapability == KeycardCapability.noReader)
        PhaseAction(
          label: l10n.keycardRetryReader,
          icon: Icons.refresh,
          side: ActionSide.back,
          onPressed: _keycardRetryReader,
        ),
      PhaseAction(
        label: l10n.skipKeycardSetup,
        side: ActionSide.forward,
        onPressed: () => _skipKeycardSetup(confirmFirst: !taught),
      ),
      PhaseAction(
        label: _keycardLearning
            ? l10n.keycardStopScanning
            : (taught ? l10n.keycardAddMore : l10n.keycardStartLearning),
        icon: _keycardLearning ? Icons.stop : Icons.nfc,
        onPressed:
            _canDriveKeycard && (_keycardLearning || !_keycardLearningStarting)
            ? (_keycardLearning
                  ? () => _stopKeycardLearning(advance: false)
                  : _startKeycardLearning)
            : null,
      ),
      PhaseAction(
        label: l10n.keycardFinishCards,
        icon: Icons.check,
        primary: true,
        onPressed: taught ? () => _stopKeycardLearning() : null,
      ),
    ];
  }

  /// Run the step's entry again after the reader did not answer: start the
  /// service, probe it, read the counts. The event subscription is kept; the
  /// entry does not open a second one.
  Future<void> _keycardRetryReader() async {
    if (_keycardStage == _KeycardStage.loading) return;
    debugPrint('UI: retrying the keycard reader');
    setState(() {
      _keycardCapability = null;
      _keycardStage = _KeycardStage.loading;
    });
    await _onEnterKeycardSetup();
  }

  /// Leaving the step. Skipping with nothing taught in is the one route that
  /// asks first: it is a click away from a scooter with no card, and the
  /// button sits next to Finish.
  Future<void> _skipKeycardSetup({required bool confirmFirst}) async {
    if (confirmFirst) {
      final l10n = AppLocalizations.of(context)!;
      final go = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(l10n.keycardSkipConfirmTitle),
          content: DialogProse(l10n.keycardSkipConfirmBody),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(l10n.cancelButton),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(l10n.keycardSkipConfirmAction),
            ),
          ],
        ),
      );
      if (go != true) return;
    }
    await _skipKeycardSetupEntirely();
  }

  Widget _buildKeycardCardsReview(AppLocalizations l10n) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: Colors.green.withValues(alpha: 0.1),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: Colors.green.withValues(alpha: 0.3)),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Icon(Icons.check_circle, color: Colors.green, size: 20),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  l10n.keycardLearnedAck(
                    _keycardAuthorizedCount ?? _keycardSessionTapCount,
                  ),
                  style: TextStyle(fontSize: 13, color: Colors.grey.shade200),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// The same four choices the stage always had, in the action bar every other
  /// phase puts them in. They used to be stacked in the body, so finishing the
  /// card step was the one place in the flow where the buttons moved.
  List<PhaseAction> _keycardCardsReviewActions(AppLocalizations l10n) {
    final canMaster = _keycardServiceCanMaster ?? false;
    return [
      if (canMaster)
        PhaseAction(
          label: l10n.keycardStartOverButton,
          icon: Icons.refresh,
          side: ActionSide.back,
          onPressed: _keycardMasterStopInProgress ? null : _keycardStartOver,
        ),
      if (canMaster && (_keycardAuthorizedCount ?? 0) > 0)
        PhaseAction(
          label: l10n.keycardCardsStageAddMasterButton,
          icon: Icons.shield_outlined,
          onPressed: _keycardStartMasterStage,
        ),
      PhaseAction(
        label: l10n.keycardAddMore,
        icon: Icons.nfc,
        onPressed: _canDriveKeycard && !_keycardLearningStarting
            ? _startKeycardLearning
            : null,
      ),
      PhaseAction(
        label: l10n.keycardCardsStageContinueButton,
        icon: Icons.arrow_forward,
        primary: true,
        onPressed: () => _setPhase(_phaseAfterKeycardSetup),
      ),
    ];
  }

  Widget _buildKeycardMasterStage(AppLocalizations l10n) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: Colors.redAccent.withValues(alpha: 0.15),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: Colors.redAccent.withValues(alpha: 0.6),
              width: 1.5,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(
                    Icons.warning_amber_rounded,
                    color: Colors.redAccent,
                    size: 22,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      l10n.keycardMasterStageWarningHeading,
                      style: const TextStyle(
                        color: Colors.redAccent,
                        fontWeight: FontWeight.bold,
                        fontSize: 14,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              OptimalWrapText(
                l10n.keycardMasterStageWarningBody,
                style: TextStyle(fontSize: 13, color: Colors.grey.shade200),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        // Asking for a tap is only true while the vehicle is listening for
        // one. When the stage could not be started, the same slot says so
        // instead, because a card held against a reader that was never put
        // into master mode does nothing and looks identical to waiting.
        if (_keycardMasterStartError == null)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: kAccent.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: kAccent.withValues(alpha: 0.3)),
            ),
            child: Column(
              children: [
                const Icon(Icons.contactless, size: 28, color: kAccent),
                const SizedBox(height: 8),
                OptimalWrapText(
                  l10n.keycardMasterStageHint,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    color: kAccent,
                  ),
                ),
              ],
            ),
          )
        else
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Colors.redAccent.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: Colors.redAccent.withValues(alpha: 0.4),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(
                      Icons.error_outline,
                      size: 22,
                      color: Colors.redAccent,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        l10n.keycardMasterStageStartFailed,
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          color: Colors.redAccent,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                SelectableText(
                  _keycardMasterStartError!,
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 12,
                    color: Colors.redAccent,
                  ),
                ),
              ],
            ),
          ),
        if (_keycardToastMessage != null) ...[
          const SizedBox(height: 12),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: _keycardToastColor.withValues(alpha: 0.15),
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: _keycardToastColor.withValues(alpha: 0.4),
              ),
            ),
            child: Text(
              _keycardToastMessage!,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13,
                color: _keycardToastColor,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
        const SizedBox(height: 16),
        if (_keycardMasterStartError != null) ...[
          FilledButton.icon(
            onPressed: _keycardMasterStopInProgress
                ? null
                : () => _keycardStartMasterStage(retry: true),
            icon: const Icon(Icons.refresh),
            label: Text(l10n.keycardMasterStageRetryButton),
          ),
          const SizedBox(height: 8),
        ],
        FilledButton.icon(
          onPressed: _keycardMasterStopInProgress
              ? null
              : () => _keycardStopMasterStage(advance: true),
          icon: const Icon(Icons.skip_next),
          label: Text(l10n.keycardMasterStageSkipButton),
        ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          onPressed: _keycardMasterStopInProgress ? null : _keycardStartOver,
          icon: const Icon(Icons.refresh, size: 18),
          label: Text(l10n.keycardStartOverButton),
        ),
        if (_isDryRun && !launchArgs.recordingDemo) ...[
          const SizedBox(height: 16),
          TextButton.icon(
            onPressed: () =>
                _keycardSimulateMasterEvent('master-learned:DEADBEEF'),
            icon: const Icon(Icons.touch_app, size: 16),
            label: Text(l10n.keycardSimulateMasterTapButton),
          ),
          TextButton.icon(
            onPressed: () => _keycardSimulateMasterEvent(
              'rejected:already-authorized:CAFEBABE',
            ),
            icon: const Icon(Icons.block, size: 16),
            label: Text(l10n.keycardSimulateRejectedTapButton),
          ),
        ],
      ],
    );
  }

  /// Start again on a fresh scooter by relaunching rather than resetting.
  /// A run leaves state in dozens of fields plus an open SSH session, and a
  /// missed one would carry the last scooter's answers into the next.
  ///
  /// Keep the cache because the next scooter needs the same artifacts.
  Future<void> _installAnother() async {
    final relaunch = InstallAnotherRelaunch.forPlatform(
      isWindows: Platform.isWindows,
      resolvedExecutable: Platform.resolvedExecutable,
      environment: Platform.environment,
      languageCode: appLocale.value.languageCode,
      dryRun: _isDryRun,
      recordingDemo: launchArgs.recordingDemo,
    );
    // Preserve simulation isolation, but not scooter selections or auto-start.
    await _cleanupBeforeClose();
    try {
      _sshService.disconnect();
    } catch (_) {}
    await Process.start(
      relaunch.executable,
      relaunch.arguments,
      mode: ProcessStartMode.detached,
    );
    exit(0);
  }

  Future<void> _finishAndExit({
    required bool confirmed,
    required bool keepDownloads,
  }) async {
    if (confirmed && !keepDownloads) await _offerCleanup();
    await _cleanupBeforeClose();
    exit(0);
  }

  bool _reassemblyDone = false;

  Widget _buildReassembly(AppLocalizations l10n, FinalScreenState state) {
    return PhaseLayout(
      key: const ValueKey('reassembly'),
      title: l10n.reassemblyHeading,
      actions: [
        PhaseAction(
          label: l10n.continueButton,
          primary: true,
          onPressed: () {
            setState(() => _reassemblyDone = true);
          },
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: _finalSteps(l10n, state),
      ),
    );
  }

  Widget _buildIncompleteResult(AppLocalizations l10n, FinalScreenState state) {
    return PhaseLayout(
      title: _dbcMapsOnly
          ? l10n.dbcMapsIncompleteHeading
          : l10n.finishWithoutDbcHeading,
      actions: [
        PhaseAction(
          label: l10n.closeInstaller,
          onPressed: () =>
              _finishAndExit(confirmed: false, keepDownloads: false),
        ),
        PhaseAction(
          label: _dbcMapsOnly ? l10n.retryMaps : l10n.retryDbcFlash,
          primary: true,
          onPressed: _returnToDbcPrep,
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _finishStatus(l10n, state),
          const SizedBox(height: 16),
          _buildLinkButton(
            Icons.chat_bubble_outline,
            l10n.openLibrescootDiscord,
            discordUrl,
          ),
          _buildLinkButton(
            Icons.menu_book_outlined,
            l10n.gettingStartedLinkHandbook,
            _handbookUrl,
          ),
        ],
      ),
    );
  }

  Widget _buildFinish(AppLocalizations l10n) {
    // Staging and handover can still be running when this screen is entered.
    if (_awaitingFinishHandover) {
      return _waitPhase(
        title: l10n.finishHandoverTitle,
        warning: l10n.finishHandoverBody,
      );
    }

    // The laptop owed the finish and could not reach the board. On this route
    // the finish is the install, so the screen says what happened rather than
    // congratulating the owner over a scooter that was never installed.
    if (_finishBlocked) {
      return PhaseLayout(
        title: l10n.finishBlockedHeading,
        actions: [
          PhaseAction(
            label: l10n.finishBlockedRetry,
            icon: Icons.refresh,
            primary: true,
            onPressed: () {
              NetworkService.allowElevationPromptAgain();
              setState(() {
                _finishBlocked = false;
                _awaitingFinishHandover = true;
              });
              Future.microtask(_startFinishEntry);
            },
          ),
        ],
        child: NoticeCard(
          severity: NoticeSeverity.danger,
          title: l10n.finishBlockedHeading,
          body: l10n.finishBlockedBody,
        ),
      );
    }
    if (_mdbFinishErrorObserved) return _buildMdbOnlyFinishFailure(l10n);

    final state = finalScreenState(
      laptopOccupiesMdbUsb: _device != null,
      completionConfirmed: _finishCompletionConfirmed,
    );
    if (_dbcOutcome.isIncomplete) return _buildIncompleteResult(l10n, state);
    final deviceConfirmed =
        state == FinalScreenState.completed ||
        state == FinalScreenState.completedReconnectDbc;
    final configurationConfirmed =
        _configurationBackup == null ||
        (_configurationRestoreVerified && _configurationPostFinalizeVerified);
    final cueObserved = _completionCueObserved && !_dbcOutcome.isIncomplete;
    final mdbOnly =
        _plan != null && !_plan!.needsHandoff && !_dashboardTransferSkipped;
    // A cue the operator confirmed is the scooter's own success signal, and it
    // answers "did the install land". The settings cross-check is a different
    // question, and it needs the USB link back, so it must not hold the result
    // behind a wait the operator has already answered: it becomes a warning on
    // the result screen. Only a finish the board confirmed over SSH still
    // waits for it.
    final settingsUnverified = cueObserved && !configurationConfirmed;
    if (deviceConfirmed && !configurationConfirmed) {
      if (_configurationBackupError != null &&
          !_configurationPostFinalizeVerificationInFlight) {
        return _buildConfigurationVerificationFailure(l10n);
      }
      return _buildConfigurationVerificationPending(l10n);
    }
    final confirmed =
        deviceConfirmed && !_dbcOutcome.isIncomplete && configurationConfirmed;

    if (cueObserved || confirmed) {
      if (!_reassemblyDone) return _buildReassembly(l10n, state);
      return PhaseLayout(
        title: l10n.welcomeToLibrescoot,
        titleTrailing: const Icon(Icons.celebration, color: Colors.amberAccent),
        actions: [
          if (deviceConfirmed)
            PhaseAction(
              label: l10n.finishKeepDownloadedFiles,
              icon: Icons.folder_outlined,
              side: ActionSide.back,
              onPressed: () =>
                  _finishAndExit(confirmed: true, keepDownloads: true),
            ),
          PhaseAction(
            label: l10n.installAnother,
            icon: Icons.restart_alt,
            onPressed: _installAnother,
          ),
          PhaseAction(
            label: l10n.closeInstaller,
            icon: Icons.close,
            primary: true,
            onPressed: () => _finishAndExit(
              confirmed: deviceConfirmed,
              keepDownloads: false,
            ),
          ),
        ],
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (settingsUnverified) ...[
              NoticeCard(
                severity: NoticeSeverity.warning,
                title: l10n.finishSettingsUnverifiedTitle,
                body: _configurationBackupError == null
                    ? l10n.finishSettingsUnverifiedBody
                    : l10n.finishSettingsUnverifiedFailedBody,
              ),
              const SizedBox(height: 16),
            ],
            _buildGettingStarted(l10n),
          ],
        ),
      );
    }

    // Nothing is confirmed yet, so this is a full screen of its own rather
    // than a notice above a screen that already says "done". The seatbox and
    // the first ride belong to the confirmed screen and nowhere else, or the
    // owner reads them as permission to start before completion.
    if (!confirmed) {
      if (mdbOnly && !_dbcOutcome.isIncomplete) {
        return _buildMdbOnlyFinishPending(l10n, state);
      }
      return _buildFinishPending(l10n, state);
    }
    return PhaseLayout(
      title: confirmed ? l10n.welcomeToLibrescoot : l10n.finishStatusTitle,
      titleTrailing: confirmed
          ? const Icon(Icons.celebration, color: Colors.amberAccent)
          : null,
      actions: [
        if (confirmed)
          PhaseAction(
            label: l10n.finishKeepDownloadedFiles,
            icon: Icons.folder_outlined,
            side: ActionSide.back,
            onPressed: () =>
                _finishAndExit(confirmed: true, keepDownloads: true),
          ),
        if (confirmed)
          PhaseAction(
            label: l10n.installAnother,
            icon: Icons.restart_alt,
            onPressed: _installAnother,
          ),
        PhaseAction(
          label: l10n.closeInstaller,
          icon: Icons.close,
          primary: true,
          onPressed: () =>
              _finishAndExit(confirmed: confirmed, keepDownloads: false),
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            _dbcOutcome.isIncomplete
                ? Icons.warning_amber
                : confirmed
                ? Icons.celebration
                : Icons.autorenew,
            size: 40,
            color: _dbcOutcome.isIncomplete ? Colors.red.shade400 : kAccent,
          ),
          const SizedBox(height: 12),
          _finishStatus(l10n, state),
          const SizedBox(height: 16),

          _buildGettingStarted(l10n),
        ],
      ),
    );
  }

  Widget _buildMdbOnlyFinishPending(
    AppLocalizations l10n,
    FinalScreenState state,
  ) {
    final laptopConnected = state == FinalScreenState.reconnectDbc;
    return PhaseLayout(
      title: l10n.mdbFinishWaitTitle,
      actions: [
        PhaseAction(
          label: l10n.closeInstaller,
          icon: Icons.close,
          side: ActionSide.back,
          onPressed: () =>
              _finishAndExit(confirmed: false, keepDownloads: false),
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          NoticeCard(
            severity: NoticeSeverity.info,
            title: laptopConnected
                ? l10n.dbcFlashSwapCablesTitle
                : l10n.mdbFinishWaitTitle,
            body: laptopConnected
                ? l10n.mdbFinishReconnectCable
                : l10n.mdbFinishKeepCable,
          ),
          const SizedBox(height: 16),
          OptimalWrapText(
            l10n.mdbFinishWaitHint,
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 16),
          DbcFlashOutcomes(
            successDescription: l10n.mdbFinishSuccessPrompt,
            onError: () => setState(() => _mdbFinishErrorObserved = true),
            onSuccess: () => setState(() => _completionCueObserved = true),
          ),
        ],
      ),
    );
  }

  Widget _buildMdbOnlyFinishFailure(AppLocalizations l10n) {
    return PhaseLayout(
      title: l10n.mdbFinishFailureTitle,
      actions: [
        PhaseAction(
          label: l10n.closeInstaller,
          icon: Icons.close,
          side: ActionSide.back,
          onPressed: () =>
              _finishAndExit(confirmed: false, keepDownloads: false),
        ),
        PhaseAction(
          label: l10n.retryVerification,
          icon: Icons.refresh,
          primary: true,
          onPressed: () {
            setState(() => _mdbFinishErrorObserved = false);
            unawaited(_retryFinishCompletion());
          },
        ),
      ],
      child: NoticeCard(
        severity: NoticeSeverity.danger,
        title: l10n.mdbFinishFailureTitle,
        body: l10n.mdbFinishFailureBody,
      ),
    );
  }

  Widget _buildConfigurationVerificationPending(AppLocalizations l10n) {
    return PhaseLayout(
      title: l10n.configurationVerifyingHeading,
      actions: [
        PhaseAction(
          label: l10n.closeInstaller,
          icon: Icons.close,
          side: ActionSide.back,
          onPressed: () =>
              _finishAndExit(confirmed: false, keepDownloads: false),
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const CircularProgressIndicator(),
          const SizedBox(height: 16),
          NoticeCard(
            severity: NoticeSeverity.info,
            title: l10n.configurationVerifyingHeading,
            body: l10n.configurationVerifyingBody,
          ),
        ],
      ),
    );
  }

  Widget _buildConfigurationVerificationFailure(AppLocalizations l10n) {
    final backupPath = _configurationBackup?.directoryPath ?? '';
    return PhaseLayout(
      title: l10n.configurationVerificationFailedHeading,
      actions: [
        PhaseAction(
          label: l10n.closeInstaller,
          icon: Icons.close,
          side: ActionSide.back,
          onPressed: () =>
              _finishAndExit(confirmed: false, keepDownloads: false),
        ),
        PhaseAction(
          label: l10n.retryVerification,
          icon: Icons.refresh,
          primary: true,
          onPressed: _configurationPostFinalizeVerificationInFlight
              ? null
              : () => unawaited(
                  _verifyConfigurationAfterFinalization(reconnect: true),
                ),
        ),
      ],
      child: NoticeCard(
        severity: NoticeSeverity.danger,
        title: l10n.configurationVerificationFailedHeading,
        body: l10n.configurationVerificationFailedBody(backupPath),
      ),
    );
  }

  /// The wait before the scooter has confirmed anything, given the whole
  /// screen.
  ///
  /// It exists to kill one misreading: the display and the lights come on
  /// minutes before the install is over, and an owner who takes that for the
  /// finish starts reassembling and trying to unlock a scooter that is still
  /// working.
  Widget _buildFinishPending(AppLocalizations l10n, FinalScreenState state) {
    final instruction = _dashboardTransferSkipped
        ? l10n.finishTransferSkippedPending
        : switch (state) {
            FinalScreenState.reconnectDbc =>
              (_plan?.needsHandoff ?? true)
                  ? l10n.finishReconnectDbc
                  : l10n.finishReconnectDbcNoDashboardWork,
            _ => l10n.finishOnDevice,
          };
    return PhaseLayout(
      title: l10n.finishPendingHeading,
      actions: [
        // Deliberately not the emphasised action: there is nothing to
        // acknowledge yet, and a filled button here is the "done" the owner
        // is looking for.
        PhaseAction(
          label: l10n.closeInstaller,
          icon: Icons.close,
          side: ActionSide.back,
          onPressed: () =>
              _finishAndExit(confirmed: false, keepDownloads: false),
        ),
        if (_finishCompletionExhausted)
          PhaseAction(
            label: l10n.retryVerification,
            icon: Icons.refresh,
            onPressed: _finishCompletionChecking
                ? null
                : () => unawaited(_retryFinishCompletion()),
          ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.autorenew, size: 32, color: Colors.amber),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  l10n.finishPendingNowTitle,
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          NoticeCard(
            severity: NoticeSeverity.info,
            title: l10n.finishPendingDoNowTitle,
            body: instruction,
          ),
          if (_mdbUsbLinkDownReported) ...[
            const SizedBox(height: 12),
            NoticeCard(
              severity: NoticeSeverity.warning,
              title: l10n.mdbUsbLinkDown,
              body: l10n.mdbUsbLinkDownHint,
            ),
          ],
          const SizedBox(height: 12),
          NoticeCard(
            severity: NoticeSeverity.info,
            title: l10n.finishPendingStepsTitle,
            bullets: [
              l10n.finishPendingStep1,
              l10n.finishPendingStep2,
              l10n.finishPendingStep3,
              l10n.finishPendingStep4,
            ],
          ),
          const SizedBox(height: 12),
          NoticeCard(
            severity: NoticeSeverity.warning,
            title: l10n.finishPendingDoneTitle,
            body: l10n.finishPendingDoneBody,
            trail: l10n.finishPendingDoneTrail,
          ),
          const SizedBox(height: 12),
          NoticeCard(
            severity: NoticeSeverity.danger,
            title: l10n.finishPendingNotDoneTitle,
            body: l10n.finishPendingNotDoneBody,
          ),
          const SizedBox(height: 12),
          NoticeCard(
            severity: NoticeSeverity.warning,
            title: l10n.finishPendingDontTitle,
            bullets: [l10n.finishPendingDont1, l10n.finishPendingDont2],
          ),
        ],
      ),
    );
  }

  /// Say only what the laptop can prove. A board-side handover is not a
  /// completion until this run's completion record is read after reconnect.
  Widget _finishStatus(AppLocalizations l10n, FinalScreenState state) {
    final deviceConfirmed =
        state == FinalScreenState.completed ||
        state == FinalScreenState.completedReconnectDbc;
    final confirmed = deviceConfirmed && !_dbcOutcome.isIncomplete;
    if (_dbcOutcome.isIncomplete) {
      return DbcIncompleteNotice(
        title: _dbcMapsOnly
            ? l10n.dbcMapsIncompleteHeading
            : l10n.finishWithoutDbcHeading,
        body: _dbcMapsOnly
            ? l10n.mapsIncompleteBody
            : l10n.finishWithoutDbcBody(
                _dbcOutcomeReason ?? l10n.dbcFinishedWithoutCompletionReason,
              ),
        detailsLabel: _dbcFailureDetails == null && _dbcOutcomeReason == null
            ? null
            : l10n.showDetails,
        onShowDetails: _dbcFailureDetails == null && _dbcOutcomeReason == null
            ? null
            : () => unawaited(_showAndAcknowledgeDbcFailureDetails(l10n)),
      );
    }
    final body = _dashboardTransferSkipped
        ? (confirmed
              ? l10n.finishTransferSkippedConfirmed
              : l10n.finishTransferSkippedPending)
        : switch (state) {
            FinalScreenState.finishingOnDevice => l10n.finishOnDevice,
            // With dashboard work queued the cable is what lets it run. With
            // none, the board installs, reboots and signals completion and
            // the laptop is only in the way of reassembly. No plan is the
            // legacy full-image route, which does hand the dashboard over.
            FinalScreenState.reconnectDbc =>
              (_plan?.needsHandoff ?? true)
                  ? l10n.finishReconnectDbc
                  : l10n.finishReconnectDbcNoDashboardWork,
            FinalScreenState.completedReconnectDbc ||
            FinalScreenState.completed => l10n.finishConfirmed,
          };
    final color = confirmed && !_dashboardTransferSkipped
        ? kAccent
        : Colors.amber;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            confirmed ? Icons.check_circle_outline : Icons.autorenew,
            size: 20,
            color: color,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _dashboardTransferSkipped
                      ? l10n.finishSkippedHeading
                      : confirmed
                      ? l10n.finishCompleteHeading
                      : l10n.finishPendingHeading,
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 14,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  body,
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.4,
                    color: Colors.grey.shade300,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Record what the host sees of its own disks when a mass-storage board
  /// never resolves to a device path.
  ///
  /// A macOS report showed the gadget enumerated with no disk behind it, and
  /// nothing in the log said whether macOS had attached one at all, or what
  /// its driver made of the device. Ask the machines that can answer, at the
  /// moment it matters.
  Future<void> _logMassStorageDiagnostics() async {
    debugPrint('Diag: mode=${_device?.mode.name} path=${_device?.path}');
    if (Platform.isMacOS) {
      await _logCommandOutput(['/usr/sbin/diskutil', 'list']);
      await _logCommandOutput(
        ['/usr/sbin/ioreg', '-p', 'IOUSB', '-l', '-w', '0'],
        keeping: const [
          'idVendor',
          'idProduct',
          'USB Product Name',
          'BSD Name',
          'IOMedia',
          'IOUSBMassStorage',
        ],
      );
      // Enumeration is the control path; the disk needs bulk transfers. The
      // driver's own complaints are the only place the difference shows.
      await _logCommandOutput([
        '/usr/bin/log',
        'show',
        '--last',
        '3m',
        '--style',
        'compact',
        '--predicate',
        'eventMessage CONTAINS[c] "IOUSBMassStorage"',
      ], maxLines: 40);
      return;
    }
    if (Platform.isLinux) {
      await _logCommandOutput(['lsusb', '-d', '0525:']);
      await _logCommandOutput(['dmesg'], maxLines: 60);
    }
  }

  Future<void> _logCommandOutput(
    List<String> command, {
    List<String>? keeping,
    int maxLines = 200,
  }) async {
    try {
      final result = await Process.run(
        command.first,
        command.sublist(1),
      ).timeout(const Duration(seconds: 20));
      debugPrint('Diag: ${command.join(' ')}');
      final selected = result.stdout.toString().split('\n').where((line) {
        final trimmed = line.trimRight();
        if (trimmed.trim().isEmpty) return false;
        return keeping == null ||
            keeping.any((token) => trimmed.contains(token));
      }).toList();
      for (final line
          in selected.length > maxLines
              ? selected.sublist(selected.length - maxLines)
              : selected) {
        debugPrint('Diag:   $line');
      }
    } catch (e) {
      debugPrint('Diag: ${command.first} failed: $e');
    }
  }

  /// Only show the physical actions the current cable topology still needs.
  List<Widget> _finalSteps(AppLocalizations l10n, FinalScreenState state) {
    final reconnectDbc =
        state == FinalScreenState.reconnectDbc ||
        state == FinalScreenState.completedReconnectDbc;
    final steps = <({String title, String description})>[
      if (reconnectDbc)
        (
          title: l10n.disconnectUsbFromLaptopFinal,
          description: l10n.disconnectUsbFromLaptopFinalDesc,
        ),
      if (reconnectDbc)
        (
          title: l10n.reconnectDbcUsbCable,
          description: l10n.reconnectDbcUsbCableDesc,
        ),
      if (!reconnectDbc)
        (
          title: l10n.checkDashboardCable,
          description: l10n.checkDashboardCableDesc,
        ),
      (title: l10n.replaceBraces, description: l10n.replaceBracesDesc),
      (
        title: l10n.closeSeatboxAndFootwell,
        description: l10n.closeSeatboxAndFootwellDesc,
      ),
    ];
    return [
      for (var i = 0; i < steps.length; i++)
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 20,
                child: Text(
                  '${i + 1}.',
                  style: TextStyle(fontSize: 13, color: Colors.grey.shade500),
                ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(steps[i].title, style: const TextStyle(fontSize: 13)),
                    ...[
                      const SizedBox(height: 2),
                      Text(
                        steps[i].description,
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.3,
                          color: Colors.grey.shade400,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      const SizedBox(height: 16),
      Row(
        children: [
          Expanded(
            child: Image.asset(
              'assets/images/braces-in-place.jpg',
              height: 260,
              fit: BoxFit.contain,
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Image.asset(
              'assets/images/lsi-unu_scooter_footwell_closed.jpg',
              height: 260,
              fit: BoxFit.contain,
            ),
          ),
        ],
      ),
    ];
  }

  Widget _buildGettingStarted(AppLocalizations l10n, {bool showTitle = true}) {
    final handbookUrl = _handbookUrl;
    const websiteUrl = 'https://librescoot.org/';

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        border: Border.all(color: kAccent.withValues(alpha: 0.4)),
        borderRadius: BorderRadius.circular(8),
        color: kAccent.withValues(alpha: 0.05),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (showTitle) ...[
            Row(
              children: [
                const Icon(Icons.lightbulb_outline, size: 20, color: kAccent),
                const SizedBox(width: 8),
                Text(
                  l10n.gettingStartedTitle,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                    color: kAccent,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
          ],
          _buildTip(
            Icons.menu_open,
            l10n.gettingStartedOpenMenuTitle,
            l10n.gettingStartedOpenMenuDesc,
          ),
          _buildTip(
            Icons.swipe_vertical,
            l10n.gettingStartedDriveMenuTitle,
            l10n.gettingStartedDriveMenuDesc,
          ),
          _buildTip(
            Icons.system_update_alt,
            l10n.gettingStartedUpdateModeTitle,
            l10n.gettingStartedUpdateModeDesc,
          ),
          _buildTip(
            Icons.navigation_outlined,
            l10n.gettingStartedNavigationTitle,
            l10n.gettingStartedNavigationDesc,
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 16,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                l10n.gettingStartedFooter,
                style: TextStyle(color: Colors.grey.shade400, fontSize: 13),
              ),
              _buildLinkButton(
                Icons.open_in_new,
                l10n.gettingStartedLinkWebsite,
                websiteUrl,
              ),
              _buildLinkButton(
                Icons.menu_book_outlined,
                l10n.gettingStartedLinkHandbook,
                handbookUrl,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildTip(IconData icon, String title, String description) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: kAccent),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 14,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  description,
                  style: TextStyle(
                    color: Colors.grey.shade400,
                    fontSize: 13,
                    height: 1.4,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  static const String discordUrl = 'https://discord.gg/BmY2P2T9j3';

  /// The handbook follows the interface language; there is no combined page.
  String get _handbookUrl =>
      Localizations.localeOf(context).languageCode == 'de'
      ? 'https://librescoot.org/handbook/'
      : 'https://librescoot.org/en/handbook/';

  /// A link that has to read as a way out, on a screen telling someone not to
  /// touch anything. A bare text button against a red border did not.
  Widget _noticeLink(IconData icon, String label, String url, Color colour) {
    return OutlinedButton.icon(
      onPressed: () => _openExternalUrl(url),
      icon: Icon(icon, size: 16),
      label: Text(label),
      style: OutlinedButton.styleFrom(
        foregroundColor: colour,
        side: BorderSide(color: colour.withValues(alpha: 0.5)),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        visualDensity: VisualDensity.compact,
      ),
    );
  }

  Widget _buildLinkButton(IconData icon, String label, String url) {
    return TextButton.icon(
      onPressed: () => _openExternalUrl(url),
      icon: Icon(icon, size: 16),
      label: Text(label),
      style: TextButton.styleFrom(
        foregroundColor: kAccent,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        minimumSize: Size.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
    );
  }

  Future<void> _openExternalUrl(String url) async {
    final uri = Uri.parse(url);
    if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(url)));
    }
  }

  Future<void> _cleanupMdb() async {
    if (!_sshService.isConnected) return;
    // The staging directory is also where the trampoline's own log, status and
    // journal live, and it is the only account of what happened while the
    // laptop was unplugged. Pull it into this installer's log before deleting
    // anything, so a run that needs explaining still can be.
    String? status;
    try {
      status = await _sshService.runCommand(
        'cat /data/installer/trampoline-status 2>/dev/null; true',
        timeout: const Duration(seconds: 15),
      );
    } catch (_) {}
    await _captureTrampolineEvidence(status);
    try {
      // /data/installer/ holds everything this installer stages. The
      // legacy rm -f list below covers leftovers from installers that
      // wrote directly to /data/, harmless once those versions are gone,
      // but cheap to keep for now so upgraders don't accumulate orphans.
      // settings.toml.preinstall and .default are deliberately not in it:
      // the restore owns the first and nothing owns the second.
      // Echoes what it actually copied, because a run with no trampoline
      // behind it has nothing to preserve and the directory is never made.
      final preserved = await _sshService.runCommand(
        'if [ -d ${SshService.installerDir} ]; then '
        '  mkdir -p ${SshService.installerHistoryDir}/$_installRunId; '
        // Keep stderr from failures before trampoline.log exists.
        '  for f in trampoline.log trampoline-status trampoline-journal.log '
        '           trampoline-started-at mdb-usb-link.log trampoline-stdout.log finalize.log; do '
        r'    [ -f "'
        '${SshService.installerDir}'
        r'/$f" ] && '
        r'      cp "'
        '${SshService.installerDir}'
        r'/$f" '
        '      ${SshService.installerHistoryDir}/$_installRunId/ && '
        r'      echo "$f"; '
        '  done; '
        '  rmdir ${SshService.installerHistoryDir}/$_installRunId 2>/dev/null; '
        'fi; true',
      );
      // Before the sweep, which deletes the directory a displaced onboot.sh is
      // saved in. It declines while a phase is still queued.
      await _sshService.retireOnbootCoordinator();
      await _sshService.runCommand(
        // Selective, because the record and the logs now live in here too.
        // See SshService.installerSweepCommand for what survives and why.
        '${SshService.installerSweepCommand}; '
        // Leftovers from installers that wrote straight to /data. Harmless
        // once those versions are gone, cheap to keep for now so upgraders do
        // not accumulate orphans.
        'rm -f /data/librescoot-unu-*.sdimg.gz /data/librescoot-unu-*.sdimg.bmap '
        '/data/tiles_*.mbtiles /data/valhalla_tiles_*.tar '
        '/data/trampoline.sh /data/trampoline.log /data/trampoline-status '
        '/data/trampoline-stdout.log /data/trampoline-journal.log '
        '/data/trampoline-started-at /data/mdb-usb-link.log '
        '/data/stop-error-signals.sh /data/librescoot-flasher '
        '/data/onboot.sh.bak '
        '/data/test-trampoline-*.sh /data/test-step*.log; '
        'rm -rf /data/fwtools /data/last-install-log',
      );
      debugPrint('Cleanup: removed installer staging from MDB');
      // Keep the small diagnostic files on the device too. They cost a few
      // hundred kilobytes against the hundreds of megabytes swept above, and
      // they are what a later visit reads when the user says it went wrong.
      // Said only when something was kept: an MDB-only run has no trampoline
      // log, and claiming a path that was never created sends whoever reads
      // this log looking for a directory that is not there.
      final kept = preserved.trim();
      debugPrint(
        kept.isEmpty
            ? 'Cleanup: nothing to preserve, this run had no trampoline'
            : 'Cleanup: kept in ${SshService.installerHistoryDir}/$_installRunId: '
                  '${kept.split(RegExp(r"\s+")).join(", ")}',
      );
    } catch (e) {
      debugPrint('Cleanup: MDB cleanup failed: $e');
    }
  }

  Future<void> _offerCleanup() async {
    final l10n = AppLocalizations.of(context)!;
    final freed = await _downloadService.deleteCache(_downloadState.items);
    if (mounted) {
      _setStatus(l10n.deletedCache((freed / 1024 / 1024).toStringAsFixed(0)));
    }
  }
}

enum _DbcOutcome { pending, verified, failed, incomplete }

extension on _DbcOutcome {
  bool get isIncomplete =>
      this == _DbcOutcome.failed || this == _DbcOutcome.incomplete;
}

/// An install failure whose message is already in the user's language.
/// [toString] is the message itself because the artifact screen renders
/// `e.toString()` straight into the same slot as mender's stderr.
class _LocalizedInstallException implements Exception {
  _LocalizedInstallException(this.message);

  final String message;

  @override
  String toString() => message;
}

class _ManualPasswordDialog extends StatefulWidget {
  /// Returned when the user says they do not know the password, as distinct
  /// from cancelling. Not a password anyone could set: the field rejects it.
  static const unknown = '\u0000unknown';

  final String? version;
  final int previousAttempts;
  final int maxAttempts;

  const _ManualPasswordDialog({
    required this.version,
    required this.previousAttempts,
    required this.maxAttempts,
  });

  @override
  State<_ManualPasswordDialog> createState() => _ManualPasswordDialogState();
}

class _ManualPasswordDialogState extends State<_ManualPasswordDialog> {
  final _controller = TextEditingController();
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _focus.requestFocus());
  }

  @override
  void dispose() {
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _submit() {
    final value = _controller.text;
    if (value.isEmpty) return;
    Navigator.of(context).pop(value);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final remaining = widget.maxAttempts - widget.previousAttempts;
    final String description;
    if (widget.previousAttempts > 0) {
      description = l10n.manualPasswordPromptRetry(remaining);
    } else if (widget.version != null) {
      description = l10n.manualPasswordPromptVersion(widget.version!);
    } else {
      description = l10n.manualPasswordPrompt;
    }

    return AlertDialog(
      title: Text(l10n.manualPasswordTitle),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          DialogProse(description),
          const SizedBox(height: 16),
          TextField(
            controller: _controller,
            focusNode: _focus,
            obscureText: true,
            autofocus: true,
            decoration: InputDecoration(
              labelText: l10n.manualPasswordFieldLabel,
              border: const OutlineInputBorder(),
            ),
            onSubmitted: (_) => _submit(),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(null),
          child: Text(l10n.cancelButton),
        ),
        // Distinct from Cancel: cancelling is changing your mind, this is not
        // having the answer, and the two want different next steps. Reported
        // as its own value so the caller can say where to find it.
        TextButton(
          onPressed: () =>
              Navigator.of(context).pop(_ManualPasswordDialog.unknown),
          child: Text(l10n.manualPasswordUnknown),
        ),
        FilledButton(
          onPressed: _submit,
          child: Text(l10n.manualPasswordSubmit),
        ),
      ],
    );
  }
}

enum _KeycardStage {
  loading,
  alreadyConfigured,
  cards,
  cardsReview,
  master,
  done,
}
