import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_animate/flutter_animate.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/app_utils.dart';
import '../../../core/utils/sync_progress.dart';
import '../../../data/models/tracking_model.dart';
import '../bloc/home_bloc.dart';
import '../bloc/home_state.dart';

class PunchInSuccessScreen extends StatefulWidget {
  final TrackingModel attendance;
  const PunchInSuccessScreen({super.key, required this.attendance});

  @override
  State<PunchInSuccessScreen> createState() => _PunchInSuccessScreenState();
}

class _PunchInSuccessScreenState extends State<PunchInSuccessScreen>
    with TickerProviderStateMixin {
  late AnimationController _rippleController;

  @override
  void initState() {
    super.initState();
    _rippleController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1800),
    )..repeat();

    // Auto dismiss after 2.5s
    Future.delayed(const Duration(milliseconds: 2500), () {
      if (mounted) Navigator.of(context).pop();
    });
  }

  @override
  void dispose() {
    _rippleController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final punchInTime = AppUtils.formatTime(widget.attendance.startTime);

    return Scaffold(
      backgroundColor: AppTheme.primary,
      body: Stack(
        alignment: Alignment.center,
        children: [
          // Ripple circles
          ...List.generate(3, (i) {
            return AnimatedBuilder(
              animation: _rippleController,
              builder: (_, __) {
                final progress = (_rippleController.value + i * 0.33) % 1.0;
                return Transform.scale(
                  scale: 0.4 + progress * 1.2,
                  child: Opacity(
                    opacity: (1 - progress) * 0.4,
                    child: Container(
                      width: 260,
                      height: 260,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: Colors.white,
                          width: 2,
                        ),
                      ),
                    ),
                  ),
                );
              },
            );
          }),

          Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              // Check icon
              Container(
                width: 100,
                height: 100,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: Colors.white.withOpacity(0.15),
                  border: Border.all(color: Colors.white, width: 2),
                ),
                child: const Icon(
                  Icons.check_rounded,
                  color: Colors.white,
                  size: 54,
                ),
              )
                  .animate()
                  .scale(
                    begin: const Offset(0, 0),
                    end: const Offset(1, 1),
                    duration: 500.ms,
                    curve: Curves.elasticOut,
                  )
                  .fadeIn(),

              const SizedBox(height: 32),

              Text('Punched In!',
                style: AppTheme.sora(32, weight: FontWeight.w800, color: Colors.white, letterSpacing: -0.5),
              )
                  .animate()
                  .fadeIn(delay: 300.ms)
                  .slideY(begin: 0.3, delay: 300.ms),

              const SizedBox(height: 8),

              Text('Started at $punchInTime',
                style: AppTheme.sora(16, color: Colors.white.withOpacity(0.75)),
              ).animate().fadeIn(delay: 500.ms),

              const SizedBox(height: 16),

              Text('Have a great day! 🎯',
                style: AppTheme.sora(14, color: Colors.white.withOpacity(0.6)),
              ).animate().fadeIn(delay: 700.ms),
            ],
          ),
        ],
      ),
    );
  }
}

// ─── Punch Out Screen ───────────────────────────────────────────────────────
// Open for the whole punch-out: the location sync first (no way out), then the
// day summary in its place. A failed punch-out closes it again; HomeScreen
// shows the error.

class PunchOutSummaryScreen extends StatefulWidget {
  const PunchOutSummaryScreen({super.key});

  @override
  State<PunchOutSummaryScreen> createState() => _PunchOutSummaryScreenState();
}

class _PunchOutSummaryScreenState extends State<PunchOutSummaryScreen> {
  PunchOutSuccess? _done;
  bool _sawPunchingOut = false;

  @override
  void initState() {
    super.initState();
    final s = context.read<HomeBloc>().state;
    _sawPunchingOut = s is HomeLoaded && s.isPunchingOut;
  }

  void _onState(HomeState state) {
    if (_done != null) return;
    if (state is PunchOutSuccess) {
      if (state.thenLogout) {
        Navigator.of(context).pop();
        return;
      }
      setState(() => _done = state);
      Future.delayed(const Duration(milliseconds: 3500), () {
        if (mounted) Navigator.of(context).pop(true);
      });
    } else if (state is HomeLoaded) {
      if (state.isPunchingOut) {
        _sawPunchingOut = true;
      } else if (_sawPunchingOut) {
        Navigator.of(context).pop();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final done = _done;
    return BlocListener<HomeBloc, HomeState>(
      listener: (_, state) => _onState(state),
      child: PopScope(
        canPop: false,
        child: Scaffold(
          backgroundColor: const Color(0xFF0D1B14),
          body: SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(32),
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 400),
                child: done == null
                    ? const _PunchOutSync(key: ValueKey('sync'))
                    : _PunchOutSummary(
                        key: const ValueKey('summary'),
                        attendance: done.tracking,
                        totalTime: done.totalTime,
                      ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PunchOutSync extends StatelessWidget {
  const _PunchOutSync({super.key});

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<HomeBloc, HomeState>(
      buildWhen: (_, state) => state is HomeLoaded,
      builder: (context, state) {
        final loaded = state is HomeLoaded ? state : null;
        final total = loaded?.punchOutTotal ?? 0;
        final done = loaded?.punchOutSynced ?? 0;
        final syncing = total > 0;
        return Column(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Center(
              child: SizedBox(
                width: 48,
                height: 48,
                child: CircularProgressIndicator(
                    color: AppTheme.accent, strokeWidth: 4),
              ),
            ),
            const SizedBox(height: 32),
            Text(
              syncing ? 'Location syncing' : 'Punching out...',
              textAlign: TextAlign.center,
              style: AppTheme.sora(22,
                  weight: FontWeight.w700, color: Colors.white),
            ),
            const SizedBox(height: 24),
            LinearProgressIndicator(
              value: syncing ? done / total : null,
              backgroundColor: Colors.white24,
              color: AppTheme.accent,
              minHeight: 6,
            ),
            if (syncing) ...[
              const SizedBox(height: 16),
              Text(
                '$done of $total points synced',
                textAlign: TextAlign.center,
                style: AppTheme.sora(14, color: Colors.white),
              ),
              const SizedBox(height: 6),
              Text(
                syncTimeLeftLabel(
                  done: done,
                  total: total,
                  elapsed: DateTime.now().difference(
                      loaded?.punchOutStartedAt ?? DateTime.now()),
                ),
                textAlign: TextAlign.center,
                style: AppTheme.sora(13, color: Colors.white70),
              ),
            ],
            const SizedBox(height: 24),
            Text(
              'Please wait for the sync to complete for punch out to complete.',
              textAlign: TextAlign.center,
              style: AppTheme.sora(13, color: Colors.white70),
            ),
          ],
        );
      },
    );
  }
}

class _PunchOutSummary extends StatelessWidget {
  final TrackingModel attendance;
  final Duration totalTime;

  const _PunchOutSummary({
    super.key,
    required this.attendance,
    required this.totalTime,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Icon(
          Icons.nights_stay_rounded,
          color: AppTheme.accent,
          size: 64,
        )
            .animate()
            .scale(
              begin: const Offset(0, 0),
              end: const Offset(1, 1),
              duration: 600.ms,
              curve: Curves.elasticOut,
            )
            .fadeIn(),
        const SizedBox(height: 32),
        Text('Day Complete!',
          textAlign: TextAlign.center,
          style: AppTheme.sora(30, weight: FontWeight.w800, color: Colors.white, letterSpacing: -0.5),
        ).animate().fadeIn(delay: 400.ms).slideY(begin: 0.3, delay: 400.ms),
        const SizedBox(height: 32),
        Container(
          padding: const EdgeInsets.all(24),
          decoration: BoxDecoration(
            color: Colors.white.withOpacity(0.06),
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: Colors.white.withOpacity(0.1)),
          ),
          child: Column(
            children: [
              _statRow(
                Icons.access_time_rounded,
                'Time in office',
                AppUtils.formatDuration(totalTime),
              ),
              const Divider(color: Colors.white12, height: 28),
              _statRow(
                Icons.directions_walk_rounded,
                'Distance covered',
                AppUtils.formatDistance(attendance.distance),
              ),
              const Divider(color: Colors.white12, height: 28),
              _statRow(
                Icons.storefront_rounded,
                'Customer visits',
                '${attendance.visitCount}',
              ),
            ],
          ),
        ).animate().fadeIn(delay: 600.ms).slideY(begin: 0.2, delay: 600.ms),
        const SizedBox(height: 28),
        Text(
          '🌟 Your manager has been informed. Keep up the great work!',
          textAlign: TextAlign.center,
          style: AppTheme.sora(14, color: Colors.white.withOpacity(0.6), height: 1.6),
        ).animate().fadeIn(delay: 900.ms),
      ],
    );
  }

  Widget _statRow(IconData icon, String label, String value) {
    return Row(
      children: [
        Icon(icon, color: AppTheme.accent, size: 20),
        const SizedBox(width: 12),
        Expanded(
          child: Text(label, style: AppTheme.sora(13, color: Colors.white.withOpacity(0.6))),
        ),
        Text(value, style: AppTheme.sora(16, weight: FontWeight.w700, color: Colors.white)),
      ],
    );
  }
}
