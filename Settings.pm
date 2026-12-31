package Plugins::YandexConnect::Settings;

# Settings page: status, environment check (helper --self-test), player binding.
# CSRF: forms carry `rand` and the POST goes through Slim::Web::Settings'
# standard handler pipeline (Slim::Web::HTTP checks the token for /settings pages).

use strict;
use warnings;

use base qw(Slim::Web::Settings);

use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string);
use Slim::Utils::Log;

use Plugins::YandexConnect::Supervisor;
use Plugins::YandexConnect::Controller;
use Slim::Player::Client;

my $log = Slim::Utils::Log->addLogCategory({
	'category'     => 'plugin.yandexconnect',
	'defaultLevel' => 'INFO',
	'description'  => 'PLUGIN_YANDEXCONNECT',
});

my $prefs = preferences('plugin.yandexconnect');

sub name {
	return 'PLUGIN_YANDEXCONNECT';
}

sub page {
	return 'plugins/YandexConnect/settings/basic.html';
}

sub prefs {
	return ($prefs, qw(enabled device_name player_id quality transport_mode fixture_realtime));
}

sub handler {
	my ($class, $client, $paramRef, $callback) = @_;

	# POST actions (all idempotent for P0; controller/automaton changes come with P1).
	# NOTE: fields are named pref_* in the template, so the Slim::Web::Settings
	# framework saves them itself; here we only apply non-pref defaults.
	if ($paramRef->{'saveSettings'}) {
		# Slim::Web::Settings::Base would do this; we mirror it for the fields we own.
		$prefs->set('device_name', defined $paramRef->{'pref_device_name'} && $paramRef->{'pref_device_name'} ne ''
			? $paramRef->{'pref_device_name'} : 'Daphile Hi-Fi');
		$prefs->set('quality', $paramRef->{'pref_quality'} || 'prefer_lossless');
		# Diagnostic-only switch: yc:// custom protocol vs direct helper HTTP URL.
		if ($paramRef->{'pref_transport_mode'} &&
				$paramRef->{'pref_transport_mode'} =~ /^(custom_protocol|direct_http)$/) {
			$prefs->set('transport_mode', $paramRef->{'pref_transport_mode'});
		}
		# Diagnostic-only: realtime fixture delivery (playback tests).
		$prefs->set('fixture_realtime', $paramRef->{'pref_fixture_realtime'} ? 1 : 0);
	}

	if ($paramRef->{'env_check'}) {
		$paramRef->{'env_check_result'} = Plugins::YandexConnect::Supervisor::env_check($prefs);
	}

	if ($paramRef->{'reconnect'}) {
		Plugins::YandexConnect::Supervisor::restart();
		$paramRef->{'env_check_result'} = 'helper restart requested';
	}

	if ($paramRef->{'release_player'}) {
		$prefs->set('player_id', '');
		$paramRef->{'env_check_result'} = 'player released';
	}

	if ($paramRef->{'play_fixture'}) {
		my $item = $paramRef->{'fixture_item'} || 'q1';
		my $playerId = $paramRef->{'pref_player_id'} || $prefs->get('player_id');
		if ($playerId && !$prefs->get('player_id')) {
			$prefs->set('player_id', $playerId);
		}
		my $player = Slim::Player::Client::getClient($playerId);
		my $res = $player
			? Plugins::YandexConnect::Controller::play_item($player, $item)
			: { ok => 0, code => 'DEVICE_OFFLINE', detail => 'player not configured' };
		$paramRef->{'env_check_result'} = 'play_fixture: ' . ($res->{ok} ? 'PREPARING (see log)' : 'FAILED ' . ($res->{code} || '?'));
	}

	# Yandex Music sign-in (P0-B1): OAuth device flow driven from this page.
	# The page POSTs auth.begin -> user gets a code; auth.poll checks for
	# completion. The access token itself is never shown nor logged.
	my $finish = sub {
		$paramRef->{'helper_status'} = Plugins::YandexConnect::Supervisor::status_text();
		$paramRef->{'helper_version'} = Plugins::YandexConnect::Supervisor::helper_version();
		$paramRef->{'device_id'} = $prefs->get('device_id') || '';
		$paramRef->{'controller_state'} = Plugins::YandexConnect::Controller::state();
		my @players;
		for my $cl (Slim::Player::Client::clients()) {
			push @players, { id => $cl->id, name => $cl->name };
		}
		$paramRef->{'players'} = \@players;
		$paramRef->{'selected_player'} = $prefs->get('player_id') || '';
		$paramRef->{'transport_mode'} = $prefs->get('transport_mode') || 'custom_protocol';
		$paramRef->{'fixture_realtime'} = $prefs->get('fixture_realtime') || 0;
		$class->SUPER::handler($client, $paramRef, $callback);
	};

	if ($paramRef->{'auth_begin'}) {
		# Synchronous: the helper answers in ~1s; an async deferred render
		# cannot work on LMS 9 settings pages (see Supervisor::rpc_wait).
		my ($res, $err) = Plugins::YandexConnect::Supervisor::rpc_wait('auth.begin', {}, 6);
		if ($err) {
			$paramRef->{'auth_message'} = 'error: ' . ($err->{detail} || $err->{code});
		} else {
			$paramRef->{'auth_message'} = sprintf('Введите код %s на %s, затем нажмите «Проверить».',
				$res->{user_code}, $res->{verification_url});
			$paramRef->{'auth_pending'} = 1;
		}
		# fall through to the synchronous render at the bottom
	}

	if ($paramRef->{'auth_poll'}) {
		my ($res, $err) = Plugins::YandexConnect::Supervisor::rpc_wait('auth.poll', {}, 6);
		if ($err) {
			my $d = $err->{detail} || '';
			$paramRef->{'auth_message'} = 'Пока не подтверждено. Введите код и нажмите «Проверить» снова.'
				if $d =~ /authorization_pending|slow_down/;
			$paramRef->{'auth_message'} ||= 'error: ' . ($d || $err->{code});
			$paramRef->{'auth_pending'} = 1;
		} else {
			$paramRef->{'auth_message'} = 'Вход выполнен. Ynison подключается.';
			$paramRef->{'auth_pending'} = 0;
		}
	}

	# Data for the template.
	$finish->();
}

1;
