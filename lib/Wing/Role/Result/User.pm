package Wing::Role::Result::User;

use Wing::Perl;
use Wing::Session;
use Wing::Password;
use Digest::MD5;
use Encode ();
use DateTime;
use Data::GUID;
use Ouch;
use Wing::Util ();
use Moose::Role;
use Crypt::PRNG ();
use URI::Escape ();
use Crypt::JWT qw(encode_jwt);
with 'Wing::Role::Result::Field';
with 'Wing::Role::Result::DateTimeField';
with 'Wing::Role::Result::PrivilegeField';
with 'Wing::Role::Result::Child';
use Wing::ContentFilter;
use Wing::Firebase;
use Digest::MD5 qw(md5_hex);

=head1 NAME

Wing::Role::Result::User - The basis of Wing users.

=head1 SYNOPSIS

 with 'Wing::Role::Result::User';

=head1 DESCRIPTION

This is a foundational role which is required to create user objects. Users allow access and permissions to be defined in your applications.

=head1 REQUIREMENTS

All Wing Apps need to have a class called AppName::DB::Result::User that uses this role as a starting point.

=head1 ADDS

=head2 Fields

=over

=item username

The name this user will type to authenticate themselves.

=item real_name

Their name in meatspace.

=item facebook_uid

String. The unique id of a user's Facebook account.

=item facebook_token

String. The token Facebook gives us to allow us to take actions for a user on Facebook.

=item email

Their contact email address.

=item no_email

Boolean. This person wants no email from us what-so-ever.

=item use_as_display_name

The field the user wishes to be used to display their name to other users. Must be one of C<username>, C<email>, or C<real_name>.

=item password

The encrypted version of the user's text-based password.

=item password_type

The method of encryption used on the user's password.

=item admin

A boolean indicating whether or not the user should be treated as an admin. See also L<Wing::Role::Result::PrivilegeField>.

=item developer

A boolean indicating whether or not the user should be treated as a software developer for the Restful API. See also L<Wing::Role::Result::PrivilegeField>.

=item last_login

A datetime indicating the time last time this user authenticated to the system. See also L<Wing::Role::Result::DateTimeField>.

=item last_ip

The IP address when the user last logged in or created their account.


=item avatar_uri

The URI to the C<avatar> image from facebook or gravatar.


=back

=head2 Children

=over

=item apikeys

A relationship to a L<Wing::Role::Result::APIKeyPermmission> enabled object.

=item apikeypermissions

=back

=cut

sub fix_html {
    my $text = shift;
    Wing::ContentFilter::neutralize_html(\$text);
    return $text;
}

before wing_finalize_class => sub {
    my ($class) = @_;

    $class->wing_fields(
        username                => {
            dbic    => { data_type => 'varchar', size => 30, is_nullable => 0 },
            view    => 'private',
            edit    => 'unique',
            filter  => sub { Wing::ContentFilter::neutralize_html(\$_[0], {entities=>1},); return $_[0]; },
        },
        real_name               => {
            dbic    => { data_type => 'varchar', size => 255, is_nullable => 1, default_value => '' },
            view    => 'private',
            edit    => 'postable',
            filter  => sub { Wing::ContentFilter::neutralize_html(\$_[0], {entities=>1},); return $_[0]; },
        },
        facebook_uid            => {
            dbic                => { data_type => 'bigint', is_nullable => 1 },
            view                => 'private',
            edit                => 'admin',
        },
        facebook_token          => {
            dbic                => { data_type => 'varchar', size => 100, is_nullable => 1 },
            view                => 'private',
            edit                => 'admin',
        },
        email                   => {
            dbic    => { data_type => 'varchar', size => 255, is_nullable => 1 },
            view    => 'private',
            edit    => 'unique',
            # Escaping & would turn a valid address into an invalid one.
            filter  => sub { Wing::ContentFilter::neutralize_html(\$_[0], {entities => 1}); return $_[0]; },
        },
        last_ip                   => {
            dbic    => { data_type => 'varchar', size => 20, is_nullable => 1 },
            view    => 'private',
        },
        no_email     => {
            dbic                => { data_type => 'tinyint', default_value => 0 },
            options             => [0,1],
            _options            => { 0 => 'Send Email', 1 => 'No Email Ever' },
            view                => 'private',
            edit                => 'postable',
        },
        permanently_deactivated  => {
            dbic                => { data_type => 'tinyint', default_value => 0 },
            options             => [0,1],
            _options            => { 0 => 'Active', 1 => 'Permanently deactivated' },
            view                => 'private',
            edit                => 'admin',
        },
        use_as_display_name     => {
            dbic    => { data_type => 'varchar', size => 10, is_nullable => 1, default_value => 'username' },
            view    => 'private',
            edit    => 'postable',
            options => [qw(username real_name email)],
            _options=> { username => 'Username', real_name => 'Real Name', email => 'Email Address' },
            filter  => sub {
                my $value = shift;
                if (defined $value && $value eq 'email' && !Wing->config->get('display_name/allow_email')) {
                    return 'username';
                }
                return $value;
            },
        },
        password                => {
            dbic    => { data_type => 'char', size => 50, is_nullable => 1 },
        },
        password_salt           => {
            dbic    => { data_type => 'char', size => 16, is_nullable => 0, default_value => 'abcdefghijklmnop' }, # the default is here in case someone creates a user without a password, so we don't error all over the place
        },
        password_type           => {
            dbic    => { data_type => 'varchar', size => 10, is_nullable => 0, default_value => 'bcrypt' },
        },
        admin                   => {
            dbic    => { data_type => 'tinyint', default_value => 0 },
            options => [0,1],
            _options=> { 0 => 'No', 1 => 'Yes' },
            view    => 'private',
            edit    => 'admin',
        },
    );
    $class->wing_privilege_fields(
        developer               => {edit => 'postable'},
    );
    $class->wing_datetime_field(
        last_login  => {
            view            => 'private',
            set_on_create   => 1,
        }
    );
    my $namespace = $class;
    $namespace =~ s/^(\w+)\:.*$/$1/;
    $class->wing_children(
        apikeys  => {
            view                => 'private',
            related_class       => $namespace.'::DB::Result::APIKey',
            related_id          => 'user_id',
        },
        apikeypermissions  => {
            view                => 'private',
            related_class       => $namespace.'::DB::Result::APIKeyPermission',
            related_id          => 'user_id',
        },
    );
};

around sqlt_deploy_hook => sub {
    my ($orig, $self, $sqlt_table) = @_;
    $orig->($self, $sqlt_table);
    $sqlt_table->add_index(name => 'idx_search', fields => ['real_name','username','email']);
};

around describe => sub {
    my ($orig, $self, %options) = @_;
    my $out = $orig->($self, %options);
    $out->{display_name} = $self->display_name;
    $out->{avatar_uri} = $self->determine_avatar_uri;
    $out->{view_uri} = $self->view_uri;
    if ($options{include_private}) {
        $out->{edit_uri} = $self->edit_uri;
        $out->{is_admin} = $self->is_admin;
    }
    return $out;
};

after wing_finalize_class => sub {
    my ($class) = @_;
    $class->meta->add_around_method_modifier(field_options => sub {
        my ($orig, $self, %options) = @_;
        my $out = $orig->($self, %options);
        unless (Wing->config->get('display_name/allow_email')) {
            if (ref $out->{use_as_display_name} eq 'ARRAY') {
                $out->{use_as_display_name} = [grep { $_ ne 'email' } @{$out->{use_as_display_name}}];
            }
            if (ref $out->{_use_as_display_name} eq 'HASH') {
                my %labels = %{$out->{_use_as_display_name}};
                delete $labels{email};
                $out->{_use_as_display_name} = \%labels;
            }
        }
        return $out;
    });
};

=head2 Methods

=over

=item start_session (options)

Starts a new session for this user. See C<start> in L<Wing::Session> for details.

=item display_name

Returns the user's preferred display name based upon the L<use_as_display_name> field.

=item is_password_valid ( password )

Validates that the password supplied matches the user's defined password and returns a 1 or 0 to indicate success or failure.

=item encrypt_and_set_password ( password )

Given a string of text, encrypts the password and sets it in the user's account. Ouches 443 if not able to set.

=item encrypt ( password )

A utility function to encrypt a password. Useful for verifying passwords and setting passwords.

=item rpc_count

Returns an integer indicating how many web service requests this user has made in the past 60 seconds.

=item current_session

Returns a reference to the current L<Wing::Session> object if any.

=item send_templated_email ( template, params, options )

Sends a templated email to this user. See C<send_templated_email> in L<Wing> for details.

=item generate_password_reset_code ( )

Generates a password reset code that is valid for 24 hours and returns it.

=item firebase_jwt ( [ claims ] )

Returns a Firebase JWT auth token according to the Firebase Client 4.x specification.

=over

=item claims

Optional. A hash reference of claims to add to the firebase auth token. Example:

 { moderator : 1 }

=back


=item  firebase_status ( payload )

Displays a status message in the user's browser.

=over

=item payload

Can be either a scalar or a hash reference. If it's a scalar, then the scalar will be displayed as an info message to the user (the most common case). If it's a hash reference, then it should take the form of:

 {
    message => 'some message',
    type    => 'info'
 }

Where C<type> can be one of C<info>, C<error>, C<warn> C<success>.

=item type

If not specified in a hash reference payload, you can set the type as an optional second parameter. Defaults to C<info>. Must be one of C<info>, C<error>, C<warn> C<success>.

=item has_secondary_auth_token ()

A 2 factor authentication token has been verified recently in this session, for the user's current email address and under the current email-change marker.

=item email_secondary_auth_verification ([redirect])

Send an email to verify a user is who they say they are so we can set a 2 factor auth token. Each email carries its own token from C<issue_secondary_auth_token>, valid for 30 minutes.

=over

=item A partial URL within the site to redirect to after authentication.

=back

=item issue_secondary_auth_token ()

Create and return a single-use token, bound to the user's current email address, that C<verify_secondary_auth> accepts for 30 minutes while the account still has that address and C<invalidate_all_secondary_auth> has not run.

=item verify_secondary_auth (token)

Check a secondary auth token to see if it is valid, and if it is, generate a secondary auth token.

=over

=item The token generated by email_secondary_auth_verification

=back

=back

=cut

sub firebase_jwt {
    my $self = shift;
    my $claims = shift;
    my $firebase_config = Wing->config->get('firebase');
    my $now = time();
    my $payload = {
        iss     => $firebase_config->{service_email},
        sub     => $firebase_config->{service_email},
        aud     => "https://identitytoolkit.googleapis.com/google.identity.identitytoolkit.v1.IdentityToolkit",
        iat     => $now,
        exp     => $now+(60*60),  # Maximum expiration time is one hour
        uid     => $self->id,
    };
    if (defined $claims && ref $claims eq 'HASH') {
        $payload->{claims} = $claims;
    }
    return encode_jwt(
        payload     => $payload,
        alg         => 'RS256',
        key         => \$firebase_config->{admin_key},
    );
}

sub firebase_status {
    my ($self, $payload, $type) = @_;
    unless (ref $payload eq 'HASH') {
        $payload = {
            message => $payload,
            type    => $type || 'info'
        };
    }
    Wing::Firebase->new->object_status($self,  $payload);
    my $log_type = $payload->{type};
    $log_type = 'info' if ($log_type eq 'success');
    Wing->log->$log_type('Firebase status to '.$self->username.': '.$payload->{message});
}



=head2 post_message_to_chat ( message, [ options ] )

Posts a message to the chat system.

=over

=item room_id

The unique id of a room to post to. Defaults to the id of the general chat room.

=item message_type

Must be C<activity> or C<default>. Defaults to C<default>. Activity messages are the equivalent of typing C</me message> in the chat.

=back

=cut

sub post_message_to_chat {
    my ($self, $message, $options) = @_;
    my $room_id = $options->{room_id} || 'general-chat'; # defaults to general chat
    my $firebase_config = Wing->config->get('firebase');
    return Wing::Firebase->new->post('chat/messages/'.$room_id, {
        user_id     => $self->id,
        name        => $self->display_name,
        timestamp   => {".sv"   => "timestamp"},
        text        => $message,
        type        => $options->{message_type} || 'message',
    });
}

=head2 is_chat_moderator

Returns a boolean if the user has chat moderator privileges.

=cut

sub is_chat_moderator {
    my $self = shift;
    return $self->is_chat_staff;
}

=head2 is_chat_staff

Returns a boolean if the user has chat staff privileges.

=cut

sub is_chat_staff {
    my $self = shift;
    return $self->is_admin ? 1 : 0;
}

sub secondary_auth_session_id {
    my ($self, $session) = @_;
    $session = $self->current_session if !defined $session && $self->has_current_session;
    return undef unless defined $session;
    return ref $session ? $session->id : $session;
}

sub has_secondary_auth_token {
    my ($self, $session) = @_;
    my $session_id = $self->secondary_auth_session_id($session);
    return 0 unless defined $session_id && length $session_id;
    my $cache = Wing->cache;
    my $verified = $cache->get('2factor-verified-'.$self->id.'-'.$session_id);
    # The address check keeps a session voided by an email change even if the cache loses the marker; a lost marker alone fails closed.
    return 0 unless ref $verified eq 'HASH' && defined $verified->{email} && $verified->{email} eq lc($self->email // '');
    return ($verified->{gen} // '') eq ($cache->get('2factor-gen-'.$self->id) // '') ? 1 : 0;
}

sub issue_secondary_auth_token {
    my ($self) = @_;
    my $cache = Wing->cache;
    my $token = Crypt::PRNG::random_string(8);
    # Each email gets its own token bound to the address it went to and the current generation, so a later email never breaks an earlier one and invalidate_all_secondary_auth voids them all.
    $cache->set('2factor-verify-'.$self->id.'-'.$token,
        { email => lc($self->email // ''), gen => $cache->get('2factor-gen-'.$self->id) // '' }, 60 * 30);
    return $token;
}

sub email_secondary_auth_verification {
    my ($self, $redirect) = @_;
    my $verify = $self->issue_secondary_auth_token;
    unless (eval { $self->send_templated_email('secondary_auth', { token => $verify, redirect => URI::Escape::uri_escape_utf8($redirect // '/') }); 1 }) {
        my $error = bleep($@);
        Wing->cache->remove('2factor-verify-'.$self->id.'-'.$verify);
        Wing->log->error('Could not send a confirmation email to user '.$self->id.': '.$error);
        ouch 428, 'We could not send your confirmation email. Check that the email address on your account is right and try again, or contact customer service.';
    }
}

sub verify_secondary_auth {
    my ($self, $token, $session) = @_;
    return 0 if !defined $token || ref $token || $token !~ /\A[A-Za-z0-9]+\z/;
    my $session_id = $self->secondary_auth_session_id($session);
    return 0 unless defined $session_id && length $session_id;
    my $cache = Wing->cache;
    my $key = '2factor-verify-'.$self->id.'-'.$token;
    my $issued = $cache->get($key);
    return 0 unless ref $issued eq 'HASH' && length $issued->{email};
    # Read the generation before the address, so an email change after this point still voids the session.
    my $gen = $cache->get('2factor-gen-'.$self->id) // '';
    return 0 unless $issued->{gen} eq $gen;
    my $current = $self->result_source->resultset->search({id => $self->id})->get_column('email')->single;
    return 0 unless $issued->{email} eq lc($current // '');
    my $claimed = eval {
        $cache->take_authentication_slot('2factor-verify-claim:'.$self->id.':'.$token, 1, 60 * 30);
    };
    if ($@) {
        Wing->log->error('Could not claim secondary authentication token. Verify the Memcached::Fast configuration and connection.');
        return 0;
    }
    return 0 unless $claimed;
    $cache->remove($key);
    $self->mark_secondary_auth_verified($session_id, $issued);
    return 1 if $self->has_secondary_auth_token($session_id);
    $self->clear_secondary_auth_verified($session_id);
    return 0;
}

sub mark_secondary_auth_verified {
    my ($self, $session, $confirmed) = @_;
    my $session_id = $self->secondary_auth_session_id($session);
    return 0 unless defined $session_id && length $session_id;
    my $cache = Wing->cache;
    $confirmed //= { email => lc($self->email // ''), gen => $cache->get('2factor-gen-'.$self->id) // '' };
    return $cache->set('2factor-verified-'.$self->id.'-'.$session_id, $confirmed, 60 * 60 * 24);
}

sub clear_secondary_auth_verified {
    my ($self, $session) = @_;
    my $session_id = $self->secondary_auth_session_id($session);
    return 0 unless defined $session_id && length $session_id;
    return Wing->cache->remove('2factor-verified-'.$self->id.'-'.$session_id);
}

sub invalidate_all_secondary_auth {
    my ($self) = @_;
    my $cache = Wing->cache;
    # Bump the per-user generation so every verified session and pending link, in any browser or row, must re-verify; it has no expiry so a link issued under it keeps its full 30 minutes.
    $cache->set('2factor-gen-'.$self->id, Crypt::PRNG::random_string(16), 'never');
    $self->clear_secondary_auth_verified;
    return 1;
}

sub start_session {
    my ($self, $options) = @_;
    ouch 442, 'User is permanently deactivated' if $self->permanently_deactivated;
    $self->last_login(DateTime->now);
    $self->last_ip($options->{ip_address});
    $self->update;
    return Wing::Session->new(db => $self->result_source->schema)->start($self, $options);
}

sub deactivate {
    my $self = shift;
    $self->permanently_deactivated(1);
    $self->password('deactivated');
    $self->update;
}

sub display_name {
    my $self = shift;
    if ($self->use_as_display_name eq 'username') {
        return $self->username;
    }
    elsif ($self->use_as_display_name eq 'email') {
        return Wing->config->get('display_name/allow_email') ? $self->email : $self->username;
    }
    elsif ($self->use_as_display_name eq 'real_name') {
        return $self->real_name;
    }
}

sub is_admin {
    my $self = shift;
    return $self->admin;
}

sub verify_is_admin {
    my $self = shift;
    # No API key permission grants admin rights, so admin-only actions need a site session.
    ouch 450, 'Log in to the site with a site session to do that; app sessions cannot use admin rights.' if $self->has_current_session && $self->current_session->sso;
    unless ($self->is_admin) {
        ouch 450, 'You must be an admin to do that.';
    }
    return $self;
}

sub is_password_valid {
    my ($self, $password) = @_;
    ouch 442, 'User is permanently deactivated' if $self->permanently_deactivated;
    my $encrypted_password;
    if ($self->password_type eq 'md5') {
        $encrypted_password = Digest::MD5::md5_base64(Encode::encode_utf8($password));
    }
    else {
        $encrypted_password = $self->encrypt($password, $self->password_salt);
    }
    if (defined $password && $password ne '' && $self->password eq $encrypted_password) {
        if (defined $self->password_type && $self->password_type eq 'md5') { # while we have the password in the clear, let's upgrade the encryption
            $self->encrypt_and_set_password($password)->update;
        }
        return 1;
    }
    else {
        return 0;
    }
}

sub encrypt_and_set_password {
    my ($self, $password) = @_;
    my $salt = Crypt::PRNG::random_string(16);
    $self->password($self->encrypt($password, $salt));
    $self->password_salt($salt);
    $self->password_type('bcrypt');
    return $self;
}

sub encrypt {
    my ($self, $password, $salt) = @_;
    return Wing::Password::bcrypt($password, $salt);
}

around can_edit => sub {
    my ($orig, $self, $user) = @_;
    return 1 if defined $user && $user->id eq $self->id;
    return $orig->($self, $user);
};

before verify_posted_params => sub {
    my ($self, $params, $current_user) = @_;
    if (defined $current_user && defined $self->id && $self->id eq $current_user->id && $current_user->has_current_session) {
        my $session = $current_user->current_session;
        my $browser_key = Wing->config->get('default_api_key');
        my $session_key = $session->api_key_id;
        if (!$session->sso
            && (!defined $session_key || (defined $browser_key && $session_key eq $browser_key))
            && !$current_user->has_secondary_auth_token) {
            ouch 450, 'Please confirm your email before saving changes. You are still signed in. Open your account settings to get a confirmation email, then click the button in the newest email within 30 minutes.', 'secondary_authentication';
        }
    }
    # password is not a postable field, so the parameter loop never checks who may set it
    my $has_password = defined $params->{password} && length $params->{password};
    $self->can_edit($current_user) if $has_password && $self->in_storage;
    if (defined $current_user && $current_user->is_admin && $params->{md5_password} && $has_password) {
        $self->password($params->{password});
        $self->password_type('md5');
    }
    elsif ($has_password) {
        $self->encrypt_and_set_password($params->{password});
    }
};

has rpc_count => (
    is      => 'ro',
    lazy    => 1,
    default => sub {
        my $self = shift;
        my $key = 'rpc_count_'.DateTime->now->minute.$self->id;
        my $value = (Wing->cache->get($key) || 0) + 1;
        Wing->cache->set($key, $value, { expires_in => 60 });
    }
);

has current_session => (
    is                  => 'rw',
    predicate           => 'has_current_session',
);

sub send_templated_email {
    my ($self, $template, $params, $options) = @_;
    unless ($self->email) {
        ouch 441, "No email address associated with this user.", 'email';
    }
    unless ($self->email =~ '\@') {
        ouch 442, "Illegal email address for this user.", 'email';
    }
    if ($self->no_email or $self->permanently_deactivated) {
        ouch 442, 'This user does not want any email.';
    }
    $params->{me} = $self->describe(include_private => 1);
    Wing->send_templated_email($template, $params, $options);
    return $self;
}

sub generate_password_reset_code {
    my $self = shift;
    ouch 442, 'User is permanently deactivated' if $self->permanently_deactivated;
    my $code = Crypt::PRNG::random_string(36);
    Wing->cache->set(Wing::Password::reset_code_cache_key($code), $self->id, 60 * 60 * 24);
    return $code;
}

# Login and password reset look a typed login up in both columns, so the text must name one account.
sub check_login_columns {
    my ($self, $username, $email) = @_;
    my $has_email = defined $email && length $email;
    my $from_master = $self->can('email_from_master') && ($self->email_from_master // '') eq $email;
    ouch(442, "The email $email is not a valid email address. Enter only an address, like name\@example.com.", 'email')
        if $has_email && !$from_master && !Wing::Util::is_clean_email($email);
    my $others = $self->result_source->resultset->search($self->in_storage ? {id => {'!=' => $self->id}} : {});
    ouch(443, "The email $email is not available. Choose a different email address.", 'email')
        if $has_email && $others->search({username => $email})->count;
    ouch(443, "The username $username is not available. Choose a different username.", 'username')
        if defined $username && length $username && $others->search({email => $username})->count;
}

before insert => sub {
    my $self = shift;
    $self->check_login_columns(map { $self->get_column($_) } qw(username email));
};

before update => sub {
    my ($self, $args) = @_;
    my %changes = $self->get_dirty_columns;
    for my $column (grep { ref $args eq 'HASH' && exists $args->{$_} } qw(username email)) {
        $changes{$column} = $args->{$column} if ($args->{$column} // '') ne ($self->get_column($column) // '');
    }
    return unless exists $changes{username} || exists $changes{email};
    $self->check_login_columns(map { exists $changes{$_} ? $changes{$_} : $self->get_column($_) } qw(username email));
};

# Changing a user's email invalidates all sessions' secondary auth and any pending
# verification token so the new address must be re-verified. Toggling no_email does NOT
# clear secondary auth so a verified user is never locked out of /account; APIKey and
# WebHook creation check no_email directly.
around update => sub {
    my ($orig, $self, @args) = @_;
    my %dirty = $self->get_dirty_columns;
    my $old_email = $self->get_column('email');
    my $email_changed = exists $dirty{email};
    if (@args && ref $args[0] eq 'HASH') {
        if (exists $args[0]{email} && (($args[0]{email} // '') ne ($old_email // ''))) {
            $email_changed = 1;
        }
    }
    my $result = $orig->($self, @args);
    if ($email_changed) {
        $self->invalidate_all_secondary_auth;
    }
    return $result;
};

# While the marker is set, sessions read the user without caching it or waiting on an open transaction's row lock.
after qw(update delete) => sub {
    my $self = shift;
    Wing->cache->set('user-changed-'.$self->id, 1, 5 * 60);
    Wing->cache->remove('user-data-'.$self->id);
};

before delete => sub {
    my $self = shift;
    $self->apikeypermissions->delete_all;
    $self->apikeys->delete_all;
};

sub view_uri {
    my $self = shift;
    return '/account/profile/'.$self->id;
}

sub edit_uri {
    my $self = shift;
    return '/account';
}

sub determine_avatar_uri {
    my $self = shift;
    if ($self->facebook_uid) {
        return '//graph.facebook.com/'.$self->facebook_uid.'/picture';
    }
    my $use_gravatar = Wing->config->get('avatar/gravatar');
    $use_gravatar = 1 unless defined $use_gravatar;
    if ($use_gravatar) {
        return '//www.gravatar.com/avatar/'.(eval{md5_hex($self->email)}||'broken').'?s=300';
    }
    return Wing->config->get('avatar/default_uri') || '//www.gravatar.com/avatar/?d=mp&s=300';
}

sub user_to_json {
    my $self = shift;
    my $data = {};
    
    foreach my $column ($self->result_source->columns) {
        my $value = $self->$column;
        if (defined $value && ref($value) eq 'DateTime') {
            $data->{$column} = Wing->to_mysql($value);
        }
        else {
            $data->{$column} = $value;
        }
    }
    
    return $data;
}

sub user_from_json {
    my ($class, $db, $data) = @_;
    
    # Create a new user object with the data
    my $user = $db->resultset('User')->new($data);
    $user->in_storage(1);
    
    return $user;
}

1;
