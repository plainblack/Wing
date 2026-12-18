# this gets included into Wing::Rest and Wing::Web to avoid duplcation of code

=head1 NAME

Wing::Dancer - A mixin of Dancer utilities.

=head1 DESCRIPTION

These subroutines get included into L<Wing::Rest> and L<Wing::Web>. These subs are shared between the two do avoid duplication of code.

=cut

use Wing;
use Data::GUID;
use Wing::RequestSecurity;
use Wing::SSO;
use URI;

set server_tokens   => 0;

=head1 SUBROUTINES

=head2 client_ip()

Returns the C<X-Real-IP> header, or C<remote_address> when it is missing or
empty. Registered as a Dancer keyword in both L<Wing::Rest> and L<Wing::Web>.

The header must hold one address set by a trusted proxy. The generated nginx
template sends its C<$remote_addr>, which the realip module resolves through the
load balancers listed with C<set_real_ip_from>. This helper does not
authenticate the header, so applications must block direct access.

=cut

register client_ip => sub {
    my $header = request->env->{HTTP_X_REAL_IP};
    return length $header ? $header : request->remote_address;
};

=head2 string_param(name)

Returns the named request param. Throws 442 when it is a list or an object, so
the value is safe to use as one value in a query.

Registered as a Dancer keyword.

=cut

sub is_nested { my $type = ref shift; return $type eq 'HASH' || $type eq 'ARRAY' }

register string_param => sub {
    my ($name) = @_;
    my $value = params->{$name};
    ouch 442, "The $name parameter must be a single value, not a list or an object.", $name if is_nested($value);
    return $value;
};

=head2 string_list_param(name)

Returns the named request param. Throws 442 unless it is one value or a list of
plain values.

Registered as a Dancer keyword.

=cut

sub refuse_nested {
    my ($name, $value) = @_;
    if (grep { is_nested($_) } ref $value eq 'ARRAY' ? @$value : $value) {
        ouch 442, "The $name parameter must be a value or a list of plain values, not an object or a nested list.", $name;
    }
    return $value;
}

register string_list_param => sub {
    my ($name) = @_;
    return refuse_nested($name, params->{$name});
};

=head2 allow_nested_params(method, pattern)

Lets one route take objects and nested lists in its params, which the before
hook below otherwise refuses with 442. Name the route's method and its full
path pattern as declared, such as C<< allow_nested_params(post => '/stripe/webhook') >>.
Use it only for routes that read C<request-E<gt>body> themselves and never put
a param in a query.

Registered as a Dancer keyword.

=cut

my %nested_params_routes;

register allow_nested_params => sub {
    my ($method, $pattern) = @_;
    $nested_params_routes{lc($method).' '.$pattern} = 1;
};

# SQL::Abstract writes a hash key in a query value into the SQL as an operator, so no request may carry one.
hook before => sub {
    my ($route) = @_;
    return if $route && $nested_params_routes{$route->method.' '.$route->pattern};
    # Route params come from the path, and a megasplat is a list of lists by design.
    my %params = (params('query'), params('body'));
    refuse_nested($_, $params{$_}) for keys %params;
};

=head2 find_tenant_site()

When Wing is running in multi-tenant mode, this subroutine can be used to look up a site record. See L<Wing::Role::Result::Site> for details.  If a site record is found, it will set the Dancer variable C<is_tenant>.

=cut

sub find_tenant_site {
    my $domain = Wing->config->get('tenants/domain');
    var is_tenant => 0;
    return undef unless $domain;
    my $hostname = request->env->{HTTP_HOST};
    my $search = {trashed => 0};
    if ($hostname =~ m/^(.*)\.\Q$domain\E$/) {
        $search->{-or} = [ { shortname => $1 }, {hostname => $hostname} ];
    }
    else {
        $search->{hostname} = $hostname;
    }
    my $tenant = Wing->db->resultset('Site')->search($search,{rows => 1})->single;
    var is_tenant => defined $tenant ? 1 : 0;
    return $tenant;
}

=head2 site_db()

In multi-tenant mode, this returns the a reference to the database for the current site. Otherwise it returns Wing->db.

Registered as a Dancer keyword.

=cut

register site_db => sub {
    if (exists vars->{wing_site_db} && defined vars->{wing_site_db}) {
        return vars->{wing_site_db};
    }
    my $domain = Wing->config->get('tenants/domain');
    my $tenant = find_tenant_site();
    if (vars->{is_tenant}) {
        site( $tenant );
        var wing_site_db => $tenant->connect_to_database;
        return vars->{wing_site_db};
    }
    return Wing->db;
};


hook after => sub {
    if (exists vars->{wing_site_db} && defined vars->{wing_site_db}) { # we only need to disconnect if this is a tenant site
        vars->{wing_site_db}->storage->disconnect;
    }
};

=head2 site()

Returns a site record. This is the value of find_tenant_site(), except calling through this is cached, and therefore faster.

Registered as a Dancer keyword.

=cut

register site => sub {
    my ($site) = @_;
    if ($site) {
        var wing_site => $site;
    }
    elsif (!exists vars->{wing_site} || !defined vars->{wing_site}) {
        $site = find_tenant_site();
        var wing_site => $site;
    }
    return vars->{wing_site};
};

=head2 fetch_object(class, id)

Returns a Wing object of the specified type.

Registered as a Dancer keyword.

=over

=item class

Required. The class name of the object you wish to fetch.

=item id

Optional. The id of the object you wish to fetch. Defaults to pulling the id from Dancer C<params>.

=back

=cut

register fetch_object => sub {
    my ($type, $id) = @_;
    $id ||= string_param('id');
    ouch(404, 'No id specified for '.$type) unless $id;
    my $object = site_db()->resultset($type)->find($id);
    ouch(404, $type.' '.$id.' not found.') unless defined $object;
    return $object;
};

=head2 format_list(result_set, options)

Formats a result set as a hash reference for exposing to web/rest.

Registered as a Dancer keyword.

B<See Also:> C<format_list> in L<Wing::DB::ResultSet>.

=over

=item result_set

A result set to format.

=item options

A hash of formatting options.

=over

=item current_user

A reference to a User object. Looked up via C<get_user_by_session_id> only
when omitted. Explicit C<undef> preserves an anonymous context.

=item page_number

Defaults to C<params> _page_number, or 1 if not specified.

=item items_per_page

A number between 1 and 100. Defaults to C<params> _items_per_page or 25 if not specified.

=item max_items

Arbitrarily limit the number of items in a result set.

=item include

An array reference of arbitrary things to include in your class's describe method.

=item include_admin

If you want to force the items in the formatted list to include admin fields. Will be included automatically if the C<current_user> is an admin.

=item include_private

If you want to force the items in the formatted list to include private fields.

=item include_related_objects

If you want to force the items in the formatted list to include related objects set to 1. If you want to include specific objects then pass an array reference of the relationship names of those objects.

=item include_relationships

If you want to force the items in the formatted list to include relationships.

=item include_options

If you want to force the items in the formatted list to include field options.

=item order_by

The field to order by. Defaults to whatever order C<result_set> would normally have, and that default can be overridden by C<params> _order_by. This can also be an array reference if you want to order by multiple fields. You can also use related objects to sort by specifying a related object name and a dot before the field name like C<related.field>.

=item sort_order

Must be C<asc> or C<desc>. Defaults to whatever sorder order C<result_set> would normally have, and that default can be overridden by C<params> _sort_order. If C<order_by> isn't specified then this is ignored.

=item object_options

If you need to pass additional object-specific options to the object, pass them in here. Is a hash reference.

=back

=back

=cut

register format_list => sub {
    my ($result_set, %options) = @_;
    my $order_by = $options{order_by} || string_list_param('_order_by');
    my $sort_order = $options{sort_order} || string_param('_sort_order');
    my $include = string_list_param('_include');
    if (defined $include) {
        if (ref $include ne 'ARRAY') {
            $include = [$include];
        }
    }
    my $include_related_objects = string_list_param('_include_related_objects');
    return $result_set->format_list(
        order_by                => $order_by,
        sort_order              => $sort_order,
        page_number             => $options{page_number} || string_param('_page_number'),
        items_per_page          => $options{items_per_page} || string_param('_items_per_page'),
        max_items               => $options{max_items} || string_param('_max_items'),
        include_relationships   => $options{include_relationships} || string_param('_include_relationships'),
        include_related_objects => $options{include_related_objects} || $include_related_objects,
        include                 => $options{include} || $include,
        include_options         => $options{include_options} || string_param('_include_options'),
        include_admin           => $options{include_admin},
        include_private         => $options{include_private},
        object_options          => $options{object_options},
        tracer                  => get_tracer(),
        current_user            => exists $options{current_user}
            ? $options{current_user} : scalar eval { get_user_by_session_id() },
	ip_address 		=> client_ip(),
    );
};


=head2 describe ( object, options )

Returns the description of the object by calling it's C<describe> method. However, it also gracefully handles all the extra modifiers such as _include_relationships and displaying private information if the user owns the object.

=over

=item object

The object you wish to describe.

=item options

=over

=item current_user

Optional. Looked up only when omitted. Explicit C<undef> preserves an anonymous
context even when the request carries a session.

=item include_admin

If you want to force the items in the description to include admin fields.

=item include_private

If you want to force the items in the description to include private fields.  By default, if user is logged in
and can view the object, then the private fields are included.

=item include_related_objects

Can either be a 1 or an array reference. If you want to force the items in the description to include related objects.

=item include_relationships

If you want to force the items in the description to include relationships.

=item include_options

If you want to force the items in the description to include field options.

=item include

Must be an array reference. If you want to trigger something custom to be included in the output of your object, this is where you do it. Then in your class's describe method you'll include the custom thing.

=item object_options

If you need to pass additional object-specific options to the object, pass them in here. Is a hash reference.

=back

=back

=cut

register describe => sub {
    my ($object, %options) = @_;
    unless (defined $object) {
        my ($package, $file, $line) = caller;
        ouch 440, 'No object to describe in '.$package.' line '.$line.'.';
    }
    my $current_user = exists $options{current_user}
        ? $options{current_user} : eval { get_user_by_session_id() };
    my $include = param('_include');
    if (defined $include) {
        if (ref $include ne 'ARRAY') {
            $include = [$include];
        }
    }
    my $include_related_objects = param('_include_related_objects');
    if (defined $include_related_objects) {
        if (ref $include_related_objects ne 'ARRAY' && $include_related_objects !~ m/^\d$/) {
            $include_related_objects = [$include_related_objects];
        }
    }
    return $object->describe(
        %{ (exists $options{object_options} ? $options{object_options} : {}) },
        include_private         => $options{include_private} || (eval { $object->can_view($current_user) }) ? 1 : 0,
        include_admin           => $options{include_admin} || (eval { defined $current_user && $current_user->is_admin }) ? 1 : 0,
        include_relationships   => $options{include_relationships} || param('_include_relationships'),
        include                 => $options{include} || $include,
        include_options         => $options{include_options} || param('_include_options'),
        include_related_objects => $options{include_related_objects} || $include_related_objects,
        current_user            => $current_user,
        tracer                  => $options{tracer} || get_tracer() || undef,  ##workaround for empty array
	ip_address 		=> client_ip(),
    );
};

=head2 get_tracer()

Returns a tracer id. Tracers are used to track users when no user session is present.

Registered as a Dancer keyword.

=cut

register get_tracer => sub {
    my $cookie = cookies->{tracer};
    if (defined $cookie) {
        return $cookie->value;
    }
    return undef;
};

=head2 expanded_params()

Does the same thing as Dancer C<params> but also added a few new automatic keys: C<tracer>, C<ipaddress>, C<useragent>

Registered as a Dancer keyword.

=cut

register expanded_params => sub {
    my %params = params;
    $params{tracer} = get_tracer();
    $params{ipaddress} = client_ip();
    $params{useragent} = request->user_agent;
    return \%params
};

=head2 track_user()

Attempt to track users by setting a cookie, without requiring the user to log in.

=cut

register track_user => sub {
    my $cookie = cookies->{tracer};
    my $tracer;
    if (defined $cookie) {
        $tracer = $cookie->value;
    }
    else {
        $tracer = Data::GUID->new->as_string;
        set_cookie tracer       => $tracer,
            expires             => '+5y',
            http_only           => 0,
            path                => '/';
    }
    return ($tracer, eval{get_user_by_session_id()});
};

=head2 bind_sso_to_browser(sso)

Ties a L<Wing::SSO> token to this browser with a secret C<sso_browser> cookie, so only a login in this browser can claim it.

=cut

register bind_sso_to_browser => sub {
    my ($sso) = @_;
    my $cookie = cookies->{sso_browser};
    $sso->browser(defined $cookie && $cookie->value ? $cookie->value : Data::GUID->new->as_string);
    $sso->store;
    set_cookie sso_browser => $sso->browser, http_only => 1, path => '/',
        same_site => 'Lax', secure => request->secure;
};

=head2 refuse_foreign_sso()

Throws 401 when the request carries an C<sso_id> that was not bound to this browser by C<bind_sso_to_browser>.

=cut

register refuse_foreign_sso => sub {
    return unless params->{sso_id};
    my $cookie = cookies->{sso_browser};
    my $sso = Wing::SSO->new(id => params->{sso_id}, db => site_db());
    unless (defined $cookie && defined $sso->browser && $sso->browser eq $cookie->value) {
        ouch 401, 'This sign in request was not started in this browser. Go back to the app and sign in again.';
    }
};

=head2 local_redirect_path(value, [default])

Returns C<value> only if it is a single non-reference string pointing to a safe
local absolute path (starts with a single C</> not followed by C</> or C<\>, and
contains no control characters, spaces, or backslashes, and no percent-encoded
control characters). Otherwise returns C<default> (which defaults to C</>).

=cut

sub Wing::Dancer::local_redirect_path {
    my ($value, $default) = @_;
    $default = '/' unless defined $default;
    return $default if !defined $value || ref $value;
    return $value if $value =~ m{\A/(?![/\\])[^\x00-\x20\x7f\\]*\z} && $value !~ m{%(?:[01][0-9a-f]|7f)}i;
    return $default;
}

register local_redirect_path => \&Wing::Dancer::local_redirect_path;

=head2 local_redirect_uri(value, [default])

Returns the absolute URL on this site for C<local_redirect_path(value, default)>,
with non-ASCII characters escaped as UTF-8. Pass it to C<redirect>: Dancer
unescapes a relative path, which would change the checked return path.

=cut

sub Wing::Dancer::local_redirect_uri {
    my $path = Wing::Dancer::local_redirect_path(@_);
    utf8::encode($path);
    return URI->new(request->uri_base.$path)->as_string;
}

register login => sub {
    my ($user) = @_;
    refuse_foreign_sso();
    my $session = $user->start_session({ api_key_id => Wing->config->get('default_api_key'), ip_address => client_ip() });
    set_cookie session_id   => $session->id,
                Wing::RequestSecurity::session_cookie_options(request, '/');
    if (params->{sso_id}) {
        my $sso = Wing::SSO->new(id => params->{sso_id}, db => site_db());
        Wing::SSO::verify_api_key_owner($sso->api_key);
        $sso->user_id($user->id);
        $sso->store;
        if ($sso->has_requested_permissions) {
            return redirect $sso->consent->redirect;
        }
        else {
            return redirect '/sso/authorize?sso_id='.$sso->id;
        }
    }
    my $uri = params->{redirect_after};
    my $cookie = cookies->{redirect_after};
    if (!$uri && defined $cookie && $cookie->value) {
        $uri = $cookie->value;
    }
    return redirect Wing::Dancer::local_redirect_uri($uri, '/account');
};
