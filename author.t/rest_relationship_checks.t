use strict;
use warnings;
use Test::More import => ['!pass'];
use Dancer ':syntax';
use Wing;
use Wing::Rest;
use Plack::Test;
use Dancer::Handler;
use HTTP::Request::Common qw(GET);
use JSON qw(decode_json);

set show_errors => 0;
set behind_proxy => 0;

generate_all_relationships('Employee', enforce_view => 1);
generate_all_relationships('APIKey', enforce_view => 1);
generate_relationship('Company', 'employees', check => 'can_view');

sub make_user {
    my ($name, %extra) = @_;
    my $user = Wing->db->resultset('User')->new({
        username => $name,
        email    => $name.'@example.invalid',
        %extra,
    });
    $user->encrypt_and_set_password('rel-check-pass');
    return $user->insert;
}

my $owner   = make_user('rel-owner');
my $other   = make_user('rel-other');
my $auditor = make_user('rel-auditor', auditor => 1);
my $admin   = make_user('rel-admin', admin => 1);

my $owner_session   = $owner->start_session({ sso => 0 });
my $other_session   = $other->start_session({ sso => 0 });
my $auditor_session = $auditor->start_session({ sso => 0 });
my $admin_session   = $admin->start_session({ sso => 0 });
my $admin_sso       = $admin->start_session({ sso => 1 });

my $company  = Wing->db->resultset('Company')->create({ name => 'RelCheckCo' });
my $employee = $company->employees->create({ name => 'Jane Doe' });
my $equip    = $employee->equipment->create({ name => 'Laptop' });
my $key      = $owner->apikeys->create({ name => 'owner-key', reason => 'test' });

my $app = Dancer::Handler->get_handler->psgi_app;

test_psgi $app, sub {
    my $request = shift;

    # Public parent relationship stays public under enforce_view => 1
    my $pub_parent = $request->(GET 'http://localhost/api/employee/'.$employee->id.'/company');
    is $pub_parent->code, 200, 'enforce_view allows anonymous access to public wing_parent';

    my $orphan = Wing->db->resultset('Employee')->create({ name => 'No Company' });
    my $unset_parent = $request->(GET 'http://localhost/api/employee/'.$orphan->id.'/company');
    is $unset_parent->code, 404, 'unset wing_parent is a 404, not a 500';
    is decode_json($unset_parent->content)->{error}{message}, 'Employee '.$orphan->id.' has no company set.', 'unset wing_parent says which parent is missing';

    # Private child relationship blocked for anonymous & non-viewer, allowed for auditor & admin
    my $priv_child_anon = $request->(GET 'http://localhost/api/employee/'.$employee->id.'/equipment');
    is $priv_child_anon->code, 401, 'enforce_view blocks anonymous access to private wing_child with 401';

    my $priv_child_other = $request->(GET 'http://localhost/api/employee/'.$employee->id.'/equipment',
        Cookie => 'session_id='.$other_session->id);
    is $priv_child_other->code, 450, 'enforce_view blocks unauthorized user on private wing_child with 450';

    my $priv_child_auditor = $request->(GET 'http://localhost/api/employee/'.$employee->id.'/equipment',
        Cookie => 'session_id='.$auditor_session->id);
    is $priv_child_auditor->code, 200, 'enforce_view allows privileged viewer (can_view) on private wing_child';

    my $priv_child_admin = $request->(GET 'http://localhost/api/employee/'.$employee->id.'/equipment',
        Cookie => 'session_id='.$admin_session->id);
    is $priv_child_admin->code, 200, 'enforce_view allows admin on private wing_child';

    # Verify Wing::Role::Result::Parent registers relationship_view metadata
    is_deeply $employee->relationship_view('company'), { view => 'public', check_privilege => undef },
        'wing_parent registers relationship_view metadata';
    is_deeply $employee->relationship_view('equipment'), { view => 'private', check_privilege => undef },
        'wing_child registers relationship_view metadata';

    # Private parent relationship (wing_parents extension) blocked for anon/other, allowed for owner/admin
    {
        no warnings 'redefine';
        local *TestWing::DB::Result::APIKey::relationship_view = sub {
            my ($self, $name) = @_;
            return { view => 'private', check_privilege => undef } if $name eq 'user';
            return undef;
        };
        my $priv_parent_anon = $request->(GET 'http://localhost/api/apikey/'.$key->id.'/user');
        is $priv_parent_anon->code, 401, 'enforce_view blocks anonymous access to private wing_parent with 401';

        my $priv_parent_other = $request->(GET 'http://localhost/api/apikey/'.$key->id.'/user',
            Cookie => 'session_id='.$other_session->id);
        is $priv_parent_other->code, 450, 'enforce_view blocks non-owner on private wing_parent with 450';

        my $priv_parent_owner = $request->(GET 'http://localhost/api/apikey/'.$key->id.'/user',
            Cookie => 'session_id='.$owner_session->id);
        is $priv_parent_owner->code, 200, 'enforce_view allows owner on private wing_parent';
        is decode_json($priv_parent_owner->content)->{result}{id}, $owner->id, 'returns owner record';

        my $priv_parent_admin = $request->(GET 'http://localhost/api/apikey/'.$key->id.'/user',
            Cookie => 'session_id='.$admin_session->id);
        is $priv_parent_admin->code, 200, 'enforce_view allows admin on private wing_parent';
    }

    # Admin view check (temporarily override relationship_view on Employee->equipment to admin)
    {
        no warnings 'redefine';
        local *TestWing::DB::Result::Employee::relationship_view = sub {
            my ($self, $name) = @_;
            return { view => 'admin', check_privilege => undef } if $name eq 'equipment';
            return undef;
        };
        my $adm_anon = $request->(GET 'http://localhost/api/employee/'.$employee->id.'/equipment');
        is $adm_anon->code, 401, 'admin view blocks anonymous with 401';

        my $adm_auditor = $request->(GET 'http://localhost/api/employee/'.$employee->id.'/equipment',
            Cookie => 'session_id='.$auditor_session->id);
        is $adm_auditor->code, 450, 'admin view blocks non-admin even if can_view passes';

        my $adm_sso = $request->(GET 'http://localhost/api/employee/'.$employee->id.'/equipment',
            Cookie => 'session_id='.$admin_sso->id);
        is $adm_sso->code, 450, 'admin view blocks SSO admin session with 450';

        my $adm_ok = $request->(GET 'http://localhost/api/employee/'.$employee->id.'/equipment',
            Cookie => 'session_id='.$admin_session->id);
        is $adm_ok->code, 200, 'admin view allows site admin session';
    }

    # Explicit check => 'can_view' on generate_relationship
    my $chk_anon = $request->(GET 'http://localhost/api/company/'.$company->id.'/employees');
    is $chk_anon->code, 401, 'check => can_view blocks anonymous with 401';

    my $chk_other = $request->(GET 'http://localhost/api/company/'.$company->id.'/employees',
        Cookie => 'session_id='.$other_session->id);
    is $chk_other->code, 450, 'check => can_view blocks non-owner with 450';

    my $chk_admin = $request->(GET 'http://localhost/api/company/'.$company->id.'/employees',
        Cookie => 'session_id='.$admin_session->id);
    is $chk_admin->code, 200, 'check => can_view allows admin';
};

done_testing();
