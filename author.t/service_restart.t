use strict;
use warnings;
use Fcntl qw(F_SETFD FD_CLOEXEC);
use FindBin;
use lib "$FindBin::Bin/../lib";
use IO::Handle;
use POSIX ();
use Test::More;
use File::Temp qw(tempdir);
use Wing::Command;
use Wing::Command::Command::rest;
use Wing::Command::Command::web;

sub run_execute {
    my ($class, $opt, $extra_env) = @_;
    pipe my $err_r, my $err_w or die "pipe: $!";
    STDOUT->flush;
    STDERR->flush;
    my $pid = fork;
    die "fork: $!" unless defined $pid;
    if ($pid == 0) {
        close $err_r;
        open STDERR, '>&', $err_w or POSIX::_exit(125);
        close $err_w;

        pipe my $cloexec_r, my $cloexec_w or POSIX::_exit(125);
        fcntl($cloexec_w, F_SETFD, FD_CLOEXEC) or POSIX::_exit(125);
        fcntl($cloexec_r, F_SETFD, 0) or POSIX::_exit(125);

        local $ENV{WING_TEST_CLOEXEC_FD} = fileno($cloexec_r);
        local @ENV{keys %$extra_env} = values %$extra_env if $extra_env;

        eval { $class->execute($opt, []) };
        if ($@) {
            print STDERR $@;
            POSIX::_exit(1);
        }
        POSIX::_exit(0);
    }
    close $err_w;
    my $stderr = do { local $/; <$err_r> };
    close $err_r;
    waitpid $pid, 0;
    return ($?, defined $stderr ? $stderr : '');
}

local $ENV{WING_APP} = $FindBin::Bin;
my @services = (
    { class => 'Wing::Command::Command::rest', name => 'rest', port => 5000 },
    { class => 'Wing::Command::Command::web',  name => 'web',  port => 5001 },
);

for my $service (@services) {
    my ($class, $name, $port) = @{$service}{qw(class name port)};
    my $directory = tempdir(CLEANUP => 1);
    no strict 'refs';
    no warnings 'redefine';
    local *{"${class}::service_file"} = sub { "$directory/service.$_[1]" };

    my @restart = $class->command({restart => 1, workers => 2});
    is_deeply \@restart, [$class->command({start => 1, workers => 2})], "$class --restart starts the service when its PID file is missing";
    ok grep({ $_ eq '--daemonize' } @restart), "$class --restart without a PID file daemonizes like --start";
    my @stop = $class->command({stop => 1, restart => 1, workers => 2});
    ok !grep({ $_ eq '--daemonize' } @stop), "$class --stop wins over --restart without a PID file";

    open my $pid, '>', "$directory/service.pid" or die $!;
    print $pid "999999\n";
    close $pid;
    ok grep({ $_ eq '--restart' } $class->command({restart => 1, workers => 2})), "$class --restart restarts when its PID file exists";

    # No status file, so start_server --restart fails before signalling anything.
    my ($fail_status, $fail_stderr) = run_execute($class, {restart => 1, workers => 2});
    ok $fail_status != 0, "$class exits non-zero when start_server fails";
    like $fail_stderr,
        qr/failed to open file:.*service\.status.*wing \Q$name\E: start_server failed.*lsof -nP -iTCP:\Q$port\E -sTCP:LISTEN.*wing \Q$name\E --start/s,
        "$class prints start_server error and recovery instructions when start_server fails";

    my $stub = "$directory/start_server";
    open my $fh, '>', $stub or die "open $stub: $!";
    print $fh <<"END_STUB";
#!$^X
use strict;
use warnings;
use Fcntl qw(F_GETFL F_SETFL O_NONBLOCK);
die "missing --restart\\n" unless grep { \$_ eq '--restart' } \@ARGV;
my \$fd = \$ENV{WING_TEST_CLOEXEC_FD};
die "missing WING_TEST_CLOEXEC_FD\\n" unless defined \$fd;
open my \$pipe, '<&=', \$fd or die "fdopen \$fd: \$!\\n";
my \$flags = fcntl(\$pipe, F_GETFL, 0);
die "F_GETFL: \$!\\n" unless defined \$flags;
fcntl(\$pipe, F_SETFL, \$flags | O_NONBLOCK) or die "F_SETFL: \$!\\n";
my \$n = sysread(\$pipe, my \$buf, 1);
die "parent perl still holds FD_CLOEXEC pipe open: \$!\\n" unless defined \$n;
die "unexpected bytes on FD_CLOEXEC pipe\\n" if \$n != 0;
exit 0;
END_STUB
    close $fh;
    chmod 0755, $stub or die "chmod $stub: $!";

    my ($ok_status, $ok_stderr) = run_execute(
        $class,
        {restart => 1, workers => 2},
        {PATH => "$directory:$ENV{PATH}"},
    );
    is $ok_status, 0, "$class replaces the perl process before running start_server and exits 0 on success";
    is $ok_stderr, '', "$class prints no error when start_server succeeds";
}
done_testing;
