package Wing::RequestSecurity;

use strict;
use warnings;

sub session_cookie_options {
    my ($request, $path) = @_;
    my $config = eval { Wing->config };
    my $http_only = defined $config ? $config->get('session_cookie/http_only') : undef;
    $http_only = 1 unless defined $http_only;
    my $expires = (defined $config ? $config->get('session_cookie/expires') : undef) || '+5y';
    return (expires => $expires, http_only => ($http_only ? 1 : 0), path => $path,
        same_site => 'Lax', secure => $request->secure);
}

1;

=head1 NAME

Wing::RequestSecurity - Session cookie options

=head1 API

C<session_cookie_options($dancer_request, $path)> returns the options for a
session cookie: an expiry configured by C<session_cookie/expires> (defaulting
to C<+5y>), the given path, C<HttpOnly> by default (overridable via
C<session_cookie/http_only>), C<SameSite=Lax>, and C<Secure> when
C<< $request->secure >> is true.

Dancer 1.3522 resolves the scheme using forwarded headers only with
C<behind_proxy>. Enable that setting only behind an ingress that overwrites
forwarded protocol and host headers and blocks direct access to the app.

=cut
