package Plugins::YandexConnect::QueueGuard;

# Temporary ownership of playback: snapshot of the local queue before we
# take over, and safe restore when we release.
#
# 0.0.25 ownership semantics (review directive F7):
#  - the snapshot of the ORIGINAL queue is taken ONCE per ownership
#    session (capture() is a no-op while a snapshot already exists);
#    Yandex A -> B -> C transitions must not replace it;
#  - restore the entire playlist and its shuffle permutation, but only
#    if the exact captured session still controls the only queue item;
#  - never issue play or schedule a future pause.

use strict;
use warnings;

use Slim::Utils::Log;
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
	# LMS 9.0.3 Request::getResult takes a key. '-' selects just the
	# current row; the full playlist is copied below, without a 100-row cap.
	my $status = $client->execute(['status', '-', 1, 'tags:u']);
	$status = $status->getResults() if $status && ref($status) ne 'HASH';
	return unless ref($status) eq 'HASH';
	my $index = $status->{playlist_cur_index} // 0;
	my $time = $status->{time} // 0;
	my $paused = ($status->{mode} || '') eq 'pause' ? 1 : 0;
	my $shuffle = $status->{'playlist shuffle'} // 0;
	my $repeat = $status->{'playlist repeat'} // 0;
	my @items = @{Slim::Player::Playlist::playList($client)};
	my @order = @{Slim::Player::Playlist::shuffleList($client)};
	my $itemCount = scalar @items;
	my $cur = Slim::Player::Playlist::url($client);

	my $snap = {
		session    => ++$sessionSeq,
		url        => $cur,
		items      => \@items,
		order      => \@order,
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
	my ($client, $expected) = @_;
	return 0 unless $client;
	my $id = $client->id;
	my $s = delete $snapshots{$id};
	return 0 unless $s && $s->{has_item} && $s->{url};
	my $cur = Slim::Player::Playlist::url($client) || '';
	if (!$expected || $cur ne $expected || !$client->isStopped()
			|| Slim::Player::Playlist::count($client) != 1
			|| grep { (ref($_) ? $_->url : $_) =~ m{^yc://} } @{$s->{items}}) {
		$log->info("SNAPSHOT_DISCARDED for $id: queue changed or expired");
		return 0;
	}

	# Same representation as LMS Playlist::copyPlaylist. Do not replay URLs
	# through playlist add/play (asynchronous plugins, possible autostart).
	my $ctl = $client->controller;
	Slim::Player::Playlist::shuffle($client, $s->{shuffle});
	Slim::Player::Playlist::repeat($client, $s->{repeat});
	@{Slim::Player::Playlist::playList($client)} = @{$s->{items}};
	@{Slim::Player::Playlist::shuffleList($client)} = @{$s->{order}};
	$ctl->resetSongqueue($s->{index});
	Slim::Player::Playlist::refreshPlaylist($client, $s->{index});

	# LMS 9.0.3 ignores pause/time on STOPPED. Restore its normal PAUSED-IDLE
	# state for seekable local files only. _JumpOrResume reopens at resumeTime
	# on an explicit user Play. No player command, stream or fade timer here.
	# For a remote or unknown handler leave the selection stopped: its URI
	# may require a fresh asynchronous getNextTrack before it can be opened.
	if ($s->{url} =~ m{^file://} && $ctl->playingSong && $ctl->isStopped
			&& $ctl->can('_setPlayingState') && $ctl->can('PAUSED')
			&& exists $ctl->{resumeTime} && !$ctl->{streamingState}) {
		$ctl->{resumeTime} = 0 + $s->{time};
		$ctl->_setPlayingState(Slim::Player::StreamingController::PAUSED());
	}
	$log->info("SNAPSHOT_RESTORED session=$s->{session} items=$s->{item_count} " .
		"index=$s->{index} pos=$s->{time} paused=" . ($client->isPaused ? 1 : 0) . " no autostart");
	return 1;
}

sub discard_id {
	my ($id) = @_;
	delete $snapshots{$id} if $id;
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
