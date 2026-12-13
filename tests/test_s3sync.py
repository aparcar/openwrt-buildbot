import hashlib
import importlib.util
import io
import os
import tempfile
import types
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location(
    "s3sync", os.path.join(HERE, "..", "scripts", "s3sync.py")
)
s3sync = importlib.util.module_from_spec(spec)
spec.loader.exec_module(s3sync)


class NotFound(Exception):
    response = {"Error": {"Code": "NoSuchKey"}}


class FakeS3:
    """Just enough of the boto3 S3 client for s3sync.py."""

    def __init__(self):
        self.objects = {}
        self.uploads = []
        self.deletes = []

    def get_object(self, Bucket, Key):
        if (Bucket, Key) not in self.objects:
            raise NotFound()
        return {"Body": io.BytesIO(self.objects[(Bucket, Key)])}

    def head_object(self, Bucket, Key):
        if (Bucket, Key) not in self.objects:
            raise NotFound()
        return {"ContentLength": len(self.objects[(Bucket, Key)])}

    def list_objects_v2(self, Bucket, Prefix, ContinuationToken=None):
        keys = sorted(
            k for b, k in self.objects if b == Bucket and k.startswith(Prefix)
        )
        return {"Contents": [{"Key": k} for k in keys], "IsTruncated": False}

    def upload_file(self, path, Bucket, Key, ExtraArgs=None):
        with open(path, "rb") as f:
            self.objects[(Bucket, Key)] = f.read()
        self.uploads.append(Key)

    def delete_objects(self, Bucket, Delete):
        for o in Delete["Objects"]:
            self.objects.pop((Bucket, o["Key"]), None)
            self.deletes.append(o["Key"])


def write(root, rel, data):
    path = os.path.join(root, rel)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)


def sums_for(root, rels):
    lines = []
    for rel in sorted(rels):
        with open(os.path.join(root, rel), "rb") as f:
            lines.append("%s *%s\n" % (hashlib.sha256(f.read()).hexdigest(), rel))
    return "".join(lines)


def sync_args(local_dir, url, **kw):
    a = dict(
        local_dir=local_dir,
        url=url,
        sums=None,
        remote_sums=None,
        sums_prefix="",
        exclude=[],
        delete=False,
        verify=False,
        list=None,
        dry_run=False,
    )
    a.update(kw)
    return types.SimpleNamespace(**a)


class PlanTest(unittest.TestCase):
    def test_parse_sums(self):
        self.assertEqual(
            s3sync.parse_sums("AB *a/b c\ncd *x\n\n"), {"a/b c": "ab", "x": "cd"}
        )

    def test_filter_sums(self):
        sums = {"kmods/6.6/a.ipk": "1", "b.bin": "2"}
        self.assertEqual(s3sync.filter_sums(sums, "kmods/6.6"), {"a.ipk": "1"})

    def test_plan(self):
        local = {"a.bin": "1", "b.bin": "2", "packages/Packages": "3", "kmods/x": "4"}
        remote = {"a.bin": "1", "b.bin": "old", "gone.bin": "5"}
        files = [
            "a.bin",
            "b.bin",
            "packages/Packages",
            "kmods/x",
            "sha256sums",
            "x.sig",
        ]
        upload, unchanged, delete = s3sync.build_plan(
            local, remote, files, ["kmods/*"], {"a.bin", "gone.bin", "kmods/old"}
        )
        self.assertEqual(upload, ["b.bin", "packages/Packages", "x.sig", "sha256sums"])
        self.assertEqual(unchanged, ["a.bin"])
        self.assertEqual(delete, ["gone.bin"])

    def test_plan_reuploads_missing_object(self):
        upload, unchanged, _ = s3sync.build_plan(
            {"a": "1"}, {"a": "1"}, ["a"], (), set()
        )
        self.assertEqual(upload, ["a"])
        self.assertEqual(unchanged, [])

    def test_plan_skips_merged_entries_not_present(self):
        upload, _, _ = s3sync.build_plan({"kmods/old/a": "1"}, {}, [], ())
        self.assertEqual(upload, [])


class SyncTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = self.tmp.name
        self.s3 = FakeS3()
        self.url = "s3://bucket/snapshots/targets/x86/64/"

    def tearDown(self):
        self.tmp.cleanup()

    def target(self, url=None):
        return s3sync.S3Target(url or self.url, self.s3)

    def build(self, files):
        for rel, data in files.items():
            write(self.root, rel, data)
        listed = [r for r in files if not r.endswith(".sig")]
        write(self.root, "sha256sums", sums_for(self.root, listed).encode())

    def test_initial_then_incremental(self):
        self.build({"a.bin": b"a", "b.bin": b"b", "packages/Packages": b"idx"})
        write(self.root, "sha256sums.sig", b"sig")
        s3sync.cmd_sync(sync_args(self.root, self.url), self.target())
        self.assertEqual(
            self.s3.uploads,
            [
                "snapshots/targets/x86/64/a.bin",
                "snapshots/targets/x86/64/b.bin",
                "snapshots/targets/x86/64/packages/Packages",
                "snapshots/targets/x86/64/sha256sums.sig",
                "snapshots/targets/x86/64/sha256sums",
            ],
        )

        # second build: only b.bin changed, a stale file is on the server
        self.s3.uploads = []
        self.s3.objects[("bucket", "snapshots/targets/x86/64/old.bin")] = b"x"
        self.build({"a.bin": b"a", "b.bin": b"B", "packages/Packages": b"idx"})
        s3sync.cmd_sync(sync_args(self.root, self.url, delete=True), self.target())
        self.assertEqual(
            self.s3.uploads,
            [
                "snapshots/targets/x86/64/b.bin",
                "snapshots/targets/x86/64/sha256sums.sig",
                "snapshots/targets/x86/64/sha256sums",
            ],
        )
        self.assertEqual(self.s3.deletes, ["snapshots/targets/x86/64/old.bin"])

    def test_dry_run_writes_list_only(self):
        self.build({"a.bin": b"a"})
        listfile = os.path.join(self.root, "..", "s3list-%d" % os.getpid())
        try:
            s3sync.cmd_sync(
                sync_args(self.root, self.url, dry_run=True, list=listfile),
                self.target(),
            )
            with open(listfile) as f:
                self.assertEqual(f.read(), "a.bin\nsha256sums\n")
        finally:
            os.unlink(listfile)
        self.assertEqual(self.s3.uploads, [])

    def test_kmods_from_parent_sums(self):
        self.build({"kmods/6.6.1/kmod-a.ipk": b"k", "img.bin": b"i"})
        kdir = os.path.join(self.root, "kmods", "6.6.1")
        args = sync_args(
            kdir,
            self.url + "kmods/6.6.1/",
            sums=os.path.join(self.root, "sha256sums"),
            remote_sums=self.url + "sha256sums",
            sums_prefix="kmods/6.6.1",
            delete=True,
        )
        s3sync.cmd_sync(args, self.target(args.url))
        self.assertEqual(
            self.s3.uploads, ["snapshots/targets/x86/64/kmods/6.6.1/kmod-a.ipk"]
        )

    def test_upload_list_size_only(self):
        write(self.root, "a.tar.xz", b"aaa")
        write(self.root, "b.tar.xz", b"bbb")
        write(self.root, "list", b"a.tar.xz\nb.tar.xz\nmissing\n")
        self.s3.objects[("bucket", "src/a.tar.xz")] = b"AAA"
        args = types.SimpleNamespace(
            local_dir=self.root,
            url="s3://bucket/src/",
            files_from=os.path.join(self.root, "list"),
            dry_run=False,
        )
        s3sync.cmd_upload_list(args, self.target("s3://bucket/src/"))
        self.assertEqual(self.s3.uploads, ["src/b.tar.xz"])


if __name__ == "__main__":
    unittest.main()
