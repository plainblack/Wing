package Wing;

=head1 NAME

Wing - A restful web service toolkit.

=head1 DESCRIPTION

Wing master object, providing several utility functions.

=head1 SYNOPSIS

 use Wing;

 my $db = Wing->db;
 my $cache = Wing->cache;

=head1 SUBROUTINES

These subroutines are available from this package:

=cut

use Wing::Perl;
use Config::JSON;
use CHI;
use Ouch;
use Scalar::Util qw(blessed);
use Log::Log4perl;
use IO::File;
use Email::Sender::Simple;
use Email::MIME::Kit;
use Email::Sender::Transport::SMTP;
use DateTime::Format::MySQL;

## singletons

# config file
die "'WING_CONFIG' environment variable has not been set" unless exists $ENV{WING_CONFIG};
die "'WING_CONFIG' environment variable does not point to a config file" unless -f $ENV{WING_CONFIG};
my $_config = Config::JSON->new($ENV{WING_CONFIG});

=head2 config

Return a copy of the Wing config file for this project as a L<Config::JSON> object.

=cut

sub config {
    return $_config;
}

# log
die "'log4perl_config' directive missing from config file" unless $_config->get('log4perl_config');
Log::Log4perl->init($_config->get('log4perl_config'));

=head2 log

Return a copy of the Wing logger for this project as a L<Log::Log4perl> object.

=cut

sub log {
    my $class = shift;
    my $module = shift || 'Wing';
    return Log::Log4perl->get_logger($module);
}

# DBIx::Class
die "'app_namespace' directive missing from config file" unless $_config->get('app_namespace');
die "'db' directive missing from config file" unless $_config->get('db');
my $class = $_config->get('app_namespace') . '::DB';
eval " require $class; import $class; ";
die $@ if $@;
my $_db = $class->connect(@{$_config->get('db')});
if ($_config->get('dbic_trace')) {
    $_db->storage->debug(1);
    $_db->storage->debugfh(IO::File->new($_config->get('dbic_trace'), 'w'));
}


=head2 db

Return a copy of a database handle for this object as a L<DBIx::Class> object

=cut

sub db {
    return $_db;
}

# load site DBIx::Class namespace
my $site_namespace = $_config->get('tenants/namespace');
if (defined $site_namespace) {
    my $class = $site_namespace. '::DB';
    eval " require $class; import $class; ";
}


=head2 tenant ( shortname )

=over

=item shortname

The name of the tenant site. Example: B<name>.domain.com

=back

=cut

sub tenant {
    my ($class, $name) = @_;
    return Wing->db->resultset('Site')->search({shortname => $name},{rows => 1})->single;
}

=head2 tenant_db( shortname )

Return a database handle for a tenant database as a L<DBIx::Class> object.

=over

=item shortname

The name of the tenant site. Example: B<name>.domain.com

=back

=cut

sub tenant_db {
    my ($class, $name) = @_;
    return $class->tenant($name)->connect_to_database;
}

=head2 stash

Returns an object that let's you set variables that will last only the duration of a request (in a request based environment)

=head3 get(name)

Get a variable by name.

=head3 set(name,value)

Set a value by name. The value can even be complete data structures and objects since stash variables are never serialized and only last the request.

=head3 reset()

Destroys all stash variables.

=cut

{
    package Wing::Stash;
    our $stash = {};

    sub new {
        my $class = shift;
        return bless { stash => {} }, $class;
    }

    sub get {
        return $_[0]->{stash}{$_[1]};
    }

    sub set {
        $_[0]->{stash}{$_[1]} = $_[2]; 
        return $_[2];
    }

    sub reset {
        $_[0]->{stash} = {};
    }
}

my $_stash = Wing::Stash->new;
sub stash {
    return $_stash;
}


# cache
die "'cache' directive missing from config file" unless $_config->get('cache');
my $_cachelog = $_config->get('cachelog');
my $_cachelog_skip = $_config->get('cachelog_skip') // [];
{
    package Wing::Cache;
    use JSON;
    use Digest::SHA qw(sha256_hex);
    use Encode ();
    sub new {
        my $class = shift;
        return bless {
            chi     => CHI->new(%{$_config->get('cache')}),
            cachelog_rs => $_cachelog eq 'db' ? Wing->db->resultset('CacheLog') : undef,
        };
    }
    sub log {
        my ($self, $action, $key, $value) = @_;
        return unless defined $_cachelog;
        # These keys or values hold reset and confirmation tokens, session ids, password hashes or SSO tokens.
        return if $key =~ /\A(?:password_reset|2factor-|session-|user-data-|sso|facebook-signup-)|_is_human\z/;
        return if grep { index($key, $_) == 0 } @$_cachelog_skip;
        my $out = $value;
        if (ref $out eq 'HASH' || ref $out eq 'ARRAY') {
            $out = to_json($out, {canonical => 1});
        }
        if ($_cachelog eq 'db') {
            $self->{cachelog_rs}->new({
                action      => $action,
                name        => $key,
                value       => $out,
                process_id  => $$,
            })->insert();
        }
        elsif ($_cachelog eq 'log') {
            Wing->log->info(sprintf('CACHE: %s %s = "%s" via %s', $action, $key, $out, $$));
        }
    }
    ##Pass through all other CHI methods to the internal CHI object
    sub AUTOLOAD {
        our $AUTOLOAD;
        my $self = shift;
        my $name = (split /::/, $AUTOLOAD)[-1];
        return if $name eq 'DESTROY';
        return $self->{chi}->$name(@_);
    }
    sub get {
        my $self = shift;
        my $value = $self->{chi}->get(@_);
        $self->log('get',$_[0],$value) if defined $_cachelog;
        return $value;
    }
    sub set {
        my $self = shift;
        $self->log('set',$_[0],$_[1]) if defined $_cachelog;
        return $self->{chi}->set(@_);
    }
    sub remove {
        my $self = shift;
        $self->log('remove',$_[0]) if defined $_cachelog;
        return $self->{chi}->remove(@_);
    }
    sub take_authentication_slot {
        my ($self, $scope, $limit, $lifetime) = @_;
        die "Configure the Wing cache driver as Memcached::Fast for authentication limits.\n"
            unless $self->{chi}->isa('CHI::Driver::Memcached::Fast');
        my $memcached = $self->{chi}->memd;
        my $key = 'wing-authentication:'.sha256_hex(Encode::encode_utf8($scope));
        for (1 .. 2) {
            my $added = $memcached->add($key, 1, $lifetime);
            last unless defined $added;
            return 1 if $added;
            return 0 if $limit == 1;
            my $count = $memcached->incr($key);
            last unless defined $count;
            return $count <= $limit if $count;
        }
        die "Wing could not update an authentication limit in Memcached. Check the cache connection.\n";
    }
    sub release_authentication_slot {
        my ($self, $scope) = @_;
        return $self->{chi}->memd->delete('wing-authentication:'.sha256_hex(Encode::encode_utf8($scope)));
    }
    sub flush {
        my $self = shift;
        if (ref($self->{chi}) =~ m/Memcached::Fast/) {
            $self->{chi}->memd->flush_all;
        }
        elsif (ref($self->{chi}) =~ m/FastMmap/) {
            $self->{chi}->fm_cache->clear;
        }
        else {
            warn "Don't know how to flush this cache type: ".ref $self->{chi};
        }
    }
}

##Not using a pre-fork shared cache object due to this URL:
## https://stackoverflow.com/questions/23358787/memcache-get-returns-wrong-object-celery-django

=head2 cache

Return a CHI cache object for this process.

=cut

sub cache {
    return Wing::Cache->new;
}

## utility methods

=head2 to_mysql

Format a DateTime object as an mysql date

=cut

sub to_mysql {
    my ($class, $date) = @_;
    $date ||= DateTime->now;
    return DateTime::Format::MySQL->format_datetime($date);
}

=head2 from_mysql

Format an mysql date as DateTime

=cut

sub from_mysql {
    my ($class, $date) = @_;
    my $dt = DateTime::Format::MySQL->new->parse_datetime($date);
    $dt->set_time_zone('UTC');
    return $dt;
}

=head2 send_templated_email ($class, $template, $params, $options)

This is a class method for sending out a templated email.  It is a
light wrapper around L<Email::MIME::Kit>.  If an error
occurs during the sending of any email it will throw an exception: Ouch 442
when the SMTP server permanently refuses the recipients or the To header holds
no parseable address, otherwise Ouch 504.

If the environment variable C<WING_NO_EMAIL> is set to 1, then this method
will return without doing anything.

If the config directive C<email_override> is set to an email address, that email
address will receive all email rather than the original recipient. CC and BCC
will still go to intended targets.

=head3 $template

The name of a template to use for building the email.  This should be a directory
in the mkits directory for the project.

=head3 $params

A hashref of parameters to send to L<Email::MIME::Kit>'s assemble method, called on
a newly created object.  Please see the docs for the module for which params are
available.

=head3 $options

A hashref of options for changing the behavior of this method

=head4 bcc

If this option exists, then a copy of the email will be sent to the value of
the option.

=head4 wingman

Boolean. If this option is true the email will be sent in the background via L<Wingman> instead of immediately.

B<NOTE:> To use this feature you must have a C<wingman> section in your config file configured properly, and a live C<beanstalkd> server.

=head4 wingman_job_options

Hash reference. See L<Wingman/put> for details.

B<NOTE:> C<ttr> defaults to 60. C<priority> defaults to 1500.

=cut

sub send_templated_email {
    my ($class, $template, $params, $options) = @_;
    if ($ENV{WING_NO_EMAIL}) {
        Wing->log->info('Skipping sending email '.$template.' due to WING_NO_EMAIL environment variable.');
        return;
    }
    my $result;
    if ($options->{wingman}) {
        delete $options->{wingman};
        my $job_options = $options->{wingman_job_options} || { ttr => 60, priority => 1500 };
        delete $options->{wingman_job_options};
        unless (defined $job_options->{ttr}) {
            $job_options->{ttr} = 60;
        }
        unless (defined $job_options->{priority}) {
            $job_options->{priority} = 1500;
        }
        Wingman->new->put('SendTemplatedEmail',{
            template    => $template,
            params      => $params,
            options     => $options,
        }, $job_options);
    }
    else {
        $params->{sitename} = $_config->get('sitename');
        my $email = Email::MIME::Kit
            ->new({ source => $_config->get('mkits').$template.'.mkit' })
            ->assemble($params);
        my $transport = Email::Sender::Transport::SMTP->new($_config->get('smtp'));
        eval {
            my @send = (
                $email,
                { transport => $transport }
                );
            if ($_config->get('email_override')) {
                $send[1]->{to} = $_config->get('email_override');
            }
            $result = Email::Sender::Simple->send(@send);
            unless ($_config->get('email_override')) {
                if ($options->{bcc}) {
                    $send[1]->{to} = $options->{bcc};
                    Email::Sender::Simple->send(@send);
                }
            }
        };
        if (hug) {
            my $failure = $@;
            my $error = 'Password reset email delivery failed.';
            if ($template ne 'reset_password') {
                $error = bleep;
                __PACKAGE__->log->fatal('Email Problem: '.$error);
                $error =~ s/(.*?)\s+Trace begun.*/$1/gms;
            }
            # A 5xx refusal at RCPT names its recipients, and "no recipients" means no To address could be parsed; both will be refused again.
            my $permanent = blessed($failure) && $failure->isa('Email::Sender::Failure::Permanent');
            my @rejected = $permanent ? $failure->recipients : ();
            ouch 442, 'Email address rejected: '.$error, 'email' if @rejected || ($permanent && $failure->message eq 'no recipients');
            ouch 504, 'Could not send email: '.$error;
        }
    }
    return $result;
}


1;
