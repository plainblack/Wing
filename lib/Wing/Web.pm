package Wing::Web;

use strict;
use warnings;
use Ouch;
use Dancer ':syntax';
use Wing::Session;
use Dancer::Plugin;
use DateTime::Format::Strptime;
use Wing::Captcha;

$Template::Stash::PRIVATE = 0; # allows options and whatnot access to templates

require Wing::Dancer;

register get_session => sub {
    my (%options) = @_;
    my $session_id = $options{session_id} || params->{session_id};
    my $cookie = cookies->{session_id};
    if (!defined $session_id && defined $cookie) {
        $session_id = $cookie->value;
    }
    else {
    }
    return undef unless $session_id;
    # Reload a passed session from the cache so ending it elsewhere is seen.
    $session_id = $session_id->id if ref $session_id eq 'Wing::Session';
    my $session = Wing::Session->new(id => $session_id, db => site_db());
    return undef unless $session->user_id && $session->is_valid;
    # check_permissions throws 450 for an SSO session lacking them, and must precede renewal.
    return $session if $session->check_permissions($options{permissions}) && $session->extend;
    return undef;
};

register get_user_by_session_id => sub {
    my $session = get_session(@_);
    if (defined $session) {
        my $user = $session->user;
        if (defined $user) {
            header 'CacheControl', 'no-cache';
            header 'Pragma', 'no-cache';
            header 'Expires', '-1';
            return $user;
        }
    }
    ouch 401, 'You must log in to do that.'
};


# Explains email confirmation to a signed-in user and offers to send a new email.
register secondary_auth_page => sub {
    my ($user, %vars) = @_;
    status 428;
    return template 'account/verify_secondary_auth', { %vars, current_user => $user };
};

# Emails a confirmation link, then explains it on a page that can send another.
register secondary_auth_challenge => sub {
    my ($user, $redirect) = @_;
    $redirect = Wing::Dancer::local_redirect_path($redirect, '/account');
    unless (eval { $user->email_secondary_auth_verification($redirect); 1 }) {
        die $@ unless kiss(428);
        return secondary_auth_page($user, redirect => $redirect, send_error => $@->message);
    }
    # An absolute URI keeps Dancer from unescaping the return path into extra parameters.
    return redirect uri_for('/account/verify/secondary/auth', { sent => 1, redirect => $redirect });
};

register get_admin_by_session_id => sub {
    my $user = get_user_by_session_id(@_);
    # No API key permission grants admin rights, so admin pages need a site session.
    ouch 450, 'Log in with a site session to use admin pages.' if $user->current_session->sso;
    ouch 450, 'You must be an admin to do that.' unless $user->is_admin;
    return $user;
};

hook before => sub {
    Wing->stash->reset();
};

hook before_error_init => sub {
    my $error = shift;
    if (ref $error->exception eq 'Ouch') {
        my $exception = $error->exception;
        my $code = ($exception->code =~ m/^\d+$/ && $exception->code > 399 && $exception->code < 1000) ? $exception->code : 500; # gotta make sure it's an HTTP code
        $error->{code} = $code;
        $error->{title} = $exception->message;
        $error->{message} = $exception->scalar;
        if ($code eq 401 && Wing->config->get('captcha/on_create_account')) {
            $error->{exception} = { captcha => Wing::Captcha::get() };
        }
    }
    else {
        $error->{code} = 500;
        $error->{title} = 'Something bad happened: '.$error->message;
    }
};


register_plugin;

1;
