package Plugins::YandexConnect::Plugin;

# Yandex Connect for LMS — entry point.
# Registers the yc:// protocol handler, settings page and helper supervisor.
# Idempotent init: repeated initPlugin calls must not spawn a second helper.

use strict;
use warnings;

use base qw(Slim::Plugin::Base);

use Slim::Player::ProtocolHandlers;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string);

use Plugins::YandexConnect::ProtocolHandler;
use Plugins::YandexConnect::Supervisor;
use Plugins::YandexConnect::Settings;

my $log = Slim::Utils::Log->addLogCategory({
	'category'     => 'plugin.yandexconnect',
	'defaultLevel' => 'INFO',
	'description'  => 'PLUGIN_YANDEXCONNECT',
});

my $prefs = preferences('plugin.yandexconnect');

sub initPlugin {
	my $class = shift;

	_open_log_marker("init1 prefs");
	$log->warn("[diag] init1 prefs");
	$prefs->init({
		enabled        => 0,
		device_name    => 'Daphile Hi-Fi',
		player_id      => '',
		device_id      => undef,
		quality        => 'prefer_lossless',
		transport_mode => 'custom_protocol',
	});

	# Stable random device_id per installation (generated once, kept in prefs).
	if (!defined $prefs->get('device_id') || $prefs->get('device_id') eq '') {
		$prefs->set('device_id', Plugins::YandexConnect::Supervisor::new_device_id());
	}
	$log->warn("[diag] init2 prefs done");

	Slim::Player::ProtocolHandlers->registerHandler(
		yc => 'Plugins::YandexConnect::ProtocolHandler'
	);
	# Test-bed only: an alias scheme for the URI matrix diagnostics.
	Slim::Player::ProtocolHandlers->registerHandler(
		yconnect => 'Plugins::YandexConnect::ProtocolHandler'
	);
	_open_log_marker("init3 handler registered: " .
		(Slim::Player::ProtocolHandlers->handlerForProtocol('yc') || 'NONE'));

	Plugins::YandexConnect::Controller::init();
	Plugins::YandexConnect::Settings->new;
	_open_log_marker("init4 settings page registered");

	# Start the helper (no-op if already running). Plugin dir is derived
	# from %INC so we can point the helper at our fixtures manifest.
	(my $pluginDir = $INC{'Plugins/YandexConnect/Plugin.pm'}) =~ s{/Plugin\.pm$}{};
	Plugins::YandexConnect::Supervisor::start($prefs, $log, $pluginDir);
	_open_log_marker("init5 supervisor started");

	$log->info('YandexConnect plugin initialised (enabled=' . $prefs->get('enabled') . ')');
}

sub shutdownPlugin {
	my $class = shift;

	# Release only our own source and stop the helper child.
	Plugins::YandexConnect::Supervisor::stop();

	$log->info('YandexConnect plugin shutdown complete');
}

sub _open_log_marker {
	my ($what) = @_;
	my $dir = eval { Slim::Utils::Prefs::preferences('server')->get('cachedir') } || '/tmp';
	eval {
		open(my $f, '>>', $dir . '/yc-init.log');
		print $f scalar(localtime()) . " $$ $what\n";
		close($f);
	};
}

sub getDisplayName {
	return 'Yandex Connect';
}

1;
