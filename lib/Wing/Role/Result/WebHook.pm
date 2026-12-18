package Wing::Role::Result::WebHook;

use Wing::Perl;
use Ouch;
use Moose::Role;
with 'Wing::Role::Result::Field';
with 'Wing::Role::Result::UserControlled';
use LWP::UserAgent;
use JSON qw/to_json/;
use Crypt::Mac::HMAC qw( hmac_hex );
use Socket qw(AF_INET AF_INET6 SOCK_STREAM NI_NUMERICHOST getaddrinfo getnameinfo inet_pton);
use URI;
use Wing::Util qw/is_in/;

=head1 NAME

Wing::Role::Result::WebHook - An asynchronous REST callback system for Wing. 

=head1 SYNOPSIS

 with 'Wing::Role::Result::WebHook';

=head1 DESCRIPTION

This is a foundational role for the required WebHook class. WebHooks are used to make asynchronous callbacks to subscribers.

=head1 REQUIREMENTS

All Wing Apps can have a class called AppName::DB::Result::WebHook that uses this role as a starting point.

=head1 ADDS

=head2 Fields

=over

=item owner_class 

The wing class that has the hook event attached it it.

=item owner_id

The id of an instance of the class. Note that the user that subscribes to this webhook must have C<can_edit> privilege for this object instance.

=item event

The name of the event that the user is subscribing to on this object.

=item callback_uri

A POST will be made to this URI each time this event is triggered.

=item success_count

The number of times a C<200> was the result of posting to the callback_uri.

=item error_count

The number of times anything other than C<200> was the result of posting to the callback_uri.

=item last_status_code

The most recent HTTP status code returned from the POST.

=item failures_since_last_success

The number of failed attempts since the last successful post was made.

=back

=head2 Parents

=over

=item apikey

A relationship to a L<Wing::Role::Result::APIKey> enabled object.

=back

=cut

before wing_finalize_class => sub {
    my ($class) = @_;
    $class->wing_fields(
        owner_class    => {
            dbic    => { data_type => 'varchar', size => 60, is_nullable => 0 },
            view    => 'public',
            edit    => 'required',
        },
        owner_id                     => {
            dbic    => { data_type => 'char', size => 36, is_nullable => 0 },
            view    => 'private',
            edit    => 'required',
        },
        event                     => {
            dbic    => { data_type => 'varchar', size => 60, is_nullable => 0 },
            view    => 'private',
            edit    => 'required',
        },
        callback_uri                 => {
            dbic    => { data_type => 'varchar', size => 255, is_nullable => 0 },
            view    => 'private',
            edit    => 'required',
        },
        success_count             => {
            dbic    => { data_type => 'bigint', is_nullable => 0, default_value => 0 },
            view    => 'private',
        },
        error_count             => {
            dbic    => { data_type => 'bigint', is_nullable => 0, default_value => 0 },
            view    => 'private',
        },
        last_status_code             => {
            dbic    => { data_type => 'int', is_nullable => 0, default_value => 200 },
            view    => 'private',
        },
        failures_since_last_success             => {
            dbic    => { data_type => 'int', is_nullable => 0, default_value => 0 },
            view    => 'private',
        },
    );
};

with 'Wing::Role::Result::Parent';

before wing_finalize_class => sub {
    my ($class) = @_;
    my $namespace = $class;
    $namespace =~ s/^(\w+)\:.*$/$1/;
    $class->wing_parent(
        apikey   => {
            view                => 'public',
            edit                => 'required',
            related_class       => $namespace.'::DB::Result::APIKey',
            related_id          => 'api_key_id',
        }
    );
};

after wing_apply_fields => sub {
    my ($class) = @_;
    $class->meta->add_before_method_modifier(callback_uri => sub {
        my ($self, $value) = @_;
        return unless @_ > 1;
        validate_callback_uri($value);
    });
};

sub _is_blocked_ipv4_int {
    my ($n) = @_;
    return 1 if ($n & 0xFF000000) == 0x00000000; # 0.0.0.0/8 unspecified
    return 1 if ($n & 0xFF000000) == 0x0A000000; # 10.0.0.0/8 RFC 1918
    return 1 if ($n & 0xFFC00000) == 0x64400000; # 100.64.0.0/10 CGNAT / Alibaba IMDS
    return 1 if ($n & 0xFF000000) == 0x7F000000; # 127.0.0.0/8 loopback
    return 1 if ($n & 0xFFFF0000) == 0xA9FE0000; # 169.254.0.0/16 link-local / cloud IMDS
    return 1 if ($n & 0xFFF00000) == 0xAC100000; # 172.16.0.0/12 RFC 1918
    return 1 if ($n & 0xFFFFFF00) == 0xC0000000; # 192.0.0.0/24 IETF protocol assignments
    return 1 if ($n & 0xFFFFFF00) == 0xC0000200; # 192.0.2.0/24 TEST-NET-1
    return 1 if ($n & 0xFFFFFF00) == 0xC0586300; # 192.88.99.0/24 6to4 relay anycast
    return 1 if ($n & 0xFFFF0000) == 0xC0A80000; # 192.168.0.0/16 RFC 1918
    return 1 if ($n & 0xFFFE0000) == 0xC6120000; # 198.18.0.0/15 benchmarking
    return 1 if ($n & 0xFFFFFF00) == 0xC6336400; # 198.51.100.0/24 TEST-NET-2
    return 1 if ($n & 0xFFFFFF00) == 0xCB007100; # 203.0.113.0/24 TEST-NET-3
    return 1 if ($n & 0xF0000000) == 0xE0000000; # 224.0.0.0/4 multicast
    return 1 if ($n & 0xF0000000) == 0xF0000000; # 240.0.0.0/4 reserved / broadcast
    return 0;
}

sub is_blocked_ip {
    my ($ip) = @_;
    return 1 unless defined $ip && !ref $ip && length $ip;
    $ip =~ s/%.*$//; # strip IPv6 zone identifier

    if (defined(my $bin4 = inet_pton(AF_INET, $ip))) {
        return _is_blocked_ipv4_int(unpack('N', $bin4));
    }
    if (defined(my $bin6 = inet_pton(AF_INET6, $ip))) {
        my @w = unpack('n8', $bin6);
        # ::/96 (covers ::, ::1, and deprecated IPv4-compatible IPv6)
        return 1 if $w[0] == 0 && $w[1] == 0 && $w[2] == 0 && $w[3] == 0 && $w[4] == 0 && $w[5] == 0;
        # ::ffff:0:0/96 IPv4-mapped IPv6
        if ($w[0] == 0 && $w[1] == 0 && $w[2] == 0 && $w[3] == 0 && $w[4] == 0 && $w[5] == 0xffff) {
            return _is_blocked_ipv4_int(($w[6] << 16) | $w[7]);
        }
        # ::ffff:0:0:0/96 IPv4-translated IPv6
        if ($w[0] == 0 && $w[1] == 0 && $w[2] == 0 && $w[3] == 0 && $w[4] == 0xffff && $w[5] == 0) {
            return _is_blocked_ipv4_int(($w[6] << 16) | $w[7]);
        }
        # 64:ff9b::/96 NAT64 well-known prefix
        if ($w[0] == 0x0064 && $w[1] == 0xff9b && $w[2] == 0 && $w[3] == 0 && $w[4] == 0 && $w[5] == 0) {
            return _is_blocked_ipv4_int(($w[6] << 16) | $w[7]);
        }
        # 64:ff9b:1::/48 NAT64 local-use prefix (RFC 8215)
        return 1 if $w[0] == 0x0064 && $w[1] == 0xff9b && $w[2] == 0x0001;
        # 100::/64 discard-only
        return 1 if $w[0] == 0x0100 && $w[1] == 0 && $w[2] == 0 && $w[3] == 0;
        # 2001:2::/48 benchmarking
        return 1 if $w[0] == 0x2001 && $w[1] == 0x0002 && $w[2] == 0;
        # 2001:db8::/32 documentation
        return 1 if $w[0] == 0x2001 && $w[1] == 0x0db8;
        # 2001::/32 Teredo, 2001:10::/28 & 2001:20::/28 ORCHID
        return 1 if $w[0] == 0x2001 && ($w[1] == 0 || ($w[1] & 0xfff0) == 0x0010 || ($w[1] & 0xfff0) == 0x0020);
        # 2002::/16 6to4 embeds IPv4 in $w[1], $w[2]
        if ($w[0] == 0x2002) {
            return _is_blocked_ipv4_int(($w[1] << 16) | $w[2]);
        }
        # fc00::/7 ULA
        return 1 if ($w[0] & 0xfe00) == 0xfc00;
        # fe80::/10 link-local
        return 1 if ($w[0] & 0xffc0) == 0xfe80;
        # fec0::/10 deprecated site-local
        return 1 if ($w[0] & 0xffc0) == 0xfec0;
        # ff00::/8 multicast
        return 1 if ($w[0] & 0xff00) == 0xff00;
        return 0;
    }
    return 1;
}

sub _resolve_host {
    my ($host, $port) = @_;
    my ($err, @results) = getaddrinfo($host, $port, { socktype => SOCK_STREAM });
    return () if $err || !@results;
    my @ips;
    my %seen;
    for my $ai (@results) {
        my ($nerr, $ip) = getnameinfo($ai->{addr}, NI_NUMERICHOST);
        next if $nerr || !defined $ip || $seen{$ip}++;
        push @ips, $ip;
    }
    return @ips;
}

sub validate_callback_uri {
    my ($uri_str) = @_;
    ouch 442, 'callback_uri must be a valid http or https URL.', 'callback_uri'
        unless defined $uri_str && !ref $uri_str && length $uri_str;
    ouch 442, 'callback_uri must not contain whitespace or control characters.', 'callback_uri'
        if $uri_str =~ m/[\x00-\x20\x7f]/;
    my $uri = URI->new($uri_str);
    my $scheme = lc($uri->scheme // '');
    ouch 442, 'callback_uri must use http or https.', 'callback_uri'
        unless $scheme eq 'http' || $scheme eq 'https';
    ouch 442, 'callback_uri must include a valid host.', 'callback_uri'
        unless $uri->can('host') && defined $uri->host && length $uri->host;
    ouch 442, 'callback_uri must not include credentials.', 'callback_uri'
        if $uri->can('userinfo') && defined $uri->userinfo;
    my $host = lc($uri->host);
    ouch 442, 'callback_uri cannot target a local or internal host.', 'callback_uri'
        if $host eq 'localhost' || $host =~ m/\.(?:localhost|local|internal)\z/;

    # Reject non-canonical numeric IPv4 literals (octal, hex, decimal integer, shorthand) to prevent OS resolver differentials.
    my @labels = split /\./, $host;
    if (@labels && !grep { $_ !~ m/\A(?:0[xX][0-9a-fA-F]+|[0-9]+)\z/ } @labels) {
        ouch 442, 'callback_uri must use a canonical IP address or hostname.', 'callback_uri'
            unless @labels == 4 && !grep { m/\A0[0-9]/ || m/\A0[xX]/ || $_ > 255 } @labels;
    }

    my $port = $uri->port;
    my $allowed_ports = Wing->config->get('webhooks/allowed_ports');
    $allowed_ports = [80, 443] unless ref $allowed_ports eq 'ARRAY' && @$allowed_ports;
    ouch 442, 'callback_uri port is not allowed.', 'callback_uri'
        unless defined $port && is_in($port, $allowed_ports);

    my @ips;
    if (defined inet_pton(AF_INET, $host) || defined inet_pton(AF_INET6, $host)) {
        @ips = ($host);
    }
    else {
        @ips = _resolve_host($host, $port);
    }
    ouch 442, 'callback_uri host could not be resolved.', 'callback_uri'
        unless @ips;
    for my $ip (@ips) {
        ouch 442, 'callback_uri cannot point to a private or reserved network address.', 'callback_uri'
            if is_blocked_ip($ip);
    }

    # Prefer IPv4 when dual-stack so IPv4-only app hosts do not fail connecting over IPv6.
    my ($selected_ip) = grep { defined inet_pton(AF_INET, $_) } @ips;
    $selected_ip //= $ips[0];

    return {
        uri    => $uri,
        scheme => $scheme,
        host   => $uri->host,
        port   => $port,
        ip     => $selected_ip,
    };
}

around describe => sub {
    my ($orig, $self, %options) = @_;
    my $out = $orig->($self, %options);
    return $out;
};

after verify_creation_params => sub {
    my ($self, $params, $current_user) = @_;
    ouch 401, 'You must log in to do that.' unless defined $current_user;
    my $is_site_admin = $current_user->is_admin
        && !($current_user->has_current_session && $current_user->current_session->sso);

    if (!$is_site_admin && ($current_user->no_email || !defined $current_user->email || !length $current_user->email || $current_user->email !~ /\@/)) {
        ouch 442, 'You must have a valid, deliverable email address on your account before creating a webhook. Please update and verify your email address in your account settings.', 'email';
    }

    my $session = $current_user->has_current_session ? $current_user->current_session : undef;
    my $browser_key = Wing->config->get('default_api_key');
    my $session_key = defined $session ? $session->api_key_id : undef;
    my $is_api_or_sso_session = defined $session
        && ($session->sso || (defined $session_key && length $session_key && (!defined $browser_key || $session_key ne $browser_key)));
    if (!$is_api_or_sso_session && !$current_user->has_secondary_auth_token) {
        ouch 450, 'Please confirm your email before creating a webhook. You are still signed in. Open your account settings to get a confirmation email, then click the button in the newest email within 30 minutes.', 'secondary_authentication';
    }

    unless ($is_site_admin) {
        my $max = Wing->config->get('webhooks/max_per_user');
        $max = 25 unless defined $max && $max =~ /\A\d+\z/;
        if ($max > 0) {
            my $count = $self->result_source->resultset->search({ user_id => $current_user->id })->count;
            if ($count >= $max) {
                ouch 442, "You have reached the maximum number of webhooks allowed ($max).", 'webhook';
            }
            $self->{_enforce_creation_cap} = $max;
        }
    }
};

around insert => sub {
    my ($orig, $self, @args) = @_;
    my $max = delete $self->{_enforce_creation_cap};
    return $orig->($self, @args) unless defined $max && $max > 0;
    my $schema = $self->result_source->schema;
    return $schema->txn_do(sub {
        # Lock the owning user row so concurrent creations cannot race past the cap.
        $schema->resultset('User')->search(
            { id => $self->user_id },
            { columns => ['id'], for => 'update' },
        )->single;
        my $count = $self->result_source->resultset->search({ user_id => $self->user_id })->count;
        if ($count >= $max) {
            ouch 442, "You have reached the maximum number of webhooks allowed ($max).", 'webhook';
        }
        return $orig->($self, @args);
    });
};

before insert => sub {
    my $self = shift;
    validate_callback_uri($self->callback_uri);
};

before update => sub {
    my $self = shift;
    my %dirty = $self->get_dirty_columns;
    validate_callback_uri($dirty{callback_uri}) if exists $dirty{callback_uri};
};

after insert => sub {
    my $self = shift;
    $self->post({}, 'subscribe');
};

before delete => sub {
    my $self = shift;
    $self->post({}, 'unsubscribe');
};

sub test {
    my ($self, $payload) = @_;
    $payload //= {};
    $self->post($payload, 'test');
}

sub post {
    my ($self, $payload, $type) = @_;
    $type //= 'data';
    my $message = {
        type => $type,
        payload => $payload,
        owner_id => $self->owner_id,
        owner_class => $self->owner_class,
        event => $self->event,
        id => $self->id,
    };
    my $response;
    eval {
        my $resolved = validate_callback_uri($self->callback_uri);
        my $json = to_json($message);
        my $timestamp = time();
        my $hmac = hmac_hex('SHA256', $self->apikey->private_key, $timestamp.'.'.$json);
        my %ua_opts = (
            timeout           => 10,
            max_redirect      => 0,
            protocols_allowed => ['http', 'https'],
        );
        if ($resolved->{scheme} eq 'https') {
            $ua_opts{ssl_opts} = {
                verify_hostname   => 1,
                SSL_hostname      => $resolved->{host},
                SSL_verifycn_name => $resolved->{host},
            };
        }
        my $ua = LWP::UserAgent->new(%ua_opts);
        my $target_uri = $resolved->{uri}->clone;
        $target_uri->host($resolved->{ip});
        my $host_header = $resolved->{host} =~ /:/ ? '['.$resolved->{host}.']' : $resolved->{host};
        $host_header .= ':'.$resolved->{port} if $resolved->{port} != $resolved->{uri}->default_port;
        $response = $ua->post(
            $target_uri->as_string,
            [
                epoch => $timestamp,
                hmac => $hmac,
                message => $json,
            ],
            Host => $host_header,
        );
    };
    if ($@) {
        $self->last_status_code(999);
        Wing->log->error('Could not post to webhook '.$self->id.' because: '.$@);
    }
    elsif ($response && $response->is_success) {
        $self->success_count($self->success_count+1);
        $self->failures_since_last_success(0);
        $self->last_status_code($response->code);
        $self->update;
        return 1;
    }
    elsif ($response) {
        $self->last_status_code($response->code);
    }
    else {
        $self->last_status_code(998);
        Wing->log->error('Could not post to webhook '.$self->id.' because we did not get a response object, probably URL related.');
    }
    $self->error_count($self->error_count+1);
    $self->failures_since_last_success($self->failures_since_last_success+1);
    $self->update;
    return 0;
}

sub notify_about_failures {
    my ($self, $payload, $notify_after, $stop_retry_after, $unsubscribe_after) = @_;
    eval { 
        $self->user->send_templated_email('generic',{
            subject => 'Web hook failing',
            message => 'Your web hook with id '.$self->id.' is failing to post to '.$self->callback_uri." after $notify_after attempts. If it is still failing after $stop_retry_after attempts we will not retry failed attempts. If it is still failing after $unsubscribe_after attempts this web hook will automatically unsubscribe. The payload for this most recent attempt is as follows: \n\n".to_json($payload),
        });
    };
    if ($@) {
        Wing->log->error('Could not send webhook '.$self->id.' failure notification, because: '.$@);
    }
}


1;
