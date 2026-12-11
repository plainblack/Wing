use strict;
use warnings;
use Test::More import => ['!pass'];
use Dancer ':syntax';
use Wing;
use Wing::Password;
use Wing::Web;
use Wing::Web::Account;
use Wing::Web::Admin::User;
use Plack::Test;
use Dancer::Handler;
use HTTP::Request::Common;
use Digest::MD5 qw(md5_base64);

set show_errors => 0;
set views => $ENV{WING_HOME}.'/var/init/views';
set engines => {template_toolkit => {start_tag => '[%', end_tag => '%]'}};
set template => 'template_toolkit';
my $user = Wing->db->resultset('User')->new({username => 'origin-user'});
$user->encrypt_and_set_password('origin-password');
$user->insert;
my $code = $user->generate_password_reset_code;
my $users = Wing->db->resultset('User');
$users->create({username => 'inactive-user', email => 'inactive@example.invalid'})->deactivate;
$users->create({username => 'passwordless-user', email => 'passwordless@example.invalid'});
my $legacy = $users->create({username => 'legacy-user', email => 'legacy@example.invalid',
    password_type => 'md5', password => md5_base64('legacy-password')});
my $app = Dancer::Handler->get_handler->psgi_app;
test_psgi $app, sub {
    my $request = shift;
    subtest 'rejected browser credentials get one response and one bcrypt check' => sub {
        my @costs;
        my $bcrypt_hash = \&Crypt::Eksblowfish::Bcrypt::bcrypt_hash;
        no warnings 'redefine';
        local *Crypt::Eksblowfish::Bcrypt::bcrypt_hash = sub { push @costs, $_[0]->{cost}; $bcrypt_hash->(@_) };
        for my $name (qw(missing-user inactive-user passwordless-user legacy-user origin-user)) {
            @costs = ();
            my $response = $request->(POST 'http://localhost/login', Content => [login => $name, password => 'wrong-password']);
            is $response->code, 200, 'credential rejection shows login form';
            like $response->content, qr/Invalid login or password\./, 'credential rejection uses generic wording';
            ok !$response->header('Set-Cookie'), 'credential rejection issues no session';
            is_deeply \@costs, [8], 'credential rejection does the configured bcrypt work';
        }
    };
    my $legacy_login = $request->(POST 'http://localhost/login', Content => [login => $legacy->username, password => 'legacy-password']);
    is $legacy_login->code, 302, 'correct legacy credentials still log in';
    is $legacy->get_from_storage->password_type, 'bcrypt', 'successful legacy login still upgrades the password';
    for my $headers ([Origin => 'https://app.example'], [Origin => 'null'], ['Sec-Fetch-Site' => 'cross-site']) {
        my $login = $request->(POST 'http://localhost/login', @$headers,
            Content => [login => $user->username, password => 'origin-password']);
        is $login->code, 302, "login with @$headers succeeds";
        like $login->header('Set-Cookie'), qr/session_id=/, 'login issues a session';
    }
    for my $headers ([], [Origin => 'http://LOCALHOST:80'], ['Sec-Fetch-Site' => 'same-origin']) {
        my $res = $request->(POST 'http://localhost/login', @$headers,
            Content => [login => $user->username, password => 'origin-password']);
        is $res->code, 302, 'headerless and same-origin HTTP login survive';
        like $res->header('Set-Cookie'), qr/SameSite=Lax/, 'HTTP cookie has SameSite';
        unlike $res->header('Set-Cookie'), qr/; Secure/i, 'HTTP cookie is usable on HTTP';
        like $res->header('Set-Cookie'), qr/HttpOnly/i, 'session cookie is HttpOnly by default';
        like $res->header('Set-Cookie'), qr/path=\/; expires=/, 'root path and expiry retained';
    }
    {
        my $orig_get = \&Config::JSON::get;
        no warnings 'redefine';
        local *Config::JSON::get = sub {
            my ($self, $path) = @_;
            return 0 if defined $path && $path eq 'session_cookie/http_only';
            return $orig_get->(@_);
        };
        my $res = $request->(POST 'http://localhost/login',
            Content => [login => $user->username, password => 'origin-password']);
        is $res->code, 302, 'login succeeds with session_cookie/http_only=0';
        unlike $res->header('Set-Cookie'), qr/HttpOnly/i, 'login cookie omits HttpOnly when session_cookie/http_only is 0';
    }
    for my $proxy (0, 1) {
        set behind_proxy => $proxy;
        my $res = $request->(POST 'http://localhost/login', 'X-Forwarded-Proto' => 'https',
            Content => [login => $user->username, password => 'origin-password']);
        is $res->code, 302, 'login succeeds';
        is !!($res->header('Set-Cookie') =~ /; Secure/i), !!$proxy, 'forwarded HTTPS trusted only behind_proxy';
    }
    set behind_proxy => 0;
    my $key = $user->apikeys->create({name => 'origin-sso'});
    my $sso = Wing::SSO->new(db => Wing->db, api_key_id => $key->id,
        postback_uri => 'native', requested_permissions => [''], browser => 'origin-browser')->store;
    my $sso_login = $request->(POST 'http://localhost/login', Origin => 'https://app.example', Cookie => 'sso_browser=origin-browser',
        Content => [login => $user->username, password => 'origin-password', sso_id => $sso->id]);
    is $sso_login->code, 302, 'SSO login still redirects';
    is(Wing::SSO->new(db => Wing->db, id => $sso->id)->user_id, $user->id,
        'SSO login associates authenticated user');
    my $created = $request->(POST 'http://localhost/account/create', Origin => 'https://app.example',
        Content => [username => 'origin-created', email => 'origin-created@example.invalid', password1 => 'created-password', password2 => 'created-password']);
    is $created->code, 302, 'cross-origin account creation succeeds';
    my $created_login = $request->(POST 'http://localhost/login', Content => [login => 'origin-created', password => 'created-password']);
    is $created_login->code, 302, 'newly created account can log in';
    my $reset = $request->(POST 'http://localhost/account/reset-password-code', Origin => 'https://app.example',
        Content => [code => $code, password1 => 'reset-password', password2 => 'reset-password']);
    is $reset->code, 302, 'cross-origin password reset establishes session';
    my $reset_replay = $request->(POST 'http://localhost/account/reset-password-code',
        Content => [code => $code, password1 => 'second-password', password2 => 'second-password']);
    is $reset_replay->code, 200, 'password reset code cannot be reused';
    ok !Wing->cache->get(Wing::Password::reset_code_cache_key($code)), 'consumed reset code is removed from cache';
    ok !$reset_replay->header('Set-Cookie'), 'reused reset code issues no session';
    my $reset_login = $request->(POST 'http://localhost/login', Content => [login => $user->username, password => 'reset-password']);
    is $reset_login->code, 302, 'reset password persists and can log in';

    # Reset and login accept the same non-empty passwords, including "0".
    my $zero_user = $users->create({username => 'zero-pass-user', email => 'zero-pass@example.invalid'});
    my $zero_code = $zero_user->generate_password_reset_code;
    my $zero_reset = $request->(POST 'http://localhost/account/reset-password-code',
        Content => [code => $zero_code, password1 => '0', password2 => '0']);
    is $zero_reset->code, 302, 'reset accepts non-empty password "0"';
    my $zero_login = $request->(POST 'http://localhost/login', Content => [login => $zero_user->username, password => '0']);
    is $zero_login->code, 302, 'web login accepts password "0" saved by reset';
    like $zero_login->header('Set-Cookie'), qr/session_id=/, 'web login with password "0" issues a session';

    my $session1 = $user->start_session({ip_address => '127.0.0.1'});
    my $session2 = $user->start_session({ip_address => '127.0.0.1'});
    $user->current_session($session1);

    Wing->cache->set('2factor-verify-'.$user->id, 'once-token', 60 * 30);
    {
        no warnings 'redefine';
        local *Wing::Cache::remove = sub { return 1 };
        ok $user->verify_secondary_auth('once-token'), 'valid secondary auth token verifies once';
        ok !$user->verify_secondary_auth('once-token'), 'secondary auth token claim blocks concurrent replay even before removal';
    }
    ok $user->has_secondary_auth_token($session1), 'session 1 is marked secondary-auth verified';
    ok !$user->has_secondary_auth_token($session2), 'session 2 remains unverified after verifying session 1';
    ok !$user->verify_secondary_auth(['ref-token']), 'non-scalar secondary auth token is rejected';

    Wing->cache->set('2factor-verify-'.$user->id, 'fail-token', 60 * 30);
    {
        no warnings 'redefine';
        local *Wing::Cache::take_authentication_slot = sub { die "memcached down\n" };
        ok !$user->verify_secondary_auth('fail-token'), 'secondary auth verification fails closed when atomic claim fails';
    }
    Wing->cache->set('2factor-verify-'.$user->id, 'race-2fa', 60 * 30);
    {
        my (@pipes, @writers);
        for (1 .. 4) {
            pipe(my $in_r, my $in_w) or die $!;
            pipe(my $out_r, my $out_w) or die $!;
            my $pid = fork();
            die "Cannot fork 2fa racer: $!" unless defined $pid;
            if ($pid == 0) {
                close $in_w;
                close $out_r;
                open STDIN, '<&', $in_r or die $!;
                open STDOUT, '>&', $out_w or die $!;
                exec $^X, "-I$ENV{WING_HOME}/lib", "-I$ENV{WING_APP}/lib", '-e',
                    'use Wing; my ($uid, $tok, $sid) = @ARGV; do { local $/; my $go = <STDIN> }; my $u = Wing->db->resultset("User")->find($uid); print($u->verify_secondary_auth($tok, $sid) ? "1\n" : "0\n");',
                    $user->id, 'race-2fa', $session2->id;
                die "exec failed: $!";
            }
            close $in_r;
            close $out_w;
            push @writers, $in_w;
            push @pipes, [$pid, $out_r];
        }
        close $_ for @writers;
        my $verified_count = 0;
        for my $entry (@pipes) {
            my ($pid, $out_r) = @$entry;
            chomp(my $out = <$out_r> // '');
            close $out_r;
            waitpid $pid, 0;
            is $?, 0, 'concurrent 2fa racer exited cleanly';
            $verified_count += ($out eq '1' ? 1 : 0);
        }
        is $verified_count, 1, 'strictly one concurrent secondary auth verification succeeds';
        ok $user->has_secondary_auth_token($session2), 'winning racer marked session 2 verified';
    }
    my $allowed = $request->(POST 'https://localhost/login',
        Content => [login => $user->username, password => 'reset-password']);
    is $allowed->code, 302, 'HTTPS login succeeds';
    like $allowed->header('Set-Cookie'), qr/SameSite=Lax/, 'session cookie has SameSite=Lax';
    like $allowed->header('Set-Cookie'), qr/; Secure(?:;|$)/i, 'native HTTPS session cookie is Secure';

    my $admin = Wing->db->resultset('User')->create({username => 'cookie-admin', email => 'cookie-admin@example.invalid', admin => 1});
    for my $scheme ('http', 'https') {
        my $session = $admin->start_session({ip_address => '127.0.0.1'});
        my $res = $request->(POST "$scheme://localhost/admin/user/".$user->id.'/become',
            Cookie => 'session_id='.$session->id);
        is $res->code, 302, 'admin impersonation still succeeds';
        my $cookie = $res->header('Set-Cookie') || '';
        like $cookie, qr/SameSite=Lax/, 'admin session cookie is Lax';
        is !!($cookie =~ /; Secure/i), !!($scheme eq 'https'), 'admin cookie follows HTTPS';
        like $cookie, qr/HttpOnly/i, 'admin become cookie is HttpOnly by default';
        my ($new_sid) = $cookie =~ /session_id=([^;]+)/;
        ok $user->has_secondary_auth_token($new_sid), 'admin become marks the new session secondary-auth verified';
    }
};
done_testing;
