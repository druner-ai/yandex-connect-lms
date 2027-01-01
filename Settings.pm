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
use Plugins::YandexConnect::QueueGuard;
use Slim::Player::Client;
use JSON::XS ();

my $log = Slim::Utils::Log->addLogCategory({
	'category'     => 'plugin.yandexconnect',
	'defaultLevel' => 'INFO',
	'description'  => 'PLUGIN_YANDEXCONNECT',
});

my $prefs = preferences('plugin.yandexconnect');
my $lastHelperRestartAt = 0;   # dedup: reconnect sticks in client params (see handler)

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
		# Dedup guard: Slim::Web::HTTP merges $client->params into paramRef,
		# so a single reconnect POST can STICK in the client context and
		# arrive with every later request on the same keep-alive connection
		# (observed: helper restarted on every test-driver status poll and
		# broke takeover windows). Restart at most once per 10 s.
		if (time() - $lastHelperRestartAt < 10) {
			$log->info("helper restart suppressed (reconnect stuck in client params)");
		} else {
			Plugins::YandexConnect::Supervisor::restart();
			$lastHelperRestartAt = time();
			$paramRef->{'env_check_result'} = 'helper restart requested';
		}
	}

	if ($paramRef->{'release_player'}) {
		$prefs->set('player_id', '');
		$paramRef->{'env_check_result'} = 'player released';
	}

	# ---- test hooks (0.0.25) --------------------------------------------------
	# Synthetic Ynison/helper events through the REAL Controller path, and
	# introspection of the ownership machinery. ONLY active when the helper
	# runs in fixture mode (diagnostic zip / isolated stand) — the release
	# build on a live Daphile refuses every action here.
	if ($paramRef->{'test_action'}) {
		my $mode = Plugins::YandexConnect::Supervisor::helper_mode() || '';
		if ($mode ne 'fixture') {
			$paramRef->{'env_check_result'} = 'TEST_HOOK_DISABLED (mode=' . $mode . ')';
		} else {
			my $action = $paramRef->{'test_action'};
			if ($action eq 'state') {
				my $frame = eval { JSON::XS->new->utf8->decode($paramRef->{'test_frame'} || '{}') };
				if (!$frame || ref($frame) ne 'HASH') {
					$paramRef->{'env_check_result'} = 'test_state: BAD_FRAME';
				} else {
					Plugins::YandexConnect::Controller::on_helper_event({ op => 'ynison_state', data => $frame });
					$paramRef->{'env_check_result'} = 'test_state: injected';
				}
			} elsif ($action eq 'event') {
				my $op  = $paramRef->{'test_op'} || '';
				my $data = eval { JSON::XS->new->utf8->decode($paramRef->{'test_data'} || '{}') };
				$data = {} if !$data || ref($data) ne 'HASH';
				Plugins::YandexConnect::Controller::on_helper_event({ op => $op, data => $data });
				$paramRef->{'env_check_result'} = "test_event: injected op=$op";
			} elsif ($action eq 'status') {
				$paramRef->{'env_check_result'} = 'test_status: ' .
					JSON::XS->new->utf8->encode(Plugins::YandexConnect::Controller::diag_state());
			} elsif ($action eq 'reset') {
				Plugins::YandexConnect::Controller::test_reset();
				$paramRef->{'env_check_result'} = 'test_reset: done';
			} elsif ($action eq 'client_new') {
				Plugins::YandexConnect::Controller::test_client_new();
				$paramRef->{'env_check_result'} = 'test_client_new: done';
			} elsif ($action eq 'snapshot') {
				my $playerId = $prefs->get('player_id') || '';
				my $player = $playerId ? Slim::Player::Client::getClient($playerId) : undef;
				my $snap = $player ? Plugins::YandexConnect::QueueGuard::describe($player) : { exists => 0, reason => 'no player' };
				$paramRef->{'env_check_result'} = 'test_snapshot: ' . JSON::XS->new->utf8->encode($snap);
			} else {
				$paramRef->{'env_check_result'} = 'test_action: UNKNOWN';
			}
		}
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
