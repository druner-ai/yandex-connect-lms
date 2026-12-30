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

	$prefs->init({
		enabled      => 0,
		device_name  => 'Daphile Hi-Fi',
		player_id    => '',
		device_id    => undef,
		quality      => 'prefer_lossless',
	});

	# Stable random device_id per installation (generated once, kept in prefs).
	if (!defined $prefs->get('device_id') || $prefs->get('device_id') eq '') {
		$prefs->set('device_id', Plugins::YandexConnect::Supervisor::new_device_id());
	}

	Slim::Player::ProtocolHandlers->registerHandler(
		yc => 'Plugins::YandexConnect::ProtocolHandler'
	);

	Plugins::YandexConnect::Settings->new;

	# Start the helper (no-op if already running). Plugin dir is derived
	# from %INC so we can point the helper at our fixtures manifest.
	(my $pluginDir = $INC{'Plugins/YandexConnect/Plugin.pm'}) =~ s{/Plugin\.pm$}{};
	Plugins::YandexConnect::Supervisor::start($prefs, $log, $pluginDir);

	$log->info('YandexConnect plugin initialised (enabled=' . $prefs->get('enabled') . ')');
}

sub shutdownPlugin {
	my $class = shift;

	# Release only our own source and stop the helper child.
	Plugins::YandexConnect::Supervisor::stop();

	$log->info('YandexConnect plugin shutdown complete');
}

sub getDisplayName {
	return 'Yandex Connect';
}

1;
