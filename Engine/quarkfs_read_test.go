// Offline-only tests run inside the checksum-verified upstream module.
package quark

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	_ "github.com/rclone/rclone/backend/local"
	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/config"
	"github.com/rclone/rclone/fs/config/configmap"
	"github.com/rclone/rclone/fs/config/obscure"
	"github.com/rclone/rclone/fs/fserrors"
	"github.com/rclone/rclone/lib/ranges"
	"github.com/rclone/rclone/vfs"
	"github.com/rclone/rclone/vfs/vfscache/downloaders"
	"github.com/rclone/rclone/vfs/vfscommon"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

const (
	// Deliberately different from the built-in default. The Swift tests pin
	// the app's exact 1.2.2 value, here we check propagation on every request.
	fileAgent       = "QuarkFS-Test/1.2.2 (desktop fixture)"
	fileSize  int64 = 5<<30 + 123
	boundary  int64 = 1<<32 - 32768
	span      int64 = 524329
	cut       int64 = 131095
)

func fixtureBytes(at, n int64) []byte {
	data := make([]byte, n)
	for i := range data {
		x := uint64(at + int64(i))
		data[i] = byte(x ^ x>>7 ^ x>>19 ^ x>>32)
	}
	return data
}

type rangeFixture struct {
	api, gets atomic.Int32
	mode      string
	size      int64
}

func newRangeFixture(t *testing.T, mode string, size int64) (*Object, *rangeFixture) {
	t.Helper()
	fixture := &rangeFixture{mode: mode, size: size}
	content := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		count := fixture.gets.Add(1)
		cacheCase := strings.HasPrefix(mode, "cache")
		replaced := cacheCase && mode != "cacheHealthy" && count > 1
		assert.Equal(t, fileAgent, r.UserAgent())
		assert.Empty(t, r.Header.Get("Origin"))
		assert.Empty(t, r.Header.Get("Referer"))
		assert.Equal(t, http.MethodGet, r.Method)
		assert.Empty(t, r.Header.Get("Cookie"))
		if mode == "refused" {
			w.WriteHeader(403)
			return
		}
		if mode == "retryAfter" {
			w.Header().Set("Retry-After", "60")
			w.WriteHeader(503)
			return
		}
		if mode == "busy" || (mode == "recoverBusy" && count == 1) {
			w.Header().Set("Content-Length", "0")
			w.WriteHeader(503)
			return
		}
		if mode == "ambiguous" {
			w.WriteHeader(503)
			_, _ = io.WriteString(w, "not authorized")
			return
		}
		start, end := int64(0), size-1
		if value := r.Header.Get("Range"); value != "" {
			if n, _ := fmt.Sscanf(value, "bytes=%d-%d", &start, &end); n != 2 || start < 0 || end < start || end >= size {
				t.Errorf("invalid range %q", value)
				w.WriteHeader(416)
				return
			}
		}
		n := end - start + 1
		if n > 2<<20 {
			t.Errorf("unbounded fixture request %d", n)
			w.WriteHeader(416)
			return
		}
		tag := "\"edition-1\""
		switch mode {
		case "none", "zero", "cacheMissing":
			tag = ""
		case "weak", "cacheWeak":
			tag = "W/" + tag
		case "badTag":
			tag = "\"a\", \"b\""
		}
		if replaced && tag != "" {
			tag = "\"edition-2\""
		}
		if count > 1 && mode != "recoverBusy" && mode != "zero" && !cacheCase {
			assert.Equal(t, "\"edition-1\"", r.Header.Get("If-Match"))
			if mode == "changed" {
				tag = "\"edition-2\""
			}
			if mode == "lost" {
				tag = ""
			}
			if mode == "precondition" {
				w.WriteHeader(412)
				return
			}
			if mode == "secondDenied" {
				w.WriteHeader(401)
				return
			}
		}
		if tag != "" {
			w.Header().Set("ETag", tag)
		}
		if mode == "twoTags" {
			w.Header().Add("ETag", "\"edition-2\"")
		}
		if mode == "ignore" || (mode == "ignoreResume" && count > 1) {
			w.WriteHeader(200)
			_, _ = w.Write([]byte("wrong"))
			return
		}
		if mode == "gzip" {
			w.Header().Set("Content-Encoding", "gzip")
		}
		a, b, total := start, end, size
		switch mode {
		case "shift":
			a++
			b++
		case "wrongSize":
			total++
		case "wrongEnd":
			b--
		case "shortLength":
			n--
		}
		if mode != "chunked" {
			w.Header().Set("Content-Length", strconv.FormatInt(n, 10))
		}
		if r.Header.Get("Range") != "" {
			if mode != "noRange" {
				w.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", a, b, total))
			}
			w.WriteHeader(http.StatusPartialContent)
		} else {
			w.WriteHeader(200)
		}
		if mode == "chunked" {
			w.(http.Flusher).Flush()
		}
		switch mode {
		case "apiReadyLast", "apiReadySoon", "cacheHealthy", "cacheSwitch", "normal", "recoverBusy", "shift", "wrongSize", "wrongEnd", "shortLength", "noRange", "gzip":
		case "zero":
			if count == 1 {
				return
			}
		case "exhaust":
			n = min(n, cut)
		default:
			if count == 1 {
				n = min(n, cut)
			}
		}
		body := fixtureBytes(start, n)
		if replaced || (mode == "changed" && count > 1) {
			for i := range body {
				body[i] ^= 0xff
			}
		}
		_, _ = w.Write(body)
	}))
	t.Cleanup(content.Close)
	api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		assert.Equal(t, fileAgent, r.UserAgent())
		assert.Equal(t, "https://pan.quark.cn", r.Header.Get("Origin"))
		assert.Equal(t, "https://pan.quark.cn/", r.Header.Get("Referer"))
		assert.Equal(t, "synthetic=loopback-only", r.Header.Get("Cookie"))
		if r.URL.Path == "/1/clouddrive/file/sort" {
			w.Header().Set("Content-Type", "application/json")
			_, _ = fmt.Fprintf(w, `{"status":200,"code":0,"data":{"list":[{"fid":"sample","pdir_fid":"0","file_name":"fixture.mp4","file":true,"size":%d,"updated_at":1700000000000}]}}`, size)
			return
		}
		attempt := fixture.api.Add(1)
		if r.URL.Path != "/1/clouddrive/file/download" {
			w.WriteHeader(404)
			return
		}
		assert.Equal(t, http.MethodPost, r.Method)
		body, err := io.ReadAll(r.Body)
		assert.NoError(t, err)
		assert.JSONEq(t, `{"fids":["sample"]}`, string(body))
		switch mode {
		case "api401":
			w.WriteHeader(401)
			return
		case "api403":
			w.WriteHeader(403)
			return
		case "api429":
			w.WriteHeader(429)
			return
		case "apiSimilar":
			_, _ = io.WriteString(w, `{"status":400,"code":230180,"message":"code=23018"}`)
			return
		case "apiLimit", "apiLimit400", "apiLimit403", "apiMixed", "apiReadySoon", "apiReadyLast",
			"apiBackoff", "apiChallenge", "apiStop429", "apiStop401", "apiStatus429":
			if mode == "apiReadySoon" && attempt >= 3 || mode == "apiReadyLast" && attempt >= 12 {
				break
			}
			status, payload := http.StatusOK, http.StatusBadRequest
			switch mode {
			case "apiMixed":
				if attempt == 1 || attempt == 5 {
					w.Header().Set("Content-Length", "0")
					w.WriteHeader(http.StatusServiceUnavailable)
					return
				}
			case "apiLimit400":
				status = http.StatusBadRequest
			case "apiLimit403":
				status, payload = http.StatusForbidden, http.StatusForbidden
			case "apiBackoff":
				w.Header().Set("Retry-After", "120")
			case "apiChallenge":
				status = http.StatusForbidden
				w.Header().Set("WWW-Authenticate", "Bearer")
			case "apiStop429":
				if attempt > 1 {
					status = http.StatusTooManyRequests
				}
			case "apiStop401":
				if attempt > 1 {
					status = http.StatusUnauthorized
				}
			case "apiStatus429":
				payload = http.StatusTooManyRequests
			}
			w.WriteHeader(status)
			_, _ = fmt.Fprintf(w, `{"status":%d,"code":23018,"message":"size limit"}`, payload)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = fmt.Fprintf(w, `{"status":200,"code":0,"data":[{"fid":"sample","download_url":%q}]}`, content.URL+"/video")
	}))
	t.Cleanup(api.Close)
	original := currentEndpoints
	currentEndpoints.Drive = api.URL
	t.Cleanup(func() { currentEndpoints = original })
	cfg := configmap.Simple{"cookie": obscure.MustObscure("synthetic=loopback-only"), "user_agent": fileAgent}
	f, err := newFs(context.Background(), "fixture", "", cfg)
	require.NoError(t, err)
	require.NoError(t, f.dirCache.FindRoot(context.Background(), false))
	return &Object{fs: f, size: size, id: "sample", remote: "fixture.mp4", parentID: rootID}, fixture
}

func TestQuarkFSRange(t *testing.T) {
	for _, tc := range []struct {
		mode     string
		requests int32
		returned int64
		ok       bool
	}{
		{"normal", 1, span, true}, {"resume", 2, span, true}, {"chunked", 2, span, true}, {"zero", 2, span, true},
		{"recoverBusy", 2, span, true}, {"busy", 3, 0, false}, {"exhaust", 3, 3 * cut, false},
		{"changed", 2, cut, false}, {"lost", 2, cut, false}, {"precondition", 2, cut, false}, {"ignoreResume", 2, cut, false},
		{"secondDenied", 2, cut, false}, {"none", 1, cut, false}, {"weak", 1, cut, false}, {"badTag", 1, cut, false}, {"twoTags", 1, cut, false},
		{"ignore", 1, 0, false}, {"shift", 1, 0, false}, {"wrongSize", 1, 0, false}, {"wrongEnd", 1, 0, false},
		{"noRange", 1, 0, false}, {"shortLength", 1, 0, false}, {"gzip", 1, 0, false},
		{"refused", 1, 0, false}, {"retryAfter", 1, 0, false}, {"ambiguous", 1, 0, false},
		{"api401", 0, 0, false}, {"api403", 0, 0, false}, {"api429", 0, 0, false}, {"apiLimit", 0, 0, false}, {"apiLimit403", 0, 0, false},
	} {
		t.Run(tc.mode, func(t *testing.T) {
			obj, fixture := newRangeFixture(t, tc.mode, fileSize)
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			r, err := obj.Open(ctx, &fs.RangeOption{Start: boundary, End: boundary + span - 1})
			var data []byte
			if err == nil {
				data, err = io.ReadAll(r)
				require.NoError(t, r.Close())
			}
			if tc.ok {
				require.NoError(t, err)
			} else {
				require.Error(t, err)
				require.True(t, fserrors.IsNoLowLevelRetryError(err), err.Error())
				if strings.HasPrefix(tc.mode, "apiLimit") {
					require.ErrorContains(t, err, "code=23018")
				}
			}
			require.Equal(t, int32(1), fixture.api.Load())
			require.Equal(t, tc.requests, fixture.gets.Load())
			require.Equal(t, tc.returned, int64(len(data)))
			require.True(t, bytes.Equal(data, fixtureBytes(boundary, tc.returned)), "bytes must be a prefix from one edition")
		})
	}
}

// A guarded read-only cache item has a link budget of its own. Direct
// opens and content requests must not inherit that budget.
func TestQuarkFSCachedLinks(t *testing.T) {
	for _, tc := range []struct {
		mode        string
		links, gets int32
		ok          bool
	}{
		{"normal", 1, 1, true}, {"apiReadySoon", 3, 1, true}, {"apiReadyLast", 12, 1, true},
		{"apiMixed", 12, 0, false}, {"apiLimit", 12, 0, false}, {"apiLimit400", 12, 0, false}, {"apiLimit403", 12, 0, false},
		{"api401", 1, 0, false}, {"api403", 1, 0, false}, {"api429", 1, 0, false},
		{"apiBackoff", 1, 0, false}, {"apiChallenge", 1, 0, false}, {"apiSimilar", 1, 0, false},
		{"apiStop429", 2, 0, false}, {"apiStop401", 2, 0, false}, {"apiStatus429", 1, 0, false},
		{"refused", 1, 1, false}, {"retryAfter", 1, 1, false},
	} {
		t.Run(tc.mode, func(t *testing.T) {
			obj, fx := newRangeFixture(t, tc.mode, fileSize)
			cache := obj.QuarkFSGuard(func(string) bool { return true })
			ctx, cancel := context.WithTimeout(context.Background(), 6*time.Second)
			defer cancel()
			r, err := cache.Open(ctx, &fs.RangeOption{Start: boundary, End: boundary + span - 1})
			if tc.ok {
				require.NoError(t, err)
				b, err := io.ReadAll(r)
				require.NoError(t, r.Close())
				require.NoError(t, err)
				require.True(t, bytes.Equal(b, fixtureBytes(boundary, span)))
			} else {
				require.Error(t, err)
				require.True(t, fserrors.IsNoLowLevelRetryError(err), err.Error())
				if strings.HasPrefix(tc.mode, "apiLimit") || tc.mode == "apiMixed" {
					require.ErrorContains(t, err, "code=23018")
				}
			}
			require.Equal(t, tc.links, fx.api.Load())
			require.Equal(t, tc.gets, fx.gets.Load())
			require.False(t, obj.cachedRead, "the directory object must remain unmodified")
		})
	}
}

func TestQuarkFSCancelCachedLink(t *testing.T) {
	obj, fx := newRangeFixture(t, "apiLimit", fileSize)
	cache := obj.QuarkFSGuard(func(string) bool { return true })
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan error, 1)
	go func() {
		_, err := cache.Open(ctx, &fs.RangeOption{Start: 0, End: 1023})
		done <- err
	}()
	require.Eventually(t, func() bool { return fx.api.Load() >= 2 }, 2*time.Second, 5*time.Millisecond)
	cancel()
	select {
	case err := <-done:
		require.ErrorIs(t, err, context.Canceled)
	case <-time.After(2 * time.Second):
		t.Fatal("cancelled link request did not stop")
	}
	require.Less(t, fx.api.Load(), int32(maxCachedLinkCalls))
	require.Zero(t, fx.gets.Load())
}

func TestQuarkFSSeek(t *testing.T) {
	for _, tc := range []struct {
		size, start, n int64
		options        []fs.OpenOption
	}{
		{fileSize, fileSize - 63, 63, []fs.OpenOption{&fs.SeekOption{Offset: fileSize - 63}}},
		{fileSize, fileSize - 64, 64, []fs.OpenOption{&fs.RangeOption{Start: -1, End: 64}}},
		{fileSize, fileSize - 65, 65, []fs.OpenOption{&fs.RangeOption{Start: fileSize - 65, End: fileSize}}},
		{fileSize, 1<<32 + 37, 131, []fs.OpenOption{&fs.RangeOption{Start: 1<<32 + 37, End: 1<<32 + 167}}},
		{191, 0, 191, nil}, {0, 0, 0, nil},
	} {
		obj, _ := newRangeFixture(t, "normal", tc.size)
		r, err := obj.Open(context.Background(), tc.options...)
		require.NoError(t, err)
		data, err := io.ReadAll(r)
		require.NoError(t, err)
		require.NoError(t, r.Close())
		require.True(t, bytes.Equal(data, fixtureBytes(tc.start, tc.n)))
	}
}

// Exercise the same full-cache downloader as the WebDAV bridge, with a bounded
// in-memory cache at the end of a virtual multi-GiB object.
type scratchCache struct {
	mu    sync.Mutex
	parts ranges.Ranges
	buf   []byte
	first int64
}

func (s *scratchCache) FindMissing(r ranges.Range) ranges.Range {
	s.mu.Lock()
	defer s.mu.Unlock()
	m := s.parts.FindMissing(r)
	m.Clip(fileSize)
	return m
}
func (s *scratchCache) HasRange(r ranges.Range) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.parts.Present(r)
}
func (s *scratchCache) WriteAtNoOverwrite(b []byte, off int64) (int, int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if off < s.first || off+int64(len(b)) > fileSize {
		return 0, 0, fmt.Errorf("outside scratch range")
	}
	m := s.parts.FindMissing(ranges.Range{Pos: off, Size: int64(len(b))})
	if m.Size > 0 {
		copy(s.buf[m.Pos-s.first:], b[m.Pos-off:m.End()-off])
		s.parts.Insert(m)
	}
	return len(b), len(b) - int(m.Size), nil
}

func TestQuarkFSVFS(t *testing.T) {
	for _, tc := range []struct {
		mode     string
		requests int32
		ok       bool
	}{
		{"resume", 2, true}, {"changed", 2, false}, {"none", 1, false}, {"refused", 1, false}, {"exhaust", 3, false}, {"apiLimit", 0, false},
	} {
		t.Run(tc.mode, func(t *testing.T) {
			obj, fx := newRangeFixture(t, tc.mode, fileSize)
			ctx, ci := fs.AddConfig(context.Background())
			ci.BufferSize = 1024 * 1024
			ctx, cancel := context.WithTimeout(ctx, 6*time.Second)
			defer cancel()
			cache := &scratchCache{first: fileSize - span, buf: make([]byte, span)}
			opt := vfscommon.Opt
			opt.ChunkStreams = 0
			opt.ChunkSize = 8 << 20
			opt.ReadAhead = 0
			ds := downloaders.New(ctx, cache, &opt, obj.remote, obj)
			defer ds.Close(nil)
			err := ds.Download(ranges.Range{Pos: cache.first, Size: span})
			if tc.ok {
				require.NoError(t, err)
			} else {
				require.Error(t, err)
				require.True(t, fserrors.IsNoLowLevelRetryError(err), err.Error())
			}
			require.Equal(t, int32(1), fx.api.Load())
			require.Equal(t, tc.requests, fx.gets.Load())
			cache.mu.Lock()
			defer cache.mu.Unlock()
			if tc.ok {
				require.True(t, bytes.Equal(cache.buf, fixtureBytes(cache.first, span)))
			}
			for _, r := range cache.parts {
				require.True(t, bytes.Equal(cache.buf[r.Pos-cache.first:r.End()-cache.first], fixtureBytes(r.Pos, r.Size)))
			}
		})
	}
}

// A real VFS file handle (rather than the small Item fixture) detects cache
// reuse across a failed read, an immediate close/reopen and a fresh VFS.
func TestQuarkFSFileVersions(t *testing.T) {
	for _, mode := range []string{"apiReadySoon", "apiLimit400", "cacheHealthy", "cacheSwitch", "cacheCut", "cacheWeak", "cacheMissing", "cacheRestart"} {
		t.Run(mode, func(t *testing.T) {
			old := config.GetCacheDir()
			require.NoError(t, config.SetCacheDir(t.TempDir()))
			t.Cleanup(func() { _ = config.SetCacheDir(old) })
			obj, fx := newRangeFixture(t, mode, fileSize)
			ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
			defer cancel()
			ctx, ci := fs.AddConfig(ctx)
			ci.BufferSize = 1 << 20
			opt := vfscommon.Opt
			opt.ReadOnly = true
			opt.CacheMode = vfscommon.CacheModeFull
			opt.ChunkSize = 1 << 20
			if mode == "cacheHealthy" || mode == "cacheSwitch" {
				opt.ChunkSize = 256 << 10
			}
			opt.ChunkSizeLimit = 1 << 20
			opt.ChunkStreams = 0
			opt.ReadAhead = 0
			opt.HandleCaching = 0
			service := vfs.New(ctx, obj.fs, &opt)
			defer func() { service.Shutdown() }()
			read := func() ([]byte, error) {
				f, err := service.Open(obj.remote)
				require.NoError(t, err)
				b := make([]byte, span)
				n, err := f.ReadAt(b, fileSize-span)
				require.NoError(t, f.Close())
				return b[:n], err
			}
			want := fixtureBytes(fileSize-span, span)
			first, err := read()
			if mode == "apiReadySoon" {
				require.NoError(t, err)
				require.True(t, bytes.Equal(first, want))
				require.Equal(t, int32(3), fx.api.Load())
				require.Equal(t, int32(1), fx.gets.Load())
				return
			}
			if mode == "apiLimit400" {
				require.ErrorContains(t, err, "code=23018")
				require.Empty(t, first)
				require.Equal(t, int32(12), fx.api.Load())
				require.Zero(t, fx.gets.Load())
				return
			}
			if mode == "cacheHealthy" {
				require.NoError(t, err)
				require.True(t, bytes.Equal(first, want))
				require.Equal(t, int32(2), fx.gets.Load())
				return
			}
			require.Error(t, err)
			require.Empty(t, first)
			if mode == "cacheRestart" {
				service.Shutdown()
				service = vfs.New(ctx, obj.fs, &opt)
			}
			fresh, err := read()
			require.NoError(t, err)
			for i := range want {
				want[i] ^= 0xff
			}
			require.True(t, bytes.Equal(fresh, want), "reopening must never join a stale prefix to the new object")
		})
	}
}
