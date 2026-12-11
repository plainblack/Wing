use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../lib";
use Wing::Perl;
use Ouch;
use Imager;
use Compress::Zlib qw(crc32 compress);
use File::Temp qw(tempdir);
use File::Spec;
use Test::More;
use Wing;

{
    package TestS3ReadImage;
    use Moose;
    use Ouch;

    use constant s3_bucket_name          => 'test_images_bucket';
    use constant image_relationship_name => 'company';
    use constant max_image_size          => 200;
    use constant thumbnail_size          => 60;
    use constant local_cache_path        => '/tmp';

    sub describe { {} }
    sub sqlt_deploy_hook {}
    sub wing_finalize_class {}
    sub delete {}
    sub touch {}
    sub can_create { 1 }
    sub can_edit { 1 }

    with 'Wing::Role::Result::S3Image';

    has id         => (is => 'rw', default => 'img-1');
    has company_id => (is => 'rw', default => 'comp-1');
    has filename   => (is => 'rw');
    has metadata   => (is => 'rw');

    our $fail_s3_upload = 0;
    our @uploaded_paths;

    sub upload_file_to_s3 {
        my ($self, $path, $filename) = @_;
        push @uploaded_paths, { path => $path, filename => $filename, existed => (-e $path ? 1 : 0) };
        ouch 504, 'Simulated S3 upload failure.' if $fail_s3_upload && @uploaded_paths >= $fail_s3_upload;
        return $self;
    }
}

# Build a valid PNG with an intentionally bogus sRGB iCCP chunk so libpng emits a benign
# "iCCP: known incorrect sRGB profile" warning (or similar benign iCCP error) without
# png_ignore_benign_errors => 1.
sub make_png_with_bad_iccp {
    my ($out_path, $w, $h) = @_;
    my $img = Imager->new(xsize => $w, ysize => $h);
    $img->box(filled => 1, color => '#336699');
    my $raw_png;
    $img->write(data => \$raw_png, type => 'png') or die $img->errstr;

    # Insert an iCCP chunk immediately after IHDR (8-byte sig + 25-byte IHDR = 33 bytes).
    # Bogus compressed payload triggers libpng benign error when reading without ignore flag.
    my $iccp_data = "BrokenProfile\0\0" . compress("not a valid icc profile payload" x 4);
    my $iccp_chunk = pack('N', length($iccp_data)) . 'iCCP' . $iccp_data . pack('N', crc32('iCCP' . $iccp_data));
    my $patched = substr($raw_png, 0, 33) . $iccp_chunk . substr($raw_png, 33);

    open my $fh, '>:raw', $out_path or die "Cannot write $out_path: $!";
    print {$fh} $patched;
    close $fh;
}

my $work_dir = tempdir(CLEANUP => 1);
my $tmp_dir  = tempdir(CLEANUP => 1);
local $ENV{TMPDIR} = $tmp_dir;

sub list_tmp_files {
    opendir my $dh, $tmp_dir or die "Cannot open $tmp_dir: $!";
    my @entries = grep { $_ ne '.' && $_ ne '..' } readdir $dh;
    closedir $dh;
    return @entries;
}

# 1. PNG with benign iCCP error succeeds via read_image / handle_upload and cleans up /tmp thumbnail
subtest 'benign PNG iCCP warning succeeds and cleans up thumbnail temp file' => sub {
    my $png_path = File::Spec->catfile($work_dir, 'bad-iccp.png');
    make_png_with_bad_iccp($png_path, 240, 120);

    @TestS3ReadImage::uploaded_paths = ();
    $TestS3ReadImage::fail_s3_upload = 0;

    my $obj = TestS3ReadImage->new();
    my $ok = eval { $obj->handle_upload('bad-iccp.png', $png_path); 1 };
    my $err = $@;
    ok $ok, 'handle_upload succeeds on PNG with benign iCCP profile issue' or diag("error: $err");
    is scalar(@TestS3ReadImage::uploaded_paths), 2, 'uploaded both main image and thumbnail';
    ok $TestS3ReadImage::uploaded_paths[1]{existed}, 'thumbnail existed during upload_file_to_s3';
    ok !-e $TestS3ReadImage::uploaded_paths[1]{path}, 'thumbnail temp file was unlinked after upload';
    is_deeply [list_tmp_files()], [], 'zero leftover temp files in TMPDIR';

    my $resized = Imager->new(file => $png_path, png_ignore_benign_errors => 1);
    ok $resized, 'resized PNG is readable';
    is $resized->getwidth, 200, 'oversized PNG was resized to max_image_size';
};

# 2. Plain text file named .png returns 442 and leaks zero temp files
subtest 'unreadable text file named .png throws 442 with zero temp files' => sub {
    my $fake_png = File::Spec->catfile($work_dir, 'not-an-image.png');
    open my $fh, '>', $fake_png or die "Cannot write $fake_png: $!";
    print {$fh} "This is definitely plain text, not a PNG.\n";
    close $fh;

    @TestS3ReadImage::uploaded_paths = ();
    $TestS3ReadImage::fail_s3_upload = 0;

    my $obj = TestS3ReadImage->new();
    my $ok = eval { $obj->handle_upload('not-an-image.png', $fake_png); 1 };
    my $err = $@;
    ok !$ok, 'handle_upload rejects plain text file named .png';
    ok kiss(442, $err), 'unreadable file throws 442 instead of 500' or diag("got: $err");
    like bleep($err), qr/could not be read/i, 'error message instructs user to re-save as jpg/png';
    is scalar(@TestS3ReadImage::uploaded_paths), 0, 'zero S3 uploads attempted for unreadable file';
    is_deeply [list_tmp_files()], [], 'zero temp files leaked on unreadable upload';

    # Also test generate_thumbnail directly (e.g., when $noresize is set)
    $obj->metadata({ FileType => 'PNG' });
    my $thumb_ok = eval { $obj->generate_thumbnail($fake_png); 1 };
    my $thumb_err = $@;
    ok !$thumb_ok, 'generate_thumbnail rejects unreadable file';
    ok kiss(442, $thumb_err), 'generate_thumbnail throws 442 on unreadable file' or diag("got: $thumb_err");
    is_deeply [list_tmp_files()], [], 'generate_thumbnail creates zero temp files when reading fails';
};

# 3. S3 upload failure still unlinks thumbnail temp file and rethrows
subtest 'S3 upload failure cleans up thumbnail temp file and rethrows' => sub {
    my $valid_png = File::Spec->catfile($work_dir, 'valid.png');
    my $img = Imager->new(xsize => 100, ysize => 100);
    $img->box(filled => 1, color => '#00aa55');
    $img->write(file => $valid_png, type => 'png') or die $img->errstr;

    for my $fail_on (1, 2) {
        @TestS3ReadImage::uploaded_paths = ();
        $TestS3ReadImage::fail_s3_upload = $fail_on;

        my $obj = TestS3ReadImage->new();
        my $ok = eval { $obj->handle_upload('valid.png', $valid_png); 1 };
        my $err = $@;
        ok !$ok, "handle_upload fails when S3 upload #$fail_on fails";
        ok kiss(504, $err), "S3 upload #$fail_on error 504 is rethrown" or diag("got: $err");
        is_deeply [list_tmp_files()], [], "thumbnail temp file cleaned up after S3 upload #$fail_on failure";
    }
};

# 4. Thumbnail write failure unlinks created temp file
subtest 'generate_thumbnail unlinks temp file if write fails' => sub {
    my $valid_png = File::Spec->catfile($work_dir, 'valid-write-fail.png');
    my $img = Imager->new(xsize => 100, ysize => 100);
    $img->box(filled => 1, color => '#aa0055');
    $img->write(file => $valid_png, type => 'png') or die $img->errstr;

    my $obj = TestS3ReadImage->new();
    $obj->metadata({ FileType => 'PNG' });

    no warnings 'redefine';
    local *Imager::write = sub {
        $_[0]->_set_error('Simulated disk full');
        return undef;
    };

    my $ok = eval { $obj->generate_thumbnail($valid_png); 1 };
    my $err = $@;
    ok !$ok, 'generate_thumbnail fails when Imager::write fails';
    ok kiss(500, $err), 'generate_thumbnail throws 500 on write failure' or diag("got: $err");
    is_deeply [list_tmp_files()], [], 'temp file unlinked when Imager::write fails';
};

done_testing();
