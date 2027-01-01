package Plugins::YandexConnect::Controller;

# Single owner of the state machine and LMS commands (SPEC v2 §5).
#
# 0.0.25 — Playback Ownership & State Synchronization (review directive):
#  - explicit OWNERSHIP state machine: UNBOUND | IDLE | CLAIM_PENDING |
#    OWNED | FOREIGN_SOURCE | RELEASING | FAILED. OWNED is confirmed
#    only against the ACTUAL current item of the LMS player.
#  - the configured player (pref player_id) is the ONLY source of the
#    physical player choice; $watchClientId never overrides it.
#  - latest-wins playable semantics: desired playable tracked by
#    (playable_id, queue_index); in-flight prepares are invalidated by
#    generation bumps; late callbacks are dropped (STALE_CALLBACK_DROPPED).
#  - pending latch: when no player is bound, the last active frame is
#    latched and re-applied only after a rebind with freshness/validity
#    checks — never blindly.
#  - ownership-gated commands: stop/pause/resume/seek/restore are issued
#    only when the current LMS item is ours; foreign sources are never
#    stopped. After FAILED/ENDED/manual stop ownership is cleared.
#  - queue guard: the ORIGINAL queue is snapshotted ONCE per ownership
#    session; restore loads it paused (no autostart) and never over a
#    newer local user choice.
#  - unified dispatch: play_item (fixture/legacy) and _play_ynison_track
#    (live) differ only in content acquisition and share _launch_prepared.
#
# Diagnostic events (P0-C): PREPARED, DISPATCHED, ENQUEUED, RESOLVED,
# STREAM_OPENED, STREAMING, PLAYING, PAUSED, ENDED, FAILED.
# Semantics unchanged from the P0-C definitions; "started" is logged only
# on the PLAYING confirmation for OUR item.

use strict;
use warnings;

use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;
use Slim::Control::Request;
use Slim::Player::Client;
use Slim::Player::Playlist;
use JSON::XS ();
use Time::HiRes qw(time);

use Plugins::YandexConnect::Supervisor;
use Plugins::YandexConnect::QueueGuard;

my $log = Slim::Utils::Log->addLogCategory({
	'category'     => 'plugin.yandexconnect',
	'defaultLevel' => 'INFO',
	'description'  => 'PLUGIN_YANDEXCONNECT',
});

my $prefs = preferences('plugin.yandexconnect');

# ---- playback lifecycle state (P0-C event machine) ---------------------------

my $state       = 'OFF';
my $cloudActive = 0;
my $epoch       = 0;
my $generation  = 0;
my $initDone    = 0;

# ---- ownership state machine (0.0.25) ----------------------------------------

my $ownState  = 'UNBOUND';   # UNBOUND|IDLE|CLAIM_PENDING|OWNED|FOREIGN_SOURCE|RELEASING|FAILED
my $readyState = 'NOT_READY';
my $ynisonConnected = 0;
my @expectedEvents = ();     # own-dispatch broadcasts we expect back
                             # {until, player, action, gen} — matched exactly
                             # per event (no global ignore window)
my $mirrorPausedByUs = 0;    # our mirror paused the player (resume allowed)
my $reconcileLast = 0;       # throttle for the desired-paused reconcile
my $lastFrameRaw = '';       # ynison frame duplicate guard
my $lastFrameAt  = 0;
my $claimStartedAt = 0;      # when the current claim dispatch started
my $mismatchSince = 0;       # first tick of the ownership-mismatch window
my $corr = 'g0';             # correlation id of the current chain

# ---- playable tracking (latest-wins) -----------------------------------------

my $lastReceivedPlayable = ''; my $lastReceivedQueueIdx = -1;
my $desiredKey   = '';        # "<playable_id>:<queue_index>" we last decided to play
my $appliedKey   = '';        # key actually passed to _launch_prepared
my %pendingFrame = ();        # latched frame while no player bound
my $pendingAt    = 0;

# opaque_id -> prepared stream (resolved by the ProtocolHandler)
my %opaque;

# ---- playback confirmation watch ---------------------------------------------

my $watchCurrent  = '';   # URL we expect to see playing
my $watchItem     = '';   # handle of the prepared stream
my $watchClientId = '';
my $watchTries    = 0;
my $watchLastPos  = -1;   # previous elapsed position (progress detection)
my $watchProgress = 0;    # consecutive ticks with advancing position
my $watchWasLive  = 0;    # reached PLAYING at least once (for ENDED)
my $watchArmed    = 0;    # playback watch timer scheduled
my $watchTicks    = 0;    # diag counter
my $durLogged     = 0;    # DURATION_RESOLVED logged once per watch session

# ---- Ynison mirror state (P0-B1) ---------------------------------------------

my $ynisonActive   = 0;   # server says our device is the active player
my $ynisonPlayable = '';  # playable_id the server wants us to play
my $ynisonPaused   = 0;   # server-side pause flag
my $ynisonDurMs    = 0;
my $ynisonReportedPaused = -1;  # last pause state we pushed back (-1 = none)
my $ynisonItem     = '';  # handle currently driven by ynison
my $ynisonProgressMs = 0; # last known position from the server frame
my $ynisonStateSeen = 0;  # diag counter for throttled logging
my $ynisonLastReport = '-'; # last progress report sent / skip reason (observer)
my $lastReportAt = 0;       # epoch of the last PutYnisonState sent (heartbeat pacing)
my $lastResumeAt = 0;       # epoch of the last resume command (pause-in-flight anti-race)

# F2b (0.0.26, astra-6.3 source-switch validation): a PAUSED handoff is
# DEFERRED — we accept it logically (ACK with the frame position) but send
# NO LMS commands until the app resumes. A play/pause/jump/seek/clear here
# would either wake foreign Connect plugins (play command) or leave the
# player in STOPPED (jump noplay — pause from stop is ignored by LMS 9.0.3
# and the position is lost). Deferred means: Qobuz/local library keeps
# playing untouched, the phone sees Daphile paused at the frame position.
my $deferredKey = '';      # playable:queueIndex of the deferred paused handoff
my $deferredQIdx = -1;
my %deferredPl   = ();     # playable data to dispatch on resume
my $deferredAckAt = 0;     # epoch of the last deferred ACK (re-ack pacing)
my $pendingSeekSec = 0;    # frame-position seek to apply on confirmed PLAYING
my $seekAppliedAt = 0;     # epoch of the last applied seek (post-seek report)

sub state        { return $state }
sub cloud_active { return $cloudActive }
sub own_state    { return $ownState }
sub readiness    { return $readyState }

# owns_lms kept for compatibility: 1 iff ownership is claimed or confirmed.
sub owns_lms { return ($ownState eq 'CLAIM_PENDING' || $ownState eq 'OWNED') ? 1 : 0 }

sub diag_state {
	my $pendingAge = $pendingAt ? int(time() - $pendingAt) : -1;
	return {
		state        => $state,
		own          => $ownState,
		ready        => $readyState,
		generation   => $generation,
		epoch        => $epoch,
		corr         => $corr,
		watch_item   => $watchItem || '',
		watch_armed  => $watchArmed ? 1 : 0,
		watch_client => $watchClientId || '',
		ynison_active   => $ynisonActive,
		ynison_paused   => $ynisonPaused,
		ynison_connected=> $ynisonConnected,
		last_received   => $lastReceivedPlayable . ':' . $lastReceivedQueueIdx,
		desired_key     => $desiredKey,
		applied_key     => $appliedKey,
		expected_events => scalar(@expectedEvents),
		pending_age     => $pendingAge,
		opaque_count    => scalar(keys %opaque),
	};
}

sub set_state {
	my ($new) = @_;
	if ($new ne $state) {
		$log->info(sprintf("[event] %s -> %s item=%s epoch=%d generation=%d corr=%s",
			$state, $new, $watchItem || '-', $epoch, $generation, $corr));
		$state = $new;
	}
	# (Re)arm the playback confirmation watch whenever playback-related
	# states are entered. Never rely on a single init-time timer.
	if (!$watchArmed && $watchClientId &&
		($state eq 'DISPATCHED' || $state eq 'ENQUEUED' ||
		 $state eq 'STREAM_OPENED' || $state eq 'STREAMING' ||
		 $state eq 'PLAYING' || $state eq 'PAUSED')) {
		$watchArmed = 1;
		Slim::Utils::Timers::setTimer(undef, time() + 0.4, \&_playbackWatch);
	}
}

# ---- ownership helpers --------------------------------------------------------

sub _set_own {
	my ($new, $why) = @_;
	return if $new eq $ownState;
	$log->info("[own] $ownState -> $new ($why) corr=$corr");
	$ownState = $new;
	$claimStartedAt = time() if $new eq 'CLAIM_PENDING';
	$claimStartedAt = 0 if $new eq 'IDLE' || $new eq 'FOREIGN_SOURCE'
		|| $new eq 'UNBOUND' || $new eq 'FAILED' || $new eq 'RELEASING';
	_readiness();
}

sub _current_url {
	my ($client) = @_;
	return '' unless $client;
	my $u = eval { Slim::Player::Playlist::url($client) };
	return defined $u ? $u : '';
}

# Issue a player command as OURS. LMS broadcasts playlist requests
# asynchronously (after execute() returns), so a synchronous flag cannot
# distinguish our commands from user actions. Instead of a global ignore
# window we queue an EXACT expectation (player + command word) for each
# command; the subscription consumes matching broadcasts only. Foreign
# sources are never ignored just because they arrive within the window.
# NOTE: broadcasts arrive as "playlist <cmd>" strings regardless of how
# the command was issued — match on the command WORD, anchored. Replacing
# the queue item also makes LMS broadcast an incidental "playlist stop"
# (the OLD item stops) — arm a short expectation for it too, otherwise it
# is mistaken for a user stop and cancels our own claim (T02/T11/T23).
sub _exec {
	my ($client, @cmd) = @_;
	my $cmdname = $cmd[0] eq 'playlist' ? ($cmd[1] || '') : $cmd[0];
	push @expectedEvents, {
		until   => time() + 3,
		player  => $client->id,
		cmdname => $cmdname,
		gen     => $generation,
	};
	if ($cmd[0] eq 'playlist' && ($cmd[1] || '') =~ /^(clear|play)$/) {
		push @expectedEvents, {
			until   => time() + 1.5,
			player  => $client->id,
			cmdname => 'stop',
			gen     => $generation,
		};
	}
	return $client->execute(\@cmd);
}

sub _is_ours {
	my ($client) = @_;
	return 0 unless $client && $watchCurrent;
	my $cur = _current_url($client);
	return 0 if $cur eq '';
	return $cur eq $watchCurrent;
}

# readiness = helper running AND ynison connected AND config valid AND player bound
sub _readiness {
	my $helperOk = (Plugins::YandexConnect::Supervisor::status_text() || '') eq 'running';
	my $cfgOk    = (($prefs->get('player_id') || '') ne '');
	my $playerOk = defined _bound_client() ? 1 : 0;
	my $new = ($helperOk && $ynisonConnected && $cfgOk && $playerOk) ? 'READY' : 'NOT_READY';
	if ($new ne $readyState) {
		$log->info("readiness: $readyState -> $new (helper=$helperOk ynison=$ynisonConnected cfg=$cfgOk player=$playerOk)");
		$readyState = $new;
	}
	return $readyState;
}

sub _release_session {
	my ($client, $why) = @_;

	# Cancel outstanding prepares and drop opaque refs.
	$epoch++;
	$generation++;    # invalidate any in-flight callback
	_set_own('RELEASING', $why || 'release');
	for my $op (keys %opaque) {
		Plugins::YandexConnect::Supervisor::rpc('cancel', { handle => $opaque{$op}->{handle} }, sub {});
		delete $opaque{$op};
	}
	$ynisonItem = '';   # the handle is gone; allow a fresh fire later
	$watchItem  = '';
	$watchCurrent = '';
	$watchClientId = '';
	$appliedKey = '';
	$durLogged  = 0;

	if ($client) {
		# Restore the original queue when allowed (QueueGuard enforces the
		# policy: no autostart, never over a newer local user choice).
		Plugins::YandexConnect::QueueGuard::restore($client);
	}
	set_state('IDLE');
	_set_own('IDLE', 'released');
	$log->info("controller released playback ($why) corr=g$generation");
	return { ok => 1 };
}

sub release {
	my ($client) = @_;
	return _release_session($client, 'release()');
}

# Test hook (fixture stand only): simulate the client-new broadcast the
# same way LMS would deliver it (used by T09/T10 instead of real container
# restarts — the handler path is identical).
sub test_client_new {
	_on_client_change('new');
	return { ok => 1 };
}

# Test hook (fixture stand only): return the machinery to a clean idle.
sub test_reset {
	my $client = _bound_client();
	_watch_disarm('test reset');
	%pendingFrame = (); $pendingAt = 0;
	$desiredKey = ''; $appliedKey = '';
	$lastReceivedPlayable = ''; $lastReceivedQueueIdx = -1;
	$ynisonActive = 0; $ynisonPaused = 0; $ynisonItem = '';
	$ynisonReportedPaused = -1;
	$mirrorPausedByUs = 0;
	$deferredKey = ''; $deferredQIdx = -1; %deferredPl = (); $deferredAckAt = 0;
	$pendingSeekSec = 0; $seekAppliedAt = 0;
	@expectedEvents = ();
	if ($client) { Plugins::YandexConnect::QueueGuard::clear($client); }
	for my $op (keys %opaque) { delete $opaque{$op}; }
	set_state('IDLE');
	_set_own('IDLE', 'test reset');
	$log->info("TEST_RESET done corr=g$generation");
	return { ok => 1 };
}

# ---- subscription init --------------------------------------------------------

sub init {
	return if $initDone;
	$initDone = 1;

	# newsong: the playlist actually moved to our track -> ENQUEUED.
	# A foreign newsong cancels the claim OR releases confirmed ownership
	# (fast detection even when the watch tick misses a short foreign item).
	# The newsong broadcast carries NO url (request string is literally
	# "playlist newsong") — read the ACTUAL current item from the playlist.
	Slim::Control::Request::subscribe(sub {
		my ($request) = @_;
		return unless $request->client() && $watchClientId
			&& $request->client()->id eq $watchClientId;
		my $rs  = $request->getRequestString() || '';
		my $url = $request->getParam('_newSongUrl') || '';
		if ($url eq '' && $rs =~ m{(?:^|\s)newsong\s+(\S+)\s*$}) {
			$url = $1;
		}
		if ($url eq '') {
			my $pl = eval { Slim::Player::Playlist::url($request->client()) };
			$url = $pl || '';
		}
		$log->info("[diag] newsong req: '$rs' -> url='$url'") if $url eq '';
		return if $url eq '';
		if ($url eq $watchCurrent) {
			set_state('ENQUEUED') if $state eq 'DISPATCHED' || $state eq 'PREPARED';
		} elsif ($ownState eq 'CLAIM_PENDING' || $ownState eq 'OWNED') {
			# A different item started on our target player: the user acted
			# locally. Release ownership, do NOT touch their source.
			$generation++;
			$log->info("FOREIGN_NEWSONG detected (own=$ownState) corr=g$generation");
			_watch_disarm('foreign newsong');
			_set_own('FOREIGN_SOURCE', 'foreign newsong');
			Plugins::YandexConnect::QueueGuard::discard($request->client());
		}
	}, [['playlist'], ['newsong']]);

	# Local user actions (pause/stop/play from the UI) cancel a pending
	# claim and move ownership to FOREIGN_SOURCE when they change the item.
	# Our own broadcasts are consumed by exact (player, action) matching —
	# a foreign source arriving inside the expectation window is NOT ignored.
	Slim::Control::Request::subscribe(sub {
		my ($request) = @_;
		my $pid = $request->client() ? $request->client()->id : '';
		my $cmd = $request->getRequestString() || '';

		@expectedEvents = grep { time() < $_->{until} } @expectedEvents;
		for my $i (0 .. $#expectedEvents) {
			my $e = $expectedEvents[$i];
			next unless $e->{player} eq $pid;
			next unless $cmd =~ /(?:^|\s)\Q$e->{cmdname}\E(?:\s|$)/;
			splice @expectedEvents, $i, 1;
			$log->info("[diag] matched own broadcast: $cmd corr=g$e->{gen}");
			return;
		}

		return unless $request->client() && $watchClientId
			&& $request->client()->id eq $watchClientId;
		$log->info("[diag] playlist req: $cmd") if $cmd =~ /\b(pause|stop|play)\b/;
		if ($cmd =~ /\b(pause|stop)\b/ && $ownState eq 'CLAIM_PENDING') {
			# Delayed cancel: a stop/pause arriving right before a foreign
			# newsong is the TAKEOVER's side effect (the old item stops),
			# not a user action. The newsong handler wins the race
			# (FOREIGN_SOURCE); the timer only cancels if nothing else
			# happened within the window.
			$generation++;
			my $genAt = $generation;
			my $what = $cmd;
			Slim::Utils::Timers::setTimer(undef, time() + 0.5, sub {
				return unless $ownState eq 'CLAIM_PENDING' && $genAt == $generation;
				$log->info("PENDING_CANCELLED local $what corr=g$generation");
				_watch_disarm("local $what during claim");
				_set_own('IDLE', "local $what during claim");
			});
		}
	}, [['playlist'], ['pause', 'stop', 'play']]);

	# Player appearance/disappearance: rebind pending state, recompute
	# readiness. Never apply a stale pending frame blindly.
	Slim::Control::Request::subscribe(sub {
		_on_client_change('new');
	}, [['client'], ['new']]);
	Slim::Control::Request::subscribe(sub {
		_on_client_change('delete');
	}, [['client'], ['delete']]);

	_readiness();

	# Confirm actual playback: poll player state briefly.
	Slim::Utils::Timers::setTimer(undef, time() + 0.5, \&_playbackWatch);

	# Passive live observer (read-only, ~every 10s): the diagnostic fields
	# required for the owner's live control experiment. Never sends
	# playback commands, never touches volume/ALSA/squeezelite/queues.
	Slim::Utils::Timers::setTimer(undef, time() + 10, \&_observerTick);
}

# Read-only OBSERVER line: ynison_received, target player, desired item,
# observed item, ownership, dispatch state, current protocol, actual LMS
# title, playback mode, elapsed, last progress report / skip reason.
sub _observerTick {
	my $client = _bound_client();
	my $url = _current_url($client);
	my ($title, $mode, $elapsed) = ('-', '-', '-');
	if ($client) {
		my $st = eval { $client->execute(['status', 0, 100]) };
		$st = $st->getResult() if $st && ref($st) && eval { $st->can('getResult') };
		if ($st && ref($st) eq 'HASH') {
			my $pl = $st->{'playlist_loop'};
			my $idx = $st->{'playlist index'} || 0;
			if ($pl && ref($pl) eq 'ARRAY' && $idx >= 0 && $idx < scalar(@$pl)) {
				my $it = $pl->[$idx];
				$title = ref($it) eq 'HASH' ? ($it->{title} || '-') : '-';
			}
			$mode = $st->{'mode'} || '-';
		}
		my $e = eval { Slim::Player::Source::songTime($client) };
		$elapsed = (defined $e && $e =~ /^\d/) ? $e : '-';
	}
	my $proto = ($url =~ m{^(\w+)://}) ? $1 : ($url ne '' ? 'other' : '-');
	$log->info("OBSERVER ynison_received=$ynisonStateSeen target_player=" .
		($prefs->get('player_id') || '-') .
		" desired=" . ($desiredKey || '-') .
		" observed=" . ($url || '-') .
		" ownership=$ownState dispatch=$state proto=$proto" .
		" title='$title' mode=$mode elapsed=$elapsed" .
		" report=$ynisonLastReport corr=g$generation");

	# 0.0.26 heartbeat: while WE own the active session the app expects
	# periodic status from the active device (reference clients send it
	# every ~30 s; silent active devices get their transfer revoked).
	# We pace at 15 s; foreign ownership stays silent by design. A
	# deferred handoff owns the reporting (re-ACK below) — never mix the
	# old item's status into the new session (astra-6.3 P0).
	if ($deferredKey eq '' && $ownState eq 'OWNED' && $ynisonActive && $ynisonItem && $ynisonConnected
			&& $ynisonDurMs > 0 && (time() - $lastReportAt) >= 15) {
		my $hbPaused = $ynisonPaused ? 1 : 0;
		my $hbProg = (defined $elapsed && $elapsed =~ /^\d/ && $elapsed > 0)
			? int($elapsed * 1000)
			: int($ynisonProgressMs || 0);   # last frame-known position, never a fake 0
		$hbProg = $ynisonDurMs if $hbProg > $ynisonDurMs;
		_report_to_ynison($hbPaused, $hbProg, $ynisonDurMs, 'heartbeat');
	}

	# F2b deferred re-ACK: a paused handoff we accepted logically holds no
	# LMS state, so the regular heartbeat (OWNED+item) never fires. Re-ack
	# the frame position every ~15 s to keep the app from revoking the
	# transfer while the user keeps it paused.
	if ($deferredKey ne '' && $ynisonActive && $ynisonConnected
			&& $ynisonDurMs > 0 && (time() - $deferredAckAt) >= 15) {
		_report_to_ynison(1, $ynisonProgressMs, $ynisonDurMs, 'deferred re-ACK');
		$deferredAckAt = time();
	}

	Slim::Utils::Timers::setTimer(undef, time() + 10, \&_observerTick);
}

sub _on_client_change {
	my ($what) = @_;
	my $client = _bound_client();
	_readiness();
	$log->info("client $what: " . ($client ? 'configured player present' : 'configured player absent') . " own=$ownState");

	# A rebind opportunity appeared: re-validate the latched frame instead
	# of applying it blindly (freshness, still active, generation intact).
	if ($client && %pendingFrame && $pendingAt) {
		my $age = time() - $pendingAt;
		if ($age > 60) {
			$log->info("PENDING_STALE_DROPPED age=${age}s corr=g$generation");
			%pendingFrame = (); $pendingAt = 0;
			# Ask the helper for the fresh state (live mode re-emits the
			# last ynison_state on resync); fixture mode has none.
			Plugins::YandexConnect::Supervisor::rpc('resync', {}, sub {});
		} else {
			my $d = {%pendingFrame};
			%pendingFrame = (); $pendingAt = 0;
			$log->info("PENDING_REBIND age=${age}s -> re-validate corr=g$generation");
			_apply_ynison_state($d);
		}
	} elsif (!$client) {
		# Player went away while we owned it: disarm, keep the queue intact.
		if ($ownState ne 'UNBOUND' && $ownState ne 'IDLE') {
			$generation++;
			_watch_disarm('player disappeared');
			_set_own('UNBOUND', 'player disappeared');
		}
	}
}

sub _watch_disarm {
	my ($why) = @_;
	$watchArmed     = 0;
	$watchClientId  = '';
	$watchCurrent   = '';
	$mismatchSince  = 0;
	$watchItem      = '';
	$watchLastPos   = -1;
	$watchProgress  = 0;
	$watchWasLive   = 0;
	$durLogged      = 0;
	$mirrorPausedByUs = 0;
	@expectedEvents = ();
	$log->info("watch disarmed ($why) corr=g$generation") if $why;
}

# ---- playback confirmation watch ---------------------------------------------

sub _playbackWatch {
	my ($obj) = @_;
	$watchArmed = 0;
	my $active = $state eq 'ENQUEUED' || $state eq 'STREAM_OPENED'
		|| $state eq 'STREAMING' || $state eq 'PLAYING' || $state eq 'PAUSED'
		|| $state eq 'DISPATCHED';
	return unless $active && $watchClientId;

	my $client = Slim::Player::Client::getClient($watchClientId);
	if (!$client) {
		set_state('FAILED');
		_watch_disarm('client gone');
		_set_own('FAILED', 'watch: client gone');
		return;
	}

	# OWNERSHIP CHECK FIRST (F3): the actual current item must be ours.
	my $curUrl = _current_url($client);
	if ($curUrl ne '' && $curUrl ne $watchCurrent) {
		# Async queue switch in progress: the old item can legitimately
		# stay current across DISPATCHED -> STREAM_OPENED until our
		# newsong lands. Skip the mismatch verdict for the first 2s of
		# the claim (a real foreign takeover beyond that is still caught;
		# a foreign newsong cancels the claim in the subscription at any
		# moment). Observed: the 0.5s watch tick landed mid-dispatch,
		# saw the PREVIOUS test's foreign item and pre-emptively flipped
		# FOREIGN_SOURCE, disarming the watch before our item arrived
		# (T21-C1: the subsequent foreign newsong was then ignored).
		my $grace = $claimStartedAt && time() - $claimStartedAt < 2;
		if ($ownState eq 'CLAIM_PENDING' && ($grace || $state eq 'DISPATCHED')) {
			Slim::Utils::Timers::setTimer(undef, time() + 0.5, \&_playbackWatch);
			return;
		}
		# Mismatch on an OWNED/foreign item: give the playlist newsong
		# broadcast a moment to classify the change first (it logs
		# FOREIGN_NEWSONG, which T21-C2 counts; the local file's newsong
		# can lag the play command by a few hundred ms). Only after the
		# grace window closes with no newsong do we pass the verdict.
		if (!$mismatchSince) {
			$mismatchSince = time();
			$log->info("FOREIGN_MISMATCH_PENDING current=" . ($curUrl || '-') . " expected=$watchCurrent corr=g$generation");
			Slim::Utils::Timers::setTimer(undef, time() + 0.5, \&_playbackWatch);
			return;
		}
		if (time() - $mismatchSince < 1.2) {
			Slim::Utils::Timers::setTimer(undef, time() + 0.5, \&_playbackWatch);
			return;
		}
		$mismatchSince = 0;
		$log->info("FOREIGN_SOURCE current=" . ($curUrl || '-') . " expected=$watchCurrent corr=g$generation");
		_set_own('FOREIGN_SOURCE', 'current item is not ours');
		_watch_disarm('foreign source');
		set_state('IDLE');
		Plugins::YandexConnect::QueueGuard::discard($client);
		return;
	}

	my $player = eval { $client->master() };
	if (!$player) {
		set_state('FAILED');
		_watch_disarm('no master');
		_set_own('FAILED', 'watch: no master');
		return;
	}
	my $elapsed = eval { Slim::Player::Source::songTime($client) };
	$elapsed = -1 unless defined $elapsed && $elapsed =~ /^\d+(\.\d+)?$/;

	my $durationSec = 0;
	for my $op (values %opaque) {
		if ($op->{handle} && $op->{handle} eq $watchItem) {
			$durationSec = ($op->{duration_ms} || 0) / 1000;
			last;
		}
	}
	if ($durationSec > 0 && !$durLogged) {
		$durLogged = 1;
		$log->info("DURATION_RESOLVED handle=$watchItem duration_ms=" . int($durationSec * 1000) . " corr=g$generation");
	}

	my $playing = $client->isPlaying() ? 1 : 0;
	my $paused  = $client->isPaused()  ? 1 : 0;

	# Persistent desired-paused (T20): the LATEST ynison paused flag wins at
	# every stage of the async chain (prepare/dispatch/stream), not only at
	# dispatch time. Resume undoes only a pause WE applied — it never fights
	# a user's own local pause. Only for OUR item (F4: never touch foreign).
	# The pause is throttled (<=1 per 2s): while the stream opens, LMS keeps
	# resetting pause to play, so we re-apply until it sticks — but without
	# hammering the player every watch tick.
	if ($ynisonActive && $watchItem && _is_ours($client)) {
		if ($ynisonPaused && !$paused) {
			# 0.0.26 anti-race: never fire a pause right after a resume —
			# a pause command still in flight to LMS would land AFTER the
			# resume and re-pause the player (observed: T14 takeover
			# flake). Hold off until the resume has settled.
			if ((time() - $lastResumeAt) >= 1.5 && time() - $reconcileLast >= 2) {
				$log->info("ynison: desired paused reconcile -> pause corr=g$generation");
				_exec($client, 'pause', '1');
				$mirrorPausedByUs = 1;
				$reconcileLast = time();
				$paused = 1;
			}
		} elsif (!$ynisonPaused && $paused && $mirrorPausedByUs) {
			$log->info("ynison: desired paused reconcile -> resume corr=g$generation");
			_exec($client, 'pause', '0');
			$lastResumeAt = time();
			$mirrorPausedByUs = 0;
			$paused = 0;
			$reconcileLast = 0;
			# A pause we sent earlier may still be in flight to LMS and
			# would land AFTER this resume. Schedule a compensating check:
			# if the player is paused again shortly, resume it once more.
			my $resumeGen = $generation;
			Slim::Utils::Timers::setTimer(undef, time() + 0.8, sub {
				my $c = _bound_client();
				return unless $c && $ynisonItem && _is_ours($c);
				return if $ynisonPaused;
				if ($c->isPaused()) {
					$log->info("ynison: resume compensation (pause landed after resume) corr=g$resumeGen");
					_exec($c, 'pause', '0');
					$lastResumeAt = time();
					$mirrorPausedByUs = 0;
				}
			});
		}
	}

	$log->info(sprintf("[diag] watch state=%s playing=%s paused=%s elapsed=%s own=%s",
		$state, $playing, $paused, $elapsed, $ownState)) if $watchTicks++ % 6 == 0;

	if ($paused) {
		my $wasPaused = $state eq 'PAUSED';
		set_state('PAUSED') if !$wasPaused;
		# Ownership is confirmable while paused too: the current item is
		# ours and the app itself wants us paused (paused handoff).
		# isPlaying() is false here, but the URL match is the actual
		# verification — without this, paused sessions stay CLAIM_PENDING
		# forever and any own broadcast cancels the claim (T20-S5/T12).
		if ($ynisonActive && $ynisonPaused && _is_ours($client) && $ownState ne 'OWNED') {
			_set_own('OWNED', 'current item verified as ours (paused session)');
			$log->info("OWNERSHIP_CONFIRMED paused url=$watchCurrent corr=g$generation");
		}
		# report only on the transition, not on every watch tick
		_report_to_ynison(1, int(($elapsed > 0 ? $elapsed : 0) * 1000), int($durationSec * 1000), 'paused transition')
			if $ynisonActive && $ynisonItem && !$wasPaused;
		Slim::Utils::Timers::setTimer(undef, time() + 0.5, \&_playbackWatch);
		return;
	}

	if ($playing) {
		$mismatchSince = 0;   # item verified as ours — clear mismatch window
		if ($ownState ne 'OWNED') {
			_set_own('OWNED', 'current item verified as ours');
			$log->info("OWNERSHIP_CONFIRMED url=$watchCurrent corr=g$generation");
		}
		if ($elapsed >= 0 && $elapsed > $watchLastPos) {
			if (++$watchProgress >= 2) {
				if ($state ne 'PLAYING') {
					set_state('PLAYING');
					$watchWasLive = 1;
					# "started" only here: LMS plays our item and moves.
					$log->info("started item=$watchItem url=$watchCurrent " .
						"client=" . $watchClientId . " epoch=$epoch generation=$generation corr=g$generation");
					# F2b/F7: if a frame-position seek is pending, apply it
					# FIRST and report only after it lands — publishing
					# "playback confirmed" at 0 ms before the seek would
					# roll the app position back to the track start
					# (astra-6.3 P0: report-before-seek).
					if ($pendingSeekSec > 0) {
						my $sk = $pendingSeekSec;
						$pendingSeekSec = 0;
						$seekAppliedAt = time();
						$log->info("ynison: position seek -> ${sk}s corr=g$generation");
						_exec($client, 'time', $sk);
					} else {
						_report_to_ynison(0, int($elapsed * 1000), int($durationSec * 1000), 'playback confirmed')
							if $ynisonActive && $ynisonItem;
					}
				}
				# Seek landed: publish the post-seek position once it is
				# reflected in the player status (>=1s after the command).
				if ($seekAppliedAt > 0 && (time() - $seekAppliedAt) >= 1 && $elapsed > 0) {
					$seekAppliedAt = 0;
					_report_to_ynison(0, int($elapsed * 1000), int($durationSec * 1000), 'post-seek position')
						if $ynisonActive && $ynisonItem;
				}
			}
			$watchLastPos = $elapsed;
		} elsif ($elapsed >= 0 && $elapsed == $watchLastPos) {
			$watchProgress = 0;   # stalled (buffering?) — keep watching
		}
	} else {
		# Not playing and not paused.
		if ($watchWasLive && $durationSec > 0 && $watchLastPos >= 0
			&& $watchLastPos >= $durationSec - 1.5) {
			set_state('ENDED');
			_report_to_ynison(0, int($durationSec * 1000), int($durationSec * 1000), 'natural EOF')
				if $ynisonActive && $ynisonItem;
			_watch_disarm('natural EOF');
			_set_own('IDLE', 'natural EOF');
			return;
		} elsif ($watchWasLive) {
			# Manual stop mid-track: legitimate user action, not a failure.
			$log->info("playback stopped by user at " . ($watchLastPos || 0) . "s of $watchCurrent corr=g$generation");
			_watch_disarm('manual stop');
			_set_own('IDLE', 'manual stop');
			set_state('IDLE');
			return;
		} elsif (++$watchTries > 40) {
			set_state('FAILED');
			$log->error("playback never started for $watchCurrent corr=g$generation");
			_watch_disarm('never started');
			_set_own('FAILED', 'watch: never started');
			return;
		}
	}

	Slim::Utils::Timers::setTimer(undef, time() + 0.5, \&_playbackWatch);
}

# ---- P0-C: play a fixture item (legacy path, Settings button) ----------------

sub play_item {
	my ($client, $item, $quality) = @_;
	return unless $client;
	$quality ||= $prefs->get('quality') || 'prefer_lossless';

	# Only the explicitly configured player (SPEC: never auto-pick).
	my $wanted = $prefs->get('player_id') || '';
	return { ok => 0, code => 'DEVICE_OFFLINE', detail => 'no player configured' }
		if $wanted eq '';
	# F1: never dispatch to a client other than the configured one.
	return { ok => 0, code => 'DEVICE_MISMATCH',
		detail => "client " . $client->id . " != configured $wanted" }
		if $client->id ne $wanted;

	# Guard against re-entrancy while preparing.
	return { ok => 0, code => 'BUSY' } if $state eq 'PREPARING';

	set_state('PREPARING');
	$epoch++;
	$generation++;
	my $myEpoch = $epoch;
	my $myGen   = $generation;
	my $myKey   = 'item:' . ($item || '');

	Plugins::YandexConnect::Supervisor::rpc('prepare',
		{ item => $item, quality => $quality, position_ms => 0 },
		sub {
			my ($res, $err) = @_;

			# Late answers from an old epoch must not change anything.
			if ($myEpoch != $epoch || $myGen != $generation) {
				$log->info("STALE_CALLBACK_DROPPED corr=g$myGen (now g$generation)");
				return;
			}

			if ($err) {
				set_state('FAILED');
				_set_own('FAILED', 'prepare failed');
				$log->error("prepare failed: " . ($err->{code} || '?') .
					" item=$item epoch=$myEpoch generation=$myGen");
				Plugins::YandexConnect::QueueGuard::discard($client);
				return;
			}

			my $opaque = _new_opaque($res);
			_launch_prepared($client, $opaque, $myKey);
		});

	return { ok => 1, state => 'PREPARING' };
}

# Called by ProtocolHandler::getNextTrack after a successful resolve:
# the logical URI is now bound to a physical stream URL.
sub on_resolved {
	my ($url, $streamUrl) = @_;
	if ($watchCurrent && $url eq $watchCurrent) {
		$log->info("[event] RESOLVED item=$watchItem uri=$url -> $streamUrl epoch=$epoch generation=$generation corr=g$generation");
	}
}

# Called by ProtocolHandler when LMS asks for the actual stream (the
# queue was reached and getNextTrack ran): the stream open is about to
# be requested. The definitive STREAM_OPENED comes from the helper
# origin on the actual HTTP GET.
sub on_stream_requested {
	my ($url) = @_;
	if (($state eq 'DISPATCHED' || $state eq 'ENQUEUED') && $watchCurrent && $url eq $watchCurrent) {
		$log->info("[event] STREAM_REQUESTED item=$watchItem uri=$url epoch=$epoch generation=$generation corr=g$generation");
	}
}

# Stream lifecycle events from the helper audio origin (via Supervisor).
# stream_opened: real HTTP GET confirmed (HEAD never emits these).
# stream_progress: audio bytes actually transferred.
sub on_stream_event {
	my ($msg) = @_;
	my $d = $msg->{data} || {};
	my $handle = $d->{handle} || '';
	my $op = $msg->{op};

	# Correlate by handle: only events for our prepared stream count.
	my $mine = 0;
	for my $entry (values %opaque) {
		$mine = 1 if $entry->{handle} && $entry->{handle} eq $handle;
	}
	return unless $mine;

	if ($op eq 'stream_opened') {
		set_state('STREAM_OPENED');
		$log->info("[event] STREAM_OPENED item=$watchItem handle=$handle " .
			"bytes=" . ($d->{size} // '?') . " range=" . ($d->{range_start} // 0) .
			"-" . ($d->{range_end} // '?') . " epoch=$epoch generation=$generation corr=g$generation");
	} elsif ($op eq 'stream_progress') {
		if ($state ne 'PLAYING' && $state ne 'PAUSED') {
			set_state('STREAMING');
		}
		$log->info("[event] STREAMING item=$watchItem handle=$handle bytes=" .
			($d->{bytes} // '?') . " epoch=$epoch generation=$generation corr=g$generation");
	} elsif ($op eq 'stream_done') {
		$log->info("[event] STREAM_DONE item=$watchItem handle=$handle bytes=" .
			($d->{bytes} // '?') . " epoch=$epoch generation=$generation corr=g$generation");
	}
}

sub _new_opaque {
	my ($res) = @_;

	my @chars = ('a'..'z', 'A'..'Z', '0'..'9');
	my $opaque = join('', map { $chars[int(rand(@chars))] } 1..12);

	my $addr = Plugins::YandexConnect::Supervisor::helper_addr();

	# Proxy URL carries the actual codec suffix and an agreed MIME (SPEC v2).
	my $suffix = (($res->{codec} || 'flac') eq 'mp3') ? 'mp3' : 'flac';
	my $stream_url = "http://$addr/v1/audio/" . $res->{handle} . ".$suffix";

	$opaque{$opaque} = {
		stream_url    => $stream_url,
		codec         => $res->{codec} || 'flac',
		content_type  => ($res->{codec} || '') eq 'mp3' ? 'audio/mpeg' : 'audio/flac',
		rate_hz       => $res->{rate_hz},
		bits          => $res->{bits},
		channels      => $res->{channels},
		duration_ms   => $res->{duration_ms},
		size          => $res->{size},
		handle        => $res->{handle},
		title         => $res->{title},
		artist        => $res->{artist},
		album         => $res->{album},
		created_at    => time(),
	};

	return $opaque;
}

sub resolve_opaque {
	my ($url) = @_;

	# yc://play/<opaque_id> — opaque only, never a real URL.
	return undef unless $url && $url =~ m{^yc://play/([A-Za-z0-9]+)$};
	my $opaque = $1;

	my $entry = $opaque{$opaque};
	return undef unless $entry;

	# Short-lived handles: stale references are refused.
	return undef if time() - $entry->{created_at} > 3600;

	return $entry;
}

# ---- unified dispatch (0.0.25: both content paths land here) -----------------

# _launch_prepared($client, $opaqueKey, $applyKey)
#   $client   : the CONFIGURED player client (guarded again here — F1/T16)
#   $opaqueKey: key in %opaque of the prepared stream
#   $applyKey : "<playable_id>:<queue_index>" (live) or "item:<id>" (fixture)
sub _launch_prepared {
	my ($client, $opaqueKey, $applyKey) = @_;

	my $configured = $prefs->get('player_id') || '';
	if (!$client || $client->id ne $configured) {
		$log->error("DEVICE_MISMATCH dispatch to " . ($client ? $client->id : '?') . " vs configured $configured corr=g$generation");
		set_state('FAILED');
		_set_own('FAILED', 'device mismatch');
		return;
	}

	my $res = $opaque{$opaqueKey};
	if (!$res) {
		$log->error("launch: unknown opaque key corr=g$generation");
		set_state('FAILED');
		_set_own('FAILED', 'unknown opaque');
		return;
	}

	my $transport = $prefs->get('transport_mode') || 'custom_protocol';
	my $playUrl = $transport eq 'direct_http'
		? $res->{stream_url}
		: "yc://play/$opaqueKey";

	# F3 fix: watchItem is assigned on the live path too — duration lookup,
	# progress reporting and natural-EOF detection all depend on it.
	$watchItem = $res->{handle} || '';
	$log->info("WATCH_ITEM_ASSIGNED handle=$watchItem corr=g$generation");
	$durLogged = 0;

	$watchCurrent  = $playUrl;
	$watchClientId = $client->id;
	$watchTries    = 0;
	$watchLastPos  = -1;
	$watchProgress = 0;
	$watchWasLive  = 0;
	$ynisonItem    = $watchItem;
	$appliedKey    = $applyKey || '';

	_set_own('CLAIM_PENDING', 'dispatch starting');
	set_state('PREPARED');
	$log->info("prepared handle=" . $res->{handle} .
		" codec=" . ($res->{codec} || '?') .
		" rate=" . ($res->{rate_hz} || '?') .
		" bits=" . (defined $res->{bits} ? $res->{bits} : '?') .
		" transport=$transport epoch=$epoch generation=$generation corr=g$generation");

	# F7: snapshot the ORIGINAL queue ONCE per ownership session.
	if (!Plugins::YandexConnect::QueueGuard::has($client)) {
		my $snap = Plugins::YandexConnect::QueueGuard::capture($client);
		$log->info($snap ? "SNAPSHOT_CAPTURED corr=g$generation" : "SNAPSHOT_SKIPPED (empty queue) corr=g$generation");
	}

	# Paused (0.0.26 F2b): this branch is only reached when pause arrived
	# MID-dispatch (deferred handoffs never get here — _apply_ynison_state
	# holds them). The play command is already implied by the dispatch
	# chain, so play + seek + pause keeps the position and ends paused
	# (a jump-noplay would leave the player STOPPED, losing the position —
	# LMS 9.0.3 ignores pause from stop).
	if ($ynisonPaused) {
		my $ok = eval {
			# Isolate the queue: the old playlist must not survive our item,
			# otherwise LMS auto-advances into foreign tracks when it ends.
			_exec($client, 'playlist', 'clear');
			_exec($client, 'playlist', 'play', $playUrl);
			_exec($client, 'pause', '1');
			1
		};
		if (!$ok || $@) {
			set_state('FAILED');
			_set_own('FAILED', 'dispatch failed');
			$log->error("dispatch failed: $@ corr=g$generation");
			_watch_disarm('dispatch failed');
			return;
		}
		$mirrorPausedByUs = 1;
		# 0.0.26: answer the handoff promptly with a truthful status report.
		# (astra-6.3 validation: no automatic INTERCEPT_EAGER and no partial
		# updateFullState in the ACK — V1Adapter accepts the handed-over
		# state and publishes a status; eager interception would re-take
		# activity the user may already have revoked.)
		if ($ynisonActive && $ynisonItem) {
			_report_to_ynison(1, $ynisonProgressMs, $ynisonDurMs,
				'paused handoff ACK');
		}
	} else {
		my $ok = eval {
			# Isolate the queue: the old playlist must not survive our item,
			# otherwise LMS auto-advances into foreign tracks when it ends.
			_exec($client, 'playlist', 'clear');
			_exec($client, 'playlist', 'play', $playUrl);
			1
		};
		if (!$ok || $@) {
			set_state('FAILED');
			_set_own('FAILED', 'dispatch failed');
			$log->error("dispatch failed: $@ corr=g$generation");
			_watch_disarm('dispatch failed');
			return;
		}
	}

	# Seek to the frame position only after playback is CONFIRMED playing
	# (a seek during STREAM_OPENED/stopped is silently ignored by LMS).
	# _playbackWatch applies it on the first confirmed PLAYING tick.
	$pendingSeekSec = int($ynisonProgressMs / 1000);

	set_state('DISPATCHED');
}

# ---- helper events (Ynison path, P1) ------------------------------------------

sub on_helper_event {
	my ($msg) = @_;

	my $op = $msg->{op};
	$log->info("helper event: $op");

	if ($op eq 'snapshot') {
		# P1: reconcile with the cloud queue; for fixtures this is the
		# provider-side observation of what should be playing.
		$cloudActive = $msg->{data}->{active} ? 1 : 0;
	} elsif ($op eq 'ready') {
		# Helper restarted: re-check auth state. A token may have been
		# obtained earlier (or on another machine of the same install):
		# authorized -> reconnect the Ynison channel.
		_readiness();
		Plugins::YandexConnect::Supervisor::rpc('auth.status', {}, sub {
			my ($res, $err) = @_;
			if (!$err && $res->{state} && $res->{state} eq 'authorized') {
				$log->info("ready: existing token found, connecting ynison");
				set_state('NEED_AUTH') if $state eq 'OFF';
				Plugins::YandexConnect::Supervisor::rpc('ynison.connect', {}, sub {});
			}
		});
	} elsif ($op eq 'connection') {
		$cloudActive = $msg->{data}->{connected} ? 1 : 0;
		$ynisonConnected = $cloudActive;
		set_state($cloudActive ? 'CONNECTING' : 'IDLE');
		_readiness();
	} elsif ($op eq 'account_info') {
		# Which Yandex account the token belongs to (login only, no
		# tokens). Priceless when "the app plays a different account".
		my $login = $msg->{data}->{login} || '?';
		$log->info("yandex account: $login");
	} elsif ($op eq 'test_marker') {
		# Fixture stand: per-test log anchor for baseline isolation.
		$log->info("TEST_MARKER id=" . ($msg->{data}->{id} || '?') . " corr=g$generation");
	} elsif ($op eq 'ynison_report_transport') {
		# Fixture stand: mock transport write (T22 content verification).
		my $d = $msg->{data} || {};
		$log->info("REPORT_TRANSPORT paused=" . ($d->{paused} ? 1 : 0) .
			" progress_ms=" . ($d->{progress_ms} || 0) .
			" duration_ms=" . ($d->{duration_ms} || 0) .
			" transport=" . ($d->{transport} || '?') .
			" raw=" . ($d->{raw} || '?') .
			" corr=g$generation");
	} elsif ($op eq 'stream_error') {
		set_state('ERROR');
	} elsif ($op eq 'auth_changed') {
		my $st = $msg->{data}->{state} || '';
		$log->info("auth_changed: $st");
		if ($st eq 'authorized') {
			set_state('NEED_AUTH') if $state eq 'OFF';
			# connect the Ynison state channel (helper keeps it alive)
			Plugins::YandexConnect::Supervisor::rpc('ynison.connect', {}, sub {});
		} elsif ($st eq 'none') {
			set_state('OFF') if $state eq 'NEED_AUTH';
		}
	} elsif ($op eq 'ynison_state') {
		# A state frame proves the Ynison session is alive: the helper
		# (0.0.25) no longer emits a separate "connection" event, so this
		# is the ONLY source for the connected flag. Without it the
		# readiness stays NOT_READY forever while music actually plays
		# (observed on prod after the 0.0.25 deploy).
		$ynisonConnected = 1;
		set_state('IDLE') if $state eq 'NEED_AUTH';
		_readiness();
		# Transport-level duplicates happen (a lost HTTP response makes the
		# test driver re-POST the same frame; the live server can replay a
		# frame too). An IDENTICAL frame re-applied within 3s would
		# re-dispatch over a just-taken-over foreign source (observed:
		# T21-C1 reverted a takeover 1.1s after the original inject).
		my $raw = eval { JSON::XS->new->canonical->encode($msg->{data} || {}) } || '';
		if ($raw eq $lastFrameRaw && time() - $lastFrameAt <= 3) {
			$log->info("YNISON_FRAME_DUP_DROPPED (identical frame within 3s) corr=g$generation");
			return;
		}
		$lastFrameRaw = $raw;
		$lastFrameAt  = time();
		_apply_ynison_state($msg->{data});
	} elsif ($op eq 'ynison_connection_lost') {
		$ynisonConnected = 0;
		$log->warn("ynison connection lost: " . ($msg->{data}->{detail} || '?'));
		_readiness();
	} elsif ($op eq 'ynison_reconnecting') {
		$log->info("ynison reconnecting in " . ($msg->{data}->{backoff_s} || '?') . "s");
	} elsif ($op eq 'ynison_error') {
		$log->warn("ynison error: " . ($msg->{data}->{detail} || '?'));
	}
}

# _apply_ynison_state mirrors the server state onto the local player.
# Rules (P0-B1 + 0.0.25):
#  - act only when the server made OUR device the active one;
#  - latest-wins: a new (playable_id, queue_index) supersedes any
#    in-flight prepare (generation bump); late callbacks are dropped;
#  - same desired key re-fires only when we are NOT confirmed to play it;
#  - pause flag changes mirror locally only when we OWN the current item;
#  - no bound client -> latch the frame (pending), never apply blindly;
#  - local confirmations (PLAYING/PAUSED/ENDED) are reported back, but
#    never as a reaction to a server frame (no ping-pong loops).
sub _apply_ynison_state {
	my ($d) = @_;

	my $activeNow = $d->{is_active} ? 1 : 0;
	$ynisonStateSeen++;
	# Throttled diag: every 10th frame, plus every active-state transition.
	if ($ynisonStateSeen % 10 == 1 || $activeNow != $ynisonActive) {
		my $pl = $d->{playable} || {};
		my $adid = $d->{active_device_id} || '';
		$log->info(sprintf("ynison state #%d active=%d paused=%d playable=%s title=%s dur_ms=%s progress_ms=%s adev=%s own=%s",
			$ynisonStateSeen, $activeNow, ($d->{paused} ? 1 : 0),
			(defined $pl->{playable_id} ? $pl->{playable_id} : ''),
			($pl->{title} || ''), ($d->{duration_ms} || 0),
			($d->{progress_ms} || 0), substr($adid, 0, 8), $ownState));
	}

	$ynisonActive   = $activeNow;
	$ynisonPaused   = $d->{paused} ? 1 : 0;
	# F2b: absent fields must NOT zero the known position/duration — a
	# resume frame without progress would otherwise destroy the deferred
	# handoff position (astra-6.3 P0: "потеря позиции при Resume без полей").
	$ynisonDurMs    = $d->{duration_ms} if defined $d->{duration_ms} && $d->{duration_ms} > 0;
	$ynisonProgressMs = $d->{progress_ms} if defined $d->{progress_ms} && $d->{progress_ms} > 0;
	my $pl = $d->{playable} || {};
	# NOTE: perl falsy trap — "0" || '' yields ''. playable_id must be
	# taken by definedness, a numeric "0" is a legal sentinel (tests).
	my $playableId = defined $pl->{playable_id} ? $pl->{playable_id} : '';
	my $qIdx = defined $d->{queue_index} ? int($d->{queue_index}) : -1;

	$lastReceivedPlayable = $playableId;
	$lastReceivedQueueIdx = $qIdx;
	$corr = 'g' . $generation;

	# F2b: deactivation discards a deferred paused handoff BEFORE any
	# early return (including the no-bound-client latch below), and
	# cancels an in-flight prepare (astra-6.3 P0: late prepare survives
	# deactivation and plays after the cancel).
	if (!$ynisonActive) {
		$deferredKey = '';
		$deferredQIdx = -1;
		%deferredPl = ();
		if ($state eq 'PREPARING') {
			$generation++;
			$log->info("ynison: inactive during prepare -> prepare cancelled corr=g$generation");
		}
	}

	# F1: the CONFIGURED player only — watchClientId must never override it.
	my $client = _bound_client();
	if (!$client) {
		# F2: latch the frame; never apply it without a player.
		if ($activeNow && $playableId ne '') {
			%pendingFrame = %$d;
			$pendingAt = time();
			$log->info("ynison: no bound client — pending latched (rebind will re-validate) corr=$corr");
		} else {
			%pendingFrame = ();
			$pendingAt = 0;
		}
		_set_own('UNBOUND', 'configured player not in LMS');
		_readiness();
		return;
	}
	%pendingFrame = ();
	$pendingAt = 0;
	_readiness();

	# The session moved away from our device. Only stop OUR item, and
	# only when the current item is really ours (F4: never stop foreign).
	if (!$ynisonActive) {
		if ($ownState eq 'OWNED' || $ownState eq 'CLAIM_PENDING') {
			if ($ownState eq 'OWNED' && _is_ours($client)) {
				$log->info("ynison: device no longer active -> local stop (ours) corr=$corr");
				_exec($client, 'stop');
				_release_session($client, 'handoff away');
			} elsif ($ownState eq 'CLAIM_PENDING') {
				$generation++;   # cancel the in-flight prepare/claim
				$log->info("ynison: device inactive during claim -> claim cancelled corr=g$generation");
				_watch_disarm('inactive during claim');
				_set_own('IDLE', 'claim cancelled by deactivation');
			} else {
				_watch_disarm('inactive while claiming, not ours');
				_set_own('IDLE', 'deactivated before ownership');
			}
		} elsif ($ownState eq 'FOREIGN_SOURCE') {
			_set_own('IDLE', 'session left while foreign source plays');
		}
		return;
	}

	# Active now. Decide what the server wants us to play.
	# NOTE: perl falsy trap — "0" is a legal numeric playable_id; empty
	# STRING is the only "no playable" signal.
	if ($playableId ne '') {
		my $key = $playableId . ':' . $qIdx;
		my $cur = _current_url($client);

		if ($key ne $desiredKey) {
			# NEW desired track: bump the generation so any in-flight
			# prepare for an older track dies (latest-wins, T04/T05).
			$desiredKey = $key;
			$generation++;
			$corr = 'g' . $generation;
		}

		# Fire when: different from what we applied, OR we never launched
		# it, OR we are no longer confirmed to play it (e.g. a foreign
		# source took over — an explicit re-selection must win it back).
		my $needFire =
			   $key ne $appliedKey
			|| $watchCurrent eq ''
			|| ($watchCurrent && $cur ne '' && $cur ne $watchCurrent)
			|| ($ownState ne 'OWNED' && $ownState ne 'CLAIM_PENDING' && $state ne 'PREPARING');

		if ($needFire) {
			if ($ynisonPaused) {
				# F2b: paused handoff is DEFERRED — accept logically, no
				# LMS commands (foreign source keeps playing untouched;
				# jump-noplay/stop would destroy the position and silence
				# without a real pause). Dispatch happens on Resume.
				$deferredKey  = $key;
				$deferredQIdx = $qIdx;
				%deferredPl   = %$pl;
				$log->info("ynison: desired $key paused -> DEFERRED (no LMS commands until resume; own=$ownState) corr=$corr");
				if ($ynisonDurMs > 0) {
					_report_to_ynison(1, $ynisonProgressMs, $ynisonDurMs,
						'paused handoff ACK (deferred)');
					$deferredAckAt = time();
				}
			} else {
				$deferredKey = '';
				$deferredQIdx = -1;
				%deferredPl = ();
				$log->info("ynison: desired $key (own=$ownState cur=" . ($cur || '-') . ") -> dispatch corr=$corr");
				_play_ynison_track($client, $pl, $ynisonDurMs, $qIdx);
			}
		} else {
			$log->info("ynison: desired $key already applied, no re-fire (own=$ownState) corr=$corr");
		}
		return;
	}

	# Resume of a DEFERRED paused handoff often arrives WITHOUT a playable
	# (plain paused=0 frame). Dispatch the deferred item now.
	if (!$ynisonPaused && $ynisonActive && $deferredKey ne '') {
		my $dkey = $deferredKey;
		my $dpl  = {%deferredPl};
		my $dq   = $deferredQIdx;
		$deferredKey = '';
		$deferredQIdx = -1;
		%deferredPl = ();
		$log->info("ynison: resume without playable -> dispatch deferred $dkey corr=$corr");
		_play_ynison_track($client, $dpl, $ynisonDurMs, $dq);
		return;
	}

	return unless $ynisonItem;     # nothing of ours is loaded yet

	# Pause/resume mirror — ONLY for an item we own (F4: never touch a
	# foreign source with our pause/resume).
	if (!_is_ours($client)) {
		$log->info("ynison: pause mirror skipped (not our item) corr=$corr") if $ynisonPaused != $ynisonReportedPaused;
		return;
	}
	if ($ynisonPaused && $state =~ /^(PLAYING|STREAMING|ENQUEUED|STREAM_OPENED)$/) {
		$log->info("ynison: remote pause -> local pause corr=$corr");
		_exec($client, 'pause', '1');
		$mirrorPausedByUs = 1;
	} elsif (!$ynisonPaused && $state =~ /^(PAUSED|ENQUEUED|DISPATCHED|PREPARED|STREAM_OPENED)$/) {
		$log->info("ynison: remote resume -> local resume corr=$corr");
		_exec($client, 'pause', '0');
		$lastResumeAt = time();
		$mirrorPausedByUs = 0;
	}
}

# _play_ynison_track resolves a real track through the helper (file-info ->
# CDN URL, lossless preferred; fixture stand: deterministic fixture item)
# and dispatches it via the unified _launch_prepared.
sub _play_ynison_track {
	my ($client, $pl, $durMs, $qIdx) = @_;

	my $trackId = defined $pl->{playable_id} ? $pl->{playable_id} : '';   # "0" is legal
	my $title   = $pl->{title} || $trackId;
	unless ($trackId =~ /^\d+$/) {
		$log->warn("ynison: skip non-numeric playable_id='$trackId' (skip_reason=invalid_track_id)");
		return;
	}

	set_state('PREPARING');
	$epoch++;
	$generation++;
	my $myEpoch = $epoch;
	my $myGen   = $generation;
	my $myKey   = $trackId . ':' . ($qIdx // -1);
	$corr = 'g' . $myGen;

	Plugins::YandexConnect::Supervisor::rpc('prepare',
		{ track_id => $trackId, title => $title, duration_ms => int($durMs || 0) },
		sub {
			my ($res, $err) = @_;
			if ($myEpoch != $epoch || $myGen != $generation) {
				$log->info("STALE_CALLBACK_DROPPED corr=g$myGen (now g$generation) skip_reason=superseded");
				return;
			}
			if ($err) {
				set_state('FAILED');
				_set_own('FAILED', 'prepare failed');
				$log->error("ynison prepare failed: " . ($err->{code} || '?') . " " . ($err->{detail} || '') . " corr=g$myGen");
				$ynisonReportedPaused = -1;
				Plugins::YandexConnect::QueueGuard::discard($client);
				return;
			}
			my $opaque = _new_opaque($res);
			$opaque{$opaque}->{duration_ms} ||= $durMs if $durMs;
			$log->info("ynison: playing track=$trackId title=$title codec=" . ($res->{codec} || '?') .
				" size=" . ($res->{size} || '?') . " corr=g$myGen");
			_launch_prepared($client, $opaque, $myKey);
		});
}

sub _bound_client {
	my $playerId = $prefs->get('player_id') || '';
	return undef if $playerId eq '';
	return Slim::Player::Client::getClient($playerId);
}

# _report_to_ynison pushes confirmed local playback states back to the
# server so the official app shows correct progress/pause.
# The server REJECTS (grpc 3, http 400) any state where progress_ms >
# duration_ms — including progress > 0 with duration_ms = 0, which we
# produced when the item wasn't bound yet. Such a report kills the whole
# session ("Playing progress = N can't be greater than duration = 0").
sub _report_to_ynison {
	my ($paused, $progressMs, $durationMs, $why, $interception, $confirmActive) = @_;
	$interception = $interception || '';
	my $dur = int($durationMs || 0);
	my $prog = int($progressMs || 0);
	if ($dur <= 0) {                    # no duration -> cannot report safely
		$ynisonLastReport = "skip:duration<=0 " . ($why || '');
		$log->info("PROGRESS_REPORT_SKIPPED reason=duration<=0 " . ($why || '') . " corr=g$generation");
		return;
	}
	$prog = $dur if $prog > $dur;       # clamp: never exceed the duration
	$lastReportAt = time();
	$ynisonLastReport = ($paused ? 'paused' : 'playing') . " progress=$prog/$dur";
	$log->info("PROGRESS_REPORT_SENT paused=" . ($paused ? 1 : 0) .
		" progress_ms=$prog duration_ms=$dur " . ($why || '') .
		" interception=" . ($interception || '-') .
		" confirm=" . ($confirmActive ? 1 : 0) . " corr=g$generation");
	Plugins::YandexConnect::Supervisor::rpc('ynison.report',
		{ paused => $paused ? 1 : 0,
		  progress_ms => $prog,
		  duration_ms => $dur,
		  interception => $interception,
		  confirm_active => $confirmActive ? 1 : 0 },
		sub {});
}

# ---- P1 stubs (documented, not implemented) --------------------------------

sub auth_begin   { set_state('NEED_AUTH'); return { ok => 0, code => 'AUTH_REQUIRED' }; }
sub connect      { set_state('CONNECTING'); return { ok => 0, code => 'NOT_IMPLEMENTED_P1' }; }
sub resync       { return { ok => 0, code => 'NOT_IMPLEMENTED_P1' }; }
sub command      { return { ok => 0, code => 'NOT_IMPLEMENTED_P1' }; }

1;
