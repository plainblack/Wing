use strict;
use warnings;
use Test::More import => ['!pass'];
use Dancer ':syntax';
use Wing;
use Wing::Rest::Session;
use Plack::Test;
use Dancer::Handler;
use HTTP::Request::Common qw(POST);
use JSON qw(decode_json);
use Digest::MD5 qw(md5_base64);

set show_errors => 0;
my $users = Wing->db->resultset('User');
my $account = sub {
    my ($username, %fields) = @_;
    my $user = $users->new({username => $username, email => "$username\@example.invalid", developer => 1, %fields});
    $user->encrypt_and_set_password('good-password') unless exists $fields{password};
    $user->insert;
    return [$user, $user->apikeys->create({name => "$username-key"})->id];
};
my ($active, $active_key) = @{$account->('developer')};
my ($inactive, $inactive_key) = @{$account->('inactive')};
$inactive->deactivate;
my ($passwordless, $passwordless_key) = @{$account->('passwordless', password => undef)};
my ($legacy, $legacy_key) = @{$account->('legacy', password_type => 'md5', password => md5_base64('good-password'))};
my ($nondeveloper, $nondeveloper_key) = @{$account->('nondeveloper', developer => 0)};

test_psgi(Dancer::Handler->get_handler->psgi_app, sub {
    my $request = shift;
    my $login = sub {
        my ($username, $key, $password, $ip) = @_;
        return $request->(POST 'http://localhost/api/session', (defined $ip ? ('X-Real-IP' => $ip) : ()),
            Content => [username => $username, api_key_id => $key, password => $password]);
    };
    my @costs;
    my $bcrypt_hash = \&Crypt::Eksblowfish::Bcrypt::bcrypt_hash;
    no warnings 'redefine';
    local *Crypt::Eksblowfish::Bcrypt::bcrypt_hash = sub { push @costs, $_[0]->{cost}; $bcrypt_hash->(@_) };
    for my $case (['unknown', $active_key, 'wrong-password'],
                  [$active->username, $active_key, 'wrong-password'],
                  [$inactive->username, $inactive_key, 'good-password'],
                  [$passwordless->username, $passwordless_key, 'wrong-password'],
                  [$nondeveloper->username, $nondeveloper_key, 'wrong-password'],
                  [$legacy->username, $legacy_key, 'wrong-password'],
                  [$legacy->username, $active_key, 'good-password']) {
        @costs = ();
        my $response = $login->(@$case);
        is $response->code, 454, 'invalid developer credentials receive HTTP 454';
        is_deeply decode_json($response->content)->{error},
            {code => 454, message => 'Invalid username, password or API key.', data => undef},
            'invalid developer credentials receive the same error body';
        ok !$response->header('Set-Cookie'), 'credential failure issues no session';
        is_deeply \@costs, [8], 'credential rejection does the configured bcrypt work';
    }
    is $legacy->get_from_storage->password_type, 'md5', 'an unowned key cannot cause a password upgrade';
    my $unavailable = $login->($nondeveloper->username, $nondeveloper_key, 'good-password');
    is $unavailable->code, 453, 'authenticated nondevelopers still receive the eligibility error';
    my $response = $login->($legacy->username, $legacy_key, 'good-password');
    is $response->code, 200, 'valid legacy credentials with an owned key open a developer session';
    ok $response->header('Set-Cookie'), 'successful login issues the session cookie';
    is $legacy->get_from_storage->password_type, 'bcrypt', 'successful legacy developer login upgrades the password';

    subtest 'pre-authentication rate limits do not depend on the account' => sub {
        my $config = Wing->config->config;
        local $config->{rpc_limit} = 2;
        for my $username ('unknown', $active->username) {
            my $ip = '192.0.2.9';
            for my $presentation ($username, uc($username).' ') {
                is $login->($presentation, $active_key, 'wrong-password', $ip)->code, 454, 'attempt within limit checks credentials';
            }
            @costs = ();
            my $limited = $login->($username, $active_key, 'wrong-password', $ip);
            is $limited->code, 429, 'equivalent usernames share a limit independent of account existence';
            is_deeply \@costs, [], 'throttled attempts do not hash passwords';
            is $login->($username, $active_key, 'wrong-password', '192.0.2.10')->code, 454, 'other sources retain their own budget';
        }
        is $login->($active->username, $active_key, 'good-password', '192.0.2.11')->code, 200,
            'rejected guesses did not exhaust the authenticated RPC budget';
    };
});
done_testing;
