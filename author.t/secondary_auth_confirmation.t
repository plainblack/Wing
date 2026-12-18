use strict;
use warnings;
use Test::More import => ['!pass'];
use Dancer ':syntax';
use Wing;
use Wing::Web;
use Wing::Web::Account;
use Plack::Test;
use Dancer::Handler;
use HTTP::Request::Common qw(GET POST);
use FindBin;
use URI;
use CHI::Constants qw(CHI_Max_Time);

set show_errors => 0;
set logger => 'null';
set views => $ENV{WING_HOME}.'/var/init/views';
set engines => {template_toolkit => {start_tag => '[%', end_tag => '%]'}};
set template => 'template_toolkit';

my $config = Wing->config->config;
local $config->{mkits} = "$FindBin::Bin/../var/init/var/mkits/";
local $config->{smtp} = {host => 'smtp.example.invalid'};
my (@emailed_tokens, @emailed_html, @emailed_text);
{
    no warnings qw(redefine once);
    *Email::Sender::Simple::send = sub {
        my $mail = $_[1];
        my ($text, $html) = map { $_->body_str } $mail->subparts;
        push @emailed_tokens, $text =~ /[?]token=([^&\s"]+)/;
        push @emailed_html, $html;
        push @emailed_text, $text;
        return 1;
    };
}

my $user = Wing->db->resultset('User')->create({
    username => 'confirm-owner', email => 'confirm-owner@example.invalid', real_name => 'Confirm Owner', use_as_display_name => 'real_name',
});
my $first = $user->start_session({ip_address => '127.0.0.1'});
my $second = $user->start_session({ip_address => '127.0.0.1'});
sub sent_to_confirm {
    my $uri = URI->new(shift // '');
    return $uri->path eq '/account/verify/secondary/auth' ? { $uri->query_form } : undef;
}

test_psgi(Dancer::Handler->get_handler->psgi_app, sub {
    my $request = shift;
    my $as = sub { my ($session, $http) = @_; $http->header(Cookie => 'session_id='.$session->id); $request->($http) };

    my $challenge = $as->($first, GET 'http://localhost/account');
    is $challenge->code, 302, 'unconfirmed session is sent to confirm its email';
    is_deeply sent_to_confirm($challenge->header('Location')), {sent => 1, redirect => '/account'}, 'confirm page knows an email was sent and where to return';
    $as->($first, GET 'http://localhost/account');
    is scalar(@emailed_tokens), 2, 'each unconfirmed visit emails a confirmation link';
    like $emailed_html[0], qr{href="https://[^"/]*/account/verify/secondary/auth\?token=}, 'the email button links over HTTPS';
    like $emailed_text[0], qr{^https://\S*/account/verify/secondary/auth\?token=}m, 'the plain-text email links over HTTPS';

    my $waiting = $as->($first, GET $challenge->header('Location'));
    is $waiting->code, 428, 'confirm page reports that confirmation is required';
    my $page = $waiting->content;
    like $page, qr/Confirm Owner/, 'confirm page shows the signed-in user';
    unlike $page, qr/Log In|Login/, 'confirm page does not read like a sign-in prompt';
    like $page, qr/We sent a confirmation email/, 'confirm page says an email was sent';
    like $page, qr/newest/, 'confirm page says to use the newest email';
    like $page, qr/30 minutes/, 'confirm page gives the time limit';
    like $page, qr{<form[^>]*method="post"[^>]*action="/account/verify/secondary/auth"}, 'confirm page can send a new email';
    like $page, qr{name="redirect" value="/account"}, 'a new email returns to the requested page';

    my $link = 'http://localhost/account/verify/secondary/auth?token='.$emailed_tokens[0].'&redirect=/account';
    my $confirmed = $as->($first, GET $link);
    is $confirmed->code, 302, 'the first email link still confirms the session after a later email';
    is $confirmed->header('Location'), 'http://localhost/account', 'confirmed session returns to the requested page';
    my $again = $as->($first, GET $link);
    is $again->code, 302, 'reopening a used link in a confirmed session carries on';
    is $again->header('Location'), 'http://localhost/account', 'reopened link returns to the requested page';

    my $used = $as->($second, GET $link);
    is $used->code, 428, 'a used link does not confirm another session';
    like $used->content, qr/no longer works/, 'used link page says the link no longer works';
    unlike $used->content, qr/We sent a confirmation email/, 'used link page does not claim an email was sent';
    like $used->content, qr/check your inbox and click the button in the newest email from us within 30 minutes/, 'used link page says what to do after sending';
    like $used->content, qr{action="/account/verify/secondary/auth"}, 'used link page can send a new email';

    my $resent = $as->($second, POST 'http://localhost/account/verify/secondary/auth', [redirect => '/account/apikeys']);
    is $resent->code, 302, 'sending a new email returns to the confirm page';
    is_deeply sent_to_confirm($resent->header('Location')), {sent => 1, redirect => '/account/apikeys'},
        'confirm page keeps the requested page';
    is scalar(@emailed_tokens), 3, 'a new email is sent on request';

    my $outside = $as->($second, POST 'http://localhost/account/verify/secondary/auth', [redirect => 'https://evil.example']);
    is_deeply sent_to_confirm($outside->header('Location')), {sent => 1, redirect => '/account'}, 'a new email never returns to another site';

    my $done = $as->($first, POST 'http://localhost/account/verify/secondary/auth', [redirect => '/account/apikeys']);
    is $done->header('Location'), 'http://localhost/account/apikeys', 'a confirmed session goes straight to the requested page';
    is scalar(@emailed_tokens), 4, 'a confirmed session is not emailed';

    my $destination = '/reports?tab=1&year=2026"><b>x</b>';
    my $kept = $as->($second, POST 'http://localhost/account/verify/secondary/auth', [redirect => $destination]);
    is_deeply sent_to_confirm($kept->header('Location')), {sent => 1, redirect => $destination}, 'the confirm page keeps the whole requested page';
    my ($href) = $emailed_html[-1] =~ /href="([^"]*verify\/secondary\/auth[^"]*)"/;
    my $returned = $as->($second, GET $href);
    is $returned->header('Location'), 'https://localhost/reports?tab=1&year=2026%22%3E%3Cb%3Ex%3C/b%3E', 'the email link returns to the whole requested page, quotes and all';
    for my $query ('?note=line1%0Aline2', '?q=a\\b') {
        my $unsafe = $as->($second, POST 'http://localhost/account/verify/secondary/auth', [redirect => '/reports'.$query]);
        is $unsafe->header('Location'), 'http://localhost/reports', "a page whose query string cannot be a return path ($query) still returns to that page";
    }

    my $stale = $as->($user->start_session({ip_address => '127.0.0.1'}), GET 'http://localhost/account/verify/secondary/auth?sent=1&token=stale&redirect=/account');
    unlike $stale->content, qr/We sent a confirmation email|Check your inbox/, 'a failed link never claims an email was sent';

    my $later = $user->start_session({ip_address => '127.0.0.1'});
    my $deactivate = $as->($later, POST 'http://localhost/account/deactivate', [password => 'unused']);
    is_deeply sent_to_confirm($deactivate->header('Location')), {sent => 1, redirect => '/account'}, 'a form post resumes from a page the email link can open';

    my $racing = $user->start_session({ip_address => '127.0.0.1'});
    my $raced_token = $user->issue_secondary_auth_token;
    {
        no warnings 'redefine';
        my $claim = \&Wing::Cache::take_authentication_slot;
        local *Wing::Cache::take_authentication_slot = sub { $user->invalidate_all_secondary_auth; $claim->(@_) };
        ok !$user->verify_secondary_auth($raced_token, $racing), 'confirmation reports failure when the email changes mid-check';
    }
    ok !$user->has_secondary_auth_token($racing), 'an email change during confirmation voids the old link';

    my $stale_row = Wing->db->resultset('User')->find($user->id);
    Wing->db->resultset('User')->find($user->id)->update({email => 'confirm-moved@example.invalid'});
    my $old_address_token = $stale_row->issue_secondary_auth_token;
    my $moved = $user->start_session({ip_address => '127.0.0.1'});
    ok !Wing->db->resultset('User')->find($user->id)->verify_secondary_auth($old_address_token, $moved),
        'a link sent to the old address by a stale request cannot confirm the new address';

    my $round_trip = Wing->db->resultset('User')->find($user->id);
    my $before_change = $round_trip->issue_secondary_auth_token;
    $round_trip->update({email => 'confirm-elsewhere@example.invalid'});
    $round_trip->update({email => 'confirm-moved@example.invalid'});
    ok !$round_trip->verify_secondary_auth($before_change, $user->start_session({ip_address => '127.0.0.1'})),
        'changing the address away and back still voids earlier links';

    {
        local $config->{cache} = {%{$config->{cache}}, expires_in => 60};
        $round_trip->invalidate_all_secondary_auth;
    }
    is(Wing->cache->get_object('2factor-gen-'.$user->id)->expires_at, CHI_Max_Time,
        'the email-change marker never expires, even with a cache default, so links issued just before it cannot expire early');

    my $evicted = $user->start_session({ip_address => '127.0.0.1'});
    ok $round_trip->verify_secondary_auth($round_trip->issue_secondary_auth_token, $evicted), 'a session confirms after the email change';
    Wing->cache->remove('2factor-gen-'.$user->id);
    ok !$round_trip->has_secondary_auth_token($evicted), 'losing the email-change marker voids sessions confirmed under it instead of restoring older ones';
    ok $round_trip->verify_secondary_auth($round_trip->issue_secondary_auth_token, $evicted), 'a new link confirms that session again after the marker is lost';
    ok $round_trip->has_secondary_auth_token($evicted), 'the session stays confirmed after the new link';

    my $quiet = Wing->db->resultset('User')->create({
        username => 'confirm-quiet', email => 'confirm-quiet@example.invalid', real_name => 'Quiet Owner', use_as_display_name => 'real_name', no_email => 1,
    });
    my $failed = $as->($quiet->start_session({ip_address => '127.0.0.1'}), GET 'http://localhost/account');
    is $failed->code, 428, 'an email that cannot be sent still asks for confirmation';
    like $failed->content, qr/Quiet Owner/, 'failed send page shows the signed-in user';
    unlike $failed->content, qr/Log In|Login/, 'failed send page does not read like a sign-in prompt';
    like $failed->content, qr/We could not send your confirmation email\./, 'failed send page says no email was sent';
    unlike $failed->content, qr/does not want any email/, 'failed send page keeps delivery details out of the page';
});

subtest 'a session confirmed before any email change stays voided after one, even if the cache loses the marker' => sub {
    my $owner = Wing->db->resultset('User')->create({username => 'confirm-early', email => 'confirm-early@example.invalid'});
    my $linked = $owner->start_session({ip_address => '127.0.0.1'});
    my $direct = $owner->start_session({ip_address => '127.0.0.1'});
    ok $owner->verify_secondary_auth($owner->issue_secondary_auth_token, $linked), 'a link confirms a session before any email change';
    ok $owner->mark_secondary_auth_verified($direct), 'a session is confirmed directly before any email change';
    Wing->db->resultset('User')->find($owner->id)->update({email => 'confirm-early-moved@example.invalid'});
    Wing->cache->remove('2factor-gen-'.$owner->id);
    my $moved = Wing->db->resultset('User')->find($owner->id);
    ok !$moved->has_secondary_auth_token($linked), 'a session confirmed by link for the old address stays voided';
    ok !$moved->has_secondary_auth_token($direct), 'a session confirmed directly for the old address stays voided';
    ok $moved->verify_secondary_auth($moved->issue_secondary_auth_token, $linked), 'a new link confirms the session for the new address';
    ok $moved->has_secondary_auth_token($linked), 'the session is confirmed for the new address';
};

done_testing;
