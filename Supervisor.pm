package Plugins::YandexConnect::Supervisor;

# Runs the Go helper as a single child process and talks NDJSON over
# its stdin/stdout (stdout is IPC only; stderr goes to the LMS log).
#
# Lifecycle rules (SPEC v2):
#  - at most ONE helper per LMS;
#  - start on plugin init, stop on shutdown/disable;
#  - restart policy: 3 crashes within 5 minutes -> stop auto-restart
#    until the user manually checks (HELPER_EXIT);
#  - no global process search by name: we track our own PID;
#  - the child exits on EOF of its stdin (we close it on stop).
#
# Eventing: Slim::Utils::Timers (EV-based) only. The Scheduler's
# add_task proved unreliable in the 9.0.3 tarball on this test bed,
# so all polling/timeouts go through Timers (ADR-002).

use strict;
use warnings;

use Slim::Utils::Log;
use Slim::Utils::Misc;
use Slim::Utils::OSDetect;
use Slim::Utils::PluginManager;
use Slim::Utils::Timers;
use File::Spec::Functions qw(catdir catfile);
use IO::Handle;
use JSON::XS ();
use POSIX qw(:sys_wait_h _exit);
use Time::HiRes qw(time);

use vars qw($helperPath $helperPID $helperIN $helperOUT $pending $requestSeq
	$prefs $log $version $status $crashTimes $epoch $helperPort $pluginDir
	$readerArmed $reapArmed);

my $PROTO_VERSION = 1;

sub start {
	my ($prefsRef, $logRef, $pluginDirRef) = @_;
	$prefs = $prefsRef;
	$log   = $logRef;

	$pending ||= {};
	$requestSeq ||= 0;
	$epoch ||= 0;
	$crashTimes ||= [];
	$version = undef;
	$status = 'stopped';
	$pluginDir = $pluginDirRef || '';

	# The helper binary ships inside the plugin (Bin/yandex-connect) and is
	# resolved through the LMS findbin paths (PluginManager adds our Bin/).
	my $bin = Slim::Utils::Misc::findbin('yandex-connect');
	if (!$bin) {
		$log->error("helper binary 'yandex-connect' not found in findbin paths");
		$status = 'error: binary not found';
		return;
	}
	$helperPath = $bin;
	_spawn();
}

sub _spawn {
	return if $helperPID && kill(0, $helperPID);

	$status = 'starting';
	# Cache dir from the server prefs (Daphile: /var/daphile/mediaserver/cache),
	# falling back to the OS-specific cache location.
	my $cacheDir = eval { Slim::Utils::Prefs::preferences('server')->get('cachedir') } || '';
	$cacheDir = Slim::Utils::OSDetect::dirsFor('Cache') if !$cacheDir || !-d $cacheDir;
	my $stateDir = catdir($cacheDir, 'yandexconnect');
	eval { mkdir $stateDir } unless -d $stateDir;
	chmod 0700, $stateDir if -d $stateDir;

	# Resolve our fixture manifest for test mode (P0-C). Plugin dir comes
	# from Plugin.pm via %INC; fall back to the plugin basedir known to
	# PluginManager (works regardless of how the module was loaded).
	my $dir = $pluginDir || '';
	if ($dir eq '') {
		for my $p (values %{Slim::Utils::PluginManager::allPlugins()}) {
			if (($p->{module} || '') eq 'Plugins::YandexConnect::Plugin') {
				$dir = $p->{basedir};
				last;
			}
		}
	}
	my $manifest = $dir ? catfile($dir, 'fixtures', 'manifest.json') : '';
	my @args = ('--state-dir', $stateDir);
	push @args, ('--fixture-manifest', $manifest) if $manifest && -f $manifest;

	pipe(my $toChild, $helperIN) or die "pipe to helper: $!";
	pipe($helperOUT, my $fromChild) or die "pipe from helper: $!";
	$fromChild->blocking(0);

	my $pid = fork();
	if (!defined $pid) {
		$log->error("fork failed: $!");
		$status = 'error: fork failed';
		return;
	}

	if ($pid == 0) {
		# Child: wire pipes to the helper's stdin/stdout.
		open(STDIN, '<&', $toChild)  or POSIX::_exit(1);
		open(STDOUT, '>&', $fromChild) or POSIX::_exit(1);
		close($toChild);
		close($fromChild);
		exec($helperPath, @args);
		$log->error("exec helper failed: $!");
		POSIX::_exit(1);
	}

	$helperPID = $pid;
	close($toChild);
	close($fromChild);   # parent must not hold the child's write end

	$readerArmed = 0;
	$reapArmed   = 0;
	_armReader($helperOUT);
	_armReaper();

	$log->info("helper started pid=$pid bin=$helperPath");
	_rpc('hello', {}, sub {
		my ($res, $err) = @_;
		if ($err) {
			$log->error("hello failed: " . ($err->{code} || 'unknown'));
			$status = 'error: helper not answering';
			return;
		}
		$version = $res->{version} || '?';
		if (($res->{protocol} || 0) != $PROTO_VERSION) {
			$log->error("helper protocol mismatch: got " . ($res->{protocol} // 'undef') . ", want $PROTO_VERSION");
			$status = 'error: HELPER_INCOMPATIBLE';
			stop();
			return;
		}
		$status = 'running';
		$log->info("helper hello ok version=$version mode=" . ($res->{mode} || '?'));
	});
}

# ---- timers (EV-based, LMS-native) ----------------------------------------

sub _armReader {
	my ($fh) = @_;
	return if $readerArmed || !$helperPID;
	$readerArmed = 1;
	Slim::Utils::Timers::setTimer(undef, time() + 0.1, \&_readerTick, $fh);
}

sub _armReaper {
	return if $reapArmed || !$helperPID;
	$reapArmed = 1;
	Slim::Utils::Timers::setTimer(undef, time() + 2, \&_reapTick);
}

sub _readerTick {
	my ($obj, $fh) = @_;
	$readerArmed = 0;

	return unless $helperPID;
	if ($fh) {
		my $line;
		while (defined($line = <$fh>)) {
			$line =~ s/\r?\n$//;
			next if $line eq '';
			$log->warn("[diag] helper said: " . substr($line, 0, 80));
			_handleLine($line);
		}
	}
	_armReader($fh) if $helperPID;
}

sub _reapTick {
	my ($obj) = @_;
	$reapArmed = 0;

	return unless $helperPID;
	my $kid = waitpid($helperPID, WNOHANG);
	if ($kid > 0) {
		my $exit = $? >> 8;
		$log->warn("helper exited pid=$helperPID exit=$exit");
		$helperPID = undef;
		$status = 'stopped (helper exited)';

		# Crash policy: 3 exits within 5 minutes -> disable auto-restart.
		my $now = time();
		@$crashTimes = grep { $_ > $now - 300 } @$crashTimes;
		push @$crashTimes, $now;
		if (@$crashTimes >= 3) {
			$status = 'error: HELPER_EXIT (auto-restart disabled, check environment)';
			$log->error($status);
			return;
		}
		$log->info("auto-restarting helper (crash " . scalar(@$crashTimes) . "/3)");
		Slim::Utils::Timers::setTimer(undef, time() + 2, \&_spawnCb);
		return;
	}
	_armReaper();
}

sub _spawnCb {
	my ($obj) = @_;
	_spawn();
}

sub _timeoutTick {
	my ($obj, $id, $op) = @_;
	if ($pending->{$id}) {
		my $cb = delete $pending->{$id};
		$cb->(undef, { code => 'NETWORK_TIMEOUT', detail => "op=$op" });
	}
}

sub _stopWatch {
	my ($obj, $pid, $step) = @_;
	if (!kill(0, $pid)) {
		return;    # helper already gone
	}
	if ($step == 0) {
		$log->warn("helper did not exit in time, sending TERM");
		kill 'TERM', $pid;
		Slim::Utils::Timers::setTimer(undef, time() + 3, \&_stopWatch, $pid, 1);
		return;
	}
	kill 'KILL', $pid if kill(0, $pid);
}

sub stop {
	return unless $helperPID;
	$log->info("stopping helper pid=$helperPID");

	# Ask politely (shutdown RPC), then close stdin (EOF = exit for the helper).
	_rpc('shutdown', {}, sub { });
	close($helperIN) if $helperIN;
	$helperIN = undef;

	# Give it a moment; kill as last resort.
	my $pid = $helperPID;
	Slim::Utils::Timers::setTimer(undef, time() + 2, \&_stopWatch, $pid, 0);

	$helperPID = undef;
	$readerArmed = 0;
	$reapArmed   = 0;
	$status = 'stopped';
}

sub restart {
	stop();
	Slim::Utils::Timers::setTimer(undef, time() + 1, \&_spawnCb);
}

# ---- NDJSON reader ----------------------------------------------------------

sub _handleLine {
	my ($line) = @_;
	my $msg = eval { JSON::XS->new->utf8->decode($line) };
	return unless $msg;

	if ($msg->{kind} eq 'response' && $msg->{id} && $pending->{$msg->{id}}) {
		my $cb = delete $pending->{$msg->{id}};
		$cb->($msg->{ok} ? $msg->{data} : undef, $msg->{error});
	} elsif ($msg->{kind} eq 'event') {
		_event($msg);
	}
}

sub _event {
	my ($msg) = @_;
	my $op = $msg->{op};
	if ($op eq 'ready') {
		$log->info("helper event ready: " . ($msg->{data}->{version} || '?'));
	} elsif ($op eq 'health') {
		$helperPort = $msg->{data}->{port} if $msg->{data}->{port};
	} elsif ($op eq 'snapshot' || $op eq 'connection' || $op eq 'auth_changed' || $op eq 'stream_error' || $op eq 'format') {
		# Forward provider events to the controller (P1+).
		Plugins::YandexConnect::Controller::on_helper_event($msg) if defined &Plugins::YandexConnect::Controller::on_helper_event;
	}
}

# ---- RPC -------------------------------------------------------------------

sub rpc {
	# Public async RPC to the helper (op, data, callback).
	_rpc(@_);
}

sub _rpc {
	my ($op, $data, $cb) = @_;
	unless ($helperPID && $helperIN) {
		$cb->(undef, { code => 'HELPER_NOT_RUNNING' });
		return;
	}
	$requestSeq++;
	my $id = 'p' . $requestSeq;
	$pending->{$id} = $cb;

	my $req = {
		v => $PROTO_VERSION,
		kind => 'request',
		id => $id,
		op => $op,
		epoch => $epoch,
		generation => 0,
		data => $data,
	};
	my $line = JSON::XS->new->utf8->encode($req) . "\n";
	{
		local $SIG{'PIPE'} = 'IGNORE';
		syswrite($helperIN, $line);   # unbuffered, immediate
	}

	# Local RPC timeout (defaults from SPEC: hello 5s, others 3s).
	my $timeout = $op eq 'hello' ? 5 : 3;
	Slim::Utils::Timers::setTimer(undef, time() + $timeout, \&_timeoutTick, $id, $op);
}

# ---- public accessors ------------------------------------------------------

sub helper_version {
	return $version || 'not running';
}

sub status_text {
	return $status || 'unknown';
}

sub helper_addr {
	# Loopback address of the helper origin. The helper listens on 127.0.0.1;
	# the port arrives with the 'health' event; Controller falls back to a
	# probe request when it is unknown.
	return "127.0.0.1:" . ($helperPort || 0);
}

sub env_check {
	my ($prefsRef) = @_;
	$prefs = $prefsRef if $prefsRef;

	my @lines;
	my $bin = Slim::Utils::Misc::findbin('yandex-connect');
	push @lines, $bin ? "binary: $bin" : "binary: NOT FOUND in findbin paths";

	if ($bin) {
		my $cacheDir = eval { Slim::Utils::Prefs::preferences('server')->get('cachedir') } || '';
		$cacheDir = Slim::Utils::OSDetect::dirsFor('Cache') if !$cacheDir || !-d $cacheDir;
		my $stateDir = catdir($cacheDir, 'yandexconnect');
		eval { mkdir $stateDir } unless -d $stateDir;
		my $out = `"$bin" --self-test --self-test-state "$stateDir" 2>&1`;
		push @lines, split(/\n/, $out);
	}

	push @lines, "helper status: " . status_text();
	push @lines, "helper version: " . helper_version();

	# Duplicate-process check (tracked PID only — no name-based scan).
	if ($helperPID) {
		push @lines, "helper processes: tracked pid=$helperPID";
	} else {
		push @lines, "helper processes: none tracked";
	}

	return join("\n", @lines);
}

sub new_device_id {
	my @chars = ('a'..'z', '0'..'9');
	my $id = 'yc-';
	for (1..16) { $id .= $chars[int(rand(@chars))]; }
	$id .= sprintf('-%x', time());
	return $id;
}

1;
