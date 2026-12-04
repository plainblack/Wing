use strict;
use warnings;
use Test::More import => ['!pass'];
use Dancer ':syntax';
use Wing;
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
    subtest 'a separate worker sends eligible resets and shares the code with web' => sub {
        $users->create({username => 'reset-optout', email => 'reset-optout@example.invalid', no_email => 1});
        $users->create({username => 'reset-nomail'});
        $users->create({username => 'reset-badmail', email => 'no-domain@'});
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
        }
    };
});
$queue->disconnect;
done_testing;
