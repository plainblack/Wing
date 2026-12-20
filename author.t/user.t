use lib '/data/Wing/author.t/lib','/data/Wing/lib';
use Test::More;
use Wing::Perl;
use Wing;
use Encode;
use Crypt::Eksblowfish::Bcrypt;

my $password = 'testme';

my $md5_password = 'YjGKyi7y6AmhNiNxWoqv9A';

my $bcrypt_password = '.pMtfs4tOD3AcJ44EixNAPJxHCP/E3a';
my $bcrypt_salt = 'FS863GXed3YMX6e3';

my $user = Wing->db->resultset('User')->new({});
isa_ok $user, 'TestWing::DB::Result::User';
$user->username('_bubba_');
$user->encrypt_and_set_password($password);
$user->insert;

my $key = Wing->db->resultset('APIKey')->new({user_id => $user->id, name => 'Key for User', })->insert;
my $perm = Wing->db->resultset('APIKeyPermission')->new({user_id => $user->id, api_key_id => $key->id, permission => 'view_my_account', })->insert;

ok $user->is_password_valid($password), 'can create and test a password';

$user->password($md5_password);
$user->password_type('md5');
$user->update;

ok $user->is_password_valid($password), 'can upgrade an md5 password';
is $user->password_type, 'bcrypt', 'password type is changed';

$user->password($bcrypt_password);
$user->password_salt($bcrypt_salt);
$user->password_type('bcrypt');
$user->update;

ok $user->is_password_valid($password), 'known working bcrypt password';

my $user_api_keys = Wing->db->resultset('APIKey')->search({user_id => $user->id, });
my $user_api_perms = Wing->db->resultset('APIKey')->search({user_id => $user->id, });
is $user_api_keys->count, 1, 'User has 1 API key';
is $user_api_perms->count, 1, 'User has 1 API key permission';

my $json = $user->user_to_json;
is $json->{username}, $user->username, 'user_to_json includes the columns';
ok !ref $json->{date_created}, 'user_to_json formats dates as MySQL strings';
my $copy = ref($user)->user_from_json(Wing->db, $json);
is $copy->id, $user->id, 'user_from_json rebuilds the user';
ok $copy->in_storage, 'user_from_json marks the user as stored';

subtest 'a username cannot be another account email, and an email must be an address' => sub {
    my $users = Wing->db->resultset('User');
    my $holder = $users->create({username => 'clash-holder', email => 'clash-holder@example.invalid'});
    my $error = do { eval { $users->create({username => 'clash-holder@example.invalid', email => 'clash-new@example.invalid'}) }; $@ };
    is eval { $error->code }, 443, 'a new username cannot be another account email';
    my $other = $users->create({username => 'clash-other', email => 'clash-other@example.invalid'});
    $users->create({username => 'clash-case', email => 'clash-case@example.invalid'});
    $error = do { eval { $other->username('CLASH-CASE@EXAMPLE.INVALID'); $other->update }; $@ };
    is eval { $error->code }, 443, 'a username change cannot take another account email, in any letter case';
    $other->discard_changes;
    $error = do { eval { $other->update({username => 'clash-holder@example.invalid'}) }; $@ };
    is eval { $error->code }, 443, 'a username change passed to update cannot take another account email';
    $error = do { eval { $users->create({username => 'clash-new', email => 'clash-holder'}) }; $@ };
    is eval { $error->code }, 442, 'a new email must be an address, so it cannot be another account username';
    $error = do { eval { $other->update({email => 'clash-holder'}) }; $@ };
    is eval { $error->code }, 442, 'an email change must be an address';
    ok $users->create({username => 'clash-self@example.invalid', email => 'clash-self@example.invalid'}),
        'one account may use the same text for its own username and email';
};

$user->delete;
is $user_api_keys->count, 0, 'API Key cleaned up for user';
is $user_api_perms->count, 0, 'API Key permission cleaned up for user';

done_testing;

END {
    use TestHelper;
    TestHelper::cleanup;
}
