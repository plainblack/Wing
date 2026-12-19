package Wing::Rest;

use strict;
use warnings;
use Ouch;
use Dancer ':syntax';
use Dancer::Plugin;
no warnings 'experimental::smartmatch';
use Wing::Util qw(trigram_match_against is_in);


set serializer => 'JSON';

require Wing::Dancer;

register get_session => sub {
    my (%options) = @_;
    my $session_id = $options{session_id} || params->{session_id};
    my $cookie = cookies->{session_id};
    if (!defined $session_id && defined $cookie) {
        $session_id = $cookie->value;
    }
    unless (defined $session_id) {
        ouch 441, 'session_id is required', 'session_id';
    }
    # Reload a passed session from the cache so ending it elsewhere is seen.
    $session_id = $session_id->id if ref $session_id eq 'Wing::Session';
    my $session = Wing::Session->new( id => $session_id, db => site_db() );
    # Ended sessions get 401 before the permission check, which must still precede renewal.
    if ($session->user_id && $session->is_valid) {
        $session->check_permissions($options{permissions});
        return $session if $session->extend;
    }
    ouch 401, 'You must log in to do that.', $session_id;
};

register get_user_by_session_id => sub {
    my $session = get_session(@_);
    my $user = $session->user;
    if (defined $user) {
        my $max = Wing->config->get('rpc_limit') || 30;
        if ($user->rpc_count > $max) {
            ouch 452, 'Slow down! You are only allowed to make ('.$max.') requests per minute to the server.', $max;
        }
        return $user;
    }
    ouch 401, 'You must log in to do that.', $session->id;
};

register get_admin_by_session_id => sub {
    my $user = get_user_by_session_id(@_);
    # No API key permission grants admin rights, so admin web services need a site session.
    ouch 450, 'Log in with a site session to use admin web services.' if $user->current_session->sso;
    return $user->verify_is_admin;
};

register generate_delete => sub {
    my ($wing_object_type, %options) = @_;
    my $object_url = lc($wing_object_type);
    del '/api/'.$object_url.'/:id'  => sub {
        my $current_user = exists $options{permissions}
            ? get_user_by_session_id(permissions => $options{permissions})
            : eval { get_user_by_session_id() };
        my $db_class_name = %options && exists $options{db_class_name} ? $options{db_class_name} : $wing_object_type; # creates alias for migrating from old APIs to new
        my $object = fetch_object($db_class_name);
        $object->can_delete($current_user, get_tracer());
        if (defined $options{extra_processing}) {
            $options{extra_processing}->($object, $current_user);
        }
        $object->delete;
        return $object->describe_delete;
    };
};

register generate_update => sub {
    my ($wing_object_type, %options) = @_;
    my $object_url = lc($wing_object_type);
    put '/api/'.$object_url.'/:id'  => sub {
        my $current_user = exists $options{permissions}
            ? get_user_by_session_id(permissions => $options{permissions})
            : eval { get_user_by_session_id() };
        my $db_class_name = %options && exists $options{db_class_name} ? $options{db_class_name} : $wing_object_type; # creates alias for migrating from old APIs to new
        my $object = fetch_object($db_class_name);
        $object->verify_posted_params(expanded_params($current_user), $current_user, get_tracer());
        if (defined $options{extra_processing}) {
            $options{extra_processing}->($object, $current_user);
        }
        $object->update;
        return describe($object, current_user => $current_user);
    };
};

register generate_create => sub {
    my ($wing_object_type, %options) = @_;
    my $object_url = lc($wing_object_type);
    post '/api/'.$object_url => sub {
        my $current_user = exists $options{permissions}
            ? get_user_by_session_id(permissions => $options{permissions})
            : eval { get_user_by_session_id() };
        my $db_class_name = %options && exists $options{db_class_name} ? $options{db_class_name} : $wing_object_type; # creates alias for migrating from old APIs to new
        my $object = site_db()->resultset($db_class_name)->new({});
        my $params = expanded_params($current_user);
        if ($db_class_name ne $wing_object_type) { # provides an identity for migrating old APIs in case that is needed
            $params->{identity} = $wing_object_type;  
        }
        $object->verify_creation_params($params, $current_user);
        $object->verify_posted_params($params, $current_user, get_tracer());
        unless ($object->can_create($current_user)) {
            ouch 450, 'Insufficient privileges to create '.$object->wing_object_name.'.';
        }
        if (defined $options{extra_processing}) {
            $options{extra_processing}->($object, $current_user);
        }
        $object->insert;
        return describe($object, current_user => $current_user);
    };
};

register generate_read => sub {
    my ($wing_object_type, %options) = @_;
    my $object_url = lc($wing_object_type);
    get '/api/'.$object_url.'/:id' => sub {
        my $current_user = eval { get_user_by_session_id(permissions => $options{permissions}) };
        die $@ if $@ && !kiss(441) && !kiss(401) && !kiss(450);
        my $db_class_name = %options && exists $options{db_class_name} ? $options{db_class_name} : $wing_object_type; # creates alias for migrating from old APIs to new
        my $object = fetch_object($db_class_name);
        ##No object level permission checking here.  Wing objects are public, and only fields
        ##have permissions for reading.
        return describe($object, current_user => $current_user);
    };
};

register generate_options => sub {
    my ($wing_object_type, %options) = @_;
    my $object_url = lc($wing_object_type);
    get '/api/'.$object_url.'/_options' => sub {
        my $current_user = eval { get_user_by_session_id(permissions => $options{permissions}) };
        die $@ if $@ && !kiss(441) && !kiss(401) && !kiss(450);
        my $db_class_name = %options && exists $options{db_class_name} ? $options{db_class_name} : $wing_object_type; # creates alias for migrating from old APIs to new
        return site_db()->resultset($db_class_name)->new({})->field_options(
            include_relationships   => params->{_include_relationships},
            include_options         => params->{_include_options},
            include_related_objects => params->{_include_related_objects},
            current_user            => $current_user,
        );
    };
};

register generate_crud => sub {
    my ($wing_object_type, %options) = @_;
    generate_options($wing_object_type, %options);
    generate_read($wing_object_type, %options);
    generate_update($wing_object_type, %options);
    generate_delete($wing_object_type, %options);
    generate_create($wing_object_type, %options);
};

register generate_relationship => sub {
    my ($wing_object_type, $relationship_name, %options) = @_;
    my $object_url = lc($wing_object_type);
    get '/api/'.$object_url.'/:id/'.$relationship_name => sub {
        my $current_user = eval { get_user_by_session_id(permissions => $options{permissions}) };
        die $@ if $@ && !kiss(441) && !kiss(401) && !kiss(450);
	if (exists $options{verify_user}) {
		unless (defined $current_user) {
			ouch 401, 'User required for access.';
		}
		my $method = $options{verify_user};
		$current_user->$method();
	}
        my $db_class_name = %options && exists $options{db_class_name} ? $options{db_class_name} : $wing_object_type; # creates alias for migrating from old APIs to new
        my $object = fetch_object($db_class_name);
        # Relationship routes serve every host, but the main and tenant schemas can have different relationships.
        ouch 404, $db_class_name.' has no '.$relationship_name.' on this site.' unless $object->can($relationship_name);
        if (exists $options{check} && $options{check}) {
            unless (defined $current_user) {
                ouch 401, 'You must log in to do that.';
            }
            my $method = $options{check};
            ouch 450, 'Insufficient privileges for '.$object->wing_object_name.'.'
                unless $object->$method($current_user);
        }
        if ($options{enforce_view}) {
            my $rel_view = $object->relationship_view($relationship_name);
            if (defined $rel_view) {
                my $view = $rel_view->{view};
                my $priv = $rel_view->{check_privilege};
                if (defined $view && $view eq 'public') {
                    # publicly readable relationship
                }
                elsif (defined $view && $view eq 'private') {
                    unless (defined $current_user) {
                        ouch 401, 'You must log in to do that.';
                    }
                    unless ($priv && $object->check_privilege_method($priv, $current_user)) {
                        my $allowed = eval { $object->can_view($current_user) };
                        my $err = $@;
                        die $err if $err;
                        ouch 450, 'Insufficient privileges for '.$object->wing_object_name.'.'
                            unless $allowed;
                    }
                }
                else {
                    # admin, undefined, or unrecognized view fails closed
                    unless (defined $current_user) {
                        ouch 401, 'You must log in to do that.';
                    }
                    my $is_site_admin = $current_user->is_admin
                        && !($current_user->has_current_session && $current_user->current_session->sso);
                    unless ($is_site_admin || ($priv && $object->check_privilege_method($priv, $current_user))) {
                        ouch 450, 'Insufficient privileges for '.$object->wing_object_name.'.';
                    }
                }
            }
        }
        my $data = $object->$relationship_name();
        unless (defined $data) {
            # Dancer serializes only references, so an unset parent is wrapped here.
            header 'X-WING-SKIP-RESULT-WRAPPER' => 1;
            return { result => undef };
        }
        if (exists $options{queryable} || exists $options{fulltextquery} || exists $options{trigramquery}) {
            my @query;
            my $prefetch = param('_include_related_objects');
            if (defined $prefetch) {
                if (ref $prefetch ne 'ARRAY' && $prefetch !~ m/^\d$/) {
                    $prefetch = [$prefetch];
                }
            }
            if (ref $prefetch ne 'ARRAY') {
                $prefetch = [];
            }
            my $query = param('query');
            if (defined $query && $query ne '') {
                foreach my $name (@{$options{queryable}}) {
                    if ($name =~ m/(\w+)\.\w+/) { # skip a joined query if there is no prefetch on that query, needed when you have queriable params in a joined table like 'user.real_name'.
                        next unless is_in($1, $prefetch);
                    }
                    my $key = $name =~ m/\./ ? $name : 'me.'.$name;
                    push @query, $key => { like => '%'.$query.'%' };
                }
                if (exists $options{fulltextquery} && scalar @{$options{fulltextquery}}) {
                    my @keys = ();
                    foreach my $name (@{$options{fulltextquery}}) {
                        if ($name =~ m/(\w+)\.\w+/) { # skip a joined query if there is no prefetch on that query, needed when you have queriable params in a joined table like 'user.real_name'.
                            next unless is_in($1, $prefetch);
                        }
                        my $key = $name =~ m/\./ ? $name : 'me.'.$name;
		                push @keys, $key;
                    }
                    push @query, \['match('.join(',', @keys).') against(? in boolean mode)', $query.'*'];
                }
                if (exists $options{trigramquery} && $options{trigramquery}) {
                    push @query, trigram_match_against($query, $options{trigramquery});
                }
                my %where = ( -or => \@query );
                $data = $data->search(\%where);
            }
        }
        if (exists $options{qualifiers}) {
            my %where;
            foreach my $name (@{$options{qualifiers}}) {
                my $param = param($name);
                if (defined $param && $param ne '') {
                    my $key = $name =~ m/\./ ? $name : 'me.'.$name;
                    if ($param eq 'null') {
                        $where{$key} = undef;
                    }
                    else {
                        $param =~ m/([>=<]{0,2})(.*)/;
                        my $compare = $1;
                        my $value = $2;
                        if ($compare) {
                            $where{$key} = { $compare => $value };
                        }
                        else {
                            $where{$key} = $value;
                        }
                    }
                }
            }
            $data = $data->search(\%where);
        }
        if (exists $options{ranged}) {
	    my @query = ();
	    foreach my $name (@{$options{ranged}}) {
		my $key = $name =~ m/\./ ? $name : 'me.'.$name;
		my $start = param('_start_'.$name);	
		if (defined $start && $start ne '') {
		    push @query, {$key => { '>=' => $start }};
		}
		my $end = param('_end_'.$name);	
		if (defined $end && $end ne '') {
		    push @query, {$key => { '<=' => $end }};
		}
            }
	    my %where = ( -and => \@query );
            $data = $data->search(\%where);
	}
        if ($data->isa('DBIx::Class::ResultSet')) {
            return format_list($data, current_user => $current_user);
        }
        else {
            return describe($data, current_user => $current_user);
        }
    };
};

register generate_all_relationships => sub {
    my ($wing_object_type, %options) = @_;
    my $db_class_name = %options && exists $options{db_class_name} ? $options{db_class_name} : $wing_object_type; # creates alias for migrating from old APIs to new
    my $object_parameters = $options{object_parameters} || {};
    # Routes are set up once at load for every host, so they cover the main schema and, in multi-tenant mode, the tenant schema.
    my $tenant_schema = Wing->config->get('tenants/domain') ? Wing->config->get('tenants/namespace').'::DB' : undef;
    my @schemas = grep { $_->source_registrations->{$db_class_name} } Wing->db, $tenant_schema ? $tenant_schema->connect : ();
    die "generate_all_relationships cannot find a $db_class_name class in the main or tenant schema. Check the class name.\n" unless @schemas;
    my %seen;
    foreach my $name (grep { !$seen{$_}++ } map { @{$_->resultset($db_class_name)->new($object_parameters)->relationship_accessors} } @schemas) {
        my %rel_options;
        if (exists $options{named_options}) {
            if (exists $options{named_options}{$name}) {
                %rel_options = (%{$options{named_options}{$name}});
            }
        }
        if (exists $options{permissions}) {
            $rel_options{permissions} = $options{permissions};
        }
        if (exists $options{db_class_name}) {
            $rel_options{db_class_name} = $options{db_class_name};
        }
        if (exists $options{check} && !exists $rel_options{check}) {
            $rel_options{check} = $options{check};
        }
        if (exists $options{enforce_view} && !exists $rel_options{enforce_view}) {
            $rel_options{enforce_view} = $options{enforce_view};
        }
        generate_relationship($wing_object_type, $name, %rel_options);
    }
};

# not sure this is entirely necessary, but just want to make sure it is absolutely per request
hook before => sub {
    Wing->stash->reset();
};

hook before_serializer => sub {
    my $response = shift;
    my $content  = $response->{content};
    unless ($response->header('X-WING-SKIP-RESULT-WRAPPER')) {
    	$response->{content} = { result => $content };
    }
    return $response;
};

hook before_error_init => sub {
    my $error = shift;
    set show_errors => 1;
    if (ref $error->exception eq 'Ouch') {
        $error->{message} = {
            error   => $error->exception->hashref,
        };
        $error->{code} = $error->exception->code =~ m/^\d{3}$/ ? $error->exception->code : 500;
    }
    else {
        $error->{message} = {
            error   => {
                code    => 500,
                message => $error->message,
                data    => undef,
            }
        };
        $error->{code} = 500;
    }
    delete $error->{exception};
};

hook(
    after_serializer => sub {
        my $response = shift;
        $response->{encoded} = 1;
    }
);

register_plugin;

1;


=head1 NAME

Wing::Rest - Dancer plugin to generate Rest from Wing classes.

=head1 SYNOPSIS

 package Wing::Rest::User;

 use Wing::Perl;
 use Dancer;
 use Wing::Rest;

 generate_crud('User');
 generate_all_relationships('User');

 1;

=head1 DESCRIPTION

This L<Dancer> plugin generates restful web services from a Wing class definition. It provides a lot of nifty code-generation tools to auto-generate the web services, and also to write your own custom web services.

=head1 SUBROUTINES

=head2 get_session( options )

Unless for some reason you're only mucking around with the session and not the user, you should use C<get_user_by_session_id> instead. Will L<Ouch> a 401 if it can't find a session or the session has expired.

=over

=item options

A hash of options.

=over

=item session_id

You can pass in a session id and it will fetch the session if it exists. You can also pass in a session object here; it is reloaded by its id and checked the same way. If you don't pass in a session id, then it will try to find the session from a form parameter of session_id, and finally by looking for a session_id cookie.

=item permissions

If specified, it will check to see that the API Key using this session has this permission. If it doesn't, then we throw an exception instead of returning the session.

=back

=back

=head2 get_user_by_session_id ( options )

Does the same thing as C<get_session> except that it returns the User object associated with the session.  See C<get_session> for more information.

=head2 get_admin_by_session_id ( options )

Does the same thing as C<get_user_by_session_id> except that it refuses single sign-on sessions, since no API key permission grants admin rights, and requires the user to be an admin. Both refusals are C<450> errors.



=head2 generate_create ( object_type, options )

Generates a web service method accessible via POST that allows you to create an object of this type.

For create, update and delete, supplying C<permissions> requires an authenticated
user before model verification, object lookup on update/delete, or mutation.
Authentication and permission errors are returned unchanged. An empty array or
C<undef> requires authentication without requesting specific API permissions.
Omitting the option keeps user lookup optional so the model can allow anonymous
creation or enforce its own policy.

 generate_create('User'); # POST /api/user

=head2 generate_read ( object_type, options )

Generates a web service method accessible via GET that allows you to fetch data about this object.

Authentication is optional. C<permissions> limits authenticated field visibility;
failed authentication or permission checks produce a public anonymous description.
The anonymous context is preserved without looking up the user again. Generated
relationship reads follow the same rule for singleton and list results, while
C<verify_user> still requires an authenticated user.

 generate_read("User"); # GET /api/user/xxx

=head2 generate_update ( object_type, options )

Generates a web service method accessible via PUT that allows you to update an existing object.

 generate_update('User'); # PUT /api/user/xxx

=head2 generate_delete ( object_type, options )

Generates a web service method accessible via DELETE that allows you to delete an existing object.

 generate_delete('User'); # DELETE /api/user/xxx

=head2 generate_options ( object_type, options )

Generates a web service that returns a web service of enumerated types for fields in the objects.

 generate_options('User'); # GET /api/user/_options

=head2 generate_crud ( object_type, options )

Does C<generate_create>, C<generate_read>, C<generate_update>, C<generate_delete>, and C<generate_options> in a single call.

 generate_crud('User');
 generate_crud('Account', db_class_name => 'User', permissions => ['edit_my_account']);

Options are passed unchanged to all five generators. C<db_class_name> selects
an alternate model while URLs retain the object type. C<extra_processing> keeps
the mutation generators' callback behavior. C<permissions> requires authentication
for mutations when present, including an empty array or C<undef>; omission keeps
legacy optional lookup. Reads retain public descriptions after authentication or
permission refusal, with private visibility only for authorized users. Metadata
also retains optional authentication, with public context on authentication or
permission refusal; rate limits and unexpected errors propagate.

=head2 generate_relationship ( object_type, relationship_name, options )

 generate_relationship('User','apikeys'); # GET /api/user/xxx/apikeys

=over

=item object_type

The short version of the class name for a result. So instead of C<MyApp::DB::Result::User> you use C<User>.

=item relationship_name

The name of the relationship to generate. Must be a relationship created using L<Wing::Role::Result::Parent> or L<Wing::Role::Result::Child> or L<Wing::Role::Result::Cousin> or a relationship of your own design that conforms to one of those.

=item options

A hash reference.

=over

=item permissions

See L<Wing::Role::Result::APIKeyPermission>.

=item verify_user

The name of a method to call on a L<Wing::Role::Result::User> object to verify that a user exists. See also L<Wing::Role::Result::PrivilegeControlled>.

 generate_relationship('Vehicle', 'vehicles', { verify_user => 'verify_is_driver' });

=item queryable

An array reference of field names that be queried via wildcard search.

 generate_relationship('Vehicle', 'vehicles', { queryable => ['name','manufacturer'] });

=item qualifiers

An array reference of field names that may be used as a hard limit on a query of this relationship. For example, if the array reference includes C<public>, then there must be a field on the class named C<public> and if the query comes through as C<public = 1> then only the related objects where that is true will be returned.

You can also do other comparison types such as >, >=, <, <=, or <> by prepending the operator on the value like this:

 ?start_date=>=2016-01-07 15:30:00

The first equal sign is the assignment operator and will be processed out. The reminader reads where C<start_date> is greater than or equal to C<2016-01-07 15:30:00>.

 generate_relationship('Vehicle', 'vehicles', { qualifiers => ['model_year','preowned'] });

=back

=back

=head2 generate_all_relationships ( object_type, options )

 generate_all_relationships('User'); # GET /api/user/xxx/yyy

=over

=item object_type

The short version of the class name for a result. So instead of C<MyApp::DB::Result::User> you use C<User>.

=item options

A hash reference of options.

=over

=item named_options

A hash reference containing the options to pass to C<generate_relationship>.

=item permissions

See L<Wing::Role::Result::APIKeyPermission>.

=bacl

=back

where C<yyy> is any relationship defined using L<Wing::Role::Result::Parent> or L<Wing::Role::Result::Child>.

=head1 SEE ALSO

The subroutines from L<Wing::Dancer> are also imported into here. You should also look at L<Wing::RestUsage> for the output that will be generated by these methods.

=cut
