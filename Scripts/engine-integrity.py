"""Apply the bounded reader to the prepared, pinned rclone source only."""
import hashlib
from pathlib import Path
import sys

PROVIDER = "backend/quark/quark.go"
CACHE = "vfs/vfscache/downloaders/downloaders.go"
DIRECT = "vfs/read.go"
ITEM = "vfs/vfscache/item.go"
PARALLEL = "fs/chunkedreader/parallel.go"
INPUT = {
    ITEM: "e564a00d5614b08fa6f9a0a5d78117a01472010bc2d9523408c7cdcf344bfd68",
    PROVIDER: "de1ef6fb057ba496676c4b9499a4e7501471106df72b26cbc612bf5cd260e418",
    CACHE: "acfa01f7d84f861c123d2223513fb1db8f23c049991a0d2179be96d69da0cc98",
    DIRECT: "f9dc94edf15beee16885176f7ae0490d7cbd858a5841e505e6c502f28a40db56",
    PARALLEL: "2b3a6aa3160306a97463c51009be92ab340bc275aaeff79daf59adfd8b00c151",
}


def digest(data):
    return hashlib.sha256(data).hexdigest()


def change(text, old, new):
    if text.count(old) != 1:
        raise ValueError("source does not match the reviewed reader")
    return text.replace(old, new)


def prepare(root):
    files = {}
    for name, expected in INPUT.items():
        data = (root / name).read_bytes()
        if digest(data) != expected:
            raise ValueError("unexpected prepared input: " + name)
        files[name] = data.decode("utf-8")
    text = files[PROVIDER]
    start = text.index("\tdownloadURL, err := o.fs.getDownloadURL(ctx, o.id)")
    end = text.index("\treturn response.Body, nil\n", start) + len("\treturn response.Body, nil\n")
    text = text[:start] + "\treturn o.openVerified(ctx, options...)\n" + text[end:]
    text = change(text, 'return fmt.Errorf("failed to decode Quark Drive error response: %w", err)',
                  'return fmt.Errorf("quark HTTP error: http_status=%d: %w", resp.StatusCode, err)')
    # In particular, a blank 401/403 body can decode as EOF. Do not mistake
    # that for a dropped transport and repeat a refused request.
    files[PROVIDER] = change(text,
        "\treturn fserrors.ShouldRetry(err) || fserrors.ShouldRetryHTTP(resp, retryErrorCodes), err",
        """\tif resp != nil && resp.StatusCode >= 300 {
\t\treturn emptyGateway(resp), err
\t}
\treturn fserrors.ShouldRetry(err), err""")

    # Only the link endpoint needs the cached read policy. Keep the normal
    # provider entry point for direct callers and the upstream transfer tests.
    signature = "func (f *Fs) getDownloadURL(ctx context.Context, id string) (string, error) {"
    text = change(files[PROVIDER], signature, signature + """
\treturn f.downloadURLForRead(ctx, id, false)
}

func (f *Fs) downloadURLForRead(ctx context.Context, id string, cached bool) (string, error) {""")
    files[PROVIDER] = change(text,
        'f.callJSON(ctx, http.MethodPost, "/1/clouddrive/file/download", nil, &request, &response)',
        'f.requestLink(ctx, cached, &request, &response)')

    # Do not let the outer VFS retry budget undo a terminal read decision.
    # A new open obtains a new downloader set, not a permanently poisoned Fs.
    text = change(files[CACHE], "\tlastErr    error // last error received",
                  "\tlastErr    error // last error received\n\tterminal   error // terminal for this downloader set")
    text = change(text, "func (dls *Downloaders) _countErrors(n int64, err error) {",
                  """func (dls *Downloaders) _countErrors(n int64, err error) {
\tif err != nil && fserrors.IsNoLowLevelRetryError(err) {
\t\tvar tr interface{ QuarkFSTransient() bool }
\t\tif errors.As(err, &tr) && tr.QuarkFSTransient() {
\t\t\tdls._dispatchWaiters()
\t\t\tdls._closeWaiters(err)
\t\t\treturn
\t\t}
\t\tdls.terminal = err
\t\tdls._dispatchWaiters()
\t\tdls._closeWaiters(err)
\t\treturn
\t}""")
    files[CACHE] = change(text, "func (dls *Downloaders) _ensureDownloader(r ranges.Range) (err error) {",
                         """func (dls *Downloaders) _ensureDownloader(r ranges.Range) (err error) {
\tif dls.terminal != nil {
\t\treturn dls.terminal
\t}""")
    text = change(files[DIRECT], '\t"github.com/rclone/rclone/fs/hash"',
                  '\t"github.com/rclone/rclone/fs/fserrors"\n\t"github.com/rclone/rclone/fs/hash"')
    files[DIRECT] = change(text, "if retries >= lowLevelRetries {",
                          "if retries >= lowLevelRetries || fserrors.IsNoLowLevelRetryError(err) {")

    files[PROVIDER] = change(files[PROVIDER], "type Object struct {",
                             "type Object struct {\n\tcheckVersion func(string) bool\n\tcachedRead bool")
    files[PROVIDER] = change(files[PROVIDER], "type Fs struct {",
                             "type Fs struct {\n\tlinkCache downloadLinkCache")
    # Save each renewed login at once. The upstream delay relies on a later
    # request or a clean shutdown, and the app reads the login from this file.
    text = change(files[PROVIDER], "\tcookieSaveInterval    = time.Minute", "\tcookieSaveInterval    = 0")
    files[PROVIDER] = change(text, "\ts.value = value\n\tif time.Since",
                             "\tlogLoginRenewal(s.value, value)\n\ts.value = value\n\tif time.Since")
    text = change(files[CACHE], "\tctx, cancel := context.WithCancel(ctx)",
                  """\tif provider, ok := src.(interface{ QuarkFSGuard(func(string) bool) fs.Object }); ok {
\t\tvar check func(string) bool
\t\tif cache, ok := item.(interface{ QuarkFSCheckVersion(string) bool }); ok && opt.ReadOnly {
\t\t\tcheck = cache.QuarkFSCheckVersion
\t\t}
\t\tsrc = provider.QuarkFSGuard(check)
\t}
\tctx, cancel := context.WithCancel(ctx)""")
    files[CACHE] = change(text, "\t\tdls.terminal = err", """\t\tdls.terminal = err
\t\tif _, guarded := dls.src.(interface{ QuarkFSGuard(func(string) bool) fs.Object }); guarded {
\t\t\tif cache, ok := dls.item.(interface{ QuarkFSInvalidate(error) }); ok && !errors.Is(err, context.Canceled) {
\t\t\t\tcache.QuarkFSInvalidate(err)
\t\t\t}
\t\t}""")

    text = change(files[DIRECT], "type ReadFileHandle struct {", "type ReadFileHandle struct {\n\tguarded fs.Object")
    text = change(text, "\tfh.cond = sync.Cond{L: &fh.mu}",
                  """\tif provider, ok := o.(interface{ QuarkFSGuard(func(string) bool) fs.Object }); ok {
\t\tfh.guarded = provider.QuarkFSGuard(nil)
\t}
\tfh.cond = sync.Cond{L: &fh.mu}""")
    text = change(text, "\n\to := fh.file.getObject()\n\topt := &fh.file.VFS().Opt",
                  "\n\to := fh.file.getObject()\n\tif fh.guarded != nil { o = fh.guarded }\n\topt := &fh.file.VFS().Opt")
    files[DIRECT] = change(text, "\n\t\to := fh.file.getObject()\n\t\topt := &fh.file.VFS().Opt",
                          "\n\t\to := fh.file.getObject()\n\t\tif fh.guarded != nil { o = fh.guarded }\n\t\topt := &fh.file.VFS().Opt")

    text = change(files[ITEM], "type Item struct {", "type Item struct {\n\tfailedRead error")
    text = change(text, "type Info struct {", 'type Info struct {\n\tReadVersion string '+chr(96)+'json:",omitempty"'+chr(96))
    text = change(text, "\n\terr = item._createFile(osPath)\n\tif err != nil {\n\t\titem._remove(\"item.open failed",
                  """\n\tif _, guarded := o.(interface{ QuarkFSGuard(func(string) bool) fs.Object }); guarded &&
\t\titem.c.opt.ReadOnly && !item.info.Dirty && !item._present() && item.info.ReadVersion == "" {
\t\t// Legacy partial caches have no binding to the current representation.
\t\titem.info.Rs = nil
\t}
\terr = item._createFile(osPath)
\tif err != nil {
\t\titem._remove("item.open failed""")
    text = change(text, "\tif gracePeriod > 0 && !item.info.Dirty {",
                  """\tif item.failedRead != nil && !item.info.Dirty {
\t\t// A new open must wait until all old writers have stopped.
\t\titem.closing = make(chan struct{})
\t\tdefer func() { close(item.closing); item.closing = nil }()
\t} else if gracePeriod > 0 && !item.info.Dirty {""")
    text = change(text, "\t// save the metadata once more since it may be dirty",
                  """\tif item.failedRead != nil {
\t\tif item.c.opt.ReadOnly && !item.info.Dirty {
\t\t\titem.info.Rs = nil
\t\t\titem.info.ReadVersion = ""
\t\t\titem._removeFile("unverified read-only range")
\t\t}
\t\titem.failedRead = nil
\t}
\t// save the metadata once more since it may be dirty""")
    text = change(text, "\terr = item._ensure(off, int64(len(b)))\n\tif err != nil {",
                  "\terr = item._ensure(off, int64(len(b)))\n\tif item.failedRead != nil { return 0, item.failedRead }\n\tif err != nil {")
    files[ITEM] = change(text, "func (item *Item) WriteAtNoOverwrite(b []byte, off int64) (n int, skipped int, err error) {\n\titem.mu.Lock()",
                        """func (item *Item) WriteAtNoOverwrite(b []byte, off int64) (n int, skipped int, err error) {
\titem.mu.Lock()
\tif item.failedRead != nil {
\t\terr = item.failedRead
\t\titem.mu.Unlock()
\t\treturn 0, 0, err
\t}""")

    # Fix two upstream rclone bugs in parallel chunkedreader when multi-stream reads fail:
    # (1) readFrom returning early on Open/short-ReadFrom never woke WaitWrite in stream.read,
    # (2) nn, err := stream.read(...) shadowed the named return err in parallel.Read.
    text = change(files[PARALLEL], "\terr       chan error      // error returned from the read",
                  "\terr       chan error      // error returned from the read\n\tdone      chan struct{}   // closed after s.err is sent")
    text = change(text, "\t\terr:    make(chan error, 1),",
                  "\t\terr:    make(chan error, 1),\n\t\tdone:   make(chan struct{}),")
    text = change(text, "func (s *stream) readFrom(ctx context.Context) {",
                  "func (s *stream) readFrom(ctx context.Context) {\n\tdefer func() {\n\t\tclose(s.done)\n\t\ts.cancel()\n\t}()")
    text = change(text, "\t\t// Wait for a write to happen to read more\n\t\ts.rw.WaitWrite(s.ctx)",
                  """\t\tselect {
\t\tcase <-s.done:
\t\t\tvar tail int
\t\t\ttail, err = s.rw.Read(p[n:])
\t\t\ts.readBytes += int64(tail)
\t\t\tn += tail
\t\t\tif err != nil && err != io.EOF {
\t\t\t\treturn n, err
\t\t\t}
\t\t\tif n >= len(p) && !s.eof() {
\t\t\t\treturn n, nil
\t\t\t}
\t\t\treturn n, io.EOF
\t\tdefault:
\t\t}
\t\t// Wait for a write to happen to read more
\t\ts.rw.WaitWrite(s.ctx)""")
    files[PARALLEL] = change(text, "\t\t// Read from the stream\n\t\tstream := cr.streams[0]\n\t\tnn, err := stream.read(p[n:])",
                             "\t\t// Read from the stream\n\t\tstream := cr.streams[0]\n\t\tvar nn int\n\t\tnn, err = stream.read(p[n:])")
    return {name: text.encode("utf-8") for name, text in files.items()}


OUTPUT = {
    ITEM: "011147bc9bd20e63769c37eb8b27b1576a906ff4be694190306ad815e36f8218",
    "vfs/vfscache/quarkfs_cache.go": "49dcf26813e9a9e18b368399265b1cec387f4a276f890bc9c17920e44a1cdb52",
    PROVIDER: "942dfb95ec18f8b160e290f839e57f7dafbbdb5c1ed14cf4522fc700e2d70617",
    CACHE: "2baa1bb1745f17825d29794400cb2d01679b35f83ac2ab065df84d3882136539",
    DIRECT: "3223c6ff50fd50890f5f233332e479e63b1e5508f0eade0ba9244f4c1c6b91ce",
    PARALLEL: "6a9c0439072db567e4ebe0a5c58f686bb316ad3b3ae72b28dec4a8993aa2f98d",
    "backend/quark/quarkfs_read.go": "04a0b4488b9c1bed575a184acd11776203388f518eea5041b8394bdebe213def",
    "backend/quark/quarkfs_read_test.go": "391a36c19251e318b82f9e68d184e383380c0a594653453f3870920d6877785e",
    "backend/quark/quarkfs_login.go": "cea5562ed07af13abd02ab8bce66f16c5d2954abf8a26cbe23eccb37b59ae589",
    "backend/quark/quarkfs_login_test.go": "47500459106fd79b242c2e6397be01780ad51362afe5614ba0ed002467b23ee3",
}


def install(root):
    files = prepare(root)
    for name in OUTPUT.keys() - INPUT.keys():
        files[name] = (Path(__file__).resolve().parents[1] / "Engine" / Path(name).name).read_bytes()
    for name, data in files.items():
        if digest(data) != OUTPUT[name]:
            raise ValueError("unexpected reader digest: " + name)
    for name, data in files.items():
        (root / name).write_bytes(data)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: engine-integrity.py PREPARED_ENGINE_SOURCE")
    try:
        install(Path(sys.argv[1]))
    except (OSError, ValueError) as exc:
        raise SystemExit("Reader preparation failed: " + str(exc))
    print("Bounded reader prepared and SHA-256 verified.")
