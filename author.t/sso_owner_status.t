use strict;
use warnings;
use Test::More import => ['!pass'];
use Dancer ':syntax';
use Wing;
use Wing::SSO;
use Wing::Web::Account;
use Plack::Test;
use Dancer::Handler;
use HTTP::Request::Common qw(GET POST);

set show_errors => 0;
set behind_proxy => 0;

sub make_user {
    my ($name) = @_;
    my $user = Wing->db->resultset('User')->new({
        username => $name,
        email    => $name.'@example.invalid',
    });
    $user->encrypt_and_set_password('sso-owner-pass');
    return $user->insert;
}

my $owner   = make_user('sso-owner-active');
my $visitor = make_user('sso-owner-visitor');
my $session = $visitor->start_session({ sso => 0 });

my $api_key = $owner->apikeys->create({
    name => 'owner-status-app',
    uri  => 'https://app.example.com/landing',
});

my $app = Dancer::Handler->get_handler->psgi_app;

test_psgi $app, sub {
    my $request = shift;
    my $cookie  = 'session_id='.$session->id;

    # Active owner succeeds on GET /sso
    my $ok_res = $request->(GET 'http://localhost/sso?api_key_id='.$api_key->id.'&postback_uri=https://app.example.com/cb', Cookie => $cookie);
    is $ok_res->code, 302, 'GET /sso succeeds for active API key owner';

    # Create a consented SSO token while owner is active, then deactivate owner
    my $sso = Wing::SSO->new(
        api_key_id            => $api_key->id,
        user_id               => $visitor->id,
        ip_address            => '127.0.0.1',
        postback_uri          => 'https://app.example.com/cb',
        requested_permissions => ['view_my_account'],
        consented             => 1,
        browser               => 'test-browser',
        db                    => Wing->db,
    )->store;

    $owner->deactivate;

    # GET /sso rejects deactivated API key owner
    my $sso_res = $request->(GET 'http://localhost/sso?api_key_id='.$api_key->id.'&postback_uri=https://app.example.com/cb', Cookie => $cookie);
    is $sso_res->code, 442, 'GET /sso rejects deactivated API key owner';

    # GET /sso/authorize rejects deactivated API key owner
    my $auth_get = $request->(GET 'http://localhost/sso/authorize?sso_id='.$sso->id, Cookie => $cookie);
    is $auth_get->code, 442, 'GET /sso/authorize rejects deactivated API key owner';

    # POST /sso/authorize rejects deactivated API key owner
    my $auth_post = $request->(POST 'http://localhost/sso/authorize', Cookie => $cookie, Content => [sso_id => $sso->id]);
    is $auth_post->code, 442, 'POST /sso/authorize rejects deactivated API key owner';

    # POST /login with sso_id rejects deactivated API key owner
    my $login_sso = $request->(POST 'http://localhost/login',
        Cookie  => 'sso_browser=test-browser',
        Content => [login => $visitor->username, password => 'sso-owner-pass', sso_id => $sso->id]);
    is $login_sso->code, 442, 'POST /login with sso_id rejects deactivated API key owner';

    # Apps may give their User class a fraudster method; SSO must refuse an owner it flags
    my $fraud_owner = make_user('sso-owner-fraud');
    my $fraud_key = $fraud_owner->apikeys->create({
        name => 'fraud-app',
        uri  => 'https://fraud.example.com/landing',
    });
    my $fraud_sso = Wing::SSO->new(
        api_key_id            => $fraud_key->id,
        user_id               => $visitor->id,
        ip_address            => '127.0.0.1',
        postback_uri          => 'https://fraud.example.com/cb',
        requested_permissions => ['view_my_account'],
        consented             => 1,
        db                    => Wing->db,
    )->store;

    {
        no warnings 'once';
        local *TestWing::DB::Result::User::fraudster = sub {
            my $u = shift;
            return $u->id eq $fraud_owner->id ? 1 : 0;
        };

        my $f_sso = $request->(GET 'http://localhost/sso?api_key_id='.$fraud_key->id.'&postback_uri=https://fraud.example.com/cb', Cookie => $cookie);
        is $f_sso->code, 442, 'GET /sso rejects fraudster API key owner';

        my $f_get = $request->(GET 'http://localhost/sso/authorize?sso_id='.$fraud_sso->id, Cookie => $cookie);
        is $f_get->code, 442, 'GET /sso/authorize rejects fraudster API key owner';

        my $f_post = $request->(POST 'http://localhost/sso/authorize', Cookie => $cookie, Content => [sso_id => $fraud_sso->id]);
        is $f_post->code, 442, 'POST /sso/authorize rejects fraudster API key owner';
    }
};

done_testing();
