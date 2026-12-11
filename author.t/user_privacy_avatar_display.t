use strict;
use warnings;
use Test::More import => ['!pass'];
use Dancer ':syntax';
use Wing;
use Wing::Web;
use Wing::Web::Account;
use Plack::Test;
use Dancer::Handler;
use HTTP::Request::Common qw(GET);
use Digest::MD5 qw(md5_hex);
use Ouch;

set show_errors => 0;

my $user = Wing->db->resultset('User')->new({
    username            => 'privacy-user',
    real_name           => 'Privacy Person',
    email               => 'privacy-secret@example.invalid',
    use_as_display_name => 'username',
});
$user->encrypt_and_set_password('privacy-pass');
$user->insert;

# Simulate an existing DB row that had use_as_display_name='email'
$user->set_column(use_as_display_name => 'email');
$user->update;

# 1. Default display_name/allow_email is false
is $user->display_name, 'privacy-user', 'display_name falls back to username when use_as_display_name is email and allow_email is false';
my $opts = $user->field_options;
is_deeply $opts->{use_as_display_name}, ['username', 'real_name'], 'use_as_display_name options omit email by default';
ok !exists $opts->{_use_as_display_name}{email}, '_use_as_display_name omits email by default';

# Saving 'email' while allow_email is false normalizes to 'username' so user copies/syncs don't 442
$user->use_as_display_name('email');
is $user->use_as_display_name, 'username', 'setting use_as_display_name to email normalizes to username when allow_email is false';
my $invalid_choice = eval { $user->use_as_display_name('invalid_choice'); 1 };
ok !$invalid_choice, 'invalid use_as_display_name value is still rejected';
ok kiss(442, $@), 'invalid use_as_display_name throws 442';
$user->set_column(use_as_display_name => 'email');
$user->update;

# 2. When display_name/allow_email is true, email is allowed
{
    my $orig_get = \&Config::JSON::get;
    no warnings 'redefine';
    local *Config::JSON::get = sub {
        my ($self, $path) = @_;
        return 1 if defined $path && $path eq 'display_name/allow_email';
        return $orig_get->(@_);
    };
    is $user->display_name, 'privacy-secret@example.invalid', 'display_name returns email when allow_email is true';
    my $allowed_opts = $user->field_options;
    is_deeply $allowed_opts->{use_as_display_name}, ['username', 'real_name', 'email'], 'use_as_display_name options include email when allow_email is true';
    ok eval { $user->use_as_display_name('email'); 1 }, 'setting use_as_display_name to email succeeds when allow_email is true';
}

# 3. Default avatar/gravatar is true (backward-compatible)
my $expected_md5 = md5_hex('privacy-secret@example.invalid');
is $user->determine_avatar_uri, '//www.gravatar.com/avatar/'.$expected_md5.'?s=300', 'default determine_avatar_uri uses Gravatar MD5';

# 4. avatar/gravatar = 0 omits MD5 hash
{
    my $orig_get = \&Config::JSON::get;
    no warnings 'redefine';
    local *Config::JSON::get = sub {
        my ($self, $path) = @_;
        return 0 if defined $path && $path eq 'avatar/gravatar';
        return $orig_get->(@_);
    };
    is $user->determine_avatar_uri, '//www.gravatar.com/avatar/?d=mp&s=300', 'determine_avatar_uri returns hashless mystery-person URL when avatar/gravatar is 0';
    unlike $user->determine_avatar_uri, qr/\Q$expected_md5\E/, 'avatar URI does not leak email MD5 hash';
}

# 5. avatar/gravatar = 0 with site-relative avatar/default_uri + GET /account/avatar/:id
my $app = Dancer::Handler->get_handler->psgi_app;
test_psgi $app, sub {
    my $request = shift;
    my $orig_get = \&Config::JSON::get;
    no warnings 'redefine';

    {
        local *Config::JSON::get = sub {
            my ($self, $path) = @_;
            return 0 if defined $path && $path eq 'avatar/gravatar';
            return '/images/default-avatar.png' if defined $path && $path eq 'avatar/default_uri';
            return $orig_get->(@_);
        };
        is $user->determine_avatar_uri, '/images/default-avatar.png', 'determine_avatar_uri uses configured default_uri';
        my $res = $request->(GET 'http://localhost/account/avatar/'.$user->id);
        is $res->code, 302, 'GET /account/avatar/:id redirects for site-relative default_uri';
        is $res->header('Location'), 'http://localhost/images/default-avatar.png', 'site-relative default_uri does not get https: prepended';
    }

    {
        local *Config::JSON::get = sub {
            my ($self, $path) = @_;
            return 0 if defined $path && $path eq 'avatar/gravatar';
            return $orig_get->(@_);
        };
        my $res = $request->(GET 'http://localhost/account/avatar/'.$user->id);
        is $res->code, 302, 'GET /account/avatar/:id redirects for scheme-relative URI';
        is $res->header('Location'), 'https://www.gravatar.com/avatar/?d=mp&s=300', 'scheme-relative URI gets https: prepended';
    }
};

done_testing();
