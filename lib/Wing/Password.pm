package Wing::Password;

use Wing::Perl;
use Crypt::Eksblowfish::Bcrypt;
use Encode ();

sub reset_code_cache_key {
    my ($code) = @_;
    return 'password_reset_v2:'.$code;
}

sub bcrypt {
    my ($password, $salt) = @_;
    return Crypt::Eksblowfish::Bcrypt::en_base64(
        Crypt::Eksblowfish::Bcrypt::bcrypt_hash({
            key_nul => 1,
            cost    => 8,
            salt    => $salt,
        }, Encode::encode_utf8($password))
    );
}

# Web login and password reset must resolve a typed login to the same account.
sub find_user_by_login {
    my ($users, $login) = @_;
    my $by_email = $users->search({email => $login}, {rows => 1})->single;
    return $by_email if defined $by_email && !$by_email->permanently_deactivated;
    return $users->search({username => $login}, {rows => 1})->single // $by_email;
}

sub verify_login {
    my ($user, $password) = @_;
    if (defined $user && !$user->permanently_deactivated && length $user->password) {
        return 1 if $user->is_password_valid($password);
        return 0 unless $user->password_type eq 'md5';
    }
    bcrypt($password, 'abcdefghijklmnop');
    return 0;
}

1;
