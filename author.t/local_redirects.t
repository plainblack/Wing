use strict;
use warnings;
use Test::More import => ['!pass'];
use Dancer ':syntax';
use Wing;
use Wing::Web;
use Wing::Web::Account;
use Plack::Test;
use Dancer::Handler;
use HTTP::Request::Common qw(GET POST);

set show_errors => 0;
set views => $ENV{WING_HOME}.'/var/init/views';
set engines => {template_toolkit => {start_tag => '[%', end_tag => '%]'}};
set template => 'template_toolkit';

# Unit tests for Wing::Dancer::local_redirect_path
is Wing::Dancer::local_redirect_path('/account', '/'), '/account', 'simple local path allowed';
is Wing::Dancer::local_redirect_path('/staff/time-off?tab=1&x=a%20b#top', '/'), '/staff/time-off?tab=1&x=a%20b#top', 'local path with query, fragment, and %20 allowed';
is Wing::Dancer::local_redirect_path('https://evil.example/phish', '/login'), '/login', 'absolute https URL rejected';
is Wing::Dancer::local_redirect_path('http://evil.example/phish', '/login'), '/login', 'absolute http URL rejected';
is Wing::Dancer::local_redirect_path('//evil.example/phish', '/login'), '/login', 'protocol-relative URL rejected';
is Wing::Dancer::local_redirect_path('/\\evil.example', '/login'), '/login', 'leading slash-backslash rejected';
is Wing::Dancer::local_redirect_path('/foo\\bar', '/login'), '/login', 'embedded backslash rejected';
is Wing::Dancer::local_redirect_path('/foo bar', '/login'), '/login', 'literal space rejected';
is Wing::Dancer::local_redirect_path("/foo\r\nLocation: https://evil.example", '/login'), '/login', 'CRLF rejected';
is Wing::Dancer::local_redirect_path('/foo%0d%0aSet-Cookie:x=1', '/login'), '/login', 'percent-encoded CRLF rejected';
is Wing::Dancer::local_redirect_path('/foo%0D%0A', '/login'), '/login', 'upper-case percent-encoded CRLF rejected';
is Wing::Dancer::local_redirect_path('/foo%00', '/login'), '/login', 'percent-encoded NUL rejected';
is Wing::Dancer::local_redirect_path('/foo%7f', '/login'), '/login', 'percent-encoded DEL rejected';
is Wing::Dancer::local_redirect_path("/foo\x7f", '/login'), '/login', 'literal DEL rejected';
is Wing::Dancer::local_redirect_path('/foo?q=%2f%7e%20', '/login'), '/foo?q=%2f%7e%20', 'other percent-encoded bytes allowed';
is Wing::Dancer::local_redirect_path(['/account'], '/login'), '/login', 'arrayref rejected';
is Wing::Dancer::local_redirect_path(undef, '/login'), '/login', 'undef returns default';
is Wing::Dancer::local_redirect_path('', '/login'), '/login', 'empty string returns default';

my $user = Wing->db->resultset('User')->new({
    username => 'redir-user',
    email    => 'redir-user@example.invalid',
});
$user->encrypt_and_set_password('redir-password');
$user->insert;

my $app = Dancer::Handler->get_handler->psgi_app;

test_psgi $app, sub {
    my $request = shift;

    # /logout blocks external and scheme-relative redirects
    for my $bad ('https://evil.example', '//evil.example', '/\\evil.example') {
        my $res = $request->(GET 'http://localhost/logout?redirect_after='.$bad);
        is $res->code, 302, "GET /logout with $bad redirects";
        is $res->header('Location'), 'http://localhost/login', "GET /logout rejects $bad and falls back to /login";
    }
    my $logout_crlf = $request->(GET 'http://localhost/logout?redirect_after=/account%250d%250aSet-Cookie:%2520x=1');
    is $logout_crlf->header('Location'), 'http://localhost/login', 'GET /logout rejects an encoded CRLF';
    my $logout_query = $request->(GET 'http://localhost/logout?redirect_after=%2Fstaff%3Fa%3D%2526b');
    is $logout_query->header('Location'), 'http://localhost/staff?a=%26b', 'GET /logout keeps an encoded ampersand in the return path';
    my $logout_unicode = $request->(GET 'http://localhost/logout?redirect_after=%2Ftags%2F%E6%97%A5%C3%A9');
    is $logout_unicode->header('Location'), 'http://localhost/tags/%E6%97%A5%C3%A9', 'GET /logout escapes a non-ASCII return path as UTF-8';
    my $logout_ok = $request->(GET 'http://localhost/logout?redirect_after=/account');
    is $logout_ok->code, 302, 'GET /logout with local path redirects';
    is $logout_ok->header('Location'), 'http://localhost/account', 'GET /logout preserves safe local path';

    # /account/verify/secondary/auth blocks external redirects
    my $session = $user->start_session({ ip_address => '127.0.0.1' });
    my $bad_redirect_token = $user->issue_secondary_auth_token;
    my $sec_bad = $request->(
        GET 'http://localhost/account/verify/secondary/auth?token='.$bad_redirect_token.'&redirect=https://evil.example',
        Cookie => 'session_id='.$session->id,
    );
    is $sec_bad->code, 302, 'secondary auth with external redirect redirects';
    is $sec_bad->header('Location'), 'http://localhost/', 'secondary auth rejects external redirect and falls back to /';

    my $good_redirect_token = $user->issue_secondary_auth_token;
    my $sec_ok = $request->(
        GET 'http://localhost/account/verify/secondary/auth?token='.$good_redirect_token.'&redirect=/staff',
        Cookie => 'session_id='.$session->id,
    );
    is $sec_ok->code, 302, 'secondary auth with local redirect redirects';
    is $sec_ok->header('Location'), 'http://localhost/staff', 'secondary auth preserves safe local path';

    my $verified_query = $request->(
        GET 'http://localhost/account/verify/secondary/auth?redirect=%2Fstaff%3Fa%3D%2526b',
        Cookie => 'session_id='.$session->id,
    );
    is $verified_query->header('Location'), 'http://localhost/staff?a=%26b', 'verified GET keeps an encoded ampersand in the return path';

    my $verified_post = $request->(
        POST 'http://localhost/account/verify/secondary/auth',
        Cookie  => 'session_id='.$session->id,
        Content => [redirect => '/staff?a=%26b'],
    );
    is $verified_post->header('Location'), 'http://localhost/staff?a=%26b', 'verified POST keeps an encoded ampersand in the return path';

    # POST /login blocks external redirect_after (param and cookie)
    my $login_bad = $request->(POST 'http://localhost/login',
        Content => [login => $user->username, password => 'redir-password', redirect_after => 'https://evil.example']);
    is $login_bad->code, 302, 'login with external redirect_after redirects';
    is $login_bad->header('Location'), 'http://localhost/account', 'login rejects external redirect_after';

    my $login_bad_cookie = $request->(POST 'http://localhost/login',
        Cookie  => 'redirect_after=//evil.example',
        Content => [login => $user->username, password => 'redir-password']);
    is $login_bad_cookie->code, 302, 'login with external cookie redirect redirects';
    is $login_bad_cookie->header('Location'), 'http://localhost/account', 'login rejects external cookie redirect_after';

    my $login_ok = $request->(POST 'http://localhost/login',
        Content => [login => $user->username, password => 'redir-password', redirect_after => '/account/overview']);
    is $login_ok->code, 302, 'login with safe local redirect_after redirects';
    is $login_ok->header('Location'), 'http://localhost/account/overview', 'login preserves safe local redirect_after';

    my $login_query = $request->(POST 'http://localhost/login',
        Content => [login => $user->username, password => 'redir-password', redirect_after => '/staff?a=%26b']);
    is $login_query->header('Location'), 'http://localhost/staff?a=%26b', 'login keeps an encoded ampersand in redirect_after';

    # GET /account/facebook only sets redirect_after cookie when safe local path
    {
        no warnings 'redefine';
        local Wing->config->config->{facebook} = {app_id => 'redirect-app', secret => 'redirect-secret', postback => 'http://localhost/account/facebook/postback'};
        local *Wing::Web::Account::facebook = sub {
            return bless {}, 'TestFakeFacebook';
        };
        my $fb_bad = $request->(GET 'http://localhost/account/facebook?redirect_after=https://evil.example');
        is $fb_bad->code, 302, 'facebook redirect runs';
        unlike $fb_bad->header('Set-Cookie') || '', qr/redirect_after=/, 'facebook does not set redirect_after cookie for external URL';

        my $fb_ok = $request->(GET 'http://localhost/account/facebook?redirect_after=/account/overview');
        is $fb_ok->code, 302, 'facebook redirect with local path runs';
        like $fb_ok->header('Set-Cookie') || '', qr/redirect_after=%2Faccount%2Foverview|redirect_after=\/account\/overview/, 'facebook sets redirect_after cookie for safe local path';
    }
};

{
    package TestFakeFacebook;
    sub auth_uri { 'https://www.facebook.com/v3.1/dialog/oauth' }
}

done_testing();
