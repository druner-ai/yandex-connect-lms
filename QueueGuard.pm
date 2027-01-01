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
use Slim::Utils::Timers;
use Slim::Player::Playlist;

my $log = Slim::Utils::Log->addLogCategory({
	'category'     => 'plugin.yandexconnect',
	'defaultLevel' => 'INFO',
	'description'  => 'PLUGIN_YANDEXCONNECT',
});

my %snapshots;    # player_id -> snapshot
my $sessionSeq = 0;   # snapshot session counter (diagnostics)

sub capture {
	my ($client) = @_;
	return undef unless $client;

	# Session semantics: the FIRST snapshot of an ownership session wins.
	return $snapshots{$client->id} if $snapshots{$client->id};

	my $id = $client->id;
	# execute() returns the Slim::Control::Request OBJECT — the result
	# hash lives behind getResult(). Hash access on the object yields
	# nothing (observed: items=0 / empty captures on the real LMS).
	my $status = $client->execute(['status', 0, 100]);
	$status = $status->getResult() if $status && ref($status) && eval { $status->can('getResult') };
	$status = {} unless $status && ref($status) eq 'HASH';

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
	my $itemCount = 0;
	my $titles = $client->execute(['status', 0, 100]);
	$titles = $titles->getResult() if $titles && ref($titles) && eval { $titles->can('getResult') };
	$titles = {} unless $titles && ref($titles) eq 'HASH';
	if ($titles && ref($titles) eq 'HASH' && ref($titles->{'playlist_loop'}) eq 'ARRAY') {
		$itemCount = scalar @{$titles->{'playlist_loop'}};
		if ($itemCount) {
			$index = $titles->{'playlist index'} // $index;
			$index = 0 if $index < 0 || $index >= $itemCount;
			my $item = $titles->{'playlist_loop'}->[$index];
			# playlist_loop items are hashrefs ({url, title, ...}).
			$cur = ref($item) eq 'HASH' ? ($item->{url} || undef) : $item;
		}
	}
	# Root-cause diagnostic: what the status query really returned on this
	# LMS (playlist_loop may be absent from execute() responses).
	my @keys = ($titles && ref($titles) eq 'HASH') ? sort keys %$titles : ('<' . (ref($titles) || 'undef') . '>');
	$log->info("[diag] capture status keys: " . join(',', @keys));
	# Fallback: the playlist API (same source restore() trusts) when
	# playlist_loop did not arrive.
	if (!defined $cur) {
		$cur = eval { Slim::Player::Playlist::url($client) } || undef;
		my $cnt = eval { Slim::Player::Playlist::count($client) } || 0;
		$itemCount = $cnt if $cnt;
		$log->info("[diag] capture fallback: url=" . ($cur || '(none)') . " count=$cnt");
	}

	my $snap = {
		session    => ++$sessionSeq,
		url        => $cur,
		index      => $index,
		time       => $time,
		paused     => $paused,
		shuffle    => $shuffle,
		repeat     => $repeat,
		item_count => $itemCount,
		has_item   => defined $cur ? 1 : 0,
		at         => time(),
	};
	$snapshots{$id} = $snap;

	if ($snap->{has_item}) {
		$log->info("SNAPSHOT_CAPTURED session=$snap->{session} player=$id " .
			"items=$snap->{item_count} index=$snap->{index} pos=$snap->{time} paused=$snap->{paused}");
	} else {
		$log->info("SNAPSHOT_CAPTURED_EMPTY session=$snap->{session} player=$id items=$snap->{item_count} " .
			"(queue empty at capture)");
	}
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
		exists    => 1,
		session   => int($s->{session} || 0),
		protocol  => ($u =~ m{^(yc|yandexmusic|qobuz|file|http)s?://}) ? $1 : ($u ne '' ? 'other' : 'empty'),
		item_count => int($s->{item_count} || 0),
		index     => int($s->{index} || 0),
		time      => 0 + ($s->{time} || 0),
		paused    => int($s->{paused} || 0),
		shuffle   => int($s->{shuffle} || 0),
		repeat    => int($s->{repeat} || 0),
		has_item  => int($s->{has_item} || 0),
		age       => int(time() - $s->{at}),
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
	# The pause lands before the stream opens, so LMS resets it to play;
	# re-apply a couple of times until it sticks (one-shot timers).
	$client->execute(['playlist', 'clear']);
	$client->execute(['playlist', 'play', $snap->{url}]);
	$client->execute(['time', $snap->{time}]) if $snap->{time};
	$client->execute(['pause', '1']);
	Slim::Utils::Timers::setTimer(undef, time() + 1.2,
		sub { $client->execute(['pause', '1']) if $client });
	Slim::Utils::Timers::setTimer(undef, time() + 2.8,
		sub { $client->execute(['pause', '1']) if $client });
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
