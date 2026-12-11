package Wing::SSO;

use Moose;
use Wing::Perl;
use Ouch;
use Crypt::PRNG ();
use URI;
use Wing::Util qw/is_in/;

has db => (
    is          => 'ro',
    required    => 1,
);

has id => (
    is      => 'ro',
    lazy    => 1,
    default => sub {
        return Crypt::PRNG::random_string(36);
    },
);

sub BUILD {
    my $self = shift;
    my $data = Wing->cache->get('sso'.$self->id);
    if (defined $data && ref $data eq 'HASH') {
        $self->user_id($data->{user_id});
        $self->ip_address($data->{ip_address});
        $self->api_key_id($data->{api_key_id});
        $self->postback_uri($data->{postback_uri});
        $self->requested_permissions($data->{requested_permissions});
        $self->consented($data->{consented});
        $self->browser($data->{browser});
    }
}

has postback_uri => (
    is          => 'rw',
);

has consented => (
    is          => 'rw',
);

has browser => (
    is          => 'rw',
);

has requested_permissions => (
    is          => 'rw',
    isa         => 'ArrayRef',
    default     => sub { [] },
);

sub get_permissions {
    my $self = shift;
    my @permissions = $self->db->resultset('APIKeyPermission')->search({
        user_id     => $self->user_id,
        api_key_id  => $self->api_key_id,
    })
    ->get_column('permission')
    ->all;
    return \@permissions;
}

sub supported_requested_permissions {
    my $self = shift;
    my $available = Wing->config->get('api_key_permissions');
    return [grep { defined $_ && is_in($_, $available) } @{$self->requested_permissions}];
}

sub has_requested_permissions {
    my $self = shift;
    my $existing = $self->get_permissions;
    return 0 unless scalar @{$existing}; # a key the user never approved always gets the consent form
    foreach my $permission (@{$self->supported_requested_permissions}) {
        return 0 unless is_in($permission, $existing);
    }
    return 1;
}

sub grant_requested_permissions {
    my $self = shift;        
    my $permissions = $self->db->resultset('APIKeyPermission');
    foreach my $request (@{$self->supported_requested_permissions}) {
        my $permission = $permissions->new({});
        $permission->user_id($self->user_id);
        $permission->api_key_id($self->api_key_id);
        $permission->permission($request);
        $permission->insert;
    }
}

has api_key_id => (
    is          => 'rw',
    predicate   => 'has_api_key_id',
    trigger     => sub {
        my $self = shift;
        $self->clear_api_key;
    },
);

has api_key => (
    is          => 'rw',
    predicate   => 'has_api_key',
    clearer     => 'clear_api_key',
    lazy        => 1,
    default     => sub {
        my $self = shift;
        return undef unless $self->has_api_key_id;
        return $self->db->resultset('APIKey')->find($self->api_key_id);
    },
);

has ip_address=> (
    is          => 'rw',
);

has user_id => (
    is          => 'rw',
    predicate   => 'has_user_id',
    trigger     => sub {
        my $self = shift;
        $self->clear_user;
    },
);

has user => (
    is          => 'rw',
    predicate   => 'has_user',
    clearer     => 'clear_user',
    lazy        => 1,
    default     => sub {
        my $self = shift;
        return undef unless $self->has_user_id;
        return $self->db->resultset('User')->find($self->user_id);
    },
);

sub delete {
    my $self = shift;
    Wing->cache->remove('sso'.$self->id);
    return $self;
}

sub store {
    my $self = shift;
    Wing->cache->set(
        'sso'.$self->id,
        {
            user_id                 => $self->user_id,
            api_key_id              => $self->api_key_id,
            postback_uri            => $self->postback_uri,
            ip_address              => $self->ip_address,
            consented               => $self->consented,
            browser                 => $self->browser,
            requested_permissions   => $self->requested_permissions,
        },
        { expires_in => 60 * 60 },
    );
    return $self;
}

sub consent {
    my $self = shift;
    $self->consented(1);
    return $self->store;
}

sub verify_api_key_owner {
    my ($api_key) = @_;
    unless (defined $api_key) {
        ouch 440, 'API Key not found.', 'api_key_id';
    }
    my $owner = eval { $api_key->user };
    unless (defined $owner) {
        ouch 440, 'API Key owner not found.', 'api_key_id';
    }
    if ($owner->permanently_deactivated) {
        ouch 442, 'API Key owner account is permanently deactivated.', 'api_key_id';
    }
    if ($owner->can('fraudster') && $owner->fraudster) {
        ouch 442, 'API Key owner account is disabled.', 'api_key_id';
    }
    return $owner;
}

sub postback_allowed {
    my ($api_key, $postback_uri) = @_;
    return 0 unless defined $postback_uri && !ref $postback_uri && length $postback_uri;
    return 1 if $postback_uri eq 'native';
    # Reject control characters and backslashes (browsers normalize '\' to '/', creating parser differentials with URI.pm).
    return 0 if $postback_uri =~ m/[\x00-\x1f\x7f\\]/;
    my $uri = URI->new($postback_uri);
    my $scheme = lc($uri->scheme // '');
    return 0 unless $scheme eq 'http' || $scheme eq 'https';
    return 0 unless $uri->can('host') && defined $uri->host && length $uri->host;
    return 0 if $uri->can('userinfo') && defined $uri->userinfo;
    my $registered = defined $api_key ? $api_key->uri : undef;
    if (defined $registered && $registered =~ m/\S/) {
        my $reg_uri = URI->new($registered);
        my $reg_scheme = lc($reg_uri->scheme // '');
        return 0 unless $reg_scheme eq 'http' || $reg_scheme eq 'https';
        return 0 unless $reg_uri->can('host') && defined $reg_uri->host && length $reg_uri->host;
        return 0 unless $scheme eq $reg_scheme;
        return 0 unless lc($uri->host) eq lc($reg_uri->host);
        return 0 unless $uri->port == $reg_uri->port;
    }
    return 1;
}

sub redirect {
    my ($self) = @_;
    if ($self->postback_uri eq 'native') {
        return '/sso/success?sso_id='.$self->id;
    }
    else {
        my $uri = $self->postback_uri;
        $uri .= ($uri =~ m/\?/) ? '&' : '?';
        $uri .= 'sso_id='.$self->id;
        return $uri;
    }
}

no Moose;
__PACKAGE__->meta->make_immutable;
