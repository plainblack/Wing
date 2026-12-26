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
use HTTP::Tiny;
use Test::TCP;
use FindBin;
use JSON qw(decode_json);
set show_errors => 0;
set logger => 'null';
set public => $ENV{WING_HOME}.'/public';
set views => $ENV{WING_HOME}.'/var/init/views';
set engines => {template_toolkit => {start_tag => '[%', end_tag => '%]'}};
set template => 'template_toolkit';
my $error;
hook before_template_render => sub {
    my $tokens = shift;
    $error = [@$tokens{qw(error_form error_field)}] if $tokens->{error_message};
};
my $user = Wing->db->resultset('User')->create({username => 'account-render', email => 'account-render@example.invalid', real_name => 'Account Owner'});
my $key = $user->apikeys->create({name => 'rendered-key'});
my $session = $user->start_session({sso => 0});
$user->mark_secondary_auth_verified($session);
test_psgi(Dancer::Handler->get_handler->psgi_app, sub {
    my $request = shift;
    my $check_error = sub {
        my ($path, $data, $form, $field, $description, $status) = @_;
        $error = undef;
        my $response = $request->(POST "http://localhost/$path", Content => $data);
        is $response->code, $status // 200, "$description preserves the response status";
        is_deeply $error, [$form, $field], "$description gives the template the right form and field";
    };
    my %signup = (username => 'new-user', email => 'new-user@example.invalid', password1 => 'secret', password2 => 'secret');
    $check_error->('account/create', {%signup, password2 => 'other'}, 'create', 'password2', 'password mismatch');
    $check_error->('account/create', {%signup, username => $user->username}, 'create', 'username', 'duplicate username', 443);
    $check_error->('account/create', {%signup, email => $user->email}, 'create', 'email', 'duplicate email', 443);
    $check_error->('account/create', {%signup, password1 => '', password2 => ''}, 'create', 'password1', 'empty passwords');
    $check_error->('login', {}, 'login', 'login', 'missing login');
    $check_error->('login', {login => 'unknown'}, 'login', 'password', 'missing login password');
    $check_error->('login', {login => 'unknown', password => 'incorrect'}, 'login', undef, 'invalid credentials');
    my $signup_error = $request->(POST 'http://localhost/account/create',
        Content => {%signup, use_as_display_name => 'first & last'});
    ok $signup_error->content =~ /first &amp; last/, 'signup errors render submitted text as text';

    my $login_error = $request->(POST 'http://localhost/login', Content => {
        login => 'Jane "J" Smith', password => 'wrong-password', redirect_after => '/find?q=one&sort=two',
    });
    my $page = $login_error->content;
    ok $page =~ /Jane &quot;J&quot; Smith/, 'a quoted login stays in the login field';
    ok $page !~ /wrong-password/, 'the login page never sends the password back';
    is scalar(() = $page =~ m{value="/find\?q=one&amp;sort=two"}g), 2, 'both forms escape the return path';
    my $sso = $request->(GET 'http://localhost/login?sso_id=a%26b')->content;
    is scalar(() = $sso =~ /value="a&amp;b"/g), 2, 'both forms escape the SSO id';
    ok $page =~ m{facebook\?redirect_after=%2Ffind%3Fq%3Done%26sort%3Dtwo}, 'the Facebook link encodes the return path as one parameter';
    my $response = $request->(GET 'http://localhost/account', Cookie => 'session_id='.$session->id);
    is $response->code, 200, 'shipped account settings render for a verified site session';
    like $response->content, qr/Account Settings/, 'account settings template rendered';
    my $keys = $request->(GET 'http://localhost/account/apikeys', Cookie => 'session_id='.$session->id);
    is $keys->code, 200, 'shipped API key list renders for a verified site session';
    like $keys->content, qr{list_api : '/api/user/} , 'key list uses the current user relationship endpoint';
});
my $api = Test::TCP->new(code => sub {
    exec $^X, "$FindBin::Bin/bin/rest-app.pl", shift, 'Wing::Rest::User', 'Wing::Rest::APIKey';
    die "Could not start the REST app: $!";
});
my $rest = HTTP::Tiny->new(default_headers => {Cookie => 'session_id='.$session->id});
my $rest_uri = 'http://127.0.0.1:'.$api->port;
# Follow the endpoints the page's Vue objects call, the way the browser would.
test_psgi(Dancer::Handler->get_handler->psgi_app, sub {
    my $request = shift;
    my @cookie = (Cookie => 'session_id='.$session->id);
    my $account = sub {
        my ($json) = $request->(GET 'http://localhost/account', @cookie)->content =~ /properties : (\{.*\}),\s*params :/s;
        return decode_json($json);
    };
    my $properties = $account->();
    is $properties->{username}, 'account-render', 'account page embeds the username';
    is $properties->{email}, 'account-render@example.invalid', 'account page embeds the email';
    is $properties->{_relationships}{self}, '/api/user/'.$user->id, 'account page saves to the user endpoint';
    my $saved = $rest->request(PUT => $rest_uri.$properties->{_relationships}{self}, {headers => {'Content-Type' => 'application/x-www-form-urlencoded'}, content => $rest->www_form_urlencode({real_name => 'Browser Updated Owner'})});
    is $saved->{status}, 200, 'saving the account page succeeds';
    is $account->()->{real_name}, 'Browser Updated Owner', 'saved real name shows after reload';
    my ($list) = $request->(GET 'http://localhost/account/apikeys', @cookie)->content =~ /list_api : '([^']+)'/;
    my $keys = decode_json($rest->get($rest_uri.$list)->{content})->{result}{items};
    is_deeply [map { [$_->{name}, $_->{edit_uri}] } @$keys],
        [['rendered-key', '/account/apikeys/'.$key->id]], 'key list shows the owner key and links to it';
});
undef $api;
done_testing;
