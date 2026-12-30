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
	return ($prefs, qw(enabled device_name player_id quality));
}

sub handler {
	my ($class, $client, $paramRef, $callback) = @_;

	# POST actions (all idempotent for P0; controller/automaton changes come with P1).
	if ($paramRef->{'saveSettings'}) {
		# Slim::Web::Settings::Base would do this; we mirror it for the fields we own.
		$prefs->set('enabled', $paramRef->{'enabled'} ? 1 : 0);
		$prefs->set('device_name', $paramRef->{'device_name'} // 'Daphile Hi-Fi');
		$prefs->set('quality', $paramRef->{'quality'} // 'prefer_lossless');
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

	if ($paramRef->{'saveSettings'} && $paramRef->{'player'}) {
		$prefs->set('player_id', $paramRef->{'player'});
	}

	# P0-C stand button: play a fixture item through yc:// (test mode only).
	if ($paramRef->{'play_fixture'}) {
		my $item = $paramRef->{'fixture_item'} || 'q1';
		my $player = Slim::Player::Client::getClient($prefs->get('player_id'));
		my $res = $player
			? Plugins::YandexConnect::Controller::play_item($player, $item)
			: { ok => 0, code => 'DEVICE_OFFLINE', detail => 'player not configured' };
		$paramRef->{'env_check_result'} = 'play_fixture: ' . ($res->{ok} ? 'PREPARING (see log)' : 'FAILED ' . ($res->{code} || '?'));
	}

	# Data for the template.
	$paramRef->{'helper_status'} = Plugins::YandexConnect::Supervisor::status_text();
	$paramRef->{'helper_version'} = Plugins::YandexConnect::Supervisor::helper_version();
	$paramRef->{'device_id'} = $prefs->get('device_id') || '';
	$paramRef->{'controller_state'} = Plugins::YandexConnect::Controller::state();
	my @players;
	for my $client (Slim::Player::Client::clients()) {
		push @players, { id => $client->id, name => $client->name };
	}
	$paramRef->{'players'} = \@players;
	$paramRef->{'selected_player'} = $prefs->get('player_id') || '';

	$class->SUPER::handler($client, $paramRef, $callback);
}

1;
