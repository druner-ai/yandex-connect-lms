package Plugins::YandexConnect::Controller;

# Single owner of the state machine and LMS commands (SPEC v2 §5).
#
# Diagnostic events (P0-C): PREPARED, DISPATCHED, ENQUEUED, RESOLVED,
# STREAM_OPENED, STREAMING, PLAYING, PAUSED, ENDED, FAILED.
#
# Semantics (per owner's directives):
#  - RESOLVED      logical URI -> physical stream URL (in getNextTrack)
#  - STREAM_OPENED a real HTTP GET for the stream was confirmed by the
#                  helper origin (HEAD and scanner probes never count)
#  - STREAMING     actual audio bytes transferred (helper stream_progress)
#  - PLAYING       LMS reports playing for OUR item AND playback
#                  position advances between polls
#  - PAUSED        LMS reports pause while our item is current
#  - ENDED         natural EOF: was PLAYING/STREAMING, then player stopped
#                  at/past the end of the item
#  - FAILED        any terminal error (prepare, resolve, timeout)
#
# LMS is asynchronous: events are emitted as observed, never forced into
# a hard sequence. Every event carries item, epoch, generation. "started"
# is logged only on the PLAYING confirmation.

use strict;
use warnings;

use Slim::Utils::Log;
use Slim::Utils::Prefs;

use Plugins::YandexConnect::Supervisor;
use Plugins::YandexConnect::QueueGuard;

my $log = Slim::Utils::Log->addLogCategory({
	'category'     => 'plugin.yandexconnect',
	'defaultLevel' => 'INFO',
	'description'  => 'PLUGIN_YANDEXCONNECT',
});

my $prefs = preferences('plugin.yandexconnect');

# ---- state ---------------------------------------------------------------

my $state       = 'OFF';
my $cloudActive = 0;
my $ownsLms     = 0;
my $epoch       = 0;
my $generation  = 0;
my $initDone    = 0;

# opaque_id -> prepared stream (resolved by the ProtocolHandler)
my %opaque;

# playback confirmation watch
my $watchCurrent  = '';   # URL we expect to see playing
my $watchItem     = '';   # handle of the prepared stream
my $watchClientId = '';
my $watchTries    = 0;
my $watchLastPos  = -1;   # previous elapsed position (progress detection)
my $watchProgress = 0;    # consecutive ticks with advancing position
my $watchWasLive  = 0;    # reached PLAYING at least once (for ENDED)
my $watchArmed    = 0;    # playback watch timer scheduled
my $watchTicks    = 0;    # diag counter

# Ynison mirror state (P0-B1): last known server state + our last reply
my $ynisonActive   = 0;   # server says our device is the active player
my $ynisonPlayable = '';  # playable_id the server wants us to play
my $ynisonPaused   = 0;   # server-side pause flag
my $ynisonDurMs    = 0;
my $ynisonReportedPaused = -1;  # last pause state we pushed back (-1 = none)
my $ynisonItem     = '';  # handle currently driven by ynison
my $ynisonProgressMs = 0; # last known position from the server frame
my $ynisonStateSeen = 0;  # diag counter for throttled logging

sub state        { return $state }
sub cloud_active { return $cloudActive }
sub owns_lms     { return $ownsLms }

sub set_state {
	my ($new) = @_;
	if ($new ne $state) {
		$log->info(sprintf("[event] %s -> %s item=%s epoch=%d generation=%d",
			$state, $new, $watchItem || '-', $epoch, $generation));
		$state = $new;
	}
	# (Re)arm the playback confirmation watch whenever playback-related
	# states are entered. Never rely on a single init-time timer.
	if (!$watchArmed && $watchClientId &&
		($state eq 'DISPATCHED' || $state eq 'ENQUEUED' ||
		 $state eq 'STREAM_OPENED' || $state eq 'STREAMING' ||
		 $state eq 'PLAYING' || $state eq 'PAUSED')) {
		$watchArmed = 1;
		Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + 0.4, \&_playbackWatch);
	}
}

sub init {
	return if $initDone;
	$initDone = 1;

	# newsong: the playlist actually moved to our track -> ENQUEUED.
	Slim::Control::Request::subscribe(sub {
		my ($request) = @_;
		return unless $state eq 'DISPATCHED' || $state eq 'PREPARED';
		return unless $request->client() && $request->client()->id eq $watchClientId;
		my $url = $request->getParam('_newSongUrl') || '';
		return unless $url eq $watchCurrent;
		set_state('ENQUEUED');
	}, [['playlist'], ['newsong']]);

	# pause / stop detection moved to _playbackWatch (player status is the
	# only reliable source; request-string sniffing produced false PAUSED).
	Slim::Control::Request::subscribe(sub {
		my ($request) = @_;
		return unless $request->client() && $request->client()->id eq $watchClientId;
		my $cmd = $request->getRequestString() || '';
		$log->info("[diag] playlist req: $cmd") if $cmd =~ /\b(pause|stop)\b/;
	}, [['playlist'], ['pause', 'stop']]);

	# Confirm actual playback: poll player state briefly.
	Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + 0.5, \&_playbackWatch);
}

sub _playbackWatch {
	my ($obj) = @_;
	$watchArmed = 0;
	my $active = $state eq 'ENQUEUED' || $state eq 'STREAM_OPENED'
		|| $state eq 'STREAMING' || $state eq 'PLAYING' || $state eq 'PAUSED';
	return unless $active && $watchClientId;

	my $client = Slim::Player::Client::getClient($watchClientId);
	if (!$client) {
		set_state('FAILED');
		$watchClientId = '';
		return;
	}

	my $player = eval { $client->master() };
	if (!$player) {
		set_state('FAILED');
		$watchClientId = '';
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

	my $playing = $client->isPlaying() ? 1 : 0;
	my $paused  = $client->isPaused()  ? 1 : 0;
	$log->info(sprintf("[diag] watch state=%s playing=%s paused=%s elapsed=%s last=%s",
		$state, $playing, $paused, $elapsed, $watchLastPos)) if $watchTicks++ % 6 == 0;

	if ($paused) {
		my $wasPaused = $state eq 'PAUSED';
		set_state('PAUSED') if !$wasPaused;
		# report only on the transition, not on every watch tick
		_report_to_ynison(1, int(($elapsed > 0 ? $elapsed : 0) * 1000), int($durationSec * 1000))
			if $ynisonActive && $ynisonItem && !$wasPaused;
		Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + 0.5, \&_playbackWatch);
		return;
	}

	if ($playing) {
		if ($elapsed >= 0 && $elapsed > $watchLastPos) {
			if (++$watchProgress >= 2) {
				if ($state ne 'PLAYING') {
					set_state('PLAYING');
					$watchWasLive = 1;
					# "started" only here: LMS plays our item and moves.
					$log->info("started item=$watchItem url=$watchCurrent " .
						"client=" . $watchClientId . " epoch=$epoch generation=$generation");
					_report_to_ynison(0, int($elapsed * 1000), int($durationSec * 1000))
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
			_report_to_ynison(0, int($durationSec * 1000), int($durationSec * 1000))
				if $ynisonActive && $ynisonItem;
			$watchClientId = '';
			return;
		} elsif ($watchWasLive) {
			# Manual stop mid-track: legitimate user action, not a failure.
			$log->info("playback stopped by user at " . ($watchLastPos || 0) . "s of $watchCurrent");
			$watchClientId = '';
			set_state('IDLE');
			return;
		} elsif (++$watchTries > 40) {
			set_state('FAILED');
			$log->error("playback never started for $watchCurrent");
			$watchClientId = '';
			return;
		}
	}

	Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + 0.5, \&_playbackWatch);
}

# ---- P0-C: play a fixture item ---------------------------------------------------

sub play_item {
	my ($client, $item, $quality) = @_;
	return unless $client;
	$quality ||= $prefs->get('quality') || 'prefer_lossless';

	# Only an explicitly configured player (SPEC: never auto-pick).
	my $wanted = $prefs->get('player_id') || '';
	return { ok => 0, code => 'DEVICE_OFFLINE', detail => 'no player configured' }
		if $wanted eq '';

	# Guard against re-entrancy while preparing.
	return { ok => 0, code => 'BUSY' } if $state eq 'PREPARING';

	set_state('PREPARING');
	$epoch++;
	$generation++;
	my $myEpoch = $epoch;
	my $myGen   = $generation;

	Plugins::YandexConnect::Supervisor::rpc('prepare',
		{ item => $item, quality => $quality, position_ms => 0 },
		sub {
			my ($res, $err) = @_;

			# Late answers from an old epoch must not change anything.
			return if $myEpoch != $epoch || $myGen != $generation;

			if ($err) {
				set_state('FAILED');
				$log->error("prepare failed: " . ($err->{code} || '?') .
					" item=$item epoch=$myEpoch generation=$myGen");
				Plugins::YandexConnect::QueueGuard::restore($client);
				return;
			}

			my $opaque = _new_opaque($res);
			$ownsLms = 1;
			$watchItem = $res->{handle} || '';

			my $transport = $prefs->get('transport_mode') || 'custom_protocol';
			my $playUrl = $transport eq 'direct_http'
				? $opaque{$opaque}->{stream_url}
				: "yc://play/$opaque";

			set_state('PREPARED');
			$log->info("prepared handle=" . $res->{handle} .
				" codec=" . ($res->{codec} || '?') .
				" rate=" . ($res->{rate_hz} || '?') .
				" bits=" . (defined $res->{bits} ? $res->{bits} : '?') .
				" transport=$transport epoch=$myEpoch generation=$myGen");

			# Dispatch playback via the local player. Nothing further is
			# claimed here: ENQUEUED/PLAYING come from LMS events/status.
			$watchCurrent  = $playUrl;
			$watchClientId = $client->id;
			$watchTries    = 0;
			$watchLastPos  = -1;
			$watchProgress = 0;
			$watchWasLive  = 0;
			my $ok = eval {
				# Isolate the queue: the old playlist must not survive our
				# item, otherwise LMS auto-advances into foreign tracks
				# (e.g. leftover Qobuz entries) when our track ends.
				$client->execute(['playlist', 'clear']);
				$client->execute(['playlist', 'play', $playUrl]);
				1
			};
			if (!$ok || $@) {
				set_state('FAILED');
				$log->error("dispatch failed: $@");
				return;
			}
			# Paused handoff: hold the player at the app's position and
			# confirm the paused state to the server right away — silence
			# here makes the app abandon the device within ~1s.
			if ($ynisonPaused) {
				$client->execute(['pause', '1']);
				if ($ynisonProgressMs > 0) {
					$client->execute(['time', int($ynisonProgressMs / 1000)]);
				}
				_report_to_ynison(1, $ynisonProgressMs, $ynisonDurMs)
					if $ynisonActive && $ynisonItem;
			}
			set_state('DISPATCHED');
		});

	return { ok => 1, state => 'PREPARING' };
}

# Called by ProtocolHandler::getNextTrack after a successful resolve:
# the logical URI is now bound to a physical stream URL.
sub on_resolved {
	my ($url, $streamUrl) = @_;
	if ($watchCurrent && $url eq $watchCurrent) {
		$log->info("[event] RESOLVED item=$watchItem uri=$url -> $streamUrl epoch=$epoch generation=$generation");
	}
}

# Called by ProtocolHandler when LMS asks for the actual stream (the
# queue was reached and getNextTrack ran): the stream open is about to
# be requested. The definitive STREAM_OPENED comes from the helper
# origin on the actual HTTP GET.
sub on_stream_requested {
	my ($url) = @_;
	if (($state eq 'DISPATCHED' || $state eq 'ENQUEUED') && $watchCurrent && $url eq $watchCurrent) {
		$log->info("[event] STREAM_REQUESTED item=$watchItem uri=$url epoch=$epoch generation=$generation");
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
			"-" . ($d->{range_end} // '?') . " epoch=$epoch generation=$generation");
	} elsif ($op eq 'stream_progress') {
		if ($state ne 'PLAYING' && $state ne 'PAUSED') {
			set_state('STREAMING');
		}
		$log->info("[event] STREAMING item=$watchItem handle=$handle bytes=" .
			($d->{bytes} // '?') . " epoch=$epoch generation=$generation");
	} elsif ($op eq 'stream_done') {
		$log->info("[event] STREAM_DONE item=$watchItem handle=$handle bytes=" .
			($d->{bytes} // '?') . " epoch=$epoch generation=$generation");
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

# ---- release / error paths ------------------------------------------------

sub release {
	my ($client) = @_;

	# Cancel outstanding prepares and drop opaque refs.
	$epoch++;
	for my $op (keys %opaque) {
		Plugins::YandexConnect::Supervisor::rpc('cancel', { handle => $opaque{$op}->{handle} }, sub {});
		delete $opaque{$op};
	}
	$ynisonItem = '';   # the handle is gone; allow a fresh fire later

	if ($ownsLms && $client) {
		Plugins::YandexConnect::QueueGuard::restore($client);
	}
	$ownsLms = 0;
	$watchClientId = '';
	set_state('IDLE');
	$log->info("controller released playback");
	return { ok => 1 };
}

# ---- helper events (Ynison path, P1) --------------------------------------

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
		set_state($cloudActive ? 'CONNECTING' : 'IDLE');
	} elsif ($op eq 'account_info') {
		# Which Yandex account the token belongs to (login only, no
		# tokens). Priceless when "the app plays a different account".
		my $login = $msg->{data}->{login} || '?';
		$log->info("yandex account: $login");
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
		_apply_ynison_state($msg->{data});
	} elsif ($op eq 'ynison_connection_lost') {
		$log->warn("ynison connection lost: " . ($msg->{data}->{detail} || '?'));
	} elsif ($op eq 'ynison_reconnecting') {
		$log->info("ynison reconnecting in " . ($msg->{data}->{backoff_s} || '?') . "s");
	} elsif ($op eq 'ynison_error') {
		$log->warn("ynison error: " . ($msg->{data}->{detail} || '?'));
	}
}

# _apply_ynison_state mirrors the server state onto the local player.
# Rules (P0-B1):
#  - act only when the server made OUR device the active one;
#  - a new playable -> prepare + play (lossless, yc:// opaque);
#  - pause flag change -> local pause/resume;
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
		$log->info(sprintf("ynison state #%d active=%d paused=%d playable=%s title=%s dur_ms=%s progress_ms=%s adev=%s",
			$ynisonStateSeen, $activeNow, ($d->{paused} ? 1 : 0),
			($pl->{playable_id} || ''), ($pl->{title} || ''), ($d->{duration_ms} || 0),
			($d->{progress_ms} || 0), substr($adid, 0, 8)));
	}

	$ynisonActive   = $activeNow;
	$ynisonPaused   = $d->{paused} ? 1 : 0;
	$ynisonDurMs    = $d->{duration_ms} || 0;
	$ynisonProgressMs = $d->{progress_ms} || 0;
	my $pl = $d->{playable} || {};
	my $playableId = $pl->{playable_id} || '';

	my $client = $watchClientId
		? Slim::Player::Client::getClient($watchClientId)
		: _bound_client();

	if (!$client) {
		$log->warn("ynison: no bound client (player_id='" . ($prefs->get('player_id') || '') . "')");
		return;
	}

	# The session moved away from our device. If we are still driving the
	# player, stop our item — stale playback must not outlive the handoff
	# (the owner sees "the Daphile plays something else" otherwise).
	if (!$ynisonActive) {
		if ($ownsLms && $client && $state ne 'IDLE') {
			$log->info("ynison: device no longer active -> local stop");
			$client->execute(['stop']);
			release($client);
		}
		return;
	}

	# Fire on a new playable, or on any frame when the last one never
	# actually started (e.g. the frame arrived while no player was bound).
	# A paused handoff fires too: we load the item but keep it paused and
	# confirm the state to the server, otherwise the app abandons the
	# device within ~1s and moves playback back to the phone.
	if ($playableId && ($playableId ne $ynisonPlayable || ($ynisonItem eq '' && $state ne 'PLAYING' && $state ne 'STREAMING'))) {
		# The server points at a different track (or a first one).
		$ynisonPlayable = $playableId;
		return if $state eq 'PREPARING' || $state eq 'DISPATCHED';
		_play_ynison_track($client, $pl, $ynisonDurMs);
		return;
	}

	return unless $ynisonItem;     # nothing of ours is loaded yet

	# Pause/resume mirror (only for the item we're driving).
	if ($ynisonPaused && $state =~ /^(PLAYING|STREAMING|ENQUEUED|STREAM_OPENED)$/) {
		$log->info("ynison: remote pause -> local pause");
		$client->execute(['pause', '1']);
	} elsif (!$ynisonPaused && $state =~ /^(PAUSED|ENQUEUED|DISPATCHED|PREPARED|STREAM_OPENED)$/) {
		$log->info("ynison: remote resume -> local resume");
		$client->execute(['pause', '0']);
	}
}

# _play_ynison_track resolves a real track through the helper (file-info ->
# CDN URL, lossless preferred) and dispatches it via yc://.
sub _play_ynison_track {
	my ($client, $pl, $durMs) = @_;

	my $trackId = $pl->{playable_id} || '';
	my $title   = $pl->{title} || $trackId;
	return unless $trackId =~ /^\d+$/;

	set_state('PREPARING');
	$epoch++;
	$generation++;
	my $myEpoch = $epoch;
	my $myGen   = $generation;

	Plugins::YandexConnect::Supervisor::rpc('prepare',
		{ track_id => $trackId, title => $title, duration_ms => int($durMs || 0) },
		sub {
			my ($res, $err) = @_;
			return if $myEpoch != $epoch || $myGen != $generation;
			if ($err) {
				set_state('FAILED');
				$log->error("ynison prepare failed: " . ($err->{code} || '?') . " " . ($err->{detail} || ''));
				$ynisonReportedPaused = -1;
				return;
			}
			my $opaque = _new_opaque($res);
			$opaque{$opaque}->{duration_ms} ||= $durMs if $durMs;
			$ownsLms = 1;
			$ynisonItem = $res->{handle};

			my $transport = $prefs->get('transport_mode') || 'custom_protocol';
			my $playUrl = $transport eq 'direct_http'
				? $opaque{$opaque}->{stream_url}
				: "yc://play/$opaque";

			set_state('PREPARED');
			$log->info("ynison: playing track=$trackId title=$title codec=" . ($res->{codec} || '?') .
				" size=" . ($res->{size} || '?') . " transport=$transport");

			$watchCurrent  = $playUrl;
			$watchClientId = $client->id;
			$watchTries    = 0;
			$watchLastPos  = -1;
			my $ok = eval {
				# Isolate the queue: the old playlist must not survive our
				# item, otherwise LMS auto-advances into foreign tracks
				# (e.g. leftover Qobuz entries) when our track ends.
				$client->execute(['playlist', 'clear']);
				$client->execute(['playlist', 'play', $playUrl]);
				1
			};
			if (!$ok || $@) {
				set_state('FAILED');
				$log->error("dispatch failed: $@");
				return;
			}
			# Paused handoff: hold the player at the app's position and
			# confirm the paused state to the server right away — silence
			# here makes the app abandon the device within ~1s.
			if ($ynisonPaused) {
				$client->execute(['pause', '1']);
				if ($ynisonProgressMs > 0) {
					$client->execute(['time', int($ynisonProgressMs / 1000)]);
				}
				_report_to_ynison(1, $ynisonProgressMs, $ynisonDurMs)
					if $ynisonActive && $ynisonItem;
			}
			set_state('DISPATCHED');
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
	my ($paused, $progressMs, $durationMs) = @_;
	my $dur = int($durationMs || 0);
	my $prog = int($progressMs || 0);
	return if $dur <= 0;                    # no duration -> cannot report safely
	$prog = $dur if $prog > $dur;           # clamp: never exceed the duration
	Plugins::YandexConnect::Supervisor::rpc('ynison.report',
		{ paused => $paused ? 1 : 0,
		  progress_ms => $prog,
		  duration_ms => $dur },
		sub {});
}

# ---- P1 stubs (documented, not implemented) --------------------------------

sub auth_begin   { set_state('NEED_AUTH'); return { ok => 0, code => 'AUTH_REQUIRED' }; }
sub connect      { set_state('CONNECTING'); return { ok => 0, code => 'NOT_IMPLEMENTED_P1' }; }
sub resync       { return { ok => 0, code => 'NOT_IMPLEMENTED_P1' }; }
sub command      { return { ok => 0, code => 'NOT_IMPLEMENTED_P1' }; }

1;
