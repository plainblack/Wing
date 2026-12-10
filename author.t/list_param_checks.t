use strict;
use warnings;
use Test::More import => ['!pass'];
use Dancer ':syntax';
use Wing;
use Wing::Rest;
use Wing::Rest::User;
use Wing::Rest::IdeaComment;
use Plack::Test;
use Dancer::Handler;
use HTTP::Request::Common qw(GET);
use JSON qw(decode_json);

set show_errors => 0;
set behind_proxy => 0;

generate_all_relationships('Company');

sub make_user {
    my ($name, %extra) = @_;
    my $user = Wing->db->resultset('User')->new({
        username => $name,
        email    => $extra{email} // ($name.'@example.invalid'),
        admin    => $extra{admin} ? 1 : 0,
    });
    $user->encrypt_and_set_password($extra{password} // 'list-check-pass');
    return $user->insert;
}

my $alpha = make_user('aaa-user', email => 'zzz@example.invalid');
my $zeta  = make_user('zzz-user', email => 'aaa@example.invalid');
my $admin = make_user('mmm-admin', email => 'mmm@example.invalid', admin => 1);

my $alpha_session = $alpha->start_session({ sso => 0 });
my $admin_session = $admin->start_session({ sso => 0 });

my $company1 = Wing->db->resultset('Company')->create({ name => 'Beta Co' });
my $company2 = Wing->db->resultset('Company')->create({ name => 'Alpha Co' });
my $emp1     = $company1->employees->create({ name => 'Emp B' });
my $emp2     = $company2->employees->create({ name => 'Emp A' });

my $idea = Wing->db->resultset('Idea')->create({
    name    => 'Test Idea',
    user_id => $alpha->id,
});
my $comment = Wing->db->resultset('IdeaComment')->create({
    comment => 'alpha searchable comment',
    idea_id => $idea->id,
    user_id => $alpha->id,
});

my $app = Dancer::Handler->get_handler->psgi_app;

test_psgi $app, sub {
    my $request = shift;

    # Non-admin _order_by=password is dropped and logged
    my @warns;
    {
        no warnings 'redefine';
        my $orig_warn = Wing->log->can('warn');
        local *Log::Log4perl::Logger::warn = sub {
            push @warns, $_[1];
            return $orig_warn->(@_);
        };
        my $res = $request->(GET 'http://localhost/api/user?_order_by=password',
            Cookie => 'session_id='.$alpha_session->id);
        is $res->code, 200, 'non-admin _order_by=password succeeds with dropped sort';
    }
    ok scalar(grep { /LIST PARAM dropped: order_by=password/ } @warns), 'logged LIST PARAM dropped for non-admin _order_by=password';

    # Admin _order_by=password is allowed
    @warns = ();
    {
        no warnings 'redefine';
        my $orig_warn = Wing->log->can('warn');
        local *Log::Log4perl::Logger::warn = sub {
            push @warns, $_[1];
            return $orig_warn->(@_);
        };
        my $res = $request->(GET 'http://localhost/api/user?_order_by=password',
            Cookie => 'session_id='.$admin_session->id);
        is $res->code, 200, 'admin _order_by=password succeeds';
    }
    ok !scalar(grep { /LIST PARAM dropped/ } @warns), 'admin _order_by=password is not dropped';

    # Non-admin GET /api/user-not-me?_order_by=email falls back to default username order
    my $not_me = $request->(GET 'http://localhost/api/user-not-me?_order_by=email',
        Cookie => 'session_id='.$alpha_session->id);
    is $not_me->code, 200, 'GET /api/user-not-me succeeds';
    my $not_me_items = decode_json($not_me->content)->{result}{items};
    my @ids = map { $_->{id} } @$not_me_items;
    my ($idx_admin) = grep { $ids[$_] eq $admin->id } 0..$#ids;
    my ($idx_zeta)  = grep { $ids[$_] eq $zeta->id }  0..$#ids;
    ok defined($idx_admin) && defined($idx_zeta) && $idx_admin < $idx_zeta,
        'non-admin /api/user-not-me?_order_by=email stays in username order (mmm-admin before zzz-user, not email aaa before mmm)';

    # Invalid page_number and items_per_page return 442
    my $bad_page = $request->(GET 'http://localhost/api/user?_page_number=x',
        Cookie => 'session_id='.$alpha_session->id);
    is $bad_page->code, 442, 'non-numeric _page_number returns 442';

    my $huge_page = $request->(GET 'http://localhost/api/user?_page_number=99999999999999999999999',
        Cookie => 'session_id='.$alpha_session->id);
    is $huge_page->code, 442, 'overflowing _page_number returns 442';

    my $bad_ipp = $request->(GET 'http://localhost/api/user?_items_per_page=-5',
        Cookie => 'session_id='.$alpha_session->id);
    is $bad_ipp->code, 442, 'negative _items_per_page returns 442';

    # Non-admin _order_by=email on User is dropped and logged
    @warns = ();
    {
        no warnings 'redefine';
        my $orig_warn = Wing->log->can('warn');
        local *Log::Log4perl::Logger::warn = sub {
            push @warns, $_[1];
            return $orig_warn->(@_);
        };
        my $res = $request->(GET 'http://localhost/api/user?_order_by=email',
            Cookie => 'session_id='.$alpha_session->id);
        is $res->code, 200, 'non-admin _order_by=email on /api/user drops sort cleanly';
    }
    ok scalar(grep { /LIST PARAM dropped: order_by=email/ } @warns), 'logged LIST PARAM dropped for non-admin _order_by=email on User';

    # Non-admin parent sort on private column (user.email) is dropped and logged
    @warns = ();
    {
        no warnings 'redefine';
        my $orig_warn = Wing->log->can('warn');
        local *Log::Log4perl::Logger::warn = sub {
            push @warns, $_[1];
            return $orig_warn->(@_);
        };
        Wing->db->resultset('APIKey')->format_list(order_by => 'user.email', current_user => $alpha);
    }
    ok scalar(grep { /LIST PARAM dropped: order_by=user\.email/ } @warns), 'logged LIST PARAM dropped for private parent column user.email';

    # SSO admin session cannot sort by hidden password column
    my $admin_sso = $admin->start_session({ sso => 1 });
    @warns = ();
    {
        no warnings 'redefine';
        my $orig_warn = Wing->log->can('warn');
        local *Log::Log4perl::Logger::warn = sub {
            push @warns, $_[1];
            return $orig_warn->(@_);
        };
        my $sso_res = $request->(GET 'http://localhost/api/user?_order_by=password',
            Cookie => 'session_id='.$admin_sso->id);
        is $sso_res->code, 200, 'SSO admin _order_by=password drops sort cleanly';
    }
    ok scalar(grep { /LIST PARAM dropped: order_by=password/ } @warns), 'SSO admin session cannot bypass _order_by column validation';

    my $sso_not_me = $request->(GET 'http://localhost/api/user-not-me?_order_by=email',
        Cookie => 'session_id='.$admin_sso->id);
    is $sso_not_me->code, 200, 'SSO admin /api/user-not-me?_order_by=email returns 200';
    my $sso_ids = [map { $_->{id} } @{decode_json($sso_not_me->content)->{result}{items}}];
    my ($sso_a) = grep { $sso_ids->[$_] eq $alpha->id } 0..$#$sso_ids;
    my ($sso_z) = grep { $sso_ids->[$_] eq $zeta->id }  0..$#$sso_ids;
    ok defined($sso_a) && defined($sso_z) && $sso_a < $sso_z,
        'SSO admin /api/user-not-me?_order_by=email stays in username order (aaa-user before zzz-user)';

    # Invalid _include_related_objects is dropped cleanly without 500
    @warns = ();
    {
        no warnings 'redefine';
        my $orig_warn = Wing->log->can('warn');
        local *Log::Log4perl::Logger::warn = sub {
            push @warns, $_[1];
            return $orig_warn->(@_);
        };
        my $bad_rel = $request->(GET 'http://localhost/api/user?_include_related_objects=nosuch',
            Cookie => 'session_id='.$alpha_session->id);
        is $bad_rel->code, 200, 'invalid _include_related_objects returns 200 after dropping';
    }
    ok scalar(grep { /LIST PARAM dropped: include_related_objects=nosuch/ } @warns), 'logged LIST PARAM dropped for invalid _include_related_objects';

    # Child (multi) relationship sort is dropped cleanly
    @warns = ();
    {
        no warnings 'redefine';
        my $orig_warn = Wing->log->can('warn');
        local *Log::Log4perl::Logger::warn = sub {
            push @warns, $_[1];
            return $orig_warn->(@_);
        };
        my $child_sort = $request->(GET 'http://localhost/api/user?_order_by=apikeys.name',
            Cookie => 'session_id='.$alpha_session->id);
        is $child_sort->code, 200, 'child multi relationship _order_by is dropped cleanly';
    }
    ok scalar(grep { /LIST PARAM dropped: order_by=apikeys\.name/ } @warns), 'logged LIST PARAM dropped for child relationship sort';

    # Valid single-row parent relationship sort works
    my $emp_list = Wing->db->resultset('Employee')->format_list(
        order_by => 'company.name',
        current_user => $alpha,
    );
    is $emp_list->{items}[0]{name}, 'Emp A', 'parent relationship order_by company.name sorts Alpha Co first';
    is $emp_list->{items}[1]{name}, 'Emp B', 'parent relationship order_by company.name sorts Beta Co second';

    # GET /api/ideacomment?query=alpha succeeds without SQL error on me.name
    my $ic = $request->(GET 'http://localhost/api/ideacomment?query=alpha');
    is $ic->code, 200, 'GET /api/ideacomment?query=alpha succeeds';
    my $ic_items = decode_json($ic->content)->{result}{items};
    is scalar(@$ic_items), 1, 'ideacomment search finds matching comment';
    is $ic_items->[0]{id}, $comment->id, 'ideacomment search returns expected comment';
};

done_testing();
