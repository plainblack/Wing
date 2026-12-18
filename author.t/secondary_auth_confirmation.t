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

set show_errors => 0;
set logger => 'null';
set views => $ENV{WING_HOME}.'/var/init/views';
set engines => {template_toolkit => {start_tag => '[%', end_tag => '%]'}};
set template => 'template_toolkit';

my $config = Wing->config->config;
local $config->{mkits} = "$FindBin::Bin/../var/init/var/mkits/";
local $config->{smtp} = {host => 'smtp.example.invalid'};
my (@emailed_tokens, @emailed_html);
{
    no warnings qw(redefine once);
    *Email::Sender::Simple::send = sub {
        my $mail = $_[1];
        my ($text, $html) = map { $_->body_str } $mail->subparts;
        push @emailed_tokens, $text =~ /[?]token=([^&\s"]+)/;
        push @emailed_html, $html;
        return 1;
    };
}

my $user = Wing->db->resultset('User')->create({
    username => 'confirm-owner', email => 'confirm-owner@example.invalid', real_name => 'Confirm Owner', use_as_display_name => 'real_name',
});
my $first = $user->start_session({ip_address => '127.0.0.1'});
my $second = $user->start_session({ip_address => '127.0.0.1'});
my $confirm_page = qr{^http://localhost/account/verify/secondary/auth\?sent=1&redirect=/account$};

test_psgi(Dancer::Handler->get_handler->psgi_app, sub {
    my $request = shift;
    my $as = sub { my ($session, $http) = @_; $http->header(Cookie => 'session_id='.$session->id); $request->($http) };

    my $challenge = $as->($first, GET 'http://localhost/account');
    is $challenge->code, 302, 'unconfirmed session is sent to confirm its email';
    like $challenge->header('Location'), $confirm_page, 'confirm page knows an email was sent and where to return';
    $as->($first, GET 'http://localhost/account');
    is scalar(@emailed_tokens), 2, 'each unconfirmed visit emails a confirmation link';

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
    unlike $used->content, qr/We sent a confirmation email|Check your inbox/, 'used link page does not claim an email was sent';
    like $used->content, qr{action="/account/verify/secondary/auth"}, 'used link page can send a new email';

    my $resent = $as->($second, POST 'http://localhost/account/verify/secondary/auth', [redirect => '/account/apikeys']);
    is $resent->code, 302, 'sending a new email returns to the confirm page';
    is $resent->header('Location'), 'http://localhost/account/verify/secondary/auth?sent=1&redirect=/account/apikeys',
        'confirm page keeps the requested page';
    is scalar(@emailed_tokens), 3, 'a new email is sent on request';

    my $outside = $as->($second, POST 'http://localhost/account/verify/secondary/auth', [redirect => 'https://evil.example']);
    like $outside->header('Location'), $confirm_page, 'a new email never returns to another site';

    my $done = $as->($first, POST 'http://localhost/account/verify/secondary/auth', [redirect => '/account/apikeys']);
    is $done->header('Location'), 'http://localhost/account/apikeys', 'a confirmed session goes straight to the requested page';
    is scalar(@emailed_tokens), 4, 'a confirmed session is not emailed';

    my $destination = '/reports?tab=1&year=2026"><b>x</b>';
    $as->($second, POST 'http://localhost/account/verify/secondary/auth', [redirect => $destination]);
    my ($href) = $emailed_html[-1] =~ /href="([^"]*verify\/secondary\/auth[^"]*)"/;
    my $returned = $as->($second, GET $href);
    is $returned->header('Location'), 'http://localhost'.$destination, 'the email link returns to the whole requested page, quotes and all';

    my $later = $user->start_session({ip_address => '127.0.0.1'});
    my $deactivate = $as->($later, POST 'http://localhost/account/deactivate', [password => 'unused']);
    like $deactivate->header('Location'), $confirm_page, 'a form post resumes from a page the email link can open';

    my $quiet = Wing->db->resultset('User')->create({
        username => 'confirm-quiet', email => 'confirm-quiet@example.invalid', real_name => 'Quiet Owner', use_as_display_name => 'real_name', no_email => 1,
    });
    my $failed = $as->($quiet->start_session({ip_address => '127.0.0.1'}), GET 'http://localhost/account');
    is $failed->code, 428, 'an email that cannot be sent still asks for confirmation';
    like $failed->content, qr/Quiet Owner/, 'failed send page shows the signed-in user';
    unlike $failed->content, qr/Log In|Login/, 'failed send page does not read like a sign-in prompt';
    like $failed->content, qr/does not want any email/, 'failed send page says why no email was sent';
});

done_testing;
