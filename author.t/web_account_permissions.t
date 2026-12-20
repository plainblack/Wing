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

my $user = Wing->db->resultset('User')->create({username => 'account-owner', email => 'account-owner@example.invalid'});
my $key = $user->apikeys->create({name => 'account-client'});
my %session;
for my $name (qw(denied viewer editor admin)) {
    my $owner = $name eq 'admin'
        ? Wing->db->resultset('User')->create({username => 'account-admin', email => 'account-admin@example.invalid', admin => 1})
        : $user;
    my $client = $owner->apikeys->create({name => 'client-'.$name});
    my $permissions = $name eq 'viewer' ? ['view_my_account']
        : $name eq 'editor' ? ['view_my_account', 'edit_my_account'] : [];
    for my $permission (@$permissions) {
        Wing->db->resultset('APIKeyPermission')->create({user_id => $owner->id, api_key_id => $client->id, permission => $permission});
    }
    $session{$name} = $owner->start_session({sso => 1, api_key_id => $client->id});
    $owner->mark_secondary_auth_verified($session{$name});
}
my $sso_session = $session{editor};

test_psgi(Dancer::Handler->get_handler->psgi_app, sub {
    my $request = shift;
    my $authorization = Wing::SSO->new(db => Wing->db, api_key_id => $key->id,
        user_id => $user->id, postback_uri => 'native', requested_permissions => ['edit_my_account'])->store;
    my %needs = (denied => {}, viewer => {view_my_account => 1},
        editor => {view_my_account => 1, edit_my_account => 1}, admin => {});
    for my $name (sort keys %session) {
        for my $transport (qw(cookie parameter)) {
            my $doomed = $user->apikeys->create({name => 'doomed-'.$name.'-'.$transport});
            for my $route (
                ['GET', '/account', 'view_my_account', 200], ['POST', '/account', 'edit_my_account', 302],
                ['GET', '/account/apikeys', 'view_my_account', 200],
                ['GET', '/account/apikeys/'.$key->id, 'view_my_account', 200],
                ['POST', '/account/apikey', 'edit_my_account', 302],
                ['POST', '/account/apikey/'.$key->id, 'edit_my_account', 302],
                ['DELETE', '/account/apikey/'.$doomed->id, 'edit_my_account', 302],
                ['POST', '/account/deactivate', 'edit_my_account', 441],
                ['GET', '/account/verify/secondary/auth', 'edit_my_account', 302],
                ['POST', '/account/verify/secondary/auth', 'edit_my_account', 302],
                ['GET', '/sso/success?sso_id='.$authorization->id, 'view_my_account', 200],
                ['GET', '/account/facebook/postback?code=test-code'],
                ['GET', '/sso?api_key_id='.$key->id.'&postback_uri=native&permission=edit_my_account'],
                ['GET', '/sso/authorize?sso_id='.$authorization->id],
                ['POST', '/sso/authorize?sso_id='.$authorization->id],
            ) {
                my ($method, $path, $permission, $allowed) = @$route;
                my $http = HTTP::Request->new($method, 'http://localhost'.$path);
                if ($transport eq 'cookie') {
                    $http->header(Cookie => 'session_id='.$session{$name}->id);
                } else {
                    $http->uri->query_form($http->uri->query_form, session_id => $session{$name}->id);
                }
                my $response = $request->($http);
                unlike $response->header('Set-Cookie') || '', qr/session_id=/, "$name via $transport: $method $path issues no site session";
                if (defined $permission && $needs{$name}{$permission}) {
                    is $response->code, $allowed, "$name via $transport: $method $path is allowed with $permission";
                } else {
                    is $response->code, 450, "$name via $transport: $method $path is refused";
                }
            }
            $doomed->delete if $user->apikeys->find($doomed->id);
        }
    }
    is_deeply [sort @{$session{$_}->get_permissions}], [sort keys %{$needs{$_}}],
        "$_ SSO client cannot grant itself permissions" for sort keys %session;
    my $stranger = Wing->db->resultset('User')->create({username => 'account-stranger', email => 'account-stranger@example.invalid'});
    is $request->(POST 'http://localhost/sso/authorize', Cookie => 'session_id='.$stranger->start_session({sso => 0})->id,
        Content => [sso_id => $authorization->id])->code, 401, 'another user cannot approve an authorization request';
    is_deeply(Wing::SSO->new(id => $authorization->id, db => Wing->db)->get_permissions, [],
        'refused approval grants nothing');
    for my $path ('/account', '/account/apikeys', '/sso/authorize?sso_id='.$authorization->id) {
        is $request->(GET 'http://localhost'.$path)->code, 401, "$path requires authentication";
    }
    is $request->(GET 'http://localhost/sso?api_key_id='.$key->id.'&postback_uri=native&permission=edit_my_account')->code,
        200, 'anonymous application authorization displays login';
    is $request->(GET 'http://localhost/account/facebook')->code, 404, 'Facebook login is unavailable until its postback is configured';
    is $request->(GET 'http://localhost/account/facebook/postback?code=test-code&state=self', Cookie => 'facebook_state=self')->code,
        404, 'the Facebook callback is unavailable until its postback is configured';
    {
        local Wing->config->config->{facebook} = {app_id => 'test-app', secret => 'test-secret', postback => 'http://localhost/account/facebook/postback'};
        # Facebook is the external boundary; sessions, routing and account changes remain real.
        no warnings 'redefine';
        my $oauth_requests = 0;
        local *Facebook::OpenGraph::get_user_token_by_code = sub { $oauth_requests++; return {access_token => 'test-oauth-token'} };
        local *Facebook::OpenGraph::fetch = sub { return {id => '123456789', name => 'External User'} };
        my $callback = $request->(GET 'http://localhost/account/facebook/postback?code=test-code',
            Cookie => 'session_id='.$sso_session->id);
        is $callback->code, 450, 'Facebook account linking refuses SSO credentials';
        is $request->(GET 'http://localhost/account/facebook', Cookie => 'session_id='.$sso_session->id)->code, 450, 'starting Facebook linking refuses SSO credentials';
        unlike $callback->header('Set-Cookie') || '', qr/session_id=/, 'Facebook callback cannot mint a site session from SSO';
        is $oauth_requests, 0, 'SSO callback is refused before external OAuth requests';
        my $start = $request->(GET 'http://localhost/account/facebook');
        my ($state) = ($start->header('Location') // '') =~ m/[?&]state=([^&]+)/;
        ok $state, 'Facebook login sends an OAuth state';
        like $start->header('Set-Cookie') // '', qr{\Afacebook_state=\Q$state\E; path=/account/facebook/postback; expires=[^;]+; SameSite=Lax; HttpOnly\z},
            'the OAuth state is kept in a short-lived HttpOnly SameSite cookie for the postback only';
        {
            local Wing->config->config->{facebook}{postback} = 'https://localhost/account/facebook/postback';
            is $request->(GET 'http://localhost/account/facebook')->header('Location'), 'https://localhost/account/facebook',
                'Facebook login moves to the HTTPS postback scheme first';
            like $request->(GET 'https://localhost/account/facebook')->header('Set-Cookie') // '', qr/\Afacebook_state=\w+; [^\n]*; Secure;/,
                'the OAuth state cookie is Secure for an HTTPS postback';
        }
        {
            local Wing->config->config->{facebook}{secret};
            is $request->(GET 'http://localhost/account/facebook')->code, 404, 'Facebook login is unavailable without its app secret';
        }
        my $site_session = $user->start_session({sso => 0});
        $user->mark_secondary_auth_verified($site_session);
        my $site = 'session_id='.$site_session->id;
        for my $forged (
            ['missing cookie', '&state='.$state, $site],
            ['missing state', '', "$site; facebook_state=$state"],
            ['mismatched state', '&state=forged', "$site; facebook_state=$state"],
            ['repeated state', "&state=$state&state=$state", "$site; facebook_state=$state"],
        ) {
            my ($name, $query, $cookie) = @$forged;
            is $request->(GET 'http://localhost/account/facebook/postback?code=test-code'.$query, Cookie => $cookie)->code,
                400, "Facebook callback with $name is refused";
        }
        my $cancelled = $request->(GET "http://localhost/account/facebook/postback?error=access_denied&state=$state", Cookie => "$site; facebook_state=$state");
        is $cancelled->code, 401, 'a cancelled Facebook dialog is refused';
        like $cancelled->content, qr/Facebook login was cancelled/, 'a cancelled Facebook dialog says to start again';
        like $cancelled->header('Set-Cookie') // '', qr/facebook_state=;/, 'a cancelled Facebook dialog expires the OAuth state';
        is $oauth_requests, 0, 'forged and cancelled callbacks are refused before external OAuth requests';
        for my $failure (
            ['a failed code exchange', sub { die "Facebook is down\n" }, sub { {id => '123456789'} }],
            ['a Facebook account without an id', sub { {access_token => 'test-oauth-token'} }, sub { {} }],
        ) {
            my ($name, $exchange, $fetch) = @$failure;
            local *Facebook::OpenGraph::get_user_token_by_code = $exchange;
            local *Facebook::OpenGraph::fetch = $fetch;
            my $failed = $request->(GET "http://localhost/account/facebook/postback?code=test-code&state=$state", Cookie => "$site; facebook_state=$state");
            like $failed->header('Set-Cookie') // '', qr/facebook_state=;/, "$name still expires the OAuth state";
        }
        like $request->(GET 'http://localhost/account/facebook', Host => 'localhost:80')->header('Location') // '', qr{\Ahttps://www\.facebook\.com/},
            'a request naming the default port is on the postback host';
        my $other_host = $request->(GET 'http://127.0.0.1/account/facebook?redirect_after=/account');
        is $other_host->header('Location'), 'http://localhost/account/facebook?redirect_after=/account',
            'Facebook login moves to the postback host first, so the browser sends the state cookie back';
        unlike $other_host->header('Set-Cookie') // '', qr/facebook_state=/, 'no OAuth state is kept for another host';
        {
            local Wing->config->config->{facebook}{postback} = 'http://LOCALHOST:80/account/facebook/postback';
            like $request->(GET 'http://localhost/account/facebook')->header('Location') // '', qr{\Ahttps://www\.facebook\.com/},
                'a postback with an explicit default port or capitals is the same host';
        }
        {
            local Wing->config->config->{facebook}{postback} = 'http://localhost/app/account/facebook/postback';
            like $request->(GET 'http://localhost/account/facebook')->header('Set-Cookie') // '', qr{path=/app/account/facebook/postback;},
                'the OAuth state cookie follows the configured postback path';
        }
        my $site_callback = $request->(GET 'http://localhost/account/facebook/postback?code=test-code&state='.$state,
            Cookie => "$site; facebook_state=$state");
        is $site_callback->code, 302, 'site session can link a Facebook account';
        like $site_callback->header('Set-Cookie') || '', qr/session_id=/, 'site Facebook callback retains login';
        like $site_callback->header('Set-Cookie') || '', qr/facebook_state=;/, 'site Facebook callback expires the OAuth state';
    }
    Wing::Session->add_validator(sub { ($_[0]->auth_source // '') ne 'revoked-by-app' });
    for my $reason (qw(expired password app-rejected)) {
        my $invalid_user = Wing->db->resultset('User')->new({username => 'invalid-'.$reason, email => 'invalid-'.$reason.'@example.invalid'});
        $invalid_user->encrypt_and_set_password('initial-password');
        $invalid_user->insert;
        my $invalid = $invalid_user->start_session({sso => 1, api_key_id => $key->id});
        if ($reason ne 'password') {
            my $data = Wing->cache->get($invalid->key);
            if ($reason eq 'expired') {
                $data->{absolute_expires_at} = 1;
            } else {
                $data->{auth_source} = 'revoked-by-app';
            }
            Wing->cache->set($invalid->key, $data);
        }
        if ($reason eq 'password') {
            $invalid_user->encrypt_and_set_password('replacement-password');
            $invalid_user->update;
        }
        is $request->(GET 'http://localhost/account', Cookie => 'session_id='.$invalid->id)->code,
            401, "$reason SSO session is logged out before checking the credential type";
        is $request->(GET 'http://localhost/sso?api_key_id='.$key->id.'&postback_uri=native&permission=edit_my_account',
            Cookie => 'session_id='.$invalid->id)->code, 200, "$reason SSO session can reauthenticate";
    }
    my $site = $user->start_session({sso => 0});
    $user->mark_secondary_auth_verified($site);
    my $cookie = 'session_id='.$site->id;
    is $request->(POST 'http://localhost/account/apikey', Cookie => $cookie, Content => [name => 'site-created-key'])->code,
        302, 'site session can create an API key';
    my $created = $user->apikeys->find({name => 'site-created-key'});
    ok $created, 'site-created API key exists';
    my $key_page = $request->(GET 'http://localhost/account/apikeys/'.$created->id, Cookie => $cookie);
    is $key_page->code, 200, 'site session can view the API key';
    like $key_page->content, qr/site-created-key/, 'real account template includes the created key';
    is $request->(POST 'http://localhost/account/apikey/'.$created->id, Cookie => $cookie, Content => [name => 'site-updated-key'])->code,
        302, 'site session can update an API key';
    is $request->(HTTP::Request->new('DELETE', 'http://localhost/account/apikey/'.$created->id, [Cookie => $cookie]))->code,
        302, 'site session can delete an API key';
    my $update = $request->(POST 'http://localhost/account', Cookie => $cookie, Content => [real_name => 'Site Owner']);
    is $update->code, 302, 'site session can save account settings';
    like $update->header('Set-Cookie') || '', qr/session_id=/, 'site settings retain login refresh';
    my ($refreshed_sid) = ($update->header('Set-Cookie') || '') =~ /session_id=([^;]+)/;
    ok $refreshed_sid, 'POST /account returns refreshed session_id';
    is $request->(GET 'http://localhost/account', Cookie => 'session_id='.$refreshed_sid)->code,
        200, 'refreshed session after POST /account retains secondary auth verification';
    # Setting no_email=1 via POST /account must NOT lock the verified user out of /account (F3)
    my $no_email_update = $request->(POST 'http://localhost/account',
        Cookie  => 'session_id='.$refreshed_sid,
        Content => [no_email => 1],
    );
    is $no_email_update->code, 302, 'POST /account no_email=1 redirects';
    my ($no_email_sid) = ($no_email_update->header('Set-Cookie') || '') =~ /session_id=([^;]+)/;
    ok $no_email_sid, 'POST /account no_email=1 returns refreshed session';
    is $request->(GET 'http://localhost/account', Cookie => 'session_id='.$no_email_sid)->code,
        200, 'verified user setting no_email=1 can still load /account to revert it';
    # Restore no_email=0 before testing email change
    my $restore_email = $request->(POST 'http://localhost/account',
        Cookie  => 'session_id='.$no_email_sid,
        Content => [no_email => 0],
    );
    my ($restored_sid) = ($restore_email->header('Set-Cookie') || '') =~ /session_id=([^;]+)/;
    # Changing email via POST /account must NOT carry secondary auth to the refreshed session
    my $email_update = $request->(POST 'http://localhost/account',
        Cookie  => 'session_id='.$restored_sid,
        Content => [email => 'account-owner-changed@example.invalid'],
    );
    is $email_update->code, 302, 'POST /account email change redirects';
    my ($email_changed_sid) = ($email_update->header('Set-Cookie') || '') =~ /session_id=([^;]+)/;
    ok $email_changed_sid, 'POST /account email change issues refreshed session';
    my $changed_user = Wing->db->resultset('User')->find($user->id);
    ok !$changed_user->has_secondary_auth_token($email_changed_sid),
        'refreshed session after POST /account email change requires re-verification';
    # Re-verify $site cookie before testing legacy POST /account/apikey cap (since email change bumped generation)
    $changed_user->mark_secondary_auth_verified($site);
    # Legacy POST /account/apikey enforces api_keys/max_per_user cap
    {
        local Wing->config->config->{api_keys} = { max_per_user => 1 };
        my $capped = $request->(POST 'http://localhost/account/apikey',
            Cookie  => $cookie,
            Content => [name => 'legacy-capped-key'],
        );
        is $capped->code, 302, 'legacy POST /account/apikey redirects when over cap';
        like $capped->header('Location') || '', qr/error_message=.*maximum/i,
            'legacy POST /account/apikey reports cap error';
        ok !$user->apikeys->find({name => 'legacy-capped-key'}), 'legacy capped key was not created';
    }
    my $begin = $request->(GET 'http://localhost/sso?api_key_id='.$key->id.'&postback_uri=native&permission=edit_my_account', Cookie => $cookie);
    is $begin->code, 302, 'site session can begin authorizing an application';
    my ($sso_id) = $begin->header('Location') =~ /sso_id=([^&]+)/;
    ok $sso_id, 'site session receives an authorization request';
    is $request->(GET 'http://localhost/sso/authorize?sso_id='.$sso_id, Cookie => $cookie)->code,
        200, 'site session can view the consent page';
    is $request->(POST 'http://localhost/sso/authorize', Cookie => $cookie, Content => [sso_id => $sso_id])->code,
        302, 'site session can approve application permissions';
    is_deeply(Wing::SSO->new(id => $sso_id, db => Wing->db)->get_permissions, ['edit_my_account'],
        'approval grants the requested permission');
    is $request->(GET 'http://localhost/sso/success?sso_id='.$sso_id, Cookie => $cookie)->code,
        200, 'site session can see application authorization success';
});

done_testing;
