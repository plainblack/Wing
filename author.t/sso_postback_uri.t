use strict;
use warnings;
use Test::More import => ['!pass'];
use Dancer ':syntax';
use Wing;
use Wing::SSO;
use Wing::Web::Account;
use Plack::Test;
use Dancer::Handler;
use HTTP::Request::Common qw(GET);

set show_errors => 0;
set behind_proxy => 0;

sub make_user {
    my ($name) = @_;
    my $user = Wing->db->resultset('User')->new({
        username => $name,
        email    => $name.'@example.invalid',
    });
    $user->encrypt_and_set_password('sso-postback-pass');
    return $user->insert;
}

my $owner   = make_user('sso-pb-owner');
my $visitor = make_user('sso-pb-visitor');
my $session = $visitor->start_session({ sso => 0 });

my $restricted_key = $owner->apikeys->create({
    name => 'restricted-app',
    uri  => 'https://app.example.com/landing',
});
my $unrestricted_key = $owner->apikeys->create({
    name => 'open-app',
    uri  => '',
});

# Unit tests for Wing::SSO::postback_allowed
ok Wing::SSO::postback_allowed($restricted_key, 'native'), 'native allowed for key with uri';
ok Wing::SSO::postback_allowed($restricted_key, 'https://app.example.com/callback'), 'matching scheme/host/port allowed';
ok Wing::SSO::postback_allowed($restricted_key, 'https://APP.EXAMPLE.COM:443/callback?x=1'), 'case-insensitive host and explicit default port allowed';
ok !Wing::SSO::postback_allowed($restricted_key, 'https://evil.example.com/callback'), 'mismatched host rejected';
ok !Wing::SSO::postback_allowed($restricted_key, 'http://app.example.com/callback'), 'mismatched scheme rejected';
ok !Wing::SSO::postback_allowed($restricted_key, 'https://app.example.com:8443/callback'), 'mismatched port rejected';
ok !Wing::SSO::postback_allowed($restricted_key, 'https://app.example.com@evil.example.com/cb'), 'userinfo spoof rejected';
ok !Wing::SSO::postback_allowed($restricted_key, 'https://evil.com\\@app.example.com/cb'), 'backslash parser differential rejected';
ok !Wing::SSO::postback_allowed($restricted_key, 'https://user@app.example.com/cb'), 'userinfo on matching host rejected';
ok !Wing::SSO::postback_allowed($restricted_key, 'javascript:alert(1)'), 'javascript scheme rejected';

ok Wing::SSO::postback_allowed($unrestricted_key, 'native'), 'native allowed for key with blank uri';
ok Wing::SSO::postback_allowed($unrestricted_key, 'https://any.example.org/cb'), 'https allowed for key with blank uri';
ok Wing::SSO::postback_allowed($unrestricted_key, 'http://any.example.org/cb'), 'http allowed for key with blank uri';
ok !Wing::SSO::postback_allowed($unrestricted_key, 'javascript:alert(1)'), 'javascript rejected even with blank uri';
ok !Wing::SSO::postback_allowed($unrestricted_key, 'ftp://example.org/cb'), 'ftp rejected even with blank uri';
ok !Wing::SSO::postback_allowed($unrestricted_key, '//evil.example.org/cb'), 'scheme-relative URL rejected';

my $app = Dancer::Handler->get_handler->psgi_app;

test_psgi $app, sub {
    my $request = shift;
    my $cookie  = 'session_id='.$session->id;

    # Matching postback succeeds (redirects to /sso/authorize)
    my $ok_res = $request->(GET 'http://localhost/sso?api_key_id='.$restricted_key->id.'&postback_uri=https://app.example.com/cb', Cookie => $cookie);
    is $ok_res->code, 302, 'GET /sso with matching postback_uri redirects';
    like $ok_res->header('Location'), qr{/sso/authorize\?sso_id=}, 'matching postback_uri proceeds to authorize';

    # Native postback succeeds
    my $native_res = $request->(GET 'http://localhost/sso?api_key_id='.$restricted_key->id.'&postback_uri=native', Cookie => $cookie);
    is $native_res->code, 302, 'GET /sso with postback_uri=native redirects';

    # Mismatched host returns 442
    my $bad_host = $request->(GET 'http://localhost/sso?api_key_id='.$restricted_key->id.'&postback_uri=https://evil.example.com/cb', Cookie => $cookie);
    is $bad_host->code, 442, 'GET /sso with mismatched host returns 442';

    # Mismatched scheme returns 442
    my $bad_scheme = $request->(GET 'http://localhost/sso?api_key_id='.$restricted_key->id.'&postback_uri=http://app.example.com/cb', Cookie => $cookie);
    is $bad_scheme->code, 442, 'GET /sso with mismatched scheme returns 442';

    # Backslash bypass returns 442
    my $bad_backslash = $request->(GET 'http://localhost/sso?api_key_id='.$restricted_key->id.'&postback_uri=https://evil.com%5C@app.example.com/cb', Cookie => $cookie);
    is $bad_backslash->code, 442, 'GET /sso with backslash host differential returns 442';

    # Mismatched port returns 442
    my $bad_port = $request->(GET 'http://localhost/sso?api_key_id='.$restricted_key->id.'&postback_uri=https://app.example.com:8443/cb', Cookie => $cookie);
    is $bad_port->code, 442, 'GET /sso with mismatched port returns 442';

    # Blank uri allows valid https postback
    my $blank_ok = $request->(GET 'http://localhost/sso?api_key_id='.$unrestricted_key->id.'&postback_uri=https://other.example.org/cb', Cookie => $cookie);
    is $blank_ok->code, 302, 'GET /sso with blank api_key uri allows https postback_uri';

    # Blank uri rejects javascript:
    my $blank_js = $request->(GET 'http://localhost/sso?api_key_id='.$unrestricted_key->id.'&postback_uri=javascript:alert(1)', Cookie => $cookie);
    is $blank_js->code, 442, 'GET /sso with blank api_key uri rejects javascript: postback_uri';
};

done_testing();
