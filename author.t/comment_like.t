use strict;
use warnings;
use Test::More import => ['!pass'];
use Dancer ':syntax';
use Wing;
use Wing::Rest;
use Wing::Rest::IdeaComment;
use Plack::Test;
use Dancer::Handler;
use HTTP::Request::Common qw(POST DELETE);
use JSON qw(decode_json);

set show_errors => 0;
set behind_proxy => 0;

my $u1 = Wing->db->resultset('User')->new({
    username => 'comment-like-user1',
    email    => 'comment-like-user1@example.invalid',
});
$u1->encrypt_and_set_password('secret-password-1');
$u1->insert;

my $u2 = Wing->db->resultset('User')->new({
    username => 'comment-like-user2',
    email    => 'comment-like-user2@example.invalid',
});
$u2->encrypt_and_set_password('secret-password-2');
$u2->insert;

my $idea = Wing->db->resultset('Idea')->create({
    user_id     => $u1->id,
    name        => 'Comment Like Test Idea',
    description => 'Regression test for Wing::Role::Result::Comment::unlike',
});

my $comment = Wing->db->resultset('IdeaComment')->create({
    idea_id => $idea->id,
    user_id => $u1->id,
    comment => 'A test comment',
});

local $SIG{ALRM} = sub { die "unlike timed out (infinite loop)\n" };

# Unliking when likes is undef or user has not liked must return promptly as a no-op.
alarm 5;
eval { $comment->unlike($u1->id) };
alarm 0;
is $@, '', 'unlike on comment with no likes does not loop or die';
is $comment->like_count, 0, 'like_count remains 0';

$comment->like($u1->id);
is $comment->like_count, 1, 'like increments like_count to 1';

$comment->like($u1->id);
is $comment->like_count, 1, 'duplicate like is idempotent';

alarm 5;
eval { $comment->unlike($u2->id) };
alarm 0;
is $@, '', 'unlike by a user who did not like does not loop or die';
is $comment->like_count, 1, 'like_count unchanged when non-liker unlikes';

alarm 5;
eval { $comment->unlike(undef) };
alarm 0;
is $@, '', 'unlike with undef user_id does not loop or die';
is $comment->like_count, 1, 'like_count unchanged when undef unlikes';

$comment->like($u2->id);
is $comment->like_count, 2, 'second user like increments like_count to 2';

$comment->unlike($u1->id);
is $comment->like_count, 1, 'unliking first user decrements like_count to 1';
is_deeply $comment->likes, [$u2->id], 'remaining liker preserved';

alarm 5;
eval { $comment->unlike($u1->id) };
alarm 0;
is $@, '', 'repeating unlike for same user does not loop or die';
is $comment->like_count, 1, 'like_count unchanged on repeated unlike';

$comment->unlike($u2->id);
is $comment->like_count, 0, 'unliking final user brings like_count to 0';
is_deeply $comment->likes, [], 'likes array is empty';

# Verify through the REST endpoint as well.
my $session = $u1->start_session({ auth_source => 'site' });
my $app = Dancer::Handler->get_handler->psgi_app;

test_psgi $app, sub {
    my $request = shift;

    alarm 5;
    my $res = eval {
        $request->(DELETE 'http://localhost/api/ideacomment/'.$comment->id.'/like',
            Cookie => 'session_id='.$session->id);
    };
    alarm 0;
    is $@, '', 'DELETE /api/ideacomment/:id/like without prior like returns promptly';
    is $res->code, 200, 'DELETE without prior like returns 200' or diag $res->content;
    my $data = decode_json($res->content)->{result};
    is $data->{like_count}, 0, 'REST like_count is 0';

    $res = $request->(POST 'http://localhost/api/ideacomment/'.$comment->id.'/like',
        Cookie => 'session_id='.$session->id);
    is $res->code, 200, 'POST like returns 200' or diag $res->content;
    $data = decode_json($res->content)->{result};
    is $data->{like_count}, 1, 'REST like_count is 1 after POST';
    is $data->{i_like}, 1, 'REST i_like is 1 after POST';

    $res = $request->(DELETE 'http://localhost/api/ideacomment/'.$comment->id.'/like',
        Cookie => 'session_id='.$session->id);
    is $res->code, 200, 'DELETE like returns 200' or diag $res->content;
    $data = decode_json($res->content)->{result};
    is $data->{like_count}, 0, 'REST like_count is 0 after DELETE';
    ok !$data->{i_like}, 'REST i_like cleared after DELETE';

    alarm 5;
    $res = eval {
        $request->(DELETE 'http://localhost/api/ideacomment/'.$comment->id.'/like',
            Cookie => 'session_id='.$session->id);
    };
    alarm 0;
    is $@, '', 'second DELETE /api/ideacomment/:id/like returns promptly';
    is $res->code, 200, 'second DELETE returns 200' or diag $res->content;
    $data = decode_json($res->content)->{result};
    is $data->{like_count}, 0, 'REST like_count remains 0 on second DELETE';
};

done_testing;
