use strict;
use warnings;
use Test::More import => ['!pass'];
use Dancer ':syntax';
use Wing;
use Wing::Rest;
use Ouch;
use Plack::Test;
use Dancer::Handler;
use HTTP::Request::Common qw(POST);
use JSON qw(decode_json);

set show_errors => 0;

generate_create('Company');

my $user = Wing->db->resultset('User')->new({
    username => 'create-user',
    email    => 'create-user@example.invalid',
});
$user->encrypt_and_set_password('create-pass');
$user->insert;
my $session = $user->start_session({ ip_address => '127.0.0.1' });

my $admin = Wing->db->resultset('User')->new({
    username => 'create-admin',
    email    => 'create-admin@example.invalid',
    admin    => 1,
});
$admin->encrypt_and_set_password('create-admin-pass');
$admin->insert;
my $admin_session = $admin->start_session({ ip_address => '127.0.0.1' });

# Override can_create on TestWing::DB::Result::Company to require admin or name starting with "Allowed"
my $can_create_saw_name;
{
    no warnings 'redefine';
    local *TestWing::DB::Result::Company::can_create = sub {
        my ($self, $current_user) = @_;
        $can_create_saw_name = $self->name;
        return 1 if defined $current_user && $current_user->is_admin;
        return 1 if defined $self->name && $self->name =~ /\AAllowed/;
        ouch 450, 'Not allowed to create this company.';
    };

    my $app = Dancer::Handler->get_handler->psgi_app;
    test_psgi $app, sub {
        my $request = shift;

        # 1. Non-admin creating disallowed company gets 450 and inserts no row
        # Make Company editable by user during verify_posted_params so can_create is what rejects it
        local *TestWing::DB::Result::Company::can_edit = sub { 1 };
        my $res = $request->(POST 'http://localhost/api/company',
            Cookie  => 'session_id='.$session->id,
            Content => [name => 'Blocked Corp']);
        is $res->code, 450, 'can_create rejection returns 450';
        is $can_create_saw_name, 'Blocked Corp', 'can_create runs after verify_posted_params populates fields';
        ok !Wing->db->resultset('Company')->search({ name => 'Blocked Corp' })->count, 'rejected POST inserts no row';

        # 2. Non-admin creating allowed company succeeds and inserts row
        my $ok_res = $request->(POST 'http://localhost/api/company',
            Cookie  => 'session_id='.$session->id,
            Content => [name => 'Allowed Corp']);
        is $ok_res->code, 200, 'can_create approval allows POST';
        my $body = decode_json($ok_res->content);
        is $body->{result}{name}, 'Allowed Corp', 'created object returned';
        is(Wing->db->resultset('Company')->search({ name => 'Allowed Corp' })->count, 1, 'approved POST inserts row');

        # 3. can_create returning 0 (without ouch) also rejects with 450
        local *TestWing::DB::Result::Company::can_create = sub { 0 };
        my $false_res = $request->(POST 'http://localhost/api/company',
            Cookie  => 'session_id='.$admin_session->id,
            Content => [name => 'False Corp']);
        is $false_res->code, 450, 'can_create returning false rejects with 450';
        ok !Wing->db->resultset('Company')->search({ name => 'False Corp' })->count, 'false can_create inserts no row';
    };
}

done_testing();
