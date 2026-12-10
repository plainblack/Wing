package Wing::DB::ResultSet;

use Moose;
extends 'DBIx::Class::ResultSet';
use Ouch;
use POSIX qw/ceil/;
use Wing;
use Wing::Util qw/is_in/;
no warnings 'experimental::smartmatch';

sub BUILDARGS { $_[2] }

=head1 NAME

Wing::DB::ResultSet - A base class for result sets.

=head1 SYNOPSIS

 my $users = Wing->db->resultset('User')->search(undef, { order_by => 'email' });
 my $hashref = $users->format_list(current_user => $user, include_related_objects => 1);

=head1 DESCRIPTION



=head1 METHODS

=head2 format_list(options)

Formats a result set as a hash reference with pagination options. This is most often returned to a rest call or a template for display.

=over

=item options

A hash of formatting options.

=over

=item current_user

The user who is logged logged in to the site currently, if any.

=item tracer

An id used for tracking anonymous users. See C<get_tracer> in L<Wing::Dancer>.

=item page_number

Defaults to 1 if not specified.

=item items_per_page

A number between 1 and 100. Defaults to 25 if not specified.

=item max_items

Defaults to 100,000,000,000. May be used to artificially limit a multi-page result set to an arbitrary number rather than paginating through all records in the database that match the query.

=item include_admin

If you want to force the items in the formatted list to include admin fields. Will be included automatically if the C<current_user> is an admin.

=item include_private

If you want to force the items in the formatted list to include private fields. They will be included automatically if the C<current_user> can view the object.

=item include_related_objects

If you want to force the items in the formatted list to include related objects. If you want to include specific objects then pass an array reference of the relationship names of those objects.

=item include_relationships

If you want to force the items in the formatted list to include relationships.

=item include

An array reference that will be passed to your object and you can use that to include arbitrary data by adding custom stuff to your class's C<describe()> method.

=item include_options

If you want to force the items in the formatted list to include field options.

=item order_by

The field to order by. Defaults to whatever order C<result_set> would normally have. This can also be an array reference if you want to order by multiple fields. You can also use related objects to sort by specifying a related object name and a dot before the field name like C<related.field>.

=item sort_order

Must be C<asc> or C<desc>. Defaults to whatever sorder order C<result_set> would normally have. If C<order_by> isn't specified then this is ignored.

=item object_options

If you need to pass additional object-specific options to the object, pass them in here. Is a hash reference.

=back

=back

=cut

sub _is_sortable_column {
    my ($source, $col, $is_admin, $allow_private) = @_;
    return 0 unless defined $source && defined $col && $source->has_column($col);
    return 1 if $is_admin;
    return 1 if $col eq 'id';
    my $class = $source->result_class;
    my @visible;
    push @visible, @{$class->public_params} if $class->can('public_params');
    if ($allow_private) {
        if ($class->can('does') && $class->does('Wing::Role::Result::User')) {
            # On User lists, private fields like email, last_ip, facebook_token, and admin belong to other users; only username is safe to sort by.
            push @visible, 'username';
        }
        elsif ($class->can('private_params')) {
            push @visible, @{$class->private_params};
        }
    }
    return is_in($col, \@visible) ? 1 : 0;
}

sub validate_list_params {
    my ($self, %options) = @_;
    my $source = $self->result_source;
    my $user = $options{current_user};
    my $is_admin = defined $user && $user->is_admin
        && !($user->has_current_session && $user->current_session->sso) ? 1 : 0;

    my %num_limits = (
        page_number    => 1_000_000_000,
        items_per_page => 1_000_000_000,
        max_items      => 100_000_000_000,
    );
    for my $num_param (qw(page_number items_per_page max_items)) {
        if (defined $options{$num_param} && $options{$num_param} ne '') {
            if (ref $options{$num_param}
                || $options{$num_param} !~ m/\A\d+\z/
                || length($options{$num_param}) > 12
                || $options{$num_param} > $num_limits{$num_param}) {
                ouch 442, "$num_param must be a whole number.", $num_param;
            }
        }
    }

    if (exists $options{order_by} && defined $options{order_by} && ref $options{order_by} ne 'HASH') {
        my $raw = ref $options{order_by} eq 'ARRAY' ? $options{order_by} : [$options{order_by}];
        my @kept;
        for my $entry (@$raw) {
            if (ref $entry eq 'HASH') {
                push @kept, $entry;
                next;
            }
            if (!defined $entry || ref $entry) {
                Wing->log->warn('LIST PARAM dropped: order_by='.(defined $entry ? ref($entry) : 'undef').' on '.$source->source_name);
                next;
            }
            if ($entry =~ m/\A(?:([a-zA-Z0-9_]+)\.)?([a-zA-Z0-9_]+)\z/) {
                my ($rel, $col) = ($1, $2);
                if (!defined $rel || $rel eq 'me') {
                    if (_is_sortable_column($source, $col, $is_admin, 1)) {
                        push @kept, $entry;
                        next;
                    }
                }
                elsif ($source->has_relationship($rel)) {
                    my $rel_info = $source->relationship_info($rel);
                    my $accessor = $rel_info && $rel_info->{attrs} ? ($rel_info->{attrs}{accessor} // '') : '';
                    if ($accessor ne 'multi') {
                        my $rel_source = $source->related_source($rel);
                        if (_is_sortable_column($rel_source, $col, $is_admin, 0)) {
                            push @kept, $entry;
                            next;
                        }
                    }
                }
            }
            Wing->log->warn('LIST PARAM dropped: order_by='.$entry.' on '.$source->source_name);
        }
        if (@kept) {
            $options{order_by} = \@kept;
        }
        else {
            delete $options{order_by};
        }
    }

    if (defined $options{include_related_objects}) {
        my $raw = $options{include_related_objects};
        unless (!ref $raw && $raw =~ m/\A\d\z/) {
            my $list = ref $raw eq 'ARRAY' ? $raw : (!ref $raw ? [$raw] : []);
            my @kept;
            if (!ref $raw || ref $raw eq 'ARRAY') {
                for my $rel (@$list) {
                    if (defined $rel && !ref $rel && $source->has_relationship($rel)) {
                        push @kept, $rel;
                    }
                    else {
                        Wing->log->warn('LIST PARAM dropped: include_related_objects='.(defined $rel ? (ref($rel) || $rel) : 'undef').' on '.$source->source_name);
                    }
                }
            }
            else {
                Wing->log->warn('LIST PARAM dropped: include_related_objects='.ref($raw).' on '.$source->source_name);
            }
            if (@kept) {
                $options{include_related_objects} = \@kept;
            }
            else {
                delete $options{include_related_objects};
            }
        }
    }

    return %options;
}

sub format_list {
    my ($self, %options) = @_;
    %options = $self->validate_list_params(%options);

    # set defaults
    my $page_number = $options{page_number} || 1;
    my $items_per_page = $options{items_per_page} || 25;
    my $max_items = $options{max_items} || 100_000_000_000;
    $items_per_page = ($items_per_page < 1 || $items_per_page > 100 ) ? 25 : $items_per_page;
    my $max_items_this_page = $items_per_page;
    my $items_up_to_this_page = $items_per_page * $page_number;
    my $full_pages = int($max_items / $items_per_page);
    my $skip_result_set = 0;
    if ($items_up_to_this_page - $items_per_page >= $max_items) {
        $skip_result_set = 1;
    }
    elsif ($page_number - $full_pages == 1) {
        $max_items_this_page = $items_per_page - ($items_up_to_this_page - $max_items);
    }
    elsif ($page_number - $full_pages > 1) {
        $skip_result_set = 1;
    }
    my @list;
    my $user = $options{current_user};
    my $is_admin = defined $user && $user->is_admin ? 1 : 0;
    my $extra = {rows => $items_per_page, page => $page_number };
    my $prefetch = [];

    # handle related objects
    my $include_related_objects = $options{include_related_objects};
    if (defined $include_related_objects) {
        if (ref $include_related_objects ne 'ARRAY' && $include_related_objects !~ m/^\d$/) { # make related objects an array
            $include_related_objects = [$include_related_objects];
        }
        if (ref $include_related_objects eq 'ARRAY') { # handle prefetch
            $prefetch = $include_related_objects;
        }
    }

    # ordering
    if (exists $options{order_by} && $options{order_by}) {
        my $order_by = $options{order_by};
        if (ref $order_by eq 'HASH') {
            $extra->{order_by} = $order_by;
        }
        else {
            my $has_id = 0;
            if (ref $order_by ne 'ARRAY') {
                $order_by = [$order_by];
            }
            my @cleaned;
            for my $item (@{$order_by}) {
                if (ref $item eq 'HASH') {
                    push @cleaned, $item;
                    next;
                }
                next unless defined $item && $item =~ m/^[a-z0-9\.\_]+$/i;
                if ($item eq 'id' || $item eq 'me.id') {
                    $has_id = 1;
                }
                if ($item !~ m/\./) {
                    $item = 'me.'.$item;
                }
                elsif ($item =~ m/^(.*)\./) {
                    if ($1 ne 'me') {
                        unless (is_in($1, $prefetch)) {
                            push @{$prefetch}, $1;
                        }
                    }
                }
                push @cleaned, $item;
            }
            if (@cleaned) {
                if (!$has_id) {
                    push @cleaned, 'me.id';
                }
                $extra->{order_by} = \@cleaned;
            }
        }
    }
    if (exists $extra->{order_by} && $extra->{order_by} && ref $extra->{order_by} ne 'HASH' && exists $options{sort_order} && defined $options{sort_order} && $options{sort_order} eq 'desc') {
        $extra->{order_by} = { -desc => $extra->{order_by} };
    }

    # perform the search
    if (scalar @{$prefetch}) {
        $extra->{prefetch} = $prefetch;
    }
    my $page = $self->search(undef, $extra);
    unless ($skip_result_set) {
        while (my $item = $page->next) {
            push @list, $item->describe(
                %{ (exists $options{object_options} ? $options{object_options} : {}) },
                include_admin           => $options{include_admin} || $is_admin ? 1 : 0,
                include_private         => $options{include_private} || (eval { $item->can_view($user) }) ? 1 : 0,
                include_relationships   => $options{include_relationships},
                include_related_objects => $include_related_objects,
                include                 => $options{include},
                include_options         => $options{include_options},
                tracer                  => $options{tracer},
                current_user            => $user,
                ip_address              => $options{ip_address},
            );
            $max_items_this_page--;
            last if ($max_items_this_page < 1);
        }
    }
    my $total_items = $page->pager->total_entries;
    if ($total_items > $max_items) {
        $total_items = $max_items;
    }

    # format output
    return {
        paging => {
            total_items             => $total_items,
            total_pages             => ceil($total_items / $items_per_page),
            page_number             => $page_number,
            items_per_page          => $items_per_page,
            next_page_number        => $page_number + 1,
            previous_page_number    => $page_number < 2 ? 1 : $page_number - 1,
        },
        items   => \@list,
    };
}


sub delete_all_chunkily {
    my $self = shift;
    my @ids = $self->search({})->get_column('id')->all();
    my $guard = $self->result_source->schema->txn_scope_guard;
    ID: foreach my $id (@ids) {
        my $obj = $self->find($id);
        next ID unless $obj;
        $obj->delete();
    }
    $guard->commit();
    return 1;
}

no Moose;
__PACKAGE__->meta->make_immutable(inline_constructor => 0);
