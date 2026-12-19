use strict;
use warnings;
use Test::More import => ['!pass'];
use Dancer ':syntax';
use Wing;
use Wing::Web;
use Wing::Web::Account;
use Plack::Test;
use Dancer::Handler;
use HTTP::Request::Common;
use Digest::SHA qw(hmac_sha256);
use MIME::Base64 qw(encode_base64url);
use JSON qw(decode_json encode_json);

set show_errors => 0;
set logger => 'null';
set public => $ENV{WING_HOME}.'/public';

local Wing->config->config->{facebook} = {app_id => 'deletion-app', secret => 'deletion-secret', postback => 'http://localhost/account/facebook/postback'};

sub signed_request {
    my ($user_id, $secret) = @_;
    my $payload = encode_base64url(encode_json({algorithm => 'HMAC-SHA256', issued_at => time, user_id => $user_id}));
    return encode_base64url(hmac_sha256($payload, $secret)).'.'.$payload;
}

my $users = Wing->db->resultset('User');
my $target = $users->create({username => 'fb-target', email => 'fb-target@example.invalid', facebook_uid => '1001', facebook_token => 'target-token'});
my $bystander = $users->create({username => 'fb-bystander', email => 'fb-bystander@example.invalid', facebook_uid => '2002', facebook_token => 'bystander-token'});

sub linked {
    my $user = $users->find(shift->id);
    return [$user->facebook_uid, $user->facebook_token];
}

test_psgi(Dancer::Handler->get_handler->psgi_app, sub {
    my $request = shift;

    my $unsigned = $request->(POST 'http://localhost/account/facebook/delete', [id => '1001']);
    is $unsigned->code, 400, 'a request without a signed_request is refused';
    is_deeply linked($target), ['1001', 'target-token'], 'an unsigned request by id leaves the account linked';

    my $forged = $request->(POST 'http://localhost/account/facebook/delete', [signed_request => signed_request('1001', 'wrong-secret')]);
    is $forged->code, 400, 'a signed_request not signed with the app secret is refused';
    is_deeply linked($target), ['1001', 'target-token'], 'a forged request leaves the account linked';

    my $listed = $request->(POST 'http://localhost/account/facebook/delete', [signed_request => signed_request(['1001', '2002'], 'deletion-secret')]);
    is $listed->code, 400, 'a signed user_id that is not a single Facebook id is refused';
    is_deeply [linked($target), linked($bystander)], [['1001', 'target-token'], ['2002', 'bystander-token']], 'a list of ids unlinks no account';

    my $boolean = $request->(POST 'http://localhost/account/facebook/delete', [signed_request => signed_request(JSON::true, 'deletion-secret')]);
    is $boolean->code, 400, 'a signed user_id of true is refused rather than read as id 1';

    my $garbled = $request->(POST 'http://localhost/account/facebook/delete', [signed_request => 'not-a-signed-request']);
    is $garbled->code, 400, 'a malformed signed_request is refused';

    my $deleted = $request->(POST 'http://localhost/account/facebook/delete', [signed_request => signed_request('1001', 'deletion-secret')]);
    is $deleted->code, 200, 'a request signed by Meta is accepted';
    my $answer = decode_json($deleted->content);
    like $answer->{confirmation_code}, qr/\A\w{16,}\z/, 'Meta receives a confirmation code';
    isnt $answer->{confirmation_code}, '1001', 'the confirmation code does not reveal the Facebook id';
    is_deeply linked($target), [undef, undef], 'the Facebook id and token are removed from the account';
    is_deeply linked($bystander), ['2002', 'bystander-token'], 'other accounts keep their Facebook link';

    my $status = $request->(GET $answer->{url} =~ s{\Ahttps://[^/]+}{http://localhost}r);
    is $status->code, 200, 'the status URL Meta shows the person answers';
    like $status->content, qr/removed/i, 'the status page explains the request was completed';
});

done_testing;
