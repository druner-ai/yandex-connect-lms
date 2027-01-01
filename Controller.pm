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
my $mirrorPausedByUs = 0;
my $blocked = 0;             # foreign/local veto until an actual activation edge
my $serverTS = 0;
my $statusTS = 0;
my $lastStatusVersion = '';
my $lastWrittenVersion = '';
my $preparing;               # key, player, queue URL and generation before prepare
my $deferred;                # independent paused intent, never a physical player mode
my $seek;                    # expected offset and evidence from the reopened stream
my $fixtureHold = 0;         # diagnostic fault injection, reset with the watch
my $fixtureEmpty = 0;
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
my $watchLastPos  = -1;   # previous elapsed position (progress detection)
my $watchProgress = 0;    # consecutive ticks with advancing position
my $watchWasLive  = 0;    # reached PLAYING at least once (for ENDED)
my $watchArmed    = 0;    # playback watch timer scheduled
my $durLogged     = 0;    # DURATION_RESOLVED logged once per watch session

# ---- Ynison mirror state (P0-B1) ---------------------------------------------

my $ynisonActive   = 0;   # server says our device is the active player
my $ynisonPaused   = 0;
my $ynisonDurMs    = 0;
my $ynisonProgressMs = 0;
my $ynisonStateSeen = 0;  # diag counter for throttled logging
my $ynisonLastReport = '-'; # last progress report sent / skip reason (observer)
my $lastReportAt = 0;       # epoch of the last PutYnisonState sent (heartbeat pacing)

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
		deferred_key => $deferred ? $deferred->{key} : '',
		preparing_key => $preparing ? $preparing->{key} : '',
		blocked => $blocked,
		seeking => $seek ? 1 : 0,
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

# A stop notification lacks a command id, and may refer to the previous
# item. Classify it by current URL and actual mode, not by a time window.
sub _exec {
	my ($client, @cmd) = @_;
	$log->info("LMS_COMMAND $cmd[0]" . ($cmd[0] eq 'playlist' ? " $cmd[1]" : '') . " corr=g$generation");
	return $client->execute(\@cmd);
}

sub _is_ours {
	my ($client) = @_;
	return 0 unless $client && $watchCurrent && $client->id eq $watchClientId && !$fixtureEmpty;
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

sub _cancel_handle {
	my ($res) = @_;
	Plugins::YandexConnect::Supervisor::rpc('cancel', {handle => $res->{handle}}, sub {})
		if $res && $res->{handle};
}

sub _drop_handles {
	_cancel_handle($_) for values %opaque;
	%opaque = ();
}

# The only terminal path. Restore is opt-in, and can never be triggered by
# a foreign song, manual stop, disconnected player or stale callback.
sub _finish {
	my ($client, $why, $own, $next, $restore) = @_;
	my $expected = $watchCurrent;
	my $pid = $watchClientId || ($preparing && $preparing->{player}) || ($client && $client->id);
	my $ours = $restore && _is_ours($client);
	++$generation;
	++$epoch;
	$corr = "g$generation";
	$preparing = $deferred = $seek = undef;
	$desiredKey = $appliedKey = '';
	$ynisonPaused = $ynisonDurMs = $ynisonProgressMs = 0;
	%pendingFrame = (); $pendingAt = 0;
	_watch_disarm($why);
	if ($ours) {
		_set_own('RELEASING', $why);
		_exec($client, 'stop');
		Plugins::YandexConnect::QueueGuard::restore($client, $expected);
	} else {
		Plugins::YandexConnect::QueueGuard::discard_id($pid);
	}
	_drop_handles();
	set_state($next);
	_set_own($own, $why);
}

sub _foreign {
	my ($client, $why) = @_;
	$blocked = 1;
	_finish($client, $why, 'FOREIGN_SOURCE', 'IDLE');
}

sub _release_session {
	my ($client, $why) = @_;
	_finish($client, $why, 'IDLE', 'IDLE', 1);
	return {ok => 1};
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
	_finish($client, 'test reset', 'IDLE', 'IDLE');
	$lastReceivedPlayable = $lastStatusVersion = $lastWrittenVersion = '';
	$lastReceivedQueueIdx = -1;
	$blocked = $ynisonActive = $serverTS = $statusTS = $lastReportAt = 0;
	$log->info("TEST_RESET done corr=g$generation");
	return { ok => 1 };
}

# ---- subscription init --------------------------------------------------------

sub init {
	return if $initDone;
	$initDone = 1;

	Slim::Control::Request::subscribe(sub {
		my ($request) = @_;
		my $client = $request->client() or return;
		my $id = $client->id;
		my $intent = $preparing || $deferred;
		return unless ($watchClientId && $id eq $watchClientId)
			|| ($intent && $id eq $intent->{player});
		my $url = _current_url($client);
		return unless $url;
		if ($url eq $watchCurrent) {
			set_state('ENQUEUED') if $state eq 'DISPATCHED';
		} elsif (!$intent || $url ne $intent->{url}) {
			$log->info("FOREIGN_NEWSONG detected (own=$ownState) corr=g$generation");
			_foreign($client, 'foreign newsong');
		}
	}, [['playlist'], ['newsong']]);

	# Never guess which user command matched a broadcast. The player state
	# already reflects the last command, even when broadcasts arrive late.
	Slim::Control::Request::subscribe(sub {
		my ($request) = @_;
		my $c = $request->client() or return;
		my $cmd = $request->getRequestString() || '';
		if ($preparing && $c->id eq $preparing->{player} && $c->isStopped
				&& $cmd =~ /\bstop\b/ && !$preparing->{stopped}) {
			_foreign($c, 'stop during prepare');
			return;
		}
		return unless _is_ours($c);
		if ($cmd =~ /\bstop\b/ && $c->isStopped && $ownState eq 'CLAIM_PENDING') {
			$blocked = 1;
			_finish($c, 'local stop during claim', 'IDLE', 'IDLE');
		} elsif ($cmd =~ /\bpause\b/ && !$c->isPaused && $c->isPlaying(1)) {
			$mirrorPausedByUs = 0;
			$ynisonPaused = 0 unless $preparing || $deferred;
		}
	}, [['playlist'], ['pause', 'stop']]);

	# Player appearance/disappearance: rebind pending state, recompute
	# readiness. Never apply a stale pending frame blindly.
	Slim::Control::Request::subscribe(sub {
		_on_client_change('new');
	}, [['client'], ['new']]);
	Slim::Control::Request::subscribe(sub {
		_on_client_change('delete');
	}, [['client'], ['delete']]);

	_readiness();

	# Passive live observer (read-only, ~every 10s): the diagnostic fields
	# required for the owner's live control experiment. Never sends
	# playback commands, never touches volume/ALSA/squeezelite/queues.
	Slim::Utils::Timers::setTimer(undef, time() + 10, \&_observerTick);
}

# Only protocol and status, never raw player URLs or user metadata.
sub _observerTick {
	my $client = _bound_client();
	my $url = _current_url($client);
	my $st = $client && eval { $client->execute(['status', '-', 1, 'tags:u'])->getResults() } || {};
	my $mode = $st->{mode} || '-';
	my $elapsed = $st->{time};
	my $proto = ($url =~ m{^(\w+)://}) ? $1 : '-';
	$log->info("OBSERVER desired=$desiredKey ownership=$ownState dispatch=$state proto=$proto " .
		"mode=$mode elapsed=" . ($elapsed // '-') . " report=$ynisonLastReport corr=g$generation");
	if ($deferred && _valid_intent($client, $deferred) && time() - $deferred->{ack} >= 15) {
		_ack_deferred('deferred re-ACK');
	} elsif (!$deferred && !$preparing && !$seek && $ownState eq 'OWNED'
			&& _is_ours($client) && $ynisonActive && $ynisonConnected && $watchWasLive
			&& defined $elapsed && $elapsed > 0 && time() - $lastReportAt >= 15
			&& ($mode eq 'pause' || ($mode eq 'play' && $client->isPlaying(1)))) {
		_report_to_ynison($mode eq 'pause', int($elapsed * 1000), $ynisonDurMs, 'heartbeat');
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
			# A helper resync would just replay this stale snapshot. Wait for a new frame.
		} else {
			my $d = {%pendingFrame};
			%pendingFrame = (); $pendingAt = 0;
			$log->info("PENDING_REBIND age=${age}s -> re-validate corr=g$generation");
			_apply_ynison_state($d);
		}
	} elsif (!$client) {
		# Player went away while we owned it: disarm, keep the queue intact.
		_finish(undef, 'player disappeared', 'UNBOUND', 'IDLE') if $watchCurrent || $preparing || $deferred;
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
	$fixtureHold = $fixtureEmpty = 0;
	Slim::Utils::Timers::killTimers(undef, \&_playbackWatch);
	$log->info("watch disarmed ($why) corr=g$generation") if $why;
}

# ---- playback confirmation watch ---------------------------------------------

sub _schedule_seek {
	my ($ms) = @_;
	return if !$ynisonDurMs || $ms >= $ynisonDurMs;
	$seek = {target => $ms / 1000, gen => $generation, item => $watchItem};
}

sub _playbackWatch {
	$watchArmed = 0;
	return unless $watchClientId;
	# Exactly one repeating timer. set_state must not also re-arm on every
	# transition; _watch_disarm cancels this tick's successor on all exits.
	$watchArmed = 1;
	Slim::Utils::Timers::setTimer(undef, time() + 0.4, \&_playbackWatch);
	my $c = _bound_client();
	if (!$c || $c->id ne $watchClientId) {
		_finish(undef, 'watch: player gone', 'UNBOUND', 'IDLE');
		return;
	}
	if (!_is_ours($c)) {
		$mismatchSince ||= time();
		return if time() - $mismatchSince < 1.5;
		_foreign($c, 'current item missing or changed');
		return;
	}
	$mismatchSince = 0;
	return if $preparing || $deferred;
	return if $fixtureHold > time();
	my $elapsed = eval { Slim::Player::Source::songTime($c) };
	$elapsed = -1 unless defined $elapsed && $elapsed =~ /^\d+(\.\d+)?$/;
	my $duration = $ynisonDurMs / 1000;
	if (!$durLogged && $duration) {
		$durLogged = 1;
		$log->info("DURATION_RESOLVED handle=$watchItem duration_ms=$ynisonDurMs corr=g$generation");
	}
	if ($c->isStopped()) {
		if ($watchWasLive && $duration && $watchLastPos >= $duration - 1.5) {
			_report_to_ynison(0, $ynisonDurMs, $ynisonDurMs, 'natural EOF');
			_finish($c, 'natural EOF', 'IDLE', 'ENDED');
		} elsif ($watchWasLive || $ownState eq 'OWNED' || time() - $claimStartedAt > 1) {
			$log->info("playback stopped by user at ${watchLastPos}s corr=g$generation");
			$blocked = 1;
			_finish($c, 'manual stop', 'IDLE', 'IDLE');
		}
		return;
	}
	# Never manufacture PAUSED while buffering; a pause at that point is
	# ignored by LMS. Only undo a pause this watch actually delivered.
	if ($ynisonActive && $ynisonConnected && $ynisonPaused && $c->isPlaying(1)) {
		_exec($c, 'pause', 1);
		$mirrorPausedByUs = $c->isPaused() ? 1 : 0;
	} elsif ($ynisonActive && $ynisonConnected && !$ynisonPaused && $c->isPaused() && $mirrorPausedByUs) {
		_exec($c, 'pause', 0);
		$mirrorPausedByUs = 0 unless $c->isPaused();
		$watchLastPos = -1; $watchProgress = 0;
		$claimStartedAt = time();
		return; # never classify a pre-resume sample as stopped
	}
	if ($c->isPaused()) {
		$claimStartedAt = time(); # a long pause is not a stalled dispatch
		$seek->{at} = time() if $seek && $seek->{at};
		if ($state ne 'PAUSED') {
			$watchLastPos = $elapsed;
			$watchProgress = 0;
			_set_own('OWNED', 'current item paused');
			set_state('PAUSED');
			_report_to_ynison(1, int($elapsed * 1000), $ynisonDurMs, 'paused transition')
				if !$seek && $elapsed >= 0;
		}
		return;
	}
	if ((!$watchWasLive && time() - $claimStartedAt > 20)
			|| ($seek && $seek->{at} && time() - $seek->{at} > 15)) {
		_finish($c, 'playback confirmation timeout', 'FAILED', 'FAILED', 1);
		return;
	}
	return unless $c->isPlaying(1) && $elapsed >= 0;
	my $growing = $watchLastPos >= 0 && $elapsed > $watchLastPos;
	$watchLastPos = $elapsed;
	if ($seek) {
		return unless $ynisonActive && $ynisonConnected && $seek->{gen} == $generation
			&& $seek->{item} eq $watchItem && $desiredKey eq $appliedKey && _is_ours($c);
		my $target = $seek->{target};
		if (!$seek->{at}) {
			$seek->{at} = time();
			$watchLastPos = -1;
			$log->info("ynison: position seek -> ${target}s corr=g$generation");
			_exec($c, 'time', $target);
			return;
		}
		# LMS sets startOffset before the decoder has started. Require the
		# actual Range, non-buffering playback and a second advancing sample.
		return unless $seek->{opened} && $growing && $elapsed >= $target
			&& $elapsed <= $target + (time() - $seek->{at}) + 1;
		$seek = undef;
		set_state('STREAMING') if $state eq 'PAUSED';
		_set_own('OWNED', 'post-seek playback');
		_report_to_ynison(0, int($elapsed * 1000), $ynisonDurMs, 'post-seek position');
	} elsif ($elapsed > 0 && ($ownState ne 'OWNED' || $state eq 'PAUSED')) {
		set_state('STREAMING') if $state eq 'PAUSED';
		_set_own('OWNED', 'current item verified as ours');
		_report_to_ynison(0, int($elapsed * 1000), $ynisonDurMs, 'playback confirmed');
	}
	if ($growing && ++$watchProgress >= 2 && $state ne 'PLAYING') {
		$watchWasLive = 1;
		set_state('PLAYING');
		$log->info("started item=$watchItem client=$watchClientId epoch=$epoch generation=$generation corr=g$generation");
	}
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

	return {ok => 0, code => 'BUSY'} if $preparing || $deferred || $ynisonActive;
	my $original = _current_url($client);

	set_state('PREPARING');
	$epoch++;
	$generation++;
	my $myEpoch = $epoch;
	my $myGen   = $generation;
	my $myKey   = 'item:' . ($item || '');
	$desiredKey = $myKey;
	$ynisonProgressMs = 0;
	$preparing = {key => $myKey, url => $original, player => $client->id, stopped => $client->isStopped};

	Plugins::YandexConnect::Supervisor::rpc('prepare',
		{ item => $item, quality => $quality, position_ms => 0 },
		sub {
			my ($res, $err) = @_;

			if ($myEpoch != $epoch || $myGen != $generation) {
				_cancel_handle($res);
				$log->info("STALE_CALLBACK_DROPPED corr=g$myGen (now g$generation)");
				return;
			}
			my $c = _bound_client();
			if (!$c || $client->id ne $c->id || _current_url($c) ne $original) {
				_cancel_handle($res);
				_foreign($c, 'player changed during fixture prepare');
				return;
			}
			if ($err) {
				_finish($c, 'prepare failed', 'FAILED', 'FAILED', 1);
				return;
			}
			$preparing = undef;
			my $opaque = _new_opaque($res);
			_launch_prepared($c, $opaque, $myKey);
		});

	return { ok => 1, state => 'PREPARING' };
}

# Called by ProtocolHandler::getNextTrack after a successful resolve:
# the logical URI is now bound to a physical stream URL.
sub on_resolved {
	my ($url, $streamUrl) = @_;
	if ($watchCurrent && $url eq $watchCurrent) {
		$log->info("[event] RESOLVED item=$watchItem epoch=$epoch generation=$generation corr=g$generation");
	}
}

# Called by ProtocolHandler when LMS asks for the actual stream (the
# queue was reached and getNextTrack ran): the stream open is about to
# be requested. The definitive STREAM_OPENED comes from the helper
# origin on the actual HTTP GET.
sub on_stream_requested {
	my ($url) = @_;
	if (($state eq 'DISPATCHED' || $state eq 'ENQUEUED') && $watchCurrent && $url eq $watchCurrent) {
		$log->info("[event] STREAM_REQUESTED item=$watchItem epoch=$epoch generation=$generation corr=g$generation");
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

	return unless $watchItem && $watchItem eq $handle && !$deferred && !$preparing;
	if ($op eq 'stream_opened') {
		my $start = $d->{range_start} // 0;
		if ($seek && $seek->{at}) {
			$seek->{opened} = $seek->{target} ? ($start > 0) : ($start == 0);
		}
		set_state('STREAM_OPENED') unless $state eq 'PLAYING' || $state eq 'PAUSED';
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
	_watch_disarm('dispatch');
	for my $key (keys %opaque) {
		next if $key eq $opaqueKey;
		_cancel_handle(delete $opaque{$key});
	}
	$watchItem = $res->{handle} || '';
	$log->info("WATCH_ITEM_ASSIGNED handle=$watchItem corr=g$generation");
	$durLogged = 0;

	$watchCurrent  = $playUrl;
	$watchClientId = $client->id;
	$watchLastPos  = -1;
	$watchProgress = 0;
	$watchWasLive  = 0;
	$ynisonDurMs = $res->{duration_ms} || $ynisonDurMs;
	$appliedKey    = $applyKey || '';

	$claimStartedAt = time();
	_set_own('CLAIM_PENDING', 'dispatch starting');
	set_state('PREPARED');
	$log->info("prepared handle=" . $res->{handle} .
		" codec=" . ($res->{codec} || '?') .
		" rate=" . ($res->{rate_hz} || '?') .
		" bits=" . (defined $res->{bits} ? $res->{bits} : '?') .
		" transport=$transport epoch=$epoch generation=$generation corr=g$generation");

	my $ok = eval {
		my $snap = Plugins::YandexConnect::QueueGuard::capture($client) or die "snapshot failed";
		# Do not let a previous local repeat/shuffle mode loop a remote track.
		_exec($client, 'playlist', 'clear');
		Slim::Player::Playlist::repeat($client, 0) if $snap->{repeat};
		Slim::Player::Playlist::shuffle($client, 0) if $snap->{shuffle};
		_exec($client, 'playlist', 'play', $playUrl);
		1;
	};
	if (!$ok) {
		_finish($client, 'dispatch failed', 'FAILED', 'FAILED', 1);
		return;
	}
	$seek = undef;
	_schedule_seek($ynisonProgressMs) if $ynisonProgressMs > 0;
	set_state('DISPATCHED');
}

sub on_helper_event {
	my ($msg) = @_;

	my $op = $msg->{op};
	$log->info("helper event: $op");

	if ($op eq 'snapshot') {
		# P1: reconcile with the cloud queue; for fixtures this is the
		# provider-side observation of what should be playing.
		$cloudActive = $msg->{data}->{active} ? 1 : 0;
	} elsif ($op eq 'ready') {
		$ynisonConnected = 0;
		_finish(_bound_client(), 'helper restarted', 'IDLE', 'IDLE', 1)
			if $preparing || $deferred || $watchCurrent || %pendingFrame;
		# Helper restarted: re-check auth state. A token may have been
		# obtained earlier (or on another machine of the same install):
		# authorized -> reconnect the Ynison channel.
		_readiness();
		Plugins::YandexConnect::Supervisor::rpc('auth.status', {}, sub {
			my ($res, $err) = @_;
			if (!$err && $res->{state} && $res->{state} eq 'authorized') {
				$log->info("ready: authorized, connecting ynison");
				set_state('NEED_AUTH') if $state eq 'OFF';
				Plugins::YandexConnect::Supervisor::rpc('ynison.connect', {}, sub {});
			}
		});
	} elsif ($op eq 'connection') {
		$cloudActive = $msg->{data}->{connected} ? 1 : 0;
		$ynisonConnected = $cloudActive;
		set_state($cloudActive ? 'CONNECTING' : 'IDLE');
		_readiness();
	} elsif ($op eq 'test_fault' && Plugins::YandexConnect::Supervisor::helper_mode() eq 'fixture') {
		$fixtureHold = time() + 3 if $msg->{data}->{hold};
		$fixtureEmpty = $msg->{data}->{empty} ? 1 : 0;
	} elsif ($op eq 'ynison_report_received') {
		$log->info("REPORT_RECEIVED ipc=$msg->{data}->{id}");
	} elsif ($op eq 'test_marker') {
		# Fixture stand: per-test log anchor for baseline isolation.
		$log->info("TEST_MARKER id=" . ($msg->{data}->{id} || '?') . " corr=g$generation");
	} elsif ($op eq 'ynison_report_transport') {
		my $d = $msg->{data} || {};
		$lastWrittenVersion = $d->{version} if $d->{version};
		$log->info("REPORT_TRANSPORT paused=" . ($d->{paused} ? 1 : 0) .
			" progress_ms=" . ($d->{progress_ms} || 0) .
			" duration_ms=" . ($d->{duration_ms} || 0) .
			" transport=" . ($d->{transport} || '?') .
			" ipc=" . ($d->{id} || '-') . " rid=" . ($d->{rid} || '-') .
			" identity_ok=" . ($d->{identity_ok} // '-') . " version=" . ($d->{version} || '-') .
			" corr=g$generation");
	} elsif ($op eq 'stream_error') {
		_finish(_bound_client(), 'stream error', 'FAILED', 'FAILED', 1)
			if $watchItem && $watchItem eq ($msg->{data}->{handle} || '');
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
		_apply_ynison_state($msg->{data});
	} elsif ($op eq 'ynison_connection_lost') {
		$ynisonConnected = 0;
		$log->warn("ynison connection lost");
		$lastWrittenVersion = '';
		_finish(_bound_client(), 'connection lost', 'IDLE', 'IDLE', 1)
			if $preparing || $deferred || $ownState eq 'CLAIM_PENDING' || %pendingFrame;
		_readiness();
	} elsif ($op eq 'ynison_reconnecting') {
		$log->info("ynison reconnecting in " . ($msg->{data}->{backoff_s} || '?') . "s");
	} elsif ($op eq 'ynison_error') {
		$log->warn('ynison protocol error (details suppressed)');
	}
}

# A paused handoff is logical state only. Its player/URL are captured for
# cancellation, never as a source of progress for the new item.
sub _valid_intent {
	my ($c, $i) = @_;
	return $c && $i && $ynisonActive && $ynisonConnected
		&& $i->{gen} == $generation && $i->{player} eq $c->id
		&& $i->{key} eq $desiredKey && _current_url($c) eq $i->{url};
}

sub _ack_deferred {
	my ($why) = @_;
	return unless $deferred->{duration} && defined $deferred->{progress};
	$deferred->{ack} = time();
	_report_to_ynison(1, $deferred->{progress}, $deferred->{duration}, $why, $deferred);
}

sub _apply_ynison_state {
	my ($d) = @_;
	my $ts = $d->{server_ts} || 0;
	return if $ts && $serverTS && $ts < $serverTS;
	$serverTS = $ts if $ts;
	my $c = _bound_client();
	my $pl = $d->{playable} || {};
	my $id = $pl->{playable_id} // '';
	my $idx = $d->{queue_index} // -1;
	if ($id ne '' && !defined $d->{queue_index} && $desiredKey =~ /^\Q$id\E:(-?\d+)$/) {
		$idx = $1;
	}
	my $key = $id ne '' ? "$id:$idx" : '';
	my $wasActive = $ynisonActive;
	$ynisonActive = $d->{is_active} ? 1 : 0;
	$lastReceivedPlayable = $id; $lastReceivedQueueIdx = $idx;
	++$ynisonStateSeen;
	$log->info("YNISON_IN active=$ynisonActive key=$key own=$ownState corr=g$generation " .
		join(' ', map { $_ . '=' . ($d->{$_} // '-') } qw(rid server_ts has_queue has_status
		status_self status_version status_ts queue_self queue_version queue_ts paused progress_ms duration_ms)));

	# Revocation is authoritative even without a queue, status or bound client.
	if (!$ynisonActive) {
		$statusTS = 0; $lastStatusVersion = '';
		# Only a positive transfer to another device re-arms a local veto;
		# an empty active id during reconnection is not such evidence.
		$blocked = 0 if $d->{active_device_id};
		_finish($c, 'handoff away', $c ? 'IDLE' : 'UNBOUND', 'IDLE', 1);
		return;
	}
	if ($blocked) {
		$log->info("skip_reason=local_choice corr=g$generation");
		return;
	}
	if ($d->{status_self}) {
		if ($lastWrittenVersion && $lastWrittenVersion eq ($d->{status_version} || '')) {
			$log->info("REPORT_SERVER_ECHO version=$lastWrittenVersion corr=g$generation");
			$lastWrittenVersion = '';
		}
		return if $wasActive || !$key;
	}
	if (!$c) {
		_finish(undef, 'player absent', 'UNBOUND', 'IDLE') if $preparing || $deferred || $watchCurrent;
		if ($key ne '') {
			%pendingFrame = %$d;
			$pendingAt = time();
			$log->info("ynison: no bound client — pending latched corr=g$generation");
		}
		_set_own('UNBOUND', 'configured player not in LMS');
		return;
	}
	%pendingFrame = (); $pendingAt = 0;
	if (($watchCurrent && !_is_ours($c)) || ($deferred && !_valid_intent($c, $deferred))
			|| ($preparing && !_valid_intent($c, $preparing))) {
		_foreign($c, 'player or item changed before state');
		return;
	}
	my $hasPause = defined $d->{paused} && ($d->{has_status} // 1);
	my $pause = $d->{paused} ? 1 : 0;
	my $pos = $d->{progress_ms};
	$pos = undef if !defined $pos || $pos !~ /^\d+$/;
	my $dur = $d->{duration_ms};
	$dur = undef if !defined $dur || $dur !~ /^\d+$/ || !$dur;
	my $stamp = $d->{status_ts} || 0;
	my $version = $d->{status_version} || '';
	return if $stamp && $stamp < $statusTS;
	return if $version && $version eq $lastStatusVersion && (!$key || $key eq $desiredKey);
	$statusTS = $stamp if $stamp;
	$lastStatusVersion = $version if $version;
	# A present but empty/invalid queue is not the short form of Resume.
	if (!$key && $d->{has_queue}) {
		_finish($c, 'empty player queue', 'IDLE', 'IDLE', 1);
		return;
	}
	if (!$key && !$desiredKey) {
		$log->info('ynison: pause mirror skipped (not our item)');
		return;
	}
	return if $key && $id !~ /^\d+$/;
	return if $key && $key ne $desiredKey && !$hasPause;
	$key ||= $desiredKey;
	if ($preparing && $preparing->{key} eq $key) {
		# Same intention, one IPC request. A newer pause is a mirror command,
		# not another handoff. Do not turn omitted fields into zero.
		$ynisonPaused = $pause if $hasPause;
		$ynisonProgressMs = $pos if defined $pos;
		$ynisonDurMs = $dur if $dur;
		return;
	}
	if ($deferred && $deferred->{key} eq $key) {
		my $i = $deferred;
		my $changed = (defined $pos && (!defined $i->{progress} || $i->{progress} != $pos))
			|| ($dur && $dur != $i->{duration});
		$i->{progress} = $pos if defined $pos;
		$i->{duration} = $dur if $dur;
		if (!$hasPause || $pause) {
			_ack_deferred('deferred position update') if $changed;
			return;
		}
		($pl, $idx, $pos, $dur) = @{$i}{qw(playable idx progress duration)};
	}
	if ($watchCurrent && $key eq $appliedKey) {
		if ($deferred || $preparing) {
			++$generation;
			$deferred = $preparing = $seek = undef;
			$desiredKey = $appliedKey;
			set_state($c->isPaused ? 'PAUSED' : 'STREAMING');
		}
		$ynisonPaused = $pause if $hasPause;
		$ynisonDurMs = $dur if $dur;
		# A status version authored by a peer is a seek only if position
		# diverges materially. Do not turn periodic full states into seeks.
		if (defined $pos && ($watchWasLive || $c->isPaused()) && ($version || $stamp || $d->{seek})) {
			my $now = Slim::Player::Source::songTime($c);
			if ($seek && !$seek->{at}) {
				_schedule_seek($pos) if $pos != $seek->{target} * 1000;
			} elsif (!$seek && defined $now && abs($pos - $now * 1000) > 2000) {
				_schedule_seek($pos);
			}
		}
		return;
	}
	$desiredKey = $key;
	$corr = 'g' . ++$generation;
	$preparing = $deferred = $seek = undef;
	my $intent = {key => $key, player => $c->id, url => _current_url($c),
		gen => $generation, idx => $idx, playable => $pl, stopped => $c->isStopped(),
		progress => $pos, duration => $dur || 0, ack => 0};
	if ($pause) {
		$deferred = $intent;
		set_state('DEFERRED');
		$log->info("ynison: desired $key paused -> DEFERRED (no LMS commands until resume; own=$ownState) corr=$corr");
		_ack_deferred('paused handoff ACK (deferred)');
		return;
	}
	$ynisonPaused = 0;
	$ynisonProgressMs = $pos // 0;
	$ynisonDurMs = $dur || 0;
	_play_ynison_track($c, $intent, $d);
}

sub _play_ynison_track {
	my ($client, $intent, $d) = @_;
	$preparing = $intent;
	my $pl = $intent->{playable};
	my $trackId = $pl->{playable_id};
	my $myGen = $generation;
	my $myEpoch = ++$epoch;
	set_state('PREPARING');
	my $args = {track_id => "$trackId", title => $pl->{title} || "$trackId", duration_ms => int($ynisonDurMs)};
	if ($d->{fixture_delay_ms} && Plugins::YandexConnect::Supervisor::helper_mode() eq 'fixture') {
		$args->{fixture_delay_ms} = int($d->{fixture_delay_ms});
	}
	$log->info("PREPARE_REQUEST key=$desiredKey duration=$ynisonDurMs corr=$corr");
	Plugins::YandexConnect::Supervisor::rpc('prepare', $args, sub {
		my ($res, $err) = @_;
		my $c = _bound_client();
		if ($myEpoch != $epoch || $myGen != $generation || !$preparing) {
			_cancel_handle($res);
			$log->info("STALE_CALLBACK_DROPPED corr=g$myGen (now g$generation)");
			return;
		}
		if (!_valid_intent($c, $intent)) {
			_cancel_handle($res);
			_foreign($c, 'cancelled before dispatch');
			return;
		}
		if ($err) {
			$log->error("ynison prepare failed: " . ($err->{code} || '?') . " corr=$corr");
			_finish($c, 'prepare failed', 'FAILED', 'FAILED', 1);
			return;
		}
		$preparing = undef;
		$res->{duration_ms} ||= $ynisonDurMs;
		$log->info("ynison: playing track=$trackId codec=" . ($res->{codec} || '?') . " corr=$corr");
		_launch_prepared($c, _new_opaque($res), $intent->{key});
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
	my ($paused, $progressMs, $durationMs, $why, $intent) = @_;
	return unless $ynisonActive && $ynisonConnected && !$preparing;
	return if $deferred ? (!$intent || $intent != $deferred || !_valid_intent(_bound_client(), $intent))
		: ($intent || $seek || $desiredKey ne $appliedKey || !_is_ours(_bound_client()));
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
		" key=$desiredKey corr=g$generation");
	my $gen = $generation;
	Plugins::YandexConnect::Supervisor::rpc('ynison.report',
		{paused => $paused ? 1 : 0, progress_ms => $prog, duration_ms => $dur}, sub {
			my ($res, $err) = @_;
			$log->info("REPORT_RESULT corr=g$gen result=" . ($err ? $err->{code} : ($res->{transport} || 'unknown')));
		});
}

# ---- P1 stubs (documented, not implemented) --------------------------------

sub auth_begin   { set_state('NEED_AUTH'); return { ok => 0, code => 'AUTH_REQUIRED' }; }
sub connect      { set_state('CONNECTING'); return { ok => 0, code => 'NOT_IMPLEMENTED_P1' }; }
sub resync       { return { ok => 0, code => 'NOT_IMPLEMENTED_P1' }; }
sub command      { return { ok => 0, code => 'NOT_IMPLEMENTED_P1' }; }

1;
