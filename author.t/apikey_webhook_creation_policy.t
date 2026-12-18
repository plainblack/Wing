use strict;
use warnings;
use Test::More import => ['!pass'];
use Dancer ':syntax';
use Wing;
use Wing::Rest;
use Wing::Rest::APIKey;
use Wing::Rest::User;
use Plack::Test;
use Dancer::Handler;
use HTTP::Request;
use JSON qw(encode_json decode_json);
use Ouch;

set show_errors => 0;
set logger => 'null';

# Lightweight WebHook test class consuming Wing::Role::Result::WebHook (TestWing schema has no webhooks table)
{
    package TestPolicyWebHookRS;
    our %counts;
    sub search {
        my ($self, $where) = @_;
        my $uid = $where->{user_id} // '';
        return bless { count => ($counts{$uid} // 0) }, 'TestPolicyWebHookRSResult';
    }
    package TestPolicyWebHookRSResult;
    sub count { shift->{count} }

    package TestPolicyWebHookSource;
    sub resultset { bless {}, 'TestPolicyWebHookRS' }

    package TestPolicyWebHook;
    use Moose;
    sub wing_finalize_class {}
    sub wing_apply_fields {}
    sub describe { {} }
    sub can_edit { 1 }
    sub insert {}
    sub update {}
    sub delete {}
    sub get_dirty_columns { () }
    sub verify_creation_params {}
    sub verify_posted_params {}
    sub result_source { bless {}, 'TestPolicyWebHookSource' }
    has user => (is => 'rw');
    with 'Wing::Role::Result::WebHook';
}

my $user = Wing->db->resultset('User')->create({
    username => 'cap-user',
    email    => 'cap-user@example.invalid',
    admin    => 0,
});
my $admin = Wing->db->resultset('User')->create({
    username => 'cap-admin',
    email    => 'cap-admin@example.invalid',
    admin    => 1,
});
my $no_email_user = Wing->db->resultset('User')->create({
    username => 'bounced-user',
    email    => 'bounced@example.invalid',
    no_email => 1,
    admin    => 0,
});

my $browser_session = $user->start_session({ sso => 0 });
my $admin_session   = $admin->start_session({ sso => 0 });
$admin->mark_secondary_auth_verified($admin_session);
my $no_email_session = $no_email_user->start_session({ sso => 0 });
$no_email_user->mark_secondary_auth_verified($no_email_session);

my $dev_key = $user->apikeys->create({ name => 'existing-dev-key' });
my $dev_session = $user->start_session({ sso => 0, api_key_id => $dev_key->id });
my $sso_key = $user->apikeys->create({ name => 'existing-sso-key' });
for my $perm (qw(edit_my_account edit_my_webhooks)) {
    Wing->db->resultset('APIKeyPermission')->create({
        user_id    => $user->id,
        api_key_id => $sso_key->id,
        permission => $perm,
    });
}
my $sso_session = $user->start_session({ sso => 1, api_key_id => $sso_key->id });

my $no_email_key = $no_email_user->apikeys->create({ name => 'bounced-dev-key' });
my $no_email_dev_session = $no_email_user->start_session({ sso => 0, api_key_id => $no_email_key->id });

my $admin_sso_key = $admin->apikeys->create({ name => 'admin-sso-key' });
for my $perm (qw(edit_my_account edit_my_webhooks)) {
    Wing->db->resultset('APIKeyPermission')->create({
        user_id    => $admin->id,
        api_key_id => $admin_sso_key->id,
        permission => $perm,
    });
}
my $admin_sso_session = $admin->start_session({ sso => 1, api_key_id => $admin_sso_key->id });
$admin->mark_secondary_auth_verified($admin_sso_session);

my $post_json = sub {
    my ($request, $path, $session_id, $body) = @_;
    return $request->(HTTP::Request->new(
        'POST',
        'http://localhost'.$path,
        ['Content-Type' => 'application/json', Cookie => 'session_id='.$session_id],
        encode_json($body),
    ));
};

test_psgi(Dancer::Handler->get_handler->psgi_app, sub {
    my $request = shift;

    subtest 'POST /api/apikey requires secondary auth, deliverable email, and respects cap' => sub {
        # 1. Unverified browser session -> 450
        my $unverified = $post_json->($request, '/api/apikey', $browser_session->id, { name => 'unverified-key' });
        is $unverified->code, 450, 'unverified browser session rejected on POST /api/apikey';
        is decode_json($unverified->content)->{error}{data}, 'secondary_authentication', 'error data indicates secondary_authentication';

        # 2. Unverified developer API session -> 450
        my $dev_unverified = $post_json->($request, '/api/apikey', $dev_session->id, { name => 'dev-unverified-key' });
        is $dev_unverified->code, 450, 'API session without secondary auth rejected on POST /api/apikey';

        # 3. Verified user with no_email = 1 -> 442
        my $bounced = $post_json->($request, '/api/apikey', $no_email_session->id, { name => 'bounced-new-key' });
        is $bounced->code, 442, 'no_email=1 user rejected on POST /api/apikey with 442';
        like decode_json($bounced->content)->{error}{message}, qr/email/i, 'no_email error mentions email';

        # 4. Verified browser session with deliverable email -> 200
        $user->mark_secondary_auth_verified($browser_session);
        my $created = $post_json->($request, '/api/apikey', $browser_session->id, { name => 'verified-key-1' });
        is $created->code, 200, 'verified browser session can create API key' or diag $created->content;

        # 5. Changing user email via PUT /api/user/:id (row loaded with no current_session)
        #    invalidates BOTH the acting session and any other verified session for that user (F1 + F2).
        my $second_browser = $user->start_session({ sso => 0 });
        $user->mark_secondary_auth_verified($second_browser);
        ok $user->has_secondary_auth_token($browser_session), 'browser A is verified before email change';
        ok $user->has_secondary_auth_token($second_browser), 'browser B is verified before email change';
        my $pending_token = $user->issue_secondary_auth_token;

        my $put_email = $request->(HTTP::Request->new(
            'PUT',
            'http://localhost/api/user/'.$user->id,
            ['Content-Type' => 'application/json', Cookie => 'session_id='.$browser_session->id],
            encode_json({ email => 'changed-via-rest@example.invalid' }),
        ));
        is $put_email->code, 200, 'PUT /api/user/:id updates email' or diag $put_email->content;
        ok !$user->has_secondary_auth_token($browser_session), 'PUT /api/user/:id email change invalidates acting session';
        ok !$user->has_secondary_auth_token($second_browser), 'PUT /api/user/:id email change invalidates other verified sessions too';
        ok !$user->verify_secondary_auth($pending_token, $browser_session), 'a link emailed to the old address no longer confirms';
        my $after_email_change = $post_json->($request, '/api/apikey', $browser_session->id, { name => 'after-email-change' });
        is $after_email_change->code, 450, 'POST /api/apikey requires re-verification after PUT /api/user email change';
        my $after_email_other = $post_json->($request, '/api/apikey', $second_browser->id, { name => 'after-email-change-b' });
        is $after_email_other->code, 450, 'other session also blocked on POST /api/apikey after email change';

        # Re-verifying browser A restores browser A only; browser B remains unverified
        my $changed_user = Wing->db->resultset('User')->find($user->id);
        $changed_user->mark_secondary_auth_verified($browser_session);
        ok $changed_user->has_secondary_auth_token($browser_session), 're-verified browser A is valid';
        ok !$changed_user->has_secondary_auth_token($second_browser), 'browser B remains invalid until separately re-verified';

        # Admin updating user email via update({ email => ... }) without current_session also invalidates all sessions
        my $fresh_user_row = Wing->db->resultset('User')->find($user->id);
        $fresh_user_row->update({ email => 'changed-hash-user@example.invalid' });
        ok !$changed_user->has_secondary_auth_token($browser_session), 'update({ email => ... }) without session invalidates verified sessions';

        # 6. Per-user cap enforced for non-admin (including concurrent insert race guard F5),
        #    exempt for site admin, enforced for admin SSO session.
        $fresh_user_row->mark_secondary_auth_verified($browser_session);
        local Wing->config->config->{api_keys} = { max_per_user => 3 };
        # $user currently has 3 keys: dev_key, sso_key, verified-key-1
        my $over_cap = $post_json->($request, '/api/apikey', $browser_session->id, { name => 'over-cap-key' });
        is $over_cap->code, 442, 'non-admin blocked when at api_keys/max_per_user cap';
        like decode_json($over_cap->content)->{error}{message}, qr/maximum number of API keys.*3/i, 'cap error mentions limit';

        # Simulate concurrent race: two objects pass verify_creation_params when count=3 and cap=4;
        # first insert succeeds (count becomes 4), second insert must fail with 442 inside locked txn.
        {
            local Wing->config->config->{api_keys} = { max_per_user => 4 };
            my $actor = Wing->db->resultset('User')->find($user->id);
            $actor->current_session($browser_session);
            my $k1 = Wing->db->resultset('APIKey')->new({ name => 'race-key-1' });
            my $k2 = Wing->db->resultset('APIKey')->new({ name => 'race-key-2' });
            $k1->verify_creation_params({ name => 'race-key-1' }, $actor);
            $k2->verify_creation_params({ name => 'race-key-2' }, $actor);
            $k1->insert;
            my $race_ok = eval { $k2->insert; 1 };
            my $race_err = $@;
            ok !$race_ok && kiss(442, $race_err), 'concurrent second APIKey insert is blocked by transactional cap re-check';
            $k1->delete;
        }

        # Site admin can create above the cap
        for my $i (1 .. 4) {
            my $admin_ok = $post_json->($request, '/api/apikey', $admin_session->id, { name => "admin-cap-key-$i" });
            is $admin_ok->code, 200, "site admin key #$i allowed above cap" or diag $admin_ok->content;
        }
        # Admin SSO session is NOT treated as site admin and is still capped
        my $admin_sso_over = $post_json->($request, '/api/apikey', $admin_sso_session->id, { name => 'admin-sso-over' });
        is $admin_sso_over->code, 442, 'admin SSO session is subject to non-admin API key cap';
    };
});

subtest 'WebHook verify_creation_params enforces email/secondary-auth rules and per-user cap' => sub {
    my $check = sub {
        my ($actor, $session) = @_;
        $actor->current_session($session);
        my $wh = TestPolicyWebHook->new;
        my $ok = eval { $wh->verify_creation_params({}, $actor); 1 };
        return ($ok ? 1 : 0, $@);
    };

    local %TestPolicyWebHookRS::counts = ();

    # 1. Unverified browser session -> 450
    my $fresh_browser = $user->start_session({ sso => 0 });
    my ($ok, $err) = $check->($user, $fresh_browser);
    ok !$ok && kiss(450, $err), 'unverified browser session rejected for WebHook creation with 450';
    is eval { $err->data }, 'secondary_authentication', 'error data is secondary_authentication';

    # 2. Browser session with default_api_key -> also requires secondary auth
    {
        local Wing->config->config->{default_api_key} = 'site-browser-key';
        my $default_key_session = $user->start_session({ sso => 0, api_key_id => 'site-browser-key' });
        ($ok, $err) = $check->($user, $default_key_session);
        ok !$ok && kiss(450, $err), 'default_api_key browser session without secondary auth rejected with 450';
    }

    # 3. Verified browser session -> allowed
    $user->mark_secondary_auth_verified($fresh_browser);
    ($ok, $err) = $check->($user, $fresh_browser);
    ok $ok, 'verified browser session allowed for WebHook creation' or diag("err: $err");

    # 4. Developer API session (non-browser api_key_id) -> allowed WITHOUT browser secondary auth
    ok !$user->has_secondary_auth_token($dev_session), 'developer session has no secondary auth token';
    ($ok, $err) = $check->($user, $dev_session);
    ok $ok, 'developer API session allowed for WebHook creation without secondary auth' or diag("err: $err");

    # 5. SSO session -> allowed WITHOUT browser secondary auth
    ok !$user->has_secondary_auth_token($sso_session), 'SSO session has no secondary auth token';
    ($ok, $err) = $check->($user, $sso_session);
    ok $ok, 'SSO session allowed for WebHook creation without secondary auth' or diag("err: $err");

    # 6. no_email = 1 rejected for BOTH browser and developer API sessions
    ($ok, $err) = $check->($no_email_user, $no_email_session);
    ok !$ok && kiss(442, $err), 'no_email=1 verified browser session rejected with 442';
    ($ok, $err) = $check->($no_email_user, $no_email_dev_session);
    ok !$ok && kiss(442, $err), 'no_email=1 developer API session rejected with 442';

    # 7. Per-user cap enforced for non-admin, exempt for site admin, enforced for admin SSO session
    local Wing->config->config->{webhooks} = { max_per_user => 3 };
    $TestPolicyWebHookRS::counts{$user->id} = 2;
    ($ok, $err) = $check->($user, $dev_session);
    ok $ok, 'user below webhook cap is allowed';

    $TestPolicyWebHookRS::counts{$user->id} = 3;
    ($ok, $err) = $check->($user, $dev_session);
    ok !$ok && kiss(442, $err), 'non-admin at webhooks/max_per_user cap rejected with 442';
    like bleep($err), qr/maximum number of webhooks.*3/i, 'cap error mentions limit';

    $TestPolicyWebHookRS::counts{$admin->id} = 100;
    ($ok, $err) = $check->($admin, $admin_session);
    ok $ok, 'site admin exempt from webhook cap' or diag("err: $err");

    ($ok, $err) = $check->($admin, $admin_sso_session);
    ok !$ok && kiss(442, $err), 'admin SSO session is subject to non-admin webhook cap';
};

done_testing();
