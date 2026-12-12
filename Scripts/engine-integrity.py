"""Apply the bounded reader to the prepared, pinned rclone source only."""
import hashlib
from pathlib import Path
import sys

PROVIDER = "backend/quark/quark.go"
CACHE = "vfs/vfscache/downloaders/downloaders.go"
DIRECT = "vfs/read.go"
ITEM = "vfs/vfscache/item.go"
INPUT = {
    ITEM: "e564a00d5614b08fa6f9a0a5d78117a01472010bc2d9523408c7cdcf344bfd68",
    PROVIDER: "7ae9f34dd4730d32fda126fb1328250078468dc6c7b5bc4cc21492285884df43",
    CACHE: "acfa01f7d84f861c123d2223513fb1db8f23c049991a0d2179be96d69da0cc98",
    DIRECT: "f9dc94edf15beee16885176f7ae0490d7cbd858a5841e505e6c502f28a40db56",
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

    # Do not let the outer VFS retry budget undo a terminal read decision.
    # A new open obtains a new downloader set, not a permanently poisoned Fs.
    text = change(files[CACHE], "\tlastErr    error // last error received",
                  "\tlastErr    error // last error received\n\tterminal   error // terminal for this downloader set")
    text = change(text, "func (dls *Downloaders) _countErrors(n int64, err error) {",
                  """func (dls *Downloaders) _countErrors(n int64, err error) {
\tif err != nil && fserrors.IsNoLowLevelRetryError(err) {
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
                             "type Object struct {\n\tcheckVersion func(string) bool")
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
    return {name: text.encode("utf-8") for name, text in files.items()}


OUTPUT = {
    ITEM: "011147bc9bd20e63769c37eb8b27b1576a906ff4be694190306ad815e36f8218",
    "vfs/vfscache/quarkfs_cache.go": "49dcf26813e9a9e18b368399265b1cec387f4a276f890bc9c17920e44a1cdb52",
    PROVIDER: "ac0487897811e73bbe58573f18f11b1935b4d887f39ae02c47ebacf9323cd4da",
    CACHE: "04a0caaf381845f84e3f7bfcca89c981565bbd85604ce8447b9f531582874e4b",
    DIRECT: "3223c6ff50fd50890f5f233332e479e63b1e5508f0eade0ba9244f4c1c6b91ce",
    "backend/quark/quarkfs_read.go": "b24dc5cabd351566a679a0e5ade610b4cbec4aa7cdf7baf4e8f4873224e4e470",
    "backend/quark/quarkfs_read_test.go": "a5037a72c065983324329ade933e1f63baf28fce797296142b2cd5ab3a5a27a0",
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
