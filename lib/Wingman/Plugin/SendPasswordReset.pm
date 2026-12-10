package Wingman::Plugin::SendPasswordReset;

use Wing::Perl;
use Wing;
use Wing::Password;
use Email::Address::XS;
use Moose;
with 'Wingman::Role::Plugin';

use constant RESET_COOLDOWN => 300;

sub delete_job {
    my ($job) = @_;
    return {wingman_outcome => 'complete'} if eval { $job->delete };
    return {wingman_outcome => 'failed', message => 'Password reset job deletion was not confirmed. Check the Wingman connection.'};
}

sub run {
    my ($self, $job, $args) = @_;
    my $login = $args->{login};
    return delete_job($job) unless defined $login && !ref $login && length $login;

    my $stats = $job->stats or die "Could not read the password reset job age. Check the Wingman connection.\n";
    return delete_job($job) if $stats->age >= RESET_COOLDOWN;

    my $users = Wing->db->resultset('User');
    my $user = $users->search({username => $login}, {rows => 1})->single
        // $users->search({email => $login}, {rows => 1})->single;
    return delete_job($job) unless defined $user && !$user->permanently_deactivated && !$user->no_email && length $user->email;
    return delete_job($job) unless Email::Address::XS->parse_bare_address($user->email)->is_valid;

    my $cache = Wing->cache;
    return delete_job($job) unless $cache->take_authentication_slot('password-reset-user:'.$user->id, 1, RESET_COOLDOWN);

    unless (eval {
        # A reservation can outlive the first age check while the worker is stalled.
        my $current = $job->stats or die;
        if ($current->age < RESET_COOLDOWN) {
            my $code = $user->generate_password_reset_code;
            my $stored_user = $cache->get(Wing::Password::reset_code_cache_key($code));
            die unless defined $stored_user && $stored_user eq $user->id;
            $user->send_templated_email('reset_password', {code => $code});
        }
        1;
    }) {
        $job->log_warn($job, 'Could not confirm password reset email delivery. Check the cache and mail service.');
    }
    return delete_job($job);
}

1;
