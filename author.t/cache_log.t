use strict;
use warnings;
use Test::More;
BEGIN {
    require Config::JSON;
    my $get = \&Config::JSON::get;
    no warnings 'redefine';
    *Config::JSON::get = sub {
        return 'log' if $_[1] eq 'cachelog';
        return ['app-secret-'] if $_[1] eq 'cachelog_skip';
        return $get->(@_);
    };
}
use Wing;
use Log::Log4perl::Appender::TestBuffer;

my $log_config = <<'LOG';
log4perl.logger = DEBUG, buffer
log4perl.appender.buffer = Log::Log4perl::Appender::TestBuffer
log4perl.appender.buffer.layout = SimpleLayout
LOG
Log::Log4perl->init(\$log_config);

my $user = Wing->db->resultset('User')->create({username => 'cachelog-user', email => 'cachelog-user@example.invalid'});
my $session = $user->start_session({ip_address => '127.0.0.1'});
my $token = $user->issue_secondary_auth_token;
ok $user->verify_secondary_auth($token, $session), 'the session is confirmed';
ok $user->has_secondary_auth_token($session), 'the confirmed session is checked';
$user->invalidate_all_secondary_auth;
Wing->cache->set('user-data-'.$user->id, {password_hash => 'cachelog-secret-hash'});
Wing->cache->get('user-data-'.$user->id);
Wing->cache->set($session->id.'_is_human', 1);
Wing->cache->set('ssocachelog-sso-token', {user_id => $user->id});
Wing->cache->set('facebook-signup-cachelog-signup-token', '1234567890');
Wing->cache->set('app-secret-code', 'cachelog-app-secret-value');
Wing->cache->set('cachelog-ordinary', 'cachelog-ordinary-value');

my $logged = Log::Log4perl::Appender::TestBuffer->by_name('buffer')->buffer;
like $logged, qr/CACHE: /, 'cache logging is on';
unlike $logged, qr/\Q$token\E/, 'cache logging never records a confirmation token';
unlike $logged, qr/2factor-/, 'cache logging skips secondary-auth keys, which hold tokens and session ids';
unlike $logged, qr/\Q${\ $session->id}\E/, 'cache logging never records a session id, which signs a user in';
unlike $logged, qr/cachelog-secret-hash|user-data-/, 'cache logging skips cached user rows, which hold password hashes';
unlike $logged, qr/cachelog-sso-token/, 'cache logging never records an SSO token';
unlike $logged, qr/cachelog-signup-token/, 'cache logging never records a Facebook signup token';
unlike $logged, qr/cachelog-app-secret-value|app-secret-/, 'cache logging skips the key prefixes the app lists in cachelog_skip';
like $logged, qr/cachelog-ordinary-value/, 'cache logging still records ordinary entries';

done_testing;
