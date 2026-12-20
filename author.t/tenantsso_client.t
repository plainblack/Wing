use lib '/data/Wing/author.t/lib', '/data/Wing/lib', '/data/Wing/author.t/tenant_files/lib';
use Wing::Perl;
use Wing::Client;
use Data::GUID;
use Test::More;
use Test::Deep;
use Test::TCP;
use TestHelper;
use Ouch;
use HTTP::CookieJar::LWP;

my $andy = Wing->db->resultset('User')->new({
    username    => 'andy',
    real_name   => 'andy',
    email       => 'andy@shawshank.jail',
    use_as_display_name => 'real_name',
});
$andy->encrypt_and_set_password('Saywatanayo');
$andy->insert;

my $red = Wing->db->resultset('User')->new({
    username    => 'red',
    real_name   => 'red',
    email       => 'red@shawshank.jail',
    use_as_display_name => 'real_name',
});
$red->encrypt_and_set_password('Sonny');
$red->insert;

my $prison = Wing->db->resultset('Site')->new({});
$prison->name('Shawshank Prison');
$prison->hostname('localhost.localdomain');
$prison->shortname('testwing_localhost');
$prison->user($andy);
$prison->insert;  ##also builds the tenant db for us

my $site_db = Wing->tenant_db('testwing_localhost');
is $site_db->resultset('User')->search({master_user_id => $andy->id})->single->username,
    $andy->username, 'fresh tenant provisioning copies its owner using the current User fields';

my $heywood = $site_db->resultset('User')->new({
    username    => 'heywood',
    real_name   => 'heywood',
    email       => 'heywood@shawshank.jail',
    use_as_display_name => 'real_name',
});
$heywood->encrypt_and_set_password('Dumas');
$heywood->insert;

my $brooks = $site_db->resultset('User')->new({username => 'brooks', email => 'brooks@shawshank.jail'});
my $second_local = eval { $brooks->insert; 1 };
ok $second_local, 'a tenant can store multiple local accounts with no master user';

my $guid = Data::GUID->guid_string;
Wing->config->set('tenants/sso_key', $guid);

my $owner = Test::TCP->new(
    code => sub {
        my $port = shift;
        exec 'perl', './tenant_files/bin/account.pl', $port;
        die "Error execing external account server";
    },
);

Wing->config->set('tenants/sso_hostname', 'http://127.0.0.1:'.$owner->port);

my $username = 'Tommy';
my $password = 'whatever';
my $wing = Wing::Client->new( uri => Wing->config->get('tenants/sso_hostname') );

use Wing::Web::Account;
use Wing::Web::NotFound;
use Test::WWW::Mechanize::Dancer;

my $mech = Test::WWW::Mechanize::Dancer->new(
    appdir => '/data/Wing/author.t/tenant_files',
)->mech;
$mech->max_redirect(0);
$mech->cookie_jar(HTTP::CookieJar::LWP->new());

note "User with no accounts on any server";
my $tommies = $site_db->resultset('User')->search({ username => 'Tommy', })->count;
is $tommies, 0, 'No Tommy users';

$mech->post_ok('http://localhost.localdomain/login', { login => 'Tommy', password => 'rockAndRollah', });
$mech->content_contains('User not found', '... remote message');
$tommies = $site_db->resultset('User')->search({ username => 'Tommy', })->count;
is $tommies, 0, 'No users created on a failed login';
is scalar $mech->cookie_jar->cookies_for('http://localhost.localdomain'), 0, 'no cookie set since there was no login';

note "User with an owner account";
my $reds = $site_db->resultset('User')->search({ username => 'red', })->count;
is $reds, 0, 'No red users';

$mech->post('http://localhost.localdomain/login', { login => 'red', password => 'Sonny', });
is $mech->status, 302, 'remote user login redirects after authentication';
is $mech->response->header('Location'), 'http://localhost.localdomain/account', 'remote user is sent to account verification';
$reds = $site_db->resultset('User')->search({ username => 'red', })->count;
is $reds, 1, 'red account created via tenantsso';
is scalar $mech->cookie_jar->cookies_for('http://localhost.localdomain'), 1, 'one cookie set for login';
my $tenant_red = $site_db->resultset('User')->search({ username => 'red', })->single;
is $tenant_red->master_user_id, $red->id, 'master_user_id set for red after SSO';

note "Site owner with an owner account";
$mech->cookie_jar(HTTP::CookieJar::LWP->new());
$mech->post('http://localhost.localdomain/login', { login => 'andy', password => 'Saywatanayo', });
is $mech->status, 302, 'site owner login redirects after authentication';
is scalar $mech->cookie_jar->cookies_for('http://localhost.localdomain'), 1, 'one cookie set for login';
my $local_andy = $site_db->resultset('User')->search({ username => 'andy', })->single;
ok $local_andy->is_admin, 'local copy is still an admin';

note "Site owner who changes email address gets it updated locally";
$mech->cookie_jar(HTTP::CookieJar::LWP->new());
$andy->email('randall_stephens@zihuatanejo.mx');
$andy->update;
isnt $local_andy->email, $andy->email, 'email changed for andy on owner site';
$mech->post('http://localhost.localdomain/login', { login => 'andy', password => 'Saywatanayo', });
is $mech->status, 302, 'site owner login redirects after syncing changed data';
is scalar $mech->cookie_jar->cookies_for('http://localhost.localdomain'), 1, 'one cookie set for login';
$local_andy = $local_andy->get_from_storage;
is $local_andy->email, $andy->email, 'email updated locally';

note "Owner account with an address username and an older malformed email signs in to a tenant";
my $ellis = Wing->db->resultset('User')->new({username => 'ellis@redding.mx', email => 'ellis@shawshank.jail'});
$ellis->encrypt_and_set_password('Redding');
$ellis->insert;
# Owner accounts may hold an email that is no longer accepted, so this writes one straight to the table.
Wing->db->resultset('User')->search({id => $ellis->id})->update({email => 'ellis-plain'});
$mech->cookie_jar(HTTP::CookieJar::LWP->new());
$mech->post('http://localhost.localdomain/login', { login => 'ellis@redding.mx', password => 'Redding', });
is $mech->status, 302, 'first tenant sign-in copies an owner account whose email is no longer accepted';
my $tenant_ellis = $site_db->resultset('User')->search({master_user_id => $ellis->id})->single;
ok $tenant_ellis, 'the tenant copy is created';
my $local_edit = eval { $tenant_ellis->email('ellis-other'); $tenant_ellis->update; 1 } ? undef : $@;
is eval { $local_edit->code }, 442, 'a local edit of a tenant copy still needs a valid email';
Wing->db->resultset('User')->search({id => $ellis->id})->update({email => 'ellis-plain-2'});
$mech->cookie_jar(HTTP::CookieJar::LWP->new());
$mech->post('http://localhost.localdomain/login', { login => 'ellis@redding.mx', password => 'Redding', });
is $mech->status, 302, 'a later tenant sign-in syncs a changed owner email that is no longer accepted';
is $tenant_ellis->get_from_storage->email, 'ellis-plain-2', 'the changed owner email is stored on the tenant copy';
my $synced = $site_db->resultset('User')->new({});
$synced->sync_with_remote_data({username => 'synced-copy', email => 'synced-plain'}, qw(username email));
$synced->master_user_id('synced-master-id');
ok eval { $synced->insert; 1 }, 'a synced copy keeps the email the master site sent';
my $same_object_edit = eval { $synced->email('synced-other'); $synced->update; 1 } ? undef : $@;
is eval { $same_object_edit->code }, 442, 'a later local edit on the same synced object still needs a valid email';

note "Tenant user logs into to tenant site";
$mech->cookie_jar(HTTP::CookieJar::LWP->new());
$mech->post('http://localhost.localdomain/login', { login => 'heywood', password => 'Dumas', });
is $mech->status, 302, 'local tenant user login redirects after authentication';
is scalar $mech->cookie_jar->cookies_for('http://localhost.localdomain'), 1, 'one cookie set for login';
$heywood = $heywood->get_from_storage;
ok !$heywood->master_user_id, 'master_user_id still blank after local user login';

$mech->cookie_jar(HTTP::CookieJar::LWP->new());
$mech->post('http://localhost.localdomain/account/create', {
    username => 'tommy', email => 'tommy@shawshank.jail', real_name => 'Tommy',
    password1 => 'rockAndRollah', password2 => 'rockAndRollah',
});
is $mech->status, 302, 'tenant account creation succeeds without a master user ID';
is scalar $mech->cookie_jar->cookies_for('http://localhost.localdomain'), 1, 'new local account receives a login cookie';

my $duplicate = $site_db->resultset('User')->new({
    username => 'duplicate-owner', email => 'duplicate@shawshank.jail', master_user_id => $andy->id,
});
eval { $duplicate->insert };
my $duplicate_error = $@;
is eval { $duplicate_error->code }, 443, 'two tenant accounts cannot link to the same master user';

my $unlinked = $site_db->resultset('User')->find($tenant_red->id);
my $unlink_ok = eval { $unlinked->master_user_id(undef); $unlinked->update; 1 };
ok $unlink_ok, 'internal account synchronization can clear a master-user link';
ok !$site_db->resultset('User')->find($tenant_red->id)->master_user_id, 'cleared master-user link is persisted';

done_testing();

END {
    Wing->config->delete('tenants/sso_key');
    Wing->config->delete('tenants/sso_hostname');
    $prison->delete;
    TestHelper::cleanup;
}
