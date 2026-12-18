package Wing::Role::Result::APIKey;

use Wing::Perl;
use Ouch;
use Moose::Role;
with 'Wing::Role::Result::Field';
with 'Wing::Role::Result::UserControlled';
with 'Wing::Role::Result::Child';
use Crypt::PRNG ();

=head1 NAME

Wing::Role::Result::APIKey - The basis of Wing API service keys.

=head1 SYNOPSIS

 with 'Wing::Role::Result::APIKey';

=head1 DESCRIPTION

This is a foundational role for the required APIKey class. API Keys are used in Wing to grant access to third-party applications.

=head1 REQUIREMENTS

All Wing Apps need to have a class called AppName::DB::Result::APIKey that uses this role as a starting point.

=head1 ADDS

=head2 Fields

=over

=item name

The name of the application, person, or service that will be using this key.

=item uri

An optional URL of the application, person, or service using the key.

=item reason

The reason this key was created.

=item private_key

The private side of this key which can be used as an encryption key or a password.

=back

=head2 Children

=over

=item permissions

A relationship to a L<Wing::Role::Result::APIKeyPermmission> enabled object.

=back

=cut

before wing_finalize_class => sub {
    my ($class) = @_;
    $class->wing_fields(
        name    => {
            dbic    => { data_type => 'varchar', size => 30, is_nullable => 0 },
            view    => 'public',
            edit    => 'unique',
        },
        uri                     => {
            dbic    => { data_type => 'varchar', size => 255, is_nullable => 1 },
            view    => 'public',
            edit    => 'postable',
        },
        reason                  => {
            dbic    => { data_type => 'varchar', size => 255, is_nullable => 1 },
            view    => 'private',
            edit    => 'postable',
        },
        private_key             => {
            dbic    => { data_type => 'char', size => '36', is_nullable => 1 },
            view    => 'private',
        },
    );

    my $namespace = $class;
    $namespace =~ s/^(\w+)\:.*$/$1/;
    $class->wing_child(
        permissions   => {
            view                => 'private',
            related_class       => $namespace.'::DB::Result::APIKeyPermission',
            related_id          => 'api_key_id',
        }
    );

};

around describe => sub {
    my ($orig, $self, %options) = @_;
    my $out = $orig->($self, %options);
    if ($options{include_private}) {
        $out->{edit_uri} = $self->edit_uri;
    }
    return $out;
};

after verify_creation_params => sub {
    my ($self, $params, $current_user) = @_;
    ouch 401, 'You must log in to do that.' unless defined $current_user;
    my $is_site_admin = $current_user->is_admin
        && !($current_user->has_current_session && $current_user->current_session->sso);

    if (!$is_site_admin && ($current_user->no_email || !defined $current_user->email || !length $current_user->email || $current_user->email !~ /\@/)) {
        ouch 442, 'You must have a valid, deliverable email address on your account before creating an API key. Please update and verify your email address in your account settings.', 'email';
    }

    unless ($current_user->has_secondary_auth_token) {
        ouch 450, 'Please confirm your email before creating an API key. You are still signed in. Open your account settings to get a confirmation email, then click the button in the newest email within 30 minutes.', 'secondary_authentication';
    }

    unless ($is_site_admin) {
        my $max = Wing->config->get('api_keys/max_per_user');
        $max = 10 unless defined $max && $max =~ /\A\d+\z/;
        if ($max > 0) {
            my $count = $self->result_source->resultset->search({ user_id => $current_user->id })->count;
            if ($count >= $max) {
                ouch 442, "You have reached the maximum number of API keys allowed ($max).", 'api_key';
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
            ouch 442, "You have reached the maximum number of API keys allowed ($max).", 'api_key';
        }
        return $orig->($self, @args);
    });
};

before insert => sub {
    my $self = shift;
    $self->private_key(Crypt::PRNG::random_string(36));
};

sub edit_uri {
    my $self = shift;
    return '/account/apikeys/'.$self->id;
}

1;
