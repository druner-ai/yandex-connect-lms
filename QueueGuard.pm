package Plugins::YandexConnect::QueueGuard;

# Temporary ownership of playback: snapshot of the local queue before we
# take over, and safe restore when we release.
#
# P0 scope: snapshot = current URL + position + shuffle/repeat + status;
# restore = play back that URL at the stored position (no autostart
# policy from SPEC is enforced by the controller, not here).
# Full queue order/repeats restoration lands in P1/P3 (documented).

use strict;
use warnings;

use Slim::Utils::Log;

my $log = Slim::Utils::Log->addLogCategory({
	'category'     => 'plugin.yandexconnect',
	'defaultLevel' => 'INFO',
	'description'  => 'PLUGIN_YANDEXCONNECT',
});

my %snapshots;   # player_id -> snapshot

sub capture {
	my ($client) = @_;
	return undef unless $client;

	my $id = $client->id;
	my $status = $client->execute(['status', 0, 100]);

	# 'status' response: playlist_loop entries + 'playlist index',
	# 'time', 'mode' (paused), 'playlist shuffle'/'playlist repeat'.
	my ($cur, $index, $time, $paused, $shuffle, $repeat);
	if ($status && ref($status) eq 'HASH') {
		$index = $status->{'playlist index'} || 0;
		$time  = $status->{'time'} || 0;
		$paused = (($status->{'mode'} || '') eq 'pause') ? 1 : 0;
		$shuffle = $status->{'playlist shuffle'} || 0;
		$repeat  = $status->{'playlist repeat'} || 0;
	}

	# Current URL: ask the player for its current playlist item.
	my $titles = $client->execute(['status', 0, 100]);
	if ($titles && ref($titles) eq 'HASH' && ref($titles->{'playlist_loop'}) eq 'ARRAY') {
		my $n = scalar @{$titles->{'playlist_loop'}};
		if ($n) {
			$index = $titles->{'playlist index'} // $index;
			$cur = $titles->{'playlist_loop'}->[$index] if defined $titles->{'playlist_loop'}->[$index];
		}
	}

	my $snap = {
		url      => $cur,
		index    => $index,
		time     => $time,
		paused   => $paused,
		shuffle  => $shuffle,
		repeat   => $repeat,
		has_item => defined $cur ? 1 : 0,
	};
	$snapshots{$id} = $snap;

	$log->info("queue snapshot captured for $id: " . ($snap->{url} || '(empty)'));
	return $snap;
}

sub get {
	my ($client) = @_;
	return $client ? ($snapshots{$client->id} || undef) : undef;
}

sub restore {
	my ($client) = @_;
	return 0 unless $client;

	my $snap = delete $snapshots{$client->id};
	return 0 unless $snap && $snap->{has_item} && $snap->{url};

	# Resume the saved source at the saved position; shuffle/repeat flags
	# are restored when they were on (single-item-safe for P0).
	$client->execute(['playlist', 'play', $snap->{url}]);
	$client->execute(['time', $snap->{time}]) if $snap->{time};
	if ($snap->{paused}) {
		$client->execute(['pause']);
	}
	$client->execute(['playlist', 'shuffle', 0]) if !$snap->{shuffle};
	$client->execute(['playlist', 'repeat', 0]) if !$snap->{repeat};

	$log->info("queue restored for " . $client->id . ": " . $snap->{url} . " at " . $snap->{time} . "s");
	return 1;
}

sub clear {
	my ($client) = @_;
	return unless $client;
	delete $snapshots{$client->id};
}

sub has {
	my ($client) = @_;
	return $client ? exists $snapshots{$client->id} : 0;
}

1;
