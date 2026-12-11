package Wing::Rest::Session;

use Wing::Perl;
use Ouch;
use Wing::Session;
use Dancer;
use Wing::Rest;
use Wing::SSO;
use Wing::Password;


del '/api/session/:id' => sub {
    Wing::Session->new(id => params->{id}, db => site_db())->end;
    return { success => 1 };
};

post '/api/session/sso/:id' => sub {
    unless (params->{private_key}) {
        ouch 441, 'Private Key required.', 'private_key';
    }
    my $sso = Wing::SSO->new(id => params->{id}, db => site_db());
    if (!$sso->api_key_id || !defined $sso->api_key) {
        ouch 440, 'SSO token not found.';
    }
    unless ($sso->api_key->private_key eq params->{private_key}) {
        ouch 454, 'Private key does not match SSO token.';
    }
    Wing::SSO::verify_api_key_owner($sso->api_key);
    $sso->delete;
    ouch(440, 'No user associated with SSO token.') unless $sso->user_id;
    ouch(450, 'The user has not approved this SSO request. Send them back to /sso to approve it.') unless $sso->consented;
    return describe($sso->user->start_session({ip_address => client_ip(), api_key_id => $sso->api_key_id, sso => 1}));
};

get '/api/session/:id' => sub {
    my $session = get_session(session_id => params->{id});
    return describe($session, current_user => eval { get_user_by_session_id() });
};

post '/api/session' => sub {
    my $api_key_id = string_param('api_key_id');
    my $username = string_param('username');
    my $password = string_param('password');
    ouch(441, 'You need an API key.', 'api_key_id') unless defined $api_key_id && length $api_key_id;
    ouch(441, 'You must specify a username.', 'username') unless defined $username && length $username;
    ouch(441, 'You must specify a password.', 'password') unless defined $password && length $password;
    my $ip = client_ip();
    my $source = $ip // 'unknown';
    my $max = Wing->config->get('rpc_limit') || 30;
    my $db = site_db();
    my $allowed = eval {
        my $cache = Wing->cache;
        $cache->take_authentication_slot("developer-source:$source", $max * 4, 60) && do {
            my ($identifier) = $db->storage->dbh->selectrow_array(
                'SELECT HEX(WEIGHT_STRING(RTRIM(CONVERT(? USING utf8)) COLLATE utf8_unicode_ci))', undef, $username);
            $cache->take_authentication_slot("developer-login:$source:$identifier", $max, 60);
        };
    };
    if ($@) {
        Wing->log->error('Could not check developer sign-in limits. Verify the Memcached::Fast configuration and database connection.');
        ouch 503, 'Sign-in is temporarily unavailable. Please try again.';
    }
    ouch 429, 'Too many sign-in attempts. Please try again later.' unless $allowed;

    my $user = $db->resultset('User')->search({username => $username}, {rows => 1})->single;
    my $key = $db->resultset('APIKey')->find($api_key_id);
    my $owns_key = defined $user && defined $key && $key->user_id eq $user->id;
    ouch 454, 'Invalid username, password or API key.'
        unless Wing::Password::verify_login($owns_key ? $user : undef, $password);

    # rate limiter
    if ($user->rpc_count > $max) {
        ouch 452, 'Slow down! You are only allowed to make ('.$max.') requests per minute to the server.';
    }

    # is developer
    unless ($user->is_developer) {
        ouch 453, 'This user is not a developer.';
    }

    my $session = $user->start_session({ api_key_id => $api_key_id, ip_address => $ip });
    set_cookie session_id => $session->id,
        Wing::RequestSecurity::session_cookie_options(request, '/api');
    return describe($session, current_user => $user);
};

post '/api/session/tenantsso' => sub {
    my $sso_key = Wing->config->get('tenants/sso_key');
    ouch(501, 'Tenant SSO not configured.', 'api_key') unless $sso_key;
    ouch(441, 'You need a tenant sso key.', 'api_key')   unless params->{api_key};
    ouch(441, 'Wrong tenant sso key', 'api_key') unless params->{api_key} eq $sso_key;
    my $password = string_param('password');
    ouch(441, 'You must specify a password.', 'password') unless defined $password && length $password;
    ouch(441, 'You must specify a username or user_id.', )
        unless params->{username} || params->{user_id};
    my $identifiers = [];
    if (params->{username}) {
        push @{ $identifiers }, (username => string_param('username'));
    }
    elsif (params->{user_id}) {
        push @{ $identifiers }, (id => string_param('user_id'));
    }
    my $user = site_db()->resultset('User')->search({ -or => $identifiers },{rows=>1})->single;
    ouch(440, 'User not found.') unless defined $user;

    if ($user->is_password_valid(params->{password})) {
        return describe($user, current_user => $user);
    }
    else {
        ouch 454, 'Password incorrect.';
    }
};


1;
