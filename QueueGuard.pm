package Plugins::YandexConnect::QueueGuard;

# Temporary ownership of playback: snapshot of the local queue before we
# take over, and safe restore when we release.
#
# 0.0.25 ownership semantics (review directive F7):
#  - the snapshot of the ORIGINAL queue is taken ONCE per ownership
#    session (capture() is a no-op while a snapshot already exists);
#    Yandex A -> B -> C transitions must not replace it;
#  - restore() loads the original item back WITHOUT autostart (paused),
#    only when the queue is still ours or empty — it must never
#    overwrite a newer local choice of the user;
#  - yc:// snapshots are never restored (released handles).
#
# P0 scope: snapshot = current URL + position + shuffle/repeat + status.
# Full queue order/repeats restoration lands in P1/P3 (documented).

use strict;
use warnings;

use Slim::Utils::Log;
use Slim::Player::Playlist;

my $log = Slim::Utils::Log->addLogCategory({
	'category'     => 'plugin.yandexconnect',
	'defaultLevel' => 'INFO',
	'description'  => 'PLUGIN_YANDEXCONNECT',
});

my %snapshots;   # player_id -> snapshot

sub capture {
	my ($client) = @_;
	return undef unless $client;

	# Session semantics: the FIRST snapshot of an ownership session wins.
	return $snapshots{$client->id} if $snapshots{$client->id};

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
			my $item = $titles->{'playlist_loop'}->[$index];
			# playlist_loop items are hashrefs ({url, title, ...}).
			$cur = ref($item) eq 'HASH' ? ($item->{url} || undef) : $item;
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
		at       => time(),
	};
	$snapshots{$id} = $snap;

	$log->info("SNAPSHOT_CAPTURED for $id: " . ($snap->{url} || '(empty)'));
	return $snap;
}

sub get {
	my ($client) = @_;
	return $client ? ($snapshots{$client->id} || undef) : undef;
}

sub has {
	my ($client) = @_;
	return $client ? exists $snapshots{$client->id} : 0;
}

sub describe {
	# Diagnostics (test hook): snapshot contents without secrets.
	my ($client) = @_;
	return { exists => 0 } unless $client && exists $snapshots{$client->id};
	my $s = $snapshots{$client->id};
	my $u = $s->{url} || '';
	$u =~ s{^(\w+://[^/]+/).*}{$1<...>} if $u =~ m{^https?://};
	return {
		exists   => 1,
		protocol => ($u =~ m{^(yc|yandexmusic|qobuz|file|http)s?://}) ? $1 : ($u ne '' ? 'other' : 'empty'),
		index    => $s->{index},
		time     => $s->{time},
		paused   => $s->{paused},
		shuffle  => $s->{shuffle},
		repeat   => $s->{repeat},
		has_item => $s->{has_item},
		age      => time() - $s->{at},
	};
}

sub restore {
	my ($client) = @_;
	return 0 unless $client;

	my $id  = $client->id;
	my $snap = delete $snapshots{$id};
	return 0 unless $snap && $snap->{has_item} && $snap->{url};

	# Never restore our own released handles.
	if ($snap->{url} =~ m{^yc://}) {
		$log->info("SNAPSHOT_DISCARDED for $id: yc:// snapshot (released handle)");
		return 0;
	}

	# Restore is allowed only when the queue is still ours (our yc:// item
	# about to be released) or empty. A newer local user choice wins.
	my $cur = eval { Slim::Player::Playlist::url($client) } || '';
	my $allowed = ($cur eq '') || ($cur =~ m{^yc://}) || ($cur eq $snap->{url});
	if (!$allowed) {
		$log->info("SNAPSHOT_DISCARDED for $id: user started something else (current is not ours)");
		return 0;
	}

	# Rebuild the original item WITHOUT autostart: load, seek, pause.
	$client->execute(['playlist', 'clear']);
	$client->execute(['playlist', 'play', $snap->{url}]);
	$client->execute(['time', $snap->{time}]) if $snap->{time};
	$client->execute(['pause', '1']);
	$client->execute(['playlist', 'shuffle', 0]) if !$snap->{shuffle};
	$client->execute(['playlist', 'repeat', 0]) if !$snap->{repeat};

	$log->info("SNAPSHOT_RESTORED for $id (paused, no autostart)");
	return 1;
}

sub discard {
	my ($client) = @_;
	return unless $client;
	my $id = $client->id;
	if (delete $snapshots{$id}) {
		$log->info("SNAPSHOT_DISCARDED for $id (explicit)");
	}
}

sub clear {
	my ($client) = @_;
	return unless $client;
	delete $snapshots{$client->id};
}

1;
