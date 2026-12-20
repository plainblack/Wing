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

subtest 'a username and an email can each name only one account' => sub {
    my $users = Wing->db->resultset('User');
    my $error_code = sub { my $code = shift; return undef if eval { $code->(); 1 }; my $error = $@; return eval { $error->code } };
    $users->create({username => 'clash-holder', email => 'clash-holder@example.invalid'});
    is $error_code->(sub { $users->create({username => 'CLASH-HOLDER@example.invalid', email => 'clash-new@example.invalid'}) }), 443,
        'a new username cannot be another account email, in any letter case';
    my $other = $users->create({username => 'clash-other', email => 'clash-other@example.invalid'});
    is $error_code->(sub { $other->username('clash-holder@example.invalid'); $other->update }), 443,
        'a username change cannot take another account email';
    $other->discard_changes;
    is $error_code->(sub { $other->update({username => 'clash-holder@example.invalid'}) }), 443,
        'a username change passed to update cannot take another account email';
    $users->create({username => 'handle@clash', email => 'clash-handle@example.invalid'});
    my $error = do { eval { $users->create({username => 'clash-new', email => 'HANDLE@CLASH'}) }; $@ };
    like "$error", qr/The email HANDLE\@CLASH is not available/, 'a new email cannot be another account username, in any letter case';
    is $error_code->(sub { $other->update({email => 'handle@clash'}) }), 443, 'an email change cannot take another account username';
    my $older = $users->create({username => 'clash-older', email => 'clash-older@example.invalid'});
    # Older accounts may already clash, so this writes one straight to the table.
    $users->search({id => $older->id})->update({username => 'clash-holder@example.invalid'});
    $older->discard_changes;
    $error = do { eval { $older->update({email => 'clash-older-new@example.invalid'}) }; $@ };
    like "$error", qr/The username clash-holder\@example.invalid is not available/,
        'changing only the email checks the username it will be saved with';
    ok $users->create({username => 'clash-self@example.invalid', email => 'clash-self@example.invalid'}),
        'one account may use its own email as its username';
};

subtest 'an email must be exactly a clean address' => sub {
    my $users = Wing->db->resultset('User');
    my $error_code = sub { my $code = shift; return undef if eval { $code->(); 1 }; my $error = $@; return eval { $error->code } };
    for my $email ('clash-plain', 'no-domain@', ' padded@example.invalid', "newline\@example.invalid\n", 'note@example.invalid (comment)') {
        is $error_code->(sub { $users->create({username => 'clean-new', email => $email}) }), 442, "a new email of '$email' is refused";
    }
    my $legacy = $users->create({username => 'clean-legacy', email => 'clean-legacy@example.invalid'});
    # Older accounts may hold an email that is no longer accepted, so this writes one straight to the table.
    $users->search({id => $legacy->id})->update({email => 'legacy-plain'});
    $legacy->discard_changes;
    ok eval { $legacy->update({real_name => 'Legacy'}); 1 }, 'an older account can still change fields other than username and email';
    ok eval { $legacy->update({email => 'legacy-plain', real_name => 'Legacy Again'}); 1 },
        'an older account can resend its unchanged email with another change';
    is $error_code->(sub { $legacy->update({username => 'clean-legacy-renamed'}) }), 442,
        'changing the username checks the email it will be saved with';
    my $ampersand = $users->new({username => 'clean-ampersand'});
    $ampersand->email('sales&support@example.invalid');
    ok eval { $ampersand->insert; 1 }, 'a valid address with & is accepted';
    is $ampersand->get_from_storage->email, 'sales&support@example.invalid', 'a valid address with & is stored as typed';
};

$user->delete;
is $user_api_keys->count, 0, 'API Key cleaned up for user';
is $user_api_perms->count, 0, 'API Key permission cleaned up for user';

done_testing;

END {
    use TestHelper;
    TestHelper::cleanup;
}
