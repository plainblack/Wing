use strict;
use warnings;
use Test::More import => ['!pass'];
use Dancer ':syntax';
use Wing;
use Wing::SSO;
use Wing::Rest;
use Wing::Rest::Session;
use Plack::Test;
use Dancer::Handler;
use HTTP::Request::Common qw(POST);

set show_errors => 0;

sub make_user {
    my ($name) = @_;
    my $user = Wing->db->resultset('User')->new({
        username => $name,
        email    => $name.'@example.invalid',
    });
    $user->encrypt_and_set_password('sso-rest-owner-pass');
    return $user->insert;
}

my $owner   = make_user('sso-rest-owner');
my $visitor = make_user('sso-rest-visitor');
my $api_key = $owner->apikeys->create({
    name => 'rest-owner-app',
    uri  => 'https://app.example.com/landing',
});

my $sso = Wing::SSO->new(
    api_key_id            => $api_key->id,
    user_id               => $visitor->id,
    ip_address            => '127.0.0.1',
    postback_uri          => 'https://app.example.com/cb',
    requested_permissions => ['view_my_account'],
    consented             => 1,
    db                    => Wing->db,
)->store;

$owner->deactivate;

my $fraud_owner = make_user('sso-rest-fraud');
my $fraud_key = $fraud_owner->apikeys->create({
    name => 'rest-fraud-app',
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

my $app = Dancer::Handler->get_handler->psgi_app;

test_psgi $app, sub {
    my $request = shift;

    my $deact_res = $request->(POST 'http://localhost/api/session/sso/'.$sso->id,
        Content => [private_key => $api_key->private_key]);
    is $deact_res->code, 442, 'POST /api/session/sso/:id rejects deactivated API key owner';

    {
        no warnings 'once';
        local *TestWing::DB::Result::User::fraudster = sub {
            my $u = shift;
            return $u->id eq $fraud_owner->id ? 1 : 0;
        };
        my $fraud_res = $request->(POST 'http://localhost/api/session/sso/'.$fraud_sso->id,
            Content => [private_key => $fraud_key->private_key]);
        is $fraud_res->code, 442, 'POST /api/session/sso/:id rejects fraudster API key owner';
    }
};

done_testing();
