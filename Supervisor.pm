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
# IPC robustness (P0-C): both directions are fully buffered and
# non-blocking.
#   read : sysread -> $readBuf -> split on "\n" -> JSON lines. Partial
#          NDJSON, multiple messages per read and messages split across
#          reads are all handled; EAGAIN is a normal retry condition,
#          EOF flushes the remainder.
#   write: syswrite on a non-blocking pipe; short/EAGAIN writes go to
#          $writeBuf drained by a timer. The LMS event loop can never
#          block on a full helper pipe (HELPER_UNRESPONSIVE after 1MB).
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
use POSIX qw(:sys_wait_h _exit EAGAIN EWOULDBLOCK);
use Time::HiRes qw(time);

use vars qw($helperPath $helperPID $helperIN $helperOUT $pending $requestSeq
	$prefs $log $version $status $crashTimes $epoch $helperPort $pluginDir
	$readerArmed $reapArmed $writerArmed $readBuf $writeBuf $writeDropped
	$helperMode);

my $PROTO_VERSION = 1;
my $MAX_WRITE_BUF = 1_048_576;   # 1 MiB pending outbound -> helper unresponsive

sub start {
	my ($prefsRef, $logRef, $pluginDirRef) = @_;
	$prefs = $prefsRef;
	$log   = $logRef;

	$pending ||= {};
	$requestSeq ||= 0;
	$epoch ||= 0;
	$crashTimes ||= [];
	$readBuf = '' unless defined $readBuf;
	$writeBuf = '' unless defined $writeBuf;
	$writeDropped = 0;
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
	# Ynison device title shown in the Yandex Music app.
	push @args, ('--device-name', 'Daphile Hi-Fi');
	# Diagnostic only: realtime fixture delivery for playback tests.
	my $throttle = eval { Slim::Utils::Prefs::preferences('plugin.yandexconnect')->get('fixture_realtime') } || 0;
	push @args, '--fixture-throttle' if $throttle;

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

	# Both pipes non-blocking: the LMS event loop must never stall on IPC.
	$helperOUT->blocking(0);
	$helperIN->blocking(0);

	$readBuf = '';
	$writeBuf = '';
	$readerArmed = 0;
	$writerArmed = 0;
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
		my $mode = $res->{mode} || '?';
		$helperMode = $mode;
		if ($mode eq 'fixture_error') {
			my $fe = $res->{fixture_error} || {};
			$status = 'fixture_error: ' . ($fe->{code} || 'unknown');
			$log->error("helper fixture error: " . ($fe->{code} || '?') . " — " . ($fe->{detail} || ''));
		}
		$log->info("helper hello ok version=$version mode=$mode");
	});
}

# ---- timers (EV-based, LMS-native) ----------------------------------------

sub _armReader {
	my ($fh) = @_;
	return if $readerArmed || !$helperPID;
	$readerArmed = 1;
	Slim::Utils::Timers::setTimer(undef, time() + 0.1, \&_readerTick, $fh);
}

sub _armWriter {
	return if $writerArmed || !$helperPID;
	$writerArmed = 1;
	Slim::Utils::Timers::setTimer(undef, time() + 0.05, \&_writerTick);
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
		my $chunk;
		while (1) {
			my $n = sysread($fh, $chunk, 65536);
			if (!defined $n) {
				# EAGAIN/EWOULDBLOCK: no data right now, try next tick.
				# Any other error on the pipe: treat as stream failure.
				if ($! != EAGAIN && $! != EWOULDBLOCK) {
					$log->warn("helper pipe read error: $!");
				}
				last;
			}
			if ($n == 0) {
				# EOF: helper closed stdout (crash or clean exit).
				if (length $readBuf) {
					$log->warn("helper pipe EOF with partial data: " . substr($readBuf, 0, 64));
				}
				$readBuf = '';
				last;
			}
			$readBuf .= $chunk;
		}
		# Drain complete lines; keep the partial tail buffered.
		while ($readBuf =~ s/\A([^\n]*)\n//) {
			my $line = $1;
			next if $line eq '';
			$log->warn("[diag] helper said: " . substr($line, 0, 80));
			_handleLine($line);
		}
	}
	_armReader($fh) if $helperPID;
}

sub _writerTick {
	my ($obj) = @_;
	$writerArmed = 0;
	return unless $helperPID && $helperIN;
	_flushWriteBuf();
	_armWriter() if length $writeBuf;
}

sub _flushWriteBuf {
	return 1 unless length $writeBuf;
	while (length $writeBuf) {
		my $n = syswrite($helperIN, $writeBuf);
		if (!defined $n) {
			if ($! == EAGAIN || $! == EWOULDBLOCK) {
				# Pipe full: keep the remainder buffered, never block.
				return 0;
			}
			$log->warn("helper pipe write error: $! (dropping " . length($writeBuf) . " bytes)");
			$writeBuf = '';
			$writeDropped = 1;
			return 0;
		}
		substr($writeBuf, 0, $n, '');
	}
	return 1;
}

sub _reapTick {
	my ($obj) = @_;
	$reapArmed = 0;

	return unless $helperPID;

	# AnyEvent (loaded by the LMS core) installs a global SIGCHLD handler
	# that reaps EVERY child: waitpid on our own dead helper can return
	# ECHILD. Detect death as: reaped here, OR the PID is gone entirely.
	my $kid   = eval { waitpid($helperPID, WNOHANG) };
	my $alive = kill(0, $helperPID);

	if (($kid || 0) > 0 || !$alive) {
		my $exit = ($kid || 0) > 0 ? ($? >> 8) : undef;
		$log->warn("helper exited pid=$helperPID exit=" . (defined $exit ? $exit : 'unknown (reaped by LMS core)'));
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
	$writerArmed = 0;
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
		# Controller re-checks auth and auto-connects Ynison (P0-B1).
		Plugins::YandexConnect::Controller::on_helper_event($msg) if defined &Plugins::YandexConnect::Controller::on_helper_event;
	} elsif ($op eq 'health') {
		$helperPort = $msg->{data}->{port} if $msg->{data}->{port};
	} elsif ($op eq 'stream_opened' || $op eq 'stream_progress' || $op eq 'stream_done') {
		# Audio-proxy stream lifecycle from the helper HTTP origin.
		Plugins::YandexConnect::Controller::on_stream_event($msg)
			if defined &Plugins::YandexConnect::Controller::on_stream_event;
	} elsif ($op eq 'snapshot' || $op eq 'connection' || $op eq 'auth_changed' || $op eq 'stream_error' || $op eq 'format'
		|| $op eq 'account_info' || $op eq 'ready' || $op =~ /^ynison_/ || $op =~ /^test_/) {
		# Forward provider/ynison events to the controller (P0-B1+).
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
	# Forensics: who asked for this op (the ynison_state replay mystery).
	if ($op eq 'resync' || $op eq 'ynison.state' || $op eq 'ynison.report') {
		my @c = caller(1) ? caller(1) : caller(0);
		$log->info("[diag] rpc op=$op from=" . ($c[3] || '?') . ':' . ($c[2] || '?'));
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
	$writeBuf .= $line;

	# Overflow guard: a helper that never reads stdin must not grow LMS
	# memory or stall the loop — drop the request with a clear code.
	if (length($writeBuf) > $MAX_WRITE_BUF) {
		my $cb2 = delete $pending->{$id};
		$writeBuf = '';
		$writeDropped = 1;
		$log->error("helper not reading stdin: dropping op=$op (HELPER_UNRESPONSIVE)");
		$cb2->(undef, { code => 'HELPER_UNRESPONSIVE', detail => "op=$op" });
		return;
	}

	# Try to flush immediately; the timer drains whatever is left.
	my $flushed = _flushWriteBuf();
	_armWriter() unless $flushed;

	# Local RPC timeout (defaults from SPEC: hello 5s, others 3s).
	my $timeout = $op eq 'hello' ? 5 : 3;
	Slim::Utils::Timers::setTimer(undef, time() + $timeout, \&_timeoutTick, $id, $op);
}

# ---- public accessors ------------------------------------------------------

# Bounded SYNCHRONOUS rpc for settings-page actions (auth.begin/auth.poll).
# The helper answers these in well under a second; the wait parks the LMS
# event loop for at most $timeout. A deferred async render does NOT work on
# LMS 9 settings pages: Slim::Web::Settings::handler RETURNS the rendered
# body, the dispatcher sends it after the handler returns — a callback that
# renders later (from a timer) writes into the void and the HTTP request
# hangs forever. env_check already blocks synchronously (helper --self-test),
# so a bounded wait here is consistent with the existing page behavior.
sub rpc_wait {
	my ($op, $data, $timeout) = @_;
	$timeout ||= 5;
	return (undef, { code => 'HELPER_NOT_RUNNING' }) unless $helperPID && $helperIN;

	$requestSeq++;
	my $id = 's' . $requestSeq;
	my ($res, $err, $done);
	$pending->{$id} = sub {
		($res, $err) = @_;
		$done = 1;
	};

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
	$writeBuf .= $line;

	if (length($writeBuf) > $MAX_WRITE_BUF) {
		delete $pending->{$id};
		$writeBuf = '';
		$writeDropped = 1;
		$log->error("helper not reading stdin: dropping op=$op (HELPER_UNRESPONSIVE)");
		return (undef, { code => 'HELPER_UNRESPONSIVE', detail => "op=$op" });
	}
	my $flushed = _flushWriteBuf();
	_armWriter() unless $flushed;

	# Park the loop and drain the helper pipe directly. _readerTick cannot
	# run concurrently (the event loop is blocked), so the two never race
	# on $readBuf; the armed reader simply resumes afterwards.
	my $deadline = time() + $timeout;
	while (!$done && time() < $deadline && $helperPID) {
		my $chunk;
		while (1) {
			my $n = sysread($helperOUT, $chunk, 65536);
			last unless defined $n && $n > 0;
			$readBuf .= $chunk;
		}
		while ($readBuf =~ s/\A([^\n]*)\n//) {
			my $l = $1;
			next if $l eq '';
			$log->warn("[diag] helper said: " . substr($l, 0, 80));
			_handleLine($l);
		}
		last if $done;
		select(undef, undef, undef, 0.05);
	}

	return $done
		? ($res, $err)
		: (undef, { code => 'NETWORK_TIMEOUT', detail => "op=$op" });
}

sub helper_version {
	return $version || 'not running';
}

sub status_text {
	return $status || 'unknown';
}

sub helper_mode {
	return $helperMode || '';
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
	push @lines, "ipc write buffer: " . length($writeBuf || '') . " bytes";
	push @lines, "ipc write drops: " . ($writeDropped ? 'YES' : 'no');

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
