use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../lib";
use Wing::Perl;
use Ouch;
use Test::More;
use Wing;

{
    package TestS3UploadImage;
    use Moose;
    use Ouch;

    use constant s3_bucket_name          => 'test_images_bucket';
    use constant image_relationship_name => 'company';
    use constant max_image_size          => 600;
    use constant thumbnail_size          => 150;
    use constant local_cache_path        => '/tmp';

    sub describe { {} }
    sub sqlt_deploy_hook {}
    sub wing_finalize_class {}
    sub delete {}
    sub touch {}
    sub can_create { 1 }

    with 'Wing::Role::Result::S3Image';

    has id         => (is => 'rw');
    has company_id => (is => 'rw');
    has filename   => (is => 'rw');
    has metadata   => (is => 'rw');
    has in_storage => (is => 'rw', default => 0);

    our $allow_edit     = 0;
    our $fail_insert    = 0;
    our $upload_calls   = 0;
    our $insert_calls   = 0;
    our @deleted_keys;

    sub wing_object_name { 'Test S3 Image' }
    sub verify_creation_params {
        my ($self, $params, $user) = @_;
        ouch 441, 'company_id is required.', 'company_id'
            unless defined $params->{company_id} && length $params->{company_id};
        if (exists $params->{_use_this_id} && $params->{_use_this_id}) {
            $self->id($params->{_use_this_id});
        }
    }
    sub verify_posted_params {
        my ($self, $params, $user) = @_;
        $self->company_id($params->{company_id}) if exists $params->{company_id};
    }
    sub can_edit {
        my ($self, $user) = @_;
        return 1 if $allow_edit;
        ouch 450, 'Insufficient privileges for Test S3 Image.';
    }
    sub handle_upload {
        my ($self, $filename, $path, $noresize) = @_;
        $upload_calls++;
        $self->filename($self->fix_filename($filename));
        $self->metadata({ FileType => 'PNG' });
        $self->{_s3_upload_attempted} = 1;
        return $self;
    }
    sub insert {
        my ($self) = @_;
        $insert_calls++;
        die "DB insert failed\n" if $fail_insert;
        $self->in_storage(1);
        return $self;
    }
    around s3 => sub {
        my $bucket = bless {}, 'TestS3MockBucket';
        return bless { bucket => $bucket }, 'TestS3MockClient';
    };

    package TestS3MockClient;
    sub bucket { shift->{bucket} }

    package TestS3MockBucket;
    sub delete_key {
        my ($self, $key) = @_;
        push @TestS3UploadImage::deleted_keys, $key;
        return 1;
    }

    package TestS3MockResultSet;
    sub new {
        my ($class, $target) = @_;
        return bless { target => $target }, $class;
    }
    sub new_obj { TestS3UploadImage->new() }
}

{
    package TestS3MockDB;
    sub resultset {
        return bless {}, 'TestS3MockRS';
    }
    package TestS3MockRS;
    sub new {
        my ($self, $args) = @_;
        return TestS3UploadImage->new(%{$args || {}});
    }
}

{
    no warnings 'redefine';
    local *Wing::db = sub { bless {}, 'TestS3MockDB' };
    my $orig_get = \&Config::JSON::get;
    local *Config::JSON::get = sub {
        my ($self, $path) = @_;
        return 'test-bucket' if defined $path && $path eq 'aws/test_images_bucket';
        return $orig_get->(@_);
    };

    # 1. Unauthorized user fails with 450 and triggers ZERO S3 uploads
    $TestS3UploadImage::allow_edit   = 0;
    $TestS3UploadImage::fail_insert  = 0;
    $TestS3UploadImage::upload_calls = 0;
    $TestS3UploadImage::insert_calls = 0;
    @TestS3UploadImage::deleted_keys = ();

    my $ok = eval {
        TestS3UploadImage->create_from_upload('pic.png', '/tmp/pic.png', { company_id => 'comp-1' }, undef);
        1;
    };
    my $err = $@;
    ok !$ok, 'unauthorized create_from_upload fails';
    ok kiss(450, $err), 'unauthorized create_from_upload throws 450' or diag("got: $err");
    is $TestS3UploadImage::upload_calls, 0, 'unauthorized create_from_upload makes zero S3 upload calls';
    is $TestS3UploadImage::insert_calls, 0, 'unauthorized create_from_upload never calls insert';
    is_deeply \@TestS3UploadImage::deleted_keys, [], 'no S3 delete calls when upload never happened';

    # 2. Failed DB insert cleans up both uploaded S3 keys and rethrows
    $TestS3UploadImage::allow_edit   = 1;
    $TestS3UploadImage::fail_insert  = 1;
    $TestS3UploadImage::upload_calls = 0;
    $TestS3UploadImage::insert_calls = 0;
    @TestS3UploadImage::deleted_keys = ();

    $ok = eval {
        TestS3UploadImage->create_from_upload('pic.png', '/tmp/pic.png', { company_id => 'comp-2' }, undef);
        1;
    };
    $err = $@;
    ok !$ok, 'create_from_upload rethrows insert failure';
    like $err, qr/DB insert failed/, 'original insert error is preserved';
    is $TestS3UploadImage::upload_calls, 1, 'upload ran after authorization';
    is scalar(@TestS3UploadImage::deleted_keys), 2, 'both main and thumbnail S3 keys are deleted on failed insert';
    like $TestS3UploadImage::deleted_keys[0], qr{\Acomp-2/[^/]+/pic\.png\z}, 'main S3 key cleaned up';
    like $TestS3UploadImage::deleted_keys[1], qr{\Acomp-2/[^/]+/thumbnail\.png\z}, 'thumbnail S3 key cleaned up';

    # 3. Authorized upload + insert succeeds cleanly
    $TestS3UploadImage::allow_edit   = 1;
    $TestS3UploadImage::fail_insert  = 0;
    $TestS3UploadImage::upload_calls = 0;
    $TestS3UploadImage::insert_calls = 0;
    @TestS3UploadImage::deleted_keys = ();

    my $img = TestS3UploadImage->create_from_upload('good.png', '/tmp/good.png', { company_id => 'comp-3', _use_this_id => 'VICTIM-ID-123' }, undef);
    isa_ok $img, 'TestS3UploadImage';
    is $img->company_id, 'comp-3', 'relationship id set';
    isnt $img->id, 'VICTIM-ID-123', '_use_this_id cannot override generated image GUID';
    is $img->filename, 'good.png', 'filename set';
    is $TestS3UploadImage::upload_calls, 1, 'authorized upload ran once';
    is $TestS3UploadImage::insert_calls, 1, 'authorized insert ran once';
    is_deeply \@TestS3UploadImage::deleted_keys, [], 'no S3 delete calls on success';

    # 4. can_edit returning 0 (without throwing) also rejects with 450 and zero S3 calls
    {
        local *TestS3UploadImage::can_edit = sub { 0 };
        $TestS3UploadImage::upload_calls = 0;
        my $ok_false = eval {
            TestS3UploadImage->create_from_upload('pic.png', '/tmp/pic.png', { company_id => 'comp-4' }, undef);
            1;
        };
        my $err_false = $@;
        ok !$ok_false, 'create_from_upload rejects false can_edit return value';
        ok kiss(450, $err_false), 'false can_edit throws 450';
        is $TestS3UploadImage::upload_calls, 0, 'false can_edit makes zero S3 upload calls';
    }
}

done_testing();
