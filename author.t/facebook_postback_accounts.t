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
local Wing->config->config->{mkits} = "$ENV{WING_HOME}/var/init/var/mkits/";
local Wing->config->config->{smtp} = {host => 'smtp.example.invalid'};
# Facebook and the mail server are the external boundaries; sessions, routing and account changes remain real.
no warnings qw(redefine once);
local *Email::Sender::Simple::send = sub { 1 };
my $facebook_user;
my $facebook_requests = 0;
local *Facebook::OpenGraph::get_user_token_by_code = sub { $facebook_requests++; return {access_token => 'accounts-token'} };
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
    my $verified_session = sub {
        my ($user) = @_;
        my $session = $user->start_session({sso => 0});
        $user->mark_secondary_auth_verified($session);
        return 'session_id='.$session->id;
    };

    my $unverified = 'session_id='.$linker->start_session({sso => 0})->id;
    like $request->(GET 'http://localhost/account/facebook', Cookie => $unverified)->header('Location'),
        qr{/account/verify/secondary/auth\?.*redirect=%2Faccount%2Ffacebook}, 'starting to link Facebook from an unconfirmed session asks for the emailed check first';
    $facebook_requests = 0;
    my $skipped = $callback->({id => '3003', email => 'fb-other@example.invalid'}, $unverified);
    is $facebook_requests, 0, 'a Facebook callback for an unconfirmed session asks Facebook nothing';
    like $skipped->header('Location'), qr{/account/verify/secondary/auth\?.*redirect=%2Faccount%2Ffacebook},
        'a Facebook callback for an unconfirmed session asks for the emailed check and returns to the start of linking';
    is fresh($linker)->facebook_uid, undef, 'an unconfirmed session cannot link a Facebook account';

    my $as_linker = $verified_session->($linker);

    my $taken = $callback->({id => '1001', email => 'fb-holder@example.invalid'}, $as_linker);
    is $taken->code, 443, 'linking a Facebook account another user holds is refused';
    is session_user_id($taken), undef, 'refused linking logs in to no account';
    is fresh($linker)->facebook_uid, undef, 'refused linking leaves the session user unlinked';

    my $linked = $callback->({id => '3003', email => 'fb-other@example.invalid'}, $as_linker);
    is $linked->code, 302, 'a user can link a Facebook account nobody holds';
    is session_user_id($linked), $linker->id, 'linking keeps the session user logged in';
    my ($linked_session) = ($linked->header('Set-Cookie') // '') =~ m/(session_id=[^;]+)/;
    is $request->(GET 'http://localhost/account', Cookie => $linked_session)->code, 200, 'the session made by linking needs no second emailed check';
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

    my $as_new_owner = $verified_session->($squatter);
    is session_user_id($callback->({id => '6006'}, $as_new_owner)), $squatter->id,
        'a user can link a Facebook id only a permanently deactivated account holds';
    is session_user_id($callback->({id => '6006'})), $squatter->id, 'Facebook login skips the deactivated holder';

    is session_user_id($callback->({id => '1001', email => 'fb-local@example.invalid'})), $holder->id,
        'Facebook login works when the Facebook email belongs to another account';
    is fresh($holder)->email, 'fb-holder@example.invalid', 'Facebook login keeps the user\'s own email';

    my $taken_username = $callback->({id => '70070070070070071', email => 'fb-new@example.invalid'});
    is $taken_username->code, 443, 'a new Facebook user whose email is another account username is refused';
    like $taken_username->content, qr/The email fb-new\@example\.invalid is not available/, 'the refusal says the email is not available';
    is $users->search({facebook_uid => '70070070070070071'})->count, 0, 'no account is made for an email that is another account username';

    for my $email ('fb-short@example.invalid', 'a-facebook-email-longer-than-thirty@example.invalid') {
        my $signup = $callback->({id => '70070070070070070', email => $email});
        my $created = $users->search({facebook_uid => '70070070070070070'})->single;
        ok $created, "a new Facebook user whose email $email cannot be a username gets a linked account";
        is session_user_id($signup), $created && $created->id, "a new Facebook user whose email $email cannot be a username is logged in";
        is session_user_id($callback->({id => '70070070070070070', email => $email})), $created && $created->id, "the Facebook account made for $email logs in again";
        unlike $created && $created->username, qr/70070070070070070/, "the username made for $email does not reveal the Facebook id";
        unlike $created && $created->username, qr/\@/, "the username made for $email does not reveal the email";
        $created->delete if $created;
    }

    for my $email ({}, ['fb-local@example.invalid'], '', ' ', 'not an address', ' fb-padded@example.invalid', ('a' x 250).'@example.invalid') {
        is $callback->({id => '8008', email => $email})->code, 200, 'a Facebook answer without a usable email gets the finish-signup form';
        is $users->search({facebook_uid => '8008'})->count, 0, 'no account is made from a Facebook answer without a usable email';
    }

    my $signup_cookie = sub { my ($cookie) = ($_[0]->header('Set-Cookie') // '') =~ m/(facebook_signup=[^;]+)/; $cookie };
    my $signup_field = sub { my ($field) = $_[0]->content =~ m/name="facebook_signup" value="([^"]+)"/; $field };
    my $create = sub {
        my ($cookie, %fields) = @_;
        return $request->(POST 'http://localhost/account/create', Cookie => $cookie // '',
            Content => [%{{username => 'fb-finished', email => 'fb-finished@example.invalid', password1 => 'secret-pass', password2 => 'secret-pass', facebook_uid => '9999', %fields}}]);
    };
    my $form = $callback->({id => '9009', name => 'No Email'});
    my $signup = $signup_cookie->($form);
    ok $signup && $signup_field->($form), 'the finish-signup form remembers the Facebook account in a cookie and the form';
    like $form->header('Set-Cookie') // '', qr{facebook_signup=\w+; path=/account/create; expires=[^;]+; SameSite=Lax; HttpOnly}, 'the signup cookie is HttpOnly, SameSite and sent only to /account/create';
    my $form_error = $create->($signup, password2 => 'other-pass', facebook_signup => $signup_field->($form));
    like $form_error->content, qr/do not match/, 'a finish-signup form error is shown';
    like $form_error->content, qr/Facebook registration nearly complete/, 'a finish-signup form error keeps saying the account will use Facebook';
    is $users->search({username => 'fb-finished'})->count, 0, 'a finish-signup form error makes no account';
    my $taken_name = $create->($signup, username => 'fb-linker', facebook_signup => $signup_field->($form_error));
    like $taken_name->content, qr/already been used/, 'finishing signup with a taken username says so';
    like $taken_name->content, qr/Facebook registration nearly complete/, 'a taken username keeps the finish-signup form';
    my $bad_email = $create->($signup_cookie->($taken_name), email => 'fb-finished@', facebook_signup => $signup_field->($taken_name));
    like $bad_email->content, qr/not a valid email address/, 'finishing signup with an invalid email says so';
    like $bad_email->content, qr/Facebook registration nearly complete/, 'an invalid email keeps the finish-signup form';
    my $unavailable = do {
        no warnings 'redefine';
        local *Wing::Cache::take_authentication_slot = sub { die "memcached is down\n" };
        $create->($signup_cookie->($bad_email), facebook_signup => $signup_field->($bad_email));
    };
    is $unavailable->code, 503, 'finishing signup while the cache is down says to try again';
    my $finished = $create->($signup_cookie->($bad_email), facebook_signup => $signup_field->($bad_email));
    my $made = $users->search({username => 'fb-finished'})->single;
    is $made && $made->facebook_uid, '9009', 'finishing signup after form errors links the account to the Facebook id, not a posted one';
    like $finished->header('Set-Cookie') // '', qr/facebook_signup=;[^,]*expires=/i, 'finishing signup expires the Facebook signup cookie';
    is session_user_id($callback->({id => '9009'})), $made && $made->id, 'the account made by finishing signup logs in with Facebook';
    my $again = $create->($signup_cookie->($bad_email), username => 'fb-finished-again', email => 'fb-finished-again@example.invalid', facebook_signup => $signup_field->($bad_email));
    is $again->code, 400, 'a used Facebook signup is refused';
    like $again->content, qr/Start the Facebook login again/, 'the refusal says to start Facebook login again';
    is $users->search({username => 'fb-finished-again'})->count, 0, 'a used Facebook signup makes no account';

    my $abandoned = $callback->({id => '9229'});
    $create->($signup_cookie->($abandoned), username => 'fb-plain', email => 'fb-plain@example.invalid');
    my $plain = $users->search({username => 'fb-plain'})->single;
    ok $plain, 'a normal signup in a browser with an abandoned Facebook signup makes an account';
    is $plain && $plain->facebook_uid, undef, 'a normal signup is not linked to an abandoned Facebook signup';
    $create->('facebook_signup=other', username => 'fb-forged', email => 'fb-forged@example.invalid', facebook_signup => $signup_field->($abandoned));
    is $users->search({username => 'fb-forged'})->count, 0, 'a Facebook signup posted without its own cookie is refused';
    $create->($signup_cookie->($abandoned), username => 'fb-resumed', email => 'fb-resumed@example.invalid', facebook_signup => $signup_field->($abandoned));
    is $users->search({username => 'fb-resumed', facebook_uid => '9229'})->count, 1, 'a Facebook signup posted without its own cookie leaves the real one usable';
    {
        local Wing->config->config->{facebook};
        $create->($signup_cookie->($abandoned), username => 'fb-no-facebook', email => 'fb-no-facebook@example.invalid');
        is $users->search({username => 'fb-no-facebook'})->count, 1, 'a normal signup works with a leftover Facebook signup cookie after Facebook is turned off';
    }

    # Another request working on the same Facebook id holds its lock.
    my $busy = sub { Wing->cache->take_authentication_slot('facebook-uid:'.shift, 1, 60) };
    $busy->('9339');
    is $callback->({id => '9339'}, $verified_session->($local))->code, 409, 'linking is refused while another request works on the same Facebook id';
    is fresh($local)->facebook_uid, undef, 'linking refused for a busy Facebook id leaves the account unlinked';
    $busy->('9449');
    is $callback->({id => '9449', email => 'fb-busy@example.invalid'})->code, 409, 'Facebook signup is refused while another request works on the same Facebook id';
    is $users->search({facebook_uid => '9449'})->count, 0, 'a refused busy Facebook signup makes no account';
    my $busy_form = $callback->({id => '9559'});
    $busy->('9559');
    is $create->($signup_cookie->($busy_form), username => 'fb-busy', email => 'fb-busy-2@example.invalid', facebook_signup => $signup_field->($busy_form))->code, 409,
        'finishing signup is refused while another request works on the same Facebook id';
    is $users->search({username => 'fb-busy'})->count, 0, 'a refused busy finish-signup makes no account';
    Wing->cache->release_authentication_slot('facebook-uid:9559');
    $create->($signup_cookie->($busy_form), username => 'fb-busy', email => 'fb-busy-2@example.invalid', facebook_signup => $signup_field->($busy_form));
    is $users->search({username => 'fb-busy', facebook_uid => '9559'})->count, 1, 'finishing signup works once the other request is done';
    is $create->(undef, username => 'fb-busy', email => 'fb-busy-3@example.invalid')->code, 443, 'a normal signup with a taken username is refused with 443';

    my $late = $callback->({id => '9119'});
    $users->create({username => 'fb-late', email => 'fb-late@example.invalid', facebook_uid => '9119'});
    my $linked_meanwhile = $create->($signup_cookie->($late), username => 'fb-second', email => 'fb-second@example.invalid', facebook_signup => $signup_field->($late));
    is $users->search({username => 'fb-second'})->count, 0, 'finishing signup is refused when another account linked the Facebook id meanwhile';
    is $signup_field->($linked_meanwhile), undef, 'the refusal page does not carry the dropped Facebook signup';
    $create->($signup_cookie->($late), username => 'fb-second', email => 'fb-second@example.invalid');
    is $users->search({username => 'fb-second', facebook_uid => undef})->count, 1, 'after that refusal a normal signup from its page works';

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
