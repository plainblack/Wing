use strict;
use warnings;
use Test::More import => ['!pass'];
use Dancer ':syntax';
use Wing;
use Wing::Web;
use Wing::Web::Account;
use Plack::Test;
use Dancer::Handler;
use HTTP::Request::Common;

set show_errors => 0;
set logger => 'null';
set public => $ENV{WING_HOME}.'/public';
set views => $ENV{WING_HOME}.'/var/init/views';
set engines => {template_toolkit => {start_tag => '[%', end_tag => '%]'}};
set template => 'template_toolkit';

local Wing->config->config->{facebook} = {app_id => 'accounts-app', secret => 'accounts-secret', postback => 'http://localhost/account/facebook/postback'};
# Facebook is the external boundary; sessions, routing and account changes remain real.
no warnings 'redefine';
my $facebook_user;
local *Facebook::OpenGraph::get_user_token_by_code = sub { return {access_token => 'accounts-token'} };
local *Facebook::OpenGraph::fetch = sub { return $facebook_user };

my $users = Wing->db->resultset('User');
my $linker = $users->create({username => 'fb-linker', email => 'fb-linker@example.invalid'});
my $holder = $users->create({username => 'fb-holder', email => 'fb-holder@example.invalid', facebook_uid => '1001'});
my $deactivated = $users->create({username => 'fb-gone', email => 'fb-gone@example.invalid', facebook_uid => '2002', permanently_deactivated => 1});
my $local = $users->create({username => 'fb-local', email => 'fb-local@example.invalid', admin => 1});
$users->create({username => 'fb-twin-'.$_, email => 'fb-twin-'.$_.'@example.invalid', facebook_uid => '4004'}) for 1, 2;
$users->create({username => 'fb-old', email => 'fb-old@example.invalid', facebook_uid => '6006', permanently_deactivated => 1});
my $squatter = $users->create({username => 'fb-new@example.invalid', email => 'fb-squatter@example.invalid'});

sub fresh { $users->find(shift->id) }

sub session_user_id {
    my ($response) = @_;
    my ($id) = ($response->header('Set-Cookie') // '') =~ m/session_id=([^;]+)/;
    return $id && Wing::Session->new(id => $id, db => Wing->db)->user_id;
}

test_psgi(Dancer::Handler->get_handler->psgi_app, sub {
    my $request = shift;
    my $callback = sub {
        my ($fbuser, $cookie) = @_;
        $facebook_user = $fbuser;
        my ($state) = ($request->(GET 'http://localhost/account/facebook')->header('Location') // '') =~ m/[?&]state=([^&]+)/;
        return $request->(GET "http://localhost/account/facebook/postback?code=accounts-code&state=$state",
            Cookie => join '; ', grep defined, $cookie, "facebook_state=$state");
    };
    my $as_linker = 'session_id='.$linker->start_session({sso => 0})->id;

    my $taken = $callback->({id => '1001', email => 'fb-holder@example.invalid'}, $as_linker);
    is $taken->code, 443, 'linking a Facebook account another user holds is refused';
    is session_user_id($taken), undef, 'refused linking logs in to no account';
    is fresh($linker)->facebook_uid, undef, 'refused linking leaves the session user unlinked';

    my $linked = $callback->({id => '3003', email => 'fb-other@example.invalid'}, $as_linker);
    is $linked->code, 302, 'a user can link a Facebook account nobody holds';
    is session_user_id($linked), $linker->id, 'linking keeps the session user logged in';
    is fresh($linker)->facebook_uid, '3003', 'linking stores the Facebook id on the session user';
    is fresh($linker)->email, 'fb-linker@example.invalid', 'linking keeps the user\'s own email';
    is session_user_id($callback->({id => '3003'}, $as_linker)), $linker->id, 'a user can link the same Facebook account again';

    my $gone = $callback->({id => '2002', email => 'fb-gone-new@example.invalid'});
    is $gone->code, 442, 'Facebook login to a permanently deactivated account is refused';
    is fresh($deactivated)->email, 'fb-gone@example.invalid', 'a refused deactivated account keeps its email';

    my $same_email = $callback->({id => '5005', email => 'fb-local@example.invalid'});
    is $same_email->code, 443, 'Facebook login does not take over a local account with the same email';
    like $same_email->content, qr{set one at /account/reset-password if you have none, then connect Facebook at /account/facebook}, 'the refusal says how to log in and link Facebook';
    is session_user_id($same_email), undef, 'the refusal logs in to no account';
    is fresh($local)->facebook_uid, undef, 'the local account stays unlinked';

    my $twins = $callback->({id => '4004', email => 'fb-twin-1@example.invalid'});
    is $twins->code, 443, 'Facebook login is refused when several accounts hold the Facebook id';
    is session_user_id($twins), undef, 'an ambiguous Facebook login logs in to no account';

    my $as_new_owner = 'session_id='.$squatter->start_session({sso => 0})->id;
    is session_user_id($callback->({id => '6006'}, $as_new_owner)), $squatter->id,
        'a user can link a Facebook id only a permanently deactivated account holds';
    is session_user_id($callback->({id => '6006'})), $squatter->id, 'Facebook login skips the deactivated holder';

    is session_user_id($callback->({id => '1001', email => 'fb-local@example.invalid'})), $holder->id,
        'Facebook login works when the Facebook email belongs to another account';
    is fresh($holder)->email, 'fb-holder@example.invalid', 'Facebook login keeps the user\'s own email';

    for my $email ('fb-short@example.invalid', 'fb-new@example.invalid', 'a-facebook-email-longer-than-thirty@example.invalid') {
        my $signup = $callback->({id => '70070070070070070', email => $email});
        my $created = $users->search({facebook_uid => '70070070070070070'})->single;
        ok $created, "a new Facebook user whose email $email cannot be a username gets a linked account";
        is session_user_id($signup), $created && $created->id, "a new Facebook user whose email $email cannot be a username is logged in";
        is session_user_id($callback->({id => '70070070070070070', email => $email})), $created && $created->id, "the Facebook account made for $email logs in again";
        unlike $created && $created->username, qr/70070070070070070/, "the username made for $email does not reveal the Facebook id";
        unlike $created && $created->username, qr/\@/, "the username made for $email does not reveal the email";
        $created->delete if $created;
    }

    for my $email ({}, ['fb-local@example.invalid'], '', ' ', 'not an address', ('a' x 250).'@example.invalid') {
        is $callback->({id => '8008', email => $email})->code, 200, 'a Facebook answer without a usable email gets the finish-signup form';
        is $users->search({facebook_uid => '8008'})->count, 0, 'no account is made from a Facebook answer without a usable email';
    }

    for my $answer (['1001'], 'not a hash') {
        is $callback->($answer)->code, 401, 'a Facebook answer that is not an object is refused';
    }

    for my $id (undef, '', 'not-a-number', ['1001']) {
        my $bad = $callback->({id => $id, email => 'fb-bad-id@example.invalid'});
        is $bad->code, 401, 'a Facebook answer without a numeric id is refused';
        is session_user_id($bad), undef, 'a Facebook answer without a numeric id logs in to no account';
    }

    my $returning = $callback->({id => '1001', email => 'fb-holder@example.invalid'});
    is session_user_id($returning), $holder->id, 'Facebook login logs in to the account holding the id';
});

done_testing;
