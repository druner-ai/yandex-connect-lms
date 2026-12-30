package Plugins::YandexConnect::Controller;

# Single owner of the state machine and LMS commands (SPEC v2 §5).
#
# States: OFF, NEED_AUTH, CONNECTING, IDLE, PREPARING, PLAYING, PAUSED,
#         RECOVERING, ERROR.
# Flags cloud_active and owns_lms are distinct: the app may be connected
# without us touching local playback, and vice versa.
#
# P0 scope: local fixture playback through yc:// (P0-C). Ynison wiring
# (auth/connect/resync) activates in P1 — methods exist but are stubs.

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

# opaque_id -> prepared stream (resolved by the ProtocolHandler)
my %opaque;

sub state        { return $state }
sub cloud_active { return $cloudActive }
sub owns_lms     { return $ownsLms }

sub set_state {
	my ($new) = @_;
	$log->info("controller state: $state -> $new") if $new ne $state;
	$state = $new;
}

# ---- P0-C: play a fixture item through yc:// ---------------------------------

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
				set_state('ERROR');
				$log->error("prepare failed: " . ($err->{code} || '?'));
				Plugins::YandexConnect::QueueGuard::restore($client);
				return;
			}

			my $opaque = _new_opaque($res);
			$ownsLms = 1;

			# Start playback via the local player. PLAYING is confirmed by
			# LMS state, not by sending the command (SPEC).
			$client->execute(['playlist', 'play', "yc://play/$opaque"]);
			set_state('PLAYING');
			$log->info("started yc://play/$opaque on " . $client->id);
		});

	return { ok => 1, state => 'PREPARING' };
}

sub _new_opaque {
	my ($res) = @_;

	my @chars = ('a'..'z', 'A'..'Z', '0'..'9');
	my $opaque = join('', map { $chars[int(rand(@chars))] } 1..12);

	my $addr = Plugins::YandexConnect::Supervisor::helper_addr();

	$opaque{$opaque} = {
		stream_url    => "http://$addr/v1/audio/" . $res->{handle},
		codec         => $res->{codec} || 'flac',
		content_type  => ($res->{codec} || '') eq 'mp3' ? 'audio/mpeg' : 'audio/flac',
		rate_hz       => $res->{rate_hz},
		bits          => $res->{bits},
		channels      => $res->{channels},
		duration_ms   => $res->{duration_ms},
		handle        => $res->{handle},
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

	if ($ownsLms && $client) {
		Plugins::YandexConnect::QueueGuard::restore($client);
	}
	$ownsLms = 0;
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
	} elsif ($op eq 'connection') {
		$cloudActive = $msg->{data}->{connected} ? 1 : 0;
		set_state($cloudActive ? 'CONNECTING' : 'IDLE');
	} elsif ($op eq 'stream_error') {
		set_state('ERROR');
	}
}

# ---- P1 stubs (documented, not implemented) --------------------------------

sub auth_begin   { set_state('NEED_AUTH'); return { ok => 0, code => 'AUTH_REQUIRED' }; }
sub connect      { set_state('CONNECTING'); return { ok => 0, code => 'NOT_IMPLEMENTED_P1' }; }
sub resync       { return { ok => 0, code => 'NOT_IMPLEMENTED_P1' }; }
sub command      { return { ok => 0, code => 'NOT_IMPLEMENTED_P1' }; }

1;
