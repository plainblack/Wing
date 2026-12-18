use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../lib";
use Test::More;
use Email::Sender::Failure::Permanent;
use Email::Sender::Failure::Temporary;
use Log::Log4perl;
use Log::Log4perl::Appender::TestBuffer;
use Ouch qw(kiss);
use Wing;

my $config = Wing->config->config;
local $config->{mkits} = "$FindBin::Bin/../var/init/var/mkits/";
local $config->{smtp} = {host => 'smtp.example.invalid'};

my $log_config = <<'LOG';
log4perl.logger = DEBUG, buffer
log4perl.appender.buffer = Log::Log4perl::Appender::TestBuffer
log4perl.appender.buffer.layout = SimpleLayout
LOG
Log::Log4perl->init(\$log_config);
my $buffer = Log::Log4perl::Appender::TestBuffer->by_name('buffer');

my $user = Wing->db->resultset('User')->create({
    username => 'email-log-test',
    email    => 'email-log-test@example.invalid',
});

subtest 'failed secondary_auth send does not log the verification token or email body' => sub {
    $buffer->reset;
    my $rendered_token;
    no warnings 'redefine';
    local *Email::Sender::Simple::send = sub {
        my $mail = $_[1];
        ($rendered_token) = map { $_->body_str =~ /[?]token=([^&\s"]+)/ } $mail->subparts;
        Email::Sender::Failure::Temporary->throw(
            message    => '451 temporary SMTP failure',
            code       => 451,
            recipients => [$mail->header('To')],
        );
    };

    my $ok = eval { $user->email_secondary_auth_verification('/account'); 1 };
    my $err = $@;
    ok(!$ok, 'secondary_auth email send fails on SMTP error');
    ok(kiss(428, $err), 'secondary_auth wraps SMTP failure as Ouch 428');
    ok(defined $rendered_token && length($rendered_token), 'rendered secondary_auth email contained a verification token');

    my $logs = $buffer->buffer;
    like($logs, qr/FATAL - Email Problem: 451 temporary SMTP failure/, 'fatal SMTP failure is logged');
    like($logs, qr/ERROR - Could not send a confirmation email to user \Q@{[$user->id]}\E: .*451 temporary SMTP failure/, 'the delivery error behind a failed confirmation email is logged');
    unlike(eval { $err->message } // '', qr/451/, 'the customer message leaves out delivery details');
    is(index($logs, $rendered_token), -1, 'verification token is not written to logs');
    unlike($logs, qr/Parameters:/, 'email parameters are not dumped to logs');
    unlike($logs, qr/Defective Email:/, 'rendered email body is not written to logs');
    unlike($logs, qr{/account/verify/secondary/auth}, 'verification URL is not written to logs');
};

subtest 'failed generic template send logs fatal error without leaking params or body' => sub {
    my $sentinel_token = 'SENTINEL-VERIFY-CODE-987654';
    my $sentinel_param = 'SENTINEL-EXTRA-PARAM-123456';

    subtest 'temporary SMTP failure raises Ouch 504' => sub {
        $buffer->reset;
        no warnings 'redefine';
        local *Email::Sender::Simple::send = sub {
            Email::Sender::Failure::Temporary->throw(
                message    => '450 mailbox busy',
                code       => 450,
                recipients => ['recipient@example.invalid'],
            );
        };

        my $ok = eval {
            Wing->send_templated_email('generic', {
                me          => { email => 'recipient@example.invalid' },
                subject     => 'Verify your email',
                message     => "Use verification code $sentinel_token to confirm.",
                secret_code => $sentinel_param,
            });
            1;
        };
        my $err = $@;
        ok(!$ok, 'temporary SMTP failure throws');
        ok(kiss(504, $err), 'temporary SMTP failure throws Ouch 504');
        like($err->message, qr/Could not send email: 450 mailbox busy/, '504 message includes SMTP failure');

        my $logs = $buffer->buffer;
        like($logs, qr/FATAL - Email Problem: 450 mailbox busy/, 'fatal SMTP failure is logged');
        is(index($logs, $sentinel_token), -1, 'body verification token is not written to logs');
        is(index($logs, $sentinel_param), -1, 'extra template parameter is not written to logs');
        unlike($logs, qr/Parameters:/, 'parameters dump is not written to logs');
        unlike($logs, qr/Defective Email:/, 'defective email body is not written to logs');
    };

    subtest 'permanent SMTP refusal raises Ouch 442' => sub {
        $buffer->reset;
        no warnings 'redefine';
        local *Email::Sender::Simple::send = sub {
            Email::Sender::Failure::Permanent->throw(
                message    => '550 user unknown',
                code       => 550,
                recipients => ['recipient@example.invalid'],
            );
        };

        my $ok = eval {
            Wing->send_templated_email('generic', {
                me          => { email => 'recipient@example.invalid' },
                subject     => 'Verify your email',
                message     => "Use verification code $sentinel_token to confirm.",
                secret_code => $sentinel_param,
            });
            1;
        };
        my $err = $@;
        ok(!$ok, 'permanent SMTP refusal throws');
        ok(kiss(442, $err), 'permanent SMTP refusal throws Ouch 442');
        like($err->message, qr/Email address rejected: 550 user unknown/, '442 message includes SMTP refusal');

        my $logs = $buffer->buffer;
        like($logs, qr/FATAL - Email Problem: 550 user unknown/, 'fatal SMTP refusal is logged');
        is(index($logs, $sentinel_token), -1, 'body verification token is not written to logs on 442');
        is(index($logs, $sentinel_param), -1, 'extra template parameter is not written to logs on 442');
    };
};

subtest 'failed reset_password send preserves uniform error and suppresses failure details' => sub {
    $buffer->reset;
    my $reset_code = 'RESET-CODE-SENTINEL-0000000000000001';
    no warnings 'redefine';
    local *Email::Sender::Simple::send = sub {
        Email::Sender::Failure::Temporary->throw(
            message    => '451 reset smtp failure',
            code       => 451,
            recipients => [$user->email],
        );
    };

    my $ok = eval {
        $user->send_templated_email('reset_password', { code => $reset_code });
        1;
    };
    my $err = $@;
    ok(!$ok, 'reset_password SMTP failure throws');
    ok(kiss(504, $err), 'reset_password temporary SMTP failure throws Ouch 504');
    is($err->message, 'Could not send email: Password reset email delivery failed.',
        'reset_password keeps uniform error text');

    my $logs = $buffer->buffer;
    is(index($logs, $reset_code), -1, 'reset code is not written to logs');
    unlike($logs, qr/Email Problem:/, 'reset_password does not log Email Problem details');
};

done_testing;
