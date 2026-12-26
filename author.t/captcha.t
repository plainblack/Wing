use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../lib";
use Wing::Perl;
use Ouch;
use Test::More;

use_ok('Wing::Captcha');

my $riddles = Wing::Captcha::build_riddles();
ok scalar(keys %{$riddles}) > 0, 'build_riddles returns riddles';

sub expect_ouch {
    my ($code, $pattern, $label, $sub) = @_;
    my $ok = eval { $sub->(); 1 };
    my $err = $@;
    ok !$ok, "$label throws";
    ok kiss($code, $err), "$label throws Ouch $code" or diag("got: $err");
    like bleep($err), $pattern, "$label error message matches" if defined $pattern;
}

# Valid captcha succeeds once and cannot be replayed
{
    my $challenge = Wing::Captcha::get();
    my $answer = Wing->cache->get('captcha_'.$challenge->{key});
    ok defined $answer && length $answer, 'captcha answer stored in cache';
    ok Wing::Captcha::verify($challenge->{key}, $answer), 'valid captcha verifies once';
    ok !defined Wing->cache->get('captcha_'.$challenge->{key}), 'captcha key removed from cache after verify';
    expect_ouch(412, qr/Captcha expired/i, 'replay of solved captcha', sub {
        Wing::Captcha::verify($challenge->{key}, $answer);
    });
}

{
    my $key = 'Ab9./' x 4;
    Wing->cache->set('captcha_'.$key, '7', 900);
    ok Wing::Captcha::verify($key, '7'), 'captcha keys accept letters, digits, dots and slashes';
}

{
    no warnings qw(redefine once);
    my $calls = 0;
    local *Wing::Cache::get = sub { ++$calls; return };
    local *Wing::Cache::take_authentication_slot = sub { ++$calls; return };
    local *Wing::Cache::remove = sub { ++$calls };
    my $prefix = 'a' x 19;
    for my $key ($prefix, $prefix.'bb', $prefix.'_', $prefix.' ', $prefix."b\n") {
        expect_ouch(412, qr/Captcha expired/i, 'malformed key', sub { Wing::Captcha::verify($key, '1') });
    }
    is $calls, 0, 'malformed captcha keys never reach the cache';
}

# Wrong answer consumes the challenge so retrying with the right answer fails
{
    my $challenge = Wing::Captcha::get();
    my $answer = Wing->cache->get('captcha_'.$challenge->{key});
    expect_ouch(412, qr/Captcha failed/i, 'wrong captcha answer', sub {
        Wing::Captcha::verify($challenge->{key}, $answer.'_wrong');
    });
    ok !defined Wing->cache->get('captcha_'.$challenge->{key}), 'wrong answer removes captcha key from cache';
    expect_ouch(412, qr/Captcha expired/i, 'correct answer after wrong attempt', sub {
        Wing::Captcha::verify($challenge->{key}, $answer);
    });
}

# Missing/empty/ref key and answer handling
expect_ouch(412, qr/Captcha expired/i, 'undef key', sub { Wing::Captcha::verify(undef, '1') });
expect_ouch(412, qr/Captcha expired/i, 'empty key', sub { Wing::Captcha::verify('', '1') });
expect_ouch(412, qr/Captcha expired/i, 'arrayref key', sub { Wing::Captcha::verify(['k'], '1') });
{
    my $challenge = Wing::Captcha::get();
    expect_ouch(412, qr/Captcha failed/i, 'arrayref answer', sub {
        Wing::Captcha::verify($challenge->{key}, ['1']);
    });
    expect_ouch(412, qr/Captcha expired/i, 'challenge consumed by ref answer', sub {
        Wing::Captcha::verify($challenge->{key}, '1');
    });
}

# Atomic claim failure fails closed with 503
{
    my $challenge = Wing::Captcha::get();
    my $answer = Wing->cache->get('captcha_'.$challenge->{key});
    no warnings qw(redefine once);
    local *Wing::Cache::take_authentication_slot = sub { die "memcached down\n" };
    expect_ouch(503, qr/temporarily unavailable/i, 'cache claim failure', sub {
        Wing::Captcha::verify($challenge->{key}, $answer);
    });
}

done_testing();
