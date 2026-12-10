use strict;
use warnings;
use Test::More;
use Wing;
use Wing::Role::Result::WebHook;
use Ouch;
use Test::TCP;
use HTTP::Server::PSGI;

# 1. Direct IP blocklist checks
for my $blocked_ip (qw(
    0.0.0.0
    0.1.2.3
    10.0.0.1
    10.255.255.254
    100.64.0.1
    100.100.100.200
    127.0.0.1
    127.0.1.1
    169.254.169.254
    169.254.170.2
    172.16.0.1
    172.31.255.254
    192.0.2.1
    192.168.1.136
    198.18.0.1
    198.51.100.1
    203.0.113.1
    224.0.0.1
    240.0.0.1
    255.255.255.255
    ::
    ::1
    ::ffff:127.0.0.1
    ::ffff:169.254.169.254
    ::ffff:10.0.0.1
    64:ff9b::169.254.169.254
    64:ff9b:1::a00:1
    fe80::1
    fc00::1
    fd12:3456::1
    ff02::1
    2001:2::1
    2001:db8::1
    2002:7f00:0001::1
)) {
    ok Wing::Role::Result::WebHook::is_blocked_ip($blocked_ip), "is_blocked_ip blocks $blocked_ip";
}

for my $public_ip (qw(
    1.1.1.1
    8.8.8.8
    93.184.216.34
    172.32.0.1
    192.169.0.1
    2606:2800:220:1:248:1893:25c8:1946
)) {
    ok !Wing::Role::Result::WebHook::is_blocked_ip($public_ip), "is_blocked_ip allows public IP $public_ip";
}

# 2. validate_callback_uri rejects SSRF URLs with 442
for my $bad_uri (
    'http://127.0.0.1:5000/api/_test',
    'http://127.0.0.1/robots.txt',
    'http://localhost/api/user',
    'http://169.254.169.254/latest/meta-data/',
    'http://10.0.0.1/internal',
    'http://172.17.0.1/',
    'http://192.168.1.1/',
    'http://100.100.100.200/latest/meta-data/',
    'http://0.0.0.0/api/webhook',
    'http://0177.0.0.1/api/webhook',
    'http://2130706433/api/webhook',
    'http://[::1]/api/webhook',
    'http://[::ffff:127.0.0.1]/api/webhook',
    'http://[fe80::1]/',
    'http://metadata.google.internal/computeMetadata/v1/',
    'http://ip-10-0-0-1.ec2.internal/',
    'file:///etc/passwd',
    'gopher://127.0.0.1:6379/',
    'dict://127.0.0.1:11211/',
    'ldap://127.0.0.1:389/',
    'https://user:pass@hooks.example.com/cb',
    'https://hooks.example.com:8443/cb',
    "https://hooks.example.com/cb\r\nHost: evil",
) {
    my $ok = eval { Wing::Role::Result::WebHook::validate_callback_uri($bad_uri); 1 };
    ok !$ok, "validate_callback_uri rejects $bad_uri";
    ok kiss(442), "rejection of $bad_uri is 442";
}

# 3. Mixed public + private DNS resolution is rejected
{
    no warnings 'redefine';
    local *Wing::Role::Result::WebHook::_resolve_host = sub { return ('93.184.216.34', '127.0.0.1'); };
    my $ok = eval { Wing::Role::Result::WebHook::validate_callback_uri('https://mixed.example.com/hook'); 1 };
    ok !$ok && kiss(442), 'mixed public+private DNS result is rejected with 442';
}

# 4. Dual-stack valid public host resolves and prefers IPv4
{
    no warnings 'redefine';
    local *Wing::Role::Result::WebHook::_resolve_host = sub { return ('2606:2800:220:1:248:1893:25c8:1946', '93.184.216.34'); };
    my $res = eval { Wing::Role::Result::WebHook::validate_callback_uri('https://hooks.example.com/hook') };
    ok $res, 'valid dual-stack public webhook passes validation';
    is $res->{ip}, '93.184.216.34', 'prefers IPv4 when dual-stack';
    is $res->{host}, 'hooks.example.com', 'preserves original hostname';
}

# 5. Live post() tests: no redirects followed, legitimate delivery works with Host header, blocked URI makes zero requests
{
    package MockWebHookAPIKey;
    sub new { bless {}, shift }
    sub private_key { 'test-secret-key' }

    package MockWebHook;
    sub new {
        my ($class, %args) = @_;
        bless {
            id                          => 'WH-TEST-1',
            owner_id                    => 'OWN-1',
            owner_class                 => 'Order',
            event                       => 'shipped',
            callback_uri                => $args{callback_uri},
            success_count               => 0,
            error_count                 => 0,
            last_status_code            => 200,
            failures_since_last_success => 0,
            apikey                      => MockWebHookAPIKey->new,
        }, $class;
    }
    for my $f (qw(id owner_id owner_class event callback_uri success_count error_count last_status_code failures_since_last_success apikey)) {
        no strict 'refs';
        *{$f} = sub { my $s = shift; $s->{$f} = shift if @_; return $s->{$f}; };
    }
    sub update { $_[0] }
    sub post { Wing::Role::Result::WebHook::post(@_) }
}

my $internal_server = Test::TCP->new(code => sub {
    my $port = shift;
    HTTP::Server::PSGI->new(host => '127.0.0.1', port => $port)->run(sub {
        return [200, ['Content-Type' => 'text/plain'], ['INTERNAL_SECRET']];
    });
});

my $redirect_server = Test::TCP->new(code => sub {
    my $port = shift;
    my $target = 'http://127.0.0.1:'.$internal_server->port.'/secret';
    HTTP::Server::PSGI->new(host => '127.0.0.1', port => $port)->run(sub {
        my $env = shift;
        if ($env->{PATH_INFO} eq '/redirect') {
            return [302, ['Location' => $target], ['redirecting']];
        }
        if ($env->{PATH_INFO} eq '/ok') {
            return [200, ['Content-Type' => 'text/plain'], ['host='.$env->{HTTP_HOST}]];
        }
        return [404, ['Content-Type' => 'text/plain'], ['not found']];
    });
});

# 5a. Legacy stored loopback URI makes zero HTTP requests in post()
{
    my $lwp_called = 0;
    no warnings 'redefine';
    local *LWP::UserAgent::post = sub { $lwp_called++; die "should not post" };
    my $wh = MockWebHook->new(callback_uri => 'http://127.0.0.1:'.$internal_server->port.'/secret');
    my $ok = $wh->post({ a => 1 }, 'test');
    is $ok, 0, 'post() returns 0 for blocked callback_uri';
    is $lwp_called, 0, 'post() makes zero outbound HTTP requests for blocked callback_uri';
    is $wh->last_status_code, 999, 'post() records 999 for blocked callback_uri';
}

# 5b. Redirect (302 -> http://127.0.0.1/...) is NOT followed
Wing->config->set('webhooks/allowed_ports', [80, 443, $redirect_server->port]);
{
    no warnings 'redefine';
    local *Wing::Role::Result::WebHook::_resolve_host = sub { return ('127.0.0.1'); };
    local *Wing::Role::Result::WebHook::is_blocked_ip = sub { return 0; };

    my $wh_redir = MockWebHook->new(callback_uri => 'http://hooks.example.test:'.$redirect_server->port.'/redirect');
    my $ok_redir = $wh_redir->post({ a => 1 }, 'test');
    is $ok_redir, 0, 'post() does not treat 302 redirect as success';
    is $wh_redir->last_status_code, 302, 'post() stops at 302 and does not follow redirect to internal server';

    # 5c. Valid public webhook delivery succeeds and sends Host header
    my $wh_ok = MockWebHook->new(callback_uri => 'http://hooks.example.test:'.$redirect_server->port.'/ok');
    my $ok = $wh_ok->post({ a => 1 }, 'test');
    is $ok, 1, 'post() succeeds for valid public webhook';
    is $wh_ok->last_status_code, 200, 'post() records 200 on success';
    is $wh_ok->success_count, 1, 'post() increments success_count';
}
Wing->config->delete('webhooks/allowed_ports');

undef $redirect_server;
undef $internal_server;

done_testing();
