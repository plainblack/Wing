use strict;
use warnings;
use Test::More import => ['!pass'];
use Dancer ':syntax';
use Wing;
use Wing::Password;
use Wing::Web::Account;
use Wingman;
use Plack::Test;
use Dancer::Handler;
use HTTP::Request::Common qw(GET POST);
use JSON qw(decode_json);

set show_errors => 0;
set views => $ENV{WING_HOME}.'/var/init/views';
set engines => {template_toolkit => {start_tag => '[%', end_tag => '%]'}};
set template => 'template_toolkit';
my $users = Wing->db->resultset('User');
my $user = $users->create({username => 'reset-active', email => 'reset-active@example.invalid'});
$users->create({username => 'reset-inactive', email => 'reset-inactive@example.invalid'})->deactivate;
my $config = Wing->config->config;
local $config->{smtp} = {host => 'smtp.example.invalid'};
local $config->{mkits} = "$ENV{WING_HOME}/var/init/var/mkits/";
my @emails;
no warnings 'redefine';
local *Email::Sender::Simple::send = sub { push @emails, $_[1]; return 1 };

my $queue = Wingman->new;
test_psgi(Dancer::Handler->get_handler->psgi_app, sub {
    my $request = shift;
    my $submit = sub {
        my ($login, $ip) = @_;
        return $request->(POST 'http://localhost/account/reset-password', 'X-Real-IP' => $ip, Content => [login => $login]);
    };
    subtest 'reset forms keep quoted values inside their fields' => sub {
        my $login = $request->(GET 'http://localhost/account/reset-password?login=Jane%20%22J%22')->content;
        ok $login =~ /value="Jane &quot;J&quot;"/, 'quoted login stays in its field';
        ok $login =~ /reset code/i, 'the request form explains that the email contains a reset code';
        my $code = $request->(GET 'http://localhost/account/reset-password-code?code=abc%22def')->content;
        ok $code =~ /value="abc&quot;def"/, 'quoted code stays in its field';
    };
    subtest 'reset errors describe the invalid field and never return passwords' => sub {
        my $check = sub {
            my ($html, $field, $message) = @_;
            my ($input) = $html =~ /(<input\b[^>]*\bname="$field"[^>]*>)/;
            my ($id) = ($input // '') =~ /aria-describedby="([^"]+)"/;
            ok $id && $input =~ /aria-invalid="true"/ && $html =~ /id="\Q$id\E"[^>]*>\s*\Q$message\E/,
                "$field is marked invalid and linked to its error";
        };
        $check->($submit->('', '192.0.2.39')->content, 'login', 'You must supply an email address or username.');
        my $reset = sub { $request->(POST 'http://localhost/account/reset-password-code', Content => [@_])->content };
        $check->($reset->(code => ''), 'code', 'You must supply a reset code.');
        $check->($reset->(code => 'abc'), 'password1', 'You must supply a new password.');
        my $mismatch = $reset->(code => 'abc', password1 => 'mistyped-first', password2 => 'mistyped-second');
        $check->($mismatch, 'password2', 'The passwords you typed do not match.');
        ok $mismatch !~ /mistyped-first|mistyped-second/, 'neither password is returned on a mismatch';
        my $calls = 0;
        local *Wing::Cache::get = sub { ++$calls; return };
        local *Wing::Cache::take_authentication_slot = sub { ++$calls; return };
        local *Wing::Cache::remove = sub { ++$calls };
        my $prefix = 'a' x 35;
        for my $code ($prefix, $prefix.'bb', $prefix.'.', $prefix.' ', $prefix."b\n") {
            $check->($reset->(code => $code, password1 => 'same', password2 => 'same'), 'code', 'That is an invalid code.');
        }
        is $calls, 0, 'malformed reset codes never reach the cache';
    };
    subtest 'all accepted identifiers redirect to the same conditional confirmation' => sub {
        for my $login ($user->username, 'reset-missing', 'reset-inactive') {
            my $response = $submit->($login, '192.0.2.30');
            is $response->code, 302, 'accepted reset request redirects';
            like ($response->header('Location') // '', qr{/account/reset-password-code\z}, 'redirect goes to the same confirmation');
            my $job = $queue->reserve(0);
            is_deeply $job ? $job->describe->{arguments} : undef, {login => $login}, 'dedicated job has the login and no code or account details';
            $job->delete if $job;
        }
        is scalar @emails, 0, 'request handler never sends mail';
        my $confirmation = $request->(GET 'http://localhost/account/reset-password-code');
        ok $confirmation->content =~ /If an eligible account matches, we will email a password reset code\./,
            'confirmation wording does not claim an email was sent';
    };
    subtest 'limiting happens before queueing' => sub {
        my $ip = '192.0.2.31';
        for (1 .. 10) {
            is $submit->("reset-identifier-$_", $ip)->code, 302, 'each accepted request has the same confirmation';
            my $job = $queue->reserve(0);
            $job->delete if $job;
        }
        is $submit->($user->username, $ip)->code, 429, 'one source cannot enqueue more resets by changing logins';
        ok !defined $queue->reserve(0), 'rate limited request did not queue';
    };
    subtest 'queue failure cannot reveal account existence' => sub {
        local $config->{wingman}{plugins} = {};
        my $known = $submit->($user->username, '192.0.2.32');
        my $unknown = $submit->('reset-missing', '192.0.2.32');
        is $known->code, 503, 'a reset queue failure is a service error';
        is $unknown->code, 503, 'an unknown account has the same service error';
        is $unknown->content, $known->content, 'queue failure responses are identical';
    };
    subtest 'reset confirmation follows the insertion acknowledgment' => sub {
        my $source = '192.0.2.35';
        my $put = \&Beanstalk::Client::put;
        my $stats_job = \&Beanstalk::Client::stats_job;
        my $status_checks = 0;
        local *Beanstalk::Client::stats_job = sub { ++$status_checks; return $stats_job->(@_) };
        {
            local *Beanstalk::Client::put = sub {
                my $inserted = $put->(@_);
                die 'Could not insert and remove the reset fixture job' unless $inserted && $queue->beanstalk->delete($inserted->id);
                return $inserted;
            };
            my $response = $submit->($user->username, $source);
            is $response->code, 302, 'an acknowledged insertion succeeds even after the job has been removed';
            like ($response->header('Location') // '', qr{/account/reset-password-code\z}, 'accepted insertion redirects to the reset confirmation');
        }
        my $unavailable = 'Password reset is temporarily unavailable. Please try again.';
        {
            local *Beanstalk::Client::put = sub { return undef };
            my $response = $submit->($user->username, $source);
            is $response->code, 503, 'a refusal without an insertion acknowledgment is a service error';
            is $response->content, $unavailable, 'missing acknowledgment uses the generic response';
        }
        {
            local *Beanstalk::Client::put = sub {
                my ($client, $options, $phase, $args) = @_;
                return Beanstalk::Job->new({id => 0, client => $client, buried => 1, data => $client->encoder->($phase, $args)});
            };
            my $response = $submit->('reset-missing', $source);
            is $response->code, 503, 'a buried insertion acknowledgment is a service error';
            is $response->content, $unavailable, 'buried acknowledgment uses the generic response';
        }
        is $status_checks, 0, 'reset submission never consults live job status';
    };
    my $reset_mail_for = sub {
        my ($login) = @_;
        is $submit->($login, '192.0.2.37')->code, 302, 'reset request is accepted';
        my $job = $queue->reserve(0);
        ok $job, 'reset job was queued';
        $job->run if $job;
        my @to = map { $_->header('To') } @emails;
        @emails = ();
        return \@to;
    };
    my $login_user_id = sub {
        my ($login, $password) = @_;
        my $response = $request->(POST 'http://localhost/login', 'X-Real-IP' => '192.0.2.38', Content => [login => $login, password => $password]);
        my ($id) = ($response->header('Set-Cookie') // '') =~ m/session_id=([^;]+)/;
        return $id && Wing::Session->new(id => $id, db => Wing->db)->user_id;
    };
    my $with_password = sub {
        my ($fields, $password) = @_;
        my $account = $users->new($fields);
        $account->encrypt_and_set_password($password);
        return $account->insert;
    };
    # Accounts now refuse these clashes, so the fixtures write older data straight to the table.
    my $legacy_username = sub {
        my ($account, $username) = @_;
        $users->search({id => $account->id})->update({username => $username});
    };
    subtest 'login and reset by email choose the email owner even when another username is that email' => sub {
        my $owner = $with_password->({username => 'reset-owner', email => 'reset-owner@example.invalid'}, 'owner-pass');
        my $squatter = $with_password->({username => 'reset-squatter', email => 'reset-squatter@example.invalid'}, 'squatter-pass');
        $legacy_username->($squatter, $owner->email);
        is_deeply $reset_mail_for->($owner->email), [$owner->email], 'only the email owner gets the reset';
        is $login_user_id->($owner->email, 'owner-pass'), $owner->id, 'login with the email reaches the email owner';
        is $login_user_id->($owner->email, 'squatter-pass'), undef, 'login with the email does not reach the account with that username';
    };
    subtest 'login and reset refuse a deactivated email owner instead of another account with that username' => sub {
        my $active = $with_password->({username => 'reset-live', email => 'reset-live-inbox@example.invalid'}, 'live-pass');
        $legacy_username->($active, 'reset-live@example.invalid');
        my $gone = $users->create({username => 'reset-gone', email => 'reset-gone@example.invalid'});
        $gone->deactivate;
        $users->search({id => $gone->id})->update({email => 'reset-live@example.invalid'});
        is_deeply $reset_mail_for->('reset-live@example.invalid'), [], 'no reset mail is sent';
        is $login_user_id->('reset-live@example.invalid', 'live-pass'), undef, 'login does not reach the account with that username';
    };
    subtest 'a login without @ is only a username, even when an older account has it as its email' => sub {
        my $named = $with_password->({username => 'reset-plain', email => 'reset-plain@example.invalid'}, 'plain-pass');
        my $older = $users->create({username => 'reset-older', email => 'reset-older@example.invalid'});
        $users->search({id => $older->id})->update({email => 'RESET-PLAIN'});
        is_deeply $reset_mail_for->('reset-plain'), [$named->email], 'the username owner gets the reset';
        is $login_user_id->('reset-plain', 'plain-pass'), $named->id, 'login reaches the username owner';
    };
    subtest 'a login with @ that is no account email is a username' => sub {
        my $handle = $with_password->({username => 'reset-handle@home', email => 'reset-handle@example.invalid'}, 'handle-pass');
        is_deeply $reset_mail_for->('reset-handle@home'), [$handle->email], 'the username owner gets the reset';
        is $login_user_id->('reset-handle@home', 'handle-pass'), $handle->id, 'login reaches the username owner';
    };
    subtest 'an active email owner who wants no email gets no reset, and the account with that username gets none either' => sub {
        my $quiet = $users->create({username => 'reset-quiet', email => 'reset-quiet@example.invalid', no_email => 1});
        $legacy_username->($users->create({username => 'reset-loud', email => 'reset-loud@example.invalid'}), $quiet->email);
        is_deeply $reset_mail_for->($quiet->email), [], 'no reset mail is sent';
    };
    subtest 'a separate worker sends eligible resets and shares the code with web' => sub {
        $users->create({username => 'reset-optout', email => 'reset-optout@example.invalid', no_email => 1});
        $users->create({username => 'reset-nomail'});
        my $badmail = $users->create({username => 'reset-badmail', email => 'reset-badmail@example.invalid'});
        # Accounts now refuse a malformed email, so this writes older data straight to the table.
        $users->search({id => $badmail->id})->update({email => 'no-domain@'});
        $users->create({username => 'reset-uncertain', email => 'reset-uncertain@example.invalid'});
        $users->create({username => 'reset-cachefail', email => 'reset-cachefail@example.invalid'});
        $users->create({username => 'reset-stale', email => 'reset-stale@example.invalid'});
        for my $login ($user->username, $user->email, qw(reset-missing reset-inactive reset-optout reset-nomail reset-badmail
                                                       reset-uncertain reset-uncertain@example.invalid reset-cachefail reset-stale)) {
            my $ip = $login eq 'reset-stale' ? '192.0.2.34' : '192.0.2.33';
            is $submit->($login, $ip)->code, 302, 'all requests are accepted into the same reset flow';
        }
        my $worker = <<'PERL';
use strict;
use warnings;
BEGIN {
    require Config::JSON;
    my $get = \&Config::JSON::get;
    no warnings 'redefine';
    *Config::JSON::get = sub { $_[1] eq 'cachelog' ? 'log' : $get->(@_) };
}
use Wing;
use Wingman;
use JSON qw(encode_json);
use Cache::Memcached::Fast;
use Log::Log4perl::Appender::TestBuffer;

my $config = Wing->config->config;
$config->{mkits} = "$ENV{WING_HOME}/var/init/var/mkits/";
$config->{smtp} = {host => 'smtp.example.invalid'};
my $log_config = <<'LOG';
log4perl.logger = DEBUG, buffer
log4perl.appender.buffer = Log::Log4perl::Appender::TestBuffer
log4perl.appender.buffer.layout = SimpleLayout
LOG
Log::Log4perl->init(\$log_config);
my @attempted;
no warnings 'redefine';
local *Email::Sender::Simple::send = sub {
    my $mail = $_[1];
    my ($code) = map { $_->body_str =~ /[?]code=([a-zA-Z0-9.\/]{36})/ } $mail->subparts;
    my $to = $mail->header('To');
    push @attempted, {to => $to, code => $code};
    die "SMTP acknowledgement was lost\n" if $to eq 'reset-uncertain@example.invalid';
    return 1;
};
my $set = \&Cache::Memcached::Fast::set;
my $stats = \&Beanstalk::Job::stats;
my $queue = Wingman->new;
while (my $job = $queue->reserve(0)) {
    my $login = $job->describe->{arguments}{login};
    local *Cache::Memcached::Fast::set = sub {
        return undef if $login eq 'reset-cachefail' && $_[1] =~ /^password_reset/;
        return $set->(@_);
    };
    local *Beanstalk::Job::stats = sub {
        my $current = $stats->(@_);
        return Beanstalk::Stats->new({%$current, age => 301}) if $login eq 'reset-stale';
        return $current;
    };
    $job->run;
}
$queue->disconnect;
my $diagnostics = Log::Log4perl::Appender::TestBuffer->by_name('buffer')->buffer;
print encode_json({attempts => \@attempted, logged_code => scalar grep { defined $_->{code} && index($diagnostics, $_->{code}) >= 0 } @attempted});
PERL
        my @workers = map {
            open my $pipe, '-|', $^X, "-I$ENV{WING_HOME}/lib", "-I$ENV{WING_APP}/lib", '-e', $worker or die "Cannot start reset worker: $!";
            $pipe;
        } 1 .. 2;
        my @results = map {
            my $result = decode_json(do { local $/; <$_> });
            ok close $_, 'worker exited successfully';
            $result;
        } @workers;
        my @attempts = map { @{$_->{attempts}} } @results;
        is_deeply [sort map { $_->{to} } @attempts], ['reset-active@example.invalid', 'reset-uncertain@example.invalid'],
            'eligible accounts with fresh jobs and readable codes get one mail attempt across workers, aliases, and unknown SMTP outcomes';
        is_deeply [map { $_->{logged_code} } @results], [0, 0], 'successful and uncertain sends do not expose a code in diagnostics';
        ok !$queue->peek_buried, 'uncertain delivery is consumed instead of being buried for retry';
        my ($code) = map { $_->{code} } grep { $_->{to} eq $user->email } @attempts;
        ok $code, 'the mail contains a code';
        if ($code) {
            my $reset = $request->(POST 'http://localhost/account/reset-password-code',
                Content => [code => $code, password1 => 'new-password', password2 => 'new-password']);
            is $reset->code, 302, 'the web process accepts the code issued by a separate worker';
            ok $reset->header('Set-Cookie'), 'redeeming the code still issues a session';
            my $replay = $request->(POST 'http://localhost/account/reset-password-code',
                Content => [code => $code, password1 => 'replay-password', password2 => 'replay-password']);
            is $replay->code, 200, 'reusing a consumed reset code is rejected';
            ok !Wing->cache->get(Wing::Password::reset_code_cache_key($code)), 'consumed reset code is removed from cache';
            ok !$replay->header('Set-Cookie'), 'reusing a consumed reset code issues no session';
            ok $user->get_from_storage->is_password_valid('new-password'), 'reusing a consumed reset code does not overwrite the password';
        }
    };
    subtest 'forked workers issue distinct single-use codes per user and clear secondary auth' => sub {
        my $user_a = $users->create({username => 'reset-fork-a', email => 'reset-fork-a@example.invalid'});
        my $user_b = $users->create({username => 'reset-fork-b', email => 'reset-fork-b@example.invalid'});
        is $submit->($user_a->email, '192.0.2.36')->code, 302, 'queued first user reset';
        is $submit->($user_b->email, '192.0.2.36')->code, 302, 'queued second user reset';

        my $forked_worker = <<'PERL';
use strict;
use warnings;
use Wing;
use Wingman;
use Parallel::ForkManager;
use JSON qw(encode_json);

my $config = Wing->config->config;
$config->{mkits} = "$ENV{WING_HOME}/var/init/var/mkits/";
$config->{smtp} = {host => 'smtp.example.invalid'};

# Reproduce wingman.pl parent state where Perl's PRNG is seeded before forking workers.
my $seeded = rand();
my $pfm = Parallel::ForkManager->new(1);
my @sent;
$pfm->run_on_finish(sub {
    my ($pid, $exit, $ident, $sig, $dump, $data) = @_;
    push @sent, $data if defined $data;
});

for (1 .. 2) {
    my $pid = $pfm->start;
    next if $pid;
    my $sent;
    no warnings 'redefine';
    local *Email::Sender::Simple::send = sub {
        my $mail = $_[1];
        my ($code) = map { $_->body_str =~ /[?]code=([a-zA-Z0-9.\/]{36})/ } $mail->subparts;
        $sent = {to => $mail->header('To'), code => $code};
        return 1;
    };
    my $queue = Wingman->new;
    my $job = $queue->reserve(5);
    $job->run if $job;
    $queue->disconnect;
    $pfm->finish(0, $sent);
}
$pfm->wait_all_children;
print encode_json(\@sent);
PERL
        open my $pipe, '-|', $^X, "-I$ENV{WING_HOME}/lib", "-I$ENV{WING_APP}/lib", '-e', $forked_worker
            or die "Cannot start forked reset workers: $!";
        my $sent = decode_json(do { local $/; <$pipe> });
        ok close $pipe, 'forked reset manager exited cleanly';
        my %codes = map { $_->{to} => $_->{code} } @$sent;
        my ($code_a, $code_b) = @codes{$user_a->email, $user_b->email};
        ok defined $code_a && length($code_a) == 36, 'first forked worker issued a 36-char code';
        ok defined $code_b && length($code_b) == 36, 'second forked worker issued a 36-char code';
        isnt $code_a, $code_b, 'consecutive forked workers never issue the same reset code';
        is(Wing->cache->get(Wing::Password::reset_code_cache_key($code_a)), $user_a->id, 'first code maps to first user');
        is(Wing->cache->get(Wing::Password::reset_code_cache_key($code_b)), $user_b->id, 'second code maps to second user');

        my $prior_session_a = $user_a->start_session({ ip_address => '127.0.0.1' });
        $user_a->mark_secondary_auth_verified($prior_session_a);
        ok $user_a->has_secondary_auth_token($prior_session_a), 'first user has secondary auth before reset';
        my $reset_a = $request->(POST 'http://localhost/account/reset-password-code',
            Cookie  => 'session_id='.$prior_session_a->id,
            Content => [code => $code_a, password1 => 'fork-pass-a', password2 => 'fork-pass-a']);
        is $reset_a->code, 302, 'first user reset succeeds';
        my ($sid_a) = ($reset_a->header('Set-Cookie') // '') =~ /session_id=([^;]+)/;
        ok $sid_a, 'first user reset issues a session cookie';
        is(Wing::Session->new(id => $sid_a, db => Wing->db)->user_id, $user_a->id,
            'first user reset logs into first user, not second user');
        ok !$user_a->has_secondary_auth_token($prior_session_a), 'password reset clears prior session secondary auth verification';
        ok !$user_a->has_secondary_auth_token($sid_a), 'password reset new session is not secondary-auth verified';

        my $reset_b = $request->(POST 'http://localhost/account/reset-password-code',
            Content => [code => $code_b, password1 => 'fork-pass-b', password2 => 'fork-pass-b']);
        is $reset_b->code, 302, 'second user reset still succeeds with its own code';
        my ($sid_b) = ($reset_b->header('Set-Cookie') // '') =~ /session_id=([^;]+)/;
        ok $sid_b, 'second user reset issues a session cookie';
        is(Wing::Session->new(id => $sid_b, db => Wing->db)->user_id, $user_b->id,
            'second user reset logs into second user');
    };
    subtest 'legacy unversioned reset codes are rejected and concurrent redemption claims atomically' => sub {
        my $target = $users->create({username => 'reset-atomic', email => 'reset-atomic@example.invalid'});
        $target->encrypt_and_set_password('initial-atomic-pass')->update;

        # Pre-fix unversioned keys must never be accepted after rollout.
        my $legacy_code = 'LegacyPreFixCode00000000000000000001';
        Wing->cache->set('password_reset'.$legacy_code, $target->id, 3600);
        my $legacy_res = $request->(POST 'http://localhost/account/reset-password-code',
            Content => [code => $legacy_code, password1 => 'legacy-hijack', password2 => 'legacy-hijack']);
        is $legacy_res->code, 200, 'unversioned legacy reset code is rejected';
        ok !$legacy_res->header('Set-Cookie'), 'unversioned legacy reset code issues no session';
        ok $target->get_from_storage->is_password_valid('initial-atomic-pass'), 'legacy code leaves password unchanged';

        # Even if a second request reads the token before the first removes it, only one claim can win.
        my $race_code = $target->generate_password_reset_code;
        {
            no warnings 'redefine';
            local *Wing::Cache::remove = sub { return 1 };
            my $first = $request->(POST 'http://localhost/account/reset-password-code',
                Content => [code => $race_code, password1 => 'winner-pass', password2 => 'winner-pass']);
            my $second = $request->(POST 'http://localhost/account/reset-password-code',
                Content => [code => $race_code, password1 => 'loser-pass', password2 => 'loser-pass']);
            is $first->code, 302, 'first claimant succeeds';
            ok $first->header('Set-Cookie'), 'first claimant receives session';
            is $second->code, 200, 'second claimant is rejected even when token removal has not landed';
            ok !$second->header('Set-Cookie'), 'second claimant receives no session';
            ok $target->get_from_storage->is_password_valid('winner-pass'), 'second claimant cannot overwrite winner password';
        }

        # Real concurrent processes racing on the same reset code allow strictly one redemption.
        my $parallel_code = $target->generate_password_reset_code;
        my $racer = <<'PERL';
use strict;
use warnings;
use Dancer ':syntax';
use Wing;
use Wing::Web::Account;
use Plack::Test;
use Dancer::Handler;
use HTTP::Request::Common qw(POST);
use JSON qw(encode_json);

set show_errors => 0;
set views => $ENV{WING_HOME}.'/var/init/views';
set engines => {template_toolkit => {start_tag => '[%', end_tag => '%]'}};
set template => 'template_toolkit';
my ($code, $password) = @ARGV;
# Wait for parent to close STDIN so all racers fire together.
do { local $/; my $go = <STDIN> };
my $res;
test_psgi(Dancer::Handler->get_handler->psgi_app, sub {
    my $req = shift;
    $res = $req->(POST 'http://localhost/account/reset-password-code',
        Content => [code => $code, password1 => $password, password2 => $password]);
});
print encode_json({code => $res->code, has_cookie => ($res->header('Set-Cookie') ? 1 : 0), password => $password});
PERL
        my (@pipes, @writers);
        for my $i (1 .. 4) {
            pipe(my $in_r, my $in_w) or die $!;
            pipe(my $out_r, my $out_w) or die $!;
            my $pid = fork();
            die "Cannot fork racer: $!" unless defined $pid;
            if ($pid == 0) {
                close $in_w;
                close $out_r;
                open STDIN, '<&', $in_r or die $!;
                open STDOUT, '>&', $out_w or die $!;
                exec $^X, "-I$ENV{WING_HOME}/lib", "-I$ENV{WING_APP}/lib", '-e', $racer, $parallel_code, "parallel-pass-$i";
                die "exec failed: $!";
            }
            close $in_r;
            close $out_w;
            push @writers, $in_w;
            push @pipes, [$pid, $out_r];
        }
        close $_ for @writers;
        my @outcomes;
        for my $entry (@pipes) {
            my ($pid, $out_r) = @$entry;
            my $raw = do { local $/; <$out_r> };
            close $out_r;
            waitpid $pid, 0;
            is $?, 0, 'concurrent reset racer exited cleanly';
            push @outcomes, decode_json($raw);
        }
        my @winners = grep { $_->{code} == 302 && $_->{has_cookie} } @outcomes;
        my @losers  = grep { $_->{code} == 200 && !$_->{has_cookie} } @outcomes;
        is scalar(@winners), 1, 'strictly one concurrent reset request succeeds';
        is scalar(@losers), 3, 'all other concurrent reset requests are rejected';
        ok $target->get_from_storage->is_password_valid($winners[0]{password}), 'stored password matches the single winner';

        # Claim failure fails closed without changing the password or creating a session.
        my $fail_code = $target->generate_password_reset_code;
        my $before_pass = $winners[0]{password};
        {
            no warnings 'redefine';
            local *Wing::Cache::take_authentication_slot = sub { die "memcached down\n" };
            my $failed = $request->(POST 'http://localhost/account/reset-password-code',
                Content => [code => $fail_code, password1 => 'should-not-save', password2 => 'should-not-save']);
            is $failed->code, 503, 'cache failure during reset claim fails closed with 503';
            ok !$failed->header('Set-Cookie'), 'failed claim issues no session';
            ok $target->get_from_storage->is_password_valid($before_pass), 'failed claim leaves password unchanged';
        }
    };
});
$queue->disconnect;
done_testing;
