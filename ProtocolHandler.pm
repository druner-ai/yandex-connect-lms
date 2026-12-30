package Plugins::YandexConnect::ProtocolHandler;

# yc:// scheme handler. URLs look like yc://play/<opaque_id> where
# opaque_id is a short random reference resolved through the Controller;
# it never contains account data or real URLs.
#
# SPEC v2 rule: LMS always relays the stream (canDirectStream = 0), so the
# player never talks to the helper directly — LMS fetches from 127.0.0.1.

use strict;
use warnings;

use base qw(Slim::Player::Protocols::HTTP);

use Slim::Utils::Log;
use Plugins::YandexConnect::Controller;

my $log = Slim::Utils::Log->addLogCategory({
	'category'     => 'plugin.yandexconnect',
	'defaultLevel' => 'INFO',
	'description'  => 'PLUGIN_YANDEXCONNECT',
});

# URL -> { codec, content_type, rate, bits, channels, duration_ms, meta }
my %formats;

sub getNextTrack {
	my ($class, $client, $url) = @_;

	my $resolved = Plugins::YandexConnect::Controller::resolve_opaque($url);
	return undef unless $resolved;

	my $track = {
		url          => $resolved->{stream_url},
		content_type => $resolved->{content_type},
		title        => $resolved->{title}    || 'Yandex Music',
		artist       => $resolved->{artist}   || '',
		album        => $resolved->{album}    || '',
		cover        => $resolved->{cover},
		duration     => ($resolved->{duration_ms} || 0) / 1000,
		bitrate      => $resolved->{bitrate},
		samplesize   => $resolved->{bits},
		samplerate   => $resolved->{rate_hz},
	};

	$formats{$url} = {
		codec        => $resolved->{codec},
		content_type => $resolved->{content_type},
		rate         => $resolved->{rate_hz},
		bits         => $resolved->{bits},
	};

	return $track;
}

sub canDirectStream {
	# Always relay through LMS: the player must never reach the helper.
	return 0;
}

sub getFormatForURL {
	my ($class, $url) = @_;

	my $f = $formats{$url} || {};
	if ($f->{codec} eq 'flac') {
		return 'flc';          # FLAC native, matches Native+ on the stand
	} elsif ($f->{codec} eq 'mp3') {
		return 'mp3';
	}
	return undef;
}

sub getMetadataFor {
	my ($class, $client, $url) = @_;

	my $resolved = Plugins::YandexConnect::Controller::resolve_opaque($url);
	return undef unless $resolved;

	return {
		type     => 'track',
		title    => $resolved->{title}  || 'Yandex Music',
		artist   => $resolved->{artist} || '',
		album    => $resolved->{album}  || '',
		duration => ($resolved->{duration_ms} || 0) / 1000,
	};
}

sub scanUrl {
	# yc:// items are opaque references, not scannable folders.
	return undef;
}

sub explodePlaylist {
	return undef;
}

1;
