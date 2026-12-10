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
