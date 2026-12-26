package Wing::Web::Account;

use Dancer ':syntax';
use Wing::Perl;
use Ouch;
use Scalar::Util qw(blessed);
use Wing;
use Wing::Web;
use Wing::SSO;
use Wing::Client;
use Facebook::OpenGraph;
use Crypt::PRNG ();
use Wing::Util ();
use URI;
use Wing::Captcha;
use Wing::Password;
use Wingman;

require Wing::Dancer;

sub add_captcha_to_vars {
    my $vars = shift || {};
    if (Wing->config->get('captcha/on_create_account')) {
        $vars->{captcha} = Wing::Captcha::get();
    }
    return $vars;
}

# Approving application grants or linking a login provider needs a native site session.
sub refuse_sso {
    my $session = shift;
    ouch 450, 'Log in with a site session to authorize applications or link a login provider.'
        if defined $session && $session->sso;
    return $session;
}

sub display_login {
    my $vars = shift || {};
    $vars->{error_form} //= 'login' if defined $vars->{error_message};
    return template 'account/login', add_captcha_to_vars($vars);
}

get '/login' => sub {
    return display_login()
};

get '/account/verify/secondary/auth' => sub {
    my $user = get_user_by_session_id(permissions => ['edit_my_account']);
    if ($user->has_secondary_auth_token || $user->verify_secondary_auth(param('token'))) {
        return redirect Wing::Dancer::local_redirect_uri(param('redirect'), '/');
    }
    return secondary_auth_page($user,
        link_failed => defined param('token') ? 1 : 0,
        sent        => !defined param('token') && param('sent') ? 1 : 0,
        redirect    => Wing::Dancer::local_redirect_path(param('redirect'), '/account'),
    );
};

post '/account/verify/secondary/auth' => sub {
    my $user = get_user_by_session_id(permissions => ['edit_my_account']);
    # A page whose query string is not a safe return path still returns to the page itself.
    my ($page) = (param('redirect') // '') =~ /\A([^?]*)/;
    my $redirect = Wing::Dancer::local_redirect_path(param('redirect'), Wing::Dancer::local_redirect_path($page, '/account'));
    return redirect Wing::Dancer::local_redirect_uri($redirect) if $user->has_secondary_auth_token;
    return secondary_auth_challenge($user, $redirect);
};

post '/account/deactivate' => sub {
    my $user = get_user_by_session_id(permissions => ['edit_my_account']);
    unless ($user->has_secondary_auth_token) {
        return secondary_auth_challenge($user, '/account');
    }
    if ($user->is_password_valid(param('password'))) {
        my $session = get_session();
        if (defined $session) {
            $user->deactivate;
            $session->end;
        }
        return redirect '/';
    }
    ouch 441, 'Password invalid.';
};

post '/login' => sub {
    refuse_foreign_sso();
    my $username = string_param('login');
    my $password = string_param('password');
    return display_login({ error_field => 'login', error_message => 'You must specify a username or email address.' }) unless defined $username && length $username;
    return display_login({ error_field => 'password', error_message => 'You must specify a password.' }) unless defined $password && length $password;
    my $user = Wing::Password::find_user_by_login(site_db()->resultset('User'), $username);
    my @syncable_fields = qw/username email real_name use_as_display_name/;
    if (vars->{is_tenant} && Wing->config->get('tenants/sso_key')) {
        ##Tenant SSO logins and sync
        my $wing = Wing::Client->new( uri => Wing->config->get('tenants/sso_hostname') );
        if (! defined $user) {
            ##Do login check against remote.
            my $lookup = eval { $wing->post('session/tenantsso', { username => $username , password => $password, api_key => Wing->config->get('tenants/sso_key'), }); };
            if (hug) {
                Wing->log->warn('Error with tenant sso: '.$@);
                return display_login({ error_message => $@});
            }
            else {
                $user = site_db()->resultset('User')->new({});
                $user->sync_with_remote_data($lookup, @syncable_fields);
                $user->master_user_id($lookup->{id});
                $user->insert;
                return login($user);
            }
        }
        else {
            if ($user->can('master_user_id') && $user->master_user_id) {
                ##Do login check against remote and sync
                my $lookup = eval { $wing->post('session/tenantsso', { user_id => $user->master_user_id, password => $password, api_key => Wing->config->get('tenants/sso_key'), }); };
                if (hug) {
                    Wing->log->warn('Error with tenant sso: '.$@);
                    return display_login({ error_message => $@ });
                }
                else {
                    $user->sync_with_remote_data($lookup, @syncable_fields);
                    $user->update;
                    return login($user);
                }
            }
            else {
                ##Standard login check
                return standard_login_check($user, $password);
            }
        }
    }
    else {
        ##Local logins only!
        return standard_login_check($user, $password);
    }
};

sub standard_login_check {
    my ($user, $password) = @_;
    return login($user) if Wing::Password::verify_login($user, $password);
    return display_login({ error_message => 'Invalid login or password.' });
}

any '/logout' => sub {
    my $session = get_session();
    if (defined $session) {
        $session->end;
    }
    #session->destroy; #enable if we start using dancer sessions
    return redirect Wing::Dancer::local_redirect_uri(params->{redirect_after}, '/login');
};

get '/account/apikeys' => sub {
    my $user = get_user_by_session_id(permissions => ['view_my_account']);
    unless ($user->has_secondary_auth_token) {
        return secondary_auth_challenge($user, request->path);
    }
    my $account = describe($user, current_user => $user, include_relationships => 1);
    template 'account/apikeys', {
        current_user => $user,
        apikeys_uri => $account->{_relationships}{apikeys},
    };
};

get '/account/apikeys/:id' => sub {
    my $user = get_user_by_session_id(permissions => ['view_my_account']);
    unless ($user->has_secondary_auth_token) {
        return secondary_auth_challenge($user, request->path);
    }
    my $api_key = fetch_object('APIKey');
    $api_key->can_view($user);
    template 'account/apikey', {
        current_user => $user,
        apikey => describe($api_key, current_user => $user, include_relationships => 1),
    };
};

### Kept for Backward Compatibility
post '/account/apikey' => sub {
    my $user = get_user_by_session_id(permissions => ['edit_my_account']);
    unless ($user->has_secondary_auth_token) {
        return secondary_auth_challenge($user, '/account/apikeys');
    }
    my $object = site_db()->resultset('APIKey')->new({});
    $object->user($user);
    my %params = params;
    eval {
        $object->verify_creation_params(\%params, $user);
        $object->verify_posted_params(\%params, $user);
    };
    if (hug) {
        return redirect '/account/apikeys?error_message='.bleep;
    }
    else {
        $object->private_key(Crypt::PRNG::random_string(36));
        $object->insert;
        return redirect '/account/apikeys?success_message=Created successfully.';
    }
};

### Kept for Backward Compatibility
del '/account/apikey/:id' => sub {
    my $user = get_user_by_session_id(permissions => ['edit_my_account']);
    unless ($user->has_secondary_auth_token) {
        return secondary_auth_challenge($user, '/account/apikeys');
    }
    my $api_key = fetch_object('APIKey');
    $api_key->can_edit($user);
    $api_key->delete;
    redirect '/account/apikeys';
};

### Kept for Backward Compatibility
post '/account/apikey/:id' => sub {
    my $user = get_user_by_session_id(permissions => ['edit_my_account']);
    unless ($user->has_secondary_auth_token) {
        return secondary_auth_challenge($user, '/account/apikeys');
    }
    my $object = fetch_object('APIKey');
    $object->can_edit($user);
    my %params = params;
    eval {
        $object->verify_posted_params(\%params, $user);
    };
    if (hug) {
        return redirect '/account/apikey/'.$object->id.'?error_message='.bleep;
    }
    else {
        $object->update;
        return redirect '/account/apikeys?success_message=Updated successfully';
    }
};

get '/account' => sub {
    my $user = get_user_by_session_id(permissions => ['view_my_account']);
    unless ($user->has_secondary_auth_token) {
        return secondary_auth_challenge($user, request->path);
    }
    template 'account/index', {
        current_user => $user,
        account => describe($user, current_user => $user, include_options => 1, include_relationships => 1),
    };
};

post '/account' => sub {
    my $user = get_user_by_session_id(permissions => ['edit_my_account']);
    unless ($user->has_secondary_auth_token) {
        return secondary_auth_challenge($user, '/account');
    }
    my %params = params;
    my $old_email = $user->email;
    my $was_verified = $user->has_secondary_auth_token;
    eval {
        $user->verify_posted_params(\%params, $user);
        my $password1 = string_param('password1');
        my $password2 = string_param('password2');
        if (defined $password1 && length $password1) {
            if (defined $password2 && $password1 eq $password2) {
                $user->encrypt_and_set_password($password1);
            }
            else {
                ouch 442, 'The passwords you typed do not match.', 'password';
            }
        }
    };
    if ($@) {
        redirect '/account?error_message='.bleep;
    }
    else {
        my $email_changed = ($old_email // '') ne ($user->email // '');
        $user->update;
        unless ($user->current_session->sso) {
            login($user); # in case they changed their password; an app must not get a site session
            if ($was_verified && !$email_changed
                && defined cookies->{session_id} && length cookies->{session_id}->value) {
                $user->mark_secondary_auth_verified(cookies->{session_id}->value);
            }
        }
        redirect '/account?success_message=Updated successfully.';
    }
};

post '/account/create' => sub {
    refuse_foreign_sso();
    my %params = params;
    my $users = site_db()->resultset('User');
    my $user = $users->new({});
    # Only the finish-signup form carries the token, so a leftover cookie never links a normal signup.
    my $signup = string_param('facebook_signup');
    my $facebook_uid;
    if (defined $signup && length $signup) {
        my $cookie = cookies->{facebook_signup};
        # Without its own cookie the post may come from another site or an old tab, so it must not end the real signup.
        my $owned = defined $cookie && ($cookie->value // '') eq $signup;
        $facebook_uid = Wing->cache->get('facebook-signup-'.$signup) if $owned;
        unless (defined $facebook_uid) {
            end_facebook_signup($signup) if $owned;
            status 400;
            return display_login({ error_message => 'Your Facebook signup expired or was already used. Start the Facebook login again.' });
        }
    }
    my $form_error = sub {
        my ($error) = @_;
        die $error unless blessed($error) && $error->isa('Ouch');
        my $vars = { error_message => $error->message, error_form => 'create' };
        my $field = $error->data;
        $vars->{error_field} = $field if defined $field && !ref $field;
        return display_login($vars) unless defined $facebook_uid;
        $vars->{facebook_signup} = $signup;
        return template 'account/finish_facebook', add_captcha_to_vars($vars);
    };
    eval {
        if (Wing->config->get('captcha/on_create_account')) {
            Wing::Captcha::verify($params{_captcha_key},$params{_captcha_answer});
        }
        $user->verify_creation_params(\%params, $user);
        $user->verify_posted_params(\%params, $user);
        my $password = string_param('password1');
        ouch 441, 'You must specify a password.', 'password1' unless defined $password && length $password;
        ouch 442, 'The passwords you typed do not match.', 'password2' unless $password eq string_param('password2');
        $user->encrypt_and_set_password($password);
    };
    return $form_error->($@) if $@;
    my $create = sub {
        unless (eval { $user->insert; 1 }) {
            die $@ unless kiss(442) || kiss(443);
            my $error = $@;
            if (defined $facebook_uid) {
                $signup = start_facebook_signup($facebook_uid);
            }
            else {
                status $error->code;
            }
            return $form_error->($error);
        }
        return login($user);
    };
    return $create->() unless defined $facebook_uid;
    return with_facebook_uid_lock($facebook_uid, sub {
        # Another post of this form may have used the token while this one waited.
        unless ((Wing->cache->get('facebook-signup-'.$signup) // '') eq $facebook_uid) {
            end_facebook_signup($signup);
            status 400;
            return display_login({ error_message => 'Your Facebook signup expired or was already used. Start the Facebook login again.' });
        }
        if ($users->search({facebook_uid => $facebook_uid, permanently_deactivated => 0})->count) {
            end_facebook_signup($signup);
            status 400;
            return display_login({ error_message => 'That Facebook account is already linked to an account here. Log in with Facebook instead.' });
        }
        end_facebook_signup($signup);
        $user->facebook_uid($facebook_uid);
        return $create->();
    });
};

get '/account/reset-password' => sub {
    template 'account/reset-password';
};

sub reset_request_error {
    my ($status, $message) = @_;
    status $status;
    content_type 'text/plain';
    return $message;
}

post '/account/reset-password' => sub {
    my $login = string_param('login');
    return template 'account/reset-password', {error_message => 'You must supply an email address or username.', error_field => 'login'}
        unless defined $login && length $login;
    return reset_request_error(400, 'Enter a valid email address or username.')
        if length($login) > 255 || $login =~ /[\x00-\x1f\x7f]/;

    my $unavailable = 'Password reset is temporarily unavailable. Please try again.';
    # The reset worker only has access to the primary site database.
    return reset_request_error(503, $unavailable) if site();

    my $source = client_ip() // 'unknown';
    my $allowed = eval {
        my $cache = Wing->cache;
        $cache->take_authentication_slot("password-reset-source:$source", 10, 60)
            && $cache->take_authentication_slot('password-reset-requests', 300, 60);
    };
    if ($@) {
        Wing->log->error('Could not check password reset limits. Verify the Memcached::Fast configuration and connection.');
        return reset_request_error(503, $unavailable);
    }
    return reset_request_error(429, 'Too many password reset requests. Please try again later.') unless $allowed;

    my $queued = eval { Wingman->new->enqueue('SendPasswordReset', {login => $login}) };
    unless ($queued) {
        Wing->log->error('Could not queue a password reset. Check the Wingman connection and SendPasswordReset plugin registration.');
        return reset_request_error(503, $unavailable);
    }
    return redirect '/account/reset-password-code';
};

get '/account/reset-password-code' => sub {
    template 'account/reset-password-code';
};

post '/account/reset-password-code' => sub {
    refuse_foreign_sso();
    my $code = string_param('code');
    my $password1 = string_param('password1');
    my $password2 = string_param('password2');
    return template 'account/reset-password-code', {error_message => 'You must supply a reset code.', error_field => 'code'} unless defined $code && length $code;
    return template 'account/reset-password-code', {error_message => 'You must supply a new password.', error_field => 'password1'} unless defined $password1 && length $password1;
    if (!defined $password2 || $password1 ne $password2) {
        return template 'account/reset-password-code', {error_message => 'The passwords you typed do not match.', error_field => 'password2'};
    }

    my $invalid_code = sub {
        return template 'account/reset-password-code', {error_message => 'That is an invalid code.', error_field => 'code'};
    };
    return $invalid_code->() unless $code =~ /\A[A-Za-z0-9]{36}\z/;
    my $cache = Wing->cache;
    my $cache_key = Wing::Password::reset_code_cache_key($code);
    my $user_id = $cache->get($cache_key);
    return $invalid_code->() unless $user_id;
    my $user = site_db()->resultset('User')->find($user_id);
    unless (defined $user) {
        $cache->remove($cache_key);
        return template 'account/reset-password-code', {error_message => 'The user attached to that code no longer exists.'};
    }
    if ($user->permanently_deactivated) {
        $cache->remove($cache_key);
        return template 'account/reset-password', {error_message => 'Account permanently deactivated.'};
    }
    my $claimed = eval {
        $cache->take_authentication_slot('password-reset-claim:'.$code, 1, 60 * 60 * 24);
    };
    if ($@) {
        Wing->log->error('Could not claim password reset code. Verify the Memcached::Fast configuration and connection.');
        return reset_request_error(503, 'Password reset is temporarily unavailable. Please try again.');
    }
    return $invalid_code->() unless $claimed;
    $cache->remove($cache_key);
    # Secondary auth verification is now scoped per session (2factor-verified-<user_id>-<session_id>),
    # so the new session started by login($user) below is unverified. Also clear any legacy user-wide
    # key and any verification attached to the current session on this request.
    $cache->remove('2factor-verified-'.$user->id);
    my $current_session = eval { get_session() };
    if (defined $current_session) {
        $cache->remove('2factor-verified-'.$user->id.'-'.$current_session->id);
    }
    $user->encrypt_and_set_password($password1);
    return login($user);
};

get '/sso' => sub {
    my $session = refuse_sso(get_session());
    my $user = defined $session ? $session->user : undef;
    unless (params->{api_key_id}) {
        ouch 441, 'api_key_id is required.', 'api_key_id';
    }
    unless (params->{postback_uri}) {
        ouch 441, 'postback_uri is required.', 'postback_uri';
    }
    my $api_key = site_db()->resultset('APIKey')->find(string_param('api_key_id'));
    unless (defined $api_key) {
        ouch 440, 'API Key not found.', 'api_key_id';
    }
    Wing::SSO::verify_api_key_owner($api_key);
    my $postback_uri = string_param('postback_uri');
    unless (Wing::SSO::postback_allowed($api_key, $postback_uri)) {
        ouch 442, 'postback_uri is not allowed for this API Key.', 'postback_uri';
    }
    my $permissions = params->{permission};
    unless (ref $permissions eq 'ARRAY') {
        $permissions = [$permissions];
    }
    my $sso = Wing::SSO->new(
        api_key_id              => $api_key->id,
        ip_address              => client_ip(),
        postback_uri            => $postback_uri,
        requested_permissions   => $permissions,
        db                      => site_db(),
    )->store;
    if (defined $user) {
        if ($user->permanently_deactivated) {
            ouch 442, 'Account permanently deactivated';
        }
        $sso->user_id($user->id);
        $sso->store;
        if ($sso->has_requested_permissions) {
            return redirect $sso->consent->redirect;
        }
        else {
            return redirect '/sso/authorize?sso_id='.$sso->id;
        }
    }
    bind_sso_to_browser($sso);
    return display_login({sso_id => $sso->id});
};

get '/sso/authorize' => sub {
    my $user = get_user_by_session_id();
    refuse_sso($user->current_session);
    if ($user->permanently_deactivated) {
        ouch 442, 'Account permanently deactivated';
    }
    my $sso = Wing::SSO->new(id => params->{sso_id}, db => site_db());
    ouch(401, 'User does not match SSO token.') unless $user->id eq $sso->user_id;
    Wing::SSO::verify_api_key_owner($sso->api_key);
    template 'account/authorize', {
        current_user            => $user,
        sso_id                  => $sso->id,
        requested_permissions   => $sso->supported_requested_permissions,
        api_key                 => $sso->api_key->describe,
    };
};

post '/sso/authorize' => sub {
    my $user = get_user_by_session_id();
    refuse_sso($user->current_session);
    if ($user->permanently_deactivated) {
        ouch 442, 'Account permanently deactivated';
    }
    my $sso = Wing::SSO->new(id => params->{sso_id}, db => site_db());
    ouch(401, 'User does not match SSO token.') unless $user->id eq $sso->user_id;
    Wing::SSO::verify_api_key_owner($sso->api_key);
    $sso->grant_requested_permissions;
    return redirect $sso->consent->redirect;
};

get '/sso/success' => sub {
    my $user = get_user_by_session_id(permissions => ['view_my_account']);
    template 'account/ssosuccess', {
        current_user            => $user,
    };
};

post '/account/facebook/delete' => sub {
    my $request = eval { facebook()->parse_signed_request(param('signed_request')) };
    ouch 400, 'Send the data deletion request as a signed_request, signed with this app\'s Facebook secret, whose user_id is a Facebook user id.'
        unless $request && !ref $request->{user_id} && ($request->{user_id} // '') =~ m/\A[0-9]+\z/;
    site_db()->resultset('User')->search({facebook_uid => $request->{user_id}})
        ->update_all({facebook_uid => undef, facebook_token => undef});
    content_type 'application/json';
    return to_json({
        confirmation_code => Crypt::PRNG::random_string(24),
        url               => 'https://'.Wing->config->get('sitename').'/account/facebook/deletion',
    });
};

get '/account/facebook/deletion' => sub {
    content_type 'text/plain';
    return 'Your Facebook data deletion request is complete. Facebook data deletion requests are completed as soon as they arrive: we removed your Facebook account ID and access token from your account here.';
};

get '/account/facebook' => sub {
    my $postback = facebook_postback();
    if (request->base->scheme ne $postback->scheme || request->base->authority ne $postback->authority) {
        my $start = $postback->clone;
        $start->path($start->path =~ s{/postback\z}{}r);
        $start->query(request->env->{QUERY_STRING} || undef);
        return redirect $start->as_string;
    }
    my $session = refuse_sso(get_session());
    return secondary_auth_challenge($session->user, '/account/facebook')
        if defined $session && !$session->user->has_secondary_auth_token($session);
    my $redirect_after = Wing::Dancer::local_redirect_path(params->{redirect_after}, '');
    if ($redirect_after) {
        set_cookie redirect_after  => $redirect_after;
    }
    my $state = Crypt::PRNG::random_string(36);
    set_facebook_cookie(facebook_state => $state, '+1h', facebook_postback()->path);
    redirect facebook()->auth_uri(+{
        scope    => [qw/email/],
        state    => $state,
    });
    return;
};

get '/account/facebook/postback' => sub {
    my $session = refuse_sso(get_session());
    my $user = defined $session ? $session->user : undef;
    facebook_postback();
    my $state = cookies->{facebook_state};
    ouch 400, 'This Facebook login was not started in this browser, or it expired. Start the Facebook login again.'
        unless defined $state && length $state->value && !ref param('state') && (param('state') // '') eq $state->value;
    set_facebook_cookie(facebook_state => '', '-1d', facebook_postback()->path);
    var facebook_state_expiry => cookies->{facebook_state};
    unless (defined param('code') && !ref param('code') && length param('code')) {
        status 401;
        return display_login({ error_message => 'Facebook login was cancelled or failed. Start the Facebook login again.' });
    }
    # The code and state are single-use, so the emailed check returns to the start of linking, not here.
    return secondary_auth_challenge($user, '/account/facebook')
        if defined $user && !$user->has_secondary_auth_token($session);
    my $fb = facebook();
    my $token_ref = $fb->get_user_token_by_code(param('code'));
    $fb->set_access_token($token_ref->{access_token});
    my $fbuser = $fb->fetch('me');

    ouch 401, 'Could not authenticate your Facebook account.'
        unless ref $fbuser eq 'HASH' && !ref $fbuser->{id} && ($fbuser->{id} // '') =~ m/\A[0-9]+\z/;

    return with_facebook_uid_lock($fbuser->{id}, sub { facebook_login($user, $fbuser) });
};

sub facebook_login {
    my ($user, $fbuser) = @_;
    my $users = site_db()->resultset('User');
    my $holders = $users->search({facebook_uid => $fbuser->{id}});
    if (defined $user) {
        ouch 442, 'Account permanently deactivated' if $user->permanently_deactivated;
        ouch 443, 'That Facebook account is already linked to another account here. Log in to that account to use it.'
            if $holders->search({id => {'!=' => $user->id}, permanently_deactivated => 0})->count;
        $user->facebook_uid($fbuser->{id});
        $user->update;
        my $response = login($user);
        $user->mark_secondary_auth_verified(cookies->{session_id}->value);
        return $response;
    }

    # facebook_uid is not unique in the schema, so an id held by several accounts cannot say which one to log in to.
    my @active = $holders->search({permanently_deactivated => 0})->all;
    ouch 443, 'That Facebook account is linked to more than one account here. Log in with your password instead, or set one at /account/reset-password if you have none.' if @active > 1;
    $user = $active[0] // $holders->first;
    if (defined $user) {
        ouch 442, 'Account permanently deactivated' if $user->permanently_deactivated;
        return login($user);
    }
    my $email = $fbuser->{email};
    unless (defined $email && !ref $email && length $email <= $users->result_source->column_info('email')->{size}
            && Wing::Util::is_clean_email($email)) {
        # A hidden form field could be forged, so the verified id waits in the cache for POST /account/create.
        return template 'account/finish_facebook', add_captcha_to_vars({ facebook => $fbuser, facebook_signup => start_facebook_signup($fbuser->{id}) });
    }
    if ($users->search({email => $email})->count) {
        status 443;
        return display_login({ error_message => 'An account here already uses your Facebook email. Log in with your password, or set one at /account/reset-password if you have none, then connect Facebook at /account/facebook.' });
    }
    # Usernames are shown publicly, so neither the email nor the Facebook id may appear in one.
    my $username;
    do { $username = 'facebook-'.Crypt::PRNG::random_string(16) } while $users->search({username => $username})->count;
    $user = $users->new({});
    $user->facebook_uid($fbuser->{id});
    $user->real_name($fbuser->{name});
    $user->email($email);
    $user->username($username);
    unless (eval { $user->insert; 1 }) {
        die $@ unless kiss(442) || kiss(443);
        status 443;
        return display_login({ error_message => bleep });
    }
    return login($user);
}

get '/account/profile/:id' => sub {
    my $current_user = eval{get_user_by_session_id()};
    my $user = fetch_object('User');
    template 'account/profile', {
        current_user    => $current_user,
        profile_user    => describe($user, current_user => $current_user),
    };
};

get '/account/avatar/:id' => sub {
    my $user = fetch_object('User');
    my $uri = $user->determine_avatar_uri;
    if ($uri =~ m{\A//}) {
        $uri = 'https:'.$uri;
    }
    return redirect $uri;
};

# Dancer's error page is a new response, so it would drop the state expiry and leave the state reusable.
hook after_error_render => sub {
    my $response = shift;
    $response->add_cookie(facebook_state => vars->{facebook_state_expiry}) if $response && vars->{facebook_state_expiry};
};

sub facebook_postback {
    my $config = Wing->config->get('facebook') // {};
    my $postback = URI->new($config->{postback})->canonical;
    ouch 404, 'Facebook login is not available on this site.'
        unless $config->{app_id} && $config->{secret} && ($postback->scheme // '') =~ m/\Ahttps?\z/ && $postback->authority;
    return $postback;
}

sub set_facebook_cookie {
    my ($name, $value, $expires, $path) = @_;
    set_cookie $name => $value, expires => $expires, http_only => 1, same_site => 'Lax',
        secure => facebook_postback()->scheme eq 'https', path => $path;
}

# facebook_uid is not unique in the schema, so requests that read and then set who holds an id take turns.
sub with_facebook_uid_lock {
    my ($facebook_uid, $code) = @_;
    my $lock = 'facebook-uid:'.$facebook_uid;
    my $locked = eval { Wing->cache->take_authentication_slot($lock, 1, 60) };
    if ($@) {
        Wing->log->error('Could not lock a Facebook id. Verify the Memcached::Fast configuration and connection.');
        ouch 503, 'Facebook login is temporarily unavailable. Please try again.';
    }
    ouch 409, 'Another Facebook login or signup for this Facebook account is in progress. Try again in a moment.' unless $locked;
    my $result = eval { $code->() };
    my $error = $@;
    Wing->cache->release_authentication_slot($lock);
    die $error if $error;
    return $result;
}

sub start_facebook_signup {
    my ($facebook_uid) = @_;
    my $signup = Crypt::PRNG::random_string(36);
    Wing->cache->set('facebook-signup-'.$signup, $facebook_uid, 60 * 30);
    set_facebook_cookie(facebook_signup => $signup, '+30m', '/account/create');
    return $signup;
}

# Uses the request scheme, not facebook_postback, so a leftover signup still ends after Facebook is turned off.
sub end_facebook_signup {
    my ($signup) = @_;
    Wing->cache->remove('facebook-signup-'.$signup);
    set_cookie facebook_signup => '', expires => '-1d', http_only => 1, same_site => 'Lax', secure => request->secure, path => '/account/create';
}

sub facebook {
    my $fb_config = Wing->config->get('facebook');
    return Facebook::OpenGraph->new(+{
        access_token => $fb_config->{access_token},
        api_key      => $fb_config->{api_key},
        app_id       => $fb_config->{app_id},
        secret       => $fb_config->{secret},
        version      => 'v3.1', ##Should be moved into config file
        redirect_uri => $fb_config->{postback},
    });
}

true;
