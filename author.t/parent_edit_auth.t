use strict;
use warnings;
use Test::More import => ['!pass'];
use Dancer ':syntax';
use Wing;
use Wing::Rest;
use Plack::Test;
use Dancer::Handler;
use HTTP::Request::Common qw(PUT POST);
use JSON qw(encode_json decode_json);

set show_errors => 0;
set behind_proxy => 0;

generate_crud('APIKey');

sub make_user {
    my ($name, $admin) = @_;
    my $user = Wing->db->resultset('User')->new({
        username => $name,
        email    => $name.'@example.invalid',
        admin    => $admin ? 1 : 0,
    });
    $user->encrypt_and_set_password('parent-auth-password');
    return $user->insert;
}

my $victim   = make_user('parent-victim', 0);
my $attacker = make_user('parent-attacker', 0);
my $admin    = make_user('parent-admin', 1);

my $victim_session   = $victim->start_session({ sso => 0 });
my $attacker_session = $attacker->start_session({ sso => 0 });
my $admin_session    = $admin->start_session({ sso => 0 });

my $victim_key = $victim->apikeys->create({ name => 'victim-key', reason => 'original' });

my $app = Dancer::Handler->get_handler->psgi_app;

test_psgi $app, sub {
    my $request = shift;

    # Attacker tries to hijack victim's APIKey by posting attacker's own user_id
    my $hijack = $request->(HTTP::Request->new(
        'PUT',
        'http://localhost/api/apikey/'.$victim_key->id,
        ['Content-Type' => 'application/json', Cookie => 'session_id='.$attacker_session->id],
        encode_json({ user_id => $attacker->id, name => 'hijacked-key' }),
    ));
    is $hijack->code, 450, 'non-owner PUT with own user_id is refused with 450';
    $victim_key->discard_changes;
    is $victim_key->user_id, $victim->id, 'victim APIKey user_id is unchanged after hijack attempt';
    is $victim_key->name, 'victim-key', 'victim APIKey name is unchanged after hijack attempt';

    # Attacker tries to clear required user_id with null
    my $attacker_clear = $request->(HTTP::Request->new(
        'PUT',
        'http://localhost/api/apikey/'.$victim_key->id,
        ['Content-Type' => 'application/json', Cookie => 'session_id='.$attacker_session->id],
        encode_json({ user_id => undef }),
    ));
    is $attacker_clear->code, 450, 'non-owner PUT with null user_id is refused with 450';
    $victim_key->discard_changes;
    is $victim_key->user_id, $victim->id, 'victim APIKey user_id is unchanged after non-owner null attempt';

    # Attacker sends a non-scalar ref for user_id
    my $ref_attempt = $request->(HTTP::Request->new(
        'PUT',
        'http://localhost/api/apikey/'.$victim_key->id,
        ['Content-Type' => 'application/json', Cookie => 'session_id='.$attacker_session->id],
        encode_json({ user_id => [$attacker->id] }),
    ));
    is $ref_attempt->code, 442, 'non-scalar parent id is refused with 442';
    $victim_key->discard_changes;
    is $victim_key->user_id, $victim->id, 'victim APIKey user_id is unchanged after ref attempt';

    # Owner tries to clear required parent id with JSON null
    my $owner_clear = $request->(HTTP::Request->new(
        'PUT',
        'http://localhost/api/apikey/'.$victim_key->id,
        ['Content-Type' => 'application/json', Cookie => 'session_id='.$victim_session->id],
        encode_json({ user_id => undef }),
    ));
    is $owner_clear->code, 441, 'owner PUT clearing required parent id with null is refused with 441';
    $victim_key->discard_changes;
    is $victim_key->user_id, $victim->id, 'required parent id remains set after null attempt';

    # Owner re-posting unchanged user_id alongside another field succeeds
    my $owner_same = $request->(HTTP::Request->new(
        'PUT',
        'http://localhost/api/apikey/'.$victim_key->id,
        ['Content-Type' => 'application/json', Cookie => 'session_id='.$victim_session->id],
        encode_json({ user_id => $victim->id, reason => 'updated-reason' }),
    ));
    is $owner_same->code, 200, 'owner PUT with unchanged user_id succeeds' or diag $owner_same->content;
    $victim_key->discard_changes;
    is $victim_key->reason, 'updated-reason', 'owner update applied when parent id unchanged';

    # Admin can still reassign a stored record's parent id
    my $admin_move = $request->(HTTP::Request->new(
        'PUT',
        'http://localhost/api/apikey/'.$victim_key->id,
        ['Content-Type' => 'application/json', Cookie => 'session_id='.$admin_session->id],
        encode_json({ user_id => $attacker->id }),
    ));
    is $admin_move->code, 200, 'admin PUT reassigning parent id succeeds' or diag $admin_move->content;
    $victim_key->discard_changes;
    is $victim_key->user_id, $attacker->id, 'admin reassignment persisted';

    # New record creation via POST remains unaffected (with verified session per APIKey policy)
    $victim->mark_secondary_auth_verified($victim_session);
    my $created = $request->(HTTP::Request->new(
        'POST',
        'http://localhost/api/apikey',
        ['Content-Type' => 'application/json', Cookie => 'session_id='.$victim_session->id],
        encode_json({ name => 'fresh-key', user_id => $victim->id }),
    ));
    is $created->code, 200, 'new record creation with valid parent id succeeds' or diag $created->content;
    my $created_data = decode_json($created->content);
    is $created_data->{result}{user_id}, $victim->id, 'created APIKey belongs to posting owner';
};

# Optional (postable) parent: Employee->company_id
my $company1 = Wing->db->resultset('Company')->create({ name => 'Parent Co 1' });
my $company2 = Wing->db->resultset('Company')->create({ name => 'Parent Co 2' });
my $employee = Wing->db->resultset('Employee')->create({ name => 'Emp One', company_id => $company1->id });

eval { $employee->verify_posted_params({ company_id => undef }, $attacker) };
is ref $@ eq 'Ouch' ? $@->code : "$@", 450, 'non-editor cannot clear optional parent id';
is $employee->company_id, $company1->id, 'optional parent id not cleared by non-editor';

eval { $employee->verify_posted_params({ company_id => $company2->id }, $attacker) };
is ref $@ eq 'Ouch' ? $@->code : "$@", 450, 'non-editor cannot reassign optional parent id';
is $employee->company_id, $company1->id, 'optional parent id not mutated by non-editor';

$employee->verify_posted_params({ company_id => $company2->id }, $admin);
$employee->update;
is $employee->company_id, $company2->id, 'admin can reassign optional parent id';

$employee->verify_posted_params({ company_id => undef }, $admin);
$employee->update;
is $employee->company_id, undef, 'admin can clear optional parent id with undef';

# Re-posting undef when already undef returns early without error
$employee->verify_posted_params({ company_id => undef }, $admin);
is $employee->company_id, undef, 're-posting undef on already-null optional parent succeeds';

# Required parent on Equipment->employee_id
my $equipment = Wing->db->resultset('Equipment')->create({ name => 'Saw', employee_id => $employee->id });
eval { $equipment->verify_posted_params({ employee_id => undef }, $admin) };
is ref $@ eq 'Ouch' ? $@->code : "$@", 441, 'admin cannot clear required parent id with undef';
is $equipment->employee_id, $employee->id, 'required parent id unchanged in memory';

# Unsaved Equipment with undef required parent still refuses with 441
my $unsaved = Wing->db->resultset('Equipment')->new({});
eval { $unsaved->verify_posted_params({ name => 'Hammer', employee_id => undef }, $admin) };
is ref $@ eq 'Ouch' ? $@->code : "$@", 441, 'unsaved record refuses undef for required parent with 441';

# Idea has required user_id (UserControlled) and optional merged_into_id (with can_link_to)
my $victim_idea_1 = Wing->db->resultset('Idea')->create({
    name        => 'Victim Idea 1',
    uri_part    => 'victim-idea-1',
    description => 'Original idea 1',
    user_id     => $victim->id,
});
my $victim_idea_2 = Wing->db->resultset('Idea')->create({
    name        => 'Victim Idea 2',
    uri_part    => 'victim-idea-2',
    description => 'Original idea 2',
    user_id     => $victim->id,
});
my $attacker_idea = Wing->db->resultset('Idea')->create({
    name        => 'Attacker Idea',
    uri_part    => 'attacker-idea',
    description => 'Attacker idea',
    user_id     => $attacker->id,
});

# Attacker cannot reparent victim's idea to attacker's user_id or attacker's idea
eval { $victim_idea_1->verify_posted_params({ user_id => $attacker->id }, $attacker) };
is ref $@ eq 'Ouch' ? $@->code : "$@", 450, 'non-owner cannot hijack Idea via user_id';
is $victim_idea_1->user_id, $victim->id, 'Idea user_id unchanged after hijack attempt';

eval { $victim_idea_1->verify_posted_params({ merged_into_id => $attacker_idea->id }, $attacker) };
is ref $@ eq 'Ouch' ? $@->code : "$@", 450, 'non-owner cannot set merged_into_id on victim Idea';
is $victim_idea_1->merged_into_id, undef, 'Idea merged_into_id unchanged after non-owner attempt';

# Owner cannot link merged_into_id to an idea they cannot link to
eval { $victim_idea_1->verify_posted_params({ merged_into_id => $attacker_idea->id }, $victim) };
is ref $@ eq 'Ouch' ? $@->code : "$@", 450, 'owner cannot link merged_into_id to unowned target';
is $victim_idea_1->merged_into_id, undef, 'Idea merged_into_id unchanged when can_link_to fails';

# Owner can move merged_into_id to another idea they control and clear it back to undef
$victim_idea_1->verify_posted_params({ merged_into_id => $victim_idea_2->id }, $victim);
$victim_idea_1->update;
is $victim_idea_1->merged_into_id, $victim_idea_2->id, 'owner can set optional parent to another owned parent';

$victim_idea_1->verify_posted_params({ merged_into_id => undef }, $victim);
$victim_idea_1->update;
is $victim_idea_1->merged_into_id, undef, 'owner can clear optional parent back to undef';

# Read-only (no edit / edit => undef) and edit => 'admin' parents are ignored for non-admins on BOTH create and update
{
    package TestParentEditModes;
    use Moose;
    use Wing::Perl;
    extends 'Wing::DB::Result';
    with 'Wing::Role::Result::Field';
    with 'Wing::Role::Result::Parent';

    __PACKAGE__->wing_parent(
        admin_owner => {
            view          => 'private',
            edit          => 'admin',
            related_class => 'TestWing::DB::Result::User',
            skip_owner_check => 1,
        }
    );
    __PACKAGE__->wing_parent(
        readonly_owner => {
            view          => 'public',
            edit          => undef,
            related_class => 'TestWing::DB::Result::User',
            skip_owner_check => 1,
        }
    );
    __PACKAGE__->wing_finalize_class(table_name => 'test_parent_edit_modes_virtual');
    sub can_edit { 1 }
    no Moose;
    __PACKAGE__->meta->make_immutable(inline_constructor => 0);
}

my $schema = Wing->db;
$schema->register_class('TestParentEditModes', 'TestParentEditModes');

my $unsaved_modes = $schema->resultset('TestParentEditModes')->new_result({
    admin_owner_id    => $victim->id,
    readonly_owner_id => $victim->id,
});
$unsaved_modes->verify_posted_params({
    admin_owner_id    => $attacker->id,
    readonly_owner_id => $attacker->id,
}, $victim);
is $unsaved_modes->admin_owner_id, $victim->id, 'non-admin create ignores admin-only parent id';
is $unsaved_modes->readonly_owner_id, $victim->id, 'non-admin create ignores edit => undef read-only parent id';

$unsaved_modes->verify_posted_params({
    admin_owner_id    => undef,
    readonly_owner_id => undef,
}, $victim);
is $unsaved_modes->admin_owner_id, $victim->id, 'non-admin create cannot clear admin-only parent id with undef';
is $unsaved_modes->readonly_owner_id, $victim->id, 'non-admin create cannot clear read-only parent id with undef';

$unsaved_modes->in_storage(1);
$unsaved_modes->verify_posted_params({
    admin_owner_id    => $attacker->id,
    readonly_owner_id => $attacker->id,
}, $victim);
is $unsaved_modes->admin_owner_id, $victim->id, 'non-admin update ignores admin-only parent id';
is $unsaved_modes->readonly_owner_id, $victim->id, 'non-admin update ignores edit => undef read-only parent id';

$unsaved_modes->verify_posted_params({
    admin_owner_id    => $attacker->id,
    readonly_owner_id => $attacker->id,
}, $admin);
is $unsaved_modes->admin_owner_id, $attacker->id, 'admin update can set admin-only parent id';
is $unsaved_modes->readonly_owner_id, $victim->id, 'admin update still ignores edit => undef read-only parent id';

done_testing;
