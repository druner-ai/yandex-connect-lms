package Plugins::YandexConnect::ProtocolHandler;

# yc:// scheme handler. URLs look like yc://play/<opaque_id> where
# opaque_id is a short random reference resolved through the Controller;
# it never contains account data or real URLs.
#
# SPEC v2 rule: LMS always relays the stream (canDirectStream = 0), so the
# player never talks to the helper directly — LMS fetches from 127.0.0.1.
#
# Contract (verified against Slim/Player/Song.pm of LMS 9.0.3 and the
# YandexMusicLMS 0.86 implementation):
#   scanUrl($class, $url, $args)     -> must call $args->{cb}->($track)
#   getNextTrack($class, $song, $successCb, $errorCb)
#        -> resolve, $song->streamUrl($realUrl), $successCb->()
#   updateOnStream(...)              -> called before every stream (re)open
#   formatOverride($class, $song)    -> tells LMS the real stream format

use strict;
use warnings;

use base qw(Slim::Player::Protocols::HTTP);

use Slim::Utils::Log;
use Plugins::YandexConnect::Controller;
use IO::Socket qw(inet_aton pack_sockaddr_in);
use POSIX qw(EINPROGRESS EWOULDBLOCK);

my $log = Slim::Utils::Log->addLogCategory({
	'category'     => 'plugin.yandexconnect',
	'defaultLevel' => 'INFO',
	'description'  => 'PLUGIN_YANDEXCONNECT',
});

sub canDirectStream {
	# Always relay through LMS: the player must never reach the helper.
	return 0;
}

sub canEnhanceHTTP {
	# Do not buffer the whole stream inside LMS (the default for HTTP
	# handlers): our streams are seekable files served with Range, and
	# streaming relay keeps pause/seek/live-progress behaviour intact.
	return 0;
}

sub new {
	my ($class, $args) = @_;

	# Song::open passes the queue URL (yc://) as args->{url}; the song's
	# streamUrl is unreliable here (LMS resets it after scanUrl), so we
	# resolve the physical URL directly from the current track's URI.
	my $song = $args->{song};
	my $track = $song ? $song->currentTrack() : undef;
	my $url   = $track ? $track->url : '';
	my $resolved = Plugins::YandexConnect::Controller::resolve_opaque($url);
	if (!$resolved) {
		$log->warn("ProtocolHandler::new: cannot resolve queue item, stream open will fail");
		return undef;
	}

	my $seek = $song->seekdata() || {};
	$log->info('RELAY_OPEN codec=' . $resolved->{codec} . ' offset=' . ($seek->{sourceStreamOffset} || 0));
	$args->{url} = $resolved->{stream_url};
	return $class->SUPER::new($args);
}

sub scanUrl {
	my ($class, $url, $args) = @_;
	# yc:// items are opaque references, not scannable folders. Hand the
	# already-queued track back so Song::getNextSong proceeds to
	# getNextTrack (same pattern as YandexMusicLMS scanUrl).
	$log->info("scanUrl (pass-through)");
	if ($args && $args->{cb}) {
		my $track = $args->{song} ? $args->{song}->currentTrack() : undef;
		$args->{cb}->($track);
	}
}

sub isAudioURL {
	# yc:// references always resolve to audio streams (P0-C: fixtures).
	return 1;
}

sub explodePlaylist {
	my ($class, $client, $url, $callback) = @_;
	# Contract (Slim::Control::Commands::playlistXitemCommand): the handler
	# expands a single URL into a track list via $callback. A yc://
	# reference expands to itself; without the callback the LMS drops the
	# play command silently (no request completion).
	if ($callback) {
		$callback->([$url]);
	} else {
		return [$url];
	}
}

sub getNextTrack {
	my ($class, $song, $successCb, $errorCb) = @_;

	my $track = $song->currentTrack();
	my $url   = $track ? $track->url : '';
	$log->info("getNextTrack: resolving item");

	my $resolved = Plugins::YandexConnect::Controller::resolve_opaque($url);
	if (!$resolved) {
		$log->error("getNextTrack: unknown or stale opaque reference");
		$errorCb->('PROBLEM_OPENING_REMOTE_URL') if $errorCb;
		return;
	}

	# The queue has reached this URL: the stream is about to open.
	Plugins::YandexConnect::Controller::on_stream_requested($url);

	# Point the song at the real (helper HTTP) stream.
	$song->streamUrl($resolved->{stream_url});
	$song->pluginData(yandex_url_resolved_at => time());

	# Byte-level seek data: the helper serves seekable files with Range.
	# Without audio_offset/audio_size LMS restarts from 0 on every seek.
	eval {
		$track->audio_offset(0)            if $track->can('audio_offset');
		$track->audio_size($resolved->{size} || 0) if $track->can('audio_size');
		# 0.0.26 F7 (astra-6.3 P0): StreamingController restarts the whole
		# stream when Song::duration is unknown; HTTP offset math also
		# needs the bitrate. Without these a seek lands at 0 (range=0-).
		my $durSec = ($resolved->{duration_ms} || 0) / 1000;
		$song->duration($durSec) if $song->can('duration') && $durSec > 0;
		my $size = $resolved->{size} || 0;
		my $br = ($size > 0 && $durSec > 0) ? int($size * 8 / $durSec) : 0;
		my $rateHz = $resolved->{rate_hz} || 0;
		$br ||= int($rateHz * ($resolved->{bits} || 16) * ($resolved->{channels} || 2)) if $rateHz;
		$song->bitrate($br) if $song->can('bitrate') && $br > 0;
	};

	# RESOLVED: the logical URI now has a physical stream URL.
	Plugins::YandexConnect::Controller::on_resolved($url, $resolved->{stream_url});

	$log->info("getNextTrack: resolved codec=" . ($resolved->{codec} || '?'));
	$successCb->();
}

sub updateOnStream {
	my ($class, $song, $successCb, $errorCb) = @_;

	my $track = $song->currentTrack();
	my $url   = $track ? $track->url : '';

	# The real stream URL was set by getNextTrack on the same song; nothing
	# to re-resolve for fixture streams (handles stay valid for the session).
	my $resolved = Plugins::YandexConnect::Controller::resolve_opaque($url);
	if (!$resolved) {
		$errorCb->('PROBLEM_OPENING_REMOTE_URL') if $errorCb;
		return;
	}
	$successCb->();
}

sub formatOverride {
	my ($class, $song) = @_;

	my $track = $song->currentTrack();
	my $url   = $track ? $track->url : '';
	my $resolved = Plugins::YandexConnect::Controller::resolve_opaque($url);
	return undef unless $resolved;

	my $codec = $resolved->{codec} || 'flac';
	return 'flc' if $codec eq 'flac';   # FLAC native, matches Native+ on the stand
	return 'mp3' if $codec eq 'mp3';
	return undef;
}

sub getFormatForURL {
	my ($class, $url) = @_;

	my $resolved = Plugins::YandexConnect::Controller::resolve_opaque($url);
	return undef unless $resolved;

	my $codec = $resolved->{codec} || 'flac';
	return 'flc' if $codec eq 'flac';
	return 'mp3' if $codec eq 'mp3';
	return undef;
}

sub getMetadataFor {
	my ($class, $client, $url) = @_;

	my $resolved = Plugins::YandexConnect::Controller::resolve_opaque($url);
	# Queries::statusQuery dclones this even for a released, stopped item.
	# Metadata must be a reference; never revive an expired playback handle.
	return {} unless $resolved;

	return {
		type     => 'track',
		title    => $resolved->{title}  || 'Yandex Music',
		artist   => $resolved->{artist} || '',
		album    => $resolved->{album}  || '',
		duration => ($resolved->{duration_ms} || 0) / 1000,
	};
}

1;
